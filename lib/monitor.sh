#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - live monitoring
#
# Read-only module. All values are collected from the live kernel and services
# (ip, /sys/class/net, wg, ss, systemctl, nft, iptables); nothing is simulated.
#
#   mon_snapshot [key=value ...]  machine readable one-line-per-key snapshot
#   mon_dashboard [interval]     pretty screen (refresh loop on a tty)
#   mon_traffic [interval] [n]   live rx/tx Mbps from two sysfs samples
#   mon_json                     the snapshot as a JSON object
#
# A missing tunnel/interface is reported as tunnel_state=down instead of
# failing; the counters and WireGuard fields stay 0/-1 in that case.
# ==============================================================================

declare -g MON__HS=-1 MON__RX=0 MON__TX=0
declare -g _MON_STOP=0

_mon_run() {
    if arta_cmd_exists timeout; then
        timeout 5 "$@"
    else
        "$@"
    fi
}

_mon_tun() { printf '%s' "${TUN_NAME:-wg-arta}"; }

_mon_iface_up() {
    local tun
    tun="$(_mon_tun)"
    arta_iface_exists "$tun" || return 1
    [[ "$(cat "/sys/class/net/${tun}/operstate" 2>/dev/null)" != "down" ]] && return 0
    ip link show dev "$tun" 2>/dev/null | grep -q 'state UP'
}

_mon_stat() {
    local v
    v="$(cat "/sys/class/net/${1}/statistics/${2}" 2>/dev/null)"
    [[ "$v" =~ ^[0-9]+$ ]] || v=0
    printf '%s' "$v"
}

_mon_mtu() {
    local v
    v="$(cat "/sys/class/net/${1}/mtu" 2>/dev/null)"
    [[ "$v" =~ ^[0-9]+$ ]] || v=0
    printf '%s' "$v"
}

_mon_addr4() {
    local a
    a="$(ip -4 -o addr show dev "$1" scope global 2>/dev/null | awk 'NR==1 {print $4}')"
    a="${a%%/*}"
    printf '%s' "$a"
}

_mon_addr6() {
    local a
    a="$(ip -6 -o addr show dev "$1" scope global 2>/dev/null | awk 'NR==1 {print $4}')"
    a="${a%%/*}"
    printf '%s' "$a"
}

_mon_wg_stats() {
    MON__HS=-1; MON__RX=0; MON__TX=0
    local ifc="$1" out ts now rx tx
    arta_cmd_exists wg || return 0
    _mon_run wg show "$ifc" latest-handshakes >/dev/null 2>&1 || return 0
    out="$(_mon_run wg show "$ifc" latest-handshakes 2>/dev/null | awk 'NR==1 {print $2}')"
    now="$(date +%s)"
    if [[ "$out" =~ ^[0-9]+$ ]] && (( 10#$out > 0 )); then
        ts=$((10#$out))
        MON__HS=$((now - ts))
        (( MON__HS < 0 )) && MON__HS=0
    fi
    out="$(_mon_run wg show "$ifc" transfer 2>/dev/null | awk 'NR==1 {print $2, $3}')"
    rx=""; tx=""
    read -r rx tx <<<"$out"
    [[ "$rx" =~ ^[0-9]+$ ]] && MON__RX=$((10#$rx))
    [[ "$tx" =~ ^[0-9]+$ ]] && MON__TX=$((10#$tx))
    return 0
}

_mon_service_active() {
    local svc="${1:-}"
    [[ -n "$svc" ]] || return 1
    if declare -F arta_has_systemd >/dev/null 2>&1 && arta_has_systemd; then
        systemctl is-active --quiet "$svc" 2>/dev/null && return 0
    fi
    return 1
}

_mon_xray_proc() {
    # Prints 'uid pid' of the first Xray/3x-ui process, or nothing.
    arta_cmd_exists ps || return 1
    ps -eo uid=,pid=,comm= 2>/dev/null | awk '
        $3 ~ /^xray/ || $3 ~ /^3x-ui/ || $3 ~ /^3x_ui/ {print $1, $2; exit}'
}

_mon_xray_active() {
    local svc="${XRAY_SERVICE:-}" proc
    if _mon_service_active "$svc"; then printf '1'; return 0; fi
    proc="$(_mon_xray_proc 2>/dev/null)"
    if [[ -n "$proc" ]]; then printf '1'; return 0; fi
    printf '0'
}

_mon_xray_uid() {
    local out uid="${XRAY_UID:-}"
    out="$(_mon_xray_proc 2>/dev/null)"
    if [[ -n "$out" ]]; then
        printf '%s' "${out%% *}"
        return 0
    fi
    printf '%s' "$uid"
}

_mon_panel_active() {
    if _mon_service_active "${PANEL_SERVICE:-}"; then printf '1'; return 0; fi
    if [[ -n "${PANEL_PORT:-}" ]] && arta_cmd_exists ss && arta_port_listening "$PANEL_PORT"; then
        printf '1'; return 0
    fi
    printf '0'
}

_mon_mark_present() {
    local line v dec
    arta_cmd_exists ip || { printf '0'; return 0; }
    dec=$(( ${FW_MARK:-0x1a2b} )) 2>/dev/null || dec=0
    (( dec > 0 )) || { printf '0'; return 0; }
    while IFS= read -r line; do
        [[ "$line" == *fwmark* ]] || continue
        v="${line#*fwmark}"
        v="${v# }"
        v="${v%%/*}"
        v="${v%% *}"
        [[ "$v" =~ ^(0x[0-9A-Fa-f]+|[0-9]+)$ ]] || continue
        if (( $((v)) == dec )); then printf '1'; return 0; fi
    done < <(ip rule show 2>/dev/null)
    printf '0'
}

_mon_table_route_present() {
    local table_id="${ROUTE_TABLE_ID:-1000}" routes
    arta_cmd_exists ip || { printf '0'; return 0; }
    routes="$(ip route show table "$table_id" 2>/dev/null)"
    if [[ -n "$routes" ]]; then printf '1'; else printf '0'; fi
}

_mon_fw_backend() {
    local cfg="${FW_BACKEND:-auto}"
    if arta_cmd_exists nft && _mon_run nft list table inet "${ARTA_NFT_TABLE}" >/dev/null 2>&1; then
        printf 'nft'; return 0
    fi
    if arta_cmd_exists iptables && _mon_run iptables -w 2 -S "${ARTA_IPT_OUT_CHAIN}" >/dev/null 2>&1; then
        printf 'iptables'; return 0
    fi
    case "$cfg" in
        nft) arta_cmd_exists nft && { printf 'nft'; return 0; } ;;
        iptables) arta_cmd_exists iptables && { printf 'iptables'; return 0; } ;;
        *)
            if arta_cmd_exists nft; then printf 'nft'; return 0; fi
            if arta_cmd_exists iptables; then printf 'iptables'; return 0; fi
            ;;
    esac
    printf 'none'
}

_mon_own_rule_count() {
    local n=0 out cnt chain fam tbl
    if arta_cmd_exists nft; then
        for chain in "inet ${ARTA_NFT_TABLE}" "ip ${ARTA_NFT_NAT_TABLE}"; do
            read -r fam tbl <<<"$chain"
            out="$(_mon_run nft -a list table "$fam" "$tbl" 2>/dev/null)" || continue
            [[ -n "$out" ]] || continue
            cnt="$(printf '%s\n' "$out" | grep -c '# handle ')"
            [[ "$cnt" =~ ^[0-9]+$ ]] && n=$((n + cnt))
        done
    fi
    if arta_cmd_exists iptables; then
        for chain in "${ARTA_IPT_OUT_CHAIN}" "${ARTA_IPT_FWD_CHAIN}" "${ARTA_IPT_NAT_CHAIN}" "${ARTA_IPT_MSS_CHAIN}"; do
            out="$(_mon_run iptables -w 2 -S "$chain" 2>/dev/null)" || continue
            [[ -n "$out" ]] || continue
            cnt="$(printf '%s\n' "$out" | grep -v '^-N ' | grep -c .)"
            [[ "$cnt" =~ ^[0-9]+$ ]] && n=$((n + cnt))
        done
    fi
    printf '%s' "$n"
}

# Print the full monitoring snapshot as key=value lines (stable order).
mon_snapshot() {
    local tun state="down" ip4="" mtu=0 rx=0 tx=0 rxp=0 txp=0
    local routing_enabled rule_count mark_present table_present
    local xray_active xray_uid panel_active fw_backend own_rules generated_at
    tun="$(_mon_tun)"
    if arta_iface_exists "$tun"; then
        state="up"
        if [[ "$(cat "/sys/class/net/${tun}/operstate" 2>/dev/null)" == "down" ]]; then
            state="down"
        elif ! ip link show dev "$tun" 2>/dev/null | grep -q '<[^>]*UP'; then
            state="down"
        fi
        ip4="$(_mon_addr4 "$tun")"
        if [[ -z "$ip4" && "${TUN_IPV6_ENABLED:-0}" == "1" ]]; then
            ip4="$(_mon_addr6 "$tun")"
        fi
        mtu="$(_mon_mtu "$tun")"
        rx="$(_mon_stat "$tun" rx_bytes)"
        tx="$(_mon_stat "$tun" tx_bytes)"
        rxp="$(_mon_stat "$tun" rx_packets)"
        txp="$(_mon_stat "$tun" tx_packets)"
    fi
    _mon_wg_stats "$tun"
    routing_enabled="$(arta_bool "${ROUTING_ENABLED:-0}")"
    rule_count="$(ip rule show 2>/dev/null | awk 'END {print NR}')"
    [[ "$rule_count" =~ ^[0-9]+$ ]] || rule_count=0
    mark_present="$(_mon_mark_present)"
    table_present="$(_mon_table_route_present)"
    xray_active="$(_mon_xray_active)"
    xray_uid="$(_mon_xray_uid)"
    panel_active="$(_mon_panel_active)"
    fw_backend="$(_mon_fw_backend)"
    own_rules="$(_mon_own_rule_count)"
    generated_at="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)"
    [[ -n "$generated_at" ]] || generated_at="$(arta_ts)"

    printf 'tunnel_state=%s\n' "$state"
    printf 'tunnel_ip=%s\n' "$ip4"
    printf 'mtu=%s\n' "$mtu"
    printf 'rx_bytes=%s\n' "$rx"
    printf 'tx_bytes=%s\n' "$tx"
    printf 'rx_packets=%s\n' "$rxp"
    printf 'tx_packets=%s\n' "$txp"
    printf 'wg_handshake_age=%s\n' "$MON__HS"
    printf 'wg_rx=%s\n' "$MON__RX"
    printf 'wg_tx=%s\n' "$MON__TX"
    printf 'routing_enabled=%s\n' "$routing_enabled"
    printf 'rule_count=%s\n' "$rule_count"
    printf 'mark_rule_present=%s\n' "$mark_present"
    printf 'table_route_present=%s\n' "$table_present"
    printf 'xray_active=%s\n' "$xray_active"
    printf 'xray_uid=%s\n' "$xray_uid"
    printf 'panel_active=%s\n' "$panel_active"
    printf 'firewall_backend=%s\n' "$fw_backend"
    printf 'own_rule_count=%s\n' "$own_rules"
    printf 'generated_at=%s\n' "$generated_at"
    return 0
}

_mon_mbps() {
    awk -v b="$1" -v s="$2" 'BEGIN { if (s <= 0) s = 1; printf "%.2f", (b * 8) / s / 1000000 }'
}

_mon_dashboard_render() {
    local -A s=()
    local line k v tun hs
    while IFS= read -r line; do
        [[ "$line" == *=* ]] || continue
        k="${line%%=*}"; v="${line#*=}"
        s["$k"]="$v"
    done < <(mon_snapshot)
    tun="$(_mon_tun)"
    printf '\n%s%s%s\n' "$C_BOLD" "Arta V2Ray Traffic Gateway - monitor" "$C_RESET"
    printf '%sHost: %s   Generated: %s%s\n' "$C_DIM" "$(arta_hostname)" "${s[generated_at]:-?}" "$C_RESET"
    printf '%s\n' "------------------------------------------------------------------------------"
    if [[ "${s[tunnel_state]:-down}" == "up" ]]; then
        printf '%s Tunnel %s%s : UP\n' "$C_GREEN" "$tun" "$C_RESET"
    else
        printf '%s Tunnel %s%s : DOWN\n' "$C_RED" "$tun" "$C_RESET"
    fi
    printf '   IPv4: %s   MTU: %s\n' "${s[tunnel_ip]:--}" "${s[mtu]:-0}"
    hs="${s[wg_handshake_age]:--1}"
    if [[ "$hs" =~ ^[0-9]+$ ]] && (( hs >= 0 )); then
        printf '   WireGuard: handshake %s ago, rx %s, tx %s\n' \
            "$(arta_duration_human "$hs")" "$(arta_bytes "${s[wg_rx]:-0}")" "$(arta_bytes "${s[wg_tx]:-0}")"
    else
        printf '   WireGuard: no handshake (not a WireGuard tunnel or peer idle)\n'
    fi
    printf '   Counters: rx %s / %s pkts, tx %s / %s pkts\n' \
        "$(arta_bytes "${s[rx_bytes]:-0}")" "${s[rx_packets]:-0}" \
        "$(arta_bytes "${s[tx_bytes]:-0}")" "${s[tx_packets]:-0}"
    printf '\n%s Routing %s\n' "$C_BOLD" "$C_RESET"
    printf '   enabled: %s   ip rules: %s   fwmark rule: %s   table %s route: %s\n' \
        "${s[routing_enabled]:-0}" "${s[rule_count]:-0}" \
        "$(_mon_yesno "${s[mark_rule_present]:-0}")" "${ROUTE_TABLE_ID:-1000}" \
        "$(_mon_yesno "${s[table_route_present]:-0}")"
    printf '\n%s Services %s\n' "$C_BOLD" "$C_RESET"
    printf '   xray: %s (uid %s)   panel: %s\n' \
        "$(_mon_yesno "${s[xray_active]:-0}")" "${s[xray_uid]:--}" \
        "$(_mon_yesno "${s[panel_active]:-0}")"
    printf '   firewall: %s, own rules: %s\n' "${s[firewall_backend]:-none}" "${s[own_rule_count]:-0}"
    printf '%s\n' "------------------------------------------------------------------------------"
    if [[ -t 1 && "${ARTA_NONINTERACTIVE:-0}" != "1" ]]; then
        printf '%sLive refresh every %ss - press Ctrl-C to quit.%s\n' "$C_DIM" "${MON_INTERVAL:-2}" "$C_RESET"
    else
        printf '%sSnapshot (non-interactive).%s\n' "$C_DIM" "$C_RESET"
    fi
}

_mon_yesno() {
    if [[ "${1:-0}" == "1" ]]; then printf 'yes'; else printf 'no'; fi
}

# mon_dashboard [interval] [count] - one screen on a pipe, refresh loop on a tty.
mon_dashboard() {
    local interval="${1:-${MONITOR_INTERVAL:-2}}" count="${2:-0}" loop=0 i=0
    [[ "$interval" =~ ^[0-9]+$ ]] || { arta_err "invalid interval '$interval'"; return 1; }
    (( interval >= 1 )) || interval=1
    if [[ -t 1 && "${ARTA_NONINTERACTIVE:-0}" != "1" ]]; then loop=1; fi
    _MON_STOP=0
    if (( loop )); then
        trap '_MON_STOP=1' INT TERM
        tput civis 2>/dev/null || true
    fi
    while :; do
        if (( loop )); then printf '\033[H\033[2J'; fi
        _mon_dashboard_render
        i=$((i + 1))
        (( loop )) || break
        (( count > 0 && i >= count )) && break
        sleep "$interval" 2>/dev/null || true
        if (( _MON_STOP )); then break; fi
    done
    if (( loop )); then
        trap - INT TERM
        tput cnorm 2>/dev/null || true
        printf '\n'
    fi
    return 0
}

# mon_traffic [interval] [count] - live Mbps from two sysfs samples.
mon_traffic() {
    local interval="${1:-${MONITOR_INTERVAL:-2}}" count="${2:-0}"
    local tun prx ptx rx tx drx dtx i=0 loop=0
    [[ "$interval" =~ ^[0-9]+$ ]] || { arta_err "invalid interval '$interval'"; return 1; }
    (( interval >= 1 )) || interval=1
    [[ "$count" =~ ^[0-9]+$ ]] || { arta_err "invalid count '$count'"; return 1; }
    tun="$(_mon_tun)"
    if ! arta_iface_exists "$tun"; then
        printf 'Tunnel %s: down (interface absent)\n' "$tun"
        ARTA_LAST_ERROR="tunnel interface $tun is absent"
        return 1
    fi
    prx="$(_mon_stat "$tun" rx_bytes)"
    ptx="$(_mon_stat "$tun" tx_bytes)"
    printf 'Traffic on %s (sample interval %ss):\n' "$tun" "$interval"
    if (( count == 0 )); then
        if [[ -t 1 && "${ARTA_NONINTERACTIVE:-0}" != "1" ]]; then loop=1; else count=1; fi
    fi
    _MON_STOP=0
    if (( loop )); then
        trap '_MON_STOP=1' INT TERM
    fi
    while :; do
        sleep "$interval" 2>/dev/null || true
        if (( _MON_STOP )); then break; fi
        rx="$(_mon_stat "$tun" rx_bytes)"
        tx="$(_mon_stat "$tun" tx_bytes)"
        drx=$((rx - prx)); (( drx < 0 )) && drx=0
        dtx=$((tx - ptx)); (( dtx < 0 )) && dtx=0
        printf '%s  RX %8s Mbps  TX %8s Mbps  (total RX %s, TX %s)\n' \
            "$(date '+%H:%M:%S')" "$(_mon_mbps "$drx" "$interval")" "$(_mon_mbps "$dtx" "$interval")" \
            "$(arta_bytes "$rx")" "$(arta_bytes "$tx")"
        prx=$rx; ptx=$tx
        i=$((i + 1))
        (( count > 0 && i >= count )) && break
    done
    if (( loop )); then
        trap - INT TERM
        printf '\n'
    fi
    return 0
}

# Print the snapshot as one JSON object (jq when available, manual otherwise).
mon_json() {
    local snap line k v first=1
    snap="$(mon_snapshot)" || { ARTA_LAST_ERROR="failed to collect monitoring snapshot"; return 1; }
    if arta_cmd_exists jq; then
        printf '%s\n' "$snap" | jq -R -s -c '
            split("\n") | map(select(length > 0))
            | map(split("=") | {(.[0]): (.[1:] | join("="))})
            | add
            | with_entries(if (.value | test("^-?[0-9]+$")) then .value |= tonumber else . end)
        '
        return 0
    fi
    printf '{'
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        k="${line%%=*}"; v="${line#*=}"
        (( first )) || printf ','
        first=0
        if [[ "$v" =~ ^-?[0-9]+$ ]]; then
            printf '"%s":%s' "$(arta_json_escape "$k")" "$v"
        else
            printf '"%s":"%s"' "$(arta_json_escape "$k")" "$(arta_json_escape "$v")"
        fi
    done <<<"$snap"
    printf '}\n'
    return 0
}

: