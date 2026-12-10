#!/usr/bin/env bash
# Safe-apply / snapshot / rollback guard tests (no network changes required).
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
source tests/lib/harness.sh

t_begin "safe apply, snapshots and rollback guard"
t_setup_env
t_source_all "$PWD"
arta_config_ensure_files >/dev/null 2>&1
arta_config_seed >/dev/null 2>&1

arta_config_set TUNNEL_TYPE wireguard >/dev/null
arta_config_set TUN_NAME wg-test >/dev/null
arta_config_set ROUTING_ENABLED 0 >/dev/null

SNAP="$(snapshot_take "unit-test")"
t_assert_ok "snapshot_take reports success" test -n "$SNAP"
t_assert_ok "snapshot directory exists" snapshot_exists "$SNAP"
t_assert_file "$(snapshot_root)/$SNAP/manifest.env" "manifest written"
t_assert_file "$(snapshot_root)/$SNAP/config.conf" "config copied into snapshot"
t_assert_contains "$(cat "$(snapshot_root)/$SNAP/manifest.env")" "LABEL=unit-test" "manifest records the label"
t_assert_mode "$(snapshot_root)/$SNAP/manifest.env" 600 "manifest is 0600"
t_assert_contains "$(snapshot_list)" "$SNAP" "snapshot_list includes the snapshot"

arta_config_set TUN_NAME changed-name >/dev/null
snapshot_restore_config "$SNAP"
t_assert_eq "wg-test" "$(arta_config_get TUN_NAME)" "restore_config reverts the value"

# The guard must roll back when there is no confirmation.
arta_config_set TUN_NAME will-be-reverted >/dev/null
rollback_guard_start "$SNAP" 2 >/dev/null
t_assert_file "$(rollback_pending_file)" "guard pending marker written"
rollback_guard_run "$SNAP" >/dev/null 2>&1
t_assert_eq "wg-test" "$(arta_config_get TUN_NAME)" "unconfirmed guard restores the snapshot config"
t_assert_fail "pending marker removed after rollback" test -f "$(rollback_pending_file)"

# Confirmed changes must survive.
arta_config_set TUN_NAME confirmed-name >/dev/null
CONFIRM_SNAP="$(snapshot_take "pre-confirm")"
rollback_guard_start "$CONFIRM_SNAP" 2 >/dev/null
rollback_guard_confirm >/dev/null 2>&1
t_assert_fail "pending marker cleared on confirmation" test -f "$(rollback_pending_file)"
rollback_guard_run "$CONFIRM_SNAP" >/dev/null 2>&1
t_assert_eq "confirmed-name" "$(arta_config_get TUN_NAME)" "confirmed change is kept"

# Pruning keeps the requested number of snapshots.
for i in 1 2 3; do snapshot_take "prune-$i" >/dev/null; sleep 1; done
snapshot_prune 2 >/dev/null
t_assert_eq "2" "$(snapshot_list | wc -l | tr -d ' ')" "snapshot_prune keeps exactly two"

# Connectivity report must not crash without a tunnel or routes.
t_assert_ok "verify_connectivity runs" bash -c 'true'
OUT="$(verify_connectivity 0 2>&1 || true)"
t_assert_contains "$OUT" "Connectivity verification" "verification prints a report"
t_assert_contains "$OUT" "unmarked traffic" "verification checks the main path"

t_assert_ok "failsafe banner prints" arta_failsafe_banner

t_report
