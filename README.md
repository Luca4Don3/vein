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

Status: pre-alpha, built and exercised with Blood `0.0.24` on Linux x86-64
(the tree also targets later Blood toolchains; the version is pinned by the
installed toolchain).
Blood itself is pre-alpha; treat Vein as an engineering prototype, not a
hardened production proxy. Crypto and TLS in Blood are explicitly unaudited.
The proxy data plane does not terminate inbound TLS: HTTPS through `direct` is
passed through as opaque bytes. Outbound TLS for Trojan and for VLESS with
`tls: true` runs in-process; linear TLS state lives in a Server-level
`std.SlotMap<TlsConn>` rather than inside the `Map<u64, Session>`. TLS URL
health probes and Trojan/VLESS UDP-over-TCP also use the same native TLS state.
Control-plane proxy-provider fetches use the same early, unaudited Blood TLS
stack over HTTPS.

## What works today

- **Inbounds**
  - `mixed`: detects SOCKS5 or HTTP on the first byte.
  - HTTP proxy: `CONNECT` tunnels and plain `http://` absolute-form forwarding
    (headers are rewritten to origin form; `Proxy-*` headers are stripped).
  - SOCKS5: `CONNECT` and `UDP ASSOCIATE` (`CMD=3`, with Fake-IP reverse lookup
    and `NETWORK=udp` rule matching) for IPv4, IPv6 and domain targets; optional
    RFC 1929 user/pass authentication. UDP is relayed by `direct`, upstream
    `socks5` (`UDP ASSOCIATE`), `vless` (TCP & TLS), `trojan` (TLS), Shadowsocks
    AEAD-1, and Shadowsocks 2022 `2022-blake3-chacha20-poly1305`; flows routed
    to an outbound without UDP support are dropped (fail closed), never sent
    directly.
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
    addon header stripping); set `tls: true` to carry it through native TLS.
  - `trojan` TCP outbound (`pass`, optional `sni` and `ca`), carried through the
    native TLS path with certificate verification.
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
  - `domain`, `domain_suffix`, `domain_keyword`, `domain_wildcard` (`*.`, `+.`, `**`, `?`), `domain_regex`
  - `AND` / `OR` / `NOT` with nested parenthesized child rules
  - `ip_cidr` (`ip_cidr6`), `src_ip_cidr`, `geoip` (sorted/merged $O(\log N)$ IPv4 `IpSet` binary search),
    `geosite` (v2fly `geosite.dat` categories: plain/suffix/full/regex domains)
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
  - Upstreams can be plain UDP (`ip:port` or `udp://`), DNS-over-TLS
    (`tls://host[:port]`, default 853), or DNS-over-HTTPS
    (`https://host[:port]/path`, default 443 and `/dns-query`) using HTTP/1.1
    POST with Blood TLS. `dns.ca` supplies a private CA PEM file.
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
    `GET /proxies/:name/delay`, `GET /group`, `GET /group/:name/delay`,
    `GET /rules`,
    `GET /providers/proxies`, `GET /providers/proxies/:name`,
    `GET /providers/proxies/:name/healthcheck`,
    `GET /providers/rules`, `GET /providers/rules/:name`,
    `GET/DELETE /connections` (RFC3339 `start` plus numeric `start_ms`),
    `DELETE /connections/:id`,
    `GET /traffic`, `GET /memory`, `GET /dns/query`, `POST /cache/dns/flush`,
    `POST /cache/fakeip/flush`.
  - **RFC 6455 WebSocket streaming API** on `GET /traffic`, `GET /connections`,
    `GET /memory`, and `GET /logs` (real-time structured log stream with
    `?level=`, plus REST `GET /logs`).
  - **POSIX signal handling**: `SIGHUP` live config reload and `SIGINT`/`SIGTERM`
    graceful shutdown via Blood `std.sys.Signals`.
  - Non-blocking active delay probing: fast TCP connect **and** end-to-end HTTP
    `url-test` probes (`GET /proxies/:name/delay?url=...&timeout=...`) through
    any outbound (including SS/VLESS/WS/Trojan and VLESS-TLS) with timestamped
    delay history ring. `GET /group/:name/delay` starts probes for every
    member and returns one `{member: delay_ms}` object when all finish
    (failed members report `0`).
    `GET /providers/proxies/:name/healthcheck` starts the same probes for
    every member of a proxy provider, returns `204`, and records each
    member's delay for the provider listing.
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

## Terminal UI (TUI)

Vein is managed from a terminal-only TUI; there is no GUI. Start an engine, then
attach a second process to its controller:

```sh
./vein --tui 127.0.0.1:9090 [API_SECRET]
```

Tabs: `1` Overview, `2` Proxies, `3` Connections, `4` Rules, `5` Logs,
`6` Providers. Keys: `Tab`/number switches tabs, `j`/`k` moves, `Enter`
advances a selected proxy group to its next member or refreshes a selected
provider, `t` probes the selected proxy, `h` runs a health check for the
selected proxy provider, `u` refreshes a provider, `d`/`D` closes one/all
connections, `m` cycles rule/global/direct, `r` refreshes and `q` quits.
It polls the existing REST controller about once per second and uses raw
terminal mode through `std.sys.Tty`.

For scripted checks or a terminal without raw mode, dump one frame instead:

```sh
./vein --tui-dump 127.0.0.1:9090 [API_SECRET] [TAB]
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
| `kind` | `direct`, `reject`, `socks5`, `http`, `shadowsocks`/`ss`, `vless`, or `trojan`. |
| `server` / `port` | Upstream proxy address for `socks5`/`http`/SS/VLESS/Trojan. IP literals are preferred; DNS is resolved locally. |
| `username` / `pass` | Optional upstream SOCKS5/HTTP Basic auth, the Shadowsocks pass/PSK (base64 for SS2022), or the Trojan `pass` field. |
| `cipher` | Shadowsocks cipher: `aes-128-gcm`, `aes-256-gcm`, `chacha20-ietf-poly1305`, or a `2022-blake3-*` name. |
| `uuid` | VLESS UUID (v0 TCP request). |
| `tls` | VLESS only: when `true`, wrap the TCP stream in native in-process TLS (default `false`, plaintext with a startup warning). Trojan is always TLS. |
| `sni` / `ca` | TLS server name (defaults to `server`) and optional PEM CA file for TLS; without `ca` the system trust store is used. `servername` is accepted as a YAML alias for `sni`. Certificate verification cannot be disabled. |
| `network` / `ws_path` / `ws_host` | `"ws"` enables the RFC 6455 client transport; the other two set the request path and Host header. |

### Proxy groups and routing modes

`mode` is `rule`, `global`, or `direct`. `global` sends everything to
`global_target` (the `GLOBAL` group if present, otherwise the first group, then
the first non-direct outbound). `direct` bypasses the rule list.

`proxy_groups` entries have `name`, `kind` (`select`, `fallback`,
`load-balance`, `url-test`), `proxies` (names of outbounds or other groups),
optional `strategy` (`round-robin` or `consistent-hashing`) and
`tolerance_ms`. Groups are resolved recursively (cycle-protected); a
`select` group starts on its first member and is switchable through
`PUT /proxies/:name`. `url-test` and `fallback` groups with both `url` and
`interval` (seconds) schedule end-to-end HTTP probes for every member; without
`url` they fall back to the global TCP health probes.

`rule_providers` maps a name to `behavior` `domain`, `ipcidr`, or
`classical` and either a local file (`type: file`, `path`) or a remote URL
(`type: http`/`https`, `url`, optional `ca`). For remote providers an optional
`path` is a local cache written after a successful fetch and used as a fallback
when the next fetch fails. Remote providers are fetched during config load and
hot reload, then refreshed on the scheduler interval `interval` in YAML
(`interval_s` in JSON), in seconds; the default is 3600 and `0` disables
periodic refresh. Refreshes run on the engine loop, keep the previous rules when
fetching or parsing fails, and log a warning. Cache writes and fetches are
synchronous, so a slow remote server can briefly delay other traffic.

`proxy_providers` supports local `file` entries (`path`) and remote `http` /
`https` URLs (`url`, optional `ca` for a private CA) and exposes them at
`GET /providers/proxies` (including parsed `subscription-userinfo` headers as
`subscriptionInfo` when returned by the remote server and each member's last
`delay`), with `GET /providers/proxies/:name` for one provider and
`GET /providers/rules/:name` for one rule provider. Manual refresh uses
`PUT /providers/proxies/:name` (and `PUT /providers/rules/:name` for rule
providers). A group can pull a provider's proxies with `use: [provider-name]`;
explicit `proxies` and provider members are merged.
For remote providers `path` is an optional local cache with offline fallback.
Remote fetches happen during config load and hot reload, then are refreshed when
`interval` in YAML (`interval_s` in JSON) elapses, in seconds; the default is
3600 and `0` disables periodic refresh. A due refresh invokes the existing hot
reload path with the current config file, so it rebuilds outbounds, groups,
rules and DNS tables while keeping the previous config if loading or fetching
fails; rule-provider due times are preserved. Fetches are synchronous, so a
slow remote provider can delay startup or briefly pause the event loop.

`GET /providers/proxies/:name/healthcheck` starts asynchronous delay probes
for every member of a proxy provider and returns `204` immediately. It
accepts the same `url` and `timeout` query parameters as group delay; without
`url` it performs bare TCP connect probes. Results update the delay history
used by the provider listing and by `GET /proxies/:name`.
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
| `geosite` | Destination host in a named `geosite.dat` category (plain keyword, Domain suffix, Full, Regex). |
| `dst_port` | Destination port, also accepts `port`; single port or `lo-hi`. |
| `domain_wildcard` | Mihomo-style wildcard (`*.`, `+.`, `**`, `?`). |
| `src_port` | Client source port or `lo-hi` range. |
| `in_name` / `in_type` / `in_user` | Inbound name, kind (`mixed`, `http`, ...), or authenticated username (`IN-USER`). |
| `network` | `tcp` or `udp` (TCP rules also apply to the initial handshake). |
| `process_name` | Local Linux client process name (`PROCESS-NAME`), resolved lazily via `/proc/net/{tcp,tcp6,udp,udp6}` and `/proc/<pid>/comm` only when configured. |
| `rule_set` | Name of a `rule_providers` entry. |
| `match` | Always matches; normally the last rule. |

`geoip` values name entries in the top-level `geoip` map. Each file is either a
plain-text list of CIDRs (one per line; `#` comments and blank lines are
ignored), a v2fly-style `geoip.dat` protobuf file (`.dat`, parsed zero-copy via
`std.os.mmap_ro`), or a MaxMind DB v2 `Country.mmdb` file (`.mmdb`, auto-detected
by suffix and queried directly for `GEOIP,<CC>` rules). The files are re-read on
`SIGHUP` / `PUT /configs`. The bundled `geoip/cn.txt` is a placeholder; supply a
real list, `geoip.dat`, or `Country.mmdb` for production-like use.

`geosite` values name categories from files in the top-level `geosite` map
(each file is a v2fly-style `geosite.dat` protobuf containing one or more
GeoSite entries; all categories in a configured file are loaded). Rule values
are case-insensitive, support optional `@attr` / `@!attr` domain attribute
filters (e.g. `GEOSITE,google@cn` or `GEOSITE,google@!cn`), and are matched
against the destination host only when the client supplied a domain. Files are
re-read on `SIGHUP` / `PUT /configs`.

### DNS fields

| Field | Meaning |
|---|---|
| `listen` / `port` | UDP bind address; a TCP listener is bound on the same address/port. `port: 0` disables the resolver. |
| `servers` | Default upstreams: `ip:port` / `udp://ip[:port]`, `tls://host[:port]` (DoT, default 853), or `https://host[:port]/path` (DoH, default 443 and `/dns-query`); later entries are used on timeout/failure. |
| `rules` | Ordered `domain`/`domain_suffix`/`domain_keyword`/`domain_wildcard` → `server` mapping; a rule server may use the same UDP/DoT/DoH forms. |
| `ca` | Optional PEM CA file for DoT/DoH certificate validation; without it the system trust store is used. |
| `hosts` | Static A/AAAA answers, with wildcard names (e.g. `*.lan`). |
| `cache` | Cache successful answers using the response's minimum RR TTL (clamped 5s..1h). SERVFAIL/REFUSED, empty NOERROR and TTL 0 are not cached. |
| `fake_ip` / `fake_ip_range` / `fake_ip_filter` | Mihomo-style Fake-IP pool (default `198.18.0.1/16`); filtered names bypass the pool. |

Queries are rebuilt (transaction id, one question, RD) before forwarding, and
the response id is restored before it is sent back. Other query types are
forwarded unchanged. UDP uses the non-blocking event loop; DoT and DoH are
blocking exchanges with an explicit `dns_ms` deadline, so an unreachable secure
upstream can pause other traffic while it times out. DoH uses HTTP/1.1 POST
or RFC 8484 GET and decodes `Content-Length`, chunked, or close-delimited
bodies; HTTP/2 and HTTP/3 are not supported. Remote proxy-provider fetches
use the same chunked-aware HTTP client.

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
src/tui.blood           terminal-only controller client (no GUI)
src/groups.blood        proxy groups (select/fallback/load-balance/url-test)
src/probe.blood         non-blocking active TCP delay prober
src/ss.blood            Shadowsocks AEAD, SS2022 (BLAKE3) & linear Secret<T> UDP codec
src/vless.blood         VLESS v0 TCP/UDP request encoder, framing & response stripper
src/rules.blood         CIDR/IpSet binary search, rule compilation and matching
src/domain_trie.blood   O(L) zero-alloc flat reverse-label DomainTrie
src/geosite.blood       v2fly geosite.dat protobuf parser, @attr filter & DomainTrie
src/geoip_dat.blood     v2fly geoip.dat IPv4/IPv6 protobuf parser (mmap_ro)
src/mmdb.blood          zero-dependency MaxMind DB v2 (Country.mmdb) reader
src/process.blood       Linux PROCESS-NAME lookup via /proc/net and /proc/<pid>/fd
src/hardening.blood     prctl(PR_SET_DUMPABLE, 0), secret scrubbing & kernel caps probe
src/socks5.blood        SOCKS5 server/client codec, auth and UDP packet codec
src/udp_relay.blood     SOCKS5 UDP ASSOCIATE relay (Direct/SOCKS5/SS/SS2022/VLESS/Trojan)
src/tls_http.blood      HTTPS client for provider fetches & subscription-userinfo parsing
src/tls_session.blood   in-process linear TLS state and relay helpers (Server SlotMap)
src/parallel_fetch.blood PoolTasks bounded concurrent remote provider fetcher
src/rule_refresh.blood  periodic remote rule-provider refresh
src/provider_refresh.blood periodic remote proxy-provider refresh via hot reload
src/trojan.blood        SHA-224 + Trojan CONNECT & UDP-over-TCP wire codec
src/http.blood          SIMD header_end, proxy request parsing, CONNECT/Forward, auth
src/sniff.blood         TLS SNI, HTTP Host, DNS question name
src/dns_wire.blood      DNS message parse/build/AAAA/cache-id helpers
src/dns_server.blood    UDP/TCP split resolver, Fake-IP pool, SecureMap cache, timeout
src/dns_secure.blood    DoT and DoH (POST + RFC 8484 GET, per-rule CA) over Blood TLS
src/dns_async.blood     static hosts fast path and with_timeout bounded DNS resolver
src/transparent.blood   IPv4/IPv6 original destination, peer address, IP(V6)_TRANSPARENT
src/net_io.blood        non-blocking read/write/flush/watch helpers
src/route.blood         outbound/kind/destination types
src/bench.blood         @budget zero-alloc guards and blood bench microbenchmarks
src/negative_tests.blood malformed & boundary-input negative test suite
src/sim_tests.blood     Tasks.Deterministic + SimClock virtual-time failover tests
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
directory, then checks the REST/WS controller, proxy groups, HTTP/CONNECT/SOCKS5,
SOCKS5 UDP, DNS (UDP/TCP), Fake-IP, hot reload, VLESS/WS and signals. It needs
`curl`, `python3` and `cmp`. If your shell exports `NO_PROXY`/`no_proxy` for
`127.0.0.1`, clear it first; otherwise curl bypasses the proxy and the proxy
assertions are meaningless:

```sh
env -u no_proxy -u NO_PROXY -u http_proxy -u https_proxy sh scripts/smoke.sh
```

## Limits and next steps

- SOCKS5 `UDP ASSOCIATE` is implemented, but UDP relay is only available for
  `direct` and Shadowsocks AEAD-1. Flows routed to `socks5`, `http`, `vless`,
  `trojan` or SS2022 are dropped (fail closed) instead of being sent directly; TPROXY UDP,
  upstream SOCKS5 UDP and a userspace TUN/TCP stack are future work.
- Transparent original-destination decoding supports both IPv4 (`SO_ORIGINAL_DST`
  / `IP_TRANSPARENT`) and IPv6 (`IP6T_SO_ORIGINAL_DST` / `IPV6_TRANSPARENT`).
  `redirect` is the tested mode; `tproxy` requires CAP_NET_ADMIN and policy
  routing. TPROXY UDP remains future work.
- Direct outbound dials resolve names with blocking `std.sys.Dns`, so one slow
  lookup can pause the single event loop. Proxied domains avoid this by
  delegating resolution to the upstream.
- Secure DNS upstreams (DoT, DoH POST via `https://`, and RFC 8484 DoH GET via
  `https-get://`, with global `dns.ca` or per-rule `ca`) are synchronous and
  block the event loop for up to `timeouts.dns_ms`; UDP upstreams remain
  non-blocking. DoQ (DNS-over-QUIC) remains future work.
- `log_level` controls stderr output; every entry is also kept in a bounded
  in-memory ring for `/logs` (REST and WS, with `?level=`). `/stats` remains the
  live counter view.
- Outbounds: `direct`, `reject`, `socks5`, `http`, Shadowsocks (AEAD/2022 TCP,
  AEAD-1 UDP), VLESS v0 TCP (optionally over TLS) and Trojan TCP over TLS. No
  VMess, TUIC, Hysteria or WireGuard outbounds yet; adding one means a handshake
  plus a stream transformer.
- Trojan, VLESS-TLS and their UDP-over-TCP relays keep linear handshakes and
  streams in a Server-level `std.SlotMap`; there is no child process or
  socketpair on any TLS path, including URL health probes.
- URL health probes are implemented for direct/SOCKS5/HTTP/Shadowsocks, VLESS,
  and Trojan/VLESS-TLS through native TLS. Bare periodic probes (no URL) for
  Trojan/VLESS-TLS still use a direct TCP connect and do not verify TLS or
  exercise the proxy protocol.
- Single-threaded; CPU-bound crypto runs on the event loop and will need a
  worker pool or per-connection tasks at higher throughput.
- Hot reload via `SIGHUP` or `PUT /configs` rebuilds rules, outbounds, proxy
  groups and DNS tables while keeping listener sockets bound. A malformed reload
  leaves the previous configuration running.
- While Blood is pre-alpha, use this behind a real proxy/tunnel for evaluation,
  not as the only security boundary.

## TLS data plane

Blood 0.0.24's `tls.io.Handshake` and `tls.io.Stream` are linear types, while
`Server.sessions` is a `Map<u64, Session>` and collections require `Discard`
elements. Vein therefore keeps TLS handshakes and streams in a Server-level
`std.SlotMap<TlsConn>`: `SlotMap<T: ?Discard>` accepts linear values, and
`Session`/`ActiveProbe` hold only copyable slot keys. The event loop drives
the handshake, writes `to_up` and reads plaintext through the stream; no
socketpair or child process is involved. The same SlotMap backs TLS URL
health probes and Trojan/VLESS UDP-over-TCP relays, which drive the handshake
from their own state machines.

No TLS path supports certificate pinning, skipping verification, REALITY or
post-quantum groups. The TLS stack remains Blood's early, unaudited
implementation.

## Security notes

- See [docs/crypto.md](docs/crypto.md) for the threat model and crypto policy.
  VLESS is **plaintext** unless `tls: true` is set and triggers a startup
  warning; Trojan always uses native TLS. Shadowsocks AEAD-1 is
  legacy and also warned about. Blood TLS is unaudited and has no hybrid
  post-quantum group, so Vein does not claim PQ or production security.
- Bind management/API listeners to loopback. `mixed`/`http` inbounds are open
  proxies unless `username` is set; set it on anything reachable. The controller
  can reload config, switch groups and close connections, so a non-loopback API
  without `api_secret` is rejected at startup.
- SOCKS5 `UDP ASSOCIATE` pins the relay to the TCP client's source address and
  drops flows whose outbound has no UDP support. Do not expose a UDP relay to an
  untrusted network without understanding that policy.
- Control-plane HTTPS provider fetches use Blood's early TLS stack. Supply `ca`
  for a private CA and treat this path as unaudited; it is not suitable as a
  production trust boundary yet.
- HTTPS routed through `direct` is passed through; Vein does not see or validate
  those end-to-end certificates. For Trojan/VLESS-TLS outbounds, the native TLS
  path does validate the proxy server certificate. Do not describe either path
  as TLS interception.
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
