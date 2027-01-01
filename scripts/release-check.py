#!/usr/bin/env python3
"""release-check.py: prove a signed, staged c11 release in disposable guests, fast, before it is tagged.

  release-check.py select [--from vA] [--to REF] [--json]
      which legs this release needs, decided from the diff and the written list in
      scripts/release-check/full-matrix-paths.txt, and why.
  release-check.py run --tag vX.Y.Z --stage FOLDER --out DIR (--own KIT [--own-agents LIST] | --no-own WHY)
      the chosen legs against `release-local.sh --stage`'s folder on the Tart host.
      [--from vA] [--legs LIST] [--guests 1|2] [--wait-stage MINUTES] [--c11h APP] [--ignore-floors REASON]
  release-check.py feed --tag vX.Y.Z --out DIR [--from vA] [--ignore-floors REASON]
      after publishing: one update from the real public feed.

Legs
  update     the previous public release takes the staged one through Sparkle, then the smoke  (always)
  own        the release's own changes: the release seat's kit, on the signed app              (always)
  older      the same update from the release before that                                      (full)
  onex       the last 1.x with a world in it takes the update: the 1.x migration               (full)
  adopted    a Mac that came to 2.0 from c11h takes the update                                 (full)
  migration  the 1x-to-2.0 migration e2e on the signed app                                     (full)
  whatsnew   the What's New proof on the signed app, a fresh profile                           (full)

KIT is an executable run on this machine as `KIT <run id> <results folder>` once its guest has the
signed app up; exit 0 is a pass. --own-agents stages agent CLIs in that guest first.

Each leg is one guest from clone to teardown, scripted end to end. Two run at once where the floors in
scripts/guest_floors.py and the Tart host allow it (--guests 1 turns that off). No guest starts from
2 to 6 AM on that host: the check stops instead. --ignore-floors REASON goes past the floors and those
hours. Nothing here tags, publishes, signs or builds. Exit 0 only when every chosen leg passed. DIR gets one folder per leg,
timings.json and report.md. docs: skills/release/SKILL.md, "Release check".
"""
import argparse
import atexit
import concurrent.futures
import hashlib
import io
import json
import os
import re
import shlex
import subprocess
import sys
import tarfile
import threading
import time
from datetime import datetime
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
HERE = REPO / "scripts" / "release-check"
sys.path.insert(0, str(REPO / "scripts"))
import guest_floors  # noqa: E402

SLUG = "Stage-11-Agentics/c11"
PATHS_FILE = HERE / "full-matrix-paths.txt"
LAST_ONEX = "1.8.1"          # the last 1.x release
ADOPTED_BASE = "2.0.4"       # the public release the adopted-Mac leg starts from
HOLD_CORES = 8               # two guests of four virtual CPUs
ALWAYS = ["own", "update"]     # in the order they ask for a guest, the longest first
FULL = ["whatsnew", "adopted", "onex", "older", "migration"]
LEG_LIMIT_S = 20 * 60        # one guest, clone to teardown
ADMIT_LIMIT_S = 40 * 60      # waiting for a guest slot
HOST_ROOT = ".c11-sandbox/release-check"
SHARE = "/Volumes/My Shared Files/out"
# The What's New results that fail on every 2.0 release (C11-695). Any other failure is red.
KNOWN_WHATSNEW = {"G-panel-details-opens", "G-panel-details-key-sheet-main"}

PRINT_LOCK = threading.Lock()
BEGAN = time.time()


class Failed(Exception):
    pass


def say(text):
    with PRINT_LOCK:
        print(f"{datetime.now():%H:%M:%S} {text}", flush=True)


def git(*args):
    p = subprocess.run(["git", "-C", str(REPO), *args], capture_output=True, text=True)
    if p.returncode:
        raise Failed(f"git {' '.join(args)}: {p.stderr.strip()[:300]}")
    return p.stdout


# ---------------------------------------------------------------- which legs

def version_key(tag):
    return tuple(int(n) for n in tag.lstrip("v").split("."))


def releases_before(tag):
    """Release tags older than tag, newest first."""
    tags = [t for t in git("tag", "-l", "v*").split() if re.fullmatch(r"v\d+\.\d+\.\d+", t)]
    return sorted((t for t in tags if version_key(t) < version_key(tag)), key=version_key, reverse=True)


def read_paths(text):
    """[(path, area)]: a path ending in / is a folder, any other is one file; # starts a comment."""
    rows = []
    for number, line in enumerate(text.splitlines(), 1):
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        parts = line.split()
        if len(parts) != 2:
            raise Failed(f"{PATHS_FILE.name} line {number}: expected '<path> <area>', got: {line}")
        rows.append((parts[0], parts[1]))
    return rows


def choose(changed, rows):
    """(legs, reasons) for the changed paths. Any hit asks for the full matrix."""
    hits = {}
    for path in changed:
        for pattern, area in rows:
            if path == pattern or (pattern.endswith("/") and path.startswith(pattern)):
                hits.setdefault(area, []).append(path)
                break
    return (ALWAYS + FULL if hits else list(ALWAYS)), hits


def select(base, head):
    changed = [p for p in git("diff", "--name-only", f"{base}..{head}").splitlines() if p]
    legs, hits = choose(changed, read_paths(PATHS_FILE.read_text()))
    return {"from": base, "to": git("rev-parse", head + "^{commit}").strip(), "changed": len(changed),
            "matrix": "full" if hits else "minimum", "legs": legs, "because": hits}


def explain(choice):
    lines = [f"{choice['matrix']} matrix for {choice['from']}..{choice['to'][:9]} ({choice['changed']} files changed): "
             + ", ".join(choice["legs"])]
    for area, paths in sorted(choice["because"].items()):
        lines.append(f"  {area}: {', '.join(paths[:6])}{f' and {len(paths) - 6} more' if len(paths) > 6 else ''}")
    if not choice["because"]:
        lines.append(f"  no changed file is on {PATHS_FILE.relative_to(REPO)}")
    return "\n".join(lines)


# ---------------------------------------------------------------- the Tart host

def shell(script, **kwargs):
    return subprocess.run(["bash", "-c", script], cwd=REPO, capture_output=True, text=True, **kwargs)


class Host:
    def __init__(self):
        p = shell("source scripts/sandbox-common.sh; sandbox_host_name")
        self.name = p.stdout.strip()
        if p.returncode or not self.name:
            raise Failed(p.stderr.strip() or "no Tart host")

    def argv(self, command):
        if self.name == "local":
            return ["/bin/bash", "-c", "cd \"$HOME\" && " + command]
        return ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=25", "-o", "LogLevel=ERROR", self.name, command]

    def run(self, script, *args, limit=300):
        """A bash script on the host, its arguments as $1...; stdout, or Failed."""
        p = subprocess.run(self.argv("/bin/bash -s -- " + " ".join(shlex.quote(a) for a in args)),
                           input="set -euo pipefail\n" + script, capture_output=True, text=True, timeout=limit)
        if p.returncode:
            raise Failed(f"on the Tart host: {(p.stderr or p.stdout).strip()[-500:]}")
        return p.stdout

    def send(self, blob, folder):
        p = subprocess.run(self.argv(f"mkdir -p {shlex.quote(folder)} && tar -xf - -C {shlex.quote(folder)}"),
                           input=blob, capture_output=True, timeout=300)
        if p.returncode:
            raise Failed(f"sending to the Tart host: {p.stderr.decode()[-300:]}")

    def fetch(self, folder, dest):
        p = subprocess.run(self.argv(f"COPYFILE_DISABLE=1 tar -cf - -C {shlex.quote(folder)} ."), capture_output=True, timeout=300)
        if p.returncode:
            raise Failed(f"fetching {folder}: {p.stderr.decode()[-300:]}")
        dest.mkdir(parents=True, exist_ok=True)
        with tarfile.open(fileobj=io.BytesIO(p.stdout)) as tar:
            for member in tar.getmembers():
                name = os.path.normpath(member.name)
                if name.startswith(("..", "/")) or not (member.isfile() or member.isdir()):
                    continue
                tar.extract(member, dest)

    def state(self):
        """(running guests, free GiB, the hour there)"""
        text = self.run('PATH="/opt/homebrew/bin:$PATH"\ntart list | awk \'NR > 1 && $NF != "stopped" {print $2}\'\n'
                        "echo free $(( $(df -k /System/Volumes/Data | awk 'NR == 2 {print $4}') / 1048576 )) $(env -u TZ date +%H)", limit=60)
        words = text.split()
        return words[:-3], int(words[-2]), int(words[-1])


# ---------------------------------------------------------------- inputs on the host

def digest_on_github(version):
    p = subprocess.run(["gh", "api", f"repos/{SLUG}/releases/tags/v{version}", "--jq",
                        '.assets[] | select(.name == "c11-macos.dmg" or .name == "appcast.xml") | "\\(.name) \\(.digest)"'],
                       capture_output=True, text=True, timeout=60)
    found = dict(line.split() for line in p.stdout.splitlines() if line.strip())
    if p.returncode or set(found) != {"c11-macos.dmg", "appcast.xml"}:
        raise Failed(f"v{version} is not a public release with a DMG and an appcast: {p.stderr.strip()[:200]}")
    return {name: digest.split(":")[-1] for name, digest in found.items()}


def public_release(host, version):
    """The public DMG and appcast of version in the host's cache, checked against GitHub's digests."""
    want = digest_on_github(version)
    host.run(f'''
d="$HOME/{HOST_ROOT}/public/$1"; mkdir -p "$d"; cd "$d"
get() {{
  [ -f "$1" ] && [ "$(shasum -a 256 "$1" | cut -c1-64)" = "$2" ] && return 0
  curl -fsSL --retry 2 --max-time 240 "https://github.com/{SLUG}/releases/download/v$3/$1" -o ".$1.new"
  [ "$(shasum -a 256 ".$1.new" | cut -c1-64)" = "$2" ] || {{ echo "$1 of v$3 is not what GitHub lists" >&2; exit 1; }}
  mv -f ".$1.new" "$1"
}}
get c11-macos.dmg "$2" "$1"; get appcast.xml "$3" "$1"
''', version, want["c11-macos.dmg"], want["appcast.xml"])
    return {"dmg": want["c11-macos.dmg"], "appcast": want["appcast.xml"]}


def public_app(host, version):
    """The .app out of a cached public DMG, as a host path."""
    return host.run(f'''
d="$HOME/{HOST_ROOT}/public/$1"; a="$d/app/c11.app"
if ! codesign --verify --deep --strict "$a" 2>/dev/null; then
  m="$(mktemp -d /tmp/c11-rc.XXXXXX)"; hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$m" "$d/c11-macos.dmg" >/dev/null
  mkdir -p "$d/app"; ditto "$m/c11.app" "$a"; hdiutil detach "$m" >/dev/null
  codesign --verify --deep --strict "$a"
fi
echo "$a"
''', version).strip()


def c11h_app(host, app):
    """The c11h build the adopted leg starts from, copied to the host once per build."""
    app = Path(app)
    p = subprocess.run(["/usr/bin/plutil", "-convert", "json", "-o", "-", str(app / "Contents/Info.plist")], capture_output=True)
    if p.returncode:
        raise Failed(f"the adopted leg needs a c11h app (--c11h): none at {app}")
    info = json.loads(p.stdout)
    key = re.sub(r"[^A-Za-z0-9._-]", "-", f"{info['CFBundleShortVersionString']}-{info['CFBundleVersion']}")
    folder = f"{HOST_ROOT}/c11h/{key}"
    have = host.run(f'[ -d "$HOME/{folder}/{app.name}" ] && codesign --verify --deep "$HOME/{folder}/{app.name}" 2>/dev/null && echo yes || echo no').strip()
    if have != "yes":
        tar = subprocess.run(["tar", "-C", str(app.parent), "-cf", "-", app.name], capture_output=True,
                             env={**os.environ, "COPYFILE_DISABLE": "1"}, check=True)
        host.send(tar.stdout, folder)
    return host.run(f'echo "$HOME/{folder}/{app.name}"').strip()


def guest_kit(host):
    """The files every guest gets, in a host folder named by their hash; the UI helper built there."""
    files = [p for p in sorted(HERE.iterdir()) if p.suffix in (".py", ".sh")]
    files += [REPO / "scripts/c11-2.0/guest-ui.swift", REPO / "scripts/c11-2.0/whats-new-guest-proof.sh"]
    key = hashlib.sha256(b"".join(p.name.encode() + b"\0" + p.read_bytes() for p in files)).hexdigest()[:16]
    folder = f"{HOST_ROOT}/kits/{key}"
    blob = io.BytesIO()
    with tarfile.open(fileobj=blob, mode="w") as tar:
        for p in files:
            tar.add(p, arcname=p.name)
    host.send(blob.getvalue(), folder)
    host.run('''
cd "$HOME/$1"; s="$(shasum -a 256 guest-ui.swift | cut -c1-16)"; b="$HOME/$2/bin/guest-ui-$s"; mkdir -p "$HOME/$2/bin"
[ -x "$b" ] || { xcrun swiftc -O -target arm64-apple-macos14 guest-ui.swift -o "$b.new"; mv -f "$b.new" "$b"; }
cp -c "$b" guest-ui; chmod 755 guest-ui *.sh *.py
''', folder, HOST_ROOT)
    return folder


def staged_release(host, folder, tag, wait_minutes):
    """stage.json's facts, once every file in it is on the host with the hash it names."""
    deadline = time.time() + 60 * wait_minutes
    told = False
    while True:
        text = host.run('f="$1"; case "$f" in "~/"*) f="$HOME/${f#??}";; esac; [ -f "$f/stage.json" ] && { cd "$f"; pwd; cat stage.json; } || true', folder)
        path, _, body = text.partition("\n")
        stage = json.loads(body) if body.strip() else None
        head = git("rev-parse", "HEAD").strip()
        if stage and stage["tag"] == tag:
            break
        if time.time() >= deadline:
            raise Failed(f"no staged {tag} in {folder} on the Tart host" + (f" (it holds {stage['tag']})" if stage else ""))
        if not told:
            say(f"waiting up to {wait_minutes} min for the stage run of {tag}")
            told = True
        time.sleep(3)
    assets = {a["name"]: a for a in stage["assets"]}
    got = host.run('cd "$1"; shasum -a 256 c11-macos.dmg appcast.xml | cut -c1-64; codesign --verify --deep --strict c11.app; '
                   "shasum -a 256 c11.app/Contents/Helpers/herdr-core | cut -c1-64", path).split()
    if got != [assets["c11-macos.dmg"]["sha256"], assets["appcast.xml"]["sha256"], stage["hc_pin_executable_sha256"]]:
        raise Failed("the staged files are not the ones stage.json names")
    if stage["head"] != head:
        say(f"note: this checkout is at {head[:9]}; the staged app is {stage['head'][:9]}")
    return {"path": path, "version": stage["version"], "build": stage["build"], "head": stage["head"], "staged_at": stage["staged_at"],
            "dmg": got[0], "appcast": got[1], "helper": got[2], "length": str(assets["c11-macos.dmg"]["size"])}


# ---------------------------------------------------------------- guests

class Guests:
    """Admission: who may start a guest, and when. One caller at a time decides, in the queue's order."""

    def __init__(self, host, most, ignore=None):
        self.host, self.most = host, most
        self.ignore = ignore  # the reason given to go past the floors and the nightly window
        self.lock, self.active, self.crossed = threading.Lock(), {}, False
        self.lowest = None
        self.queue = []  # runs waiting for a slot; the first one gets the next

    def require_open(self, hour):
        """Inside the nightly window, waiting for a slot would only hold the host: stop instead."""
        why = guest_floors.window_refusal(hour)
        if why and not self.ignore:
            raise Failed(f'{why}. Run it after that, or pass --ignore-floors "<reason>"')

    def refusal(self, running, free):
        """Why no guest may start now, or None. running: every guest up on the host."""
        mine = {"c11-sb-" + r for r in self.active}
        others = [vm for vm in running if vm not in mine]
        if others:
            return "another guest is up: " + ", ".join(others)
        if not self.active:
            return None if self.ignore else guest_floors.floor_refusal(free)
        if len(self.active) >= self.most:
            return "every slot is in use"
        if len(running) < len(self.active):
            return "the first guest is not up yet"
        if self.crossed:
            return "free space crossed the go-on floor: one guest at a time from here"
        return None if self.ignore else guest_floors.floor_refusal(free, second=True)

    def start(self, run, up):
        """Wait for this run's turn and a slot, then boot with up(second)."""
        deadline, last = time.time() + ADMIT_LIMIT_S, None
        with self.lock:
            if run not in self.queue:
                self.queue.append(run)
        try:
            while True:
                why, second = "", None
                with self.lock:
                    if self.queue[0] == run and len(self.active) < self.most:
                        running, free, hour = self.host.state()
                        self.require_open(hour)
                        self.note(free)
                        why = self.refusal(running, free)
                        if why is None:
                            second = bool(self.active)
                            self.active[run] = time.time()
                if second is not None:
                    break
                if why and why != last and "not up yet" not in why:
                    say(f"{run}: waits, {why}")
                last = why or last
                if time.time() > deadline:
                    raise Failed(f"no guest slot in {ADMIT_LIMIT_S // 60} min: {last}")
                time.sleep(2)
        finally:
            with self.lock:
                self.queue.remove(run)
        say(f"{run}: guest starts ({'second' if second else 'first'}, {free} GiB free)")
        try:
            return up(second)
        except BaseException:
            with self.lock:
                self.active.pop(run, None)
            raise

    def note(self, free):
        self.lowest = free if self.lowest is None else min(self.lowest, free)
        if self.active and free < guest_floors.GO_ON_GIB and not self.crossed:
            self.crossed = True
            say(f"FLOOR CROSSED: {free} GiB free with a guest up, under {guest_floors.GO_ON_GIB}. One guest at a time from here; tell the build host's owner.")

    def watch(self, stop):
        while not stop.wait(20):
            if self.active:
                try:
                    self.note(self.host.state()[1])
                except (Failed, subprocess.TimeoutExpired) as e:
                    say(f"could not read the host's free space: {e}")


class Leg:
    def __init__(self, check, name):
        self.check, self.name = check, name
        self.run_id = f"rc{check.version.replace('.', '')}-{name}-{datetime.now():%H%M%S}"
        self.out = check.out / name
        self.out.mkdir(parents=True, exist_ok=True)
        self.log = (self.out / "leg.log").open("w")
        self.steps, self.up, self.staged, self.deadline = [], False, False, None

    def timed(self, step, work):
        began = time.time()
        try:
            return work()
        finally:
            self.steps.append([step, round(time.time() - began, 1)])

    def script(self, *argv, ok=(0,), env=None, limit=None):
        """A script of this repo; its output goes to the leg's log and comes back."""
        limit = limit or max(5, self.deadline - time.time())
        self.log.write(f"\n$ {' '.join(argv)[:400]}\n")
        self.log.flush()
        try:
            p = subprocess.run(list(argv), cwd=REPO, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               text=True, timeout=limit, env={**os.environ, **(env or {})})
        except subprocess.TimeoutExpired as e:
            self.log.write((e.stdout or b"").decode(errors="replace") if isinstance(e.stdout, bytes) else (e.stdout or ""))
            raise Failed(f"{Path(argv[0]).name} did not finish in {limit:.0f}s")
        self.log.write(p.stdout)
        self.log.flush()
        if p.returncode not in ok:
            raise Failed(f"{Path(argv[0]).name} exit {p.returncode}: {p.stdout.strip()[-300:]}")
        return p.returncode, p.stdout

    def guest(self, *command, **kwargs):
        return self.script("scripts/sandbox-exec.sh", self.run_id, *command, **kwargs)

    # -- the guest's life

    def boot(self, *source):
        def up(second):
            self.started = time.time()
            self.deadline = self.started + LEG_LIMIT_S
            self.up = True
            # The check holds the host and has asked for its cores (hold_host), so no guest asks again.
            ignore = self.check.args.ignore_floors
            self.timed("clone and boot", lambda: self.script("scripts/sandbox-up.sh", self.run_id, *source, *(["--allow-second"] if second else []),
                                                             *(["--ignore-floors", ignore] if ignore else []),
                                                             env={"C11_RESERVE_NEED": "0"}))
        self.check.guests.start(self.run_id, up)

    def kit(self, old=None, new=False):
        """The kit, and the releases this leg serves or installs, in the guest's shared folder. The
        copies are clones on the host's disk, so they cost no time and no space."""
        self.staged = True
        self.check.host.run(f'''
o="$HOME/.c11-sandbox/out/$1"; mkdir -p "$o/results"; cp -cR "$HOME/$2" "$o/kit"
[ "$3" = - ] || cp -cR "$HOME/{HOST_ROOT}/public/$3/." "$o/kit/old/" 2>/dev/null || {{ mkdir -p "$o/kit/old"; cp -c "$HOME/{HOST_ROOT}/public/$3/"*.* "$o/kit/old/"; }}
[ "$4" = - ] || {{ mkdir -p "$o/kit/new"; cp -c "$4/c11-macos.dmg" "$4/appcast.xml" "$o/kit/new/"; }}
''', self.run_id, self.check.kit, old or "-", self.check.stage["path"] if new else "-")

    def feed(self):
        self.script("bash", "-c", 'source scripts/sandbox-common.sh; printf "/bin/bash %q\\n" "$2" | sandbox_guest_script "$1"',
                    "_", self.run_id, SHARE + "/kit/feed-setup.sh")

    def settle(self):
        """The app sandbox-up opened is ready for a script to take over. What's New quits it first thing:
        quit while its first terminals are being made, c11 brings them back reconnecting, and the first
        terminal takes no input. And macOS's screen-capture question must not come up over a kit's work."""
        self.timed("settle", lambda: self.guest("/usr/bin/python3", "-u", SHARE + "/kit/guest.py", "settle",
                                                f"app=/Users/admin/c11-sandbox/apps/{self.run_id}/c11.app", "out=" + SHARE + "/settle"))

    def drive(self, *args):
        rc, _ = self.guest("/usr/bin/python3", "-u", SHARE + "/kit/guest.py", *args, "out=" + SHARE + "/results", ok=(0, 1))
        return rc

    def fetch(self):
        self.check.host.fetch(f".c11-sandbox/out/{self.run_id}/results", self.out)

    def down(self):
        """Take the guest down, then drop its shared folder on the host (the evidence is fetched)."""
        if not self.up:
            return
        self.timed("teardown", lambda: self.script("scripts/sandbox-down.sh", self.run_id, limit=180))
        self.up = False
        with self.check.guests.lock:
            self.check.guests.active.pop(self.run_id, None)
        say(f"{self.run_id}: guest down")
        self.check.host.run('case "$1" in rc[0-9]*-*) /bin/rm -rf "$HOME/.c11-sandbox/out/$1" ;; *) exit 1 ;; esac', self.run_id)

    # -- one leg

    def __call__(self):
        asked, error, checks = time.time(), "", []
        self.started = asked
        try:
            getattr(self, self.name.replace("-", "_"))()
        except (Failed, subprocess.SubprocessError, OSError, ValueError, KeyError) as e:
            error = f"{type(e).__name__}: {e}"[:500] if not isinstance(e, Failed) else str(e)[:500]
        finally:
            try:
                if self.up and self.staged:
                    self.timed("fetch results", self.fetch)
            except (Failed, subprocess.SubprocessError, OSError) as e:
                error = error or f"results not fetched: {e}"
            try:
                self.down()
            except (Failed, subprocess.SubprocessError, OSError) as e:
                error = f"TEARDOWN FAILED, run scripts/sandbox-down.sh {self.run_id}: {e}"
        verdict = self.out / "verdict.json"
        inside = []
        if verdict.exists():
            v = json.loads(verdict.read_text())
            checks, inside = v["checks"], v["steps"]
            error = error or v.get("error", "")
        failed = [c for c in checks if not c["ok"]]
        ok = bool(checks) and not failed and not error
        row = {"leg": self.name, "run": self.run_id, "ok": ok, "checks": len(checks), "failed": failed, "error": error,
               "seconds": round(time.time() - self.started, 1), "waited": round(self.started - asked, 1), "steps": self.steps, "inside": inside}
        self.log.close()
        say(f"{self.name}: {'PASS' if ok else 'FAIL'}, {len(checks) - len(failed)} of {len(checks)} checks, {row['seconds']:.0f} s"
            + (f" | {error}" if error else "") + "".join(f" | {c['check']}: {c['seen'][:120]}" for c in failed[:4]))
        return row

    def verdict(self, checks):
        (self.out / "verdict.json").write_text(json.dumps({"leg": self.name, "ok": all(c["ok"] for c in checks), "checks": checks, "steps": []}, indent=1))

    def update_from(self, version, world, feed="standin"):
        old, new = self.check.public[version], self.check.stage
        self.boot("--no-app")
        self.timed("stage files", lambda: self.kit(old=version, new=feed == "standin"))
        if feed == "standin":
            self.timed("stand-in feed", self.feed)
        self.timed("in the guest", lambda: self.drive(
            "update", f"label={self.name}", f"from={version}", f"world={world}", f"feed={feed}", f"version={new['version']}",
            f"build={new['build']}", f"commit={new['head']}", f"helper={new['helper']}", f"old_dmg={old['dmg']}",
            f"old_appcast={old['appcast']}", f"new_dmg={new.get('dmg', '')}", f"new_appcast={new.get('appcast', '')}", f"new_length={new.get('length', '')}"))

    def update(self):
        self.update_from(self.check.previous[0], "marker")

    def older(self):
        self.update_from(self.check.previous[1], "marker")

    def onex(self):
        self.update_from(LAST_ONEX, "onex")

    def public(self):
        self.update_from(self.check.previous[0], "marker", feed="public")

    def own(self):
        a = self.check.args
        if not a.own:
            self.verdict([{"check": "the release's own changes", "ok": True, "seen": "no kit: " + a.no_own}])
            return
        agents = ["--agents", a.own_agents] if a.own_agents else []
        self.boot("--host-app", self.check.stage["path"] + "/c11.app", *agents)
        self.timed("stage files", self.kit)
        self.settle()
        rc, text = self.timed("the kit", lambda: self.script(
            str(Path(a.own).resolve()), self.run_id, str(self.out.resolve()), ok=tuple(range(256)),
            env={"C11_REPO": str(REPO), "EXPECT_COMMIT": self.check.stage["head"]}))
        lines = [l for l in text.splitlines() if re.match(r"(PASS|FAIL|VERDICT)\b", l)]
        self.verdict([{"check": "the release's own changes", "ok": rc == 0, "seen": (lines or text.strip().splitlines() or [""])[-1][:300]}])

    def migration_e2e(self, scenario, app):
        c = self.check
        extra = ["--c11-1x", "host:" + c.apps[LAST_ONEX]] if scenario == "1x-to-2.0" else ["--c11h", "host:" + c.c11h]
        rc, text = self.script("scripts/c11-2.0-migration-e2e/run.sh", *extra, "--app", "host:" + app, "--scenario", scenario,
                               "--run-id", self.run_id, "--reuse", ok=(0, 1), env={"MIG_OUT": str(self.out / "e2e")})
        checks = []
        for path in sorted((self.out / "e2e").glob("*.json")):
            d = json.loads(path.read_text())
            if isinstance(d, dict) and isinstance(d.get("assertions"), dict):
                checks += [{"check": f"{path.stem}: {k}", "ok": v is True, "seen": str(v)[:200]} for k, v in d["assertions"].items()]
        return rc, checks

    def migration(self):
        self.boot("--no-app")
        rc, checks = self.timed("the e2e", lambda: self.migration_e2e("1x-to-2.0", self.check.stage["path"] + "/c11.app"))
        self.verdict(checks + [{"check": "the e2e passed", "ok": rc == 0, "seen": f"exit {rc}"}])

    def adopted(self):
        self.boot("--no-app")
        self.timed("stage files", lambda: self.kit(old=ADOPTED_BASE, new=True))
        self.timed("stand-in feed", self.feed)
        # The base only makes the world: what its own release did with it is kept, and not judged here.
        rc, base = self.timed("c11h to " + ADOPTED_BASE, lambda: self.migration_e2e("adopt", self.check.apps[ADOPTED_BASE]))
        say(f"{self.run_id}: base on {ADOPTED_BASE}, {sum(c['ok'] for c in base)} of {len(base)} control checks")
        if not base:
            raise Failed(f"the adopted world was not made (e2e exit {rc})")
        old, new = self.check.public[ADOPTED_BASE], self.check.stage
        self.timed("in the guest", lambda: self.drive(
            "update", "label=adopted", f"from={ADOPTED_BASE}", "world=adopted", "installed=1", "app=/tmp/migw-apps/c11.app", f"run={self.run_id}",
            f"version={new['version']}", f"build={new['build']}", f"commit={new['head']}", f"helper={new['helper']}", f"old_dmg={old['dmg']}",
            f"old_appcast={old['appcast']}", f"new_dmg={new['dmg']}", f"new_appcast={new['appcast']}", f"new_length={new['length']}"))

    def whatsnew(self):
        self.boot("--host-app", self.check.stage["path"] + "/c11.app")
        self.timed("stage files", self.kit)
        app = f"/Users/admin/c11-sandbox/apps/{self.run_id}/c11.app"
        self.settle()
        rc, text = self.timed("the proof", lambda: self.guest("/usr/bin/env", "RUN=rc", "/bin/bash", SHARE + "/kit/whats-new-guest-proof.sh", app, ok=tuple(range(256))))
        found = re.findall(r"RESULT (.*?): (\S.*)", text)
        checks = []
        for name, seen in found:
            known = name in KNOWN_WHATSNEW and not seen.startswith("pass")
            checks.append({"check": name, "ok": known or seen.startswith("pass"), "seen": seen + (" (known, C11-695)" if known else "")})
        self.verdict(checks + [{"check": "the proof ran to its end", "ok": rc in (0, 1) and len(found) >= 30, "seen": f"exit {rc}, {len(found)} results"}])
        self.check.host.run('cd "$HOME/.c11-sandbox/out/$1"; for f in *.png *.log *.out *.txt; do [ ! -f "$f" ] || mv "$f" results/; done', self.run_id)


class Check:
    def __init__(self, args, legs, previous):
        self.args, self.legs = args, legs
        self.version = args.tag.lstrip("v")
        self.previous = [t.lstrip("v") for t in previous]
        self.out = Path(args.out).resolve()
        self.out.mkdir(parents=True, exist_ok=True)
        self.host = Host()
        self.guests = Guests(self.host, args.guests, args.ignore_floors)
        self.public, self.apps, self.c11h, self.kit, self.stage = {}, {}, None, None, None

    def prepare(self):
        """Everything a guest needs, on the host, before the first clone; in parallel."""
        want = {"update": self.previous[0], "public": self.previous[0], "older": self.previous[1], "onex": LAST_ONEX,
                "adopted": ADOPTED_BASE, "migration": LAST_ONEX}
        versions = {want[l] for l in self.legs if l in want}
        with concurrent.futures.ThreadPoolExecutor(8) as pool:
            kit = pool.submit(guest_kit, self.host)
            public = {v: pool.submit(public_release, self.host, v) for v in versions}
            c11h = pool.submit(c11h_app, self.host, self.args.c11h) if "adopted" in self.legs else None
            self.public = {v: f.result() for v, f in public.items()}
            apps = {v: pool.submit(public_app, self.host, v)
                    for v in {want[l] for l in self.legs if l in ("adopted", "migration")}}
            self.apps = {v: f.result() for v, f in apps.items()}
            self.kit = kit.result()
            self.c11h = c11h.result() if c11h else None

    def go(self):
        stop = threading.Event()
        threading.Thread(target=self.guests.watch, args=(stop,), daemon=True).start()
        legs = [Leg(self, name) for name in self.legs]
        self.guests.queue = [leg.run_id for leg in legs if not (leg.name == "own" and not self.args.own)]
        with concurrent.futures.ThreadPoolExecutor(max(1, len(legs))) as pool:
            running = [pool.submit(leg) for leg in legs]
            rows = [f.result() for f in running]
        stop.set()
        return rows


def hold_host(check):
    """Hold the shared build host for this check, or stop with the numbered item release_hold.py prints."""
    check.guests.require_open(check.host.state()[2])
    tool, state = str(REPO / "scripts/release_hold.py"), str(check.out / f"release-hold.{os.getpid()}.json")
    atexit.register(subprocess.run, [sys.executable, tool, "stop", "--state", state])
    if subprocess.run([sys.executable, tool, "start", "--state", state, "--host", check.host.name, "--parent", str(os.getpid()),
                       "--why", f"{check.version} cut, release check", "--need", str(HOLD_CORES)]).returncode:
        raise Failed("the build host is not free for this check (see \"Needs you\" above)")


def report(check, choice, rows, times, mode):
    ok = all(r["ok"] for r in rows)
    total = times["total_seconds"]
    data = {"tag": check.args.tag, "mode": mode, "ok": ok, "head": check.stage["head"], "finished": datetime.now().astimezone().isoformat(timespec="seconds"),
            "guests_allowed": check.args.guests, "lowest_free_gib": check.guests.lowest, "choice": choice, **times, "legs": rows}
    (check.out / "timings.json").write_text(json.dumps(data, indent=1))
    lines = [f"# {check.args.tag} release check: {'PASS' if ok else 'FAIL'} in {total / 60:.1f} min", "",
             f"Signed app {check.version} at {check.stage['head'][:9]}, {mode}. Up to {check.args.guests} guest(s) at once; lowest free space {check.guests.lowest} GiB.", ""]
    if choice:
        lines += ["```", explain(choice), "```", ""]
    lines += ["| Leg | Result | Checks | Seconds | Steps |", "|---|---|---:|---:|---|"]
    for r in rows:
        lines.append(f"| {r['leg']} | {'pass' if r['ok'] else 'FAIL'} | {r['checks'] - len(r['failed'])} of {r['checks']} | {r['seconds']:.0f} | "
                     + ", ".join(f"{n} {s:.0f}" for n, s in r["steps"]) + " |")
    bad = [(r["leg"], c["check"], c["seen"]) for r in rows for c in r["failed"]] + [(r["leg"], "error", r["error"]) for r in rows if r["error"]]
    if bad:
        lines += ["", "Failures:"] + [f"- {leg}: {name}: {seen}" for leg, name, seen in bad]
    (check.out / "report.md").write_text("\n".join(lines) + "\n")
    say(f"{'PASS' if ok else 'FAIL'}: {len(rows)} legs in {total / 60:.1f} min; {check.out}/report.md")
    return 0 if ok else 1


def reason(text):
    if not text.strip() or text.startswith("-"):
        raise argparse.ArgumentTypeError("needs a reason")
    return text.strip()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="mode", required=True)
    s = sub.add_parser("select")
    s.add_argument("--from", dest="base")
    s.add_argument("--to", default="HEAD")
    s.add_argument("--json", action="store_true")
    for name in ("run", "feed"):
        r = sub.add_parser(name)
        r.add_argument("--tag", required=True)
        r.add_argument("--from", dest="base", help="the previous public release (default: the newest tag before --tag)")
        r.add_argument("--out", required=True)
        r.add_argument("--guests", type=int, choices=(1, 2), default=2)
        r.add_argument("--ignore-floors", metavar="REASON", type=reason)
    r = sub.choices["run"]
    r.add_argument("--stage", required=True, help="release-local.sh's stage folder, on the Tart host")
    r.add_argument("--legs", help="run these instead of the selector's choice")
    r.add_argument("--wait-stage", type=float, default=0, metavar="MINUTES")
    r.add_argument("--c11h", default="/Applications/c11h.app")
    own = r.add_mutually_exclusive_group(required=True)
    own.add_argument("--own", metavar="KIT")
    own.add_argument("--no-own", metavar="WHY")
    r.add_argument("--own-agents", default="")
    args = parser.parse_args(argv)
    try:
        if args.mode == "select":
            head = args.to
            choice = select(args.base or git("describe", "--tags", "--abbrev=0", "--match", "v*", head).strip(), head)
            print(json.dumps(choice, indent=1) if args.json else explain(choice))
            return 0
        previous = releases_before(args.tag)
        if args.base:
            previous = [args.base] + [t for t in previous if version_key(t) < version_key(args.base)]
        if args.mode == "feed":
            args.c11h, choice, legs = None, None, ["public"]
            check = Check(args, legs, previous)
            published = subprocess.run(["gh", "api", f"repos/{SLUG}/releases/latest", "--jq", ".tag_name"], capture_output=True, text=True).stdout.strip()
            if published != args.tag:
                raise Failed(f"the public feed serves {published or 'nothing readable'}, not {args.tag}")
            hold_host(check)
            check.prepare()
            public_release(check.host, check.version)
            app = public_app(check.host, check.version)
            head = git("rev-parse", args.tag + "^{commit}").strip()
            facts = check.host.run('shasum -a 256 "$1/Contents/Helpers/herdr-core" | cut -c1-64; defaults read "$1/Contents/Info" CFBundleVersion', app).split()
            check.stage = {"path": "-", "version": check.version, "build": facts[1], "head": head, "helper": facts[0]}
        else:
            check = Check(args, [], previous)
            hold_host(check)
            with concurrent.futures.ThreadPoolExecutor(2) as pool:
                # Selected and fetched while a stage run finishes, from the head the staged app will have.
                stage = pool.submit(staged_release, check.host, args.stage, args.tag, args.wait_stage)
                head = git("rev-parse", "--verify", "--quiet", args.tag + "^{commit}").strip() if args.tag in git("tag", "-l", args.tag) else "HEAD"
                choice = select(previous[0], head)
                print(explain(choice), flush=True)
                check.legs = [l.strip() for l in args.legs.split(",")] if args.legs else choice["legs"]
                unknown = set(check.legs) - set(ALWAYS + FULL)
                if unknown:
                    raise Failed("unknown legs: " + ", ".join(sorted(unknown)))
                if args.legs:
                    print("  running instead, by --legs: " + ", ".join(check.legs), flush=True)
                check.prepare()
                check.stage = stage.result()
            if check.stage["head"] != choice["to"]:
                choice = select(previous[0], check.stage["head"])
                missing = [l for l in choice["legs"] if l not in check.legs]
                if missing and not args.legs:
                    raise Failed(f"the staged head {check.stage['head'][:9]} needs {', '.join(missing)} too: run this from that checkout")
        ready = time.time()
        say(f"inputs ready in {ready - BEGAN:.0f} s; staged {check.version} ({check.stage['build']}) {check.stage['head'][:9]}")
        rows = check.go()
        times = {"prepare_seconds": round(ready - BEGAN, 1), "legs_seconds": round(time.time() - ready, 1), "total_seconds": round(time.time() - BEGAN, 1)}
        return report(check, choice, rows, times, "staged, nothing published" if args.mode == "run" else "from the public feed")
    except Failed as e:
        print(f"release-check: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
