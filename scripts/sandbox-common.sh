#!/usr/bin/env bash
# Library for scripts/sandbox-*.sh. The Tart host is C11_SANDBOX_HOST, from the environment or
# ~/.config/c11/dev-hosts (scripts/dev-hosts.sh); `local` means this machine. No default.
# Entry points are the sandbox-* scripts; sourcing this file is the other use.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  echo "sandbox-common.sh is a library. Use scripts/sandbox-up.sh and the other sandbox-* scripts." >&2
  exit 1
fi

sandbox_die() {
  echo "sandbox: $*" >&2
  exit 1
}

# shellcheck source=dev-hosts.sh
source "$(dirname "${BASH_SOURCE[0]}")/dev-hosts.sh"

sandbox_host_name() {
  local host
  host="$(c11_dev_host C11_SANDBOX_HOST)" || exit 2
  case "$host" in
    local|localhost) printf '%s\n' local ;;
    *) printf '%s\n' "$host" ;;
  esac
}

sandbox_golden_name() {
  printf '%s\n' "${C11_SANDBOX_GOLDEN:-c11-sandbox-golden}"
}

sandbox_validate_token() {
  local label="$1" value="$2" pattern="$3"
  [[ "$value" =~ $pattern ]] || sandbox_die "$label is not a safe token: $value"
}

sandbox_validate_run_id() {
  local id="$1"
  sandbox_validate_token "run id" "$id" '^[A-Za-z0-9][A-Za-z0-9._-]{0,48}$'
  local vm="c11-sb-${id}"
  [[ "$vm" != "$(sandbox_golden_name)" ]] || sandbox_die "run id resolves to the golden image"
  case "$vm" in
    scanner-*) sandbox_die "run id resolves to a scanner VM" ;;
  esac
}

sandbox_vm_name() {
  printf 'c11-sb-%s\n' "$1"
}

# zsh that runs on the Tart host. Callers prepend it to a remote script.
sandbox_host_prelude() {
  local golden="${C11_SANDBOX_GOLDEN:-c11-sandbox-golden}"
  local golden_b="${C11_SANDBOX_GOLDEN_B:-${golden}-b}"
  # A golden names a serial slot (one machine identity); runs/<id>/golden records the
  # slot, and every copy of these scripts reads that record to keep two running guests
  # off one serial. The image is what a slot's clones are made from. C11_SANDBOX_IMAGE
  # and C11_SANDBOX_IMAGE_B name a copy of that slot's golden (same serial, because a
  # tart clone keeps it) with more installed; unset, each slot clones its golden.
  local image="${C11_SANDBOX_IMAGE:-$golden}"
  local image_b="${C11_SANDBOX_IMAGE_B:-$golden_b}"
  local guest="${C11_SANDBOX_GUEST_USER:-admin}"
  sandbox_validate_token "golden image" "$golden" '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'
  sandbox_validate_token "second golden image" "$golden_b" '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'
  sandbox_validate_token "image" "$image" '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'
  sandbox_validate_token "second image" "$image_b" '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'
  [[ "$image" != "$image_b" ]] || sandbox_die "C11_SANDBOX_IMAGE and C11_SANDBOX_IMAGE_B name the same image ($image); each serial slot needs its own"
  sandbox_validate_token "guest user" "$guest" '^[A-Za-z_][A-Za-z0-9._-]{0,31}$'
  printf 'golden=%q\n' "$golden"
  printf 'golden_b=%q\n' "$golden_b"
  printf 'image=%q\n' "$image"
  printf 'image_b=%q\n' "$image_b"
  printf 'guest_user=%q\n' "$guest"
  # Test seam: a stand-in tart (tests/test_sandbox_image_select.py). Unset in real use.
  printf 'tart_override=%q\n' "${C11_SANDBOX_TART_BIN:-}"
  cat <<'ZSH'
zmodload zsh/datetime
root="$HOME/.c11-sandbox"
key="$HOME/.ssh/c11-sandbox"
known="$root/known_hosts"
mkdir -p "$root/runs" "$root/apps" "$root/out" "${known:h}"
touch "$known"

die() {
  print -u2 -- "sandbox: $*"
  exit 1
}

tart_bin() {
  if [[ -n "$tart_override" ]]; then
    print -r -- "$tart_override"
    return 0
  fi
  if [[ -x /opt/homebrew/bin/tart ]]; then
    print -r -- /opt/homebrew/bin/tart
    return 0
  fi
  command -v tart
}

refuse_protected() {
  local name="$1"
  [[ "$name" != "$golden" ]] || die "refusing to operate on the golden image ($golden)"
  [[ "$name" != "$golden_b" ]] || die "refusing to operate on the golden image ($golden_b)"
  [[ "$name" != "$image" ]] || die "refusing to operate on the image ($image)"
  [[ "$name" != "$image_b" ]] || die "refusing to operate on the image ($image_b)"
  case "$name" in
    scanner-*) die "refusing to operate on scanner VM $name" ;;
  esac
  [[ "$name" == c11-sb-* ]] || die "refusing to operate on VM $name"
}

vm_field() {
  local want="$1" line tart
  tart="$(tart_bin)" || die "tart is not on PATH on this host"
  while IFS= read -r line; do
    [[ -z "$line" || "$line" == Source* ]] && continue
    local -a f
    f=("${(z)line}")
    [[ "${f[2]:-}" == "$want" ]] || continue
    print -r -- "${f[-1]}"
    return 0
  done < <("$tart" list)
  return 1
}

running_count() {
  local n=0 line tart state
  tart="$(tart_bin)" || die "tart is not on PATH on this host"
  while IFS= read -r line; do
    [[ -z "$line" || "$line" == Source* ]] && continue
    state="${line##* }"
    # A suspended guest can still hold one of the two macOS VM slots.
    [[ "$state" == stopped ]] || n=$((n + 1))
  done < <("$tart" list)
  print -r -- "$n"
}

# The image a run was cloned from (runs/<id>/image), else its slot's golden for a run
# that predates images.
run_image() {
  local run_id="$1" img
  img="$(cat "$root/runs/$run_id/image" 2>/dev/null || true)"
  [[ -n "$img" ]] || img="$(cat "$root/runs/$run_id/golden" 2>/dev/null || true)"
  [[ -n "$img" ]] || img="$golden"
  print -r -- "$img"
}

meta_path() {
  print -r -- "$root/runs/$1/meta.env"
}

load_meta() {
  local run_id="$1" meta
  meta="$(meta_path "$run_id")"
  [[ -f "$meta" ]] || die "no metadata for run $run_id. Run sandbox-up.sh first."
  source "$meta"
  [[ -n "${VM:-}" ]] || die "metadata for $run_id has no VM"
  refuse_protected "$VM"
}

write_meta() {
  # Not named path: zsh ties path to PATH, and a local path clears PATH.
  local meta="$1"
  shift
  mkdir -p "${meta:h}"
  : > "$meta"
  local item k v
  for item in "$@"; do
    k="${item%%=*}"
    v="${item#*=}"
    printf '%s=%q\n' "$k" "$v" >> "$meta"
  done
}

emit_meta() {
  load_meta "$1"
  printf 'SOCKET=%q\n' "${SOCKET:-}"
  printf 'GUEST_APP=%q\n' "${GUEST_APP:-}"
  printf 'CLI=%q\n' "${CLI:-}"
  printf 'LOG=%q\n' "${LOG:-}"
  printf 'STDOUT=%q\n' "${STDOUT:-}"
  printf 'DSOCK=%q\n' "${DSOCK:-}"
  printf 'VM=%q\n' "${VM:-}"
  printf 'IP=%q\n' "${IP:-}"
}

guest_ip() {
  local vm="$1" tart ip
  tart="$(tart_bin)"
  ip="$("$tart" ip "$vm" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
  [[ -n "$ip" ]] || die "no IP for $vm (is it running?)"
  print -r -- "$ip"
}

guest_ssh_opts() {
  [[ -f "$key" ]] || die "missing $key. Golden-image setup installs this key; scripts do not use a password."
  ssh-keygen -f "$known" -R "$1" >/dev/null 2>&1 || true
}

guest_ssh() {
  local ip="$1"
  guest_ssh_opts "$ip"
  ssh -i "$key" \
    -o BatchMode=yes \
    -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=accept-new \
    -o UserKnownHostsFile="$known" \
    -o ConnectTimeout=20 \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=10 \
    -o LogLevel=ERROR \
    "${guest_user}@${ip}" 'exec /bin/zsh -s'
}

# stdin is a tar stream. Virtiofs turns framework symlinks (Sparkle, Sentry) into loops,
# so the .app is copied this way instead of being read from the share.
guest_receive_tar() {
  local ip="$1" dest="$2"
  guest_ssh_opts "$ip"
  ssh -i "$key" \
    -o BatchMode=yes \
    -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=accept-new \
    -o UserKnownHostsFile="$known" \
    -o ConnectTimeout=20 \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=10 \
    -o LogLevel=ERROR \
    "${guest_user}@${ip}" \
    "mkdir -p $(printf '%q' "$dest") && /usr/bin/tar -xf - -C $(printf '%q' "$dest")"
}

# Run one remote command in the guest with this function's stdin as its stdin.
# Secrets travel this way: the command line carries code, stdin carries the data.
guest_ssh_run() {
  local ip="$1" cmd="$2"
  guest_ssh_opts "$ip"
  ssh -i "$key" \
    -o BatchMode=yes \
    -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=accept-new \
    -o UserKnownHostsFile="$known" \
    -o ConnectTimeout=20 \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=10 \
    -o LogLevel=ERROR \
    "${guest_user}@${ip}" "$cmd"
}
ZSH
}

# zsh for the Tart host: guest_floor_check asks this checkout's guest_floors.py (sent as text) whether
# a guest may start there now. One line on stdout; 0 yes, 1 no, anything else could not tell.
sandbox_host_floors() {
  local file args=""
  file="$(dirname "${BASH_SOURCE[0]}")/guest_floors.py"
  [[ -s "$file" ]] || sandbox_die "missing $file"
  # Test seam: a stand-in tart may come with a stand-in "<free GiB>,<hour>". Ignored without one.
  if [[ -n "${C11_SANDBOX_TART_BIN:-}" ]]; then
    args=" --tart $(printf '%q' "$C11_SANDBOX_TART_BIN")"
    [[ -z "${C11_SANDBOX_TEST_STATE:-}" ]] || args+=" --state $(printf '%q' "$C11_SANDBOX_TEST_STATE")"
  fi
  printf 'floors_py=%q\n' "$(cat "$file")"
  printf 'guest_floor_check() { /usr/bin/python3 -c "$floors_py" check%s "$@" </dev/null; }\n' "$args"
}

# The reason given with --ignore-floors, on one line, or a stop. A flag in its place is a forgotten reason.
sandbox_floor_reason() {
  [[ "$1" =~ [^[:space:]] && "$1" != -* ]] || sandbox_die '--ignore-floors needs a reason: --ignore-floors "<reason>"'
  printf '%s\n' "${1//$'\n'/ }"
}

sandbox_on_host() {
  local host
  host="$(sandbox_host_name)" || exit 2
  if [[ "$host" == "local" ]]; then
    PATH="/opt/homebrew/bin:${PATH:-/usr/bin:/bin}" /bin/zsh -s
    return
  fi
  ssh -o BatchMode=yes -o ConnectTimeout=25 -o ServerAliveInterval=30 -o ServerAliveCountMax=10 -o LogLevel=ERROR \
    "$host" 'PATH=/opt/homebrew/bin:$PATH exec /bin/zsh -s'
}

# Copy a tar stream into $HOME/<rel> on the Tart host. rel stays under .c11-sandbox.
sandbox_extract_tar() {
  local rel="$1"
  [[ "$rel" =~ ^\.c11-sandbox/[A-Za-z0-9._/-]+$ ]] || sandbox_die "refusing to extract outside .c11-sandbox ($rel)"
  local host
  host="$(sandbox_host_name)" || exit 2
  if [[ "$host" == "local" ]]; then
    mkdir -p "${HOME}/${rel}"
    tar -xf - -C "${HOME}/${rel}"
    return
  fi
  ssh -o BatchMode=yes -o ConnectTimeout=25 -o LogLevel=ERROR "$host" \
    "mkdir -p \"\$HOME/${rel}\" && tar -xf - -C \"\$HOME/${rel}\""
}

# Print one shell command line that removes <dir>/<name>, an earlier copy of an app, and fails if
# it is still there. An app can carry read-only folders (c11h's Helpers) that tar cannot extract
# over, so the copy gets its permissions back first; a link at that name is removed without
# touching its target. <dir> is used as written ("$HOME" expands where the line runs); <name> is
# one plain name.
sandbox_clear_command() {
  local dir="$1" name="$2"
  [[ -n "$name" && "$name" != */* && "$name" != "." && "$name" != ".." && "$name" != *[[:cntrl:]]* ]] \
    || sandbox_die "refusing to clear '$name'"
  local clear='p="$1/$2"; if [ -L "$p" ]; then rm -f "$p"; elif [ -e "$p" ]; then chmod -R u+rwX "$p" 2>/dev/null; rm -rf "$p"; fi; [ ! -e "$p" ] && [ ! -L "$p" ]'
  printf '/bin/sh -c %q _ %s %q\n' "$clear" "$dir" "$name"
}

# Copy a tar stream holding one top-level <name> (an .app) into $HOME/<rel> on the Tart host, in
# place of any earlier copy of <name> there, so a run stopped after staging does not break the
# next run with the same id.
sandbox_stage_tar() {
  local rel="$1" name="$2"
  [[ "$rel" =~ ^\.c11-sandbox/[A-Za-z0-9._/-]+$ && "$rel" != *..* ]] || sandbox_die "refusing to stage outside .c11-sandbox ($rel)"
  local clear host
  clear="$(sandbox_clear_command "\"\$HOME\"/$rel" "$name")" || exit 1
  host="$(sandbox_host_name)" || exit 2
  if [[ "$host" == "local" ]]; then
    eval "$clear" || sandbox_die "could not clear an earlier $rel/$name"
  else
    # -n: the tar stream on stdin is for the extract below, not this command.
    ssh -n -o BatchMode=yes -o ConnectTimeout=25 -o LogLevel=ERROR "$host" "$clear" \
      || sandbox_die "could not clear an earlier $rel/$name on $host"
  fi
  sandbox_extract_tar "$rel"
}

sandbox_fetch() {
  local rel="$1" dest="$2"
  [[ "$rel" =~ ^\.c11-sandbox/[A-Za-z0-9._/-]+$ ]] || sandbox_die "refusing to fetch outside .c11-sandbox ($rel)"
  local host
  host="$(sandbox_host_name)" || exit 2
  mkdir -p "$(dirname "$dest")"
  if [[ "$host" == "local" ]]; then
    cp "${HOME}/${rel}" "$dest"
    return
  fi
  scp -o BatchMode=yes -o ConnectTimeout=25 -o LogLevel=ERROR "${host}:${rel}" "$dest"
}

sandbox_load_meta() {
  local run_id="$1" quoted
  sandbox_validate_run_id "$run_id"
  quoted="$(sandbox_on_host <<EOF
set -eu
setopt pipefail
$(sandbox_host_prelude)
emit_meta $(printf '%q' "$run_id")
EOF
)"
  # shellcheck disable=SC2086
  eval "$quoted"
}

# Run a guest zsh script for a run. The script is read from stdin.
sandbox_guest_script() {
  local run_id="$1" b64
  sandbox_validate_run_id "$run_id"
  b64="$(base64 | tr -d '\n')"
  [[ -n "$b64" ]] || sandbox_die "empty guest script"
  sandbox_on_host <<EOF
set -eu
setopt pipefail
$(sandbox_host_prelude)
load_meta $(printf '%q' "$run_id")
ip="\$(guest_ip "\$VM")"
{
  printf 'SANDBOX_RUN_ID=%q\n' $(printf '%q' "$run_id")
  printf 'SANDBOX_SOCKET=%q\n' "\${SOCKET:-}"
  printf 'SANDBOX_GUEST_APP=%q\n' "\${GUEST_APP:-}"
  printf 'SANDBOX_CLI=%q\n' "\${CLI:-}"
  printf 'SANDBOX_LOG=%q\n' "\${LOG:-}"
  printf 'SANDBOX_STDOUT=%q\n' "\${STDOUT:-}"
  printf 'SANDBOX_DSOCK=%q\n' "\${DSOCK:-}"
  printf 'SANDBOX_VM=%q\n' "\${VM:-}"
  printf 'SANDBOX_IP=%q\n' "\${IP:-}"
  print -r -- '${b64}' | /usr/bin/base64 -D
} | guest_ssh "\$ip"
EOF
}

# zsh functions pasted into the guest: launch and quit the sandboxed c11.
sandbox_guest_runtime_zsh() {
  cat <<'ZSH'
sandbox_quit_app() {
  # sudo: a launch that failed to drop uid leaves a root-owned c11, which
  # the SSH user cannot signal. Passwordless sudo is part of the golden image.
  # Path-scoped. The pattern contains c11 and .app/Contents/MacOS/.
  # Never killall c11 or pkill -x c11 (that hits the operator's c11).
  local app="${1:-${SANDBOX_GUEST_APP:-}}"
  [[ -n "$app" ]] || return 0
  local bin="${app}/Contents/MacOS/c11"
  [[ "$bin" == *c11* && "$bin" == *".app/Contents/MacOS/"* ]] || return 0
  /usr/bin/sudo -n /usr/bin/pkill -f "$bin" 2>/dev/null || true
  local i
  for i in {1..25}; do
    if ! /bin/ps -axo pid=,command= | /usr/bin/awk -v target="$bin" '
      {
        cmd = $0
        sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "", cmd)
        if (cmd == target || index(cmd, target " ") == 1) found = 1
      }
      END { exit found ? 0 : 1 }
    '; then
      return 0
    fi
    sleep 0.2
  done
  /usr/bin/sudo -n /usr/bin/pkill -9 -f "$bin" 2>/dev/null || true
}

sandbox_launch_app() {
  local app="$1" socket="$2" dbglog="$3" stdout="$4" dsock="$5"
  local bin="$app/Contents/MacOS/c11"
  [[ -x "$bin" ]] || { print -u2 -- "no c11 binary in $app"; return 1 }
  mkdir -p "${dsock:h}" "$(dirname "$stdout")"
  # A root-owned socket from an earlier launch cannot be unlinked by the SSH user.
  /usr/bin/sudo -n /bin/rm -f "$socket" "$dsock"
  local uid user
  uid="$(id -u)"
  user="$(id -un)"
  # launchctl asuser enters the Aqua audit session only when run as root, and it
  # does not change uid. The second sudo drops to the console user so the socket
  # is theirs (the CLI refuses a socket it does not own) and TCC applies to them.
  # Passwordless sudo is part of the golden image. A password prompt would hang a run.
  /usr/bin/sudo -n /bin/launchctl asuser "$uid" \
    /usr/bin/sudo -n -u "$user" /usr/bin/env -i \
    HOME="$HOME" \
    USER="$user" \
    LOGNAME="$user" \
    PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin" \
    TMPDIR="${TMPDIR:-/tmp}" \
    C11_SOCKET_MODE=automation \
    C11_ALLOW_SOCKET_OVERRIDE=1 \
    C11_SOCKET="$socket" \
    C11_SOCKET_PATH="$socket" \
    CMUXD_UNIX_PATH="$dsock" \
    C11_DEBUG_LOG="$dbglog" \
    C11_QA_LAUNCH=fresh \
    /bin/zsh -c 'nohup "$1" > "$2" 2>&1 & echo $!' _ "$bin" "$stdout" >/dev/null
  local i
  for i in {1..90}; do
    [[ -S "$socket" ]] && return 0
    sleep 1
  done
  print -u2 -- "socket $socket did not appear"
  [[ -f "$stdout" ]] && tail -n 50 "$stdout" >&2
  [[ -f "$dbglog" ]] && tail -n 50 "$dbglog" >&2
  return 1
}
ZSH
}
