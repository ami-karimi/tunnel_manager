#!/usr/bin/env bash
# ==============================================================================
# Functional tests for lib/diagnostics.sh (+ smoke checks for lib/monitor.sh)
#
# The suite runs unprivileged inside the test image: every diagnostic must
# return on its own (bounded probes), report the missing tunnel instead of
# hanging, and diag_all must produce a real summary and a status.
#
# Run: docker run --rm -v "$PWD/arta-gateway:/w" -w /w arta-gateway-test \
#        bash tests/test_diagnostics.sh
# ==============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck disable=SC1090,SC1091
source "${SCRIPT_DIR}/lib/harness.sh"

t_setup_env
# shellcheck disable=SC1090,SC1091
t_source_all "$REPO_DIR" >/dev/null 2>&1

# Deterministic, fast and offline-safe: no tunnel, one-second probes.
TUN_NAME="arta-nosuchif"
ARTA_DIAG_TIMEOUT=1
ARTA_DIAG_CURL_TIMEOUT=2
export TUN_NAME ARTA_DIAG_TIMEOUT ARTA_DIAG_CURL_TIMEOUT

# Run one diagnostic function in a child shell under a hard timeout. The child
# sources the library itself, so a hang would be killed by `timeout`.
run_check() {
    local secs="$1" fn="$2" out rc
    shift 2
    out="$(timeout --kill-after=2 "$secs" bash -c '
        source "$0/tests/lib/harness.sh" || exit 90
        t_source_all "$0" >/dev/null 2>&1 || exit 90
        fn="$1"; shift
        "$fn" "$@" 2>&1
    ' "$REPO_DIR" "$fn" "$@" 2>&1)"
    rc=$?
    printf '%s' "$out"
    return "$rc"
}

# ------------------------------------------------------------------------------
t_begin "diagnostics: interfaces"

out="$(run_check 20 diag_interfaces)"; rc=$?
t_assert_eq "0" "$rc" "diag_interfaces exits 0"
t_assert_contains "$out" "IFACE" "interface table header printed"
t_assert_contains "$out" "Interfaces listed:" "interface count reported"
t_assert_contains "$out" "lo" "loopback interface listed"

# ------------------------------------------------------------------------------
t_begin "diagnostics: routing"

out="$(run_check 20 diag_routing)"; rc=$?
t_assert_eq "0" "$rc" "diag_routing exits 0 when policy routing is disabled"
t_assert_contains "$out" "Default route (IPv4):" "main default route reported"
t_assert_contains "$out" "Policy routing enabled:" "routing flag reported"
t_assert_contains "$out" "Routes in table" "policy table inspected"

# ------------------------------------------------------------------------------
t_begin "diagnostics: firewall"

out="$(run_check 20 diag_firewall)"; rc=$?
t_assert_ne "124" "$rc" "diag_firewall returns without hanging"
t_assert_contains "$out" "Firewall:" "firewall state header printed"
t_assert_contains "$out" "detected=" "detected backend reported"
if (( rc == 0 )); then
    t_ok "firewall objects present"
else
    t_skip "no arta-gateway firewall objects applied in this container"
fi

# ------------------------------------------------------------------------------
t_begin "diagnostics: missing tunnel is handled"

for fn in diag_ping_tunnel diag_mtu diag_loss diag_traceroute diag_via_tunnel; do
    out="$(run_check 12 "$fn")"; rc=$?
    t_assert_ne "124" "$rc" "$fn did not time out with an absent tunnel"
    t_assert_ne "0" "$rc" "$fn reports failure with an absent tunnel"
    t_assert_contains "$out" "down or absent" "$fn explains the absent tunnel"
done

# ------------------------------------------------------------------------------
t_begin "diagnostics: DNS"

out="$(run_check 20 diag_dns)"; rc=$?
t_assert_ne "124" "$rc" "diag_dns returns without hanging"
t_assert_contains "$out" "Resolver comparison for" "DNS comparison header printed"
if (( rc == 0 )); then
    t_assert_contains "$out" "dig @" "dig comparison executed when the resolver works"
else
    t_skip "no DNS resolution available in this container"
fi

# ------------------------------------------------------------------------------
t_begin "diagnostics: main-table egress"

out="$(run_check 25 diag_via_main)"; rc=$?
t_assert_ne "124" "$rc" "diag_via_main returns without hanging"
t_assert_contains "$out" "main" "main-table egress described"
if (( rc == 0 )); then
    t_assert_contains "$out" "Observed public IP via main table:" "observed public IP reported"
else
    t_skip "no outbound Internet access in this container"
fi

# ------------------------------------------------------------------------------
t_begin "diagnostics: diag_all summary"

out="$(run_check 120 diag_all)"; rc=$?
t_assert_ne "124" "$rc" "diag_all returns without hanging"
t_assert_eq "1" "$rc" "diag_all reports failure when the tunnel is absent"
t_assert_contains "$out" "SUMMARY" "diag_all prints a summary block"
t_assert_contains "$out" "Checks:" "diag_all prints pass/fail counters"
t_assert_contains "$out" "FAIL ping_tunnel" "critical tunnel failure listed"
t_assert_contains "$out" "PASS interfaces" "passing check listed"

# ------------------------------------------------------------------------------
t_begin "diagnostics: menu is non-blocking when non-interactive"

out="$(run_check 10 diag_menu)"; rc=$?
t_assert_ne "124" "$rc" "diag_menu returns immediately without a tty"
t_assert_eq "1" "$rc" "diag_menu refuses to run without a tty"

# ------------------------------------------------------------------------------
t_begin "monitor: snapshot keys and values"

snap="$(mon_snapshot)"; rc=$?
t_assert_eq "0" "$rc" "mon_snapshot exits 0 without a tunnel"
for key in tunnel_state tunnel_ip mtu rx_bytes tx_bytes rx_packets tx_packets \
           wg_handshake_age wg_rx wg_tx routing_enabled rule_count \
           mark_rule_present table_route_present xray_active xray_uid \
           panel_active firewall_backend own_rule_count generated_at; do
    t_assert_contains "$snap" "$key=" "snapshot contains $key"
done
t_assert_contains "$snap" "tunnel_state=down" "absent tunnel reported as down"
generated="$(printf '%s\n' "$snap" | sed -n 's/^generated_at=//p')"
t_assert_ne "" "$generated" "generated_at is populated"

# ------------------------------------------------------------------------------
t_begin "monitor: dashboard and JSON"

out="$(ARTA_NONINTERACTIVE=1 mon_dashboard)"; rc=$?
t_assert_eq "0" "$rc" "mon_dashboard renders one screen without a tty"
t_assert_contains "$out" "Arta V2Ray Traffic Gateway - monitor" "dashboard title printed"
t_assert_contains "$out" "Tunnel" "dashboard shows the tunnel state"
t_assert_contains "$out" "Snapshot (non-interactive)." "dashboard does not claim a refresh loop in a pipe"

json="$(mon_json)"
printf '%s' "$json" >"${T_TMP}/monitor.json"
if arta_cmd_exists jq; then
    t_assert_ok "mon_json emits valid JSON" jq -e . "${T_TMP}/monitor.json"
    t_assert_eq "down" "$(jq -r .tunnel_state "${T_TMP}/monitor.json")" "JSON tunnel_state matches the snapshot"
    t_assert_eq "20" "$(jq 'keys | length' "${T_TMP}/monitor.json")" "JSON carries all snapshot keys"
    t_assert_eq "number" "$(jq -r '.mtu | type' "${T_TMP}/monitor.json")" "JSON numeric fields stay numbers"
else
    t_skip "jq not available; JSON validity not checked"
fi

# ------------------------------------------------------------------------------
t_begin "monitor: traffic sampler"

out="$(mon_traffic 1 1)"; rc=$?
t_assert_eq "1" "$rc" "mon_traffic fails cleanly when the tunnel is absent"
t_assert_contains "$out" "down" "mon_traffic reports the absent tunnel"

out="$(TUN_NAME=lo mon_traffic 1 1)"; rc=$?
t_assert_eq "0" "$rc" "mon_traffic samples an existing interface"
t_assert_contains "$out" "Traffic on lo" "mon_traffic names the sampled interface"
t_assert_contains "$out" "Mbps" "mon_traffic prints Mbps rates"

# ------------------------------------------------------------------------------
T_NAME="diagnostics+monitor (all)"
t_cleanup_env
t_report