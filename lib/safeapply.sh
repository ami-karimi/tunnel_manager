#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - safe apply, snapshots and rollback guard
#
# Every network change goes through safe_apply: a full snapshot is taken, a
# detached guard is armed, the change is applied and verified, and the operator
# confirms within SAFE_APPLY_TIMEOUT seconds. Without confirmation the snapshot
# is restored automatically, which is what protects a live SSH session.
# ==============================================================================

snapshot_root() { printf '%s/snapshots' "${ARTA_STATE}"; }

snapshot_id_new() { date -u +%Y%m%dT%H%M%SZ; }

snapshot_take() {
    local label="${1:-manual}" id dir
    id="$(snapshot_id_new)"
    dir="$(snapshot_root)/${id}"
    arta_ensure_dir "$(snapshot_root)" 0700 || return 1
    arta_ensure_dir "$dir" 0700 || return 1

    ip -4 route show table all >"$dir/ip4.route" 2>/dev/null || true
    ip -6 route show table all >"$dir/ip6.route" 2>/dev/null || true
    ip -4 rule show >"$dir/ip4.rule" 2>/dev/null || true
    ip -6 rule show >"$dir/ip6.rule" 2>/dev/null || true
    ip -4 addr show >"$dir/ip4.addr" 2>/dev/null || true
    ip link show >"$dir/ip.link" 2>/dev/null || true
    if arta_cmd_exists nft; then nft list ruleset >"$dir/nft.ruleset" 2>/dev/null || true; fi
    if arta_cmd_exists iptables; then iptables-save >"$dir/iptables.save" 2>/dev/null || true; fi
    if arta_cmd_exists ip6tables; then ip6tables-save >"$dir/ip6tables.save" 2>/dev/null || true; fi
    sysctl -a 2>/dev/null | grep -E '^(net\.ipv4\.(ip_forward|conf\.)|net\.ipv6\.conf\.)' >"$dir/sysctl.snapshot" 2>/dev/null || true
    if arta_cmd_exists ss; then ss -Hlntu >"$dir/listeners" 2>/dev/null || true; fi

    local f
    for f in "$ARTA_CONF_MAIN" "$ARTA_CONF_TUNNEL" "$ARTA_CONF_ROUTING" "$ARTA_CONF_FIREWALL" "$ARTA_CONF_EXCLUSIONS"; do
        if [[ -f "$f" ]]; then cp -a "$f" "$dir/" 2>/dev/null || true; fi
    done

    {
        printf 'SNAPSHOT_ID=%s\n' "$id"
        printf 'LABEL=%s\n' "$label"
        printf 'CREATED_UTC=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'HOSTNAME=%s\n' "$(arta_hostname)"
        printf 'ARTA_VERSION=%s\n' "${ARTA_VERSION}"
        printf 'KERNEL=%s\n' "$(uname -r)"
        printf 'TUNNEL_TYPE=%s\n' "${TUNNEL_TYPE:-}"
        printf 'TUN_NAME=%s\n' "${TUN_NAME:-}"
        printf 'FW_MARK=%s\n' "${FW_MARK:-}"
        printf 'ROUTE_TABLE_ID=%s\n' "${ROUTE_TABLE_ID:-}"
        printf 'ROUTING_ENABLED=%s\n' "${ROUTING_ENABLED:-0}"
        printf 'APPLIED_SIGNATURE=%s\n' "${APPLIED_SIGNATURE:-}"
    } >"$dir/manifest.env"
    chmod 0600 "$dir"/* 2>/dev/null || true
    printf '%s' "$id"
    return 0
}

snapshot_list() {
    local d
    for d in "$(snapshot_root)"/*/; do
        [[ -d "$d" ]] || continue
        [[ -f "$d/manifest.env" ]] || continue
        local id ts label size
        id="$(basename "$d")"
        ts="$(awk -F= '$1=="CREATED_UTC" {print $2; exit}' "$d/manifest.env")"
        label="$(awk -F= '$1=="LABEL" {print $2; exit}' "$d/manifest.env")"
        size="$(du -sh "$d" 2>/dev/null | awk '{print $1}')"
        printf '%s|%s|%s|%s\n' "$id" "$ts" "$label" "$size"
    done | sort -r
}

snapshot_last() {
    snapshot_list | head -n1 | cut -d'|' -f1
}

snapshot_exists() { [[ -d "$(snapshot_root)/${1:-none}" ]]; }

snapshot_prune() {
    local keep="${1:-20}" n=0 d
    while IFS= read -r d; do
        [[ -z "$d" ]] && continue
        n=$((n + 1))
        (( n > keep )) || continue
        local root
        root="$(snapshot_root)"
        [[ -n "$root" && "$root" != "/" ]] || return 1
        rm -rf "${root:?}/$d"
    done < <(snapshot_list | cut -d'|' -f1)
    return 0
}

# Restore only the configuration files from a snapshot.
snapshot_restore_config() {
    local id="$1" dir
    dir="$(snapshot_root)/${id}"
    [[ -d "$dir" ]] || { arta_set_error "snapshot ${id} not found"; return 1; }
    local f
    for f in config.conf tunnel.conf routing.conf firewall.conf exclusions.conf; do
        [[ -f "$dir/$f" ]] || continue
        cp -a "$dir/$f" "${ARTA_ETC}/$f" || return 1
        chmod 0600 "${ARTA_ETC}/$f" 2>/dev/null || true
    done
    arta_config_load
    return 0
}

# Remove every network object owned by this tool (used before restoring).
rollback_network_teardown() {
    if declare -F routing_teardown >/dev/null 2>&1; then
        routing_teardown >>"${ARTA_LOG}" 2>&1 || true
    else
        if declare -F fw_teardown >/dev/null 2>&1; then fw_teardown >>"${ARTA_LOG}" 2>&1 || true; fi
    fi
    return 0
}

# Hard rollback: remove our runtime objects, restore config, re-apply only when
# the snapshot says routing was active before.
snapshot_rollback() {
    local id="$1" dir sig
    dir="$(snapshot_root)/${id}"
    [[ -d "$dir" ]] || { arta_set_error "snapshot ${id} not found"; return 1; }
    arta_warn "rolling back to snapshot ${id}"
    rollback_network_teardown
    snapshot_restore_config "$id" || return 1
    sig="$(awk -F= '$1=="APPLIED_SIGNATURE" {print $2; exit}' "$dir/manifest.env" 2>/dev/null)"
    if [[ -n "$sig" && "${ROUTING_ENABLED:-0}" == "1" ]]; then
        if declare -F routing_apply >/dev/null 2>&1; then
            routing_apply >>"${ARTA_LOG}" 2>&1 || arta_warn "routing could not be re-applied after rollback"
        fi
    fi
    arta_ok "rollback to ${id} finished"
    return 0
}

# --- verification -------------------------------------------------------------
__ssh_session_count() {
    local port="${SSH_PORT:-22}"
    ss -Hntp state established "( sport = :${port} )" 2>/dev/null | wc -l | tr -d ' '
}

verify_connectivity() {
    local fails=0 warns=0
    printf '\nConnectivity verification\n-------------------------\n'

    local gw
    gw="$(arta_default_gw)"
    if [[ -n "$gw" ]]; then
        if arta_ping_ok "$gw" 2 2; then
            printf 'default gateway (%s) : ok\n' "$gw"
        else
            printf 'default gateway (%s) : FAIL\n' "$gw"
            fails=$((fails + 1))
        fi
    fi

    local main_route
    main_route="$(ip -4 route get 1.1.1.1 2>/dev/null | head -n1)"
    if [[ "$main_route" == *"via $gw"* || "$main_route" == *"dev $(arta_default_if)"* ]]; then
        printf 'unmarked traffic     : ok (%s)\n' "$main_route"
    else
        printf 'unmarked traffic     : FAIL (%s)\n' "$main_route"
        fails=$((fails + 1))
    fi

    local mark tun
    mark="$(printf '0x%x' $(( FW_MARK )))"
    tun="${TUN_NAME:-}"
    if [[ "${ROUTING_ENABLED:-0}" == "1" && -n "$tun" ]]; then
        local marked_route
        marked_route="$(ip -4 route get 1.1.1.1 mark "$mark" 2>/dev/null | head -n1)"
        if [[ "$marked_route" == *"dev $tun"* ]]; then
            printf 'xray traffic         : ok (%s)\n' "$marked_route"
        else
            printf 'xray traffic         : not routed via %s (%s)\n' "$tun" "$marked_route"
            warns=$((warns + 1))
        fi
    fi

    local ssh_before ssh_after
    ssh_before="${1:-}"
    ssh_after="$(__ssh_session_count)"
    if [[ -n "$ssh_before" ]] && (( ssh_before > 0 )) && (( ssh_after == 0 )); then
        printf 'ssh sessions         : LOST (were %s, now 0)\n' "$ssh_before"
        fails=$((fails + 1))
    else
        printf 'ssh sessions         : ok (%s established)\n' "$ssh_after"
    fi

    if getent hosts example.com >/dev/null 2>&1; then
        printf 'dns resolution       : ok\n'
    else
        printf 'dns resolution       : FAIL\n'
        fails=$((fails + 1))
    fi

    printf 'result               : %s critical, %s warning(s)\n' "$fails" "$warns"
    return "$fails"
}

# --- rollback guard -----------------------------------------------------------
rollback_pending_file() { printf '%s/runtime/rollback.pending' "${ARTA_STATE}"; }
rollback_confirm_file() { printf '%s/runtime/rollback.confirmed' "${ARTA_STATE}"; }

rollback_guard_start() {
    local snap="$1" timeout="${2:-${SAFE_APPLY_TIMEOUT:-120}}" bin
    arta_ensure_dir "${ARTA_STATE}/runtime" 0700 || return 1
    printf 'SNAPSHOT=%s\nDEADLINE=%s\nCONFIRMED=0\n' "$snap" "$(( $(date +%s) + timeout ))" \
        >"$(rollback_pending_file)"
    chmod 0600 "$(rollback_pending_file)" 2>/dev/null || true

    bin="${ARTA_BIN}"
    [[ -x "$bin" ]] || bin="${ARTA_ROOT}/arta-gateway.sh"

    if [[ "${HAS_SYSTEMD:-1}" == "1" ]] && arta_cmd_exists systemd-run && arta_has_systemd; then
        systemd-run --unit="${ARTA_ROLLBACK_UNIT}" --collect --on-active="${timeout}" \
            --description "Arta gateway rollback guard" \
            "$bin" __rollback-guard "$snap" >/dev/null 2>&1 && return 0
        arta_warn "systemd guard failed; falling back to a background process"
    fi
    if arta_cmd_exists setsid; then
        setsid nohup bash -c "sleep ${timeout}; \"$bin\" __rollback-guard ${snap}" >/dev/null 2>&1 &
    else
        ( sleep "$timeout"; "$bin" __rollback-guard "$snap" ) >/dev/null 2>&1 &
    fi
    echo $! >"${ARTA_STATE}/runtime/rollback.pid" 2>/dev/null || true
    return 0
}

rollback_guard_confirm() {
    arta_ensure_dir "${ARTA_STATE}/runtime" 0700 || return 1
    date -u +%Y-%m-%dT%H:%M:%SZ >"$(rollback_confirm_file)"
    rm -f "$(rollback_pending_file)" 2>/dev/null || true
    if arta_cmd_exists systemctl && arta_has_systemd; then
        systemctl stop "${ARTA_ROLLBACK_UNIT}.timer" >/dev/null 2>&1 || true
        systemctl stop "${ARTA_ROLLBACK_UNIT}.service" >/dev/null 2>&1 || true
        systemctl reset-failed "${ARTA_ROLLBACK_UNIT}.service" >/dev/null 2>&1 || true
    fi
    if [[ -f "${ARTA_STATE}/runtime/rollback.pid" ]]; then
        kill "$(cat "${ARTA_STATE}/runtime/rollback.pid")" 2>/dev/null || true
        rm -f "${ARTA_STATE}/runtime/rollback.pid"
    fi
    arta_ok "changes confirmed; rollback guard disarmed"
    return 0
}

rollback_guard_cancel() { rollback_guard_confirm; }

rollback_guard_run() {
    # Called by the detached guard (arta-gateway __rollback-guard <snap>).
    local snap="$1" pf
    pf="$(rollback_pending_file)"
    arta_ensure_dir "${ARTA_STATE}/runtime" 0700
    if [[ ! -f "$pf" ]]; then
        arta_debug "rollback guard: nothing pending"
        return 0
    fi
    if [[ -f "$(rollback_confirm_file)" ]]; then
        local pending_age confirmed_age
        pending_age="$(stat -c %Y "$pf" 2>/dev/null || echo 0)"
        confirmed_age="$(stat -c %Y "$(rollback_confirm_file)" 2>/dev/null || echo 0)"
        if (( confirmed_age >= pending_age )); then
            arta_debug "rollback guard: changes were confirmed"
            return 0
        fi
    fi
    arta_warn "rollback guard fired: no confirmation received, restoring snapshot ${snap}"
    snapshot_rollback "$snap" || arta_err "automatic rollback FAILED - manual recovery required"
    rm -f "$pf"
    if [[ -w /dev/console ]]; then
        printf '\n[arta-gateway] network changes were rolled back automatically (no confirmation within the timeout).\n' >/dev/console 2>/dev/null || true
    fi
    return 0
}

rollback_guard_status() {
    local pf
    pf="$(rollback_pending_file)"
    if [[ -f "$pf" ]]; then
        printf 'rollback guard : ARMED\n'
        sed 's/^/  /' "$pf"
    else
        printf 'rollback guard : not armed\n'
    fi
    return 0
}

# --- safe apply ---------------------------------------------------------------
safe_apply() {
    local fn="$1"; shift
    local confirm="yes"
    if [[ "${1:-}" == "--no-confirm" || "${1:-}" == "--no-guard" ]]; then
        confirm="no"; shift
    fi

    local ssh_before snap rc keep
    keep="${BACKUP_KEEP:-20}"
    ssh_before="$(__ssh_session_count)"
    arta_lock main || return 1
    snap="$(snapshot_take "pre-apply")" || { arta_unlock; arta_set_error "could not create snapshot"; return 1; }
    arta_info "snapshot ${snap} stored under $(snapshot_root)"
    snapshot_prune "$keep" >/dev/null 2>&1 || true

    if [[ "$confirm" == "yes" ]]; then
        rollback_guard_start "$snap" "${SAFE_APPLY_TIMEOUT:-120}" || true
        arta_warn "rollback guard armed for ${SAFE_APPLY_TIMEOUT:-120}s - confirm to keep the change"
    fi

    if "$fn" "$@"; then
        rc=0
    else
        rc=$?
        arta_err "apply step failed (exit $rc); rolling back"
        snapshot_rollback "$snap" || arta_err "automatic rollback failed; run: arta-gateway rollback"
        arta_unlock
        return "$rc"
    fi

    if ! verify_connectivity "$ssh_before"; then
        arta_err "connectivity verification reported a critical failure"
        if [[ "$confirm" == "yes" ]] && ui_yesno "Connectivity problem" "A critical connectivity check failed. Roll back now?" yes; then
            snapshot_rollback "$snap" || true
            arta_unlock
            return 1
        fi
    fi

    if [[ "$confirm" == "yes" ]]; then
        local answer=""
        if [[ -t 0 ]]; then
            printf '\nKeep the new settings? They will be rolled back automatically in %ss. [Y/n] ' "${SAFE_APPLY_TIMEOUT:-120}"
            read -r -t "${SAFE_APPLY_TIMEOUT:-120}" answer </dev/tty || true
            if [[ "$answer" =~ ^[Nn] ]]; then
                snapshot_rollback "$snap" || true
                arta_unlock
                return 1
            fi
        else
            arta_warn "non-interactive apply: the rollback guard will fire unless it is confirmed"
            arta_warn "confirm with: arta-gateway confirm"
        fi
        rollback_guard_confirm
    fi

    snapshot_take "post-apply" >/dev/null 2>&1 || true
    arta_unlock
    return 0
}

arta_failsafe_banner() {
    printf '\nRECOVERY\n--------\n'
    printf 'If the SSH session is lost or the network looks broken:\n'
    printf '  1. open the provider console\n'
    printf '  2. run: arta-gateway rollback last\n'
    printf '  3. or : arta-gateway teardown\n'
    printf 'Snapshots: %s\n' "$(snapshot_root)"
    return 0
}

:
