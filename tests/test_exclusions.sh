#!/usr/bin/env bash
# ==============================================================================
# Functional tests for lib/exclusions.sh
# Run: docker run --rm -v "$PWD/arta-gateway:/w" -w /w arta-gateway-test \
#        bash tests/test_exclusions.sh
# ==============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck disable=SC1090,SC1091
source "${SCRIPT_DIR}/lib/harness.sh"

t_setup_env
# shellcheck disable=SC1090,SC1091
t_source_all "$REPO_DIR" >/dev/null 2>&1
arta_config_ensure_files >/dev/null 2>&1

EXCL_FILE="$ARTA_CONF_EXCLUSIONS"

ids() { excl_list | cut -d'|' -f1; }
enabled_count() { excl_list | awk -F'|' '$8 == "1" {n++} END {print n + 0}'; }
file_checksum() { cksum "$EXCL_FILE" 2>/dev/null; }

# ------------------------------------------------------------------------------
t_begin "exclusions: CRUD"

t_assert_eq "0" "$(excl_count)" "table starts empty"
t_assert_ok "add dst CIDR"          excl_add dst "" "" 192.0.2.0/24 "" "documentation net"
t_assert_ok "add src IPv6 CIDR"     excl_add src "" "" 2001:db8::/32 "" "v6 source"
t_assert_ok "add dport tcp"         excl_add dport tcp 443 "" "" "HTTPS"
t_assert_ok "add sport udp range"   excl_add sport udp 5000-5010 "" "" "IKE range"
t_assert_ok "add iface"             excl_add iface "" "" "" eth0 "LAN iface"
t_assert_eq "5" "$(excl_count)" "five records stored"

list_out="$(excl_list)"
t_assert_eq "5" "$(printf '%s\n' "$list_out" | awk 'END {print NR}')" "excl_list prints one line per record"
t_assert_contains "$list_out" "E001|dst|||192.0.2.0/24||documentation net|1" "record layout id|kind|proto|port|address|iface|comment|enabled"
t_assert_contains "$list_out" "dport|tcp|443" "dport record exported with proto and port"

show_out="$(excl_show)"
t_assert_contains "$show_out" "ID" "excl_show prints a header"
t_assert_contains "$show_out" "documentation net" "excl_show prints comments"

t_assert_ok "excl_exists finds dst"  excl_exists dst "" "" 192.0.2.0/24 ""
t_assert_ok "excl_exists finds dport" excl_exists dport tcp 443 "" ""
t_assert_fail "excl_exists misses absent record" excl_exists dport tcp 8443 "" ""

t_assert_ok "toggle E003" excl_toggle E003
export_off="$(excl_export_nft)"
t_assert_eq "false" "$([[ "$export_off" == *HTTPS* ]] && echo true || echo false)" "disabled record is not exported"
t_assert_ok "toggle E003 back" excl_toggle E003
export_on="$(excl_export_nft)"
t_assert_contains "$export_on" "dport|tcp|443|||HTTPS" "re-enabled record is exported"

t_assert_ok "edit E001 address and comment" excl_edit E001 address=198.51.100.0/24 comment="edited net"
t_assert_contains "$(excl_list)" "E001|dst|||198.51.100.0/24||edited net|1" "edit persisted new fields"
t_assert_ok "edit E002 enabled=0" excl_edit E002 enabled=0
t_assert_contains "$(excl_list)" "E002|src|||2001:db8::/32||v6 source|0" "edit persisted enabled flag"

t_assert_ok "delete E005" excl_delete E005
t_assert_eq "4" "$(excl_count)" "record count after delete"
t_assert_fail "delete unknown id fails" excl_delete E999
t_assert_eq "4" "$(excl_count)" "failed delete does not change the table"

t_assert_eq "E001" "$(ids | head -n1)" "ids stay in numeric order"
t_assert_eq "E004" "$(ids | tail -n1)" "remaining ids are stable"

# ------------------------------------------------------------------------------
t_begin "exclusions: duplicate rejection"

before="$(excl_count)"
t_assert_fail "identical dport is rejected" excl_add dport tcp 443 "" "" "again"
t_assert_eq "$before" "$(excl_count)" "duplicate add did not change the table"
t_assert_fail "disabled duplicate is rejected" excl_add src "" "" 2001:db8::/32 "" "v6 again"
t_assert_ok "add plain IPv4" excl_add dst "" "" 198.51.100.7 "" "host"
t_assert_fail "plain IP vs /32 is a duplicate" excl_add dst "" "" 198.51.100.7/32 "" "host2"
t_assert_fail "leading-zero port is a duplicate" excl_add dport tcp 0443 "" "" "again"
t_assert_ok "add single port" excl_add dport tcp 8080 "" "" "single"
t_assert_fail "single port vs equal range is a duplicate" excl_add dport tcp 8080-8080 "" "" "range"
t_assert_ok "add CIDR" excl_add dst "" "" 203.0.113.5/24 "" "cidr"
t_assert_fail "CIDR host bits are normalised before comparison" excl_add dst "" "" 203.0.113.0/24 "" "cidr2"
t_assert_ok "kind and proto are case-insensitive" excl_add DPORT TCP 8443 "" "" "case"
t_assert_contains "$(excl_list)" "dport|tcp|8443" "uppercase input stored in canonical form"

# ------------------------------------------------------------------------------
t_begin "exclusions: invalid input rejection"

before="$(excl_count)"
ck_before="$(file_checksum)"
t_assert_fail "unknown kind"             excl_add bogus "" "" 192.0.2.1 "" "x"
t_assert_fail "dst without address"      excl_add dst "" "" "" "" "x"
t_assert_fail "dst with invalid IPv4"    excl_add dst "" "" 999.1.1.1 "" "x"
t_assert_fail "dst with invalid CIDR"    excl_add dst "" "" 192.0.2.0/33 "" "x"
t_assert_fail "dst with port"            excl_add dst "" 80 192.0.2.1 "" "x"
t_assert_fail "dport with bad proto"     excl_add dport icmp 443 "" "" "x"
t_assert_fail "dport with bad port"      excl_add dport tcp 70000 "" "" "x"
t_assert_fail "dport with inverted range" excl_add dport tcp 100-50 "" "" "x"
t_assert_fail "dport with port list"     excl_add dport tcp 80,443 "" "" "x"
t_assert_fail "dport with address"       excl_add dport tcp 443 192.0.2.1 "" "x"
t_assert_fail "iface with bad name"      excl_add iface "" "" "" "bad iface!" "x"
t_assert_fail "iface with port"          excl_add iface "" 80 "" eth0 "x"
t_assert_fail "comment containing pipe"  excl_add dport tcp 9999 "" "" "bad|comment"
long_comment="$(printf 'a%.0s' {1..120})"
t_assert_fail "comment longer than 96"   excl_add dport tcp 9999 "" "" "$long_comment"
t_assert_fail "wrong number of arguments" excl_add dport tcp 9999
t_assert_fail "edit with unknown key"    excl_edit E001 colour=red
t_assert_fail "edit with invalid value"  excl_edit E001 address=not-an-ip
t_assert_fail "edit unknown id"          excl_edit E999 comment=x
t_assert_fail "toggle invalid id format" excl_toggle 123
t_assert_fail "delete invalid id format" excl_delete not-an-id
t_assert_fail "excl_exists invalid input" excl_exists dport tcp 70000 "" ""
t_assert_eq "$before" "$(excl_count)" "no invalid record was stored"
t_assert_eq "$ck_before" "$(file_checksum)" "failed operations did not rewrite the file"

# ------------------------------------------------------------------------------
t_begin "exclusions: atomic file integrity"

t_assert_file "$EXCL_FILE" "exclusions file exists"
t_assert_mode "$EXCL_FILE" "600" "exclusions file is mode 0600"
t_assert_contains "$(head -n1 "$EXCL_FILE")" "Arta V2Ray Traffic Gateway" "file keeps the managed header"
t_assert_eq "0" "$(awk -F'|' '/^#/ {next} /^$/ {next} {if (NF != 9 || $1 != "EXCL") bad++} END {print bad + 0}' "$EXCL_FILE")" "every record has exactly 9 fields"
t_assert_eq "0a" "$(tail -c1 "$EXCL_FILE" | od -An -tx1 | tr -d ' \n')" "file ends with a newline"
t_assert_eq "0" "$(find "$ARTA_ETC" -maxdepth 1 -name '.arta.*' | wc -l | tr -d ' ')" "no temporary files are left behind"

ck_before="$(file_checksum)"
t_assert_fail "duplicate edit is rejected" excl_edit E006 port=443
t_assert_eq "$ck_before" "$(file_checksum)" "rejected edit left the file byte-identical"

cp "$EXCL_FILE" "${T_TMP}/good.conf"
printf 'GARBAGE LINE\n' >>"$EXCL_FILE"
ck_corrupt="$(file_checksum)"
t_assert_fail "mutation refuses a malformed file" excl_add dst "" "" 10.9.9.9 "" "x"
t_assert_eq "$ck_corrupt" "$(file_checksum)" "malformed file was not rewritten"
cp "${T_TMP}/good.conf" "$EXCL_FILE"
chmod 0600 "$EXCL_FILE"

# ------------------------------------------------------------------------------
t_begin "exclusions: export only enabled records"

t_assert_ok "disable E001 via edit" excl_edit E001 enabled=0
enabled="$(enabled_count)"
total="$(excl_count)"
disabled="$(excl_list | awk -F'|' '$8 == "0" {n++} END {print n + 0}')"
t_assert_eq "$total" "$((enabled + disabled))" "enabled + disabled equals total"
exported="$(excl_export_nft)"
t_assert_eq "$enabled" "$(printf '%s\n' "$exported" | awk 'NF {n++} END {print n + 0}')" "export contains only enabled records"
t_assert_eq "false" "$([[ "$exported" == *"edited net"* ]] && echo true || echo false)" "disabled comment is absent from the export"
t_assert_eq "0" "$(printf '%s\n' "$exported" | awk -F'|' 'NF && NF != 6 {bad++} END {print bad + 0}')" "export rows have 6 normalised fields"
t_assert_eq "$(excl_export_nft)" "$(excl_export_ipt)" "nft and iptables exports use the same layout"
t_assert_ok "re-enable E001" excl_edit E001 enabled=1

summary="$(excl_render_summary)"
t_assert_contains "$summary" "Exclusions:" "summary prints totals"
t_assert_contains "$summary" "dport" "summary breaks records down by kind"

# ------------------------------------------------------------------------------
t_begin "exclusions: management seeding"

printf '# reset for seeding\n' | arta_atomic_write "$EXCL_FILE" 0600
t_assert_eq "0" "$(excl_count)" "table reset for seeding"
SSH_PORT=2222
PANEL_PORT=2053
PANEL_API_PORT=62050
t_assert_ok "seed management ports" excl_seed_management
t_assert_eq "3" "$(excl_count)" "SSH + panel + panel API seeded"
seed_out="$(excl_list)"
t_assert_contains "$seed_out" "dport|tcp|2222|||SSH management port|1" "SSH port seeded with comment"
t_assert_contains "$seed_out" "dport|tcp|2053|||3x-ui panel port|1" "panel port seeded with comment"
t_assert_contains "$seed_out" "dport|tcp|62050|||3x-ui panel API port|1" "panel API port seeded with comment"
t_assert_ok "seeding is idempotent" excl_seed_management
t_assert_eq "3" "$(excl_count)" "second seeding added nothing"

printf '# reset for SSH fallback\n' | arta_atomic_write "$EXCL_FILE" 0600
SSH_PORT=99999
PANEL_PORT=""
PANEL_API_PORT=""
t_assert_ok "seed falls back to port 22 for invalid SSH_PORT" excl_seed_management
t_assert_eq "1" "$(excl_count)" "only the fallback SSH record was added"
t_assert_contains "$(excl_list)" "dport|tcp|22|||SSH management port|1" "fallback SSH port 22 seeded"

# ------------------------------------------------------------------------------
T_NAME="exclusions (all)"
t_cleanup_env
t_report