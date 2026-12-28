#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Put only the split CIDRs behind Vein's redirect listener on a Linux gateway.
# Review every rule before running this on a host you care about.
set -eu

VEIN_TCP_PORT=${VEIN_TCP_PORT:-7891}
VEIN_DNS_PORT=${VEIN_DNS_PORT:-5354}
VEIN_LAN=${VEIN_LAN:-192.168.50.0/24}
VEIN_SPLIT=${VEIN_SPLIT:-198.18.0.0/15}
VEIN_TABLE=${VEIN_TABLE:-vein}
VEIN_SSH_PORT=${VEIN_SSH_PORT:-22}

usage() {
    echo "usage: $0 up|down|status" >&2
    echo "env: VEIN_TCP_PORT VEIN_DNS_PORT VEIN_LAN VEIN_SPLIT VEIN_TABLE VEIN_SSH_PORT" >&2
}

need_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "vein-nft: must run as root" >&2
        exit 1
    fi
    if ! command -v nft >/dev/null 2>&1; then
        echo "vein-nft: nft not found" >&2
        exit 1
    fi
}

up() {
    need_root
    sysctl -w net.ipv4.ip_forward=1 >/dev/null
    nft delete table inet "$VEIN_TABLE" 2>/dev/null || true
    nft -f - <<EOF
table inet $VEIN_TABLE {
  set split4 {
    type ipv4_addr
    flags interval
    elements = { $VEIN_SPLIT }
  }

  chain prerouting {
    type filter hook prerouting priority mangle; policy accept;
    iifname "lo" return
    ip saddr $VEIN_LAN udp dport 53 redirect to :$VEIN_DNS_PORT
    tcp dport $VEIN_SSH_PORT return
    ip daddr @split4 tcp redirect to :$VEIN_TCP_PORT
  }

  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    ip saddr $VEIN_LAN masquerade
  }
}
EOF
    echo "vein-nft: enabled; split=$VEIN_SPLIT tcp=:$VEIN_TCP_PORT dns=:$VEIN_DNS_PORT"
    echo "vein-nft: verify with: nft list table inet $VEIN_TABLE"
}

down() {
    need_root
    nft delete table inet "$VEIN_TABLE" 2>/dev/null || true
    echo "vein-nft: table inet $VEIN_TABLE removed"
}

status() {
    need_root
    nft list table inet "$VEIN_TABLE" 2>/dev/null || echo "vein-nft: no table inet $VEIN_TABLE"
}

case "${1:-up}" in
    up) up ;;
    down) down ;;
    status) status ;;
    -h|--help|help) usage ;;
    *) usage; exit 2 ;;
esac
