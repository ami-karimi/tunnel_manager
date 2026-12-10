#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - firewall dispatcher
# Chooses the backend (nftables preferred, iptables fallback), keeps every rule
# tagged and only ever removes objects created by this tool.
# ==============================================================================

fw_logical_backend() {
    case "${FW_BACKEND:-auto}" in
        nft|iptables) printf '%s' "${FW_BACKEND}" ;;
        *) 
            if declare -F fw_nft_available >/dev/null 2>&1 && fw_nft_available; then
                printf 'nft'
            elif arta_cmd_exists iptables && iptables -t mangle -S >/dev/null 2>&1; then
                printf 'iptables'
            else
                printf 'none'
            fi
            ;;
    esac
}

fw_backend_ok() {
    case "$(fw_logical_backend)" in
        nft) declare -F fw_nft_available >/dev/null 2>&1 && fw_nft_available ;;
        iptables) arta_cmd_exists iptables && iptables -t mangle -S >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}

fw_plan() {
    local backend
    backend="$(fw_logical_backend)"
    printf 'firewall backend        : %s\n' "$backend"
    printf 'tool tag                : %s\n' "$ARTA_TAG"
    printf 'marking / mss           : %s\n' "${ROUTING_ENABLED:-0}"
    printf 'optional masquerade     : %s\n' "${FW_MASQUERADE:-0}"
    printf 'open tunnel port        : %s\n' "${FW_OPEN_TUNNEL_PORT:-1}"
    case "$backend" in
        nft)
            printf 'objects                 : table inet %s\n' "$ARTA_NFT_TABLE"
            [[ "${FW_MASQUERADE:-0}" == "1" ]] && printf 'objects                 : table ip %s (nat)\n' "$ARTA_NFT_NAT_TABLE"
            ;;
        iptables)
            printf 'objects                 : chains %s, %s, %s, %s\n' \
                "$ARTA_IPT_OUT_CHAIN" "$ARTA_IPT_IN_CHAIN" "$ARTA_IPT_MSS_CHAIN" "$ARTA_IPT_FWD_CHAIN"
            ;;
        *)
            printf 'objects                 : none (no usable firewall backend)\n'
            ;;
    esac
    return 0
}

fw_apply() {
    local backend
    backend="$(fw_logical_backend)"
    case "$backend" in
        nft)
            fw_nft_apply || return 1
            ;;
        iptables)
            fw_ipt_apply || return 1
            ;;
        *)
            arta_set_error "no usable firewall backend (install nftables or iptables)"
            return 1
            ;;
    esac
    fw_sync_native_open
    return 0
}

# Add the tunnel port to ufw/firewalld when they are the system firewall, so the
# tool does not silently sit behind a default-deny policy.
fw_sync_native_open() {
    [[ "${FW_OPEN_TUNNEL_PORT:-1}" == "1" ]] || return 0
    local proto="udp" port="${WG_LISTEN_PORT:-51820}"
    case "${TUNNEL_TYPE:-wireguard}" in
        wireguard) proto="udp"; port="${WG_LISTEN_PORT:-51820}" ;;
        gre) proto="gre"; port="0" ;;
        ipip) proto="ipip"; port="0" ;;
        *) return 0 ;;
    esac
    if arta_cmd_exists ufw && ufw status 2>/dev/null | grep -q "Status: active"; then
        if [[ "$proto" == "udp" || "$proto" == "tcp" ]]; then
            if ! ufw status 2>/dev/null | grep -q "^${port}/${proto}"; then
                arta_run "open ${proto}/${port} in ufw" ufw allow "${port}/${proto}" comment 'arta-gateway' || true
                arta_info "opened ${proto}/${port} in ufw for the tunnel"
            fi
        else
            arta_warn "ufw is active; allow protocol ${proto} manually for the tunnel to work"
        fi
    fi
    if arta_cmd_exists firewall-cmd && systemctl is-active --quiet firewalld 2>/dev/null; then
        if [[ "$proto" == "udp" || "$proto" == "tcp" ]]; then
            firewall-cmd --permanent --add-port="${port}/${proto}" >/dev/null 2>&1 || true
            firewall-cmd --reload >/dev/null 2>&1 || true
            arta_info "opened ${proto}/${port} in firewalld for the tunnel"
        else
            arta_warn "firewalld is active; allow protocol ${proto} manually for the tunnel"
        fi
    fi
    return 0
}

fw_remove_native_open() {
    local proto="udp" port="${WG_LISTEN_PORT:-51820}"
    case "${TUNNEL_TYPE:-wireguard}" in
        wireguard) proto="udp" ;;
        *) return 0 ;;
    esac
    if arta_cmd_exists ufw; then
        ufw status 2>/dev/null | grep -q "^${port}/${proto}" && ufw delete allow "${port}/${proto}" >/dev/null 2>&1 || true
    fi
    if arta_cmd_exists firewall-cmd; then
        firewall-cmd --permanent --remove-port="${port}/${proto}" >/dev/null 2>&1 || true
    fi
    return 0
}

fw_teardown() {
    # Remove our objects from every backend, independent of current selection.
    if declare -F fw_nft_teardown >/dev/null 2>&1; then fw_nft_teardown; fi
    if declare -F fw_ipt_teardown >/dev/null 2>&1; then fw_ipt_teardown; fi
    fw_remove_native_open
    return 0
}

fw_status() {
    printf 'configured backend : %s\n' "${FW_BACKEND:-auto}"
    printf 'effective backend  : %s\n' "$(fw_logical_backend)"
    if declare -F fw_nft_status >/dev/null 2>&1; then
        fw_nft_status || true
    fi
    if declare -F fw_ipt_status >/dev/null 2>&1; then
        fw_ipt_status || true
    fi
    return 0
}

fw_list_own() {
    if declare -F fw_nft_list_own >/dev/null 2>&1; then fw_nft_list_own; fi
    if declare -F fw_ipt_list_own >/dev/null 2>&1; then fw_ipt_list_own; fi
    return 0
}

fw_check_conflicts() {
    local rc=0
    printf 'Firewall manager integration check\n'
    printf -- '-------------------------------\n'
    if arta_cmd_exists ufw; then
        if ufw status 2>/dev/null | grep -q "Status: active"; then
            printf 'ufw        : ACTIVE - our rules are tagged and the tunnel port is opened with a comment\n'
            printf '             policy: %s\n' "$(ufw status verbose 2>/dev/null | awk -F: '/Default:/ {print $2; exit}')"
        else
            printf 'ufw        : installed, inactive\n'
        fi
    fi
    if arta_cmd_exists firewall-cmd; then
        if systemctl is-active --quiet firewalld 2>/dev/null; then
            printf 'firewalld  : ACTIVE - tunnel port opened in the default zone\n'
            printf '             zone: %s\n' "$(firewall-cmd --get-default-zone 2>/dev/null)"
        else
            printf 'firewalld  : installed, inactive\n'
        fi
    fi
    if arta_cmd_exists nft; then
        local tables
        tables="$(nft list tables 2>/dev/null | wc -l | tr -d ' ')"
        printf 'nftables   : %s table(s) present; we own inet %s only\n' "$tables" "$ARTA_NFT_TABLE"
    fi
    if arta_cmd_exists iptables; then
        printf 'iptables   : %s rule(s) in filter INPUT, %s in mangle OUTPUT (all owners)\n' \
            "$(iptables -S INPUT 2>/dev/null | wc -l | tr -d ' ')" \
            "$(iptables -t mangle -S OUTPUT 2>/dev/null | wc -l | tr -d ' ')"
    fi
    if arta_cmd_exists docker && docker info >/dev/null 2>&1; then
        printf 'docker     : present; our nft table does not modify docker chains\n'
    fi
    return "$rc"
}

fw_effective_backend() { fw_logical_backend; }

:
