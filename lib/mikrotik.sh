#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - MikroTik RouterOS v6/v7 configuration generator
#
# The tool NEVER connects to or changes the MikroTik. It only renders RouterOS
# commands from the Linux-side configuration; the operator reviews and applies
# them (paste into the terminal or /import).
#
# Public API (docs/CONTRACT.md section 5):
#   mt_validate [target]             validate config; target v6/v7 or a version
#   mt_render <v6|v7>                full RouterOS script, one command per line
#   mt_render_import <path> [v6|v7]  write an importable .rsc file (mode 0600)
#   mt_render_summary                human readable checklist (never shows secrets)
#   mt_save                          write artefacts under $ARTA_ETC/mikrotik
#   mt_compat_warnings <version>     version specific warnings (0 ok / 1 unusable)
#   mt_requirements [type]           RouterOS features/packages/ports per type
#
# Side effects: mt_render_import writes the explicitly given path, mt_save writes
# $ARTA_ETC/mikrotik/{arta-mikrotik-v7.rsc,arta-mikrotik-v6.rsc,commands.txt,
# README.txt}. Nothing outside those paths is touched; there is nothing to tear
# down because no network or router state is modified.
#
# Overridable tunables (environment, documented in templates/mikrotik/README.md):
#   MT_WAN_IF             RouterOS WAN interface for NAT/input rules (ether1)
#   MT_GRE_KEEPALIVE      1 = emit GRE keepalive (default 1)
#   MT_IPIP_KEEPALIVE     1 = emit IPIP keepalive (default 0; Linux does not answer)
#   MT_KEEPALIVE_RETRIES  keepalive retry count (default 3, allowed 1..10)
#   MT_INPUT_FILTER       1 = emit additive input accept for the tunnel (default 1)
#   MT_TUNNEL_LOCAL_IP    optional local-address for GRE/IPIP (empty = RouterOS picks)
#   ARTA_MT_OVERWRITE     1 = allow mt_render_import to replace an existing file
# ==============================================================================

MT_WAN_IF="${MT_WAN_IF:-ether1}"
MT_GRE_KEEPALIVE="${MT_GRE_KEEPALIVE:-1}"
MT_IPIP_KEEPALIVE="${MT_IPIP_KEEPALIVE:-0}"
MT_KEEPALIVE_RETRIES="${MT_KEEPALIVE_RETRIES:-3}"
MT_INPUT_FILTER="${MT_INPUT_FILTER:-1}"
MT_TUNNEL_LOCAL_IP="${MT_TUNNEL_LOCAL_IP:-}"
ARTA_MT_OVERWRITE="${ARTA_MT_OVERWRITE:-0}"

# ==============================================================================
# Internal helpers
# ==============================================================================
_mt_fail() {
    ARTA_LAST_ERROR="$*"
    arta_err "$*"
    return 1
}

# Echo v6/v7 for a dialect or a RouterOS version string; 1 when unrecognised.
_mt_dialect_of() {
    local v="${1:-}"
    v="$(arta_lower "$v")"
    v="${v#v}"
    [[ "$v" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || return 1
    case "${v%%.*}" in
        6) printf "v6" ;;
        7) printf "v7" ;;
        *) return 1 ;;
    esac
}

# Quote a value for RouterOS (double quotes, backslash and quote escaped).
_mt_quote() {
    local s="$1" bs dq
    bs="$(printf "\134")"
    dq="$(printf "\042")"
    s="${s//"$bs"/"$bs$bs"}"
    s="${s//"$dq"/"$bs$dq"}"
    printf "\"%s\"" "$s"
}

# KEEPALIVE may be stored as "25" or "25s"; echo the integer part.
_mt_keepalive_secs() {
    local k="${1:-25}"
    k="${k%s}"
    valid_uint "$k" || return 1
    printf "%s" "$k"
}

_mt_valid_endpoint() {
    valid_ipv4 "${1:-}" || valid_hostname "${1:-}"
}

# RouterOS interface names may be longer than the Linux IFNAMSIZ (15);
# allow up to 63 safe characters but never spaces or shell metacharacters.
_mt_valid_ros_name() {
    local n="${1:-}"
    [[ "$n" =~ ^[A-Za-z0-9_.-]{1,63}$ ]] || return 1
    [[ "$n" != "." && "$n" != ".." ]]
}

_mt_use4() { [[ "$(arta_bool "${TUN_IPV4_ENABLED:-0}")" == "1" ]]; }
_mt_use6() { [[ "$(arta_bool "${TUN_IPV6_ENABLED:-0}")" == "1" ]]; }

# Public address of the Linux server as seen by the MikroTik.
_mt_linux_public() {
    local p="${PUBLIC_IP:-}"
    if [[ -z "$p" && "${TUNNEL_TYPE:-}" != "wireguard" ]]; then
        p="${GRE_LOCAL:-}"
    fi
    printf "%s" "$p"
}

# Public address of the MikroTik as configured on the Linux side.
_mt_peer_public() {
    if [[ "${TUNNEL_TYPE:-}" == "wireguard" ]]; then
        printf "%s" "${WG_PEER_ENDPOINT:-}"
    else
        printf "%s" "${GRE_REMOTE:-}"
    fi
}

# Join the configured tunnel addresses for the human readable report.
_mt_linux_tunnel_addrs() {
    local out="" item
    if _mt_use4 && [[ -n "${LINUX_TUN_IP:-}" ]]; then out="${LINUX_TUN_IP}/${TUN_PREFIX:-30}"; fi
    if _mt_use6 && [[ -n "${LINUX_TUN_IP6:-}" ]]; then
        item="${LINUX_TUN_IP6}/${TUN_PREFIX6:-64}"
        out="${out:+${out}, }${item}"
    fi
    printf "%s" "$out"
}

_mt_mikrotik_tunnel_addrs() {
    local out="" item
    if _mt_use4 && [[ -n "${MIKROTIK_TUN_IP:-}" ]]; then out="${MIKROTIK_TUN_IP}/${TUN_PREFIX:-30}"; fi
    if _mt_use6 && [[ -n "${MIKROTIK_TUN_IP6:-}" ]]; then
        item="${MIKROTIK_TUN_IP6}/${TUN_PREFIX6:-64}"
        out="${out:+${out}, }${item}"
    fi
    printf "%s" "$out"
}

_mt_ping_target() {
    if _mt_use4 && [[ -n "${LINUX_TUN_IP:-}" ]]; then
        printf "%s" "$LINUX_TUN_IP"
    else
        printf "%s" "${LINUX_TUN_IP6:-}"
    fi
}

# ==============================================================================
# Validation
# ==============================================================================
mt_validate() {
    local target="${1:-v7}" dialect use4 use6 retries ka linux_public psk local_ip
    ARTA_LAST_ERROR=""
    dialect="$(_mt_dialect_of "$target")" || {
        _mt_fail "Invalid RouterOS target '$target' (expected v6, v7 or a 6.x/7.x version)"
        return 1
    }
    case "${TUNNEL_TYPE:-}" in
        wireguard|gre|ipip) ;;
        *)
            _mt_fail "Unsupported TUNNEL_TYPE '${TUNNEL_TYPE:-}' (expected wireguard, gre or ipip)"
            return 1
            ;;
    esac
    if ! valid_ifname "${TUN_NAME:-}"; then
        _mt_fail "TUN_NAME '${TUN_NAME:-}' is not a valid interface name"
        return 1
    fi
    if ! valid_mtu "${TUN_MTU:-}"; then
        _mt_fail "TUN_MTU '${TUN_MTU:-}' is not valid (expected 576..9000)"
        return 1
    fi
    if ! _mt_valid_ros_name "${MT_WAN_IF:-}"; then
        _mt_fail "MT_WAN_IF '${MT_WAN_IF:-}' is not a valid RouterOS interface name (WAN placeholder)"
        return 1
    fi
    retries="${MT_KEEPALIVE_RETRIES:-}"
    if ! valid_uint "$retries" || (( 10#$retries < 1 || 10#$retries > 10 )); then
        _mt_fail "MT_KEEPALIVE_RETRIES '$retries' must be an integer from 1 to 10"
        return 1
    fi
    ka="${KEEPALIVE:-25}"
    if ! valid_keepalive "$ka"; then
        _mt_fail "KEEPALIVE '$ka' is not valid (expected seconds, 0..3600, optional s)"
        return 1
    fi
    use4="$(arta_bool "${TUN_IPV4_ENABLED:-0}")"
    use6="$(arta_bool "${TUN_IPV6_ENABLED:-0}")"
    if [[ "$use4" != "1" && "$use6" != "1" ]]; then
        _mt_fail "At least one of TUN_IPV4_ENABLED / TUN_IPV6_ENABLED must be 1"
        return 1
    fi
    if [[ "$use4" == "1" ]]; then
        if ! valid_ipv4 "${LINUX_TUN_IP:-}"; then
            _mt_fail "LINUX_TUN_IP '${LINUX_TUN_IP:-}' is not a valid IPv4 address"
            return 1
        fi
        if ! valid_ipv4 "${MIKROTIK_TUN_IP:-}"; then
            _mt_fail "MIKROTIK_TUN_IP '${MIKROTIK_TUN_IP:-}' is not a valid IPv4 address"
            return 1
        fi
        if ! valid_prefix4 "${TUN_PREFIX:-}"; then
            _mt_fail "TUN_PREFIX '${TUN_PREFIX:-}' is not a valid IPv4 prefix length"
            return 1
        fi
        if (( 10#${TUN_PREFIX} > 30 )); then
            _mt_fail "TUN_PREFIX /${TUN_PREFIX} is too small for two endpoints; use /30 or a smaller prefix (for example /30)"
            return 1
        fi
        if [[ "${LINUX_TUN_IP}" == "${MIKROTIK_TUN_IP}" ]]; then
            _mt_fail "LINUX_TUN_IP and MIKROTIK_TUN_IP must be different addresses"
            return 1
        fi
        if [[ "$(ipv4_cidr_first "${LINUX_TUN_IP}/${TUN_PREFIX}")" != "$(ipv4_cidr_first "${MIKROTIK_TUN_IP}/${TUN_PREFIX}")" ]]; then
            _mt_fail "LINUX_TUN_IP and MIKROTIK_TUN_IP are not in the same /${TUN_PREFIX} subnet"
            return 1
        fi
    fi
    if [[ "$use6" == "1" ]]; then
        if ! valid_ipv6 "${LINUX_TUN_IP6:-}"; then
            _mt_fail "LINUX_TUN_IP6 '${LINUX_TUN_IP6:-}' is not a valid IPv6 address"
            return 1
        fi
        if ! valid_ipv6 "${MIKROTIK_TUN_IP6:-}"; then
            _mt_fail "MIKROTIK_TUN_IP6 '${MIKROTIK_TUN_IP6:-}' is not a valid IPv6 address"
            return 1
        fi
        if ! valid_prefix6 "${TUN_PREFIX6:-}"; then
            _mt_fail "TUN_PREFIX6 '${TUN_PREFIX6:-}' is not a valid IPv6 prefix length"
            return 1
        fi
        if (( 10#${TUN_PREFIX6} < 1 )); then
            _mt_fail "TUN_PREFIX6 /${TUN_PREFIX6} is not usable for a tunnel address"
            return 1
        fi
        if [[ "${LINUX_TUN_IP6}" == "${MIKROTIK_TUN_IP6}" ]]; then
            _mt_fail "LINUX_TUN_IP6 and MIKROTIK_TUN_IP6 must be different addresses"
            return 1
        fi
    fi
    linux_public="$(_mt_linux_public)"
    if ! _mt_valid_endpoint "$linux_public"; then
        _mt_fail "PUBLIC_IP (or GRE_LOCAL for GRE/IPIP) is required: it is the Linux endpoint the MikroTik connects to"
        return 1
    fi
    if [[ "${TUNNEL_TYPE:-}" == "wireguard" ]]; then
        if [[ "$dialect" == "v6" ]]; then
            _mt_fail "WireGuard is not available on RouterOS 6.x; RouterOS 7.1+ is required (use GRE/IPIP or upgrade)"
            return 1
        fi
        if ! valid_wg_key "${WG_PUBLIC_KEY:-}"; then
            _mt_fail "WG_PUBLIC_KEY is missing or invalid: it is the Linux public key used as the MikroTik peer public-key"
            return 1
        fi
        if ! valid_wg_key "${WG_PEER_PUBLIC_KEY:-}"; then
            _mt_fail "WG_PEER_PUBLIC_KEY is missing or invalid: it is the MikroTik public key needed by the Linux side"
            return 1
        fi
        if ! _mt_valid_endpoint "${WG_PEER_ENDPOINT:-}"; then
            _mt_fail "WG_PEER_ENDPOINT is required: it is the MikroTik public IP or DNS name"
            return 1
        fi
        if ! valid_port "${WG_PEER_PORT:-}"; then
            _mt_fail "WG_PEER_PORT '${WG_PEER_PORT:-}' is not a valid port (MikroTik listen port)"
            return 1
        fi
        if ! valid_port "${WG_LISTEN_PORT:-}"; then
            _mt_fail "WG_LISTEN_PORT '${WG_LISTEN_PORT:-}' is not a valid port (Linux listen port)"
            return 1
        fi
        psk="${WG_PEER_PSK:-}"
        if [[ -n "$psk" ]] && ! valid_wg_key "$psk"; then
            _mt_fail "WG_PEER_PSK is set but is not a valid 32-byte base64 WireGuard key"
            return 1
        fi
    else
        if ! _mt_valid_endpoint "${GRE_REMOTE:-}"; then
            _mt_fail "GRE_REMOTE is required: it is the MikroTik public IP or DNS name"
            return 1
        fi
        if [[ -n "${GRE_LOCAL:-}" ]] && ! valid_ipv4 "${GRE_LOCAL}"; then
            _mt_fail "GRE_LOCAL '${GRE_LOCAL}' is not a valid IPv4 address"
            return 1
        fi
        if [[ "${TUNNEL_TYPE:-}" == "gre" && "${GRE_KEY:-0}" != "0" ]]; then
            _mt_fail "GRE_KEY must be 0: RouterOS GRE does not implement the GRE key field"
            return 1
        fi
        if [[ "${TUNNEL_TYPE:-}" == "gre" && -n "${GRE_TTL:-}" ]]; then
            if ! valid_uint "${GRE_TTL}" || (( 10#${GRE_TTL} < 1 || 10#${GRE_TTL} > 255 )); then
                _mt_fail "GRE_TTL '${GRE_TTL}' must be an integer from 1 to 255"
                return 1
            fi
        fi
        local_ip="${MT_TUNNEL_LOCAL_IP:-}"
        if [[ -n "$local_ip" ]] && ! valid_ipv4 "$local_ip"; then
            _mt_fail "MT_TUNNEL_LOCAL_IP '$local_ip' is not a valid IPv4 address"
            return 1
        fi
        case "${IPSEC_MODE:-transport}" in
            transport|tunnel) ;;
            *)
                _mt_fail "IPSEC_MODE '${IPSEC_MODE:-}' must be transport or tunnel"
                return 1
                ;;
        esac
        if [[ "$(arta_bool "${IPSEC_ENABLED:-0}")" == "1" ]]; then
            psk="${IPSEC_PSK:-}"
            if [[ -z "$psk" ]]; then
                _mt_fail "IPSEC_PSK is required when IPSEC_ENABLED=1"
                return 1
            fi
            if [[ "$psk" =~ [[:cntrl:]] ]]; then
                _mt_fail "IPSEC_PSK must not contain control characters"
                return 1
            fi
            if (( ${#psk} > 128 )); then
                _mt_fail "IPSEC_PSK is longer than 128 characters"
                return 1
            fi
        fi
    fi
    if [[ "$(arta_bool "${MSS_CLAMP:-0}")" == "1" ]] && ! valid_mtu "${MSS_VALUE:-1360}"; then
        _mt_fail "MSS_VALUE '${MSS_VALUE:-}' is not a valid MTU value"
        return 1
    fi
    ARTA_LAST_ERROR=""
    return 0
}

# ==============================================================================
# Rendering
# ==============================================================================
_mt_header() {
    local dialect="$1" dl lin mtt ep_lin ep_mt ipsec ports
    if [[ "$dialect" == "v6" ]]; then
        dl="RouterOS v6 (no WireGuard support)"
    else
        dl="RouterOS v7 (WireGuard requires 7.1+)"
    fi
    lin="$(_mt_linux_tunnel_addrs)"
    mtt="$(_mt_mikrotik_tunnel_addrs)"
    ep_lin="$(_mt_linux_public)"
    ep_mt="$(_mt_peer_public)"
    if [[ "$(arta_bool "${IPSEC_ENABLED:-0}")" == "1" && "${TUNNEL_TYPE:-}" != "wireguard" ]]; then
        ipsec="enabled (ipsec-secret, ${IPSEC_MODE:-transport} policy)"
    else
        ipsec="disabled"
    fi
    ports="n/a"
    if [[ "${TUNNEL_TYPE:-}" == "wireguard" ]]; then
        ports="MikroTik listen UDP ${WG_PEER_PORT}, Linux endpoint UDP ${WG_LISTEN_PORT}"
    fi
    printf "# %s\n" "=============================================================================="
    printf "# %s\n" "Arta V2Ray Traffic Gateway - MikroTik configuration"
    printf "# Generated: %s by arta-gateway %s\n" "$(date "+%Y-%m-%d %H:%M:%S %Z")" "$ARTA_VERSION"
    printf "# Dialect  : %s\n" "$dl"
    printf "# Tunnel   : %s   interface name: %s\n" "${TUNNEL_TYPE:-}" "${TUN_NAME:-}"
    printf "# Linux    : %s   public endpoint: %s\n" "$lin" "$ep_lin"
    printf "# MikroTik : %s   public endpoint: %s\n" "$mtt" "$ep_mt"
    printf "# Ports    : %s\n" "$ports"
    printf "# MTU      : %s\n" "${TUN_MTU:-}"
    printf "# IPsec    : %s\n" "$ipsec"
    cat <<EOF

# HOW TO APPLY
#   1. Review every line. arta-gateway never connects to or changes the MikroTik.
#   2. Upload this file to the router and run:  /import file-name=<this-file>.rsc
#      or paste the command lines below into the RouterOS terminal one by one.
#   3. Verify interface, addresses, handshake/ping and NAT with the commands at
#      the end of this file.
#
# DESIGN NOTE - NO DEFAULT ROUTE ON THE MIKROTIK
#   The Linux server sends its default traffic into this tunnel (policy routing:
#   table ${ROUTE_TABLE_ID:-1000}, fwmark ${FW_MARK:-0x1a2b}). The MikroTik only
#   needs the connected tunnel address below, does source NAT on its WAN and
#   sends replies back over the connected route. A default route here would
#   break the return path.
EOF
}

_mt_render_wg() {
    local allowed ka
    ka="$(_mt_keepalive_secs "${KEEPALIVE:-25}")" || ka=25
    if _mt_use4; then
        allowed="${LINUX_TUN_IP}/32"
    else
        allowed=""
    fi
    if _mt_use6; then
        allowed="${allowed:+${allowed},}${LINUX_TUN_IP6}/128"
    fi
    printf "\n# --- 1. WireGuard interface (RouterOS 7.1 and newer) --------------------------\n"
    printf "# The interface creation generates the MikroTik key pair. Copy its public key\n"
    printf "# into WG_PEER_PUBLIC_KEY on the Linux server, then bring the tunnel up.\n"
    printf "/interface/wireguard add name=%s listen-port=%s mtu=%s comment=%s\n" "$TUN_NAME" "$WG_PEER_PORT" "$TUN_MTU" "$ARTA_TAG"
    printf "\n# --- 2. The Linux server as the WireGuard peer --------------------------------\n"
    printf "# allowed-address is the LINUX tunnel address, never 0.0.0.0/0.\n"
    if [[ -z "${WG_PEER_PSK:-}" ]]; then
        printf "# No preshared-key configured; set WG_PEER_PSK for an extra symmetric layer.\n"
    fi
    printf "/interface/wireguard/peers add interface=%s public-key=%s" "$TUN_NAME" "$(_mt_quote "${WG_PUBLIC_KEY:-}")"
    if [[ -n "${WG_PEER_PSK:-}" ]]; then
        printf " preshared-key=%s" "$(_mt_quote "${WG_PEER_PSK}")"
    fi
    printf " allowed-address=%s endpoint-address=%s endpoint-port=%s persistent-keepalive=%ss comment=%s\n" \
        "$allowed" "$(_mt_linux_public)" "${WG_LISTEN_PORT:-}" "$ka" "$ARTA_TAG"
}

_mt_render_iptunnel() {
    local type="$1" dialect="$2" ka label
    ka="$(_mt_keepalive_secs "${KEEPALIVE:-25}")" || ka=25
    case "$type" in
        gre) label="GRE" ;;
        *) label="IPIP" ;;
    esac
    printf "\n# --- 1. %s interface ---------------------------------------------------------\n" "$label"
    if [[ "$type" == "gre" ]]; then
        printf "# GRE is IP protocol 47. Traffic is unencrypted unless IPsec is enabled below.\n"
        if [[ "$(arta_bool "${MT_GRE_KEEPALIVE:-1}")" == "1" ]]; then
            printf "# Keepalive is emitted: RouterOS marks the interface DOWN when the Linux peer\n"
            printf "# stops answering the GRE echo probes. Linux answers only with:\n"
            printf "#   sysctl -w net.ipv4.conf.<linux-tun>.accept_local=1\n"
            printf "#   sysctl -w net.ipv4.conf.<linux-tun>.rp_filter=0\n"
            printf "# Set MT_GRE_KEEPALIVE=0 and re-render if you cannot change the Linux side.\n"
        else
            printf "# Keepalive is disabled (MT_GRE_KEEPALIVE=0).\n"
        fi
    else
        printf "# IPIP is IP protocol 4 (firewall name: ipencap), unencrypted without IPsec.\n"
        printf "# RouterOS IPIP keepalive probes are not answered by a Linux ipip tunnel, so\n"
        printf "# keepalive stays unset (MT_IPIP_KEEPALIVE=0 is the default).\n"
    fi
    if [[ -n "${MT_TUNNEL_LOCAL_IP:-}" ]]; then
        printf "# Pinned local-address from MT_TUNNEL_LOCAL_IP: %s\n" "$MT_TUNNEL_LOCAL_IP"
    else
        printf "# Optional: pin the source address on a multi-WAN router by setting\n"
        printf "# MT_TUNNEL_LOCAL_IP=<MikroTik WAN IP> and re-rendering, for example:\n"
        if valid_ipv4 "${GRE_REMOTE:-}"; then
            printf "#   local-address=%s\n" "$GRE_REMOTE"
        else
            printf "#   local-address=<MikroTik WAN IP>\n"
        fi
    fi
    if [[ "$(arta_bool "${IPSEC_ENABLED:-0}")" == "1" ]]; then
        printf "# IPsec is enabled: ipsec-secret creates a dynamic IPsec peer to remote-address.\n"
        printf "# Both ends must use the same secret; FastPath stays disabled for IPsec.\n"
        if [[ "$dialect" == "v6" ]]; then
            printf "# RouterOS 6.x note: the auto-created peer uses the old default proposal\n"
            printf "# (sha1/aes128cbc). 6.44+ manages peer identity in /ip/ipsec/identity;\n"
            printf "# verify /ip/ipsec/peer and /ip/ipsec/policy after applying.\n"
        else
            printf "# RouterOS 7.x note: allow-fast-path=no is required while IPsec is active.\n"
        fi
        if [[ "${IPSEC_MODE:-transport}" == "tunnel" ]]; then
            printf "# IPSEC_MODE=tunnel: ipsec-secret installs a transport-mode policy for the\n"
            printf "# tunnel protocol; true tunnel mode needs manual /ip/ipsec policies.\n"
        fi
    fi
    printf "/interface/%s add name=%s remote-address=%s" "$type" "$TUN_NAME" "$(_mt_linux_public)"
    if [[ -n "${MT_TUNNEL_LOCAL_IP:-}" ]]; then
        printf " local-address=%s" "$MT_TUNNEL_LOCAL_IP"
    fi
    printf " mtu=%s" "$TUN_MTU"
    if [[ "$type" == "gre" && "$(arta_bool "${MT_GRE_KEEPALIVE:-1}")" == "1" ]]; then
        printf " keepalive=%ss,%s" "$ka" "$MT_KEEPALIVE_RETRIES"
    fi
    if [[ "$type" == "ipip" && "$(arta_bool "${MT_IPIP_KEEPALIVE:-0}")" == "1" ]]; then
        printf " keepalive=%ss,%s" "$ka" "$MT_KEEPALIVE_RETRIES"
    fi
    if [[ "$(arta_bool "${IPSEC_ENABLED:-0}")" == "1" ]]; then
        printf " ipsec-secret=%s allow-fast-path=no" "$(_mt_quote "${IPSEC_PSK:-}")"
    fi
    printf " comment=%s\n" "$ARTA_TAG"
}

_mt_addresses() {
    local n="$1"
    printf "\n# --- %s. Tunnel addresses and connected route --------------------------------\n" "$n"
    printf "# MikroTik only needs its own address; the peer address is on the connected route.\n"
    if _mt_use4; then
        printf "/ip/address add address=%s/%s interface=%s comment=%s\n" "$MIKROTIK_TUN_IP" "$TUN_PREFIX" "$TUN_NAME" "$ARTA_TAG"
    fi
    if _mt_use6; then
        printf "/ipv6/address add address=%s/%s interface=%s advertise=no comment=%s\n" "$MIKROTIK_TUN_IP6" "$TUN_PREFIX6" "$TUN_NAME" "$ARTA_TAG"
    fi
}

_mt_nat() {
    local n="$1"
    printf "\n# --- %s. NAT: masquerade the tunnel traffic on the WAN ------------------------\n" "$n"
    printf "# The WAN name below is a PLACEHOLDER (ether1). Set MT_WAN_IF to your real WAN\n"
    printf "# interface (for example pppoe-out1) and re-render, or edit this line.\n"
    printf "/ip/firewall/nat add chain=srcnat out-interface=%s action=masquerade comment=%s\n" "$MT_WAN_IF" "$ARTA_TAG"
}

_mt_mss() {
    local n="$1"
    printf "\n# --- %s. MSS clamp (path MTU safety for TCP through the tunnel) ---------------\n" "$n"
    if [[ "$(arta_bool "${MSS_CLAMP:-0}")" != "1" ]]; then
        printf "# MSS clamp disabled (MSS_CLAMP=0); enable it if large TCP streams stall.\n"
        return 0
    fi
    printf "/ip/firewall/mangle add chain=forward action=change-mss new-mss=clamp-to-pmtu tcp-flags=syn protocol=tcp passthrough=yes comment=%s\n" "$ARTA_TAG"
    if _mt_use6; then
        printf "/ipv6/firewall/mangle add chain=forward action=change-mss new-mss=clamp-to-pmtu tcp-flags=syn protocol=tcp passthrough=yes comment=%s\n" "$ARTA_TAG"
    fi
}

_mt_filter() {
    local n="$1"
    printf "\n# --- %s. Optional input filter (adds only the tunnel accept) -------------------\n" "$n"
    if [[ "$(arta_bool "${MT_INPUT_FILTER:-1}")" != "1" ]]; then
        printf "# Input filter rules disabled (MT_INPUT_FILTER=0).\n"
        return 0
    fi
    printf "# These rules only ADD accepts for the tunnel; they never flush or open everything.\n"
    case "${TUNNEL_TYPE:-}" in
        wireguard)
            printf "/ip/firewall/filter add chain=input in-interface=%s action=accept protocol=udp dst-port=%s comment=%s\n" "$MT_WAN_IF" "$WG_PEER_PORT" "$ARTA_TAG"
            ;;
        gre)
            printf "/ip/firewall/filter add chain=input in-interface=%s action=accept protocol=gre comment=%s\n" "$MT_WAN_IF" "$ARTA_TAG"
            ;;
        ipip)
            printf "/ip/firewall/filter add chain=input in-interface=%s action=accept protocol=ipencap comment=%s\n" "$MT_WAN_IF" "$ARTA_TAG"
            ;;
    esac
    if [[ "$(arta_bool "${IPSEC_ENABLED:-0}")" == "1" && "${TUNNEL_TYPE:-}" != "wireguard" ]]; then
        printf "/ip/firewall/filter add chain=input in-interface=%s action=accept protocol=udp dst-port=500,4500 comment=%s\n" "$MT_WAN_IF" "$ARTA_TAG"
    fi
}

_mt_tail() {
    local dialect="$1" iface_show
    case "${TUNNEL_TYPE:-}" in
        wireguard) iface_show="/interface/wireguard print" ;;
        gre) iface_show="/interface/gre print detail" ;;
        *) iface_show="/interface/ipip print detail" ;;
    esac
    printf "\n# --- Verification (run on the MikroTik after applying) ------------------------\n"
    printf "# %s\n" "$iface_show"
    printf "# /ip/address print\n"
    printf "# /ipv6/address print\n"
    printf "# /ping %s count=4\n" "$(_mt_ping_target)"
    if [[ "${TUNNEL_TYPE:-}" == "wireguard" ]]; then
        printf "# /interface/wireguard/peers print detail   (look at last-handshake)\n"
    fi
    printf "# /ip/firewall/nat print\n"
    printf "# /ip/firewall/mangle print\n"
    printf "# EoIP is not used: this gateway tunnels IP packets, not Ethernet frames.\n"
    if _mt_use4; then
        printf "\n# RouterOS %s route syntax (example only, NOT required; never add a default route):\n" "$dialect"
        if [[ "$dialect" == "v7" ]]; then
            printf "#   /ip/route add dst-address=192.0.2.0/24 gateway=%s%%%s\n" "$LINUX_TUN_IP" "$TUN_NAME"
        else
            printf "#   /ip/route add dst-address=192.0.2.0/24 gateway=%s\n" "$LINUX_TUN_IP"
        fi
        printf "# v7 accepts gateway=IP%%interface for NBMA interfaces (WireGuard); v6 has no %% suffix.\n"
    fi
}

_mt_v6_unsupported() {
    cat <<EOF
# arta-gateway - RouterOS v6 import file
# WireGuard is NOT available on RouterOS 6.x. Nothing is imported from this file.
# WireGuard requires RouterOS 7.1 or newer (7.1 was the first stable release).
# Use arta-mikrotik-v7.rsc on a v7 router, or configure GRE/IPIP instead.
EOF
}

mt_render() {
    local dialect n
    dialect="$(_mt_dialect_of "${1:-v7}")" || {
        _mt_fail "Invalid RouterOS dialect '${1:-}' (expected v6 or v7)"
        return 1
    }
    mt_validate "$dialect" || return 1
    _mt_header "$dialect"
    case "${TUNNEL_TYPE:-}" in
        wireguard)
            _mt_render_wg
            n=3
            ;;
        gre|ipip)
            _mt_render_iptunnel "${TUNNEL_TYPE}" "$dialect"
            n=2
            ;;
    esac
    _mt_addresses "$n"
    n=$((n + 1))
    _mt_nat "$n"
    n=$((n + 1))
    _mt_mss "$n"
    n=$((n + 1))
    _mt_filter "$n"
    _mt_tail "$dialect"
    return 0
}

# ==============================================================================
# Public writers
# ==============================================================================
mt_render_import() {
    local path="${1:-}" dialect body
    dialect="$(_mt_dialect_of "${2:-v7}")" || {
        _mt_fail "Invalid RouterOS dialect '${2:-}' (expected v6 or v7)"
        return 1
    }
    if [[ -z "$path" ]]; then
        _mt_fail "mt_render_import requires an explicit output path, for example $ARTA_ETC/mikrotik/arta-mikrotik-v7.rsc"
        return 1
    fi
    if [[ "$path" =~ [[:cntrl:]] ]]; then
        _mt_fail "Output path must not contain control characters"
        return 1
    fi
    if [[ -d "$path" ]]; then
        _mt_fail "Output path '$path' is a directory"
        return 1
    fi
    if [[ -e "$path" && "${ARTA_MT_OVERWRITE}" != "1" ]]; then
        _mt_fail "Refusing to overwrite '$path'. Remove it or set ARTA_MT_OVERWRITE=1."
        return 1
    fi
    body="$(mt_render "$dialect")" || return 1
    if ! {
        printf "# arta-gateway import file - %s. Review every line before use.\n" "$dialect"
        printf "# Apply on the router with: /import file-name=%s\n" "$(basename "$path")"
        printf "# The tool never applies this file; it only generates it. Mode is 0600.\n"
        printf "#\n"
        printf "%s\n" "$body"
    } | arta_atomic_write "$path" 0600; then
        _mt_fail "Could not write '$path'"
        return 1
    fi
    arta_ok "MikroTik $dialect import file written: $path (mode 0600)"
    return 0
}

mt_save() {
    local dir="${ARTA_ETC}/mikrotik" body7 body6 commands
    mt_validate v7 || return 1
    arta_ensure_dir "$dir" 0700 || {
        _mt_fail "Cannot create $dir"
        return 1
    }
    body7="$(mt_render v7)" || return 1
    if ! printf "%s\n" "$body7" | arta_atomic_write "${dir}/arta-mikrotik-v7.rsc" 0600; then
        _mt_fail "Could not write ${dir}/arta-mikrotik-v7.rsc"
        return 1
    fi
    if [[ "${TUNNEL_TYPE:-}" == "wireguard" ]]; then
        if ! _mt_v6_unsupported | arta_atomic_write "${dir}/arta-mikrotik-v6.rsc" 0600; then
            _mt_fail "Could not write ${dir}/arta-mikrotik-v6.rsc"
            return 1
        fi
    else
        body6="$(mt_render v6)" || return 1
        if ! printf "%s\n" "$body6" | arta_atomic_write "${dir}/arta-mikrotik-v6.rsc" 0600; then
            _mt_fail "Could not write ${dir}/arta-mikrotik-v6.rsc"
            return 1
        fi
    fi
    commands="$(printf "%s\n" "$body7" | grep -E "^/")" || {
        _mt_fail "No RouterOS command lines were generated"
        return 1
    }
    if ! printf "%s\n" "$commands" | arta_atomic_write "${dir}/commands.txt" 0600; then
        _mt_fail "Could not write ${dir}/commands.txt"
        return 1
    fi
    if ! mt_render_summary | arta_atomic_write "${dir}/README.txt" 0640; then
        _mt_fail "Could not write ${dir}/README.txt"
        return 1
    fi
    arta_ok "MikroTik files saved under $dir:"
    arta_info "  arta-mikrotik-v7.rsc  arta-mikrotik-v6.rsc  commands.txt  README.txt"
    return 0
}

# ==============================================================================
# Human readable report (never prints private keys or pre-shared keys)
# ==============================================================================
mt_render_summary() {
    local check="" type iface lin mtt ep_lin ep_mt portline secretline ipsec_line v6note
    type="${TUNNEL_TYPE:-unset}"
    iface="${TUN_NAME:-unset}"
    lin="$(_mt_linux_tunnel_addrs)"
    mtt="$(_mt_mikrotik_tunnel_addrs)"
    ep_lin="$(_mt_linux_public)"
    ep_mt="$(_mt_peer_public)"
    portline="n/a"
    v6note=""
    if [[ "$type" == "wireguard" ]]; then
        portline="MikroTik UDP ${WG_PEER_PORT:-?}, Linux UDP ${WG_LISTEN_PORT:-?}"
        v6note="RouterOS 6.x is NOT supported for WireGuard (7.1+ required)."
    elif [[ "$type" == "gre" ]]; then
        portline="IP protocol 47 (GRE), no TCP/UDP port"
    elif [[ "$type" == "ipip" ]]; then
        portline="IP protocol 4 (ipencap), no TCP/UDP port"
    fi
    secretline="none"
    if [[ "$type" == "wireguard" ]]; then
        if [[ -n "${WG_PEER_PSK:-}" ]]; then
            secretline="WireGuard preshared-key set (value hidden)"
        else
            secretline="WireGuard preshared-key not set (optional, recommended)"
        fi
    elif [[ "$(arta_bool "${IPSEC_ENABLED:-0}")" == "1" ]]; then
        secretline="IPsec pre-shared key set (value hidden)"
    else
        secretline="no IPsec pre-shared key (IPsec disabled)"
    fi
    ipsec_line="disabled"
    if [[ "$(arta_bool "${IPSEC_ENABLED:-0}")" == "1" && "$type" != "wireguard" ]]; then
        ipsec_line="enabled (${IPSEC_MODE:-transport}); pre-shared key set (value hidden)"
    fi
    if mt_validate v7 >/dev/null 2>&1; then
        check="OK for the v7 dialect"
    else
        check="INCOMPLETE - run mt_validate v7 for the exact reason"
    fi
    printf "\n%s\n" "Arta gateway -> MikroTik RouterOS checklist"
    printf "%s\n" "=============================================="
    printf "Tunnel type : %s\n" "$type"
    printf "Interface   : %s\n" "$iface"
    printf "Linux       : %s   public: %s\n" "${lin:-unset}" "${ep_lin:-unset}"
    printf "MikroTik    : %s   public: %s\n" "${mtt:-unset}" "${ep_mt:-unset}"
    printf "Ports       : %s\n" "$portline"
    if [[ "$(arta_bool "${MSS_CLAMP:-0}")" == "1" ]]; then
        printf "MTU / MSS   : %s / clamp-to-pmtu enabled\n" "${TUN_MTU:-unset}"
    else
        printf "MTU / MSS   : %s / clamp disabled\n" "${TUN_MTU:-unset}"
    fi
    printf "IPsec       : %s\n" "$ipsec_line"
    printf "Secrets     : %s\n" "$secretline"
    printf "Config check: %s\n" "$check"
    if [[ -n "$v6note" ]]; then
        printf "v6 note     : %s\n" "$v6note"
    fi
    printf "\n%s\n" "Run in this order (review every line first):"
    printf "%s\n" "  1. Render the script for the router version: v7 is the default; v6 only for GRE/IPIP."
    printf "%s\n" "  2. On the MikroTik: upload the .rsc and run /import file-name=arta-mikrotik-v7.rsc"
    printf "%s\n" "     (or paste the commands from commands.txt one by one)."
    printf "%s\n" "  3. On the MikroTik: check the interface and its public key, then copy that key"
    printf "%s\n" "     into WG_PEER_PUBLIC_KEY on the Linux server (WireGuard only)."
    printf "%s\n" "  4. On the MikroTik: /ip address print shows MIKROTIK_TUN_IP on the tunnel."
    printf "%s\n" "  5. On the Linux server: bring the tunnel up and verify the checks below."
    printf "\n%s\n" "What to verify:"
    printf "%s\n" "  * Handshake (WireGuard): /interface/wireguard/peers print detail -> last-handshake grows."
    printf "%s\n" "  * Ping: from the MikroTik /ping <Linux tunnel IP> count=4; from Linux ping the MikroTik tunnel IP."
    printf "%s\n" "  * NAT: /ip/firewall/nat print shows the masquerade rule with comment arta-gateway;"
    printf "%s\n" "    traffic from the Linux server must leave with the MikroTik WAN address."
    printf "%s\n" "  * MSS: /ip/firewall/mangle print shows the change-mss clamp-to-pmtu rule."
    printf "%s\n" "  * Return path: the MikroTik has only the connected tunnel address and a connected route."
    printf "\n%s\n" "Where the Linux side sends traffic:"
    printf "%s\n" "  fwmark ${FW_MARK:-0x1a2b} -> table ${ROUTE_TABLE_ID:-1000} -> default dev ${TUN_NAME:-<tun>}"
    printf "%s\n" "  -> MikroTik ${mtt:-<mikrotik tunnel IP>} -> source NAT on the WAN -> Internet."
    printf "\n%s\n" "Important:"
    printf "%s\n" "  * arta-gateway never connects to or changes the MikroTik; the operator applies the script."
    printf "%s\n" "  * Keep the generated .rsc files at mode 0600: they contain tunnel pre-shared keys."
    printf "%s\n" "  * The WAN interface placeholder is ${MT_WAN_IF}; change MT_WAN_IF for your router."
    printf "%s\n" "  * No default route is added on the MikroTik on purpose; adding one breaks the return path."
    printf "%s\n" "  * EoIP is not used: this gateway tunnels IP packets (WireGuard/GRE/IPIP), not Ethernet."
    return 0
}

# ==============================================================================
# Compatibility and requirements
# ==============================================================================
mt_compat_warnings() {
    local ver="${1:-}" dialect rc=0
    if [[ -z "$ver" ]]; then
        _mt_fail "mt_compat_warnings requires a RouterOS version, for example 7.15.3"
        return 1
    fi
    ver="$(arta_lower "$ver")"
    ver="${ver#v}"
    if [[ ! "$ver" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
        _mt_fail "Invalid RouterOS version '${1:-}' (expected digits and dots, for example 7.15.3)"
        return 1
    fi
    dialect="$(_mt_dialect_of "$ver")" || {
        _mt_fail "Unsupported RouterOS major version in '$ver' (expected 6.x or 7.x)"
        return 1
    }
    printf "Compatibility notes for RouterOS %s (%s dialect):\n" "$ver" "$dialect"
    if [[ "$dialect" == "v6" ]]; then
        printf "%s\n" "  - WireGuard is not available on any 6.x release (introduced in 7.1)."
        if [[ "${TUNNEL_TYPE:-}" == "wireguard" ]]; then
            printf "%s\n" "  - ERROR: the configured tunnel type is wireguard; this router cannot run it."
            rc=1
        fi
        if arta_version_ge "$ver" "6.44"; then
            printf "%s\n" "  - 6.44+ is the recommended 6.x baseline (IPsec identity/peer menus)."
        else
            printf "%s\n" "  - $ver is older than 6.44: IPsec identity/peer handling and GRE keepalive"
            printf "%s\n" "    retries differ from 6.44+. Upgrade to 6.44+ (or v7) before using IPsec."
            printf "%s\n" "  - GRE keepalive uses keepalive=interval,retries, available since 6.22."
        fi
        if _mt_use6; then
            printf "%s\n" "  - IPv6 on 6.x needs the extra ipv6 package installed on the router."
        fi
    else
        if arta_version_ge "$ver" "7.1"; then
            printf "%s\n" "  - WireGuard is available; RouterOS 7.1 was the first stable release with it."
            printf "%s\n" "  - WireGuard preshared-key is supported on 7.1+ (base64 32-byte key)."
        else
            printf "%s\n" "  - $ver is older than 7.1 and has no WireGuard."
            if [[ "${TUNNEL_TYPE:-}" == "wireguard" ]]; then
                printf "%s\n" "  - ERROR: the configured tunnel type is wireguard; upgrade to 7.1+."
                rc=1
            fi
        fi
        printf "%s\n" "  - GRE keepalive uses keepalive=interval,retries; current v7 releases enable"
        printf "%s\n" "    keepalive by default on new tunnels, so keep the value explicit."
    fi
    printf "%s\n" "  - IPIP keepalive probes are not answered by a Linux ipip tunnel: leave it unset."
    if [[ "$(arta_bool "${IPSEC_ENABLED:-0}")" == "1" && "${TUNNEL_TYPE:-}" != "wireguard" ]]; then
        printf "%s\n" "  - IPsec uses UDP 500/4500 and ESP (protocol 50); allow them and keep FastPath off."
    fi
    printf "MTU notes:\n"
    printf "  - Tunnel MTU is %s; WireGuard overhead is about 60 bytes, GRE 24, IPIP 20.\n" "${TUN_MTU:-unset}"
    if [[ "$(arta_bool "${IPSEC_ENABLED:-0}")" == "1" ]] && (( ${TUN_MTU:-0} > 1400 )); then
        printf "%s\n" "  - With IPsec the outer overhead grows to roughly 70-90 bytes; consider lowering"
        printf "%s\n" "    TUN_MTU (for example 1360) or rely on the MSS clamp for TCP."
    fi
    printf "%s\n" "  - Keep the MSS clamp (change-mss clamp-to-pmtu) enabled for TCP through the tunnel."
    return "$rc"
}

_mt_req_wireguard() {
    printf "%s\n" "[wireguard]"
    printf "%s\n" "  RouterOS   : 7.1 or newer (WireGuard does not exist on 6.x)."
    printf "%s\n" "  Features   : /interface/wireguard and /interface/wireguard/peers (system package)."
    printf "  Ports      : UDP %s inbound on the MikroTik (WG_PEER_PORT); the Linux peer uses UDP %s.\n" "${WG_PEER_PORT:-51820}" "${WG_LISTEN_PORT:-51820}"
    printf "%s\n" "  Keys       : Linux public key -> peer public-key on the MikroTik; MikroTik public"
    printf "%s\n" "               key -> WG_PEER_PUBLIC_KEY on Linux. Preshared-key is optional."
    printf "%s\n" "  Addresses  : LINUX_TUN_IP/32 (and LINUX_TUN_IP6/128) in peer allowed-address."
    printf "%s\n" "  NAT        : /ip/firewall/nat masquerade on the WAN interface."
}

_mt_req_gre() {
    printf "%s\n" "[gre]"
    printf "%s\n" "  RouterOS   : 6.44+ recommended (6.x works; all v7 releases work)."
    printf "%s\n" "  Features   : /interface/gre (system package, no extra package)."
    printf "%s\n" "  Protocol   : IP protocol 47 (GRE) must pass from the Linux server to the WAN."
    printf "%s\n" "  Keepalive  : active by default; Linux must set net.ipv4.conf.<tun>.accept_local=1"
    printf "%s\n" "               (and rp_filter=0) or the interface is marked down. MT_GRE_KEEPALIVE=0 disables it."
    printf "%s\n" "  IPsec      : optional; ipsec-secret uses UDP 500/4500 and ESP (protocol 50)."
    printf "%s\n" "  Limits     : no GRE key field support (GRE_KEY must be 0)."
}

_mt_req_ipip() {
    printf "%s\n" "[ipip]"
    printf "%s\n" "  RouterOS   : 6.44+ recommended (6.x works; all v7 releases work)."
    printf "%s\n" "  Features   : /interface/ipip (system package, no extra package)."
    printf "%s\n" "  Protocol   : IP protocol 4; the firewall matches it as protocol=ipencap."
    printf "%s\n" "  Keepalive  : not answered by a Linux ipip tunnel; leave unset (MT_IPIP_KEEPALIVE=0)."
    printf "%s\n" "  IPsec      : optional; UDP 500/4500 + ESP (protocol 50)."
}

_mt_req_common() {
    printf "%s\n" "[common]"
    printf "%s\n" "  IPv6       : on RouterOS 6.x install the ipv6 package; on v7 IPv6 is built in."
    printf "%s\n" "  NAT        : /ip firewall nat chain=srcnat out-interface=<WAN> action=masquerade."
    printf "%s\n" "  MSS        : /ip firewall mangle action=change-mss new-mss=clamp-to-pmtu."
    printf "%s\n" "  Firewall   : allow only the tunnel protocol/port on input; never disable the firewall."
    printf "%s\n" "  EoIP       : not used/applicable (layer-2 tunnel; this gateway tunnels IP)."
}

mt_requirements() {
    local want="${1:-all}"
    case "$want" in
        wireguard|gre|ipip) ;;
        all|"") want="all" ;;
        *)
            _mt_fail "Unknown tunnel type '$want' (expected wireguard, gre, ipip or all)"
            return 1
            ;;
    esac
    if [[ "$want" == "all" || "$want" == "wireguard" ]]; then _mt_req_wireguard; fi
    if [[ "$want" == "all" || "$want" == "gre" ]]; then _mt_req_gre; fi
    if [[ "$want" == "all" || "$want" == "ipip" ]]; then _mt_req_ipip; fi
    _mt_req_common
    return 0
}

:
