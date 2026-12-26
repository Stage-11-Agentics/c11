#!/usr/bin/env python3
"""Executable backstop acceptance: real git history, slot contention and gate subprocesses."""
import contextlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().with_name("c11-main-backstop.py")
spec = importlib.util.spec_from_file_location("backstop", SCRIPT)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
SHA = "a" * 40


def executable(path, body):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body)
    path.chmod(0o755)
    return path


class Acceptance(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / "state").mkdir()
        if not Path(m.poller.DEVELOPER_DIR).is_dir() and Path("/usr/bin/xcode-select").exists():
            # On a Mac without the pinned Xcode, /usr/bin/python3 needs a DEVELOPER_DIR
            # that exists. Linux has no xcode-select and ignores DEVELOPER_DIR.
            selected = subprocess.run(["/usr/bin/xcode-select", "-p"], text=True, capture_output=True).stdout.strip()
            if selected:
                developer = patch.object(m.poller, "DEVELOPER_DIR", selected)
                developer.start()
                self.addCleanup(developer.stop)

    def test_main_history_coalesces_and_refuses_rewrites(self):
        def g(repo, *args):
            return subprocess.run(["/usr/bin/git", "-C", str(repo), *args], check=True,
                                  text=True, capture_output=True).stdout.strip()
        remotes = {}
        for name, url in (("parent", m.poller.PARENT_URL), ("ghostty", m.poller.GHOSTTY_URL),
                          ("bonsplit", m.poller.BONSPLIT_URL)):
            repo = self.root / name
            repo.mkdir()
            g(repo, "init", "-b", "main")
            g(repo, "config", "user.name", "Fixture")
            g(repo, "config", "user.email", "fixture@example.invalid")
            (repo / "content").write_text(name)
            g(repo, "add", ".")
            g(repo, "commit", "-m", "initial")
            remotes[url] = repo
        parent = remotes[m.poller.PARENT_URL]
        for name, url in m.poller.GITLINKS:
            g(parent, "update-index", "--add", "--cacheinfo", "160000," + g(remotes[url], "rev-parse", "HEAD") + "," + name)
        g(parent, "commit", "-m", "submodules")
        expected = g(parent, "rev-parse", "HEAD")
        calls = []
        def transport(repo, *args):
            m.poller.assert_git_args(args)
            calls.append(args)
            translated = [str(remotes[a]) if a in remotes else a for a in args]
            out = subprocess.run(["/usr/bin/git", *translated], cwd=repo, check=True,
                                 text=True, capture_output=True).stdout.strip()
            if args[0] == "clone":
                g(Path(args[-1]), "remote", "set-url", "origin", m.poller.PARENT_URL)
            return out
        with patch.object(m, "git", transport), patch.object(m.poller, "link_ghosttykit", return_value="ok"):
            _, first = m.prepare(self.root)
            self.assertEqual(first, expected)
            for step in ("second", "third"):
                (parent / "content").write_text(step)
                g(parent, "add", "content")
                g(parent, "commit", "-m", step)
            _, latest = m.prepare(self.root)
            self.assertEqual(latest, g(parent, "rev-parse", "HEAD"))
            self.assertNotEqual(first, latest)
            g(parent, "reset", "--hard", first)
            with self.assertRaisesRegex(RuntimeError, "rewound"):
                m.prepare(self.root)
        self.assertFalse(any("refs/pull" in str(a) for a in calls))

    def test_only_pinned_repositories_are_fetched(self):
        with self.assertRaises(m.poller.OriginRefused):
            m.git(None, "fetch", "https://example.invalid/fork.git", SHA)

    def test_child_revalidates_after_preparation(self):
        attempt = self.root / "changed"
        attempt.mkdir()
        with patch.dict(os.environ, {"C11_ATLAS_BUILD_SLOT": "3"}), \
             patch.object(m, "guest_running", return_value=False), \
             patch.object(m, "prepare", return_value=(self.root, SHA)), \
             patch.object(m, "remote_tip", return_value="b" * 40), \
             patch.object(m, "gate", return_value=("success", [])) as gate:
            m.child(self.root, attempt)
        self.assertEqual(m.read(attempt / "result.json")["state"], "deferred")
        gate.assert_not_called()

    def test_the_pr_gates_slot_is_never_used(self):
        with patch.dict(os.environ, {"C11_ATLAS_BUILD_SLOT": "1"}), self.assertRaisesRegex(RuntimeError, "fleet lane"):
            m.child(self.root, self.root)

    def gate_fixture(self, exit_code=0, count=3):
        repo = self.root / "repo"
        repo.mkdir(exist_ok=True)
        (repo / "scripts").mkdir(exist_ok=True)
        (repo / "scripts/host-test-quarantine.tsv").write_text("")
        executable(repo / "scripts/with-build-lock.sh", '#!/bin/sh\nexec "$@"\n')
        executable(repo / "scripts/test-unit-local.sh", '''#!/usr/bin/env python3
import json, os, pathlib, sys
p = pathlib.Path(sys.argv[sys.argv.index('-resultBundlePath') + 1])
p.mkdir()
(p/'argv.json').write_text(json.dumps(sys.argv[1:]))
(p/'summary.json').write_text(json.dumps({'result': 'Passed', 'totalTestCount': COUNT, 'skippedTests': 0, 'failedTests': 0}))
'''.replace("COUNT", str(count)))
        fake = executable(repo / "xcodebuild", '#!/bin/sh\necho "argv: $*"\nexit ' + str(exit_code) + '\n')
        for name in ("test_cli_ssh_shell_bootstrap.py", "test_cli_focus_history.py", "test_cli_window_scope.py",
                     "test_cli_activity_analysis.py", "test_mailbox_body_cli.py"):
            executable(repo / "tests" / name, "#!/usr/bin/env python3\n")
        executable(repo / "tests_v2/test_send_raw_and_flags.py", "#!/usr/bin/env python3\n")
        executable(repo / "tests/test_shell_git_watchers.sh", "#!/bin/sh\nexit 0\n")
        return repo, fake

    def test_gate_runs_all_stages_and_classifies_real_exit_and_zero_tests(self):
        for label, code, count, expected in (("green", 0, 3, "success"), ("build-red", 65, 3, "failure"),
                                              ("zero-tests", 0, 0, "failure")):
            repo, fake = self.gate_fixture(code, count)
            attempt = self.root / label
            attempt.mkdir()
            with patch.dict(os.environ, {"C11_ATLAS_BUILD_SLOT": "3", "C11_BUILD_LOCK_DIR": str(self.root / "lock")}), \
                 patch.object(m, "git", return_value=SHA), patch.object(m.poller, "XCODEBUILD", str(fake)), \
                 patch.object(m.poller, "xcresult_summary", side_effect=lambda p: m.read(p / "summary.json")):
                state, stages = m.gate(self.root, repo, SHA, attempt)
            self.assertEqual(state, expected)
            if label == "green":
                self.assertEqual(len(stages), 10)
                self.assertEqual({r["stage"] for r in stages if r["summary"]}, {"logic", "host"})
                # Every stage that compiles is capped at half the build host's cores.
                self.assertIn(" -jobs 12 ", (attempt / "app.log").read_text())
                for stage in ("logic", "host"):
                    argv = m.read(attempt / (stage + ".xcresult") / "argv.json")
                    self.assertEqual(argv[argv.index("-jobs") + 1], "12", stage)

    def gate_env(self):
        return patch.dict(os.environ, {"C11_ATLAS_BUILD_SLOT": "3", "C11_BUILD_LOCK_DIR": str(self.root / "lock")})

    def test_quick_link_or_codesign_failure_rebuilds_once_from_a_clean_cache(self):
        for label, failures, log, expected, builds in (
                ("link-heals", 1, "Undefined symbols for architecture arm64:", "success", 2),
                ("codesign-twice", 2, "The following build commands failed:\n\tCodeSign /x/c11Tests.xctest (in target 'c11Tests')\n(1 failure)", "failure", 2),
                ("ordinary-failure", 2, "error: cannot find 'x' in scope", "failure", 1)):
            repo, _ = self.gate_fixture()
            counter = self.root / (label + ".count")
            fake = executable(repo / ("xcodebuild-" + label), """#!/usr/bin/env python3
import pathlib, sys
c = pathlib.Path(%r)
n = int(c.read_text()) + 1 if c.exists() else 1
c.write_text(str(n))
if n <= %d:
    print(%r)
    sys.exit(65)
""" % (str(counter), failures, log))
            attempt = self.root / label
            attempt.mkdir()
            key = m.poller.dependency_key(["", ""], [SHA, SHA])
            stale = self.root / "cache" / ("DerivedData-" + key) / "Build" / "stale.o"
            stale.parent.mkdir(parents=True, exist_ok=True)
            stale.write_text("old")
            with self.gate_env(), patch.object(m, "git", return_value=SHA), patch.object(m.poller, "XCODEBUILD", str(fake)), \
                 patch.object(m.poller, "xcresult_summary", side_effect=lambda p: m.read(p / "summary.json")):
                state, _ = m.gate(self.root, repo, SHA, attempt)
            self.assertEqual(state, expected, label)
            self.assertEqual(int(counter.read_text()), builds, label)
            events = [json.loads(line) for line in (self.root / "state/events.jsonl").read_text().splitlines()]
            wiped = [e for e in events if e["event"] == "stale-cache" and e.get("deps") == key]
            self.assertEqual(stale.exists(), builds == 1, label)
            self.assertEqual(bool(wiped), builds == 2, label)
            stale.parent.mkdir(parents=True, exist_ok=True)
            (self.root / "state/events.jsonl").unlink()

    def test_quick_link_failure_in_the_logic_stage_reruns_with_a_new_bundle(self):
        repo, fake = self.gate_fixture()
        counter = self.root / "logic.count"
        # Like xcodebuild: writes its bundle even when the link fails, refuses an existing one.
        executable(repo / "scripts/test-unit-local.sh", """#!/usr/bin/env python3
import json, os, pathlib, sys
p = pathlib.Path(sys.argv[sys.argv.index('-resultBundlePath') + 1])
p.mkdir()
c = pathlib.Path(%r)
if os.environ.get('C11_TEST_SCHEME') == 'c11-logic':
    n = int(c.read_text()) + 1 if c.exists() else 1
    c.write_text(str(n))
    if n == 1:
        print('ld: symbol(s) not found for architecture arm64')
        sys.exit(65)
(p/'summary.json').write_text(json.dumps({'result': 'Passed', 'totalTestCount': 3, 'skippedTests': 0, 'failedTests': 0}))
""" % str(counter))
        attempt = self.root / "logic-stale"
        attempt.mkdir()
        with self.gate_env(), patch.object(m, "git", return_value=SHA), patch.object(m.poller, "XCODEBUILD", str(fake)), \
             patch.object(m.poller, "xcresult_summary", side_effect=lambda p: m.read(p / "summary.json")):
            state, stages = m.gate(self.root, repo, SHA, attempt)
        self.assertEqual(state, "success", stages)
        self.assertEqual(int(counter.read_text()), 2)
        self.assertTrue((attempt / "logic-2.xcresult").is_dir())

    def test_unreadable_result_retries_once_then_errors_never_failure(self):
        for label, failures, expected in (("reads-on-retry", 1, "success"), ("stays-unreadable", 2, "error")):
            repo, fake = self.gate_fixture()
            attempt = self.root / label
            attempt.mkdir()
            calls = []
            def summary(path):
                calls.append(path)
                if len(calls) <= failures:
                    raise subprocess.TimeoutExpired("xcresulttool", 120)
                return m.read(path / "summary.json")
            with self.gate_env(), patch.object(m, "git", return_value=SHA), patch.object(m.poller, "XCODEBUILD", str(fake)), \
                 patch.object(m.poller, "SUMMARY_RETRY_S", 0), patch.object(m.poller, "xcresult_summary", side_effect=summary):
                state, stages = m.gate(self.root, repo, SHA, attempt)
            self.assertEqual(state, expected, label)
            self.assertEqual(len(calls), 2 if failures == 2 else 3, label)
            if expected == "error":
                self.assertIn("timed out after 120s", stages[-1]["unreadable"])
                with patch.object(m, "api") as api:
                    m.post({"sha": SHA, "state": state, "stages": stages, "seconds": 104})
                description = [arg for arg in api.call_args[0] if arg.startswith("description=")][0]
                self.assertTrue(description.startswith("description=result unreadable: xcresulttool timed out after 120s"),
                                description)
                self.assertLessEqual(len(description) - len("description="), 140)

    def cycle_fixture(self):
        slots = self.root / "slots"
        env = m.poller.build_env()
        env.update(C11_ATLAS_SLOTS_DIR=str(slots), C11_ATLAS_LOAD_LIMIT="9999", C11_ATLAS_SLOT_POLL_SECONDS="0.1",
                   C11_ATLAS_ADMISSION_LOG=str(self.root / "admission.jsonl"),
                   C11_BUILD_HOST_RESERVE=str(self.root / "no-tool"))
        self.fixture_env = env
        driver = self.root / "child.py"
        driver.write_text('''import importlib.util, pathlib, sys, time
s=importlib.util.spec_from_file_location('b', SCRIPT)
m=importlib.util.module_from_spec(s); s.loader.exec_module(m)
m.guest_running=lambda: False
m.prepare=lambda root: (root, 'a'*40)
m.remote_tip=lambda: 'a'*40
def gate(root, repo, sha, attempt):
    (root/'started').write_text('yes')
    time.sleep(float((root/'duration').read_text()))
    return 'success', []
m.gate=gate
sys.exit(m.main())
'''.replace("SCRIPT", repr(str(SCRIPT))))
        (self.root / "duration").write_text("0")
        real_popen = subprocess.Popen
        def popen(argv, **kwargs):
            argv = list(argv)
            if len(argv) > 2 and argv[1] == str(m.SLOTS):
                # Raises when the script is named another way: the real gate must never start from a test.
                argv[argv.index(str(SCRIPT))] = str(driver)
            return real_popen(argv, **kwargs)
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(patch.object(m, "SLOTS", SCRIPT.with_name("atlas_build_slots.py")))
        stack.enter_context(patch.object(m.poller, "build_env", side_effect=lambda: dict(env)))
        stack.enter_context(patch.object(m, "guest_running", return_value=False))
        stack.enter_context(patch.object(m, "remote_tip", return_value=SHA))
        stack.enter_context(patch.object(m.subprocess, "Popen", side_effect=popen))
        return slots

    def test_slot_contention_and_dry_run_no_posts(self):
        import fcntl
        slots = self.cycle_fixture()
        slots.mkdir()
        # The PR gate holding slot 1 is nothing to wait for; a full fleet is.
        with contextlib.ExitStack() as stack:
            gate = stack.enter_context((slots / "slot-1.lock").open("a+"))
            fcntl.flock(gate, fcntl.LOCK_EX)
            with patch.object(m, "post") as post, patch.object(m, "LANE_WAIT", 3):
                self.assertEqual(m.cycle(self.root), "success")
                post.assert_not_called()
        (self.root / "started").unlink()
        with contextlib.ExitStack() as stack:
            for lane in m.LANES:
                fcntl.flock(stack.enter_context((slots / ("slot-%s.lock" % lane)).open("a+")), fcntl.LOCK_EX)
            with patch.object(m, "LANE_WAIT", 0):
                self.assertEqual(m.cycle(self.root, force=True), "deferred")
            self.assertFalse((self.root / "started").exists())

    def test_another_projects_hold_defers_it_and_says_so(self):
        self.cycle_fixture()
        stub = self.root / "reserve"
        stub.mkdir()
        hold = stub / "hold.json"
        hold.write_text(json.dumps({"project": "neighbour", "until": time.time() + 600}))
        self.fixture_env.update(RESERVE_STUB=str(stub), C11_RESERVE_POLL_SECONDS="0.1",
                                C11_BUILD_HOST_RESERVE=str(SCRIPT.parents[1] / "tests/fixtures/reserve_tool.py"))
        with patch.object(m, "LANE_WAIT", 1):
            self.assertEqual(m.cycle(self.root), "deferred")
        self.assertFalse((self.root / "started").exists())
        rows = [json.loads(line) for line in (self.root / "state/events.jsonl").read_text().splitlines()]
        wait, = [row for row in rows if row["event"] == "reserve-wait"]
        deferred = rows[-1]
        self.assertEqual((wait["event"], wait["job"], wait["holder"], wait["outcome"]),
                         ("reserve-wait", "main-backstop", "neighbour", "gave-up"))
        self.assertIn("neighbour holds it", deferred["reason"])
        hold.unlink()
        self.assertEqual(m.cycle(self.root), "success")

    def board(self, *results, rows=(), fail=(), shown="", clock=None):
        """Report each result in turn, then keep delivering; returns every lattice call made."""
        calls = []

        def lattice(*args):
            calls.append(args)
            if len(calls) in fail:
                raise RuntimeError("board unreachable")
            return {"list": list(rows), "show": {"events": shown}}.get(args[0], {"short_id": "C11-9"})

        now = [1_000_000.0]
        with patch.object(m, "lattice", side_effect=lattice), patch.object(m.time, "time", side_effect=lambda: now[0]):
            for result in results:
                m.queue_report(self.root, result)
                m.deliver_reports(self.root)
            for step in clock or ():
                now[0] += step
                m.deliver_reports(self.root)
        return calls

    def red(self, sha=SHA):
        return {"sha": sha, "state": "failure", "seconds": 300, "stages": [
            {"stage": "app", "state": "success", "exit": 0, "seconds": 60},
            {"stage": "logic", "state": "failure", "exit": 65, "seconds": 90,
             "summary": {"testFailures": [{"testIdentifierString": "AlphaTests/testOne()"}]}}]}

    def green(self, sha):
        return {"sha": sha, "state": "success", "seconds": 300, "stages": []}

    OPEN = ({"short_id": "C11-1", "status": "done"}, {"short_id": "C11-9", "status": "backlog"})

    def test_a_red_main_opens_one_ticket_naming_the_failing_test(self):
        calls = self.board(self.red(), self.red())
        self.assertEqual([call[0] for call in calls], ["list", "create"])  # the same tip is told once
        self.assertIn(m.RED_TAG, calls[1])
        text = calls[1][calls[1].index("--description") + 1]
        self.assertIn("AlphaTests/testOne()", text)
        self.assertNotIn("- app", text)

    def test_later_reds_and_the_first_green_go_to_the_open_ticket(self):
        calls = self.board(self.red(), self.red("b" * 40), self.green("c" * 40), self.green("d" * 40), rows=self.OPEN)
        self.assertEqual([call[:2] for call in calls if call[0] not in ("list", "show")], [("comment", "C11-9")] * 3)

    def test_a_red_found_while_the_board_is_down_is_told_after_a_green(self):
        calls = self.board(self.red(), self.green("b" * 40), fail=(1,), clock=[m.BOARD_RETRY_S + 1, 1])
        self.assertEqual([call[0] for call in calls], ["list", "list", "create", "list"])
        self.assertIn(SHA, calls[2][calls[2].index("--description") + 1])

    def test_a_write_whose_answer_was_lost_is_not_written_again(self):
        first = "%s failure at main %s (300 s)." % (m.CONTEXT, SHA)
        calls = self.board(self.red(), rows=self.OPEN, fail=(3,), clock=[30] * 15)
        self.assertEqual([call[0] for call in calls], ["list", "show", "comment"])  # it waits before a retry
        calls = self.board(rows=self.OPEN, shown=first, clock=[m.BOARD_RETRY_S + 1, 30, 30])
        self.assertEqual([call[0] for call in calls], ["list", "show"])

    def test_a_main_nobody_judged_for_hours_is_told_once(self):
        with patch.object(m.time, "time", return_value=0.0 + 1):
            m.note_unjudged(self.root, SHA)
        for tip, now in (("b" * 40, m.UNJUDGED_S), ("c" * 40, m.UNJUDGED_S + 5), ("c" * 40, m.UNJUDGED_S + 50)):
            with patch.object(m.time, "time", return_value=float(now)):
                m.note_unjudged(self.root, tip)
        queued = m.read(self.root / "state/board-queue.json")
        self.assertEqual(len(queued), 1)
        self.assertIn("has not judged main for 2 hours", queued[0]["title"])

    def test_a_run_that_judged_a_tip_resets_the_clock_though_main_moved_on(self):
        self.cycle_fixture()
        clock = self.root / "state/unjudged.json"
        for tip in ("b" * 40, "c" * 40, "d" * 40):  # main is newer at every look, and every run judges
            with patch.object(m, "post"), patch.object(m, "lattice"), patch.object(m, "remote_tip", return_value=tip):
                self.assertEqual(m.cycle(self.root, publish=True), "success")
            self.assertFalse(clock.exists())
        self.assertIsNone(m.read(self.root / "state/board-queue.json"))

    def test_a_dry_run_never_reaches_the_board(self):
        self.cycle_fixture()
        m.write(self.root / "state/last.json", self.red())
        with patch.object(m, "lattice") as lattice:
            m.cycle(self.root)
        lattice.assert_not_called()
        self.assertIsNone(m.read(self.root / "state/board-queue.json"))

    def test_status_context_and_elapsed_are_not_failure(self):
        with patch.object(m, "api") as api:
            m.post({"sha": SHA, "state": "success", "seconds": 999})
            self.assertIn("context=c11/main-atlas", api.call_args.args)
            self.assertIn("state=success", api.call_args.args)
            api.reset_mock()
            m.post({"sha": SHA, "state": "deferred", "seconds": 1})
            api.assert_not_called()

    def test_service_stages_main_bytes_even_from_a_feature_checkout(self):
        spec = importlib.util.spec_from_file_location("service", SCRIPT.with_name("c11-main-backstop-service.py"))
        service = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(service)
        repo = self.root / "source"
        repo.mkdir()
        def git(*args):
            return subprocess.run(["/usr/bin/git", "-C", str(repo), *args], check=True,
                                  capture_output=True, text=True).stdout.strip()
        git("init", "-b", "main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        (repo / "scripts").mkdir()
        for name in service.FILES:
            (repo / "scripts" / name).write_text("main controller")
        git("add", ".")
        git("commit", "-m", "main")
        main = git("rev-parse", "HEAD")
        git("checkout", "-b", "feature")
        for name in service.FILES:
            (repo / "scripts" / name).write_text("unmerged controller")
        git("commit", "-am", "feature")
        destination = self.root / "staged"
        destination.mkdir()
        real_run = service.run
        def transport(argv, **kwargs):
            self.assertIn(service.URL, argv)
            return real_run([str(repo) if arg == service.URL else arg for arg in argv], **kwargs)
        with patch.object(service, "run", side_effect=transport):
            self.assertEqual(service.stage(repo, destination), main)
        for name in service.FILES:
            self.assertEqual((destination / name).read_text(), "main controller")
        self.assertEqual(m.read(destination / "manifest.json")["sha"], main)

    def test_service_install_update_rollback_teardown_leaves_poller(self):
        spec = importlib.util.spec_from_file_location("service", SCRIPT.with_name("c11-main-backstop-service.py"))
        service = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(service)
        owned = self.root / "c11-main-backstop"
        poller = self.root / "c11-poller"
        poller.mkdir()
        (poller / "untouched").write_text("poller")
        loaded = False
        calls = []
        def launchctl(*args):
            nonlocal loaded
            calls.append(args)
            if args[0] == "print" and not loaded:
                raise subprocess.CalledProcessError(113, args)
            if args[0] == "bootstrap":
                loaded = True
            if args[0] == "bootout":
                loaded = False
            self.assertFalse(any(service.LABEL.replace("main-backstop", "pr-swift-poller") in a for a in args))
            return "running" if loaded else ""
        revision = [0]
        def stage(source, dest):
            revision[0] += 1
            (dest / "c11-main-backstop.py").write_text(str(revision[0]))
            return str(revision[0])
        def recovery(argv, **kwargs):
            self.assertFalse(loaded, "recovery must follow bootout")
            self.assertIn(str(owned), argv)
            return "ready"
        with patch.object(service, "ROOT", owned), patch.object(service.Path, "home", return_value=self.root), \
             patch.object(service, "launchctl", side_effect=launchctl), \
             patch.object(service, "stage", side_effect=stage), patch.object(service, "run", side_effect=recovery):
            for mode in ("install", "update", "rollback", "teardown"):
                with patch.object(sys, "argv", ["service", mode, "--source", str(self.root)]):
                    service.main()
                if mode == "update":
                    self.assertEqual((owned / "bin/c11-main-backstop.py").read_text(), "2")
                if mode == "rollback":
                    self.assertEqual((owned / "bin/c11-main-backstop.py").read_text(), "1")
        self.assertFalse(owned.exists())
        self.assertFalse(loaded)
        self.assertEqual((poller / "untouched").read_text(), "poller")


if __name__ == "__main__":
    unittest.main(verbosity=2)
