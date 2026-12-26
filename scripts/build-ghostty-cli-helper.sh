#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./scripts/build-ghostty-cli-helper.sh [--universal | --target <zig-target>] --output <path>

Options:
  --universal      Build a universal macOS helper (arm64 + x86_64).
  --target <triple>
                   Build a single target, e.g. `aarch64-macos` or `x86_64-macos`.
  --output <path>  Destination path for the built helper.
EOF
}

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
GHOSTTY_DIR="$REPO_ROOT/ghostty"

OUTPUT_PATH=""
TARGET_TRIPLE=""
UNIVERSAL="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --universal)
      UNIVERSAL="true"
      shift
      ;;
    --target)
      TARGET_TRIPLE="${2:-}"
      shift 2
      ;;
    --output)
      OUTPUT_PATH="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ -z "$OUTPUT_PATH" ]]; then
  echo "Missing required --output path" >&2
  usage >&2
  exit 1
fi

# Allow CI to skip the zig build (e.g., macOS 26 where zig 0.15.2 can't link).
# Creates a stub binary so the Xcode Run Script file-existence check passes.
if [[ "${CMUX_SKIP_ZIG_BUILD:-}" == "1" ]]; then
  echo "Skipping zig CLI helper build (CMUX_SKIP_ZIG_BUILD=1)"
  mkdir -p "$(dirname "$OUTPUT_PATH")"
  printf '#!/bin/sh\necho "ghostty CLI helper stub (zig build skipped)" >&2\nexit 1\n' > "$OUTPUT_PATH"
  chmod +x "$OUTPUT_PATH"
  exit 0
fi

if [[ "$UNIVERSAL" == "true" && -n "$TARGET_TRIPLE" ]]; then
  echo "--universal and --target are mutually exclusive" >&2
  usage >&2
  exit 1
fi

if [[ -n "$TARGET_TRIPLE" ]]; then
  case "$TARGET_TRIPLE" in
    aarch64-macos|x86_64-macos)
      ;;
    *)
      echo "Unsupported --target value: $TARGET_TRIPLE" >&2
      exit 1
      ;;
  esac
fi

if ! command -v zig >/dev/null 2>&1; then
  echo "error: zig is required to build the Ghostty CLI helper" >&2
  exit 1
fi

if [[ ! -f "$GHOSTTY_DIR/build.zig" ]]; then
  echo "error: Ghostty submodule is missing at $GHOSTTY_DIR" >&2
  exit 1
fi

build_helper() {
  local prefix="$1"
  local target="${2:-}"
  local args=(
    zig build
    cli-helper
    -Dapp-runtime=none
    -Demit-macos-app=false
    -Demit-xcframework=false
    -Doptimize=ReleaseFast
    --prefix
    "$prefix"
  )

  if [[ -n "$target" ]]; then
    args+=("-Dtarget=$target")
  fi

  (
    cd "$GHOSTTY_DIR"
    "${args[@]}"
  )
}

# C11_GHOSTTY_HELPER_CACHE names a folder of finished helpers, keyed by everything that
# decides the bytes: the ghostty commit, this script, the zig version and the target. A lane
# that cleans its checkout (the PR gate, the main backstop) sets it, or zig rebuilds the
# helper from nothing on every run (68 s of each PR gate before C11-777). A ghostty tree with
# changes of its own, or one whose commit can't be read, never uses the cache.
CACHED_HELPER=""
if [[ -n "${C11_GHOSTTY_HELPER_CACHE:-}" ]]; then
  if GHOSTTY_SHA="$(git -C "$GHOSTTY_DIR" rev-parse --verify HEAD 2>/dev/null)" \
    && GHOSTTY_CHANGES="$(git -C "$GHOSTTY_DIR" status --porcelain 2>/dev/null)" \
    && [[ -z "$GHOSTTY_CHANGES" ]]; then
    SCRIPT_HASH="$(/usr/bin/shasum -a 256 "$SCRIPT_DIR/build-ghostty-cli-helper.sh" | cut -c1-12)"
    HELPER_KIND="${TARGET_TRIPLE:-native}"
    [[ "$UNIVERSAL" != "true" ]] || HELPER_KIND="universal"
    CACHED_HELPER="$C11_GHOSTTY_HELPER_CACHE/$GHOSTTY_SHA-$SCRIPT_HASH-zig$(zig version)-$HELPER_KIND"
  fi
fi

mkdir -p "$(dirname "$OUTPUT_PATH")"

if [[ -n "$CACHED_HELPER" && -x "$CACHED_HELPER" ]]; then
  install -m 755 "$CACHED_HELPER" "$OUTPUT_PATH"
  echo "Ghostty CLI helper: reused $(basename "$CACHED_HELPER")"
  exit 0
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cmux-ghostty-helper.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

if [[ "$UNIVERSAL" == "true" ]]; then
  ARM64_PREFIX="$TMP_DIR/arm64"
  X86_PREFIX="$TMP_DIR/x86_64"
  build_helper "$ARM64_PREFIX" "aarch64-macos"
  build_helper "$X86_PREFIX" "x86_64-macos"
  /usr/bin/lipo -create \
    "$ARM64_PREFIX/bin/ghostty" \
    "$X86_PREFIX/bin/ghostty" \
    -output "$OUTPUT_PATH"
else
  SINGLE_PREFIX="$TMP_DIR/single"
  build_helper "$SINGLE_PREFIX" "$TARGET_TRIPLE"
  install -m 755 "$SINGLE_PREFIX/bin/ghostty" "$OUTPUT_PATH"
fi

chmod +x "$OUTPUT_PATH"

# Publish by rename, so a build that is cut short never leaves half a helper. A cache that
# can't be written costs the next build its time, never this one its result.
if [[ -n "$CACHED_HELPER" ]]; then
  STAGED_HELPER="$CACHED_HELPER.tmp.$$"
  if mkdir -p "$C11_GHOSTTY_HELPER_CACHE" \
    && install -m 755 "$OUTPUT_PATH" "$STAGED_HELPER" \
    && mv -f "$STAGED_HELPER" "$CACHED_HELPER"; then
    echo "Ghostty CLI helper: cached $(basename "$CACHED_HELPER")"
  else
    echo "warning: could not cache the Ghostty CLI helper in $C11_GHOSTTY_HELPER_CACHE" >&2
  fi
fi
