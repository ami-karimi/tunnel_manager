#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - interactive menus (whiptail with text fallback)
# ==============================================================================

MENU_SEP="|"

menu_pause() { arta_pause; }

# Show a command output in a scrollable box and keep it visible.
menu_show() {
    local title="$1"; shift
    local tmp
    tmp="$(mktemp)"
    "$@" 2>&1 | tee "$tmp"
    if ui_whiptail; then
        ui_textbox "$title" "$tmp"
    else
        arta_pause
    fi
    rm -f "$tmp"
    return 0
}

menu_confirm_or_abort() {
    local text="$1"
    ui_yesno "Confirm" "$text" no
}

menu_main() {
    local choice
    while true; do
        choice="$(ui_menu "ARTA V2RAY TRAFFIC GATEWAY v${ARTA_VERSION}" \
            "Select an option" \
            "1|Install / Initial Setup|Detect the host, choose a tunnel, create configuration" \
            "2|Tunnel Management|Status, MTU, test, up/down, delete" \
            "3|Routing Management|Policy routing, table, rules, failover, egress test" \
            "4|Firewall Management|Backend status, our rules, NAT, MSS, conflicts" \
            "5|Port & IP Exclusions|Management ports and networks that never use the tunnel" \
            "6|Xray Traffic Settings|Detect Xray, classifier, marking, enable routing" \
            "7|MikroTik Configuration|Generated RouterOS commands and import files" \
            "8|Network Diagnostics|Ping, MTU, DNS, traceroute, packet loss" \
            "9|Monitoring & Statistics|Tunnel traffic, handshake, Xray and routing state" \
            "10|Backup & Restore|Configuration backups, restore, export" \
            "11|Service Management|systemd units, start/stop, logs" \
            "12|Configuration|View and change every setting" \
            "13|Uninstall|Remove the tool and its network objects" \
            "0|Exit|Leave the menu")" || return 0
        case "$choice" in
            1) menu_wizard ;;
            2) menu_tunnel ;;
            3) menu_routing ;;
            4) menu_firewall ;;
            5) menu_exclusions ;;
            6) menu_xray ;;
            7) menu_mikrotik ;;
            8) menu_diagnostics ;;
            9) menu_monitor ;;
            10) menu_backup ;;
            11) menu_services ;;
            12) menu_config ;;
            13) menu_uninstall ;;
            0) return 0 ;;
            *) arta_warn "unknown selection: $choice" ;;
        esac
    done
}

# ==============================================================================
# First-run wizard
# ==============================================================================
wizard_choose_tunnel() {
    local type
    type="$(ui_menu "Tunnel type" "Choose the tunnel between this server and MikroTik" \
        "wireguard|WireGuard (recommended)|Encrypted UDP, kernel speed, ~60 bytes overhead" \
        "gre|GRE|Unencrypted, lowest overhead, needs IPsec for security" \
        "ipip|IPIP|Unencrypted, IPv4 only, simplest, needs IPsec for security")" || return 1
    printf '%s' "$type"
    return 0
}

wizard_tunnel_addresses() {
    local proposal cidr first prefix lin mik
    proposal="$(tunnel_propose_subnet 2>/dev/null || true)"
    [[ -z "$proposal" ]] && proposal="10.200.200.0/30"
    cidr="$(ui_inputbox "Tunnel subnet" "Free subnet for the point-to-point link (CIDR).\nDetected conflicts are rejected.\nSuggestion: $proposal" "$proposal")" || return 1
    if ! valid_ipv4_cidr "$cidr"; then
        ui_msgbox "Invalid input" "'$cidr' is not a valid IPv4 CIDR"
        return 1
    fi
    if ! tunnel_check_subnet "$cidr" >/dev/null 2>&1; then
        ui_msgbox "Conflict" "The subnet $cidr overlaps an existing local network.\nChoose another one."
        return 1
    fi
    prefix="${cidr#*/}"
    first="$(ipv4_cidr_first "$cidr")"
    local base
    base="$(ipv4_to_int "$first")"
    lin="$(int_to_ipv4 $((base + 1)))"
    mik="$(int_to_ipv4 $((base + 2)))"
    arta_config_set TUN_PREFIX "$prefix" || return 1
    arta_config_set LINUX_TUN_IP "$lin" || return 1
    arta_config_set MIKROTIK_TUN_IP "$mik" || return 1
    arta_info "Linux tunnel IP: $lin/$prefix, MikroTik tunnel IP: $mik/$prefix"
    return 0
}

wizard_mtu() {
    local def mtu
    def="1420"
    [[ "${TUNNEL_TYPE:-wireguard}" == "gre" ]] && def="1476"
    [[ "${TUNNEL_TYPE:-wireguard}" == "ipip" ]] && def="1480"
    mtu="$(ui_inputbox "MTU" "Tunnel MTU (1280-1500 for WireGuard, 576-1476 for GRE/IPIP)" "$def")" || return 1
    if ! valid_mtu "$mtu"; then
        ui_msgbox "Invalid MTU" "MTU must be a number between 576 and 9000"
        return 1
    fi
    arta_config_set TUN_MTU "$mtu" || return 1
    return 0
}

wizard_wireguard() {
    if [[ "${TUNNEL_TYPE:-wireguard}" != "wireguard" ]]; then return 0; fi
    if ! arta_cmd_exists wg; then
        ui_msgbox "WireGuard missing" "The 'wg' tool is not installed. Run install.sh first."
        return 1
    fi
    if [[ -z "${WG_PRIVATE_KEY:-}" ]]; then
        tunnel_generate_keys || { ui_msgbox "Key error" "Could not generate WireGuard keys"; return 1; }
    fi
    local pub="${WG_PUBLIC_KEY:-}"
    local peerport="51820"
    if ! valid_port "${WG_LISTEN_PORT:-}"; then
        peerport="$(ui_inputbox "WireGuard port" "UDP listen port on this server" "51820")" || return 1
        arta_config_set WG_LISTEN_PORT "$peerport" || return 1
    else
        peerport="${WG_LISTEN_PORT}"
    fi

    local peer
    peer="$(ui_inputbox "MikroTik endpoint" "Public IP or hostname of the MikroTik that terminates the tunnel" "${WG_PEER_ENDPOINT:-}")" || return 1
    if [[ -z "$peer" ]]; then
        ui_msgbox "Endpoint required" "A MikroTik public IP/hostname is required."
        return 1
    fi
    arta_config_set WG_PEER_ENDPOINT "$peer" || return 1

    local peerkey
    peerkey="$(ui_inputbox "MikroTik public key" "WireGuard public key generated on the MikroTik.\nLeave empty to configure it later.\nThis server's public key:\n$pub" "${WG_PEER_PUBLIC_KEY:-}")" || return 1
    if [[ -n "$peerkey" ]]; then
        if ! valid_wg_key "$peerkey"; then
            ui_msgbox "Invalid key" "That does not look like a WireGuard public key (44 base64 characters)"
            return 1
        fi
        arta_config_set WG_PEER_PUBLIC_KEY "$peerkey" || return 1
    fi
    return 0
}

wizard_gre() {
    if [[ "${TUNNEL_TYPE:-wireguard}" == "wireguard" ]]; then return 0; fi
    local remote key
    remote="$(ui_inputbox "MikroTik endpoint" "Public IP of the MikroTik (GRE/IPIP remote)" "${GRE_REMOTE:-}")" || return 1
    valid_ipv4 "$remote" || { ui_msgbox "Invalid IP" "Enter an IPv4 address"; return 1; }
    arta_config_set GRE_REMOTE "$remote" || return 1
    key="$(ui_inputbox "GRE key" "Optional GRE key (0 = disabled, only used for GRE)" "${GRE_KEY:-0}")" || return 1
    if [[ "${TUNNEL_TYPE}" == "gre" ]]; then
        valid_uint "$key" || { ui_msgbox "Invalid key" "GRE key must be an unsigned integer"; return 1; }
        arta_config_set GRE_KEY "$key" || return 1
    fi
    if ui_yesno "IPsec" "GRE/IPIP are not encrypted. Enable IPsec (strongSwan) transport protection?" no; then
        arta_config_set IPSEC_ENABLED 1 || return 1
        local psk
        psk="$(ui_passwordbox "IPsec PSK" "Pre-shared key used by both sides (min 8 chars)")" || return 1
        if (("${#psk}" < 8)); then
            ui_msgbox "Weak PSK" "Use at least 8 characters"
            return 1
        fi
        arta_config_set IPSEC_PSK "$psk" || return 1
    else
        arta_config_set IPSEC_ENABLED 0 || return 1
    fi
    return 0
}

wizard_ipv6() {
    if ! ui_yesno "IPv6" "Enable an IPv6 address on the tunnel as well?" no; then
        arta_config_set TUN_IPV6_ENABLED 0 || return 1
        arta_config_set IPV6_ROUTE off || return 1
        return 0
    fi
    local lin6 mik6
    lin6="$(ui_inputbox "Linux IPv6" "IPv6 address of this server on the tunnel" "${LINUX_TUN_IP6:-fd00:200:200::1}")" || return 1
    mik6="$(ui_inputbox "MikroTik IPv6" "IPv6 address of the MikroTik on the tunnel" "${MIKROTIK_TUN_IP6:-fd00:200:200::2}")" || return 1
    if ! valid_ipv6 "$lin6" || ! valid_ipv6 "$mik6"; then
        ui_msgbox "Invalid IPv6" "Both addresses must be valid IPv6 addresses"
        return 1
    fi
    arta_config_set TUN_IPV6_ENABLED 1 || return 1
    arta_config_set LINUX_TUN_IP6 "$lin6" || return 1
    arta_config_set MIKROTIK_TUN_IP6 "$mik6" || return 1
    arta_config_set IPV6_ROUTE auto || return 1
    return 0
}

wizard_classifier() {
    if ! arta_cmd_exists systemctl; then
        arta_warn "systemd not detected: classifier preparation is limited"
    fi
    if declare -F xray_detect >/dev/null 2>&1; then
        xray_detect >/dev/null 2>&1 || true
    fi
    local choice
    choice="$(ui_menu "How to recognise Xray traffic" \
        "Only outbound sockets created by the Xray process will use the tunnel." \
        "cgroup|cgroup v2 (recommended)|Match the systemd slice of the Xray service" \
        "uid|dedicated user|Run the 3x-ui/Xray service as a dedicated user and match its uid" \
        "xray-mark|Xray sets SO_MARK|Advanced: add sockopt.mark to the Xray outbound yourself" \
        "none|Not now|Configure routing later from Xray Traffic Settings")" || return 1
    arta_config_set CLASSIFIER "$choice" || return 1
    if [[ "$choice" == "none" ]]; then
        arta_config_set ROUTING_ENABLED 0 || return 1
        return 0
    fi
    if [[ "$choice" == "xray-mark" ]]; then
        local snippet
        snippet="$(xray_mark_snippet 2>/dev/null || true)"
        ui_msgbox "Xray mark" "Add this to every Xray outbound streamSettings:\n\n${snippet:-not available}"
        arta_pause
        return 0
    fi
    if ui_yesno "Prepare classifier" "The tool will adjust the Xray/3x-ui systemd unit and restart the panel service.\nA backup of the change is kept and can be reverted from the menu.\nContinue?" yes; then
        if declare -F xray_prepare_classifier >/dev/null 2>&1; then
            xray_prepare_classifier || { ui_msgbox "Classifier" "Preparation failed: ${ARTA_LAST_ERROR}"; return 1; }
        fi
    fi
    return 0
}

wizard_exclusions() {
    if ! ui_yesno "Management exclusions" "Add the detected SSH port and 3x-ui panel port to the exclusion list now?\nThey should never be routed through the tunnel." yes; then
        return 0
    fi
    if declare -F excl_seed_management >/dev/null 2>&1; then
        excl_seed_management || arta_warn "could not add all management exclusions"
    else
        if valid_port "${SSH_PORT:-}"; then
            excl_add dport tcp "${SSH_PORT}" "" "" "SSH management" >/dev/null 2>&1 || true
        fi
        if valid_port "${PANEL_PORT:-}"; then
            excl_add dport tcp "${PANEL_PORT}" "" "" "3x-ui panel" >/dev/null 2>&1 || true
        fi
    fi
    return 0
}

wizard_show_mikrotik() {
    local tmp
    tmp="$(mktemp)"
    if declare -F mt_render >/dev/null 2>&1; then
        mt_render v7 >"$tmp" 2>/dev/null || true
        if [[ -s "$tmp" ]]; then
            if ui_whiptail; then ui_textbox "MikroTik RouterOS v7 commands" "$tmp"; else cat "$tmp"; arta_pause; fi
        else
            arta_warn "MikroTik commands are not ready yet (complete the tunnel settings first)"
        fi
    fi
    rm -f "$tmp"
    return 0
}

menu_wizard() {
    arta_require_root
    ui_header "Initial setup"
    if ! arta_confirm "Run the setup wizard? Current settings are kept as a backup." y; then
        return 0
    fi
    if declare -F detect_environment >/dev/null 2>&1; then
        detect_environment >/dev/null 2>&1 || true
        detect_save >/dev/null 2>&1 || true
    fi

    local type
    type="$(wizard_choose_tunnel)" || return 0
    arta_config_set TUNNEL_TYPE "$type" || return 0
    if declare -F tunnel_type_info >/dev/null 2>&1; then
        menu_show "Tunnel type: $type" tunnel_type_info "$type"
    fi
    if [[ "$type" == "wireguard" ]]; then
        arta_config_set TUN_NAME "wg-arta" || return 0
    else
        arta_config_set TUN_NAME "arta0" || return 0
    fi

    wizard_tunnel_addresses || return 0
    wizard_mtu || return 0
    if [[ "$type" == "wireguard" ]]; then
        wizard_wireguard || return 0
    else
        wizard_gre || return 0
    fi
    wizard_ipv6 || return 0
    wizard_classifier || return 0
    wizard_exclusions || return 0

    arta_config_set MSS_CLAMP 1 || return 0
    arta_config_set FW_MSS_CLAMP 1 || return 0
    arta_config_set FW_OPEN_TUNNEL_PORT 1 || return 0
    arta_config_set FAILOVER_MODE hold || return 0
    arta_config_set WIZARD_DONE 1 || return 0
    arta_config_set SETUP_COMPLETE 1 || return 0

    arta_config_validate || {
        ui_msgbox "Configuration" "Validation failed. Check the configuration menu.\n${ARTA_LAST_ERROR}"
        return 0
    }

    wizard_show_mikrotik

    if ! ui_yesno "Apply" "MikroTik must already be configured for the tunnel to come up.\nApply the Linux side now? (a rollback guard protects SSH)" yes; then
        ui_msgbox "Saved" "Configuration saved. Apply later from Routing Management."
        return 0
    fi
    if safe_apply apply_all; then
        ui_msgbox "Done" "Tunnel and policy routing are active.\n\nNext: configure MikroTik with the commands from menu 7."
        if declare -F svc_install_units >/dev/null 2>&1; then
            svc_install_units >/dev/null 2>&1 && arta_ok "systemd units installed (they start on boot)"
        fi
    else
        ui_msgbox "Apply failed" "The change was not applied or was rolled back.\n\n${ARTA_LAST_ERROR}"
        arta_failsafe_banner
        arta_pause
    fi
    return 0
}

# ==============================================================================
# Tunnel management
# ==============================================================================
menu_tunnel() {
    local choice
    while true; do
        choice="$(ui_menu "Tunnel Management" "Tunnel: ${TUNNEL_TYPE:-unset} / ${TUN_NAME:-unset}" \
            "1|Status|Interface state, addresses, handshake, counters" \
            "2|Test connectivity|Ping the MikroTik tunnel address" \
            "3|Bring up|Start the tunnel (WireGuard or ip tunnel)" \
            "4|Bring down|Stop the tunnel without deleting configuration" \
            "5|Change MTU|Set and apply a new MTU" \
            "6|Tunnel type info|Compare WireGuard, GRE and IPIP" \
            "7|Re-run tunnel setup|Change tunnel type, addresses or keys" \
            "8|Delete tunnel|Remove runtime state and interface configuration" \
            "0|Back|Return to the main menu")" || return 0
        case "$choice" in
            1) menu_show "Tunnel status" tunnel_status ;;
            2) menu_show "Tunnel test" tunnel_test ;;
            3) arta_require_root; tunnel_up && arta_ok "tunnel is up" || arta_err "tunnel failed: ${ARTA_LAST_ERROR}"; menu_pause ;;
            4) arta_require_root; tunnel_down && arta_ok "tunnel is down" || arta_err "tunnel stop failed"; menu_pause ;;
            5)
                arta_require_root
                local mtu
                mtu="$(ui_inputbox "MTU" "New tunnel MTU" "${TUN_MTU:-1420}")" || continue
                tunnel_set_mtu "$mtu" && arta_ok "MTU updated" || arta_err "MTU change failed: ${ARTA_LAST_ERROR}"
                menu_pause ;;
            6)
                local t
                t="$(ui_menu "Tunnel type" "Select a type for details" "wireguard|WireGuard|" "gre|GRE|" "ipip|IPIP|")" || continue
                menu_show "Tunnel type: $t" tunnel_type_info "$t" ;;
            7)
                arta_require_root
                wizard_tunnel_addresses && wizard_mtu && wizard_wireguard && wizard_gre && arta_config_validate \
                    && safe_apply apply_all || arta_err "tunnel reconfiguration failed: ${ARTA_LAST_ERROR}"
                menu_pause ;;
            8)
                arta_require_root
                if menu_confirm_or_abort "Delete the tunnel and its runtime state?"; then
                    teardown_all >/dev/null 2>&1 || true
                    tunnel_down >/dev/null 2>&1 || true
                    tunnel_remove_unit >/dev/null 2>&1 || true
                    arta_config_set TUN_STATE down || true
                    arta_ok "tunnel removed (configuration files kept)"
                fi
                menu_pause ;;
            0) return 0 ;;
        esac
    done
}

# ==============================================================================
# Routing management
# ==============================================================================

# ==============================================================================
# Routing management
# ==============================================================================
menu_routing_mode() {
    local mode
    mode="$(ui_menu "Traffic selection" "Which Xray traffic should use the tunnel?" \
        "all|All Xray egress|Default: every outbound connection of Xray" \
        "ipv4|IPv4 only|IPv6 stays on the main path" \
        "ipv6|IPv6 only|Requires IPv6 on the tunnel" \
        "destinations|Only listed destinations|Comma separated CIDRs from Advanced settings" \
        "ports|Only listed ports|Comma separated TCP/UDP ports" \
        "protocol|Only listed protocols|tcp, udp, icmp, gre, esp")" || return 1
    arta_config_set ROUTING_MODE "$mode" || return 1
    case "$mode" in
        destinations)
            local v
            v="$(ui_inputbox "Allowed destinations" "Comma separated IPv4/IPv6 CIDRs, e.g. 1.1.1.0/24,8.8.8.0/24" "${ALLOWED_DESTS:-}")" || return 1
            arta_config_set ALLOWED_DESTS "$v" || return 1 ;;
        ports)
            local v
            v="$(ui_inputbox "Routed ports" "Comma separated ports or ranges, e.g. 80,443,8000-8010" "${ROUTED_PORTS:-}")" || return 1
            arta_config_set ROUTED_PORTS "$v" || return 1 ;;
        protocol)
            local v
            v="$(ui_inputbox "Routed protocols" "Comma separated: tcp,udp,icmp,gre,esp" "${ROUTED_PROTOCOLS:-}")" || return 1
            arta_config_set ROUTED_PROTOCOLS "$v" || return 1 ;;
    esac
    arta_ok "routing mode set to $mode (apply to take effect)"
    return 0
}

menu_routing() {
    local choice
    while true; do
        choice="$(ui_menu "Routing Management" "mark ${FW_MARK:-?} -> table ${ROUTE_TABLE_ID:-?}, mode ${ROUTING_MODE:-all}" \
            "1|Status|Rules, table routes and classifier state" \
            "2|Show routing table|Contents of the dedicated table" \
            "3|Show IP rules|Full policy routing rule list" \
            "4|Show plan|What apply would change (no changes)" \
            "5|Apply routing|Safe apply with rollback guard" \
            "6|Remove routing|Delete this tool's rules and table routes" \
            "7|Traffic selection mode|all / ipv4 / ipv6 / destinations / ports / protocol" \
            "8|Test Xray egress|Verify marked traffic uses the tunnel" \
            "9|Show SSH path|Prove management traffic stays on the main gateway" \
            "10|Show panel path|Panel listen address and its outbound path" \
            "11|Change table / mark|Routing table id, fwmark and rule priority" \
            "12|Failover mode|hold / main / drop when the tunnel is down" \
            "13|Toggle routing|Enable or disable policy routing" \
            "0|Back|Return to the main menu")" || return 0
        case "$choice" in
            1) menu_show "Routing status" routing_status ;;
            2) menu_show "Routing table" routing_show_table ;;
            3) menu_show "IP rules" routing_show_rules ;;
            4) menu_show "Routing plan" routing_plan ;;
            5) arta_require_root; arta_config_validate && safe_apply apply_all || arta_err "apply failed: ${ARTA_LAST_ERROR}"; menu_pause ;;
            6) arta_require_root; if menu_confirm_or_abort "Remove all routing objects created by this tool?"; then routing_teardown && arta_ok "routing removed"; fi; menu_pause ;;
            7) menu_routing_mode; menu_pause ;;
            8) menu_show "Xray egress test" routing_test_egress ;;
            9) menu_show "SSH path" routing_show_ssh_path ;;
            10) menu_show "Panel path" routing_show_panel_path ;;
            11)
                arta_require_root
                local table mark prio
                table="$(ui_inputbox "Routing table" "Numeric table id (1000-32765, not 253/254/255)" "${ROUTE_TABLE_ID:-1000}")" || continue
                mark="$(ui_inputbox "Firewall mark" "Mark value in hex or decimal" "${FW_MARK:-0x1a2b}")" || continue
                prio="$(ui_inputbox "Rule priority" "ip rule priority (lower runs first)" "${RULE_PRIORITY:-1000}")" || continue
                if ! valid_table_id "$table" || ! valid_mark "$mark" || ! valid_table_id "$prio"; then
                    ui_msgbox "Invalid values" "Check the table id, mark and priority ranges"
                    continue
                fi
                arta_config_set ROUTE_TABLE_ID "$table" && arta_config_set FW_MARK "$mark" && arta_config_set RULE_PRIORITY "$prio" \
                    && arta_ok "updated; re-apply routing to take effect"
                menu_pause ;;
            12)
                local fm
                fm="$(ui_menu "Failover mode" "Behaviour when the tunnel is unreachable" \
                    "hold|Hold|Keep the tunnel route; Xray fails until the tunnel returns (safest default)" \
                    "main|Fall back to main|Xray traffic leaves via the normal gateway while the tunnel is down" \
                    "drop|Blackhole|Xray traffic is dropped while the tunnel is down")" || continue
                arta_config_set FAILOVER_MODE "$fm" && arta_ok "failover mode: $fm"
                menu_pause ;;
            13)
                arta_require_root
                if [[ "${ROUTING_ENABLED:-0}" == "1" ]]; then
                    if menu_confirm_or_abort "Disable policy routing and return Xray traffic to the main path?"; then
                        arta_config_set ROUTING_ENABLED 0 && routing_teardown && arta_ok "routing disabled"
                    fi
                else
                    if menu_confirm_or_abort "Enable policy routing now?"; then
                        arta_config_set ROUTING_ENABLED 1 && safe_apply apply_all
                    fi
                fi
                menu_pause ;;
            0) return 0 ;;
        esac
    done
}

# ==============================================================================
# Firewall management
# ==============================================================================
menu_firewall() {
    local choice
    while true; do
        choice="$(ui_menu "Firewall Management" "Backend: ${FW_BACKEND:-auto}; rules are tagged ${ARTA_TAG}" \
            "1|Status|Backend, our rules and counters" \
            "2|Show our rules|Only objects created by this tool" \
            "3|Conflict check|ufw, firewalld, docker and other tables" \
            "4|Apply firewall|Rebuild classification, MSS and port rules" \
            "5|Remove our rules|Delete only arta-gateway objects" \
            "6|Toggle masquerade|NAT Xray traffic into the tunnel on Linux" \
            "7|Toggle MSS clamping|Prevent MTU black holes on the tunnel" \
            "8|Toggle tunnel port|Open/close the tunnel port in the system firewall" \
            "9|Choose backend|auto / nftables / iptables" \
            "10|Toggle IP forwarding|Only needed when other hosts are routed through this server" \
            "0|Back|Return to the main menu")" || return 0
        case "$choice" in
            1) menu_show "Firewall status" fw_status ;;
            2) menu_show "arta-gateway rules" fw_list_own ;;
            3) menu_show "Firewall conflicts" fw_check_conflicts ;;
            4) arta_require_root; arta_config_validate && fw_apply && arta_ok "firewall applied" || arta_err "apply failed"; menu_pause ;;
            5) arta_require_root; if menu_confirm_or_abort "Remove only arta-gateway firewall objects?"; then fw_teardown && arta_ok "our rules removed"; fi; menu_pause ;;
            6)
                arta_require_root
                if [[ "${FW_MASQUERADE:-0}" == "1" ]]; then
                    arta_config_set FW_MASQUERADE 0 && arta_ok "linux masquerade disabled (MikroTik should NAT)"
                else
                    arta_config_set FW_MASQUERADE 1 && arta_ok "linux masquerade enabled"
                fi
                fw_apply && arta_ok "firewall rebuilt"
                menu_pause ;;
            7)
                arta_require_root
                if [[ "${FW_MSS_CLAMP:-1}" == "1" ]]; then
                    arta_config_set FW_MSS_CLAMP 0 && arta_ok "MSS clamping disabled"
                else
                    arta_config_set FW_MSS_CLAMP 1 && arta_ok "MSS clamping enabled"
                fi
                fw_apply; menu_pause ;;
            8)
                arta_require_root
                if [[ "${FW_OPEN_TUNNEL_PORT:-1}" == "1" ]]; then
                    arta_config_set FW_OPEN_TUNNEL_PORT 0 && arta_ok "tunnel port no longer opened by the tool"
                else
                    arta_config_set FW_OPEN_TUNNEL_PORT 1 && arta_ok "tunnel port will be opened"
                fi
                fw_apply; menu_pause ;;
            9)
                local b
                b="$(ui_menu "Firewall backend" "Select the classification backend" \
                    "auto|Automatic|nftables when available, otherwise iptables" \
                    "nft|nftables|Own table inet arta_gw" \
                    "iptables|iptables|Tagged ARTA_GW_* chains")" || continue
                arta_config_set FW_BACKEND "$b" && arta_ok "backend set to $b"; menu_pause ;;
            10)
                arta_require_root
                if [[ "${FW_MANAGE_FORWARD:-1}" == "1" ]]; then
                    arta_config_set FW_MANAGE_FORWARD 0 && sysctl -qw net.ipv4.ip_forward=0 2>/dev/null || true
                    arta_ok "IP forwarding disabled (only local Xray traffic is routed)"
                else
                    arta_config_set FW_MANAGE_FORWARD 1 && sysctl -qw net.ipv4.ip_forward=1 2>/dev/null || true
                    arta_ok "IP forwarding enabled"
                fi
                menu_pause ;;
            0) return 0 ;;
        esac
    done
}

# ==============================================================================
# Exclusions
# ==============================================================================
menu_exclusions_add_port() {
    local proto port addr comment
    proto="$(ui_menu "Protocol" "Protocol for the excluded port" "tcp|TCP|" "udp|UDP|")" || return 1
    port="$(ui_inputbox "Port" "Port or range, e.g. 2264 or 8000-8100" "")" || return 1
    if ! valid_port_list "$port"; then ui_msgbox "Invalid port" "Enter a port or range"; return 1; fi
    addr="$(ui_inputbox "Destination (optional)" "Limit the exclusion to one destination IP/CIDR (empty = any)" "")" || return 1
    if [[ -n "$addr" ]] && ! valid_cidr_any "$addr" && ! valid_ipv4 "$addr" && ! valid_ipv6 "$addr"; then
        ui_msgbox "Invalid address" "Use an IP or CIDR"; return 1
    fi
    comment="$(ui_inputbox "Comment" "Short description, e.g. 3x-ui panel" "management")" || return 1
    excl_add dport "$proto" "$port" "$addr" "" "$comment" && arta_ok "exclusion added"
}

menu_exclusions_add_net() {
    local kind addr comment
    kind="$(ui_menu "Exclusion kind" "" "dst|Destination network|Traffic to this network is never routed" "src|Source network|Traffic from this source is never routed")" || return 1
    addr="$(ui_inputbox "IP or CIDR" "e.g. 192.168.0.0/16 or 10.0.0.1" "")" || return 1
    if ! valid_cidr_any "$addr" && ! valid_ipv4 "$addr" && ! valid_ipv6 "$addr"; then
        ui_msgbox "Invalid" "Enter an IPv4/IPv6 address or CIDR"; return 1
    fi
    comment="$(ui_inputbox "Comment" "Short description" "management network")" || return 1
    excl_add "$kind" "" "" "$addr" "" "$comment" && arta_ok "exclusion added"
}

menu_exclusions() {
    local choice id c
    while true; do
        choice="$(ui_menu "Port & IP Exclusions" "$(excl_count 2>/dev/null || echo 0) exclusion(s) configured" \
            "1|Show all|Full exclusion table" \
            "2|Add port|TCP/UDP destination or source port" \
            "3|Add IP / CIDR|Destination or source network" \
            "4|Add interface|Never route traffic on this interface" \
            "5|Delete|Remove an exclusion by id" \
            "6|Enable / disable|Toggle without deleting" \
            "7|Edit comment|Change the description" \
            "8|Seed management defaults|Add detected SSH and panel ports" \
            "9|Export view|Normalized rules consumed by the firewall" \
            "0|Back|Return to the main menu")" || return 0
        case "$choice" in
            1) menu_show "Exclusions" excl_show ;;
            2) menu_exclusions_add_port; menu_pause ;;
            3) menu_exclusions_add_net; menu_pause ;;
            4)
                local ifc comment
                ifc="$(ui_inputbox "Interface" "Interface name, e.g. eth0" "${PRIMARY_IF:-}")" || continue
                if ! valid_ifname "$ifc"; then ui_msgbox "Invalid interface" "Use a valid interface name"; continue; fi
                comment="$(ui_inputbox "Comment" "" "interface exclusion")" || continue
                excl_add iface "" "" "" "$ifc" "$comment" && arta_ok "interface exclusion added"
                menu_pause ;;
            5)
                id="$(ui_inputbox "Delete exclusion" "ID from the table (e.g. E001)" "")" || continue
                if ui_yesno "Delete" "Remove exclusion $id?" no; then excl_delete "$id" && arta_ok "removed"; fi
                menu_pause ;;
            6)
                id="$(ui_inputbox "Toggle exclusion" "ID from the table (e.g. E001)" "")" || continue
                excl_toggle "$id" && arta_ok "toggled"; menu_pause ;;
            7)
                id="$(ui_inputbox "Edit exclusion" "ID from the table (e.g. E001)" "")" || continue
                c="$(ui_inputbox "New comment" "" "")" || continue
                excl_edit "$id" "comment=$c" && arta_ok "comment updated"; menu_pause ;;
            8) excl_seed_management && arta_ok "management exclusions ensured"; menu_pause ;;
            9) menu_show "Firewall view" excl_export_nft ;;
            0) return 0 ;;
        esac
    done
}

# ==============================================================================
# Xray traffic settings
# ==============================================================================
menu_xray() {
    local choice
    while true; do
        choice="$(ui_menu "Xray Traffic Settings" "Service: ${XRAY_SERVICE:-not detected}; classifier: ${CLASSIFIER:-cgroup}" \
            "1|Detect Xray|Scan services, binary, user and ports" \
            "2|Status summary|Detection report and current classification" \
            "3|Set UID|UID used by the uid classifier" \
            "4|Choose classifier|auto / cgroup / uid / xray-mark" \
            "5|Prepare classifier|Create slice or service user and restart Xray" \
            "6|Revert classifier|Remove the drop-in and restart the service" \
            "7|Xray mark snippet|JSON for sockopt.mark (xray-mark mode)" \
            "8|Verify marking|Check that packets are actually marked" \
            "9|Enable / disable routing|Toggle ROUTING_ENABLED" \
            "10|Diagnose classification|Is Xray traffic actually marked and routed?" \
            "0|Back|Return to the main menu")" || return 0
        case "$choice" in
            1) arta_require_root; xray_detect && arta_ok "detection complete"; menu_pause ;;
            2) menu_show "Xray detection" xray_summary ;;
            3)
                arta_require_root
                local uid
                uid="$(ui_inputbox "Xray UID" "Numeric uid of the Xray process (must not be 0)" "${XRAY_UID:-}")" || continue
                if ! valid_uint "$uid" || [[ "$uid" == "0" ]]; then ui_msgbox "Invalid" "A non-root numeric uid is required"; continue; fi
                arta_config_set XRAY_UID "$uid" && arta_ok "uid updated"; menu_pause ;;
            4)
                local cls
                cls="$(ui_menu "Classifier" "How Xray traffic is recognised" \
                    "auto|Automatic|Prefer cgroup v2, fall back to uid" \
                    "cgroup|systemd slice|nftables socket cgroupv2 match" \
                    "uid|Service user|Match the owner uid of the socket" \
                    "xray-mark|Xray SO_MARK|Requires Xray outbound sockopt.mark" \
                    "global|All new connections|Legacy-like: every new outgoing connection uses the tunnel (inbound replies stay on main)")" || continue
                arta_config_set CLASSIFIER "$cls" && arta_ok "classifier set to $cls"; menu_pause ;;
            5) arta_require_root; if menu_confirm_or_abort "Adjust the Xray/3x-ui unit and restart it?"; then xray_prepare_classifier && arta_ok "classifier ready" || arta_err "failed: ${ARTA_LAST_ERROR}"; fi; menu_pause ;;
            6) arta_require_root; if menu_confirm_or_abort "Remove the classifier drop-in and restart the service?"; then xray_revert_classifier && arta_ok "reverted"; fi; menu_pause ;;
            7) menu_show "Xray outbound snippet" xray_mark_snippet ;;
            8) menu_show "Mark verification" xray_verify_mark ;;
            9)
                arta_require_root
                if [[ "${ROUTING_ENABLED:-0}" == "1" ]]; then
                    arta_config_set ROUTING_ENABLED 0 && routing_teardown && arta_ok "routing disabled"
                else
                    arta_config_set ROUTING_ENABLED 1 && safe_apply apply_all
                fi
                menu_pause ;;
            10) menu_show "Classification diagnosis" routing_diagnose ;;
            0) return 0 ;;
        esac
    done
}

# ==============================================================================
# MikroTik configuration
# ==============================================================================
menu_mikrotik() {
    local choice tmp ver
    while true; do
        choice="$(ui_menu "MikroTik Configuration" "Generated from the current tunnel configuration" \
            "1|Summary|What to run and in which order" \
            "2|RouterOS v7 commands|Copy/paste script" \
            "3|RouterOS v6 commands|Copy/paste script (no WireGuard)" \
            "4|Save import files|Write .rsc files for /import" \
            "5|Requirements|Prerequisites for the selected tunnel" \
            "6|Compatibility warnings|Version specific notes" \
            "0|Back|Return to the main menu")" || return 0
        case "$choice" in
            1) menu_show "MikroTik summary" mt_render_summary ;;
            2) mt_validate || { arta_err "incomplete configuration: ${ARTA_LAST_ERROR}"; menu_pause; continue; }
               tmp="$(mktemp)"; mt_render v7 >"$tmp"; if ui_whiptail; then ui_textbox "RouterOS v7" "$tmp"; else cat "$tmp"; arta_pause; fi; rm -f "$tmp" ;;
            3) tmp="$(mktemp)"; mt_render v6 >"$tmp" 2>/dev/null || true
               if [[ -s "$tmp" ]]; then if ui_whiptail; then ui_textbox "RouterOS v6" "$tmp"; else cat "$tmp"; arta_pause; fi; else arta_err "v6 script unavailable"; fi; rm -f "$tmp" ;;
            4) mt_save && arta_ok "import files written under ${ARTA_ETC}/mikrotik"; menu_pause ;;
            5) menu_show "Requirements" mt_requirements ;;
            6)
                ver="$(ui_inputbox "RouterOS version" "e.g. 7.15.2" "7.15")" || continue
                menu_show "Compatibility" mt_compat_warnings "$ver" ;;
            0) return 0 ;;
        esac
    done
}

# ==============================================================================
# Diagnostics
# ==============================================================================
menu_diagnostics() {
    local choice
    while true; do
        choice="$(ui_menu "Network Diagnostics" "Live tests (no configuration is changed)" \
            "1|Run all|Full suite with pass/fail summary" \
            "2|Tunnel ping|Ping the MikroTik tunnel address" \
            "3|Interfaces|Addresses, MTU and state" \
            "4|Routing|Routes and policy rules" \
            "5|Firewall|Backend and rule summary" \
            "6|MTU probe|Find the largest working packet size" \
            "7|Packet loss|Ten probes through the tunnel" \
            "8|Traceroute|Path to a destination" \
            "9|DNS|Resolver test" \
            "10|Via tunnel|HTTP probe bound to the tunnel address" \
            "11|Via main path|HTTP probe using the normal gateway" \
            "0|Back|Return to the main menu")" || return 0
        case "$choice" in
            1) menu_show "Diagnostics" diag_all ;;
            2) menu_show "Tunnel ping" diag_ping_tunnel ;;
            3) menu_show "Interfaces" diag_interfaces ;;
            4) menu_show "Routing" diag_routing ;;
            5) menu_show "Firewall" diag_firewall ;;
            6) menu_show "MTU probe" diag_mtu ;;
            7) menu_show "Packet loss" diag_loss ;;
            8) menu_show "Traceroute" diag_traceroute ;;
            9) menu_show "DNS" diag_dns ;;
            10) menu_show "Via tunnel" diag_via_tunnel ;;
            11) menu_show "Via main path" diag_via_main ;;
            0) return 0 ;;
        esac
    done
}

# ==============================================================================
# Monitoring
# ==============================================================================
menu_monitor() {
    local choice
    while true; do
        choice="$(ui_menu "Monitoring & Statistics" "Real counters from the kernel and services" \
            "1|Dashboard|One screen status refresh" \
            "2|Live traffic|RX/TX rate for 10 samples" \
            "3|Snapshot|Key=value output for scripts" \
            "4|JSON|Machine readable snapshot" \
            "0|Back|Return to the main menu")" || return 0
        case "$choice" in
            1) mon_dashboard ;;
            2) mon_traffic 2 10 ;;
            3) menu_show "Snapshot" mon_snapshot ;;
            4) menu_show "JSON" mon_json ;;
            0) return 0 ;;
        esac
    done
}

# ==============================================================================
# Backup & restore
# ==============================================================================
menu_backup() {
    local choice id label dest
    while true; do
        choice="$(ui_menu "Backup & Restore" "Backups: ${ARTA_ETC}/backups (mode 0600)" \
            "1|Create backup|Config, service units and state" \
            "2|List backups|Newest first" \
            "3|Restore backup|Restores config, asks before network changes" \
            "4|Delete backup|Remove one archive" \
            "5|Prune|Keep only the newest configured count" \
            "6|Export|Copy an archive to a path" \
            "7|Snapshots|Safe-apply snapshots used by rollback" \
            "0|Back|Return to the main menu")" || return 0
        case "$choice" in
            1) arta_require_root; label="$(ui_inputbox "Backup label" "Short label" "manual")" || continue; backup_create "$label" && arta_ok "backup created"; menu_pause ;;
            2) menu_show "Backups" backup_list ;;
            3) arta_require_root; id="$(ui_inputbox "Restore" "Backup id (file name)" "")" || continue; if menu_confirm_or_abort "Restore backup $id? Current config is backed up first."; then backup_restore "$id" && arta_ok "restored; apply routing to activate"; fi; menu_pause ;;
            4) arta_require_root; id="$(ui_inputbox "Delete" "Backup id" "")" || continue; backup_delete "$id" && arta_ok "deleted"; menu_pause ;;
            5) arta_require_root; backup_prune && arta_ok "pruned"; menu_pause ;;
            6) arta_require_root; dest="$(ui_inputbox "Export" "Destination path" "/root/arta-backup.tar.gz")" || continue; backup_export "$dest" && arta_ok "exported"; menu_pause ;;
            7) menu_show "Snapshots" snapshot_list ;;
            0) return 0 ;;
        esac
    done
}

# ==============================================================================
# Services
# ==============================================================================
menu_guard_status() {
    rollback_guard_status
    printf '\nFailover\n--------\n'
    printf 'mode        : %s\n' "${FAILOVER_MODE:-hold}"
    printf 'last state  : %s\n' "$(cat "${ARTA_STATE}/runtime/failover.state" 2>/dev/null || echo unknown)"
    return 0
}

menu_services() {
    local choice
    while true; do
        choice="$(ui_menu "Service Management" "Units: ${ARTA_SYS_UNIT}, ${ARTA_TUNNEL_UNIT}, ${ARTA_WATCHDOG_UNIT}.timer" \
            "1|Install / update units|Write systemd units and enable them at boot" \
            "2|Status|Unit state and last exit codes" \
            "3|Start|Start routing and tunnel" \
            "4|Stop|Stop our network objects" \
            "5|Restart|Stop then start" \
            "6|Enable at boot|Enable units" \
            "7|Disable at boot|Disable units" \
            "8|Logs|Recent journal lines" \
            "9|Guard / failover state|Rollback guard and watchdog" \
            "10|Remove units|Delete only arta-gateway units" \
            "0|Back|Return to the main menu")" || return 0
        case "$choice" in
            1) arta_require_root; svc_install_units && arta_ok "units installed"; menu_pause ;;
            2) menu_show "Service status" svc_status ;;
            3) arta_require_root; svc_start && arta_ok "started"; menu_pause ;;
            4) arta_require_root; svc_stop && arta_ok "stopped"; menu_pause ;;
            5) arta_require_root; svc_restart && arta_ok "restarted"; menu_pause ;;
            6) arta_require_root; svc_enable && arta_ok "enabled at boot"; menu_pause ;;
            7) arta_require_root; svc_disable && arta_ok "disabled at boot"; menu_pause ;;
            8) menu_show "Logs" svc_logs 80 ;;
            9) menu_show "Guard / failover" menu_guard_status ;;
            10) arta_require_root; if menu_confirm_or_abort "Remove arta-gateway systemd units?"; then svc_remove_units && arta_ok "units removed"; fi; menu_pause ;;
            0) return 0 ;;
        esac
    done
}

# ==============================================================================
# Configuration
# ==============================================================================
menu_config_key() {
    local key="$1" cur new secret=0
    arta_config_is_secret "$key" && secret=1
    cur="$(arta_config_get "$key")"
    [[ "$secret" == "1" && -n "$cur" ]] && cur=""
    if [[ "$secret" == "1" ]]; then
        new="$(ui_passwordbox "$key" "New value (empty keeps the current one)")" || return 1
    else
        new="$(ui_inputbox "$key" "Current: ${cur:-<empty>}" "$cur")" || return 1
    fi
    [[ -z "$new" && -n "$cur" ]] && return 0
    if arta_config_set "$key" "$new"; then
        arta_ok "$key updated"
    else
        arta_err "rejected: ${ARTA_LAST_ERROR}"
    fi
    return 0
}

menu_config_group() {
    local group="$1" key val choice
    local -a entries=()
    arta_config_schema
    for key in $(printf '%s\n' "${!ARTA_SCHEMA_FILE[@]}" | sort); do
        [[ "${ARTA_SCHEMA_FILE[$key]}" == "$group" ]] || continue
        val="$(arta_config_get "$key")"
        arta_config_is_secret "$key" && [[ -n "$val" ]] && val="<secret>"
        entries+=("${key}|${key}|${val:-empty}")
    done
    (("${#entries[@]}" > 0)) || { ui_msgbox "Empty" "No keys in this group"; return 0; }
    choice="$(ui_menu "Configuration: $group" "Select a key to change" "${entries[@]}")" || return 0
    menu_config_key "$choice"
}

menu_config_paths() {
    printf '%s\n' "${ARTA_CONF_MAIN}" "${ARTA_CONF_TUNNEL}" "${ARTA_CONF_ROUTING}" "${ARTA_CONF_FIREWALL}" "${ARTA_CONF_EXCLUSIONS}"
    return 0
}

menu_config() {
    local choice editor
    while true; do
        choice="$(ui_menu "Configuration" "Files under ${ARTA_ETC}" \
            "1|Show all settings|Secrets are redacted" \
            "2|Tunnel settings|tunnel.conf" \
            "3|Routing settings|routing.conf" \
            "4|Firewall settings|firewall.conf" \
            "5|System settings|config.conf" \
            "6|Validate|Check every value and cross-field rule" \
            "7|Show file paths|Where each setting lives" \
            "8|Edit with editor|Advanced: edit the files directly" \
            "0|Back|Return to the main menu")" || return 0
        case "$choice" in
            1) menu_show "Configuration" arta_config_dump ;;
            2) menu_config_group tunnel; menu_pause ;;
            3) menu_config_group routing; menu_pause ;;
            4) menu_config_group firewall; menu_pause ;;
            5) menu_config_group config; menu_pause ;;
            6) menu_show "Validation" arta_config_validate ;;
            7) menu_show "Config paths" menu_config_paths ;;
            8)
                editor="${EDITOR:-vi}"
                arta_require_root
                "$editor" "${ARTA_CONF_TUNNEL}" || true
                arta_config_load
                if arta_config_validate; then arta_ok "configuration reloaded"; else arta_err "configuration has errors"; fi ;;
            0) return 0 ;;
        esac
    done
}

# ==============================================================================
# Uninstall
# ==============================================================================
menu_uninstall() {
    arta_require_root
    ui_msgbox "Uninstall" "This removes arta-gateway, its systemd units and all network objects it created.\nSSH and the panel service are not touched.\n\nConfiguration backups can be kept."
    if ! menu_confirm_or_abort "Continue with uninstall?"; then return 0; fi
    local script="${ARTA_ROOT}/uninstall.sh"
    if [[ -x "$script" ]]; then
        "$script"
    else
        bash "$script"
    fi
    arta_pause
    return 0
}
