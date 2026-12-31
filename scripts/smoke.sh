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
API_SECRET="smoke-secret"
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

cat > "$TMP/blocked.txt" <<EOF
# test domain rule provider
+.blocked.test
EOF

cat > "$TMP/config.json" <<EOF
{
  "mode": "rule",
  "api": "127.0.0.1:$API_PORT",
  "api_secret": "$API_SECRET",
  "inbounds": [
    { "name": "smoke", "kind": "mixed", "listen": "127.0.0.1", "port": $PROXY_PORT }
  ],
  "outbounds": [
    { "name": "local-http", "kind": "http", "server": "127.0.0.1", "port": $HTTP_PORT }
  ],
  "proxy_groups": [
    { "name": "Select", "kind": "select", "proxies": ["reject", "direct", "local-http"] }
  ],
  "rule_providers": {
    "blocked": { "behavior": "domain", "path": "$TMP/blocked.txt" }
  },
  "rules": [
    { "kind": "rule_set", "value": "blocked", "outbound": "reject" },
    { "kind": "match", "value": "", "outbound": "Select" }
  ],
  "dns": {
    "listen": "127.0.0.1", "port": $DNS_PORT,
    "servers": ["223.5.5.5:53"],
    "hosts": {
      "example.com": "203.0.113.7",
      "v6.lan": "2001:db8::1"
    },
    "fake_ip": true,
    "fake_ip_range": "198.18.0.1/16",
    "fake_ip_filter": ["*.lan"]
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
    if curl -fsS --max-time 1 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/health" >/dev/null 2>&1; then
        ready=1
        break
    fi
    i=$((i + 1))
    sleep 0.1
done
[ "$ready" -eq 1 ] || fail "engine did not become ready"

echo "smoke: API auth (401 without secret)"
code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$API_PORT/version")
[ "$code" = "401" ] || fail "expected 401 without API secret, got $code"

echo "smoke: Mihomo controller endpoints (/version, /configs, /proxies, /rules, /connections)"
curl -fsS --max-time 5 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/version" | grep -q '"meta":true' || fail "/version missing meta"
curl -fsS --max-time 5 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/version" | grep -q '"caps":' || fail "/version missing kernel caps"
curl -fsS --max-time 5 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/rules" | grep -q '"RULE-SET"' || fail "/rules missing RULE-SET"
curl -fsS --max-time 5 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/proxies" | grep -q '"Selector"' || fail "/proxies missing Selector"
curl -fsS --max-time 5 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/connections" | grep -q '"connections"' || fail "/connections failed"

echo "smoke: /dns/query, /cache/fakeip/flush, PUT /providers/rules/:name and TUI Providers tab"
curl -fsS --max-time 5 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/dns/query?name=example.com&type=A" | grep -q '"data":"203.0.113.7"' || fail "/dns/query did not return static host"
code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 -X POST -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/cache/fakeip/flush")
[ "$code" = "204" ] || fail "expected 204 from /cache/fakeip/flush, got $code"
code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 -X PUT -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/providers/rules/blocked")
[ "$code" = "204" ] || fail "expected 204 from PUT /providers/rules/blocked, got $code"
code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 -X PUT -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/providers/rules/nonexistent")
[ "$code" = "404" ] || fail "expected 404 for unknown rule provider, got $code"
"$ROOT/vein" --tui-dump "127.0.0.1:$API_PORT" "$API_SECRET" 5 | grep -q "blocked \[Rule/File\]" || fail "TUI Providers tab missing blocked provider"

echo "smoke: proxy group starts on reject, then switches dynamically to direct"
code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 -x "http://127.0.0.1:$PROXY_PORT" "http://127.0.0.1:$HTTP_PORT/index.html")
[ "$code" = "403" ] || fail "expected 403 while Select=reject, got $code"

curl -fsS --max-time 5 -X PUT -H "Authorization: Bearer $API_SECRET" \
    -H "Content-Type: application/json" -d '{"name":"direct"}' \
    "http://127.0.0.1:$API_PORT/proxies/Select" >/dev/null

echo "smoke: HTTP forward (after switching Select -> direct)"
got=$(curl -sS --max-time 8 -x "http://127.0.0.1:$PROXY_PORT" "http://127.0.0.1:$HTTP_PORT/index.html")
[ "$got" = "hello-vein" ] || fail "HTTP forward returned '$got'"

echo "smoke: RULE-SET rejects blocked.test"
code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 -x "http://127.0.0.1:$PROXY_PORT" "http://sub.blocked.test/")
[ "$code" = "403" ] || fail "expected 403 for sub.blocked.test, got $code"

echo "smoke: PATCH /configs mode=direct bypasses rules, then restore mode=rule"
curl -fsS --max-time 5 -X PATCH -H "Authorization: Bearer $API_SECRET" \
    -H "Content-Type: application/json" -d '{"mode":"direct"}' \
    "http://127.0.0.1:$API_PORT/configs" >/dev/null
curl -fsS --max-time 5 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/configs" | grep -q '"mode":"direct"' || fail "mode did not switch to direct"
curl -fsS --max-time 5 -X PATCH -H "Authorization: Bearer $API_SECRET" \
    -H "Content-Type: application/json" -d '{"mode":"rule"}' \
    "http://127.0.0.1:$API_PORT/configs" >/dev/null

echo "smoke: CONNECT tunnel"
got=$(curl -sS --max-time 8 -p -x "http://127.0.0.1:$PROXY_PORT" "http://127.0.0.1:$HTTP_PORT/index.html")
[ "$got" = "hello-vein" ] || fail "CONNECT tunnel returned '$got'"

echo "smoke: SOCKS5"
got=$(curl -sS --max-time 8 --socks5-hostname "127.0.0.1:$PROXY_PORT" "http://127.0.0.1:$HTTP_PORT/index.html")
[ "$got" = "hello-vein" ] || fail "SOCKS5 returned '$got'"

echo "smoke: DNS hosts (A + AAAA) and Fake-IP"
python3 - "$DNS_PORT" <<'PY'
import socket, struct, sys
port = int(sys.argv[1])
def query(name, qtype, qid):
    q = struct.pack('>HHHHHH', qid, 0x0100, 1, 0, 0, 0)
    for label in name.encode().split(b'.'):
        q += bytes([len(label)]) + label
    q += struct.pack('>BHH', 0, qtype, 1)
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(3)
    s.sendto(q, ('127.0.0.1', port))
    r, _ = s.recvfrom(2048)
    s.close()
    return r

# Static A host
r = query('example.com', 1, 0x4a4a)
assert r[:2] == b'JJ', 'id mismatch'
assert r[-4:] == bytes([203, 0, 113, 7]), 'A host mismatch'

# Static AAAA host
r6 = query('v6.lan', 28, 0x4b4b)
assert r6[:2] == b'KK', 'v6 id mismatch'
assert r6[-16:] == socket.inet_pton(socket.AF_INET6, '2001:db8::1'), 'AAAA host mismatch'

# Fake-IP allocation
rf = query('fake.example.org', 1, 0x4c4c)
assert rf[:2] == b'LL', 'fake id mismatch'
assert rf[-4:-1] == bytes([198, 18, 0]), f'expected 198.18.0.x, got {list(rf[-4:])}'
PY

echo "smoke: DNS cache flush"
curl -fsS --max-time 5 -X POST -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/cache/dns/flush" >/dev/null

echo "smoke: 1 MiB transfer"
curl -sS --max-time 20 -x "http://127.0.0.1:$PROXY_PORT" "http://127.0.0.1:$HTTP_PORT/big.bin" -o "$TMP/big.out"
cmp "$TMP/www/big.bin" "$TMP/big.out" || fail "large transfer was corrupted"

echo "smoke: stats endpoint"
curl -fsS --max-time 5 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/stats" | grep -q '"accepted"' || fail "stats endpoint did not answer"

echo "smoke: active delay probing (/proxies/:name/delay)"
curl -fsS --max-time 5 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/proxies/direct/delay?timeout=2000" | grep -q '"delay":1' || fail "/proxies/direct/delay failed"
curl -fsS --max-time 5 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/proxies/local-http/delay?timeout=2000" | grep -q '"delay":' || fail "/proxies/local-http/delay failed"

echo "smoke: SOCKS5 UDP ASSOCIATE end-to-end echo"
python3 - "$PROXY_PORT" <<'PY'
import socket, struct, sys, threading

proxy_port = int(sys.argv[1])

# Start a local UDP echo server
echo_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
echo_sock.bind(('127.0.0.1', 0))
echo_port = echo_sock.getsockname()[1]
echo_sock.settimeout(3)

def echo_once():
    data, addr = echo_sock.recvfrom(2048)
    echo_sock.sendto(b'echo:' + data, addr)

t = threading.Thread(target=echo_once, daemon=True)
t.start()

# SOCKS5 TCP control connection: greeting + UDP ASSOCIATE (CMD=3)
tcp = socket.create_connection(('127.0.0.1', proxy_port), timeout=3)
tcp.sendall(b'\x05\x01\x00')
assert tcp.recv(2) == b'\x05\x00'
tcp.sendall(b'\x05\x03\x00\x01\x00\x00\x00\x00\x00\x00')
rep = tcp.recv(10)
assert len(rep) == 10 and rep[0] == 5 and rep[1] == 0 and rep[3] == 1, f'bad rep {rep}'
udp_host = socket.inet_ntoa(rep[4:8])
udp_port = struct.unpack('>H', rep[8:10])[0]
assert udp_port > 0

# Send SOCKS5 UDP datagram through relay to echo server
udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
udp.settimeout(3)
hdr = b'\x00\x00\x00\x01' + socket.inet_aton('127.0.0.1') + struct.pack('>H', echo_port)
udp.sendto(hdr + b'hello-udp', (udp_host, udp_port))
resp, _ = udp.recvfrom(2048)
assert resp[:4] == b'\x00\x00\x00\x01', f'bad udp header {resp[:4]}'
assert resp[10:] == b'echo:hello-udp', f'unexpected payload {resp[10:]}'
udp.close()
tcp.close()
echo_sock.close()
PY

echo "smoke: UDP to an outbound without UDP support is dropped"
curl -fsS --max-time 5 -X PUT -H "Authorization: Bearer $API_SECRET" \
    -H "Content-Type: application/json" -d '{"name":"local-http"}' \
    "http://127.0.0.1:$API_PORT/proxies/Select" >/dev/null
python3 - "$PROXY_PORT" <<'PY'
import socket, struct, sys, threading

proxy_port = int(sys.argv[1])
echo_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
echo_sock.bind(('127.0.0.1', 0))
echo_port = echo_sock.getsockname()[1]
echo_sock.settimeout(2)

def echo_once():
    data, addr = echo_sock.recvfrom(2048)
    echo_sock.sendto(b'echo:' + data, addr)

threading.Thread(target=echo_once, daemon=True).start()

tcp = socket.create_connection(('127.0.0.1', proxy_port), timeout=3)
tcp.sendall(b'\x05\x01\x00')
assert tcp.recv(2) == b'\x05\x00'
tcp.sendall(b'\x05\x03\x00\x01\x00\x00\x00\x00\x00\x00')
rep = tcp.recv(10)
udp_host = socket.inet_ntoa(rep[4:8])
udp_port = struct.unpack('>H', rep[8:10])[0]
udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
udp.settimeout(0.5)
hdr = b'\x00\x00\x00\x01' + socket.inet_aton('127.0.0.1') + struct.pack('>H', echo_port)
udp.sendto(hdr + b'must-not-leak', (udp_host, udp_port))
try:
    udp.recvfrom(2048)
    raise SystemExit('UDP was forwarded despite an unsupported outbound')
except socket.timeout:
    pass
udp.close()
tcp.close()
echo_sock.close()
PY
curl -fsS --max-time 5 -X PUT -H "Authorization: Bearer $API_SECRET" \
    -H "Content-Type: application/json" -d '{"name":"direct"}' \
    "http://127.0.0.1:$API_PORT/proxies/Select" >/dev/null

echo "smoke: TUI dump"
"$ROOT/vein" --tui-dump "127.0.0.1:$API_PORT" "$API_SECRET" 1 | grep -q 'Select' || fail "TUI dump did not show Select"

echo "smoke: dashboard endpoints (/group, /providers/rules, /traffic, /memory)"
curl -fsS --max-time 5 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/group" | grep -q '"Select"' || fail "/group failed"
curl -fsS --max-time 5 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/providers/rules" | grep -q '"blocked"' || fail "/providers/rules failed"
curl -fsS --max-time 5 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/traffic" | grep -q '"up":' || fail "/traffic failed"
curl -fsS --max-time 5 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/memory" | grep -q '"inuse":' || fail "/memory failed"

echo "smoke: RFC 6455 WebSocket /traffic and /connections (?token= auth)"
python3 - "$API_PORT" "$API_SECRET" <<'PY'
import base64, hashlib, json, os, socket, struct, sys

port = int(sys.argv[1])
token = sys.argv[2]
GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise RuntimeError("unexpected EOF")
        buf += chunk
    return buf

def recv_frame(sock):
    hdr = recv_exact(sock, 2)
    opcode = hdr[0] & 0x0f
    length = hdr[1] & 0x7f
    if length == 126:
        length = struct.unpack(">H", recv_exact(sock, 2))[0]
    elif length == 127:
        length = struct.unpack(">Q", recv_exact(sock, 8))[0]
    return opcode, recv_exact(sock, length)

def send_masked(sock, opcode, payload):
    mask = os.urandom(4)
    hdr = bytes([0x80 | opcode, 0x80 | len(payload)]) + mask
    masked = bytes(payload[i] ^ mask[i & 3] for i in range(len(payload)))
    sock.sendall(hdr + masked)

def check_ws(path, expect_key):
    s = socket.create_connection(("127.0.0.1", port), timeout=3)
    key = base64.b64encode(os.urandom(16))
    req = (
        f"GET {path}?token={token} HTTP/1.1\r\n"
        f"Host: 127.0.0.1:{port}\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key.decode()}\r\n"
        "Sec-WebSocket-Version: 13\r\n\r\n"
    ).encode()
    s.sendall(req)
    resp = b""
    while b"\r\n\r\n" not in resp:
        resp += s.recv(1024)
    head = resp.split(b"\r\n\r\n", 1)[0].decode()
    assert head.startswith("HTTP/1.1 101"), f"bad ws upgrade: {head}"
    want_accept = base64.b64encode(hashlib.sha1(key + GUID).digest()).decode()
    assert f"Sec-WebSocket-Accept: {want_accept}" in head, "bad accept key"

    # Initial JSON text frame
    op, body = recv_frame(s)
    assert op == 1, f"expected text frame, got {op}"
    obj = json.loads(body.decode())
    assert expect_key in obj, f"missing {expect_key} in {obj}"

    # Masked Ping -> Pong
    send_masked(s, 0x9, b"ping!")
    op, body = recv_frame(s)
    assert op == 0xA and body == b"ping!", f"expected pong, got op={op} body={body}"

    # Close cleanly
    send_masked(s, 0x8, b"")
    s.close()

check_ws("/traffic", "up")
check_ws("/connections", "connections")
PY

echo "smoke: TCP DNS (RFC 1035) hosts A/AAAA and Fake-IP"
python3 - "$DNS_PORT" <<'PY'
import socket, struct, sys

dns_port = int(sys.argv[1])

def make_query(qid, name, qtype):
    labels = b"".join(bytes([len(p)]) + p.encode() for p in name.split(".")) + b"\x00"
    return struct.pack(">HHHHHH", qid, 0x0100, 1, 0, 0, 0) + labels + struct.pack(">HH", qtype, 1)

def tcp_query(name, qtype):
    q = make_query(0x4242, name, qtype)
    s = socket.create_connection(("127.0.0.1", dns_port), timeout=3)
    s.sendall(struct.pack(">H", len(q)) + q)
    hdr = b""
    while len(hdr) < 2:
        hdr += s.recv(2 - len(hdr))
    rlen = struct.unpack(">H", hdr)[0]
    resp = b""
    while len(resp) < rlen:
        resp += s.recv(rlen - len(resp))
    s.close()
    return resp

ra = tcp_query("example.com", 1)
assert ra[:2] == b"\x42\x42" and ra[-4:] == socket.inet_aton("203.0.113.7"), f"bad TCP A: {ra!r}"
raaaa = tcp_query("v6.lan", 28)
assert raaaa[:2] == b"\x42\x42" and raaaa[-16:] == socket.inet_pton(socket.AF_INET6, "2001:db8::1"), f"bad TCP AAAA: {raaaa!r}"
rfake = tcp_query("tcpfake.test", 1)
assert rfake[:2] == b"\x42\x42" and rfake[-4:-2] == b"\xc6\x12", f"bad TCP Fake-IP: {rfake!r}"
PY

echo "smoke: live hot-reload via PUT /configs"
cat > "$TMP/reload.json" <<EOF
{
  "mode": "direct",
  "log_level": "debug",
  "api": "127.0.0.1:$API_PORT",
  "api_secret": "$API_SECRET",
  "inbounds": [
    { "name": "smoke", "kind": "mixed", "listen": "127.0.0.1", "port": $PROXY_PORT }
  ],
  "outbounds": [
    { "name": "local-http", "kind": "http", "server": "127.0.0.1", "port": $HTTP_PORT }
  ],
  "proxy_groups": [
    { "name": "Select", "kind": "select", "proxies": ["reject", "direct", "local-http"] }
  ],
  "rules": [
    { "kind": "match", "value": "", "outbound": "Select" }
  ]
}
EOF
reload_code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 -X PUT \
    -H "Authorization: Bearer $API_SECRET" -H "Content-Type: application/json" \
    -d "{\"path\":\"$TMP/reload.json\"}" "http://127.0.0.1:$API_PORT/configs")
[ "$reload_code" = "204" ] || fail "PUT /configs expected 204, got $reload_code"
curl -fsS --max-time 5 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/configs" | grep -q '"mode":"direct"' || fail "hot-reload did not update mode"

echo "smoke: VLESS v0 outbound end-to-end relay"
VLESS_PORT=$((PROXY_PORT + 20))
YAML_PROXY_PORT=$((PROXY_PORT + 10))
YAML_API_PORT=$((API_PORT + 10))
python3 - "$VLESS_PORT" "$YAML_PROXY_PORT" "$YAML_API_PORT" "$TMP" "$ROOT/vein" <<'PY'
import os, socket, struct, subprocess, sys, threading, time, uuid, urllib.request

vless_port = int(sys.argv[1])
proxy_port = int(sys.argv[2])
api_port = int(sys.argv[3])
tmp = sys.argv[4]
vein_bin = sys.argv[5]
test_uuid = "550e8400-e29b-41d4-a716-446655440000"
uuid_bytes = uuid.UUID(test_uuid).bytes

def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        c = sock.recv(n - len(buf))
        if not c:
            raise RuntimeError("EOF")
        buf += c
    return buf

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", vless_port))
srv.listen(4)
srv.settimeout(5)
errors = []

def handle_vless():
    try:
        while True:
            conn, _ = srv.accept()
            conn.settimeout(5)
            ver = conn.recv(1)
            if not ver:
                # Skip empty TCP connect healthcheck probe from ProbeManager
                conn.close()
                continue
            got_uuid = recv_exact(conn, 16)
            addons_len = recv_exact(conn, 1)[0]
            if addons_len:
                recv_exact(conn, addons_len)
            cmd = recv_exact(conn, 1)
            port = struct.unpack(">H", recv_exact(conn, 2))[0]
            atyp = recv_exact(conn, 1)[0]
            if atyp == 1:
                addr = socket.inet_ntoa(recv_exact(conn, 4))
            elif atyp == 2:
                n = recv_exact(conn, 1)[0]
                addr = recv_exact(conn, n).decode()
            else:
                addr = socket.inet_ntop(socket.AF_INET6, recv_exact(conn, 16))
            assert ver == b"\x00", f"bad ver {ver}"
            assert got_uuid == uuid_bytes, "uuid mismatch"
            assert cmd == b"\x01", f"bad cmd {cmd}"
            assert port == 8080 and addr == "vless.test", f"bad dest {addr}:{port}"
            # Reply with 2-byte addon header to test fragmented/addon stripping
            conn.sendall(b"\x00\x02\xaa\xbbHTTP/1.1 200 OK\r\nContent-Length: 8\r\nConnection: close\r\n\r\nvless-ok")
            # Drain remaining request bytes before closing to avoid sending TCP RST
            try:
                conn.shutdown(socket.SHUT_WR)
                conn.settimeout(0.5)
                while conn.recv(4096):
                    pass
            except Exception:
                pass
            conn.close()
            break
    except Exception as e:
        errors.append(str(e))
    finally:
        srv.close()

t = threading.Thread(target=handle_vless, daemon=True)
t.start()

cfg_path = os.path.join(tmp, "vless.yaml")
with open(cfg_path, "w") as f:
    f.write(f"""mixed-port: {proxy_port}
mode: rule
external-controller: 127.0.0.1:{api_port}
secret: yaml-secret
proxies:
  - name: ss2022
    type: ss
    server: 127.0.0.1
    port: 8388
    cipher: 2022-blake3-aes-256-gcm
    password: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
  - name: vless-local
    type: vless
    server: 127.0.0.1
    port: {vless_port}
    uuid: "{test_uuid}"
proxy-groups:
  - name: Proxy
    type: select
    proxies: [vless-local, ss2022, DIRECT]
rules:
  - MATCH,Proxy
""")

proc = subprocess.Popen([vein_bin, cfg_path], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
try:
    ready = False
    for _ in range(40):
        try:
            req = urllib.request.Request(
                f"http://127.0.0.1:{api_port}/proxies",
                headers={"Authorization": "Bearer yaml-secret"},
            )
            with urllib.request.urlopen(req, timeout=1) as r:
                data = r.read().decode()
                if '"ss2022"' in data and '"vless-local"' in data:
                    ready = True
                    break
        except Exception:
            time.sleep(0.1)
    assert ready, "YAML+VLESS instance did not become ready"

    # Send plain HTTP request through SOCKS5/HTTP mixed proxy to vless.test:8080
    c = socket.create_connection(("127.0.0.1", proxy_port), timeout=5)
    c.sendall(b"GET http://vless.test:8080/ HTTP/1.1\r\nHost: vless.test:8080\r\nConnection: close\r\n\r\n")
    out = b""
    while True:
        chunk = c.recv(1024)
        if not chunk:
            break
        out += chunk
    c.close()
    t.join(timeout=3)
    assert not errors, f"vless mock errors: {errors}"
    assert b"vless-ok" in out, f"unexpected vless response: {out!r}"
finally:
    proc.terminate()
    try:
        proc.wait(timeout=2)
    except Exception:
        proc.kill()
PY

echo "smoke: REST & WebSocket /logs streaming"
curl -fsS --max-time 5 -H "Authorization: Bearer $API_SECRET" "http://127.0.0.1:$API_PORT/logs" | grep -q '"logs":\[' || fail "/logs REST failed"
python3 - "$API_PORT" "$API_SECRET" "$PROXY_PORT" "$HTTP_PORT" <<'PY'
import base64, json, os, socket, struct, sys

api_port = int(sys.argv[1])
token = sys.argv[2]
proxy_port = int(sys.argv[3])
http_port = int(sys.argv[4])

def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        c = sock.recv(n - len(buf))
        if not c:
            raise RuntimeError("EOF")
        buf += c
    return buf

ws = socket.create_connection(("127.0.0.1", api_port), timeout=3)
key = base64.b64encode(os.urandom(16)).decode()
ws.sendall((
    f"GET /logs?level=info&token={token} HTTP/1.1\r\n"
    f"Host: 127.0.0.1:{api_port}\r\n"
    "Upgrade: websocket\r\nConnection: Upgrade\r\n"
    f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
).encode())
resp = b""
while b"\r\n\r\n" not in resp:
    resp += ws.recv(1024)
assert resp.startswith(b"HTTP/1.1 101"), f"bad /logs ws upgrade: {resp!r}"

# Trigger a TCP request through vein to emit a routing log line
c = socket.create_connection(("127.0.0.1", proxy_port), timeout=3)
c.sendall(f"GET http://127.0.0.1:{http_port}/index.html HTTP/1.1\r\nHost: 127.0.0.1:{http_port}\r\nConnection: close\r\n\r\n".encode())
c.recv(1024)
c.close()

# Read WS text frame containing the routing log
hdr = recv_exact(ws, 2)
length = hdr[1] & 0x7f
if length == 126:
    length = struct.unpack(">H", recv_exact(ws, 2))[0]
payload = recv_exact(ws, length).decode()
obj = json.loads(payload)
assert obj["type"] == "info" and "[TCP]" in obj["payload"], f"unexpected log frame: {obj}"
ws.close()
PY

echo "smoke: VLESS-over-WebSocket (network: ws, ws-opts) + end-to-end HTTP delay probe"
WS_VLESS_PORT=$((PROXY_PORT + 30))
WS_PROXY_PORT=$((PROXY_PORT + 31))
WS_API_PORT=$((API_PORT + 32))
python3 - "$WS_VLESS_PORT" "$WS_PROXY_PORT" "$WS_API_PORT" "$HTTP_PORT" "$TMP" "$ROOT/vein" <<'PY'
import base64, hashlib, os, socket, struct, subprocess, sys, threading, time, uuid, urllib.request

ws_port = int(sys.argv[1])
proxy_port = int(sys.argv[2])
api_port = int(sys.argv[3])
http_port = int(sys.argv[4])
tmp = sys.argv[5]
vein_bin = sys.argv[6]
GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
test_uuid = "550e8400-e29b-41d4-a716-446655440000"
uuid_bytes = uuid.UUID(test_uuid).bytes

def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        c = sock.recv(n - len(buf))
        if not c:
            raise RuntimeError("EOF")
        buf += c
    return buf

def recv_ws_frame(sock):
    hdr = recv_exact(sock, 2)
    masked = (hdr[1] & 0x80) != 0
    length = hdr[1] & 0x7f
    if length == 126:
        length = struct.unpack(">H", recv_exact(sock, 2))[0]
    elif length == 127:
        length = struct.unpack(">Q", recv_exact(sock, 8))[0]
    mask = recv_exact(sock, 4) if masked else b""
    data = recv_exact(sock, length)
    if masked:
        data = bytes(data[i] ^ mask[i & 3] for i in range(length))
    return hdr[0] & 0x0f, data

def send_ws_binary(sock, payload):
    n = len(payload)
    if n < 126:
        hdr = bytes([0x82, n])
    else:
        hdr = bytes([0x82, 126]) + struct.pack(">H", n)
    sock.sendall(hdr + payload)

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", ws_port))
srv.listen(8)
srv.settimeout(5)
handled = {"count": 0}
errors = []

def serve():
    try:
        while handled["count"] < 2:
            conn, _ = srv.accept()
            conn.settimeout(5)
            head = b""
            while b"\r\n\r\n" not in head:
                chunk = conn.recv(1024)
                if not chunk:
                    break
                head += chunk
            if not head:
                # Skip TCP connect probe
                conn.close()
                continue
            head_str = head.decode()
            assert head_str.startswith("GET /ws-tunnel HTTP/1.1\r\n"), f"bad ws path: {head_str}"
            assert "Host: ws.vless.test" in head_str, f"bad ws host: {head_str}"
            ws_key = ""
            for line in head_str.split("\r\n"):
                if line.lower().startswith("sec-websocket-key:"):
                    ws_key = line.split(":", 1)[1].strip()
            accept = base64.b64encode(hashlib.sha1(ws_key.encode() + GUID).digest()).decode()
            conn.sendall(
                f"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n".encode()
            )
            op, data = recv_ws_frame(conn)
            assert op == 2 and data[0] == 0 and data[1:17] == uuid_bytes, f"bad vless ws frame: op={op}"
            # Send VLESS v0 response header + HTTP 200 OK inside WS binary frame
            send_ws_binary(conn, b"\x00\x00HTTP/1.1 200 OK\r\nContent-Length: 9\r\nConnection: close\r\n\r\nwsvlessok")
            try:
                conn.shutdown(socket.SHUT_WR)
                conn.settimeout(0.3)
                while conn.recv(4096):
                    pass
            except Exception:
                pass
            conn.close()
            handled["count"] += 1
    except Exception as e:
        errors.append(str(e))
    finally:
        srv.close()

t = threading.Thread(target=serve, daemon=True)
t.start()

cfg_path = os.path.join(tmp, "vless-ws.yaml")
with open(cfg_path, "w") as f:
    f.write(f"""mixed-port: {proxy_port}
mode: rule
external-controller: 127.0.0.1:{api_port}
secret: ws-secret
proxies:
  - name: vless-ws
    type: vless
    server: 127.0.0.1
    port: {ws_port}
    uuid: "{test_uuid}"
    network: ws
    ws-opts:
      path: /ws-tunnel
      headers:
        Host: ws.vless.test
proxy-groups:
  - name: Proxy
    type: select
    proxies: [vless-ws, DIRECT]
rules:
  - MATCH,Proxy
""")

proc = subprocess.Popen([vein_bin, cfg_path], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
try:
    ready = False
    for _ in range(40):
        try:
            req = urllib.request.Request(
                f"http://127.0.0.1:{api_port}/proxies",
                headers={"Authorization": "Bearer ws-secret"},
            )
            with urllib.request.urlopen(req, timeout=1) as r:
                if '"vless-ws"' in r.read().decode():
                    ready = True
                    break
        except Exception:
            time.sleep(0.1)
    assert ready, "vless-ws instance did not become ready"

    # 1. Data-plane relay through VLESS-over-WebSocket
    c = socket.create_connection(("127.0.0.1", proxy_port), timeout=5)
    c.sendall(b"GET http://ws.target.test:8080/ HTTP/1.1\r\nHost: ws.target.test:8080\r\nConnection: close\r\n\r\n")
    out = b""
    while True:
        chunk = c.recv(1024)
        if not chunk:
            break
        out += chunk
    c.close()
    assert b"wsvlessok" in out, f"unexpected vless-ws response: {out!r}"

    # 2. End-to-end HTTP url-test delay probe through VLESS-over-WebSocket
    req = urllib.request.Request(
        f"http://127.0.0.1:{api_port}/proxies/vless-ws/delay?url=http://127.0.0.1:{http_port}/index.html&timeout=3000",
        headers={"Authorization": "Bearer ws-secret"},
    )
    with urllib.request.urlopen(req, timeout=4) as r:
        body = r.read().decode()
        assert '"delay":' in body, f"unexpected delay response: {body}"

    # Verify history array populated in /proxies
    req2 = urllib.request.Request(
        f"http://127.0.0.1:{api_port}/proxies/vless-ws",
        headers={"Authorization": "Bearer ws-secret"},
    )
    with urllib.request.urlopen(req2, timeout=2) as r:
        pinfo = r.read().decode()
        assert '"time":' in pinfo and '"delay":' in pinfo, f"missing rich history: {pinfo}"

    t.join(timeout=3)
    assert not errors, f"vless-ws mock errors: {errors}"
finally:
    proc.terminate()
    try:
        proc.wait(timeout=2)
    except Exception:
        proc.kill()
PY

echo "smoke: POSIX signals (SIGHUP reload + SIGTERM graceful exit)"
SIG_PROXY_PORT=$((PROXY_PORT + 40))
SIG_API_PORT=$((API_PORT + 41))
cat > "$TMP/sig.json" <<EOF
{
  "mode": "rule",
  "api": "127.0.0.1:$SIG_API_PORT",
  "api_secret": "sig-secret",
  "inbounds": [
    { "name": "sig", "kind": "mixed", "listen": "127.0.0.1", "port": $SIG_PROXY_PORT }
  ],
  "rules": [
    { "kind": "match", "value": "", "outbound": "direct" }
  ]
}
EOF
"$ROOT/vein" "$TMP/sig.json" >"$TMP/sig.log" 2>&1 &
SIG_PID=$!
sig_ready=0
i=0
while [ "$i" -lt 40 ]; do
    if curl -fsS --max-time 1 -H "Authorization: Bearer sig-secret" "http://127.0.0.1:$SIG_API_PORT/configs" 2>/dev/null | grep -q '"mode":"rule"'; then
        sig_ready=1
        break
    fi
    i=$((i + 1))
    sleep 0.1
done
[ "$sig_ready" -eq 1 ] || fail "signal test instance did not become ready"

# Rewrite config with mode=direct and send SIGHUP
sed -i 's/"mode": "rule"/"mode": "direct"/' "$TMP/sig.json"
kill -HUP "$SIG_PID"
reloaded=0
i=0
while [ "$i" -lt 30 ]; do
    if curl -fsS --max-time 1 -H "Authorization: Bearer sig-secret" "http://127.0.0.1:$SIG_API_PORT/configs" 2>/dev/null | grep -q '"mode":"direct"'; then
        reloaded=1
        break
    fi
    i=$((i + 1))
    sleep 0.1
done
[ "$reloaded" -eq 1 ] || { kill "$SIG_PID" 2>/dev/null || true; fail "SIGHUP did not reload config"; }

# Send SIGTERM and assert clean exit status 0
kill -TERM "$SIG_PID"
wait "$SIG_PID" || fail "SIGTERM did not exit cleanly with status 0"

echo "smoke: ok"
