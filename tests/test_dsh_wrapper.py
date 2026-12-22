#!/usr/bin/env python3
"""Resources/bin/dsh against a stand-in dsh on a pseudo-terminal: what it adds, and when it adds nothing."""

from __future__ import annotations

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import socket_guard

socket_guard.install()

import itertools
import json
import pty
import shutil
import socket
import subprocess
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / "Resources" / "bin"
PANEL = "6F0C3D2A-1B2C-4D5E-8F90-0123456789AB"

REAL = """#!/usr/bin/env python3
# {marker}
import json, os, sys
json.dump({{"argv": sys.argv[1:], "pid": os.getpid(), "env": dict(os.environ),
           "stderr_tty": os.isatty(2)}}, open(os.environ["REAL_LOG"], "w"))
argv = sys.argv[1:]
if "--patch" in argv and os.environ.get("REAL_READY"):
    open(os.path.join(os.path.dirname(argv[argv.index("--patch") + 1]), "console-ready"), "w").close()
if "--patch" in argv:
    folder = os.path.dirname(argv[argv.index("--patch") + 1])
    json.dump({{n: open(os.path.join(folder, n)).read() for n in ("dsh-c11.patch.yml", "dsh-c11.mjs", "note.txt")}},
              open(os.environ["REAL_LOG"] + ".files", "w"))
print("real stdout", flush=True)
print("boot failed: no such profile", file=sys.stderr, flush=True)
sys.exit(3)
"""


def executable(path: Path, text: str) -> None:
    path.write_text(text, encoding="utf-8")
    path.chmod(0o755)


class DshWrapper(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory(prefix="c11-dsh-")
        self.addCleanup(folder.cleanup)
        self.tmp = Path(folder.name).resolve()
        self.number = itertools.count()
        self.bundle, self.real, self.home = (self.tmp / n for n in ("bundle", "real", "home"))
        for path in (self.bundle, self.real, self.home):
            path.mkdir()
        for name in ("dsh", "dsh-c11.patch.yml", "dsh-c11.mjs", "c11-agent-note.sh", "c11-agent-note.txt"):
            shutil.copy2(BIN / name, self.bundle / name)
        executable(self.bundle / "c11", '#!/bin/sh\necho "$@" >> "$C11_LOG"\nexit "${C11_EXIT:-0}"\n')
        executable(self.bundle / "getconf", f'#!/bin/sh\necho "{self.tmp}"\n')
        executable(self.real / "dsh", REAL.format(marker="@deepseek-ai/dsh"))
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(self.sock.close)
        self.sock.bind(str(self.tmp / "s"))
        self.runs = self.tmp / "c11" / "dsh"
        self.storage = (self.home / "Library/Application Support/c11/runtime/dsh" if sys.platform == "darwin"
                        else self.home / ".local/state/c11/runtime/dsh")

    def launch(self, *argv: str, **env: str) -> dict:
        """Runs `dsh argv` with all three streams on a terminal; returns what the real dsh saw."""
        log = self.tmp / f"real-{next(self.number)}.json"
        environment = {
            "PATH": f"{self.bundle}:{self.real}:{os.path.dirname(sys.executable)}:/usr/bin:/bin", "HOME": str(self.home),
            "REAL_LOG": str(log), "C11_LOG": str(self.tmp / "c11.log"), "CMUX_SURFACE_ID": PANEL,
            "CMUX_SOCKET_PATH": str(self.tmp / "s"), **env,
        }
        master, slave = pty.openpty()
        proc = subprocess.Popen([str(self.bundle / "dsh"), *argv], env=environment, cwd=self.home,
                                stdin=slave, stdout=slave, stderr=slave)
        os.close(slave)
        self.assertEqual(proc.wait(timeout=20), 3)
        # The watcher holds the terminal until it has printed and cleaned up.
        screen = b""
        while True:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            screen += chunk
        os.close(master)
        seen = json.loads(log.read_text())
        self.assertEqual(seen["pid"], proc.pid, "the wrapper must become dsh")
        seen["screen"] = screen.decode()
        files = Path(f"{log}.files")
        seen["files"] = json.loads(files.read_text()) if files.exists() else {}
        return seen

    def launch_all(self, cases: list) -> list[dict]:
        """Launches are independent and mostly waiting, so they run together; order is kept."""
        with ThreadPoolExecutor(max_workers=6) as pool:
            return list(pool.map(lambda case: self.launch(*case[0], **case[1]), cases))

    def test_a_web_launch_gets_the_plugin_first_and_keeps_its_arguments(self) -> None:
        forms = [[*profile, "--port", "0", "--patch", "mine.yml"] for profile in (["web"], ["--profile", "web"], ["--profile=web"])]
        for argv, seen in zip(forms, self.launch_all([(argv, {}) for argv in forms])):
            profile = argv[:-4]
            self.assertEqual(seen["argv"][:len(profile)], profile)
            self.assertEqual(seen["argv"][len(profile)], "--patch")
            patch = Path(seen["argv"][len(profile) + 1])
            self.assertEqual(patch.parent.parent, self.runs)
            self.assertEqual(seen["argv"][len(profile) + 2:], argv[-4:])
            for name in ("dsh-c11.patch.yml", "dsh-c11.mjs"):
                self.assertEqual(seen["files"][name], (BIN / name).read_text())
            self.assertIn("c11 guide", seen["files"]["note.txt"])
            self.assertEqual(seen["env"]["C11_DSH_OWNER_PID"], str(seen["pid"]))
            self.assertEqual(seen["env"]["C11_AGENT_HOOK_CLI"], str(self.bundle / "c11"))
        deadline = time.time() + 5
        while time.time() < deadline and "claim" not in (self.tmp / "c11.log").read_text():
            time.sleep(0.05)
        self.assertIn("set-agent --type dsh", (self.tmp / "c11.log").read_text())
        self.assertIn(f"conversation claim --kind dsh --cwd {self.home}", (self.tmp / "c11.log").read_text())
        self.assertFalse((self.home / ".dsh").exists(), "nothing is written to the dsh home")

    def test_everything_else_runs_unchanged(self) -> None:
        cases = [
            (["headless", "say hi"], {}), (["web", "--help"], {}), (["web", "--dump-config"], {}), (["--version"], {}),
            (["plugin", "--profile", "web", "add", "x"], {}), (["--profile", "tui"], {}), ([], {}),
            (["web"], {"C11_DSH_HOOKS_DISABLED": "1"}), (["web"], {"C11_DSH_OWNER_PID": "123"}),
            (["web"], {"CMUX_SURFACE_ID": ""}), (["web"], {"CMUX_SOCKET_PATH": "/nonexistent"}), (["web"], {"C11_EXIT": "1"}),
        ]
        for (argv, env), seen in zip(cases, self.launch_all(cases)):
            with self.subTest(argv=argv, env=env):
                self.assertEqual(seen["argv"], argv)
                self.assertTrue(seen["stderr_tty"])
                self.assertNotIn("C11_AGENT_INTERACTIVE_PID", seen["env"])
        self.assertFalse(self.runs.exists())

    def test_a_server_on_its_own_port_gets_a_folder_that_follows_its_session(self) -> None:
        dsh_home = self.home / "dsh [home]"  # glob characters must not hide a stored session
        env = self.launch("web", "--port", "0", DSH_HOME=str(dsh_home))["env"]
        session = env["C11_DSH_NEW_SESSION"]
        self.assertRegex(session, r"^session-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$")
        self.assertEqual(env["C11_DSH_STORAGE_ROOT"], str(self.storage / session))
        self.assertEqual((self.storage / session).stat().st_mode & 0o777, 0o700)
        # dsh stored the session, then the panel was closed and the session resumed elsewhere.
        (dsh_home / "sessions/--work--" / session).mkdir(parents=True)
        (self.storage / session / "schedule.json").write_text("{}")
        resumed = self.launch("web", "--port=0", C11_DSH_SESSION=session, DSH_HOME=str(dsh_home))["env"]
        self.assertEqual(resumed["C11_DSH_STORAGE_ROOT"], env["C11_DSH_STORAGE_ROOT"])
        self.assertNotIn("C11_DSH_NEW_SESSION", resumed)
        # A later launch clears the folder of a session nobody can resume, and no other.
        unsaid, last = (self.launch("web", "--port", "0", DSH_HOME=str(dsh_home))["env"]["C11_DSH_NEW_SESSION"] for _ in range(2))
        self.assertEqual({p.name for p in self.storage.iterdir()}, {session, last})
        self.assertNotEqual(unsaid, last)
        self.assertTrue((self.storage / session / "schedule.json").exists())

    def test_a_server_on_a_fixed_port_keeps_the_shared_folder(self) -> None:
        for argv in (["web"], ["web", "--port", "3080"]):
            env = self.launch(*argv, C11_DSH_STORAGE_ROOT="/stale")["env"]
            self.assertNotIn("C11_DSH_STORAGE_ROOT", env)
            self.assertNotIn("C11_DSH_NEW_SESSION", env)
        self.assertFalse(self.storage.exists())

    def test_a_session_id_never_becomes_a_path(self) -> None:
        env = self.launch("web", "--port", "0", C11_DSH_SESSION="session-../../escape")["env"]
        self.assertNotIn("C11_DSH_STORAGE_ROOT", env)
        self.assertFalse(self.storage.exists())

    def test_another_program_named_dsh_is_left_alone(self) -> None:
        executable(self.real / "dsh", REAL.format(marker="a distributed shell"))
        self.assertEqual(self.launch("web", "uptime")["argv"], ["web", "uptime"])

    def test_a_bundle_without_the_plugin_still_starts_dsh(self) -> None:
        (self.bundle / "dsh-c11.mjs").unlink()
        self.assertEqual(self.launch("web")["argv"], ["web"])
        self.assertEqual(list(self.runs.iterdir()), [])

    def test_a_start_that_fails_before_the_prompt_shows_why(self) -> None:
        seen = self.launch("web")
        self.assertFalse(seen["stderr_tty"])
        self.assertIn("boot failed: no such profile", seen["screen"])
        self.assertEqual(list(self.runs.iterdir()), [])
        self.assertNotIn("boot failed", self.launch("web", REAL_READY="1")["screen"])

    def test_without_the_console_errors_stay_on_the_terminal(self) -> None:
        self.assertTrue(self.launch("web", C11_DSH_CONSOLE_DISABLED="1")["stderr_tty"])

    def test_folders_of_dead_launches_are_cleared_and_live_ones_kept(self) -> None:
        gone = subprocess.Popen(["/usr/bin/true"])
        gone.wait()
        dead, live = self.runs / f"{gone.pid}.aaaaaa", self.runs / f"{os.getpid()}.bbbbbb"
        for folder in (dead, live):
            folder.mkdir(parents=True)
            (folder / "stderr.log").write_text("x")
        self.launch("web")
        self.assertEqual(list(self.runs.iterdir()), [live])


def main() -> int:
    """Every case has its own folder and mostly waits on processes, so the cases run side by side."""
    names = [f"DshWrapper.{name}" for name in unittest.TestLoader().getTestCaseNames(DshWrapper)]
    def run(name: str) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, __file__, name], capture_output=True, text=True, timeout=60)
    with ThreadPoolExecutor(max_workers=5) as pool:
        results = list(zip(names, pool.map(run, names)))
    for name, result in results:
        print(f"{'ok  ' if result.returncode == 0 else 'FAIL'} {name}" + ("" if result.returncode == 0 else f"\n{result.stderr}"))
    return int(any(result.returncode for _, result in results))


if __name__ == "__main__":
    if len(sys.argv) > 1:
        unittest.main()
    raise SystemExit(main())
