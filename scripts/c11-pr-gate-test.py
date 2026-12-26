#!/usr/bin/env python3
"""Behaviour tests for the fast PR gate: real git histories, stand-in xcodebuild and xcrun."""
from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import unittest

HERE = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("c11_pr_gate", HERE / "c11-pr-gate.py")
gate = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(gate)

BUNDLES = {"c11LogicTests": ["AlphaTests", "BetaTests", "HealthFlagsTests", "CLIThingTests", "Helpers"],
           "c11Tests": ["WindowTests"]}


def key(number):
    return "%024X" % number


def project(bundles, setting="1"):
    """The parts of a project file the planner reads, in Xcode's own layout."""
    files, phases, targets, n = [], [], [], 1
    for bundle, names in bundles.items():
        listed = []
        for name in names:
            files.append("\t\t%s /* %s.swift in Sources */ = {isa = PBXBuildFile; fileRef = %s /* %s.swift */; };"
                         % (key(n), name, key(n + 500), name))
            listed.append("\t\t\t\t%s /* %s.swift in Sources */," % (key(n), name))
            n += 1
        phase = key(n + 900)
        phases.append("\t\t%s /* Sources */ = {\n\t\t\tisa = PBXSourcesBuildPhase;\n\t\t\tfiles = (\n%s\n\t\t\t);\n\t\t};"
                      % (phase, "\n".join(listed)))
        targets.append("\t\t%s /* %s */ = {\n\t\t\tisa = PBXNativeTarget;\n\t\t\tbuildPhases = (\n\t\t\t\t%s /* Sources */,"
                       "\n\t\t\t);\n\t\t\tname = %s;\n\t\t};" % (key(n + 1900), bundle, phase, bundle))
        n += 1
    return "\n".join([*files, *phases, *targets, "\t\t\t\tSETTING = %s;" % setting, ""])


def case(name, body="", parent="XCTestCase"):
    return "final class %s: %s {\n    func testOne() { %s }\n}\n" % (name, parent, body)


class GateCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.git("init", "-q", "-b", "main")
        self.files({
            gate.PROJECT: project(BUNDLES),
            "Sources/Alpha.swift": "struct Alpha {\n    func value() -> Int { 1 }\n}\n",
            "Sources/Beta.swift": "final class Beta {}\n",
            "Sources/Orphan.swift": "enum Orphan {}\n",
            "CLI/Main.swift": "struct CommandMain {}\n",
            "c11Tests/AlphaTests.swift": case("AlphaTests", "_ = Alpha().value()"),
            "c11Tests/BetaTests.swift": case("BetaTests", "_ = Beta()") + case("BetaMoreTests", "_ = Beta()"),
            "c11Tests/HealthFlagsTests.swift": case("HealthFlagsTests"),
            "c11Tests/CLIThingTests.swift": case("CLIThingTests"),
            "c11Tests/WindowTests.swift": case("WindowTests", "_ = Alpha()"),
            "c11Tests/Helpers.swift": "func helper() {}\n",
            "tests/test_cli_stale_targets.py": "print('ok')\n",
            "scripts/host-test-quarantine.tsv": "# note\nc11LogicTests/AlphaTests/testSlow\tremote\tbudget\n",
            "docs/page.md": "words\n",
            "web/index.ts": "export {}\n",
        })
        self.base = self.commit()

    def tearDown(self):
        self.tmp.cleanup()

    def git(self, *args):
        return subprocess.run(["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", *args],
                              cwd=self.repo, check=True, capture_output=True, text=True).stdout.strip()

    def files(self, contents):
        for name, text in contents.items():
            path = self.repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "fixture")
        return self.git("rev-parse", "HEAD")

    def plan(self, contents, remove=()):
        self.files(contents)
        for name in remove:
            (self.repo / name).unlink()
        return gate.make_plan(self.repo, self.base, self.commit())


class PlanTests(GateCase):
    def test_an_app_change_picks_the_tests_that_mention_its_types(self):
        plan = self.plan({"Sources/Alpha.swift": "struct Alpha {\n    func value() -> Int { 2 }\n}\n"})
        self.assertEqual(plan["mode"], "near")
        self.assertEqual(plan["logic"], ["AlphaTests", "HealthFlagsTests"])  # plus the smoke set
        self.assertEqual(plan["host_after_merge"], ["WindowTests"])  # named, never run here
        self.assertTrue(plan["scripts"])

    def test_only_the_types_a_change_touches_count_in_a_file_of_many(self):
        big = ("struct First {\n    enum Nested {\n        case one\n    }\n}\n\nextension Second {\n    func other() {}\n}\n\n"
               "final class Third {\n    func fixed() -> Int {\n        1\n    }\n}\n")
        self.assertEqual(gate.touched_types(big, [(3, 3)]), {"First", "Nested"})
        self.assertEqual(gate.touched_types(big, [(8, 8)]), {"Second"})
        self.assertEqual(gate.touched_types(big, [(13, 13)]), {"Third"})
        self.assertEqual(gate.touched_types(big, []), set())
        self.files({"Sources/Both.swift": "struct Untouched {\n    let a = 1\n}\n" + "struct Touched {\n    let b = 1\n}\n",
                    "c11Tests/AlphaTests.swift": case("AlphaTests", "_ = Untouched()"),
                    "c11Tests/BetaTests.swift": case("BetaTests", "_ = Touched()")})
        self.base = self.commit()
        plan = self.plan({"Sources/Both.swift": "struct Untouched {\n    let a = 1\n}\n" + "struct Touched {\n    let b = 2\n}\n"})
        self.assertEqual(plan["logic"], ["BetaTests", "HealthFlagsTests"])

    def test_a_widely_used_type_needs_a_changed_member_too(self):
        crowd = {"c11Tests/Crowd%s.swift" % n: case("Crowd%sTests" % n, "_ = Alpha()") for n in range(gate.HUB_FILES + 1)}
        self.files(crowd)
        self.base = self.commit()
        plan = self.plan({"Sources/Alpha.swift": "struct Alpha {\n    func value() -> Int { 2 }\n}\n"})
        self.assertEqual(plan["logic"], ["AlphaTests", "HealthFlagsTests"])  # the one that calls value()

    def test_a_budget_keeps_the_nearest_classes_and_names_the_rest(self):
        ranked = {"Edited": 0, "Near": 1, "NearSlow": 1, "Far": 2, "Unknown": 2}
        times = {"Edited": 50.0, "Near": 4.0, "NearSlow": 40.0, "Far": 3.0}
        self.assertEqual(gate.within_budget(ranked, times, budget=60),
                         (["Edited", "Far", "Near", "Unknown"], ["NearSlow"]))
        self.assertEqual(gate.within_budget(ranked, times, budget=1)[0], ["Edited"])  # an edited class always runs

    def test_times_are_learned_from_a_run_and_a_bad_file_is_no_times(self):
        path = self.root / "times.json"
        path.write_text('{"Old": 2.0}')
        gate.learn_times(path, "Test case 'A.testOne()' passed on 'My Mac - xctest (1)' (1.500 seconds)\n"
                               "Test case 'A.testTwo()' failed on 'My Mac - xctest (1)' (0.250 seconds)\n")
        self.assertEqual(gate.read_times(path), {"Old": 2.0, "A": 1.75})
        path.write_text("not json")
        self.assertEqual(gate.read_times(path), {})

    def test_a_changed_test_file_runs_every_class_in_it(self):
        plan = self.plan({"c11Tests/BetaTests.swift": case("BetaTests", "_ = 1") + case("BetaMoreTests")})
        self.assertEqual(plan["logic"], ["BetaMoreTests", "BetaTests", "HealthFlagsTests"])

    def test_a_removed_type_still_finds_the_tests_that_used_it(self):
        plan = self.plan({}, remove=["Sources/Beta.swift"])
        self.assertIn("BetaTests", plan["logic"])

    def test_a_cli_change_runs_the_cli_classes_and_scripts(self):
        plan = self.plan({"CLI/Main.swift": "struct CommandMain { let x = 1 }\n"})
        self.assertIn("CLIThingTests", plan["logic"])
        self.assertTrue(plan["scripts"])

    def test_an_untested_app_file_still_builds_and_runs_the_smoke_set(self):
        plan = self.plan({"Sources/Orphan.swift": "enum Orphan { case newCase }\n"})
        self.assertEqual((plan["mode"], plan["logic"]), ("near", ["HealthFlagsTests"]))

    def test_doubt_runs_the_whole_suite(self):
        quarantine = "scripts/host-test-quarantine.tsv"
        for label, contents in (
            ("project setting", {gate.PROJECT: project(BUNDLES, setting="2")}),
            ("package pin", {"Package.resolved": "{}\n"}),
            ("shared test helper", {"c11Tests/Helpers.swift": "func helper() { }\nfunc more() {}\n"}),
            ("quarantine", {quarantine: "# changed\n"}),
            ("vendored code", {"vendor/bonsplit": "pin\n"}),
            ("wide change", {"Sources/Wide%s.swift" % n: "enum Wide%s {}\n" % n for n in range(gate.WIDE_SOURCES + 1)}),
        ):
            with self.subTest(label):
                self.git("reset", "-q", "--hard", self.base)
                self.assertEqual(self.plan(contents)["mode"], "full", label)

    def test_an_unreadable_base_or_project_runs_the_whole_suite(self):
        head = self.git("rev-parse", "HEAD")
        self.assertEqual(gate.make_plan(self.repo, "unknown", head)["mode"], "full")
        self.assertEqual(gate.make_plan(self.repo, head, head)["mode"], "full")  # an empty change
        self.assertEqual(self.plan({gate.PROJECT: "rewritten\n", "Sources/Beta.swift": "\n"})["mode"], "full")

    def test_adding_a_file_to_the_project_is_not_a_setting(self):
        bundles = {**BUNDLES, "c11LogicTests": [*BUNDLES["c11LogicTests"], "GammaTests"]}
        before, after = project(BUNDLES).splitlines(), project(bundles).splitlines()
        self.assertGreater(len(after), len(before))
        # Keep every id that was there, as Xcode does, and add only the new file's lines.
        added = ["\t\t%s /* GammaTests.swift in Sources */ = {isa = PBXBuildFile; fileRef = %s /* GammaTests.swift */; };"
                 % (key(700), key(701))]
        text = "\n".join(added + before) + "\n"
        text = text.replace("/* Helpers.swift in Sources */,",
                            "/* Helpers.swift in Sources */,\n\t\t\t\t%s /* GammaTests.swift in Sources */," % key(700))
        plan = self.plan({gate.PROJECT: text, "c11Tests/GammaTests.swift": case("GammaTests")})
        self.assertEqual((plan["mode"], plan["logic"]), ("near", ["GammaTests", "HealthFlagsTests"]))

    def test_files_the_app_never_reads_need_no_build(self):
        plan = self.plan({"docs/page.md": "more\n", "web/index.ts": "export const x = 1\n"})
        self.assertEqual((plan["mode"], plan["scripts"]), ("none", False))

    def test_a_doc_or_script_that_a_test_names_does_need_one(self):
        self.files({"c11Tests/AlphaTests.swift": case("AlphaTests", 'read("docs/page.md")')})
        self.base = self.commit()
        plan = self.plan({"docs/page.md": "more\n"})
        self.assertEqual((plan["mode"], plan["logic"]), ("near", ["AlphaTests", "HealthFlagsTests"]))
        self.git("reset", "-q", "--hard", self.base)
        self.assertEqual(self.plan({"tests/test_cli_stale_targets.py": "print('new')\n"})["mode"], "near")

    def test_a_shared_base_class_is_never_asked_for_by_name(self):
        text = "class SharedCase: XCTestCase {}\n" + case("FirstTests", parent="SharedCase") + case("SecondTests", parent="SharedCase")
        self.assertEqual(gate.test_classes({"a.swift": text}), {"a.swift": ["FirstTests", "SecondTests"]})

    def test_the_smoke_set_names_real_classes(self):
        texts = {str(path): path.read_text(errors="replace") for path in (HERE.parent / "c11Tests").rglob("*.swift")}
        known = {name for names in gate.test_classes(texts).values() for name in names}
        self.assertEqual([name for name in gate.SMOKE if name not in known], [])
        self.assertEqual([script for script, _ in gate.CLI_SCRIPTS if not (HERE.parent / script).is_file()], [])


class RunTests(GateCase):
    """The real `run` command. The stand-ins obey plan files the test writes."""

    def setUp(self):
        super().setUp()
        self.derived = self.root / "derived"
        self.out = self.root / "out"
        self.set(build=0, fail=[], flaky=False)
        self.xcodebuild = self.root / "xcodebuild"
        self.xcodebuild.write_text(textwrap.dedent("""\
            #!/usr/bin/env python3
            import json, pathlib, sys
            root = pathlib.Path(%r); mode = json.loads((root / "mode.json").read_text()); args = sys.argv[1:]
            with open(root / "calls.jsonl", "a") as log: log.write(json.dumps(args) + "\\n")
            if args[0] == "build-for-testing":
                derived = pathlib.Path(args[args.index("-derivedDataPath") + 1])
                (derived / "Build/Products/Debug").mkdir(parents=True, exist_ok=True)
                (derived / "Build/Products/c11-ci_macosx.xctestrun").write_text("")
                if mode["build"]: print("Sources/Alpha.swift:3:1: error: cannot find 'x' in scope")
                sys.exit(mode["build"])
            result = pathlib.Path(args[args.index("-resultBundlePath") + 1]); result.mkdir()
            retry = "retry" in result.name
            failed = [] if retry and mode["flaky"] else mode["fail"]
            (result / "summary.json").write_text(json.dumps({"result": "Failed" if failed else "Passed",
                "totalTestCount": mode.get("total", 9), "skippedTests": 0, "failedTests": len(failed),
                "testFailures": [{"testIdentifierString": name} for name in failed]}))
            sys.exit(65 if failed else 0)
            """ % str(self.root)))
        self.xcrun = self.root / "xcrun"
        self.xcrun.write_text("#!/bin/sh\nwhile [ \"$1\" != --path ]; do shift; done\ncat \"$2/summary.json\"\n")
        for tool in (self.xcodebuild, self.xcrun):
            tool.chmod(0o755)

    def set(self, **mode):
        (self.root / "mode.json").write_text(json.dumps(mode))

    def run_gate(self, contents, *extra):
        self.files(contents)
        env = dict(os.environ, C11_GATE_XCODEBUILD=str(self.xcodebuild), C11_POLLER_XCRUN=str(self.xcrun),
                   C11_GHOSTTY_HELPER_CACHE=str(self.root / "helpers"))
        done = subprocess.run([sys.executable, str(HERE / "c11-pr-gate.py"), "run", "--repo", str(self.repo),
                               "--base", self.base, "--head", self.commit(), "--derived", str(self.derived),
                               "--out", str(self.out), *extra], env=env, capture_output=True, text=True, timeout=60)
        calls = self.root / "calls.jsonl"
        self.calls = [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []
        return done, json.loads((self.out / "verdict.json").read_text())

    ALPHA = {"Sources/Alpha.swift": "struct Alpha { func value() -> Int { 3 } }\n"}

    def test_a_good_change_builds_both_bundles_and_runs_the_near_classes_only(self):
        done, verdict = self.run_gate(self.ALPHA)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual((verdict["state"], verdict["mode"], verdict["tests_run"]), ("success", "near", 9))
        build, logic = self.calls
        self.assertEqual(build[build.index("-scheme") + 1], "c11-ci")  # compiles c11Tests too
        self.assertEqual([arg for arg in logic if arg.startswith("-only-testing:")],
                         ["-only-testing:c11LogicTests/AlphaTests", "-only-testing:c11LogicTests/HealthFlagsTests"])
        self.assertIn("-skip-testing:c11LogicTests/AlphaTests/testSlow", logic)
        self.assertFalse(any("c11Tests/" in arg for arg in logic))
        self.assertEqual(verdict["host_after_merge"], ["WindowTests"])

    def test_a_compile_error_is_red_with_its_first_line_and_runs_no_test(self):
        self.set(build=65, fail=[], flaky=False)
        done, verdict = self.run_gate(self.ALPHA)
        self.assertEqual((done.returncode, verdict["state"]), (1, "failure"))
        self.assertIn("cannot find 'x' in scope", verdict["detail"])
        self.assertIn("cannot find 'x' in scope", done.stdout)  # the poller reads it for a stale cache
        self.assertEqual(len(self.calls), 1)

    def test_a_failing_test_is_red_after_one_retry_of_its_class(self):
        self.set(build=0, fail=["AlphaTests/testOne()"], flaky=False)
        done, verdict = self.run_gate(self.ALPHA)
        self.assertEqual((done.returncode, verdict["state"], verdict["flaky"]), (1, "failure", []))
        self.assertIn("AlphaTests/testOne()", verdict["detail"])
        self.assertEqual([arg for arg in self.calls[-1] if arg.startswith("-only-testing:")],
                         ["-only-testing:c11LogicTests/AlphaTests"])

    def test_a_class_that_passes_on_retry_is_green_and_named(self):
        self.set(build=0, fail=["AlphaTests/testOne()"], flaky=True)
        done, verdict = self.run_gate(self.ALPHA)
        self.assertEqual((done.returncode, verdict["state"], verdict["flaky"]), (0, "success", ["AlphaTests"]))

    def test_many_failures_are_not_retried(self):
        self.set(build=0, fail=["T%s/testOne()" % n for n in range(gate.RETRY_CLASSES + 1)], flaky=True)
        done, verdict = self.run_gate(self.ALPHA)
        self.assertEqual((done.returncode, verdict["state"]), (1, "failure"))
        self.assertEqual(len(self.calls), 2)

    def test_a_broken_cli_script_is_red(self):
        done, verdict = self.run_gate({"tests/test_cli_stale_targets.py": "raise SystemExit('stale target kept')\n"})
        self.assertEqual((done.returncode, verdict["state"]), (1, "failure"))
        self.assertIn("test_cli_stale_targets.py exited 1: stale target kept", verdict["detail"])

    def test_zero_executed_tests_are_red(self):
        self.set(build=0, fail=[], flaky=False, total=0)
        done, verdict = self.run_gate(self.ALPHA)
        self.assertEqual((done.returncode, verdict["state"]), (1, "failure"))
        self.assertIn("ran no test", verdict["detail"])

    def test_an_unreadable_result_is_an_error_never_a_pass(self):
        self.xcrun.write_text("#!/bin/sh\nexit 64\n")
        done, verdict = self.run_gate(self.ALPHA)
        self.assertEqual((done.returncode, verdict["state"]), (1, "error"))

    def test_nothing_near_the_app_passes_without_a_build(self):
        done, verdict = self.run_gate({"docs/page.md": "more\n"})
        self.assertEqual((done.returncode, verdict["state"], verdict["mode"]), (0, "success", "none"))
        self.assertEqual(self.calls, [])

    def test_full_runs_every_logic_class(self):
        done, verdict = self.run_gate({"docs/page.md": "more\n"}, "--full")
        self.assertEqual((done.returncode, verdict["mode"]), (0, "full"))
        self.assertEqual([arg for arg in self.calls[-1] if arg.startswith("-only-testing:")],
                         ["-only-testing:c11LogicTests"])

    def test_a_bad_quarantine_row_is_an_error(self):
        done, verdict = self.run_gate({"scripts/host-test-quarantine.tsv": "c11LogicTests/Bad\tremote\tx\n"})
        self.assertEqual((done.returncode, verdict["state"]), (1, "error"))


if __name__ == "__main__":
    unittest.main()
