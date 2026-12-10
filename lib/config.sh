#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - configuration schema and persistence
# ==============================================================================

ARTA_CONF_MAIN="${ARTA_ETC}/config.conf"
ARTA_CONF_TUNNEL="${ARTA_ETC}/tunnel.conf"
ARTA_CONF_ROUTING="${ARTA_ETC}/routing.conf"
ARTA_CONF_FIREWALL="${ARTA_ETC}/firewall.conf"
ARTA_CONF_EXCLUSIONS="${ARTA_ETC}/exclusions.conf"
ARTA_BACKUP_DIR="${ARTA_ETC}/backups"
ARTA_LOG_DIR="${ARTA_ETC}/logs"

# Associative schema: key -> file, default, validator, secret flag.
declare -gA ARTA_SCHEMA_FILE=()
declare -gA ARTA_SCHEMA_DEFAULT=()
declare -gA ARTA_SCHEMA_VALIDATOR=()
declare -gA ARTA_SCHEMA_SECRET=()
ARTA_SCHEMA_READY=0

arta_schema_add() {
    # arta_schema_add <file> <key> <default> <validator> [secret]
    local file="$1" key="$2" def="$3" val="$4" secret="${5:-0}"
    ARTA_SCHEMA_FILE["$key"]="$file"
    ARTA_SCHEMA_DEFAULT["$key"]="$def"
    ARTA_SCHEMA_VALIDATOR["$key"]="$val"
    ARTA_SCHEMA_SECRET["$key"]="$secret"
}

arta_config_schema() {
    (( ARTA_SCHEMA_READY == 1 )) && return 0
    local M="config" T="tunnel" R="routing" F="firewall"

    # ---- config.conf -------------------------------------------------------
    arta_schema_add "$M" CONFIG_SCHEMA_VERSION  "2"        "uint"
    arta_schema_add "$M" INSTALL_DATE          ""         "opt:any"
    arta_schema_add "$M" ARTA_VERSION          "2.0.0"    "any"
    arta_schema_add "$M" DISTRO_ID             ""         "opt:any"
    arta_schema_add "$M" DISTRO_VERSION        ""         "opt:any"
    arta_schema_add "$M" KERNEL_VERSION        ""         "opt:any"
    arta_schema_add "$M" PRIMARY_IF            ""         "opt:ifname"
    arta_schema_add "$M" PUBLIC_IP             ""         "opt:ipv4"
    arta_schema_add "$M" DEFAULT_GW            ""         "opt:ipv4"
    arta_schema_add "$M" SSH_SERVICE           "ssh"      "opt:any"
    arta_schema_add "$M" SSH_PORT              "22"       "port"
    arta_schema_add "$M" SSH_LISTEN_ADDR       ""         "opt:any"
    arta_schema_add "$M" PANEL_SERVICE         ""         "opt:any"
    arta_schema_add "$M" PANEL_PORT            ""         "opt:port"
    arta_schema_add "$M" PANEL_API_PORT        ""         "opt:port"
    arta_schema_add "$M" XRAY_SERVICE          ""         "opt:any"
    arta_schema_add "$M" XRAY_BIN              ""         "opt:any"
    arta_schema_add "$M" XRAY_USER             ""         "opt:any"
    arta_schema_add "$M" XRAY_UID              ""         "opt:uint"
    arta_schema_add "$M" XRAY_GROUP            ""         "opt:any"
    arta_schema_add "$M" XRAY_KIND             "unknown"  "any"
    arta_schema_add "$M" HAS_SYSTEMD           "1"        "bool"
    arta_schema_add "$M" WIZARD_DONE           "0"        "bool"
    arta_schema_add "$M" SETUP_COMPLETE        "0"        "bool"
    arta_schema_add "$M" SSH_PROTECT           "1"        "bool"
    arta_schema_add "$M" PANEL_PROTECT         "1"        "bool"
    arta_schema_add "$M" DNS_SERVERS           "1.1.1.1 8.8.8.8" "opt:any"
    arta_schema_add "$M" LOG_RETENTION_DAYS    "30"       "uint"
    arta_schema_add "$M" BACKUP_KEEP           "20"       "uint"
    arta_schema_add "$M" SAFE_APPLY_TIMEOUT    "120"      "uint"
    arta_schema_add "$M" CONSOLE_FAILSAFE      "1"        "bool"
    arta_schema_add "$M" MONITOR_INTERVAL      "2"        "uint"

    # ---- tunnel.conf -------------------------------------------------------
    arta_schema_add "$T" TUNNEL_TYPE           "wireguard" "enum:wireguard|gre|ipip"
    arta_schema_add "$T" TUN_NAME              "wg-arta"   "ifname"
    arta_schema_add "$T" TUN_MTU               "1420"      "mtu"
    arta_schema_add "$T" TUN_IPV4_ENABLED      "1"         "bool"
    arta_schema_add "$T" LINUX_TUN_IP          "10.200.200.1" "ipv4"
    arta_schema_add "$T" MIKROTIK_TUN_IP       "10.200.200.2" "ipv4"
    arta_schema_add "$T" TUN_PREFIX            "30"        "opt:uint"
    arta_schema_add "$T" TUN_IPV6_ENABLED      "0"         "bool"
    arta_schema_add "$T" LINUX_TUN_IP6         "fd00:200:200::1" "opt:ipv6"
    arta_schema_add "$T" MIKROTIK_TUN_IP6      "fd00:200:200::2" "opt:ipv6"
    arta_schema_add "$T" TUN_PREFIX6           "64"        "opt:uint"
    arta_schema_add "$T" KEEPALIVE             "25"        "keepalive"
    arta_schema_add "$T" WG_LISTEN_PORT        "51820"     "port"
    arta_schema_add "$T" WG_PRIVATE_KEY        ""          "opt:any" 1
    arta_schema_add "$T" WG_PUBLIC_KEY         ""          "opt:any"
    arta_schema_add "$T" WG_PEER_PUBLIC_KEY    ""          "opt:any"
    arta_schema_add "$T" WG_PEER_PSK           ""          "opt:any" 1
    arta_schema_add "$T" WG_PEER_ENDPOINT      ""          "opt:any"
    arta_schema_add "$T" WG_PEER_PORT          "51820"     "port"
    arta_schema_add "$T" GRE_LOCAL             ""          "opt:ipv4"
    arta_schema_add "$T" GRE_REMOTE            ""          "opt:any"
    arta_schema_add "$T" GRE_KEY               "0"         "opt:uint"
    arta_schema_add "$T" GRE_TTL               "64"        "opt:uint"
    arta_schema_add "$T" IPSEC_ENABLED         "0"         "bool"
    arta_schema_add "$T" IPSEC_PSK             ""          "opt:any" 1
    arta_schema_add "$T" IPSEC_MODE            "transport" "enum:transport|tunnel"
    arta_schema_add "$T" MSS_CLAMP             "1"         "bool"
    arta_schema_add "$T" MSS_VALUE             "1360"      "mtu"
    arta_schema_add "$T" TUN_STATE             "down"      "any"

    # ---- routing.conf ------------------------------------------------------
    arta_schema_add "$R" ROUTING_ENABLED       "0"         "bool"
    arta_schema_add "$R" ROUTE_TABLE_ID        "1000"      "table"
    arta_schema_add "$R" FW_MARK               "0x1a2b"    "mark"
    arta_schema_add "$R" FW_MARK_MASK          "0xffffffff" "mark"
    arta_schema_add "$R" CLASSIFIER            "cgroup"    "enum:auto|cgroup|uid|xray-mark|global|none"
    arta_schema_add "$R" XRAY_SLICE            "arta-xray.slice" "any"
    arta_schema_add "$R" XRAY_CGROUP_PATH      ""          "opt:any"
    arta_schema_add "$R" ROUTING_MODE          "all"       "enum:all|ipv4|ipv6|destinations|ports|protocol"
    arta_schema_add "$R" ROUTED_PORTS          ""          "opt:port_list"
    arta_schema_add "$R" ROUTED_PROTOCOLS      ""          "opt:proto_list"
    arta_schema_add "$R" ALLOWED_DESTS         ""          "opt:cidr_list"
    arta_schema_add "$R" EXCLUDED_DESTS        ""          "opt:cidr_list"
    arta_schema_add "$R" EXCLUDED_SRCS         ""          "opt:cidr_list"
    arta_schema_add "$R" EXCLUDED_IFACES       ""          "opt:iface_list"
    arta_schema_add "$R" INCLUDE_DNS           "1"         "bool"
    arta_schema_add "$R" IPV6_ROUTE            "off"       "enum:auto|on|off"
    arta_schema_add "$R" FAILOVER_MODE         "hold"      "enum:hold|main|drop"
    arta_schema_add "$R" LOOP_GUARD            "1"         "bool"
    arta_schema_add "$R" RT_SRC_ADDR           ""          "opt:ipv4"
    arta_schema_add "$R" RULE_PRIORITY         "1000"      "table"
    arta_schema_add "$R" FAILOVER_CHECK_SECONDS "30"       "uint"
    arta_schema_add "$R" APPLIED_SIGNATURE     ""          "opt:any"

    # ---- firewall.conf -----------------------------------------------------
    arta_schema_add "$F" FW_ENABLED            "1"         "bool"
    arta_schema_add "$F" FW_BACKEND            "auto"      "enum:auto|nft|iptables"
    arta_schema_add "$F" FW_MANAGE_FORWARD     "1"         "bool"
    arta_schema_add "$F" FW_MASQUERADE         "0"         "bool"
    arta_schema_add "$F" FW_MSS_CLAMP          "1"         "bool"
    arta_schema_add "$F" FW_OPEN_TUNNEL_PORT   "1"         "bool"
    arta_schema_add "$F" FW_PROTECT_MANAGEMENT "1"         "bool"
    arta_schema_add "$F" FW_CONNTRACK_RESTORE  "1"         "bool"
    arta_schema_add "$F" FW_APPLIED_SIGNATURE  ""          "opt:any"

    ARTA_SCHEMA_READY=1
}

# ==============================================================================
# Value validation
# ==============================================================================
arta_validate_value() {
    # arta_validate_value <spec> <value>
    local spec="$1" val="$2" allow_empty=0 item
    if [[ "$spec" == opt:* ]]; then allow_empty=1; spec="${spec#opt:}"; fi
    if [[ -z "$val" ]]; then (( allow_empty )) && return 0; return 1; fi
    case "$spec" in
        any) return 0 ;;
        ipv4) valid_ipv4 "$val" ;;
        ipv4_cidr) valid_ipv4_cidr "$val" ;;
        ipv6) valid_ipv6 "$val" ;;
        ipv6_cidr) valid_ipv6_cidr "$val" ;;
        port) valid_port "$val" ;;
        port_list) valid_port_list "$val" ;;
        uint) valid_uint "$val" ;;
        ifname) valid_ifname "$val" ;;
        table) valid_table_id "$val" ;;
        mark) valid_mark "$val" ;;
        mtu) valid_mtu "$val" ;;
        keepalive) valid_keepalive "$val" ;;
        bool) [[ "$val" == "0" || "$val" == "1" ]] ;;
        cidr_list)
            IFS="," read -r -a __c <<<"${val// /,}"
            ((${#__c[@]} > 0)) || return 1
            for item in "${__c[@]}"; do
                [[ -z "$item" ]] && continue
                valid_cidr_any "$item" || return 1
            done ;;
        proto_list)
            IFS="," read -r -a __p <<<"${val// /,}"
            ((${#__p[@]} > 0)) || return 1
            for item in "${__p[@]}"; do
                [[ -z "$item" ]] && continue
                valid_proto "$item" || return 1
            done ;;
        iface_list)
            IFS="," read -r -a __i <<<"${val// /,}"
            for item in "${__i[@]}"; do
                [[ -z "$item" ]] && continue
                valid_ifname "$item" || return 1
            done ;;
        enum:*)
            local allowed="${spec#enum:}" opt
            local IFS="|"
            for opt in $allowed; do [[ "$val" == "$opt" ]] && return 0; done
            return 1 ;;
        *) return 0 ;;
    esac
}

# ==============================================================================
# Load / save
# ==============================================================================
arta_config_defaults() {
    arta_config_schema
    local k
    for k in "${!ARTA_SCHEMA_DEFAULT[@]}"; do
        printf -v "$k" '%s' "${ARTA_SCHEMA_DEFAULT[$k]}"
    done
    # Point the primary config path variables at the runtime locations.
    ARTA_CONF_MAIN="${ARTA_ETC}/config.conf"
    ARTA_CONF_TUNNEL="${ARTA_ETC}/tunnel.conf"
    ARTA_CONF_ROUTING="${ARTA_ETC}/routing.conf"
    ARTA_CONF_FIREWALL="${ARTA_ETC}/firewall.conf"
    ARTA_CONF_EXCLUSIONS="${ARTA_ETC}/exclusions.conf"
    ARTA_BACKUP_DIR="${ARTA_ETC}/backups"
    ARTA_LOG_DIR="${ARTA_ETC}/logs"
}

# Parse one key=value file without executing it.
arta_config_parse_file() {
    local file="$1" line key val
    [[ -r "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*$ ]] && continue
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        val="${line#*=}"
        key="$(arta_trim "$key")"
        [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]] || continue
        # strip optional surrounding quotes
        if [[ "$val" == \"*\" && "$val" == *\" && ${#val} -ge 2 ]]; then
            val="${val:1:${#val}-2}"
        elif [[ "$val" == \'*\' && "$val" == *\' && ${#val} -ge 2 ]]; then
            val="${val:1:${#val}-2}"
        fi
        printf -v "$key" '%s' "$val"
        export "${key?}" 2>/dev/null || true
    done <"$file"
}

arta_config_load() {
    arta_config_defaults
    local f
    for f in "$ARTA_CONF_MAIN" "$ARTA_CONF_TUNNEL" "$ARTA_CONF_ROUTING" "$ARTA_CONF_FIREWALL"; do
        arta_config_parse_file "$f"
    done
    return 0
}

arta_config_ensure_files() {
    local f
    arta_ensure_dir "$ARTA_ETC" 0750 || return 1
    arta_ensure_dir "$ARTA_BACKUP_DIR" 0700 || return 1
    arta_ensure_dir "$ARTA_LOG_DIR" 0750 || return 1
    for f in "$ARTA_CONF_MAIN" "$ARTA_CONF_TUNNEL" "$ARTA_CONF_ROUTING" "$ARTA_CONF_FIREWALL" "$ARTA_CONF_EXCLUSIONS"; do
        [[ -e "$f" ]] && continue
        {
            printf '# Arta V2Ray Traffic Gateway - %s\n' "$(basename "$f")"
            printf '# Managed by arta-gateway. Manual edits are allowed but validated.\n'
        } | arta_atomic_write "$f" 0600 || return 1
    done
    return 0
}

# Write defaults for every key that is missing from its file.
arta_config_seed() {
    arta_config_schema
    local k file
    for k in "${!ARTA_SCHEMA_FILE[@]}"; do
        file="$(arta_config_path_for_file "${ARTA_SCHEMA_FILE[$k]}")" || continue
        [[ -f "$file" ]] || continue
        if ! grep -qE "^[[:space:]]*${k}=" "$file" 2>/dev/null; then
            arta_config_set "$k" "${ARTA_SCHEMA_DEFAULT[$k]}" 1 || return 1
        fi
    done
    return 0
}

arta_config_path_for_file() {
    case "$1" in
        config) printf '%s' "$ARTA_CONF_MAIN" ;;
        tunnel) printf '%s' "$ARTA_CONF_TUNNEL" ;;
        routing) printf '%s' "$ARTA_CONF_ROUTING" ;;
        firewall) printf '%s' "$ARTA_CONF_FIREWALL" ;;
        exclusions) printf '%s' "$ARTA_CONF_EXCLUSIONS" ;;
        *) return 1 ;;
    esac
}

arta_config_file_of() {
    local key="$1"
    arta_config_schema
    [[ -n "${ARTA_SCHEMA_FILE[$key]:-}" ]] || return 1
    arta_config_path_for_file "${ARTA_SCHEMA_FILE[$key]}"
}

arta_config_is_secret() {
    arta_config_schema
    [[ "${ARTA_SCHEMA_SECRET[${1:-}]:-0}" == "1" ]]
}

# Set a key: validate, persist atomically, update the in-memory value.
# Usage: arta_config_set <key> <value> [skip_validation]
arta_config_set() {
    local key="$1" value="${2:-}" skip="${3:-0}" file
    arta_config_schema
    if [[ -z "${ARTA_SCHEMA_FILE[$key]:-}" && "$key" != ARTA_VERSION ]]; then
        arta_err "Unknown configuration key: $key"
        return 1
    fi
    if [[ "$skip" != "1" ]]; then
        local spec="${ARTA_SCHEMA_VALIDATOR[$key]:-any}"
        if ! arta_validate_value "$spec" "$value"; then
            arta_err "Invalid value for $key: '$value' (expected $spec)"
            return 1
        fi
    fi
    arta_ensure_dir "$ARTA_ETC" 0750 || return 1
    if [[ -n "${ARTA_SCHEMA_FILE[$key]:-}" ]]; then
        file="$(arta_config_path_for_file "${ARTA_SCHEMA_FILE[$key]}")" || return 1
    else
        file="$ARTA_CONF_MAIN"
    fi
    # Remove a stale duplicate from other files first.
    local other
    for other in "$ARTA_CONF_MAIN" "$ARTA_CONF_TUNNEL" "$ARTA_CONF_ROUTING" "$ARTA_CONF_FIREWALL"; do
        [[ "$other" == "$file" ]] && continue
        [[ -f "$other" ]] || continue
        if grep -qE "^[[:space:]]*${key}=" "$other" 2>/dev/null; then
            local tmp; tmp="$(mktemp)" || return 1
            grep -vE "^[[:space:]]*${key}=" "$other" >"$tmp" || true
            cat "$tmp" | arta_atomic_write "$other" 0600
            rm -f "$tmp"
        fi
    done
    local tmp; tmp="$(mktemp)" || return 1
    if [[ -f "$file" ]]; then
        awk -v key="$key" -v val="$value" \
            'BEGIN { done = 0 }
             $0 ~ "^[[:space:]]*" key "=" { print key "=" val; done = 1; next }
             { print }
             END { if (!done) print key "=" val }' "$file" >"$tmp" || { rm -f "$tmp"; return 1; }
    else
        printf '%s=%s\n' "$key" "$value" >"$tmp"
    fi
    arta_atomic_write "$file" 0600 <"$tmp" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
    printf -v "$key" '%s' "$value"
    export "${key?}" 2>/dev/null || true
    arta_debug "config: $key set in $(basename "$file")"
    return 0
}

arta_config_get() {
    local key="$1" def="${2:-}"
    printf '%s' "${!key:-$def}"
}

# Print every schema key with its persisted value (secrets redacted by default).
arta_config_dump() {
    local show_secrets="${1:-0}" k v
    arta_config_schema
    for k in $(printf '%s\n' "${!ARTA_SCHEMA_FILE[@]}" | sort); do
        v="${!k:-}"
        if [[ "$show_secrets" != "1" ]] && arta_config_is_secret "$k"; then
            [[ -n "$v" ]] && v="<redacted>" || v=""
        fi
        printf '%s=%s\n' "$k" "$v"
    done
}

# Validate the whole configuration. Prints errors, returns non-zero on failure.
arta_config_validate() {
    arta_config_schema
    local k rc=0 spec v
    for k in "${!ARTA_SCHEMA_FILE[@]}"; do
        spec="${ARTA_SCHEMA_VALIDATOR[$k]:-any}"
        v="${!k:-}"
        if ! arta_validate_value "$spec" "$v"; then
            arta_err "Config error: $k='$v' (expected $spec)"
            rc=1
        fi
    done
    # Cross-field checks
    if [[ "${TUNNEL_TYPE:-}" == "wireguard" ]]; then
        if [[ "${TUN_IPV4_ENABLED:-1}" == "1" && -z "${WG_PEER_PUBLIC_KEY:-}" ]]; then
            arta_warn "WireGuard peer public key is not set yet (needed to bring the tunnel up)"
        fi
    fi
    if [[ "${TUN_IPV4_ENABLED:-1}" != "1" && "${TUN_IPV6_ENABLED:-0}" != "1" ]]; then
        arta_err "Config error: at least one of TUN_IPV4_ENABLED / TUN_IPV6_ENABLED must be 1"
        rc=1
    fi
    if [[ "${TUN_IPV4_ENABLED:-1}" == "1" ]]; then
        if valid_ipv4 "${LINUX_TUN_IP:-}" && valid_ipv4 "${MIKROTIK_TUN_IP:-}" && valid_prefix4 "${TUN_PREFIX:-}" && [[ "$TUN_PREFIX" -le 30 ]]; then
            local lnet mnet
            lnet="$(ipv4_cidr_first "${LINUX_TUN_IP}/${TUN_PREFIX}")"
            mnet="$(ipv4_cidr_first "${MIKROTIK_TUN_IP}/${TUN_PREFIX}")"
            if [[ "$lnet" != "$mnet" ]]; then
                arta_err "Config error: tunnel endpoints ${LINUX_TUN_IP} and ${MIKROTIK_TUN_IP} are not in the same /${TUN_PREFIX} subnet"
                rc=1
            fi
            if [[ "${LINUX_TUN_IP}" == "${MIKROTIK_TUN_IP}" ]]; then
                arta_err "Config error: tunnel endpoint IPs must differ"
                rc=1
            fi
        fi
    fi
    if [[ "${ROUTE_TABLE_ID:-}" == "253" || "${ROUTE_TABLE_ID:-}" == "254" || "${ROUTE_TABLE_ID:-}" == "255" ]]; then
        arta_err "Config error: ROUTE_TABLE_ID must not be a reserved table (253/254/255)"
        rc=1
    fi
    return "$rc"
}

arta_config_permissions_check() {
    local rc=0 f mode
    [[ -d "$ARTA_ETC" ]] || return 0
    mode="$(stat -c '%a' "$ARTA_ETC" 2>/dev/null || stat -f '%Lp' "$ARTA_ETC" 2>/dev/null)"
    if [[ -n "$mode" ]]; then
        local other="${mode: -1}"
        if [[ "$other" != "0" ]]; then
            arta_warn "$ARTA_ETC is readable by other users (mode $mode); tightening to 0750"
            chmod 0750 "$ARTA_ETC" 2>/dev/null || rc=1
        fi
    fi
    for f in "$ARTA_CONF_MAIN" "$ARTA_CONF_TUNNEL" "$ARTA_CONF_ROUTING" "$ARTA_CONF_FIREWALL" "$ARTA_CONF_EXCLUSIONS"; do
        [[ -f "$f" ]] || continue
        mode="$(stat -c '%a' "$f" 2>/dev/null || stat -f '%Lp' "$f" 2>/dev/null)"
        if [[ -n "$mode" && "${mode: -1}" != "0" ]]; then
            arta_warn "$(basename "$f") has mode $mode; tightening to 0600"
            chmod 0600 "$f" 2>/dev/null || rc=1
        fi
    done
    return "$rc"
}

# Comma/space separated list -> one item per line (trimmed, non-empty).
arta_config_list() {
    local v="${1:-}" item
    v="${v//,/ }"
    for item in $v; do
        [[ -n "$item" ]] && printf '%s\n' "$item"
    done
    return 0
}

: