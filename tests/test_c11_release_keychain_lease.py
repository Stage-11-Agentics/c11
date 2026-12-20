#!/usr/bin/env python3
"""scripts/c11-release.sh opens the release keychain only through its lease.

Runs the script against stub tools: security, codesign, xcrun, the keychain
lease helper, PlistBuddy and ditto. Each stub records its argv, its stdin and
whether a lease was held when it ran. A throwaway password file holding a
marker sits where the release keychain's password file would be. The marker
must never reach a command line, a child's stdin or environment, the script's
output or anything it writes, and every run that signs takes exactly one lease
and ends it exactly once. Nothing real is unlocked, signed or submitted.
Portable: runs on Linux CI and on macOS.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import socket_guard

socket_guard.install()
import json
import plistlib
import shutil
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RELEASE = ROOT / "scripts" / "c11-release.sh"
BUNDLE = "com.stage11.c11"
MARKER = "c11-744-keychain-password-marker"

# One stub for every tool, dispatched on its own name. Appends one JSON line
# per call to $STUB_LOG and keeps the lease state in $STUB_STATE.
STUB = r'''#!/usr/bin/env python3
import json, os, plistlib, shutil, sys, time, zipfile
from pathlib import Path
name = Path(sys.argv[0]).name
args = sys.argv[1:]
state = Path(os.environ["STUB_STATE"])
marker = os.environ["STUB_MARKER"]
raw = b"" if sys.stdin is None or sys.stdin.isatty() else sys.stdin.buffer.read()
stdin = raw.decode("utf-8", "replace")
leased = any(state.glob("lease-*"))
with open(os.environ["STUB_LOG"], "a", encoding="utf-8") as log:
    log.write(json.dumps({
        "tool": name, "args": args, "stdin": stdin, "leased": leased,
        "marker_in_env": any(marker in value for key, value in os.environ.items()
                             if not key.startswith("STUB_")),
    }) + "\n")

if name == "release_keychain.sh":
    if args[:1] == ["request-unlock"]:
        (state / ("lease-" + args[2])).write_text(args[1])
        sys.exit(int(os.environ.get("STUB_HELPER_REQUEST_RC", "0")))
    if args[:1] == ["lock"]:
        (state / ("lease-" + args[1])).unlink(missing_ok=True)
        sys.exit(0)
    sys.exit(64)
if name == "codesign":
    if (os.environ.get("STUB_CODESIGN_BLOCK") and args[:1] == ["--force"]
            and not (state / "codesign-blocked").exists()):
        # Holds the first signature until the test lets it go, then records that
        # it lived on; a stopped signer never gets that far.
        (state / "codesign-blocked").write_text(str(os.getpid()))
        deadline = time.monotonic() + 20
        while not (state / "unblock").exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        (state / "codesign-outlived-the-script").write_text("")
    if args[:1] == [os.environ.get("STUB_CODESIGN_FAIL", "")]:
        sys.exit(73)
    sys.exit(0)
if name == "xcrun":
    if args[:2] == ["notarytool", "submit"]:
        status = os.environ.get("STUB_NOTARY_STATUS", "Accepted")
        print(json.dumps({"id": "stub-submission", "status": status}))
        sys.exit(0 if status == "Accepted" else 69)
    if args[:2] == ["notarytool", "log"]:
        Path(args[-1]).write_text("{}\n")
        sys.exit(0)
    if args[:1] == ["stapler"]:
        sys.exit(0)
    sys.exit(70)
if name == "PlistBuddy":
    key = args[1].split(":", 1)[1]
    with open(args[2], "rb") as handle:
        info = plistlib.load(handle)
    if key not in info:
        print('Print: Entry, ":%s", Does Not Exist' % key)
        sys.exit(1)
    print(info[key])
    sys.exit(0)
if name == "ditto":
    if args[0] == "-c":
        src, dst = args[-2], args[-1]
        parent = os.path.dirname(src)
        with zipfile.ZipFile(dst, "w") as archive:
            for folder, _, files in os.walk(src):
                for leaf in files:
                    full = os.path.join(folder, leaf)
                    archive.write(full, os.path.relpath(full, parent))
    else:
        shutil.copytree(args[0], args[1], symlinks=True)
    sys.exit(0)
if name == "xxd":
    print(raw.hex())
    sys.exit(0)
if name == "security":
    sys.exit(0)
sys.exit(127)
'''


def write_app(path: Path, extra=None):
    mac = path / "Contents" / "MacOS"
    mac.mkdir(parents=True)
    (mac / "c11").write_bytes(b"\xcf\xfa\xed\xfe" + b"\x00" * 16)
    info = {
        "CFBundleIdentifier": BUNDLE,
        "CFBundleExecutable": "c11",
        "CFBundleShortVersionString": "1",
        "CFBundleVersion": "1",
    }
    info.update(extra or {})
    with (path / "Contents" / "Info.plist").open("wb") as handle:
        plistlib.dump(info, handle)


class KeychainLeaseTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="c11-release-lease-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.home = self.root / "home"
        self.bin = self.root / "bin"
        self.state = self.root / "state"
        for folder in (self.bin, self.state, self.root / "tmp"):
            folder.mkdir(parents=True)
        self.log = self.root / "calls.jsonl"
        # Where the release keychain and its password file live by default.
        self.keychain = self.home / "Library" / "Keychains" / "acetate-release.keychain-db"
        self.keychain.parent.mkdir(parents=True)
        self.keychain.write_bytes(b"not a keychain")
        passfile = self.home / ".config" / "acetate" / "release-keychain.pass"
        passfile.parent.mkdir(parents=True)
        passfile.write_text(MARKER + "\n", encoding="utf-8")
        # The lease helper at its default path, as release-local.sh calls it.
        self.helper = self.home / ".acetate-release" / "bin" / "release_keychain.sh"
        self.helper.parent.mkdir(parents=True)
        self.tool(self.helper)
        names = ["security", "codesign", "xcrun", "PlistBuddy", "ditto"]
        if shutil.which("xxd") is None:
            names.append("xxd")
        for name in names:
            self.tool(self.bin / name)
        self.artifact = self.root / "out" / "c11-macos.zip"
        self.app = self.root / "c11.app"
        write_app(self.app)

    def tool(self, path: Path):
        path.write_text(STUB, encoding="utf-8")
        path.chmod(0o755)

    def env(self, **extra):
        env = {key: value for key, value in os.environ.items() if not key.startswith("C11_")}
        env.update(
            HOME=str(self.home),
            TMPDIR=str(self.root / "tmp"),
            PATH=str(self.bin) + os.pathsep + env.get("PATH", "/usr/bin:/bin"),
            STUB_LOG=str(self.log),
            STUB_STATE=str(self.state),
            STUB_MARKER=MARKER,
            C11_ARTIFACT=str(self.artifact),
            C11_BUILD_ROOT=str(self.root / "builds"),
            # Every tool the script could call by path is a stub.
            C11_SECURITY=str(self.bin / "security"),
            C11_CODESIGN=str(self.bin / "codesign"),
            C11_XCRUN=str(self.bin / "xcrun"),
            C11_PLISTBUDDY=str(self.bin / "PlistBuddy"),
            C11_STAPLE_SLEEP="0",
        )
        env.update(extra)
        return env

    def start(self, args, **extra):
        # Output goes to files: a child left running after a signal keeps a pipe open.
        self.out = self.root / "stdout.txt"
        self.err = self.root / "stderr.txt"
        with self.out.open("w") as out, self.err.open("w") as err:
            return subprocess.Popen(
                [str(RELEASE), *args], env=self.env(**extra), stdin=subprocess.DEVNULL,
                stdout=out, stderr=err, start_new_session=True,
            )

    def output(self):
        return self.out.read_text(encoding="utf-8"), self.err.read_text(encoding="utf-8")

    def run_release(self, args, **extra):
        proc = self.start(args, **extra)
        proc.wait(timeout=60)
        return (proc.pid, proc.returncode, *self.output())

    def calls(self, tool=None):
        if not self.log.exists():
            return []
        rows = [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()]
        return [row for row in rows if tool is None or row["tool"] == tool]

    def lease_calls(self):
        return [row["args"] for row in self.calls("release_keychain.sh")]

    def assert_no_secret_anywhere(self, out, err):
        for row in self.calls():
            where = "%s %s" % (row["tool"], " ".join(row["args"][:2]))
            self.assertFalse(any(MARKER in arg for arg in row["args"]), "password in argv: " + where)
            self.assertNotIn(MARKER, row["stdin"], "password on stdin: " + where)
            self.assertFalse(row["marker_in_env"], "password in the environment: " + where)
        self.assertNotIn(MARKER, out + err)
        self.assertEqual(self.calls("security"), [], "the script ran security itself")
        for folder, _, files in os.walk(self.root / "out"):
            for leaf in files:
                self.assertNotIn(MARKER.encode(), Path(folder, leaf).read_bytes(), leaf)

    def assert_one_lease(self, pid):
        self.assertEqual(self.lease_calls(), [["request-unlock", "3600", str(pid)], ["lock", str(pid)]])
        self.assertEqual(list(self.state.glob("lease-*")), [])

    def index(self, tool, *prefix):
        rows = self.calls()
        return [i for i, row in enumerate(rows) if row["tool"] == tool and row["args"][:len(prefix)] == list(prefix)]

    def test_sign_takes_one_lease_and_no_secret_reaches_a_command_line(self):
        pid, rc, out, err = self.run_release(["--sign-app", str(self.app)])
        self.assert_no_secret_anywhere(out, err)
        self.assert_one_lease(pid)
        self.assertEqual(rc, 0, err)
        self.assertTrue(self.artifact.exists())
        signs = self.calls("codesign")
        self.assertTrue(signs)
        for row in signs:
            self.assertTrue(row["leased"], "codesign ran outside the lease: %s" % row["args"])
            if row["args"][0] == "--force":
                self.assertEqual(row["args"][row["args"].index("--keychain") + 1], str(self.keychain))
        self.assertLess(max(self.index("codesign")), self.index("release_keychain.sh", "lock")[0])

    def test_notarize_runs_inside_the_same_lease_and_staples_after_it(self):
        pid, rc, out, err = self.run_release(["--sign-app", str(self.app), "--notarize"], C11_NOTARIZE_GO="1")
        self.assert_no_secret_anywhere(out, err)
        self.assert_one_lease(pid)
        self.assertEqual(rc, 0, err)
        submit = self.calls("xcrun")[0]
        self.assertEqual(submit["args"][:2], ["notarytool", "submit"])
        self.assertTrue(submit["leased"])
        self.assertEqual(submit["args"][submit["args"].index("--keychain") + 1], str(self.keychain))
        lock = self.index("release_keychain.sh", "lock")[0]
        self.assertLess(self.index("xcrun", "notarytool", "submit")[0], lock)
        staples = self.index("xcrun", "stapler")
        self.assertTrue(staples)
        self.assertGreater(min(staples), lock)
        self.assertIn("stapled=yes", Path(str(self.artifact) + ".identity.txt").read_text(encoding="utf-8"))

    def test_a_failure_inside_the_lease_still_ends_it_once(self):
        cases = {
            "codesign fails": (["--sign-app", str(self.app)], {"STUB_CODESIGN_FAIL": "--force"}),
            "notarization rejected": (["--sign-app", str(self.app), "--notarize"],
                                      {"C11_NOTARIZE_GO": "1", "STUB_NOTARY_STATUS": "Invalid"}),
            "helper unlocks then fails": (["--sign-app", str(self.app)], {"STUB_HELPER_REQUEST_RC": "1"}),
        }
        for label, (args, extra) in cases.items():
            with self.subTest(label):
                self.log.unlink(missing_ok=True)
                pid, rc, out, err = self.run_release(args, **extra)
                self.assertNotEqual(rc, 0)
                self.assertFalse(self.artifact.exists())
                self.assert_no_secret_anywhere(out, err)
                self.assert_one_lease(pid)
                if label == "helper unlocks then fails":
                    self.assertEqual(self.calls("codesign"), [])
                if label == "notarization rejected":
                    self.assertTrue(all(row["leased"] for row in self.calls("xcrun")))

    def test_a_signal_stops_the_signer_and_ends_the_lease(self):
        # `kill <pid>` reaches the script alone; Ctrl-C reaches its whole group.
        for label, sig, whole_group in (("TERM to the script", signal.SIGTERM, False),
                                        ("INT to its group", signal.SIGINT, True)):
            with self.subTest(label):
                for leftover in (self.log, self.state / "codesign-blocked", self.state / "unblock",
                                 self.state / "codesign-outlived-the-script"):
                    leftover.unlink(missing_ok=True)
                proc = self.start(["--sign-app", str(self.app)], STUB_CODESIGN_BLOCK="1")
                blocked = self.state / "codesign-blocked"
                try:
                    deadline = time.monotonic() + 30
                    while not blocked.exists() or not blocked.read_text():
                        self.assertIsNone(proc.poll(), self.output()[1])
                        self.assertLess(time.monotonic(), deadline, "codesign never started")
                        time.sleep(0.05)
                    (os.killpg if whole_group else os.kill)(proc.pid, sig)
                    proc.wait(timeout=20)
                    self.assertEqual(proc.returncode, 128 + sig, self.output()[1])
                    # Let a surviving signer go on: it would sign outside the lease.
                    (self.state / "unblock").write_text("")
                    time.sleep(1.5)
                    self.assertFalse((self.state / "codesign-outlived-the-script").exists(),
                                     "the signer kept running after the script exited")
                    for row in self.calls():
                        if row["tool"] in ("codesign", "xcrun"):
                            self.assertTrue(row["leased"], "ran outside the lease: %s" % row)
                    self.assert_no_secret_anywhere(*self.output())
                    self.assert_one_lease(proc.pid)
                finally:
                    groups = {proc.pid}
                    if blocked.exists() and blocked.read_text():
                        try:
                            groups.add(os.getpgid(int(blocked.read_text())))
                        except ProcessLookupError:
                            pass
                    for group in groups:
                        try:
                            os.killpg(group, signal.SIGKILL)
                        except (ProcessLookupError, PermissionError):
                            pass

    def test_refused_dry_and_password_file_runs_take_no_lease(self):
        staging = self.root / "staging" / "c11.app"
        write_app(staging, {"LSEnvironment": {"C11_STAGING": "1"}})
        other = self.root / "other" / "c11.app"
        write_app(other, {"CFBundleIdentifier": "com.example.other"})
        passfile = str(self.home / ".config" / "acetate" / "release-keychain.pass")
        cases = {
            "staging app": (["--sign-app", str(staging)], {}, 1),
            "other bundle id": (["--sign-app", str(other)], {}, 1),
            "dry run": (["--sign-app", str(self.app), "--notarize"], {"C11_SIGN_DRY": "1", "C11_NOTARIZE_GO": "1"}, 0),
            "password file named": (["--sign-app", str(self.app)], {"C11_KEYCHAIN_PASS_FILE": passfile}, 1),
        }
        for label, (args, extra, want) in cases.items():
            with self.subTest(label):
                self.log.unlink(missing_ok=True)
                _, rc, out, err = self.run_release(args, **extra)
                self.assertEqual(rc != 0, want != 0, err)
                self.assert_no_secret_anywhere(out, err)
                self.assertEqual(self.lease_calls(), [])
                self.assertEqual(self.calls("codesign"), [])
                self.assertEqual(self.calls("xcrun"), [])


if __name__ == "__main__":
    unittest.main()
