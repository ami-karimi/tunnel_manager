#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - exclusion table (CRUD + exports)
#
# File: $ARTA_CONF_EXCLUSIONS (created by config.sh, mode 0600).
# One record per line, '|' separated, fixed 9 fields:
#
#   EXCL|id|kind|proto|port|address|iface|enabled|comment
#
# kind   proto     port          address            iface
# dst    -         -             IP or CIDR (v4/6)  -
# src    -         -             IP or CIDR (v4/6)  -
# dport  tcp|udp   port|range    -                  -
# sport  tcp|udp   port|range    -                  -
# iface  -         -             -                  interface
#
# ids are stable (E001, E002, ...) and the file is kept in numeric id order.
# Every mutation rewrites the whole file atomically (temp file + rename, 0600).
#
# Mutating helpers: excl_add, excl_delete, excl_toggle, excl_edit,
#                   excl_seed_management
# Read-only helpers: excl_list, excl_show, excl_export_nft, excl_export_ipt,
#                    excl_exists, excl_count, excl_render_summary
# ==============================================================================

EXCL_KINDS="dst src dport sport iface"
EXCL_FILE_HEADER_1="# Arta V2Ray Traffic Gateway - exclusions.conf"
EXCL_FILE_HEADER_2="# Format: EXCL|id|kind|proto|port|address|iface|enabled|comment"

declare -ga EXCL__LINES=()
declare -g EXCL__TAG="" EXCL__ID="" EXCL__KIND="" EXCL__PROTO="" EXCL__PORT=""
declare -g EXCL__ADDR="" EXCL__IFACE="" EXCL__ENABLED="" EXCL__COMMENT="" EXCL__EXTRA=""

# --- small helpers ------------------------------------------------------------
_excl_file() {
    if [[ -n "${ARTA_CONF_EXCLUSIONS:-}" ]]; then
        printf '%s' "$ARTA_CONF_EXCLUSIONS"
    else
        printf '%s' "${ARTA_ETC:-/etc/arta-v2ray-gateway}/exclusions.conf"
    fi
}

_excl_fail() {
    ARTA_LAST_ERROR="$*"
    arta_err "$*"
    return 1
}

_excl_kind_valid() {
    case "${1:-}" in
        dst|src|dport|sport|iface) return 0 ;;
        *) return 1 ;;
    esac
}

_excl_valid_id() { [[ "${1:-}" =~ ^E[0-9]{3,6}$ ]]; }

_excl_norm_enabled() {
    case "$(arta_lower "${1:-1}")" in
        1|on|yes|true|enabled)  printf '1' ;;
        0|off|no|false|disabled) printf '0' ;;
        *) return 1 ;;
    esac
}

_excl_norm_port() {
    local p="${1// /}" a b
    [[ "$p" =~ ^[0-9]{1,5}(-[0-9]{1,5})?$ ]] || return 1
    if [[ "$p" == *-* ]]; then
        a="${p%-*}"; b="${p#*-}"
        valid_port "$a" && valid_port "$b" || return 1
        (( 10#$a <= 10#$b )) || return 1
        if (( 10#$a == 10#$b )); then printf '%d' "$((10#$a))"; else printf '%d-%d' "$((10#$a))" "$((10#$b))"; fi
    else
        valid_port "$p" || return 1
        printf '%d' "$((10#$p))"
    fi
}

_excl_norm_addr() {
    local a="$1" py
    if valid_ipv4 "$a"; then printf '%s' "$a"; return 0; fi
    if valid_ipv4_cidr "$a"; then ipv4_cidr_network "$a"; return 0; fi
    a="$(arta_lower "$a")"
    if arta_cmd_exists python3; then
        py="$(python3 -c 'import ipaddress,sys
a=sys.argv[1]
print(a if "/" not in a else str(ipaddress.ip_network(a, strict=False)))' "$a" 2>/dev/null)" || py=""
        if [[ -n "$py" ]]; then printf '%s' "$py"; return 0; fi
    fi
    if valid_ipv6 "$a"; then printf '%s' "$a"; return 0; fi
    if valid_ipv6_cidr "$a"; then printf '%s' "$a"; return 0; fi
    return 1
}

_excl_addr_key() {
    local a="$1"
    if valid_ipv4 "$a"; then printf '%s/32' "$a"; return 0; fi
    if valid_ipv4_cidr "$a"; then ipv4_cidr_network "$a"; return 0; fi
    if valid_ipv6 "$a"; then printf '%s/128' "$(arta_lower "$a")"; return 0; fi
    if valid_ipv6_cidr "$a"; then printf '%s' "$(arta_lower "$a")"; return 0; fi
    return 1
}

# Normalise and validate a record; result is left in the EXCL__* globals.
_excl_normalize_fields() {
    local kind proto port addr iface enabled comment
    kind="$(arta_lower "$(arta_trim "${1:-}")")"
    proto="$(arta_lower "$(arta_trim "${2:-}")")"
    port="$(arta_trim "${3:-}")"
    addr="$(arta_trim "${4:-}")"
    iface="$(arta_trim "${5:-}")"
    enabled="$(arta_trim "${6:-1}")"
    comment="$(arta_trim "${7:-}")"

    _excl_kind_valid "$kind" || {
        ARTA_LAST_ERROR="invalid kind '$kind' (expected: dst src dport sport iface)"
        return 1
    }
    case "$kind" in
        dst|src)
            [[ -z "$port" ]] || { ARTA_LAST_ERROR="$kind exclusions do not take a port"; return 1; }
            [[ -z "$iface" ]] || { ARTA_LAST_ERROR="$kind exclusions do not take an interface"; return 1; }
            if [[ -n "$proto" && "$proto" != "any" ]]; then
                ARTA_LAST_ERROR="$kind exclusions do not take a protocol (got '$proto')"
                return 1
            fi
            proto=""
            [[ -n "$addr" ]] || { ARTA_LAST_ERROR="$kind exclusion requires an IP address or CIDR"; return 1; }
            if [[ "$addr" == */* ]]; then
                valid_ipv4_cidr "$addr" || valid_ipv6_cidr "$addr" || {
                    ARTA_LAST_ERROR="invalid CIDR '$addr'"
                    return 1
                }
            else
                valid_ipv4 "$addr" || valid_ipv6 "$addr" || {
                    ARTA_LAST_ERROR="invalid IP address '$addr'"
                    return 1
                }
            fi
            addr="$(_excl_norm_addr "$addr")" || { ARTA_LAST_ERROR="cannot normalise address '$addr'"; return 1; }
            port=""; iface=""
            ;;
        dport|sport)
            [[ "$proto" == "tcp" || "$proto" == "udp" ]] || {
                ARTA_LAST_ERROR="$kind exclusion requires proto tcp or udp (got '$proto')"
                return 1
            }
            [[ -z "$addr" ]] || { ARTA_LAST_ERROR="$kind exclusions do not take an address"; return 1; }
            [[ -z "$iface" ]] || { ARTA_LAST_ERROR="$kind exclusions do not take an interface"; return 1; }
            port="$(_excl_norm_port "$port")" || { ARTA_LAST_ERROR="invalid port '$port' (expected 1-65535 or low-high)"; return 1; }
            addr=""
            ;;
        iface)
            [[ -z "$proto" && -z "$port" && -z "$addr" ]] || {
                ARTA_LAST_ERROR="iface exclusions take only the interface name"
                return 1
            }
            valid_ifname "$iface" || { ARTA_LAST_ERROR="invalid interface name '$iface'"; return 1; }
            ;;
    esac
    enabled="$(_excl_norm_enabled "$enabled")" || { ARTA_LAST_ERROR="invalid enabled value (expected 0 or 1)"; return 1; }
    valid_comment "$comment" || { ARTA_LAST_ERROR="invalid comment (max 96 chars, single line, no '|')"; return 1; }

    EXCL__KIND="$kind"; EXCL__PROTO="$proto"; EXCL__PORT="$port"
    EXCL__ADDR="$addr"; EXCL__IFACE="$iface"; EXCL__ENABLED="$enabled"
    EXCL__COMMENT="$comment"
    return 0
}

# Structural parse of one stored line. Does not normalise values.
_excl_parse_line() {
    local line="$1"
    [[ "$line" == EXCL\|* ]] || return 1
    IFS='|' read -r EXCL__TAG EXCL__ID EXCL__KIND EXCL__PROTO EXCL__PORT EXCL__ADDR EXCL__IFACE EXCL__ENABLED EXCL__COMMENT EXCL__EXTRA <<<"$line"
    [[ "$EXCL__TAG" == "EXCL" ]] || return 1
    [[ -z "$EXCL__EXTRA" ]] || return 1
    _excl_valid_id "$EXCL__ID" || return 1
    _excl_kind_valid "$EXCL__KIND" || return 1
    [[ "$EXCL__ENABLED" == "0" || "$EXCL__ENABLED" == "1" ]] || return 1
    valid_comment "$EXCL__COMMENT" || return 1
    return 0
}

_excl_load_records() {
    EXCL__LINES=()
    local file line n=0
    file="$(_excl_file)"
    [[ -f "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        line="${line%$'\r'}"
        [[ -z "${line//[[:space:]]/}" ]] && continue
        [[ "$line" == \#* ]] && continue
        if ! _excl_parse_line "$line"; then
            ARTA_LAST_ERROR="malformed exclusion record on line $n of $file"
            arta_err "$ARTA_LAST_ERROR"
            return 1
        fi
        if ! _excl_normalize_fields "$EXCL__KIND" "$EXCL__PROTO" "$EXCL__PORT" "$EXCL__ADDR" "$EXCL__IFACE" "$EXCL__ENABLED" "$EXCL__COMMENT"; then
            ARTA_LAST_ERROR="invalid exclusion record on line $n of $file: $ARTA_LAST_ERROR"
            arta_err "$ARTA_LAST_ERROR"
            return 1
        fi
        EXCL__LINES+=("EXCL|$EXCL__ID|$EXCL__KIND|$EXCL__PROTO|$EXCL__PORT|$EXCL__ADDR|$EXCL__IFACE|$EXCL__ENABLED|$EXCL__COMMENT")
    done <"$file"
    return 0
}

_excl_sorted_lines() {
    (( ${#EXCL__LINES[@]} == 0 )) && return 0
    printf '%s\n' "${EXCL__LINES[@]}" | sort -t'|' -k2.2,2n
}

_excl_next_id() {
    local line id num max=0
    for line in "${EXCL__LINES[@]}"; do
        id="${line#EXCL|}"; id="${id%%|*}"
        num="${id#E}"
        [[ "$num" =~ ^[0-9]+$ ]] || continue
        (( 10#$num > max )) && max=$((10#$num))
    done
    (( max < 999999 )) || return 1
    printf 'E%03d' "$((max + 1))"
}

_excl_write_records() {
    local file dir
    file="$(_excl_file)"
    dir="$(dirname "$file")"
    arta_ensure_dir "$dir" 0750 || { _excl_fail "cannot create directory $dir"; return 1; }
    {
        printf '%s\n' "$EXCL_FILE_HEADER_1"
        printf '%s\n' "$EXCL_FILE_HEADER_2"
        _excl_sorted_lines
    } | arta_atomic_write "$file" 0600 || { _excl_fail "failed to write $file"; return 1; }
    return 0
}

_excl_matches() {
    [[ "$EXCL__KIND" == "$1" && "$EXCL__PROTO" == "$2" && "$EXCL__PORT" == "$3" ]] || return 1
    [[ "$EXCL__IFACE" == "$5" ]] || return 1
    [[ "$(_excl_addr_key "$EXCL__ADDR")" == "$(_excl_addr_key "$4")" ]]
}

# Echo the id of a duplicate record, return 1 when there is none.
_excl_duplicate() {
    local kind="$1" proto="$2" port="$3" addr="$4" iface="$5" skip="${6:-}" line
    for line in "${EXCL__LINES[@]}"; do
        _excl_parse_line "$line" || continue
        [[ -n "$skip" && "$EXCL__ID" == "$skip" ]] && continue
        if _excl_matches "$kind" "$proto" "$port" "$addr" "$iface"; then
            printf '%s' "$EXCL__ID"
            return 0
        fi
    done
    return 1
}

# --- public API ---------------------------------------------------------------

# excl_add <kind> <proto> <port> <address> <iface> <comment>
excl_add() {
    if [[ $# -lt 6 ]]; then
        _excl_fail "usage: excl_add <kind> <proto> <port> <address> <iface> <comment>"
        return 2
    fi
    local raw_kind="$1" raw_proto="$2" raw_port="$3" raw_addr="$4" raw_iface="$5"
    shift 5
    local comment="$*"
    _excl_normalize_fields "$raw_kind" "$raw_proto" "$raw_port" "$raw_addr" "$raw_iface" 1 "$comment" || { arta_err "$ARTA_LAST_ERROR"; return 1; }
    local kind="$EXCL__KIND" proto="$EXCL__PROTO" port="$EXCL__PORT"
    local addr="$EXCL__ADDR" iface="$EXCL__IFACE" comment="$EXCL__COMMENT"
    _excl_load_records || return 1
    local dup id
    dup="$(_excl_duplicate "$kind" "$proto" "$port" "$addr" "$iface")" || dup=""
    if [[ -n "$dup" ]]; then
        _excl_fail "duplicate exclusion (already $dup): kind=$kind proto=$proto port=$port address=$addr iface=$iface"
        return 1
    fi
    id="$(_excl_next_id)" || { _excl_fail "no free exclusion id"; return 1; }
    EXCL__LINES+=("EXCL|$id|$kind|$proto|$port|$addr|$iface|1|$comment")
    _excl_write_records || return 1
    arta_ok "Added exclusion $id ($kind ${addr}${proto:+ $proto}${port:+ $port}${iface:+ $iface})"
    return 0
}

excl_delete() {
    if [[ $# -ne 1 ]]; then _excl_fail "usage: excl_delete <id>"; return 2; fi
    local id="$1" line
    _excl_valid_id "$id" || { _excl_fail "invalid exclusion id '$id' (expected E001)"; return 2; }
    _excl_load_records || return 1
    local -a keep=()
    local found=0
    for line in "${EXCL__LINES[@]}"; do
        _excl_parse_line "$line" || continue
        if [[ "$EXCL__ID" == "$id" ]]; then
            found=1
        else
            keep+=("$line")
        fi
    done
    (( found )) || { _excl_fail "exclusion $id not found"; return 1; }
    EXCL__LINES=("${keep[@]}")
    _excl_write_records || return 1
    arta_ok "Deleted exclusion $id"
    return 0
}

excl_toggle() {
    if [[ $# -ne 1 ]]; then _excl_fail "usage: excl_toggle <id>"; return 2; fi
    local id="$1" line state=1 found=0
    _excl_valid_id "$id" || { _excl_fail "invalid exclusion id '$id'"; return 2; }
    _excl_load_records || return 1
    for line in "${EXCL__LINES[@]}"; do
        _excl_parse_line "$line" || continue
        [[ "$EXCL__ID" == "$id" ]] || continue
        found=1
        if [[ "$EXCL__ENABLED" == "1" ]]; then state=0; fi
    done
    (( found )) || { _excl_fail "exclusion $id not found"; return 1; }
    local -a out=()
    for line in "${EXCL__LINES[@]}"; do
        _excl_parse_line "$line" || { out+=("$line"); continue; }
        if [[ "$EXCL__ID" == "$id" ]]; then
            out+=("EXCL|$EXCL__ID|$EXCL__KIND|$EXCL__PROTO|$EXCL__PORT|$EXCL__ADDR|$EXCL__IFACE|$state|$EXCL__COMMENT")
        else
            out+=("$line")
        fi
    done
    EXCL__LINES=("${out[@]}")
    _excl_write_records || return 1
    if [[ "$state" == "1" ]]; then arta_ok "Exclusion $id enabled"; else arta_ok "Exclusion $id disabled"; fi
    return 0
}

# excl_edit <id> <key=value>...   keys: kind proto port address iface enabled comment
excl_edit() {
    if [[ $# -lt 2 ]]; then _excl_fail "usage: excl_edit <id> <key=value>..."; return 2; fi
    local id="$1"; shift
    _excl_valid_id "$id" || { _excl_fail "invalid exclusion id '$id'"; return 2; }
    _excl_load_records || return 1
    local line found=0
    local cur_kind="" cur_proto="" cur_port="" cur_addr="" cur_iface="" cur_enabled="1" cur_comment=""
    for line in "${EXCL__LINES[@]}"; do
        _excl_parse_line "$line" || continue
        [[ "$EXCL__ID" == "$id" ]] || continue
        found=1
        cur_kind="$EXCL__KIND"; cur_proto="$EXCL__PROTO"; cur_port="$EXCL__PORT"
        cur_addr="$EXCL__ADDR"; cur_iface="$EXCL__IFACE"; cur_enabled="$EXCL__ENABLED"
        cur_comment="$EXCL__COMMENT"
        break
    done
    (( found )) || { _excl_fail "exclusion $id not found"; return 1; }
    local kv key val
    for kv in "$@"; do
        if [[ "$kv" != *=* ]]; then _excl_fail "invalid edit '$kv' (expected key=value)"; return 2; fi
        key="$(arta_lower "$(arta_trim "${kv%%=*}")")"
        val="${kv#*=}"
        case "$key" in
            kind)    cur_kind="$val" ;;
            proto)   cur_proto="$val" ;;
            port)    cur_port="$val" ;;
            address|addr) cur_addr="$val" ;;
            iface)   cur_iface="$val" ;;
            enabled) cur_enabled="$val" ;;
            comment) cur_comment="$val" ;;
            *) _excl_fail "unknown edit key '$key' (kind proto port address iface enabled comment)"; return 2 ;;
        esac
    done
    _excl_normalize_fields "$cur_kind" "$cur_proto" "$cur_port" "$cur_addr" "$cur_iface" "$cur_enabled" "$cur_comment" || { arta_err "$ARTA_LAST_ERROR"; return 1; }
    local kind="$EXCL__KIND" proto="$EXCL__PROTO" port="$EXCL__PORT"
    local addr="$EXCL__ADDR" iface="$EXCL__IFACE" enabled="$EXCL__ENABLED" comment="$EXCL__COMMENT"
    local dup
    dup="$(_excl_duplicate "$kind" "$proto" "$port" "$addr" "$iface" "$id")" || dup=""
    if [[ -n "$dup" ]]; then
        _excl_fail "edit would duplicate exclusion $dup"
        return 1
    fi
    local -a out=()
    for line in "${EXCL__LINES[@]}"; do
        _excl_parse_line "$line" || { out+=("$line"); continue; }
        if [[ "$EXCL__ID" == "$id" ]]; then
            out+=("EXCL|$id|$kind|$proto|$port|$addr|$iface|$enabled|$comment")
        else
            out+=("$line")
        fi
    done
    EXCL__LINES=("${out[@]}")
    _excl_write_records || return 1
    arta_ok "Updated exclusion $id"
    return 0
}

# excl_exists <kind> <proto> <port> <address> <iface>
excl_exists() {
    if [[ $# -ne 5 ]]; then _excl_fail "usage: excl_exists <kind> <proto> <port> <address> <iface>"; return 2; fi
    _excl_normalize_fields "$1" "$2" "$3" "$4" "$5" 1 "" || return 1
    local kind="$EXCL__KIND" proto="$EXCL__PROTO" port="$EXCL__PORT"
    local addr="$EXCL__ADDR" iface="$EXCL__IFACE"
    _excl_load_records || return 1
    _excl_duplicate "$kind" "$proto" "$port" "$addr" "$iface" >/dev/null
}

excl_count() {
    _excl_load_records || return 1
    printf '%d\n' "${#EXCL__LINES[@]}"
}

# excl_list -> id|kind|proto|port|address|iface|comment|enabled
excl_list() {
    _excl_load_records || return 1
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        _excl_parse_line "$line" || continue
        printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "$EXCL__ID" "$EXCL__KIND" "$EXCL__PROTO" "$EXCL__PORT" "$EXCL__ADDR" "$EXCL__IFACE" "$EXCL__COMMENT" "$EXCL__ENABLED"
    done < <(_excl_sorted_lines)
    return 0
}

excl_show() {
    _excl_load_records || return 1
    printf '%-6s %-6s %-5s %-11s %-24s %-10s %-3s %s\n' "ID" "KIND" "PROTO" "PORT" "ADDRESS" "IFACE" "EN" "COMMENT"
    printf '%s\n' "------ ------ ----- ----------- ------------------------ ---------- --- -------------------------"
    local line count=0
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        _excl_parse_line "$line" || continue
        count=$((count + 1))
        printf '%-6s %-6s %-5s %-11s %-24s %-10s %-3s %s\n' \
            "$EXCL__ID" "$EXCL__KIND" "${EXCL__PROTO:--}" "${EXCL__PORT:--}" \
            "${EXCL__ADDR:--}" "${EXCL__IFACE:--}" "$EXCL__ENABLED" "${EXCL__COMMENT:--}"
    done < <(_excl_sorted_lines)
    (( count > 0 )) || printf '%s\n' "  (no exclusions configured)"
    return 0
}

# Enabled records only: kind|proto|port|address|iface|comment
excl_export_nft() {
    _excl_load_records || return 1
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        _excl_parse_line "$line" || continue
        [[ "$EXCL__ENABLED" == "1" ]] || continue
        printf '%s|%s|%s|%s|%s|%s\n' "$EXCL__KIND" "$EXCL__PROTO" "$EXCL__PORT" "$EXCL__ADDR" "$EXCL__IFACE" "$EXCL__COMMENT"
    done < <(_excl_sorted_lines)
    return 0
}

# Enabled records only, same normalised layout as excl_export_nft.
excl_export_ipt() { excl_export_nft; }

# Human readable summary for menus and reports.
excl_render_summary() {
    _excl_load_records || return 1
    local total="${#EXCL__LINES[@]}" enabled=0 line kind
    local -A counts=()
    for line in "${EXCL__LINES[@]}"; do
        _excl_parse_line "$line" || continue
        [[ "$EXCL__ENABLED" == "1" ]] && enabled=$((enabled + 1))
        counts["$EXCL__KIND"]=$(( ${counts["$EXCL__KIND"]:-0} + 1 ))
    done
    printf 'Exclusions: %d total, %d enabled, %d disabled\n' "$total" "$enabled" "$((total - enabled))"
    for kind in $EXCL_KINDS; do
        (( ${counts["$kind"]:-0} > 0 )) && printf '  %-5s %d\n' "$kind" "${counts["$kind"]}"
    done
    return 0
}

# Add the management ports (SSH and 3x-ui panel) when missing. Idempotent.
excl_seed_management() {
    local added=0 ssh_port="${SSH_PORT:-}" panel_port="${PANEL_PORT:-}" api_port="${PANEL_API_PORT:-}"
    if [[ -z "$ssh_port" ]] && declare -F detect_ssh >/dev/null 2>&1; then
        detect_ssh >/dev/null 2>&1 || true
        ssh_port="${SSH_PORT:-}"
    fi
    if ! valid_port "$ssh_port"; then
        [[ -n "$ssh_port" ]] && arta_warn "SSH_PORT '$ssh_port' is invalid; seeding port 22 instead"
        ssh_port=22
    fi
    if ! excl_exists dport tcp "$ssh_port" "" ""; then
        excl_add dport tcp "$ssh_port" "" "" "SSH management port" && added=$((added + 1))
    fi
    if ! valid_port "$panel_port"; then panel_port=""; fi
    if [[ -n "$panel_port" ]] && ! excl_exists dport tcp "$panel_port" "" ""; then
        excl_add dport tcp "$panel_port" "" "" "3x-ui panel port" && added=$((added + 1))
    fi
    if ! valid_port "$api_port"; then api_port=""; fi
    if [[ -n "$api_port" ]] && ! excl_exists dport tcp "$api_port" "" ""; then
        excl_add dport tcp "$api_port" "" "" "3x-ui panel API port" && added=$((added + 1))
    fi
    arta_info "Management exclusions seeded ($added added)"
    return 0
}

: