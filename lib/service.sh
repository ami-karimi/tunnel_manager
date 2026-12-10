#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - systemd unit management
#
# State-changing functions (all reversible; they only touch our own unit files
# under $ARTA_SYSTEMD_DIR or $ARTA_STATE/systemd-preview, and systemd state):
#   svc_install_units - render templates, install (mode 0644) and enable units
#   svc_remove_units  - stop, disable and delete only arta-gateway unit files
#   svc_start|svc_stop|svc_restart|svc_enable|svc_disable
#   svc_apply_runtime - call routing/firewall apply entrypoints when loaded
# Read-only: svc_status, svc_logs.
#
# The tunnel unit arta-gateway-tunnel.service is owned by lib/tunnel.sh; this
# module never writes or removes it.
# ==============================================================================

ARTA_SYSTEMD_DIR="${ARTA_SYSTEMD_DIR:-/etc/systemd/system}"
ARTA_SERVICE_UNITS=(
    "${ARTA_SYS_UNIT}.service"
    "${ARTA_WATCHDOG_UNIT}.service"
    "${ARTA_WATCHDOG_UNIT}.timer"
)
_SVC_LIB_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ==============================================================================
# Internal helpers
# ==============================================================================

_svc_template_dir() {
    local dir
    for dir in "${ARTA_TEMPLATES_DIR:-}" "${ARTA_ROOT}/templates" "${_SVC_LIB_DIR%/lib}/templates"; do
        if [[ -n "$dir" && -d "$dir/systemd" ]]; then
            printf '%s' "$dir/systemd"
            return 0
        fi
    done
    return 1
}

# True when the persisted HAS_SYSTEMD flag allows systemd and it is live.
_svc_systemd_active() {
    local flag="${HAS_SYSTEMD:-}"
    if [[ -z "$flag" ]]; then
        arta_has_systemd
        return $?
    fi
    if [[ "$flag" != "1" ]]; then
        return 1
    fi
    arta_has_systemd
}

_svc_require_systemd() {
    if _svc_systemd_active; then return 0; fi
    arta_err "systemd is not available on this system (HAS_SYSTEMD=${HAS_SYSTEMD:-unset})."
    arta_info "Use svc_install_units to render unit previews under $ARTA_STATE/systemd-preview."
    return 1
}

# Read-only capture that keeps stdout even when the command exits non-zero
# (systemctl is-active/is-enabled return non-zero for inactive/disabled units).
_svc_capture() {
    "$@" 2>/dev/null || true
}

_svc_validate_config() {
    local tun_type="${TUNNEL_TYPE:-wireguard}"
    if ! valid_ifname "${TUN_NAME:-}"; then
        arta_err "Invalid tunnel interface name for TUN_NAME: '${TUN_NAME:-}'"
        return 1
    fi
    case "$tun_type" in
        wireguard|gre|ipip) return 0 ;;
        *) arta_err "Unsupported TUNNEL_TYPE: '$tun_type'"; return 1 ;;
    esac
}

# Dependencies that must be up before arta-gateway.service runs.
_svc_tun_after() {
    case "${TUNNEL_TYPE:-wireguard}" in
        wireguard) printf 'network-online.target wg-quick@%s.service' "${TUN_NAME:-}" ;;
        gre|ipip) printf '%s.service' "$ARTA_TUNNEL_UNIT" ;;
        *) return 1 ;;
    esac
}

# Render one template to <dest> replacing @BIN@ @ROOT@ @TUN@ @TUN_AFTER@.
_svc_render_unit() {
    local template_name="${1:-}" dest="${2:-}" tdir tpl content tun_after
    if [[ -z "$template_name" || -z "$dest" ]]; then
        arta_err "Internal error: _svc_render_unit needs a template and a destination."
        return 1
    fi
    tdir="$(_svc_template_dir)" || {
        arta_err "Systemd templates not found (looked under ${ARTA_TEMPLATES_DIR:-$ARTA_ROOT/templates})."
        return 1
    }
    tpl="$tdir/$template_name"
    if [[ ! -r "$tpl" ]]; then
        arta_err "Missing systemd unit template: $tpl"
        return 1
    fi
    tun_after="$(_svc_tun_after)" || {
        arta_err "Cannot determine the tunnel unit for TUNNEL_TYPE='${TUNNEL_TYPE:-}'"
        return 1
    }
    content="$(<"$tpl")"
    content="${content//@BIN@/$ARTA_BIN}"
    content="${content//@ROOT@/$ARTA_ROOT}"
    content="${content//@TUN@/$TUN_NAME}"
    content="${content//@TUN_AFTER@/$tun_after}"
    if [[ "$content" =~ @[A-Z][A-Z0-9_]*@ ]]; then
        arta_err "Unresolved placeholder ${BASH_REMATCH[0]} in template $template_name"
        return 1
    fi
    printf '%s\n' "$content" | arta_atomic_write "$dest" 0644
}

_svc_unit_state() {
    local unit="${1:-}" state=""
    if ! _svc_systemd_active; then
        printf 'unavailable'
        return 0
    fi
    state="$(_svc_capture systemctl is-active "$unit")"
    [[ -n "$state" ]] || state="unknown"
    printf '%s' "$state"
}

_svc_report_tunnel_runtime() {
    local tun="${TUN_NAME:-wg-arta}" tun_type="${TUNNEL_TYPE:-wireguard}" state="absent" unit="" addr=""
    if arta_iface_exists "$tun"; then
        state="present"
        addr="$(arta_iface_addr4 "$tun" 2>/dev/null)"
        if [[ -n "$addr" ]]; then state="present ($addr)"; fi
    fi
    printf 'tunnel interface: %s (%s)\n' "$tun" "$state"
    case "$tun_type" in
        wireguard)
            unit="wg-quick@${tun}.service"
            printf 'wg-quick unit: %s (%s)\n' "$unit" "$(_svc_unit_state "$unit")"
            ;;
        gre|ipip)
            unit="${ARTA_TUNNEL_UNIT}.service"
            printf 'tunnel unit: %s (%s)\n' "$unit" "$(_svc_unit_state "$unit")"
            ;;
        *) printf 'tunnel type: %s (unsupported)\n' "$tun_type" ;;
    esac
    return 0
}

_svc_report_preview() {
    local dir file found=0
    dir="$ARTA_STATE/systemd-preview"
    [[ -d "$dir" ]] || return 0
    printf 'unit previews: %s\n' "$dir"
    for file in "$dir"/*; do
        [[ -f "$file" ]] || continue
        printf '  %s\n' "$(basename "$file")"
        found=1
    done
    if (( found == 0 )); then printf '  (empty)\n'; fi
    return 0
}

# ==============================================================================
# Public API
# ==============================================================================

svc_install_units() {
    local dest_dir unit
    _svc_validate_config || return 1
    if _svc_systemd_active; then
        if ! arta_is_root; then
            arta_err "Installing systemd units requires root privileges."
            return 1
        fi
        dest_dir="$ARTA_SYSTEMD_DIR"
    else
        dest_dir="$ARTA_STATE/systemd-preview"
    fi
    arta_ensure_dir "$dest_dir" 0755 || { arta_err "Cannot create unit directory: $dest_dir"; return 1; }
    for unit in "${ARTA_SERVICE_UNITS[@]}"; do
        _svc_render_unit "${unit}.in" "$dest_dir/$unit" || return 1
        arta_debug "Rendered unit: $dest_dir/$unit"
    done
    if _svc_systemd_active; then
        arta_run "reload systemd manager configuration" systemctl daemon-reload || return 1
        arta_run "enable ${ARTA_SYS_UNIT}.service" systemctl enable "${ARTA_SYS_UNIT}.service" || return 1
        arta_run "enable ${ARTA_WATCHDOG_UNIT}.timer" systemctl enable "${ARTA_WATCHDOG_UNIT}.timer" || return 1
        arta_ok "Installed and enabled systemd units in $dest_dir (boot: ${ARTA_SYS_UNIT}.service, watchdog: ${ARTA_WATCHDOG_UNIT}.timer)."
    else
        arta_warn "systemd is not available on this system (HAS_SYSTEMD=${HAS_SYSTEMD:-unset}); nothing was enabled."
        arta_info "Rendered unit previews for review in $dest_dir: ${ARTA_SERVICE_UNITS[*]}"
    fi
    return 0
}

svc_remove_units() {
    local unit dir path rc=0
    local -a dirs=("$ARTA_SYSTEMD_DIR" "$ARTA_STATE/systemd-preview")
    if _svc_systemd_active; then
        if ! arta_is_root; then
            arta_err "Removing systemd units requires root privileges."
            return 1
        fi
        arta_run "stop ${ARTA_SYS_UNIT}.service" systemctl stop "${ARTA_SYS_UNIT}.service" \
            || arta_warn "Could not stop ${ARTA_SYS_UNIT}.service (continuing)."
        arta_run "stop ${ARTA_WATCHDOG_UNIT}.timer" systemctl stop "${ARTA_WATCHDOG_UNIT}.timer" \
            || arta_warn "Could not stop ${ARTA_WATCHDOG_UNIT}.timer (continuing)."
        arta_run "disable ${ARTA_SYS_UNIT}.service" systemctl disable "${ARTA_SYS_UNIT}.service" \
            || arta_warn "Could not disable ${ARTA_SYS_UNIT}.service (continuing)."
        arta_run "disable ${ARTA_WATCHDOG_UNIT}.timer" systemctl disable "${ARTA_WATCHDOG_UNIT}.timer" \
            || arta_warn "Could not disable ${ARTA_WATCHDOG_UNIT}.timer (continuing)."
    fi
    for unit in "${ARTA_SERVICE_UNITS[@]}"; do
        for dir in "${dirs[@]}"; do
            path="$dir/$unit"
            [[ -e "$path" || -L "$path" ]] || continue
            if [[ "$ARTA_DRY_RUN" == "1" ]]; then
                arta_info "[dry-run] remove unit file $path"
                continue
            fi
            if rm -f -- "$path"; then
                arta_info "Removed unit file: $path"
            else
                arta_err "Failed to remove unit file: $path"
                rc=1
            fi
        done
    done
    if _svc_systemd_active; then
        arta_run "reload systemd manager configuration" systemctl daemon-reload \
            || arta_warn "Could not reload systemd manager configuration."
    fi
    if (( rc == 0 )); then
        arta_ok "Arta gateway unit files removed; foreign units were not touched."
    fi
    return "$rc"
}

svc_start() {
    _svc_require_systemd || return 1
    arta_run "start ${ARTA_SYS_UNIT}.service" systemctl start "${ARTA_SYS_UNIT}.service" || return 1
    arta_ok "Started ${ARTA_SYS_UNIT}.service."
    return 0
}

svc_stop() {
    _svc_require_systemd || return 1
    arta_run "stop ${ARTA_SYS_UNIT}.service" systemctl stop "${ARTA_SYS_UNIT}.service" || return 1
    arta_ok "Stopped ${ARTA_SYS_UNIT}.service."
    return 0
}

svc_restart() {
    _svc_require_systemd || return 1
    arta_run "restart ${ARTA_SYS_UNIT}.service" systemctl restart "${ARTA_SYS_UNIT}.service" || return 1
    arta_ok "Restarted ${ARTA_SYS_UNIT}.service."
    return 0
}

svc_enable() {
    _svc_require_systemd || return 1
    arta_run "enable ${ARTA_SYS_UNIT}.service" systemctl enable "${ARTA_SYS_UNIT}.service" || return 1
    arta_run "enable ${ARTA_WATCHDOG_UNIT}.timer" systemctl enable "${ARTA_WATCHDOG_UNIT}.timer" || return 1
    arta_ok "Enabled ${ARTA_SYS_UNIT}.service and ${ARTA_WATCHDOG_UNIT}.timer at boot."
    return 0
}

svc_disable() {
    _svc_require_systemd || return 1
    arta_run "disable ${ARTA_SYS_UNIT}.service" systemctl disable "${ARTA_SYS_UNIT}.service" || return 1
    arta_run "disable ${ARTA_WATCHDOG_UNIT}.timer" systemctl disable "${ARTA_WATCHDOG_UNIT}.timer" || return 1
    arta_ok "Disabled ${ARTA_SYS_UNIT}.service and ${ARTA_WATCHDOG_UNIT}.timer at boot."
    return 0
}

svc_status() {
    local svc active enabled last result
    svc="${ARTA_SYS_UNIT}.service"
    ui_section "Arta gateway service status"
    printf 'unit: %s\n' "$svc"
    if ! _svc_systemd_active; then
        printf 'systemd: unavailable (HAS_SYSTEMD=%s)\n' "${HAS_SYSTEMD:-unset}"
        printf 'state: not-running (systemd is not the init system here)\n'
        printf 'enabled at boot: unavailable\n'
        printf 'last exit code: n/a\n'
        _svc_report_tunnel_runtime
        _svc_report_preview
        return 0
    fi
    active="$(_svc_capture systemctl is-active "$svc")"
    enabled="$(_svc_capture systemctl is-enabled "$svc")"
    last="$(_svc_capture systemctl show -p ExecMainStatus --value "$svc")"
    result="$(_svc_capture systemctl show -p Result --value "$svc")"
    printf 'state: %s\n' "${active:-unknown}"
    printf 'enabled at boot: %s\n' "${enabled:-unknown}"
    printf 'last exit code: %s\n' "${last:-unknown}"
    printf 'last result: %s\n' "${result:-unknown}"
    printf 'watchdog timer: %s\n' "$(_svc_capture systemctl is-active "${ARTA_WATCHDOG_UNIT}.timer")"
    _svc_report_tunnel_runtime
    return 0
}

svc_logs() {
    local lines="${1:-100}" out=""
    if ! valid_uint "$lines" || (( 10#$lines < 1 )); then
        arta_err "Invalid log line count: '$lines'"
        return 1
    fi
    lines=$((10#$lines))
    if arta_has_systemd && arta_cmd_exists journalctl; then
        out="$(journalctl -u "$ARTA_SYS_UNIT" -n "$lines" --no-pager 2>/dev/null)" || out=""
        if [[ -n "$out" ]]; then
            printf '%s\n' "$out"
            return 0
        fi
    fi
    if [[ -r "$ARTA_LOG" ]]; then
        tail -n "$lines" -- "$ARTA_LOG"
        return 0
    fi
    arta_warn "No journal entries for $ARTA_SYS_UNIT and no log file at $ARTA_LOG."
    return 1
}

svc_apply_runtime() {
    local fn rc=0 handled=0
    for fn in routing_apply routing_up; do
        if declare -F "$fn" >/dev/null 2>&1; then
            arta_info "Applying routing policy via $fn..."
            if ! "$fn"; then
                arta_err "Routing apply failed ($fn)."
                rc=1
            fi
            handled=1
            break
        fi
    done
    for fn in firewall_apply fw_apply firewall_up; do
        if declare -F "$fn" >/dev/null 2>&1; then
            arta_info "Applying firewall policy via $fn..."
            if ! "$fn"; then
                arta_err "Firewall apply failed ($fn)."
                rc=1
            fi
            handled=1
            break
        fi
    done
    if (( handled == 0 )); then
        arta_warn "No routing/firewall module is loaded; nothing to apply at runtime."
        return 0
    fi
    if (( rc == 0 )); then
        arta_ok "Runtime routing/firewall policy applied."
    fi
    return "$rc"
}

svc_menu() {
    local choice out tmp
    while :; do
        choice="$(ui_menu "Service management" "Manage arta-gateway systemd units and runtime policy" \
            "1|Install units|Render and install/enable the systemd units" \
            "2|Remove units|Stop and remove only arta-gateway units" \
            "3|Start service|Start arta-gateway.service" \
            "4|Stop service|Stop arta-gateway.service" \
            "5|Restart service|Restart arta-gateway.service" \
            "6|Enable at boot|Enable service and watchdog timer" \
            "7|Disable at boot|Disable service and watchdog timer" \
            "8|Status|Show unit, watchdog and tunnel state" \
            "9|Logs|Show recent service logs" \
            "10|Apply now|Run routing/firewall apply entrypoints" \
            "0|Back|Return to the previous menu")" || return 0
        case "$choice" in
            1) if ui_yesno "Install units" "Render and install the systemd units now?" yes; then svc_install_units; fi ;;
            2) if ui_yesno "Remove units" "Stop and remove the arta-gateway systemd units?" no; then svc_remove_units; fi ;;
            3) svc_start ;;
            4) svc_stop ;;
            5) svc_restart ;;
            6) svc_enable ;;
            7) svc_disable ;;
            8) out="$(svc_status)"; ui_msgbox "Service status" "${out:-No status available.}" ;;
            9) tmp="$(mktemp)"; svc_logs 200 >"$tmp" 2>&1; ui_textbox "Service logs" "$tmp"; rm -f -- "$tmp" ;;
            10) if ui_yesno "Apply now" "Apply routing and firewall policy now?" yes; then svc_apply_runtime; fi ;;
            0|"") return 0 ;;
            *) arta_warn "Unknown selection: $choice" ;;
        esac
        [[ "${ARTA_NONINTERACTIVE:-0}" == "1" ]] || arta_pause
    done
}

:
