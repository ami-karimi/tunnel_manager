#!/usr/bin/env bash
# Firewall backend tests: ownership, idempotency, no foreign rule damage.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
source tests/lib/harness.sh
[[ "$(id -u)" != "0" ]] && { echo "SKIP: needs root"; exit 0; }

t_begin "firewall ownership"
t_setup_env
t_source_all "$PWD"
arta_config_ensure_files >/dev/null
arta_config_seed >/dev/null

arta_config_set TUNNEL_TYPE wireguard >/dev/null
arta_config_set TUN_NAME fwtest >/dev/null
arta_config_set LINUX_TUN_IP 10.200.200.1 >/dev/null
arta_config_set MIKROTIK_TUN_IP 10.200.200.2 >/dev/null
arta_config_set TUN_PREFIX 30 >/dev/null
arta_config_set PUBLIC_IP 203.0.113.10 >/dev/null
arta_config_set WG_PEER_ENDPOINT 198.51.100.7 >/dev/null
arta_config_set WG_LISTEN_PORT 51820 >/dev/null
arta_config_set CLASSIFIER uid >/dev/null
arta_config_set XRAY_UID 65534 >/dev/null
arta_config_set ROUTING_ENABLED 1 >/dev/null
arta_config_set ROUTING_MODE all >/dev/null
arta_config_set EXCLUDED_DESTS 192.168.0.0/16 >/dev/null
arta_config_set FW_MSS_CLAMP 1 >/dev/null
arta_config_set FW_MASQUERADE 0 >/dev/null
arta_config_set FW_OPEN_TUNNEL_PORT 1 >/dev/null

# Foreign objects that must survive every operation.
if arta_cmd_exists nft; then
    nft add table inet foreign_probe 2>/dev/null || true
    nft add chain inet foreign_probe c '{ type filter hook output priority 0; policy accept; }' 2>/dev/null || true
    nft add rule inet foreign_probe c ip daddr 192.0.2.99 accept 2>/dev/null || true
fi
if arta_cmd_exists iptables; then
    iptables -t filter -C INPUT -s 192.0.2.98 -j ACCEPT 2>/dev/null || iptables -t filter -A INPUT -s 192.0.2.98 -j ACCEPT 2>/dev/null || true
fi

t_assert_ok "nft backend applies" fw_nft_apply
t_assert_ok "arta nft table exists" fw_nft_exists
t_assert_ok "foreign nft table untouched" nft list table inet foreign_probe
t_assert_ok "nft backend is idempotent" fw_nft_apply
t_assert_eq "1" "$(nft list chain inet arta_gw out_mark 2>/dev/null | grep -c 'arta_restore')" "mark chain has a single restore rule"
t_assert_ok "teardown removes the arta table" fw_nft_teardown
t_assert_fail "arta table is gone" fw_nft_exists
t_assert_ok "foreign nft table survives teardown" nft list table inet foreign_probe

arta_config_set FW_BACKEND iptables >/dev/null
t_assert_ok "iptables backend applies" fw_ipt_apply
t_assert_ok "iptables chain exists" fw_ipt_exists
t_assert_ok "foreign iptables rule untouched" iptables -t filter -C INPUT -s 192.0.2.98 -j ACCEPT
t_assert_ok "iptables backend is idempotent" fw_ipt_apply
t_assert_eq "1" "$(iptables -t mangle -S OUTPUT | grep -c 'ARTA_GW_OUT')" "single tagged OUTPUT jump"
t_assert_ok "iptables teardown" fw_ipt_teardown
t_assert_fail "iptables chain is gone" fw_ipt_exists
t_assert_ok "foreign iptables rule survives teardown" iptables -t filter -C INPUT -s 192.0.2.98 -j ACCEPT

# Cleanup foreign probe objects.
if arta_cmd_exists nft; then nft delete table inet foreign_probe 2>/dev/null || true; fi
if arta_cmd_exists iptables; then iptables -t filter -D INPUT -s 192.0.2.98 -j ACCEPT 2>/dev/null || true; fi

t_report
