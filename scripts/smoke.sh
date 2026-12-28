#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Loopback end-to-end smoke test for Vein. Requires curl and python3.
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/vein-smoke.XXXXXX")
PROXY_PORT=${VEIN_SMOKE_PORT:-27890}
HTTP_PORT=${VEIN_SMOKE_HTTP_PORT:-27891}
DNS_PORT=${VEIN_SMOKE_DNS_PORT:-27892}
API_PORT=${VEIN_SMOKE_API_PORT:-27893}
HTTP_PID=""
VEIN_PID=""

cleanup() {
    if [ -n "$VEIN_PID" ]; then kill "$VEIN_PID" 2>/dev/null || true; fi
    if [ -n "$HTTP_PID" ]; then kill "$HTTP_PID" 2>/dev/null || true; fi
    rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

fail() {
    echo "smoke: $*" >&2
    echo "--- vein log ---" >&2
    cat "$TMP/vein.log" >&2 || true
    exit 1
}

command -v curl >/dev/null 2>&1 || fail "curl is required"
command -v python3 >/dev/null 2>&1 || fail "python3 is required"

if [ ! -x "$ROOT/vein" ]; then
    echo "smoke: building binary"
    (cd "$ROOT" && blood build vein.main -o ./vein)
fi

mkdir -p "$TMP/www"
printf 'hello-vein\n' > "$TMP/www/index.html"
head -c 1048576 /dev/urandom > "$TMP/www/big.bin"

cat > "$TMP/config.json" <<EOF
{
  "api": "127.0.0.1:$API_PORT",
  "inbounds": [
    { "name": "smoke", "kind": "mixed", "listen": "127.0.0.1", "port": $PROXY_PORT }
  ],
  "outbounds": [],
  "rules": [ { "kind": "match", "value": "", "outbound": "direct" } ],
  "dns": {
    "listen": "127.0.0.1", "port": $DNS_PORT,
    "servers": ["223.5.5.5:53"],
    "hosts": { "example.com": "203.0.113.7" }
  },
  "timeouts": { "connect_ms": 5000, "idle_ms": 30000, "dns_ms": 2000, "buffer_kib": 32 }
}
EOF

python3 -m http.server "$HTTP_PORT" --bind 127.0.0.1 --directory "$TMP/www" \
    >"$TMP/http.log" 2>&1 &
HTTP_PID=$!

target_ready=0
i=0
while [ "$i" -lt 50 ]; do
    if curl -fsS --max-time 1 "http://127.0.0.1:$HTTP_PORT/index.html" >/dev/null 2>&1; then
        target_ready=1
        break
    fi
    i=$((i + 1))
    sleep 0.1
done
[ "$target_ready" -eq 1 ] || fail "target HTTP server did not become ready"

"$ROOT/vein" "$TMP/config.json" >"$TMP/vein.log" 2>&1 &
VEIN_PID=$!

ready=0
i=0
while [ "$i" -lt 60 ]; do
    if curl -fsS --max-time 1 "http://127.0.0.1:$API_PORT/health" >/dev/null 2>&1; then
        ready=1
        break
    fi
    i=$((i + 1))
    sleep 0.1
done
[ "$ready" -eq 1 ] || fail "engine did not become ready"

echo "smoke: HTTP forward"
got=$(curl -sS --max-time 8 -x "http://127.0.0.1:$PROXY_PORT" "http://127.0.0.1:$HTTP_PORT/index.html")
[ "$got" = "hello-vein" ] || fail "HTTP forward returned '$got'"

echo "smoke: CONNECT tunnel"
got=$(curl -sS --max-time 8 -p -x "http://127.0.0.1:$PROXY_PORT" "http://127.0.0.1:$HTTP_PORT/index.html")
[ "$got" = "hello-vein" ] || fail "CONNECT tunnel returned '$got'"

echo "smoke: SOCKS5"
got=$(curl -sS --max-time 8 --socks5-hostname "127.0.0.1:$PROXY_PORT" "http://127.0.0.1:$HTTP_PORT/index.html")
[ "$got" = "hello-vein" ] || fail "SOCKS5 returned '$got'"

echo "smoke: DNS hosts answer"
python3 - "$DNS_PORT" <<'PY'
import socket, struct, sys
port = int(sys.argv[1])
q = struct.pack('>HHHHHH', 0x4a4a, 0x0100, 1, 0, 0, 0)
for label in b'example.com'.split(b'.'):
    q += bytes([len(label)]) + label
q += b'\x00\x00\x01\x00\x01'
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(3)
s.sendto(q, ('127.0.0.1', port))
r, _ = s.recvfrom(2048)
assert r[:2] == b'JJ', 'id mismatch'
assert r[-4:] == bytes([203, 0, 113, 7]), 'address mismatch'
PY

echo "smoke: 1 MiB transfer"
curl -sS --max-time 20 -x "http://127.0.0.1:$PROXY_PORT" "http://127.0.0.1:$HTTP_PORT/big.bin" -o "$TMP/big.out"
cmp "$TMP/www/big.bin" "$TMP/big.out" || fail "large transfer was corrupted"

echo "smoke: stats endpoint"
curl -fsS --max-time 5 "http://127.0.0.1:$API_PORT/stats" | grep -q '"accepted"' || fail "stats endpoint did not answer"

echo "smoke: ok"
