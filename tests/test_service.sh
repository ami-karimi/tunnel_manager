#!/usr/bin/env bash
# Functional tests for lib/service.sh. Run inside arta-gateway-test:
#   docker run --rm -v "$PWD:/w" -w /w arta-gateway-test bash tests/test_service.sh
set -u

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$REPO/tests/lib/harness.sh"

t_setup_env
trap t_cleanup_env EXIT
export ARTA_TEMPLATES_DIR="$REPO/templates"
t_source_all "$REPO"

# Render into the preview directory instead of /etc/systemd/system.
export HAS_SYSTEMD=0
export ARTA_BIN="/opt/arta-gw/bin/arta-gateway"
export TUNNEL_TYPE="wireguard"
export TUN_NAME="wg-arta"
PREVIEW="$ARTA_STATE/systemd-preview"

# ==============================================================================
t_begin "svc_install_units renders the preview (wireguard)"
# ==============================================================================
svc_install_units
t_assert_eq 0 "$?" "svc_install_units succeeds when HAS_SYSTEMD=0"
for unit in "${ARTA_SYS_UNIT}.service" "${ARTA_WATCHDOG_UNIT}.service" "${ARTA_WATCHDOG_UNIT}.timer"; do
    t_assert_file "$PREVIEW/$unit" "renders $unit into the preview directory"
    t_assert_mode "$PREVIEW/$unit" 644 "$unit has mode 0644"
done
if [[ -e "$PREVIEW/${ARTA_TUNNEL_UNIT}.service" ]]; then
    t_fail "service module does not write the tunnel unit"
else
    t_ok "service module does not write the tunnel unit"
fi

svc_file="$PREVIEW/${ARTA_SYS_UNIT}.service"
svc_content="$(<"$svc_file")"
t_assert_contains "$svc_content" "ExecStart=$ARTA_BIN __apply" "service ExecStart calls __apply"
t_assert_contains "$svc_content" "ExecStop=$ARTA_BIN __teardown" "service ExecStop calls __teardown"
t_assert_contains "$svc_content" "Type=oneshot" "service is Type=oneshot"
t_assert_contains "$svc_content" "RemainAfterExit=yes" "service uses RemainAfterExit=yes"
t_assert_contains "$svc_content" "TimeoutStartSec=120" "service TimeoutStartSec=120"
t_assert_contains "$svc_content" "Wants=network-online.target" "service wants network-online.target"
t_assert_contains "$svc_content" "After=network-online.target wg-quick@wg-arta.service" "service starts after wg-quick for wireguard"
t_assert_contains "$svc_content" "WantedBy=multi-user.target" "service is wanted by multi-user.target"
t_assert_contains "$svc_content" "WorkingDirectory=$ARTA_ROOT" "service @ROOT@ was replaced"
leftover="$(printf '%s\n' "$svc_content" | grep -oE '@[A-Z][A-Z0-9_]*@' | sort -u || true)"
t_assert_eq "" "$leftover" "all placeholders are replaced in the service unit"

svc_install_units
t_assert_eq 0 "$?" "re-rendering the units is idempotent"

# ==============================================================================
t_begin "watchdog service and timer"
# ==============================================================================
wd_content="$(<"$PREVIEW/${ARTA_WATCHDOG_UNIT}.service")"
t_assert_contains "$wd_content" "ExecStart=$ARTA_BIN __watchdog" "watchdog ExecStart calls __watchdog"
t_assert_contains "$wd_content" "Type=oneshot" "watchdog service is Type=oneshot"
if printf '%s\n' "$wd_content" | grep -q '^\[Install\]'; then
    t_fail "watchdog service has no [Install] section"
else
    t_ok "watchdog service has no [Install] section"
fi

timer_content="$(<"$PREVIEW/${ARTA_WATCHDOG_UNIT}.timer")"
t_assert_contains "$timer_content" "OnBootSec=30s" "timer OnBootSec=30s"
t_assert_contains "$timer_content" "OnUnitActiveSec=30s" "timer OnUnitActiveSec=30s"
t_assert_contains "$timer_content" "Unit=${ARTA_WATCHDOG_UNIT}.service" "timer points at the watchdog service"
t_assert_contains "$timer_content" "WantedBy=timers.target" "timer is wanted by timers.target"

# ==============================================================================
t_begin "svc_status (wireguard, no systemd)"
# ==============================================================================
status_out="$(svc_status)"
status_rc=$?
t_assert_eq 0 "$status_rc" "svc_status degrades gracefully without systemd"
t_assert_contains "$status_out" "unit: ${ARTA_SYS_UNIT}.service" "svc_status shows the unit"
t_assert_contains "$status_out" "systemd: unavailable" "svc_status reports missing systemd"
t_assert_contains "$status_out" "enabled at boot: unavailable" "svc_status reports enabled-at-boot state"
t_assert_contains "$status_out" "last exit code: n/a" "svc_status reports the exit code field"
t_assert_contains "$status_out" "wg-quick unit: wg-quick@wg-arta.service" "svc_status shows the wg-quick unit"

# ==============================================================================
t_begin "svc_logs falls back to ARTA_LOG"
# ==============================================================================
printf 'alpha\nbeta\ngamma\n' > "$ARTA_LOG"
logs_out="$(svc_logs 2)"
t_assert_eq 0 "$?" "svc_logs succeeds without systemd"
t_assert_contains "$logs_out" "beta" "svc_logs shows recent log lines"
t_assert_contains "$logs_out" "gamma" "svc_logs shows the newest log line"
if printf '%s\n' "$logs_out" | grep -qx 'alpha'; then
    t_fail "svc_logs honours the requested line count"
else
    t_ok "svc_logs honours the requested line count"
fi

# ==============================================================================
t_begin "gre/ipip ordering"
# ==============================================================================
arta_config_set TUNNEL_TYPE gre
t_assert_eq 0 "$?" "persist TUNNEL_TYPE=gre"
arta_config_set TUN_NAME gre-arta
t_assert_eq 0 "$?" "persist TUN_NAME=gre-arta"
svc_install_units
t_assert_eq 0 "$?" "render units for gre"
gre_content="$(<"$svc_file")"
t_assert_contains "$gre_content" "After=${ARTA_TUNNEL_UNIT}.service" "gre service starts after the tunnel unit"
if printf '%s\n' "$gre_content" | grep -q 'wg-quick'; then
    t_fail "gre unit does not reference wg-quick"
else
    t_ok "gre unit does not reference wg-quick"
fi
status_out="$(svc_status)"
t_assert_contains "$status_out" "tunnel unit: ${ARTA_TUNNEL_UNIT}.service" "svc_status shows the tunnel unit for gre"

# ==============================================================================
t_begin "svc_remove_units only removes our units"
# ==============================================================================
printf '[Unit]\nDescription=Foreign unit\n' > "$PREVIEW/foreign.service"
printf '[Unit]\nDescription=Tunnel unit owned by tunnel.sh\n' > "$PREVIEW/${ARTA_TUNNEL_UNIT}.service"
svc_remove_units
t_assert_eq 0 "$?" "svc_remove_units succeeds"
for unit in "${ARTA_SYS_UNIT}.service" "${ARTA_WATCHDOG_UNIT}.service" "${ARTA_WATCHDOG_UNIT}.timer"; do
    if [[ -e "$PREVIEW/$unit" ]]; then
        t_fail "removes our unit $unit"
    else
        t_ok "removes our unit $unit"
    fi
done
t_assert_file "$PREVIEW/foreign.service" "foreign unit is untouched"
t_assert_file "$PREVIEW/${ARTA_TUNNEL_UNIT}.service" "tunnel unit is untouched"

# ==============================================================================
t_begin "lifecycle actions degrade gracefully without systemd"
# ==============================================================================
t_assert_fail "svc_start fails gracefully" svc_start
t_assert_fail "svc_stop fails gracefully" svc_stop
t_assert_fail "svc_restart fails gracefully" svc_restart
t_assert_fail "svc_enable fails gracefully" svc_enable
t_assert_fail "svc_disable fails gracefully" svc_disable
rm -f "$ARTA_LOG"
if arta_has_systemd; then
    t_skip "svc_logs error path (journald is running)"
else
    t_assert_fail "svc_logs fails when there is no journal and no log file" svc_logs 5
fi

# ==============================================================================
t_begin "svc_apply_runtime"
# ==============================================================================
# Remove whatever the full module set defined so the missing-module path is tested.
unset -f routing_apply routing_up firewall_apply fw_apply firewall_up 2>/dev/null || true
svc_apply_runtime
t_assert_eq 0 "$?" "svc_apply_runtime is safe when modules are missing"

ROUTING_CALLED=0
FIREWALL_CALLED=0
routing_apply() { ROUTING_CALLED=1; return 0; }
firewall_apply() { FIREWALL_CALLED=1; return 0; }
svc_apply_runtime
t_assert_eq 0 "$?" "svc_apply_runtime succeeds with modules present"
t_assert_eq 1 "${ROUTING_CALLED:-0}" "routing_apply entrypoint is called"
t_assert_eq 1 "${FIREWALL_CALLED:-0}" "firewall_apply entrypoint is called"

routing_apply() { return 1; }
t_assert_fail "svc_apply_runtime propagates routing failures" svc_apply_runtime
unset -f routing_apply firewall_apply

# ==============================================================================
t_begin "summary"
# ==============================================================================
if t_report; then exit 0; else exit 1; fi
