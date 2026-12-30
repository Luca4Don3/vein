# Vein (Blood package)

Traffic splitting engine: HTTP/SOCKS5/transparent inbound, direct/SOCKS5/HTTP/
Shadowsocks/VLESS outbound (TCP, plus AEAD-1 UDP), proxy groups, ordered
domain/IP/GEOIP/rule-provider rules, UDP/TCP split DNS, Fake-IP, and a
Mihomo-style REST/WebSocket controller.

## Commands

```sh
blood test                 # unit tests (codecs, rules, config, DNS)
blood check                # type/ownership/effects gate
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
- `src/tls_bridge.blood` per-connection TLS bridge child (`vein --tls-bridge`) and `posix_spawnp` helper; keeps linear TLS state out of `Session`.
- `src/{rule_refresh,provider_refresh}.blood` periodic remote rule/proxy-provider refresh.
- `src/dns_secure.blood` blocking DoT/DoH DNS exchanges over Blood TLS.
- `src/{api,logger,yaml}.blood` controller/logging/Mihomo YAML support.
- `src/tui.blood` terminal-only controller client (`vein --tui`; no GUI).
- `src/{rules,config,transparent,net_io,route,util}.blood` support.
- `src/geosite.blood` v2fly geosite.dat protobuf parser and domain matching for GEOSITE rules.
- `docs/vpn-split.md` gateway setup; `scripts/vein-nft.sh` helper.
- Example configs live in `examples/`; `config.example.json` is the full one.
- If `NO_PROXY` includes `127.0.0.1`, clear it before `scripts/smoke.sh` or curl
  bypasses the proxy under test.
