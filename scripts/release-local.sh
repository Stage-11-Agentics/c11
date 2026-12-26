#!/usr/bin/env bash
# Production release of c11 without GitHub Actions (the release path, C11-542).
#
# Mirrors .github/workflows/release.yml step for step. On the build host, with
# --host local and C11_SIGNING_KEYCHAIN, it runs end to end there: the build in
# place, then daemon assets, Sparkle keys, codesign, notarize, staple, DMG,
# Sparkle appcast, GitHub release, Homebrew cask dispatch and Sentry dSYMs
# (after publishing), signed from the build host's release keychain. Without those two,
# it builds on the build host (--host, else C11_REMOTE_HOST: scripts/dev-hosts.sh) over ssh and runs the tail on the calling Mac from its
# login keychain.
#
# gh release create/upload use the REST API, so GitHub Actions billing does
# not apply. Run from a clean checkout of the release tag:
#
#   scripts/release-local.sh vX.Y.Z              # real release
#   scripts/release-local.sh --dry-run vX.Y.Z    # stops before notarization; publishes nothing
#   scripts/release-local.sh --stage vX.Y.Z      # signs, notarizes and signs the appcast; publishes nothing
#
# See --help. Every step is logged to build-release-local/<tag>/release-local.log.
set -euo pipefail

# ---------------------------------------------------------------- constants --
REPO_SLUG="Stage-11-Agentics/c11"
SIGNING_IDENTITY="${C11_SIGNING_IDENTITY:-Developer ID Application: Authentic Technologies Inc. (UKQ4QALWD4)}"
# notarytool keychain profiles for team UKQ4QALWD4, tried in order unless
# C11_NOTARY_PROFILE names one. acetate-notary is the same team's profile that
# the operator's laptop already holds.
NOTARY_PROFILE_CANDIDATES=(c11-notary acetate-notary)
NOTARY_PROFILE="${C11_NOTARY_PROFILE:-${NOTARY_PROFILE_CANDIDATES[0]}}"
# The Apple team the release is signed and notarized for, from the identity.
TEAM_ID="$(sed -nE 's/.*\(([A-Z0-9]{10})\)$/\1/p' <<<"$SIGNING_IDENTITY")"
# Signing-keychain mode (a release run on the build host while the operator's Mac
# sleeps): the Developer ID identity, the notary profile and the Sparkle key
# live in a dedicated keychain that is locked at rest. The run takes one
# launchd unlock lease through the helper and the exit trap locks it again.
# Unset, everything comes from the login keychain of the Mac running this.
SIGNING_KEYCHAIN="${C11_SIGNING_KEYCHAIN:-}"
SIGNING_KEYCHAIN_HELPER="${C11_SIGNING_KEYCHAIN_HELPER:-$HOME/.acetate-release/bin/release_keychain.sh}"
KC_ARGS=()
[[ -n "$SIGNING_KEYCHAIN" ]] && KC_ARGS=(--keychain "$SIGNING_KEYCHAIN")
KEYCHAIN_LEASED=0
SPARKLE_ACCOUNT="${C11_SPARKLE_ACCOUNT:-c11mux}"
# The public half of the c11mux key; every shipped c11 trusts only this key.
SPARKLE_PUBLIC_KEY="naW2p9Qixxto6tuJUi+NgmJU8EOx2vdRazhi0jwBALk="
SPARKLE_FEED_URL="https://github.com/${REPO_SLUG}/releases/latest/download/appcast.xml"
# DTXcode of the toolchain the release must be built with: Xcode 26.3, which
# remote-build.sh selects on the build host for Release builds (SDK macosx26.2). The
# pin moved from 1640 (Xcode 16.4, which does not launch on macOS 26.2 or
# later) on Atin's go, 2026-10-31. A real run refuses an app built with any
# other Xcode; moving the pin is a deliberate SDK change.
RELEASE_DTXCODE="${C11_RELEASE_DTXCODE:-2630}"
CREATE_DMG_VERSION="8.0.0"   # release.yml env.CREATE_DMG_VERSION
SENTRY_ORG="stage-11-kl"
SENTRY_PROJECT="c11"
DMG_NAME="c11-macos.dmg"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

usage() {
  cat <<'EOF'
Usage: scripts/release-local.sh [options] <vX.Y.Z>

Builds, signs, notarizes and publishes a c11 release without GitHub Actions.
The Release build runs on the build host; everything after it runs here.

Options:
  --dry-run              Run every step up to, not including, notarization.
                         The DMG and appcast are still produced locally as a
                         rehearsal (unnotarized, appcast signed with a
                         throwaway key so the c11mux key is never read).
                         Notarize, staple, Sentry and every publish step only
                         print what they would do. Publishes nothing.
  --stage                Run every step of a real release up to, not
                         including, publishing: signed with the release
                         identity, app and DMG notarized and stapled, the
                         appcast signed with the c11mux key and verified. No
                         tag is needed and nothing is published: no GitHub
                         release, upload, Homebrew dispatch or Sentry
                         upload. The signed app, DMG, appcast and every
                         release asset are kept in
                         build-release-local/<tag>/stage/ with stage.json
                         (their hashes), so a guest can install the update
                         through Sparkle before anything is tagged. The
                         later real run (--reuse-build) signs and notarizes
                         the same build again and publishes that.
  --skip-notarize-check  Skip the preflight that proves the notarytool
                         keychain profile works before the long build.
  --skip-sentry          Skip the Sentry dSYM upload (it is also skipped when
                         SENTRY_AUTH_TOKEN is unset, as in release.yml).
  --reuse-build          Reuse the build-host build already in
                         build-release-local/<tag>/pristine when it was built
                         from this HEAD (rerun the tail after a failure).
  --remote-artifacts <dir>
                         C11H-392: <dir> holds herdr-core and c11 for x86-64
                         Linux (the pinned hc build and the CLI built for
                         Linux from this tag). Before signing, the app names
                         them by hash (scripts/c11-remote-artifacts.sh stamp),
                         and they are published with the release. Without it
                         the release refuses to add a Linux machine.
  --host <ssh-host>      Build host (else C11_REMOTE_HOST, from the environment
                         or ~/.config/c11/dev-hosts). "local" builds in place
                         on this machine, for a release driven on the build
                         host itself.
  -h, --help             Show this help.

Environment overrides: C11_SIGNING_IDENTITY, C11_NOTARY_PROFILE,
C11_SPARKLE_ACCOUNT, C11_RELEASE_DTXCODE (toolchain pin, see the constant),
SENTRY_AUTH_TOKEN.

Guards (stage run): the real run's, except that the tag need not exist; if it
exists locally or on origin it must name HEAD, and no GitHub release may exist
for it.

Guards (real run): HEAD must equal the tag's commit locally and on origin, the
tree must be clean, MARKETING_VERSION must equal the tag, and the release must
not already hold any of the immutable assets (scripts/release_asset_guard.js).
The release is created as a draft, every asset is verified, and only then is it
published and given the `latest` slot, so `latest` always carries appcast.xml.
Existing assets are never overwritten.
EOF
}

DRY_RUN=0
STAGE=0
SKIP_NOTARIZE_CHECK=0
SKIP_SENTRY=0
REUSE_BUILD=0
HOST=""
TAG=""
REMOTE_ARTIFACTS=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --stage) STAGE=1; shift ;;
    --skip-notarize-check) SKIP_NOTARIZE_CHECK=1; shift ;;
    --skip-sentry) SKIP_SENTRY=1; shift ;;
    --reuse-build) REUSE_BUILD=1; shift ;;
    --host) HOST="${2:?--host needs a value}"; shift 2 ;;
    --remote-artifacts)
      [[ -d "${2:-}" && -f "$2/herdr-core" && -f "$2/c11" ]] \
        || { echo "error: --remote-artifacts needs a folder holding herdr-core and c11" >&2; exit 2; }
      REMOTE_ARTIFACTS="$(cd "$2" && pwd)"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "error: unknown option $1" >&2; usage >&2; exit 2 ;;
    *)
      [[ -z "$TAG" ]] || { echo "error: one tag only" >&2; exit 2; }
      TAG="$1"; shift ;;
  esac
done
[[ -n "$TAG" ]] || { usage >&2; exit 2; }
if [[ "$STAGE" -eq 1 ]]; then
  [[ "$DRY_RUN" -eq 0 ]] || { echo "error: --stage and --dry-run exclude each other" >&2; exit 2; }
  # A stage run publishes nothing, so it has nothing to upload to Sentry.
  SKIP_SENTRY=1
fi
if [[ -z "$HOST" ]]; then
  # shellcheck source=dev-hosts.sh
  source "$ROOT/scripts/dev-hosts.sh"
  HOST="$(c11_dev_host C11_REMOTE_HOST --host)" || exit 2
fi
# Only versioned tags take this path; artifact releases (xcframework-*,
# nightly) never do, so they can never be handed the `latest` slot here.
if ! [[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "error: tag must look like vX.Y.Z (got '$TAG')" >&2
  exit 2
fi
VERSION="${TAG#v}"

OUT="$ROOT/build-release-local/$TAG"
mkdir -p "$OUT"
LOG="$OUT/release-local.log"
exec > >(tee -a "$LOG") 2>&1

MODE_LABEL="REAL RUN"
[[ "$DRY_RUN" -eq 1 ]] && MODE_LABEL="DRY RUN"
[[ "$STAGE" -eq 1 ]] && MODE_LABEL="STAGE RUN"
STEP=0
TIMINGS="$OUT/timings.tsv"
: >"$TIMINGS"
# Every step's wall time goes to $OUT/timings.tsv; the summary prints them and
# appends one JSON line per run to build-release-local/timings.jsonl.
RUN_START="$(date +%s)"
STEP_NAME=""
STEP_START=0
PUBLISHED_AT=""
step_close() {
  [[ -n "$STEP_NAME" ]] || return 0
  printf '%s\t%s\n' "$(( $(date +%s) - STEP_START ))" "$STEP_NAME" >>"$TIMINGS"
  STEP_NAME=""
}
step() {
  step_close
  STEP=$((STEP + 1))
  STEP_NAME="$1"
  STEP_START="$(date +%s)"
  printf '\n==== [%s] step %d: %s (%s)\n' "$(date '+%H:%M:%S')" "$STEP" "$1" "$MODE_LABEL"
}
note() { printf '  %s\n' "$*"; }
die() { printf '\nRELEASE-LOCAL FAILED: %s\n' "$*" >&2; exit 1; }
# Prints a command a dry run skips, shell-quoted so it can be pasted.
would() { printf '  WOULD RUN:'; printf ' %q' "$@"; printf '\n'; }

RELEASE_NOTES="$OUT/release-notes.md"
if ! "$ROOT/scripts/extract-release-notes.sh" "$VERSION" "$ROOT/CHANGELOG.md" >"$RELEASE_NOTES"; then
  die "could not extract the $TAG section from CHANGELOG.md"
fi
note "release body source: CHANGELOG.md section for $TAG ($RELEASE_NOTES)"

KEY_DIR=""
DAEMON_PID=""
HOLD_STATE="$OUT/release-hold.$$.json"   # this run's own: another run of this tag may hold the host too
cleanup() {
  # The exported Sparkle key lives only in this 0700 dir during step 13.
  if [[ -n "$KEY_DIR" && -d "$KEY_DIR" ]]; then rm -rf "$KEY_DIR"; fi
  # The signing keychain goes back to locked on every exit path.
  if [[ "$KEYCHAIN_LEASED" -eq 1 ]]; then
    perl -e 'alarm 30; exec @ARGV' "$SIGNING_KEYCHAIN_HELPER" lock $$ >/dev/null 2>&1 || true
  fi
  # An early exit must not leave the background daemon build running.
  if [[ -n "$DAEMON_PID" ]] && kill -0 "$DAEMON_PID" 2>/dev/null; then
    pkill -TERM -P "$DAEMON_PID" 2>/dev/null || true
    kill "$DAEMON_PID" 2>/dev/null || true
    wait "$DAEMON_PID" 2>/dev/null || true
  fi
  # Let the shared build host go, however this run ended. Nothing to do before the hold was taken.
  python3 "$ROOT/scripts/release_hold.py" stop --state "$HOLD_STATE" || true
}
trap cleanup EXIT

printf '==== release-local %s %s at %s\n' "$TAG" "$MODE_LABEL" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
note "repo root: $ROOT"
note "output:    $OUT"

# ---------------------------------------------------------------- preflight --
step "Preflight: tools, tag, tree, version"
for tool in gh jq node npx go python3 xcrun ssh rsync swift codesign lipo shasum ditto openssl curl; do
  command -v "$tool" >/dev/null 2>&1 || die "missing tool: $tool"
done
gh auth status >/dev/null 2>&1 || die "gh is not authenticated"

HEAD_SHA="$(git rev-parse HEAD)"
note "HEAD: $HEAD_SHA"
# Run in preflight and again right before publishing, so a re-pointed tag is caught.
check_tag() {
  local tag_sha remote_refs origin_sha
  tag_sha="$(git rev-parse -q --verify "refs/tags/$TAG^{commit}" 2>/dev/null || true)"
  remote_refs="$(git ls-remote origin "refs/tags/$TAG" "refs/tags/$TAG^{}")" || die "git ls-remote origin failed"
  # An annotated tag lists its peeled commit as refs/tags/<tag>^{}; prefer it.
  origin_sha="$(awk -v t="refs/tags/$TAG" \
    '$2 == t "^{}" {peeled = $1} $2 == t {plain = $1} END {print (peeled != "" ? peeled : plain)}' <<<"$remote_refs")"
  note "tag $TAG locally: ${tag_sha:-absent}; on origin: ${origin_sha:-absent}"
  if [[ "$tag_sha" != "$HEAD_SHA" || "$origin_sha" != "$HEAD_SHA" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      note "WARNING: HEAD is not the commit of $TAG locally and on origin; allowed only because --dry-run."
    elif [[ "$STAGE" -eq 1 ]]; then
      # The tag need not exist yet, but a tag that names another commit means the
      # real run would publish a different build than the one staged here.
      [[ -z "$tag_sha" || "$tag_sha" == "$HEAD_SHA" ]] || die "$TAG exists locally at $tag_sha, not HEAD $HEAD_SHA"
      [[ -z "$origin_sha" || "$origin_sha" == "$HEAD_SHA" ]] || die "$TAG exists on origin at $origin_sha, not HEAD $HEAD_SHA"
      note "stage run: $TAG is not required to exist; the staged artifacts are of HEAD $HEAD_SHA."
    else
      die "HEAD ($HEAD_SHA) must equal $TAG's commit locally (${tag_sha:-absent}) and on origin (${origin_sha:-absent})."
    fi
  fi
}
check_tag

DIRTY="$(git status --porcelain)"
if [[ -n "$DIRTY" ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    note "WARNING: working tree is dirty; remote-build ships the dirty files as an overlay (dry run only):"
    printf '%s\n' "$DIRTY" | sed 's/^/    /'
  else
    die "working tree must be clean for a release:"$'\n'"$DIRTY"
  fi
fi

PBX_VERSIONS="$(grep -E '^\s*MARKETING_VERSION = ' GhosttyTabs.xcodeproj/project.pbxproj | sed -E 's/.*= ([^;]+);/\1/' | sort -u)"
PBX_BUILDS="$(grep -E '^\s*CURRENT_PROJECT_VERSION = ' GhosttyTabs.xcodeproj/project.pbxproj | sed -E 's/.*= ([^;]+);/\1/' | sort -u)"
note "MARKETING_VERSION: $PBX_VERSIONS; CURRENT_PROJECT_VERSION: $PBX_BUILDS"
[[ "$(wc -l <<<"$PBX_VERSIONS" | tr -d ' ')" == "1" ]] || die "targets disagree on MARKETING_VERSION"
if [[ "$PBX_VERSIONS" != "$VERSION" ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    note "WARNING: MARKETING_VERSION $PBX_VERSIONS != tag version $VERSION; allowed only because --dry-run."
  else
    die "MARKETING_VERSION $PBX_VERSIONS != tag version $VERSION"
  fi
fi

# The build host is shared with other projects, so a cut holds it from here, the first heavy step, to
# its end (scripts/release_hold.py). A held or busy host stops the run with a numbered "Needs you" item.
HOLD_NEED=12   # the release build's own cap, xcodebuild -jobs 12
if [[ "$REUSE_BUILD" -eq 1 && -d "$OUT/pristine/c11.app" \
      && "$(jq -r .head "$OUT/pristine/build-identity.json" 2>/dev/null)" == "$HEAD_SHA" ]]; then
  HOLD_NEED=4   # the build step will reuse that build, which leaves signing, notarizing and the DMG
fi
HOLD_WHY="$VERSION cut"
[[ "$STAGE" -eq 1 ]] && HOLD_WHY="$VERSION cut, stage"
[[ "$DRY_RUN" -eq 1 ]] && HOLD_WHY="$VERSION cut, dry run"
python3 "$ROOT/scripts/release_hold.py" start --state "$HOLD_STATE" --host "$HOST" --why "$HOLD_WHY" \
  --need "$HOLD_NEED" --parent $$ || die "the build host is not free for this cut (see \"Needs you\" above)"

# The remote daemon assets depend only on the version and tag, so they build
# here in the background, alongside the build-host build, and are collected at
# their step (which still checks the built app carries this same version).
DAEMON_DIR="$OUT/remote-daemon-assets"
DAEMON_LOG="$OUT/remote-daemon-assets.log"
"$ROOT/scripts/build_remote_daemon_release_assets.sh" \
  --version "$PBX_VERSIONS" \
  --release-tag "$TAG" \
  --repo "$REPO_SLUG" \
  --output-dir "$DAEMON_DIR" >"$DAEMON_LOG" 2>&1 &
DAEMON_PID=$!
note "remote daemon assets building in the background (pid $DAEMON_PID, log $DAEMON_LOG)"

if [[ -n "$SIGNING_KEYCHAIN" ]]; then
  [[ -f "$SIGNING_KEYCHAIN" ]] || die "signing keychain not found: $SIGNING_KEYCHAIN"
  [[ -x "$SIGNING_KEYCHAIN_HELPER" ]] || die "signing keychain helper not found: $SIGNING_KEYCHAIN_HELPER"
  # Sized for a cold build plus the tail; the exit trap locks it sooner. The
  # trap is armed before the request: the helper can unlock and still fail its
  # probe afterwards, and that keychain must not stay unlocked.
  KEYCHAIN_LEASED=1
  perl -e 'alarm 90; exec @ARGV' "$SIGNING_KEYCHAIN_HELPER" request-unlock 3600 $$ >/dev/null \
    || die "could not unlock the signing keychain $SIGNING_KEYCHAIN through $SIGNING_KEYCHAIN_HELPER"
  note "signing keychain unlocked for this run (lease $$): $SIGNING_KEYCHAIN"
  # The Sentry org token for the dSYM upload lives in the same keychain
  # (scripts/move-sentry-token-to-atlas.sh); the environment wins when set.
  if [[ -z "${SENTRY_AUTH_TOKEN:-}" && "$SKIP_SENTRY" -eq 0 ]]; then
    if SENTRY_AUTH_TOKEN="$(perl -e 'alarm 30; exec @ARGV' security find-generic-password \
        -s c11-sentry-auth-token -a "$SENTRY_ORG" -w "$SIGNING_KEYCHAIN" 2>/dev/null)" && [[ -n "$SENTRY_AUTH_TOKEN" ]]; then
      export SENTRY_AUTH_TOKEN
      note "Sentry token read from the signing keychain ($SENTRY_ORG)"
    else
      unset SENTRY_AUTH_TOKEN
      note "no Sentry token in the signing keychain; the dSYM upload will be skipped"
    fi
  fi
fi
IDENTITIES="$(security find-identity -v -p codesigning ${KC_ARGS[@]+"${SIGNING_KEYCHAIN}"})" || die "security find-identity failed"
grep -qF "\"$SIGNING_IDENTITY\"" <<<"$IDENTITIES" || die "signing identity not in the keychain: $SIGNING_IDENTITY"
note "signing identity present: $SIGNING_IDENTITY"

if [[ "$SKIP_NOTARIZE_CHECK" -eq 1 ]]; then
  note "notarytool profile check skipped (--skip-notarize-check)"
else
  candidates=("$NOTARY_PROFILE")
  [[ -z "${C11_NOTARY_PROFILE:-}" ]] && candidates=("${NOTARY_PROFILE_CANDIDATES[@]}")
  NOTARY_OK=0
  for profile in "${candidates[@]}"; do
    if xcrun notarytool history --keychain-profile "$profile" ${KC_ARGS[@]+"${KC_ARGS[@]}"} >/dev/null 2>"$OUT/notary-check.err"; then
      NOTARY_PROFILE="$profile"
      NOTARY_OK=1
      break
    fi
  done
fi
if [[ "$SKIP_NOTARIZE_CHECK" -eq 1 ]]; then
  :
elif [[ "$NOTARY_OK" -eq 1 ]]; then
  note "notarytool profile '$NOTARY_PROFILE' works; notarizing for team ${TEAM_ID:-unknown} ($SIGNING_IDENTITY)"
else
  msg="no working notarytool keychain profile (tried: ${candidates[*]}): $(tr '\n' ' ' <"$OUT/notary-check.err")"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    note "WARNING (a real run stops here): $msg"
  else
    die "$msg -- store it with: xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <id> --team-id UKQ4QALWD4"
  fi
fi

# -------------------------------------------------------- immutable guard --
# Same decision table as release.yml's "Guard immutable release assets" step,
# evaluated by the same module (scripts/release_asset_guard.js).
GUARD_JS='
const { evaluateReleaseAssetGuard, releaseAssetNames } = require(process.argv[1]);
const existingAssetNames = JSON.parse(process.argv[2]);
const r = evaluateReleaseAssetGuard({ existingAssetNames, immutableAssetNames: releaseAssetNames({ linux: process.argv[3] === "1" }) });
console.log(JSON.stringify(r));
'
# Prints the release for $TAG as compact JSON, or nothing. Lists releases
# instead of GET releases/tags/<tag>, which never returns drafts.
find_release() {
  local found
  found="$(gh api --paginate "repos/$REPO_SLUG/releases?per_page=100" \
    --jq ".[] | select(.tag_name == \"$TAG\") | {id, draft, prerelease, assets: [.assets[] | {name, size, state, digest}]}")" \
    || die "could not list releases on GitHub"
  [[ "$(jq -s length <<<"$found")" -le 1 ]] || die "more than one release (drafts included) for $TAG; resolve by hand"
  printf '%s' "$found"
}
# phase: preflight | publish. Sets RELEASE_ID and RELEASE_DRAFT.
# update-homebrew.yml runs on its own only after release.yml completes, so a
# release published here dispatches it. The workflow commits only a changed
# cask, so dispatching twice is harmless.
dispatch_homebrew() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    would gh workflow run update-homebrew.yml --repo "$REPO_SLUG" -f "version=$VERSION"
  elif gh workflow run update-homebrew.yml --repo "$REPO_SLUG" -f "version=$VERSION"; then
    note "dispatched update-homebrew.yml for $VERSION (gh run list --repo $REPO_SLUG --workflow update-homebrew.yml)"
  else
    note "WARNING: could not dispatch update-homebrew.yml; the release is published. Run: gh workflow run update-homebrew.yml --repo $REPO_SLUG -f version=$VERSION"
  fi
}

check_guard() {
  local phase="$1" rel names state guard
  rel="$(find_release)"
  if [[ -z "$rel" ]]; then
    RELEASE_ID=""
    RELEASE_DRAFT=""
    note "Release $TAG does not exist yet; safe to build and publish assets."
    return 0
  fi
  RELEASE_ID="$(jq -r .id <<<"$rel")"
  RELEASE_DRAFT="$(jq -r .draft <<<"$rel")"
  names="$(jq -c '[.assets[].name]' <<<"$rel")"
  state="$(node -e "$GUARD_JS" "$ROOT/scripts/release_asset_guard.js" "$names" "${REMOTE_ARTIFACTS:+1}")" || die "release asset guard failed"
  guard="$(jq -r .guardState <<<"$state")"
  note "Release $TAG exists (id $RELEASE_ID, draft $RELEASE_DRAFT); guard state: $guard"
  case "$guard" in
    clear) note "Release $TAG has no immutable release assets yet; continuing." ;;
    partial)
      die "Release $TAG has a partial immutable asset state. Existing: $(jq -r '.conflicts|join(", ")' <<<"$state"). Missing: $(jq -r '.missingImmutableAssets|join(", ")' <<<"$state"). Resolve release assets manually before rerunning." ;;
    complete)
      if [[ "$RELEASE_DRAFT" == "true" ]]; then
        die "draft release $TAG (id $RELEASE_ID) already holds every immutable asset: an earlier run stopped before publishing. Inspect it, then publish it (gh api -X PATCH repos/$REPO_SLUG/releases/$RELEASE_ID -F draft=false -f make_latest=true) or delete it and rerun."
      fi
      if [[ "$phase" == "publish" ]]; then
        die "Release $TAG gained every immutable asset during this run: another publisher raced this one. Nothing was uploaded."
      fi
      note "Release $TAG already contains immutable assets ($(jq -r '.conflicts|join(", ")' <<<"$state"))."
      note "Skipping build, notarization, and upload to preserve existing signed artifacts."
      # A run that published and then failed the Homebrew dispatch is
      # finished by rerunning it: the cask moves only for the latest release.
      if [[ "$(gh api "repos/$REPO_SLUG/releases/latest" --jq .tag_name 2>/dev/null || true)" == "$TAG" ]]; then
        dispatch_homebrew
      else
        note "Homebrew: $TAG is not the latest release; the cask is left alone."
      fi
      exit 0 ;;
    *) die "unexpected guard state: $guard" ;;
  esac
}
# A dispatched release.yml fallback run would publish too; two publishers must never race. Fails
# closed: an API error stops a real run.
check_active_runs() {
  local runs
  runs="$(gh run list --repo "$REPO_SLUG" --workflow release.yml --branch "$TAG" \
    --json databaseId,status --jq '[.[] | select(.status != "completed") | .databaseId] | join(" ")')" \
    || die "could not list release.yml runs"
  if [[ -z "$runs" ]]; then
    note "no active release.yml run for $TAG"
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    note "WARNING: release.yml runs still active for $TAG: $runs (a real run stops here)"
  else
    die "release.yml runs still active for $TAG ($runs); cancel them first: gh run cancel <id> --repo $REPO_SLUG"
  fi
}
step "Guard immutable release assets"
if [[ "$STAGE" -eq 1 ]]; then
  # A stage is only for a version with no release yet (draft or not). A plain
  # assignment, so a failing lookup (find_release dies in the subshell) stops the run.
  STAGE_EXISTING_RELEASE="$(find_release)"
  [[ -z "$STAGE_EXISTING_RELEASE" ]] || die "a GitHub release for $TAG already exists; --stage is for an unpublished version"
  note "no GitHub release for $TAG; staging"
else
  check_guard preflight
fi
check_active_runs

# ------------------------------------------------------- build-host build --
# --host local runs the build in place on this machine (remote-build.sh's
# local transport), for a release driven on the build host itself; otherwise the build
# host is reached over ssh.
host_path() { if [[ "$HOST" == "local" ]]; then printf '%s/%s' "$HOME" "$1"; else printf '%s:%s' "$HOST" "$1"; fi; }
host_rsync() { if [[ "$HOST" == "local" ]]; then rsync "$@"; else rsync -e "ssh -o BatchMode=yes" "$@"; fi; }
PRISTINE="$OUT/pristine/c11.app"
IDENTITY_FILE="$OUT/pristine/build-identity.json"
REMOTE_TAG="release-local-$TAG"
REMOTE_SLUG="$(python3 -c 'import re,sys; print(re.sub(r"[^a-z0-9]+","-",sys.argv[1].lower()).strip("-"))' "$REMOTE_TAG")"
# remote_build.py builds release mode in the tag's derived-release.noindex, a name Spotlight skips.
REMOTE_PRODUCTS="c11-builds/$REMOTE_SLUG/derived-release.noindex/Build/Products/Release"

# Executable bytes with the code signature removed, so the Xcode ad-hoc
# signature (pristine) and reloads.sh's re-sign (staging) compare equal.
# Callers must use `x="$(unsigned_sha f)" || die`: errexit does not reach
# into command substitutions on macOS bash 3.2.
unsigned_sha() {
  local tmp
  [[ -f "$1" ]] || return 1
  tmp="$(mktemp "${TMPDIR:-/tmp}/c11-exec.XXXXXX")" || return 1
  cp "$1" "$tmp" || { rm -f "$tmp"; return 1; }
  codesign --remove-signature "$tmp" || { rm -f "$tmp"; return 1; }
  shasum -a 256 "$tmp" | awk '{print $1}'
  rm -f "$tmp"
}
SENTRY_WANTED=0
if [[ "$SKIP_SENTRY" -eq 0 && -n "${SENTRY_AUTH_TOKEN:-}" ]]; then SENTRY_WANTED=1; fi

# Checks the pristine app against the identity recorded when it was fetched.
verify_pristine() {
  local plist="$PRISTINE/Contents/Info.plist" exec_sha built_commit bundle_id
  [[ -d "$PRISTINE" && -f "$IDENTITY_FILE" ]] || die "no pristine build at $PRISTINE"
  [[ "$(jq -r .head "$IDENTITY_FILE")" == "$HEAD_SHA" ]] || die "pristine build is not of HEAD $HEAD_SHA"
  if [[ "$(jq -r .dirty "$IDENTITY_FILE")" != "false" && "$DRY_RUN" -ne 1 ]]; then
    die "pristine build carried an overlay of uncommitted files; rebuild without --reuse-build"
  fi
  exec_sha="$(unsigned_sha "$PRISTINE/Contents/MacOS/c11")" || die "cannot hash pristine executable"
  [[ "$exec_sha" == "$(jq -r .unsigned_exec_sha256 "$IDENTITY_FILE")" ]] || die "pristine executable changed since it was fetched"
  built_commit="$(/usr/libexec/PlistBuddy -c 'Print :C11Commit' "$plist" 2>/dev/null || true)"
  [[ "$built_commit" == "${HEAD_SHA:0:9}" ]] || die "pristine C11Commit '$built_commit' != ${HEAD_SHA:0:9}"
  bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")"
  [[ "$bundle_id" == "com.stage11.c11" ]] || die "pristine bundle id is $bundle_id, not com.stage11.c11"
  if /usr/libexec/PlistBuddy -c 'Print :LSEnvironment' "$plist" >/dev/null 2>&1; then
    die "pristine Info.plist carries LSEnvironment (a staging/dev build)"
  fi
  if [[ ( "$SENTRY_WANTED" -eq 1 || "$STAGE" -eq 1 ) && "$DRY_RUN" -ne 1 ]]; then
    compgen -G "$OUT/pristine/dsyms/*.dSYM" >/dev/null || die "no dSYMs fetched with the pristine build; rebuild without --reuse-build"
  fi
  note "pristine identity ok: head $HEAD_SHA, C11Commit $built_commit, $bundle_id, unsigned exec $exec_sha"
}

step "Build app (Release) on $HOST"
if [[ "$REUSE_BUILD" -eq 1 && -f "$IDENTITY_FILE" && -d "$PRISTINE" \
      && "$(jq -r .head "$IDENTITY_FILE")" == "$HEAD_SHA" ]]; then
  note "--reuse-build: pristine build of $HEAD_SHA already at $PRISTINE"
else
  [[ "$REUSE_BUILD" -eq 1 ]] && note "--reuse-build: no pristine build for this HEAD; building."
  # reloads.sh --tag (behind remote-build --mode release) builds the prod
  # c11.app identity into derived-release.noindex, then returns a re-identified
  # STAGING copy. --clean --wmo match release.yml's cold,
  # wholemodule, arm64-only build. --release-cut keeps normal priority and caps
  # xcodebuild's jobs, where a seat's build is niced. The pristine c11.app is fetched below.
  note "remote-build: $HOST tag=$REMOTE_TAG (cold, wholemodule, arm64)"
  set +e
  "$ROOT/scripts/remote-build.sh" --host "$HOST" --tag "$REMOTE_TAG" --mode release \
    --release-cut --clean --wmo 2>&1 | tee "$OUT/remote-build.out"
  rb_status="${PIPESTATUS[0]}"
  set -e
  [[ "$rb_status" -eq 0 ]] || die "remote build failed (exit $rb_status); see $OUT/remote-build.out"
  INVOCATION_DIR="$(sed -n 's/^\[remote-build\] logs and identity: //p' "$OUT/remote-build.out" | tail -1)"
  [[ -n "$INVOCATION_DIR" && -f "$INVOCATION_DIR/result.json" ]] || die "remote-build did not report its identity dir"
  RESULT="$INVOCATION_DIR/result.json"
  [[ "$(jq -r .head "$RESULT")" == "$HEAD_SHA" ]] || die "remote build head $(jq -r .head "$RESULT") != HEAD $HEAD_SHA"
  [[ "$(jq -r .mode "$RESULT")" == "release" && "$(jq -r .ok "$RESULT")" == "true" ]] || die "remote result is not an ok release build"
  if [[ "$(jq -r .dirty "$RESULT")" == "true" && "$DRY_RUN" -ne 1 ]]; then
    die "remote build carried an overlay of uncommitted files"
  fi
  STAGING_APP="$(sed -n 's/^APP_PATH=//p' "$OUT/remote-build.out" | tail -1)"
  [[ -d "$STAGING_APP" ]] || die "remote-build did not return an app"

  # Fetched right after the build returns. The per-tag derived-data dir is
  # only rebuilt by another remote-build of this same tag, and the hashes
  # below prove the fetched binaries are the build remote-build attested.
  note "fetching pristine c11.app from $(host_path "$REMOTE_PRODUCTS")"
  rm -rf "$OUT/pristine"
  mkdir -p "$OUT/pristine"
  host_rsync -a "$(host_path "$REMOTE_PRODUCTS/c11.app")" "$OUT/pristine/"
  [[ -d "$PRISTINE" ]] || die "pristine c11.app not retrieved"
  # The dSYMs travel with the pristine app on every run, dry runs included, so
  # a later --reuse-build of this build can upload them to Sentry.
  note "fetching dSYMs with the pristine build"
  mkdir -p "$OUT/pristine/dsyms"
  if ! host_rsync -a $(host_path "$REMOTE_PRODUCTS")/*.dSYM "$OUT/pristine/dsyms/"; then
    # A stage needs them too: the real run that follows reuses this build and may upload them.
    if [[ ( "$SENTRY_WANTED" -eq 1 || "$STAGE" -eq 1 ) && "$DRY_RUN" -ne 1 ]]; then
      die "could not fetch dSYMs from $HOST"
    fi
    note "WARNING: could not fetch dSYMs from $HOST; a later --reuse-build with Sentry will refuse this build"
  fi

  for rel in MacOS/c11 Resources/bin/c11 Resources/bin/ghostty; do
    pristine_sha="$(unsigned_sha "$PRISTINE/Contents/$rel")" || die "cannot hash pristine $rel"
    staging_sha="$(unsigned_sha "$STAGING_APP/Contents/$rel")" || die "cannot hash staging $rel"
    note "unsigned sha256 $rel: pristine $pristine_sha staging $staging_sha"
    [[ "$pristine_sha" == "$staging_sha" ]] || die "pristine $rel is not the build remote-build attested"
    [[ "$rel" == "MacOS/c11" ]] && PRISTINE_EXEC_SHA="$pristine_sha"
  done
  jq -n --arg head "$HEAD_SHA" --arg invocation "$(jq -r .invocation "$RESULT")" \
    --arg host "$HOST" --arg products "$REMOTE_PRODUCTS" --arg exec "$PRISTINE_EXEC_SHA" \
    --arg xcode "$(jq -r .xcode "$RESULT")" --argjson dirty "$(jq .dirty "$RESULT")" \
    '{head:$head, invocation:$invocation, host:$host, products:$products, unsigned_exec_sha256:$exec, xcode:$xcode, dirty:$dirty}' \
    >"$IDENTITY_FILE"
fi
verify_pristine
ARCHS="$(lipo -archs "$PRISTINE/Contents/MacOS/c11")" || die "lipo failed"
note "architectures: $ARCHS"
# Apple silicon only since 1.7.5 (C11-541); 1.7.0 is the last universal build.
[[ "$ARCHS" == "arm64" ]] || die "app architectures are '$ARCHS'; releases are arm64-only"
for binary in Resources/bin/c11 Resources/bin/ghostty; do
  bin_archs="$(lipo -archs "$PRISTINE/Contents/$binary")" || die "lipo failed on $binary"
  [[ "$bin_archs" == "arm64" ]] || die "$binary architectures are '$bin_archs'; releases are arm64-only"
done
if [[ -e "$PRISTINE/Contents/Helpers/herdr-core" ]]; then
  hc_archs="$(lipo -archs "$PRISTINE/Contents/Helpers/herdr-core")" || die "lipo failed on Helpers/herdr-core"
  [[ "$hc_archs" == "arm64" ]] || die "Helpers/herdr-core architectures are '$hc_archs'; releases are arm64-only"
fi
note "bundled CLI, Ghostty helper and hc helper: arm64"
DTXCODE="$(/usr/libexec/PlistBuddy -c 'Print :DTXcode' "$PRISTINE/Contents/Info.plist")"
DTSDK="$(/usr/libexec/PlistBuddy -c 'Print :DTSDKName' "$PRISTINE/Contents/Info.plist")"
note "toolchain: DTXcode $DTXCODE, SDK $DTSDK (pinned DTXcode $RELEASE_DTXCODE)"
if [[ "$DTXCODE" != "$RELEASE_DTXCODE" ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    note "WARNING (a real run stops here): built with DTXcode $DTXCODE, release pin is $RELEASE_DTXCODE"
  else
    die "built with DTXcode $DTXCODE ($DTSDK) but releases are pinned to $RELEASE_DTXCODE; see RELEASE_DTXCODE in this script"
  fi
fi

# Work on a copy so a rerun of the tail always starts from the unsigned build.
BUILD_DIR="$OUT/Release"
APP_PATH="$BUILD_DIR/c11.app"
APP_PLIST="$APP_PATH/Contents/Info.plist"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"
ditto "$PRISTINE" "$APP_PATH"

# ------------------------------------------- remote daemon assets/manifest --
step "Build remote daemon release assets and inject manifest"
APP_VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_PLIST")
APP_BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP_PLIST")
note "app CFBundleShortVersionString=$APP_VERSION CFBundleVersion=$APP_BUILD"
[[ "$APP_VERSION" == "$PBX_VERSIONS" && "$APP_BUILD" == "$PBX_BUILDS" ]] \
  || die "built app version $APP_VERSION ($APP_BUILD) != project $PBX_VERSIONS ($PBX_BUILDS)"
if ! wait "$DAEMON_PID"; then
  cat "$DAEMON_LOG"
  die "remote daemon asset build failed; see $DAEMON_LOG"
fi
note "remote daemon assets built for $PBX_VERSIONS ($DAEMON_LOG)"
MANIFEST_JSON="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1], encoding="utf-8")), separators=(",",":")))' "$DAEMON_DIR/c11d-remote-manifest.json")"
plutil -remove C11RemoteDaemonManifestJSON "$APP_PLIST" >/dev/null 2>&1 || true
plutil -remove CMUXRemoteDaemonManifestJSON "$APP_PLIST" >/dev/null 2>&1 || true
plutil -insert C11RemoteDaemonManifestJSON -string "$MANIFEST_JSON" "$APP_PLIST"
plutil -insert CMUXRemoteDaemonManifestJSON -string "$MANIFEST_JSON" "$APP_PLIST"

if [[ -n "$REMOTE_ARTIFACTS" ]]; then
  step "Name the Linux machine's hc and relay CLI in the app (C11H-392)"
  "$ROOT/scripts/c11-remote-artifacts.sh" stamp --app "$APP_PATH" --dir "$REMOTE_ARTIFACTS" \
    --base "https://github.com/$REPO_SLUG/releases/download/$TAG" || die "could not name the Linux files in the app"
fi

step "Run CLI version memory guard regression"
CLI_BINARY="$APP_PATH/Contents/Resources/bin/c11"
[ -x "$CLI_BINARY" ] || die "c11 CLI binary not found at $CLI_BINARY"
C11_CLI_BIN="$CLI_BINARY" CMUX_CLI_BIN="$CLI_BINARY" python3 "$ROOT/tests/test_cli_version_memory_guard.py"

step "Verify bundled Ghostty theme picker helper"
HELPER_BINARY="$APP_PATH/Contents/Resources/bin/ghostty"
[ -x "$HELPER_BINARY" ] || die "Ghostty theme picker helper not found at $HELPER_BINARY"
note "present: $HELPER_BINARY"

# ------------------------------------------------------------ Sparkle keys --
step "Inject Sparkle keys into Info.plist"
# release.yml derives the public key from the private key here. The key is
# pinned instead, and step 13 proves the private key matches it by verifying
# the appcast signature against this value before anything is published.
if [[ -f /Applications/c11.app/Contents/Info.plist ]]; then
  INSTALLED_KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' /Applications/c11.app/Contents/Info.plist 2>/dev/null || true)"
  if [[ -n "$INSTALLED_KEY" && "$INSTALLED_KEY" != "$SPARKLE_PUBLIC_KEY" ]]; then
    die "installed /Applications/c11.app trusts a different Sparkle key ($INSTALLED_KEY); shipped apps could not update"
  fi
  note "matches SUPublicEDKey of /Applications/c11.app"
fi
/usr/libexec/PlistBuddy -c "Delete :SUPublicEDKey" "$APP_PLIST" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Delete :SUFeedURL" "$APP_PLIST" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string ${SPARKLE_PUBLIC_KEY}" "$APP_PLIST"
/usr/libexec/PlistBuddy -c "Add :SUFeedURL string ${SPARKLE_FEED_URL}" "$APP_PLIST"
note "SUPublicEDKey=$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$APP_PLIST")"
note "SUFeedURL=$(/usr/libexec/PlistBuddy -c "Print :SUFeedURL" "$APP_PLIST")"

# --------------------------------------------------------------- codesign --
step "Codesign app"
# release.yml imports a .p12 into a throwaway build.keychain first; here the
# Developer ID identity lives in the login keychain, or in signing-keychain
# mode in the dedicated keychain, whose partition list lets /usr/bin/codesign
# use the key without a prompt.
ENTITLEMENTS="$ROOT/c11.entitlements"
CLI_PATH="$APP_PATH/Contents/Resources/bin/c11"
HELPER_PATH="$APP_PATH/Contents/Resources/bin/ghostty"
if [ -f "$CLI_PATH" ]; then
  /usr/bin/codesign --force --options runtime --timestamp ${KC_ARGS[@]+"${KC_ARGS[@]}"} --sign "$SIGNING_IDENTITY" --entitlements "$ENTITLEMENTS" "$CLI_PATH"
fi
if [ -f "$HELPER_PATH" ]; then
  /usr/bin/codesign --force --options runtime --timestamp ${KC_ARGS[@]+"${KC_ARGS[@]}"} --sign "$SIGNING_IDENTITY" --entitlements "$ENTITLEMENTS" "$HELPER_PATH"
fi
/usr/bin/codesign --force --options runtime --timestamp ${KC_ARGS[@]+"${KC_ARGS[@]}"} --sign "$SIGNING_IDENTITY" --entitlements "$ENTITLEMENTS" --deep "$APP_PATH"
# C11H-66: the bundled hc core, as scripts/c11-release.sh signs it. --deep above
# gave it the app's entitlements and its file name as identifier, and changed its
# bytes, so hc-pin.json no longer names it and the app would refuse to start hc.
# Sign it again alone, hardened, with no entitlements and c11's helper identifier
# (HCRetainedTrust requires it), seal the signed file's hash into hc-pin.json,
# then sign the app again without --deep so the helper keeps its own signature.
HC_HELPER="$APP_PATH/Contents/Helpers/herdr-core"
HC_MANIFEST="$APP_PATH/Contents/Resources/hc-pin.json"
HC_HELPER_ID="com.stage11.c11.herdr-core"
if [[ -e "$HC_HELPER" || -e "$HC_MANIFEST" ]]; then
  [[ -f "$HC_HELPER" && -f "$HC_MANIFEST" ]] \
    || die "the app carries only half of the hc helper (Contents/Helpers/herdr-core and Contents/Resources/hc-pin.json)"
  chmod 0755 "$(dirname "$HC_HELPER")"
  /usr/bin/codesign --force --options runtime --timestamp ${KC_ARGS[@]+"${KC_ARGS[@]}"} --identifier "$HC_HELPER_ID" --sign "$SIGNING_IDENTITY" "$HC_HELPER"
  python3 - "$HC_MANIFEST" "$HC_HELPER" <<'PY_HC_PIN' || die "could not seal the signed hc helper's hash into hc-pin.json"
import hashlib, json, os, sys
manifest, helper = sys.argv[1:]
with open(manifest, encoding="utf-8") as handle:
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
PY_HC_PIN
  /usr/bin/codesign --force --options runtime --timestamp ${KC_ARGS[@]+"${KC_ARGS[@]}"} --sign "$SIGNING_IDENTITY" --entitlements "$ENTITLEMENTS" "$APP_PATH"
  HC_PIN_SHA="$(jq -r .executableSHA256 "$HC_MANIFEST")"
  HC_FILE_SHA="$(shasum -a 256 "$HC_HELPER" | awk '{print $1}')"
  [[ "$HC_PIN_SHA" == "$HC_FILE_SHA" ]] || die "hc-pin.json names $HC_PIN_SHA but the signed helper is $HC_FILE_SHA"
  HC_SIGNED_ID="$(/usr/bin/codesign -dv "$HC_HELPER" 2>&1 | awk -F= '$1 == "Identifier" {print $2}')"
  [[ "$HC_SIGNED_ID" == "$HC_HELPER_ID" ]] || die "hc helper identifier is '$HC_SIGNED_ID', not $HC_HELPER_ID"
  note "hc helper signed as $HC_HELPER_ID; hc-pin.json executableSHA256 $HC_FILE_SHA"
else
  note "no bundled hc helper (a 1.x tree); nothing to seal"
fi
/usr/bin/codesign --verify --deep --strict --verbose=2 "$APP_PATH"

# --------------------------------------------------------- notarize: app --
# Returns the submission's status; prints the notary log on rejection.
notarize() {
  local file="$1" label="$2" json id status
  note "notarizing $label with notarytool profile '$NOTARY_PROFILE' for team ${TEAM_ID:-unknown}"
  # notarytool exits non-zero on Invalid; keep its JSON so the log is fetched.
  json="$(xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" ${KC_ARGS[@]+"${KC_ARGS[@]}"} --wait --output-format json)" || true
  id="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("id",""))' <<<"$json" 2>/dev/null || true)"
  status="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))' <<<"$json" 2>/dev/null || true)"
  note "$label notarization ${id:-<no id>}: ${status:-<no status>}"
  if [[ "$status" != "Accepted" ]]; then
    printf '%s\n' "$json"
    [[ -n "$id" ]] && { xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" ${KC_ARGS[@]+"${KC_ARGS[@]}"} || true; }
    die "$label notarization failed with status: ${status:-submit error}"
  fi
}

ZIP_SUBMIT="$OUT/c11-notary.zip"
DMG_RELEASE="$OUT/$DMG_NAME"
step "Notarize app, staple, assess"
if [[ "$DRY_RUN" -eq 1 ]]; then
  would ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_SUBMIT"
  would xcrun notarytool submit "$ZIP_SUBMIT" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json
  would xcrun stapler staple "$APP_PATH"
  would xcrun stapler validate "$APP_PATH"
  would spctl -a -vv --type execute "$APP_PATH"
  note "dry run: assessing the unnotarized app (a rejection is expected):"
  spctl -a -vv --type execute "$APP_PATH" 2>&1 | sed 's/^/    /' || true
else
  ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_SUBMIT"
  notarize "$ZIP_SUBMIT" "App"
  xcrun stapler staple "$APP_PATH"
  xcrun stapler validate "$APP_PATH"
  spctl -a -vv --type execute "$APP_PATH"
  rm -f "$ZIP_SUBMIT"
fi

# -------------------------------------------------------------------- DMG --
step "Create DMG"
[[ "$DRY_RUN" -eq 1 ]] && note "dry run: building a rehearsal DMG from the unnotarized app"
DMG_WORK="$OUT/dmg-work"
rm -rf "$DMG_WORK" "$DMG_RELEASE"
mkdir -p "$DMG_WORK"
# create-dmg generates a styled drag-to-install DMG. It does not sign it: its
# own signing is codesign by identity name with no --keychain, which finds the
# identity only through the user's keychain search list. The DMG is signed
# below like the app, from the signing keychain when one is named.
npx --yes "create-dmg@${CREATE_DMG_VERSION}" --no-code-sign "$APP_PATH" "$DMG_WORK/"
shopt -s nullglob
dmgs=("$DMG_WORK"/c11*.dmg)
shopt -u nullglob
[[ "${#dmgs[@]}" -eq 1 ]] || die "expected one DMG from create-dmg, found ${#dmgs[@]}"
mv "${dmgs[0]}" "$DMG_RELEASE"
rmdir "$DMG_WORK"
DMG_SIGN=(/usr/bin/codesign --force --timestamp ${KC_ARGS[@]+"${KC_ARGS[@]}"} --sign "$SIGNING_IDENTITY" "$DMG_RELEASE")
printf '  signing the DMG:'; printf ' %q' "${DMG_SIGN[@]}"; printf '\n'
"${DMG_SIGN[@]}"
codesign --verify --strict --verbose=2 "$DMG_RELEASE"
# The reader takes its whole input: an early exit would fail the pipeline.
DMG_AUTHORITY="$(/usr/bin/codesign -dvv "$DMG_RELEASE" 2>&1 | awk '/^Authority=/ && !n++ { sub(/^Authority=/, ""); print }')"
[[ "$DMG_AUTHORITY" == "$SIGNING_IDENTITY" ]] || die "DMG is signed by '${DMG_AUTHORITY:-nothing}', not $SIGNING_IDENTITY"
note "DMG signed by $DMG_AUTHORITY"

step "Notarize DMG, staple"
if [[ "$DRY_RUN" -eq 1 ]]; then
  would xcrun notarytool submit "$DMG_RELEASE" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json
  would xcrun stapler staple "$DMG_RELEASE"
  would xcrun stapler validate "$DMG_RELEASE"
else
  notarize "$DMG_RELEASE" "DMG"
  xcrun stapler staple "$DMG_RELEASE"
  xcrun stapler validate "$DMG_RELEASE"
fi

# ---------------------------------------------------------------- appcast --
step "Generate Sparkle appcast"
# Prebuilt, checksum-verified Sparkle tools (pin in fetch-sparkle-tools.sh),
# so nothing is xcodebuilt on this machine.
SPARKLE_BIN="$("$ROOT/scripts/fetch-sparkle-tools.sh")" || die "could not fetch Sparkle tools"
note "Sparkle tools: $SPARKLE_BIN"
DOWNLOAD_URL_PREFIX="https://github.com/$REPO_SLUG/releases/download/$TAG/"
RELEASE_NOTES_URL="https://github.com/$REPO_SLUG/releases/tag/$TAG"
APPCAST="$OUT/appcast.xml"
rm -f "$APPCAST"
KEY_DIR="$(mktemp -d "${TMPDIR:-/tmp}/c11-sparkle-key.XXXXXX")"
chmod 700 "$KEY_DIR"
if [[ "$DRY_RUN" -eq 1 ]]; then
  # Never read the c11mux key in a dry run: only an operator-approved tool may.
  note "dry run: signing with a throwaway Ed25519 key; the c11mux key is not read"
  would "$SPARKLE_BIN/generate_keys" --account "$SPARKLE_ACCOUNT" -x "<0700 temp file, deleted right after>"
  openssl rand -base64 32 >"$KEY_DIR/key"
  VERIFY_PUBLIC_KEY="$(swift "$ROOT/scripts/derive_sparkle_public_key.swift" "$(cat "$KEY_DIR/key")")"
  note "throwaway public key: $VERIFY_PUBLIC_KEY"
else
  if [[ -n "$SIGNING_KEYCHAIN" ]]; then
    # The key goes from the keychain to a 0600 file in this 0700 dir: no argv, no log.
    note "reading the $SPARKLE_ACCOUNT key from the signing keychain"
    ( umask 077; perl -e 'alarm 30; exec @ARGV' security find-generic-password \
        -s "https://sparkle-project.org" -a "$SPARKLE_ACCOUNT" -w "$SIGNING_KEYCHAIN" >"$KEY_DIR/key" ) \
      || die "the signing keychain has no readable $SPARKLE_ACCOUNT Sparkle key (scripts/move-sparkle-key-to-atlas.sh)"
  else
    note "reading the $SPARKLE_ACCOUNT key from the login keychain with Sparkle's generate_keys"
    note "(macOS asks once for the login keychain password to allow generate_keys; choose Always Allow so later runs are silent)"
    "$SPARKLE_BIN/generate_keys" --account "$SPARKLE_ACCOUNT" -x "$KEY_DIR/key" >/dev/null
  fi
  VERIFY_PUBLIC_KEY="$SPARKLE_PUBLIC_KEY"
fi
[[ -s "$KEY_DIR/key" ]] || die "no Sparkle private key"
# The key goes by path, never through the environment or argv.
SPARKLE_PRIVATE_KEY_FILE="$KEY_DIR/key" \
  SPARKLE_BIN_DIR="$SPARKLE_BIN" \
  DOWNLOAD_URL_PREFIX="$DOWNLOAD_URL_PREFIX" RELEASE_NOTES_URL="$RELEASE_NOTES_URL" \
  "$ROOT/scripts/sparkle_generate_appcast.sh" "$DMG_RELEASE" "$TAG" "$APPCAST"
rm -rf "$KEY_DIR"
KEY_DIR=""

step "Verify appcast signature, enclosure and versions"
VERIFY_JSON="$(swift "$ROOT/scripts/verify_sparkle_appcast.swift" "$APPCAST" "$DMG_RELEASE" \
  "$VERIFY_PUBLIC_KEY" "${DOWNLOAD_URL_PREFIX}${DMG_NAME}")" || die "appcast verification failed"
note "$VERIFY_JSON"
[[ "$(jq -r .shortVersionString <<<"$VERIFY_JSON")" == "$APP_VERSION" ]] || die "appcast shortVersionString != $APP_VERSION"
[[ "$(jq -r .version <<<"$VERIFY_JSON")" == "$APP_BUILD" ]] || die "appcast version != $APP_BUILD"
if [[ "$DRY_RUN" -eq 1 ]]; then
  note "signature verified against the throwaway key (the real run verifies against $SPARKLE_PUBLIC_KEY)"
else
  note "signature verified against the shipped SUPublicEDKey $SPARKLE_PUBLIC_KEY"
fi

# ---------------------------------------------------------------- publish --
ASSETS=(
  "$DMG_RELEASE"
  "$APPCAST"
  "$DAEMON_DIR/c11d-remote-darwin-arm64"
  "$DAEMON_DIR/c11d-remote-darwin-amd64"
  "$DAEMON_DIR/c11d-remote-linux-arm64"
  "$DAEMON_DIR/c11d-remote-linux-amd64"
  "$DAEMON_DIR/c11d-remote-checksums.txt"
  "$DAEMON_DIR/c11d-remote-manifest.json"
)
if [[ -n "$REMOTE_ARTIFACTS" ]]; then
  ASSETS+=("$REMOTE_ARTIFACTS/assets/herdr-core-linux-x86_64" "$REMOTE_ARTIFACTS/assets/c11-linux-x86_64"
           "$REMOTE_ARTIFACTS/assets/c11-linux-checksums.txt")
fi
for asset in "${ASSETS[@]}"; do [[ -s "$asset" ]] || die "missing asset $asset"; done
# The upload list must be exactly the guard's immutable asset list.
EXPECTED_NAMES="$(node -e 'console.log(require(process.argv[1]).releaseAssetNames({ linux: process.argv[2] === "1" }).sort().join("\n"))' "$ROOT/scripts/release_asset_guard.js" "${REMOTE_ARTIFACTS:+1}")"
ACTUAL_NAMES="$(for a in "${ASSETS[@]}"; do basename "$a"; done | sort)"
[[ "$EXPECTED_NAMES" == "$ACTUAL_NAMES" ]] || die "upload list differs from IMMUTABLE_RELEASE_ASSETS"

if [[ "$STAGE" -eq 1 ]]; then
  # ---------------------------------------------------------------- stage --
  # The signed, notarized artifacts stay here, under names a later real run never
  # writes, with their hashes. Nothing is tagged, uploaded or dispatched.
  step "Stage: keep the signed artifacts (nothing published)"
  STAGE_DIR="$OUT/stage"
  rm -rf "$STAGE_DIR"
  mkdir -p "$STAGE_DIR"
  for asset in "${ASSETS[@]}"; do cp -p "$asset" "$STAGE_DIR/"; done
  ditto "$APP_PATH" "$STAGE_DIR/c11.app"
  xcrun stapler validate "$STAGE_DIR/$DMG_NAME" || die "staged DMG is not stapled"
  xcrun stapler validate "$STAGE_DIR/c11.app" || die "staged app is not stapled"
  /usr/bin/codesign --verify --deep --strict "$STAGE_DIR/c11.app" || die "staged app fails codesign --verify --deep --strict"
  spctl -a -vv --type execute "$STAGE_DIR/c11.app" || die "staged app is not accepted by Gatekeeper"
  STAGE_PIN=""
  [[ -f "$STAGE_DIR/c11.app/Contents/Resources/hc-pin.json" ]] \
    && STAGE_PIN="$(jq -r .executableSHA256 "$STAGE_DIR/c11.app/Contents/Resources/hc-pin.json")"
  python3 - "$STAGE_DIR" "$TAG" "$APP_VERSION" "$APP_BUILD" "$HEAD_SHA" "$STAGE_PIN" "$VERIFY_JSON" "${ASSETS[@]}" \
    >"$STAGE_DIR/stage.json" <<'PY_STAGE' || die "could not write stage.json"
import hashlib, json, os, sys, time
stage, tag, version, build, head, pin, verify, *assets = sys.argv[1:]
def sha(path):
    d = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            d.update(chunk)
    return d.hexdigest()
files = []
for a in assets:
    p = os.path.join(stage, os.path.basename(a))
    files.append({"name": os.path.basename(a), "size": os.path.getsize(p), "sha256": sha(p)})
print(json.dumps({"tag": tag, "version": version, "build": build, "head": head,
                  "staged_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
                  "hc_pin_executable_sha256": pin or None,
                  "appcast_verify": json.loads(verify), "assets": files}, indent=2))
PY_STAGE
  note "staged in $STAGE_DIR: c11.app, ${#ASSETS[@]} release assets, stage.json"
  note "hc-pin.json executableSHA256: ${STAGE_PIN:-none}"
  note "nothing was published: no tag, release, upload, Homebrew dispatch or Sentry upload"
else
# ---------------------------------------------------- publish (not --stage) --
step "Publish GitHub release"
note "re-checking tag, active runs, and the immutable asset guard right before upload"
check_tag
check_active_runs
check_guard publish

# Fails closed: only a 404 (no latest yet) reads as "none".
if ! CURRENT_LATEST="$(gh api "repos/$REPO_SLUG/releases/latest" --jq .tag_name 2>"$OUT/latest.err")"; then
  grep -q 'HTTP 404' "$OUT/latest.err" || { cat "$OUT/latest.err"; die "could not read the latest release"; }
  CURRENT_LATEST=""
fi
TAKE_LATEST=true
# A non-vX.Y.Z holder of `latest` (an artifact release) is always displaced;
# a newer vX.Y.Z keeps it, so a hotfix on an older line never pins the feed back.
if [[ "$CURRENT_LATEST" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && "$CURRENT_LATEST" != "$TAG" ]]; then
  newest="$(printf '%s\n%s\n' "${CURRENT_LATEST#v}" "$VERSION" | sort -V | tail -1)"
  [[ "$newest" == "$VERSION" ]] || TAKE_LATEST=false
fi
note "current latest: ${CURRENT_LATEST:-none}; $TAG takes latest: $TAKE_LATEST"

# Remote asset names, sizes and (when GitHub reports one) sha256 digests must
# match the local files before the release is published or given `latest`.
verify_remote_assets() {
  local remote asset name size sha
  remote="$(gh api "repos/$REPO_SLUG/releases/$RELEASE_ID" --jq '[.assets[] | {name, size, state, digest}]')" \
    || die "could not read release $RELEASE_ID"
  for asset in "${ASSETS[@]}"; do
    name="$(basename "$asset")"
    size="$(stat -f%z "$asset")"
    sha="sha256:$(shasum -a 256 "$asset" | awk '{print $1}')"
    jq -e --arg n "$name" --argjson s "$size" --arg d "$sha" \
      'any(.[]; .name == $n and .size == $s and .state == "uploaded" and (.digest == null or .digest == $d))' \
      <<<"$remote" >/dev/null || die "release asset $name missing, wrong size, or wrong digest on GitHub"
  done
  note "all ${#ASSETS[@]} assets present on GitHub with matching sizes and digests"
}

if [[ "$DRY_RUN" -eq 1 ]]; then
  if [[ -z "$RELEASE_ID" ]]; then
    would gh release create "$TAG" --repo "$REPO_SLUG" --verify-tag --draft --title "$TAG" --notes-file "$RELEASE_NOTES" "${ASSETS[@]}"
  else
    [[ "$RELEASE_DRAFT" == "true" ]] || would gh api -X PATCH "repos/$REPO_SLUG/releases/$RELEASE_ID" -F draft=true
    would gh release edit "$TAG" --repo "$REPO_SLUG" --notes-file "$RELEASE_NOTES"
    would gh release upload "$TAG" --repo "$REPO_SLUG" "${ASSETS[@]}"
  fi
  note "  then verify every asset name/size/digest via: gh api repos/$REPO_SLUG/releases/<id>"
  would gh api -X PATCH "repos/$REPO_SLUG/releases/<id>" -F draft=false -f "make_latest=$TAKE_LATEST"
  note "  then verify: gh api repos/$REPO_SLUG/releases/latest names $TAG and carries appcast.xml; $SPARKLE_FEED_URL resolves"
  note "dry run: nothing was published (no release, tag, or upload)"
else
  # --verify-tag: never let gh create the tag. The release stays a draft
  # (invisible, never `latest`) until every asset is verified. No --clobber
  # anywhere: an existing asset is never overwritten.
  if [[ -z "$RELEASE_ID" ]]; then
    gh release create "$TAG" --repo "$REPO_SLUG" --verify-tag --draft --title "$TAG" --notes-file "$RELEASE_NOTES" "${ASSETS[@]}"
    RELEASE_ID="$(jq -r .id <<<"$(find_release)")"
    [[ -n "$RELEASE_ID" && "$RELEASE_ID" != "null" ]] || die "created draft for $TAG not found"
  else
    if [[ "$RELEASE_DRAFT" != "true" ]]; then
      note "release $TAG is published without assets; turning it into a draft before uploading"
      gh api -X PATCH "repos/$REPO_SLUG/releases/$RELEASE_ID" -F draft=true >/dev/null
    fi
    gh release edit "$TAG" --repo "$REPO_SLUG" --notes-file "$RELEASE_NOTES"
    gh release upload "$TAG" --repo "$REPO_SLUG" "${ASSETS[@]}"
  fi
  note "draft release id: $RELEASE_ID"
  verify_remote_assets
  gh api -X PATCH "repos/$REPO_SLUG/releases/$RELEASE_ID" -F draft=false -f "make_latest=$TAKE_LATEST" >/dev/null
  PUBLISHED_AT="$(date +%s)"
  if [[ "$TAKE_LATEST" == "true" ]]; then
    LATEST_NOW="$(gh api "repos/$REPO_SLUG/releases/latest" --jq '.tag_name')"
    [[ "$LATEST_NOW" == "$TAG" ]] || die "latest is $LATEST_NOW, expected $TAG"
    gh api "repos/$REPO_SLUG/releases/latest" --jq '[.assets[].name]' | jq -e 'index("appcast.xml")' >/dev/null \
      || die "latest release has no appcast.xml"
    curl -fsSL -o /dev/null "$SPARKLE_FEED_URL" || die "feed $SPARKLE_FEED_URL does not resolve"
    note "latest = $TAG with appcast.xml; feed resolves"
  fi
fi

# Only a release that took `latest` moves the cask; a hotfix on an older line
# never pins Homebrew back.
step "Update Homebrew cask"
if [[ "$TAKE_LATEST" != "true" ]]; then
  note "skipped: $TAG did not take latest"
else
  dispatch_homebrew
fi

# ----------------------------------------------------------------- Sentry --
# After publishing: the upload is optional and failure-tolerated, so it stays
# off the tag-to-published path.
step "Upload dSYMs to Sentry (optional, failure tolerated)"
if [[ "$SKIP_SENTRY" -eq 1 ]]; then
  note "skipped (--skip-sentry)"
elif [[ -z "${SENTRY_AUTH_TOKEN:-}" ]]; then
  note "SENTRY_AUTH_TOKEN not set, skipping dSYM upload"
elif [[ "$DRY_RUN" -eq 1 ]]; then
  would env SENTRY_ORG="$SENTRY_ORG" SENTRY_PROJECT="$SENTRY_PROJECT" sentry-cli debug-files upload --include-sources "$OUT/pristine/dsyms/"
elif ! command -v sentry-cli >/dev/null 2>&1; then
  note "sentry-cli not installed (brew install getsentry/tools/sentry-cli); skipping dSYM upload"
else
  # dSYMs were fetched together with the pristine app, so they match it.
  SENTRY_ORG="$SENTRY_ORG" SENTRY_PROJECT="$SENTRY_PROJECT" \
    sentry-cli debug-files upload --include-sources "$OUT/pristine/dsyms/" \
    || note "WARNING: Sentry dSYM upload failed (tolerated, as continue-on-error in release.yml)"
fi
fi # end of publish (not --stage)

step "Summary"
note "app:     $APP_PATH ($APP_VERSION, build $APP_BUILD, $ARCHS)"
for asset in "${ASSETS[@]}"; do
  note "$(shasum -a 256 "$asset" | awk '{print $1}')  $(basename "$asset")"
done
note "log:     $LOG"
step_close
note "step seconds:"
while IFS=$'\t' read -r secs name; do note "  $(printf '%5s' "$secs")  $name"; done <"$TIMINGS"
TOTAL_SECS="$(( $(date +%s) - RUN_START ))"
TO_PUBLISHED=""
[[ -n "$PUBLISHED_AT" ]] && TO_PUBLISHED="$(( PUBLISHED_AT - RUN_START ))"
note "total: ${TOTAL_SECS}s; start to published: ${TO_PUBLISHED:-n/a (not published)}s"
python3 - "$TIMINGS" "$TAG" "$MODE_LABEL" "$REUSE_BUILD" "$TOTAL_SECS" "${TO_PUBLISHED:-}" "$RUN_START" \
  >>"$ROOT/build-release-local/timings.jsonl" <<'PY'
import json, sys
timings, tag, mode, reuse, total, published, start = sys.argv[1:]
steps = []
for line in open(timings, encoding="utf-8"):
    secs, name = line.rstrip("\n").split("\t", 1)
    steps.append({"step": name, "seconds": int(secs)})
print(json.dumps({"tag": tag, "mode": mode, "reuse_build": reuse == "1", "started": int(start),
                  "total_seconds": int(total),
                  "to_published_seconds": int(published) if published else None,
                  "steps": steps}))
PY
note "timings appended to build-release-local/timings.jsonl"
printf '\n==== release-local %s %s finished OK\n' "$TAG" "$MODE_LABEL"
