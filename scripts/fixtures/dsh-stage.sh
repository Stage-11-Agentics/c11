#!/bin/bash
# Stages DeepSeek Harness and a Node it accepts, on the Tart host, for a sandbox guest to receive.
# sandbox-agent.sh (kinds dsh and dsh-live) and c11-dsh-lane.py both use it.
#
# Nothing here runs dsh, not even `--version`, and npm runs with package scripts off: the host only
# downloads and unpacks. The files run in a guest.
#
#   dsh-stage.sh <stage-root> [<version> [<resolved-before>]]   build it once, print its folder
#   dsh-stage.sh --id [<version> [<resolved-before>]]           print what that would be, for a record
#
# The folder holds dsh/node and dsh/app. No version means the pin below. <resolved-before> is the
# date npm resolves dsh's own dependencies at; without one, a version other than the pin takes the
# newest. Exit 3: that dsh does not accept the Node pinned here, so the pin has to move.
set -euo pipefail

DSH_PIN=0.3.0-rc.4
DSH_PIN_BEFORE=2026-12-21
NODE_VERSION=v26.15.1
NODE="node-$NODE_VERSION-darwin-arm64"
# The two overrides are for the tests, which serve a stand-in Node from a folder.
NODE_SHA256="${C11_DSH_STAGE_NODE_SHA256:-61736b6519adcc3142aba5a7cffe0763cd750f96b58a27ea4c95f109d9fe6515}"
NODE_DIST="${C11_DSH_STAGE_NODE_DIST:-https://nodejs.org/dist}"

die() { echo "dsh-stage: $1" >&2; exit "${2:-1}"; }

root="${1:?dsh-stage: name a stage folder}"
version="${2:-$DSH_PIN}"
before="${3:-}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || die "not a dsh version: $version"
[[ -z "$before" || "$before" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "not a date: $before"
if [[ "$root" == --id ]]; then
  echo "$version $NODE${before:+ $before}"
  exit 0
fi
name="$version-$NODE${before:+-$before}"
if [[ "$version" == "$DSH_PIN" && -z "$before" ]]; then before="$DSH_PIN_BEFORE"; fi

dir="$root/$name"
if [[ ! -f "$dir/complete" ]]; then
  # Built beside its place and moved in whole, so nothing a killed run left behind is ever used or
  # written into. An hour is past any run's time.
  final="$dir"
  mkdir -p "$root"
  /usr/bin/find "$root" -maxdepth 1 -name '.partial-*' -mmin +60 -exec /bin/rm -rf {} +
  dir="$(/usr/bin/mktemp -d "$root/.partial-XXXXXX")"
  mkdir -p "$dir/dsh/app"
  /usr/bin/curl -fsSL --max-time 600 -o "$dir/node.tgz" "$NODE_DIST/$NODE_VERSION/$NODE.tar.gz" || die "could not download $NODE"
  echo "$NODE_SHA256  $dir/node.tgz" | /usr/bin/shasum -a 256 -c - >/dev/null || die "$NODE has the wrong checksum"
  /usr/bin/tar -xzf "$dir/node.tgz" -C "$dir/dsh"
  /bin/mv "$dir/dsh/$NODE" "$dir/dsh/node"
  /bin/rm -f "$dir/node.tgz"
  echo '{"name":"c11-dsh-stage","private":true}' > "$dir/dsh/app/package.json"
  (cd "$dir/dsh/app" && PATH="$dir/dsh/node/bin:$PATH" npm_config_cache="$dir/npm-cache" npm install --ignore-scripts --no-audit --no-fund \
    ${before:+"--before=$before"} "@deepseek-ai/dsh@$version" </dev/null >/dev/null) || die "could not install dsh $version"
  # Reads two package.json files and compares versions; loads nothing of dsh's.
  "$dir/dsh/node/bin/node" - "$dir/dsh" <<'JS' || die "dsh $version does not accept $NODE; move the Node pin in scripts/fixtures/dsh-stage.sh" 3
const { satisfies } = require(`${process.argv[2]}/node/lib/node_modules/npm/node_modules/semver`)
const wants = require(`${process.argv[2]}/app/node_modules/@deepseek-ai/dsh/package.json`).engines?.node ?? '*'
if (!satisfies(process.version, wants)) { console.error(`dsh-stage: it asks for Node ${wants}`); process.exit(1) }
JS
  # The one thing a package script would have done: the pty helper's mode.
  for helper in "$dir"/dsh/app/node_modules/node-pty/prebuilds/darwin-*/spawn-helper; do
    if [[ -f "$helper" ]]; then /bin/chmod 755 "$helper"; fi
  done
  /bin/rm -rf "$dir/npm-cache"
  : > "$dir/complete"
  /bin/chmod 755 "$dir"
  [[ -f "$final/complete" ]] || /bin/rm -rf "$final"
  # rename(2) refuses a folder with something in it: another run's, finished first, stays.
  if /usr/bin/perl -e 'exit(rename($ARGV[0], $ARGV[1]) ? 0 : 1)' "$dir" "$final"; then dir="$final"
  elif [[ -f "$final/complete" ]]; then /bin/rm -rf "$dir"; dir="$final"
  else die "could not move the stage to $final"; fi
fi
echo "$dir"
