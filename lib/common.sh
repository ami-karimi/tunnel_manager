#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - shared helpers
# Sourced by every module. Provides logging, validation, config primitives,
# command execution, locking and small networking utilities.
# ==============================================================================

ARTA_VERSION="2.0.0"
ARTA_TAG="arta-gateway"            # firewall comment tag for every rule we own

# --- Paths (overridable for tests) --------------------------------------------
ARTA_ROOT="${ARTA_ROOT:-/opt/arta-gateway}"
ARTA_ETC="${ARTA_ETC:-/etc/arta-v2ray-gateway}"
ARTA_STATE="${ARTA_STATE:-/var/lib/arta-gateway}"
ARTA_RUN="${ARTA_RUN:-/run/arta-gateway}"
ARTA_LOG="${ARTA_LOG:-${ARTA_ETC}/logs/arta-gateway.log}"
ARTA_BIN="${ARTA_BIN:-/usr/local/sbin/arta-gateway}"

# --- Naming of artefacts we create -------------------------------------------
ARTA_NFT_TABLE="arta_gw"
ARTA_NFT_NAT_TABLE="arta_gw_nat"
ARTA_NFT_OUT_CHAIN="out_mark"
ARTA_NFT_POST_CHAIN="post_mss"
ARTA_NFT_IN_CHAIN="in_filter"
ARTA_NFT_FWD_CHAIN="forward_filter"
ARTA_NFT_NAT_CHAIN="post_nat"
ARTA_IPT_OUT_CHAIN="ARTA_GW_OUT"
ARTA_IPT_FWD_CHAIN="ARTA_GW_FWD"
ARTA_IPT_NAT_CHAIN="ARTA_GW_NAT"
ARTA_IPT_MSS_CHAIN="ARTA_GW_MSS"
ARTA_IPT_IN_CHAIN="ARTA_GW_IN"
ARTA_ROLLBACK_UNIT="arta-gateway-rollback"
ARTA_SYS_UNIT="arta-gateway"
ARTA_TUNNEL_UNIT="arta-gateway-tunnel"
ARTA_WATCHDOG_UNIT="arta-gateway-watchdog"

# --- Runtime flags -------------------------------------------------------------
ARTA_DRY_RUN="${ARTA_DRY_RUN:-0}"
ARTA_ASSUME_YES="${ARTA_ASSUME_YES:-0}"
ARTA_QUIET="${ARTA_QUIET:-0}"
ARTA_JSON="${ARTA_JSON:-0}"
ARTA_NO_COLOR="${ARTA_NO_COLOR:-0}"
ARTA_LOG_LEVEL="${ARTA_LOG_LEVEL:-info}"
ARTA_LAST_ERROR=""

# ==============================================================================
# Colours / output
# ==============================================================================
arta_colour_init() {
    if [[ -t 1 && "${ARTA_NO_COLOR}" != "1" && "${TERM:-dumb}" != "dumb" ]]; then
        C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
        C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'
        C_BLUE=$'\033[34m'; C_CYAN=$'\033[36m'; C_MAGENTA=$'\033[35m'
    else
        C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""
        C_YELLOW=""; C_BLUE=""; C_CYAN=""; C_MAGENTA=""
    fi
}
arta_colour_init

arta_ts() { date "+%Y-%m-%d %H:%M:%S"; }

# Write one line to the log file (never fails the script).
arta_logfile() {
    local msg="$1"
    [[ -n "${ARTA_LOG:-}" ]] || return 0
    mkdir -p "$(dirname "$ARTA_LOG")" 2>/dev/null || return 0
    printf '%s [%s] %s\n' "$(arta_ts)" "${ARTA_LOG_LEVEL}" "$msg" >>"$ARTA_LOG" 2>/dev/null || true
}

arta_redact() {
    # Remove secrets from anything that may be logged or displayed.
    sed -E -e 's/(PRIVATE_KEY|PRESHARED|PSK|PASSWORD|SECRET|TOKEN)([[:space:]]*[=:]?[[:space:]]*)[^[:space:]]+/\1\2<redacted>/Ig' \
           -e 's/(endpoint|public)-key=[A-Za-z0-9+/=]+/\1-key=<redacted>/Ig'
}

arta_log() {
    local level="$1"; shift
    local msg="$*"
    arta_logfile "[$level] $(printf '%s' "$msg" | arta_redact)"
    [[ "${ARTA_QUIET}" == "1" ]] && return 0
    case "$level" in
        ERROR) printf '%s[ERROR]%s %s\n' "$C_RED" "$C_RESET" "$msg" >&2 ;;
        WARN)  printf '%s[WARN]%s  %s\n' "$C_YELLOW" "$C_RESET" "$msg" >&2 ;;
        OK)    printf '%s[ OK ]%s  %s\n' "$C_GREEN" "$C_RESET" "$msg" ;;
        INFO)  printf '%s[info]%s  %s\n' "$C_CYAN" "$C_RESET" "$msg" ;;
        DEBUG) [[ "${ARTA_LOG_LEVEL}" == "debug" ]] && printf '%s[dbg]%s   %s\n' "$C_DIM" "$C_RESET" "$msg" ;;
        *)     printf '%s\n' "$msg" ;;
    esac
    return 0
}

arta_info()  { arta_log INFO  "$@"; }
arta_ok()    { arta_log OK    "$@"; }
arta_warn()  { arta_log WARN  "$@"; }
arta_err()   { arta_log ERROR "$@"; }
arta_debug() { arta_log DEBUG "$@"; }

arta_set_error() { ARTA_LAST_ERROR="$*"; arta_debug "error: $*"; return 0; }

arta_die() {
    local code=1
    if [[ "${1:-}" =~ ^[0-9]+$ ]]; then code="$1"; shift; fi
    arta_err "$*"
    exit "$code"
}

# ==============================================================================
# Privileges and environment
# ==============================================================================
arta_is_root() { [[ "${EUID:-$(id -u)}" -eq 0 ]]; }

arta_require_root() {
    arta_is_root || arta_die 77 "This action requires root privileges. Re-run with sudo."
}

arta_cmd_exists() { command -v "$1" >/dev/null 2>&1; }

arta_require_cmds() {
    local missing=() c
    for c in "$@"; do arta_cmd_exists "$c" || missing+=("$c"); done
    (("${#missing[@]}" == 0)) && return 0
    arta_err "Missing required command(s): ${missing[*]}"
    return 127
}

arta_has_systemd() {
    [[ -d /run/systemd/system ]] && arta_cmd_exists systemctl
}

arta_os_id()   { [[ -r /etc/os-release ]] && . /etc/os-release && printf '%s' "${ID:-unknown}" || printf 'unknown'; }
arta_os_like() { [[ -r /etc/os-release ]] && . /etc/os-release && printf '%s' "${ID_LIKE:-${ID:-unknown}}" || printf 'unknown'; }
arta_os_ver()  { [[ -r /etc/os-release ]] && . /etc/os-release && printf '%s' "${VERSION_ID:-unknown}" || printf 'unknown'; }
arta_os_name() { [[ -r /etc/os-release ]] && . /etc/os-release && printf '%s' "${PRETTY_NAME:-${NAME:-unknown}}" || printf 'unknown'; }

# ==============================================================================
# Safe directories / files
# ==============================================================================
arta_ensure_dir() {
    local dir="$1" mode="${2:-0750}"
    [[ -d "$dir" ]] && return 0
    arta_run_quiet "create directory $dir" mkdir -p "$dir" || return 1
    chmod "$mode" "$dir" 2>/dev/null || true
}

# Atomic write: reads content from stdin, writes to $1 with mode $2.
arta_atomic_write() {
    local target="$1" mode="${2:-0600}" dir tmp
    dir="$(dirname "$target")"
    arta_ensure_dir "$dir" 0750 || return 1
    tmp="$(mktemp "${dir}/.arta.XXXXXX")" || return 1
    cat >"$tmp" || { rm -f "$tmp"; return 1; }
    chmod "$mode" "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$target" || { rm -f "$tmp"; return 1; }
    return 0
}

arta_secure_file() {
    local f="$1"
    [[ -f "$f" ]] || return 0
    chmod 0600 "$f" 2>/dev/null || true
    if arta_is_root; then chown root:root "$f" 2>/dev/null || true; fi
}

# ==============================================================================
# Command execution (logged, dry-run aware, never eval)
# ==============================================================================
arta_run_quiet() {
    local desc="$1"; shift
    arta_debug "exec: $*"
    if [[ "${ARTA_DRY_RUN}" == "1" ]]; then
        arta_info "[dry-run] $desc :: $*"
        return 0
    fi
    "$@"
}

arta_run() {
    local desc="$1"; shift
    local out rc
    arta_debug "exec: $*"
    if [[ "${ARTA_DRY_RUN}" == "1" ]]; then
        arta_info "[dry-run] $desc :: $*"
        return 0
    fi
    if out="$("$@" 2>&1)"; then
        rc=0
    else
        rc=$?
    fi
    if (( rc != 0 )); then
        arta_err "$desc failed (exit $rc): $(printf '%s' "$out" | arta_redact | head -n 5)"
        return "$rc"
    fi
    [[ -n "$out" && "${ARTA_LOG_LEVEL}" == "debug" ]] && arta_debug "$desc: $out"
    return 0
}

# Run a command and echo its stdout; on failure echo nothing and return rc.
arta_capture() {
    local out
    if [[ "${ARTA_DRY_RUN}" == "1" ]]; then
        printf '%s' "[dry-run: $*]"
        return 0
    fi
    out="$("$@" 2>/dev/null)" || return $?
    printf '%s' "$out"
}

# ==============================================================================
# Locking
# ==============================================================================
ARTA_LOCK_FD=9
arta_lock() {
    local name="${1:-main}"
    arta_ensure_dir "$ARTA_RUN" 0755 || return 1
    local lockfile="${ARTA_RUN}/arta-gateway.${name}.lock"
    if ! command -v flock >/dev/null 2>&1; then
        arta_warn "flock not available; continuing without a global lock"
        return 0
    fi
    eval "exec ${ARTA_LOCK_FD}>\"$lockfile\"" 2>/dev/null || return 1
    if ! flock -n "${ARTA_LOCK_FD}"; then
        arta_err "Another arta-gateway operation is in progress (lock: $lockfile)."
        return 1
    fi
    return 0
}

arta_unlock() {
    if command -v flock >/dev/null 2>&1; then
        eval "flock -u ${ARTA_LOCK_FD}" 2>/dev/null || true
        eval "exec ${ARTA_LOCK_FD}>&-" 2>/dev/null || true
    fi
    return 0
}

# ==============================================================================
# Validation primitives
# ==============================================================================
valid_ipv4() {
    local ip="${1:-}" o
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for o in "${BASH_REMATCH[@]:1}"; do
        [[ "$o" -le 255 ]] || return 1
        [[ "$o" == "0" || "$o" != 0* ]] || return 1
    done
    return 0
}

valid_prefix4() { local p="${1:-}"; [[ "$p" =~ ^[0-9]{1,2}$ ]] && (( p >= 0 && p <= 32 )); }

valid_ipv4_cidr() {
    local cidr="${1:-}" addr prefix
    [[ "$cidr" == */* ]] || return 1
    addr="${cidr%/*}"; prefix="${cidr#*/}"
    valid_ipv4 "$addr" && valid_prefix4 "$prefix"
}

valid_ipv6() {
    local ip="${1:-}"
    [[ -n "$ip" && "$ip" != *" "* ]] || return 1
    [[ "$ip" == *:* ]] || return 1
    if arta_cmd_exists python3; then
        python3 - "$ip" <<'PYEOF' >/dev/null 2>&1
import ipaddress, sys
try: ipaddress.IPv6Address(sys.argv[1])
except Exception: sys.exit(1)
PYEOF
        return $?
    fi
    [[ "$ip" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
    [[ "$ip" != *":::"* ]] || return 1
    return 0
}

valid_prefix6() { local p="${1:-}"; [[ "$p" =~ ^[0-9]{1,3}$ ]] && (( p >= 0 && p <= 128 )); }

valid_ipv6_cidr() {
    local cidr="${1:-}" addr prefix
    [[ "$cidr" == */* ]] || return 1
    addr="${cidr%/*}"; prefix="${cidr#*/}"
    valid_ipv6 "$addr" && valid_prefix6 "$prefix"
}

valid_port() {
    local p="${1:-}"
    [[ "$p" =~ ^[0-9]{1,5}$ ]] || return 1
    (( 10#$p >= 1 && 10#$p <= 65535 ))
}

valid_port_list() {
    local item p
    local -a pl=()
    IFS=',' read -r -a pl <<<"$1"
    (("${#pl[@]}" > 0)) || return 1
    for item in "${pl[@]}"; do
        item="${item// /}"
        [[ -z "$item" ]] && continue
        if [[ "$item" == *-* ]]; then
            p="${item%-*}"; [[ "$p" =~ ^[0-9]+$ ]] || return 1
            valid_port "$p" || return 1
            p="${item#*-}"; [[ "$p" =~ ^[0-9]+$ ]] || return 1
            valid_port "$p" || return 1
            (( 10#${item%-*} <= 10#${item#*-} )) || return 1
        else
            valid_port "$item" || return 1
        fi
    done
    return 0
}

valid_uint() { [[ "${1:-}" =~ ^[0-9]+$ ]]; }

valid_ifname() {
    local n="${1:-}"
    [[ "$n" =~ ^[A-Za-z0-9_.-]{1,15}$ ]] || return 1
    [[ "$n" != "." && "$n" != ".." ]]
}

valid_table_id() {
    local t="${1:-}"
    valid_uint "$t" || return 1
    (( t >= 1 && t <= 32765 )) || return 1
    (( t != 253 && t != 254 && t != 255 && t != 0 ))
}

valid_mark() {
    local m="${1:-}"
    [[ "$m" =~ ^(0x[0-9A-Fa-f]{1,8}|[0-9]{1,10})$ ]] || return 1
    local v=$((m))
    (( v > 0 && v <= 0xFFFFFFFF ))
}

valid_proto() {
    case "${1:-}" in tcp|udp|tcp+udp|any|icmp|gre|esp|icmpv6) return 0 ;; *) return 1 ;; esac
}

valid_mtu() { valid_uint "${1:-}" && (( $1 >= 576 && $1 <= 9000 )); }

valid_wg_key() { [[ "${1:-}" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$ ]]; }

valid_hostname() {
    [[ "${1:-}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]] || return 1
    [[ "$1" != *".."* ]]
}

valid_comment() {
    local c="${1:-}"
    (("${#c}" <= 96)) || return 1
    [[ "$c" != *"|"* && "$c" != *$'\n'* && "$c" != *$'\r'* ]]
}

valid_keepalive() {
    local k="${1:-}"
    [[ "$k" =~ ^([0-9]{1,4})(s)?$ ]] || return 1
    (( 10#${BASH_REMATCH[1]} >= 0 && 10#${BASH_REMATCH[1]} <= 3600 ))
}

# ==============================================================================
# IPv4 CIDR arithmetic
# ==============================================================================
ipv4_to_int() {
    local a b c d
    IFS=. read -r a b c d <<<"$1" || return 1
    valid_ipv4 "$1" || return 1
    printf '%s' $(( (a << 24) + (b << 16) + (c << 8) + d ))
}

int_to_ipv4() {
    local n="$1"
    printf '%d.%d.%d.%d' $(( (n >> 24) & 255 )) $(( (n >> 16) & 255 )) $(( (n >> 8) & 255 )) $(( n & 255 ))
}

prefix_to_mask() { printf '%s' $(( 0xFFFFFFFF ^ ((1 << (32 - $1)) - 1) )); }

ipv4_cidr_first() {
    local net="${1%/*}" prefix="${1#*/}" mask
    mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
    int_to_ipv4 $(( $(ipv4_to_int "$net") & mask ))
}

ipv4_cidr_last() {
    local net="${1%/*}" prefix="${1#*/}" mask
    mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
    int_to_ipv4 $(( ($(ipv4_to_int "$net") & mask) | (~mask & 0xFFFFFFFF) ))
}

ipv4_cidr_network() { printf '%s/%s' "$(ipv4_cidr_first "$1")" "${1#*/}"; }

ipv4_in_cidr() {
    local ip="$1" cidr="$2" prefix mask ipn netn
    prefix="${cidr#*/}"
    mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
    ipn=$(( $(ipv4_to_int "$ip") & mask ))
    netn=$(( $(ipv4_to_int "${cidr%/*}") & mask ))
    (( ipn == netn ))
}

ipv4_cidr_overlap() {
    local a="$1" b="$2"
    local af al bf bl
    af=$(ipv4_to_int "$(ipv4_cidr_first "$a")") || return 1
    al=$(ipv4_to_int "$(ipv4_cidr_last "$a")") || return 1
    bf=$(ipv4_to_int "$(ipv4_cidr_first "$b")") || return 1
    bl=$(ipv4_to_int "$(ipv4_cidr_last "$b")") || return 1
    (( af <= bl && bf <= al ))
}

valid_cidr_any() { valid_ipv4_cidr "$1" || valid_ipv6_cidr "$1"; }

# ==============================================================================
# Generic helpers
# ==============================================================================
arta_random_hex() { od -An -N"${1:-8}" -tx1 /dev/urandom | tr -d ' \n'; }

arta_trim() {
    local s="$*"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

arta_lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

arta_version_ge() {
    # arta_version_ge 7.15.2 7.10 -> 0 when $1 >= $2
    local i
    local -a ver_a=() ver_b=()
    IFS=. read -r -a ver_a <<<"$1"
    IFS=. read -r -a ver_b <<<"$2"
    for ((i=0; i<${#ver_b[@]}; i++)); do
        local x="${ver_a[i]:-0}" y="${ver_b[i]:-0}"
        x="${x//[^0-9]/}"; y="${y//[^0-9]/}"
        x="${x:-0}"; y="${y:-0}"
        if (( 10#$x > 10#$y )); then return 0; fi
        if (( 10#$x < 10#$y )); then return 1; fi
    done
    return 0
}

arta_json_escape() {
    # Escape a string for embedding in a JSON document.
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/\\t/g' | tr -d '\n'
}

# Prompt for a value with a default. Echoes the answer.
arta_prompt() {
    local label="$1" default="${2:-}" answer=""
    if [[ ! -t 0 ]]; then printf '%s' "$default"; return 0; fi
    if [[ -n "$default" ]]; then
        read -r -p "$label [$default]: " answer </dev/tty || true
        printf '%s' "${answer:-$default}"
    else
        read -r -p "$label: " answer </dev/tty || true
        printf '%s' "$answer"
    fi
}

arta_prompt_secret() {
    local label="$1" answer=""
    read -r -s -p "$label: " answer </dev/tty || true
    printf '\n' >&2
    printf '%s' "$answer"
}

arta_confirm() {
    local question="$1" default="${2:-n}" answer=""
    if [[ "${ARTA_ASSUME_YES}" == "1" ]]; then arta_info "$question -> yes (non-interactive)"; return 0; fi
    if [[ ! -t 0 ]]; then return 1; fi
    if [[ "$default" == "y" ]]; then
        read -r -p "$question [Y/n]: " answer </dev/tty || true
        [[ -z "$answer" || "$answer" =~ ^[Yy] ]]
    else
        read -r -p "$question [y/N]: " answer </dev/tty || true
        [[ "$answer" =~ ^[Yy] ]]
    fi
}

arta_pause() {
    [[ -t 0 ]] || return 0
    read -r -p "Press Enter to continue..." _ </dev/tty || true
}

# ==============================================================================
# Network probes
# ==============================================================================
arta_iface_exists() { ip link show dev "$1" >/dev/null 2>&1; }

arta_iface_up() {
    # WireGuard views its operstate as "unknown" even when administratively up,
    # so check the link flags first and accept up/unknown afterwards.
    local state flags
    state="$(cat "/sys/class/net/$1/operstate" 2>/dev/null || true)"
    flags="$(ip link show dev "$1" 2>/dev/null | head -n1 || true)"
    [[ -n "$flags" ]] || return 1
    [[ "$flags" == *",UP"* || "$flags" == *"<UP"* || "$flags" == *",UP,"* ]] || return 1
    [[ "$state" == "up" || "$state" == "unknown" || -z "$state" ]]
}

arta_iface_addr4() { ip -4 -o addr show dev "$1" 2>/dev/null | awk '{print $4}' | head -n1; }
arta_iface_addr6() { ip -6 -o addr show dev "$1" scope global 2>/dev/null | awk '{print $4}' | head -n1; }

arta_default_gw() { ip -4 route show default 2>/dev/null | awk '/default/ {for (i=1;i<=NF;i++) if ($i=="via") {print $(i+1); exit}}'; }

arta_default_if() { ip -4 route show default 2>/dev/null | awk '/default/ {for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}'; }

arta_route_get() {
    # arta_route_get <dest> [table] [mark]
    local dst="$1" table="${2:-}" mark="${3:-}"
    local -a args=(-4 route get "$dst")
    [[ -n "$table" ]] && args+=("table" "$table")
    [[ -n "$mark" ]] && args+=("mark" "$mark")
    ip "${args[@]}" 2>/dev/null | head -n1
}

arta_public_ip() {
    local ip="" url
    for url in "https://api.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com" "https://ipinfo.io/ip"; do
        ip="$(curl -4 -fsS --max-time 6 "$url" 2>/dev/null | tr -d ' \r\n')" || continue
        valid_ipv4 "$ip" && { printf '%s' "$ip"; return 0; }
    done
    local ifc
    ifc="$(arta_default_if)"
    [[ -n "$ifc" ]] && arta_iface_addr4 "$ifc" | cut -d/ -f1
    return 0
}

arta_ping_ok() {
    # arta_ping_ok <host> [count] [timeout] [extra args...]
    local host="${1:-}" count="${2:-2}" timeout="${3:-2}"
    [[ -n "$host" ]] || return 1
    shift 3 2>/dev/null || true
    ping -c "$count" -W "$timeout" "$@" "$host" >/dev/null 2>&1
}

arta_port_listening() {
    local port="$1"
    ss -H -lntu 2>/dev/null | awk -v p=":$port" '$5 ~ p || $4 ~ p {found=1} END{exit !found}'
}

arta_ip_in_any_cidr() {
    local ip="$1"; shift
    local c
    for c in "$@"; do
        [[ -z "$c" ]] && continue
        if valid_ipv4_cidr "$c" && valid_ipv4 "$ip"; then
            ipv4_in_cidr "$ip" "$c" && return 0
        fi
    done
    return 1
}

# ==============================================================================
# cgroup v2 helpers (used by the cgroup classifier)
# ==============================================================================
# Resolve the real cgroup2 path of the slice/service that runs Xray. systemd may
# nest a slice (e.g. arta.slice/arta-xray.slice/x-ui.service), so the path cannot
# be assumed from the slice name alone. XRAY_CGROUP_PATH overrides detection.
arta_cgroup_path_for_slice() {
    local slice="${1:-arta-xray.slice}" pid cg dir
    if [[ -n "${XRAY_CGROUP_PATH:-}" ]]; then
        printf '%s' "${XRAY_CGROUP_PATH#/}"
        return 0
    fi
    for pid in $(pgrep -f 'xray' 2>/dev/null); do
        [[ -r "/proc/$pid/cgroup" ]] || continue
        cg="$(awk -F: '$1=="0" {print $3}' "/proc/$pid/cgroup" 2>/dev/null)"
        cg="${cg#/}"
        [[ -z "$cg" ]] && continue
        # Match the whole dedicated slice, not just the panel service, so child
        # scopes (and diagnostic commands run in the slice) are classified too.
        if [[ "$cg" == "$slice" || "$cg" == "$slice/"* ]]; then
            printf '%s' "$slice"
            return 0
        fi
        if [[ "$cg" == *"/$slice/"* ]]; then
            printf '%s' "${cg%%/$slice/*}/$slice"
            return 0
        fi
        if [[ "$cg" == *"/$slice" ]]; then
            printf '%s' "$cg"
            return 0
        fi
    done
    dir="$(find /sys/fs/cgroup -maxdepth 4 -type d -name "$slice" 2>/dev/null | head -n1)"
    if [[ -n "$dir" ]]; then
        printf '%s' "${dir#/sys/fs/cgroup/}"
        return 0
    fi
    printf '%s' "$slice"
}

# Number of components in a cgroup path -> nft "level" value.
arta_cgroup_level() {
    local path="${1:-}"
    printf '%s' $(( $(printf '%s' "$path" | tr -cd '/' | wc -c) + 1 ))
}


# ==============================================================================
# Config access shim (config.sh provides the real implementation)
# ==============================================================================
arta_cfg() {
    local key="$1" def="${2:-}"
    printf '%s' "${!key:-$def}"
}

arta_bool() {
    case "$(arta_lower "${1:-}")" in
        1|yes|true|on|enabled|y) printf '1' ;;
        *) printf '0' ;;
    esac
}

# ==============================================================================
# Misc
# ==============================================================================
arta_require_bash5() {
    (( BASH_VERSINFO[0] >= 4 )) || arta_die 78 "Bash >= 4.3 is required (found $BASH_VERSION)."
}

arta_hostname() {
    local h=""
    [[ -r /etc/hostname ]] && h="$(head -n1 /etc/hostname)"
    [[ -z "$h" ]] && h="$(hostname 2>/dev/null)"
    [[ -z "$h" ]] && h="arta-gateway"
    printf '%s' "$h"
}

arta_bytes() {
    local b="${1:-0}"
    awk -v b="$b" 'BEGIN {
      split("B KB MB GB TB PB", u, " "); i=1;
      while (b >= 1024 && i < 6) { b/=1024; i++ }
      printf "%.2f %s", b, u[i]
    }'
}

arta_duration_human() {
    local s="${1:-0}"
    if (( s < 60 )); then printf '%ds' "$s"
    elif (( s < 3600 )); then printf '%dm%ds' $((s/60)) $((s%60))
    elif (( s < 86400 )); then printf '%dh%dm' $((s/3600)) $(((s%3600)/60))
    else printf '%dd%dh' $((s/86400)) $(((s%86400)/3600))
    fi
}

: