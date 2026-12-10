#!/usr/bin/env bash
# Simulated MikroTik for the end-to-end test. Runs inside a privileged container.
# Argument 1: this side's private key  2: peer (Linux) public key  3: peer endpoint
set -uo pipefail
ip link del wg-arta 2>/dev/null || true
ip link add wg-arta type wireguard || exit 1
ip addr add 10.200.200.2/30 dev wg-arta
# 192.0.2.1 is reachable ONLY through the tunnel: it simulates the Internet
# behind the MikroTik and lets us prove which packets actually cross the tunnel.
ip addr add 192.0.2.1/32 dev wg-arta
ip link set dev wg-arta mtu 1420 up
printf '%s' "$1" > /tmp/mik.key
wg set wg-arta private-key /tmp/mik.key listen-port 51820
wg set wg-arta peer "$2" allowed-ips 10.200.200.1/32 endpoint "$3:51820" persistent-keepalive 5
sysctl -w net.ipv4.ip_forward=1 >/dev/null
sysctl -w net.ipv4.conf.wg-arta.rp_filter=2 >/dev/null
nft delete table inet e2e 2>/dev/null || true
nft add table inet e2e
nft add chain inet e2e post '{ type nat hook postrouting priority srcnat; policy accept; }'
nft add rule inet e2e post oifname "eth0" masquerade
nft add chain inet e2e in '{ type filter hook input priority filter; policy accept; }'
nft add rule inet e2e in udp dport 51820 accept
ip link show wg-arta
wg show wg-arta
echo MIKROTIK-SIM-READY
