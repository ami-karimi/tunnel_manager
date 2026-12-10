#!/usr/bin/env bash
# Functional tests for lib/backup.sh. Run inside arta-gateway-test:
#   docker run --rm -v "$PWD:/w" -w /w arta-gateway-test bash tests/test_backup.sh
set -u

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$REPO/tests/lib/harness.sh"

t_setup_env
trap t_cleanup_env EXIT
t_source_all "$REPO"

arta_config_ensure_files
arta_config_seed

BACKUP_DIR="$ARTA_BACKUP_DIR"

# ==============================================================================
t_begin "backup_create"
# ==============================================================================
printf 'custom-data\n' > "$ARTA_ETC/extra.conf"

backup_create "roundtrip"
t_assert_eq 0 "$?" "backup_create succeeds"

archive="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'arta-backup-*-roundtrip.tar.gz' -print -quit)"
t_assert_file "$archive" "archive is created with the expected name"
if [[ -n "$archive" ]]; then
    t_assert_match "$(basename "$archive")" '^arta-backup-[0-9]{8}T[0-9]{6}Z-roundtrip\.tar\.gz$' "archive name uses UTC timestamp and label"
    t_assert_mode "$archive" 600 "archive mode is 0600"

    listing="$(tar -tzf "$archive" 2>/dev/null)"
    t_assert_contains "$listing" "./manifest.txt" "archive contains the manifest"
    t_assert_contains "$listing" "./config.conf" "archive contains config.conf"
    t_assert_contains "$listing" "./extra.conf" "archive contains extra configuration files"
    if printf '%s\n' "$listing" | grep -qE '^\./(backups|logs)/'; then
        t_fail "backups/ and logs/ are excluded from the archive"
    else
        t_ok "backups/ and logs/ are excluded from the archive"
    fi

    manifest="$(tar -xzOf "$archive" ./manifest.txt 2>/dev/null)"
    t_assert_contains "$manifest" "version=${ARTA_VERSION}" "manifest records the version"
    t_assert_contains "$manifest" "hostname=" "manifest records the hostname"
    t_assert_contains "$manifest" "tunnel_type=${TUNNEL_TYPE}" "manifest records the tunnel type"
    t_assert_match "$manifest" '[0-9a-f]{64}  config\.conf' "manifest records checksums"
fi

# ==============================================================================
t_begin "backup_list"
# ==============================================================================
list_out="$(backup_list)"
t_assert_eq 0 "$?" "backup_list succeeds"
list_line="$(printf '%s\n' "$list_out" | head -n1)"
t_assert_eq 4 "$(printf '%s\n' "$list_line" | awk -F'|' '{print NF}')" "backup_list prints id|date|size|label"
list_id="$(printf '%s\n' "$list_line" | cut -d'|' -f1)"
list_label="$(printf '%s\n' "$list_line" | cut -d'|' -f4)"
t_assert_match "$list_id" '^arta-backup-[0-9]{8}T[0-9]{6}Z-roundtrip$' "backup_list id is the archive stem"
t_assert_eq "roundtrip" "$list_label" "backup_list reports the label"

# ==============================================================================
t_begin "backup_restore roundtrip"
# ==============================================================================
arta_config_set TUN_MTU 1300
t_assert_eq 0 "$?" "change TUN_MTU before restore"
printf 'modified\n' > "$ARTA_ETC/extra.conf"

backup_restore "$list_id"
t_assert_eq 0 "$?" "backup_restore succeeds"
t_assert_eq "TUN_MTU=1420" "$(grep -E '^TUN_MTU=' "$ARTA_CONF_TUNNEL")" "configuration file is restored"
t_assert_eq "1420" "${TUN_MTU:-}" "configuration is reloaded in memory"
t_assert_eq "custom-data" "$(cat "$ARTA_ETC/extra.conf")" "extra configuration file is restored"
t_assert_mode "$ARTA_CONF_TUNNEL" 600 "restored configuration file mode is 0600"
safety_count="$(backup_list | grep -c '|pre-restore$' || true)"
if (( ${safety_count:-0} >= 1 )); then
    t_ok "automatic pre-restore safety backup was created"
else
    t_fail "automatic pre-restore safety backup was created"
fi

# ==============================================================================
t_begin "traversal protection"
# ==============================================================================
mkdir -p "$T_TMP/evil"
printf 'pwned\n' > "$T_TMP/evil/x"
if ! ( cd "$T_TMP/evil" && tar -czf "$BACKUP_DIR/arta-backup-20260101T000000Z-evil.tar.gz" --transform='s|^x$|../x|' x ); then
    t_fail "could not craft a ../ archive for the test"
fi
t_assert_fail "restore refuses ../ entries" backup_restore "arta-backup-20260101T000000Z-evil"
if [[ -e "$T_TMP/x" ]]; then
    t_fail "nothing escaped the archive root"
else
    t_ok "nothing escaped the archive root"
fi
if ! tar -czPf "$BACKUP_DIR/arta-backup-20260101T000001Z-abs.tar.gz" /etc/hostname 2>/dev/null; then
    t_fail "could not craft an absolute-path archive for the test"
fi
t_assert_fail "restore refuses absolute path entries" backup_restore "arta-backup-20260101T000001Z-abs"
backup_delete "arta-backup-20260101T000000Z-evil" >/dev/null 2>&1 || true
backup_delete "arta-backup-20260101T000001Z-abs" >/dev/null 2>&1 || true

# ==============================================================================
t_begin "manifest checksum verification"
# ==============================================================================
tamper="$T_TMP/tamper"
mkdir -p "$tamper"
printf 'original\n' > "$tamper/config.conf"
good_hash="$(sha256sum "$tamper/config.conf" | awk '{print $1}')"
printf 'tampered\n' > "$tamper/config.conf"
{
    printf 'format=1\n'
    printf 'version=%s\n' "$ARTA_VERSION"
    printf '%s  config.conf\n' "$good_hash"
} > "$tamper/manifest.txt"
tar -C "$tamper" -czf "$BACKUP_DIR/arta-backup-20260102T000000Z-tampered.tar.gz" .
t_assert_fail "restore rejects a manifest checksum mismatch" backup_restore "arta-backup-20260102T000000Z-tampered"
backup_delete "arta-backup-20260102T000000Z-tampered" >/dev/null 2>&1 || true

# ==============================================================================
t_begin "restore is blocked while an apply runs"
# ==============================================================================
(
    exec 9>"$ARTA_RUN/arta-gateway.main.lock"
    flock -n 9 || exit 1
    sleep 2
) &
holder=$!
sleep 0.4
t_assert_fail "backup_restore is refused while the main lock is held" backup_restore "$list_id"
wait "$holder" 2>/dev/null || true
t_assert_ok "backup_restore works again after the lock is released" backup_restore "$list_id"

# ==============================================================================
t_begin "backup_prune"
# ==============================================================================
rm -f "$BACKUP_DIR"/arta-backup-*.tar.gz
arta_config_set BACKUP_KEEP 20
backup_create "keep1" >/dev/null 2>&1
backup_create "keep2" >/dev/null 2>&1
backup_create "keep3" >/dev/null 2>&1
keep1="$(find "$BACKUP_DIR" -maxdepth 1 -name 'arta-backup-*-keep1.tar.gz' -print -quit)"
keep2="$(find "$BACKUP_DIR" -maxdepth 1 -name 'arta-backup-*-keep2.tar.gz' -print -quit)"
keep3="$(find "$BACKUP_DIR" -maxdepth 1 -name 'arta-backup-*-keep3.tar.gz' -print -quit)"
touch -d '2026-01-01 00:00:00' "$keep1" 2>/dev/null || true
touch -d '2026-01-02 00:00:00' "$keep2" 2>/dev/null || true
touch -d '2026-01-03 00:00:00' "$keep3" 2>/dev/null || true
arta_config_set BACKUP_KEEP 2
backup_prune
t_assert_eq 0 "$?" "backup_prune succeeds"
t_assert_eq 2 "$(find "$BACKUP_DIR" -maxdepth 1 -name 'arta-backup-*.tar.gz' | wc -l)" "backup_prune keeps BACKUP_KEEP archives"
if [[ -e "$keep1" ]]; then t_fail "oldest archive was pruned"; else t_ok "oldest archive was pruned"; fi
t_assert_file "$keep2" "newer archive is kept"
t_assert_file "$keep3" "newest archive is kept"

# ==============================================================================
t_begin "backup_export"
# ==============================================================================
arta_config_set BACKUP_KEEP 20
backup_create "exportme" >/dev/null 2>&1
export_path="$T_TMP/exported/arta-backup-export.tar.gz"
backup_export "$export_path"
t_assert_eq 0 "$?" "backup_export succeeds"
t_assert_file "$export_path" "exported archive exists"
t_assert_file "$export_path.sha256" "exported checksum file exists"
export_hash="$(sha256sum "$export_path" | awk '{print $1}')"
sidecar_hash="$(awk '{print $1}' "$export_path.sha256")"
t_assert_eq "$export_hash" "$sidecar_hash" "sidecar checksum matches the exported archive"
( cd "$T_TMP/exported" && sha256sum -c --quiet "$(basename "$export_path").sha256" ) >/dev/null 2>&1
t_assert_eq 0 "$?" "sha256sum -c verifies the exported archive"

mkdir -p "$T_TMP/exportdir"
backup_export "$T_TMP/exportdir"
t_assert_eq 0 "$?" "backup_export exports all archives into a directory"
t_assert_file "$T_TMP/exportdir/SHA256SUMS" "directory export writes SHA256SUMS"
( cd "$T_TMP/exportdir" && sha256sum -c --quiet SHA256SUMS ) >/dev/null 2>&1
t_assert_eq 0 "$?" "directory export checksums verify"

# ==============================================================================
t_begin "backup_delete"
# ==============================================================================
keep2_id="$(basename "$keep2" .tar.gz)"
backup_delete "$keep2_id"
t_assert_eq 0 "$?" "backup_delete succeeds"
if [[ -e "$keep2" ]]; then t_fail "deleted archive is gone"; else t_ok "deleted archive is gone"; fi
t_assert_fail "backup_delete refuses paths outside the backup directory" backup_delete "/etc/hostname"
t_assert_fail "backup_delete fails for unknown ids" backup_delete "does-not-exist"

# ==============================================================================
t_begin "summary"
# ==============================================================================
if t_report; then exit 0; else exit 1; fi
