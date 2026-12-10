#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - iptables backend
# Creates only tagged chains ARTA_GW_* and tagged jumps. Other chains are never
# flushed or removed. Used when nftables is unavailable/disabled.
# ==============================================================================

IPT_TAG="${ARTA_TAG}"

__ipt()  { iptables "$@"; }
__ipt6() { ip6tables "$@"; }

__ipt_chain_ensure() {
    # __ipt_chain_ensure <binary> <table> <chain>
    local bin="$1" table="$2" chain="$3"
    "$bin" -t "$table" -n "$chain" >/dev/null 2>&1 || "$bin" -t "$table" -N "$chain" 2>/dev/null || true
    "$bin" -t "$table" -F "$chain" 2>/dev/null || true
}

__ipt_jump_ensure() {
    # __ipt_jump_ensure <binary> <table> <parent> <child> [position]
    local bin="$1" table="$2" parent="$3" child="$4" pos="${5:-1}"
    if "$bin" -t "$table" -C "$parent" -m comment --comment "$IPT_TAG" -j "$child" >/dev/null 2>&1; then
        return 0
    fi
    "$bin" -t "$table" -I "$parent" "$pos" -m comment --comment "$IPT_TAG" -j "$child" 2>/dev/null || true
}

__ipt_jump_remove() {
    local bin="$1" table="$2" parent="$3" child="$4"
    while "$bin" -t "$table" -C "$parent" -m comment --comment "$IPT_TAG" -j "$child" >/dev/null 2>&1; do
        "$bin" -t "$table" -D "$parent" -m comment --comment "$IPT_TAG" -j "$child" 2>/dev/null || break
    done
}

# Build common exclusion rules for one family.
__ipt_exclusions() {
    local fam="$1" chain="$2" bin
    if [[ "$fam" == "v4" ]]; then bin="__ipt"; else bin="__ipt6"; fi
    local c tun="${TUN_NAME:-wg-arta}" entry
    "$bin" -t mangle -A "$chain" -o "$tun" -j RETURN 2>/dev/null || true
    # Never send local/loopback traffic into the tunnel (systemd-resolved).
    "$bin" -t mangle -A "$chain" -o lo -j RETURN 2>/dev/null || true
    if [[ "$fam" == "v4" ]]; then
        "$bin" -t mangle -A "$chain" -d 127.0.0.0/8 -j RETURN 2>/dev/null || true
        "$bin" -t mangle -A "$chain" -d 169.254.0.0/16 -j RETURN 2>/dev/null || true
        "$bin" -t mangle -A "$chain" -d 224.0.0.0/4 -j RETURN 2>/dev/null || true
        "$bin" -t mangle -A "$chain" -d 255.255.255.255/32 -j RETURN 2>/dev/null || true
    else
        "$bin" -t mangle -A "$chain" -d ::1/128 -j RETURN 2>/dev/null || true
        "$bin" -t mangle -A "$chain" -d fe80::/10 -j RETURN 2>/dev/null || true
        "$bin" -t mangle -A "$chain" -d ff00::/8 -j RETURN 2>/dev/null || true
    fi

    while IFS= read -r c; do
        [[ -z "$c" ]] && continue
        valid_ifname "$c" || continue
        "$bin" -t mangle -A "$chain" -o "$c" -j RETURN 2>/dev/null || true
    done < <(arta_config_list "${EXCLUDED_IFACES:-}")

    if [[ "$fam" == "v4" ]]; then
        local -a dests=()
        for c in $(arta_config_list "${EXCLUDED_DESTS:-}"); do
            valid_ipv4_cidr "$c" || { valid_ipv4 "$c" && c="$c/32"; } || continue
            dests+=("$c")
        done
        if [[ "${TUN_IPV4_ENABLED:-1}" == "1" && -n "${LINUX_TUN_IP:-}" ]]; then
            dests+=("$(ipv4_cidr_network "${LINUX_TUN_IP}/${TUN_PREFIX:-30}")")
        fi
        case "${TUNNEL_TYPE:-wireguard}" in
            wireguard) [[ -n "${WG_PEER_ENDPOINT:-}" ]] && valid_ipv4 "${WG_PEER_ENDPOINT}" && dests+=("${WG_PEER_ENDPOINT}/32") ;;
            gre|ipip) [[ -n "${GRE_REMOTE:-}" ]] && valid_ipv4 "${GRE_REMOTE}" && dests+=("${GRE_REMOTE}/32") ;;
        esac
        [[ -n "${PUBLIC_IP:-}" ]] && valid_ipv4 "${PUBLIC_IP}" && dests+=("${PUBLIC_IP}/32")
        for c in "${dests[@]}"; do
            [[ -n "$c" ]] && "$bin" -t mangle -A "$chain" -d "$c" -j RETURN 2>/dev/null || true
        done
        for c in $(arta_config_list "${EXCLUDED_SRCS:-}"); do
            valid_ipv4_cidr "$c" || { valid_ipv4 "$c" && c="$c/32"; } || continue
            "$bin" -t mangle -A "$chain" -s "$c" -j RETURN 2>/dev/null || true
        done
    else
        for c in $(arta_config_list "${EXCLUDED_DESTS:-}"); do
            valid_ipv6_cidr "$c" || { valid_ipv6 "$c" && c="$c/128"; } || continue
            "$bin" -t mangle -A "$chain" -d "$c" -j RETURN 2>/dev/null || true
        done
        for c in $(arta_config_list "${EXCLUDED_SRCS:-}"); do
            valid_ipv6_cidr "$c" || { valid_ipv6 "$c" && c="$c/128"; } || continue
            "$bin" -t mangle -A "$chain" -s "$c" -j RETURN 2>/dev/null || true
        done
    fi
}

# Add port exclusions from the exclusion table.
__ipt_port_exclusions() {
    local bin="$1" chain="$2"
    local kind proto port addr ifc comment
    while IFS='|' read -r kind proto port addr ifc comment; do
        case "$kind" in
            dport|sport)
                [[ -z "$port" ]] && continue
                local opt="--dport"
                [[ "$kind" == "sport" ]] && opt="--sport"
                local p="${port//-/:}"
                "$bin" -t mangle -A "$chain" -p "$proto" "$opt" "$p" -j RETURN 2>/dev/null || true
                ;;
        esac
    done < <(declare -F excl_export_ipt >/dev/null 2>&1 && excl_export_ipt)
}

__ipt_dns_exclusions() {
    local bin="$1" chain="$2"
    [[ "${INCLUDE_DNS:-1}" == "1" ]] && return 0
    "$bin" -t mangle -A "$chain" -p udp --dport 53 -j RETURN 2>/dev/null || true
    "$bin" -t mangle -A "$chain" -p tcp --dport 53 -j RETURN 2>/dev/null || true
}

__ipt_cgroup_supported() {
    [[ -f /sys/fs/cgroup/cgroup.controllers ]] || return 1
    iptables -m cgroup -h 2>/dev/null | grep -q -- '--path'
}

# Emit the marking rules for one family.
__ipt_marking() {
    local fam="$1" chain="$2" bin
    if [[ "$fam" == "v4" ]]; then bin="__ipt"; else bin="__ipt6"; fi
    local mark="${FW_MARK:-0x1a2b}" mask="${FW_MARK_MASK:-0xffffffff}"
    local mode="${ROUTING_MODE:-all}"
    local -a base=( -m conntrack --ctstate NEW )

    case "${CLASSIFIER:-cgroup}" in
        uid)
            base+=( -m owner --uid-owner "${XRAY_UID:-0}" ) ;;
        xray-mark)
            # Xray marked the packet itself (SO_MARK); count and leave it alone.
            "$bin" -t mangle -A "$chain" -m mark --mark "$mark/$mask" -j ACCEPT 2>/dev/null || true
            return 0 ;;
        global)
            : ;;
        cgroup)
            if ! __ipt_cgroup_supported; then
                arta_set_error "iptables cgroup v2 matching is not available; use nftables or the uid classifier"
                return 1
            fi
            base+=( -m cgroup --path "${XRAY_SLICE:-arta-xray.slice}" ) ;;
        global) : ;;
        *)
            arta_set_error "unsupported CLASSIFIER '${CLASSIFIER:-unset}': no marking rule generated"
            return 1 ;;
    esac

    "$bin" -t mangle -A "$chain" -m connmark --mark "$mark/$mask" -j MARK --set-mark "$mark" 2>/dev/null || true

    local -a dests=() ports=() protos=()
    local c p
    case "$mode" in
        ipv4) [[ "$fam" == "v6" ]] && return 0 ;;
        ipv6) [[ "$fam" == "v4" ]] && return 0 ;;
        destinations)
            if [[ "$fam" == "v4" ]]; then
                for c in $(arta_config_list "${ALLOWED_DESTS:-}"); do
                    valid_ipv4_cidr "$c" || { valid_ipv4 "$c" && c="$c/32"; } || continue
                    dests+=("$c")
                done
            else
                for c in $(arta_config_list "${ALLOWED_DESTS:-}"); do
                    valid_ipv6_cidr "$c" || { valid_ipv6 "$c" && c="$c/128"; } || continue
                    dests+=("$c")
                done
            fi
            (("${#dests[@]}" > 0)) || return 0
            ;;
        ports)
            for p in $(arta_config_list "${ROUTED_PORTS:-}"); do
                ports+=("${p//-/:}")
            done
            (("${#ports[@]}" > 0)) || return 0
            ;;
        protocol)
            for p in $(arta_config_list "${ROUTED_PROTOCOLS:-}"); do
                case "$p" in
                    tcp+udp|any) protos+=(tcp udp) ;;
                    *) protos+=("$p") ;;
                esac
            done
            (("${#protos[@]}" > 0)) || return 0
            ;;
    esac

    local -a cnd
    if [[ "$mode" == "destinations" ]]; then
        for c in "${dests[@]}"; do
            cnd=("${base[@]}" -d "$c")
            "$bin" -t mangle -A "$chain" "${cnd[@]}" -j MARK --set-mark "$mark" 2>/dev/null || true
            "$bin" -t mangle -A "$chain" "${cnd[@]}" -j CONNMARK --save-mark --nfmask "$mask" --ctmask "$mask" 2>/dev/null || true
        done
    elif [[ "$mode" == "ports" ]]; then
        local plist
        plist="$(IFS=,; echo "${ports[*]}")"
        for p in tcp udp; do
            cnd=("${base[@]}" -p "$p" -m multiport --dports "$plist")
            "$bin" -t mangle -A "$chain" "${cnd[@]}" -j MARK --set-mark "$mark" 2>/dev/null || true
            "$bin" -t mangle -A "$chain" "${cnd[@]}" -j CONNMARK --save-mark --nfmask "$mask" --ctmask "$mask" 2>/dev/null || true
        done
    elif [[ "$mode" == "protocol" ]]; then
        for p in "${protos[@]}"; do
            cnd=("${base[@]}" -p "$p")
            "$bin" -t mangle -A "$chain" "${cnd[@]}" -j MARK --set-mark "$mark" 2>/dev/null || true
            "$bin" -t mangle -A "$chain" "${cnd[@]}" -j CONNMARK --save-mark --nfmask "$mask" --ctmask "$mask" 2>/dev/null || true
        done
    else
        "$bin" -t mangle -A "$chain" "${base[@]}" -j MARK --set-mark "$mark" 2>/dev/null || true
        "$bin" -t mangle -A "$chain" "${base[@]}" -j CONNMARK --save-mark --nfmask "$mask" --ctmask "$mask" 2>/dev/null || true
    fi
    return 0
}

fw_ipt_apply() {
    arta_cmd_exists iptables || { arta_set_error "iptables is not installed"; return 1; }
    arta_cmd_exists ip6tables || true
    [[ "${ROUTING_ENABLED:-0}" == "1" ]] || { arta_warn "routing disabled; skipping iptables marking"; }

    local tun="${TUN_NAME:-wg-arta}"

    __ipt_chain_ensure __ipt mangle "${ARTA_IPT_OUT_CHAIN}"
    __ipt_exclusions v4 "${ARTA_IPT_OUT_CHAIN}"
    __ipt_port_exclusions __ipt "${ARTA_IPT_OUT_CHAIN}"
    __ipt_dns_exclusions __ipt "${ARTA_IPT_OUT_CHAIN}"
    __ipt_marking v4 "${ARTA_IPT_OUT_CHAIN}" || return 1
    __ipt_jump_ensure __ipt mangle OUTPUT "${ARTA_IPT_OUT_CHAIN}" 1

    if [[ "${IPV6_ROUTE:-off}" == "on" || ( "${IPV6_ROUTE:-off}" == "auto" && "${TUN_IPV6_ENABLED:-0}" == "1" ) ]]; then
        __ipt_chain_ensure __ipt6 mangle "${ARTA_IPT_OUT_CHAIN}"
        __ipt_exclusions v6 "${ARTA_IPT_OUT_CHAIN}"
        __ipt_port_exclusions __ipt6 "${ARTA_IPT_OUT_CHAIN}"
        __ipt_dns_exclusions __ipt6 "${ARTA_IPT_OUT_CHAIN}"
        __ipt_marking v6 "${ARTA_IPT_OUT_CHAIN}" || return 1
        __ipt_jump_ensure __ipt6 mangle OUTPUT "${ARTA_IPT_OUT_CHAIN}" 1
    fi

    if [[ "${FW_MSS_CLAMP:-1}" == "1" && "${MSS_CLAMP:-1}" == "1" ]]; then
        local mss="${MSS_VALUE:-1360}"
        valid_mtu "$mss" || mss=1360
        __ipt_chain_ensure __ipt mangle "${ARTA_IPT_MSS_CHAIN}"
        __ipt -t mangle -A "${ARTA_IPT_MSS_CHAIN}" -o "$tun" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss" 2>/dev/null || true
        __ipt_jump_ensure __ipt mangle POSTROUTING "${ARTA_IPT_MSS_CHAIN}" 1
    fi

    if [[ "${FW_MASQUERADE:-0}" == "1" ]]; then
        __ipt_chain_ensure __ipt nat "${ARTA_IPT_NAT_CHAIN}"
        __ipt -t nat -A "${ARTA_IPT_NAT_CHAIN}" -o "$tun" -j MASQUERADE 2>/dev/null || true
        __ipt_jump_ensure __ipt nat POSTROUTING "${ARTA_IPT_NAT_CHAIN}" 1
    fi

    if [[ "${FW_OPEN_TUNNEL_PORT:-1}" == "1" ]]; then
        __ipt_chain_ensure __ipt filter "${ARTA_IPT_IN_CHAIN}"
        case "${TUNNEL_TYPE:-wireguard}" in
            wireguard) __ipt -t filter -A "${ARTA_IPT_IN_CHAIN}" -p udp --dport "${WG_LISTEN_PORT:-51820}" -j ACCEPT 2>/dev/null || true ;;
            gre) __ipt -t filter -A "${ARTA_IPT_IN_CHAIN}" -p gre -j ACCEPT 2>/dev/null || true ;;
            ipip) __ipt -t filter -A "${ARTA_IPT_IN_CHAIN}" -p 4 -j ACCEPT 2>/dev/null || true ;;
        esac
        __ipt_jump_ensure __ipt filter INPUT "${ARTA_IPT_IN_CHAIN}" 1
    fi
    return 0
}

fw_ipt_teardown() {
    if arta_cmd_exists iptables; then
        __ipt_jump_remove __ipt mangle OUTPUT "${ARTA_IPT_OUT_CHAIN}"
        __ipt_jump_remove __ipt mangle POSTROUTING "${ARTA_IPT_MSS_CHAIN}"
        __ipt_jump_remove __ipt nat POSTROUTING "${ARTA_IPT_NAT_CHAIN}"
        __ipt_jump_remove __ipt filter INPUT "${ARTA_IPT_IN_CHAIN}"
        __ipt -t mangle -F "${ARTA_IPT_OUT_CHAIN}" 2>/dev/null || true
        __ipt -t mangle -X "${ARTA_IPT_OUT_CHAIN}" 2>/dev/null || true
        __ipt -t mangle -F "${ARTA_IPT_MSS_CHAIN}" 2>/dev/null || true
        __ipt -t mangle -X "${ARTA_IPT_MSS_CHAIN}" 2>/dev/null || true
        __ipt -t nat -F "${ARTA_IPT_NAT_CHAIN}" 2>/dev/null || true
        __ipt -t nat -X "${ARTA_IPT_NAT_CHAIN}" 2>/dev/null || true
        __ipt -t filter -F "${ARTA_IPT_IN_CHAIN}" 2>/dev/null || true
        __ipt -t filter -X "${ARTA_IPT_IN_CHAIN}" 2>/dev/null || true
    fi
    if arta_cmd_exists ip6tables; then
        __ipt_jump_remove __ipt6 mangle OUTPUT "${ARTA_IPT_OUT_CHAIN}"
        ip6tables -t mangle -F "${ARTA_IPT_OUT_CHAIN}" 2>/dev/null || true
        ip6tables -t mangle -X "${ARTA_IPT_OUT_CHAIN}" 2>/dev/null || true
    fi
    return 0
}

fw_ipt_exists() {
    arta_cmd_exists iptables || return 1
    iptables -t mangle -n -L "${ARTA_IPT_OUT_CHAIN}" >/dev/null 2>&1
}

fw_ipt_status() {
    if ! fw_ipt_exists; then
        printf 'iptables chain %s : absent\n' "${ARTA_IPT_OUT_CHAIN}"
        return 1
    fi
    printf 'iptables chain %s (mangle):\n' "${ARTA_IPT_OUT_CHAIN}"
    iptables -t mangle -vnL "${ARTA_IPT_OUT_CHAIN}" 2>/dev/null | head -n 20
    if iptables -t mangle -n -L "${ARTA_IPT_MSS_CHAIN}" >/dev/null 2>&1; then
        printf 'iptables chain %s (mss) present\n' "${ARTA_IPT_MSS_CHAIN}"
    fi
    if iptables -t nat -n -L "${ARTA_IPT_NAT_CHAIN}" >/dev/null 2>&1; then
        printf 'iptables chain %s (nat) present\n' "${ARTA_IPT_NAT_CHAIN}"
    fi
    return 0
}

fw_ipt_list_own() {
    arta_cmd_exists iptables || return 1
    iptables -t mangle -S "${ARTA_IPT_OUT_CHAIN}" 2>/dev/null
    iptables -t mangle -S "${ARTA_IPT_MSS_CHAIN}" 2>/dev/null
    iptables -t nat -S "${ARTA_IPT_NAT_CHAIN}" 2>/dev/null
    iptables -t filter -S "${ARTA_IPT_IN_CHAIN}" 2>/dev/null
    return 0
}

:
