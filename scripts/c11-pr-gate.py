#!/usr/bin/env python3
"""The fast PR gate: build once, then run the tests near the change, side by side.

  c11-pr-gate.py plan --repo R --base SHA --head SHA
  c11-pr-gate.py run  --repo R --base SHA --head SHA --derived D --out DIR
  c11-pr-gate.py warm --repo R --derived D --out DIR

`plan` prints what a change needs as JSON. `run` plans, builds the app and both test
bundles with one incremental `build-for-testing`, then runs two things at once: the
chosen c11LogicTests classes on parallel workers, and the CLI scripts against the built
CLI. It writes DIR/verdict.json and exits 0 only when everything ran and passed. The
host-app classes (c11Tests) are compiled here and never run: they launch the app in the
build host's own session, so they run after merge. `warm` is the build alone, which leaves
the caches at main so the next PR compiles only its own change.

Three modes, and doubt always goes to the larger one:
  none   nothing in the change reaches the app, its tests or a script they run
  near   the classes that mention what changed, nearest first within a time budget, plus a
         fixed smoke set
  full   every c11LogicTests class: project, package, submodule, asset or quarantine
         changes, shared test helpers, a very wide change, or anything unreadable
The whole logic and host suites run on main after every merge (docs/c11-ci.md).

The installed copy on the build host is the one that decides; a PR's own copy of this
file is never executed by its gate.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import time

XCODEBUILD = "/Applications/Xcode-26.3.app/Contents/Developer/usr/bin/xcodebuild"
JOBS = "12"
LOGIC_WORKERS = "12"
SCHEME = "c11-ci"  # the one scheme that builds the app and both test bundles
LOGIC, HOST = "c11LogicTests", "c11Tests"
BUILD_LIMIT_S = 1500
TEST_LIMIT_S = 420
SCRIPT_LIMIT_S = 60
RETRY_LIMIT = 2  # more failures than this are a break, not a flake
RETRY_LIMIT_S = 45  # a retry slower than this leaves the first failure standing
WIDE_SOURCES = 60  # past this many changed Swift files, choosing saves nothing worth the doubt
HUB_FILES = 15  # a type that more test files than this mention says little on its own
TEST_BUDGET_S = 150.0  # test seconds chosen at most, over all workers; the rest waits for main
UNKNOWN_CLASS_S = 1.0  # a class no earlier run has timed

# Small, quick classes from separate areas, run on every PR that reaches the app.
SMOKE = (
    "HealthFlagsTests", "PanelLivenessDeriverTests", "AttentionOrderTests", "FeedProjectorTests",
    "MailboxEnvelopeValidationTests", "SessionRestoreNormalizationTests", "WorkspaceBlueprintStoreTests",
    "HCInputAdmissionTests", "CLIPreflightRejectionTests",
)

# (script, extra argv after it); each gets the built CLI in C11_CLI_BIN, C11_CLI and C11_TEST_CLI.
CLI_SCRIPTS = (
    ("tests/test_cli_ssh_shell_bootstrap.py", ()),
    ("tests/test_cli_focus_history.py", ()),
    ("tests/test_cli_window_scope.py", ()),
    ("tests/test_cli_stale_targets.py", ()),
    ("tests/test_cli_activity_analysis.py", ()),
    ("tests/test_cli_shortcuts_columns.py", ()),
    ("tests/test_mailbox_body_cli.py", ("{cli}",)),
    ("tests/test_cli_moved_panel_caller.py", ()),
    ("tests/test_cli_read_selection.py", ()),
    ("tests/test_cli_response_framing.py", ()),
    ("tests/test_cli_linked_strings_escaped.py", ()),
    ("tests/test_claude_hook_session_start_window.py", ()),
    ("tests_v2/test_send_raw_and_flags.py", ("--offline",)),
)
# tests/test_claude_mailbox_bridge.py is not here: it takes 50 s and checks real two-second
# deadlines, which a shared, loaded host misses. CI main (macOS) runs it.

PROJECT = "GhosttyTabs.xcodeproj/project.pbxproj"
# A change here can alter any part of the build, so nothing less than the whole suite answers it.
FULL_PATHS = re.compile(
    r"^(ghostty|vendor/bonsplit|vendor/.*|Package\.(swift|resolved)|GhosttyTabs\.xcodeproj/.*|.*\.entitlements"
    r"|.*Bridging-Header\.h|ghostty\.h|Assets\.xcassets/.*|AppIcon\.icon/.*|Resources/Info\.plist"
    r"|scripts/host-test-quarantine\.tsv)$")
# Project lines that only list a file: a new, moved or removed source, never a setting.
LISTING = re.compile(
    r'^\s*[0-9A-Z]{24} /\* [^*]+ \*/ = \{isa = PBXFileReference;.*\};\s*$'
    r'|^\s*[0-9A-Z]{24} /\* [^*]+ in (Sources|Resources) \*/ = \{isa = PBXBuildFile; fileRef = \w+ /\* [^*]+ \*/; \};\s*$'
    r'|^\s*[0-9A-Z]{24} /\* ([^*]+ in (Sources|Resources)|[^*]+\.\w+) \*/,\s*$')
# Paths the app never reads. A test that names one of these files still counts as reached.
OUTSIDE = re.compile(
    r"^(docs|notes|plans|design|web|daemon|\.github|upstream-triage|homebrew-c11|tests_v2|tests|scripts|spec|tools)/"
    r"|^[^/]+\.(md|json|lock|txt)$|^\.[^/]+$|^(LICENSE|NOTICE)$")
TYPE = re.compile(r"\b(?:class|struct|enum|actor|protocol|typealias)\s+([A-Z]\w+)")
EXTENDED = re.compile(r"\bextension\s+([A-Z]\w+)")
MEMBER = re.compile(r"\b(?:func|var|let|case|init)\s+`?([A-Za-z_]\w{4,})")
FUNCTION = re.compile(r"\bfunc\s+`?([A-Za-z_]\w{7,})")
SCOPE = re.compile(r"^(\s*)(?:@\w+(?:\([^)]*\))?\s+|\w+(?:\(\w+\))?\s+)*?"
                   r"(?:class|struct|enum|actor|protocol|extension)\s+([A-Z]\w+)")
FUNC = re.compile(r"^(\s*)(?:@\w+(?:\([^)]*\))?\s+|\w+(?:\(\w+\))?\s+)*?func\s+`?([A-Za-z_]\w*)")
GLOBAL = re.compile(r"^(?:\w+(?:\(\w+\))?\s+)*?(?:let|var)\s+`?([A-Za-z_]\w{4,})", re.M)
# xcodebuild logs a parallel run as `Test case 'Class.test()' failed on ...` and a serial one as
# `Test Case '-[Bundle.Class test]' failed (...)`.
RESULT = re.compile(r"Test [Cc]ase '(?:-\[\w+\.)?(\w+)[. ](\w+)(?:\(\))?\]?' (passed|failed)")
TOKEN = re.compile(r"[\w.-]+|/[\w-]+(?![\w./-])")
IMPORT = re.compile(r"^\s*(?:from|import)\s+(\w+)", re.M)
HUNK = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@", re.M)
CASE_CLASS = re.compile(r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:final\s+)?class\s+(\w+)\s*:\s*(\w+)", re.M)
WORD = re.compile(r"\w+")


class Unsure(Exception):
    """The change can't be read well enough to choose tests: run them all."""


# ------------------------------------------------------------------ planning

def git(repo, *args):
    result = subprocess.run(["git", "-c", "core.quotePath=false", *args], cwd=repo, capture_output=True,
                            text=True, errors="replace", timeout=60)
    if result.returncode != 0:
        raise Unsure("git %s: %s" % (args[0], result.stderr.strip()[:160]))
    return result.stdout


def changed_files(repo, base, head):
    """[(status, path)], a rename as its old path removed and its new path added."""
    fields = git(repo, "diff", "--no-renames", "--name-status", "-z", base, head).split("\0")
    pairs = list(zip(fields[0::2], fields[1::2]))
    if not pairs:
        raise Unsure("the change lists no files")
    return pairs


def bundle_files(project):
    """{bundle name: the .swift file names its Sources phase compiles}."""
    build_files = dict(re.findall(r"([0-9A-Z]{24}) /\* ([^*]+?) in Sources \*/ = \{isa = PBXBuildFile", project))
    phases = {key: re.findall(r"([0-9A-Z]{24}) /\*", body) for key, body in re.findall(
        r"([0-9A-Z]{24}) /\* Sources \*/ = \{\s*isa = PBXSourcesBuildPhase;.*?files = \((.*?)\);", project, re.S)}
    bundles = {}
    for body, name in re.findall(
            r"isa = PBXNativeTarget;.*?buildPhases = \((.*?)\);.*?name = \"?([\w-]+)\"?;", project, re.S):
        bundles[name] = {build_files[item] for phase in re.findall(r"([0-9A-Z]{24}) /\*", body)
                         for item in phases.get(phase, ()) if item in build_files}
    if not bundles.get(LOGIC) or not bundles.get(HOST):
        raise Unsure("the project's test bundles are unreadable")
    return bundles


def test_classes(texts):
    """{file: [XCTestCase classes with tests of their own or inherited]}, through shared base classes."""
    parents, homes = {}, {}
    for path, text in texts.items():
        for name, parent in CASE_CLASS.findall(text):
            parents[name] = parent
            homes.setdefault(path, []).append(name)

    def is_case(name, seen=()):
        parent = parents.get(name)
        if parent is None or name in seen:
            return False
        return parent == "XCTestCase" or is_case(parent, (*seen, name))

    bases = set(parents.values())
    return {path: [name for name in names if is_case(name) and name not in bases]
            for path, names in homes.items()}


def listing_only(repo, base, head):
    diff = git(repo, "diff", "-U0", base, head, "--", PROJECT)
    lines = [line[1:] for line in diff.splitlines() if line[:1] in "+-" and not line.startswith(("+++", "---"))]
    return all(LISTING.match(line) for line in lines if line.strip())


def scope_end(lines, number, indent):
    """The last line of the declaration that starts on line `number`.

    It ends at the first closing brace on its own indent, which is how this tree is written.
    The opening brace may come lines later, after a long signature; a declaration without a
    body (a protocol's) is its own line.
    """
    opened = None
    for at in range(number, min(number + 25, len(lines)) + 1):
        line = lines[at - 1].rstrip()
        if at > number and (not line or (line.startswith(indent + "}") and "{" not in line)):
            break
        if "{" in line:
            opened = at
            break
    if opened is None or (lines[opened - 1].count("{") <= lines[opened - 1].count("}")):
        return opened or number
    return next((at for at in range(opened + 1, len(lines) + 1) if lines[at - 1].rstrip() == indent + "}"), len(lines))


def touched(text, spans, pattern):
    """[(name, indent)] of the declarations `pattern` finds whose lines hold a changed line."""
    lines = text.splitlines()
    names = []
    for number, line in enumerate(lines, 1):
        found = pattern.match(line)
        if found:
            end = scope_end(lines, number, found.group(1))
            if any(first <= end and last >= number for first, last in spans):
                names.append((found.group(2), found.group(1)))
    return names


def touched_types(text, spans):
    return {name for name, _indent in touched(text, spans, SCOPE)}


def changed_scopes(repo, base, head, path):
    """What a file's change touches: (types, members, top-level names, functions on changed lines).

    Members are the functions around the changed lines and everything declared on them.
    Top-level names are the functions and globals that no type stands for.
    """
    diff = git(repo, "diff", "-U0", base, head, "--", path)
    old, new = [], []
    for old_at, old_count, new_at, new_count in HUNK.findall(diff):
        for spans, at, count in ((old, int(old_at), old_count), (new, int(new_at), new_count)):
            size = int(count) if count else 1
            if size:
                spans.append((at, at + size - 1))
    now = (repo / path).read_text(errors="replace") if (repo / path).is_file() else ""
    before = old_text(repo, base, path)
    types = touched_types(now, new) | touched_types(before, old)
    functions = touched(now, new, FUNC) + touched(before, old, FUNC)
    changed = "\n".join(line[1:] for line in diff.splitlines()
                        if line[:1] in "+-" and not line.startswith(("+++", "---")))
    top = {name for name, indent in functions if not indent} | set(GLOBAL.findall(changed))
    return types, set(MEMBER.findall(changed)) | {name for name, _indent in functions}, top, set(FUNCTION.findall(changed))


def named_scripts(repo, roots, texts):
    """{script: the roots that reach it}: every tests/ or scripts/ file a root names, imports or
    sources, directly or through another. `texts` holds each root's own text.
    """
    by_name, by_module = {}, {}
    for path in git(repo, "ls-files", "tests", "tests_v2", "scripts").splitlines():
        name = Path(path).name
        if name.endswith(".py"):
            by_module.setdefault(name[:-3], []).append(path)
        if not name.endswith(".md"):
            # A file with no extension is often a common word, so it counts only as part of a path.
            by_name.setdefault(name if "." in name else "/" + name, []).append(path)
    direct = {}

    def named(path, text=None):
        if path not in direct or text is not None:
            if text is None:
                text = (repo / path).read_text(errors="replace") if (repo / path).is_file() else ""
            direct[path] = {target for token in set(TOKEN.findall(text)) for target in by_name.get(token, ())}
            if path.endswith(".py"):
                direct[path] |= {target for module in IMPORT.findall(text) for target in by_module.get(module, ())}
        return direct[path]

    reach = {}
    for root in roots:
        seen, queue = set(), [root]
        while queue:
            path = queue.pop()
            for target in named(path, texts.get(path) if path == root else None):
                if target not in seen:
                    seen.add(target)
                    queue.append(target)
        for target in seen:
            reach.setdefault(target, set()).add(root)
    return reach


def within_budget(ranked, times, budget=TEST_BUDGET_S):
    """The best-ranked classes that fit the test budget, and the ones left for main. Rank 0 always runs."""
    kept, left, spent = [], [], 0.0
    for name, rank in sorted(ranked.items(), key=lambda item: (item[1], times.get(item[0], UNKNOWN_CLASS_S), item[0])):
        cost = times.get(name, UNKNOWN_CLASS_S)
        if rank == 0 or spent + cost <= budget:
            kept.append(name)
            spent += cost
        else:
            left.append(name)
    return sorted(kept), sorted(left)


def read_times(path):
    try:
        times = json.loads(Path(path).read_text())
        return {name: float(value) for name, value in times.items()}
    except (OSError, ValueError, TypeError, AttributeError):
        return {}


def learn_times(path, log_text):
    """Each class's seconds in this run, for the next run's budget. Best effort."""
    times, run = read_times(path), {}
    for name, seconds in re.findall(r"Test case '(\w+)\.\w+\(\)' \w+ on .*? \(([\d.]+) seconds\)", log_text):
        run[name] = run.get(name, 0.0) + float(seconds)
    if not run:
        return
    times.update({name: round(value, 2) for name, value in run.items()})
    try:
        temporary = Path(str(path) + ".tmp")
        temporary.write_text(json.dumps(times, sort_keys=True) + "\n")
        temporary.replace(path)
    except OSError:
        pass


def old_text(repo, base, path):
    result = subprocess.run(["git", "show", "%s:%s" % (base, path)], cwd=repo, capture_output=True, text=True,
                            errors="replace", timeout=30)
    return result.stdout if result.returncode == 0 else ""


def make_plan(repo, base, head, times=None):
    """What this change needs. Any doubt, and any fault in here, is a full run."""
    try:
        return choose(Path(repo), base, head, times or {})
    except (Unsure, OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        return {"mode": "full", "reason": str(error)[:200], "logic": [], "scripts": True, "host_after_merge": []}


def choose(repo, base, head, times):
    changes = changed_files(repo, base, head)
    paths = [path for _status, path in changes]
    texts = {str(path.relative_to(repo)): path.read_text(errors="replace")
             for path in (repo / "c11Tests").rglob("*.swift")}
    words = {path: set(WORD.findall(text)) for path, text in texts.items()}
    classes = test_classes(texts)
    project = (repo / PROJECT).read_text()
    bundles = bundle_files(project)

    # A file the app never reads still counts when a test, a CLI script or a build phase uses it,
    # however many scripts lie between them. A removed script is looked up as the base had it.
    gate_scripts = [script for script, _extra in CLI_SCRIPTS]
    phases = "\n".join(re.findall(r"shellScript = .*", project))
    reach = named_scripts(repo, [PROJECT, *gate_scripts, *texts], {PROJECT: phases, **texts})
    for status, path in changes:
        if status == "D" and path.startswith(("tests/", "tests_v2/", "scripts/")):
            return {"mode": "full", "reason": "%s was removed" % path, "logic": [], "scripts": True,
                    "host_after_merge": []}
    reached = [path for path in paths
               if not OUTSIDE.search(path) or FULL_PATHS.match(path) or path in reach or path in gate_scripts
               or any(path in text or ("." in Path(path).name and Path(path).name in text) for text in texts.values())]
    if not reached:
        return {"mode": "none", "reason": "nothing here reaches the app or its tests", "logic": [], "scripts": False,
                "host_after_merge": []}

    picked = {}  # class: (rank, why); 0 edited here, 1 near what changed, 2 mentions its type
    host_only = {path for path in texts
                 if Path(path).name in bundles[HOST] and Path(path).name not in bundles[LOGIC]}
    host_names = {name for path in host_only for name in classes.get(path, ())}

    def pick(path, rank, why):
        for name in classes.get(path, ()):
            picked[name] = min(picked.get(name, (rank, why)), (rank, why))

    def full(reason):
        return {"mode": "full", "reason": reason, "logic": [], "scripts": True,
                "host_after_merge": sorted(name for path in paths if path in host_only
                                           for name in classes.get(path, ()))}

    for path in paths:
        if path == PROJECT:
            if not listing_only(repo, base, head):
                return full("project settings changed")
        elif FULL_PATHS.match(path):
            return full("%s changed" % path)
    swift = [path for path in paths if path.endswith(".swift") and path.startswith(("Sources/", "CLI/"))]
    if len(swift) > WIDE_SOURCES:
        return full("%s app files changed" % len(swift))
    for status, path in changes:
        # A removed fixture is no longer there to be named, and some tests load a whole folder.
        if path.startswith("c11Tests/") and (status == "D" or not classes.get(path)):
            return full("%s is shared by other tests" % path if status != "D" else "%s was removed" % path)

    shared = [path for path in paths if path.startswith("c11Tests/") and path in texts]
    for path in shared:
        # A test file can also hold helpers other files use, static ones on its own class included.
        # Its own classes are picked below.
        types, _members, top, _functions = changed_scopes(repo, base, head, path)
        hidden = set(re.findall(r"^(?:file)?private\s.*?\b(?:func|let|var|class|struct|enum)\s+(\w+)", texts[path], re.M))
        for name in (types | top) - hidden:
            if name == "XCTestCase":
                return full("%s changes every test case" % path)
            for other in texts:
                if other != path and name in words[other] and not name.startswith("test"):
                    pick(other, 1, "%s in %s" % (name, Path(path).name))

    mentions, declared = {}, set()
    for path in swift:
        types, members, top, functions = changed_scopes(repo, base, head, path)
        declared |= top | functions
        for name in types:
            mentions.setdefault(name, set()).update(members)
    for name, members in mentions.items():
        near = [path for path in texts if name in words[path]]
        for path in near:
            if words[path] & members:
                pick(path, 1, name)
            elif len(near) <= HUB_FILES:
                pick(path, 2, name)
    # These also count alone, when they are not a common word in the tests.
    for name in declared:
        near = [path for path in texts if name in words[path]]
        if len(near) <= HUB_FILES:
            for path in near:
                pick(path, 1, name)
    cli_changed = any(path.startswith("CLI/") for path in paths)
    for path, text in texts.items():
        if path in paths:
            pick(path, 0, "changed here")
        elif cli_changed and (Path(path).name.startswith("CLI") or "Resources/bin/c11" in text):
            pick(path, 2, "runs the CLI")
    for path in reached:
        if path.endswith(".swift") or path == PROJECT:
            continue
        parts = path.split("/")
        needles = [parts[-1]] if "." in parts[-1] else ["/".join(parts[-2:])]
        if parts[0] == "skills":
            needles.append("skills/")
        elif parts[0] == "Resources" and len(parts) > 2 and parts[1] != "bin":
            needles.append(parts[1])  # tests load a folder of resources, not each file in it
        before = len(picked)
        for test, text in texts.items():
            if any(needle in text for needle in needles) or test in reach.get(path, ()):
                pick(test, 1, path)
        if parts[0] == "Resources" and len(picked) == before and not path.endswith((".xcstrings", ".png", ".icns")):
            return full("no test names %s" % path)

    known = {name for names in classes.values() for name in names}
    ranked = {name: rank for name, (rank, _why) in picked.items() if name not in host_names}
    ranked.update({name: 0 for name in SMOKE if name in known})
    if not ranked:
        return full("no logic class was chosen")
    logic, left = within_budget(ranked, times)
    return {"mode": "near", "reason": "%s logic classes near %s changed files" % (len(logic), len(paths)),
            "logic": logic, "scripts": True, "logic_after_merge": left,
            "host_after_merge": sorted(name for name in picked if name in host_names),
            "why": {name: "%s: %s" % picked[name] for name in sorted(picked)}}


# ------------------------------------------------------------------ running

def quarantined(repo):
    """Every quarantine row, both scopes: this is the build host."""
    ids = []
    for line in (Path(repo) / "scripts/host-test-quarantine.tsv").read_text().splitlines():
        if line and not line.startswith("#"):
            fields = line.split("\t")
            if len(fields) != 3 or not re.fullmatch(r"c11(Logic)?Tests/\w+/test\w+", fields[0]):
                raise ValueError("unreadable quarantine row: %s" % line[:80])
            ids.append(fields[0])
    return ids


def say(text):
    print("[pr-gate] " + text, flush=True)


def stop_tree(process):
    """End one stage's own process group; every stage is started as a group leader."""
    for sig, wait in ((signal.SIGTERM, 5), (signal.SIGKILL, 5)):
        try:
            os.killpg(process.pid, sig)
        except (ProcessLookupError, PermissionError):
            return
        try:
            process.wait(timeout=wait)
        except subprocess.TimeoutExpired:
            continue


LIVE = []  # stages started and not yet reaped


def inherited_locks():
    """The slot's and the poller's lock descriptors. Each stage holds them too, so a gate that
    dies alone can never look finished while its build still runs."""
    held = []
    for fd in range(3, 256):
        try:
            if os.get_inheritable(fd):
                held.append(fd)
        except OSError:
            continue
    return tuple(held)


def stop_all():
    for stage in list(LIVE):
        if stage.process.poll() is None:
            stop_tree(stage.process)
    LIVE.clear()


class Stage:
    def __init__(self, name, argv, log, repo, env, limit, result=None):
        self.name, self.result, self.limit = name, result, limit
        self.argv, self.env, self.log = argv, env, Path(log)
        self.output = self.log.open("wb")
        self.started = time.monotonic()
        self.process = subprocess.Popen(argv, cwd=repo, env=env, stdout=self.output, stderr=subprocess.STDOUT,
                                        stdin=subprocess.DEVNULL, start_new_session=True, pass_fds=inherited_locks())
        LIVE.append(self)
        self.code = self.seconds = None

    def poll(self):
        if self.code is not None:
            return True
        code = self.process.poll()
        if code is None and time.monotonic() - self.started > self.limit:
            stop_tree(self.process)
            code = 124
        if code is None:
            return False
        self.code, self.seconds = code, round(time.monotonic() - self.started, 3)
        self.output.close()
        if self in LIVE:
            LIVE.remove(self)
        return True

    def text(self):
        return self.log.read_text(errors="replace")


def finish(stages, look=None):
    looked = time.monotonic()
    while not all([stage.poll() for stage in stages]):
        time.sleep(0.1)
        if look and time.monotonic() - looked >= 1:
            look()
            looked = time.monotonic()


def results(log_text, wanted):
    return list(dict.fromkeys("%s/%s" % (name, test) for name, test, state in RESULT.findall(log_text)
                              if state == wanted))


def settings(derived):
    return ["-project", "GhosttyTabs.xcodeproj", "-configuration", "Debug", "-destination", "platform=macOS",
            "-derivedDataPath", str(derived)]


def build_argv(derived):
    return [os.environ.get("C11_GATE_XCODEBUILD") or XCODEBUILD, "build-for-testing", *settings(derived),
            "-scheme", SCHEME, "-jobs", JOBS, "COMPILER_INDEX_STORE_ENABLE=NO", "SDK_STAT_CACHE_ENABLE=NO"]


def test_argv(derived, products, target, classes, skips, result, workers=None):
    argv = [os.environ.get("C11_GATE_XCODEBUILD") or XCODEBUILD, "test-without-building", "-xctestrun", str(products),
            "-destination", "platform=macOS", "-derivedDataPath", str(derived), "-resultBundlePath", str(result)]
    argv += ["-only-testing:%s/%s" % (target, name) for name in classes] or ["-only-testing:" + target]
    argv += ["-skip-testing:" + item for item in skips if item.startswith(target + "/")]
    if workers:
        argv += ["-parallel-testing-enabled", "YES", "-parallel-testing-worker-count", workers]
    # Nobody reads the system diagnostics a failure would collect.
    argv += ["-collect-test-diagnostics", "never"]
    return argv + ["-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "60",
                   "-maximum-test-execution-time-allowance", "60"]


def newest_xctestrun(derived):
    found = sorted((Path(derived) / "Build/Products").glob(SCHEME + "_*.xctestrun"),
                   key=lambda path: path.stat().st_mtime)
    if not found:
        raise FileNotFoundError("the build left no %s xctestrun" % SCHEME)
    return found[-1]


def summary(result):
    """The bundle's counts. One retry: under load the reader can fail on a complete bundle."""
    tool = os.environ.get("C11_POLLER_XCRUN") or "xcrun"
    for attempt in (1, 2):
        try:
            run = subprocess.run([tool, "xcresulttool", "get", "test-results", "summary", "--path", str(result),
                                  "--compact"], capture_output=True, text=True, timeout=60)
            if run.returncode == 0 and type(json.loads(run.stdout)) is dict:
                return json.loads(run.stdout)
        except (OSError, ValueError, subprocess.SubprocessError):
            pass
        if attempt == 1:
            time.sleep(2)
    return None


def judge_tests(stage):
    """(state, detail, counts, failed test ids) of one test stage. No executed test is a failure."""
    report = summary(stage.result) if Path(stage.result).exists() else None
    counts = {key: (report or {}).get(key) for key in ("totalTestCount", "skippedTests", "failedTests")}
    failed = list(dict.fromkeys(item.get("testIdentifierString") or item.get("testName") or "?"
                                for item in (report or {}).get("testFailures") or []))
    if stage.code == 124:
        return "failure", "%s passed its %ss limit" % (stage.name, stage.limit), counts, failed
    if report is None or any(type(value) is not int for value in counts.values()):
        # The exit code alone still tells a failure; a pass needs its counts.
        return ("failure" if stage.code else "error"), "%s result unreadable" % stage.name, counts, failed
    if counts["failedTests"] or report.get("result") == "Failed":
        return "failure", "%s: %s" % (stage.name, ", ".join(failed) or "failed"), counts, failed
    if counts["totalTestCount"] - counts["skippedTests"] <= 0:
        return "failure", "%s ran no test" % stage.name, counts, failed
    if stage.code:
        return "failure", "%s exited %s" % (stage.name, stage.code), counts, failed
    return "success", "", counts, failed


def first_errors(text, limit=6):
    lines = [line.strip() for line in text.splitlines()
             if re.search(r"(:\d+:\d+: error:|^\s*error:|^ld: |Undefined symbols|Testing failed)", line)]
    return list(dict.fromkeys(line[:300] for line in lines))[:limit]


def gate_env(extra=None):
    env = dict(os.environ)
    env.setdefault("C11_GHOSTTY_HELPER_CACHE", str(Path.home() / ".cache/c11/ghostty-helper"))
    env.update(extra or {})
    return env


def write_verdict(out, verdict):
    temporary = out / "verdict.json.tmp"
    temporary.write_text(json.dumps(verdict, indent=1, sort_keys=True) + "\n")
    temporary.replace(out / "verdict.json")


def build(repo, derived, out):
    """The one build. Its output also goes to our stdout, where the poller looks for a stale cache."""
    stage = Stage("build", build_argv(derived), out / "build.log", repo, gate_env(), BUILD_LIMIT_S)
    finish([stage])
    with stage.log.open("rb") as log:
        shutil.copyfileobj(log, sys.stdout.buffer)
    sys.stdout.flush()
    return stage


def run_gate(repo, base, head, derived, out, full=False):
    out.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    times = Path(derived).parent / "test-times.json"  # beside the caches, so it is kept with them
    plan = make_plan(repo, base, head, read_times(times))
    if full and plan["mode"] != "full":
        plan.update(mode="full", reason="the whole suite was asked for", logic=[], scripts=True)
    (out / "plan.json").write_text(json.dumps(plan, indent=1, sort_keys=True) + "\n")
    verdict = {"state": "error", "detail": "", "mode": plan["mode"], "reason": plan["reason"], "head": head,
               "host_after_merge": plan["host_after_merge"],
               "base": base, "plan_seconds": round(time.monotonic() - started, 3), "build_seconds": 0.0,
               "test_seconds": 0.0, "stages": {}, "counts": {}, "flaky": [],
               "logic_classes": len(plan["logic"]) or None, "tests_run": 0,
               "logic_after_merge": plan.get("logic_after_merge", [])}
    say("mode=%s: %s" % (plan["mode"], plan["reason"]))
    say("logic classes: %s; near this change but run after merge: %s logic, %s host"
        % (len(plan["logic"]) or plan["mode"], len(plan.get("logic_after_merge", [])), len(plan["host_after_merge"])))
    if plan["mode"] == "none":
        verdict.update(state="success", detail=plan["reason"])
        write_verdict(out, verdict)
        return 0
    skips = quarantined(repo)
    built = build(repo, derived, out)
    verdict["build_seconds"] = built.seconds
    if built.code:
        errors = first_errors(built.text())
        verdict.update(state="failure", detail="build failed: " + (errors[0] if errors else "exit %s" % built.code),
                       errors=errors)
        write_verdict(out, verdict)
        return 1

    products = newest_xctestrun(derived)
    debug = Path(derived) / "Build/Products/Debug"
    cli = debug / "c11"
    began = time.monotonic()
    tests = [Stage("logic", test_argv(derived, products, LOGIC, plan["logic"], skips, out / "logic.xcresult",
                                      LOGIC_WORKERS), out / "logic.log", repo, gate_env(), TEST_LIMIT_S,
                   out / "logic.xcresult")]
    scripts, missing = [], []
    if plan["scripts"]:
        env = gate_env({"C11_CLI_BIN": str(cli), "C11_CLI": str(cli), "C11_TEST_CLI": str(cli)})
        own_list = Path(repo) / "scripts/c11-pr-gate.py"
        for script, extra in CLI_SCRIPTS:
            if not (Path(repo) / script).is_file():
                # Dropping a script is a change to this list too; without it, the script was lost.
                # A head from before this gate has no list, and lost only what its base had.
                if (script in own_list.read_text() if own_list.is_file()
                        else git(repo, "ls-tree", "--name-only", base, script)):
                    missing.append("%s is missing" % script)
            else:
                scripts.append(Stage(script, ["/usr/bin/python3", script, *(item.format(cli=cli) for item in extra)],
                                     out / (Path(script).stem + ".log"), repo, env, SCRIPT_LIMIT_S))
    logic, broken_early = tests[0], []

    def look():
        """More failures than a retry could settle: this head is red, so stop here and say so."""
        failed = results(logic.text(), "failed") if logic.code is None else []
        if len(failed) > RETRY_LIMIT:
            broken_early.extend(failed)
            stop_tree(logic.process)

    finish(tests + scripts, look)
    failures, errors = list(missing), []
    learn_times(times, logic.text())
    if broken_early:
        state, failed = "failure", broken_early
        detail = "stopped after %s failures: %s" % (len(failed), ", ".join(failed))
        counts = {"totalTestCount": None, "skippedTests": None, "failedTests": len(failed)}
    else:
        state, detail, counts, failed = judge_tests(logic)
    verdict["counts"]["logic"] = counts
    # One retry of the failed tests, alone and at once: what then passes is named as flaky in the
    # status, never hidden. It needs a result that names every failure; anything else stays red.
    retries = []
    named = [re.fullmatch(r"(\w+/test\w+)(?:\(\))?", name) for name in failed]
    settled = all(named) and len(failed) == counts["failedTests"]
    again_ids = [match.group(1) for match in named if match]
    if state == "failure" and settled and 0 < len(again_ids) <= RETRY_LIMIT and logic.code != 124:
        retries.append(Stage("logic-retry", test_argv(derived, products, LOGIC, again_ids, skips,
                                                      out / "logic-retry.xcresult"), out / "logic-retry.log", repo,
                             gate_env(), RETRY_LIMIT_S, out / "logic-retry.xcresult"))
    broken = [stage for stage in scripts if stage.code]
    if broken and len(broken) <= RETRY_LIMIT:
        retries += [Stage(stage.name + " (retry)", stage.argv, stage.log.with_suffix(".retry.log"), repo, stage.env,
                          SCRIPT_LIMIT_S) for stage in broken]
    finish(retries)
    again = {stage.name: stage for stage in retries}
    if "logic-retry" in again:
        second, _detail, second_counts, _failed = judge_tests(again["logic-retry"])
        verdict["counts"]["logic-retry"] = second_counts
        passed = results(again["logic-retry"].text(), "passed")
        if second == "success" and set(passed) >= set(again_ids):
            state = "success"
            verdict["flaky"] += again_ids
        else:
            state = "failure"  # `detail` keeps the first run's failures
    if state != "success":
        (failures if state == "failure" else errors).append(detail)
    for stage in broken:
        retry = again.get(stage.name + " (retry)")
        if retry is not None and retry.code == 0:
            verdict["flaky"].append(Path(stage.name).name)
            continue
        tail = (retry or stage).text().strip().splitlines()[-1:] or [""]
        failures.append("%s exited %s: %s" % (stage.name, stage.code, tail[0][:160]))
    verdict["test_seconds"] = round(time.monotonic() - began, 3)
    verdict["tests_run"] = (counts["totalTestCount"] or 0) - (counts["skippedTests"] or 0)
    verdict["stages"] = {stage.name: stage.seconds for stage in tests + scripts + retries}
    verdict["state"] = "failure" if failures else "error" if errors else "success"
    verdict["detail"] = "; ".join(failures or errors)[:2000]
    write_verdict(out, verdict)
    for line in failures + errors:
        say("%s: %s" % (verdict["state"], line))
    say("%s: build %ss, tests %ss" % (verdict["state"], verdict["build_seconds"], verdict["test_seconds"]))
    return 0 if verdict["state"] == "success" else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("action", choices=("plan", "run", "warm"))
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    parser.add_argument("--base")
    parser.add_argument("--head")
    parser.add_argument("--full", action="store_true", help="skip choosing: run the whole logic suite")
    parser.add_argument("--derived", type=Path)
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    repo = args.repo.resolve()
    if args.action != "warm" and not (args.base and args.head):
        parser.error("%s needs --base and --head" % args.action)
    if args.action == "plan":
        print(json.dumps(make_plan(repo, args.base, args.head), indent=1, sort_keys=True))
        return 0
    if not (args.derived and args.out):
        parser.error("%s needs --derived and --out" % args.action)
    out = args.out.resolve()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    try:
        if args.action == "warm":
            out.mkdir(parents=True, exist_ok=True)
            return build(repo, args.derived.resolve(), out).code
        return run_gate(repo, args.base, args.head, args.derived.resolve(), out, full=args.full)
    except (OSError, ValueError, Unsure, subprocess.SubprocessError) as error:
        write_verdict(out, {"state": "error", "detail": "%s: %s" % (type(error).__name__, str(error)[:300]),
                            "mode": "unknown"})
        say("error: %s" % error)
        return 1
    finally:
        stop_all()


if __name__ == "__main__":
    sys.exit(main())
