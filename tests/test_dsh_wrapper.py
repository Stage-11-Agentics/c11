#!/usr/bin/env python3
"""Resources/bin/dsh against a stand-in dsh on a pseudo-terminal: what it adds, and when it adds nothing."""

from __future__ import annotations

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import socket_guard

socket_guard.install()

import fcntl
import itertools
import json
import pty
import shutil
import signal
import socket
import subprocess
import tempfile
import termios
import threading
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / "Resources" / "bin"
STORAGE_ROW = "- id: storage-json\n  config:\n    root: !!js process.env.C11_DSH_STORAGE_ROOT\n"
PANEL = "6F0C3D2A-1B2C-4D5E-8F90-0123456789AB"

REAL = """#!/usr/bin/env python3
# {marker}
import json, os, sys
json.dump({{"argv": sys.argv[1:], "pid": os.getpid(), "env": dict(os.environ),
           "stderr_tty": os.isatty(2)}}, open(os.environ["REAL_LOG"], "w"))
argv = sys.argv[1:]
if "--patch" in argv and os.environ.get("REAL_CLOSED"):
    open(os.path.join(os.path.dirname(argv[argv.index("--patch") + 1]), "console-closed"), "w").close()
if "--patch" in argv:
    folder = os.path.dirname(argv[argv.index("--patch") + 1])
    json.dump({{n: open(os.path.join(folder, n)).read() for n in os.listdir(folder)}},
              open(os.environ["REAL_LOG"] + ".files", "w"))
    if os.environ.get("REAL_ENDED"):
        open(os.path.join(folder, "ended.json"), "w").write('{{"kind":"agent.session.ended","emitted_at_ms":0,"x":1}}')
    if os.environ.get("REAL_OWNER"):
        open(os.path.join(os.environ["C11_DSH_STORAGE_ROOT"], ".c11-owner"), "w").write(os.environ["REAL_OWNER"])
print("dsh web: http://127.0.0.1:3080/?token=SECRET-token_1&x=1", flush=True)
print("err ?token=SECRET-token_1", file=sys.stderr, flush=True)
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
        self.bundle, self.real, self.home, tools = (self.tmp / n for n in ("bundle", "real", "home", "tools"))
        for path in (self.bundle, self.real, self.home, tools):
            path.mkdir()
        # A real dsh would open a browser and call a model, so none may be in reach: the interpreter
        # comes through a folder of its own, not through the folder it is installed in.
        (tools / "python3").symlink_to(sys.executable)
        self.system = f"{tools}:/usr/bin:/bin"
        self.path = f"{self.bundle}:{self.real}:{self.system}"
        self.assertIsNone(shutil.which("dsh", path=self.system), "a real dsh is in reach of this test")
        for name in ("dsh", "dsh-c11.patch.yml", "dsh-c11.mjs", "mailbox-native.mjs", "c11-agent-note.sh", "c11-agent-note.txt"):
            shutil.copy2(BIN / name, self.bundle / name)
        executable(self.bundle / "c11", '#!/bin/sh\necho "$@" >> "$C11_LOG"\nif [ -n "$C11_DELAY" ]; then case "$*" in *ping) [ "${CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC%.*}" -ge 2 ] || exit 1; sleep "$C11_DELAY";; esac; fi\ncase "$*" in *--stdin*) echo "pid=$C11_AGENT_INTERACTIVE_PID $(cat)" >> "$C11_LOG";; esac\nexit "${C11_EXIT:-0}"\n')
        executable(self.real / "dsh", REAL.format(marker="@deepseek-ai/dsh"))
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(self.sock.close)
        self.sock.bind(str(self.tmp / "s"))
        runtime = self.home / ("Library/Application Support" if sys.platform == "darwin" else ".local/state") / "c11/runtime/dsh"
        self.runs, self.storage = runtime / "launch", runtime / "sessions"

    def launch(self, *argv: str, **env: str) -> dict:
        """Runs `dsh argv` with all three streams on a terminal; returns what the real dsh saw."""
        log = self.tmp / f"real-{next(self.number)}.json"
        environment = {
            "PATH": self.path, "HOME": str(self.home),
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
            self.assertEqual(seen["files"]["dsh-c11.mjs"], (BIN / "dsh-c11.mjs").read_text())
            self.assertEqual(seen["files"]["dsh-c11.patch.yml"], (BIN / "dsh-c11.patch.yml").read_text() + STORAGE_ROW)
            self.assertEqual(seen["files"]["mailbox-native.mjs"], (BIN / "mailbox-native.mjs").read_text())
            # dsh stops and restarts a row that has no id.
            self.assertIn("- id: c11\n      name: './dsh-c11.mjs'\n", seen["files"]["dsh-c11.patch.yml"])
            self.assertIn("c11 guide", seen["files"]["note.txt"])
            self.assertEqual(seen["env"]["C11_DSH_OWNER_PID"], str(seen["pid"]))
            self.assertEqual(seen["env"]["C11_AGENT_HOOK_CLI"], str(self.bundle / "c11"))
        deadline = time.time() + 5
        while time.time() < deadline and "claim" not in (self.tmp / "c11.log").read_text():
            time.sleep(0.05)
        self.assertIn("set-agent --type dsh", (self.tmp / "c11.log").read_text())
        self.assertIn(f"conversation claim --kind dsh --cwd {self.home}", (self.tmp / "c11.log").read_text())
        self.assertFalse((self.home / ".dsh").exists(), "nothing is written to the dsh home")

    def test_a_page_dsh_would_open_goes_to_the_plugin_when_c11_shows_links(self) -> None:
        shutil.copy2(BIN / "open", self.bundle / "open")
        executable(self.tmp / "defaults", '#!/bin/sh\n[ -n "$INTERCEPT" ] && [ "$3" = browserInterceptTerminalOpenCommandInCmuxBrowser ] && echo "$INTERCEPT"\n[ -n "$HOSTS" ] && [ "$3" = browserHostWhitelist ] && echo "$HOSTS"\nexit 0\n')
        executable(self.tmp / "system-open", '#!/bin/sh\necho "$@" >> "$C11_LOG.opened"\n')
        given = {"C11_BUNDLE_ID": "test", "C11_OPEN_WRAPPER_DEFAULTS": str(self.tmp / "defaults"),
                 "C11_OPEN_WRAPPER_SYSTEM_OPEN": str(self.tmp / "system-open")}
        ours = [(argv, given) for argv in (["web"], ["--profile", "web", "--port", "8080"], ["web", "--host", "127.0.0.1"], ["web", "--host=::1"], ["web", "--public-url", "https://x.example/"])]
        ours += [(["web"], {**given, "C11_EXIT": "1"}), (["web", "--host", "10.0.0.7"], {**given, "HOSTS": "10.0.0.7"})]
        dshs = [(["web"], {**given, "INTERCEPT": "0"}), (["web", "--no-open"], given), (["web"], {**given, "SSH_TTY": "/dev/x"}),
                (["web"], {**given, "HOSTS": "localhost"}), (["web", "--public-url=https://x.example/"], {**given, "HOSTS": "127.0.0.1"}),
                (["web"], {**given, **self.relay_terminal(), "CMUX_SURFACE_ID": ""})]
        for (argv, env), seen in zip(ours + dshs, self.launch_all(ours + dshs)):
            with self.subTest(argv=argv, env=env):
                taken = (argv, env) in ours
                self.assertEqual(seen["argv"][-1] == "--no-open", taken or "--no-open" in argv)
                self.assertEqual(seen["env"].get("C11_DSH_OPEN_WEB"), "1" if taken else None)
        self.assertFalse((self.tmp / "c11.log.opened").exists(), "asking opened something")
        self.assertNotIn("browser open", (self.tmp / "c11.log").read_text())

    def relay_terminal(self) -> dict:
        """What c11 gives a terminal on another machine: a c11 that goes through the link, and no socket."""
        relay = self.home / ".local/share/c11/relay/c11/bin"
        relay.mkdir(parents=True, exist_ok=True)
        executable(relay / "c11", '#!/bin/sh\necho "relay $@" >> "$C11_LOG"\ncase "$*" in *--stdin*) echo "pid=$C11_AGENT_INTERACTIVE_PID $(cat)" >> "$C11_LOG";; esac\nexit 1\n')
        executable(relay / "dsh", f"#!/bin/sh\n# c11 dsh wrapper: relay entry\nexec '{self.bundle}/dsh' \"$@\"\n")
        sentinel = self.home / "no-socket"
        sentinel.touch()
        return {"C11_RELAY_BIN": str(relay), "HC_TERMINAL_ID": "t7", "C11_PANEL_ID": PANEL, "CMUX_SOCKET_PATH": str(sentinel),
                "C11_SOCKET_PATH": str(sentinel), "PATH": f"{relay}:{self.path}"}

    def test_a_terminal_on_another_machine_gets_the_prompt_through_the_relay(self) -> None:
        relay = self.relay_terminal()
        # The link is down here (that c11 exits 1), and dsh still starts with the prompt.
        seen = self.launch("web", "--port", "0", REAL_ENDED="1", **relay)
        self.assertEqual(seen["argv"][1], "--patch")
        self.assertEqual(seen["env"]["C11_DSH_RELAY"], "1")
        self.assertEqual(seen["env"]["C11_AGENT_HOOK_CLI"], f"{relay['C11_RELAY_BIN']}/c11")
        self.assertEqual(seen["env"]["C11_DSH_STORAGE_ROOT"], str(self.storage / seen["env"]["C11_DSH_NEW_SESSION"]))
        self.assertNotIn("mailbox-native.mjs", seen["files"], "the mail stream does not cross the link")
        calls = [line for line in (self.tmp / "c11.log").read_text().splitlines() if not line.startswith("pid=")]
        self.assertEqual(calls, ["relay agent-event append --stdin"])
        # Any mark missing, or a folder that is not c11's: not a relay terminal, and that c11 is never run.
        elsewhere = self.tmp / "elsewhere"
        shutil.copytree(relay["C11_RELAY_BIN"], elsewhere)
        for change in ({"HC_TERMINAL_ID": "x7"}, {"C11_PANEL_ID": "panel"}, {"C11_RELAY_BIN": str(elsewhere)}):
            (self.tmp / "c11.log").write_text("")
            self.assertNotIn("C11_DSH_RELAY", self.launch("web", **{**relay, **change})["env"], change)
            self.assertNotIn("relay ", (self.tmp / "c11.log").read_text(), change)
        # A local panel never reads as one, whatever it inherited.
        self.assertNotIn("C11_DSH_RELAY", self.launch("web", C11_DSH_RELAY="1")["env"])

    def test_everything_else_runs_unchanged(self) -> None:
        cases = [
            (["headless", "say hi"], {}), (["web", "--help"], {}), (["web", "--dump-config"], {}), (["--version"], {}),
            (["plugin", "--profile", "web", "add", "x"], {}), (["--profile", "tui"], {}), ([], {}),
            (["web"], {"C11_DSH_HOOKS_DISABLED": "1"}), (["web"], {"C11_DSH_OWNER_PID": "123"}),
            (["web"], {"CMUX_SURFACE_ID": ""}),
        ]
        for (argv, env), seen in zip(cases, self.launch_all(cases)):
            with self.subTest(argv=argv, env=env):
                self.assertEqual(seen["argv"], argv)
                self.assertTrue(seen["stderr_tty"])
                self.assertNotIn("C11_AGENT_INTERACTIVE_PID", seen["env"])
        self.assertFalse(self.runs.exists())

    def test_a_server_on_its_own_port_gets_a_folder_that_follows_its_session(self) -> None:
        env = self.launch("web", "--port", "0")["env"]
        session = env["C11_DSH_NEW_SESSION"]
        self.assertRegex(session, r"^session-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$")
        self.assertEqual(env["C11_DSH_STORAGE_ROOT"], str(self.storage / session))
        self.assertEqual((self.storage / session).stat().st_mode & 0o777, 0o700)
        # dsh stored the session and the plugin said where; the panel closed; the session is resumed.
        stored = self.tmp / "dsh home [1]" / "sessions" / "--work--" / session
        stored.mkdir(parents=True)
        (self.storage / session / ".c11-session").write_text(str(stored))
        resumed = self.launch("web", "--port=0", C11_DSH_SESSION=session)["env"]
        self.assertEqual(resumed["C11_DSH_STORAGE_ROOT"], env["C11_DSH_STORAGE_ROOT"])
        self.assertNotIn("C11_DSH_NEW_SESSION", resumed)

    def test_only_folders_nothing_can_reach_are_cleared(self) -> None:
        gone = subprocess.Popen(["/usr/bin/true"])
        gone.wait()
        sessions = self.tmp / "dsh home [1]" / "sessions" / "--work--"
        sessions.mkdir(parents=True)
        def folder(digit: str, owner: int, stored: Path | None) -> str:
            name = f"session-{digit * 8}-0000-4000-8000-000000000000"
            path = self.storage / name
            path.mkdir(parents=True)
            (path / ".c11-owner").write_text(f"{owner}\n")
            if stored is not None:
                (path / ".c11-session").write_text(str(stored / name))
            return name
        kept = {folder("1", gone.pid, sessions), folder("2", os.getpid(), None), folder("3", gone.pid, Path("/no/such/disk/sessions/--w--"))}
        (sessions / f"session-{'1' * 8}-0000-4000-8000-000000000000").mkdir()
        cleared = {folder("4", gone.pid, None), folder("5", gone.pid, sessions)}
        outside = self.tmp / "outside"
        outside.mkdir()
        (outside / ".c11-owner").write_text(f"{gone.pid}\n")
        link = self.storage / f"session-{'6' * 8}-0000-4000-8000-000000000000"
        link.symlink_to(outside)
        (self.storage / "notes").mkdir()
        new = self.launch("web", "--port", "0")["env"]["C11_DSH_NEW_SESSION"]
        self.assertEqual({p.name for p in self.storage.iterdir()}, kept | {new, link.name, "notes"})
        self.assertTrue(outside.exists())
        self.assertTrue(cleared)

    def test_a_session_open_in_another_dsh_keeps_its_folder_to_itself(self) -> None:
        session = "session-11111111-0000-4000-8000-000000000000"
        (self.storage / session).mkdir(parents=True)
        (self.storage / session / ".c11-owner").write_text(f"{os.getpid()}\n")
        env = self.launch("web", "--port", "0", C11_DSH_SESSION=session)["env"]
        self.assertEqual(env["C11_DSH_STORAGE_ROOT"], str(self.storage / env["C11_DSH_NEW_SESSION"]))
        self.assertEqual((self.storage / session / ".c11-owner").read_text(), f"{os.getpid()}\n")

    def test_c11_is_told_when_the_session_is_gone(self) -> None:
        log = self.tmp / "c11.log"
        for argv, env in ((["web", "--port", "0"], {}), (["web"], {"C11_DSH_CONSOLE_DISABLED": "1"})):
            log.unlink(missing_ok=True)
            before = int(time.time())
            self.launch(*argv, REAL_ENDED="1", **env)
            line = next(line for line in log.read_text().splitlines() if line.startswith("pid="))
            self.assertTrue(line.startswith("pid= {"), "a process that is gone was named")
            event = json.loads(line[len("pid= "):])
            self.assertEqual((event["kind"], event["x"]), ("agent.session.ended", 1))
            self.assertLessEqual(before, event["emitted_at_ms"] // 1000)
        # Resumed by another dsh before the watcher looked: the session is not over.
        log.unlink()
        self.launch("web", "--port", "0", REAL_ENDED="1", REAL_OWNER="1")
        self.assertNotIn("agent-event", log.read_text())

    def test_a_second_c11_on_the_path_is_skipped(self) -> None:
        other = self.tmp / "other"
        shutil.copytree(self.bundle, other)
        path = f"{self.bundle}:{other}:{self.real}:{self.system}"
        self.assertEqual(self.launch("web", PATH=path)["argv"][1], "--patch")
        self.assertEqual(self.launch("web", PATH=path, C11_DSH_HOOKS_DISABLED="1")["argv"], ["web"])

    def on_terminal(self, argv: list[str], *, foreground: bool, env: dict) -> tuple[subprocess.Popen, int]:
        """Starts argv in a session whose controlling terminal is a new pty."""
        master, slave = pty.openpty()
        def attach() -> None:
            os.setsid()
            fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
            if not foreground:
                # The terminal's foreground group stays this one; the program runs in another.
                child = os.fork()
                if child:
                    try:
                        os.setpgid(child, child)
                    except OSError:
                        pass  # the child got there first, and is already running the program
                    os._exit(os.waitstatus_to_exitcode(os.waitpid(child, 0)[1]))
                os.setpgid(0, 0)
        proc = subprocess.Popen(argv, env=env, cwd=self.home, stdin=slave, stdout=slave, stderr=slave, preexec_fn=attach)
        os.close(slave)
        self.addCleanup(lambda: proc.poll() is None and proc.kill())
        return proc, master

    def test_a_background_start_never_takes_the_keyboard(self) -> None:
        log = self.tmp / "job.json"
        env = {
            "PATH": self.path, "HOME": str(self.home),
            "REAL_LOG": str(log), "C11_LOG": str(self.tmp / "c11.log"), "CMUX_SURFACE_ID": PANEL, "CMUX_SOCKET_PATH": str(self.tmp / "s"),
        }
        for foreground in (True, False):
            proc, master = self.on_terminal([str(self.bundle / "dsh"), "web"], foreground=foreground, env=env)
            def drain() -> None:  # a program cannot end while its terminal holds unread output
                try:
                    while os.read(master, 4096):
                        pass
                except OSError:
                    pass
            reader = threading.Thread(target=drain)
            reader.start()
            self.assertEqual(proc.wait(timeout=20), 3)
            reader.join(timeout=5)
            os.close(master)
            self.assertEqual("--patch" in json.loads(log.read_text())["argv"], foreground)

    def test_closing_the_panel_lets_dsh_finish(self) -> None:
        node = shutil.which("node")
        self.assertIsNotNone(node, "node is required")
        for hangups in (0, 2):  # the terminal just goes away; or c11 hangs up twice as well
            result = self.tmp / f"end-{hangups}"
            proc, master = self.on_terminal([node, str(ROOT / "tests/fixtures/dsh-host.mjs"), str(self.bundle / "dsh-c11.mjs"), str(result)],
                                            foreground=True, env={"PATH": "/usr/bin:/bin", "HOME": str(self.home)})
            screen = b""
            while "›".encode() not in screen:
                screen += os.read(master, 4096)
            os.close(master)
            for _ in range(hangups):
                proc.send_signal(signal.SIGHUP)
                time.sleep(0.1)
            if not hangups and sys.platform != "darwin":
                proc.send_signal(signal.SIGHUP)
            self.assertEqual(proc.wait(timeout=20), 0)
            self.assertEqual(result.read_text(), "flushed")

    def test_a_server_on_a_fixed_port_keeps_the_shared_folder(self) -> None:
        for argv in (["web"], ["web", "--port", "3080"]):
            env = self.launch(*argv, C11_DSH_STORAGE_ROOT="/stale")["env"]
            self.assertNotIn("C11_DSH_STORAGE_ROOT", env)
            self.assertNotIn("C11_DSH_NEW_SESSION", env)
        self.assertEqual(list(self.storage.iterdir()), [])

    def test_a_session_id_never_becomes_a_path(self) -> None:
        env = self.launch("web", "--port", "0", C11_DSH_SESSION="session-../../escape")["env"]
        self.assertEqual([str(p) for p in self.storage.iterdir()], [env["C11_DSH_STORAGE_ROOT"]])
        self.assertEqual(env["C11_DSH_STORAGE_ROOT"], str(self.storage / env["C11_DSH_NEW_SESSION"]))
        self.assertFalse((self.runs.parent / "escape").exists())

    def test_another_program_named_dsh_is_left_alone(self) -> None:
        executable(self.real / "dsh", REAL.format(marker="a distributed shell"))
        self.assertEqual(self.launch("web", "uptime")["argv"], ["web", "uptime"])

    def test_a_c11_that_does_not_answer_costs_neither_the_brief_nor_the_token(self) -> None:
        notice = "c11 is not answering"
        env = {"C11_AGENT_PROMPT": "do the thing"}
        slow = self.launch("web", C11_DELAY="1.5", **env)
        self.assertNotIn(notice, slow["screen"], "a busy c11 is not a missing one")
        self.assertIn("--patch", slow["argv"])
        for seen in self.launch_all([(["web"], {**env, **gone}) for gone in ({"C11_EXIT": "1"}, {"CMUX_SOCKET_PATH": "/nonexistent"})]):
            self.assertEqual(seen["screen"].count(notice), 1)
            self.assertEqual((seen["argv"][1], seen["env"]["C11_AGENT_PROMPT"]), ("--patch", "do the thing"))

    def test_plain_dsh_is_announced_with_the_unsent_brief_and_no_token(self) -> None:
        (self.bundle / "dsh-c11.mjs").unlink()
        seen = self.launch("web", "--port", "0", C11_AGENT_PROMPT="do the thing")
        self.assertEqual(seen["argv"], ["web", "--port", "0"])
        self.assertIn("this is plain dsh", seen["screen"])
        self.assertIn("NOT sent: do the thing", seen["screen"])
        self.assertIn("http://127.0.0.1:3080/?token=[withheld]&x=1", seen["screen"])
        self.assertIn("err ?token=[withheld]", seen["screen"])
        self.assertNotIn("SECRET", seen["screen"])
        self.assertNotIn("NOT sent", self.launch("web")["screen"])
        self.assertEqual(list(self.runs.iterdir()), [])

    def test_the_operators_permission_mode_beats_c11s(self) -> None:
        ours = {"C11_DSH_PERMISSION_MODE": "danger-full-access"}
        cases = [({**ours}, "danger-full-access"), ({**ours, "DSH_PERMISSION_MODE": "ask"}, "ask"), ({**ours, "DSH_PERMISSION_MODE": ""}, ""),
                 ({**ours, "C11_DSH_HOOKS_DISABLED": "1"}, "danger-full-access"), ({}, None)]
        for (env, mode), seen in zip(cases, self.launch_all([(["web"], env) for env, _ in cases])):
            with self.subTest(env=env):
                self.assertEqual(seen["env"].get("DSH_PERMISSION_MODE"), mode)
                self.assertNotIn("C11_DSH_PERMISSION_MODE", seen["env"])

    def test_a_start_that_fails_before_the_prompt_shows_why(self) -> None:
        seen = self.launch("web")
        self.assertFalse(seen["stderr_tty"])
        self.assertIn("boot failed: no such profile", seen["screen"])
        self.assertEqual(list(self.runs.iterdir()), [])
        self.assertNotIn("boot failed", self.launch("web", REAL_CLOSED="1")["screen"])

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
