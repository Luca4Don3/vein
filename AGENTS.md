# Vein (Blood package)

Traffic splitting engine: HTTP/SOCKS5/transparent inbound, direct/SOCKS5/HTTP
outbound, ordered domain/IP/GEOIP rules, UDP split DNS, stats API.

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
- `src/engine*.blood` event loop and protocol state machines.
- `src/{http,socks5,dns_*,sniff}.blood` wire codecs.
- `src/{rules,config,transparent,net_io,route,util}.blood` support.
- `docs/vpn-split.md` gateway setup; `scripts/vein-nft.sh` helper.
- Example configs live in `examples/`; `config.example.json` is the full one.
