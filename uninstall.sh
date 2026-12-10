#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - uninstaller
# Removes the tool, its systemd units and its network objects. It never touches
# SSH configuration, the 3x-ui/Xray service itself, or other firewall rules.
# ==============================================================================

set -uo pipefail

ARTA_ROOT_DIR="${ARTA_ROOT:-/opt/arta-gateway}"
ARTA_ETC_DIR="${ARTA_ETC:-/etc/arta-v2ray-gateway}"
ARTA_LINK="/usr/local/sbin/arta-gateway"
ASSUME_YES=0
PURGE_CONFIG=0

C_RESET=""; C_RED=""; C_GREEN=""; C_YELLOW=""
if [[ -t 1 ]]; then
    C_RESET=$'\033[0m'; C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'
fi
ok()   { printf '%s[ OK ]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
err()  { printf '%s[FAIL]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
die()  { err "$*"; exit 1; }

usage() {
    cat <<'USAGE'
Arta V2Ray Traffic Gateway uninstaller

Usage: bash uninstall.sh [options]

Options:
  -y, --yes       do not ask for confirmation
      --purge     also delete configuration, backups and logs
  -h, --help      this help
USAGE
    return 0
}

while (("${#}" > 0)); do
    case "${1:-}" in
        -y|--yes) ASSUME_YES=1; shift ;;
        --purge) PURGE_CONFIG=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: ${1:-}" ;;
    esac
done

[[ "${EUID:-$(id -u)}" -eq 0 ]] || die "run the uninstaller as root: sudo bash uninstall.sh"

confirm() {
    local q="$1" def="${2:-n}" a=""
    (( ASSUME_YES )) && return 0
    [[ -t 0 ]] || return 0
    if [[ "$def" == "y" ]]; then
        read -r -p "$q [Y/n]: " a </dev/tty || true
        [[ -z "$a" || "$a" =~ ^[Yy] ]]
    else
        read -r -p "$q [y/N]: " a </dev/tty || true
        [[ "$a" =~ ^[Yy] ]]
    fi
}

printf '\nArta V2Ray Traffic Gateway - uninstall\n'
printf '%s\n' '--------------------------------------'
printf 'This will:\n'
printf '  - stop and remove %s, %s.timer and %s\n' "arta-gateway.service" "arta-gateway-watchdog" "arta-gateway-tunnel.service"
printf '  - remove only arta-gateway routing rules, nftables/iptables objects and sysctls\n'
printf '  - restore the Xray service unit if the classifier drop-in is reverted\n'
printf '  - remove %s and %s\n' "$ARTA_LINK" "$ARTA_ROOT_DIR"
if (( PURGE_CONFIG )); then
    printf '  - DELETE configuration, backups and logs in %s\n' "$ARTA_ETC_DIR"
else
    printf '  - keep configuration and backups in %s\n' "$ARTA_ETC_DIR"
fi
printf 'SSH, the panel service and other firewall rules are not modified.\n\n'

confirm "Continue?" no || { say "aborted"; exit 0; }

# --- load config helpers when available ---------------------------------------
if [[ -f "$ARTA_ROOT_DIR/lib/common.sh" && -f "$ARTA_ROOT_DIR/lib/config.sh" ]]; then
    export ARTA_ROOT="$ARTA_ROOT_DIR"
    export ARTA_ETC="$ARTA_ETC_DIR"
    # shellcheck disable=SC1091
    source "$ARTA_ROOT_DIR/lib/common.sh"
    # shellcheck disable=SC1091
    source "$ARTA_ROOT_DIR/lib/config.sh"
    for m in tunnel firewall_nft firewall_ipt firewall routing safeapply xray; do
        [[ -f "$ARTA_ROOT_DIR/lib/$m.sh" ]] && source "$ARTA_ROOT_DIR/lib/$m.sh"
    done
    arta_config_load 2>/dev/null || true
else
    warn "tool files not found; using conservative fallbacks"
fi

# --- stop and disable units ---------------------------------------------------
if command -v systemctl >/dev/null 2>&1; then
    systemctl stop arta-gateway.service 2>/dev/null || true
    systemctl disable arta-gateway.service 2>/dev/null || true
    systemctl stop arta-gateway-watchdog.timer 2>/dev/null || true
    systemctl disable arta-gateway-watchdog.timer 2>/dev/null || true
    systemctl stop arta-gateway-watchdog.service 2>/dev/null || true
    systemctl stop arta-gateway-tunnel.service 2>/dev/null || true
    systemctl disable arta-gateway-tunnel.service 2>/dev/null || true
    systemctl stop arta-gateway-rollback.timer 2>/dev/null || true
    systemctl stop arta-gateway-rollback.service 2>/dev/null || true
    ok "services stopped"
fi

# --- remove network objects ---------------------------------------------------
if declare -F routing_teardown >/dev/null 2>&1; then
    routing_teardown >/dev/null 2>&1 || true
    ok "policy routing removed"
elif declare -F fw_teardown >/dev/null 2>&1; then
    fw_teardown >/dev/null 2>&1 || true
    ok "firewall objects removed"
else
    if [[ -x "$ARTA_LINK" ]]; then
        "$ARTA_LINK" teardown >/dev/null 2>&1 || true
        ok "teardown invoked"
    fi
fi

# --- restore the classifier drop-in ------------------------------------------
if declare -F xray_revert_classifier >/dev/null 2>&1; then
    if confirm "Remove the Xray/3x-ui classifier drop-in and restart the panel service?" y; then
        xray_revert_classifier >/dev/null 2>&1 && ok "classifier reverted" || warn "classifier revert reported an error"
    fi
fi

# --- tunnel interface and WireGuard config ------------------------------------
TUN_NAME="${TUN_NAME:-}"
[[ -z "$TUN_NAME" && -f "$ARTA_ETC_DIR/tunnel.conf" ]] && TUN_NAME="$(awk -F= '$1=="TUN_NAME" {print $2; exit}' "$ARTA_ETC_DIR/tunnel.conf")"
if [[ -n "$TUN_NAME" ]]; then
    if command -v wg-quick >/dev/null 2>&1 && [[ -f "/etc/wireguard/${TUN_NAME}.conf" ]]; then
        wg-quick down "${TUN_NAME}" >/dev/null 2>&1 || true
    fi
    if ip link show dev "$TUN_NAME" >/dev/null 2>&1; then
        kind="$(ip -d link show dev "$TUN_NAME" 2>/dev/null)"
        case "$kind" in
            *wireguard*|*ipip*|*"gre remote"*|*" gre "*)
                ip link del "$TUN_NAME" >/dev/null 2>&1 || true ;;
            *)
                warn "refusing to delete $TUN_NAME: not a tunnel interface owned by arta-gateway" ;;
        esac
    fi
    ok "tunnel interface removed"
    if [[ -f "/etc/wireguard/${TUN_NAME}.conf" ]] && confirm "Delete /etc/wireguard/${TUN_NAME}.conf (contains the WireGuard key)?" y; then
        rm -f "/etc/wireguard/${TUN_NAME}.conf" 2>/dev/null || true
        ok "WireGuard configuration removed"
    fi
fi

# --- systemd unit files -------------------------------------------------------
for unit in arta-gateway.service arta-gateway-watchdog.service \
            arta-gateway-watchdog.timer arta-gateway-tunnel.service; do
    if [[ -f "/etc/systemd/system/$unit" ]]; then
        rm -f "/etc/systemd/system/$unit" && ok "removed unit $unit"
    fi
done
rm -f /etc/systemd/system/arta-xray.slice 2>/dev/null || true
if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload 2>/dev/null || true
    systemctl reset-failed 2>/dev/null || true
fi

# --- sysctl and helper files --------------------------------------------------
rm -f /etc/sysctl.d/90-arta-gateway.conf 2>/dev/null || true
if declare -F routing_sysctls_restore >/dev/null 2>&1; then
    routing_sysctls_restore >/dev/null 2>&1 || true
fi
rm -f /etc/iproute2/rt_tables.d/90-arta-gateway.conf 2>/dev/null || true

# --- command link and program files -------------------------------------------
[[ -L "$ARTA_LINK" || -f "$ARTA_LINK" ]] && rm -f "$ARTA_LINK" && ok "removed $ARTA_LINK"
if [[ -d "$ARTA_ROOT_DIR" ]]; then
    rm -rf "${ARTA_ROOT_DIR:?}" && ok "removed $ARTA_ROOT_DIR"
fi

# --- configuration ------------------------------------------------------------
if (( PURGE_CONFIG )); then
    if [[ -d "$ARTA_ETC_DIR" ]]; then
        rm -rf "${ARTA_ETC_DIR:?}" && ok "removed $ARTA_ETC_DIR"
    fi
else
    ok "kept configuration and backups in $ARTA_ETC_DIR"
fi

rm -f /var/lib/arta-gateway/runtime/*.state 2>/dev/null || true

printf '\n'
ok "uninstall finished"
printf 'The SSH service, 3x-ui/Xray and all other firewall rules were left untouched.\n'
printf 'If the tunnel interface is still listed, remove it with: ip link del %s\n' "${TUN_NAME:-<name>}"
exit 0
