#!/bin/bash
# feed-setup.sh: make this sandbox guest answer for github.com (and its release-asset hosts) from a
# local HTTPS server, so the installed c11's own Sparkle path fetches a release that is not public.
# Guest only, over its plain ssh session (the CA trust step is refused in the Aqua one).
#   1. a throwaway CA and a github.com leaf, made here; the CA key never leaves this guest
#   2. the CA trusted in the System keychain, and the three hosts in /etc/hosts at 127.0.0.1 and ::1
#   3. feedserve.py on :443 as root, serving /Users/admin/feed/root/<host>/<path>
# guest.py puts releases under that root. Last line on success: FEED-READY.
set -euo pipefail
H="$(/usr/sbin/sysctl -n hw.model)"
case "$H" in VirtualMac*) ;; *) echo "ABORT: not a sandbox guest ($H)"; exit 1 ;; esac
[ "$(/usr/bin/id -un)" = admin ] || { echo "ABORT: not the guest user"; exit 1; }
SRC="$(cd "$(dirname "$0")" && pwd)"
FEED=/Users/admin/feed; TLS=$FEED/tls; O=/usr/bin/openssl
HOSTS="github.com objects.githubusercontent.com release-assets.githubusercontent.com"
/bin/mkdir -p "$TLS" "$FEED/root/github.com"
/bin/cp "$SRC/feedserve.py" "$FEED/feedserve.py"
if [ ! -s "$TLS/chain.pem" ]; then
  /bin/cat > "$TLS/openssl.cnf" <<'EOF'
[req]
distinguished_name = dn
prompt = no
[dn]
CN = c11 release check throwaway CA
O = c11 sandbox guest only
[v3_ca]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
[v3_leaf]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:github.com, DNS:objects.githubusercontent.com, DNS:release-assets.githubusercontent.com
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
EOF
  umask 077
  $O req -x509 -newkey rsa:2048 -nodes -sha256 -days 30 -config "$TLS/openssl.cnf" -extensions v3_ca \
    -keyout "$TLS/ca.key" -out "$TLS/ca.pem" 2>/dev/null
  $O req -new -newkey rsa:2048 -nodes -sha256 -subj "/CN=github.com/O=c11 release check" \
    -keyout "$TLS/leaf.key" -out "$TLS/leaf.csr" 2>/dev/null
  $O x509 -req -in "$TLS/leaf.csr" -CA "$TLS/ca.pem" -CAkey "$TLS/ca.key" -set_serial "0x$($O rand -hex 8)" \
    -days 30 -sha256 -extfile "$TLS/openssl.cnf" -extensions v3_leaf -out "$TLS/leaf.pem" 2>/dev/null
  /bin/cat "$TLS/leaf.pem" "$TLS/ca.pem" > "$TLS/chain.pem"
  umask 022
  /bin/chmod 755 "$TLS"
  /bin/chmod 644 "$TLS/ca.pem" "$TLS/leaf.pem" "$TLS/chain.pem"
fi
verify() { /usr/bin/security verify-cert -q -c "$TLS/leaf.pem" -c "$TLS/ca.pem" -p ssl -s github.com >/dev/null 2>&1; }
trust() { sudo -n /usr/bin/security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain "$TLS/ca.pem"; }
if ! verify; then
  trust || { sudo -n /usr/bin/security authorizationdb write com.apple.trust-settings.admin allow || true; trust; }
fi
verify || { echo "ABORT: the guest does not trust the stand-in's certificate"; exit 1; }
if ! /usr/bin/grep -q c11-release-check /etc/hosts; then
  printf '%s\n' '# c11-release-check: github.com stand-in, sandbox guest only' "127.0.0.1 $HOSTS" "::1 $HOSTS" \
    | sudo -n /usr/bin/tee -a /etc/hosts >/dev/null
  sudo -n /usr/bin/dscacheutil -flushcache
fi
sudo -n /usr/bin/nohup /usr/bin/python3 -I "$FEED/feedserve.py" --root "$FEED/root" --port 443 \
  --cert "$TLS/chain.pem" --key "$TLS/leaf.key" --log "$FEED/requests.log" --pidfile "$FEED/server.pid" \
  >>"$FEED/server.out" 2>&1 </dev/null &
for _ in $(/usr/bin/seq 1 100); do
  # The system resolver and the system trust, as Sparkle uses them: no --cacert here.
  code="$(/usr/bin/curl -s -o /dev/null -w '%{http_code}' https://github.com/__feed-harness/health || true)"
  [ "$code" = 200 ] && { echo "FEED-READY"; exit 0; }
  /bin/sleep 0.1
done
echo "ABORT: the stand-in did not answer (last code ${code:-none})"; /usr/bin/tail -20 "$FEED/server.out"; exit 1
