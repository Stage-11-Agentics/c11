#!/usr/bin/python3
"""guest.py <leg> key=value...: one release-check leg, start to finish, inside a sandbox guest.

Every step waits for the thing it needs (a process, an element on screen, a file) and never for a
fixed time, and nothing outside the guest takes part between the first step and the verdict.
scripts/release-check.py boots the guest, runs this once in its Aqua session and reads verdict.json.

Legs:
  update   the public <from> release installed and opened as a user does, then updated to <version>
           through c11's own Check for Updates and Install and Relaunch, then the smoke
             from=X.Y.Z version=X.Y.Z build=N commit=<sha> helper=<sha256> label=<name>
             feed=standin|public   standin serves kit/new (the staged release) for github.com
             world=<kind>          marker: a process in a 2.x terminal must live through the update
                                   onex: a 1.x world of workspaces must come through the migration
                                   adopted: the migration e2e's c11h world, already on <from> and
                                   running, must live through the update (run= names the e2e's run)
             app=<path>            the installed app (default /Applications/c11.app)

  settle   the app the guest was started with is ready for another script to take over (app=<path>)

Files come from the kit folder this script is in; everything it writes goes to out=<folder>.
Refuses to run anywhere but a sandbox guest. Exit 0 only when every check passed.
"""
import hashlib
import json
import os
import plistlib
import re
import shlex
import shutil
import subprocess
import sys
import threading
import time

KIT = os.path.dirname(os.path.abspath(__file__))
HOME = os.path.expanduser("~")
UI = "/tmp/c11-guest-ui"
REPO_URL = "github.com/Stage-11-Agentics/c11/releases"
FEED_ROOT = "/Users/admin/feed/root/" + REPO_URL
BAR = ("Input was not sent", "Input interrupted", "Input is paused", "Input was cancelled")
UPDATE_LOG = HOME + "/Library/Logs/cmux-update.log"  # the name every shipped c11 writes
STARTED = time.time()
MARKER = "sleep 77770"  # typed on the old version; it must be the same process on the new one

ARGS = {}
CHECKS, STEPS = [], []


class Stop(Exception):
    """A step that the rest depends on failed."""


def sh(*cmd, timeout=60, check=False):
    p = subprocess.run(list(cmd), capture_output=True, text=True, timeout=timeout)
    if check and p.returncode:
        raise Stop(f"{' '.join(cmd)[:120]}: exit {p.returncode}: {(p.stderr or p.stdout).strip()[:300]}")
    return p


def out(name):
    return os.path.join(ARGS["out"], name)


def step(name):
    STEPS.append([name, round(time.time() - STARTED, 1)])
    print(f"[{time.time() - STARTED:6.1f}s] {name}", flush=True)


def check(name, ok, seen=""):
    CHECKS.append({"check": name, "ok": bool(ok), "seen": str(seen)[:400]})
    print(f"{'PASS' if ok else 'FAIL'}  {name}  | {str(seen)[:200]}", flush=True)
    return bool(ok)


def need(name, ok, seen=""):
    if not check(name, ok, seen):
        raise Stop(name)


def wait(what, probe, limit=30.0, every=0.25):
    """The first true value of probe(), or Stop after limit seconds."""
    end = time.time() + limit
    while True:
        value = probe()
        if value:
            return value
        if time.time() >= end:
            raise Stop(f"{what}: not seen in {limit:.0f}s")
        time.sleep(every)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


# ---------------------------------------------------------------- the app on screen

def processes():
    rows = []
    for line in sh("/bin/ps", "-axo", "pid=,ppid=,command=").stdout.splitlines():
        parts = line.split(None, 2)
        if len(parts) == 3:
            rows.append((int(parts[0]), int(parts[1]), parts[2]))
    return rows


def same_binary(command, path):
    command = command[len("/private"):] if command.startswith("/private/tmp/") else command
    return command == path or command.startswith(path + " ")


def app_pid():
    want = ARGS["app"] + "/Contents/MacOS/c11"
    return next((p for p, _, c in processes() if same_binary(c, want)), None)


def holders():
    """Every hc holder, the process that keeps terminals alive. On a Mac that came from c11h they are
    c11h's own, still running after the move, so any app's helper counts."""
    return {p for p, _, c in processes() if "/Contents/Helpers/herdr-core hold" in c and not c.startswith("/bin/")}


def bundle():
    """(version, build, commit) of the installed app, read from disk each time."""
    try:
        with open(ARGS["app"] + "/Contents/Info.plist", "rb") as f:
            info = plistlib.load(f)
    except (OSError, ValueError):
        return ("", "", "")
    return tuple(str(info.get(k, "")) for k in ("CFBundleShortVersionString", "CFBundleVersion", "C11Commit"))


def dump(pid=None):
    pid = pid or app_pid()
    if not pid:
        return []
    try:
        rows = json.loads(sh(UI, "dump", str(pid)).stdout or "[]")
    except (ValueError, subprocess.TimeoutExpired):
        return []
    return rows if isinstance(rows, list) else []


def text(row):
    return " | ".join(str(row.get(k, "")) for k in ("title", "value", "description", "help"))


def shown(needle, role=None, rows=None):
    """The first element on screen (its frame has a size) whose text holds needle."""
    for r in dump() if rows is None else rows:
        f = r.get("frame") or [0, 0, 0, 0]
        if needle.lower() in text(r).lower() and (role is None or r.get("role") == role) and f[2] > 0 and f[3] > 0:
            return r
    return None


def click(row):
    x, y, w, h = row["frame"]
    sh(UI, "click", str(int(x + w / 2)), str(int(y + h / 2)))


def click_when_shown(needle, limit, role="AXButton"):
    row = wait(f"'{needle}' on screen", lambda: shown(needle, role), limit)
    click(row)
    return row


def close_sheets(rows=None):
    for r in dump() if rows is None else rows:
        if r.get("identifier") in ("whatsDifferent.close", "whatsDifferent.done") or r.get("title") == "Got It":
            if r.get("identifier"):
                sh(UI, "press", str(app_pid()), r["identifier"])
            else:
                click(r)
            return True
    return False


def terminals(rows=None):
    """Frames of the terminals on screen, left to right and top to bottom."""
    found = [r["frame"] for r in (dump() if rows is None else rows) if r.get("role") == "AXTextArea" and r.get("frame")]
    return sorted((f for f in found if f[2] > 100 and f[3] > 60), key=lambda f: (f[0], f[1]))


def type_into(frame, line):
    """Click a terminal and type one line into it with HID key events, then Return."""
    x, y, w, h = frame
    sh(UI, "click", str(int(x + w / 2)), str(int(y + h * 0.6)))
    time.sleep(0.3)
    sh(UI, "type", line)
    sh(UI, "key", "36")


def shot(name):
    sh("/usr/sbin/screencapture", "-x", out(name + ".png"), timeout=20)


CAPTURE = threading.Event()


def allow_capture():
    """macOS asks once per guest whether this session may capture the screen, some seconds after the
    first capture, and the question takes the focus from whatever is up. Ask for it at the start, while
    nothing else needs the screen, and answer it; need_capture() then holds the first click for it."""
    shot("0-desktop")

    def allow():
        for pid, _, command in processes():
            if "UserNotificationCenter.app" in command:
                return next((r for r in dump(pid) if r.get("role") == "AXButton" and r.get("title") == "Allow"), None)
    end, last, clicked = time.time() + 60, None, False
    while time.time() < end:
        row = allow()
        if clicked and not row:
            CAPTURE.set()
            return
        # The question slides in, and the button under Allow opens System Settings: click only once it is still.
        if row and row == last:
            click(row)
            clicked = True
        last = row
        time.sleep(0.4)


def need_capture():
    if CAPTURE.wait(25):
        time.sleep(0.5)
    else:
        print("note: macOS did not ask about screen capture", flush=True)


# ---------------------------------------------------------------- the feed

def publish(version, folder):
    """Serve kit/<folder>'s appcast (and its DMG, when there) as the public release feed."""
    src = os.path.join(KIT, folder)
    for name, dest in (("c11-macos.dmg", f"download/v{version}/c11-macos.dmg"),
                       ("appcast.xml", f"download/v{version}/appcast.xml"),
                       ("appcast.xml", "latest/download/appcast.xml")):
        path = os.path.join(FEED_ROOT, dest)
        if name == "c11-macos.dmg" and folder == "old":
            continue  # the feed names the installed version, which nothing downloads
        os.makedirs(os.path.dirname(path), exist_ok=True)
        shutil.copyfile(os.path.join(src, name), path + ".new")
        if sha256(path + ".new") != ARGS[f"{folder}_{'dmg' if name.endswith('.dmg') else 'appcast'}"]:
            raise Stop(f"{folder}/{name} reached the guest with the wrong hash")
        os.replace(path + ".new", path)
    notes = f"{FEED_ROOT}/tag"
    os.makedirs(notes, exist_ok=True)
    with open(f"{notes}/v{version}", "w") as f:
        f.write(f"<!doctype html><title>c11 v{version}</title><p>Served inside a sandbox guest.</p>\n")


def feed_requests():
    try:
        return open("/Users/admin/feed/requests.log").read()
    except OSError:
        return ""


# ---------------------------------------------------------------- readings

def bars(label, settle=0.0):
    """No refused-input bar and nothing reconnecting, on screen and in the unified log. Read over
    `settle` seconds, because a bar that rises a moment after the relaunch counts."""
    end, seen, reads = time.time() + settle, [], 0
    while True:
        rows = dump()
        reads += bool(rows)
        seen += [text(r)[:120] for r in rows if any(b in text(r) for b in BAR)]
        recon = [text(r)[:120] for r in rows if "Reconnecting" in text(r)]
        if time.time() >= end and not (recon and time.time() < end + 10):
            break
        time.sleep(0.4)
    minutes = max(1, int((time.time() - ARGS["relaunched_at"]) / 60) + 1)
    log = sh("/usr/bin/log", "show", "--last", f"{minutes}m", "--info", "--style", "compact", "--predicate",
             'process == "c11" AND (eventMessage CONTAINS "input refused" OR eventMessage CONTAINS "input uncertain")')
    lines = [l for l in log.stdout.splitlines() if "input refused" in l or "input uncertain" in l]
    with open(out(f"bars-{label}.txt"), "w") as f:
        f.write("\n".join(seen + recon + lines) + f"\nreads={reads}\n")
    check(f"{label}: no refused-input bar, nothing reconnecting", reads and not seen and not recon and not lines,
          f"{reads} readings, bars {len(seen)}, reconnecting {len(recon)}, log lines {len(lines)}")


def record(label):
    """The state file a reader can go back to: the bundle, its helper, and every c11 process."""
    helper = ARGS["app"] + "/Contents/Helpers/herdr-core"
    with open(out(f"state-{label}.txt"), "w") as f:
        f.write(f"{time.strftime('%Y-%m-%d %H:%M:%S %Z')} guest\nbundle {' '.join(bundle())}\n"
                f"helper {sha256(helper) if os.path.exists(helper) else 'none'}\n")
        f.write(sh("/bin/zsh", "-c", "/bin/ps -axo pid,ppid,lstart,command | /usr/bin/grep -E "
                   "'Contents/(MacOS/c11|Helpers/herdr-core)|sleep 7777|-zsh' | /usr/bin/grep -v grep").stdout)


def app_logs():
    if os.path.exists(UPDATE_LOG):
        shutil.copyfile(UPDATE_LOG, out("c11-update.log"))
    migration = f"{HOME}/Library/Logs/c11/migration.log"
    if os.path.exists(migration):
        shutil.copyfile(migration, out("migration.log"))
    with open(out("feed-requests.log"), "w") as f:
        f.write(feed_requests())
    sparkle = sh("/usr/bin/log", "show", "--last", "10m", "--info", "--style", "compact", "--predicate",
                 'subsystem BEGINSWITH "org.sparkle-project" OR process CONTAINS "Sparkle" OR process == "Autoupdate" OR process == "Updater"',
                 timeout=90).stdout
    with open(out("sparkle.log"), "w") as f:
        f.write(sparkle)
    return sparkle


# ---------------------------------------------------------------- the update leg

def install():
    if os.path.exists(ARGS["app"]):
        raise Stop(f"{ARGS['app']} exists already")
    dmg, mnt = os.path.join(KIT, "old", "c11-macos.dmg"), "/tmp/c11-old"
    if sha256(dmg) != ARGS["old_dmg"]:
        raise Stop("the public DMG reached the guest with the wrong hash")
    os.makedirs(mnt, exist_ok=True)
    sh("/usr/bin/hdiutil", "attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mnt, dmg, check=True)
    sh("/usr/bin/ditto", mnt + "/c11.app", ARGS["app"], check=True)
    # Ejecting takes about ten seconds and nothing here depends on it.
    subprocess.Popen(["/usr/bin/hdiutil", "detach", mnt], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    sh("/usr/bin/open", ARGS["app"], check=True)


def ready(hc, limit=60):
    """The app has a window with a terminal in it, and on 2.x its hc core holds terminals."""
    wait("c11 process", app_pid, limit)
    if hc:
        wait("hc holder", holders, limit)

    def settled():
        rows = dump()
        if close_sheets(rows):
            return None
        return terminals(rows) and rows
    return wait("a terminal on screen", settled, limit, 0.4)


def update():
    """Check for Updates to the relaunched new version, through the app's own interface."""
    new = (ARGS["version"], ARGS["build"], ARGS["commit"][:9])
    old_pid = app_pid()
    if ARGS["feed"] == "standin":
        publish(ARGS["version"], "new")
    offer = f"Update Available: {ARGS['version']}"
    step("check for updates")
    if not shown(offer):
        p = sh(UI, "menu", str(old_pid), "c11", "Check for Updates")
        if p.returncode:
            raise Stop(f"no Check for Updates menu item: {p.stdout.strip()[:120]}")
    click_when_shown(offer, 60)
    wait("the Install and Relaunch button", lambda: shown("Install and Relaunch", "AXButton"), 30)
    shot("2-offer")
    click_when_shown("Install and Relaunch", 10)
    step("install and relaunch")

    def relaunched():
        pid = app_pid()
        b = bundle()
        return pid if pid and pid != old_pid and (b[0], b[1], b[2][:9]) == new else None
    ARGS["relaunched_at"] = time.time()
    pid = wait(f"c11 {ARGS['version']} running", relaunched, 150)
    step("new version is running")
    check(f"updated to {ARGS['version']} ({ARGS['build']}) {ARGS['commit'][:9]} through Sparkle", True,
          f"c11 {old_pid} to {pid}, bundle {' '.join(bundle())}")


def leg_update():
    world, public = ARGS["world"], ARGS["feed"] == "public"
    onex, adopted = world == "onex", world == "adopted"
    if not public:
        publish(ARGS["from"], "old")
    if not adopted:
        step("install the public " + ARGS["from"])
        install()
    rows = ready(hc=not onex)
    need_capture()
    step(f"{ARGS['from']} is up")
    need(f"public {ARGS['from']} runs", bundle()[0] == ARGS["from"], " ".join(bundle()))

    marker, held = None, set()
    if onex:
        run_typed(terminals(rows)[0], "onex_world.py", "make", "world-made.json", 90)
        made = json.load(open(out("world-made.json")))
        need("a 1.x world was made", len(made["workspaces"]) == 4 and made["panels"] >= 9, json.dumps(made))
        close_sheets()
    else:
        if adopted:
            p = sh("/usr/bin/python3", KIT + "/adopted.py", "before", json.dumps(ARGS), timeout=90)
            need("the adopted world was read before the update", p.returncode == 0, (p.stdout + p.stderr).strip()[-300:])
            show_workspace("Workspace 1")
            rows = dump()
        type_into(terminals(rows)[0], MARKER)
        marker = wait("the marker process", lambda: next(((p, pp) for p, pp, c in processes() if c == MARKER), None), 15)
        held = holders()
    record("before")
    shot("1-before")
    step("ready to update")

    update()
    ready(hc=True)
    helper = sha256(ARGS["app"] + "/Contents/Helpers/herdr-core")
    check("the new helper is the staged one", helper == ARGS["helper"], helper)
    bars("after the relaunch, before typing", settle=4)
    shot("3-after")
    record("after")
    if marker:
        alive = next(((p, pp) for p, pp, c in processes() if c == MARKER), None)
        check("the marker process lived through the update, same pid and shell", alive == marker, f"{marker} then {alive}")
        check("every hc holder lived through the update, same pid", held and held <= holders(), f"{sorted(held)} then {sorted(holders())}")
    step("reattached")

    if onex or adopted:
        visit_all(json.load(open(out("world-made.json")))["workspaces"])
        script = "onex_world.py" if onex else "adopted.py"
        run_typed(terminals()[-1], script, "after", "world-after.json", 240)
        for c in json.load(open(out("world-after.json"))):
            check(c["check"], c["ok"], c["seen"])
        step("the old world was compared")
    run_smoke()
    bars("at the end")
    shot("4-end")
    record("end")
    sparkle = app_logs()
    if public:
        code = sh("/usr/bin/grep", "-c", "c11-release-check", "/etc/hosts").stdout.strip()
        check("the update came from the public feed (no stand-in)", code == "0", f"stand-in host entries: {code}")
    else:
        got = [l for l in feed_requests().splitlines() if f"/v{ARGS['version']}/c11-macos.dmg" in l and " 200 " in l]
        check("Sparkle fetched the staged DMG whole", any("%s/%s B" % ((ARGS["new_length"],) * 2) in l for l in got), got[-1:] or "no request")
    signed = [l for l in (sparkle + open(out("c11-update.log")).read()).splitlines() if "EdDSA" in l]
    check("Sparkle checked the EdDSA signature", any("EdDSA signature is correct" in l for l in signed), signed[-1:] or "no line")


def show_workspace(name):
    """Select a workspace by its sidebar row and see the window take its title."""
    def titled():
        return any(r.get("role") == "AXWindow" and r.get("title") == name for r in dump())

    def row():
        # The row itself where it has an identifier (its description opens with the name), else its title.
        rows = [r for r in dump() if (r.get("frame") or [999])[0] < 352 and r["frame"][1] > 62 and r["frame"][3] > 8]
        return next((r for r in rows if str(r.get("identifier", "")).startswith("sidebar.workspace.") and str(r.get("description", "")).startswith(name + ",")),
                    next((r for r in rows if name in (r.get("title"), r.get("value"), r.get("description"))), None))
    if not titled():
        click(wait(f"the sidebar row of {name}", row, 15))
        wait(f"{name} as the window's title", titled, 10)


def visit_all(names):
    """Every workspace on screen once: a restored one lays out, and shows any bar, only then."""
    for name in [n for n in names if n != "Workspace 1"] + ["Workspace 1"]:
        show_workspace(name)
        wait(f"a terminal in {name}", terminals, 15)
        bars("workspace " + name)
        shot("3-" + re.sub(r"\W+", "-", name.lower()))


def run_typed(frame, script, verb, result, limit):
    """Type one of the kit's scripts into a terminal, so it runs as that terminal's own child and the
    CLI is admitted as it is for an agent there; wait for the file it writes last."""
    launcher = "/tmp/" + script.split(".")[0].replace("_", "-") + "-" + verb
    with open(launcher, "w") as f:
        f.write(f"#!/bin/bash\nexec /usr/bin/python3 {shlex.quote(KIT + '/' + script)} {verb} {shlex.quote(json.dumps(ARGS))}\n")
    os.chmod(launcher, 0o755)
    type_into(frame, launcher)
    wait(f"{script} {verb}'s result", lambda: os.path.exists(out(result)), limit, 0.4)


def run_smoke():
    """smoke.py, typed into a terminal that lived through the update, so it runs as an agent there does."""
    before = terminals()
    # The first one holds the marker process.
    run_typed(before[-1], "smoke.py", "run", "smoke.json", 75)
    for c in json.load(open(out("smoke.json"))):
        check("smoke: " + c["check"], c["ok"], c["seen"])
    step("smoke done")
    # The smoke left one terminal the new version opened; it must take typed input.
    probe, new = "/tmp/typed-into-new-terminal", [f for f in terminals() if f not in before]
    try:
        type_into(wait("the new terminal on screen", lambda: new or [f for f in terminals() if f not in before], 10)[-1], f"echo $$ > {probe}")
        shell = wait("typed input in a new terminal", lambda: os.path.exists(probe) and open(probe).read().strip(), 15)
        check("a terminal opened by the new version takes typed input", shell.isdigit(), f"shell {shell}")
    except Stop as e:
        check("a terminal opened by the new version takes typed input", False, e)


def leg_settle():
    """The launched app has made its first terminals (none came or went for 3 s), and macOS's
    screen-capture question has been answered."""
    ready(hc=True)

    def shells():
        up = holders()
        return {p for p, parent, _ in processes() if parent in up}
    seen, since = shells(), time.time()
    end = time.time() + 45
    while time.time() - since < 3:
        now = shells()
        if now != seen or not now:
            seen, since = now, time.time()
        if time.time() > end:
            raise Stop("the first launch's terminals did not settle in 45s")
        time.sleep(0.3)
    need_capture()
    check("the first launch settled", True, f"{len(seen)} shells, capture question {'answered' if CAPTURE.is_set() else 'not asked'}")


LEGS = {"update": leg_update, "settle": leg_settle}


def main():
    model = sh("/usr/sbin/sysctl", "-n", "hw.model").stdout.strip()
    if not model.startswith("VirtualMac") or os.environ.get("USER") != "admin":
        sys.exit("refused: not a sandbox guest")
    if len(sys.argv) < 2 or sys.argv[1] not in LEGS:
        sys.exit(__doc__)
    ARGS.update({"app": "/Applications/c11.app", "feed": "standin", "world": "marker", "relaunched_at": time.time()})
    ARGS.update(a.split("=", 1) for a in sys.argv[2:])
    os.makedirs(ARGS["out"], exist_ok=True)
    shutil.copyfile(KIT + "/guest-ui", UI)
    os.chmod(UI, 0o755)
    step("start")
    error = ""
    try:
        wait("the guest's desktop", lambda: any("Dock.app" in c for _, _, c in processes()), 60)
        threading.Thread(target=allow_capture, daemon=True).start()
        LEGS[sys.argv[1]]()
    except (Stop, subprocess.TimeoutExpired) as e:
        error = str(e)[:400]
        check("the leg ran to its end", False, error)
        try:
            shot("9-stopped")
            with open(out("9-stopped-ax.json"), "w") as f:
                json.dump(dump(), f)
            record("stopped")
            app_logs()
        except Exception as e2:  # the evidence of a failure is best effort; the failure is recorded
            print("evidence incomplete:", e2)
    step("end")
    ok = bool(CHECKS) and all(c["ok"] for c in CHECKS)
    with open(out("verdict.json"), "w") as f:
        json.dump({"leg": sys.argv[1], "label": ARGS.get("label"), "ok": ok, "checks": CHECKS, "steps": STEPS,
                   "seconds": round(time.time() - STARTED, 1), "error": error}, f, indent=1)
    print(f"VERDICT {'PASS' if ok else 'FAIL'} {sum(c['ok'] for c in CHECKS)} of {len(CHECKS)} in {time.time() - STARTED:.0f}s")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
