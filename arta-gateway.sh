#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - entrypoint and CLI dispatch
# Interactive menu when called without arguments; scriptable verbs otherwise.
# ==============================================================================

set -uo pipefail

# Resolve symlinks so /usr/local/sbin/arta-gateway finds its real library tree.
ARTA_SOURCE="${BASH_SOURCE[0]}"
while [[ -L "$ARTA_SOURCE" ]]; do
    ARTA_LINK_TARGET="$(readlink "$ARTA_SOURCE")"
    if [[ "$ARTA_LINK_TARGET" == /* ]]; then
        ARTA_SOURCE="$ARTA_LINK_TARGET"
    else
        ARTA_SOURCE="$(dirname "$ARTA_SOURCE")/$ARTA_LINK_TARGET"
    fi
done
ARTA_SELF_DIR="$(cd "$(dirname "$ARTA_SOURCE")" && pwd)"
if [[ -z "${ARTA_ROOT:-}" || ! -d "${ARTA_ROOT}/lib" ]]; then
    ARTA_ROOT="$ARTA_SELF_DIR"
    export ARTA_ROOT
fi

# shellcheck source=lib/common.sh
source "${ARTA_ROOT}/lib/common.sh"
arta_require_bash5
# shellcheck source=lib/config.sh
source "${ARTA_ROOT}/lib/config.sh"
# shellcheck source=lib/ui.sh
source "${ARTA_ROOT}/lib/ui.sh"

source_if_present() {
    local f
    for f in "$@"; do
        [[ -f "${ARTA_ROOT}/lib/${f}.sh" ]] && source "${ARTA_ROOT}/lib/${f}.sh"
    done
    return 0
}

source_if_present detect xray tunnel firewall_nft firewall_ipt firewall exclusions \
    routing safeapply mikrotik diagnostics monitor backup service menu

arta_config_load 2>/dev/null || true

arta_usage() {
    cat <<'USAGE'
Arta V2Ray Traffic Gateway

Usage: arta-gateway [command]

Interactive:
  (no command)        open the management menu
  wizard              first-run setup wizard

Operations:
  status              routing, tunnel, classifier and firewall status
  apply [--yes]       validate, apply tunnel + policy routing (safe apply)
  teardown            remove this tool's routing/firewall objects
  confirm             confirm the last apply and disarm the rollback guard
  rollback [last|ID]  restore a snapshot
  snapshots           list snapshots
  backup [label]      create a configuration backup
  restore <ID>        restore a backup
  diagnose [test]     run network diagnostics
  classify-check      explain whether Xray traffic is being marked and routed
  monitor             live monitoring dashboard
  mikrotik [v6|v7]    print generated RouterOS commands
  mikrotik import     write the .rsc import files
  version             show version information
  help                this help

Internal (systemd):
  __apply __teardown __tunnel-up __tunnel-down __watchdog
  __rollback-guard <snapshot> __confirm-apply __health __status-json
USAGE
    return 0
}

arta_require_root_cli() {
    arta_require_root
}

apply_all() {
    arta_config_validate || return 1
    if [[ "${ROUTING_ENABLED:-0}" != "1" ]]; then
        arta_warn "routing is not enabled; only the tunnel will be started"
    fi
    if declare -F tunnel_up >/dev/null 2>&1; then
        tunnel_up || { arta_set_error "tunnel could not be started"; return 1; }
    fi
    if [[ "${ROUTING_ENABLED:-0}" == "1" ]]; then
        routing_apply || return 1
    fi
    return 0
}

teardown_all() {
    local rc=0
    if declare -F routing_teardown >/dev/null 2>&1; then
        routing_teardown || rc=1
    fi
    if declare -F tunnel_down >/dev/null 2>&1; then
        tunnel_down || rc=1
    fi
    return "$rc"
}

cmd_status() {
    ui_header "Arta Gateway status"
    if declare -F detect_summary >/dev/null 2>&1; then detect_summary; fi
    echo
    if declare -F xray_summary >/dev/null 2>&1; then xray_summary; fi
    echo
    if declare -F tunnel_status >/dev/null 2>&1; then tunnel_status; fi
    echo
    if declare -F routing_status >/dev/null 2>&1; then routing_status; fi
    echo
    if declare -F fw_check_conflicts >/dev/null 2>&1; then fw_check_conflicts || true; fi
    return 0
}

cmd_apply() {
    arta_require_root_cli
    arta_config_ensure_files || arta_die 1 "cannot create ${ARTA_ETC}"
    if [[ "${1:-}" == "--yes" ]]; then
        arta_config_validate || arta_die 1 "configuration is invalid"
        arta_lock main || arta_die 1 "another operation is in progress"
        snapshot_take "pre-apply-cli" >/dev/null 2>&1 || true
        if apply_all; then rc=0; else rc=1; fi
        arta_unlock
        (( rc == 0 )) || arta_die 1 "apply failed: ${ARTA_LAST_ERROR}"
        return 0
    fi
    safe_apply apply_all || arta_die 1 "apply failed: ${ARTA_LAST_ERROR}"
    return 0
}

cmd_teardown() {
    arta_require_root_cli
    teardown_all || arta_die 1 "teardown reported an error"
    arta_ok "all arta-gateway network objects were removed"
    return 0
}

cmd_rollback() {
    arta_require_root_cli
    local target="${1:-last}"
    if [[ "$target" == "last" ]]; then
        target="$(snapshot_last)"
    fi
    [[ -n "$target" ]] || arta_die 1 "no snapshot available"
    snapshot_rollback "$target" || arta_die 1 "rollback failed"
    rollback_guard_confirm >/dev/null 2>&1 || true
    return 0
}

cmd_backup() {
    arta_require_root_cli
    if declare -F backup_create >/dev/null 2>&1; then
        backup_create "${1:-manual}" || arta_die 1 "backup failed"
    else
        arta_die 1 "backup module is not available"
    fi
    return 0
}

cmd_restore() {
    arta_require_root_cli
    [[ -n "${1:-}" ]] || arta_die 1 "usage: arta-gateway restore <backup-id>"
    if declare -F backup_restore >/dev/null 2>&1; then
        backup_restore "$1" || arta_die 1 "restore failed"
    else
        arta_die 1 "backup module is not available"
    fi
    return 0
}

cmd_diagnose() {
    if declare -F diag_all >/dev/null 2>&1; then
        if [[ -n "${1:-}" ]]; then
            "diag_${1}" || true
        else
            diag_all || true
        fi
    else
        arta_die 1 "diagnostics module is not available"
    fi
    return 0
}

cmd_monitor() {
    if declare -F mon_dashboard >/dev/null 2>&1; then
        mon_dashboard
    else
        arta_die 1 "monitor module is not available"
    fi
    return 0
}

cmd_mikrotik() {
    local arg="${1:-v7}"
    if declare -F mt_render >/dev/null 2>&1; then
        case "$arg" in
            import)
                mt_save || arta_die 1 "could not write MikroTik files"
                ;;
            v6|v7)
                mt_validate || arta_die 1 "incomplete tunnel configuration: ${ARTA_LAST_ERROR}"
                mt_render "$arg"
                ;;
            *)
                mt_validate || arta_die 1 "incomplete tunnel configuration: ${ARTA_LAST_ERROR}"
                mt_render v7
                ;;
        esac
    else
        arta_die 1 "MikroTik module is not available"
    fi
    return 0
}

main() {
    local cmd="${1:-}"
    case "$cmd" in
        "")
            arta_require_root_cli
            if ! ui_tty_ok && [[ "${ARTA_MENU_FORCE:-0}" != "1" ]]; then
                arta_die 1 "interactive menu needs a terminal; use: arta-gateway help"
            fi
            menu_main
            ;;
        wizard)
            arta_require_root_cli
            menu_wizard
            ;;
        status) cmd_status ;;
        apply) shift; cmd_apply "$@" ;;
        teardown) cmd_teardown ;;
        confirm) arta_require_root_cli; rollback_guard_confirm ;;
        rollback) shift; cmd_rollback "$@" ;;
        snapshots) arta_require_root_cli; snapshot_list ;;
        backup) shift; cmd_backup "$@" ;;
        restore) shift; cmd_restore "$@" ;;
        diagnose|diagnostics) shift; cmd_diagnose "$@" ;;
        classify-check|classifier-check)
            arta_require_root_cli
            declare -F routing_diagnose >/dev/null 2>&1 || arta_die 1 "routing module is not available"
            routing_diagnose
            ;;
        monitor) cmd_monitor ;;
        mikrotik) shift; cmd_mikrotik "$@" ;;
        version|--version|-v)
            printf 'arta-gateway %s\n' "${ARTA_VERSION}"
            printf 'root: %s\n' "${ARTA_ROOT}"
            printf 'config: %s\n' "${ARTA_ETC}"
            ;;
        help|--help|-h) arta_usage ;;
        __apply)
            export ARTA_QUIET=1
            arta_config_load
            if [[ "${SETUP_COMPLETE:-0}" != "1" ]]; then
                arta_info "setup is not complete; nothing to apply"
                exit 0
            fi
            arta_lock main || exit 1
            if apply_all; then rc=0; else rc=1; fi
            arta_unlock
            exit "$rc"
            ;;
        __teardown)
            export ARTA_QUIET=1
            arta_config_load
            arta_lock main || exit 1
            teardown_all || true
            arta_unlock
            exit 0
            ;;
        __tunnel-up)
            export ARTA_QUIET=1
            arta_config_load
            declare -F tunnel_up >/dev/null 2>&1 || exit 1
            tunnel_up
            ;;
        __tunnel-down)
            export ARTA_QUIET=1
            arta_config_load
            declare -F tunnel_down >/dev/null 2>&1 || exit 1
            tunnel_down || true
            ;;
        __watchdog)
            export ARTA_QUIET=1
            arta_config_load
            if [[ "${SETUP_COMPLETE:-0}" != "1" || "${ROUTING_ENABLED:-0}" != "1" ]]; then
                exit 0
            fi
            declare -F routing_watchdog >/dev/null 2>&1 || exit 0
            arta_lock watchdog || exit 0
            routing_watchdog
            rc=$?
            arta_unlock
            exit "$rc"
            ;;
        __rollback-guard)
            arta_config_load
            rollback_guard_run "${2:-}"
            ;;
        __confirm-apply) rollback_guard_confirm ;;
        __health)
            local rc=0
            if declare -F tunnel_test >/dev/null 2>&1; then tunnel_test >/dev/null 2>&1 || rc=1; fi
            if declare -F routing_rule_exists4 >/dev/null 2>&1; then routing_rule_exists4 || rc=1; fi
            exit "$rc"
            ;;
        __status-json)
            if declare -F mon_json >/dev/null 2>&1; then mon_json; else printf '{}\n'; fi
            ;;
        *)
            arta_err "unknown command: $cmd"
            arta_usage
            exit 2
            ;;
    esac
}

main "$@"
