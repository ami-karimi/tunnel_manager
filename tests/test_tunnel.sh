#!/usr/bin/env bash
# ==============================================================================
# Privileged functional tests for lib/tunnel.sh
#
# Run inside the test container:
#   docker run --rm --privileged -v "$PWD/arta-gateway:/w" -w /w \
#       arta-gateway-test bash tests/test_tunnel.sh
#
# The suite exercises the real kernel (WireGuard, GRE, IPIP) and real files
# (/etc/wireguard, /etc/systemd/system) inside the disposable container.
# Everything it creates is named arta-*-test and removed again on exit.
# ==============================================================================
set -u

# The TUNNEL_*/GRE_*/WG_* globals assigned below are read by the sourced
# lib/ modules, so shellcheck cannot see their use from this file.
# shellcheck disable=SC2034

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/.." && pwd)"

# shellcheck disable=SC1090
source "$HERE/lib/harness.sh"

WG_NAME="arta-tun-test"
GRE_NAME="arta-gre-test"
IPIP_NAME="arta-ipip-test"
WG_PORT=51821
PEER_PORT=51822

# All paths below live in the disposable container.
WG_DIR="/etc/wireguard"
UNIT_FILE="/etc/systemd/system/arta-gateway-tunnel.service"

PEER_PUB=""
GOOD_PRIV=""
GOOD_PUB=""
DETECTED_V4=""

t_setup_env
export ARTA_LOG_LEVEL=debug
export ARTA_NO_COLOR=1
t_source_all "$REPO_ROOT"
export ARTA_QUIET=0

cleanup() {
    local dev
    for dev in "$WG_NAME" "$GRE_NAME" "$IPIP_NAME"; do
        if arta_iface_exists "$dev" 2>/dev/null; then
            ip link delete dev "$dev" >/dev/null 2>&1 || true
        fi
        rm -f "$WG_DIR/$dev.conf"
    done
    rm -f "$UNIT_FILE"
    ip route del 10.239.239.0/24 >/dev/null 2>&1 || true
    t_cleanup_env
    return 0
}
trap cleanup EXIT

# Fail fast when lib/tunnel.sh is absent or only partially loaded, so that a
# missing function can never turn an assertion into a false positive.
REQUIRED_FUNCS="tunnel_validate tunnel_type_info tunnel_propose_subnet tunnel_check_subnet tunnel_generate_keys tunnel_render_conf tunnel_up tunnel_down tunnel_status tunnel_test tunnel_set_mtu tunnel_write_unit tunnel_remove_unit tunnel_supported_types"
missing=""
for fn in $REQUIRED_FUNCS; do
    if ! declare -F "$fn" >/dev/null 2>&1; then
        missing="$missing $fn"
    fi
done
if [[ -n "$missing" ]]; then
    t_begin "module availability"
    t_fail "lib/tunnel.sh does not define:$missing"
    t_report
    exit 1
fi

# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------
# Persist and activate a known-good WireGuard configuration.
config_valid() {
    local item
    local -a pairs=(
        "TUNNEL_TYPE=wireguard"
        "TUN_NAME=$WG_NAME"
        "TUN_MTU=1420"
        "TUN_IPV4_ENABLED=1"
        "LINUX_TUN_IP=10.234.234.1"
        "MIKROTIK_TUN_IP=10.234.234.2"
        "TUN_PREFIX=30"
        "TUN_IPV6_ENABLED=0"
        "LINUX_TUN_IP6=fd00:234:234::1"
        "MIKROTIK_TUN_IP6=fd00:234:234::2"
        "TUN_PREFIX6=64"
        "KEEPALIVE=25"
        "WG_LISTEN_PORT=$WG_PORT"
        "WG_PRIVATE_KEY=$GOOD_PRIV"
        "WG_PUBLIC_KEY=$GOOD_PUB"
        "WG_PEER_PUBLIC_KEY=$PEER_PUB"
        "WG_PEER_PSK="
        "WG_PEER_ENDPOINT=192.0.2.10"
        "WG_PEER_PORT=$PEER_PORT"
        "GRE_LOCAL=$DETECTED_V4"
        "GRE_REMOTE=10.99.99.2"
        "GRE_KEY=7"
        "GRE_TTL=64"
        "IPSEC_ENABLED=0"
        "IPSEC_MODE=transport"
        "IPSEC_PSK="
        "MSS_CLAMP=1"
        "FW_MSS_CLAMP=1"
    )
    for item in "${pairs[@]}"; do
        if ! arta_config_set "${item%%=*}" "${item#*=}" >/dev/null 2>&1; then
            t_fail "setup: cannot persist ${item%%=*}"
        fi
    done
    ARTA_LAST_ERROR=""
    return 0
}

# tunnel_validate must refuse the current (deliberately broken) configuration.
check_reject() {
    local label="$1"
    ARTA_LAST_ERROR=""
    if tunnel_validate >/dev/null 2>&1; then
        t_fail "tunnel_validate accepted $label"
    else
        t_ok "tunnel_validate rejects $label"
    fi
    if [[ -n "${ARTA_LAST_ERROR:-}" ]]; then
        t_ok "ARTA_LAST_ERROR set for $label"
    else
        t_fail "ARTA_LAST_ERROR not set for $label"
    fi
}

lower() { printf "%s" "$1" | tr "[:upper:]" "[:lower:]"; }

# ------------------------------------------------------------------------------
t_begin "tunnel API and type information"
t_assert_ok "wireguard-tools are installed" arta_cmd_exists wg
t_assert_ok "iproute2 is installed" arta_cmd_exists ip

types="$(tunnel_supported_types 2>&1)"
low_types="$(lower "$types")"
t_assert_contains "$low_types" "wireguard" "tunnel_supported_types lists wireguard"
t_assert_contains "$low_types" "gre" "tunnel_supported_types lists gre"
t_assert_contains "$low_types" "ipip" "tunnel_supported_types lists ipip"
if [[ "$low_types" == *eoip* ]]; then
    t_fail "tunnel_supported_types must not list eoip"
else
    t_ok "tunnel_supported_types does not list eoip"
fi

for t in wireguard gre ipip; do
    info="$(tunnel_type_info "$t" 2>&1)"
    t_assert_contains "$(lower "$info")" "$t" "tunnel_type_info $t names the type"
    t_assert_contains "$info" "MTU" "tunnel_type_info $t documents MTU guidance"
done
info="$(tunnel_type_info wireguard 2>&1)"
t_assert_match "$(lower "$info")" "recommend|preferred|best choice|default choice" "WireGuard is presented as the recommended type"

eoip_info="$(tunnel_type_info eoip 2>&1)"
t_assert_contains "$(lower "$eoip_info")" "eoip" "tunnel_type_info eoip names EoIP"
t_assert_match "$(lower "$eoip_info")" "not supported|unsupported|not offered|not available" "EoIP is reported as unsupported"
t_assert_match "$(lower "$eoip_info")" "l2|layer 2|layer-2|ethernet|bridge" "EoIP explanation mentions the L2/Ethernet reason"

# ------------------------------------------------------------------------------
t_begin "key generation"
# Run in the current shell: a command substitution would hide the new key
# variables (and turn the checks below into false positives).
gen_log="$T_TMP/generate_keys.out"
tunnel_generate_keys >"$gen_log" 2>&1
gen_rc=$?
gen_out="$(cat "$gen_log")"
t_assert_eq "0" "$gen_rc" "tunnel_generate_keys succeeds"
GOOD_PRIV="${WG_PRIVATE_KEY:-}"
GOOD_PUB="${WG_PUBLIC_KEY:-}"
t_assert_ok "WG_PRIVATE_KEY is a valid WireGuard key" valid_wg_key "$GOOD_PRIV"
t_assert_ok "WG_PUBLIC_KEY is a valid WireGuard key" valid_wg_key "$GOOD_PUB"
t_assert_ne "$GOOD_PRIV" "$GOOD_PUB" "private and public key differ"
if [[ -n "$GOOD_PRIV" && "$gen_out" == *"$GOOD_PRIV"* ]]; then
    t_fail "tunnel_generate_keys printed the private key"
else
    t_ok "tunnel_generate_keys did not print the private key"
fi
if [[ -n "$GOOD_PRIV" && -f "$ARTA_LOG" ]] && grep -qF "$GOOD_PRIV" "$ARTA_LOG"; then
    t_fail "the private key leaked into the log file"
else
    t_ok "the private key is not present in the log file"
fi
t_assert_contains "$(cat "$ARTA_ETC/tunnel.conf" 2>/dev/null)" "WG_PUBLIC_KEY=$GOOD_PUB" "public key persisted in tunnel.conf"
t_assert_mode "$ARTA_ETC/tunnel.conf" "600" "tunnel.conf is mode 0600"

# A second, distinct peer key (stands in for the MikroTik public key).
peer_priv="$(wg genkey)"
PEER_PUB="$(printf "%s" "$peer_priv" | wg pubkey)"
unset peer_priv

# ------------------------------------------------------------------------------
t_begin "configuration validation"
DETECTED_V4="$(ip -4 -o addr show scope global 2>/dev/null | awk 'NR==1{split($4,a,"/"); print a[1]}')"
if [[ -z "$DETECTED_V4" ]]; then DETECTED_V4="10.99.99.1"; fi
config_valid
t_assert_ok "a valid WireGuard configuration passes tunnel_validate" tunnel_validate

TUNNEL_TYPE="eoip"
check_reject "TUNNEL_TYPE=eoip"
config_valid

TUN_NAME="lo"
check_reject "TUN_NAME=lo"
config_valid

if arta_iface_exists eth0; then
    TUN_NAME="eth0"
    check_reject "TUN_NAME=eth0 (existing, unrelated)"
    config_valid
else
    t_skip "eth0 not present; skipping unrelated-interface name check"
fi

TUN_MTU="1279"
check_reject "WireGuard MTU 1279 (below 1280)"
config_valid
TUN_MTU="1501"
check_reject "WireGuard MTU 1501 (above 1500)"
config_valid

TUNNEL_TYPE="gre"
TUN_MTU="1477"
check_reject "GRE MTU 1477 (above 1476)"
config_valid
TUNNEL_TYPE="ipip"
TUN_MTU="500"
check_reject "IPIP MTU 500 (below 576)"
config_valid

MIKROTIK_TUN_IP="10.234.235.2"
check_reject "endpoints outside the same /30"
config_valid
MIKROTIK_TUN_IP="10.234.234.1"
check_reject "identical tunnel endpoints"
config_valid
TUN_PREFIX="33"
check_reject "TUN_PREFIX=33"
config_valid

TUN_IPV6_ENABLED="1"
MIKROTIK_TUN_IP6="fd00:235:235::2"
check_reject "IPv6 endpoints outside the same /64"
config_valid

WG_PRIVATE_KEY="not-a-wireguard-key"
check_reject "invalid WireGuard private key"
config_valid
WG_PEER_ENDPOINT=""
check_reject "missing WireGuard peer endpoint"
config_valid

TUNNEL_TYPE="gre"
GRE_REMOTE=""
check_reject "GRE without GRE_REMOTE"
config_valid

LINUX_TUN_IP="127.0.0.1"
MIKROTIK_TUN_IP="127.0.0.2"
check_reject "tunnel subnet colliding with a local interface/route"
config_valid

# ------------------------------------------------------------------------------
t_begin "subnet proposal and conflict detection"
cidr="$(tunnel_propose_subnet 2>&1)"
t_assert_match "$cidr" "^(10\.200\.[0-9]+\.[0-9]+|172\.31\.[0-9]+\.[0-9]+|192\.168\.[0-9]+\.[0-9]+)/30$" "tunnel_propose_subnet returns a free /30 from the documented ranges"
cidr2="$(tunnel_propose_subnet 2>&1)"
t_assert_eq "$cidr" "$cidr2" "tunnel_propose_subnet is deterministic"

out="$(tunnel_check_subnet "$cidr" 2>&1)"
rc=$?
t_assert_eq "0" "$rc" "the proposed subnet is reported as free"
t_assert_eq "" "$out" "tunnel_check_subnet prints nothing for a free subnet"

out="$(tunnel_check_subnet 127.0.0.0/24 2>&1)"
rc=$?
t_assert_eq "1" "$rc" "tunnel_check_subnet detects the loopback network conflict"
t_assert_ok "tunnel_check_subnet prints the conflicting network" test -n "$out"

ip route add 10.239.239.0/24 dev lo >/dev/null 2>&1 || true
out="$(tunnel_check_subnet 10.239.239.128/30 2>&1)"
rc=$?
t_assert_eq "1" "$rc" "tunnel_check_subnet detects a conflict with a local route"
ip route del 10.239.239.0/24 >/dev/null 2>&1 || true

# ------------------------------------------------------------------------------
t_begin "configuration rendering"
config_valid
arta_config_set TUN_IPV6_ENABLED 1 >/dev/null 2>&1
wgconf="$(tunnel_render_conf 2>&1)"
t_assert_contains "$wgconf" "[Interface]" "WireGuard config has an [Interface] section"
t_assert_contains "$wgconf" "[Peer]" "WireGuard config has a [Peer] section"
t_assert_match "$wgconf" "Table[[:space:]]*=[[:space:]]*off" "WireGuard config uses Table = off"
t_assert_match "$wgconf" "SaveConfig[[:space:]]*=[[:space:]]*false" "WireGuard config disables SaveConfig"
t_assert_contains "$wgconf" "10.234.234.1/30" "WireGuard config carries the IPv4 address/prefix"
t_assert_contains "$wgconf" "fd00:234:234::1/64" "WireGuard config carries the IPv6 address/prefix"
t_assert_match "$wgconf" "MTU[[:space:]]*=[[:space:]]*1420" "WireGuard config carries the MTU"
t_assert_contains "$wgconf" "AllowedIPs" "WireGuard config has AllowedIPs"
t_assert_contains "$wgconf" "0.0.0.0/0" "AllowedIPs covers IPv4"
t_assert_contains "$wgconf" "::/0" "AllowedIPs covers IPv6"
t_assert_contains "$wgconf" "Endpoint = 192.0.2.10:$PEER_PORT" "Endpoint is rendered as host:port"
if printf "%s\n" "$wgconf" | grep -qE "^[[:space:]]*DNS[[:space:]]*="; then
    t_fail "WireGuard config must not contain a DNS= line"
else
    t_ok "WireGuard config does not contain a DNS= line"
fi
if [[ "$wgconf" == *"PresharedKey"* ]]; then
    t_fail "PresharedKey must be omitted when WG_PEER_PSK is empty"
else
    t_ok "PresharedKey is omitted when no PSK is configured"
fi
conf_priv="$(sed -n "s/^[[:space:]]*PrivateKey[[:space:]]*=[[:space:]]*//p" <<<"$wgconf" | head -n1)"
if [[ -n "$GOOD_PRIV" && "$conf_priv" == "$GOOD_PRIV" ]]; then
    t_ok "the rendered config embeds the generated private key"
else
    t_fail "the rendered config does not embed the configured private key"
fi

config_valid
arta_config_set TUNNEL_TYPE gre >/dev/null 2>&1
arta_config_set TUN_MTU 1476 >/dev/null 2>&1
greplan="$(tunnel_render_conf 2>&1)"
t_assert_contains "$greplan" "ip tunnel add" "GRE plan starts from ip tunnel add"
t_assert_contains "$greplan" "mode gre" "GRE plan selects mode gre"
t_assert_contains "$greplan" "remote 10.99.99.2" "GRE plan carries the remote endpoint"
t_assert_match "$greplan" "local [0-9]" "GRE plan carries a local endpoint"
t_assert_match "$greplan" "key[[:space:]=]+7" "GRE plan carries the configured GRE key"
t_assert_match "$greplan" "mtu[[:space:]=]+1476" "GRE plan sets the MTU"
t_assert_match "$greplan" "(addr add|addr replace).*10.234.234.1/30" "GRE plan adds the tunnel IPv4 address"
t_assert_contains "$greplan" "rp_filter=2" "GRE plan sets loose reverse-path filtering"

config_valid
arta_config_set TUNNEL_TYPE ipip >/dev/null 2>&1
arta_config_set TUN_MTU 1476 >/dev/null 2>&1
ipplan="$(tunnel_render_conf 2>&1)"
t_assert_contains "$ipplan" "mode ipip" "IPIP plan selects mode ipip"
t_assert_contains "$ipplan" "remote 10.99.99.2" "IPIP plan carries the remote endpoint"
t_assert_contains "$ipplan" "rp_filter=2" "IPIP plan sets loose reverse-path filtering"
config_valid

# ------------------------------------------------------------------------------
t_begin "WireGuard lifecycle"
config_valid
pre_out="$(ip -4 -o addr show 2>/dev/null)"
if [[ "$pre_out" == *"10.234.234.0/30"* ]]; then
    t_skip "10.234.234.0/30 already in use; skipping interface tests"
else
    t_assert_ok "tunnel_up creates the WireGuard interface" tunnel_up
    t_assert_ok "the WireGuard interface exists" arta_iface_exists "$WG_NAME"
    t_assert_contains "$(ip -4 -o addr show dev "$WG_NAME" 2>/dev/null)" "10.234.234.1/30" "the tunnel IPv4 address is assigned"
    t_assert_eq "1420" "$(cat "/sys/class/net/$WG_NAME/mtu" 2>/dev/null)" "the live MTU is 1420"
    t_assert_file "$WG_DIR/$WG_NAME.conf" "the WireGuard config is written to /etc/wireguard"
    t_assert_mode "$WG_DIR/$WG_NAME.conf" "600" "the WireGuard config is mode 0600"
    t_assert_match "$(cat "$WG_DIR/$WG_NAME.conf" 2>/dev/null)" "Table[[:space:]]*=[[:space:]]*off" "the persisted config uses Table = off"

    t_assert_ok "tunnel_up is idempotent" tunnel_up
    t_assert_ok "the interface still exists after a second tunnel_up" arta_iface_exists "$WG_NAME"

    st="$(tunnel_status 2>&1)"
    t_assert_contains "$st" "$WG_NAME" "tunnel_status reports the interface"
    t_assert_contains "$(lower "$st")" "mtu" "tunnel_status reports the MTU"

    t_assert_ok "tunnel_set_mtu 1400 applies and persists" tunnel_set_mtu 1400
    t_assert_eq "1400" "$(cat "/sys/class/net/$WG_NAME/mtu" 2>/dev/null)" "tunnel_set_mtu changes the live MTU"
    t_assert_match "$(cat "$WG_DIR/$WG_NAME.conf" 2>/dev/null)" "MTU[[:space:]]*=[[:space:]]*1400" "tunnel_set_mtu re-renders the WireGuard config"
    t_assert_fail "tunnel_set_mtu 2000 is rejected" tunnel_set_mtu 2000

    t_assert_fail "tunnel_test fails while the MikroTik peer is absent" tunnel_test

    t_assert_ok "tunnel_down removes the WireGuard interface" tunnel_down
    if arta_iface_exists "$WG_NAME"; then
        t_fail "the WireGuard interface still exists after tunnel_down"
    else
        t_ok "the WireGuard interface is gone after tunnel_down"
    fi
    t_assert_ok "tunnel_down is idempotent" tunnel_down
    t_assert_file "$WG_DIR/$WG_NAME.conf" "tunnel_down keeps the config for persistence"
fi

# ------------------------------------------------------------------------------
t_begin "GRE / IPIP lifecycle"
gre_ok=0
ipip_ok=0
if ip tunnel add arta-probe-gre mode gre remote 10.99.99.2 local "$DETECTED_V4" ttl 64 >/dev/null 2>&1; then
    gre_ok=1
    ip tunnel del arta-probe-gre >/dev/null 2>&1 || true
fi
if ip tunnel add arta-probe-ipip mode ipip remote 10.99.99.2 local "$DETECTED_V4" ttl 64 >/dev/null 2>&1; then
    ipip_ok=1
    ip tunnel del arta-probe-ipip >/dev/null 2>&1 || true
fi

if [[ "$gre_ok" -ne 1 ]]; then
    t_skip "kernel GRE support is unavailable; skipping GRE lifecycle"
else
    config_valid
    arta_config_set TUNNEL_TYPE gre >/dev/null 2>&1
    arta_config_set TUN_NAME "$GRE_NAME" >/dev/null 2>&1
    arta_config_set TUN_MTU 1476 >/dev/null 2>&1
    t_assert_ok "tunnel_up creates the GRE interface" tunnel_up
    t_assert_ok "the GRE interface exists" arta_iface_exists "$GRE_NAME"
    t_assert_contains "$(ip -d link show dev "$GRE_NAME" 2>/dev/null)" "link/gre" "the interface really is a GRE tunnel"
    t_assert_contains "$(ip -4 -o addr show dev "$GRE_NAME" 2>/dev/null)" "10.234.234.1/30" "the GRE tunnel IPv4 address is assigned"
    t_assert_eq "1476" "$(cat "/sys/class/net/$GRE_NAME/mtu" 2>/dev/null)" "the GRE MTU is applied"
    t_assert_eq "2" "$(cat "/proc/sys/net/ipv4/conf/$GRE_NAME/rp_filter" 2>/dev/null)" "rp_filter is set to loose mode (2) for GRE"
    t_assert_match "$(ip tunnel show "$GRE_NAME" 2>/dev/null)" "key[[:space:]]+7" "the GRE key is configured"
    t_assert_ok "GRE tunnel_up is idempotent" tunnel_up
    t_assert_ok "the GRE interface survived a second tunnel_up" arta_iface_exists "$GRE_NAME"
    t_assert_ok "tunnel_down removes the GRE interface" tunnel_down
    if arta_iface_exists "$GRE_NAME"; then
        t_fail "the GRE interface still exists after tunnel_down"
    else
        t_ok "the GRE interface is gone after tunnel_down"
    fi
    t_assert_ok "GRE tunnel_down is idempotent" tunnel_down
fi

if [[ "$ipip_ok" -ne 1 ]]; then
    t_skip "kernel IPIP support is unavailable; skipping IPIP lifecycle"
else
    config_valid
    arta_config_set TUNNEL_TYPE ipip >/dev/null 2>&1
    arta_config_set TUN_NAME "$IPIP_NAME" >/dev/null 2>&1
    arta_config_set TUN_MTU 1476 >/dev/null 2>&1
    t_assert_ok "tunnel_up creates the IPIP interface" tunnel_up
    t_assert_ok "the IPIP interface exists" arta_iface_exists "$IPIP_NAME"
    t_assert_contains "$(ip -d link show dev "$IPIP_NAME" 2>/dev/null)" "link/ipip" "the interface really is an IPIP tunnel"
    t_assert_ok "IPIP tunnel_up is idempotent" tunnel_up
    t_assert_ok "tunnel_down removes the IPIP interface" tunnel_down
    if arta_iface_exists "$IPIP_NAME"; then
        t_fail "the IPIP interface still exists after tunnel_down"
    else
        t_ok "the IPIP interface is gone after tunnel_down"
    fi
fi

# ------------------------------------------------------------------------------
t_begin "unrelated interfaces are never touched"
if arta_iface_exists eth0; then
    config_valid
    arta_config_set TUNNEL_TYPE gre >/dev/null 2>&1
    arta_config_set TUN_NAME eth0 >/dev/null 2>&1
    t_assert_fail "tunnel_up refuses to reconfigure eth0" tunnel_up
    t_assert_ok "eth0 still exists after the refused tunnel_up" arta_iface_exists eth0
    tunnel_down >/dev/null 2>&1 || true
    t_assert_ok "eth0 still exists after tunnel_down" arta_iface_exists eth0
    t_assert_contains "$(ip -d link show dev eth0 2>/dev/null)" "link/ether" "eth0 is still an Ethernet interface"
else
    t_skip "eth0 not present; skipping unrelated-interface protection"
fi
config_valid

# ------------------------------------------------------------------------------
t_begin "systemd unit handling"
if arta_has_systemd; then
    t_assert_ok "tunnel_write_unit installs the unit" tunnel_write_unit
    t_assert_file "$UNIT_FILE" "arta-gateway-tunnel.service exists"
    unit_text="$(cat "$UNIT_FILE" 2>/dev/null)"
    t_assert_contains "$unit_text" "After=network-online.target" "the unit starts after network-online.target"
    t_assert_contains "$unit_text" "RemainAfterExit=yes" "the unit remains active after a oneshot run"
    t_assert_contains "$unit_text" "__tunnel-up" "ExecStart calls the tunnel-up verb"
    t_assert_contains "$unit_text" "__tunnel-down" "ExecStop calls the tunnel-down verb"
    t_assert_contains "$unit_text" "WantedBy=multi-user.target" "the unit is wanted by multi-user.target"
    t_assert_ok "tunnel_remove_unit removes the unit" tunnel_remove_unit
    if [[ -f "$UNIT_FILE" ]]; then t_fail "the unit file still exists after tunnel_remove_unit"; else t_ok "the unit file is removed"; fi
else
    t_assert_ok "tunnel_write_unit degrades gracefully without systemd" tunnel_write_unit
    if [[ -f "$UNIT_FILE" ]]; then
        unit_text="$(cat "$UNIT_FILE" 2>/dev/null)"
        t_assert_contains "$unit_text" "__tunnel-up" "the rendered unit references the tunnel-up verb"
        t_assert_contains "$unit_text" "RemainAfterExit=yes" "the rendered unit uses RemainAfterExit=yes"
    else
        t_skip "unit content (systemd is not running and no unit file was written)"
    fi
    t_assert_ok "tunnel_remove_unit degrades gracefully without systemd" tunnel_remove_unit
fi

# ------------------------------------------------------------------------------
t_report
