#!/usr/bin/env bash
# Routing engine tests - require a privileged Linux container.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
source tests/lib/harness.sh

if [[ "$(id -u)" != "0" ]]; then
    echo "SKIP: routing tests need root in a privileged container"
    exit 0
fi

t_begin "routing engine"
t_setup_env
t_source_all "$PWD"

TUN="wgtest$$"
ip link add "$TUN" type wireguard 2>/dev/null || { echo "SKIP: wireguard interface not supported"; exit 0; }
ip addr add 10.200.200.1/30 dev "$TUN"
ip link set "$TUN" mtu 1420 up
trap 'routing_teardown >/dev/null 2>&1; ip link del "$TUN" 2>/dev/null; t_cleanup_env' EXIT

arta_config_set TUNNEL_TYPE wireguard >/dev/null
arta_config_set TUN_NAME "$TUN" >/dev/null
arta_config_set LINUX_TUN_IP 10.200.200.1 >/dev/null
arta_config_set MIKROTIK_TUN_IP 10.200.200.2 >/dev/null
arta_config_set TUN_PREFIX 30 >/dev/null
arta_config_set TUN_IPV4_ENABLED 1 >/dev/null
arta_config_set PUBLIC_IP 203.0.113.10 >/dev/null
arta_config_set WG_PEER_ENDPOINT 198.51.100.7 >/dev/null
arta_config_set CLASSIFIER uid >/dev/null
arta_config_set XRAY_UID 65534 >/dev/null
arta_config_set ROUTING_ENABLED 1 >/dev/null
arta_config_set ROUTE_TABLE_ID 1000 >/dev/null
arta_config_set RULE_PRIORITY 1000 >/dev/null
arta_config_set FW_MARK 0x1a2b >/dev/null
arta_config_set ROUTING_MODE all >/dev/null
arta_config_set FW_BACKEND auto >/dev/null

DEFAULT_BEFORE="$(ip -4 route show default | head -n1)"
t_assert_ok "routing_validate accepts a sane configuration" routing_validate
t_assert_ok "routing_apply succeeds" routing_apply
t_assert_ok "policy rule is installed" routing_rule_exists4
t_assert_contains "$(ip -4 route show table 1000)" "dev $TUN" "table 1000 default route uses the tunnel"
t_assert_contains "$(ip -4 route get 1.1.1.1 mark 0x1a2b 2>/dev/null)" "dev $TUN" "marked traffic is routed via the tunnel"
DEFAULT_AFTER="$(ip -4 route show default | head -n1)"
t_assert_eq "$DEFAULT_BEFORE" "$DEFAULT_AFTER" "system default route is unchanged"

t_assert_ok "re-apply is idempotent" routing_apply
t_assert_eq "1" "$(ip -4 rule show | grep -E 'fwmark 0x1a2b(/| ).*lookup 1000' | wc -l | tr -d ' ')" "exactly one policy rule exists"

# Generate an outbound packet as the dedicated uid and check the counter.
if [[ -x "$(command -v setpriv)" ]]; then
    timeout 2 setpriv --reuid 65534 --regid 65534 --clear-groups bash -c 'exec 3<>/dev/tcp/1.1.1.1/80' >/dev/null 2>&1 || true
    sleep 0.3
    if declare -F fw_nft_counter_value >/dev/null 2>&1 && fw_nft_exists; then
        t_assert_ne "0" "$(fw_nft_counter_value arta_new4)" "xray uid packets are marked (nft counter)"
    else
        t_skip "nft counter check (backend $(fw_effective_backend))"
    fi
else
    t_skip "setpriv unavailable for uid marking probe"
fi

t_assert_ok "routing_teardown succeeds" routing_teardown
t_assert_fail "policy rule removed" routing_rule_exists4
t_assert_eq "" "$(ip -4 route show table 1000)" "routing table is empty after teardown"
t_assert_eq "$DEFAULT_BEFORE" "$(ip -4 route show default | head -n1)" "default route still unchanged"

t_report
