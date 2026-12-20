#!/usr/bin/env bash
# Build a c11 Release app on the build host, sign it, and write one local zip.
#
#   scripts/c11-release.sh --build
#   scripts/c11-release.sh --sign-app /path/to/c11.app [--remote-artifacts <dir>]
#
# Signs only an app whose bundle id is already com.stage11.c11. Any other
# bundle id and a staging app (LSEnvironment set) are refused before the
# keychain is opened. Nothing is published. Notarization runs only with
# --notarize and C11_NOTARIZE_GO=1: the signed app is notarized and stapled
# before the zip is written, so the zip carries a stapled app.
#
# The release keychain is shared with other releases and locked at rest. This
# script opens it only through one launchd unlock lease from the helper
# scripts/release-local.sh uses (C11_SIGNING_KEYCHAIN_HELPER), with the same
# calls: request-unlock before the first signature, lock when the keychain work
# is done, and the exit trap ends the lease on every other exit path. It reads
# no keychain password, passes none to any command, and never locks, unlocks or
# edits the keychain itself, so it cannot lock it under another release's lease.
#
# Every run records its time: one JSON line per run in release-timing.jsonl
# beside the zip (C11_TIMING_LOG overrides it), with each step's seconds
# (build, locate, stage, sign, notarize, staple, zip), the total and the step that
# failed. scripts/c11-release-timing.py prints the log.
set -euo pipefail

EXPECTED_BUNDLE_ID="com.stage11.c11"
IDENTITY="${C11_SIGNING_IDENTITY:-Developer ID Application: Authentic Technologies Inc. (UKQ4QALWD4)}"
# The notarytool profile stored in the release keychain itself (not the login
# keychain), read under the run's keychain lease.
NOTARY_PROFILE="${C11_NOTARY_PROFILE:-acetate-notary}"
# The lease helper is scripts/release-local.sh's (same variable, same default).
# The helper is told no path: it leases its own keychain, so C11_SIGNING_KEYCHAIN
# names that keychain for codesign and notarytool. Its default is
# scripts/atlas-signing-check.sh's; release-local.sh leaves it empty to mean the
# login keychain, which this script never signs from.
KEYCHAIN="${C11_SIGNING_KEYCHAIN:-$HOME/Library/Keychains/acetate-release.keychain-db}"
KEYCHAIN_HELPER="${C11_SIGNING_KEYCHAIN_HELPER:-$HOME/.acetate-release/bin/release_keychain.sh}"
KEYCHAIN_LEASED=0
# The pid (and process group) of the job that signs and notarizes under the lease.
LEASED_JOB=""

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ENTITLEMENTS="$ROOT/c11.entitlements"
INSTALL_SH="$ROOT/scripts/c11-install.sh"
# C11H-130: the friend's install guide rides in the zip as README.md, so whoever is handed
# the zip has the instructions with it.
GUIDE="${C11_FRIEND_GUIDE:-$ROOT/docs/c11-friend-install.md}"
ARTIFACT="${C11_ARTIFACT:-$HOME/c11h-run/artifacts/c11/c11-macos.zip}"
# c11-b is the shared tag for seats without their own lane. A private tag
# would count against the 50 GB cap. C11_RELEASE_TAG overrides it in tests.
TAG="${C11_RELEASE_TAG:-c11-b}"
BUILD_ROOT="${C11_BUILD_ROOT:-$HOME/c11-builds}"
ATLAS_BUILD="${C11_ATLAS_BUILD:-$HOME/c11h-run/bin/atlas-build}"
PLISTBUDDY="${C11_PLISTBUDDY:-/usr/libexec/PlistBuddy}"
CODESIGN="${C11_CODESIGN:-/usr/bin/codesign}"
XCRUN="${C11_XCRUN:-/usr/bin/xcrun}"
STAPLE_TRIES="${C11_STAPLE_TRIES:-4}"
STAPLE_SLEEP="${C11_STAPLE_SLEEP:-15}"
NOTARY_RECORD=""
TIMING_LOG="${C11_TIMING_LOG:-$(dirname "$ARTIFACT")/release-timing.jsonl}"
TIMING_STEPS=""
MODE=""

die() {
  printf 'c11-release: %s\n' "$1" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: scripts/c11-release.sh --build
       scripts/c11-release.sh --sign-app <c11.app>

--build    Release build through the build host's wrapper (C11_ATLAS_BUILD)
           (--mode release --clean --wmo --universal), then sign the pristine
           app. Tag defaults to c11-b (C11_RELEASE_TAG).
--sign-app Sign an app that already has bundle id com.stage11.c11.
--remote-artifacts <dir>
           Before signing, name the Linux machine's hc and relay CLI in the
           app by hash (scripts/c11-remote-artifacts.sh stamp: <dir> holds
           herdr-core and c11 for x86-64 Linux) and lay them out as release
           assets in <dir>/assets. Without it the app refuses to add a Linux
           machine. Nothing is uploaded.

The zip is written to C11_ARTIFACT (default: c11-macos.zip in the run's artifacts folder).
It contains c11.app, c11-install.sh and README.md (docs/c11-friend-install.md). Beside it, <zip>.identity.txt names
the bundle id, version, commit and the zip's sha256, and <zip>.sha256 holds the
same hash in shasum's format. --build signs only an app
whose C11Commit is this HEAD. No appcast and no GitHub release.

The release keychain is C11_SIGNING_KEYCHAIN (default
~/Library/Keychains/acetate-release.keychain-db), shared with other releases
and locked at rest. It is opened only through one launchd unlock lease from
C11_SIGNING_KEYCHAIN_HELPER (default ~/.acetate-release/bin/release_keychain.sh),
the helper scripts/release-local.sh uses: taken after the app passes its
checks, held for signing and notarization, ended before stapling and the zip,
and ended by the exit trap on any earlier exit. No keychain password is read
or passed to any command. A dry run (C11_SIGN_DRY=1) takes no lease.

--notarize submits the signed app with notarytool (profile acetate-notary in
the release keychain, C11_NOTARY_PROFILE), staples and validates the ticket,
and only then writes the zip. The identity file then also names notary_id,
notary_status and stapled. A rejected submission writes its notary log to
<zip>.notary-log.json and publishes no zip. --notarize requires
C11_NOTARIZE_GO=1, the Orchestrator's go; without it the script stops before
building, unlocking or submitting anything.
EOF
}

clock() {
  python3 -I -S -c 'import time; print("%.3f" % time.time())'
}

# Step marks go to a file, so a step inside the signing subshell, or one a
# die ends, is still recorded. Recording never fails a release.
step_begin() {
  [[ -n "$TIMING_STEPS" ]] || return 0
  printf 'begin %s %s\n' "$1" "$(clock)" >> "$TIMING_STEPS" 2>/dev/null || true
}

step_end() {
  [[ -n "$TIMING_STEPS" ]] || return 0
  printf 'end %s %s %s\n' "$1" "$(clock)" "$2" >> "$TIMING_STEPS" 2>/dev/null || true
}

timing_note() {
  [[ -n "$TIMING_STEPS" ]] || return 0
  printf 'note %s %s\n' "$1" "$2" >> "$TIMING_STEPS" 2>/dev/null || true
}

timing_start() {
  TIMING_STEPS="$(mktemp "${TMPDIR:-/tmp}/c11-release-timing.XXXXXX" 2>/dev/null)" || TIMING_STEPS=""
  [[ -n "$TIMING_STEPS" ]] || return 0
  printf 'start %s\n' "$(clock)" >> "$TIMING_STEPS" 2>/dev/null || true
}

# The EXIT trap, armed before anything can take the lease. On every exit path
# (an error, a die, a signal) it first stops the leased job, so nothing signs or
# submits once the lease is gone, then ends the lease, then records the run.
# Called in an || list, so set -e is off inside it and nothing in it can replace
# the script's exit status.
on_exit() {
  stop_leased_job
  end_keychain_lease
  timing_finish "$1"
}

# What this run signs, read from its staged copy, so a later rebuild of the
# shared tag cannot rename the record.
timing_note_build() {
  local info="$1/Contents/Info.plist" key
  for key in C11Version CFBundleShortVersionString CFBundleVersion C11Commit; do
    timing_note "$key" "$("$PLISTBUDDY" -c "Print :$key" "$info" 2>/dev/null || true)"
  done
}

# The EXIT trap: one JSON line for the run, and a summary line on stdout.
timing_finish() {
  local rc="$1"
  [[ -n "$TIMING_STEPS" && -f "$TIMING_STEPS" ]] || return 0
  python3 -I - "$TIMING_STEPS" "$TIMING_LOG" "$rc" "$MODE" "$NOTARIZE" "${C11_SIGN_DRY:-0}" \
    "$TAG" "$BUILD_ROOT" <<'PY' || printf 'c11-release: warning: could not record this run in %s\n' "$TIMING_LOG" >&2
import datetime, json, os, sys, time


def main():
    steps_path, log_path, rc, mode, notarize, dry, tag, build_root = sys.argv[1:9]
    rc = int(rc)
    end = time.time()
    start = end
    order, opened, steps, notes, failed = [], {}, {}, {}, None
    with open(steps_path, encoding="utf-8") as handle:
        for line in handle:
            kind, _, rest = line.rstrip("\n").partition(" ")
            if kind == "start":
                start = float(rest)
            elif kind == "note":
                key, _, value = rest.partition(" ")
                notes[key] = value
            elif kind == "begin":
                name, _, when = rest.partition(" ")
                opened[name] = float(when)
                if name not in order:
                    order.append(name)
            elif kind == "end":
                name, when, code = rest.split(" ")
                began = opened.pop(name, None)
                if began is not None:
                    steps[name] = round(float(when) - began, 1)
                if code != "0" and failed is None:
                    failed = name
    for name, began in opened.items():
        # Begun and never ended: a die or exit inside the step.
        steps[name] = round(end - began, 1)
        if failed is None and rc != 0:
            failed = name

    version = notes.get("C11Version", "").strip()
    if not version or "$(" in version:
        version = notes.get("CFBundleShortVersionString", "").strip()
    record = {
        "schema": 1,
        "script": "c11-release",
        "started": datetime.datetime.fromtimestamp(start).astimezone().isoformat(timespec="seconds"),
        "started_epoch": round(start, 3),
        "host": os.uname().nodename.split(".")[0],
        "mode": mode,
        "notarize": notarize == "1",
        "dry": dry == "1",
        "tag": tag,
        "c11_version": version,
        "build": notes.get("CFBundleVersion", ""),
        "commit": notes.get("C11Commit", ""),
        "result": "ok" if rc == 0 else "failed",
        "exit": rc,
        "failed_step": failed if rc != 0 else None,
        "total_s": round(end - start, 1),
        "steps": {name: steps[name] for name in order if name in steps},
    }
    # The remote build route's own record of this build: compile time apart from the
    # wait for a build slot. Rows land when a build ends, not in start order.
    gates = os.path.join(build_root, "gates.jsonl")
    if "build" in record["steps"] and os.path.isfile(gates):
        try:
            with open(gates, encoding="utf-8") as handle:
                rows = [json.loads(row) for row in handle if row.strip()]
            for row in reversed(rows):
                if not isinstance(row, dict) or row.get("tag") != tag or row.get("mode") != "release":
                    continue
                if record["commit"] and not str(row.get("head", "")).startswith(record["commit"]):
                    continue
                if datetime.datetime.fromisoformat(row["started"]).timestamp() < start - 5:
                    continue
                record["atlas_compile_s"] = round(float(row.get("build_seconds", 0)), 1)
                record["atlas_slot_wait_s"] = round(float(row.get("slot_wait_seconds", 0)), 1)
                break
        except Exception:
            pass
    try:
        directory = os.path.dirname(log_path)
        if directory:
            os.makedirs(directory, exist_ok=True)
        with open(log_path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps(record, separators=(",", ":")) + "\n")
    except OSError as error:
        sys.stderr.write("c11-release: warning: could not write the timing log %s: %s\n" % (log_path, error))
        return
    parts = ["%s=%.1fs" % (name, value) for name, value in record["steps"].items()]
    parts.append("total=%.1fs" % record["total_s"])
    if record["failed_step"]:
        parts.append("failed=%s" % record["failed_step"])
    try:
        print("timing %s (%s)" % (" ".join(parts), log_path))
    except OSError:
        pass


try:
    main()
except Exception as error:
    sys.stderr.write("c11-release: warning: timing not recorded: %s\n" % error)
PY
  rm -f "$TIMING_STEPS" 2>/dev/null || true
}

slug_of() {
  python3 -c 'import re,sys; print(re.sub(r"[^a-z0-9]+","-",sys.argv[1].lower()).strip("-"))' "$1"
}

bundle_id_of() {
  local app="$1"
  "$PLISTBUDDY" -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null \
    || die "no bundle id in $app"
}

has_launch_environment() {
  local app="$1"
  "$PLISTBUDDY" -c 'Print :LSEnvironment' "$app/Contents/Info.plist" >/dev/null 2>&1
}

# The run's keychain lease, through the same helper and calls as
# scripts/release-local.sh. KEYCHAIN_LEASED is set before the request: the
# helper can unlock and still fail its probe afterwards, and that keychain must
# not stay unlocked. Taken and ended in the main shell, never in a subshell,
# so the EXIT trap sees it.
take_keychain_lease() {
  [[ "$KEYCHAIN_LEASED" -eq 0 ]] || return 0
  if [[ ! -f "$KEYCHAIN" ]]; then
    printf 'c11-release: release keychain not found: %s\n' "$KEYCHAIN" >&2
    return 1
  fi
  if [[ ! -x "$KEYCHAIN_HELPER" ]]; then
    printf 'c11-release: release keychain helper not found: %s\n' "$KEYCHAIN_HELPER" >&2
    return 1
  fi
  KEYCHAIN_LEASED=1
  # release-local.sh's hour, the length the helper is known to grant. A
  # notarization that runs past it (Apple's wait is capped at an hour too)
  # finds the keychain locked and fails: no zip is written.
  if ! perl -e 'alarm 90; exec @ARGV' "$KEYCHAIN_HELPER" request-unlock 3600 $$ >/dev/null; then
    printf 'c11-release: could not unlock the release keychain %s through %s\n' "$KEYCHAIN" "$KEYCHAIN_HELPER" >&2
    return 1
  fi
  printf 'c11-release: release keychain unlocked for this run (lease %s)\n' "$$" >&2
}

# Ends this run's lease once. The helper locks the keychain only when no other
# release still holds a lease, and its own deadline ends a lease that cannot be
# ended here.
end_keychain_lease() {
  [[ "$KEYCHAIN_LEASED" -eq 1 ]] || return 0
  KEYCHAIN_LEASED=0
  perl -e 'alarm 30; exec @ARGV' "$KEYCHAIN_HELPER" lock $$ >/dev/null 2>&1 || true
}

# From the lease request until the lease ends, TERM, INT and HUP make this shell
# exit with the usual 128+n status, so the exit trap stops the leased job and
# ends the lease. A signal that lands while the helper is still answering takes
# effect when it returns (its alarm bounds that at 90 s), so a lease it grants
# late is still ended.
catch_signals() {
  trap 'exit 143' TERM
  trap 'exit 130' INT
  trap 'exit 129' HUP
}

release_signals() {
  trap - TERM INT HUP
}

# Runs the keychain phase ("$@") as a job in its own process group and waits
# for it. A trapped signal interrupts the wait at once. Its own group means
# the job is stopped whole (shell, python, codesign, notarytool) and never
# outlives the lease, whether the signal reached this shell alone or the
# terminal's whole foreground group.
run_leased_job() {
  local rc=0
  set -m
  ( set +m; "$@" ) </dev/null &
  LEASED_JOB=$!
  set +m
  wait "$LEASED_JOB" || rc=$?
  LEASED_JOB=""
  return "$rc"
}

# Stops the leased job's whole process group and waits for it to go, before the
# lease ends: TERM, then KILL after 10 s for anything still there.
stop_leased_job() {
  [[ -n "$LEASED_JOB" ]] || return 0
  local job="$LEASED_JOB" tries=0 watchdog
  LEASED_JOB=""
  kill -TERM -- "-$job" 2>/dev/null || true
  perl -e 'sleep 10; kill "KILL", -$ARGV[0]' "$job" </dev/null >/dev/null 2>&1 &
  watchdog=$!
  wait "$job" 2>/dev/null || true
  while kill -0 -- "-$job" 2>/dev/null && [[ "$tries" -lt 200 ]]; do
    sleep 0.05
    tries=$((tries + 1))
  done
  kill "$watchdog" 2>/dev/null || true
}

# c11 2.0 updates through c11's Sparkle feed (C11H-265): the packaged app carries c11's
# feed and the pinned release key (scripts/release-local.sh), whatever the build baked in.
SPARKLE_FEED_URL="${C11_SPARKLE_FEED_URL:-https://github.com/Stage-11-Agentics/c11/releases/latest/download/appcast.xml}"
SPARKLE_PUBLIC_KEY="${C11_SPARKLE_PUBLIC_KEY:-naW2p9Qixxto6tuJUi+NgmJU8EOx2vdRazhi0jwBALk=}"
set_sparkle() {
  python3 - "$1/Contents/Info.plist" "$SPARKLE_FEED_URL" "$SPARKLE_PUBLIC_KEY" <<'PY'
import plistlib, sys
path, feed, key = sys.argv[1:4]
with open(path, "rb") as handle:
    info = plistlib.load(handle)
info["SUFeedURL"] = feed
info["SUPublicEDKey"] = key
with open(path, "wb") as handle:
    plistlib.dump(info, handle, fmt=plistlib.FMT_XML)
PY
}

# The refusals, and the edits the signature seals. Runs before the lease is
# taken, so a refused app never opens the keychain. Can exit on refusal.
prepare_app() {
  local app="$1"
  local bid
  bid="$(bundle_id_of "$app")"
  if [[ "$bid" != "$EXPECTED_BUNDLE_ID" ]]; then
    die "refusing to sign bundle id $bid"
  fi
  if has_launch_environment "$app"; then
    die "refusing to sign a staging app (LSEnvironment is set)"
  fi
  # C11H-133: a release ships no builder home path (a new dependency's __FILE__,
  # a stale GhosttyKit, a dropped strip flag). The check names each file.
  if ! "$ROOT/scripts/check-build-paths.sh" "$app" "$HOME" >&2; then
    die "refusing to sign $app: it carries the builder's home path (scripts/check-build-paths.sh)"
  fi
  [[ -f "$ENTITLEMENTS" ]] || die "missing entitlements at $ENTITLEMENTS"
  # C11H-392: written before any signature, so the app's seals the manifest.
  if [[ -n "$REMOTE_ARTIFACTS" ]]; then
    "$ROOT/scripts/c11-remote-artifacts.sh" stamp --app "$app" --dir "$REMOTE_ARTIFACTS" >&2 || return $?
  fi
  set_sparkle "$app" || return $?
}

# Signs inside the run's keychain lease. codesign reads the identity from the
# unlocked release keychain; no password is read or passed.
sign_app() {
  local app="$1"
  if [[ "${C11_SIGN_DRY:-0}" == "1" ]]; then
    printf 'sign-dry %s\n' "$app"
    return 0
  fi
  C11_SIGN_APP="$app" \
  C11_SIGN_KEYCHAIN="$KEYCHAIN" \
  C11_SIGN_IDENTITY="$IDENTITY" \
  C11_SIGN_ENTITLEMENTS="$ENTITLEMENTS" \
  C11_SIGN_CODESIGN="$CODESIGN" \
  python3 - <<'PY'
import hashlib, json, os, subprocess, sys

app = os.environ["C11_SIGN_APP"]
keychain = os.environ["C11_SIGN_KEYCHAIN"]
identity = os.environ["C11_SIGN_IDENTITY"]
entitlements = os.environ["C11_SIGN_ENTITLEMENTS"]
codesign = os.environ["C11_SIGN_CODESIGN"]
MACHO_MAGIC = {b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf",
               b"\xfe\xed\xfa\xce", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}

def run(argv, timeout):
    try:
        proc = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
    except subprocess.TimeoutExpired:
        sys.stderr.write("c11-release: timed out: %s\n" % os.path.basename(argv[0]))
        return 1
    if proc.returncode != 0:
        sys.stderr.write(proc.stderr.decode("utf-8", "replace"))
        sys.stderr.write(proc.stdout.decode("utf-8", "replace"))
        sys.stderr.write("c11-release: command failed: %s\n" % os.path.basename(argv[0]))
        return proc.returncode or 1
    return 0

status = 0
targets = []
mac_os = os.path.join(app, "Contents", "MacOS")
if os.path.isdir(mac_os):
    for name in sorted(os.listdir(mac_os)):
        path = os.path.join(mac_os, name)
        if os.path.isfile(path) and not os.path.islink(path):
            targets.append(path)
# Every Mach-O in Resources/bin (c11, ghostty, any later helper):
# codesign --deep does not reach Resources, and notarization rejects
# an unsigned or unhardened executable. Scripts stay sealed resources.
bundled_bin = os.path.join(app, "Contents", "Resources", "bin")
if os.path.isdir(bundled_bin):
    for name in sorted(os.listdir(bundled_bin)):
        path = os.path.join(bundled_bin, name)
        if name.startswith("._") or os.path.islink(path) or not os.path.isfile(path):
            continue
        with open(path, "rb") as handle:
            magic = handle.read(4)
        if magic in MACHO_MAGIC:
            targets.append(path)
for path in targets:
    status = run([codesign, "--force", "--options", "runtime", "--timestamp",
                  "--sign", identity, "--entitlements", entitlements,
                  "--keychain", keychain, path], 180)
    if status != 0:
        break
if status == 0:
    status = run([codesign, "--force", "--options", "runtime", "--timestamp",
                  "--sign", identity, "--entitlements", entitlements,
                  "--keychain", keychain, "--deep", app], 180)
# C11H-66: the bundled hc core. --deep above gave it the app's
# entitlements; it is signed again alone, hardened and with none (what
# passed the hc contract suite). The signed file's hash goes into the
# sealed hc-pin.json, then the app is signed again without --deep so the
# helper keeps its own signature.
helper = os.path.join(app, "Contents", "Helpers", "herdr-core")
manifest = os.path.join(app, "Contents", "Resources", "hc-pin.json")
if status == 0 and os.path.isfile(helper):
    if not os.path.isfile(manifest):
        sys.stderr.write("c11-release: Contents/Helpers/herdr-core has no hc-pin.json\n")
        status = 1
    else:
        helpers = os.path.dirname(helper)
        os.chmod(helpers, 0o755)
        status = run([codesign, "--force", "--options", "runtime", "--timestamp",
                      "--identifier", "com.stage11.c11.herdr-core", "--sign", identity,
                      "--keychain", keychain, helper], 180)
    if status == 0:
        with open(manifest, "r", encoding="utf-8") as handle:
            record = json.load(handle)
        digest = hashlib.sha256()
        with open(helper, "rb") as handle:
            for chunk in iter(lambda: handle.read(1 << 20), b""):
                digest.update(chunk)
        record["executableSHA256"] = digest.hexdigest()
        with open(manifest + ".tmp", "w", encoding="utf-8") as handle:
            json.dump(record, handle, separators=(",", ":"))
            handle.write("\n")
        os.replace(manifest + ".tmp", manifest)
        status = run([codesign, "--force", "--options", "runtime", "--timestamp",
                      "--sign", identity, "--entitlements", entitlements,
                      "--keychain", keychain, app], 180)
if status == 0:
    status = run([codesign, "--verify", "--deep", "--strict", "--verbose=2", app], 60)
raise SystemExit(status)
PY
}

write_zip() {
  local app="$1"
  local stage script_copy
  stage="$(mktemp -d "${TMPDIR:-/tmp}/c11-release.XXXXXX")" || return 1
  if ! mkdir -p "$stage/c11"; then
    rm -rf "$stage"
    return 1
  fi
  if ! ditto "$app" "$stage/c11/c11.app"; then
    rm -rf "$stage"
    printf 'c11-release: could not stage %s\n' "$app" >&2
    return 1
  fi
  script_copy="$stage/c11/c11-install.sh"
  if ! cp "$INSTALL_SH" "$script_copy"; then
    rm -rf "$stage"
    printf 'c11-release: could not copy the installer\n' >&2
    return 1
  fi
  if ! chmod +x "$script_copy"; then
    rm -rf "$stage"
    return 1
  fi
  if ! cp "$GUIDE" "$stage/c11/README.md"; then
    rm -rf "$stage"
    printf 'c11-release: could not copy the install guide\n' >&2
    return 1
  fi
  if grep -q 'PLACEHOLDER' "$GUIDE"; then
    printf 'c11-release: warning: the install guide still has PLACEHOLDER blocks; fill them before handing this zip to a friend\n' >&2
  fi
  if ! mkdir -p "$(dirname "$ARTIFACT")"; then
    rm -rf "$stage"
    return 1
  fi
  rm -f "$ARTIFACT" "$ARTIFACT.identity.txt" "$ARTIFACT.sha256"
  if ! ditto -c -k --keepParent "$stage/c11" "$ARTIFACT"; then
    rm -f "$ARTIFACT"
    rm -rf "$stage"
    printf 'c11-release: could not write %s\n' "$ARTIFACT" >&2
    return 1
  fi
  rm -rf "$stage"
  if ! write_identity "$app"; then
    rm -f "$ARTIFACT" "$ARTIFACT.identity.txt" "$ARTIFACT.sha256"
    printf 'c11-release: could not write %s.identity.txt\n' "$ARTIFACT" >&2
    return 1
  fi
  printf 'artifact %s\n' "$ARTIFACT"
  return 0
}

# Beside the zip, not in it: which build this is, so two artifacts (and the
# one Atin installs) can be told apart without unzipping.
write_identity() {
  local app="$1"
  python3 -I - "$app/Contents/Info.plist" "$ARTIFACT" "$ARTIFACT.identity.txt" "$NOTARY_RECORD" <<'PY'
import hashlib, os, plistlib, sys
info_path, zip_path, out, record = sys.argv[1:5]
with open(info_path, "rb") as handle:
    info = plistlib.load(handle)
digest = hashlib.sha256()
with open(zip_path, "rb") as handle:
    for chunk in iter(lambda: handle.read(1 << 20), b""):
        digest.update(chunk)
# A build is named by its c11 version line (C11Version, 1.7.6-h4), else the plain version,
# as C11BuildIdentity.versionLine does: "c11 1.7.6-h4 (build 145.4)".
short = info.get("CFBundleShortVersionString", "")
build = info.get("CFBundleVersion", "")
line = info.get("C11Version", "")
if not isinstance(line, str) or not line.strip() or "$(" in line:
    line = short
line = line.strip()
rows = [
    ("release", "c11 %s (build %s)" % (line, build)),
    ("c11_version", line),
    ("bundle_id", info.get("CFBundleIdentifier", "")),
    ("version", short),
    ("build", build),
    ("commit", info.get("C11Commit", "")),
    ("zip_sha256", digest.hexdigest()),
]
if record and os.path.exists(record):
    # notary_id, notary_status and stapled, written by notarize_app.
    with open(record, "r", encoding="utf-8") as handle:
        for line in handle:
            key, sep, value = line.rstrip("\n").partition("=")
            if sep and key in ("notary_id", "notary_status", "stapled"):
                rows.append((key, value))
tmp = out + ".incoming"
with open(tmp, "w", encoding="utf-8") as handle:
    for key, value in rows:
        handle.write("%s=%s\n" % (key, value))
os.replace(tmp, out)
# <zip>.sha256 in shasum's format, so `shasum -a 256 -c` checks the zip.
sha_out = zip_path + ".sha256"
with open(sha_out + ".incoming", "w", encoding="utf-8") as handle:
    handle.write("%s  %s\n" % (digest.hexdigest(), os.path.basename(zip_path)))
os.replace(sha_out + ".incoming", sha_out)
PY
}

stage_app() {
  local src="$1"
  local work app
  work="$(mktemp -d "${TMPDIR:-/tmp}/c11-sign.XXXXXX")" || return 1
  app="$work/c11.app"
  if ! ditto "$src" "$app"; then
    rm -rf "$work"
    printf 'c11-release: could not copy %s\n' "$src" >&2
    return 1
  fi
  printf '%s\n' "$app"
  return 0
}

# The tag's products are shared with other builds on it. Sign only the app
# this HEAD produced (the build phase stamps C11Commit), never a leftover.
check_commit() {
  local app="$1" want got
  want="$(git -C "$ROOT" rev-parse --short=9 HEAD)" || die "cannot read HEAD"
  got="$("$PLISTBUDDY" -c 'Print :C11Commit' "$app/Contents/Info.plist" 2>/dev/null || true)"
  [[ "$got" == "$want" ]] || die "refusing to sign $app: built from ${got:-unknown commit}, HEAD is $want"
}

# remote_build.py renames the tag's derived-release to derived-release.noindex (Spotlight skips
# it) on its first build there; a build from an older script still writes the old name. When
# both hold an app, the one built from HEAD wins; check_commit refuses any other.
pristine_app() {
  local tag_dir products head first=""
  tag_dir="$BUILD_ROOT/$(slug_of "$TAG")"
  head="$(git -C "$ROOT" rev-parse --short=9 HEAD)" || die "cannot read HEAD"
  for products in "$tag_dir/derived-release.noindex/Build/Products/Release" \
                  "$tag_dir/derived-release/Build/Products/Release"; do
    [[ -d "$products/c11.app" ]] || continue
    if [[ "$("$PLISTBUDDY" -c 'Print :C11Commit' "$products/c11.app/Contents/Info.plist" 2>/dev/null)" == "$head" ]]; then
      printf '%s\n' "$products/c11.app"
      return 0
    fi
    [[ -n "$first" ]] || first="$products/c11.app"
  done
  [[ -z "$first" ]] || { printf '%s\n' "$first"; return 0; }
  die "no pristine app under $tag_dir/derived-release.noindex or $tag_dir/derived-release"
}

# The keychain phase, run as the leased job: sign, then notarize when asked.
sign_and_notarize() {
  local app="$1"
  local sign_rc=0
  set +e
  sign_app "$app"
  sign_rc=$?
  step_end sign "$sign_rc"
  if [[ "$sign_rc" -ne 0 ]]; then
    return "$sign_rc"
  fi
  if [[ "$NOTARIZE" -eq 1 ]]; then
    notarize_app "$app"
    return $?
  fi
  return 0
}

do_sign_source() {
  local src="$1"
  local staged=""
  local stage_rc=0
  local rc=0
  # Explicit statuses. An OR-tested subshell would turn set -e off for the
  # whole sign, and a later printf would report a failed signature as success.
  step_begin stage
  staged="$(stage_app "$src")" || stage_rc=$?
  step_end stage "$stage_rc"
  if [[ "$stage_rc" -eq 0 && -n "$staged" && -d "$staged" ]]; then
    timing_note_build "$staged"
  fi
  if [[ "$stage_rc" -ne 0 || -z "$staged" || ! -d "$staged" ]]; then
    if [[ -n "$staged" ]]; then
      rm -rf "$(dirname "$staged")"
    fi
    return 1
  fi
  # Each phase that can exit on refusal or failure runs in a subshell, so the
  # cleanup below is still reached. The keychain lease is taken and ended here,
  # in the main shell, around the only phase that uses the keychain: after
  # every refusal, before stapling and the zip. That phase runs as its own job
  # (run_leased_job); the EXIT trap stops it and ends the lease if this shell
  # exits first.
  # set +e is deliberate: each status is checked, and the zip runs only after sign.
  set +e
  (
    set +e
    step_begin sign
    prepare_app "$staged"
  )
  rc=$?
  if [[ "$rc" -eq 0 && "${C11_SIGN_DRY:-0}" != "1" ]]; then
    catch_signals
    take_keychain_lease || rc=$?
  fi
  if [[ "$rc" -ne 0 ]]; then
    step_end sign "$rc"
  else
    if [[ "$NOTARIZE" -eq 1 ]]; then
      NOTARY_RECORD="$(dirname "$staged")/notary-record.txt"
    fi
    run_leased_job sign_and_notarize "$staged"
    rc=$?
  fi
  end_keychain_lease
  release_signals
  if [[ "$rc" -eq 0 ]]; then
    (
      set +e
      if [[ "$NOTARIZE" -eq 1 ]]; then
        staple_app "$staged"
        staple_rc=$?
        if [[ "$staple_rc" -ne 0 ]]; then
          exit "$staple_rc"
        fi
      fi
      step_begin zip
      write_zip "$staged"
      zip_rc=$?
      step_end zip "$zip_rc"
      exit "$zip_rc"
    )
    rc=$?
  fi
  set -e
  rm -rf "$(dirname "$staged")"
  return "$rc"
}

do_build() {
  local app=""
  local app_rc=0
  [[ -x "$ATLAS_BUILD" ]] || die "atlas-build is not executable at $ATLAS_BUILD"
  local build_rc=0
  step_begin build
  "$ATLAS_BUILD" --tag "$TAG" --mode release --clean --wmo --universal || build_rc=$?
  step_end build "$build_rc"
  [[ "$build_rc" -eq 0 ]] || return "$build_rc"
  # Finding the product and checking its commit; a die here ends the step.
  step_begin locate
  app="$(pristine_app)" || app_rc=$?
  if [[ "$app_rc" -ne 0 || -z "$app" || ! -d "$app" ]]; then
    step_end locate 1
    return 1
  fi
  # A non-c11 product is refused by prepare_app with its own message.
  if [[ "$(bundle_id_of "$app")" == "$EXPECTED_BUNDLE_ID" ]]; then
    check_commit "$app"
  fi
  step_end locate 0
  do_sign_source "$app"
}

# Notarize the signed app, inside the run's keychain lease: notarytool reads
# its profile from the release keychain. Runs before the zip is written, so a
# rejected app is never published.
notarize_app() {
  local app="$1"
  local work submit
  if [[ "${C11_SIGN_DRY:-0}" == "1" ]]; then
    printf 'notarize-dry %s\n' "$app"
    return 0
  fi
  step_begin notarize
  work="$(dirname "$app")"
  submit="$work/c11-notary.zip"
  rm -f "$submit"
  if ! ditto -c -k --sequesterRsrc --keepParent "$app" "$submit"; then
    rm -f "$submit"
    step_end notarize 1
    printf 'c11-release: could not archive the app for notarization\n' >&2
    return 1
  fi
  if ! mkdir -p "$(dirname "$ARTIFACT")"; then
    rm -f "$submit"
    step_end notarize 1
    return 1
  fi
  rm -f "$ARTIFACT.notary-log.json"
  if ! C11_NOTARY_ZIP="$submit" \
    C11_NOTARY_RECORD="$NOTARY_RECORD" \
    C11_NOTARY_LOG="$ARTIFACT.notary-log.json" \
    C11_NOTARY_PROFILE_NAME="$NOTARY_PROFILE" \
    C11_SIGN_KEYCHAIN="$KEYCHAIN" \
    C11_NOTARY_XCRUN="$XCRUN" \
    python3 -I - <<'PY'
import json, os, subprocess, sys

submit = os.environ["C11_NOTARY_ZIP"]
record = os.environ["C11_NOTARY_RECORD"]
log_path = os.environ["C11_NOTARY_LOG"]
profile = os.environ["C11_NOTARY_PROFILE_NAME"]
keychain = os.environ["C11_SIGN_KEYCHAIN"]
xcrun = os.environ["C11_NOTARY_XCRUN"]
creds = ["--keychain-profile", profile, "--keychain", keychain]

def run(argv, timeout):
    try:
        proc = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
    except subprocess.TimeoutExpired:
        sys.stderr.write("c11-release: timed out: %s %s\n" % (os.path.basename(argv[0]), argv[1]))
        return 1, ""
    out = proc.stdout.decode("utf-8", "replace")
    if proc.returncode != 0:
        sys.stderr.write(proc.stderr.decode("utf-8", "replace"))
    return proc.returncode, out

status = 1
# notarytool exits non-zero on Invalid; its JSON still names the id.
rc, out = run([xcrun, "notarytool", "submit", submit, *creds,
               "--wait", "--timeout", "1h", "--output-format", "json"], 3900)
try:
    result = json.loads(out) if out.strip() else {}
except ValueError:
    result = {}
if not isinstance(result, dict):
    result = {}
sub_id = str(result.get("id", ""))
sub_status = str(result.get("status", ""))
print("notarization %s: %s" % (sub_id or "<no id>", sub_status or "<no status>"))
if sub_status == "Accepted" and rc == 0:
    with open(record, "w", encoding="utf-8") as handle:
        handle.write("notary_id=%s\nnotary_status=Accepted\n" % sub_id)
    status = 0
else:
    if sub_id:
        run([xcrun, "notarytool", "log", sub_id, *creds, log_path], 300)
        if os.path.exists(log_path):
            sys.stderr.write("c11-release: notary log at %s\n" % log_path)
    sys.stderr.write("c11-release: notarization failed: %s\n" % (sub_status or "submit error"))
raise SystemExit(status)
PY
  then
    rm -f "$submit"
    step_end notarize 1
    return 1
  fi
  rm -f "$submit"
  step_end notarize 0
  return 0
}

# Staple the accepted ticket and validate it. Needs no keychain, so it runs
# after the lease has ended, and before the zip, so an unstapled app is never
# published.
staple_app() {
  local app="$1"
  local attempt
  if [[ "${C11_SIGN_DRY:-0}" == "1" ]]; then
    return 0
  fi
  step_begin staple
  # The ticket service is reached over the network; stapler fails transiently.
  attempt=1
  until "$XCRUN" stapler staple "$app"; do
    if [[ "$attempt" -ge "$STAPLE_TRIES" ]]; then
      step_end staple 1
      printf 'c11-release: stapler staple failed after %s attempts\n' "$attempt" >&2
      return 1
    fi
    sleep $((attempt * STAPLE_SLEEP))
    attempt=$((attempt + 1))
  done
  if ! "$XCRUN" stapler validate "$app"; then
    step_end staple 1
    printf 'c11-release: stapler validate failed\n' >&2
    return 1
  fi
  step_end staple 0
  printf 'stapled=yes\n' >> "$NOTARY_RECORD"
  return 0
}

BUILD=0
SIGN_APP=""
NOTARIZE=0
REMOTE_ARTIFACTS=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --build) BUILD=1; shift ;;
    --sign-app)
      [[ $# -ge 2 ]] || die "--sign-app needs a path"
      SIGN_APP="$2"
      shift 2
      ;;
    --notarize) NOTARIZE=1; shift ;;
    --remote-artifacts)
      [[ $# -ge 2 && -d "$2" ]] || die "--remote-artifacts needs a folder"
      REMOTE_ARTIFACTS="$(cd "$2" && pwd)"
      shift 2
      ;;
    *) die "unknown option $1" ;;
  esac
done

[[ -x "$INSTALL_SH" ]] || die "missing $INSTALL_SH"
[[ -f "$GUIDE" ]] || die "missing $GUIDE"
# The keychain is chosen only by C11_SIGNING_KEYCHAIN and opened only through its
# lease. A password-file setting would otherwise be ignored silently.
for retired in C11_RELEASE_KEYCHAIN C11_KEYCHAIN C11_KEYCHAIN_PASS_FILE \
  C11_REF_RELEASE_KEYCHAIN C11_REF_RELEASE_KEYCHAIN_PASS; do
  if [[ -n "${!retired:-}" ]]; then
    die "$retired is not read: the keychain is C11_SIGNING_KEYCHAIN, opened through the lease helper C11_SIGNING_KEYCHAIN_HELPER"
  fi
done
# Before any build, lease or submission: notarization needs the Orchestrator's go.
if [[ "$NOTARIZE" -eq 1 && "${C11_NOTARIZE_GO:-0}" != "1" ]]; then
  die "refusing notarization without the Orchestrator's go (C11_NOTARIZE_GO=1)"
fi
if [[ "$BUILD" -eq 1 && -n "$SIGN_APP" ]]; then
  die "use either --build or --sign-app"
fi
if [[ "$BUILD" -eq 0 && -z "$SIGN_APP" ]]; then
  usage >&2
  exit 2
fi

trap 'on_exit $? || :' EXIT
if [[ -n "$SIGN_APP" ]]; then
  [[ -d "$SIGN_APP" ]] || die "not an app: $SIGN_APP"
  MODE="sign-app"
  timing_start
  do_sign_source "$SIGN_APP" || exit $?
else
  MODE="build"
  timing_start
  do_build || exit $?
fi
