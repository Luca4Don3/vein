# Vein

> **Test Project Notice:** This is a **test project** built to evaluate and experiment with the [Blood programming language](https://github.com/anomalyco/blood) (a Blood-language testbed, not a production-ready proxy).
> 本项目是一个用于测试和验证 [Blood 编程语言](https://github.com/anomalyco/blood) 的实验性测试项目。

Licensed under the [GNU Affero General Public License v3.0 or later](LICENSE) (AGPL-3.0-or-later).

Vein is a traffic splitting engine written in [Blood](https://github.com/anomalyco/blood).
It runs one non-blocking event loop, accepts HTTP/SOCKS5/transparent connections,
matches them against ordered routing rules, and forwards each flow to `direct`,
`reject`, or an upstream SOCKS5/HTTP proxy. A small UDP DNS resolver with split
upstreams is built in, so domain routing works without leaking every lookup to
the same resolver.

Status: pre-alpha, built and exercised with Blood `0.0.25` on Linux (x86-64 / arm64).
Blood itself is pre-alpha; treat Vein as an engineering prototype, not a
hardened production proxy. Crypto and TLS in Blood are explicitly unaudited.
Vein does not terminate TLS and does not use Blood's TLS stack: HTTPS is passed
through as opaque bytes.

## What works today

- **Inbounds**
  - `mixed`: detects SOCKS5 or HTTP on the first byte.
  - HTTP proxy: `CONNECT` tunnels and plain `http://` absolute-form forwarding
    (headers are rewritten to origin form; `Proxy-*` headers are stripped).
  - SOCKS5: `CONNECT` and `UDP ASSOCIATE` (`CMD=3`, with Fake-IP reverse lookup
    and `NETWORK=udp` rule matching) for IPv4, IPv6 and domain targets; optional
    RFC 1929 user/pass authentication.
  - `redirect` / `tproxy`: Linux transparent listeners. `redirect` reads the
    original destination with `SO_ORIGINAL_DST`; `tproxy` creates an
    `IP_TRANSPARENT` listener and reads the original destination with
    `getsockname`. Both require root/CAP_NET_ADMIN and the netfilter setup in
    [docs/vpn-split.md](docs/vpn-split.md).
- **Outbounds**
  - `direct`, `reject`.
  - `socks5` upstream with optional user/pass; domains are passed to
    the proxy instead of being resolved locally.
  - `http` upstream using `CONNECT` with optional Basic authentication.
  - `shadowsocks` (`ss`) AEAD & **Shadowsocks 2022 (BLAKE3)** upstream supporting
    `aes-128-gcm`, `aes-256-gcm`, `chacha20-ietf-poly1305`,
    `2022-blake3-aes-128-gcm`, `2022-blake3-aes-256-gcm`, and
    `2022-blake3-chacha20-poly1305` (plus Shadowsocks AEAD-1 **UDP relay**).
  - `vless` v0 TCP outbound (`uuid`, IPv4/IPv6/domain addressing, and response
    addon header stripping).
  - **RFC 6455 WebSocket client transport** (`network: "ws"`, `ws-opts` path and
    `Host` header) for outbound proxies.
- **Proxy Groups & Routing Modes** (Mihomo-style)
  - `mode`: `rule`, `global`, or `direct` (switchable live via `PATCH /configs`).
  - `select`: manual proxy selector (switchable live via `PUT /proxies/:name`).
  - `fallback`: ordered failover across healthy members.
  - `load-balance`: `round-robin` or `consistent-hashing` across healthy members.
  - `url-test`: lowest-latency selection with configurable `tolerance_ms`.
  - Recursive group resolution with cycle protection and per-connection chain tracking.
- **Rules & Rule Providers** (evaluated top to bottom, first match wins)
  - `domain`, `domain_suffix`, `domain_keyword`, `domain_wildcard` (`*.`, `+.`, `**`, `?`)
  - `ip_cidr` (`ip_cidr6`), `src_ip_cidr`, `geoip` (sorted/merged $O(\log N)$ IPv4 `IpSet` binary search)
  - `dst_port` (`port`) and `src_port` (single port or `lo-hi` range)
  - `in_name`, `in_type`, `network`, `rule_set` (external `domain`, `ipcidr`, `classical` rule-provider files)
  - `match` (catch-all)
- **Sniffing**
  - TLS ClientHello SNI and HTTP `Host` are read for transparent connections.
    Buffered bytes are replayed byte-for-byte, so the destination sees an
    untouched stream.
  - DNS question names are parsed for the resolver and for diagnostics/tests.
- **DNS**
  - UDP **and TCP (RFC 1035)** listeners with static `hosts` (IPv4 A, IPv6 AAAA,
    and wildcard patterns), ordered domain→upstream rules, multi-upstream
    **failover**, real RR min-TTL caching, per-query timeout and `SERVFAIL` on
    upstream failure.
  - **Fake-IP** (`fake_ip`, `fake_ip_range`, `fake_ip_filter`): allocates synthetic
    IPv4 addresses from a configured CIDR (default `198.18.0.1/16`) and reverse-maps
    them back to the original domain before routing and dialing.
- **Operations & Mihomo-compatible REST Controller**
  - JSON **and Mihomo YAML** (`.yaml`/`.yml`) config support with schema validation
    and clear startup errors (see [examples/mihomo.yaml](examples/mihomo.yaml) and
    [examples/mihomo.json](examples/mihomo.json)).
  - Loopback HTTP API with optional Bearer `api_secret` (or `?token=`) and CORS:
    `GET /health`, `GET /stats`, `GET /version`, `GET/PATCH/PUT /configs`
    (live config hot-reload), `GET /proxies`, `GET/PUT /proxies/:name`,
    `GET /proxies/:name/delay`, `GET /group`, `GET /rules`,
    `GET /providers/rules`, `GET/DELETE /connections`, `DELETE /connections/:id`,
    `GET /traffic`, `GET /memory`, `POST /cache/dns/flush`.
  - **RFC 6455 WebSocket streaming API** on `GET /traffic`, `GET /connections`,
    `GET /memory`, and `GET /logs` (real-time structured log stream with
    `?level=`, plus REST `GET /logs`).
  - **POSIX signal handling**: `SIGHUP` live config reload and `SIGINT`/`SIGTERM`
    graceful shutdown via Blood `std.sys.Signals`.
  - Non-blocking active delay probing: fast TCP connect **and** end-to-end HTTP
    `url-test` probes (`GET /proxies/:name/delay?url=...&timeout=...`) through
    any outbound (including SS/VLESS/WS) with timestamped delay history ring.
  - Per-session idle timeout, connect timeout, non-blocking relay, backpressure
    and half-close handling; 1 MiB transfers verified byte-for-byte.

## Quick start

```sh
cd vein
blood test
blood check && blood lint
blood build vein.main -o ./vein
./vein config.example.json
```

The example binds a mixed proxy on `127.0.0.1:7890`, a transparent listener on
`0.0.0.0:7891` (only usable with the netfilter setup), DNS on `127.0.0.1:5354`,
and the API on `127.0.0.1:9090`. Edit the outbounds and rules before using it.

Try the HTTP and SOCKS5 paths without any upstream:

```sh
# plain HTTP through the HTTP proxy path
curl -x http://127.0.0.1:7890 http://example.com/

# HTTPS is tunneled with CONNECT; Vein never decrypts it
curl -x http://127.0.0.1:7890 https://example.com/

# SOCKS5, including remote DNS
curl --socks5-hostname 127.0.0.1:7890 https://example.com/

curl http://127.0.0.1:9090/stats
```

## Configuration

See [config.example.json](config.example.json) for a complete file. Only
`inbounds` is mandatory; `direct` and `reject` outbounds are synthesized when
they are absent.

```json
{
  "api": "127.0.0.1:9090",
  "inbounds": [
    { "name": "mixed", "kind": "mixed", "listen": "127.0.0.1", "port": 7890 },
    { "name": "auth",  "kind": "mixed", "listen": "127.0.0.1", "port": 7892,
      "username": "alice", "pass": "change-me" },
    { "name": "transparent", "kind": "redirect", "listen": "0.0.0.0", "port": 7891 }
  ],
  "outbounds": [
    { "name": "corp", "kind": "socks5", "server": "10.0.0.2", "port": 1080,
      "username": "user", "pass": "change-me" }
  ],
  "geoip": { "cn": "geoip/cn.txt" },
  "rules": [
    { "kind": "domain_suffix", "value": "corp.example.com", "outbound": "corp" },
    { "kind": "domain_suffix", "value": "cn", "outbound": "direct" },
    { "kind": "geoip", "value": "cn", "outbound": "direct" },
    { "kind": "match", "value": "", "outbound": "corp" }
  ],
  "dns": {
    "listen": "127.0.0.1", "port": 5354,
    "servers": ["223.5.5.5:53", "1.1.1.1:53"],
    "rules": [
      { "kind": "domain_suffix", "value": "corp.example.com", "server": "10.0.0.53:53" }
    ],
    "hosts": { "router.lan": "203.0.113.1" },
    "cache": true
  },
  "timeouts": { "connect_ms": 8000, "idle_ms": 300000, "dns_ms": 3000, "buffer_kib": 64 }
}
```

### Inbound fields

| Field | Meaning |
|---|---|
| `name` | Listener name shown in logs and errors. |
| `kind` | `mixed`, `socks5`, `http`, `redirect`, or `tproxy`. |
| `listen` / `port` | Bind address and port. `listen` must be an IP literal. |
| `username` / `pass` | Optional credentials. Non-empty `username` enables SOCKS5 RFC 1929 and HTTP `407` Basic auth. |

### Outbound fields

| Field | Meaning |
|---|---|
| `name` | Unique name used by rules. `direct` and `reject` are added automatically. |
| `kind` | `direct`, `reject`, `socks5`, or `http`. |
| `server` / `port` | Upstream proxy address for `socks5`/`http`. Must be an IP literal. |
| `username` / `pass` | Optional upstream SOCKS5 or HTTP Basic auth. |

### Rule semantics

Rules are ordered; the first match selects the outbound. Domain values are
lower-cased at load time. Destination names are only available when the client
supplied a domain (SOCKS5 domain / HTTP authority) or when transparent traffic
was sniffed. Vein deliberately does **not** resolve a domain just to evaluate
IP rules: that would leak DNS and change routing after the fact. Use a domain
rule for domains, and an IP rule/GEOIP for numerically addressed traffic. The
`no_resolve` flag is accepted for config compatibility and is currently a
documented no-op because resolution-before-routing never happens.

| Rule | Matches |
|---|---|
| `domain` | Exact host name. |
| `domain_suffix` | Host equal to the suffix or a dot-boundary subdomain (`example.com` matches `a.example.com`, not `notexample.com`). |
| `domain_keyword` | Substring of the host. |
| `ip_cidr` | Destination IP inside the CIDR. No match when the destination is an unresolved domain. |
| `src_ip_cidr` | Client peer IP (works for IPv4 and IPv6 peers). |
| `geoip` | Destination IP in a named table loaded from `geoip`. |
| `dst_port` | Destination TCP port (also accepts `port`). |
| `match` | Always matches; normally the last rule. |

`geoip` values name entries in the top-level `geoip` map. Each file is a list
of CIDRs, one per line; `#` comments and blank lines are ignored. The files are
loaded at startup, so a reload means restart. The bundled `geoip/cn.txt` is a
placeholder; supply a real list for production-like use.

### DNS fields

| Field | Meaning |
|---|---|
| `listen` / `port` | UDP bind address. `port: 0` disables the resolver. |
| `servers` | Default upstreams in `ip:port` form; the first is the fallback. |
| `rules` | Ordered `domain`/`domain_suffix`/`domain_keyword` → `server` mapping. |
| `hosts` | Static A records (`name` → IPv4 literal). |
| `cache` | Cache successful upstream answers for 60 seconds. |

Queries are rebuilt (transaction id, one question, RD) before forwarding, and
the response id is restored before it is sent back. Unknown transports outside
A/AAAA are forwarded unchanged. TCP DNS and DNS-over-TLS/HTTPS are not
implemented; point system resolvers at the UDP listener only.

## Architecture

```text
main.blood              CLI, config/geoip loading, poll setup, run
src/config.blood        JSON/YAML schema, defaults, validation, external tables
src/yaml.blood          Mihomo-compatible YAML config parser
src/engine.blood        listener setup, event loop, accept, sessions, stats
src/engine_events.blood client/upstream state machine, WS/API, timeouts
src/engine_proto.blood  handshake driving, routing, dial, upstream protocols
src/api.blood           Mihomo-compatible REST/WS controller & hot-reload
src/ws.blood            RFC 6455 WebSocket server/client handshake and framing
src/logger.blood        bounded ring-buffer logger backing stderr and /logs
src/groups.blood        proxy groups (select/fallback/load-balance/url-test)
src/probe.blood         non-blocking active TCP delay prober
src/ss.blood            Shadowsocks AEAD & Shadowsocks 2022 (BLAKE3) codec
src/vless.blood         VLESS v0 TCP request encoder and response stripper
src/rules.blood         CIDR/IpSet binary search, rule compilation and matching
src/socks5.blood        SOCKS5 server/client codec, auth and UDP packet codec
src/udp_relay.blood     SOCKS5 UDP ASSOCIATE relay with Fake-IP reverse lookup
src/http.blood          proxy request parsing, CONNECT/Forward rewrite, auth
src/sniff.blood         TLS SNI, HTTP Host, DNS question name
src/dns_wire.blood      DNS message parse/build/AAAA/cache-id helpers
src/dns_server.blood    UDP split resolver, Fake-IP pool, cache, timeout
src/transparent.blood   original destination, peer address, IP_TRANSPARENT
src/net_io.blood        non-blocking read/write/flush/watch helpers
src/route.blood         outbound/kind/destination types
```

The data path is one thread with one `std.sys.Poll` queue. Each accepted
connection owns two non-blocking sockets (client and upstream), a handshake
buffer, and two relay buffers with backpressure: one client→upstream, one
upstream→client. A session
is removed from the map while an event handler runs and reinserted afterwards,
which keeps mutation simple under Blood's ownership rules. Listener and DNS
tokens live in separate high-bit ranges from session tokens.

Buffers are allocated on demand. `inbuf` is the only one created at accept
(4 KiB, enough for the common SOCKS/HTTP head); `hs_in`, `pending`, `to_up`,
`to_client` and `head_out` start empty and grow to the bytes actually moved.
Handshake reads use 4 KiB steps and relay reads 8 KiB, so a fresh session does
not jump straight to the 16 KiB read maximum. When a session enters relay the
buffers only the handshake and sniff phases used (`inbuf`, `hs_in`, `pending`,
`head_out`) are dropped, so an idle long-lived connection keeps only the relay
buffers it has filled: nothing before its first byte, 8 KiB per direction
after it. `buffer_kib` still bounds the relay backlog (default 64 KiB).

### Lifecycle

```text
accept -> SOCKS greeting/auth or HTTP request -> route -> connect
       -> SOCKS5/HTTP upstream handshake (if any) -> relay
       -> EOF/half-close -> drain -> close
```

`ClientHello`/`Host` sniffing only delays routing when the input is a
transparent session; after 200 ms without a match the engine routes on the
original destination IP so a non-TLS flow is never held forever.

## VPN split

See [docs/vpn-split.md](docs/vpn-split.md) for a complete nftables + policy
routing recipe. The short version:

1. Run Vein with a `redirect` (or `tproxy`) listener.
2. Put only the CIDRs you want to proxy into an nftables set.
3. `redirect`/`tproxy` matching TCP to that listener; keep the rest untouched.
4. Optionally redirect UDP/53 to Vein's DNS listener and hand clients the
   split resolver.

For a WireGuard/OpenVPN gateway, use the same split set on the tunnel's
`AllowedIPs`/route push, and point the tunnel's DNS at Vein. Vein is not a
WireGuard implementation; it is the policy engine behind the tunnel.

## Building and testing

Requires the Blood toolchain (0.0.24 here) and Clang 16+.

```sh
blood test                       # unit tests for codecs, rules, DNS, config
blood check                      # type/ownership/effects
blood lint --dead                # optional dead-code pass
blood build vein.main -o ./vein
sh scripts/smoke.sh              # end-to-end loopback smoke test
```

`scripts/smoke.sh` starts a loopback HTTP server and an engine from this
directory, then checks HTTP, CONNECT, SOCKS5, DNS and stats. It needs `curl`,
`python3`, `cmp`.

## Limits and next steps

- No UDP relay except DNS; QUIC through a transparent path falls back to TCP or
  is blocked by the client. SOCKS5 `UDP ASSOCIATE`, TPROXY UDP and a userspace
  TUN/TCP stack are future work.
- Transparent original-destination decoding is IPv4-only. `redirect` is the
  tested mode; `tproxy` is implemented but needs CAP_NET_ADMIN and an IPv4
  policy-routing setup.
- Direct outbound dials resolve names with blocking `std.sys.Dns`, so one slow
  lookup can pause the single event loop. Proxied domains avoid this by
  delegating resolution to the upstream.
- `log_level` is accepted for forward compatibility; current logs are startup
  and error lines only. `/stats` is the intended live view.
- No Shadowsocks, VMess/VLESS, Trojan, WireGuard or Hysteria outbounds yet.
  The outbound interface is intentionally a small enum; adding a protocol means
  adding a handshake and a stream transformer.
- Single-threaded; CPU-bound crypto (when protocols are added) will need a
  worker pool or per-connection tasks.
- No hot reload; restart to apply config/GEOIP changes.
- While Blood is pre-alpha, use this behind a real proxy/tunnel for evaluation,
  not as the only security boundary.

## Security notes

- Bind management/API listeners to loopback. `mixed`/`http` inbounds are open
  proxies unless `username` is set; set it on anything reachable.
- HTTPS is passed through; Vein does not see or validate certificates. Do not
  describe it as TLS interception.
- Config can contain proxy credentials. Keep it `chmod 600` and out of Git if
  it holds real secrets. `config.example.json` contains placeholders only.
- Transparent mode requires root/CAP_NET_ADMIN. Test the rules on a disposable
  VM; a wrong `nft` rule can blackhole traffic or bypass the proxy.

## License

Vein is free software: you can redistribute it and/or modify it under the
terms of the GNU Affero General Public License as published by the Free
Software Foundation, either version 3 of the License, or (at your option)
any later version.

Vein is distributed in the hope that it will be useful, but WITHOUT ANY
WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
FOR A PARTICULAR PURPOSE. See the GNU Affero General Public License for
more details.

You should have received a copy of the GNU Affero General Public License
along with Vein. If not, see <https://www.gnu.org/licenses/>.

Because Vein is a network service, Section 13 of the AGPL applies: if you
run a modified Vein and let users interact with it over a network, you must
offer those users the Corresponding Source of your version.

Source files carry `SPDX-License-Identifier: AGPL-3.0-or-later` headers.
