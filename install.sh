#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - installer
# One command: bash install.sh
# ==============================================================================

set -uo pipefail

ARTA_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARTA_DEST="${ARTA_ROOT:-/opt/arta-gateway}"
ARTA_ETC_DIR="${ARTA_ETC:-/etc/arta-v2ray-gateway}"
ARTA_LINK="/usr/local/sbin/arta-gateway"
UNATTENDED=0
SKIP_DEPS=0
NO_WIZARD=0
MIN_BASH_MAJOR=4

C_RESET=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_CYAN=""
if [[ -t 1 ]]; then
    C_RESET=$'\033[0m'; C_RED=$'\033[31m'; C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'; C_CYAN=$'\033[36m'
fi

say()  { printf '%s\n' "$*"; }
ok()   { printf '%s[ OK ]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
err()  { printf '%s[FAIL]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
die()  { err "$*"; exit 1; }

usage() {
    cat <<'USAGE'
Arta V2Ray Traffic Gateway installer

Usage: bash install.sh [options]

Options:
  -y, --unattended   never prompt; install dependencies and finish
      --skip-deps    do not install packages (verify only)
      --no-wizard    do not start the interactive setup wizard
  -h, --help         this help

The installer copies the tool to /opt/arta-gateway, creates
/etc/arta-v2ray-gateway, installs /usr/local/sbin/arta-gateway and the systemd
units. It never changes routing by itself: the wizard does that after you
confirm, with a rollback guard protecting your SSH session.
USAGE
    return 0
}

while (("${#}" > 0)); do
    case "${1:-}" in
        -y|--unattended) UNATTENDED=1; shift ;;
        --skip-deps) SKIP_DEPS=1; shift ;;
        --no-wizard) NO_WIZARD=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: ${1:-}" ;;
    esac
done

confirm() {
    local q="$1" def="${2:-n}" a=""
    (( UNATTENDED )) && return 0
    [[ -t 0 ]] || return 0
    if [[ "$def" == "y" ]]; then
        read -r -p "$q [Y/n]: " a </dev/tty || true
        [[ -z "$a" || "$a" =~ ^[Yy] ]]
    else
        read -r -p "$q [y/N]: " a </dev/tty || true
        [[ "$a" =~ ^[Yy] ]]
    fi
}

# ------------------------------------------------------------------------------
# 0. sanity
# ------------------------------------------------------------------------------
[[ "${EUID:-$(id -u)}" -eq 0 ]] || die "run the installer as root: sudo bash install.sh"
(( BASH_VERSINFO[0] >= MIN_BASH_MAJOR )) || die "bash >= 4.3 is required (found $BASH_VERSION)"

DISTRO_ID="unknown"; DISTRO_VER="unknown"; DISTRO_NAME="unknown"
if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    DISTRO_ID="${ID:-unknown}"
    DISTRO_VER="${VERSION_ID:-unknown}"
    DISTRO_NAME="${PRETTY_NAME:-${NAME:-unknown}}"
fi

say ""
say "=============================================="
say "  ARTA V2RAY TRAFFIC GATEWAY - INSTALLER"
say "=============================================="
say "  source : $ARTA_SRC"
say "  target : $ARTA_DEST"
say "  config : $ARTA_ETC_DIR"
say "  system : $DISTRO_NAME (kernel $(uname -r))"
say "=============================================="

case "$DISTRO_ID" in
    ubuntu|debian) ok "supported distribution detected" ;;
    *) warn "untested distribution '$DISTRO_ID'; the tool targets Ubuntu 22.04/24.04 and Debian 12" ;;
esac

if [[ "$(uname -m)" != "x86_64" && "$(uname -m)" != "aarch64" ]]; then
    warn "architecture $(uname -m) is unusual for this tool"
fi

if [[ ! -d /run/systemd/system ]]; then
    warn "systemd does not appear to be running: persistence units cannot be enabled here"
fi

# ------------------------------------------------------------------------------
# 1. dependencies
# ------------------------------------------------------------------------------
DEPS=(ip nft iptables wg wg-quick curl jq tar gzip ss ping)
OPTIONAL_DEPS=(whiptail dig nslookup traceroute conntrack python3)
missing=()
for bin in "${DEPS[@]}"; do
    command -v "$bin" >/dev/null 2>&1 || missing+=("$bin")
done

pkg_list=()
have_nft=0; have_ipt=0
command -v nft >/dev/null 2>&1 && have_nft=1
command -v iptables >/dev/null 2>&1 && have_ipt=1
if (( have_nft == 0 && have_ipt == 0 )); then
    missing+=("firewall backend")
    pkg_list+=("nftables" "iptables")
fi

if (("${#missing[@]}" > 0)); then
    warn "missing tools: ${missing[*]}"
    if (( SKIP_DEPS )); then
        die "install the missing packages and re-run, or run without --skip-deps"
    fi
    if command -v apt-get >/dev/null 2>&1; then
        if confirm "Install required packages with apt-get?" y; then
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -qq || warn "apt-get update reported an error"
            apt-get install -y --no-install-recommends \
                iproute2 nftables iptables wireguard-tools curl jq whiptail \
                iputils-ping dnsutils conntrack kmod ca-certificates procps \
                "${pkg_list[@]}" || die "package installation failed"
            ok "dependencies installed"
        else
            die "dependencies are required"
        fi
    elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
        warn "RPM based system: automatic package names differ; install these packages manually:"
        say "  iproute2 nftables iptables wireguard-tools curl jq newt iputils bind-utils conntrack-tools kmod ca-certificates"
        die "re-run after installing the packages"
    else
        die "no supported package manager found (apt-get expected)"
    fi
else
    ok "all required tools are present"
fi

if ! command -v whiptail >/dev/null 2>&1; then
    warn "whiptail is missing: the menu falls back to plain terminal prompts"
fi
for bin in "${OPTIONAL_DEPS[@]}"; do
    command -v "$bin" >/dev/null 2>&1 || warn "optional tool missing: $bin"
done

if ! [[ -d /sys/module/wireguard ]] && ! modprobe -n wireguard >/dev/null 2>&1; then
    warn "the WireGuard kernel module is not available; GRE/IPIP still work"
fi

# ------------------------------------------------------------------------------
# 2. copy files
# ------------------------------------------------------------------------------
[[ -f "$ARTA_SRC/arta-gateway.sh" ]] || die "arta-gateway.sh is missing next to install.sh"
[[ -d "$ARTA_SRC/lib" ]] || die "lib/ is missing next to install.sh"

if [[ -d "$ARTA_DEST" && -f "$ARTA_DEST/arta-gateway.sh" ]]; then
    ok "existing installation found, upgrading in place"
    if [[ -d "$ARTA_ETC_DIR" ]]; then
        stamp="$(date -u +%Y%m%dT%H%M%SZ)"
        cp -a "$ARTA_ETC_DIR" "$ARTA_ETC_DIR.pre-upgrade-$stamp" 2>/dev/null || true
        ok "configuration backed up to $ARTA_ETC_DIR.pre-upgrade-$stamp"
    fi
fi

install -d -m 0755 "$ARTA_DEST" || die "cannot create $ARTA_DEST"
for d in lib templates docs; do
    [[ -d "$ARTA_SRC/$d" ]] || continue
    cp -a "$ARTA_SRC/$d" "$ARTA_DEST/" || die "copy of $d failed"
done
cp -a "$ARTA_SRC/arta-gateway.sh" "$ARTA_DEST/arta-gateway.sh" || die "copy failed"
cp -a "$ARTA_SRC/uninstall.sh" "$ARTA_DEST/uninstall.sh" 2>/dev/null || true
find "$ARTA_DEST" -type d -exec chmod 0755 {} + 2>/dev/null || true
find "$ARTA_DEST" -type f -name '*.sh' -exec chmod 0755 {} + 2>/dev/null || true
chmod 0755 "$ARTA_DEST/arta-gateway.sh" 2>/dev/null || true
ok "tool installed in $ARTA_DEST"

# ------------------------------------------------------------------------------
# 3. configuration
# ------------------------------------------------------------------------------
install -d -m 0750 "$ARTA_ETC_DIR" || die "cannot create $ARTA_ETC_DIR"
install -d -m 0700 "$ARTA_ETC_DIR/backups" || die "cannot create backups dir"
install -d -m 0750 "$ARTA_ETC_DIR/logs" || die "cannot create logs dir"
[[ -f "$ARTA_ETC_DIR/config.conf" ]] || : >"$ARTA_ETC_DIR/config.conf"
chmod 0600 "$ARTA_ETC_DIR"/*.conf 2>/dev/null || true

(
    export ARTA_ROOT="$ARTA_DEST"
    export ARTA_ETC="$ARTA_ETC_DIR"
    # shellcheck disable=SC1091
    source "$ARTA_DEST/lib/common.sh"
    # shellcheck disable=SC1091
    source "$ARTA_DEST/lib/config.sh"
    arta_config_load
    arta_config_ensure_files
    arta_config_seed
    arta_config_set ARTA_VERSION "${ARTA_VERSION}" 1 || true
    arta_config_set INSTALL_DATE "$(date -u +%Y-%m-%dT%H:%M:%SZ)" 1 || true
) || die "could not initialise configuration files"
ok "configuration initialised in $ARTA_ETC_DIR"

ln -sfn "$ARTA_DEST/arta-gateway.sh" "$ARTA_LINK" || die "cannot create $ARTA_LINK"
ok "command installed: $ARTA_LINK"

# ------------------------------------------------------------------------------
# 4. systemd units
# ------------------------------------------------------------------------------
if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    (
        export ARTA_ROOT="$ARTA_DEST"
        export ARTA_ETC="$ARTA_ETC_DIR"
        export ARTA_BIN="$ARTA_LINK"
        # shellcheck disable=SC1091
        source "$ARTA_DEST/lib/common.sh"
        # shellcheck disable=SC1091
        source "$ARTA_DEST/lib/config.sh"
        arta_config_load
        source "$ARTA_DEST/lib/service.sh"
        svc_install_units
    ) && ok "systemd units installed" || warn "systemd units could not be installed; start later from the menu"
else
    warn "systemd not running: units were not enabled"
fi

# ------------------------------------------------------------------------------
# 5. wizard
# ------------------------------------------------------------------------------
wizard_done="$(grep -E '^SETUP_COMPLETE=' "$ARTA_ETC_DIR/config.conf" 2>/dev/null | tail -n1 | cut -d= -f2)"
if [[ "$NO_WIZARD" == "1" ]]; then
    say ""
    ok "installation finished. Run 'arta-gateway' to open the menu."
elif [[ "$wizard_done" == "1" && "$UNATTENDED" == "1" ]]; then
    ok "existing configuration detected; wizard skipped"
elif [[ -t 0 && -t 1 ]]; then
    say ""
    if confirm "Start the interactive setup wizard now?" y; then
        "$ARTA_DEST/arta-gateway.sh" wizard || warn "wizard exited with an error; re-run 'arta-gateway' later"
    else
        warn "setup not completed: run 'arta-gateway' and choose Install / Initial Setup"
    fi
else
    warn "no terminal available: run 'arta-gateway' and choose 1 (Install / Initial Setup)"
fi

say ""
say "=============================================="
say "  menu      : arta-gateway"
say "  status    : arta-gateway status"
say "  config    : $ARTA_ETC_DIR"
say "  docs      : $ARTA_DEST/docs (Persian)"
say "  uninstall : bash $ARTA_DEST/uninstall.sh"
say "=============================================="
exit 0
