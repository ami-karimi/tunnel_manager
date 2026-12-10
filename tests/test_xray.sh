#!/usr/bin/env bash
# ==============================================================================
# Tests for lib/xray.sh - fake install, no real systemd, no user-facing fakes.
#   docker run --rm -v "$PWD":/w -w /w arta-gateway-test bash tests/test_xray.sh
# ==============================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$HERE/lib/harness.sh"

t_setup_env
# shellcheck source=/dev/null
t_source_all "$ROOT"

export ARTA_QUIET=1
export XRAY_DOCKER=0

T_OUT="$T_TMP/command.out"

_conf_value() {
    local key="$1" file="${2:-$ARTA_ETC/config.conf}"
    [[ -r "$file" ]] || { printf ''; return 0; }
    grep -E "^[[:space:]]*${key}=" "$file" 2>/dev/null | tail -n 1 | cut -d= -f2-
}

_make_fake_install() {
    local fake="$T_TMP/fake"
    mkdir -p "$fake/usr/local/x-ui/bin" "$fake/etc/x-ui" "$fake/systemd"
    printf '#!/bin/sh\nexit 0\n' > "$fake/usr/local/x-ui/x-ui"
    chmod +x "$fake/usr/local/x-ui/x-ui"
    printf '#!/bin/sh\nexit 0\n' > "$fake/usr/local/x-ui/bin/xray-linux-amd64"
    chmod +x "$fake/usr/local/x-ui/bin/xray-linux-amd64"
    printf '[Service]\nExecStart=%s/usr/local/x-ui/x-ui run\nUser=root\n' "$fake" > "$fake/systemd/x-ui.service"
    printf '{"api":{"tag":"api"},"inbounds":[{"tag":"api","listen":"127.0.0.1","port":62789,"protocol":"dokodemo-door"}]}' > "$fake/usr/local/x-ui/bin/config.json"
    printf '%s' "$fake"
}

t_begin 'xray_detect: absent installation'
mkdir -p "$T_TMP/none-root" "$T_TMP/none-units"
export XRAY_SEARCH_ROOTS="$T_TMP/none-root"
export XRAY_UNIT_DIRS="$T_TMP/none-units"
xray_detect >/dev/null 2>&1; rc=$?
t_assert_eq 1 "$rc" 'xray_detect returns 1 when Xray is absent'
t_assert_eq 'unknown' "$XRAY_KIND" 'XRAY_KIND is unknown when absent'
t_assert_ne '' "${ARTA_LAST_ERROR:-}" 'ARTA_LAST_ERROR explains the failure'
out="$(xray_summary)"; rc=$?
t_assert_eq 0 "$rc" 'xray_summary succeeds without Xray'
t_assert_contains "$out" 'Xray was not found' 'summary clearly says Xray was not found'
t_assert_contains "$out" 'provide one of the following' 'summary tells the operator what to provide'
t_assert_contains "$out" 'xray-mark' 'summary mentions the container alternative'
t_assert_fail 'xray_uid fails without a process' xray_uid
t_assert_eq '' "$(_conf_value XRAY_KIND)" 'nothing is persisted when Xray is absent'
out="$(xray_classifier_state)"
t_assert_contains "$out" 'missing|' 'classifier state reports missing'

t_begin 'xray_detect: docker container'
mkdir -p "$T_TMP/fakebin"
printf '#!/bin/sh\ncase "$1" in ps) printf "abc123|ghcr.io/mhsanaei/3x-ui:latest|x-ui\\n" ;; *) exit 1 ;; esac\n' > "$T_TMP/fakebin/docker"
chmod +x "$T_TMP/fakebin/docker"
PATH="$T_TMP/fakebin:$PATH" XRAY_DOCKER=1 XRAY_SEARCH_ROOTS="$T_TMP/none-root" XRAY_UNIT_DIRS="$T_TMP/none-units" xray_detect >/dev/null 2>&1; rc=$?
t_assert_eq 0 "$rc" 'xray_detect detects a docker-only install'
t_assert_eq 'docker' "$XRAY_KIND" 'XRAY_KIND is docker'
out="$(xray_summary)"
t_assert_contains "$out" 'Docker installs cannot use uid/cgroup classification' 'summary explains the docker limitation'

t_begin 'xray_detect: fake 3x-ui style install'
FAKE="$(_make_fake_install)"
export XRAY_SEARCH_ROOTS="$FAKE/usr/local/x-ui $FAKE/etc/x-ui"
export XRAY_UNIT_DIRS="$FAKE/systemd"
export XRAY_DOCKER=0
xray_detect >/dev/null 2>&1; rc=$?
t_assert_eq 0 "$rc" 'xray_detect returns 0 for the fake install'
t_assert_eq 'x-ui' "$XRAY_KIND" 'installation kind is x-ui'
t_assert_eq 'x-ui.service' "$XRAY_SERVICE" 'service is resolved from the unit file'
t_assert_eq 'x-ui.service' "$XRAY_PANEL_SERVICE" 'panel service is resolved'
t_assert_contains "${XRAY_BIN:-}" 'xray-linux-amd64' 'the real xray binary is found next to the panel'
t_assert_contains "${XRAY_PANEL_BIN:-}" '/usr/local/x-ui/x-ui' 'the panel binary is resolved from ExecStart'
t_assert_eq '0' "$XRAY_UID" 'uid is resolved from the running user/unit owner'
t_assert_eq 'root' "$XRAY_USER" 'user name is resolved'
t_assert_eq '62789' "$PANEL_API_PORT" 'xray API port is read from the config JSON'
t_assert_eq 'x-ui' "$(_conf_value XRAY_KIND)" 'XRAY_KIND persisted'
t_assert_eq "$XRAY_BIN" "$(_conf_value XRAY_BIN)" 'XRAY_BIN persisted'
t_assert_eq 'x-ui.service' "$(_conf_value XRAY_SERVICE)" 'XRAY_SERVICE persisted'
t_assert_eq 'x-ui.service' "$(_conf_value PANEL_SERVICE)" 'PANEL_SERVICE persisted'
t_assert_eq '0' "$(_conf_value XRAY_UID)" 'XRAY_UID persisted'
t_assert_eq '62789' "$(_conf_value PANEL_API_PORT)" 'PANEL_API_PORT persisted'
t_assert_ok 'the persisted Xray configuration passes validation' arta_config_validate
out="$(xray_summary)"
t_assert_match "$out" 'Status[[:space:]]+found' 'summary reports the install as found'
t_assert_contains "$out" 'Panel API port' 'summary shows the API port'
t_assert_contains "$out" '62789' 'summary contains the API port value'
bin1="$XRAY_BIN"
xray_detect >/dev/null 2>&1
t_assert_eq "$bin1" "$XRAY_BIN" 'xray_detect is idempotent'

t_begin 'discovery helpers'
t_assert_eq '/usr/local/bin/xray' "$(xray_parse_execstart '{ path=/usr/local/bin/xray ; argv[]=/usr/local/bin/xray run ; ignore_errors=no }')" 'parse systemctl ExecStart format'
t_assert_eq '/usr/bin/xray' "$(xray_parse_execstart '/usr/bin/xray -config /etc/xray/config.json')" 'parse unit file ExecStart line'
t_assert_fail 'relative ExecStart paths are rejected' xray_parse_execstart 'relative/xray'
out="$(xray_find_binaries)"
t_assert_contains "$out" 'xray-linux-amd64' 'xray_find_binaries finds the fake binary'
out="$(xray_find_panel_binaries)"
t_assert_contains "$out" '/usr/local/x-ui/x-ui' 'xray_find_panel_binaries finds the fake panel'

t_begin 'xray_mark_snippet'
out="$(xray_mark_snippet)"
t_assert_contains "$out" '"streamSettings"' 'snippet contains streamSettings'
t_assert_contains "$out" '"sockopt"' 'snippet contains sockopt'
t_assert_contains "$out" '"mark": 6699' 'snippet uses the decimal fwmark'
out="$(xray_mark_snippet --json)"
t_assert_contains "$out" '"streamSettings"' 'json fragment starts with the streamSettings key'
if arta_cmd_exists jq; then
    if printf '{%s}' "$out" | jq -e . >/dev/null 2>&1; then
        t_ok 'json fragment is valid JSON'
    else
        t_fail 'json fragment is valid JSON'
    fi
else
    t_skip 'jq not installed; JSON validation skipped'
fi
out="$(FW_MARK=0x2b xray_mark_snippet --json 2>/dev/null)"
t_assert_contains "$out" '"mark": 43' 'hex fwmark is converted to decimal'
FW_MARK=notamark xray_mark_snippet >/dev/null 2>&1; rc=$?
t_assert_ne 0 "$rc" 'invalid fwmark is rejected'

t_begin 'xray_classifier_state'
out="$(CLASSIFIER=none xray_classifier_state)"; rc=$?
t_assert_eq 0 "$rc" 'none classifier is ready'
t_assert_contains "$out" 'ready|' 'none classifier prints ready'
out="$(CLASSIFIER=cgroup xray_classifier_state)"; rc=$?
t_assert_eq 1 "$rc" 'cgroup classifier is missing without systemd'
t_assert_contains "$out" 'missing|' 'cgroup state prints missing'
out="$(CLASSIFIER=xray-mark xray_classifier_state)"; rc=$?
t_assert_eq 1 "$rc" 'mark classifier is missing without a running process'

t_begin 'xray_prepare_classifier'
ARTA_QUIET=0 CLASSIFIER=cgroup xray_prepare_classifier > "$T_OUT" 2>&1; rc=$?
out="$(cat "$T_OUT")"
t_assert_eq 1 "$rc" 'cgroup preparation fails without systemd'
t_assert_contains "$out" 'systemd' 'cgroup failure explains the systemd requirement'
t_assert_fail 'no slice file is created on failure' test -e /etc/systemd/system/arta-xray.slice
ARTA_QUIET=0 CLASSIFIER=uid xray_prepare_classifier > "$T_OUT" 2>&1; rc=$?
out="$(cat "$T_OUT")"
t_assert_eq 1 "$rc" 'uid preparation fails without systemd'
t_assert_contains "$out" 'systemd' 'uid failure explains the systemd requirement'
t_assert_fail 'failed preparation records no manifest' test -e "$ARTA_STATE/applied/xray-classifier.conf"
out="$(CLASSIFIER=xray-mark xray_prepare_classifier 2>&1)"; rc=$?
t_assert_eq 0 "$rc" 'xray-mark preparation needs no system change'
t_assert_contains "$out" '"mark": 6699' 'xray-mark preparation prints the snippet'
CLASSIFIER=auto xray_prepare_classifier > "$T_OUT" 2>&1; rc=$?
t_assert_eq 0 "$rc" 'auto preparation succeeds in a container' 
t_assert_eq 'xray-mark' "$(_conf_value CLASSIFIER "$ARTA_ETC/routing.conf")" 'auto resolves to a concrete classifier' 
arta_config_set CLASSIFIER cgroup >/dev/null 2>&1

t_begin 'running process, health and listeners'
bash -c 'exec -a "$1" sleep 10' _ "$FAKE/usr/local/x-ui/bin/xray-linux-amd64" &
FAKE_PID=$!
sleep 0.4
uid="$(xray_uid)"; rc=$?
t_assert_eq 0 "$rc" 'xray_uid finds the running process'
t_assert_eq "$(id -u)" "$uid" 'xray_uid returns the process uid'
saved_panel="$XRAY_PANEL_SERVICE"
saved_service="$XRAY_SERVICE"
XRAY_PANEL_SERVICE=''
XRAY_SERVICE=''
ARTA_QUIET=0 xray_health > "$T_OUT" 2>&1; rc=$?
out="$(cat "$T_OUT")"
t_assert_eq 0 "$rc" 'xray_health succeeds when only Xray runs'
t_assert_contains "$out" 'xray: running' 'health reports the running Xray process'
XRAY_PANEL_SERVICE="$saved_panel"
XRAY_SERVICE="$saved_service"
ARTA_QUIET=0 xray_health > "$T_OUT" 2>&1; rc=$?
t_assert_eq 1 "$rc" 'xray_health fails when the panel service is down'
ARTA_QUIET=0 xray_restart >/dev/null 2>&1; rc=$?
t_assert_ne 0 "$rc" 'xray_restart fails without systemd'
ARTA_QUIET=0 xray_listeners > "$T_OUT" 2>&1; rc=$?
t_assert_eq 1 "$rc" 'xray_listeners fails when the process has no sockets'
t_assert_contains "$(cat "$T_OUT")" 'listening sockets' 'xray_listeners explains the empty result'

t_begin 'xray_verify_mark'
ARTA_QUIET=0 xray_verify_mark > "$T_OUT" 2>&1; rc=$?
t_assert_ne 0 "$rc" 'verify fails or cannot verify without marked traffic'
t_assert_contains "$(cat "$T_OUT")" 'mark' 'verify explains the missing mark'
if nft list ruleset >/dev/null 2>&1 && ! nft list table inet "${ARTA_NFT_TABLE:-arta_gw}" >/dev/null 2>&1; then
    nft add table inet "${ARTA_NFT_TABLE:-arta_gw}" 2>/dev/null || true
    nft add chain inet "${ARTA_NFT_TABLE:-arta_gw}" out_mark '{ type filter hook output priority 0; policy accept; }' 2>/dev/null || true
    nft add rule inet "${ARTA_NFT_TABLE:-arta_gw}" out_mark meta mark set 0x1a2b counter 2>/dev/null || true
    ping -c 3 127.0.0.1 >/dev/null 2>&1 || true
    ARTA_QUIET=0 xray_verify_mark > "$T_OUT" 2>&1; rc=$?
    out="$(cat "$T_OUT")"
    t_assert_eq 0 "$rc" 'verify sees positive nft counters'
    t_assert_contains "$out" 'nft counters' 'verify names the nft counter evidence'
    nft delete table inet "${ARTA_NFT_TABLE:-arta_gw}" 2>/dev/null || true
else
    t_skip 'positive nft counter check needs CAP_NET_ADMIN'
fi
kill "$FAKE_PID" 2>/dev/null || true
wait "$FAKE_PID" 2>/dev/null || true

t_begin 'xray_revert_classifier: cgroup'
mkdir -p "$ARTA_STATE/applied" "$T_TMP/revert/unit.service.d"
dropin="$T_TMP/revert/unit.service.d/50-arta-cgroup.conf"
slice_file="$T_TMP/revert/arta-test.slice"
printf '[Service]\nSlice=arta-test.slice\n' > "$dropin"
printf '[Unit]\nDescription=test\n\n[Slice]\n' > "$slice_file"
manifest="$ARTA_STATE/applied/xray-classifier.conf"
{
    printf 'CLASSIFIER=cgroup\n'
    printf 'UNIT=\n'
    printf 'DROPIN=%s\n' "$dropin"
    printf 'SLICE=arta-test.slice\n'
    printf 'SLICE_FILE=%s\n' "$slice_file"
    printf 'CREATED_SLICE=1\n'
    printf 'CREATED_DROPIN=1\n'
} > "$manifest"
ARTA_QUIET=0 xray_revert_classifier > "$T_OUT" 2>&1; rc=$?
t_assert_eq 0 "$rc" 'cgroup revert succeeds'
t_assert_fail 'revert removes the cgroup drop-in' test -f "$dropin"
t_assert_fail 'revert removes the slice file it created' test -f "$slice_file"
t_assert_fail 'revert removes the manifest' test -f "$manifest"
ARTA_QUIET=0 xray_revert_classifier > "$T_OUT" 2>&1; rc=$?
t_assert_eq 0 "$rc" 'revert is idempotent when nothing is recorded'

t_begin 'xray_revert_classifier: uid ownership'
if [[ "$(id -u)" == '0' ]]; then
    owned="$T_TMP/owned.txt"
    printf 'payload\n' > "$owned"
    chown 0:0 "$owned"
    mkdir -p "$T_TMP/revert"
    uid_dropin="$T_TMP/revert/unit.service.d/50-arta-uid.conf"
    mkdir -p "$(dirname "$uid_dropin")"
    printf '[Service]\nUser=arta-xray\n' > "$uid_dropin"
    owner_map="$ARTA_STATE/applied/xray-owner.map"
    printf '%s|0:0\n' "$owned" > "$owner_map"
    chown 12345:12345 "$owned"
    {
        printf 'CLASSIFIER=uid\n'
        printf 'UNIT=\n'
        printf 'DROPIN=%s\n' "$uid_dropin"
        printf 'OWNER_MAP=%s\n' "$owner_map"
        printf 'USER=arta-xray\n'
        printf 'GROUP=arta-xray\n'
        printf 'UID=12345\n'
    } > "$manifest"
    ARTA_QUIET=0 xray_revert_classifier > "$T_OUT" 2>&1; rc=$?
    t_assert_eq 0 "$rc" 'uid revert succeeds'
    t_assert_eq '0' "$(stat -c '%u' "$owned")" 'uid revert restores the recorded owner'
    t_assert_fail 'uid revert removes the uid drop-in' test -f "$uid_dropin"
    t_assert_fail 'uid revert removes the ownership map' test -f "$owner_map"
else
    t_skip 'ownership restore needs root'
fi

t_cleanup_env
t_report
