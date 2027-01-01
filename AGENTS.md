# Vein (Blood package)

Traffic splitting engine: HTTP/SOCKS5/transparent inbound, direct/SOCKS5/HTTP/
Shadowsocks/VLESS outbound (TCP, plus AEAD-1 UDP), proxy groups, ordered
domain/IP/GEOIP/rule-provider rules, UDP/TCP split DNS, Fake-IP, and a
Mihomo-style REST/WebSocket controller.

## Commands

```sh
blood test                 # unit, @budget, negative & SimClock simulation tests
blood check                # type/ownership/effects gate
blood bench                # -O3 microbenchmarks (IpSet, Trie, SIMD, MMDB, HChaCha20)
blood lint --dead          # optional dead-code pass
blood build vein.main -o ./vein
sh scripts/smoke.sh        # end-to-end loopback test
```

`blood check`/`test` auto-sync edits. Run `blood guide` for Blood syntax and
`blood guide std` for signatures. Keep one statement per line; `let` is mutable
and `let mut` is rejected. Public helpers need `pub`; same-namespace files share
private free functions.

## Layout

- `main.blood` CLI/config load/run.
- `src/engine*.blood` event loop, sessions and protocol state machines.
- `src/{http,socks5,dns_*,sniff,ws}.blood` wire codecs.
- `src/{ss,vless,trojan,udp_relay,groups,probe}.blood` outbounds/codecs, UDP relay, groups, health probes.
- `src/tls_session.blood` in-process linear TLS state in a Server `SlotMap` and relay helpers.
- `src/tls_bridge.blood`, `src/tls_worker.blood` TLS bridge child (`vein --tls-bridge`, ALPN) for probes/UDP-over-TCP and the in-process PoolTasks worker pool.
- `src/{rule_refresh,provider_refresh,parallel_fetch}.blood` periodic & PoolTasks-parallel remote rule/proxy-provider refresh.
- `src/{dns_secure,dns_async}.blood` DoT/DoH (POST & RFC 8484 GET, per-rule CA), static `hosts` fast path, and `with_timeout` bounded DNS resolver.
- `src/{api,logger,yaml}.blood` controller/logging/Mihomo YAML support.
- `src/tui.blood` terminal-only controller client (`vein --tui`; no GUI).
- `src/{rules,domain_trie,config,transparent,net_io,route,util,process,hardening}.blood` routing (`O(L)` zero-alloc `DomainTrie`), Linux `PROCESS-NAME`, `PR_SET_DUMPABLE=0` / secret scrubbing / `caps_snapshot`, IPv4+IPv6 transparent support.
- `src/{geosite,geoip_dat,mmdb}.blood` v2fly `geosite.dat` (`@attr` + `DomainTrie`), `geoip.dat` (`mmap_ro`), and zero-dependency MaxMind `Country.mmdb` readers.
- `src/{bench,negative_tests,sim_tests}.blood` `@budget` zero-alloc guards, `-O3` benchmarks, malformed-input negative tests, and `SimClock` deterministic failover tests.
- `docs/vpn-split.md` gateway setup; `scripts/vein-nft.sh` helper.
- Example configs live in `examples/`; `config.example.json` is the full one.
- If `NO_PROXY` includes `127.0.0.1`, clear it before `scripts/smoke.sh` or curl
  bypasses the proxy under test.
