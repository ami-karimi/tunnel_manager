#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - read-only environment detection
#
# Public functions (see docs/CONTRACT.md section 5):
#   detect_environment      collect DETECT_* globals and print the summary
#   detect_summary          human readable multi-line report
#   detect_interfaces       iface|state|ipv4|ipv6|mtu|mac
#   detect_routes           IPv4/IPv6 routes plus all policy rules
#   detect_firewall         nft/iptables/ufw/firewalld state, sets FW_BACKEND
#   detect_services         management-relevant systemd services
#   detect_ssh              real SSH unit and listening port
#   detect_kernel_features  feature|yes/no probes
#   detect_save             persist detected values with arta_config_set
#   detect_private_networks iface|cidr for every configured address
#
# Everything here is read-only except detect_save and the short-lived nft
# table/chain/rule used to probe cgroupv2 support (always removed again).
# Missing tools, services or privileges are reported, never fatal.
# ==============================================================================

# --- Collected state ---------------------------------------------------------
DETECT_READY=0
DETECT_DISTRO_ID=''
DETECT_DISTRO_VERSION=''
DETECT_DISTRO_NAME=''
DETECT_DISTRO_LIKE=''
DETECT_KERNEL=''
DETECT_ARCH=''
DETECT_HOSTNAME=''
DETECT_UPTIME=''
DETECT_VIRT=''
DETECT_IS_CONTAINER=0
DETECT_ROOT=0
DETECT_PRIMARY_IF=''
DETECT_PUBLIC_IP=''
DETECT_PUBLIC_IP_SOURCE=''
DETECT_DEFAULT_GW=''
DETECT_IFACE_COUNT=0
DETECT_SSH_SOURCE=''
DETECT_SSH_SOCKET=0
DETECT_SSH_PORTS=''
DETECT_FW_ACTIVE=0
DETECT_UFW=''
DETECT_FIREWALLD=''
DETECT_NFT=''
DETECT_IPT=''
DETECT_NFT_VERSION=''
DETECT_IPT_VERSION=''

# Consumed by other sourced modules and by subshells they start.
export DETECT_READY DETECT_DISTRO_ID DETECT_DISTRO_VERSION DETECT_DISTRO_NAME
export DETECT_DISTRO_LIKE DETECT_KERNEL DETECT_ARCH DETECT_HOSTNAME DETECT_UPTIME
export DETECT_VIRT DETECT_IS_CONTAINER DETECT_ROOT DETECT_PRIMARY_IF
export DETECT_PUBLIC_IP DETECT_PUBLIC_IP_SOURCE DETECT_DEFAULT_GW DETECT_IFACE_COUNT
export DETECT_SSH_SOURCE DETECT_SSH_SOCKET DETECT_SSH_PORTS
export DETECT_FW_ACTIVE DETECT_UFW DETECT_FIREWALLD DETECT_NFT DETECT_IPT
export DETECT_NFT_VERSION DETECT_IPT_VERSION
export PRIMARY_IF PUBLIC_IP DEFAULT_GW SSH_SERVICE SSH_PORT SSH_LISTEN_ADDR FW_BACKEND

# ==============================================================================
# Small internal helpers
# ==============================================================================
_detect_sys_read() {
    local file="$1" value=''
    if [[ -r "$file" ]]; then
        IFS= read -r value < "$file" || value=''
    fi
    printf '%s' "$value"
}

_detect_cmd_version() {
    local bin="$1" version=''
    if arta_cmd_exists "$bin"; then
        version="$("$bin" --version 2>/dev/null | head -n 1)" || version=''
    fi
    printf '%s' "$version"
}

_detect_uptime_seconds() {
    local seconds='' _rest=''
    if [[ -r /proc/uptime ]]; then
        IFS=' ' read -r seconds _rest < /proc/uptime || seconds=''
    fi
    [[ "$seconds" =~ ^[0-9]+ ]] || seconds=''
    printf '%s' "${seconds%%.*}"
}

_detect_ipv6_enabled() {
    [[ -e /proc/net/if_inet6 ]] || return 1
    local disabled=''
    if [[ -r /proc/sys/net/ipv6/conf/all/disable_ipv6 ]]; then
        IFS= read -r disabled < /proc/sys/net/ipv6/conf/all/disable_ipv6 || disabled=''
    fi
    [[ "$disabled" != '1' ]]
}

_detect_virt() {
    local value=''
    if arta_cmd_exists systemd-detect-virt; then
        value="$(systemd-detect-virt --container 2>/dev/null)" || value=''
        if [[ -n "$value" && "$value" != 'none' ]]; then
            printf '%s' "$value"
            return 0
        fi
        value="$(systemd-detect-virt --vm 2>/dev/null)" || value=''
        if [[ -n "$value" && "$value" != 'none' ]]; then
            printf '%s' "$value"
            return 0
        fi
    fi
    if [[ -f /.dockerenv ]]; then printf 'docker'; return 0; fi
    if [[ -f /run/.containerenv ]]; then printf 'container'; return 0; fi
    if [[ -d /proc/vz ]]; then printf 'openvz'; return 0; fi
    if [[ -d /proc/xen ]]; then printf 'xen'; return 0; fi
    if [[ -r /sys/hypervisor/type ]]; then
        value="$(_detect_sys_read /sys/hypervisor/type)"
        if [[ -n "$value" ]]; then
            printf '%s' "$value"
            return 0
        fi
    fi
    if grep -qw hypervisor /proc/cpuinfo 2>/dev/null; then
        printf 'virtual'
        return 0
    fi
    printf 'none'
}

_detect_primary_if() {
    local iface='' dir='' name=''
    iface="$(arta_default_if | head -n 1)" || iface=''
    if [[ -n "$iface" ]]; then
        printf '%s' "$iface"
        return 0
    fi
    for dir in /sys/class/net/*; do
        [[ -d "$dir" ]] || continue
        name="${dir##*/}"
        [[ "$name" == 'lo' ]] && continue
        if [[ "$(_detect_sys_read "$dir/operstate")" == 'up' ]]; then
            printf '%s' "$name"
            return 0
        fi
    done
    printf ''
}

_detect_public_ip() {
    if [[ "${DETECT_NO_PUBLIC_IP:-0}" == '1' ]]; then
        printf ''
        return 0
    fi
    local timeout="${DETECT_PUBLIC_IP_TIMEOUT:-8}" ip=''
    [[ "$timeout" =~ ^[0-9]+$ ]] || timeout=8
    # arta_public_ip already limits each curl request; read -t caps the total wait.
    if IFS= read -r -t "$timeout" ip < <(arta_public_ip 2>/dev/null); then
        ip="$(printf '%s' "$ip" | tr -d ' \r\n')"
    else
        ip=''
    fi
    valid_ipv4 "$ip" || ip=''
    printf '%s' "$ip"
}

_detect_iface_addrs() {
    local iface="$1" family="$2"
    ip -"$family" -o addr show dev "$iface" 2>/dev/null | \
        awk '{printf "%s%s", (n++ ? "," : ""), $4}'
}

_detect_iface_kind() {
    local iface="$1" detail='' uevent=''
    [[ -n "$iface" ]] || return 1
    if [[ -r "/sys/class/net/$iface/uevent" ]]; then
        uevent="$(< "/sys/class/net/$iface/uevent")"
    fi
    case "$uevent" in
        *DEVTYPE=wireguard*) printf 'wireguard'; return 0 ;;
        *DEVTYPE=bridge*) printf 'bridge'; return 0 ;;
        *DEVTYPE=vlan*) printf 'vlan'; return 0 ;;
    esac
    if [[ -e "/sys/class/net/$iface/wireguard" ]]; then
        printf 'wireguard'; return 0
    fi
    if [[ -e "/sys/class/net/$iface/bridge" ]]; then
        printf 'bridge'; return 0
    fi
    detail="$(ip -d link show dev "$iface" 2>/dev/null | head -n 2)" || detail=''
    case "$detail" in
        *wireguard*) printf 'wireguard'; return 0 ;;
        *'link/gre'*|*'link/ipip'*|*'link/sit'*|*'link/ip6tnl'*|*'link/tunnel6'*) printf 'tunnel'; return 0 ;;
        *'vlan protocol'*|*'link/802.1Q'*) printf 'vlan'; return 0 ;;
        *'link/loopback'*) printf 'loopback'; return 0 ;;
        *'link/ether'*) printf 'ethernet'; return 0 ;;
    esac
    if [[ -e "/sys/class/net/$iface/tun_flags" ]]; then
        printf 'tunnel'; return 0
    fi
    if [[ -e "/sys/class/net/$iface/device" ]]; then
        printf 'ethernet'; return 0
    fi
    printf 'unknown'
}

# ==============================================================================
# Interfaces, addresses, routes
# ==============================================================================
detect_interfaces() {
    if ! arta_cmd_exists ip; then
        ARTA_LAST_ERROR='iproute2 (ip) is not installed'
        arta_err "$ARTA_LAST_ERROR"
        return 127
    fi
    local dir='' iface='' state='' ipv4='' ipv6='' mtu='' mac=''
    for dir in /sys/class/net/*; do
        [[ -d "$dir" ]] || continue
        iface="${dir##*/}"
        valid_ifname "$iface" || continue
        state="$(_detect_sys_read "$dir/operstate")"
        [[ -n "$state" ]] || state='unknown'
        ipv4="$(_detect_iface_addrs "$iface" 4)"
        ipv6="$(_detect_iface_addrs "$iface" 6)"
        mtu="$(_detect_sys_read "$dir/mtu")"
        mac="$(_detect_sys_read "$dir/address")"
        printf '%s|%s|%s|%s|%s|%s\n' "$iface" "$state" "$ipv4" "$ipv6" "$mtu" "$mac"
    done
    return 0
}

detect_private_networks() {
    if ! arta_cmd_exists ip; then
        ARTA_LAST_ERROR='iproute2 (ip) is not installed'
        arta_err "$ARTA_LAST_ERROR"
        return 127
    fi
    local dir='' iface='' cidr=''
    for dir in /sys/class/net/*; do
        [[ -d "$dir" ]] || continue
        iface="${dir##*/}"
        [[ "$iface" == 'lo' ]] && continue
        while IFS= read -r cidr; do
            [[ -n "$cidr" ]] || continue
            case "$cidr" in
                fe80:*|::1/128) continue ;;
            esac
            if valid_ipv4_cidr "$cidr" || valid_ipv6_cidr "$cidr"; then
                printf '%s|%s\n' "$iface" "$cidr"
            fi
        done < <(ip -o addr show dev "$iface" 2>/dev/null | awk '{print $4}')
    done
    return 0
}

detect_routes() {
    if ! arta_cmd_exists ip; then
        ARTA_LAST_ERROR='iproute2 (ip) is not installed'
        arta_err "$ARTA_LAST_ERROR"
        return 127
    fi
    printf '%s\n' '# IPv4 routes (all tables)'
    ip -4 route show table all 2>/dev/null || true
    printf '\n%s\n' '# IPv4 policy rules'
    ip -4 rule show 2>/dev/null || true
    if _detect_ipv6_enabled; then
        printf '\n%s\n' '# IPv6 routes (all tables)'
        ip -6 route show table all 2>/dev/null || true
        printf '\n%s\n' '# IPv6 policy rules'
        ip -6 rule show 2>/dev/null || true
    else
        printf '\n%s\n' '# IPv6 is disabled on this system'
    fi
    return 0
}

# ==============================================================================
# Firewall
# ==============================================================================
_detect_nft_usable() {
    local output=''
    if ! arta_cmd_exists nft; then
        printf 'no'
        return 1
    fi
    # Capture stderr, discard stdout: a successful dump means the netlink
    # family is reachable. An explicit permission error still proves the
    # kernel answered (nf_tables is built in) - only root may apply rules.
    if output="$(nft list ruleset 2>&1 >/dev/null)"; then
        printf 'yes'
        return 0
    fi
    case "$output" in
        *'Operation not permitted'*|*'Permission denied'*|*'must be root'*)
            printf 'yes'
            return 0
            ;;
    esac
    printf 'no'
    return 1
}

_detect_ipt_usable() {
    local output=''
    if ! arta_cmd_exists iptables; then
        printf 'no'
        return 1
    fi
    if output="$(iptables -S 2>&1 >/dev/null)"; then
        printf 'yes'
        return 0
    fi
    case "$output" in
        *'Operation not permitted'*|*'Permission denied'*|*'must be root'*)
            printf 'yes'
            return 0
            ;;
    esac
    printf 'no'
    return 1
}

_detect_daemon_state() {
    local name="$1" state=''
    if arta_has_systemd; then
        if systemctl list-unit-files --type=service --no-legend 2>/dev/null | awk '{print $1}' | grep -qx "${name}.service"; then
            state="$(systemctl is-active "${name}.service" 2>/dev/null)" || state='inactive'
            printf '%s' "$state"
            return 0
        fi
    fi
    case "$name" in
        ufw)
            if arta_cmd_exists ufw; then
                if ufw status 2>/dev/null | head -n 1 | grep -qi '^Status: active'; then
                    printf 'active'
                else
                    printf 'inactive'
                fi
            else
                printf 'not-installed'
            fi
            ;;
        firewalld)
            if arta_cmd_exists firewall-cmd; then
                if firewall-cmd --state 2>/dev/null | grep -qx 'running'; then
                    printf 'active'
                else
                    printf 'inactive'
                fi
            elif arta_cmd_exists firewalld; then
                printf 'unknown'
            else
                printf 'not-installed'
            fi
            ;;
        *) printf 'unknown' ;;
    esac
}

detect_firewall() {
    DETECT_NFT=''
    DETECT_IPT=''
    DETECT_NFT_VERSION=''
    DETECT_IPT_VERSION=''
    DETECT_NFT="$(_detect_nft_usable)"
    DETECT_IPT="$(_detect_ipt_usable)"
    DETECT_UFW="$(_detect_daemon_state ufw)"
    DETECT_FIREWALLD="$(_detect_daemon_state firewalld)"
    if [[ "$DETECT_NFT" == 'yes' ]]; then
        DETECT_NFT_VERSION="$(_detect_cmd_version nft)"
    else
        DETECT_NFT_VERSION='not-installed'
    fi
    if [[ "$DETECT_IPT" == 'yes' ]]; then
        DETECT_IPT_VERSION="$(_detect_cmd_version iptables)"
    else
        DETECT_IPT_VERSION='not-installed'
    fi
    if [[ "$DETECT_NFT" == 'yes' ]]; then
        FW_BACKEND='nft'
    elif [[ "$DETECT_IPT" == 'yes' ]]; then
        FW_BACKEND='iptables'
    else
        FW_BACKEND='none'
    fi
    DETECT_FW_ACTIVE=0
    if [[ "$DETECT_UFW" == 'active' || "$DETECT_FIREWALLD" == 'active' ]]; then
        DETECT_FW_ACTIVE=1
    fi
    printf 'nft=%s\n' "$DETECT_NFT"
    printf 'nft_version=%s\n' "$DETECT_NFT_VERSION"
    printf 'iptables=%s\n' "$DETECT_IPT"
    printf 'iptables_version=%s\n' "$DETECT_IPT_VERSION"
    printf 'ufw=%s\n' "$DETECT_UFW"
    printf 'firewalld=%s\n' "$DETECT_FIREWALLD"
    printf 'firewall_active=%s\n' "$([ "$DETECT_FW_ACTIVE" == '1' ] && printf yes || printf no)"
    printf 'FW_BACKEND=%s\n' "$FW_BACKEND"
    return 0
}

# ==============================================================================
# Services
# ==============================================================================
_detect_proc_state_for_unit() {
    local unit="$1" pat=''
    case "$unit" in
        ssh.service|sshd.service) pat='sshd' ;;
        docker.service) pat='dockerd' ;;
        containerd.service) pat='containerd' ;;
        fail2ban.service) pat='fail2ban-server' ;;
        netdata.service) pat='netdata' ;;
        redis.service|redis-server.service) pat='redis-server' ;;
        postgresql.service|postgresql@*.service) pat='postgres' ;;
        mysql.service|mariadb.service) pat='mysqld' ;;
        nginx.service) pat='nginx' ;;
        haproxy.service) pat='haproxy' ;;
        zabbix-server.service) pat='zabbix_server' ;;
        zabbix-agent.service) pat='zabbix_agentd' ;;
        x-ui.service|3x-ui.service|s-ui.service) pat='x-ui' ;;
        xray.service) pat='xray' ;;
    esac
    if [[ -z "$pat" ]]; then
        printf 'unknown'
    elif pgrep -x "$pat" >/dev/null 2>&1; then
        printf 'running'
    else
        printf 'stopped'
    fi
}

detect_services() {
    local dir='' file='' unit='' low='' state='' enabled=''
    local -a units=()
    local -A enabled_map=()
    if arta_cmd_exists systemctl; then
        if arta_has_systemd; then
            while IFS= read -r unit; do
                [[ -n "$unit" ]] && units+=("$unit")
            done < <(systemctl list-units --type=service --all --no-legend 2>/dev/null | awk '{print $1}')
        fi
        while IFS= read -r unit; do
            [[ -n "$unit" ]] && units+=("$unit")
        done < <(systemctl list-unit-files --type=service --no-legend 2>/dev/null | awk '{print $1}')
        while IFS=' ' read -r unit enabled _rest; do
            [[ -n "$unit" ]] && enabled_map["$unit"]="$enabled"
        done < <(systemctl list-unit-files --type=service --no-legend 2>/dev/null | awk '{print $1, $2}')
    fi
    for dir in /etc/systemd/system /run/systemd/system /usr/lib/systemd/system /lib/systemd/system; do
        [[ -d "$dir" ]] || continue
        for file in "$dir"/*.service; do
            [[ -e "$file" ]] || continue
            units+=("${file##*/}")
        done
    done
    ((${#units[@]} > 0)) || return 0
    while IFS= read -r unit; do
        low="${unit,,}"
        case "$low" in
            ssh.service|sshd.service|docker.service|containerd.service|fail2ban.service|netdata.service|redis.service|redis-server.service|postgresql.service|postgresql@*.service|mysql.service|mariadb.service|nginx.service|haproxy.service|zabbix-server.service|zabbix-agent.service|x-ui.service|3x-ui.service|xray.service|s-ui.service) ;;
            *) continue ;;
        esac
        if arta_has_systemd; then
            state="$(systemctl is-active "$unit" 2>/dev/null)" || state='inactive'
        else
            state="$(_detect_proc_state_for_unit "$unit")"
        fi
        enabled="${enabled_map[$unit]:-unknown}"
        printf '%s|%s|%s\n' "$unit" "$state" "$enabled"
    done < <(printf '%s\n' "${units[@]}" | sort -u)
    return 0
}

# ==============================================================================
# SSH
# ==============================================================================
_detect_ssh_candidates() {
    local dir='' file=''
    if arta_cmd_exists systemctl; then
        systemctl list-unit-files --type=service --no-legend 2>/dev/null | awk '{print $1}' | grep -E '^ssh(d)?\.service$' || true
    fi
    for dir in /etc/systemd/system /run/systemd/system /usr/lib/systemd/system /lib/systemd/system; do
        for file in "$dir/ssh.service" "$dir/sshd.service"; do
            [[ -e "$file" ]] || continue
            printf '%s\n' "${file##*/}"
        done
    done
}

_detect_ssh_socket() {
    local dir='' file=''
    for dir in /etc/systemd/system /run/systemd/system /usr/lib/systemd/system /lib/systemd/system; do
        file="$dir/ssh.socket"
        [[ -e "$file" ]] || continue
        if arta_has_systemd; then
            systemctl is-active --quiet ssh.socket 2>/dev/null && { printf 'ssh.socket'; return 0; }
        else
            printf 'ssh.socket'
            return 0
        fi
    done
    return 1
}

_detect_ssh_config_ports() {
    local file=''
    local -a files=()
    [[ -r /etc/ssh/sshd_config ]] && files+=('/etc/ssh/sshd_config')
    for file in /etc/ssh/sshd_config.d/*.conf; do
        [[ -r "$file" ]] && files+=("$file")
    done
    ((${#files[@]} > 0)) || return 1
    grep -hiE '^[[:space:]]*Port[[:space:]]+[0-9]+' "${files[@]}" 2>/dev/null | awk '{print $2}' | sort -un | paste -sd, -
}

_detect_ssh_config_listen() {
    local file=''
    local -a files=()
    [[ -r /etc/ssh/sshd_config ]] && files+=('/etc/ssh/sshd_config')
    for file in /etc/ssh/sshd_config.d/*.conf; do
        [[ -r "$file" ]] && files+=("$file")
    done
    ((${#files[@]} > 0)) || return 1
    grep -hiE '^[[:space:]]*ListenAddress[[:space:]]+' "${files[@]}" 2>/dev/null | awk '{print $2}' | head -n 1
}

detect_ssh() {
    local service='' socket_unit='' mainpid='' line='' localaddr='' addr='' port=''
    local ports='' listen='' source='' candidate='' first_service='' active_service=''
    local -a candidates=()
    local -A seen_ports=()
    while IFS= read -r candidate; do
        [[ -n "$candidate" ]] && candidates+=("$candidate")
    done < <(_detect_ssh_candidates | sort -u)
    for candidate in "${candidates[@]}"; do
        [[ -n "$first_service" ]] || first_service="$candidate"
        if arta_has_systemd && systemctl is-active --quiet "$candidate" 2>/dev/null; then
            active_service="$candidate"
            break
        fi
    done
    socket_unit="$(_detect_ssh_socket)" || socket_unit=''
    DETECT_SSH_SOCKET=0
    [[ -n "$socket_unit" ]] && DETECT_SSH_SOCKET=1
    if [[ -n "$active_service" ]]; then
        service="$active_service"
    elif [[ -n "$socket_unit" ]]; then
        service="$socket_unit"
    elif [[ -n "$first_service" ]]; then
        service="$first_service"
    else
        service="${SSH_SERVICE:-ssh}"
    fi
    if arta_has_systemd && [[ -n "$service" ]]; then
        mainpid="$(systemctl show -p MainPID --value "$service" 2>/dev/null)" || mainpid=''
        [[ "$mainpid" =~ ^[0-9]+$ && "$mainpid" != '0' ]] || mainpid=''
    fi
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        if [[ "$line" != *sshd* && "$line" != *ssh.socket* ]]; then
            [[ -n "$mainpid" && "$line" == *"pid=$mainpid,"* ]] || continue
        fi
        localaddr="$(printf '%s\n' "$line" | awk '{for (i = 1; i <= NF; i++) if ($i ~ /:[0-9]+$/) {print $i; exit}}')"
        [[ -n "$localaddr" ]] || continue
        port="${localaddr##*:}"
        addr="${localaddr%:*}"
        addr="${addr#[}"
        addr="${addr%]}"
        valid_port "$port" || continue
        if [[ -z "${seen_ports[$port]:-}" ]]; then
            seen_ports[$port]=1
            ports="${ports}${ports:+,}${port}"
        fi
        if [[ -z "$listen" || "$addr" == '0.0.0.0' ]]; then
            listen="$addr"
        fi
    done < <(ss -H -lntp 2>/dev/null || ss -H -lnt 2>/dev/null)
    if [[ -n "$ports" ]]; then
        source='ss'
    else
        ports="$(_detect_ssh_config_ports)" || ports=''
        if [[ -n "$ports" ]]; then
            source='config'
            port="${ports%%,*}"
            listen="$(_detect_ssh_config_listen)" || listen=''
        else
            source='default'
            ports="${SSH_PORT:-22}"
            listen='0.0.0.0'
        fi
    fi
    [[ -n "$ports" ]] || ports='22'
    [[ -n "$listen" ]] || listen='0.0.0.0'
    DETECT_SSH_SOURCE="$source"
    DETECT_SSH_PORTS="$ports"
    SSH_SERVICE="$service"
    SSH_PORT="${ports%%,*}"
    SSH_LISTEN_ADDR="$listen"
    printf 'SSH_SERVICE=%s\n' "$SSH_SERVICE"
    printf 'SSH_PORT=%s\n' "$SSH_PORT"
    printf 'SSH_LISTEN_ADDR=%s\n' "$SSH_LISTEN_ADDR"
    printf 'SSH_SOCKET=%s\n' "$DETECT_SSH_SOCKET"
    printf 'source=%s\n' "$DETECT_SSH_SOURCE"
    return 0
}

# ==============================================================================
# Kernel features
# ==============================================================================
_detect_module_available() {
    local module="$1" version='' builtin=''
    [[ -d "/sys/module/$module" ]] && return 0
    if [[ -r /proc/modules ]] && grep -qE "^${module}[[:space:]]" /proc/modules; then
        return 0
    fi
    version="$(uname -r)"
    builtin="/lib/modules/$version/modules.builtin"
    if [[ -r "$builtin" ]] && grep -qE "/${module//-/_}\.ko" "$builtin"; then
        return 0
    fi
    arta_cmd_exists modprobe || return 1
    modprobe -n "$module" >/dev/null 2>&1
}

_detect_conntrack_ok() {
    _detect_module_available nf_conntrack && return 0
    [[ -r /proc/net/nf_conntrack ]] && return 0
    arta_cmd_exists conntrack || return 1
    if conntrack -L >/dev/null 2>&1; then
        return 0
    fi
    local error=''
    error="$(conntrack -L 2>&1 >/dev/null)" || true
    case "$error" in
        *'not permitted'*|*'Permission denied'*|*'must be root'*) return 0 ;;
    esac
    return 1
}

_detect_policy_routing_ok() {
    local configfile=''
    configfile="/boot/config-$(uname -r)"
    if [[ -r "$configfile" ]]; then
        if grep -q '^CONFIG_IP_MULTIPLE_TABLES=y' "$configfile"; then
            return 0
        fi
        if grep -q '^# CONFIG_IP_MULTIPLE_TABLES is not set' "$configfile"; then
            return 1
        fi
    fi
    arta_cmd_exists ip || return 1
    ip -4 rule show >/dev/null 2>&1
}

_detect_xfrm_ok() {
    [[ -r /proc/net/xfrm_stat ]] && return 0
    _detect_module_available xfrm_user && return 0
    arta_cmd_exists ip && ip xfrm state >/dev/null 2>&1
}

_detect_nft_cgroupv2_ok() {
    arta_cmd_exists nft || return 1
    [[ -f /sys/fs/cgroup/cgroup.controllers ]] || return 1
    local probe=''
    if ! probe="$(nft list tables 2>&1 >/dev/null)"; then
        case "$probe" in
            *'Operation not permitted'*|*'Permission denied'*|*'must be root'*) return 1 ;;
            *) return 1 ;;
        esac
    fi
    # Probe in a subshell so the temporary table is always removed on exit.
    (
        local table="arta_detect_$$_${RANDOM}"
        trap 'nft delete table inet "$table" >/dev/null 2>&1 || true' EXIT
        nft add table inet "$table" >/dev/null 2>&1 || exit 1
        nft add chain inet "$table" c '{ type filter hook output priority 0; policy accept; }' >/dev/null 2>&1 || exit 1
        local cg='' rel='' cur='' part='' err='' level='' path=''
        local index=0
        local -a parts=()
        local -a candidates=()
        if [[ -r /proc/self/cgroup ]]; then
            cg="$(awk -F: '$1 == 0 {print $3; exit}' /proc/self/cgroup 2>/dev/null)" || cg=''
        fi
        if [[ -n "$cg" && "$cg" != '/' ]]; then
            rel="${cg#/}"
            IFS='/' read -r -a parts <<< "$rel"
            for part in "${parts[@]}"; do
                [[ -n "$part" ]] || continue
                index=$((index + 1))
                if [[ -z "$cur" ]]; then cur="$part"; else cur="$cur/$part"; fi
                candidates+=("$index|$cur")
                (( index >= 4 )) && break
            done
        else
            for part in /sys/fs/cgroup/*/; do
                [[ -d "$part" ]] || continue
                cur="${part%/}"
                candidates+=("1|${cur##*/}")
                break
            done
        fi
        ((${#candidates[@]} > 0)) || candidates=('1|system.slice')
        for part in "${candidates[@]}"; do
            level="${part%%|*}"
            path="${part#*|}"
            if err="$(nft add rule inet "$table" c socket cgroupv2 level "$level" "\"$path\"" counter 2>&1 >/dev/null)"; then
                exit 0
            fi
            case "$err" in
                *'not supported'*) exit 1 ;;
                *'cgroupv2 path fails'*|*'No such file or directory'*) exit 0 ;;
            esac
        done
        exit 1
    )
}

detect_kernel_features() {
    local wireguard='no' tools='no' cgroup='no' conntrack='no' routing='no' ipv6='no' xfrm='no'
    _detect_module_available wireguard && wireguard='yes'
    arta_cmd_exists wg && tools='yes'
    _detect_nft_cgroupv2_ok && cgroup='yes'
    _detect_conntrack_ok && conntrack='yes'
    _detect_policy_routing_ok && routing='yes'
    _detect_ipv6_enabled && ipv6='yes'
    _detect_xfrm_ok && xfrm='yes'
    printf 'wireguard|%s\n' "$wireguard"
    printf 'wireguard_tools|%s\n' "$tools"
    printf 'nft_cgroupv2|%s\n' "$cgroup"
    printf 'conntrack|%s\n' "$conntrack"
    printf 'policy_routing|%s\n' "$routing"
    printf 'ipv6|%s\n' "$ipv6"
    printf 'xfrm|%s\n' "$xfrm"
    return 0
}

# ==============================================================================
# Summary and persistence
# ==============================================================================
_detect_collect() {
    DETECT_DISTRO_ID="$(arta_os_id)"
    DETECT_DISTRO_VERSION="$(arta_os_ver)"
    DETECT_DISTRO_NAME="$(arta_os_name)"
    DETECT_DISTRO_LIKE="$(arta_os_like)"
    DETECT_KERNEL="$(uname -r 2>/dev/null)" || DETECT_KERNEL=''
    DETECT_ARCH="$(uname -m 2>/dev/null)" || DETECT_ARCH=''
    DETECT_HOSTNAME="$(arta_hostname)"
    DETECT_UPTIME="$(_detect_uptime_seconds)"
    DETECT_VIRT="$(_detect_virt)"
    DETECT_IS_CONTAINER=0
    case "$DETECT_VIRT" in
        docker|podman|lxc|lxc-libvirt|systemd-nspawn|openvz|rkt|wsl|container) DETECT_IS_CONTAINER=1 ;;
    esac
    DETECT_ROOT=0
    if arta_is_root; then DETECT_ROOT=1; fi
    HAS_SYSTEMD=0
    if arta_has_systemd; then HAS_SYSTEMD=1; fi
    DETECT_PRIMARY_IF="$(_detect_primary_if)"
    DETECT_DEFAULT_GW="$(arta_default_gw | head -n 1)" || DETECT_DEFAULT_GW=''
    DETECT_PUBLIC_IP="$(_detect_public_ip)"
    if [[ -n "$DETECT_PUBLIC_IP" ]]; then
        DETECT_PUBLIC_IP_SOURCE='arta_public_ip'
    else
        DETECT_PUBLIC_IP_SOURCE='unavailable'
    fi
    DETECT_IFACE_COUNT=0
    local dir=''
    for dir in /sys/class/net/*; do
        [[ -d "$dir" ]] && DETECT_IFACE_COUNT=$((DETECT_IFACE_COUNT + 1))
    done
    detect_firewall >/dev/null
    detect_ssh >/dev/null
    if [[ -n "$DETECT_PRIMARY_IF" ]]; then PRIMARY_IF="$DETECT_PRIMARY_IF"; fi
    if [[ -n "$DETECT_PUBLIC_IP" ]]; then PUBLIC_IP="$DETECT_PUBLIC_IP"; fi
    if [[ -n "$DETECT_DEFAULT_GW" ]]; then DEFAULT_GW="$DETECT_DEFAULT_GW"; fi
    DETECT_READY=1
    return 0
}

detect_summary() {
    if (( DETECT_READY != 1 )); then
        _detect_collect
    fi
    local distro='' uptime_text='' virt='' root_text='' systemd_text='' fwdaemon=''
    distro="$DETECT_DISTRO_NAME"
    if [[ -z "$distro" ]]; then
        distro="${DETECT_DISTRO_ID:-unknown} ${DETECT_DISTRO_VERSION:-}"
    fi
    if [[ -n "$DETECT_UPTIME" && "$DETECT_UPTIME" =~ ^[0-9]+$ ]]; then
        uptime_text="$(arta_duration_human "$DETECT_UPTIME")"
    else
        uptime_text='unknown'
    fi
    virt="${DETECT_VIRT:-unknown}"
    if [[ "$DETECT_IS_CONTAINER" == '1' ]]; then
        virt="$virt (container)"
    fi
    if [[ "$DETECT_ROOT" == '1' ]]; then root_text='root'; else root_text='unprivileged'; fi
    if [[ "${HAS_SYSTEMD:-0}" == '1' ]]; then systemd_text='available'; else systemd_text='not available'; fi
    fwdaemon='none'
    if [[ "$DETECT_UFW" == 'active' ]]; then fwdaemon="ufw ($DETECT_UFW)"; fi
    if [[ "$DETECT_FIREWALLD" == 'active' ]]; then
        if [[ "$fwdaemon" == 'none' ]]; then fwdaemon="firewalld ($DETECT_FIREWALLD)"; else fwdaemon="$fwdaemon, firewalld ($DETECT_FIREWALLD)"; fi
    fi
    printf 'Environment report\n'
    printf '  %-20s %s\n' 'Hostname' "${DETECT_HOSTNAME:-unknown}"
    printf '  %-20s %s (%s %s)\n' 'Distribution' "$distro" "${DETECT_DISTRO_ID:-unknown}" "${DETECT_DISTRO_VERSION:-unknown}"
    if [[ -n "$DETECT_DISTRO_LIKE" && "$DETECT_DISTRO_LIKE" != 'unknown' ]]; then
        printf '  %-20s %s\n' 'Distro family' "$DETECT_DISTRO_LIKE"
    fi
    printf '  %-20s %s (%s)\n' 'Kernel' "${DETECT_KERNEL:-unknown}" "${DETECT_ARCH:-unknown}"
    printf '  %-20s %s\n' 'Uptime' "$uptime_text"
    printf '  %-20s %s\n' 'Virtualization' "$virt"
    printf '  %-20s %s\n' 'Privileges' "$root_text"
    printf '  %-20s %s\n' 'systemd' "$systemd_text"
    printf '  %-20s %s\n' 'Primary interface' "${DETECT_PRIMARY_IF:-unknown}"
    printf '  %-20s %s\n' 'Default gateway' "${DETECT_DEFAULT_GW:-none}"
    printf '  %-20s %s\n' 'Public IPv4' "${DETECT_PUBLIC_IP:-unavailable}"
    printf '  %-20s %s\n' 'Firewall backend' "${FW_BACKEND:-none}"
    printf '  %-20s %s\n' 'Firewall daemon' "$fwdaemon"
    printf '  %-20s %s port %s (source: %s)\n' 'SSH' "${SSH_SERVICE:-not detected}" "${SSH_PORT:-?}" "${DETECT_SSH_SOURCE:-unknown}"
    printf '  Interfaces (%s):\n' "$DETECT_IFACE_COUNT"
    local line='' iface='' state='' ipv4='' ipv6='' mtu='' mac=''
    while IFS='|' read -r iface state ipv4 ipv6 mtu mac; do
        [[ -n "$iface" ]] || continue
        printf '    %-16s %-9s %-9s mtu %-6s %s %s\n' "$iface" "$(_detect_iface_kind "$iface")" "$state" "$mtu" "$ipv4" "$ipv6"
    done < <(detect_interfaces 2>/dev/null)
    return 0
}

detect_environment() {
    _detect_collect
    detect_summary
    return 0
}

_detect_save_kv() {
    local key="$1" value="$2"
    [[ -n "$value" ]] || return 0
    if ! arta_config_set "$key" "$value"; then
        ARTA_LAST_ERROR="could not persist $key='$value'"
        arta_err "$ARTA_LAST_ERROR"
        return 1
    fi
    return 0
}

detect_save() {
    if (( DETECT_READY != 1 )); then
        _detect_collect
    fi
    if ! arta_config_ensure_files; then
        ARTA_LAST_ERROR="could not create configuration files under $ARTA_ETC"
        arta_err "$ARTA_LAST_ERROR"
        return 1
    fi
    local rc=0
    _detect_save_kv DISTRO_ID "$DETECT_DISTRO_ID" || rc=1
    _detect_save_kv DISTRO_VERSION "$DETECT_DISTRO_VERSION" || rc=1
    _detect_save_kv KERNEL_VERSION "$DETECT_KERNEL" || rc=1
    if valid_ifname "$DETECT_PRIMARY_IF"; then
        _detect_save_kv PRIMARY_IF "$DETECT_PRIMARY_IF" || rc=1
    fi
    if valid_ipv4 "$DETECT_PUBLIC_IP"; then
        _detect_save_kv PUBLIC_IP "$DETECT_PUBLIC_IP" || rc=1
    fi
    if valid_ipv4 "$DETECT_DEFAULT_GW"; then
        _detect_save_kv DEFAULT_GW "$DETECT_DEFAULT_GW" || rc=1
    fi
    if [[ -n "$SSH_SERVICE" ]]; then
        _detect_save_kv SSH_SERVICE "$SSH_SERVICE" || rc=1
    fi
    if valid_port "$SSH_PORT"; then
        _detect_save_kv SSH_PORT "$SSH_PORT" || rc=1
    fi
    if [[ "${HAS_SYSTEMD:-0}" == '1' ]]; then
        _detect_save_kv HAS_SYSTEMD 1 || rc=1
    else
        _detect_save_kv HAS_SYSTEMD 0 || rc=1
    fi
    if [[ "${FW_BACKEND:-none}" == 'nft' || "${FW_BACKEND:-none}" == 'iptables' ]]; then
        _detect_save_kv FW_BACKEND "$FW_BACKEND" || rc=1
    else
        arta_warn 'No usable firewall backend detected; FW_BACKEND was left unchanged.'
    fi
    return "$rc"
}

:
