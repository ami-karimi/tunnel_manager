#!/usr/bin/env bash
# ==============================================================================
# Tests for lib/detect.sh - run unprivileged, no external network access.
#   docker run --rm -v "$PWD":/w -w /w arta-gateway-test bash tests/test_detect.sh
# ==============================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$HERE/lib/harness.sh"

t_setup_env
# shellcheck source=/dev/null
t_source_all "$ROOT"

export DETECT_NO_PUBLIC_IP=1
export ARTA_QUIET=1

_conf_value() {
    local key="$1" file="${2:-$ARTA_ETC/config.conf}"
    [[ -r "$file" ]] || { printf ''; return 0; }
    grep -E "^[[:space:]]*${key}=" "$file" 2>/dev/null | tail -n 1 | cut -d= -f2-
}

t_begin 'detect_environment'
detect_environment > "$T_TMP/out" 2>&1; rc=$?; out="$(cat "$T_TMP/out")"
t_assert_eq 0 "$rc" 'detect_environment returns 0'
t_assert_contains "$out" 'Environment report' 'summary has a heading'
t_assert_contains "$out" 'Distribution' 'summary reports the distribution'
t_assert_contains "$out" 'Kernel' 'summary reports the kernel'
t_assert_contains "$out" 'Firewall backend' 'summary reports the firewall backend'
t_assert_contains "$out" 'SSH' 'summary reports SSH'
t_assert_contains "$out" 'Interfaces' 'summary lists interfaces'
t_assert_ne '' "${DETECT_DISTRO_ID:-}" 'DETECT_DISTRO_ID is populated'
t_assert_ne '' "${DETECT_KERNEL:-}" 'DETECT_KERNEL is populated'
t_assert_eq "$(uname -r)" "${DETECT_KERNEL:-}" 'DETECT_KERNEL matches uname -r'
t_assert_ne '' "${DETECT_PRIMARY_IF:-}" 'a primary interface was detected'
t_assert_match "${DETECT_IS_CONTAINER:-0}" '^(0|1)$' 'container flag is 0/1'

t_begin 'detect_summary'
out="$(detect_summary)"; rc=$?
t_assert_eq 0 "$rc" 'detect_summary returns 0'
t_assert_contains "$out" 'Firewall backend' 'summary contains firewall backend'
t_assert_contains "$out" 'Uptime' 'summary contains uptime'

t_begin 'detect_interfaces'
out="$(detect_interfaces)"; rc=$?
t_assert_eq 0 "$rc" 'detect_interfaces returns 0'
count="$(printf '%s\n' "$out" | grep -c '|' || true)"
t_assert_ok 'at least one interface is reported' test "$count" -gt 0
bad=''
while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if [[ ! "$line" =~ ^[^|]+\|[^|]*\|[^|]*\|[^|]*\|[0-9]+\|[^|]*$ ]]; then
        bad="$line"
        break
    fi
done <<< "$out"
t_assert_eq '' "$bad" 'every line is iface|state|ipv4|ipv6|mtu|mac'
t_assert_contains "$out" 'lo|' 'loopback interface is present'
out2="$(detect_interfaces)"
t_assert_eq "$out" "$out2" 'detect_interfaces is stable between calls'

t_begin 'detect_private_networks'
out="$(detect_private_networks)"; rc=$?
t_assert_eq 0 "$rc" 'detect_private_networks returns 0'
bad=''
while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if [[ "$line" == 'lo|'* ]]; then bad="loopback reported: $line"; break; fi
    if [[ "$(printf '%s' "$line" | awk -F'|' '{print NF}')" != '2' ]]; then bad="wrong field count: $line"; break; fi
    cidr="${line#*|}"
    if ! valid_ipv4_cidr "$cidr" && ! valid_ipv6_cidr "$cidr"; then bad="invalid CIDR: $line"; break; fi
done <<< "$out"
t_assert_eq '' "$bad" 'every line is iface|valid-cidr without loopback'

t_begin 'detect_routes'
out="$(detect_routes)"; rc=$?
t_assert_eq 0 "$rc" 'detect_routes returns 0'
t_assert_contains "$out" '# IPv4 routes' 'prints IPv4 routes'
t_assert_contains "$out" '# IPv4 policy rules' 'prints IPv4 policy rules'
t_assert_contains "$out" 'lookup' 'rules include lookup entries'
if _detect_ipv6_enabled; then
    t_assert_contains "$out" '# IPv6 routes' 'prints IPv6 routes when IPv6 is enabled'
else
    t_assert_contains "$out" '# IPv6 is disabled' 'explains that IPv6 is disabled'
fi

t_begin 'detect_firewall'
detect_firewall > "$T_TMP/out" 2>&1; rc=$?; out="$(cat "$T_TMP/out")"
t_assert_eq 0 "$rc" 'detect_firewall returns 0'
t_assert_contains "$out" 'nft=' 'reports nft state'
t_assert_contains "$out" 'iptables=' 'reports iptables state'
t_assert_contains "$out" 'ufw=' 'reports ufw state'
t_assert_contains "$out" 'firewalld=' 'reports firewalld state'
t_assert_contains "$out" 'FW_BACKEND=' 'reports FW_BACKEND'
t_assert_match "${FW_BACKEND:-}" '^(nft|iptables|none)$' 'FW_BACKEND is nft, iptables or none'
nft_state="$(printf '%s\n' "$out" | awk -F= '$1 == "nft" {print $2}')"
ipt_state="$(printf '%s\n' "$out" | awk -F= '$1 == "iptables" {print $2}')"
expected='none'
if [[ "$nft_state" == 'yes' ]]; then expected='nft'; elif [[ "$ipt_state" == 'yes' ]]; then expected='iptables'; fi
t_assert_eq "$expected" "${FW_BACKEND:-}" 'backend prefers nft, then iptables, else none'

t_begin 'detect_services'
out="$(detect_services)"; rc=$?
t_assert_eq 0 "$rc" 'detect_services returns 0 without systemd'
bad=''
while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if [[ "$(printf '%s' "$line" | awk -F'|' '{print NF}')" != '3' ]]; then bad="wrong field count: $line"; break; fi
done <<< "$out"
t_assert_eq '' "$bad" 'every service line is unit|active|enabled'

t_begin 'detect_ssh'
detect_ssh > "$T_TMP/out" 2>&1; rc=$?; out="$(cat "$T_TMP/out")"
t_assert_eq 0 "$rc" 'detect_ssh returns 0 without sshd'
t_assert_ne '' "${SSH_SERVICE:-}" 'SSH_SERVICE is set'
t_assert_ok 'SSH_PORT is a valid port' valid_port "${SSH_PORT:-}"
t_assert_contains "$out" 'SSH_PORT=' 'prints SSH_PORT'
t_assert_match "${DETECT_SSH_SOURCE:-}" '^(ss|config|default)$' 'SSH source is ss, config or default'

# The listening port must come from ss, never from the assumed default 22.
mkdir -p "$T_TMP/fakebin"
cat > "$T_TMP/fakebin/ss" <<'FAKE_SS'
#!/bin/sh
printf 'LISTEN 0 128 0.0.0.0:2222 0.0.0.0:* users:(("sshd",pid=4242,fd=3))\n'
printf 'LISTEN 0 128 [::]:2222 [::]:* users:(("sshd",pid=4242,fd=4))\n'
FAKE_SS
chmod +x "$T_TMP/fakebin/ss"
PATH="$T_TMP/fakebin:$PATH" detect_ssh > "$T_TMP/out" 2>&1; rc=$?; out="$(cat "$T_TMP/out")"
t_assert_eq 0 "$rc" 'detect_ssh succeeds with a fake ss' 
t_assert_eq '2222' "$SSH_PORT" 'SSH_PORT is taken from the ss listener' 
t_assert_eq 'ss' "$DETECT_SSH_SOURCE" 'source is ss when a listener is visible' 
t_assert_contains "$out" 'SSH_PORT=2222' 'prints the port discovered through ss'
detect_ssh >/dev/null 2>&1

t_begin 'detect_kernel_features'
detect_kernel_features > "$T_TMP/out" 2>&1; rc=$?; out="$(cat "$T_TMP/out")"
t_assert_eq 0 "$rc" 'detect_kernel_features returns 0'
bad=''
while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if [[ ! "$line" =~ ^[a-z0-9_]+[|](yes|no)$ ]]; then bad="malformed: $line"; break; fi
done <<< "$out"
t_assert_eq '' "$bad" 'every feature line is feature|yes/no'
for feature in wireguard wireguard_tools nft_cgroupv2 conntrack policy_routing ipv6 xfrm; do
    t_assert_ok "feature $feature is reported" grep -qE "^${feature}[|](yes|no)$" <<< "$out"
done
if nft list ruleset >/dev/null 2>&1; then
    leftovers="$(nft list tables 2>/dev/null | grep -c 'arta_detect' || true)"
    t_assert_eq 0 "${leftovers:-0}" 'no temporary nft tables are left behind'
else
    t_skip 'nft needs CAP_NET_ADMIN; leftover-table check skipped'
fi

t_begin 'detect_save'
rm -f "$ARTA_ETC"/*.conf
out="$(detect_save)"; rc=$?
t_assert_eq 0 "$rc" 'detect_save returns 0'
t_assert_file "$ARTA_ETC/config.conf" 'config.conf is created'
t_assert_eq "${DETECT_DISTRO_ID}" "$(_conf_value DISTRO_ID)" 'DISTRO_ID persisted'
t_assert_eq "${DETECT_KERNEL}" "$(_conf_value KERNEL_VERSION)" 'KERNEL_VERSION persisted'
t_assert_eq "${DETECT_PRIMARY_IF}" "$(_conf_value PRIMARY_IF)" 'PRIMARY_IF persisted'
t_assert_eq "${SSH_SERVICE}" "$(_conf_value SSH_SERVICE)" 'SSH_SERVICE persisted'
t_assert_eq "${SSH_PORT}" "$(_conf_value SSH_PORT)" 'SSH_PORT persisted'
t_assert_eq "${HAS_SYSTEMD:-0}" "$(_conf_value HAS_SYSTEMD)" 'HAS_SYSTEMD persisted'
t_assert_eq "${FW_BACKEND}" "$(_conf_value FW_BACKEND "$ARTA_ETC/firewall.conf")" 'FW_BACKEND persisted'
if [[ -z "${DETECT_PUBLIC_IP}" ]]; then
    t_assert_eq '' "$(_conf_value PUBLIC_IP)" 'empty PUBLIC_IP is not persisted'
fi
detect_save >/dev/null 2>&1
t_assert_eq 1 "$(grep -c '^SSH_PORT=' "$ARTA_ETC/config.conf")" 'detect_save does not duplicate keys'
t_assert_ok 'the persisted configuration passes validation' arta_config_validate

t_begin 'repeated detection is harmless'
for _ in 1 2 3; do
    detect_firewall >/dev/null
    detect_ssh >/dev/null
    detect_summary >/dev/null
done
t_assert_eq 0 "$?" 'repeated detection calls succeed'

t_cleanup_env
t_report
