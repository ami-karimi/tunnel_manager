#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - Xray / 3x-ui discovery and classifier setup
#
# Public functions (see docs/CONTRACT.md section 5):
#   xray_detect               discover install, set XRAY_* / PANEL_* globals
#   xray_summary              human readable detection report
#   xray_uid                  print uid of the running Xray process
#   xray_prepare_classifier   prepare cgroup/uid classifier (system changes)
#   xray_revert_classifier    undo the changes recorded in ARTA_STATE/applied
#   xray_classifier_state     print ready|missing|<detail>
#   xray_mark_snippet         print Xray JSON sockopt.mark fragment
#   xray_verify_mark          verify that marked packets are visible
#   xray_restart              restart the detected service/container
#   xray_health               service + process health
#   xray_listeners            print panel/Xray listening sockets
#
# System objects created by xray_prepare_classifier (all removed by
# xray_revert_classifier):
#   /etc/systemd/system/<XRAY_SLICE>                        (cgroup)
#   /etc/systemd/system/<unit>.d/50-arta-cgroup.conf        (cgroup)
#   system user/group arta-xray                             (uid)
#   /etc/systemd/system/<unit>.d/50-arta-uid.conf           (uid)
#   chown of the detected Xray runtime directories          (uid)
# The uid mode records the previous owners in
#   $ARTA_STATE/applied/xray-owner.map
# and the applied drop-in/slice in
#   $ARTA_STATE/applied/xray-classifier.conf
# ==============================================================================

# --- Resolved state (may be overridden by config.conf) ------------------------
XRAY_KIND="${XRAY_KIND:-unknown}"
XRAY_SERVICE="${XRAY_SERVICE:-}"
XRAY_PANEL_SERVICE="${XRAY_PANEL_SERVICE:-}"
XRAY_BIN="${XRAY_BIN:-}"
XRAY_USER="${XRAY_USER:-}"
XRAY_UID="${XRAY_UID:-}"
XRAY_GROUP="${XRAY_GROUP:-}"
PANEL_PORT="${PANEL_PORT:-}"
PANEL_API_PORT="${PANEL_API_PORT:-}"
PANEL_SERVICE="${PANEL_SERVICE:-}"

# --- Discovery state ----------------------------------------------------------
XRAY_DETECT_DONE=0
XRAY_PID=''
XRAY_PANEL_PID=''
XRAY_PANEL_BIN=''
XRAY_DOCKER_CONTAINERS=''
_XRAY_CGROUP_SUPPORTED=''

ARTA_XRAY_USER='arta-xray'

# Consumed by routing/firewall/menu modules and by subshells they start.
export XRAY_KIND XRAY_SERVICE XRAY_PANEL_SERVICE XRAY_BIN XRAY_USER XRAY_UID
export XRAY_GROUP PANEL_PORT PANEL_API_PORT PANEL_SERVICE
export XRAY_PID XRAY_PANEL_PID XRAY_PANEL_BIN XRAY_DOCKER_CONTAINERS
export XRAY_DETECT_DONE ARTA_LAST_ERROR

# ==============================================================================
# Small helpers
# ==============================================================================
_xray_search_roots() {
    local value="${XRAY_SEARCH_ROOTS:-/usr/local/x-ui /usr/local/3x-ui /opt/3x-ui /etc/x-ui /etc/3x-ui /usr/local/etc/xray /etc/xray /usr/local/bin/xray /usr/bin/xray}"
    local -a roots=()
    read -r -a roots <<< "$value"
    ((${#roots[@]} > 0)) && printf '%s\n' "${roots[@]}"
    return 0
}

_xray_unit_dirs() {
    local value="${XRAY_UNIT_DIRS:-/etc/systemd/system /run/systemd/system /usr/lib/systemd/system /lib/systemd/system}"
    local -a dirs=()
    read -r -a dirs <<< "$value"
    printf '%s\n' "${dirs[@]}"
    return 0
}

_xray_bin_is_xray() {
    local base="${1##*/}"
    base="${base,,}"
    case "$base" in
        xray|xray.exe|xray-linux-*|xray_linux_*|xray-v*) return 0 ;;
    esac
    return 1
}

_xray_bin_is_panel() {
    local base="${1##*/}"
    base="${base,,}"
    case "$base" in
        x-ui|3x-ui|s-ui|mhsanaei|x-ui-linux-*|3x-ui-linux-*|s-ui-linux-*) return 0 ;;
    esac
    return 1
}

xray_parse_execstart() {
    local raw="${1:-}" path=''
    raw="$(arta_trim "$raw")"
    [[ -n "$raw" ]] || return 1
    if [[ "$raw" == *path=* ]]; then
        path="${raw#*path=}"
        path="${path%%[ ;]*}"
    else
        while [[ "$raw" == [-@!+:]?* ]]; do
            raw="${raw:1}"
        done
        path="${raw%%[[:space:]]*}"
    fi
    [[ "$path" == /* ]] || return 1
    printf '%s' "$path"
}

_xray_unit_file() {
    local unit="$1" dir=''
    while IFS= read -r dir; do
        [[ -n "$dir" ]] || continue
        if [[ -f "$dir/$unit" ]]; then
            printf '%s' "$dir/$unit"
            return 0
        fi
    done < <(_xray_unit_dirs)
    return 1
}

xray_find_binaries() {
    local root='' path=''
    while IFS= read -r root; do
        [[ -n "$root" ]] || continue
        if [[ -f "$root" && -x "$root" ]]; then
            if _xray_bin_is_xray "${root##*/}"; then
                printf '%s\n' "$root"
            fi
            continue
        fi
        [[ -d "$root" ]] || continue
        for path in "$root/xray" "$root/xray-linux-"* "$root/bin/xray" "$root/bin/xray-linux-"* "$root/xray/xray"; do
            [[ -f "$path" && -x "$path" ]] || continue
            printf '%s\n' "$path"
        done
    done < <(_xray_search_roots) | awk '!seen[$0]++'
}

xray_find_panel_binaries() {
    local root='' path=''
    while IFS= read -r root; do
        [[ -n "$root" ]] || continue
        if [[ -f "$root" && -x "$root" ]]; then
            if _xray_bin_is_panel "${root##*/}"; then
                printf '%s\n' "$root"
            fi
            continue
        fi
        [[ -d "$root" ]] || continue
        for path in "$root/x-ui" "$root/3x-ui" "$root/s-ui" "$root/x-ui-linux-"* "$root/3x-ui-linux-"*; do
            [[ -f "$path" && -x "$path" ]] || continue
            printf '%s\n' "$path"
        done
    done < <(_xray_search_roots) | awk '!seen[$0]++'
}

_xray_unit_names() {
    local dir='' file='' base='' low=''
    {
        if arta_cmd_exists systemctl; then
            systemctl list-unit-files --type=service,socket --no-legend 2>/dev/null | awk '{print $1}'
        fi
        while IFS= read -r dir; do
            [[ -d "$dir" ]] || continue
            for file in "$dir"/*.service "$dir"/*.socket; do
                [[ -e "$file" ]] || continue
                printf '%s\n' "${file##*/}"
            done
        done < <(_xray_unit_dirs)
    } | while IFS= read -r base; do
        low="${base,,}"
        case "$low" in
            *@.*) continue ;;
            x-ui*|3x-ui*|xray*|s-ui*|mhsanaei*) printf '%s\n' "$base" ;;
        esac
    done | sort -u
}

_xray_unit_active() {
    local unit="$1"
    arta_has_systemd || return 1
    systemctl is-active --quiet "$unit" 2>/dev/null
}

_xray_unit_execstart() {
    local unit="$1" raw='' file=''
    if arta_has_systemd; then
        raw="$(systemctl show -p ExecStart --value "$unit" 2>/dev/null)" || raw=''
        if [[ -n "$raw" ]]; then
            xray_parse_execstart "$raw"
            return $?
        fi
    fi
    file="$(_xray_unit_file "$unit")" || return 1
    raw="$(grep -m1 -E '^[[:space:]]*ExecStart[[:space:]]*=' "$file" 2>/dev/null)" || raw=''
    [[ -n "$raw" ]] || return 1
    xray_parse_execstart "${raw#*=}"
}

_xray_unit_prop() {
    local unit="$1" prop="$2" value='' file=''
    if arta_has_systemd; then
        value="$(systemctl show -p "$prop" --value "$unit" 2>/dev/null)" || value=''
    fi
    if [[ -z "$value" ]]; then
        file="$(_xray_unit_file "$unit")" || return 0
        value="$(sed -n -E "s/^[[:space:]]*${prop}[[:space:]]*=[[:space:]]*//p" "$file" 2>/dev/null | head -n 1)" || value=''
    fi
    printf '%s' "$value"
}

_xray_unit_mainpid() {
    local unit="$1" pid=''
    if arta_has_systemd; then
        pid="$(systemctl show -p MainPID --value "$unit" 2>/dev/null)" || pid=''
    fi
    [[ "$pid" =~ ^[0-9]+$ && "$pid" != '0' ]] || pid=''
    printf '%s' "$pid"
}

# ==============================================================================
# Process discovery (no assumptions about the binary path)
# ==============================================================================
_xray_proc_dir() { printf '%s' "${XRAY_PROC_DIR:-/proc}"; }

_xray_proc_args() {
    local pid="$1" arg='' file=''
    file="$(_xray_proc_dir)/$pid/cmdline"
    [[ -r "$file" ]] || return 1
    while IFS= read -r -d '' arg; do
        printf '%s\n' "$arg"
    done < "$file" 2>/dev/null
    return 0
}

_xray_proc_first_arg() {
    local pid="$1" first='' arg='' file=''
    file="$(_xray_proc_dir)/$pid/cmdline"
    [[ -r "$file" ]] || return 0
    while IFS= read -r -d '' arg; do
        first="$arg"
        break
    done < "$file" 2>/dev/null
    printf '%s' "$first"
}

_xray_proc_exe() {
    local pid="$1" exe=''
    exe="$(readlink -f "$(_xray_proc_dir)/$pid/exe" 2>/dev/null)" || exe=''
    printf '%s' "$exe"
}

_xray_proc_list() {
    local dir='' pid='' first='' base='' exe='' exebase='' role=''
    for dir in "$(_xray_proc_dir)"/[0-9]*; do
        [[ -d "$dir" ]] || continue
        pid="${dir##*/}"
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        first="$(_xray_proc_first_arg "$pid")"
        base="${first##*/}"
        base="${base,,}"
        exe="$(_xray_proc_exe "$pid")"
        exebase="${exe##*/}"
        exebase="${exebase,,}"
        role=''
        if _xray_bin_is_xray "$base" || _xray_bin_is_xray "$exebase"; then
            role='xray'
        elif _xray_bin_is_panel "$base" || _xray_bin_is_panel "$exebase"; then
            role='panel'
        fi
        [[ -n "$role" ]] || continue
        printf '%s|%s|%s|%s\n' "$role" "$pid" "${exe:-$first}" "$first"
    done
    return 0
}

_xray_running_pid() {
    local role='' pid='' path='' first=''
    while IFS='|' read -r role pid path first; do
        [[ "$role" == 'xray' ]] || continue
        printf '%s' "$pid"
        return 0
    done < <(_xray_proc_list)
    return 1
}

_xray_panel_pid() {
    local role='' pid='' path='' first=''
    while IFS='|' read -r role pid path first; do
        [[ "$role" == 'panel' ]] || continue
        printf '%s' "$pid"
        return 0
    done < <(_xray_proc_list)
    return 1
}

_xray_read_uid() {
    local pid="$1" uid=''
    if [[ -r "$(_xray_proc_dir)/$pid/status" ]]; then
        uid="$(awk '/^Uid:/ {print $2; exit}' "$(_xray_proc_dir)/$pid/status" 2>/dev/null)" || uid=''
    fi
    [[ "$uid" =~ ^[0-9]+$ ]] || uid=''
    printf '%s' "$uid"
}

_xray_proc_cgroup() {
    local pid="$1" path=''
    if [[ -r "$(_xray_proc_dir)/$pid/cgroup" ]]; then
        path="$(awk -F: '$1 == 0 {print $3; exit}' "$(_xray_proc_dir)/$pid/cgroup" 2>/dev/null)" || path=''
    fi
    printf '%s' "$path"
}

_xray_uid_name() {
    local uid="$1" name=''
    name="$(getent passwd "$uid" 2>/dev/null | cut -d: -f1)" || name=''
    if [[ -z "$name" ]]; then
        name="$(id -nu "$uid" 2>/dev/null)" || name=''
    fi
    printf '%s' "$name"
}

_xray_gid_name() {
    local gid="$1" name=''
    name="$(getent group "$gid" 2>/dev/null | cut -d: -f1)" || name=''
    if [[ -z "$name" ]]; then
        name="$(id -ng "$gid" 2>/dev/null)" || name=''
    fi
    printf '%s' "$name"
}

_xray_user_uid() {
    local user="$1" uid=''
    [[ -n "$user" ]] || return 1
    uid="$(getent passwd "$user" 2>/dev/null | cut -d: -f3)" || uid=''
    [[ "$uid" =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$uid"
}

_xray_user_gid() {
    local user="$1" gid=''
    [[ -n "$user" ]] || return 1
    gid="$(id -g "$user" 2>/dev/null)" || gid=''
    [[ "$gid" =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$gid"
}

_xray_user_group() {
    local user="$1" group=''
    [[ -n "$user" ]] || return 1
    group="$(id -gn "$user" 2>/dev/null)" || group=''
    if [[ -z "$group" ]]; then
        group="$(_xray_gid_name "$(_xray_user_gid "$user")")"
    fi
    printf '%s' "$group"
}

_xray_pid_owner() {
    local pid="$1" user=''
    user="$(ps -o user= -p "$pid" 2>/dev/null)" || user=''
    user="$(arta_trim "$user")"
    printf '%s' "$user"
}

# ==============================================================================
# Service files, ports and config files
# ==============================================================================
_xray_ss_lines() {
    if ! arta_cmd_exists ss; then
        return 0
    fi
    ss -H -lntup 2>/dev/null || true
}

_xray_http_ports_for_pid() {
    local pid="$1" line='' localaddr='' port=''
    [[ -n "$pid" ]] || return 0
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        [[ "$line" == *"pid=$pid,"* ]] || continue
        localaddr="$(printf '%s\n' "$line" | awk '{for (i = 1; i <= NF; i++) if ($i ~ /:[0-9]+$/) {print $i; exit}}')"
        port="${localaddr##*:}"
        [[ "$port" =~ ^[0-9]+$ ]] || continue
        printf '%s\n' "$port"
    done < <(_xray_ss_lines) | sort -un
}

_xray_loopback_ports_for_pid() {
    local pid="$1" line='' localaddr='' addr='' port=''
    [[ -n "$pid" ]] || return 0
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        [[ "$line" == *"pid=$pid,"* ]] || continue
        localaddr="$(printf '%s\n' "$line" | awk '{for (i = 1; i <= NF; i++) if ($i ~ /:[0-9]+$/) {print $i; exit}}')"
        addr="${localaddr%:*}"
        addr="${addr#[}"
        addr="${addr%]}"
        case "$addr" in
            127.*|::1|localhost) ;;
            *) continue ;;
        esac
        port="${localaddr##*:}"
        [[ "$port" =~ ^[0-9]+$ ]] || continue
        printf '%s\n' "$port"
    done < <(_xray_ss_lines) | sort -un
}

_xray_find_panel_db() {
    local root='' path=''
    while IFS= read -r root; do
        [[ -n "$root" ]] || continue
        if [[ -f "$root" ]]; then
            root="$(dirname "$root")"
        fi
        for path in "$root/x-ui.db" "$root/3x-ui.db" "$root/db/x-ui.db" "$root/db/3x-ui.db"; do
            if [[ -r "$path" ]]; then
                printf '%s' "$path"
                return 0
            fi
        done
    done < <(_xray_search_roots)
    if [[ -n "${XRAY_PANEL_BIN:-}" ]]; then
        root="$(dirname "$XRAY_PANEL_BIN")"
        for path in "$root/x-ui.db" "$root/../x-ui.db"; do
            if [[ -r "$path" ]]; then
                printf '%s' "$path"
                return 0
            fi
        done
    fi
    return 1
}

_xray_db_setting() {
    local db="$1" key="$2" value=''
    [[ -n "$db" && -r "$db" ]] || return 1
    arta_cmd_exists sqlite3 || return 1
    value="$(sqlite3 -readonly "$db" "SELECT value FROM settings WHERE key='$key' LIMIT 1;" 2>/dev/null)" || value=''
    [[ -n "$value" ]] || return 1
    printf '%s' "$value"
}

_xray_panel_port_from_db() {
    local db='' value=''
    db="$(_xray_find_panel_db)" || return 0
    value="$(_xray_db_setting "$db" webPort)" || value=''
    [[ "$value" =~ ^[0-9]+$ ]] || value=''
    printf '%s' "$value"
}

_xray_find_configs() {
    local root='' path=''
    {
        while IFS= read -r root; do
            [[ -n "$root" ]] || continue
            if [[ -f "$root" ]]; then
                root="$(dirname "$root")"
            fi
            for path in "$root/config.json" "$root/bin/config.json" "$root/xray/config.json" "$root/conf/config.json"; do
                [[ -r "$path" ]] && printf '%s\n' "$path"
            done
        done < <(_xray_search_roots)
        if [[ -n "${XRAY_BIN:-}" ]]; then
            path="$(dirname "$XRAY_BIN")/config.json"
            [[ -r "$path" ]] && printf '%s\n' "$path"
        fi
    } | awk '!seen[$0]++'
    return 0
}

_xray_config_from_proc() {
    local pid="$1" arg='' prev='' candidate=''
    [[ -n "$pid" ]] || return 1
    while IFS= read -r arg; do
        case "$prev" in
            -config|-c|-confdir)
                candidate="$arg"
                prev=''
                continue
                ;;
        esac
        case "$arg" in
            -config=*|-c=*) candidate="${arg#*=}" ;;
            *.json) [[ -r "$arg" ]] && candidate="$arg" ;;
        esac
        prev="$arg"
    done < <(_xray_proc_args "$pid")
    [[ -n "$candidate" ]] || return 1
    if [[ -d "$candidate" ]]; then
        candidate="$candidate/config.json"
    fi
    [[ -r "$candidate" ]] || return 1
    printf '%s' "$candidate"
}

_xray_json_api_port() {
    local config="$1" port=''
    [[ -r "$config" ]] || return 1
    if arta_cmd_exists jq; then
        port="$(jq -r '((.api.tag // "api")) as $t | (.inbounds // [])[] | select((.tag // "") == $t) | .port // empty' "$config" 2>/dev/null | head -n 1)" || port=''
        if [[ -z "$port" ]]; then
            port="$(jq -r '(.inbounds // [])[] | select(.protocol == "dokodemo-door") | select(((.listen // "") == "127.0.0.1") or ((.listen // "") == "::1") or ((.listen // "") == "localhost")) | .port // empty' "$config" 2>/dev/null | head -n 1)" || port=''
        fi
    elif arta_cmd_exists python3; then
        port="$(python3 - "$config" <<'PY' 2>/dev/null
import json
import sys
try:
    with open(sys.argv[1], encoding='utf-8') as handle:
        config = json.load(handle)
except Exception:
    sys.exit(0)
tag = (config.get('api') or {}).get('tag') or 'api'
for inbound in config.get('inbounds') or []:
    if inbound.get('tag') == tag and isinstance(inbound.get('port'), int):
        print(inbound['port'])
        sys.exit(0)
for inbound in config.get('inbounds') or []:
    listen = str(inbound.get('listen') or '')
    if inbound.get('protocol') == 'dokodemo-door' and listen in ('127.0.0.1', '::1', 'localhost'):
        if isinstance(inbound.get('port'), int):
            print(inbound['port'])
            break
PY
)" || port=''
    fi
    [[ "$port" =~ ^[0-9]+$ ]] || port=''
    printf '%s' "$port"
}

_xray_api_port_for_pid() {
    local pid="$1" config='' port=''
    config="$(_xray_config_from_proc "$pid")" || config=''
    if [[ -z "$config" ]]; then
        config="$(_xray_find_configs | head -n 1)" || config=''
    fi
    if [[ -n "$config" ]]; then
        port="$(_xray_json_api_port "$config")" || port=''
    fi
    if [[ -z "$port" ]]; then
        port="$(_xray_loopback_ports_for_pid "$pid" | head -n 1)" || port=''
    fi
    [[ "$port" =~ ^[0-9]+$ ]] || port=''
    printf '%s' "$port"
}

_xray_docker_containers() {
    [[ "${XRAY_DOCKER:-1}" == '1' ]] || return 0
    arta_cmd_exists docker || return 0
    local id='' image='' name='' low=''
    while IFS='|' read -r id image name; do
        [[ -n "$id" ]] || continue
        low="${image,,} ${name,,}"
        case "$low" in
            *3x-ui*|*x-ui*|*xui*|*xray*|*s-ui*|*mhsanaei*) printf '%s|%s|%s\n' "$id" "$image" "$name" ;;
        esac
    done < <(docker ps --format '{{.ID}}|{{.Image}}|{{.Names}}' 2>/dev/null)
    return 0
}

# ==============================================================================
# Main discovery
# ==============================================================================
_xray_reset_state() {
    XRAY_PID=''
    XRAY_PANEL_PID=''
    XRAY_PANEL_BIN=''
    XRAY_DOCKER_CONTAINERS=''
    XRAY_KIND='unknown'
    XRAY_SERVICE=''
    XRAY_PANEL_SERVICE=''
    PANEL_SERVICE=''
    XRAY_BIN=''
    XRAY_USER=''
    XRAY_UID=''
    XRAY_GROUP=''
    PANEL_PORT=''
    PANEL_API_PORT=''
}

_xray_discover() {
    _xray_reset_state
    local unit='' low='' role='' pid='' path='' first=''
    local first_panel='' first_xray='' active_panel='' active_xray='' exec_bin=''
    local -a units=()
    while IFS= read -r unit; do
        [[ -n "$unit" ]] && units+=("$unit")
    done < <(_xray_unit_names)
    for unit in "${units[@]}"; do
        low="${unit,,}"
        case "$low" in
            x-ui*|3x-ui*|s-ui*|mhsanaei*)
                [[ -n "$first_panel" ]] || first_panel="$unit"
                if [[ -z "$active_panel" ]] && _xray_unit_active "$unit"; then active_panel="$unit"; fi
                ;;
            xray*)
                [[ -n "$first_xray" ]] || first_xray="$unit"
                if [[ -z "$active_xray" ]] && _xray_unit_active "$unit"; then active_xray="$unit"; fi
                ;;
        esac
    done
    XRAY_PANEL_SERVICE="${active_panel:-$first_panel}"
    if [[ -n "$XRAY_PANEL_SERVICE" ]]; then
        PANEL_SERVICE="$XRAY_PANEL_SERVICE"
        XRAY_SERVICE="$XRAY_PANEL_SERVICE"
        exec_bin="$(_xray_unit_execstart "$XRAY_PANEL_SERVICE")" || exec_bin=''
        XRAY_PANEL_BIN="$exec_bin"
        XRAY_USER="$(_xray_unit_prop "$XRAY_PANEL_SERVICE" User)"
        XRAY_GROUP="$(_xray_unit_prop "$XRAY_PANEL_SERVICE" Group)"
    else
        XRAY_SERVICE="${active_xray:-$first_xray}"
        if [[ -n "$XRAY_SERVICE" ]]; then
            exec_bin="$(_xray_unit_execstart "$XRAY_SERVICE")" || exec_bin=''
            if _xray_bin_is_xray "${exec_bin##*/}"; then
                XRAY_BIN="$exec_bin"
            else
                XRAY_PANEL_BIN="$exec_bin"
            fi
            XRAY_USER="$(_xray_unit_prop "$XRAY_SERVICE" User)"
            XRAY_GROUP="$(_xray_unit_prop "$XRAY_SERVICE" Group)"
        fi
    fi
    while IFS='|' read -r role pid path first; do
        case "$role" in
            xray)
                if [[ -z "$XRAY_PID" ]]; then
                    XRAY_PID="$pid"
                    [[ -n "$XRAY_BIN" ]] || XRAY_BIN="$path"
                fi
                ;;
            panel)
                if [[ -z "$XRAY_PANEL_PID" ]]; then
                    XRAY_PANEL_PID="$pid"
                    [[ -n "$XRAY_PANEL_BIN" ]] || XRAY_PANEL_BIN="$path"
                fi
                ;;
        esac
    done < <(_xray_proc_list)
    if [[ -z "$XRAY_BIN" && -n "$XRAY_PANEL_BIN" ]]; then
        local panel_dir=''
        panel_dir="$(dirname "$XRAY_PANEL_BIN")"
        for path in "$panel_dir/bin/xray" "$panel_dir/bin/xray-linux-"* "$panel_dir/xray" "$panel_dir/xray-linux-"*; do
            if [[ -f "$path" && -x "$path" ]]; then
                XRAY_BIN="$path"
                break
            fi
        done
    fi
    if [[ -z "$XRAY_BIN" ]]; then
        XRAY_BIN="$(xray_find_binaries | head -n 1)" || XRAY_BIN=''
    fi
    if [[ -z "$XRAY_PANEL_BIN" ]]; then
        XRAY_PANEL_BIN="$(xray_find_panel_binaries | head -n 1)" || XRAY_PANEL_BIN=''
    fi
    if [[ -n "$XRAY_PANEL_SERVICE" ]]; then
        low="${XRAY_PANEL_SERVICE}${XRAY_PANEL_BIN}"
        low="${low,,}"
        case "$low" in
            *3x-ui*|*3-x-ui*|*mhsanaei*) XRAY_KIND='3x-ui' ;;
            *s-ui*) XRAY_KIND='s-ui' ;;
            *x-ui*|*xui*) XRAY_KIND='x-ui' ;;
            *) XRAY_KIND='panel' ;;
        esac
    elif [[ -n "$XRAY_SERVICE" ]]; then
        XRAY_KIND='xray'
    elif [[ -n "$XRAY_PANEL_BIN" ]]; then
        low="${XRAY_PANEL_BIN}"
        low="${low,,}"
        case "$low" in
            *3x-ui*|*3-x-ui*|*mhsanaei*) XRAY_KIND='3x-ui' ;;
            *s-ui*) XRAY_KIND='s-ui' ;;
            *x-ui*|*xui*) XRAY_KIND='x-ui' ;;
            *) XRAY_KIND='panel' ;;
        esac
    elif [[ -n "$XRAY_BIN" || -n "$XRAY_PID" ]]; then
        XRAY_KIND='xray'
    else
        XRAY_KIND='unknown'
    fi
    XRAY_DOCKER_CONTAINERS="$(_xray_docker_containers)" || XRAY_DOCKER_CONTAINERS=''
    if [[ "$XRAY_KIND" == 'unknown' && -n "$XRAY_DOCKER_CONTAINERS" ]]; then
        XRAY_KIND='docker'
    fi
    # Resolve identity: process first, then unit User=, then binary owner.
    local proc_uid='' proc_user='' owner_uid='' owner_gid=''
    if [[ -n "$XRAY_PID" ]]; then
        proc_uid="$(_xray_read_uid "$XRAY_PID")"
    fi
    if [[ -z "$proc_uid" && -n "$XRAY_PANEL_PID" ]]; then
        proc_uid="$(_xray_read_uid "$XRAY_PANEL_PID")"
    fi
    if [[ -n "$proc_uid" ]]; then
        XRAY_UID="$proc_uid"
        proc_user="$(_xray_pid_owner "${XRAY_PID:-$XRAY_PANEL_PID}")"
        [[ -n "$proc_user" ]] || proc_user="$(_xray_uid_name "$proc_uid")"
        XRAY_USER="$proc_user"
        XRAY_GROUP="$(_xray_user_group "$XRAY_USER")"
    fi
    if [[ -z "$XRAY_UID" && -n "${XRAY_USER:-}" ]]; then
        XRAY_UID="$(_xray_user_uid "$XRAY_USER")" || XRAY_UID=''
    fi
    if [[ -z "$XRAY_USER" && -n "${XRAY_UID:-}" ]]; then
        XRAY_USER="$(_xray_uid_name "$XRAY_UID")"
    fi
    if [[ -z "$XRAY_GROUP" && -n "${XRAY_USER:-}" ]]; then
        XRAY_GROUP="$(_xray_user_group "$XRAY_USER")"
    fi
    if [[ -z "$XRAY_UID" && -n "${XRAY_BIN:-}" ]]; then
        owner_uid="$(stat -c '%u' "$XRAY_BIN" 2>/dev/null)" || owner_uid=''
        owner_gid="$(stat -c '%g' "$XRAY_BIN" 2>/dev/null)" || owner_gid=''
        if [[ "$owner_uid" =~ ^[0-9]+$ ]]; then
            XRAY_UID="$owner_uid"
            [[ -n "$XRAY_USER" ]] || XRAY_USER="$(_xray_uid_name "$owner_uid")"
        fi
        if [[ "$owner_gid" =~ ^[0-9]+$ && -z "$XRAY_GROUP" ]]; then
            XRAY_GROUP="$(_xray_gid_name "$owner_gid")"
        fi
    fi
    if [[ -z "$XRAY_UID" && -n "${XRAY_PANEL_BIN:-}" ]]; then
        owner_uid="$(stat -c '%u' "$XRAY_PANEL_BIN" 2>/dev/null)" || owner_uid=''
        owner_gid="$(stat -c '%g' "$XRAY_PANEL_BIN" 2>/dev/null)" || owner_gid=''
        if [[ "$owner_uid" =~ ^[0-9]+$ ]]; then
            XRAY_UID="$owner_uid"
            [[ -n "$XRAY_USER" ]] || XRAY_USER="$(_xray_uid_name "$owner_uid")"
        fi
        if [[ "$owner_gid" =~ ^[0-9]+$ && -z "$XRAY_GROUP" ]]; then
            XRAY_GROUP="$(_xray_gid_name "$owner_gid")"
        fi
    fi
    # Ports.
    local panel_pid='' xray_pid=''
    panel_pid="${XRAY_PANEL_PID:-}"
    [[ -n "$panel_pid" ]] || panel_pid="$(_xray_unit_mainpid "${XRAY_PANEL_SERVICE:-}")"
    xray_pid="${XRAY_PID:-}"
    local panel_port='' api_port=''
    panel_port="$(_xray_http_ports_for_pid "$panel_pid" | head -n 1)" || panel_port=''
    [[ -n "$panel_port" ]] || panel_port="$(_xray_panel_port_from_db)"
    api_port="$(_xray_api_port_for_pid "$xray_pid")"
    if valid_port "$panel_port"; then PANEL_PORT="$panel_port"; else PANEL_PORT=''; fi
    if valid_port "$api_port"; then PANEL_API_PORT="$api_port"; else PANEL_API_PORT=''; fi
    XRAY_DETECT_DONE=1
    if [[ "$XRAY_KIND" == 'unknown' ]]; then
        ARTA_LAST_ERROR='Xray installation was not found'
        return 1
    fi
    return 0
}

_xray_persist_kv() {
    local key="$1" value="$2"
    [[ -n "$value" ]] || return 0
    if ! arta_config_set "$key" "$value"; then
        arta_warn "Could not persist $key='$value'"
        return 1
    fi
    return 0
}

_xray_persist_detection() {
    if [[ "${XRAY_KIND:-unknown}" == 'unknown' ]]; then
        return 0
    fi
    if ! arta_config_ensure_files; then
        arta_warn "Could not create configuration files under $ARTA_ETC"
        return 1
    fi
    local rc=0
    _xray_persist_kv XRAY_KIND "$XRAY_KIND" || rc=1
    _xray_persist_kv XRAY_SERVICE "$XRAY_SERVICE" || rc=1
    _xray_persist_kv PANEL_SERVICE "$PANEL_SERVICE" || rc=1
    _xray_persist_kv XRAY_BIN "$XRAY_BIN" || rc=1
    _xray_persist_kv XRAY_USER "$XRAY_USER" || rc=1
    _xray_persist_kv XRAY_GROUP "$XRAY_GROUP" || rc=1
    if [[ "$XRAY_UID" =~ ^[0-9]+$ ]]; then
        _xray_persist_kv XRAY_UID "$XRAY_UID" || rc=1
    fi
    if valid_port "$PANEL_PORT"; then
        _xray_persist_kv PANEL_PORT "$PANEL_PORT" || rc=1
    fi
    if valid_port "$PANEL_API_PORT"; then
        _xray_persist_kv PANEL_API_PORT "$PANEL_API_PORT" || rc=1
    fi
    return "$rc"
}

xray_detect() {
    local rc=0
    _xray_discover || rc=1
    if (( rc == 0 )); then
        _xray_persist_detection || arta_warn 'Xray detection results could not be persisted'
    fi
    return "$rc"
}

# ==============================================================================
# Reports
# ==============================================================================
xray_summary() {
    if [[ "${XRAY_DETECT_DONE:-0}" != '1' ]]; then
        _xray_discover || true
    fi
    local state='' classifier=''
    classifier="$(_xray_effective_classifier)"
    state="$(xray_classifier_state 2>/dev/null)" || true
    printf 'Xray discovery summary\n'
    if [[ "${XRAY_KIND:-unknown}" == 'unknown' ]]; then
        printf '  %-20s %s\n' 'Status' 'not found'
        printf '  %-20s %s\n' 'Xray binary' 'not found'
        printf '  %-20s %s\n' 'Service' 'not found'
        printf '\nXray was not found on this system. To continue, provide one of the following:\n'
        printf '  1. a systemd unit whose name matches x-ui, 3x-ui, xray, xray-*, s-ui or mhsanaei\n'
        printf '  2. an Xray binary in a standard location such as /usr/local/bin/xray,\n'
        printf '     /usr/local/x-ui/bin/xray-linux-* or /usr/local/etc/xray, or set XRAY_BIN;\n'
        printf '  3. a running Xray process (the process scan reads /proc/*/cmdline).\n'
        printf 'Container installs are detected through docker ps but cannot use the uid or\n'
        printf 'cgroup classifier: the container runs in its own cgroup outside the systemd\n'
        printf 'slice we can create, and its process UID usually maps to root or an arbitrary\n'
        printf 'host UID, so neither a dedicated service user nor a cgroupv2 match can be\n'
        printf 'applied from the host. Use CLASSIFIER=xray-mark for containers.\n'
        if [[ -n "${XRAY_DOCKER_CONTAINERS:-}" ]]; then
            printf '  %-20s\n' 'Docker containers'
            printf '%s\n' "$XRAY_DOCKER_CONTAINERS" | while IFS='|' read -r id image name; do
                printf '    %s (%s) id=%s\n' "$name" "$image" "$id"
            done
        fi
        printf '  %-20s %s\n' 'Classifier' "$classifier ($state)"
        return 0
    fi
    printf '  %-20s %s\n' 'Status' 'found'
    printf '  %-20s %s\n' 'Installation kind' "$XRAY_KIND"
    printf '  %-20s %s\n' 'Xray binary' "${XRAY_BIN:-not found}"
    printf '  %-20s %s\n' 'Panel binary' "${XRAY_PANEL_BIN:-not applicable}"
    printf '  %-20s %s\n' 'Service' "${XRAY_SERVICE:-not detected}"
    printf '  %-20s %s\n' 'Panel service' "${XRAY_PANEL_SERVICE:-not detected}"
    if [[ -n "${XRAY_PID:-}" ]]; then
        printf '  %-20s %s\n' 'Process' "pid $XRAY_PID (user ${XRAY_USER:-?} uid ${XRAY_UID:-?})"
    else
        printf '  %-20s %s\n' 'Process' 'not running'
    fi
    printf '  %-20s %s\n' 'Panel port' "${PANEL_PORT:-not detected}"
    printf '  %-20s %s\n' 'Panel API port' "${PANEL_API_PORT:-not detected}"
    printf '  %-20s %s\n' 'Classifier' "$classifier ($state)"
    if [[ -n "${XRAY_DOCKER_CONTAINERS:-}" ]]; then
        printf '  %-20s\n' 'Docker containers'
        printf '%s\n' "$XRAY_DOCKER_CONTAINERS" | while IFS='|' read -r id image name; do
            printf '    %s (%s) id=%s\n' "$name" "$image" "$id"
        done
        printf 'Docker installs cannot use uid/cgroup classification: the container cgroup is\n'
        printf 'outside the systemd slice we can create and its UID is shared with the host.\n'
        printf 'Use CLASSIFIER=xray-mark for container installs.\n'
    fi
    return 0
}

xray_uid() {
    local pid="${XRAY_PID:-}" uid=''
    if [[ -z "$pid" || ! -r "$(_xray_proc_dir)/$pid/status" ]]; then
        pid="$(_xray_running_pid)" || pid=''
        XRAY_PID="$pid"
    fi
    if [[ -n "$pid" ]]; then
        uid="$(_xray_read_uid "$pid")"
    fi
    if [[ "$uid" =~ ^[0-9]+$ ]]; then
        printf '%s' "$uid"
        return 0
    fi
    ARTA_LAST_ERROR='No running Xray process was found'
    return 1
}

# ==============================================================================
# Classifier selection and preparation
# ==============================================================================
_xray_cgroup_supported() {
    [[ "${_XRAY_CGROUP_SUPPORTED:-}" == 'yes' ]] && return 0
    arta_has_systemd || return 1
    [[ -f /sys/fs/cgroup/cgroup.controllers ]] || return 1
    if declare -F _detect_nft_cgroupv2_ok >/dev/null 2>&1; then
        _detect_nft_cgroupv2_ok && _XRAY_CGROUP_SUPPORTED='yes'
    elif arta_cmd_exists nft; then
        _XRAY_CGROUP_SUPPORTED='yes'
    fi
    [[ "${_XRAY_CGROUP_SUPPORTED:-}" == 'yes' ]]
}

_xray_effective_classifier() {
    local configured="${CLASSIFIER:-auto}"
    case "$configured" in
        auto)
            if arta_has_systemd && _xray_cgroup_supported; then
                printf 'cgroup'
            elif arta_has_systemd; then
                printf 'uid'
            else
                printf 'xray-mark'
            fi
            ;;
        *) printf '%s' "$configured" ;;
    esac
}

xray_classifier_state() {
    if [[ "${XRAY_DETECT_DONE:-0}" != '1' ]]; then
        _xray_discover || true
    fi
    local classifier='' slice='' pid='' cg='' pid_uid='' target_uid=''
    classifier="$(_xray_effective_classifier)"
    case "$classifier" in
        none)
            printf 'ready|classifier is disabled (CLASSIFIER=none)\n'
            return 0
            ;;
        cgroup)
            slice="${XRAY_SLICE:-arta-xray.slice}"
            if ! arta_has_systemd; then
                printf 'missing|systemd is not running, cgroup slices are unavailable (containers must use xray-mark)\n'
                return 1
            fi
            pid="$(_xray_running_pid)" || pid=''
            if [[ -z "$pid" ]]; then
                printf 'missing|no running Xray process was found\n'
                return 1
            fi
            cg="$(_xray_proc_cgroup "$pid")"
            if [[ -n "$cg" && "/$cg/" == *"/$slice/"* ]]; then
                printf 'ready|Xray (pid %s) runs in %s (%s)\n' "$pid" "$slice" "$cg"
                return 0
            fi
            printf 'missing|Xray (pid %s) cgroup is %s, not inside %s; run xray_prepare_classifier\n' "$pid" "${cg:-unknown}" "$slice"
            return 1
            ;;
        uid)
            pid="$(_xray_running_pid)" || pid=''
            if [[ -z "$pid" ]]; then
                printf 'missing|no running Xray process was found\n'
                return 1
            fi
            pid_uid="$(_xray_read_uid "$pid")"
            target_uid="$(_xray_user_uid "$ARTA_XRAY_USER")" || target_uid=''
            [[ -n "$target_uid" ]] || target_uid="${XRAY_UID:-}"
            if [[ -n "$target_uid" && "$pid_uid" == "$target_uid" && "$pid_uid" != '0' ]]; then
                printf 'ready|Xray (pid %s) runs as uid %s\n' "$pid" "$pid_uid"
                return 0
            fi
            if [[ "$pid_uid" == '0' ]]; then
                printf 'missing|Xray (pid %s) runs as root; a dedicated service user is required\n' "$pid"
            else
                printf 'missing|Xray (pid %s) runs as uid %s, expected %s; run xray_prepare_classifier\n' "$pid" "$pid_uid" "${target_uid:-unknown}"
            fi
            return 1
            ;;
        xray-mark)
            pid="$(_xray_running_pid)" || pid=''
            if [[ -n "$pid" ]]; then
                printf 'ready|Xray (pid %s) sets sockopt.mark itself; verify with xray_verify_mark\n' "$pid"
                return 0
            fi
            printf 'missing|no running Xray process was found\n'
            return 1
            ;;
        *)
            printf 'missing|unknown classifier %s\n' "$classifier"
            return 1
            ;;
    esac
}

_xray_file_equals() {
    local path="$1" content="$2" current=''
    [[ -f "$path" ]] || return 1
    current="$(< "$path")"
    content="${content%$'\n'}"
    [[ "$current" == "$content" ]]
}

_xray_backup_path() {
    local path="$1" encoded=''
    encoded="$(printf '%s' "$path" | tr '/' '_')"
    printf '%s' "$ARTA_STATE/applied/xray-backup/$encoded"
}

_xray_backup_file() {
    local path="$1" backup='' mapfile_path=''
    [[ -f "$path" ]] || return 0
    backup="$(_xray_backup_path "$path")"
    [[ -f "$backup" ]] && return 0
    mapfile_path="$ARTA_STATE/applied/xray-backup.map"
    arta_ensure_dir "$ARTA_STATE/applied/xray-backup" 0700 || return 1
    if [[ ! -f "$mapfile_path" ]]; then
        : | arta_atomic_write "$mapfile_path" 0600 || return 1
    fi
    arta_run "back up $path" cp -p "$path" "$backup" || return 1
    printf '%s|%s\n' "$path" "$backup" >> "$mapfile_path"
    return 0
}

_xray_backup_for() {
    local path="$1" mapfile_path='' original='' backup=''
    mapfile_path="$ARTA_STATE/applied/xray-backup.map"
    [[ -r "$mapfile_path" ]] || return 1
    while IFS='|' read -r original backup; do
        if [[ "$original" == "$path" ]]; then
            printf '%s' "$backup"
            return 0
        fi
    done < "$mapfile_path"
    return 1
}

_xray_manifest_write() {
    local classifier="$1" unit="$2" dropin="$3" details="${4:-}" manifest=''
    manifest="$ARTA_STATE/applied/xray-classifier.conf"
    arta_ensure_dir "$ARTA_STATE/applied" 0700 || return 1
    {
        printf 'CLASSIFIER=%s\n' "$classifier"
        printf 'UNIT=%s\n' "$unit"
        printf 'DROPIN=%s\n' "$dropin"
        printf 'APPLIED_AT=%s\n' "$(arta_ts)"
        if [[ -n "$details" ]]; then
            printf '%s\n' "$details"
        fi
    } | arta_atomic_write "$manifest" 0600
}

_xray_wait_process() {
    local timeout="${XRAY_WAIT_TIMEOUT:-20}" waited=0 pid=''
    [[ "$timeout" =~ ^[0-9]+$ ]] || timeout=20
    while (( waited < timeout * 2 )); do
        pid="$(_xray_running_pid)" || pid=''
        if [[ -n "$pid" ]]; then
            return 0
        fi
        sleep 0.5
        waited=$((waited + 1))
    done
    return 1
}

_xray_service_unit() {
    local unit="${XRAY_PANEL_SERVICE:-${XRAY_SERVICE:-}}"
    printf '%s' "$unit"
}

_xray_service_restart() {
    local unit="$1"
    [[ -n "$unit" ]] || return 1
    if ! arta_has_systemd; then
        arta_err "systemd is not running; cannot restart $unit from here"
        return 1
    fi
    arta_run "restart $unit" systemctl restart "$unit"
}

_xray_prepare_cgroup() {
    if ! arta_has_systemd; then
        arta_err 'The cgroup classifier needs systemd. Containers and non-systemd systems must use CLASSIFIER=xray-mark.'
        ARTA_LAST_ERROR='systemd is not running'
        return 1
    fi
    if [[ ! -f /sys/fs/cgroup/cgroup.controllers ]]; then
        arta_err 'cgroup v2 is not mounted at /sys/fs/cgroup; the cgroup classifier is unavailable.'
        ARTA_LAST_ERROR='cgroup v2 is not mounted'
        return 1
    fi
    if ! _xray_cgroup_supported; then
        arta_err 'nft socket cgroupv2 matching is not available on this kernel/nftables; use CLASSIFIER=uid or xray-mark.'
        ARTA_LAST_ERROR='nft cgroupv2 support is missing'
        return 1
    fi
    local unit='' slice='' unit_dir='' slice_file='' dropin_dir='' dropin=''
    local slice_content='' dropin_content='' changed=0 created_slice=0 created_dropin=0
    unit="$(_xray_service_unit)"
    if [[ -z "$unit" ]]; then
        arta_err 'No Xray service was detected; cannot prepare the cgroup classifier.'
        ARTA_LAST_ERROR='no Xray service detected'
        return 1
    fi
    if [[ "$unit" != *.service ]]; then
        arta_err "Unit $unit is not a service unit; the cgroup classifier needs a .service unit."
        ARTA_LAST_ERROR="unsupported unit $unit"
        return 1
    fi
    [[ "$unit" =~ ^[A-Za-z0-9_.@-]+$ ]] || {
        arta_err "Refusing to use an invalid unit name: $unit"
        ARTA_LAST_ERROR='invalid unit name'
        return 1
    }
    slice="${XRAY_SLICE:-arta-xray.slice}"
    [[ "$slice" =~ ^[A-Za-z0-9_.-]+\.slice$ ]] || {
        arta_err "Invalid XRAY_SLICE value: $slice"
        ARTA_LAST_ERROR='invalid slice name'
        return 1
    }
    case "$slice" in
        system.slice|user.slice|machine.slice|init.scope)
            arta_err "Refusing to manage the reserved slice $slice."
            ARTA_LAST_ERROR="reserved slice $slice"
            return 1
            ;;
    esac
    unit_dir="${XRAY_SYSTEMD_DIR:-/etc/systemd/system}"
    slice_file="$unit_dir/$slice"
    dropin_dir="$unit_dir/$unit.d"
    dropin="$dropin_dir/50-arta-cgroup.conf"
    arta_ensure_dir "$unit_dir" 0755 || return 1
    arta_ensure_dir "$dropin_dir" 0755 || return 1
    arta_ensure_dir "$ARTA_STATE/applied" 0700 || return 1
    printf -v slice_content '[Unit]\nDescription=Arta V2Ray gateway classifier slice\n\n[Slice]\n'
    printf -v dropin_content '[Service]\nSlice=%s\n' "$slice"
    if [[ -f "$slice_file" ]]; then
        if ! _xray_file_equals "$slice_file" "$slice_content"; then
            _xray_backup_file "$slice_file" || arta_warn "Could not back up $slice_file"
        fi
    else
        created_slice=1
    fi
    if [[ -f "$dropin" ]]; then
        if ! _xray_file_equals "$dropin" "$dropin_content"; then
            _xray_backup_file "$dropin" || arta_warn "Could not back up $dropin"
        fi
    else
        created_dropin=1
    fi
    if ! _xray_file_equals "$slice_file" "$slice_content"; then
        if ! printf '%s' "$slice_content" | arta_atomic_write "$slice_file" 0644; then
            arta_err "Could not write $slice_file"
            ARTA_LAST_ERROR="could not write $slice_file"
            return 1
        fi
        changed=1
    fi
    if ! _xray_file_equals "$dropin" "$dropin_content"; then
        if ! printf '%s' "$dropin_content" | arta_atomic_write "$dropin" 0644; then
            arta_err "Could not write $dropin"
            ARTA_LAST_ERROR="could not write $dropin"
            return 1
        fi
        changed=1
    fi
    if (( changed == 1 )); then
        arta_run 'reload systemd unit files' systemctl daemon-reload || {
            arta_err 'systemctl daemon-reload failed'
            ARTA_LAST_ERROR='systemctl daemon-reload failed'
            return 1
        }
    fi
    if xray_classifier_state >/dev/null 2>&1; then
        _xray_manifest_write cgroup "$unit" "$dropin" "SLICE=$slice
SLICE_FILE=$slice_file
CREATED_SLICE=$created_slice
CREATED_DROPIN=$created_dropin" || arta_warn 'Could not record the applied classifier state'
        arta_ok "cgroup classifier is ready: $unit runs in $slice"
        return 0
    fi
    if (( changed == 0 )); then
        arta_run 'reload systemd unit files' systemctl daemon-reload || {
            arta_err 'systemctl daemon-reload failed'
            ARTA_LAST_ERROR='systemctl daemon-reload failed'
            return 1
        }
    fi
    arta_run "restart $unit" systemctl restart "$unit" || {
        arta_err "Failed to restart $unit"
        ARTA_LAST_ERROR="failed to restart $unit"
        return 1
    }
    local timeout="${XRAY_WAIT_TIMEOUT:-20}" waited=0 pid='' cg='' ready=0
    while (( waited < timeout * 2 )); do
        pid="$(_xray_running_pid)" || pid=''
        if [[ -n "$pid" ]]; then
            cg="$(_xray_proc_cgroup "$pid")"
            if [[ -n "$cg" && "/$cg/" == *"/$slice/"* ]]; then
                ready=1
                break
            fi
        fi
        sleep 0.5
        waited=$((waited + 1))
    done
    _xray_manifest_write cgroup "$unit" "$dropin" "SLICE=$slice
SLICE_FILE=$slice_file
CREATED_SLICE=$created_slice
CREATED_DROPIN=$created_dropin" || arta_warn 'Could not record the applied classifier state'
    if (( ready != 1 )); then
        arta_err "$unit was restarted but no Xray process appeared inside $slice. Check: systemctl status $unit"
        ARTA_LAST_ERROR="Xray process is not inside $slice"
        return 1
    fi
    arta_ok "cgroup classifier is ready: $unit runs in $slice"
    return 0
}

_xray_safe_owned_dir() {
    local dir="$1" real='' slashes=''
    [[ -d "$dir" ]] || return 1
    real="$(readlink -f "$dir" 2>/dev/null)" || real=''
    [[ -n "$real" ]] || return 1
    case "$real" in
        /|/usr|/usr/local|/usr/bin|/usr/sbin|/usr/local/bin|/usr/local/sbin|/bin|/sbin|/etc|/var|/var/lib|/var/log|/opt|/home|/root|/run|/tmp)
            return 1
            ;;
        /usr/lib*|/etc/systemd*|/lib*|/boot*|/proc*|/sys*|/dev*|/run/*|/var/lib/*)
            return 1
            ;;
    esac
    slashes="${real//[^\/]/}"
    (( ${#slashes} >= 2 )) || return 1
    return 0
}

_xray_owned_dirs() {
    local dir='' root='' db='' config='' pid=''
    local -a candidates=()
    if [[ -n "${XRAY_BIN:-}" ]]; then
        candidates+=("$(dirname "$XRAY_BIN")")
    fi
    if [[ -n "${XRAY_PANEL_BIN:-}" ]]; then
        candidates+=("$(dirname "$XRAY_PANEL_BIN")")
    fi
    db="$(_xray_find_panel_db)" || db=''
    if [[ -n "$db" ]]; then
        candidates+=("$(dirname "$db")")
    fi
    pid="$(_xray_running_pid)" || pid=''
    config="$(_xray_config_from_proc "$pid")" || config=''
    if [[ -n "$config" ]]; then
        candidates+=("$(dirname "$config")")
    fi
    while IFS= read -r root; do
        [[ -n "$root" && -d "$root" ]] || continue
        candidates+=("$root")
    done < <(_xray_search_roots)
    for dir in "${candidates[@]}"; do
        [[ -n "$dir" ]] || continue
        _xray_safe_owned_dir "$dir" || continue
        printf '%s\n' "$dir"
    done | awk '!seen[$0]++'
}

_xray_restore_owner_map() {
    local mapfile_path="$1" path='' owner='' rc=0
    while IFS='|' read -r path owner; do
        [[ "$path" == /* ]] || continue
        [[ "$owner" =~ ^[0-9]+:[0-9]+$ ]] || continue
        [[ -e "$path" || -L "$path" ]] || continue
        chown -h "$owner" "$path" 2>/dev/null || { rc=1; printf 'failed: %s\n' "$path"; }
    done < "$mapfile_path"
    return "$rc"
}

_xray_prepare_uid() {
    if ! arta_has_systemd; then
        arta_err 'The uid classifier needs systemd to run the panel as a dedicated user. Containers must use CLASSIFIER=xray-mark.'
        ARTA_LAST_ERROR='systemd is not running'
        return 1
    fi
    local unit=''
    unit="$(_xray_service_unit)"
    if [[ -z "$unit" || "$unit" != *.service ]]; then
        arta_err 'No Xray service unit was detected; cannot switch it to a dedicated user.'
        ARTA_LAST_ERROR='no Xray service detected'
        return 1
    fi
    if [[ -z "${XRAY_BIN:-}" && -z "${XRAY_PANEL_BIN:-}" ]]; then
        arta_err 'Xray was not found; install it or set XRAY_BIN before preparing the uid classifier.'
        ARTA_LAST_ERROR='Xray binary not found'
        return 1
    fi
    if ! ui_yesno 'Change service user' "This will run $unit as $ARTA_XRAY_USER and change ownership of the Xray runtime directories. Continue?" no; then
        arta_warn 'Cancelled by the operator; no changes were made.'
        ARTA_LAST_ERROR='cancelled by operator'
        return 1
    fi
    local target_user="$ARTA_XRAY_USER" target_group="$ARTA_XRAY_USER" target_uid='' created_user=0 shell_path=''
    local dropin_dir='' dropin='' dropin_content='' created_dropin=0 mapfile_path='' ownership_saved=0
    if ! getent passwd "$target_user" >/dev/null 2>&1; then
        shell_path='/usr/sbin/nologin'
        [[ -x "$shell_path" ]] || shell_path='/bin/false'
        arta_run "create system user $target_user" useradd -r -s "$shell_path" -M "$target_user" || {
            arta_err "Could not create the system user $target_user"
            ARTA_LAST_ERROR="useradd $target_user failed"
            return 1
        }
        created_user=1
    fi
    if ! getent group "$target_group" >/dev/null 2>&1; then
        arta_run "create system group $target_group" groupadd -r "$target_group" || arta_warn "Could not create group $target_group"
    fi
    if ! getent group "$target_group" >/dev/null 2>&1; then
        arta_err "The service group $target_group does not exist and could not be created."
        ARTA_LAST_ERROR="groupadd $target_group failed"
        return 1
    fi
    target_uid="$(_xray_user_uid "$target_user")" || target_uid=''
    if [[ -z "$target_uid" ]]; then
        arta_err "Could not resolve the uid of $target_user"
        ARTA_LAST_ERROR="cannot resolve uid for $target_user"
        return 1
    fi
    if getent group "$target_group" >/dev/null 2>&1; then
        local current_group=''
        current_group="$(_xray_user_group "$target_user")"
        if [[ "$current_group" != "$target_group" ]]; then
            arta_run "set primary group of $target_user" usermod -g "$target_group" "$target_user" || arta_warn "Could not set the primary group of $target_user"
        fi
    fi
    dropin_dir="${XRAY_SYSTEMD_DIR:-/etc/systemd/system}/$unit.d"
    dropin="$dropin_dir/50-arta-uid.conf"
    mapfile_path="$ARTA_STATE/applied/xray-owner.map"
    printf -v dropin_content '[Service]\nUser=%s\nGroup=%s\nAmbientCapabilities=CAP_NET_BIND_SERVICE CAP_NET_RAW CAP_NET_ADMIN\n' "$target_user" "$target_group"
    if [[ -f "$dropin" ]] && _xray_file_equals "$dropin" "$dropin_content" && xray_classifier_state >/dev/null 2>&1; then
        if [[ -f "$mapfile_path" ]]; then
            arta_info "uid classifier already applied ($target_user, uid $target_uid)"
            return 0
        fi
        arta_warn 'The uid classifier is active but the ownership map is missing; revert can only remove the drop-in.'
        _xray_manifest_write uid "$unit" "$dropin" "USER=$target_user
GROUP=$target_group
UID=$target_uid
OWNER_MAP=$mapfile_path
OWNERSHIP_SAVED=0
CREATED_USER=$created_user
CREATED_DROPIN=1" || arta_warn 'Could not record the applied classifier state'
        return 0
    fi
    local dirs_text='' dir=''
    local -a dirs=()
    dirs_text="$(_xray_owned_dirs)"
    if [[ -n "$dirs_text" ]]; then
        mapfile -t dirs <<< "$dirs_text"
    fi
    if ((${#dirs[@]} == 0)); then
        arta_err 'No Xray runtime directories were found to hand over to the service user.'
        ARTA_LAST_ERROR='no Xray runtime directories found'
        return 1
    fi
    if [[ -f "$mapfile_path" ]]; then
        arta_warn "Reusing the existing ownership map $mapfile_path; it was recorded before the previous change."
        ownership_saved=1
    else
        arta_ensure_dir "$ARTA_STATE/applied" 0700 || return 1
        local tmp='' count=0 entry_uid='' entry_gid=''
        tmp="$(mktemp)" || return 1
        : > "$tmp"
        for dir in "${dirs[@]}"; do
            while IFS= read -r -d '' path; do
                entry_uid="$(stat -c '%u' "$path" 2>/dev/null)" || entry_uid=''
                entry_gid="$(stat -c '%g' "$path" 2>/dev/null)" || entry_gid=''
                [[ -n "$entry_uid" && -n "$entry_gid" ]] || continue
                printf '%s|%s:%s\n' "$path" "$entry_uid" "$entry_gid" >> "$tmp"
                count=$((count + 1))
                if (( count >= 50000 )); then break 2; fi
            done < <(find "$dir" -xdev -print0 2>/dev/null)
        done
        if (( count == 0 )); then
            rm -f "$tmp"
            arta_err 'Could not record the current ownership of the Xray runtime directories.'
            ARTA_LAST_ERROR='ownership map is empty'
            return 1
        fi
        if (( count >= 50000 )); then
            arta_warn 'Ownership map reached 50000 entries and was truncated; revert will not restore every file.'
        fi
        if ! arta_atomic_write "$mapfile_path" 0600 < "$tmp"; then
            rm -f "$tmp"
            arta_err "Could not write $mapfile_path"
            ARTA_LAST_ERROR='could not write ownership map'
            return 1
        fi
        rm -f "$tmp"
        ownership_saved=1
    fi
    for dir in "${dirs[@]}"; do
        if ! arta_run "chown $dir to $target_user" chown -R "$target_user:$target_group" "$dir"; then
            arta_err "Could not change ownership of $dir; run xray_revert_classifier to restore the recorded owners."
            ARTA_LAST_ERROR="chown $dir failed"
            return 1
        fi
    done
    if [[ -f "$dropin" ]]; then
        if ! _xray_file_equals "$dropin" "$dropin_content"; then
            _xray_backup_file "$dropin" || arta_warn "Could not back up $dropin"
        fi
    else
        created_dropin=1
    fi
    arta_ensure_dir "$dropin_dir" 0755 || return 1
    if ! printf '%s' "$dropin_content" | arta_atomic_write "$dropin" 0644; then
        arta_err "Could not write $dropin"
        ARTA_LAST_ERROR="could not write $dropin"
        return 1
    fi
    arta_run 'reload systemd unit files' systemctl daemon-reload || arta_warn 'systemctl daemon-reload failed'
    arta_run "restart $unit" systemctl restart "$unit" || {
        arta_err "Failed to restart $unit; run xray_revert_classifier to undo the ownership change."
        ARTA_LAST_ERROR="failed to restart $unit"
        return 1
    }
    local timeout="${XRAY_WAIT_TIMEOUT:-20}" waited=0 pid='' pid_uid='' verified=0
    while (( waited < timeout * 2 )); do
        pid="$(_xray_running_pid)" || pid=''
        if [[ -n "$pid" ]]; then
            pid_uid="$(_xray_read_uid "$pid")"
            if [[ "$pid_uid" == "$target_uid" ]]; then
                verified=1
                XRAY_PID="$pid"
                break
            fi
        fi
        sleep 0.5
        waited=$((waited + 1))
    done
    XRAY_USER="$target_user"
    XRAY_GROUP="$target_group"
    XRAY_UID="$target_uid"
    if (( verified != 1 )); then
        arta_err "$unit was restarted but the Xray process uid is ${pid_uid:-unknown}, expected $target_uid. Run xray_revert_classifier to undo the change."
        ARTA_LAST_ERROR='Xray process uid does not match the service user'
        return 1
    fi
    _xray_manifest_write uid "$unit" "$dropin" "USER=$target_user
GROUP=$target_group
UID=$target_uid
OWNER_MAP=$mapfile_path
OWNERSHIP_SAVED=$ownership_saved
CREATED_USER=$created_user
CREATED_DROPIN=$created_dropin" || arta_warn 'Could not record the applied classifier state'
    _xray_persist_kv XRAY_USER "$target_user" || true
    _xray_persist_kv XRAY_GROUP "$target_group" || true
    _xray_persist_kv XRAY_UID "$target_uid" || true
    arta_ok "uid classifier is ready: $unit runs as $target_user (uid $target_uid)"
    return 0
}

xray_prepare_classifier() {
    if [[ "${XRAY_DETECT_DONE:-0}" != '1' ]]; then
        _xray_discover || true
    fi
    local configured="${CLASSIFIER:-auto}" classifier='' rc=0
    classifier="$(_xray_effective_classifier)"
    case "$classifier" in
        none)
            arta_info 'CLASSIFIER=none: no classifier preparation is needed.'
            rc=0
            ;;
        xray-mark)
            arta_info 'CLASSIFIER=xray-mark: no system change is needed; configure the mark in the Xray outbound.'
            xray_mark_snippet
            rc=0
            ;;
        cgroup)
            _xray_prepare_cgroup
            rc=$?
            ;;
        uid)
            _xray_prepare_uid
            rc=$?
            ;;
        *)
            arta_err "Unsupported classifier: $classifier"
            ARTA_LAST_ERROR="unsupported classifier $classifier"
            rc=1
            ;;
    esac
    if (( rc == 0 )) && [[ "$configured" == 'auto' ]]; then
        if arta_config_set CLASSIFIER "$classifier"; then
            arta_info "CLASSIFIER=auto resolved to $classifier"
        else
            arta_warn "Could not persist the resolved classifier '$classifier'"
        fi
    fi
    return "$rc"
}

xray_revert_classifier() {
    local manifest="$ARTA_STATE/applied/xray-classifier.conf"
    if [[ ! -f "$manifest" ]]; then
        arta_info 'No classifier changes are recorded; nothing to revert.'
        return 0
    fi
    local classifier='' unit='' dropin='' slice='' slice_file='' created_slice=1 created_dropin=1
    local owner_map='' user='' group='' line='' key='' value='' rc=0
    while IFS='=' read -r key value; do
        case "$key" in
            CLASSIFIER) classifier="$value" ;;
            UNIT) unit="$value" ;;
            DROPIN) dropin="$value" ;;
            SLICE) slice="$value" ;;
            SLICE_FILE) slice_file="$value" ;;
            CREATED_SLICE) created_slice="$value" ;;
            CREATED_DROPIN) created_dropin="$value" ;;
            OWNER_MAP) owner_map="$value" ;;
            USER) user="$value" ;;
            GROUP) group="$value" ;;
        esac
    done < "$manifest"
    if [[ "$classifier" != 'cgroup' && "$classifier" != 'uid' ]]; then
        arta_warn "Unsupported classifier '$classifier' in $manifest; leaving the files in place."
        ARTA_LAST_ERROR='unsupported classifier in manifest'
        return 1
    fi
    local backup=''
    # Only ever remove files this tool creates: the two known drop-in names.
    if [[ -n "$dropin" && "$dropin" == /* && "$dropin" != *..* ]]; then
        case "$dropin" in
            */50-arta-cgroup.conf|*/50-arta-uid.conf) ;;
            *) dropin='' ;;
        esac
    else
        dropin=''
    fi
    if [[ -n "$dropin" && -f "$dropin" ]]; then
        backup="$(_xray_backup_for "$dropin")" || backup=''
        if [[ -n "$backup" && -f "$backup" ]]; then
            arta_run "restore $dropin" cp -p "$backup" "$dropin" || rc=1
        elif [[ "$created_dropin" == '1' ]]; then
            arta_run "remove $dropin" rm -f "$dropin" || rc=1
        else
            arta_info "Leaving pre-existing drop-in $dropin in place."
        fi
    fi
    if [[ "$classifier" == 'cgroup' ]]; then
        if [[ -n "$slice_file" && "$slice_file" == /* && "$slice_file" != *..* && "$slice_file" == *.slice ]]; then
            backup="$(_xray_backup_for "$slice_file")" || backup=''
            if [[ -n "$backup" && -f "$backup" ]]; then
                arta_run "restore $slice_file" cp -p "$backup" "$slice_file" || rc=1
            elif [[ "$created_slice" == '1' && -f "$slice_file" ]]; then
                arta_run "remove $slice_file" rm -f "$slice_file" || rc=1
            fi
        fi
    fi
    if [[ "$classifier" == 'uid' ]]; then
        if [[ "$owner_map" == "$ARTA_STATE/applied/xray-owner.map" && -r "$owner_map" ]]; then
            arta_run "restore ownership from $owner_map" _xray_restore_owner_map "$owner_map" || rc=1
        else
            arta_warn 'The ownership map is missing; ownership of the Xray runtime directories was not restored.'
        fi
        if [[ -n "$user" ]]; then
            arta_info "The service user $user was left in place; remove it manually if it is no longer needed."
        fi
    fi
    if arta_has_systemd && [[ -n "$unit" ]]; then
        arta_run 'reload systemd unit files' systemctl daemon-reload || rc=1
        arta_run "restart $unit" systemctl restart "$unit" || {
            arta_warn "Could not restart $unit after reverting; check it manually."
            rc=1
        }
    elif [[ -n "$unit" ]]; then
        arta_warn "systemd is not running; $unit was not restarted."
    fi
    if (( rc == 0 )); then
        arta_run 'remove classifier manifest' rm -f "$manifest" || true
        arta_run 'remove classifier backup map' rm -f "$ARTA_STATE/applied/xray-backup.map" || true
        if [[ -d "$ARTA_STATE/applied/xray-backup" ]]; then
            arta_run 'remove classifier backups' rm -rf "$ARTA_STATE/applied/xray-backup" || true
        fi
        if [[ -n "$owner_map" && "$owner_map" == "$ARTA_STATE/applied/xray-owner.map" ]]; then
            arta_run 'remove ownership map' rm -f "$owner_map" || true
        fi
        arta_ok 'classifier changes reverted'
    else
        arta_err 'Some classifier changes could not be reverted; fix the reported errors and retry.'
        ARTA_LAST_ERROR='classifier revert was incomplete'
    fi
    return "$rc"
}

# ==============================================================================
# Mark fragment, verification, health and listeners
# ==============================================================================
# The optional --json argument keeps the output embeddable; shellcheck cannot see
# callers that pass it.
# shellcheck disable=SC2120
xray_mark_snippet() {
    local mark="${FW_MARK:-0x1a2b}" decimal='' hexadecimal='' json_only=0
    if [[ "${1:-}" == '--json' || "${1:-}" == 'json' ]]; then
        json_only=1
    fi
    if ! valid_mark "$mark"; then
        arta_err "FW_MARK '$mark' is not a valid fwmark"
        ARTA_LAST_ERROR='invalid FW_MARK'
        return 1
    fi
    decimal=$((mark))
    hexadecimal="$(printf '0x%x' "$decimal")"
    if (( json_only == 0 )); then
        printf '# Xray outbound fragment - decimal fwmark %s (%s)\n' "$decimal" "$hexadecimal"
        printf '# Place "streamSettings" next to "protocol" inside each outbound that must use the tunnel:\n'
        printf '#   {"protocol":"freedom","settings":{},"streamSettings":{"sockopt":{"mark":%s}}}\n' "$decimal"
        printf '# Xray needs CAP_NET_ADMIN (or root) to set SO_MARK. Keep the mark equal to FW_MARK.\n'
    fi
    printf '"streamSettings": {\n'
    printf '    "sockopt": {\n'
    printf '        "mark": %s\n' "$decimal"
    printf '    }\n'
    printf '}\n'
    return 0
}

xray_verify_mark() {
    local mark="${FW_MARK:-0x1a2b}" decimal='' hexadecimal=''
    local table_output='' line='' packets='' table_exists=0 conntrack_available=0 conntrack_output=''
    if ! valid_mark "$mark"; then
        arta_err "FW_MARK '$mark' is not a valid fwmark"
        ARTA_LAST_ERROR='invalid FW_MARK'
        return 1
    fi
    decimal=$((mark))
    hexadecimal="$(printf '0x%x' "$decimal")"
    if arta_cmd_exists nft && nft list table inet "${ARTA_NFT_TABLE:-arta_gw}" >/dev/null 2>&1; then
        table_exists=1
        table_output="$(nft list table inet "${ARTA_NFT_TABLE:-arta_gw}" 2>/dev/null)" || table_output=''
        while IFS= read -r line; do
            [[ "$line" == *'mark set'* ]] || continue
            if [[ "$line" =~ counter[[:space:]]+packets[[:space:]]+([0-9]+) ]]; then
                packets="${BASH_REMATCH[1]}"
                if (( packets > 0 )); then
                    arta_ok "Mark $hexadecimal ($decimal) observed in nft counters ($packets packets)"
                    return 0
                fi
            fi
        done <<< "$table_output"
    fi
    if arta_cmd_exists conntrack; then
        if conntrack_output="$(conntrack -L 2>/dev/null)"; then
            conntrack_available=1
        else
            conntrack_output=''
        fi
    fi
    if (( conntrack_available == 0 )) && [[ -r /proc/net/nf_conntrack ]]; then
        conntrack_output="$(cat /proc/net/nf_conntrack 2>/dev/null)" || conntrack_output=''
        conntrack_available=1
    fi
    local hex_pattern=''
    hex_pattern="0x0*$(printf '%x' "$decimal")"
    if (( conntrack_available == 1 )) && [[ -n "$conntrack_output" ]]; then
        if printf '%s\n' "$conntrack_output" | grep -Eiq "(^|[[:space:]])mark=($decimal|$hex_pattern)([[:space:]/]|$)"; then
            arta_ok "Mark $hexadecimal ($decimal) observed in conntrack"
            return 0
        fi
    fi
    if (( table_exists == 0 && conntrack_available == 0 )); then
        arta_err "Cannot verify fwmark $hexadecimal: table inet ${ARTA_NFT_TABLE:-arta_gw} does not exist and conntrack data is not readable (root or CAP_NET_ADMIN is required). Apply the firewall first or run as root."
        ARTA_LAST_ERROR='cannot verify fwmark: no nft table and no conntrack access'
        return 2
    fi
    arta_warn "No packets carrying mark $hexadecimal ($decimal) have been observed yet; generate outbound traffic through Xray and retry."
    ARTA_LAST_ERROR="fwmark $hexadecimal not observed"
    return 1
}

xray_restart() {
    if [[ "${XRAY_DETECT_DONE:-0}" != '1' ]]; then
        _xray_discover || true
    fi
    local unit='' container=''
    unit="$(_xray_service_unit)"
    XRAY_PID=''
    if [[ -n "$unit" && "$unit" == *.service ]]; then
        if ! arta_has_systemd; then
            arta_err "systemd is not running; cannot restart $unit from here."
            ARTA_LAST_ERROR='systemd is not running'
            return 1
        fi
        _xray_service_restart "$unit" || {
            arta_err "Failed to restart $unit"
            ARTA_LAST_ERROR="failed to restart $unit"
            return 1
        }
    elif [[ -n "${XRAY_DOCKER_CONTAINERS:-}" ]]; then
        container="$(printf '%s\n' "$XRAY_DOCKER_CONTAINERS" | head -n 1 | cut -d'|' -f1)"
        if [[ -z "$container" ]] || ! arta_cmd_exists docker; then
            arta_err 'No docker client is available to restart the container.'
            ARTA_LAST_ERROR='docker client missing'
            return 1
        fi
        arta_run "restart container $container" docker restart "$container" || {
            arta_err "Failed to restart container $container"
            ARTA_LAST_ERROR="failed to restart container $container"
            return 1
        }
    else
        arta_err 'No Xray service or container was detected to restart.'
        ARTA_LAST_ERROR='nothing to restart'
        return 1
    fi
    if ! _xray_wait_process; then
        arta_err 'The service was restarted but no Xray process appeared in time.'
        ARTA_LAST_ERROR='Xray process did not start'
        return 1
    fi
    arta_ok 'Xray restarted and the process is running'
    return 0
}

xray_health() {
    if [[ "${XRAY_DETECT_DONE:-0}" != '1' ]]; then
        _xray_discover || true
    fi
    local ok=0 pid='' uid='' panel_state='not present' panel_ok=1 container='' running=''
    pid="$(_xray_running_pid)" || pid=''
    if [[ -n "$pid" ]]; then
        uid="$(_xray_read_uid "$pid")"
        printf 'xray: running (pid %s, uid %s)\n' "$pid" "${uid:-?}"
    else
        printf 'xray: not running\n'
        ok=1
    fi
    if [[ -n "${XRAY_PANEL_SERVICE:-}" ]]; then
        if arta_has_systemd; then
            panel_state="$(systemctl is-active "$XRAY_PANEL_SERVICE" 2>/dev/null)" || panel_state='inactive'
            [[ "$panel_state" == 'active' ]] || panel_ok=0
        else
            local panel_pid=''
            panel_pid="$(_xray_panel_pid)" || panel_pid=''
            if [[ -n "$panel_pid" ]]; then
                panel_state="running (pid $panel_pid)"
            else
                panel_state='not running (systemd unavailable)'
                panel_ok=0
            fi
        fi
        printf 'panel: %s (%s)\n' "$XRAY_PANEL_SERVICE" "$panel_state"
        (( panel_ok == 1 )) || ok=1
    elif [[ -n "${XRAY_DOCKER_CONTAINERS:-}" ]]; then
        container="$(printf '%s\n' "$XRAY_DOCKER_CONTAINERS" | head -n 1 | cut -d'|' -f1)"
        running=''
        if arta_cmd_exists docker; then
            running="$(docker inspect --format '{{.State.Running}}' "$container" 2>/dev/null)" || running=''
        fi
        if [[ "$running" == 'true' ]]; then
            printf 'panel: container %s running\n' "$container"
        else
            printf 'panel: container %s is not running\n' "$container"
            ok=1
        fi
    else
        printf 'panel: not present\n'
    fi
    if [[ "${XRAY_KIND:-unknown}" == 'unknown' ]]; then
        ok=1
    fi
    return "$ok"
}

_xray_show_configured_listeners() {
    local line='' printed=0
    [[ -n "${PANEL_PORT:-}" || -n "${PANEL_API_PORT:-}" ]] || return 1
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        if [[ -n "${PANEL_PORT:-}" && "$line" == *":$PANEL_PORT "* ]] || [[ -n "${PANEL_API_PORT:-}" && "$line" == *":$PANEL_API_PORT "* ]]; then
            printf '%s\n' "$line"
            printed=1
        fi
    done < <(ss -H -lnt 2>/dev/null)
    (( printed == 1 ))
}

xray_listeners() {
    if [[ "${XRAY_DETECT_DONE:-0}" != '1' ]]; then
        _xray_discover || true
    fi
    if ! arta_cmd_exists ss; then
        arta_err 'ss (iproute2) is required to list listening sockets.'
        ARTA_LAST_ERROR='ss is not installed'
        return 127
    fi
    local pid='' line='' printed=0
    local -a pids=()
    pid="$(_xray_running_pid)" || pid=''
    [[ -n "$pid" ]] && pids+=("$pid")
    pid="$(_xray_panel_pid)" || pid=''
    [[ -n "$pid" ]] && pids+=("$pid")
    if ((${#pids[@]} == 0)); then
        if _xray_show_configured_listeners; then
            return 0
        fi
        arta_err 'No Xray or panel process was found; cannot list its sockets.'
        ARTA_LAST_ERROR='no Xray process'
        return 1
    fi
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        for pid in "${pids[@]}"; do
            if [[ "$line" == *"pid=$pid,"* ]]; then
                printf '%s|%s\n' "$pid" "$line"
                printed=1
                break
            fi
        done
    done < <(_xray_ss_lines)
    if (( printed == 0 )); then
        if _xray_show_configured_listeners; then
            return 0
        fi
        arta_err 'No listening sockets were found for the detected process (ss may lack permission to show process owners).'
        ARTA_LAST_ERROR='no listeners found'
        return 1
    fi
    return 0
}

:
