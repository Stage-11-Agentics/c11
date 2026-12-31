#!/usr/bin/env python3
"""
Regression tests for Resources/bin/claude wrapper hook injection.
"""

from __future__ import annotations
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import socket_guard

socket_guard.install()

import json
import os
import pty
import shutil
import socket
import subprocess
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SOURCE_WRAPPER = ROOT / "Resources" / "bin" / "claude"


def make_executable(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    path.chmod(0o755)


def read_lines(path: Path) -> list[str]:
    if not path.exists():
        return []
    return [line.rstrip("\n") for line in path.read_text(encoding="utf-8").splitlines()]


def parse_settings_arg(argv: list[str]) -> dict:
    if "--settings" not in argv:
        return {}
    index = argv.index("--settings")
    if index + 1 >= len(argv):
        return {}
    return json.loads(argv[index + 1])


def run_wrapper(*, socket_state: str, argv: list[str], in_c11: bool = True, writable_tmpdir: bool = True,
                interactive: bool = False, native_disabled: bool = False, native_enabled: bool = False,
                persistent: bool = False,
                overrides: dict[str, str] | None = None,
                plant: bool = False, observed: dict | None = None) -> tuple[int, list[str], list[str], str, str]:
    with tempfile.TemporaryDirectory(prefix="cmux-claude-wrapper-test-") as td:
        tmp = Path(td)
        home = tmp / "home"
        home.mkdir()
        wrapper_dir = tmp / "wrapper-bin"
        real_dir = tmp / "real-bin"
        wrapper_dir.mkdir(parents=True, exist_ok=True)
        real_dir.mkdir(parents=True, exist_ok=True)

        wrapper = wrapper_dir / "claude"
        shutil.copy2(SOURCE_WRAPPER, wrapper)
        wrapper.chmod(0o755)

        real_args_log = tmp / "real-args.log"
        real_claudecode_log = tmp / "real-claudecode.log"
        cmux_log = tmp / "cmux.log"
        socket_path = str(tmp / "cmux.sock")

        make_executable(
            real_dir / "claude",
            """#!/usr/bin/env bash
set -euo pipefail
: > "$FAKE_REAL_ARGS_LOG"
printf '%s\\n' "${CLAUDECODE-__UNSET__}" > "$FAKE_REAL_CLAUDECODE_LOG"
for arg in "$@"; do
  printf '%s\\n' "$arg" >> "$FAKE_REAL_ARGS_LOG"
done
printf 'parent=%s interactive=%s own=%s\\n' "${C11_AGENT_PARENT_PID-}" "${C11_AGENT_INTERACTIVE_PID-}" "$$" > "$FAKE_REAL_ENV_LOG"
""",
        )

        make_executable(
            wrapper_dir / "c11",
            """#!/usr/bin/env bash
set -euo pipefail
printf '%s timeout=%s\\n' "$*" "${CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC-__UNSET__}" >> "$FAKE_CMUX_LOG"
if [[ "${1:-}" == "--socket" ]]; then
  shift 2
fi
if [[ "${1:-}" == "ping" ]]; then
  if [[ "${FAKE_CMUX_PING_OK:-0}" == "1" ]]; then
    exit 0
  fi
  exit 1
fi
exit 0
""",
        )

        test_socket: socket.socket | None = None
        if socket_state in {"live", "stale"}:
            test_socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            test_socket.bind(socket_path)

        env = {key: value for key, value in os.environ.items() if not key.startswith(("C11_", "CMUX_", "HC_"))}
        if writable_tmpdir:
            env["TMPDIR"] = str(tmp)
        else:
            blocked = tmp / "not-a-directory"
            blocked.write_text("blocked", encoding="utf-8")
            env["TMPDIR"] = str(blocked)
        env["HOME"] = str(home)
        env["PATH"] = f"{wrapper_dir}:{real_dir}:/usr/bin:/bin"
        env.pop("CMUX_SURFACE_ID", None)
        if in_c11:
            env["CMUX_SURFACE_ID"] = "surface:test"
        env["CMUX_SOCKET_PATH"] = socket_path
        env["FAKE_REAL_ARGS_LOG"] = str(real_args_log)
        env["FAKE_REAL_CLAUDECODE_LOG"] = str(real_claudecode_log)
        env["FAKE_CMUX_LOG"] = str(cmux_log)
        env["FAKE_REAL_ENV_LOG"] = str(tmp / "real-env.log")
        env["FAKE_CMUX_PING_OK"] = "1" if socket_state == "live" else "0"
        env["CLAUDECODE"] = "nested-session-sentinel"
        env["C11_CLAUDE_NATIVE_MAIL_DISABLED"] = "1" if native_disabled else "0"
        if native_enabled:
            env["C11_CLAUDE_NATIVE_MAIL"] = "1"
        if persistent:
            env.update(C11_PANEL_ID="00000000-0000-0000-0000-000000000009", C11_SOCKET_PATH=socket_path,
                       HC_SESSION="c11-fixture", C11_HC_SESSION="c11-fixture",
                       HC_SOCKET=str(home / ".local/share/c11/run/c11-fixture.sock"),
                       C11_HC_SOCKET=str(home / ".local/share/c11/run/c11-fixture.sock"),
                       HC_TERMINAL_SOCKET=str(home / ".local/share/c11/run/c11-fixture.sock"),
                       HC_TERMINAL_ID="t9z")
        env.update(overrides or {})

        command = ["claude", *argv]
        victim = tmp / "victim-settings.json"
        if plant:
            # C11H-354: another user plants a symlink at the name the wrapper
            # used to write (`c11-claude-hooks-<its pid>.json`), pointing at a
            # file the operator owns. `exec` keeps this shell's pid for the wrapper.
            victim.write_text("original\n", encoding="utf-8")
            env["FAKE_VICTIM"] = str(victim)
            command = ["bash", "-c", 'ln -s "$FAKE_VICTIM" "$TMPDIR/c11-claude-hooks-$$.json" && exec claude "$@"',
                       "bash", *argv]

        terminal = pty.openpty() if interactive else None
        try:
            proc = subprocess.run(
                command,
                cwd=tmp,
                env=env,
                stdin=terminal[1] if terminal else subprocess.DEVNULL,
                stdout=terminal[1] if terminal else subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                check=False,
                timeout=10,
            )
        finally:
            if terminal:
                for descriptor in terminal:
                    os.close(descriptor)
            if test_socket is not None:
                test_socket.close()

        claudecode_lines = read_lines(real_claudecode_log)
        claudecode_value = claudecode_lines[0] if claudecode_lines else ""
        real_argv = read_lines(real_args_log)
        if (home / ".claude" / "settings.json").exists():
            raise AssertionError("wrapper wrote ~/.claude/settings.json")
        # Capture the actual per-launch settings payload before the isolated
        # temporary directory is removed. The wrapper now passes a file path.
        if observed is not None:
            observed["agent_env"] = dict(pair.split("=", 1) for pair in
                                         "".join(read_lines(tmp / "real-env.log")).split())
            observed["victim"] = victim.read_text(encoding="utf-8") if victim.exists() else None
            observed["planted"] = [(link.name, os.readlink(link)) for link in tmp.glob("c11-claude-hooks-*.json")
                                   if link.is_symlink()]
        if "--settings" in real_argv:
            settings_index = real_argv.index("--settings") + 1
            settings_arg = real_argv[settings_index]
            if not settings_arg.startswith("{"):
                if observed is not None:
                    path = Path(settings_arg)
                    observed["settings_path"] = settings_arg
                    observed["settings_is_symlink"] = path.is_symlink()
                    observed["settings_mode"] = path.lstat().st_mode & 0o777
                    observed["folder"] = str(path.parent)
                    observed["folder_mode"] = path.parent.lstat().st_mode & 0o777
                    observed["folder_owned"] = path.parent.lstat().st_uid == os.getuid()
                    observed["tmp"] = str(tmp)
                real_argv[settings_index] = Path(settings_arg).read_text(encoding="utf-8")
        return proc.returncode, real_argv, read_lines(cmux_log), proc.stderr.strip(), claudecode_value


def expect(condition: bool, message: str, failures: list[str]) -> None:
    if not condition:
        failures.append(message)


def test_live_socket_injects_supported_hooks(failures: list[str]) -> None:
    code, real_argv, cmux_log, stderr, claudecode = run_wrapper(socket_state="live", argv=["hello"])
    expect(code == 0, f"live socket: wrapper exited {code}: {stderr}", failures)
    expect("--settings" in real_argv, f"live socket: missing --settings in args: {real_argv}", failures)
    expect("--session-id" in real_argv, f"live socket: missing --session-id in args: {real_argv}", failures)
    expect(real_argv[-1] == "hello", f"live socket: expected original arg to pass through, got {real_argv}", failures)
    expect(any(" ping" in line for line in cmux_log), f"live socket: expected cmux ping, got {cmux_log}", failures)
    expect(
        any("timeout=0.75" in line for line in cmux_log),
        f"live socket: expected bounded ping timeout, got {cmux_log}",
        failures,
    )
    expect(claudecode == "__UNSET__", f"live socket: expected CLAUDECODE unset, got {claudecode!r}", failures)

    settings = parse_settings_arg(real_argv)
    hooks = settings.get("hooks", {})
    expected_hooks = {
        "SessionStart", "Stop", "SessionEnd", "Notification", "UserPromptSubmit", "PreToolUse", "PostToolUse",
        "StopFailure", "PermissionRequest", "SubagentStart", "SubagentStop", "PreCompact",
    }
    expect(set(hooks.keys()) == expected_hooks, f"unexpected hook keys: {sorted(hooks.keys())}, expected {sorted(expected_hooks)}", failures)
    # SessionStart runs this launch's own c11 (the one beside the wrapper), quoted, so a
    # different c11 earlier on PATH cannot add its own launch text to the note.
    session_start = hooks.get("SessionStart", [{}])[0].get("hooks", [{}])[0].get("command", "")
    expect(session_start.startswith("'/") and session_start.endswith("/wrapper-bin/c11' claude-hook session-start"),
           f"SessionStart should run the resolved c11, got {session_start!r}", failures)
    # PreToolUse should be async to avoid blocking tool execution.
    pre_tool_use_hooks = hooks.get("PreToolUse", [{}])[0].get("hooks", [{}])
    expect(
        any(h.get("async") is True for h in pre_tool_use_hooks),
        f"PreToolUse hook should have async:true, got {pre_tool_use_hooks}",
        failures,
    )
    post = hooks.get("PostToolUse", [])
    expect(len(post) == 2, f"PostToolUse must have blocking and ordinary matchers, got {post}", failures)
    blocking = next((entry for entry in post if entry.get("matcher") == "AskUserQuestion|ExitPlanMode"), {})
    ordinary = next((entry for entry in post if entry.get("matcher") != "AskUserQuestion|ExitPlanMode"), {})
    blocking_hook = blocking.get("hooks", [{}])[0]
    ordinary_hook = ordinary.get("hooks", [{}])[0]
    expect(blocking_hook.get("command") == "c11 claude-hook post-tool-use",
           "blocking PostToolUse must deliver the tool callback", failures)
    expect("async" not in blocking_hook, f"Ask/plan PostToolUse must be synchronous, got {blocking_hook}", failures)
    expect(blocking_hook.get("timeout") == 5, f"blocking PostToolUse timeout must be 5, got {blocking_hook}", failures)
    expect(ordinary.get("matcher") == "^(?!(AskUserQuestion|ExitPlanMode)$).*",
           f"ordinary PostToolUse matcher must exclude blocking tools, got {ordinary}", failures)
    expect(ordinary_hook.get("command") == "c11 claude-hook post-tool-use",
           "ordinary PostToolUse must deliver the tool callback", failures)
    expect(ordinary_hook.get("async") is True, f"ordinary PostToolUse must be async, got {ordinary_hook}", failures)
    expect(ordinary_hook.get("timeout") == 5, f"ordinary PostToolUse timeout must be 5, got {ordinary_hook}", failures)
    permission = hooks.get("PermissionRequest", [{}])[0].get("hooks", [{}])[0]
    expect(permission.get("command") == "c11 claude-hook permission-request",
           f"PermissionRequest command mismatch: {permission}", failures)
    expect(permission.get("timeout", 999) <= 1, f"PermissionRequest timeout must be <= 1, got {permission}", failures)
    expect(permission.get("async") is not True, f"PermissionRequest must not be async, got {permission}", failures)
    for forbidden in ("decision", "behavior", "allow", "deny"):
        expect(forbidden not in permission, f"PermissionRequest settings contain {forbidden}", failures)
    stop_failure = hooks.get("StopFailure", [{}])[0].get("hooks", [{}])[0]
    expect(stop_failure.get("command") == "c11 claude-hook stop-failure", f"StopFailure command mismatch: {stop_failure}", failures)
    expect(stop_failure.get("timeout") == 10, f"StopFailure timeout must be 10, got {stop_failure}", failures)
    expect("async" not in stop_failure, f"StopFailure must stay synchronous, got {stop_failure}", failures)
    for event in ("SubagentStart", "SubagentStop", "PreCompact"):
        hook = hooks.get(event, [{}])[0].get("hooks", [{}])[0]
        expect(hook.get("async") is True and hook.get("timeout") == 5, f"{event} must be async timeout 5, got {hook}", failures)
    # SessionEnd should have a short timeout (session is exiting)
    session_end_hooks = hooks.get("SessionEnd", [{}])[0].get("hooks", [{}])
    expect(
        any(h.get("timeout", 999) <= 2 for h in session_end_hooks),
        f"SessionEnd hook should have short timeout, got {session_end_hooks}",
        failures,
    )


def test_missing_socket_skips_hook_injection(failures: list[str]) -> None:
    code, real_argv, cmux_log, stderr, claudecode = run_wrapper(socket_state="missing", argv=["hello"])
    expect(code == 0, f"missing socket: wrapper exited {code}: {stderr}", failures)
    expect(real_argv == ["hello"], f"missing socket: expected passthrough args, got {real_argv}", failures)
    expect(cmux_log == [], f"missing socket: expected no cmux calls, got {cmux_log}", failures)
    expect(claudecode == "__UNSET__", f"missing socket: expected CLAUDECODE unset, got {claudecode!r}", failures)


def test_stale_socket_skips_hook_injection(failures: list[str]) -> None:
    code, real_argv, cmux_log, stderr, claudecode = run_wrapper(socket_state="stale", argv=["hello"])
    expect(code == 0, f"stale socket: wrapper exited {code}: {stderr}", failures)
    expect(real_argv == ["hello"], f"stale socket: expected passthrough args, got {real_argv}", failures)
    expect(any(" ping" in line for line in cmux_log), f"stale socket: expected cmux ping probe, got {cmux_log}", failures)
    expect(
        any("timeout=0.75" in line for line in cmux_log),
        f"stale socket: expected bounded ping timeout, got {cmux_log}",
        failures,
    )
    expect(claudecode == "__UNSET__", f"stale socket: expected CLAUDECODE unset, got {claudecode!r}", failures)


def test_outside_c11_passes_argv_through(failures: list[str]) -> None:
    code, real_argv, cmux_log, stderr, _claudecode = run_wrapper(socket_state="live", argv=["hello"], in_c11=False)
    expect(code == 0, f"outside c11: wrapper exited {code}: {stderr}", failures)
    expect(real_argv == ["hello"], f"outside c11: expected passthrough args, got {real_argv}", failures)
    expect(cmux_log == [], f"outside c11: expected no cmux calls, got {cmux_log}", failures)


def test_unwritable_tmpdir_falls_back_to_inline_json(failures: list[str]) -> None:
    code, real_argv, _cmux_log, stderr, _claudecode = run_wrapper(
        socket_state="live", argv=["hello"], writable_tmpdir=False
    )
    expect(code == 0, f"inline fallback: wrapper exited {code}: {stderr}", failures)
    expect("--settings" in real_argv, f"inline fallback: missing --settings in args: {real_argv}", failures)
    settings_arg = real_argv[real_argv.index("--settings") + 1]
    expect(settings_arg.startswith("{"), f"inline fallback: expected inline JSON, got {settings_arg[:80]}", failures)
    hooks = parse_settings_arg(real_argv).get("hooks", {})
    expect("PermissionRequest" in hooks, f"inline fallback: missing PermissionRequest in {sorted(hooks)}", failures)


def test_planted_symlink_at_the_old_name_is_never_written_through(failures: list[str]) -> None:
    observed: dict = {}
    code, real_argv, _cmux_log, stderr, _claudecode = run_wrapper(
        socket_state="live", argv=["hello"], plant=True, observed=observed
    )
    expect(code == 0, f"planted symlink: wrapper exited {code}: {stderr}", failures)
    expect(len(observed.get("planted", [])) == 1,
           f"planted symlink: the test did not plant its link: {observed}", failures)
    expect(observed.get("victim") == "original\n",
           f"planted symlink: the wrapper wrote through it into the operator's file: {observed.get('victim')!r}", failures)
    expect("settings_path" in observed, f"planted symlink: hooks not passed as a file: {real_argv}", failures)
    if "settings_path" in observed:
        expect(not observed["settings_is_symlink"], f"planted symlink: hooks path is a symlink: {observed}", failures)
        expect(observed["folder"] != observed["tmp"],
               f"planted symlink: hooks file sits directly in the shared temp folder: {observed}", failures)
        expect(observed["folder_mode"] == 0o700 and observed["folder_owned"],
               f"planted symlink: hooks folder is not private: {oct(observed['folder_mode'])}", failures)
        expect(observed["settings_mode"] & 0o077 == 0,
               f"planted symlink: hooks file is readable by others: {oct(observed['settings_mode'])}", failures)
    hooks = parse_settings_arg(real_argv).get("hooks", {})
    expect("SessionStart" in hooks, f"planted symlink: hooks lost: {sorted(hooks)}", failures)


def test_native_inbox_hook_is_interactive_only(failures: list[str]) -> None:
    def native_hooks(arguments: list[str], interactive: bool = True,
                     enabled: bool = True) -> tuple[list[dict], list[str]]:
        code, forwarded, _, stderr, _ = run_wrapper(socket_state="live", argv=arguments, interactive=interactive,
                                                    native_enabled=enabled)
        expect(code == 0, f"native hook {arguments}: {code} {stderr}", failures)
        hooks = parse_settings_arg(forwarded).get("hooks", {}).get("SessionStart", [])
        return [hook for group in hooks for hook in group["hooks"] if hook["command"] == "c11 claude-mailbox"], forwarded

    for arguments in (["hello"], ["--resume", "existing-session"],
                      ["--mcp-config", "operator.json", "--strict-mcp-config", "hello"]):
        hooks, forwarded = native_hooks(arguments)
        expect(len(hooks) == 1 and hooks[0].get("async") is True,
               f"interactive launch needs exactly one async inbox hook: {hooks}", failures)
        expect(forwarded[-len(arguments):] == arguments, "operator flags changed", failures)
        if "--resume" in arguments:
            expect("--session-id" not in forwarded, "resume was replaced by a new session", failures)
    for arguments in (["-p", "hello"], ["--print", "hello"], ["-cp", "hello"],
                      ["--bg", "hello"], ["--background", "hello"], ["mcp", "list"], ["agents"]):
        hooks, _ = native_hooks(arguments)
        expect(not hooks, f"noninteractive/passthrough launch gained inbox hook: {arguments}", failures)
    hooks, _ = native_hooks(["hello"], interactive=False)
    expect(not hooks, "piped launch gained an inbox hook", failures)
    hooks, _ = native_hooks(["hello"], enabled=False)
    expect(not hooks, "interactive launch gained the inbox bridge without C11_CLAUDE_NATIVE_MAIL=1", failures)
    code, forwarded, _, stderr, _ = run_wrapper(socket_state="live", argv=["hello"], interactive=True,
                                                native_enabled=True, native_disabled=True)
    settings = parse_settings_arg(forwarded).get("hooks", {})
    expect(code == 0 and "Stop" in settings, f"native diagnostic opt-out changed lifecycle hooks: {stderr}", failures)
    expect(not any(h["command"] == "c11 claude-mailbox" for group in settings.get("SessionStart", []) for h in group["hooks"]),
           "native diagnostic opt-out still installed the bridge", failures)


def test_waiting_mail_hook_is_for_the_panels_own_reader(failures: list[str]) -> None:
    """C11-774: one synchronous tool-mail hook on an interactive launch; none headless or with the native inbox."""
    for label, kwargs, expected in (
        ("interactive", {"interactive": True}, 1),
        ("headless", {}, 0),
        ("native inbox", {"interactive": True, "native_enabled": True}, 0),
        ("native inbox disabled", {"interactive": True, "native_enabled": True, "native_disabled": True}, 1),
        ("started inside another agent", {"interactive": True, "overrides": {"C11_AGENT_INTERACTIVE_PID": "4242"}}, 0),
    ):
        _, argv, _, stderr, _ = run_wrapper(socket_state="live", argv=["hello"], **kwargs)
        post = parse_settings_arg(argv).get("hooks", {}).get("PostToolUse", [])
        mail = [(entry.get("matcher"), hook) for entry in post for hook in entry.get("hooks", [])
                if hook.get("command", "").endswith(" claude-hook tool-mail")]
        expect(len(mail) == expected, f"{label}: expected {expected} tool-mail hooks, got {post} {stderr}", failures)
        for matcher, hook in mail:
            expect(hook["command"].startswith("'/"), f"{label}: tool-mail must run the resolved c11, got {hook}", failures)
            expect(matcher == "" and "async" not in hook, f"{label}: tool-mail must be synchronous for every tool, got {hook}", failures)


def test_offline_persistent_c11_keeps_launch_hooks(failures: list[str]) -> None:
    for socket_state in ("missing", "stale"):
        code, forwarded, _, stderr, _ = run_wrapper(socket_state=socket_state, argv=["hello"],
                                                   persistent=True, interactive=True)
        hooks = parse_settings_arg(forwarded).get("hooks", {})
        expect(code == 0 and "Stop" in hooks and "UserPromptSubmit" in hooks and
               not any(h["command"] == "c11 claude-mailbox" for g in hooks.get("SessionStart", []) for h in g["hooks"]),
               f"offline {socket_state} default: wrong hooks: {sorted(hooks)} {stderr}", failures)
        code, forwarded, _, stderr, _ = run_wrapper(socket_state=socket_state, argv=["hello"],
                                                   persistent=True, interactive=True, native_enabled=True)
        hooks = parse_settings_arg(forwarded).get("hooks", {})
        expect(code == 0 and "Stop" in hooks and "UserPromptSubmit" in hooks,
               f"offline {socket_state}: missing reporting hooks: {forwarded} {stderr}", failures)
        native = [h for group in hooks.get("SessionStart", []) for h in group["hooks"]
                  if h["command"] == "c11 claude-mailbox"]
        expect(len(native) == 1 and native[0].get("async") is True,
               f"offline {socket_state}: native bridge not installed: {native}", failures)
        expect(forwarded[-1] == "hello", f"offline {socket_state}: original arguments changed", failures)


def test_offline_exception_requires_the_owned_persistent_tuple(failures: list[str]) -> None:
    for override in [
        {"HC_SESSION": "default"}, {"C11_HC_SESSION": "c11-other"}, {"HC_SESSION": "c11-../../foreign"},
        {"HC_SOCKET": "/foreign.sock"}, {"C11_HC_SOCKET": "/foreign.sock"}, {"HC_TERMINAL_SOCKET": "/foreign.sock"},
        {"HC_TERMINAL_ID": ""}, {"HC_TERMINAL_ID": "remote/t12"}, {"HC_TERMINAL_ID": "t0"},
        {"HC_TERMINAL_ID": "t1a"}, {"C11_PANEL_ID": "invalid"},
        {"C11_CLAUDE_HOOKS_DISABLED": "1"}, {"CMUX_CLAUDE_HOOKS_DISABLED": "1"},
    ]:
        code, forwarded, _, stderr, _ = run_wrapper(socket_state="missing", argv=["hello"],
                                                   persistent=True, interactive=True, overrides=override)
        expect(code == 0 and forwarded == ["hello"],
               f"invalid offline tuple {override}: did not pass through: {forwarded} {stderr}", failures)
    # A tuple without C11_SOCKET_PATH. socket_guard gives every socket variable in a child's
    # environment one path, so an empty value set in `overrides` reaches the wrapper as the
    # fixture socket. bash runs BASH_ENV before the wrapper's first line; the case unsets it there.
    with tempfile.TemporaryDirectory(prefix="c11-claude-wrapper-unset-") as td:
        unset = Path(td) / "unset-c11-socket-path.sh"
        unset.write_text("unset C11_SOCKET_PATH\n", encoding="utf-8")
        code, forwarded, _, stderr, _ = run_wrapper(socket_state="missing", argv=["hello"], persistent=True,
                                                   interactive=True, overrides={"BASH_ENV": str(unset)})
        expect(code == 0 and forwarded == ["hello"],
               f"invalid offline tuple without C11_SOCKET_PATH: did not pass through: {forwarded} {stderr}", failures)


def test_a_run_started_under_an_agent_names_that_agent(failures: list[str]) -> None:
    """C11-586: a run that does not read its terminal, started under an interactive agent, tells its
    hooks which agent that was; an interactive launch is its own agent and names no parent."""
    def agent_env(arguments: list[str], interactive: bool, inherited: dict[str, str]) -> dict:
        seen: dict = {}
        code, _, _, stderr, _ = run_wrapper(socket_state="live", argv=arguments, interactive=interactive,
                                            overrides=inherited, observed=seen)
        expect(code == 0, f"wrapper failed for {arguments}: {stderr}", failures)
        return seen.get("agent_env", {})
    env = agent_env(["-p", "hello"], False, {"C11_AGENT_INTERACTIVE_PID": "4100"})
    expect(env.get("parent") == "4100" and env.get("interactive") == "",
           f"a print run under an agent must name it and carry no interactive marker: {env}", failures)
    env = agent_env(["hello"], True, {"C11_AGENT_INTERACTIVE_PID": "4100", "C11_AGENT_PARENT_PID": "77"})
    expect(env.get("parent") == "" and env.get("interactive") == env.get("own") != "4100",
           f"an interactive launch is its own agent: {env}", failures)
    env = agent_env(["-p", "hello"], False, {"C11_AGENT_PARENT_PID": "77"})
    expect(env.get("parent") == "77" and env.get("interactive") == "",
           f"a print run started by a print run still names the agent above both: {env}", failures)
    env = agent_env(["-p", "hello"], False, {})
    expect(env.get("parent") == "" and env.get("interactive") == "",
           f"a print run in a plain shell names no agent: {env}", failures)
    # C11-796: the first run under a seat bypasses c11's hooks, but a claude it starts does not.
    reentry = {"C11_AGENT_INTERACTIVE_PID": "4100", "C11_CLAUDE_WRAPPER_REENTRY": "1"}
    env = agent_env(["-p", "hello"], False, reentry)
    expect(env.get("parent") == "4100" and env.get("interactive") == "",
           f"a run that bypasses the hooks must still name the agent above it: {env}", failures)
    env = agent_env(["-p", "hello"], False, {"C11_AGENT_INTERACTIVE_PID": "not-a-pid"})
    expect(env.get("parent") == "", f"a marker that is not a PID names no agent: {env}", failures)


def main() -> int:
    failures: list[str] = []
    test_live_socket_injects_supported_hooks(failures)
    test_missing_socket_skips_hook_injection(failures)
    test_stale_socket_skips_hook_injection(failures)
    test_outside_c11_passes_argv_through(failures)
    test_unwritable_tmpdir_falls_back_to_inline_json(failures)
    test_planted_symlink_at_the_old_name_is_never_written_through(failures)
    test_native_inbox_hook_is_interactive_only(failures)
    test_waiting_mail_hook_is_for_the_panels_own_reader(failures)
    test_offline_persistent_c11_keeps_launch_hooks(failures)
    test_offline_exception_requires_the_owned_persistent_tuple(failures)
    test_a_run_started_under_an_agent_names_that_agent(failures)

    if failures:
        print("FAIL: claude wrapper regression checks failed")
        for failure in failures:
            print(f"- {failure}")
        return 1

    print("PASS: claude wrapper hooks handle missing/stale sockets and inject only supported hooks")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
