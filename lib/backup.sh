#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - configuration backup, restore and export
#
# State-changing functions (all reversible, they only touch $ARTA_BACKUP_DIR and
# the configuration files under $ARTA_ETC):
#   backup_create [label]  - writes arta-backup-<UTC>-<label>.tar.gz (0600) with a
#                            manifest (date/version/hostname/tunnel type/checksums)
#   backup_restore <id>    - replaces the configuration from an archive after an
#                            automatic pre-restore safety backup; uses arta_lock
#   backup_delete <id>     - removes one archive from $ARTA_BACKUP_DIR
#   backup_prune           - removes archives beyond the newest BACKUP_KEEP
#   backup_export <path>   - copies an archive (or all of them) with SHA-256
#   backup_menu            - interactive front-end
# Read-only: backup_list.
# ==============================================================================

ARTA_BACKUP_MANIFEST="manifest.txt"
ARTA_BACKUP_CHECKSUMS="checksums.sha256"

# ==============================================================================
# Internal helpers
# ==============================================================================

# Turn an arbitrary operator label into a safe archive-name component.
_backup_sanitize_label() {
    local raw="${1:-}" out="" c i
    for ((i = 0; i < ${#raw}; i++)); do
        c="${raw:i:1}"
        if [[ "$c" =~ ^[A-Za-z0-9._-]$ ]]; then
            out+="$c"
        else
            out+="-"
        fi
    done
    while [[ "$out" == *--* ]]; do out="${out//--/-}"; done
    out="${out#-}"
    out="${out%-}"
    out="${out:0:40}"
    out="${out%-}"
    [[ -n "$out" ]] || out="manual"
    printf '%s' "$out"
}

_backup_sha256() {
    local file="${1:-}" out=""
    [[ -f "$file" ]] || return 1
    if arta_cmd_exists sha256sum; then
        out="$(sha256sum -- "$file" 2>/dev/null)" || return 1
    elif arta_cmd_exists shasum; then
        out="$(shasum -a 256 -- "$file" 2>/dev/null)" || return 1
    elif arta_cmd_exists openssl; then
        out="$(openssl dgst -sha256 -r "$file" 2>/dev/null)" || return 1
    else
        arta_err "No SHA-256 tool found (install coreutils or openssl)."
        return 127
    fi
    printf '%s' "${out%% *}"
}

# Print our archives newest first (one absolute path per line).
_backup_archive_paths() {
    local path
    [[ -d "$ARTA_BACKUP_DIR" ]] || return 0
    while IFS= read -r path; do
        [[ -n "$path" && -f "$path" ]] || continue
        printf '%s\n' "$path"
    done < <(ls -1t -- "$ARTA_BACKUP_DIR"/arta-backup-*.tar.gz 2>/dev/null)
}

_backup_newest() {
    local path
    while IFS= read -r path; do
        printf '%s' "$path"
        return 0
    done < <(_backup_archive_paths)
    return 1
}

# Echo "id|date|size|label" for one archive.
_backup_describe() {
    local file="${1:-}" base stem prefix ts label date size
    base="$(basename "$file")"
    stem="${base%.tar.gz}"
    prefix="arta-backup-"
    [[ "$stem" == "$prefix"* ]] || return 1
    ts="${stem#"$prefix"}"
    ts="${ts%%-*}"
    label="${stem#"$prefix$ts"}"
    label="${label#-}"
    [[ -n "$label" ]] || label="manual"
    if [[ "$ts" =~ ^([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z$ ]]; then
        date="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]}Z"
    else
        date="$(date -u '+%Y-%m-%d %H:%M:%SZ')"
    fi
    size="$(stat -c %s -- "$file" 2>/dev/null)"
    [[ -n "$size" ]] || size=0
    printf '%s|%s|%s|%s' "$stem" "$date" "$(arta_bytes "$size")" "$label"
}

# Resolve an id (stem, file name, archive path or unique substring) to a path.
_backup_resolve() {
    local id="${1:-}" base cand path key
    local -a matches=()
    if [[ -z "$id" ]]; then
        arta_err "Backup id is required."
        return 1
    fi
    if [[ -f "$id" ]]; then printf '%s' "$id"; return 0; fi
    if [[ "$id" == */* ]]; then
        arta_err "Invalid backup id: $id"
        return 1
    fi
    base="${id%.tar.gz}"
    for cand in "$ARTA_BACKUP_DIR/$base" "$ARTA_BACKUP_DIR/$base.tar.gz" \
                "$ARTA_BACKUP_DIR/arta-backup-$base.tar.gz"; do
        if [[ -f "$cand" ]]; then printf '%s' "$cand"; return 0; fi
    done
    for path in "$ARTA_BACKUP_DIR"/arta-backup-*.tar.gz; do
        [[ -f "$path" ]] || continue
        key="$(basename "$path")"
        key="${key%.tar.gz}"
        if [[ "$key" == "$base" || "$key" == *"$base"* ]]; then matches+=("$path"); fi
    done
    if (( ${#matches[@]} == 1 )); then printf '%s' "${matches[0]}"; return 0; fi
    if (( ${#matches[@]} > 1 )); then
        arta_err "Backup id '$id' is ambiguous (${#matches[@]} archives match)."
        return 1
    fi
    arta_err "Backup not found: $id (directory: $ARTA_BACKUP_DIR)"
    return 1
}

# Refuse absolute paths, parent-directory entries and non file/dir members.
_backup_validate_archive() {
    local archive="${1:-}" entries types name part line kind
    local -a parts=()
    if [[ ! -f "$archive" || ! -r "$archive" ]]; then
        arta_err "Backup archive is not readable: $archive"
        return 1
    fi
    if ! entries="$(tar --quoting-style=literal -tzf "$archive" 2>/dev/null)"; then
        arta_err "Not a valid gzip-compressed tar archive: $(basename "$archive")"
        return 1
    fi
    if [[ -z "$entries" ]]; then
        arta_err "Backup archive is empty: $(basename "$archive")"
        return 1
    fi
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        name="${name#./}"
        if [[ "$name" == /* ]]; then
            arta_err "Refusing archive with an absolute path entry: $name"
            return 1
        fi
        IFS='/' read -r -a parts <<<"$name"
        for part in "${parts[@]}"; do
            if [[ "$part" == ".." ]]; then
                arta_err "Refusing archive with a parent-directory (..) entry: $name"
                return 1
            fi
        done
    done <<<"$entries"
    if ! types="$(tar --quoting-style=literal -tvzf "$archive" 2>/dev/null)"; then
        arta_err "Could not list archive member types: $(basename "$archive")"
        return 1
    fi
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        kind="${line:0:1}"
        if [[ "$kind" != "-" && "$kind" != "d" ]]; then
            arta_err "Refusing archive entry that is not a regular file or directory: ${line:0:120}"
            return 1
        fi
    done <<<"$types"
    return 0
}

# Verify the checksums recorded in the extracted manifest.
_backup_verify_manifest() {
    local dir="${1:-}" manifest line hash rel abs got part checked=0
    local -a parts=()
    manifest="$dir/$ARTA_BACKUP_MANIFEST"
    if [[ ! -f "$manifest" ]]; then
        arta_warn "Archive has no $ARTA_BACKUP_MANIFEST; restoring without checksum verification."
        return 0
    fi
    while IFS= read -r line; do
        [[ "$line" =~ ^([0-9a-fA-F]{64})[[:space:]]{2}(.+)$ ]] || continue
        hash="${BASH_REMATCH[1]}"
        rel="${BASH_REMATCH[2]}"
        rel="${rel#./}"
        if [[ "$rel" == /* ]]; then
            arta_err "Manifest references an absolute path: $rel"
            return 1
        fi
        IFS='/' read -r -a parts <<<"$rel"
        for part in "${parts[@]}"; do
            if [[ "$part" == ".." ]]; then
                arta_err "Manifest references a parent-directory path: $rel"
                return 1
            fi
        done
        abs="$dir/$rel"
        if [[ ! -f "$abs" ]]; then
            arta_err "Checksummed file is missing from the archive: $rel"
            return 1
        fi
        got="$(_backup_sha256 "$abs")" || return 1
        if [[ "${got,,}" != "${hash,,}" ]]; then
            arta_err "Checksum mismatch for $rel in $(basename "$dir")"
            return 1
        fi
        checked=$((checked + 1))
    done <"$manifest"
    if (( checked == 0 )); then
        arta_warn "Manifest contains no checksums; skipping checksum verification."
    fi
    return 0
}

# Copy an extracted tree into $ARTA_ETC atomically, file by file.
_backup_install_tree() {
    local src="${1:-}" entry rel dest parent tmpf
    while IFS= read -r -d '' entry; do
        rel="${entry#"$src"/}"
        case "$rel" in
            "$ARTA_BACKUP_MANIFEST"|"$ARTA_BACKUP_CHECKSUMS"|backups|backups/*|logs|logs/*) continue ;;
        esac
        dest="$ARTA_ETC/$rel"
        arta_ensure_dir "$dest" 0750 || return 1
    done < <(find "$src" -mindepth 1 -type d -print0 2>/dev/null | sort -z)
    while IFS= read -r -d '' entry; do
        rel="${entry#"$src"/}"
        case "$rel" in
            "$ARTA_BACKUP_MANIFEST"|"$ARTA_BACKUP_CHECKSUMS"|backups|backups/*|logs|logs/*) continue ;;
        esac
        dest="$ARTA_ETC/$rel"
        parent="$(dirname "$dest")"
        arta_ensure_dir "$parent" 0750 || return 1
        tmpf="$(mktemp "$parent/.arta-restore.XXXXXX")" || return 1
        if ! cp -p -- "$entry" "$tmpf"; then
            rm -f -- "$tmpf"
            arta_err "Failed to stage restored file: $rel"
            return 1
        fi
        chmod 0600 "$tmpf" 2>/dev/null || true
        if ! mv -f -- "$tmpf" "$dest"; then
            rm -f -- "$tmpf"
            arta_err "Failed to install restored file: $rel"
            return 1
        fi
    done < <(find "$src" -type f -print0 2>/dev/null | sort -z)
    return 0
}

# ==============================================================================
# Public API
# ==============================================================================

backup_create() {
    local label ts stem archive stage n=2 tmp_archive rel h rc=0 i
    local -a rels=()
    local -a hashes=()
    label="$(_backup_sanitize_label "${1:-manual}")"
    arta_ensure_dir "$ARTA_BACKUP_DIR" 0700 || { arta_err "Cannot create backup directory: $ARTA_BACKUP_DIR"; return 1; }
    if [[ "$ARTA_DRY_RUN" == "1" ]]; then
        arta_info "[dry-run] create backup '$label' in $ARTA_BACKUP_DIR"
        return 0
    fi
    ts="$(date -u '+%Y%m%dT%H%M%SZ')" || { arta_err "Cannot determine current UTC time."; return 1; }
    stem="arta-backup-${ts}-${label}"
    archive="$ARTA_BACKUP_DIR/$stem.tar.gz"
    while [[ -e "$archive" ]]; do
        stem="arta-backup-${ts}-${label}-${n}"
        archive="$ARTA_BACKUP_DIR/$stem.tar.gz"
        n=$((n + 1))
    done
    stage="$(mktemp -d "${TMPDIR:-/tmp}/arta-backup-stage.XXXXXX")" || { arta_err "Cannot create staging directory."; return 1; }
    chmod 0700 "$stage" 2>/dev/null || true
    while IFS= read -r -d '' entry; do
        if ! cp -a -- "$entry" "$stage/"; then
            rc=1
            break
        fi
    done < <(find "$ARTA_ETC" -mindepth 1 -maxdepth 1 ! -name backups ! -name logs -print0 2>/dev/null)
    if (( rc == 0 )); then
        while IFS= read -r -d '' entry; do
            rel="${entry#"$stage"/}"
            h="$(_backup_sha256 "$entry")" || { rc=1; break; }
            rels+=("$rel")
            hashes+=("$h")
        done < <(find "$stage" -type f -print0 2>/dev/null | sort -z)
    fi
    if (( rc == 0 )); then
        {
            printf '# Arta V2Ray Traffic Gateway backup manifest\n'
            printf 'format=1\n'
            printf 'date=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
            printf 'created_epoch=%s\n' "$(date -u +%s)"
            printf 'version=%s\n' "${ARTA_VERSION:-unknown}"
            printf 'hostname=%s\n' "$(arta_hostname)"
            printf 'tunnel_type=%s\n' "${TUNNEL_TYPE:-unknown}"
            printf 'tunnel_name=%s\n' "${TUN_NAME:-unknown}"
            printf 'label=%s\n' "$label"
            printf 'files=%d\n' "${#rels[@]}"
            printf 'checksum=sha256\n'
            printf '# checksums\n'
            for ((i = 0; i < ${#rels[@]}; i++)); do
                printf '%s  %s\n' "${hashes[i]}" "${rels[i]}"
            done
        } | arta_atomic_write "$stage/$ARTA_BACKUP_MANIFEST" 0600 || rc=1
    fi
    if (( rc == 0 )); then
        {
            for ((i = 0; i < ${#rels[@]}; i++)); do
                printf '%s  %s\n' "${hashes[i]}" "${rels[i]}"
            done
        } | arta_atomic_write "$stage/$ARTA_BACKUP_CHECKSUMS" 0600 || rc=1
    fi
    if (( rc == 0 )); then
        tmp_archive="$ARTA_BACKUP_DIR/.${stem}.tar.gz.tmp"
        rm -f -- "$tmp_archive"
        if tar -C "$stage" -czf "$tmp_archive" . 2>/dev/null; then
            if ! tar --quoting-style=literal -tzf "$tmp_archive" 2>/dev/null | grep -qx './manifest.txt'; then
                arta_err "Created archive is missing its manifest; aborting."
                rc=1
            fi
        else
            arta_err "Failed to create backup archive in $ARTA_BACKUP_DIR"
            rc=1
        fi
        if (( rc == 0 )); then
            chmod 0600 "$tmp_archive" 2>/dev/null || true
            if ! mv -f -- "$tmp_archive" "$archive"; then
                arta_err "Failed to finalise backup archive: $archive"
                rc=1
            fi
        fi
        if (( rc != 0 )); then rm -f -- "$tmp_archive"; fi
    fi
    rm -rf -- "$stage"
    if (( rc != 0 )); then
        arta_err "Backup creation failed."
        return 1
    fi
    arta_ok "Backup created: $(basename "$archive") ($(arta_bytes "$(stat -c %s -- "$archive")"))"
    backup_prune >/dev/null 2>&1 || arta_warn "Automatic backup pruning failed."
    return 0
}

backup_list() {
    local path desc
    [[ -d "$ARTA_BACKUP_DIR" ]] || return 0
    while IFS= read -r path; do
        [[ -f "$path" ]] || continue
        desc="$(_backup_describe "$path")" || continue
        printf '%s\n' "$desc"
    done < <(_backup_archive_paths)
    return 0
}

backup_restore() {
    local id="${1:-}" archive tmp
    archive="$(_backup_resolve "$id")" || return 1
    if [[ "$ARTA_DRY_RUN" == "1" ]]; then
        arta_info "[dry-run] restore configuration from $archive"
        return 0
    fi
    arta_ensure_dir "$ARTA_ETC" 0750 || return 1
    if ! arta_lock main; then
        arta_err "Cannot restore while another arta-gateway operation (apply) is running."
        return 1
    fi
    if ! _backup_validate_archive "$archive"; then
        arta_unlock
        return 1
    fi
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/arta-restore.XXXXXX")"
    if [[ -z "$tmp" || ! -d "$tmp" ]]; then
        arta_err "Cannot create restore staging directory."
        arta_unlock
        return 1
    fi
    chmod 0700 "$tmp" 2>/dev/null || true
    if ! tar -xzf "$archive" -C "$tmp" --no-same-owner --no-same-permissions 2>/dev/null; then
        arta_err "Failed to extract archive: $(basename "$archive")"
        rm -rf -- "$tmp"
        arta_unlock
        return 1
    fi
    if [[ -n "$(find "$tmp" -type l -print -quit 2>/dev/null)" ]]; then
        arta_err "Refusing archive that extracts symbolic links."
        rm -rf -- "$tmp"
        arta_unlock
        return 1
    fi
    if ! _backup_verify_manifest "$tmp"; then
        rm -rf -- "$tmp"
        arta_unlock
        return 1
    fi
    arta_info "Creating pre-restore safety backup..."
    if ! backup_create "pre-restore"; then
        arta_err "Pre-restore safety backup failed; restore aborted."
        rm -rf -- "$tmp"
        arta_unlock
        return 1
    fi
    if ! _backup_install_tree "$tmp"; then
        arta_err "Failed to copy restored configuration into $ARTA_ETC"
        rm -rf -- "$tmp"
        arta_unlock
        return 1
    fi
    rm -rf -- "$tmp"
    arta_config_load
    arta_config_permissions_check || arta_warn "Could not tighten permissions on the restored configuration."
    if arta_config_validate; then
        arta_ok "Configuration restored from $(basename "$archive") and validated."
    else
        arta_warn "Backup restored from $(basename "$archive"), but configuration validation reported problems."
    fi
    arta_unlock
    return 0
}

backup_delete() {
    local id="${1:-}" archive
    archive="$(_backup_resolve "$id")" || return 1
    if [[ "$archive" != "$ARTA_BACKUP_DIR"/* ]]; then
        arta_err "Refusing to delete a file outside $ARTA_BACKUP_DIR: $archive"
        return 1
    fi
    if [[ "$ARTA_DRY_RUN" == "1" ]]; then
        arta_info "[dry-run] delete backup $archive"
        return 0
    fi
    if ! rm -f -- "$archive"; then
        arta_err "Failed to delete backup: $archive"
        return 1
    fi
    arta_ok "Deleted backup: $(basename "$archive")"
    return 0
}

backup_prune() {
    local keep="${BACKUP_KEEP:-20}" count=0 removed=0 rc=0 i path
    local -a paths=()
    if ! valid_uint "$keep"; then
        arta_err "Invalid BACKUP_KEEP value: '$keep'"
        return 1
    fi
    keep=$((10#$keep))
    while IFS= read -r path; do paths+=("$path"); done < <(_backup_archive_paths)
    count=${#paths[@]}
    if (( count <= keep )); then
        arta_debug "Backup prune: $count archive(s) present, keeping $keep."
        return 0
    fi
    for ((i = keep; i < count; i++)); do
        path="${paths[i]}"
        if [[ "$ARTA_DRY_RUN" == "1" ]]; then
            arta_info "[dry-run] prune backup $path"
            continue
        fi
        if rm -f -- "$path"; then
            removed=$((removed + 1))
            arta_info "Pruned old backup: $(basename "$path")"
        else
            arta_err "Failed to remove old backup: $path"
            rc=1
        fi
    done
    if (( removed > 0 )); then
        arta_ok "Pruned $removed old backup(s); keeping the newest $keep."
    fi
    return "$rc"
}

_backup_export_one() {
    local src="${1:-}" dest="${2:-}" src_hash dest_hash dest_dir
    [[ -r "$src" ]] || { arta_err "Backup is not readable: $src"; return 1; }
    src_hash="$(_backup_sha256 "$src")" || return 1
    arta_ensure_dir "$(dirname "$dest")" 0755 || return 1
    if ! cp -f -- "$src" "$dest"; then
        arta_err "Failed to copy backup to $dest"
        return 1
    fi
    chmod 0600 "$dest" 2>/dev/null || true
    dest_hash="$(_backup_sha256 "$dest")" || return 1
    if [[ "$src_hash" != "$dest_hash" ]]; then
        arta_err "Checksum mismatch after exporting backup to $dest"
        rm -f -- "$dest"
        return 1
    fi
    if ! printf '%s  %s\n' "$dest_hash" "$(basename "$dest")" | arta_atomic_write "$dest.sha256" 0644; then
        arta_err "Failed to write checksum file: $dest.sha256"
        return 1
    fi
    if arta_cmd_exists sha256sum; then
        dest_dir="$(dirname "$dest")"
        if ! ( cd "$dest_dir" && sha256sum -c --quiet -- "$(basename "$dest").sha256" ); then
            arta_err "Exported archive failed sha256sum verification: $dest"
            return 1
        fi
    fi
    return 0
}

backup_export() {
    local target="${1:-}" id="${2:-}" archive path dest dir
    local -a files=()
    local -a exported=()
    if [[ -z "$target" ]]; then
        arta_err "Usage: backup_export <path> [id]"
        return 1
    fi
    arta_ensure_dir "$ARTA_BACKUP_DIR" 0700 || return 1
    if [[ -n "$id" ]]; then
        archive="$(_backup_resolve "$id")" || return 1
    else
        archive="$(_backup_newest)" || { arta_err "There are no backups to export in $ARTA_BACKUP_DIR."; return 1; }
    fi
    if [[ "$ARTA_DRY_RUN" == "1" ]]; then
        arta_info "[dry-run] export $archive to $target"
        return 0
    fi
    if [[ "$target" == */ || -d "$target" ]]; then
        dir="${target%/}"
        arta_ensure_dir "$dir" 0755 || return 1
        while IFS= read -r path; do files+=("$path"); done < <(_backup_archive_paths)
        for path in "${files[@]}"; do
            dest="$dir/$(basename "$path")"
            _backup_export_one "$path" "$dest" || return 1
            exported+=("$(basename "$dest")")
        done
        if arta_cmd_exists sha256sum; then
            if ! ( cd "$dir" && sha256sum -- "${exported[@]}" > SHA256SUMS ); then
                arta_err "Failed to write SHA256SUMS in $dir"
                return 1
            fi
            if ! ( cd "$dir" && sha256sum -c --quiet -- SHA256SUMS ); then
                arta_err "Exported archives failed SHA256SUMS verification in $dir"
                return 1
            fi
        else
            {
                for path in "${exported[@]}"; do
                    printf '%s  %s\n' "$(_backup_sha256 "$dir/$path")" "$path"
                done
            } | arta_atomic_write "$dir/SHA256SUMS" 0644 || return 1
        fi
        arta_ok "Exported ${#exported[@]} backup(s) with checksums to $dir"
        return 0
    fi
    _backup_export_one "$archive" "$target" || return 1
    arta_ok "Exported $(basename "$archive") to $target (SHA-256 verified; sidecar $target.sha256)"
    return 0
}

_backup_show() {
    local id date size label line count=0
    local -a out=()
    while IFS='|' read -r id date size label; do
        [[ -n "$id" ]] || continue
        out+=("$(printf '%-52s %-21s %-10s %s' "$id" "$date" "$size" "$label")")
        count=$((count + 1))
    done < <(backup_list)
    if (( count == 0 )); then
        arta_info "No backups present in $ARTA_BACKUP_DIR"
        return 0
    fi
    arta_info "Backups in $ARTA_BACKUP_DIR ($count):"
    for line in "${out[@]}"; do printf '%s\n' "$line"; done
    return 0
}

backup_menu() {
    local choice label id path
    while :; do
        choice="$(ui_menu "Backups" "Create, restore, export or prune configuration backups" \
            "1|Create backup|Archive the configuration now" \
            "2|List backups|Show id, date, size and label" \
            "3|Restore backup|Replace the configuration from an archive" \
            "4|Delete backup|Remove one archive" \
            "5|Prune backups|Keep only the newest BACKUP_KEEP archives" \
            "6|Export backup|Copy an archive with a SHA-256 checksum" \
            "0|Back|Return to the previous menu")" || return 0
        case "$choice" in
            1)
                label="$(ui_inputbox "Backup label" "Label for this backup:" "manual")" || continue
                backup_create "$label"
                ;;
            2) _backup_show ;;
            3)
                id="$(ui_inputbox "Restore backup" "Backup id (see list):" "")" || continue
                if [[ -z "$id" ]]; then arta_warn "No backup id given."; continue; fi
                if ui_yesno "Restore" "Restore backup '$id'? The current configuration is saved first." yes; then
                    backup_restore "$id"
                fi
                ;;
            4)
                id="$(ui_inputbox "Delete backup" "Backup id:" "")" || continue
                if [[ -z "$id" ]]; then arta_warn "No backup id given."; continue; fi
                if ui_yesno "Delete" "Delete backup '$id'?" no; then backup_delete "$id"; fi
                ;;
            5)
                if ui_yesno "Prune" "Delete all but the newest ${BACKUP_KEEP:-20} backups?" no; then
                    backup_prune
                fi
                ;;
            6)
                path="$(ui_inputbox "Export backup" "Destination directory or .tar.gz path:" "${HOME:-/tmp}")" || continue
                backup_export "$path"
                ;;
            0|"") return 0 ;;
            *) arta_warn "Unknown selection: $choice" ;;
        esac
        [[ "${ARTA_NONINTERACTIVE:-0}" == "1" ]] || arta_pause
    done
}

:
