#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - tunnel lifecycle (WireGuard / GRE / IPIP)
#
# WireGuard : /etc/wireguard/<TUN>.conf with Table = off, started through
#             wg-quick@<TUN>.service, so wg-quick never installs routes.
# GRE/IPIP  : native ip tunnel links persisted by arta-gateway-tunnel.service.
# Public API (docs/CONTRACT.md section 5):
#   tunnel_validate, tunnel_type_info <type>, tunnel_propose_subnet,
#   tunnel_check_subnet <cidr>, tunnel_generate_keys, tunnel_render_conf,
#   tunnel_up, tunnel_down, tunnel_status, tunnel_test, tunnel_set_mtu,
#   tunnel_write_unit, tunnel_remove_unit, tunnel_supported_types
# ==============================================================================

TUNNEL_WG_DIR="${TUNNEL_WG_DIR:-/etc/wireguard}"
TUNNEL_UNIT_DIR="${TUNNEL_UNIT_DIR:-/etc/systemd/system}"
TUNNEL_SWANCTL_DIR="${TUNNEL_SWANCTL_DIR:-/etc/swanctl/conf.d}"
TUNNEL_RESERVED_IFACES="lo tunl0 gre0 gretap0 erspan0 sit0 ip6tnl0 ip6gre0 ip_vti0 ip6_vti0"
TUNNEL_MODULE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TUNNEL_TEMPLATE_DIR="${ARTA_ROOT}/templates/systemd"
[[ -f "${TUNNEL_TEMPLATE_DIR}/${ARTA_TUNNEL_UNIT}.service.in" ]] || TUNNEL_TEMPLATE_DIR="$(cd "${TUNNEL_MODULE_DIR}/../templates/systemd" 2>/dev/null && pwd)"
# Resolve the template directory relative to this file so tests and installed
# copies both work without relying on ARTA_ROOT.
TUNNEL_MODULE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TUNNEL_TEMPLATE_DIR="${ARTA_ROOT}/templates/systemd"
[[ -f "${TUNNEL_TEMPLATE_DIR}/${ARTA_TUNNEL_UNIT}.service.in" ]] || TUNNEL_TEMPLATE_DIR="$(cd "${TUNNEL_MODULE_DIR}/../templates/systemd" 2>/dev/null && pwd)"

tunnel_supported_types() { printf '%s' 'wireguard gre ipip'; }
tunnel_type_label() {
    case "${1:-}" in
        wireguard) printf 'WireGuard' ;;
        gre) printf 'GRE' ;;
        ipip) printf 'IPIP' ;;
        *) printf '%s' "${1:-unknown}" ;;
    esac
}
tunnel_default_mtu() {
    case "${1:-${TUNNEL_TYPE:-wireguard}}" in
        wireguard) if [[ "${TUN_IPV6_ENABLED:-0}" == "1" ]]; then printf '1400'; else printf '1420'; fi ;;
        gre) printf '1476' ;;
        ipip) printf '1480' ;;
        *) printf '1420' ;;
    esac
}
tunnel_effective_mtu() {
    local mtu="${TUN_MTU:-}"
    valid_mtu "$mtu" || mtu="$(tunnel_default_mtu "${TUNNEL_TYPE:-wireguard}")"
    printf '%s' "$mtu"
}
tunnel_conf_path() { printf '%s/%s.conf' "$TUNNEL_WG_DIR" "${TUN_NAME:-wg-arta}"; }

# Identify the kind of an existing link so teardown can refuse to delete
# interfaces this tool does not own (e.g. eth0).
tunnel_iface_kind() {
    local dev="${1:-}" detail
    arta_iface_exists "$dev" || { printf 'absent'; return 1; }
    detail="$(ip -d link show dev "$dev" 2>/dev/null)"
    case "$detail" in
        *wireguard*) printf 'wireguard'; return 0 ;;
        *ipip*) printf 'ipip'; return 0 ;;
        *"gre remote"*|*" gre "*) printf 'gre'; return 0 ;;
        *) printf 'other'; return 0 ;;
    esac
}

# Expand an IPv6 address to 32 hex nibbles (used for prefix comparison).
_tunnel_v6_expand() {
    local addr left right g i out="" missing
    local -a lg=() rg=()
    addr="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
    addr="${addr%%/*}"
    if [[ "$addr" == *"::"* ]]; then
        left="${addr%%::*}"; right="${addr#*::}"
    else
        left="$addr"; right=""
    fi
    [[ -n "$left" ]] && IFS=':' read -r -a lg <<<"$left"
    [[ -n "$right" ]] && IFS=':' read -r -a rg <<<"$right"
    missing=$(( 8 - ${#lg[@]} - ${#rg[@]} ))
    (( missing >= 0 )) || return 1
    for g in "${lg[@]}"; do out+="$(printf '%04x' "0x${g:-0}")" 2>/dev/null || return 1; done
    for ((i=0; i<missing; i++)); do out+="0000"; done
    for g in "${rg[@]}"; do out+="$(printf '%04x' "0x${g:-0}")" 2>/dev/null || return 1; done
    [[ ${#out} -eq 32 ]] || return 1
    printf '%s' "$out"
}

_tunnel_v6_same_prefix() {
    local a b prefix="${3:-64}" ha hb n
    ha="$(_tunnel_v6_expand "$1")" || return 1
    hb="$(_tunnel_v6_expand "$2")" || return 1
    n=$(( prefix / 4 ))
    [[ "${ha:0:n}" == "${hb:0:n}" ]]
}

tunnel_type_info() {
    local type="${1:-wireguard}"
    case "$type" in
        wireguard)
            cat <<'INFO'
WireGuard (recommended)
  What it is : modern UDP tunnel, key based, implemented in the Linux kernel.
  Security   : ChaCha20-Poly1305 + Curve25519, built-in replay protection,
               optional preshared key. No PSK needed for normal operation.
  Performance: line rate on most hardware, lowest CPU cost of an encrypted tunnel.
  Overhead   : ~60 bytes IPv4 (20 IP + 8 UDP + 32 WG), ~80 bytes IPv6.
  MTU        : 1420 safe default on a 1500-byte path (1400 with IPv6).
  Complexity : low - one keypair, one UDP port, no negotiation daemon.
  MikroTik   : RouterOS 7.1+ (WireGuard interface + peer). RouterOS 6 has none.
  Use when   : encrypted, fast, simple site-to-site connectivity is wanted.
  Avoid when : UDP/51820 is blocked and the port cannot be changed.
INFO
            ;;
        gre)
            cat <<'INFO'
GRE
  What it is : IP protocol 47 encapsulation, carries IPv4 and IPv6 payloads.
  Security   : NONE by itself. Enable IPsec (strongSwan / RouterOS ipsec-secret)
               or use it only over a trusted path.
  Performance: very high, no encryption cost.
  Overhead   : 24 bytes (20 new IP + 4 GRE), 4 more with a GRE key.
  MTU        : 1476 on a 1500-byte path.
  Complexity : low on Linux; keepalive and firewall details matter.
  MikroTik   : any supported RouterOS version; keepalive and IPsec supported.
  Use when   : IPv6 or multicast is needed over the tunnel and it can be protected.
  Avoid when : the path is untrusted and IPsec cannot be deployed.
INFO
            ;;
        ipip)
            cat <<'INFO'
IPIP
  What it is : IP protocol 4, IPv4 inside IPv4 only.
  Security   : NONE by itself. Use IPsec or a trusted path.
  Performance: highest throughput of all options.
  Overhead   : 20 bytes (outer IP header only).
  MTU        : 1480 on a 1500-byte path.
  Complexity : very low.
  MikroTik   : any supported RouterOS version.
  Use when   : IPv4-only private interconnect over a trusted path.
  Avoid when : IPv6 or encryption is needed, or protocol 4 is filtered.
INFO
            ;;
        eoip)
            cat <<'INFO'
EoIP is intentionally NOT offered.
  EoIP bridges Ethernet frames over IP (layer 2). This is a routed egress
  gateway: the Linux server must send IP packets to the MikroTik, which routes
  and NATs them. Bridging the server WAN into the router would leak layer-2
  traffic and break the isolation that protects SSH. Use WireGuard, GRE or IPIP.
INFO
            ;;
        *)
            arta_set_error "unknown tunnel type: $type"
            return 1
            ;;
    esac
    return 0
}

# --- subnet planning ----------------------------------------------------------
tunnel_local_networks() {
    # Exclude the tunnel's own address/route, otherwise an idempotent re-apply
    # would see its own /30 as a conflicting local network.
    local tun="${TUN_NAME:-wg-arta}"
    { ip -4 -o addr show 2>/dev/null | awk -v d="$tun" '$3 == "inet" && $2 != d {print $4}'
      ip -4 route show table all 2>/dev/null | awk -v d="dev $tun" 'index($0, d) == 0 && /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\// {print $1}'
    } | grep -vE '^0\.0\.0\.0/0$' | sort -u
}

tunnel_check_subnet() {
    local cidr="${1:-}" net iface_net rc=0
    valid_ipv4_cidr "$cidr" || { arta_set_error "invalid IPv4 CIDR: $cidr"; return 2; }
    net="$(ipv4_cidr_network "$cidr")"
    while IFS= read -r iface_net; do
        [[ -z "$iface_net" ]] && continue
        valid_ipv4_cidr "$iface_net" || continue
        [[ "$iface_net" == "$net" ]] && continue
        if ipv4_cidr_overlap "$net" "$iface_net"; then
            printf 'conflict: %s overlaps %s\n' "$net" "$iface_net"
            rc=1
        fi
    done < <(tunnel_local_networks)
    return "$rc"
}

tunnel_propose_subnet() {
    local i cidr
    for i in $(seq 0 255); do
        cidr="10.200.${i}.0/30"
        if tunnel_check_subnet "$cidr" >/dev/null 2>&1; then printf '%s' "$cidr"; return 0; fi
    done
    for i in $(seq 0 255); do
        cidr="172.31.${i}.0/30"
        if tunnel_check_subnet "$cidr" >/dev/null 2>&1; then printf '%s' "$cidr"; return 0; fi
    done
    return 1
}

tunnel_generate_keys() {
    arta_cmd_exists wg || { arta_set_error "wireguard-tools (wg) is not installed"; return 1; }
    local priv pub
    priv="$(wg genkey)" || { arta_set_error "wg genkey failed"; return 1; }
    pub="$(printf '%s' "$priv" | wg pubkey)" || { arta_set_error "wg pubkey failed"; return 1; }
    arta_config_set WG_PRIVATE_KEY "$priv" || return 1
    arta_config_set WG_PUBLIC_KEY "$pub" || return 1
    printf 'WireGuard public key: %s\n' "$pub"
    return 0
}

# --- validation ---------------------------------------------------------------
tunnel_validate() {
    local type="${TUNNEL_TYPE:-wireguard}" tun="${TUN_NAME:-}" rc=0 mtu psk
    case "$type" in
        wireguard|gre|ipip) : ;;
        *) arta_set_error "unsupported tunnel type: $type (supported: wireguard gre ipip)"; return 1 ;;
    esac
    if ! valid_ifname "$tun"; then
        arta_set_error "invalid tunnel interface name: '$tun'"; rc=1
    fi
    [[ "$tun" == "lo" ]] && { arta_set_error "the loopback cannot be a tunnel"; rc=1; }
    local reserved
    for reserved in $TUNNEL_RESERVED_IFACES; do
        [[ "$tun" == "$reserved" ]] && { arta_set_error "interface name '$tun' is reserved by the kernel"; rc=1; }
    done
    if arta_iface_exists "$tun"; then
        local detail
        detail="$(ip -d link show dev "$tun" 2>/dev/null)"
        case "$type" in
            wireguard) [[ "$detail" == *wireguard* ]] || { arta_set_error "interface $tun exists but is not a wireguard tunnel"; rc=1; } ;;
            gre) [[ "$detail" == *" gre "* || "$detail" == *"gre remote"* ]] || { arta_set_error "interface $tun exists but is not a GRE tunnel"; rc=1; } ;;
            ipip) [[ "$detail" == *ipip* || "$detail" == *"ipip remote"* ]] || { arta_set_error "interface $tun exists but is not an IPIP tunnel"; rc=1; } ;;
        esac
    fi

    if [[ -n "${TUN_MTU:-}" ]]; then
        mtu="${TUN_MTU}"
    else
        mtu="$(tunnel_default_mtu "$type")"
    fi
    if ! valid_mtu "$mtu"; then
        arta_set_error "invalid MTU: $mtu"; rc=1
    else
        case "$type" in
            wireguard) (( mtu >= 1280 && mtu <= 1500 )) || { arta_set_error "WireGuard MTU must be 1280-1500"; rc=1; } ;;
            gre) (( mtu >= 576 && mtu <= 1476 )) || { arta_set_error "GRE MTU must be 576-1476"; rc=1; } ;;
            ipip) (( mtu >= 576 && mtu <= 1480 )) || { arta_set_error "IPIP MTU must be 576-1480"; rc=1; } ;;
        esac
    fi
    [[ "${MSS_CLAMP:-1}" == "1" || "${FW_MSS_CLAMP:-1}" == "1" ]] || arta_warn "MSS clamping is disabled; large packets may black-hole inside the tunnel"

    if [[ "${TUN_IPV4_ENABLED:-1}" == "1" ]]; then
        valid_ipv4 "${LINUX_TUN_IP:-}" || { arta_set_error "LINUX_TUN_IP is not a valid IPv4 address"; rc=1; }
        valid_ipv4 "${MIKROTIK_TUN_IP:-}" || { arta_set_error "MIKROTIK_TUN_IP is not a valid IPv4 address"; rc=1; }
        valid_prefix4 "${TUN_PREFIX:-}" || { arta_set_error "TUN_PREFIX is not valid"; rc=1; }
        if valid_ipv4 "${LINUX_TUN_IP:-}" && valid_ipv4 "${MIKROTIK_TUN_IP:-}" && valid_prefix4 "${TUN_PREFIX:-}"; then
            [[ "${LINUX_TUN_IP}" == "${MIKROTIK_TUN_IP}" ]] && { arta_set_error "tunnel addresses must differ"; rc=1; }
            local lnet mnet
            lnet="$(ipv4_cidr_first "${LINUX_TUN_IP}/${TUN_PREFIX}")"
            mnet="$(ipv4_cidr_first "${MIKROTIK_TUN_IP}/${TUN_PREFIX}")"
            [[ "$lnet" == "$mnet" ]] || { arta_set_error "tunnel addresses are not in the same /${TUN_PREFIX} subnet"; rc=1; }
            if ! tunnel_check_subnet "${LINUX_TUN_IP}/${TUN_PREFIX}" >/dev/null 2>&1; then
                arta_set_error "tunnel subnet ${LINUX_TUN_IP}/${TUN_PREFIX} overlaps an existing local network"; rc=1
            fi
        fi
    fi
    if [[ "${TUN_IPV6_ENABLED:-0}" == "1" ]]; then
        valid_ipv6 "${LINUX_TUN_IP6:-}" || { arta_set_error "LINUX_TUN_IP6 is invalid"; rc=1; }
        valid_ipv6 "${MIKROTIK_TUN_IP6:-}" || { arta_set_error "MIKROTIK_TUN_IP6 is invalid"; rc=1; }
        valid_prefix6 "${TUN_PREFIX6:-}" || { arta_set_error "TUN_PREFIX6 is invalid"; rc=1; }
        if valid_ipv6 "${LINUX_TUN_IP6:-}" && valid_ipv6 "${MIKROTIK_TUN_IP6:-}" && valid_prefix6 "${TUN_PREFIX6:-}"; then
            if ! _tunnel_v6_same_prefix "${LINUX_TUN_IP6}" "${MIKROTIK_TUN_IP6}" "${TUN_PREFIX6}"; then
                arta_set_error "IPv6 tunnel endpoints are not in the same /${TUN_PREFIX6} subnet"
                rc=1
            fi
        fi
    fi

    case "$type" in
        wireguard)
            valid_wg_key "${WG_PRIVATE_KEY:-}" || { arta_set_error "WireGuard private key missing or invalid (generate keys first)"; rc=1; }
            valid_wg_key "${WG_PEER_PUBLIC_KEY:-}" || { arta_set_error "WireGuard peer (MikroTik) public key missing or invalid"; rc=1; }
            psk="${WG_PEER_PSK:-}"
            [[ -n "$psk" ]] && ! valid_wg_key "$psk" && { arta_set_error "WireGuard preshared key is invalid"; rc=1; }
            valid_port "${WG_LISTEN_PORT:-}" || { arta_set_error "WG_LISTEN_PORT is not a valid port"; rc=1; }
            if [[ ! "${WG_PEER_ENDPOINT:-}" =~ ^[A-Za-z0-9._-]+$ ]]; then
                arta_set_error "WG_PEER_ENDPOINT is missing or invalid"; rc=1
            fi
            valid_keepalive "${KEEPALIVE:-25}" || { arta_set_error "KEEPALIVE must be seconds (0-3600)"; rc=1; }
            ;;
        gre|ipip)
            valid_ipv4 "${GRE_REMOTE:-}" || { arta_set_error "GRE_REMOTE must be the MikroTik public IPv4"; rc=1; }
            [[ -n "${GRE_LOCAL:-}" ]] && ! valid_ipv4 "${GRE_LOCAL}" && { arta_set_error "GRE_LOCAL must be an IPv4 address"; rc=1; }
            if [[ "$type" == "gre" ]]; then
                valid_uint "${GRE_KEY:-0}" || { arta_set_error "GRE_KEY must be an unsigned integer"; rc=1; }
            fi
            valid_uint "${GRE_TTL:-64}" || { arta_set_error "GRE_TTL must be an unsigned integer"; rc=1; }
            ;;
    esac

    if [[ "${IPSEC_ENABLED:-0}" == "1" ]]; then
        if [[ "$type" == "wireguard" ]]; then
            arta_set_error "IPsec is not used with WireGuard (already encrypted)"; rc=1
        elif ! arta_cmd_exists swanctl; then
            arta_set_error "IPsec requested but strongSwan (swanctl) is not installed"; rc=1
        elif (( ${#IPSEC_PSK} < 8 )); then
            arta_set_error "IPSEC_PSK must be at least 8 characters"; rc=1
        fi
    fi
    return "$rc"
}

:

# --- render -------------------------------------------------------------------
tunnel_local_address() {
    if [[ -n "${GRE_LOCAL:-}" ]] && valid_ipv4 "${GRE_LOCAL}"; then
        printf '%s' "${GRE_LOCAL}"
    elif [[ -n "${PUBLIC_IP:-}" ]] && valid_ipv4 "${PUBLIC_IP}"; then
        printf '%s' "${PUBLIC_IP}"
    else
        local ifc
        ifc="$(arta_default_if)"
        [[ -n "$ifc" ]] && arta_iface_addr4 "$ifc" | cut -d/ -f1
    fi
}

tunnel_render_conf() {
    local tun mtu addrlist keepalive local_addr
    tun="${TUN_NAME:-wg-arta}"
    mtu="$(tunnel_effective_mtu)"
    case "${TUNNEL_TYPE:-wireguard}" in
        wireguard)
            addrlist="${LINUX_TUN_IP:-}/${TUN_PREFIX:-30}"
            [[ "${TUN_IPV6_ENABLED:-0}" == "1" ]] && addrlist+=",${LINUX_TUN_IP6:-}/${TUN_PREFIX6:-64}"
            keepalive="${KEEPALIVE:-25}"
            keepalive="$(printf '%s' "$keepalive" | tr -cd '0-9')"
            [[ -n "$keepalive" ]] || keepalive=25
            printf '# Generated by arta-gateway - do not edit; manage it through arta-gateway\n'
            printf '[Interface]\n'
            printf 'PrivateKey = %s\n' "${WG_PRIVATE_KEY:-}"
            printf 'Address = %s\n' "$addrlist"
            printf 'ListenPort = %s\n' "${WG_LISTEN_PORT:-51820}"
            printf 'MTU = %s\n' "$mtu"
            printf 'Table = off\n'
            printf 'SaveConfig = false\n'
            printf '\n'
            printf '[Peer]\n'
            printf 'PublicKey = %s\n' "${WG_PEER_PUBLIC_KEY:-}"
            [[ -n "${WG_PEER_PSK:-}" ]] && printf 'PresharedKey = %s\n' "${WG_PEER_PSK}"
            printf 'AllowedIPs = 0.0.0.0/0, ::/0\n'
            printf 'Endpoint = %s:%s\n' "${WG_PEER_ENDPOINT:-}" "${WG_PEER_PORT:-${WG_LISTEN_PORT:-51820}}"
            printf 'PersistentKeepalive = %s\n' "$keepalive"
            ;;
        gre|ipip)
            local mode="${TUNNEL_TYPE}"
            local_addr="$(tunnel_local_address)"
            printf '# Generated by arta-gateway - executed by tunnel_up\n'
            printf 'ip tunnel add %s mode %s remote %s local %s ttl %s' \
                "$tun" "$mode" "${GRE_REMOTE:-}" "$local_addr" "${GRE_TTL:-64}"
            if [[ "$mode" == "gre" ]] && (( ${GRE_KEY:-0} > 0 )); then
                printf ' key %s' "${GRE_KEY}"
            fi
            printf '\n'
            printf 'ip link set %s mtu %s up\n' "$tun" "$mtu"
            printf 'ip addr replace %s/%s dev %s\n' "${LINUX_TUN_IP:-}" "${TUN_PREFIX:-30}" "$tun"
            [[ "${TUN_IPV6_ENABLED:-0}" == "1" ]] && printf 'ip -6 addr replace %s/%s dev %s\n' "${LINUX_TUN_IP6:-}" "${TUN_PREFIX6:-64}" "$tun"
            printf 'sysctl -w net.ipv4.conf.%s.rp_filter=2\n' "$tun"
            printf 'sysctl -w net.ipv4.conf.%s.accept_local=1\n' "$tun"
            ;;
        *)
            arta_set_error "unsupported tunnel type"
            return 1
            ;;
    esac
    return 0
}

# --- up / down ----------------------------------------------------------------
tunnel_wait_ready() {
    local tun="${TUN_NAME:-wg-arta}" i addr
    for i in $(seq 1 20); do
        if arta_iface_exists "$tun" && arta_iface_up "$tun"; then
            addr="$(arta_iface_addr4 "$tun")"
            if [[ -n "$addr" ]] || [[ "${TUN_IPV4_ENABLED:-1}" != "1" ]]; then
                return 0
            fi
        fi
        sleep 0.5
    done
    return 1
}

tunnel_wg_up() {
    arta_cmd_exists wg || { arta_set_error "wireguard-tools is not installed"; return 1; }
    arta_cmd_exists wg-quick || { arta_set_error "wg-quick is not installed"; return 1; }
    local tun conf
    tun="${TUN_NAME:-wg-arta}"
    conf="$(tunnel_conf_path)"
    arta_ensure_dir "$TUNNEL_WG_DIR" 0700 || return 1
    tunnel_render_conf | arta_atomic_write "$conf" 0600 || { arta_set_error "cannot write $conf"; return 1; }

    if arta_iface_exists "$tun"; then
        # Recover an interface that exists but is down (e.g. after a link flap)
        # without asking wg-quick to recreate it.
        arta_iface_up "$tun" || arta_run "bring ${tun} administratively up" ip link set dev "$tun" up || true
        if [[ -z "$(arta_iface_addr4 "$tun")" && "${TUN_IPV4_ENABLED:-1}" == "1" ]]; then
            arta_run "restore tunnel address" ip addr replace "${LINUX_TUN_IP}/${TUN_PREFIX:-30}" dev "$tun" || true
        fi
        if tunnel_wait_ready; then
            arta_info "WireGuard interface ${tun} is up"
            arta_config_set TUN_STATE up 1 >/dev/null 2>&1 || true
            return 0
        fi
        arta_set_error "existing interface ${tun} could not be brought up"
        return 1
    fi
    if arta_has_systemd; then
        arta_run "start wg-quick@${tun}" systemctl enable --now "wg-quick@${tun}.service" || {
            arta_set_error "systemctl could not start wg-quick@${tun}.service"
            return 1
        }
    else
        arta_run "bring up WireGuard ${tun}" wg-quick up "$conf" || {
            arta_set_error "wg-quick up failed (see log)"
            return 1
        }
    fi
    if ! tunnel_wait_ready; then
        arta_set_error "interface ${tun} did not become ready"
        return 1
    fi
    arta_config_set TUN_STATE up 1 >/dev/null 2>&1 || true
    arta_ok "WireGuard tunnel ${tun} is up (MTU $(tunnel_effective_mtu))"
    return 0
}

tunnel_link_up() {
    local tun type mtu remote local_addr i
    tun="${TUN_NAME:-wg-arta}"
    type="${TUNNEL_TYPE}"
    mtu="$(tunnel_effective_mtu)"
    remote="${GRE_REMOTE:-}"
    local_addr="$(tunnel_local_address)"
    if [[ -z "$local_addr" ]]; then
        arta_set_error "cannot determine the local public IPv4 (set GRE_LOCAL)"
        return 1
    fi
    if arta_iface_exists "$tun"; then
        arta_info "tunnel interface ${tun} exists; refreshing addresses and MTU"
    else
        local -a addargs=(ip tunnel add "$tun" mode "$type" remote "$remote" local "$local_addr" ttl "${GRE_TTL:-64}")
        if [[ "$type" == "gre" ]] && (( ${GRE_KEY:-0} > 0 )); then
            addargs+=(key "${GRE_KEY}")
        fi
        arta_run "create ${type} tunnel ${tun} -> ${remote}" "${addargs[@]}" || {
            arta_set_error "ip tunnel add failed"
            return 1
        }
    fi
    arta_run "set ${tun} mtu/up" ip link set dev "$tun" mtu "$mtu" up || return 1
    arta_run "assign tunnel address" ip addr replace "${LINUX_TUN_IP}/${TUN_PREFIX:-30}" dev "$tun" || return 1
    if [[ "${TUN_IPV6_ENABLED:-0}" == "1" ]]; then
        arta_run "assign tunnel ipv6 address" ip -6 addr replace "${LINUX_TUN_IP6}/${TUN_PREFIX6:-64}" dev "$tun" || return 1
    fi
    for i in 1 2 3; do
        arta_iface_up "$tun" && break
        sleep 0.5
    done
    sysctl -qw "net.ipv4.conf.${tun}.rp_filter=2" 2>/dev/null || true
    sysctl -qw "net.ipv4.conf.${tun}.accept_local=1" 2>/dev/null || true
    sysctl -qw "net.ipv4.conf.${tun}.disable_policy=0" 2>/dev/null || true

    if [[ "${IPSEC_ENABLED:-0}" == "1" ]]; then
        tunnel_ipsec_apply || arta_warn "IPsec could not be applied; the tunnel remains unencrypted"
    fi
    tunnel_write_unit >/dev/null 2>&1 || arta_warn "tunnel unit could not be installed"
    arta_config_set TUN_STATE up 1 >/dev/null 2>&1 || true
    arta_ok "${type} tunnel ${tun} is up (MTU ${mtu})"
    return 0
}

tunnel_up() {
    tunnel_validate || return 1
    case "${TUNNEL_TYPE:-wireguard}" in
        wireguard) tunnel_wg_up ;;
        gre|ipip) tunnel_link_up ;;
        *) arta_set_error "unsupported tunnel type"; return 1 ;;
    esac
}

tunnel_down() {
    local tun
    tun="${TUN_NAME:-wg-arta}"
    case "${TUNNEL_TYPE:-wireguard}" in
        wireguard)
            local conf
            conf="$(tunnel_conf_path)"
            if arta_iface_exists "$tun" && [[ "$(tunnel_iface_kind "$tun")" != "wireguard" ]]; then
                arta_err "refusing to stop ${tun}: it is not a wireguard interface"
                return 1
            fi
            if arta_has_systemd && systemctl is-active --quiet "wg-quick@${tun}.service" 2>/dev/null; then
                arta_run "stop wg-quick@${tun}" systemctl stop "wg-quick@${tun}.service" || true
            elif arta_cmd_exists wg-quick && [[ -f "$conf" ]] && arta_iface_exists "$tun"; then
                arta_run "bring down WireGuard ${tun}" wg-quick down "$conf" || true
            fi
            ;;
        gre|ipip)
            if [[ "${IPSEC_ENABLED:-0}" == "1" ]]; then
                tunnel_ipsec_remove >/dev/null 2>&1 || true
            fi
            if arta_iface_exists "$tun"; then
                if [[ "$(tunnel_iface_kind "$tun")" != "${TUNNEL_TYPE}" ]]; then
                    arta_err "refusing to delete ${tun}: it is not an ${TUNNEL_TYPE} tunnel"
                    return 1
                fi
                arta_run "delete tunnel ${tun}" ip link del "$tun" || true
            fi
            ;;
    esac
    arta_config_set TUN_STATE down 1 >/dev/null 2>&1 || true
    arta_info "tunnel ${tun} is down (configuration kept)"
    return 0
}

# --- status / test ------------------------------------------------------------
tunnel_status() {
    local tun type mtu state addr6 hs now age ep
    tun="${TUN_NAME:-wg-arta}"
    type="${TUNNEL_TYPE:-wireguard}"
    printf 'tunnel type        : %s (%s)\n' "$(tunnel_type_label "$type")" "$type"
    printf 'interface name     : %s\n' "$tun"
    if ! arta_iface_exists "$tun"; then
        printf 'interface state    : ABSENT\n'
        printf 'configured IPs     : %s/%s -> %s\n' "${LINUX_TUN_IP:-}" "${TUN_PREFIX:-30}" "${MIKROTIK_TUN_IP:-}"
        printf 'MTU (configured)   : %s\n' "$(tunnel_effective_mtu)"
        [[ "${IPSEC_ENABLED:-0}" == "1" ]] && printf 'IPsec              : enabled (strongSwan)\n'
        return 1
    fi
    state="$(cat "/sys/class/net/${tun}/operstate" 2>/dev/null || echo unknown)"
    printf 'interface state    : %s\n' "$state"
    printf 'addresses          : %s\n' "$(ip -4 -o addr show dev "$tun" 2>/dev/null | awk '{print $4}' | paste -sd, -)"
    addr6="$(ip -6 -o addr show dev "$tun" scope global 2>/dev/null | awk '{print $4}' | paste -sd, -)"
    [[ -n "$addr6" ]] && printf 'ipv6 addresses     : %s\n' "$addr6"
    mtu="$(cat "/sys/class/net/${tun}/mtu" 2>/dev/null || echo unknown)"
    printf 'MTU                : %s\n' "$mtu"
    printf 'RX/TX bytes        : %s / %s\n' \
        "$(cat "/sys/class/net/${tun}/statistics/rx_bytes" 2>/dev/null || echo 0)" \
        "$(cat "/sys/class/net/${tun}/statistics/tx_bytes" 2>/dev/null || echo 0)"
    printf 'RX/TX packets      : %s / %s\n' \
        "$(cat "/sys/class/net/${tun}/statistics/rx_packets" 2>/dev/null || echo 0)" \
        "$(cat "/sys/class/net/${tun}/statistics/tx_packets" 2>/dev/null || echo 0)"
    if [[ "$type" == "wireguard" ]] && arta_cmd_exists wg; then
        hs="$(wg show "$tun" latest-handshakes 2>/dev/null | awk 'NR==1 {print $2}')"
        now="$(date +%s)"
        if [[ -n "$hs" && "$hs" != "0" ]]; then
            age=$((now - hs))
            printf 'last handshake     : %s ago\n' "$(arta_duration_human "$age")"
        else
            printf 'last handshake     : never (peer not reachable yet)\n'
        fi
        ep="$(wg show "$tun" endpoints 2>/dev/null | awk 'NR==1 {print $2}')"
        [[ -n "$ep" ]] && printf 'peer endpoint      : %s\n' "$ep"
        printf 'expected endpoint  : %s:%s\n' "${WG_PEER_ENDPOINT:-unset}" "${WG_PEER_PORT:-${WG_LISTEN_PORT:-51820}}"
        printf 'transfer           : %s received, %s sent\n' \
            "$(wg show "$tun" transfer 2>/dev/null | awk 'NR==1 {print $2}')" \
            "$(wg show "$tun" transfer 2>/dev/null | awk 'NR==1 {print $3}')"
    elif [[ "$type" != "wireguard" ]]; then
        ip -d tunnel show dev "$tun" 2>/dev/null | sed 's/^/tunnel detail      : /'
        [[ "${IPSEC_ENABLED:-0}" == "1" ]] && printf 'IPsec              : enabled (strongSwan)\n'
    fi
    return 0
}

tunnel_test() {
    local tun target rc=0 out
    tun="${TUN_NAME:-wg-arta}"
    target="${MIKROTIK_TUN_IP:-}"
    printf 'Tunnel connectivity test\n------------------------\n'
    if ! arta_iface_exists "$tun"; then
        printf 'interface %s is absent; bring the tunnel up first\n' "$tun"
        return 1
    fi
    if [[ -z "$target" ]]; then
        printf 'MIKROTIK_TUN_IP is not configured\n'
        return 1
    fi
    if out="$(ping -c 3 -W 2 "$target" 2>&1)"; then
        printf 'ping %s : OK\n' "$target"
        printf '%s\n' "$out" | tail -n 2 | sed 's/^/  /'
    else
        printf 'ping %s : FAILED\n' "$target"
        printf '  hints: MikroTik tunnel address set? peer key/allowed-address correct?\n'
        printf '         firewall allows the tunnel protocol? MTU too large?\n'
        rc=1
    fi
    if [[ "${TUN_IPV6_ENABLED:-0}" == "1" && -n "${MIKROTIK_TUN_IP6:-}" ]]; then
        if ping -6 -c 2 -W 2 "${MIKROTIK_TUN_IP6}" >/dev/null 2>&1; then
            printf 'ping6 %s : OK\n' "${MIKROTIK_TUN_IP6}"
        else
            printf 'ping6 %s : FAILED\n' "${MIKROTIK_TUN_IP6}"
            rc=1
        fi
    fi
    return "$rc"
}

# --- settings -----------------------------------------------------------------
tunnel_set_mtu() {
    local mtu="${1:-}" tun type
    tun="${TUN_NAME:-wg-arta}"
    type="${TUNNEL_TYPE:-wireguard}"
    if ! valid_mtu "$mtu"; then
        arta_set_error "MTU must be a number between 576 and 9000"
        return 1
    fi
    case "$type" in
        wireguard) (( mtu >= 1280 && mtu <= 1500 )) || { arta_set_error "WireGuard MTU must be 1280-1500"; return 1; } ;;
        gre) (( mtu <= 1476 )) || { arta_set_error "GRE MTU must be <= 1476"; return 1; } ;;
        ipip) (( mtu <= 1480 )) || { arta_set_error "IPIP MTU must be <= 1480"; return 1; } ;;
    esac
    arta_config_set TUN_MTU "$mtu" || return 1
    if arta_iface_exists "$tun"; then
        arta_run "apply MTU $mtu to $tun" ip link set dev "$tun" mtu "$mtu" || return 1
    fi
    if [[ "$type" == "wireguard" ]]; then
        local conf
        conf="$(tunnel_conf_path)"
        if [[ -f "$conf" ]]; then
            tunnel_render_conf | arta_atomic_write "$conf" 0600 || arta_warn "could not rewrite $conf"
        fi
    fi
    arta_ok "MTU set to $mtu"
    return 0
}

tunnel_render_unit() {
    local tpl="${TUNNEL_TEMPLATE_DIR}/${ARTA_TUNNEL_UNIT}.service.in"
    [[ -f "$tpl" ]] || { arta_set_error "missing tunnel unit template: $tpl"; return 1; }
    sed -e "s|@BIN@|${ARTA_BIN}|g" -e "s|@ROOT@|${ARTA_ROOT}|g" "$tpl"
}

tunnel_write_unit() {
    local tpl dest
    tpl="${TUNNEL_TEMPLATE_DIR}/${ARTA_TUNNEL_UNIT}.service.in"
    [[ -f "$tpl" ]] || { arta_set_error "missing tunnel unit template"; return 1; }
    if ! arta_has_systemd; then
        arta_ensure_dir "${ARTA_STATE}/systemd-preview" 0700
        tunnel_render_unit | arta_atomic_write "${ARTA_STATE}/systemd-preview/${ARTA_TUNNEL_UNIT}.service" 0644 || return 1
        arta_debug "systemd is not running; tunnel unit preview written"
        return 0
    fi
    dest="${TUNNEL_UNIT_DIR}/${ARTA_TUNNEL_UNIT}.service"
    tunnel_render_unit | arta_atomic_write "$dest" 0644 || return 1
    arta_run "reload systemd" systemctl daemon-reload || return 1
    arta_run "enable ${ARTA_TUNNEL_UNIT}" systemctl enable "${ARTA_TUNNEL_UNIT}.service" || return 1
    return 0
}

tunnel_remove_unit() {
    local tun="${TUN_NAME:-wg-arta}"
    if arta_has_systemd; then
        systemctl disable --now "wg-quick@${tun}.service" >/dev/null 2>&1 || true
        systemctl disable --now "${ARTA_TUNNEL_UNIT}.service" >/dev/null 2>&1 || true
        rm -f "${TUNNEL_UNIT_DIR}/${ARTA_TUNNEL_UNIT}.service" 2>/dev/null || true
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    rm -f "${ARTA_STATE}/systemd-preview/${ARTA_TUNNEL_UNIT}.service" 2>/dev/null || true
    arta_info "tunnel persistence units removed"
    return 0
}

# --- optional IPsec for GRE/IPIP ---------------------------------------------
tunnel_ipsec_render() {
    local local_addr remote psk proto
    local_addr="$(tunnel_local_address)"
    remote="${GRE_REMOTE:-}"
    psk="${IPSEC_PSK:-}"
    proto="${TUNNEL_TYPE:-gre}"
    cat <<CONF
# Generated by arta-gateway - IPsec transport protection for the ${proto} tunnel.
# The MikroTik side needs a matching mode=transport policy/proposal.
connections {
    arta-gateway-${proto} {
        version = 2
        local_addrs = ${local_addr}
        remote_addrs = ${remote}
        proposals = aes256-sha256-modp2048
        local { auth = psk; id = ${local_addr} }
        remote { auth = psk; id = ${remote} }
        children {
            arta-gateway-${proto} {
                mode = transport
                local_ts = dynamic[${proto}]
                remote_ts = dynamic[${proto}]
                esp_proposals = aes256-sha256
                start_action = trap
            }
        }
        dpd_delay = 30s
    }
}
secrets {
    ike-arta-gateway {
        id = ${remote}
        secret = "${psk}"
    }
}
CONF
}

tunnel_ipsec_apply() {
    arta_cmd_exists swanctl || { arta_set_error "strongSwan (swanctl) is not installed"; return 1; }
    arta_ensure_dir "$TUNNEL_SWANCTL_DIR" 0750 || return 1
    tunnel_ipsec_render | arta_atomic_write "${TUNNEL_SWANCTL_DIR}/arta-gateway.conf" 0600 || return 1
    arta_run "load strongSwan configuration" swanctl --load-all || {
        arta_set_error "swanctl --load-all reported an error"
        return 1
    }
    arta_ok "IPsec transport policy installed for ${TUNNEL_TYPE}"
    return 0
}

tunnel_ipsec_remove() {
    local f="${TUNNEL_SWANCTL_DIR}/arta-gateway.conf"
    [[ -f "$f" ]] || return 0
    rm -f "$f" 2>/dev/null || true
    arta_cmd_exists swanctl && swanctl --load-all >/dev/null 2>&1 || true
    arta_info "IPsec policy removed"
    return 0
}

:
