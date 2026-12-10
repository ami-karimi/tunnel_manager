#!/usr/bin/env bash
# ==============================================================================
# Functional tests for lib/mikrotik.sh (no root, no MikroTik, no network).
# Run: docker run --rm -v "$PWD:/w" -w /w arta-gateway-test bash tests/test_mikrotik.sh
# ==============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$HERE/lib/harness.sh"

t_setup_env
trap t_cleanup_env EXIT
t_source_all "$ROOT"

# Fixed, valid WireGuard-format keys (32-byte base64) so the tests do not need wg.
T_KEY1="gH/SkSeYRs/UVN2d6Cl0aAbJp1OBrY7T7fAUCL1qsVM="
T_KEY2="YODwEog9JADio/66+ydq0C0DHLlxexF5J8JEbJ11CWE="
T_KEY3="WI43J5TLuL0agII+lf/tdbOUzWCb9FuS9J8iF+tET30="
T_PRIVATE="PRIVATE-KEY-MUST-NOT-LEAK-0123456789abcdef"
T_IPSEC="IpsecSecret-DoNotLeak-987654321"

assert_not_contains() {
    local haystack="$1" needle="$2" msg="${3:-does not contain}"
    if [[ "$haystack" == *"$needle"* ]]; then
        t_fail "$msg (found [$needle])"
    else
        t_ok "$msg"
    fi
}

set_wg_config() {
    arta_config_set TUNNEL_TYPE wireguard
    arta_config_set TUN_NAME wg-arta
    arta_config_set TUN_MTU 1420
    arta_config_set TUN_IPV4_ENABLED 1
    arta_config_set LINUX_TUN_IP 10.200.200.1
    arta_config_set MIKROTIK_TUN_IP 10.200.200.2
    arta_config_set TUN_PREFIX 30
    arta_config_set TUN_IPV6_ENABLED 1
    arta_config_set LINUX_TUN_IP6 fd00:200:200::1
    arta_config_set MIKROTIK_TUN_IP6 fd00:200:200::2
    arta_config_set TUN_PREFIX6 64
    arta_config_set KEEPALIVE 25
    arta_config_set WG_LISTEN_PORT 51820
    arta_config_set WG_PEER_PORT 51820
    arta_config_set WG_PUBLIC_KEY "$T_KEY1"
    arta_config_set WG_PEER_PUBLIC_KEY "$T_KEY2"
    arta_config_set WG_PEER_PSK "$T_KEY3"
    arta_config_set WG_PEER_ENDPOINT mt.example.net
    arta_config_set PUBLIC_IP 203.0.113.5
    arta_config_set MSS_CLAMP 1
    arta_config_set MSS_VALUE 1360
    arta_config_set IPSEC_ENABLED 0
    arta_config_set IPSEC_PSK ""
    arta_config_set WG_PRIVATE_KEY "$T_PRIVATE"
}

set_gre_config() {
    arta_config_set TUNNEL_TYPE gre
    arta_config_set TUN_NAME gre-arta
    arta_config_set TUN_MTU 1420
    arta_config_set TUN_IPV4_ENABLED 1
    arta_config_set LINUX_TUN_IP 10.200.200.1
    arta_config_set MIKROTIK_TUN_IP 10.200.200.2
    arta_config_set TUN_PREFIX 30
    arta_config_set TUN_IPV6_ENABLED 0
    arta_config_set KEEPALIVE 25
    arta_config_set GRE_REMOTE 198.51.100.9
    arta_config_set GRE_LOCAL 203.0.113.5
    arta_config_set GRE_KEY 0
    arta_config_set GRE_TTL 64
    arta_config_set PUBLIC_IP 203.0.113.5
    arta_config_set MSS_CLAMP 1
    arta_config_set MSS_VALUE 1360
    arta_config_set IPSEC_ENABLED 0
    arta_config_set IPSEC_PSK ""
}

set_ipip_config() {
    arta_config_set TUNNEL_TYPE ipip
    arta_config_set TUN_NAME ipip-arta
    arta_config_set TUN_MTU 1420
    arta_config_set TUN_IPV4_ENABLED 1
    arta_config_set LINUX_TUN_IP 10.200.200.1
    arta_config_set MIKROTIK_TUN_IP 10.200.200.2
    arta_config_set TUN_PREFIX 30
    arta_config_set TUN_IPV6_ENABLED 0
    arta_config_set KEEPALIVE 25
    arta_config_set GRE_REMOTE 198.51.100.9
    arta_config_set GRE_LOCAL 203.0.113.5
    arta_config_set PUBLIC_IP 203.0.113.5
    arta_config_set MSS_CLAMP 1
    arta_config_set MSS_VALUE 1360
    arta_config_set IPSEC_ENABLED 0
    arta_config_set IPSEC_PSK ""
}

# ------------------------------------------------------------------------------
t_begin "mt_validate"
set_wg_config
t_assert_ok "valid WireGuard config validates for v7" mt_validate v7
t_assert_ok "a full RouterOS version string is accepted for v7" mt_validate 7.15.3
t_assert_fail "WireGuard is refused for the v6 dialect" mt_validate v6
t_assert_fail "a 6.x version string is refused for WireGuard" mt_validate 6.47.9
t_assert_fail "invalid target string is refused" mt_validate v9
TUNNEL_TYPE=vxlan
t_assert_fail "unknown tunnel type is refused" mt_validate v7
set_wg_config
arta_config_set WG_PEER_PUBLIC_KEY ""
t_assert_fail "missing WG_PEER_PUBLIC_KEY is refused" mt_validate v7
arta_config_set WG_PEER_PUBLIC_KEY "$T_KEY2"
arta_config_set PUBLIC_IP ""
t_assert_fail "missing PUBLIC_IP is refused" mt_validate v7
arta_config_set PUBLIC_IP 203.0.113.5
KEEPALIVE=9999
t_assert_fail "invalid KEEPALIVE is refused" mt_validate v7
KEEPALIVE=25
set_gre_config
arta_config_set IPSEC_ENABLED 1
t_assert_fail "IPsec without IPSEC_PSK is refused" mt_validate v7
arta_config_set IPSEC_PSK "$T_IPSEC"
t_assert_ok "IPsec with a PSK validates" mt_validate v7
arta_config_set IPSEC_ENABLED 0
arta_config_set IPSEC_PSK ""
GRE_KEY=5
t_assert_fail "nonzero GRE_KEY is refused for MikroTik interop" mt_validate v7
GRE_KEY=0

# ------------------------------------------------------------------------------
t_begin "mt_render v7 WireGuard"
set_wg_config
wg_out=""
wg_out="$(mt_render v7)"
wg_rc=$?
t_assert_eq "0" "$wg_rc" "mt_render v7 succeeds"
t_assert_contains "$wg_out" "/interface/wireguard add name=wg-arta listen-port=51820 mtu=1420 comment=arta-gateway" "WireGuard interface command"
t_assert_contains "$wg_out" "/interface/wireguard/peers add interface=wg-arta" "WireGuard peer command"
t_assert_contains "$wg_out" "allowed-address=10.200.200.1/32" "peer allowed-address is the Linux tunnel IP"
t_assert_contains "$wg_out" "allowed-address=10.200.200.1/32,fd00:200:200::1/128" "IPv6 allowed-address included when enabled"
t_assert_contains "$wg_out" "public-key=\"$T_KEY1\"" "Linux public key used as peer public-key"
t_assert_contains "$wg_out" "preshared-key=\"$T_KEY3\"" "preshared-key rendered when configured"
t_assert_contains "$wg_out" "endpoint-address=203.0.113.5" "peer endpoint is the Linux public IP"
t_assert_contains "$wg_out" "endpoint-port=51820" "peer endpoint port is the Linux listen port"
t_assert_contains "$wg_out" "persistent-keepalive=25s" "persistent keepalive is rendered"
t_assert_contains "$wg_out" "/ip/address add address=10.200.200.2/30 interface=wg-arta comment=arta-gateway" "MikroTik tunnel address"
t_assert_contains "$wg_out" "/ipv6/address add address=fd00:200:200::2/64 interface=wg-arta advertise=no" "IPv6 tunnel address"
t_assert_contains "$wg_out" "/ip/firewall/nat add chain=srcnat out-interface=ether1 action=masquerade comment=arta-gateway" "NAT masquerade on the WAN placeholder"
t_assert_contains "$wg_out" "new-mss=clamp-to-pmtu tcp-flags=syn protocol=tcp passthrough=yes" "MSS clamp rule"
assert_not_contains "$wg_out" "allowed-address=0.0.0.0/0" "allowed-address never becomes a default route"
default_routes="$(printf "%s\n" "$wg_out" | grep -E "^/ip/route add .*0\.0\.0\.0/0" || true)"
t_assert_eq "" "$default_routes" "no default route is emitted for the MikroTik"
v6_out="$(mt_render v6 2>/dev/null)"
v6_rc=$?
t_assert_eq "1" "$v6_rc" "WireGuard render for v6 fails"
t_assert_eq "" "$v6_out" "WireGuard render for v6 produces no commands"

# ------------------------------------------------------------------------------
t_begin "mt_render GRE"
set_gre_config
gre_out="$(mt_render v7)"
t_assert_contains "$gre_out" "/interface/gre add name=gre-arta remote-address=203.0.113.5" "GRE interface uses the Linux public endpoint"
t_assert_contains "$gre_out" "keepalive=25s,3" "GRE keepalive for v7"
t_assert_contains "$gre_out" "/ip/address add address=10.200.200.2/30 interface=gre-arta" "GRE tunnel address"
assert_not_contains "$gre_out" "ipsec-secret=" "no ipsec-secret when IPsec is disabled"
arta_config_set IPSEC_ENABLED 1
arta_config_set IPSEC_PSK "$T_IPSEC"
gre_ipsec="$(mt_render v7)"
t_assert_contains "$gre_ipsec" "ipsec-secret=\"$T_IPSEC\"" "ipsec-secret rendered when enabled"
t_assert_contains "$gre_ipsec" "allow-fast-path=no" "FastPath disabled with IPsec"
t_assert_contains "$gre_ipsec" "protocol=udp dst-port=500,4500" "IKE ports accepted on input"
gre_v6="$(mt_render v6)"
t_assert_contains "$gre_v6" "/interface/gre add name=gre-arta" "GRE renders in the v6 dialect"
t_assert_contains "$gre_v6" "gateway=10.200.200.1" "v6 route syntax example has no %interface suffix"
MT_WAN_IF=pppoe-out1-management
t_assert_ok "RouterOS WAN names longer than the Linux IFNAMSIZ are accepted" mt_validate v7
long_wan="$(mt_render v7)"
t_assert_contains "$long_wan" "out-interface=pppoe-out1-management" "custom WAN name is used in the NAT rule"
MT_WAN_IF=ether1
arta_config_set IPSEC_ENABLED 0
arta_config_set IPSEC_PSK ""

# ------------------------------------------------------------------------------
t_begin "mt_render IPIP"
set_ipip_config
ipip_out="$(mt_render v7)"
t_assert_contains "$ipip_out" "/interface/ipip add name=ipip-arta remote-address=203.0.113.5" "IPIP interface"
assert_not_contains "$ipip_out" "ipsec-secret=" "no ipsec-secret without IPsec"
assert_not_contains "$ipip_out" "keepalive=25s,3" "IPIP keepalive left unset for Linux by default"
t_assert_contains "$ipip_out" "protocol=ipencap" "IPIP firewall match uses ipencap"
ipip_v6="$(mt_render v6)"
t_assert_contains "$ipip_v6" "/interface/ipip add name=ipip-arta" "IPIP renders in the v6 dialect"
MT_IPIP_KEEPALIVE=1
ipip_ka="$(mt_render v7)"
t_assert_contains "$ipip_ka" "keepalive=25s,3" "IPIP keepalive opt-in works"
MT_IPIP_KEEPALIVE=0

# ------------------------------------------------------------------------------
t_begin "mt_render_import"
set_gre_config
rsc="$T_TMP/arta-test.rsc"
t_assert_ok "import file is written" mt_render_import "$rsc" v7
t_assert_file "$rsc" "import file exists"
t_assert_mode "$rsc" "600" "import file is mode 0600"
first="$(head -n 1 "$rsc")"
t_assert_match "$first" "^#" "import file starts with a comment"
rsc_body="$(cat "$rsc")"
t_assert_contains "$rsc_body" "/interface/gre add name=gre-arta" "import file contains the commands"
t_assert_contains "$rsc_body" "arta-gateway import file" "import file has the header block"
before="$(cksum "$rsc")"
t_assert_fail "existing import file is not overwritten by default" mt_render_import "$rsc" v7
after="$(cksum "$rsc")"
t_assert_eq "$before" "$after" "refused overwrite leaves the file unchanged"
ARTA_MT_OVERWRITE=1
t_assert_ok "ARTA_MT_OVERWRITE=1 allows replacing the file" mt_render_import "$rsc" v7
ARTA_MT_OVERWRITE=0
t_assert_fail "mt_render_import without a path is refused" mt_render_import
set_wg_config
t_assert_fail "WireGuard v6 import is refused" mt_render_import "$T_TMP/wg-v6.rsc" v6

# ------------------------------------------------------------------------------
t_begin "mt_save"
set_gre_config
arta_config_set IPSEC_ENABLED 1
arta_config_set IPSEC_PSK "$T_IPSEC"
t_assert_ok "mt_save writes the GRE artefacts" mt_save
mt_dir="$ARTA_ETC/mikrotik"
t_assert_file "$mt_dir/arta-mikrotik-v7.rsc" "v7 rsc exists"
t_assert_file "$mt_dir/arta-mikrotik-v6.rsc" "v6 rsc exists"
t_assert_file "$mt_dir/commands.txt" "commands.txt exists"
t_assert_file "$mt_dir/README.txt" "README.txt exists"
t_assert_mode "$mt_dir/arta-mikrotik-v7.rsc" "600" "v7 rsc is mode 0600"
t_assert_mode "$mt_dir/arta-mikrotik-v6.rsc" "600" "v6 rsc is mode 0600"
t_assert_mode "$mt_dir/commands.txt" "600" "commands.txt is mode 0600"
saved_v7="$(cat "$mt_dir/arta-mikrotik-v7.rsc")"
t_assert_contains "$saved_v7" "ipsec-secret=" "v7 rsc contains the GRE ipsec-secret"
saved_cmd="$(head -n 1 "$mt_dir/commands.txt")"
t_assert_match "$saved_cmd" "^/" "commands.txt starts with a command, not a comment"
readme="$(cat "$mt_dir/README.txt")"
assert_not_contains "$readme" "$T_IPSEC" "README.txt does not leak the IPsec PSK"
set_wg_config
t_assert_ok "mt_save writes the WireGuard artefacts" mt_save
v6_note="$(cat "$mt_dir/arta-mikrotik-v6.rsc")"
t_assert_match "$v6_note" "^#" "WireGuard v6 file is a comment-only notice"
t_assert_contains "$v6_note" "NOT available" "WireGuard v6 file explains the limitation"
readme_wg="$(cat "$mt_dir/README.txt")"
assert_not_contains "$readme_wg" "$T_KEY3" "README.txt does not leak the WireGuard PSK"
assert_not_contains "$readme_wg" "$T_PRIVATE" "README.txt does not leak the WireGuard private key"

# ------------------------------------------------------------------------------
t_begin "mt_render_summary"
set_wg_config
summary="$(mt_render_summary)"
t_assert_match "$summary" "[Hh]andshake" "summary mentions the WireGuard handshake check"
t_assert_match "$summary" "NAT" "summary mentions NAT verification"
t_assert_match "$summary" "Ping" "summary mentions the ping check"
t_assert_match "$summary" "Linux" "summary explains the Linux side"
t_assert_match "$summary" "table 1000" "summary names the policy routing table"
assert_not_contains "$summary" "$T_KEY3" "summary does not leak the WireGuard PSK"
assert_not_contains "$summary" "$T_PRIVATE" "summary does not leak the WireGuard private key"
set_gre_config
arta_config_set IPSEC_ENABLED 1
arta_config_set IPSEC_PSK "$T_IPSEC"
summary_ipsec="$(mt_render_summary)"
assert_not_contains "$summary_ipsec" "$T_IPSEC" "summary does not leak the IPsec PSK"
arta_config_set IPSEC_ENABLED 0
arta_config_set IPSEC_PSK ""

# ------------------------------------------------------------------------------
t_begin "mt_compat_warnings"
set_gre_config
w6="$(mt_compat_warnings 6.47.9)"
w6_rc=$?
t_assert_eq "0" "$w6_rc" "6.47.9 is usable for GRE"
t_assert_contains "$w6" "WireGuard is not available" "v6 warning mentions the missing WireGuard"
t_assert_contains "$w6" "6.44" "v6 warning mentions the 6.44 baseline"
w6old="$(mt_compat_warnings 6.20)"
t_assert_contains "$w6old" "older than 6.44" "old v6 warning"
t_assert_contains "$w6old" "keepalive" "old v6 warning mentions keepalive"
w70="$(mt_compat_warnings 7.0.5)"
t_assert_contains "$w70" "7.1" "7.0 warning mentions the 7.1 requirement"
w7="$(mt_compat_warnings 7.15.3)"
t_assert_contains "$w7" "preshared-key" "v7 warning documents WireGuard preshared-key support"
t_assert_contains "$w7" "MTU" "v7 warning includes MTU notes"
t_assert_fail "invalid version string is refused" mt_compat_warnings banana
t_assert_fail "missing version is refused" mt_compat_warnings ""
set_wg_config
w6wg="$(mt_compat_warnings 6.47.9 2>/dev/null)"
w6wg_rc=$?
t_assert_eq "1" "$w6wg_rc" "v6 is reported unusable for the configured WireGuard tunnel"
assert_not_contains "$w6wg" "$T_KEY3" "compat warnings do not leak the PSK"

# ------------------------------------------------------------------------------
t_begin "mt_requirements"
set_wg_config
req_all="$(mt_requirements)"
t_assert_contains "$req_all" "[wireguard]" "requirements list WireGuard"
t_assert_contains "$req_all" "[gre]" "requirements list GRE"
t_assert_contains "$req_all" "[ipip]" "requirements list IPIP"
t_assert_contains "$req_all" "7.1" "WireGuard requirements require 7.1+"
t_assert_contains "$req_all" "protocol 47" "GRE requirements mention protocol 47"
t_assert_contains "$req_all" "ipencap" "IPIP requirements mention ipencap"
t_assert_contains "$req_all" "EoIP" "requirements explain EoIP is not used"
req_gre="$(mt_requirements gre)"
t_assert_contains "$req_gre" "[gre]" "single-type requirements work"
assert_not_contains "$req_gre" "[ipip]" "single-type requirements do not list other types"
t_assert_fail "unknown requirements type is refused" mt_requirements vxlan

t_report