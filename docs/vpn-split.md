# VPN split routing with Vein

This document shows how to put Vein behind a Linux gateway so only selected
destinations go through the proxy/tunnel. It is a recipe for a disposable test
VM first; netfilter and policy-routing mistakes can blackhole your SSH session.

## Two transparent modes

| Mode | Listener kind | Original destination | Privileges |
|---|---|---|---|
| `redirect` | `redirect` | `getsockopt(SO_ORIGINAL_DST)` | root / CAP_NET_ADMIN for nftables |
| `tproxy` | `tproxy` | `getsockname` on an `IP_TRANSPARENT` socket | root / CAP_NET_ADMIN for nftables + `IP_TRANSPARENT` |

`redirect` is the simplest for a local gateway: netfilter rewrites the
destination to Vein, Vein asks the kernel for the original destination, and a
normal outbound connection is made. `tproxy` avoids the NAT rewrite and is the
usual choice when you also need to preserve the client source address or
intercept forwarded traffic with policy routing.

## Minimal redirect setup

Assume:

- Vein listens for transparent TCP on `0.0.0.0:7891`.
- Vein's DNS listener is `127.0.0.1:5354` (make it reachable on the LAN
  interface for real clients, e.g. `0.0.0.0:5354`).
- LAN is `192.168.50.0/24`; the gateway is `192.168.50.1`.
- Split set is `198.18.0.0/15` for this example; replace it with your own
  CIDRs/GEOIP list.

```sh
sysctl -w net.ipv4.ip_forward=1

nft -f - <<'EOF'
table inet vein {
  set split4 {
    type ipv4_addr
    flags interval
    elements = { 198.18.0.0/15 }
  }

  chain prerouting {
    type filter hook prerouting priority mangle; policy accept;
    iifname "lo" return
    ip daddr @split4 tcp dport != 22 redirect to :7891
    ip daddr @split4 udp dport 53 redirect to :5354
  }

  chain output {
    type filter hook output priority mangle; policy accept;
    ip daddr @split4 tcp dport != 22 redirect to :7891
  }

  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    ip saddr 192.168.50.0/24 masquerade
  }
}
EOF
```

Notes:

- `tcp dport != 22` is a safety exception so the gateway's own SSH does not
  disappear. Remove/adjust it deliberately.
- The `output` chain handles traffic originated on the gateway itself; the
  `prerouting` chain handles forwarded LAN clients.
- `masquerade` is needed for NATed clients; if the gateway is also the router,
  keep it. On a pure TPROXY setup you may use policy routing instead.
- Only put destinations you actually want proxied into `split4`. Everything
  else takes the normal route. That is the split.
- Add elements at runtime with
  `nft add element inet vein split4 { 203.0.113.0/24 }`.

Start Vein with the corresponding listener:

```json
{
  "inbounds": [
    { "name": "tcp", "kind": "redirect", "listen": "0.0.0.0", "port": 7891 }
  ],
  "rules": [
    { "kind": "domain_suffix", "value": "cn", "outbound": "direct" },
    { "kind": "match", "value": "", "outbound": "direct" }
  ]
  // ... outbounds and DNS ...
}
```

With a transparent listener there is no SOCKS handshake. Vein reads the
original destination, sniffs the first bytes for TLS SNI/HTTP Host, then routes.
If the protocol is not TLS/HTTP, it routes on the destination IP after 200 ms.

## DNS

Point clients at the Vein DNS listener (DHCP option 6 or the tunnel's DNS
push). Domain→upstream rules decide which resolver answers. Two common splits:

- internal domains → internal DNS, everything else → public resolver;
- split-tunnel domains → resolver reachable through the proxy path; rest →
  local resolver.

Vein forwards DNS over UDP directly from the gateway. It does **not** currently
send DNS through a SOCKS/HTTP upstream. If your policy requires DNS to follow
the tunnel, run a resolver bound to the tunnel or add a DNS-over-TCP path.

Beware the leak: if clients bypass Vein's DNS (hard-coded `8.8.8.8`, DoH),
domain-based rules only see SNI/Host on the TCP flow, which is often enough,
but IP-only protocols leak. Redirect all UDP/53 and block outbound DoH/DoT if
that matters to you.

## TPROXY alternative

TPROXY keeps the original destination without NAT rewriting. The essential
kernel pieces are:

```sh
ip rule add fwmark 1 table 100
ip route add local 0.0.0.0/0 dev lo table 100
nft -f - <<'EOF'
table inet vein {
  chain prerouting {
    type filter hook prerouting priority mangle; policy accept;
    ip daddr 198.18.0.0/15 tcp dport != 22 meta mark set 1 tproxy to :7891 accept
  }
}
EOF
```

The Vein listener must be `kind: "tproxy"`; it sets `IP_TRANSPARENT` before
binding. This path needs CAP_NET_ADMIN and is not testable in an unprivileged
container. Keep the SSH exception and test from the console, not over SSH.

## WireGuard / OpenVPN gateway

Vein is a policy engine, not a VPN implementation. A common arrangement is:

```text
client -> WireGuard/OpenVPN -> split gateway
                              |-> direct for everything outside the split set
                              `-> Vein redirect/TPROXY for the split set
                                  -> direct/SOCKS5/HTTP upstream
```

Use the same CIDR set for WireGuard `AllowedIPs` (or the OpenVPN route push)
and for the `nft` set. That keeps the tunnel and the proxy policy consistent.
Push Vein's DNS listener as the tunnel DNS.

## Verification and rollback

```sh
nft list table inet vein
ip rule show
ip route show table 100
curl -v http://198.18.0.1/        # should hit the transparent listener
curl -v http://203.0.113.10/      # outside the split set: normal route
```

Rollback:

```sh
nft delete table inet vein
ip rule del fwmark 1 table 100 2>/dev/null || true
ip route flush table 100 2>/dev/null || true
```

`scripts/vein-nft.sh` wraps the redirect setup with variables and a cleanup
mode. It is intentionally conservative and refuses to run without `nft`; read
it before using it on a live host.
