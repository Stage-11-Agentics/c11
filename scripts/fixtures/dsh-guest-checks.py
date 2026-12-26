#!/usr/bin/python3 -u
"""Checks that c11 and one DeepSeek Harness release work together, run inside a sandbox guest.

The guest already runs c11 and has `dsh` on the scripted model (dsh-shim.sh, dsh-mock-llm.mjs), so a
check needs no key and no network. scripts/c11-dsh-lane.py runs all of them.

    GUEST_APP=<c11.app> GUEST_SOCKET=<socket> [GUEST_DSOCK=<socket>] [GUEST_LOG=<file>] [DSH_EXPECTED=<version>] \
        dsh-guest-checks.py [--results <file.jsonl>] [name ...]
    dsh-guest-checks.py --list

To add a check, write a function under @check with one sentence on what it proves. It makes the panels
it needs, calls expect() for each fact, and gets a second try when it fails, so it must not depend on
another check. Everything it prints goes to the run's log. The results file gets one row per check and
a last row {"done": true}; without that row the run did not finish. After four failures the rest are left out.

Exit 0 when every check passed, 1 when one failed.
"""
import datetime
import glob
import json
import os
import plistlib
import re
import signal
import subprocess
import sys
import threading
import time

APP, SOCK = os.environ.get("GUEST_APP", ""), os.environ.get("GUEST_SOCKET", "")
CLI = APP + "/Contents/Resources/bin/c11"
HOME = os.path.expanduser("~")
WORK, BRIEFS = HOME + "/c11-sandbox/work", HOME + "/c11-sandbox/briefs"
FIXTURES = HOME + "/c11-sandbox/agents/dsh"
RUNTIME = HOME + "/Library/Application Support/c11/runtime/dsh"
DSH = r"@deepseek-ai/dsh/lib/bin\.js"
CHECKS = []
ENOUGH = 4  # failed checks after which the rest are left out: the release is red, and the guest is needed
opened = []  # panels the running check made; closed after it


class Failed(Exception):
    pass


def check(proves, seconds=90):
    def add(fn):
        CHECKS.append((fn.__name__, proves, seconds, fn))
        return fn
    return add


def expect(fact, good, note=""):
    print(f"  {'ok' if good else 'NOT'}  {fact}  {note}")
    if not good:
        raise Failed(f"{fact}{': ' + str(note) if note else ''}")


# ---------------------------------------------------------------- c11

def c(*args, quiet=False, timeout=60):
    r = subprocess.run([CLI, "--socket", SOCK, *args], capture_output=True, text=True, timeout=timeout,
                       stdin=subprocess.DEVNULL)
    if not quiet:
        print(f"$ c11 {' '.join(args)!s:.300}\n  exit {r.returncode}: {(r.stdout + r.stderr).strip()[:600]}")
    return r


def cj(*args):
    try:
        return json.loads(c(*args, quiet=True).stdout)
    except ValueError:
        return {}


def screen(panel, lines=60):
    return c("read-screen", "--panel", panel, "--lines", str(lines), quiet=True).stdout


def last_line(panel):
    return screen(panel).rstrip("\n").split("\n")[-1].rstrip()


def row(panel):
    for r in cj("fleet", "--json").get("panels", []):
        if panel in (r.get("panel_ref"), r.get("panel_id")):
            return r
    return {}


def session(panel):
    return (cj("conversation", "get", "--panel", panel, "--json").get("active") or {}).get("id")


def wait(what, fn, seconds=30, every=0.4):
    """fn()'s first true value, or a failed check."""
    end = time.time() + seconds
    while time.time() < end:
        value = fn()
        if value:
            return value
        time.sleep(every)
    raise Failed(f"nothing after {seconds} s: {what}")


def replied(panel, text, seconds=40):
    return wait(f"the reply {text!r}", lambda: "• " + text in screen(panel, 200), seconds)


def ready(panel, seconds=10):
    return wait("an empty prompt", lambda: last_line(panel) == "›", seconds)


def focus(panel):
    c("focus-panel", "--panel", panel, quiet=True)


def close(panel):
    c("close-panel", "--panel", panel, quiet=True)


def launch(title, script, *extra):
    """An agent panel whose brief is `script`, the way an operator's agent would start one."""
    path = f"{BRIEFS}/{title}-{time.time_ns()}.md"
    with open(path, "w") as f:
        f.write(script + "\n")
    out = c("launch-agent", "--type", "dsh", "--title", title, "--prompt-file", path, "--cwd", WORK, "--json", *extra)
    made = json.loads(out.stdout or "{}")
    panel = made.get("panel_ref")
    if not panel:
        raise Failed("launch-agent made no panel")
    opened.append(panel)
    return panel, made


def dsh_panel(title, *extra):
    """A dsh panel at an empty prompt."""
    panel, _ = launch(title, "MOCK:SAY ready", *extra)
    replied(panel, "ready")
    ready(panel)
    return panel


def shell(command=None):
    made = json.loads(c("--id-format", "both", "new-panel", "--no-focus", "--json").stdout or "{}")
    panel = made.get("panel_ref") or made.get("surface_ref")
    if not panel:
        raise Failed("new-panel made no panel")
    opened.append(panel)
    time.sleep(1.5)
    if command:
        c("send", "--panel", panel, command)
    return panel


# ---------------------------------------------------------------- processes

def processes(pattern):
    out = subprocess.run(["ps", "-axo", "pid=,ppid=,command="], capture_output=True, text=True).stdout
    return [line.strip() for line in out.split("\n") if re.search(pattern, line) and "dsh-guest-checks" not in line]


def alive(pid):
    return str(pid) in [line.split()[0] for line in processes(DSH)]


def dsh_process(panel):
    """(pid, command and environment) of the dsh whose environment names this panel."""
    panel_id = (row(panel).get("panel_id") or panel).upper()
    for line in processes(DSH):
        pid = line.split()[0]
        env = subprocess.run(["ps", "-wwEo", "command=", "-p", pid], capture_output=True, text=True).stdout
        if panel_id in env.upper() and "bin.js web" in env.replace(" --profile", ""):
            return int(pid), env
    return None, ""


class Lifecycle:
    """A panel's lifecycle, sampled until done(): the changes, in order."""

    def __init__(self, panel):
        self.panel, self.seen, self.going = panel, [], True
        self.thread = threading.Thread(target=self.sample, daemon=True)
        self.thread.start()

    def sample(self):
        while self.going:
            value = row(self.panel).get("lifecycle")
            if value and self.seen[-1:] != [value]:
                self.seen.append(value)
            time.sleep(0.25)

    def done(self):
        self.going = False
        self.thread.join()
        return self.seen


# ---------------------------------------------------------------- the checks, in the order they run

@check("the staged dsh starts at all, and is the release under test", 60)
def version():
    out = subprocess.run(["/usr/local/bin/dsh", "--version"], capture_output=True, text=True, timeout=50)
    said = (out.stdout + out.stderr).strip()
    expect("dsh --version answers", out.returncode == 0 and said, said[-300:])
    expect("it is the release under test", os.environ.get("DSH_EXPECTED", "") in said, said[:80])


@check("launch-agent starts dsh, it does its brief, and c11 shows the agent, its model and working, then idle")
def launch_agent():
    built = f"{WORK}/built-{time.time_ns()}.txt"
    panel, made = launch("launch", f"MOCK:RUN echo built > {built}\nMOCK:SLOW 12 250", "--delegated")
    watch = Lifecycle(panel)
    try:
        wait("the long reply", lambda: "slow 12" in screen(panel), 60)
        wait("the end of the turn", lambda: row(panel).get("lifecycle") != "working", 10)
        time.sleep(1)
    finally:
        seen = watch.done()
    r = row(panel)
    expect("no warning", not made.get("warnings"), made.get("warnings"))
    expect("the chip says dsh", r.get("agent_type") == "dsh", r.get("agent_type"))
    expect("the chip names the model", r.get("model_label") == "fixture" or r.get("model") == "c11mock/fixture",
           f"{r.get('model')} {r.get('model_label')}")
    expect("the brief ran", os.path.exists(built))
    expect("working, then not", "working" in seen and seen[-1] != "working", seen)


@check("c11 send reaches the prompt and is confirmed, and never lands on a half-typed line")
def send():
    panel = dsh_panel("send")
    for i in range(6):
        text = ("MOCK:RUN echo " + "q" * 215 + " t%d" if i % 2 else "MOCK:SAY t%d") % i
        out = c("send", "--panel", panel, text)
        expect(f"send {i} is confirmed", out.returncode == 0 and "delivered, submitted" in out.stdout + out.stderr)
        wait(f"send {i} to run", lambda: f"t{i}" in screen(panel, 12) and last_line(panel) == "›", 15)
    c("send", "--panel", panel, "--no-submit", "half a draft")
    wait("the draft", lambda: last_line(panel) == "› half a draft", 5)
    out = c("send", "--panel", panel, "MOCK:SAY must-not-arrive")
    expect("a send over a draft is refused", out.returncode != 0)
    wait("the draft again", lambda: last_line(panel) == "› half a draft", 10)
    expect("nothing was sent", "must-not-arrive" not in screen(panel))


def mailed(panel, body):
    """Sends `body` to the panel from another one; returns a function giving that panel's rings since: (route, native failure)."""
    panel_id = (row(panel).get("panel_id") or "").lower()
    expect("fleet names the panel", panel_id)
    name = f"dsh-{time.time_ns()}"
    c("set-metadata", "--panel", panel, "--key", "mailbox.address", "--value", name, "--type", "string")

    def rows():
        found = []
        for log in glob.glob(HOME + "/Library/Application Support/c11*/**/_dispatch.log", recursive=True):
            with open(log, errors="replace") as f:
                found += [json.loads(line) for line in f if '"outcome":"doorbell"' in line.replace(" ", "")]
        found = [r for r in found if (r.get("recipient_panel") or "").lower() == panel_id]
        return [r for r in found if r.get("reason") != "started"]  # each ring is logged as it starts, then as it goes in

    before = len(rows())
    shell(f"c11 mailbox send --to {name} --body '{body}'")
    return lambda: [(r.get("route"), r.get("native_failure") or r.get("reason")) for r in rows()[before:]]


@check("mail reaches an idle agent as a message of its own, once, and a half-typed line stays")
def native_mail():
    panel = dsh_panel("native")
    c("send", "--panel", panel, "--no-submit", "half a draft")
    rings = mailed(panel, "MAIL-BODY-41")
    wait("the mail", lambda: "MAIL-BODY-41" in screen(panel, 200), 30)
    time.sleep(4)
    expect("it came over the native route, once", rings() and [r[0] for r in rings()] == ["dsh_plugin"], rings())
    expect("the draft is still there", last_line(panel) == "› half a draft", last_line(panel))


@check("with native mail off, mail waits for a half-typed line, then wakes the agent, which reads it")
def typed_mail():
    panel = shell(f"cd {WORK} && C11_DSH_NATIVE_MAIL_DISABLED=1 DSH_PERMISSION_MODE=danger-full-access dsh web --no-open --port 0")
    ready(panel, 40)
    c("send", "--panel", panel, "MOCK:SAY ready")
    replied(panel, "ready")
    ready(panel)
    c("send", "--panel", panel, "--no-submit", "half a draft")
    rings = mailed(panel, "MAIL-BODY-42")
    time.sleep(4)
    expect("the draft is left alone", last_line(panel) == "› half a draft" and "MAIL-BODY-42" not in screen(panel))
    c("send-key", "--panel", panel, "ctrl+u")
    wait("the mail", lambda: "MAIL-BODY-42" in screen(panel, 200), 45)
    expect("nothing went over the native route", "dsh_plugin" not in [r[0] for r in rings()], rings())


@check("dsh outlives a c11 quit, and takes a prompt in the reopened app", 150)
def quit_and_reopen():
    panel = dsh_panel("reopen")
    panel_id, (pid, _) = row(panel).get("panel_id"), dsh_process(panel)
    expect("dsh is running", pid)
    binary = re.escape(APP) + r"/Contents/MacOS/"
    for line in processes(binary):
        os.kill(int(line.split()[0]), signal.SIGTERM)
    wait("the app to quit", lambda: not processes(binary), 30)
    expect("dsh is still running", alive(pid))
    user = os.environ.get("USER", "admin")
    env = {"HOME": HOME, "USER": user, "LOGNAME": user, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin",
           "TMPDIR": os.environ.get("TMPDIR", "/tmp"), "C11_SOCKET_MODE": "automation", "C11_ALLOW_SOCKET_OVERRIDE": "1",
           "C11_SOCKET": SOCK, "C11_SOCKET_PATH": SOCK, "C11_QA_LAUNCH": "resume"}
    for name, given in (("CMUXD_UNIX_PATH", "GUEST_DSOCK"), ("C11_DEBUG_LOG", "GUEST_LOG")):
        if os.environ.get(given):
            env[name] = os.environ[given]
    with open(APP + "/Contents/Info.plist", "rb") as f:
        executable = APP + "/Contents/MacOS/" + plistlib.load(f)["CFBundleExecutable"]
    with open("/tmp/c11-reopened.out", "a") as out:
        subprocess.Popen(["nohup", executable], env=env, stdout=out, stderr=subprocess.STDOUT, start_new_session=True)
    wait("the socket", lambda: c("ping", quiet=True).returncode == 0, 60)
    wait("the prompt", lambda: "›" in screen(panel_id), 40)
    time.sleep(3)
    expect("the same dsh", dsh_process(panel_id)[0] == pid)
    c("send", "--panel", panel_id, "MOCK:SAY after-reopen")
    replied(panel_id, "after-reopen", 20)


@check("a killed dsh resumes the same session, and still reports its turns")
def resume():
    # Delegated: c11 shows an unread turn-end notice before it shows "working", and nobody reads one here.
    panel = dsh_panel("resume", "--delegated")
    before, (pid, _) = session(panel), dsh_process(panel)
    expect("c11 knows the session", before)
    os.kill(pid, signal.SIGKILL)
    time.sleep(4)
    c("conversation", "resume", "--panel", panel)
    wait("the resumed session", lambda: "resumed session" in screen(panel) and last_line(panel) == "›", 40)
    now, (new, _) = session(panel), dsh_process(panel)
    expect("the same session in a new process", now == before and new and new != pid, f"{before} -> {now}")
    watch = Lifecycle(panel)
    c("send", "--panel", panel, "MOCK:SLOW 6 250")
    try:
        wait("the reply", lambda: "slow 6" in screen(panel), 20)
        time.sleep(1)
    finally:
        seen = watch.done()
    expect("working, then not", "working" in seen and seen[-1] != "working", seen)


@check("dsh still runs when c11's plugin throws, and runs without it when it is switched off", 150)
def broken_plugin():
    path = APP + "/Contents/Resources/bin/dsh-c11.mjs"
    with open(path) as f:
        good = f.read()
    broken = {"on apply": good.replace("export function apply(", "export function apply() { throw new Error('CHECK') }\nfunction unused(", 1),
              "on load": "throw new Error('CHECK')\n" + good}
    try:
        for when, text in broken.items():
            expect(f"the plugin can be broken {when}", text != good)
            with open(path, "w") as f:
                f.write(text)
            panel = shell("dsh web --no-open --port 0")
            url = wait(f"dsh's address with a plugin that throws {when}",
                       lambda: re.search(r"http://(?:localhost|127\.0\.0\.1):(\d+)", screen(panel)), 30)
            code = subprocess.run(["curl", "-s", "-o", "/dev/null", "-w", "%{http_code}", f"http://127.0.0.1:{url[1]}/"],
                                  capture_output=True, text=True).stdout
            expect(f"dsh serves with a plugin that throws {when}", code in ("200", "302", "303", "401"), code)
            close(panel)
    finally:
        with open(path, "w") as f:
            f.write(good)
    panel = shell("C11_DSH_HOOKS_DISABLED=1 dsh web --no-open --port 0")
    wait("dsh without the plugin", lambda: dsh_process(panel)[0], 20)
    time.sleep(5)
    pid, env = dsh_process(panel)
    expect("no plugin and no prompt", pid and "dsh-c11.patch.yml" not in env.split(" PATH=")[0] and "›" not in screen(panel))


@check("a dsh that the agent starts in its own shell leaves the panel's marks alone")
def nested():
    panel = dsh_panel("nested")
    before, name = row(panel), session(panel)
    c("send", "--panel", panel, "MOCK:RUN dsh headless 'MOCK:SAY nested-ok'")
    wait("the nested dsh", lambda: screen(panel).count("nested-ok") >= 2 and last_line(panel) == "›", 60)
    wait("the end of the turn", lambda: row(panel).get("lifecycle") != "working", 10)
    time.sleep(2)
    after = row(panel)
    changed = [k for k in ("agent_type", "model", "lifecycle", "flag", "mailbox_address") if before.get(k) != after.get(k)]
    expect("nothing on the panel changed", not changed and session(panel) == name, changed)


@check("dsh's sign-in token is never on the screen or in a process list")
def token():
    panel = dsh_panel("token")
    before = screen(panel, 2000).replace("token=[withheld]", "")
    expect("no token on the screen", "token=" not in before)
    c("send", "--panel", panel, "/url")
    wait("the bare address", lambda: "needs a sign-in" in screen(panel, 40).replace("\n", " "), 10)
    expect("no token after /url", "token=" not in screen(panel, 2000).replace("token=[withheld]", ""))
    expect("no token in a process's arguments", not processes(r"token="))


@check("closing the panel ends its dsh")
def close_panel():
    panel = dsh_panel("close")
    pid, _ = dsh_process(panel)
    expect("dsh is running", pid)
    close(panel)
    wait("dsh to end", lambda: not alive(pid), 12, 0.2)


def tree(*args):
    return cj("--id-format", "both", "tree", *args, "--json")


def area_of(panel):
    found = []

    def look(node, area=None):
        if isinstance(node, dict):
            area = (node.get("ref") or area) if "panels" in node else area
            if node.get("ref") == panel:
                found.append(area)
            node = list(node.values())
        for item in node if isinstance(node, list) else []:
            look(item, area)
    look(tree("--all"))
    if not found or not found[0]:
        raise Failed("the panel's area is not in the tree")
    return found[0]


def areas():
    found = []

    def look(node):
        if isinstance(node, dict):
            if str(node.get("ref", "")).startswith("area:") and node["ref"] not in found:
                found.append(node["ref"])
            node = list(node.values())
        for item in node if isinstance(node, list) else []:
            look(item)
    look(tree())
    return found


def columns(pid):
    tty = subprocess.run(["ps", "-o", "tty=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return int(subprocess.run(["stty", "-f", "/dev/" + tty, "size"], capture_output=True, text=True).stdout.split()[1])


def push(area, pid, way, done, tries=12):
    """Resize until done(columns), or until two resizes in a row change nothing."""
    now, still = columns(pid), 0
    while tries and still < 2 and not done(now):
        c("resize-pane", "--pane", area, way, "--amount", "60", quiet=True)
        time.sleep(0.3)
        new = columns(pid)
        still, now, tries = still + 1 if new == now else 0, new, tries - 1
    return now


@check("output and a half-typed line both survive narrowing and widening the panel while dsh writes", 180)
def resize():
    panel = dsh_panel("resize")
    focus(panel)
    time.sleep(1)
    pid, _ = dsh_process(panel)
    if columns(pid) > 150:
        made = json.loads(c("--id-format", "both", "new-split", "right", "--panel", panel, "--allow-undersized", "--json").stdout or "{}")
        opened.extend(p for p in (made.get("panel_ref") or made.get("surface_ref"),) if p)
        time.sleep(2)
    # The border on this area's right moves right by this area, and left by its right-hand neighbour.
    area = area_of(panel)
    wide, hand = push(area, pid, "-R", lambda n: False), {"-R": area}
    for other in [a for a in areas() if a != area]:
        c("resize-pane", "--pane", other, "-L", "--amount", "60", quiet=True)
        time.sleep(0.4)
        if columns(pid) < wide:
            hand["-L"] = other
            break
    expect("the panel can be narrowed", "-L" in hand)
    narrow = push(hand["-L"], pid, "-L", lambda n: False)
    size = (wide + narrow) // 2 - 4
    draft = ("draft " + "0123456789" * 30)[:size - 5] + " tail"
    push(hand["-R"], pid, "-R", lambda n: n > size + 8)
    echo = [f"echo {i:03d}-{'abcdefghij' * 5}-end{i:03d}; sleep 0.2" for i in range(1, 91)]
    c("send", "--panel", panel, "\n".join("MOCK:RUN " + e for e in echo) + "\nMOCK:SAY finished")
    wait("the output to start", lambda: "◦ bash: echo 001-" in screen(panel, 300), 20)
    c("send", "--panel", panel, "--no-submit", draft)
    time.sleep(0.6)
    for _ in range(2):
        for way, done in (("-L", lambda n: n < size - 8), ("-R", lambda n: n > size + 8)):
            now = push(hand[way], pid, way, done)
            expect("the size changed", done(now), f"{way} {now}")
            time.sleep(0.6)
    expect("dsh was still writing", "• finished" not in screen(panel, 40))
    wait("the end of the output", lambda: "• finished" in screen(panel, 40), 60)
    text = screen(panel, 3000)
    got = [line.rstrip() for line in text.split("\n") if "◦ bash: echo" in line]
    # read-screen gives the one line that crosses the top of the visible screen as two rows, in any panel.
    whole = "".join("◦ bash: " + e for e in echo) in "".join(line.rstrip() for line in text.split("\n"))
    expect("every line once, in order, none joined", len(got) == 90 and all(g.startswith("◦ bash: echo") for g in got) and whole, len(got))
    expect("the draft is whole", draft in text.replace("\n", ""))


@check("an MCP server that writes to its error stream does not write over the prompt")
def noisy_server():
    path = HOME + "/.dsh/cordis.patch.yml"
    os.makedirs(HOME + "/.dsh", exist_ok=True)
    old = open(path).read() if os.path.exists(path) else "[]\n"
    with open(FIXTURES + "/dsh-stderr-mcp.patch.yml") as f, open(path, "w") as out:
        out.write(f.read())
    try:
        panel = dsh_panel("noisy")
        c("send", "--panel", panel, "--no-submit", "typed while it talks")
        focus(panel)
        time.sleep(8)
        pid, _ = dsh_process(panel)
        said = "".join(open(p, errors="replace").read() for p in glob.glob(f"{RUNTIME}/launch/{pid}.*/stderr.log"))
        expect("the server did write", said.count("MCP-STDERR") >= 3, said.count("MCP-STDERR"))
        expect("not on the screen", "MCP-STDERR" not in screen(panel))
        expect("the prompt is whole", last_line(panel) == "› typed while it talks", last_line(panel))
    finally:
        with open(path, "w") as out:
            out.write(old)


@check("a scheduled task runs once with two panels open, and survives its panel closing", 240)
def schedule():
    def task(seconds, title):
        at = datetime.datetime.fromtimestamp(time.time() + seconds, datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        return "MOCK:CALL schedule_create " + json.dumps({
            "title": title, "prompt": f"hello from {title}", "rrule": f"DTSTART:{at}\nRRULE:FREQ=DAILY;COUNT=1", "target": "new_once"})

    def delivered(session_id):
        """title -> how often dsh's own record says it ran."""
        try:
            with open(f"{RUNTIME}/sessions/{session_id}/schedule.json") as f:
                tasks = json.load(f)["tables"]["tasks"].values()
        except OSError:
            return {}
        return {t["record"]["title"]: len((t.get("deliveryHistory") or {}).get("records", [])) for t in tasks}

    def sessions():
        return set(glob.glob(HOME + "/.dsh/sessions/*/*"))

    first, _ = launch("schedule-a", task(25, "alpha") + "\n" + task(50, "late"))
    wait("two tasks", lambda: screen(first).count("◦ schedule_create") == 2 and last_line(first) == "›", 40)
    second = dsh_panel("schedule-b")
    mine, other, before = session(first), session(second), sessions()
    wait("the first task", lambda: delivered(mine).get("alpha"), 40)
    time.sleep(5)
    expect("it ran once, from one panel", delivered(mine).get("alpha") == 1 and not delivered(other) and len(sessions() - before) == 1,
           f"{delivered(mine)} {delivered(other)} {len(sessions() - before)}")
    pid, _ = dsh_process(first)
    close(first)
    wait("dsh to end", lambda: not alive(pid), 12)
    time.sleep(20)
    expect("nothing runs while its panel is closed", delivered(mine).get("late") == 0, delivered(mine))
    again = shell(f"cd {WORK} && DSH_PERMISSION_MODE=danger-full-access C11_DSH_SESSION={mine} dsh web --no-open --port 0")
    wait("the resumed session", lambda: "resumed session" in screen(again), 40)
    wait("the second task", lambda: delivered(mine).get("late"), 25)
    time.sleep(5)
    expect("it ran once after the resume", delivered(mine).get("late") == 1 and len(sessions() - before) == 2, delivered(mine))


# Last: a default browser that opens instead covers c11's window.
@check("dsh web typed by hand keeps its own port and opens its page once, in a panel only the operator can use, with c11's prompt unless switched off")
def typed_by_hand():
    def pages():
        found = {}

        def look(node):
            if isinstance(node, dict):
                if node.get("type") == "browser" and ":3080" in str(node.get("url")):
                    found[node.get("ref")] = node
                node = list(node.values())
            for item in node if isinstance(node, list) else []:
                look(item)
        look(tree("--all"))
        return found

    for off in (False, True):
        for left in pages():  # by a try that failed
            close(left)
        wait("no page to be open yet", lambda: not pages(), 10)
        wait("port 3080 to be free", lambda: not subprocess.run(["lsof", "-nP", "-iTCP:3080", "-sTCP:LISTEN"], capture_output=True, text=True).stdout, 12)
        panel = shell(("C11_DSH_CONSOLE_DISABLED=1 " if off else "") + "dsh web")
        focus(panel)
        pid = wait("dsh", lambda: dsh_process(panel)[0], 20)
        listening = wait("port 3080", lambda: subprocess.run(["lsof", "-nP", "-iTCP:3080", "-sTCP:LISTEN"], capture_output=True, text=True).stdout, 20)
        expect("dsh has port 3080", str(pid) in listening)
        # The title is the page's own, so a panel that could not load it does not count.
        page = wait("dsh's page in a c11 panel", lambda: next((r for r, p in pages().items() if p.get("title") == "DeepSeek Harness"), None), 15)
        opened.append(page)
        refused = c("browser", "--panel", page, "snapshot")
        expect("no agent can read the page", refused.returncode != 0 and "operator" in refused.stderr, refused.stderr.strip()[:200])
        if not off:
            c("send", "--panel", panel, "/web")
            wait("/web to show the same page", lambda: "shows this session" in screen(panel).replace("\n", " "), 10)
        time.sleep(3)  # long enough for a second page, dsh's own, to show up
        expect("one page, and no sign-in token in its address", list(pages()) == [page] and "token=" not in str(pages()), pages().keys())
        expect(f"c11's prompt is {'absent' if off else 'there'}", ("›" in screen(panel)) != off)
        close(panel)
        wait("dsh to end", lambda: not alive(pid), 12)
        wait("its page to close", lambda: not pages(), 10)


# ---------------------------------------------------------------- running them

def attempt(name, seconds, fn):
    """None when it passed, else the reason."""
    def late(_signal, _frame):
        raise Failed(f"passed its {seconds} s")
    signal.signal(signal.SIGALRM, late)
    signal.alarm(seconds)
    reason = None
    try:
        fn()
    except Failed as error:
        reason = str(error)
    except Exception as error:  # a check that can't read what it expects has failed too
        reason = f"{type(error).__name__}: {error}"
    finally:
        signal.alarm(0)
    if reason:
        print(f"  FAILED: {reason}")
        for panel in opened[-3:]:
            print(f"--- {panel}\n" + "\n".join("| " + line for line in screen(panel, 40).rstrip().split("\n")[-25:]))
        refused = FIXTURES + "/refused.log"
        if os.path.exists(refused):
            print("--- refused hosts: " + " ".join(sorted(set(open(refused).read().split()))))
    while opened:
        close(opened.pop())
    return reason


def main(argv):
    if argv[:1] == ["--list"]:
        for name, proves, _, _ in CHECKS:
            print(f"{name:16} {proves}")
        return 0
    results = None
    if argv[:1] == ["--results"]:
        results, argv = argv[1], argv[2:]
        open(results, "w").close()
    unknown = set(argv) - {name for name, *_ in CHECKS}
    if unknown or not APP or not SOCK:
        print(f"no such check: {', '.join(sorted(unknown))}" if unknown else "set GUEST_APP and GUEST_SOCKET", file=sys.stderr)
        return 2

    def record(entry):
        if results:
            with open(results, "a") as f:
                f.write(json.dumps(entry) + "\n")

    os.makedirs(WORK, exist_ok=True)
    os.makedirs(BRIEFS, exist_ok=True)
    failed, left_out = 0, []
    for name, proves, seconds, fn in CHECKS:
        if argv and name not in argv:
            continue
        if failed >= ENOUGH:
            left_out.append(name)
            continue
        print(f"===== {name}: {proves}")
        started, reason = time.time(), attempt(name, seconds, fn)
        first = reason
        if reason:
            print("  second try")
            reason = attempt(name, seconds, fn)
        entry = {"check": name, "proves": proves, "ok": reason is None, "seconds": round(time.time() - started, 1)}
        if first:
            entry["reason" if reason else "first_try"] = reason or first
        failed += reason is not None
        record(entry)
        print(f"===== {name}: {'passed' if reason is None else 'FAILED'} in {entry['seconds']} s")
    record({"done": True, "failed": failed, "left_out": left_out})
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
