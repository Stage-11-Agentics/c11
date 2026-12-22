#!/bin/sh
# Sandbox guest only, as root: what the guest's user may reach while it holds the dsh-live key. The guard
# inside dsh covers dsh's own process; this covers everything that process, or a tool it runs, starts.
#   up      new connections by that user go to this machine and to openrouter.ai:443, and nowhere else
#   check   exit 0 when that is in force
# The guest's user can use sudo, so this stops a program that wanders, not one that sets out to undo it.
set -eu
pf=/sbin/pfctl
who="${SUDO_USER:-admin}"
case "${1:-}" in
  up)
    # The name is looked up once, here. openrouter.ai moving means refused connections, never more reach.
    $pf -q -f - <<RULES
set skip on lo0
table <openrouter> persist { openrouter.ai }
pass out quick proto tcp from any to <openrouter> port 443 user $who
block return out quick proto tcp from any to any user $who flags S/SA
block return out quick proto udp from any to any user $who
RULES
    $pf -q -E 2>/dev/null || true
    exec "$0" check ;;
  check)
    $pf -s info 2>/dev/null | grep -q 'Status: Enabled'
    $pf -s rules 2>/dev/null | grep -q '^block return out quick .*tcp.*user' ;;
  *) echo "usage: dsh-live-net up|check" >&2; exit 2 ;;
esac
