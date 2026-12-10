#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - network diagnostics
#
# Every check performs a real probe against the live system; nothing is faked.
# Missing commands, an absent tunnel or a lost network path are reported as
# failures/skips with a clear message. Every external call is bounded by
# `timeout` (when available) and per-command timeouts, so nothing can hang.
#
# Environment knobs (all optional):
#   ARTA_DIAG_TIMEOUT       per-probe wait in seconds (default 2)
#   ARTA_DIAG_CURL_TIMEOUT  curl --max-time in seconds (default 2x wait)
#   ARTA_DIAG_DNS_HOST      hostname used by diag_dns (default example.com)
#
# Read-only module: it never changes routes, rules, firewall or services.
# ==============================================================================

# --- helpers ------------------------------------------------------------------
_diag_wait() {
    local w="${ARTA_DIAG_TIMEOUT:-2}"
    [[ "$w" =~ ^[0-9]+$ ]] && (( w >= 1 )) || w=2
    printf '%s' "$w"
}

# _diag_run <seconds> <command...> - run a command with a hard timeout.
_diag_run() {
    local secs="$1"; shift
    if arta_cmd_exists timeout; then
        timeout --kill-after=1 "$secs" "$@"
    else
        "$@"
    fi
}

_diag_http_timeout() {
    local t="${ARTA_DIAG_CURL_TIMEOUT:-}" w
    if valid_uint "$t" && (( t >= 1 )); then printf '%s' "$t"; return 0; fi
    w="$(_diag_wait)"
    t=$((w * 2))
    (( t >= 2 )) || t=2
    printf '%s' "$t"
}

_diag_tun() { printf '%s' "${TUN_NAME:-wg-arta}"; }

_diag_tunnel_up() {
    local tun
    tun="$(_diag_tun)"
    [[ -n "$tun" ]] || return 1
    arta_iface_exists "$tun" || return 1
    [[ "$(cat "/sys/class/net/${tun}/operstate" 2>/dev/null)" != "down" ]] && return 0
    ip link show dev "$tun" 2>/dev/null | grep -q 'state UP'
}

_diag_peer() { printf '%s' "${MIKROTIK_TUN_IP:-}"; }

_diag_local4() {
    local tun addr
    tun="$(_diag_tun)"
    addr="$(arta_iface_addr4 "$tun" 2>/dev/null)"
    addr="${addr%%/*}"
    [[ -n "$addr" ]] || addr="${LINUX_TUN_IP:-}"
    printf '%s' "$addr"
}

_diag_fw_backend() {
    local cfg="${FW_BACKEND:-auto}"
    if arta_cmd_exists nft && _diag_run 5 nft list table inet "${ARTA_NFT_TABLE}" >/dev/null 2>&1; then
        printf 'nft'; return 0
    fi
    if arta_cmd_exists iptables && _diag_run 5 iptables -w 2 -S "${ARTA_IPT_OUT_CHAIN}" >/dev/null 2>&1; then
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

_diag_mark_rule_present() {
    local line v dec
    arta_cmd_exists ip || return 1
    dec=$(( ${FW_MARK:-0x1a2b} )) 2>/dev/null || dec=0
    (( dec > 0 )) || return 1
    while IFS= read -r line; do
        [[ "$line" == *fwmark* ]] || continue
        v="${line#*fwmark}"
        v="${v# }"
        v="${v%%/*}"
        v="${v%% *}"
        [[ "$v" =~ ^(0x[0-9A-Fa-f]+|[0-9]+)$ ]] || continue
        (( $((v)) == dec )) && return 0
    done < <(ip rule show 2>/dev/null)
    return 1
}

_diag_result() {
    # _diag_result <ok|fail> <message>
    if [[ "$1" == "ok" ]]; then
        arta_ok "$2"
    else
        ARTA_LAST_ERROR="$2"
        arta_err "$2"
    fi
}

# --- checks -------------------------------------------------------------------

diag_ping_tunnel() {
    local tun peer wait out rc
    if ! arta_cmd_exists ping; then
        _diag_result fail "ping (iputils-ping) is not installed"
        return 1
    fi
    tun="$(_diag_tun)"
    peer="${1:-$(_diag_peer)}"
    wait="$(_diag_wait)"
    if ! _diag_tunnel_up; then
        printf 'Tunnel interface %s is down or absent.\n' "$tun"
        _diag_result fail "tunnel $tun is not up; cannot reach the peer $peer"
        return 1
    fi
    if [[ -z "$peer" ]]; then
        _diag_result fail "no MikroTik tunnel address configured (MIKROTIK_TUN_IP)"
        return 1
    fi
    if ! valid_ipv4 "$peer" && ! valid_ipv6 "$peer" && ! valid_hostname "$peer"; then
        _diag_result fail "invalid tunnel peer '$peer'"
        return 1
    fi
    printf 'Pinging %s through %s (4 probes, timeout %ss):\n' "$peer" "$tun" "$wait"
    out="$(_diag_run "$((wait * 4 + 2))" ping -c 4 -W "$wait" -n "$peer" 2>&1)"
    rc=$?
    [[ -n "$out" ]] && printf '%s\n' "$out"
    if (( rc == 0 )); then
        _diag_result ok "tunnel peer $peer is reachable"
        return 0
    fi
    _diag_result fail "tunnel peer $peer did not answer (ping exit $rc)"
    return 1
}

diag_interfaces() {
    if ! arta_cmd_exists ip; then
        _diag_result fail "iproute2 (ip) is not installed"
        return 1
    fi
    printf '%-16s %-10s %-6s %-24s %s\n' "IFACE" "STATE" "MTU" "IPV4" "IPV6"
    printf '%s\n' "---------------- ---------- ------ ------------------------ ------------------------"
    local name state mtu a4 a6 count=0
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        name="${name%%@*}"
        count=$((count + 1))
        state="$(cat "/sys/class/net/${name}/operstate" 2>/dev/null)"
        [[ -n "$state" ]] || state="unknown"
        mtu="$(cat "/sys/class/net/${name}/mtu" 2>/dev/null)"
        [[ -n "$mtu" ]] || mtu="?"
        a4="$(ip -4 -o addr show dev "$name" scope global 2>/dev/null | awk '{printf "%s%s", sep, $4; sep=","}')"
        a6="$(ip -6 -o addr show dev "$name" scope global 2>/dev/null | awk '{printf "%s%s", sep, $4; sep=","}')"
        printf '%-16s %-10s %-6s %-24s %s\n' "$name" "$state" "$mtu" "${a4:--}" "${a6:--}"
    done < <(ip -o link show 2>/dev/null | awk -F': ' '{print $2}')
    (( count > 0 )) || { _diag_result fail "no network interfaces reported by ip"; return 1; }
    printf 'Interfaces listed: %d\n' "$count"
    arta_ok "interface inventory collected"
    return 0
}

diag_routing() {
    if ! arta_cmd_exists ip; then
        _diag_result fail "iproute2 (ip) is not installed"
        return 1
    fi
    local def4 def6 rule_count mark_rule table_id routes rc=0
    table_id="${ROUTE_TABLE_ID:-1000}"
    def4="$(ip -4 route show default 2>/dev/null | head -n1)"
    def6="$(ip -6 route show default 2>/dev/null | head -n1)"
    rule_count="$(ip rule show 2>/dev/null | awk 'END {print NR}')"
    if _diag_mark_rule_present; then mark_rule=1; else mark_rule=0; fi
    routes="$(ip route show table "$table_id" 2>/dev/null)"

    printf 'Default route (IPv4): %s\n' "${def4:-(none)}"
    printf 'Default route (IPv6): %s\n' "${def6:-(none)}"
    printf 'Policy routing enabled: %s\n' "$(arta_bool "${ROUTING_ENABLED:-0}")"
    printf 'IP rules installed: %s (fwmark %s rule: %s)\n' "$rule_count" "${FW_MARK:-0x1a2b}" "$mark_rule"
    printf 'Routes in table %s:\n' "$table_id"
    if [[ -n "$routes" ]]; then
        printf '%s\n' "$routes"
    else
        printf '  (empty)\n'
    fi
    printf 'Routing mode: %s; classifier: %s\n' "${ROUTING_MODE:-all}" "${CLASSIFIER:-auto}"

    if [[ "$(arta_bool "${ROUTING_ENABLED:-0}")" == "1" ]]; then
        if (( mark_rule == 0 )); then
            arta_err "policy routing is enabled but the fwmark rule is missing"
            rc=1
        fi
        if [[ -z "$routes" ]]; then
            arta_err "policy routing is enabled but table $table_id has no routes"
            rc=1
        fi
    fi
    if (( rc == 0 )); then
        arta_ok "policy routing state is consistent"
    else
        ARTA_LAST_ERROR="policy routing state is incomplete"
    fi
    return "$rc"
}

diag_firewall() {
    local enabled backend rc=0 count
    enabled="$(arta_bool "${FW_ENABLED:-1}")"
    backend="$(_diag_fw_backend)"
    printf 'Firewall: configured=%s detected=%s enabled=%s\n' "${FW_BACKEND:-auto}" "$backend" "$enabled"
    case "$backend" in
        nft)
            if _diag_run 5 nft list table inet "${ARTA_NFT_TABLE}" >/dev/null 2>&1; then
                printf 'Table inet %s:\n' "${ARTA_NFT_TABLE}"
                _diag_run 5 nft -a list table inet "${ARTA_NFT_TABLE}" 2>&1 | head -n 80
                count="$(_diag_run 5 nft -a list table inet "${ARTA_NFT_TABLE}" 2>/dev/null | grep -c '# handle ')"
                printf 'Rules in inet %s: %s\n' "${ARTA_NFT_TABLE}" "${count:-0}"
            else
                arta_warn "nft table inet ${ARTA_NFT_TABLE} is not present"
                [[ "$enabled" == "1" ]] && rc=1
            fi
            if _diag_run 5 nft list table ip "${ARTA_NFT_NAT_TABLE}" >/dev/null 2>&1; then
                printf 'Table ip %s is present\n' "${ARTA_NFT_NAT_TABLE}"
            fi
            if [[ "${FW_MSS_CLAMP:-1}" == "1" ]] && ! _diag_run 5 nft list chain inet "${ARTA_NFT_TABLE}" "${ARTA_NFT_POST_CHAIN}" >/dev/null 2>&1; then
                arta_warn "MSS clamp chain ${ARTA_NFT_POST_CHAIN} is missing"
            fi
            ;;
        iptables)
            local chain found=0
            for chain in "${ARTA_IPT_OUT_CHAIN}" "${ARTA_IPT_FWD_CHAIN}" "${ARTA_IPT_NAT_CHAIN}" "${ARTA_IPT_MSS_CHAIN}"; do
                if _diag_run 5 iptables -w 2 -S "$chain" >/dev/null 2>&1; then
                    found=$((found + 1))
                    count="$(_diag_run 5 iptables -w 2 -S "$chain" 2>/dev/null | grep -vc '^-N ')"
                    printf 'Chain %s: %s rules\n' "$chain" "${count:-0}"
                fi
            done
            if (( found == 0 )); then
                arta_warn "no ARTA_GW_* iptables chains are present"
                [[ "$enabled" == "1" ]] && rc=1
            fi
            ;;
        *)
            arta_err "no usable firewall backend (nft or iptables) found"
            ARTA_LAST_ERROR="no usable firewall backend"
            return 1
            ;;
    esac
    if (( rc == 0 )); then
        arta_ok "firewall state inspected ($backend)"
    else
        ARTA_LAST_ERROR="firewall is enabled but the expected $backend objects are missing"
    fi
    return "$rc"
}

diag_mtu() {
    local tun peer wait max lo hi mid best tried
    if ! arta_cmd_exists ping; then
        _diag_result fail "ping (iputils-ping) is not installed"
        return 1
    fi
    tun="$(_diag_tun)"
    peer="${1:-$(_diag_peer)}"
    wait="$(_diag_wait)"
    if ! _diag_tunnel_up; then
        printf 'Tunnel interface %s is down or absent.\n' "$tun"
        _diag_result fail "tunnel $tun is not up; cannot probe the path MTU"
        return 1
    fi
    if ! valid_ipv4 "$peer" && ! valid_ipv6 "$peer" && ! valid_hostname "$peer"; then
        _diag_result fail "invalid tunnel peer '$peer'"
        return 1
    fi
    max=$(( ${TUN_MTU:-1420} - 28 ))
    (( max > 0 )) || max=1472
    (( max > 8972 )) && max=8972
    printf 'DF probe to %s via %s (max payload %d bytes, wait %ss):\n' "$peer" "$tun" "$max" "$wait"
    best=0; lo=1; hi=$max; tried=0
    while (( lo <= hi )); do
        mid=$(( (lo + hi) / 2 ))
        tried=$((tried + 1))
        if _diag_run "$((wait + 1))" ping -c 1 -W "$wait" -M 'do' -s "$mid" -n "$peer" >/dev/null 2>&1; then
            best=$mid
            lo=$((mid + 1))
        else
            hi=$((mid - 1))
        fi
    done
    if (( best > 0 )); then
        printf 'Largest successful DF payload: %d bytes (%d probes), path MTU ~ %d\n' "$best" "$tried" "$((best + 28))"
        _diag_result ok "path MTU to $peer is at least $((best + 28)) bytes"
        return 0
    fi
    _diag_result fail "no DF probe to $peer succeeded ($tried probes); path MTU probing failed"
    return 1
}

diag_loss() {
    local tun peer wait out rc tx rx loss rtt
    if ! arta_cmd_exists ping; then
        _diag_result fail "ping (iputils-ping) is not installed"
        return 1
    fi
    tun="$(_diag_tun)"
    peer="${1:-$(_diag_peer)}"
    wait="$(_diag_wait)"
    if ! _diag_tunnel_up; then
        printf 'Tunnel interface %s is down or absent.\n' "$tun"
        _diag_result fail "tunnel $tun is not up; cannot measure loss"
        return 1
    fi
    if ! valid_ipv4 "$peer" && ! valid_ipv6 "$peer" && ! valid_hostname "$peer"; then
        _diag_result fail "invalid tunnel peer '$peer'"
        return 1
    fi
    printf 'Sending 10 pings to %s through %s (timeout %ss):\n' "$peer" "$tun" "$wait"
    out="$(_diag_run "$((10 * wait + 5))" ping -c 10 -i 0.2 -W "$wait" -n "$peer" 2>&1)"
    rc=$?
    [[ -n "$out" ]] && printf '%s\n' "$out"
    tx="$(printf '%s\n' "$out" | sed -n 's/^\([0-9][0-9]*\) packets transmitted.*/\1/p' | tail -n1)"
    rx="$(printf '%s\n' "$out" | sed -n 's/^[0-9][0-9]* packets transmitted, \([0-9][0-9]*\).*/\1/p' | tail -n1)"
    rtt="$(printf '%s\n' "$out" | sed -n 's/.* = \([0-9.]*\/[0-9.]*\/[0-9.]*\/[0-9.]*\) ms.*/\1/p' | tail -n1)"
    [[ -n "$tx" ]] && [[ "$tx" =~ ^[0-9]+$ ]] || tx=10
    [[ -n "$rx" ]] && [[ "$rx" =~ ^[0-9]+$ ]] || rx=0
    loss=$(( (tx - rx) * 100 / tx ))
    printf 'Loss: %s%% (%s/%s replies); RTT min/avg/max/mdev: %s ms\n' \
        "$loss" "$rx" "$tx" "${rtt:-(no reply)}"
    if (( rc == 0 )) && (( rx > 0 )); then
        _diag_result ok "tunnel shows ${loss}% loss to $peer"
        return 0
    fi
    _diag_result fail "tunnel shows ${loss}% loss to $peer (${rx}/${tx} replies)"
    return 1
}

diag_traceroute() {
    local tun peer wait target rc
    tun="$(_diag_tun)"
    peer="$(_diag_peer)"
    target="${1:-$peer}"
    wait="$(_diag_wait)"
    if ! _diag_tunnel_up; then
        printf 'Tunnel interface %s is down or absent.\n' "$tun"
        _diag_result fail "tunnel $tun is not up; cannot trace the tunnel path"
        return 1
    fi
    if [[ -z "$target" ]]; then
        _diag_result fail "no target for traceroute"
        return 1
    fi
    printf 'Tracing the path to %s via %s:\n' "$target" "$tun"
    if arta_cmd_exists traceroute; then
        _diag_run 40 traceroute -n -w "$wait" -q 1 -m 8 "$target" 2>&1
        rc=$?
    elif arta_cmd_exists mtr; then
        _diag_run 40 mtr -n -r -c 2 "$target" 2>&1
        rc=$?
    else
        _diag_result fail "neither traceroute nor mtr is installed (install traceroute or mtr-tiny)"
        return 1
    fi
    if (( rc == 0 )); then
        _diag_result ok "path to $target traced"
        return 0
    fi
    _diag_result fail "traceroute/mtr to $target failed (exit $rc)"
    return 1
}

diag_dns() {
    local host wait out rc resolved=0 getent_ips dig_ips servers server dout
    host="${1:-${ARTA_DIAG_DNS_HOST:-example.com}}"
    wait="$(_diag_wait)"
    if ! valid_hostname "$host"; then
        _diag_result fail "invalid DNS test hostname '$host'"
        return 1
    fi
    printf 'Resolver comparison for %s:\n' "$host"
    getent_ips=""
    if arta_cmd_exists getent; then
        out="$(_diag_run "$((wait * 2))" getent hosts "$host" 2>&1)"
        rc=$?
        printf 'getent hosts %s (exit %s):\n' "$host" "$rc"
        if [[ -n "$out" ]]; then
            printf '%s\n' "$out"
            getent_ips="$(printf '%s\n' "$out" | awk '{print $1}' | tr '\n' ' ')"
            (( rc == 0 )) && resolved=1
        else
            printf '  (no answer)\n'
        fi
    else
        arta_warn "getent is not available; skipping the system resolver test"
    fi
    if arta_cmd_exists dig; then
        servers="${DNS_SERVERS:-1.1.1.1 8.8.8.8}"
        for server in $servers; do
            [[ -n "$server" ]] || continue
            dout="$(_diag_run "$((wait * 3))" dig +short +time="$wait" +tries=1 "@${server}" "$host" 2>&1)"
            rc=$?
            printf 'dig @%s (exit %s):\n' "$server" "$rc"
            if [[ -n "$dout" ]]; then
                printf '%s\n' "$dout"
                dig_ips="$(printf '%s\n' "$dout" | tr '\n' ' ')"
                [[ "$dig_ips" != *SERVFAIL* && "$dig_ips" != *'connection timed out'* ]] && resolved=1
            else
                printf '  (no answer)\n'
            fi
        done
        printf 'getent addresses: %s\n' "${getent_ips:-(none)}"
        if [[ -n "$dig_ips" ]]; then
            local cmp="match" ip
            for ip in $getent_ips; do
                [[ " $dig_ips " == *" $ip "* ]] || cmp="mismatch"
            done
            printf 'Comparison getent vs dig: %s\n' "$cmp"
        fi
    else
        arta_warn "dig is not available; only the system resolver was tested (install dnsutils/bind9-dnsutils)"
    fi
    if (( resolved )); then
        _diag_result ok "DNS resolution works for $host"
        return 0
    fi
    _diag_result fail "DNS resolution failed for $host"
    return 1
}

diag_via_tunnel() {
    local tun src ct url out found=""
    if ! arta_cmd_exists curl; then
        _diag_result fail "curl is not installed"
        return 1
    fi
    tun="$(_diag_tun)"
    if ! _diag_tunnel_up; then
        printf 'Tunnel interface %s is down or absent.\n' "$tun"
        _diag_result fail "tunnel $tun is not up; cannot test the tunnel egress"
        return 1
    fi
    src="$(_diag_local4)"
    if ! valid_ipv4 "$src"; then
        _diag_result fail "no IPv4 source address on tunnel $tun"
        return 1
    fi
    ct="$(_diag_http_timeout)"
    printf 'Requesting the public IP from sources bound to %s (timeout %ss):\n' "$src" "$ct"
    for url in "https://api.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com"; do
        out="$(_diag_run "$((ct + 3))" curl -4 -fsS --interface "$src" --max-time "$ct" "$url" 2>/dev/null)"
        out="${out//[[:space:]]/}"
        printf '  %s -> %s\n' "$url" "${out:-(no answer)}"
        if valid_ipv4 "$out"; then found="$out"; break; fi
    done
    if [[ -n "$found" ]]; then
        printf 'Observed public IP via tunnel (%s): %s\n' "$tun" "$found"
        _diag_result ok "tunnel egress reaches the Internet as $found"
        return 0
    fi
    _diag_result fail "could not determine the public IP via tunnel $tun (bound to $src)"
    return 1
}

diag_via_main() {
    local ct url out found="" egress
    if ! arta_cmd_exists curl; then
        _diag_result fail "curl is not installed"
        return 1
    fi
    ct="$(_diag_http_timeout)"
    egress="$(ip -4 route get 1.1.1.1 2>/dev/null | head -n1)"
    printf 'Main-table egress: %s\n' "${egress:-(unknown)}"
    printf 'Requesting the public IP via the main routing table (timeout %ss):\n' "$ct"
    for url in "https://api.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com"; do
        out="$(_diag_run "$((ct + 3))" curl -4 -fsS --max-time "$ct" "$url" 2>/dev/null)"
        out="${out//[[:space:]]/}"
        printf '  %s -> %s\n' "$url" "${out:-(no answer)}"
        if valid_ipv4 "$out"; then found="$out"; break; fi
    done
    if [[ -n "$found" ]]; then
        printf 'Observed public IP via main table: %s\n' "$found"
        _diag_result ok "main-table egress reaches the Internet as $found"
        return 0
    fi
    _diag_result fail "could not determine the public IP via the main table"
    return 1
}

diag_all() {
    local -a checks=(ping_tunnel interfaces routing firewall mtu loss traceroute dns via_tunnel via_main)
    local -A critical=([ping_tunnel]=1 [interfaces]=1 [routing]=1 [firewall]=1)
    local fn rc pass=0 warn=0 fail=0 total=0
    printf 'Running all diagnostics (%d checks) ...\n' "${#checks[@]}"
    local -a results=()
    for fn in "${checks[@]}"; do
        total=$((total + 1))
        printf '\n--- %s ---\n' "$fn"
        "diag_${fn}"
        rc=$?
        if (( rc == 0 )); then
            pass=$((pass + 1))
            results+=("PASS $fn")
        elif [[ "${critical[$fn]:-0}" == "1" ]]; then
            fail=$((fail + 1))
            results+=("FAIL $fn")
        else
            warn=$((warn + 1))
            results+=("WARN $fn")
        fi
    done
    printf '\n========== SUMMARY ==========\n'
    for fn in "${results[@]}"; do printf '%-4s %s\n' "${fn%% *}" "${fn#* }"; done
    printf 'Checks: %d total, %d passed, %d failed (critical), %d warnings\n' "$total" "$pass" "$fail" "$warn"
    if (( fail == 0 )); then
        arta_ok "all critical diagnostics passed"
        return 0
    fi
    ARTA_LAST_ERROR="$fail critical diagnostic check(s) failed"
    arta_err "$ARTA_LAST_ERROR"
    return 1
}

# --- interactive menu ---------------------------------------------------------
diag_menu() {
    if [[ "${ARTA_NONINTERACTIVE:-0}" == "1" ]] || ! ui_tty_ok; then
        arta_warn "the diagnostics menu needs an interactive terminal (ARTA_NONINTERACTIVE is set or no tty)"
        return 1
    fi
    local choice fn tmp rc
    while :; do
        choice="$(ui_menu "Diagnostics" "Select a network test" \
            "1|Ping tunnel|Reachability of the MikroTik tunnel peer" \
            "2|Interfaces|Interface state, MTU and addresses" \
            "3|Routing|Default route, ip rules and policy table" \
            "4|Firewall|nft/iptables objects owned by arta-gateway" \
            "5|Path MTU|DF ping probe, largest successful payload" \
            "6|Packet loss|10 pings through the tunnel with RTT" \
            "7|Traceroute|traceroute or mtr through the tunnel" \
            "8|DNS|getent and dig comparison" \
            "9|Egress via tunnel|Public IP observed through the tunnel" \
            "10|Egress via main|Public IP observed via the main table" \
            "11|Run all|Full pass/fail report" \
            "0|Back|Return to the previous menu") " || return 0
        [[ "$choice" == "0" ]] && return 0
        case "$choice" in
            1) fn=diag_ping_tunnel ;;
            2) fn=diag_interfaces ;;
            3) fn=diag_routing ;;
            4) fn=diag_firewall ;;
            5) fn=diag_mtu ;;
            6) fn=diag_loss ;;
            7) fn=diag_traceroute ;;
            8) fn=diag_dns ;;
            9) fn=diag_via_tunnel ;;
            10) fn=diag_via_main ;;
            11) fn=diag_all ;;
            *) arta_warn "unknown selection: $choice"; continue ;;
        esac
        tmp="$(mktemp)" || { arta_err "cannot create a temporary file"; return 1; }
        "$fn" >"$tmp" 2>&1
        rc=$?
        printf '\nExit status: %d\n' "$rc" >>"$tmp"
        ui_textbox "Diagnostics - $fn" "$tmp"
        rm -f "$tmp"
    done
}

: