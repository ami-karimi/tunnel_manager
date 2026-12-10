#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - nftables backend
# Owns exactly two tables: inet arta_gw (classification, mss, input) and, when
# masquerade is enabled, ip arta_gw_nat. No other table is ever touched.
# Public: fw_nft_available, fw_nft_render, fw_nft_apply, fw_nft_teardown,
#         fw_nft_status, fw_nft_list_own, fw_nft_counters, fw_nft_cleanup_all
# ==============================================================================

fw_nft_available() {
    arta_cmd_exists nft || return 1
    nft list ruleset >/dev/null 2>&1 || return 1
    return 0
}

fw_nft_mark() { printf '0x%x' $(( FW_MARK )); }
fw_nft_mask() { printf '0x%x' $(( FW_MARK_MASK )); }

fw_nft_tun_cidr4() {
    [[ "${TUN_IPV4_ENABLED:-1}" == "1" && -n "${LINUX_TUN_IP:-}" ]] || return 0
    ipv4_cidr_network "${LINUX_TUN_IP}/${TUN_PREFIX:-30}"
}

# Remove CIDRs contained in another CIDR (nft interval sets reject overlapping
# intervals, and a CIDR block is either disjoint from or contained in another).
__nft_dedup4() {
    local -a in=("$@") kept=()
    local a b skip
    for a in "${in[@]}"; do
        [[ -z "$a" ]] && continue
        skip=0
        for b in "${in[@]}"; do
            [[ -z "$b" || "$a" == "$b" ]] && continue
            local ap bp
            ap="${a#*/}"; bp="${b#*/}"
            (( bp < ap )) || continue
            if (( $(ipv4_to_int "$(ipv4_cidr_first "$a")") >= $(ipv4_to_int "$(ipv4_cidr_first "$b")") )) &&
               (( $(ipv4_to_int "$(ipv4_cidr_last "$a")") <= $(ipv4_to_int "$(ipv4_cidr_last "$b")") )); then
                skip=1; break
            fi
        done
        (( skip == 1 )) && continue
        kept+=("$a")
    done
    printf '%s\n' "${kept[@]}"
}

# Emit a comma separated list of v4/v6 members for an interval set.
__nft_members() {
    local fam="$1"; shift
    local -a norm=()
    local out="" c
    for c in "$@"; do
        [[ -z "$c" ]] && continue
        if [[ "$fam" == "v4" ]]; then
            if ! valid_ipv4_cidr "$c"; then
                if valid_ipv4 "$c"; then c="$c/32"; else continue; fi
            fi
            c="$(ipv4_cidr_network "$c")"
        else
            if ! valid_ipv6_cidr "$c"; then
                if valid_ipv6 "$c"; then c="$c/128"; else continue; fi
            fi
        fi
        norm+=("$c")
    done
    if [[ "$fam" == "v4" ]]; then
        while IFS= read -r c; do [[ -n "$c" ]] && out+="${out:+,}$c"; done < <(__nft_dedup4 "${norm[@]}")
    else
        for c in "${norm[@]}"; do
            [[ " $out " == *",$c,"* ]] && continue
            out+="${out:+,}$c"
        done
    fi
    printf '%s' "$out"
}

__nft_exclusion_lines() {
    if declare -F excl_export_nft >/dev/null 2>&1; then
        excl_export_nft
    fi
}

# Render the complete nftables ruleset to stdout.
fw_nft_render() {
    local mark mask tun
    mark="$(fw_nft_mark)"
    mask="$(fw_nft_mask)"
    tun="${TUN_NAME:-wg-arta}"

    local -a dst4=() dst6=() src4=() src6=()
    local -a dptcp=() dpudp=() sptcp=() spudp=() iface_excl=()
    local c kind proto port addr ifc comment
    while IFS= read -r c; do [[ -n "$c" ]] && dst4+=("$c"); done < <(arta_config_list "${EXCLUDED_DESTS:-}")
    while IFS= read -r c; do [[ -n "$c" ]] && src4+=("$c"); done < <(arta_config_list "${EXCLUDED_SRCS:-}")
    while IFS= read -r c; do [[ -n "$c" ]] && iface_excl+=("$c"); done < <(arta_config_list "${EXCLUDED_IFACES:-}")

    # Never mark the tunnel itself, its endpoints or the MikroTik public endpoint.
    if [[ "${TUN_IPV4_ENABLED:-1}" == "1" ]]; then
        c="$(fw_nft_tun_cidr4)"
        [[ -n "$c" ]] && dst4+=("$c")
        [[ -n "${LINUX_TUN_IP:-}" ]] && dst4+=("${LINUX_TUN_IP}/32")
        [[ -n "${MIKROTIK_TUN_IP:-}" ]] && dst4+=("${MIKROTIK_TUN_IP}/32")
    fi
    local endpoint=""
    case "${TUNNEL_TYPE:-wireguard}" in
        wireguard) endpoint="${WG_PEER_ENDPOINT:-}" ;;
        gre|ipip)  endpoint="${GRE_REMOTE:-}" ;;
    esac
    if [[ -n "$endpoint" ]] && valid_ipv4 "$endpoint"; then dst4+=("$endpoint/32"); fi
    if [[ -n "${PUBLIC_IP:-}" ]] && valid_ipv4 "${PUBLIC_IP}"; then dst4+=("${PUBLIC_IP}/32"); fi

    while IFS='|' read -r kind proto port addr ifc _comment; do
        [[ -z "$kind" ]] && continue
        case "$kind" in
            dst)
                if valid_ipv4 "$addr"; then
                    [[ "$addr" == */* ]] || addr="$addr/32"
                    dst4+=("$addr")
                elif valid_ipv4_cidr "$addr"; then
                    dst4+=("$addr")
                elif valid_ipv6 "$addr"; then
                    [[ "$addr" == */* ]] || addr="$addr/128"
                    dst6+=("$addr")
                elif valid_ipv6_cidr "$addr"; then
                    dst6+=("$addr")
                fi ;;
            src)
                if valid_ipv4 "$addr"; then
                    [[ "$addr" == */* ]] || addr="$addr/32"
                    src4+=("$addr")
                elif valid_ipv4_cidr "$addr"; then
                    src4+=("$addr")
                elif valid_ipv6 "$addr"; then
                    [[ "$addr" == */* ]] || addr="$addr/128"
                    src6+=("$addr")
                elif valid_ipv6_cidr "$addr"; then
                    src6+=("$addr")
                fi ;;
            dport)
                [[ -z "$port" ]] && continue
                if [[ "$proto" == "udp" ]]; then dpudp+=("$port"); else dptcp+=("$port"); fi ;;
            sport)
                [[ -z "$port" ]] && continue
                if [[ "$proto" == "udp" ]]; then spudp+=("$port"); else sptcp+=("$port"); fi ;;
            iface)
                [[ -n "$ifc" ]] && iface_excl+=("$ifc") ;;
        esac
    done < <(__nft_exclusion_lines)

    local d4 d6 s4 s6 dptcp_csv dpudp_csv sptcp_csv spudp_csv
    d4="$(__nft_members v4 "${dst4[@]}")"
    d6="$(__nft_members v6 "${dst6[@]}")"
    s4="$(__nft_members v4 "${src4[@]}")"
    s6="$(__nft_members v6 "${src6[@]}")"
    dptcp_csv="$(IFS=,; echo "${dptcp[*]}")"
    dpudp_csv="$(IFS=,; echo "${dpudp[*]}")"
    sptcp_csv="$(IFS=,; echo "${sptcp[*]}")"
    spudp_csv="$(IFS=,; echo "${spudp[*]}")"

    local classify_v6=0
    case "${IPV6_ROUTE:-off}" in
        on) classify_v6=1 ;;
        auto) [[ "${TUN_IPV6_ENABLED:-0}" == "1" ]] && classify_v6=1 ;;
    esac
    case "${ROUTING_MODE:-all}" in ipv4) classify_v6=0 ;; esac

    local mode="${ROUTING_MODE:-all}"
    local classifier=""
    case "${CLASSIFIER:-cgroup}" in
        uid) classifier="meta skuid ${XRAY_UID:-0}" ;;
        cgroup)
            # Use the real cgroup path of the running Xray service: systemd may
            # nest the slice (e.g. arta.slice/arta-xray.slice/x-ui.service).
            local cgpath cglevel
            cgpath="$(arta_cgroup_path_for_slice "${XRAY_SLICE:-arta-xray.slice}")"
            [[ -n "$cgpath" ]] || cgpath="${XRAY_SLICE:-arta-xray.slice}"
            cglevel="$(arta_cgroup_level "$cgpath")"
            classifier="socket cgroupv2 level $cglevel \"$cgpath\"" ;;
        xray-mark) classifier="" ;;
        *) classifier="" ;;
    esac
    if [[ "${ROUTING_ENABLED:-0}" == "1" && -z "$classifier" && "${CLASSIFIER:-}" != "global" && "${CLASSIFIER:-}" != "xray-mark" ]]; then
        arta_set_error "unsupported CLASSIFIER '${CLASSIFIER:-unset}': refusing to build a ruleset without a marking rule"
        return 1
    fi

    # Destination allow-list for routing mode "destinations".
    local allow4="" allow6=""
    if [[ "$mode" == "destinations" ]]; then
        local -a allowed=()
        while IFS= read -r c; do [[ -n "$c" ]] && allowed+=("$c"); done < <(arta_config_list "${ALLOWED_DESTS:-}")
        allow4="$(__nft_members v4 "${allowed[@]}")"
        allow6="$(__nft_members v6 "${allowed[@]}")"
    fi

    # Port filter for routing mode "ports".
    local ports_csv="" p
    for p in $(arta_config_list "${ROUTED_PORTS:-}"); do
        p="${p// /}"
        [[ -n "$p" ]] && ports_csv+="${ports_csv:+,}$p"
    done

    # Protocol filter for routing mode "protocol".
    local protos_csv="" pr
    for pr in $(arta_config_list "${ROUTED_PROTOCOLS:-}"); do
        case "$pr" in
            tcp) protos_csv+="${protos_csv:+,}6" ;;
            udp) protos_csv+="${protos_csv:+,}17" ;;
            icmp) protos_csv+="${protos_csv:+,}1" ;;
            icmpv6) protos_csv+="${protos_csv:+,}58" ;;
            gre) protos_csv+="${protos_csv:+,}47" ;;
            esp) protos_csv+="${protos_csv:+,}50" ;;
        esac
    done

    # Filters are appended to the classifier match.
    local filt4="" filt6="" never4=0 never6=0
    case "$mode" in
        all) : ;;
        ipv4) never6=1 ;;
        ipv6) never4=1 ;;
        destinations)
            [[ -n "$allow4" ]] || never4=1
            [[ -n "$allow6" ]] || never6=1
            [[ -n "$allow4" ]] && filt4="ip daddr @allowed_dst4"
            [[ -n "$allow6" ]] && filt6="ip6 daddr @allowed_dst6"
            ;;
        ports)
            if [[ -n "$ports_csv" ]]; then
                filt4="meta l4proto { tcp, udp } th dport @route_ports"
                filt6="$filt4"
            else
                never4=1; never6=1
            fi
            ;;
        protocol)
            if [[ -n "$protos_csv" ]]; then
                filt4="meta l4proto { ${protos_csv//,/[, ]} }"
                filt6="$filt4"
            else
                never4=1; never6=1
            fi
            ;;
    esac

    # ---- start rendering ---------------------------------------------------
    printf '%s\n' "# Generated by arta-gateway - do not edit, apply is idempotent"
    printf 'table inet %s {\n' "${ARTA_NFT_TABLE}"

    [[ -n "$d4" ]] && printf '    set excl_dst4 { type ipv4_addr; flags interval; elements = { %s } }\n' "$d4"
    [[ -n "$d6" ]] && printf '    set excl_dst6 { type ipv6_addr; flags interval; elements = { %s } }\n' "$d6"
    [[ -n "$s4" ]] && printf '    set excl_src4 { type ipv4_addr; flags interval; elements = { %s } }\n' "$s4"
    [[ -n "$s6" ]] && printf '    set excl_src6 { type ipv6_addr; flags interval; elements = { %s } }\n' "$s6"
    [[ -n "$dptcp_csv" ]] && printf '    set excl_dport_tcp { type inet_service; flags interval; elements = { %s } }\n' "$dptcp_csv"
    [[ -n "$dpudp_csv" ]] && printf '    set excl_dport_udp { type inet_service; flags interval; elements = { %s } }\n' "$dpudp_csv"
    [[ -n "$sptcp_csv" ]] && printf '    set excl_sport_tcp { type inet_service; flags interval; elements = { %s } }\n' "$sptcp_csv"
    [[ -n "$spudp_csv" ]] && printf '    set excl_sport_udp { type inet_service; flags interval; elements = { %s } }\n' "$spudp_csv"
    [[ -n "$allow4" ]] && printf '    set allowed_dst4 { type ipv4_addr; flags interval; elements = { %s } }\n' "$allow4"
    [[ -n "$allow6" ]] && printf '    set allowed_dst6 { type ipv6_addr; flags interval; elements = { %s } }\n' "$allow6"
    [[ -n "$ports_csv" ]] && printf '    set route_ports { type inet_service; flags interval; elements = { %s } }\n' "$ports_csv"

    printf '    counter arta_new4 { }\n'
    printf '    counter arta_new6 { }\n'
    printf '    counter arta_restore { }\n'
    printf '    counter arta_marked { }\n'
    printf '\n'
    printf '    chain %s {\n' "${ARTA_NFT_OUT_CHAIN}"
    printf '        type filter hook output priority mangle; policy accept;\n'

    [[ "${LOOP_GUARD:-1}" == "1" ]] && printf '        oifname "%s" return\n' "$tun"
    # Local destinations must never be sent into the tunnel: the system resolver
    # is often 127.0.0.53 (systemd-resolved) and Xray resolves through it.
    printf '        oifname "lo" return\n'
    printf '        ip daddr 127.0.0.0/8 return\n'
    printf '        ip daddr 169.254.0.0/16 return\n'
    printf '        ip daddr 224.0.0.0/4 return\n'
    printf '        ip daddr 255.255.255.255/32 return\n'
    printf '        ip6 daddr ::1/128 return\n'
    printf '        ip6 daddr fe80::/10 return\n'
    printf '        ip6 daddr ff00::/8 return\n'
    for c in "${iface_excl[@]}"; do
        [[ -z "$c" ]] && continue
        valid_ifname "$c" || continue
        printf '        oifname "%s" return\n' "$c"
        printf '        iifname "%s" return\n' "$c"
    done
    [[ -n "$d4" ]] && printf '        ip daddr @excl_dst4 return\n'
    [[ -n "$d6" ]] && printf '        ip6 daddr @excl_dst6 return\n'
    [[ -n "$s4" ]] && printf '        ip saddr @excl_src4 return\n'
    [[ -n "$s6" ]] && printf '        ip6 saddr @excl_src6 return\n'
    [[ -n "$dptcp_csv" ]] && printf '        meta l4proto tcp tcp dport @excl_dport_tcp return\n'
    [[ -n "$dpudp_csv" ]] && printf '        meta l4proto udp udp dport @excl_dport_udp return\n'
    [[ -n "$sptcp_csv" ]] && printf '        meta l4proto tcp tcp sport @excl_sport_tcp return\n'
    [[ -n "$spudp_csv" ]] && printf '        meta l4proto udp udp sport @excl_sport_udp return\n'
    [[ "${INCLUDE_DNS:-1}" != "1" ]] && printf '        meta l4proto { tcp, udp } th dport 53 return\n'

    if [[ "${CLASSIFIER:-}" == "xray-mark" ]]; then
        printf '        meta mark & %s == %s counter name "arta_marked" return\n' "$mask" "$mark"
    fi
    printf '        ct mark & %s == %s meta mark set %s counter name "arta_restore"\n' "$mask" "$mark" "$mark"

    if [[ "${ROUTING_ENABLED:-0}" == "1" && ( -n "$classifier" || "${CLASSIFIER:-}" == "global" ) ]]; then
        if (( never4 == 0 )) && [[ "${ROUTING_MODE:-all}" != "ipv6" ]]; then
            printf '        meta nfproto ipv4 ct state new %s %s meta mark set %s ct mark set %s counter name "arta_new4"\n' \
                "$classifier" "$filt4" "$mark" "$mark"
        fi
        if (( never6 == 0 )) && (( classify_v6 == 1 )); then
            printf '        meta nfproto ipv6 ct state new %s %s meta mark set %s ct mark set %s counter name "arta_new6"\n' \
                "$classifier" "$filt6" "$mark" "$mark"
        fi
    fi
    printf '    }\n'

    if [[ "${FW_MSS_CLAMP:-1}" == "1" && "${MSS_CLAMP:-1}" == "1" ]]; then
        local mss="${MSS_VALUE:-1360}"
        valid_mtu "$mss" || mss=1360
        printf '\n'
        printf '    chain %s {\n' "${ARTA_NFT_POST_CHAIN}"
        printf '        type filter hook postrouting priority mangle; policy accept;\n'
        printf '        oifname "%s" tcp flags & (syn|ack) == syn tcp option maxseg size set %s counter\n' "$tun" "$mss"
        printf '    }\n'
    fi

    if [[ "${FW_OPEN_TUNNEL_PORT:-1}" == "1" ]]; then
        printf '\n'
        printf '    chain %s {\n' "${ARTA_NFT_IN_CHAIN}"
        printf '        type filter hook input priority filter; policy accept;\n'
        case "${TUNNEL_TYPE:-wireguard}" in
            wireguard)
                printf '        udp dport %s counter accept comment "arta-gateway: wireguard listen port"\n' "${WG_LISTEN_PORT:-51820}"
                ;;
            gre)
                printf '        ip protocol 47 counter accept comment "arta-gateway: gre"\n'
                ;;
            ipip)
                printf '        ip protocol 4 counter accept comment "arta-gateway: ipip"\n'
                ;;
        esac
        printf '    }\n'
    fi
    printf '}\n'

    if [[ "${FW_MASQUERADE:-0}" == "1" && "${TUN_IPV4_ENABLED:-1}" == "1" ]]; then
        printf '\n'
        printf 'table ip %s {\n' "${ARTA_NFT_NAT_TABLE}"
        printf '    chain %s {\n' "${ARTA_NFT_NAT_CHAIN}"
        printf '        type nat hook postrouting priority srcnat; policy accept;\n'
        printf '        oifname "%s" counter masquerade comment "arta-gateway: masquerade into tunnel"\n' "$tun"
        printf '    }\n'
        printf '}\n'
    fi
    return 0
}

fw_nft_apply() {
    fw_nft_available || { ARTA_LAST_ERROR="nftables is not usable on this host"; return 1; }
    local tmp
    tmp="$(mktemp)" || return 1
    if ! fw_nft_render >"$tmp"; then
        rm -f "$tmp"
        ARTA_LAST_ERROR="failed to render nftables ruleset"
        return 1
    fi
    arta_debug "nft ruleset: $(tr '\n' ' ' <"$tmp" | head -c 400)"
    arta_run_quiet "remove previous arta nft table" nft delete table inet "${ARTA_NFT_TABLE}" >/dev/null 2>&1 || true
    arta_run_quiet "remove previous arta nat table" nft delete table ip "${ARTA_NFT_NAT_TABLE}" >/dev/null 2>&1 || true
    if ! arta_run "load arta nftables ruleset" nft -f "$tmp"; then
        ARTA_LAST_ERROR="nft -f failed (see log)"
        rm -f "$tmp"
        return 1
    fi
    rm -f "$tmp"
    return 0
}

fw_nft_teardown() {
    if arta_cmd_exists nft; then
        nft delete table inet "${ARTA_NFT_TABLE}" >/dev/null 2>&1 || true
        nft delete table ip "${ARTA_NFT_NAT_TABLE}" >/dev/null 2>&1 || true
    fi
    return 0
}

fw_nft_exists() {
    arta_cmd_exists nft || return 1
    nft list table inet "${ARTA_NFT_TABLE}" >/dev/null 2>&1
}

fw_nft_status() {
    if ! fw_nft_exists; then
        printf 'nftables table inet %s : absent\n' "${ARTA_NFT_TABLE}"
        return 1
    fi
    printf 'nftables table inet %s : present\n' "${ARTA_NFT_TABLE}"
    local v
    for v in arta_new4 arta_new6 arta_restore; do
        printf '  counter %-12s packets=%s\n' "$v" "$(fw_nft_counter_value "$v")"
    done
    nft list chain inet "${ARTA_NFT_TABLE}" "${ARTA_NFT_OUT_CHAIN}" 2>/dev/null | sed -n '2,40p'
    if nft list table ip "${ARTA_NFT_NAT_TABLE}" >/dev/null 2>&1; then
        printf 'nat table ip %s : present\n' "${ARTA_NFT_NAT_TABLE}"
    fi
    return 0
}

fw_nft_counter_value() {
    local name="$1" out
    out="$(nft list counter inet "${ARTA_NFT_TABLE}" "$name" 2>/dev/null)" || { printf '0'; return 0; }
    printf '%s' "$out" | awk '/packets/ {for (i=1;i<=NF;i++) if ($i=="packets") {print $(i+1); exit}}'
}

fw_nft_list_own() {
    arta_cmd_exists nft || return 1
    nft list table inet "${ARTA_NFT_TABLE}" 2>/dev/null
    nft list table ip "${ARTA_NFT_NAT_TABLE}" 2>/dev/null
    return 0
}

fw_nft_cleanup_all() { fw_nft_teardown; }

:
