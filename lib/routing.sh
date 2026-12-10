#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - policy routing engine
#
# Only packets marked by the firewall classification layer (Xray egress) use the
# dedicated routing table; the system default route is never modified.
# Public: routing_validate, routing_plan, routing_apply, routing_teardown,
#         routing_status, routing_show_table, routing_show_rules,
#         routing_check_conflicts, routing_test_egress, routing_show_ssh_path,
#         routing_show_panel_path, routing_failover_apply, routing_failover_clear,
#         routing_watchdog, routing_signature, routing_probe_tunnel
# ==============================================================================

routing_mark() { printf '0x%x' $(( FW_MARK )); }
routing_mask() { printf '0x%x' $(( FW_MARK_MASK )); }
routing_table_id() { printf '%s' "${ROUTE_TABLE_ID:-1000}"; }
routing_prio() { printf '%s' "${RULE_PRIORITY:-1000}"; }
routing_failover_prio() { printf '%s' $(( $(routing_prio) - 10 )); }
routing_tun() { printf '%s' "${TUN_NAME:-wg-arta}"; }
routing_state_dir() { printf '%s/runtime' "${ARTA_STATE}"; }

routing_ipv6_on() {
    case "${IPV6_ROUTE:-off}" in
        on) return 0 ;;
        auto) [[ "${TUN_IPV6_ENABLED:-0}" == "1" ]] && return 0 ;;
    esac
    return 1
}

routing_tun_cidr4() {
    [[ "${TUN_IPV4_ENABLED:-1}" == "1" ]] || return 0
    valid_ipv4 "${LINUX_TUN_IP:-}" || return 0
    ipv4_cidr_network "${LINUX_TUN_IP}/${TUN_PREFIX:-30}"
}

routing_tun_cidr6() {
    [[ "${TUN_IPV6_ENABLED:-0}" == "1" ]] || return 0
    valid_ipv6 "${LINUX_TUN_IP6:-}" || return 0
    printf '%s/%s' "${LINUX_TUN_IP6}" "${TUN_PREFIX6:-64}"
}

routing_src4() {
    if [[ -n "${RT_SRC_ADDR:-}" ]] && valid_ipv4 "${RT_SRC_ADDR}"; then
        printf '%s' "${RT_SRC_ADDR}"
    else
        printf '%s' "${LINUX_TUN_IP:-}"
    fi
}

# iproute2 omits the mask when it is a full /32 mask, so match the mark value
# and the table separately inside the same rule line.
__routing_rule_line_matches() {
    local mark="$1" table="$2"
    awk -v m="fwmark ${mark}" -v t="lookup ${table}" '
        {
            p = index($0, m)
            if (p > 0) {
                ch = substr($0, p + length(m), 1)
                if ((ch == " " || ch == "/") && index($0, t) > 0) { found = 1 }
            }
        }
        END { exit(found ? 0 : 1) }'
}

routing_rule_exists4() {
    ip -4 rule show 2>/dev/null | __routing_rule_line_matches "$(routing_mark)" "$(routing_table_id)"
}

routing_rule_exists6() {
    ip -6 rule show 2>/dev/null | __routing_rule_line_matches "$(routing_mark)" "$(routing_table_id)"
}

routing_route_exists4() {
    ip -4 route show table "$(routing_table_id)" 2>/dev/null | grep -q '^default'
}

# --- validation ---------------------------------------------------------------
routing_check_conflicts() {
    local rc=0 mark mask table prio line
    mark="$(routing_mark)"; mask="$(routing_mask)"
    table="$(routing_table_id)"; prio="$(routing_prio)"

    # Another fwmark rule that would collide with the same priority.
    line="$(ip -4 rule show 2>/dev/null | awk -v p="${prio}:" '$1 == p {print; exit}')"
    if [[ -n "$line" ]]; then
        if ! printf '%s\n' "$line" | __routing_rule_line_matches "$mark" "$table"; then
            arta_err "priority ${prio} is already used by another ip rule: $line"
            rc=1
        fi
    fi

    # Our mark used by a foreign ip rule pointing elsewhere.
    line="$(ip -4 rule show 2>/dev/null | grep -E "fwmark ${mark}(/| )" | grep -v "lookup ${table}" | head -n1)"
    if [[ -n "$line" ]]; then
        arta_err "fwmark ${mark}/${mask} is already routed elsewhere: $line"
        rc=1
    fi

    # Routing table already populated by somebody else.
    if ! routing_rule_exists4; then
        local n
        n="$(ip -4 route show table "$table" 2>/dev/null | wc -l | tr -d ' ')"
        if (( n > 0 )); then
            arta_warn "routing table $table already contains $n route(s); the tool will only replace its own default route"
        fi
    fi

    # Classifier prerequisites.
    case "$(routing_resolve_classifier)" in
        uid)
            if [[ "${XRAY_UID:-}" == "0" || -z "${XRAY_UID:-}" ]]; then
                arta_err "uid classifier requires a dedicated non-root XRAY_UID (got '${XRAY_UID:-}')"
                rc=1
            fi ;;
        cgroup)
            if [[ -d /sys/fs/cgroup ]]; then
                local cgpath
                cgpath="$(arta_cgroup_path_for_slice "${XRAY_SLICE:-arta-xray.slice}")"
                if [[ -z "$cgpath" || ! -d "/sys/fs/cgroup/$cgpath" ]]; then
                    arta_err "cgroup path /sys/fs/cgroup/${cgpath:-?} does not exist; run Xray Traffic Settings -> prepare classifier"
                    rc=1
                fi
            else
                arta_err "cgroup v2 is not mounted at /sys/fs/cgroup"
                rc=1
            fi ;;
        xray-mark|global) : ;;
        none)
            arta_err "CLASSIFIER=none cannot route Xray traffic"
            rc=1 ;;
    esac
    return "$rc"
}

# Resolve CLASSIFIER=auto to a concrete strategy and persist the decision so the
# firewall renderer and later applies see the same value.
routing_resolve_classifier() {
    local c="${CLASSIFIER:-auto}"
    if [[ "$c" == "auto" ]]; then
        if [[ -d /sys/fs/cgroup && -e "/sys/fs/cgroup/${XRAY_SLICE:-arta-xray.slice}" ]]; then
            c="cgroup"
        elif [[ -n "${XRAY_UID:-}" && "${XRAY_UID}" != "0" ]]; then
            c="uid"
        else
            c="xray-mark"
        fi
        arta_config_set CLASSIFIER "$c" 1 >/dev/null 2>&1 || true
        arta_info "classifier auto-selected: $c"
    fi
    printf '%s' "$c"
}

routing_validate() {
    local rc=0 cls
    cls="$(routing_resolve_classifier)"
    case "$cls" in
        cgroup|uid|xray-mark|global) : ;;
        *) arta_set_error "unsupported CLASSIFIER '$cls' (supported: auto, cgroup, uid, xray-mark, global)"; rc=1 ;;
    esac
    valid_table_id "${ROUTE_TABLE_ID:-}" || { arta_err "ROUTE_TABLE_ID is invalid"; rc=1; }
    valid_mark "${FW_MARK:-}" || { arta_err "FW_MARK is invalid"; rc=1; }
    valid_mark "${FW_MARK_MASK:-}" || { arta_err "FW_MARK_MASK is invalid"; rc=1; }
    valid_table_id "${RULE_PRIORITY:-1000}" || { arta_err "RULE_PRIORITY is invalid"; rc=1; }
    if [[ "${ROUTING_ENABLED:-0}" != "1" ]]; then
        arta_warn "ROUTING_ENABLED=0; nothing to apply"
        return 0
    fi
    if [[ "${TUN_IPV4_ENABLED:-1}" == "1" ]]; then
        valid_ipv4 "${LINUX_TUN_IP:-}" || { arta_err "LINUX_TUN_IP is invalid"; rc=1; }
        valid_prefix4 "${TUN_PREFIX:-}" || { arta_err "TUN_PREFIX is invalid"; rc=1; }
    fi
    if [[ "${TUN_IPV6_ENABLED:-0}" == "1" ]]; then
        valid_ipv6 "${LINUX_TUN_IP6:-}" || { arta_err "LINUX_TUN_IP6 is invalid"; rc=1; }
    fi
    routing_check_conflicts || rc=1
    return "$rc"
}

# --- sysctls ------------------------------------------------------------------
routing_sysctl_file() { printf '%s' "/etc/sysctl.d/90-arta-gateway.conf"; }

routing_sysctl_plan() {
    local tun
    tun="$(routing_tun)"
    [[ "${FW_MANAGE_FORWARD:-1}" == "1" || "${FW_MASQUERADE:-0}" == "1" ]] && printf '%s\n' "net.ipv4.ip_forward=1"
    printf '%s\n' "net.ipv4.conf.${tun}.rp_filter=2"
    printf '%s\n' "net.ipv4.conf.${tun}.accept_local=1"
    printf '%s\n' "net.ipv4.conf.${tun}.disable_policy=0"
    if routing_ipv6_on; then
        printf '%s\n' "net.ipv6.conf.${tun}.rp_filter=2"
    fi
}

routing_sysctls_apply() {
    local pair key val orig
    orig="$(routing_state_dir)/sysctl.original"
    arta_ensure_dir "$(routing_state_dir)" 0700 || return 1
    [[ -f "$orig" ]] || : >"$orig"
    while IFS= read -r pair; do
        [[ -z "$pair" ]] && continue
        key="${pair%%=*}"; val="${pair#*=}"
        if ! grep -q "^${key}=" "$orig" 2>/dev/null; then
            printf '%s=%s\n' "$key" "$(sysctl -n "$key" 2>/dev/null || echo "")" >>"$orig"
        fi
        if ! arta_run "sysctl ${key}=${val}" sysctl -qw "${key}=${val}"; then
            arta_warn "could not set ${key}=${val} (the tunnel may still work)"
        fi
    done < <(routing_sysctl_plan)

    if arta_is_root; then
        local f
        f="$(routing_sysctl_file)"
        routing_sysctl_plan | sed 's/=/ = /' | arta_atomic_write "$f" 0644 || true
    fi
    return 0
}

routing_sysctls_restore() {
    local orig pair key val
    orig="$(routing_state_dir)/sysctl.original"
    [[ -f "$orig" ]] || return 0
    while IFS= read -r pair; do
        [[ -z "$pair" ]] && continue
        key="${pair%%=*}"; val="${pair#*=}"
        [[ -n "$val" ]] && sysctl -qw "${key}=${val}" 2>/dev/null || true
    done <"$orig"
    rm -f "$orig"
    rm -f "$(routing_sysctl_file)" 2>/dev/null || true
    return 0
}

# --- apply --------------------------------------------------------------------
routing_apply_routes() {
    local tun table src cidr4 cidr6
    tun="$(routing_tun)"; table="$(routing_table_id)"
    src="$(routing_src4)"
    cidr4="$(routing_tun_cidr4)"
    cidr6="$(routing_tun_cidr6)"

    local -a srcarg=()
    if [[ -n "$src" ]] && arta_iface_addr4 "$tun" | grep -q "^${src}/"; then
        srcarg=(src "$src")
    fi
    if [[ -n "$cidr4" ]]; then
        arta_run "install connected route for ${cidr4} in table ${table}" \
            ip -4 route replace "$cidr4" dev "$tun" scope link table "$table" || return 1
        arta_run "install default route via ${tun} in table ${table}" \
            ip -4 route replace default dev "$tun" table "$table" "${srcarg[@]}" || return 1
    fi
    if routing_ipv6_on && [[ -n "$cidr6" ]]; then
        arta_run "install connected ipv6 route for ${cidr6} in table ${table}" \
            ip -6 route replace "$cidr6" dev "$tun" table "$table" || return 1
        arta_run "install default ipv6 route via ${tun} in table ${table}" \
            ip -6 route replace default dev "$tun" table "$table" || return 1
    fi
    return 0
}

routing_apply_rules() {
    local mark mask table prio
    mark="$(routing_mark)"; mask="$(routing_mask)"
    table="$(routing_table_id)"; prio="$(routing_prio)"

    if [[ "${TUN_IPV4_ENABLED:-1}" == "1" ]]; then
        if ! routing_rule_exists4; then
            arta_run "add fwmark ${mark}/${mask} ip rule -> table ${table} (priority ${prio})" \
                ip -4 rule add fwmark "${mark}/${mask}" table "$table" priority "$prio" || return 1
        fi
    fi
    if routing_ipv6_on; then
        if ! routing_rule_exists6; then
            arta_run "add fwmark ipv6 rule -> table ${table}" \
                ip -6 rule add fwmark "${mark}/${mask}" table "$table" priority "$prio" || return 1
        fi
    fi
    return 0
}

routing_signature() {
    local files=("${ARTA_CONF_MAIN}" "${ARTA_CONF_TUNNEL}" "${ARTA_CONF_ROUTING}" "${ARTA_CONF_FIREWALL}" "${ARTA_CONF_EXCLUSIONS}")
    cat "${files[@]}" 2>/dev/null | sha256sum | cut -c1-20
}

routing_apply() {
    local tun
    tun="$(routing_tun)"

    if [[ "${ROUTING_ENABLED:-0}" != "1" ]]; then
        arta_info "routing is disabled; ensuring it is not applied"
        routing_teardown
        return 0
    fi
    routing_validate || return 1

    if ! arta_iface_exists "$tun"; then
        if declare -F tunnel_up >/dev/null 2>&1; then
            arta_info "tunnel ${tun} is not present; bringing it up"
            tunnel_up || { arta_set_error "tunnel ${tun} could not be created"; return 1; }
        else
            arta_set_error "tunnel interface ${tun} does not exist"
            return 1
        fi
    fi

    routing_sysctls_apply || return 1
    routing_apply_routes || return 1
    routing_apply_rules || return 1
    fw_apply || { arta_set_error "firewall classification could not be applied: ${ARTA_LAST_ERROR}"; return 1; }

    routing_failover_apply 1 >/dev/null 2>&1 || true
    arta_config_set APPLIED_SIGNATURE "$(routing_signature)" 1 || true
    arta_ok "policy routing applied (mark ${FW_MARK}, table ${ROUTE_TABLE_ID}, interface ${tun})"
    return 0
}

# Remove only objects created by this tool.
routing_teardown() {
    local mark mask table prio tun i
    mark="$(routing_mark)"; mask="$(routing_mask)"
    table="$(routing_table_id)"; prio="$(routing_prio)"
    tun="$(routing_tun)"

    routing_failover_clear 2>/dev/null || true

    for i in 1 2 3; do
        ip -4 rule del fwmark "${mark}/${mask}" table "$table" priority "$prio" 2>/dev/null || break
    done
    for i in 1 2 3; do
        ip -6 rule del fwmark "${mark}/${mask}" table "$table" priority "$prio" 2>/dev/null || break
    done

    if ip -4 route show table "$table" 2>/dev/null | grep -q .; then
        arta_run "flush arta routing table ${table}" ip -4 route flush table "$table" || true
    fi
    if ip -6 route show table "$table" 2>/dev/null | grep -q .; then
        ip -6 route flush table "$table" 2>/dev/null || true
    fi

    if declare -F fw_teardown >/dev/null 2>&1; then
        fw_teardown
    fi
    routing_sysctls_restore
    arta_config_set APPLIED_SIGNATURE "" 1 || true
    arta_info "policy routing removed (tunnel ${tun} left untouched)"
    return 0
}

# --- status / inspection ------------------------------------------------------
routing_status() {
    local mark mask table prio tun
    mark="$(routing_mark)"; mask="$(routing_mask)"
    table="$(routing_table_id)"; prio="$(routing_prio)"; tun="$(routing_tun)"

    printf 'routing enabled   : %s\n' "${ROUTING_ENABLED:-0}"
    printf 'classifier        : %s\n' "${CLASSIFIER:-cgroup}"
    printf 'mark / mask       : %s/%s\n' "$mark" "$mask"
    printf 'routing table     : %s\n' "$table"
    printf 'rule priority     : %s\n' "$prio"
    printf 'tunnel interface  : %s (%s)\n' "$tun" "$(arta_iface_exists "$tun" && echo present || echo missing)"
    if routing_rule_exists4; then
        printf 'ipv4 xray rule    : present\n'
    else
        printf 'ipv4 xray rule    : absent\n'
    fi
    printf 'table routes      :\n'
    ip -4 route show table "$table" 2>/dev/null | sed 's/^/    /' || true
    if routing_ipv6_on; then
        printf 'ipv6 rule         : %s\n' "$(routing_rule_exists6 && echo present || echo absent)"
        ip -6 route show table "$table" 2>/dev/null | sed 's/^/    /' || true
    fi
    printf 'applied signature : %s\n' "${APPLIED_SIGNATURE:-none}"
    printf 'failover mode     : %s\n' "${FAILOVER_MODE:-hold}"
    if declare -F fw_effective_backend >/dev/null 2>&1; then
        printf 'firewall backend  : %s\n' "$(fw_effective_backend)"
    fi
    return 0
}

routing_show_table() { ip -4 route show table "$(routing_table_id)" 2>/dev/null; }
routing_show_rules() { ip -4 rule show 2>/dev/null; [[ "${TUN_IPV6_ENABLED:-0}" == "1" ]] && ip -6 rule show 2>/dev/null; return 0; }

routing_plan() {
    local tun table mark mask prio
    tun="$(routing_tun)"; table="$(routing_table_id)"
    mark="$(routing_mark)"; mask="$(routing_mask)"; prio="$(routing_prio)"
    printf 'Planned changes (no changes are made by this view)\n'
    printf -- '------------------------------------------------\n'
    printf '1. sysctls : rp_filter=2 on %s%s\n' "$tun" "$([[ "${FW_MANAGE_FORWARD:-1}" == "1" ]] && echo ', ip_forward=1')"
    printf '2. routes  : default dev %s table %s (source %s)\n' "$tun" "$table" "${LINUX_TUN_IP:-auto}"
    printf '3. rules   : fwmark %s/%s -> table %s priority %s\n' "$mark" "$mask" "$table" "$prio"
    printf '4. firewall: tag %s; classifier %s; mode %s\n' "$ARTA_TAG" "${CLASSIFIER:-cgroup}" "${ROUTING_MODE:-all}"
    printf '5. mss     : %s\n' "$([[ "${FW_MSS_CLAMP:-1}" == "1" ]] && echo "clamp to ${MSS_VALUE:-1360}" || echo disabled)"
    printf '6. default route untouched: %s\n' "$(ip -4 route show default | head -n1)"
    return 0
}

# --- live checks --------------------------------------------------------------
routing_probe_tunnel() {
    local tun hs now
    tun="$(routing_tun)"
    arta_iface_exists "$tun" || return 1
    arta_iface_up "$tun" || return 1
    # A recent WireGuard handshake is strong evidence the peer is reachable;
    # this also avoids false failover right after a link flap.
    if [[ "${TUNNEL_TYPE:-wireguard}" == "wireguard" ]] && arta_cmd_exists wg; then
        hs="$(wg show "$tun" latest-handshakes 2>/dev/null | awk 'NR==1 {print $2}')"
        now="$(date +%s)"
        if [[ -n "$hs" && "$hs" != "0" ]] && (( now - hs < 180 )); then
            return 0
        fi
    fi
    [[ -n "${MIKROTIK_TUN_IP:-}" ]] && arta_ping_ok "${MIKROTIK_TUN_IP}" 2 2 && return 0
    return 1
}

routing_test_egress() {
    local tun mark mask table observed rc=0
    tun="$(routing_tun)"; mark="$(routing_mark)"; mask="$(routing_mask)"; table="$(routing_table_id)"

    printf 'Xray egress test\n---------------\n'
    if ! routing_rule_exists4; then
        printf 'policy rule : MISSING (apply routing first)\n'
        return 1
    fi
    printf 'policy rule : fwmark %s -> table %s\n' "$mark" "$table"
    local out
    out="$(ip -4 route get 1.1.1.1 mark "$mark" 2>&1 | head -n1)"
    printf 'kernel route: %s\n' "$out"
    [[ "$out" == *"dev $tun"* ]] || { printf 'RESULT: marked traffic does not use %s\n' "$tun"; return 1; }

    printf 'probe       : '
    if [[ "${CLASSIFIER:-cgroup}" == "uid" && -n "${XRAY_UID:-}" ]] && arta_cmd_exists curl; then
        local -a prefix=()
        local gid="${XRAY_UID}"
        if [[ -n "${XRAY_USER:-}" ]] && id -g "${XRAY_USER}" >/dev/null 2>&1; then
            gid="$(id -g "${XRAY_USER}")"
        fi
        if arta_cmd_exists setpriv; then
            prefix=(setpriv --reuid "${XRAY_UID}" --regid "$gid" --clear-groups)
        elif arta_cmd_exists runuser; then
            prefix=(runuser -u "${XRAY_USER:-xray}" --)
        fi
        if (("${#prefix[@]}" > 0)); then
            observed="$("${prefix[@]}" curl -4 -fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)"
        fi
    fi
    if [[ -z "${observed:-}" ]] && arta_cmd_exists curl; then
        observed="$(curl -4 -fsS --max-time 8 --interface "${LINUX_TUN_IP:-}" https://api.ipify.org 2>/dev/null || true)"
    fi
    if [[ -n "$observed" ]]; then
        printf 'public IP = %s (server public IP = %s)\n' "$observed" "${PUBLIC_IP:-unknown}"
        [[ "$observed" == "${PUBLIC_IP:-}" ]] && printf 'NOTE: same as the server public IP; this is expected when MikroTik NATs to its own address\n'
    else
        printf 'no HTTP probe possible (curl unavailable or no route yet)\n'
        rc=1
    fi
    return "$rc"
}

routing_show_ssh_path() {
    local port="${SSH_PORT:-22}" ips ip
    ips="$(ss -Hntp state established "( sport = :${port} )" 2>/dev/null | awk '{print $4}' | sed 's/:[0-9]*$//' | sort -u)"
    printf 'SSH service port: %s\n' "$port"
    if [[ -z "$ips" ]]; then
        printf 'No established SSH session found. Default path: %s\n' "$(ip -4 route get 8.8.8.8 2>/dev/null | head -n1)"
        return 0
    fi
    for ip in $ips; do
        printf 'peer %-16s -> %s\n' "$ip" "$(ip -4 route get "$ip" 2>/dev/null | head -n1)"
    done
    return 0
}

routing_show_panel_path() {
    local port="${PANEL_PORT:-}" api="${PANEL_API_PORT:-}" p
    for p in "${port}" "${api}"; do
        [[ -z "$p" ]] && continue
        printf 'panel port %s: %s\n' "$p" "$(ss -Hlnt 2>/dev/null | awk -v p="$p$" '$4 ~ p {print $4; exit}')"
    done
    printf 'panel/publishes use the main table; sample route: %s\n' "$(ip -4 route get 8.8.8.8 2>/dev/null | head -n1)"
    return 0
}

# --- failover -----------------------------------------------------------------
routing_failover_state_file() { printf '%s/failover.state' "$(routing_state_dir)"; }

routing_failover_apply() {
    local quiet="${1:-0}" mode="${FAILOVER_MODE:-hold}" tun table mark mask prio fprio
    tun="$(routing_tun)"; table="$(routing_table_id)"
    mark="$(routing_mark)"; mask="$(routing_mask)"
    prio="$(routing_prio)"; fprio="$(routing_failover_prio)"
    arta_ensure_dir "$(routing_state_dir)" 0700 || return 1

    if routing_probe_tunnel; then
        routing_failover_clear 2>/dev/null || true
        arta_ensure_dir "$(routing_state_dir)" 0700
        printf 'up\n' >"$(routing_failover_state_file)"
        [[ "$quiet" == "1" ]] || arta_ok "tunnel reachable; failover inactive"
        return 0
    fi

    case "$mode" in
        main)
            if ! ip -4 rule show 2>/dev/null | grep -qE "^${fprio}:.*fwmark ${mark}(/| ).*lookup main"; then
                arta_run "failover: route marked traffic via main table" \
                    ip -4 rule add fwmark "${mark}/${mask}" table main priority "$fprio" || true
            fi
            [[ "$quiet" == "1" ]] || arta_warn "tunnel unreachable: Xray traffic falls back to the main gateway" ;;
        drop)
            arta_run "failover: blackhole marked traffic" \
                ip -4 route replace blackhole default table "$table" 2>/dev/null || true
            [[ "$quiet" == "1" ]] || arta_warn "tunnel unreachable: Xray traffic is blackholed" ;;
        hold|*)
            [[ "$quiet" == "1" ]] || arta_warn "tunnel unreachable: Xray traffic keeps the tunnel route and will fail until it recovers" ;;
    esac
    printf 'down\n' >"$(routing_failover_state_file)"
    return 0
}

routing_failover_clear() {
    local mark mask fprio tun table src
    mark="$(routing_mark)"; mask="$(routing_mask)"
    fprio="$(routing_failover_prio)"
    tun="$(routing_tun)"; table="$(routing_table_id)"; src="$(routing_src4)"

    local i
    for i in 1 2 3; do
        ip -4 rule del fwmark "${mark}/${mask}" table main priority "$fprio" 2>/dev/null || break
    done
    # Undo a blackhole left by drop mode.
    if ip -4 route show table "$table" 2>/dev/null | grep -q '^blackhole default'; then
        arta_run "restore default route in table ${table}" \
            ip -4 route replace default dev "$tun" table "$table" 2>/dev/null || true
    fi
    return 0
}

routing_watchdog() {
    local state prev
    [[ "${ROUTING_ENABLED:-0}" == "1" ]] || return 0
    if ! routing_rule_exists4; then
        arta_warn "watchdog: policy rule missing, re-applying routing"
        routing_apply >>"${ARTA_LOG}" 2>&1 || return 1
        return 0
    fi
    # Bringing the link down flushes IPv4 routes bound to it, so after a flap the
    # dedicated table can be empty even though the policy rule survived.
    if ! routing_route_exists4; then
        arta_warn "watchdog: tunnel routes missing, restoring the routing table"
        routing_apply_routes >>"${ARTA_LOG}" 2>&1 || return 1
    fi
    prev="$(cat "$(routing_failover_state_file)" 2>/dev/null || echo unknown)"
    routing_failover_apply 1
    state="$(cat "$(routing_failover_state_file)" 2>/dev/null || echo unknown)"
    if [[ "$state" != "$prev" ]]; then
        arta_info "watchdog: tunnel state $prev -> $state (mode ${FAILOVER_MODE:-hold})"
    fi
    return 0
}


# ==============================================================================
# Classifier diagnostics
# ==============================================================================
# Prints one report that tells whether the Xray process is being classified,
# whether the mark rule/table are correct, and whether the tunnel side is up.
routing_diagnose() {
    local tun type classifier slice uid pid cg counters=0 mark mask table prio
    tun="$(routing_tun)"
    type="${TUNNEL_TYPE:-wireguard}"
    classifier="${CLASSIFIER:-auto}"
    slice="${XRAY_SLICE:-arta-xray.slice}"
    uid="${XRAY_UID:-}"
    mark="$(routing_mark)"; mask="$(routing_mask)"
    table="$(routing_table_id)"; prio="$(routing_prio)"

    printf 'Arta gateway - classification diagnosis\n'
    printf '=======================================\n'
    printf 'tunnel type        : %s (%s)\n' "$type" "$tun"
    printf 'classifier         : %s\n' "$classifier"
    printf 'slice / uid        : %s / %s\n' "$slice" "${uid:-unset}"
    printf 'mark / table       : %s/%s -> %s (priority %s)\n' "$mark" "$mask" "$table" "$prio"
    printf 'routing enabled    : %s\n' "${ROUTING_ENABLED:-0}"
    printf 'routerOS endpoint  : %s\n' "${GRE_REMOTE:-${WG_PEER_ENDPOINT:-unset}}"

    printf '\n-- Xray process and cgroup --\n'
    if command -v systemctl >/dev/null 2>&1 && [[ -n "${XRAY_SERVICE:-}" ]]; then
        printf 'service            : %s (%s, enabled=%s)\n' \
            "$XRAY_SERVICE" "$(systemctl is-active "$XRAY_SERVICE" 2>/dev/null)" \
            "$(systemctl is-enabled "$XRAY_SERVICE" 2>/dev/null)"
        printf 'unit slice         : %s\n' "$(systemctl show -p Slice --value "$XRAY_SERVICE" 2>/dev/null)"
        printf 'unit main pid      : %s\n' "$(systemctl show -p MainPID --value "$XRAY_SERVICE" 2>/dev/null)"
    fi
    pid="$(pgrep -f 'xray' 2>/dev/null | head -n1)"
    if [[ -n "$pid" ]]; then
        printf 'xray pid           : %s (%s)\n' "$pid" "$(ps -o user=,comm= -p "$pid" 2>/dev/null)"
        cg="$(sed -n 's/^0:://p' "/proc/$pid/cgroup" 2>/dev/null)"
        printf 'xray cgroup        : %s\n' "${cg:-unknown}"
        if [[ "$classifier" == "cgroup" ]]; then
            if [[ "/$cg/" == *"/$slice/"* ]]; then
                printf 'cgroup match       : OK - process is inside %s\n' "$slice"
            else
                printf 'cgroup match       : MISMATCH - process is not inside %s\n' "$slice"
                printf '                     run: Xray Traffic Settings -> Prepare classifier (or restart the panel)\n'
            fi
        fi
        if [[ "$classifier" == "uid" && -n "$uid" ]]; then
            local puid
            puid="$(ps -o uid= -p "$pid" 2>/dev/null | tr -d ' ')"
            printf 'process uid        : %s (expected %s) %s\n' "${puid:-?}" "$uid" \
                "$([[ "$puid" == "$uid" ]] && echo OK || echo MISMATCH)"
        fi
    else
        printf 'xray pid           : NOT RUNNING (is the panel service up?)\n'
    fi
    local cgpath cglevel
    cgpath="$(arta_cgroup_path_for_slice "$slice")"
    cglevel="$(arta_cgroup_level "$cgpath")"
    if [[ -n "$cgpath" && -d "/sys/fs/cgroup/$cgpath" ]]; then
        printf 'cgroup path        : %s (level %s)\n' "$cgpath" "$cglevel"
        printf 'nft match          : socket cgroupv2 level %s "%s"\n' "$cglevel" "$cgpath"
    else
        printf 'cgroup path        : ABSENT (%s)\n' "$cgpath"
        [[ "$classifier" == "cgroup" ]] && printf '                     cgroup classification cannot work without it\n'
    fi

    printf '\n-- all xray processes --\n'
    local p2 cg2 user2 cmd2 inside
    for p2 in $(pgrep -f 'xray' 2>/dev/null); do
        user2="$(ps -o user= -p "$p2" 2>/dev/null | tr -d ' ')"
        cmd2="$(tr '\0' ' ' <"/proc/$p2/cmdline" 2>/dev/null | cut -c1-60)"
        cg2="$(sed -n 's/^0:://p' "/proc/$p2/cgroup" 2>/dev/null)"
        inside="OUTSIDE"
        [[ "/$cg2/" == *"/$slice/"* ]] && inside="inside"
        printf 'pid %-7s user=%-8s %-5s cgroup=%s\n' "$p2" "${user2:-?}" "$inside" "${cg2:-?}"
        printf '  cmd: %s\n' "${cmd2:-?}"
    done
    if [[ "$classifier" == "cgroup" ]]; then
        printf 'note               : only processes inside %s are routed via the tunnel\n' "$slice"
    fi

    printf '\n-- firewall classification --\n'
    if declare -F fw_nft_exists >/dev/null 2>&1 && fw_nft_exists; then
        local c
        for c in arta_new4 arta_new6 arta_restore arta_marked; do
            printf 'nft counter %-12s : %s packets\n' "$c" "$(fw_nft_counter_value "$c")"
        done
        counters="$(fw_nft_counter_value arta_new4)"
        counters=$((counters + $(fw_nft_counter_value arta_new6)))
        printf 'classifier rule    : %s\n' \
            "$(nft list chain inet "$ARTA_NFT_TABLE" "$ARTA_NFT_OUT_CHAIN" 2>/dev/null | grep -cE 'skuid|cgroupv2') rule(s) matching the classifier"
        nft list chain inet "$ARTA_NFT_TABLE" "$ARTA_NFT_OUT_CHAIN" 2>/dev/null | grep -E 'skuid|cgroupv2' | sed 's/^/                     /'
    elif declare -F fw_ipt_exists >/dev/null 2>&1 && fw_ipt_exists; then
        printf 'iptables ARTA_GW_OUT:\n'
        iptables -t mangle -vnL "$ARTA_IPT_OUT_CHAIN" 2>/dev/null | sed -n '1,12p' | sed 's/^/  /'
        counters="$(iptables -t mangle -vnL "$ARTA_IPT_OUT_CHAIN" 2>/dev/null | awk 'NR>2 && /MARK/ {sum+=$1} END {print sum+0}')"
    else
        printf 'classification     : NOT INSTALLED (routing_apply has not run or failed)\n'
        printf '                     run: Routing Management -> Apply routing\n'
    fi

    printf '\n-- policy routing --\n'
    if routing_rule_exists4; then
        printf 'ip rule            : present\n'
    else
        printf 'ip rule            : MISSING (apply routing)\n'
    fi
    printf 'table %s routes    : %s\n' "$table" "$(ip -4 route show table "$table" 2>/dev/null | head -n1)"
    printf 'marked lookup      : %s\n' "$(ip -4 route get 1.1.1.1 mark "$mark" 2>/dev/null | head -n1)"
    printf 'main lookup        : %s\n' "$(ip -4 route get 1.1.1.1 2>/dev/null | head -n1)"

    printf '\n-- dns --\n'
    if [[ -r /etc/resolv.conf ]]; then
        awk '/^nameserver/ {printf "resolver           : %s\n", $2}' /etc/resolv.conf
        if grep -qE '^nameserver[[:space:]]+127\.' /etc/resolv.conf; then
            printf 'note               : a loopback resolver (127.0.0.x) is configured; its traffic must never be routed into the tunnel\n'
        fi
    fi
    if declare -F fw_nft_exists >/dev/null 2>&1 && fw_nft_exists; then
        if nft list chain inet "$ARTA_NFT_TABLE" "$ARTA_NFT_OUT_CHAIN" 2>/dev/null | grep -q 'oifname "lo" return'; then
            printf 'loopback guard     : present\n'
        else
            printf 'loopback guard     : MISSING - update the tool and re-apply routing (DNS via 127.0.0.x will fail)\n'
        fi
    elif declare -F fw_ipt_exists >/dev/null 2>&1 && fw_ipt_exists; then
        if iptables -t mangle -S "$ARTA_IPT_OUT_CHAIN" 2>/dev/null | grep -q -- '-o lo'; then
            printf 'loopback guard     : present\n'
        else
            printf 'loopback guard     : MISSING - update the tool and re-apply routing\n'
        fi
    fi

    printf '\n-- tunnel --\n'
    if arta_iface_exists "$tun"; then
        printf 'interface          : %s (%s, mtu %s)\n' "$tun" \
            "$(cat "/sys/class/net/$tun/operstate" 2>/dev/null)" "$(cat "/sys/class/net/$tun/mtu" 2>/dev/null)"
        printf 'address            : %s\n' "$(ip -4 -o addr show dev "$tun" 2>/dev/null | awk '{print $4}' | paste -sd, -)"
        [[ "$type" == "gre" || "$type" == "ipip" ]] && ip -d tunnel show dev "$tun" 2>/dev/null | sed 's/^/  /'
        if [[ "$type" == "wireguard" ]] && arta_cmd_exists wg; then
            printf 'handshake          : %s ago\n' "$(wg show "$tun" latest-handshakes 2>/dev/null | awk 'NR==1 {print $2}')"
        fi
    else
        printf 'interface          : ABSENT\n'
    fi
    if [[ -n "${MIKROTIK_TUN_IP:-}" ]]; then
        if arta_ping_ok "${MIKROTIK_TUN_IP}" 2 2 2>/dev/null; then
            printf 'ping %-15s: OK\n' "${MIKROTIK_TUN_IP}"
        else
            printf 'ping %-15s: FAILED\n' "${MIKROTIK_TUN_IP}"
        fi
    fi

    printf '\n-- verdict --\n'
    if [[ "$counters" == "0" || -z "$counters" ]]; then
        printf 'NO packet from Xray has been marked yet.\n'
        printf '  1. confirm the panel is running and open a NEW client connection\n'
        printf '     (existing connections keep their old path until they reconnect)\n'
        if [[ "$classifier" == "cgroup" ]]; then
            printf '  2. the Xray process cgroup must contain %s (see above); if it does not,\n' "$slice"
            printf '     run Xray Traffic Settings -> Prepare classifier, then Apply routing\n'
            printf '  3. verify the kernel supports nft socket cgroupv2: uname -r (>= 5.13) and nft >= 1.0.2\n'
        elif [[ "$classifier" == "uid" ]]; then
            printf '  2. the Xray process must run as uid %s (see above); fix with Prepare classifier\n' "${uid:-?}"
        fi
        printf '  4. if classification is unsupported on this kernel, switch to xray-mark or uid\n'
    elif ! routing_rule_exists4; then
        printf 'Packets ARE marked but the ip rule is missing: apply routing.\n'
    elif [[ "$(ip -4 route get 1.1.1.1 mark "$mark" 2>/dev/null | head -n1)" != *"dev $tun"* ]]; then
        printf 'Packets are marked but the marked lookup does not use %s: check table %s.\n' "$tun" "$table"
    else
        printf 'Linux side looks correct: Xray packets are marked and routed via %s.\n' "$tun"
        printf 'If clients still have no Internet, check the MikroTik side:\n'
        printf '  - /ip address print          (%s/%s on the tunnel interface?)\n' "${MIKROTIK_TUN_IP:-?}" "${TUN_PREFIX:-30}"
        printf '  - /interface list member print (is the tunnel interface in the LAN list?)\n'
        printf '    the default RouterOS firewall drops NEW forwarded connections from non-LAN interfaces\n'
        printf '  - /ip firewall nat print     (chain=srcnat out-interface=<WAN> action=masquerade?)\n'
        printf '  - /ip firewall mangle print  (MSS clamp rule present?)\n'
        printf '  - /ip route print            (default route via the WAN?)\n'
        printf '  - /tool ping %s  and  /ping 8.8.8.8\n' "${MIKROTIK_TUN_IP:-?}"
        printf 'Linux GRE counters (TX must grow while clients browse):\n'
        ip -s link show "$tun" 2>/dev/null | sed -n '1,6p' | sed 's/^/  /'
    fi
    return 0
}

:
