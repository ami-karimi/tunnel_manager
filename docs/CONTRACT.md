# Arta V2Ray Traffic Gateway — internal development contract

Read this before writing any code. It defines the architecture, the file layout, the
shared API and the rules every module must follow. Persian is used in user-facing
documentation only; the CLI is English (terminals do not render RTL correctly).

## 1. What the tool does

Linux server with 3x-ui/Xray. Only the **egress** of the Xray process is policy-routed
through a tunnel (WireGuard/GRE/IPIP) to a MikroTik router which performs NAT and exits
to the Internet. Server management traffic (SSH, panel, monitoring) keeps using the
normal main routing table. The system default route is **never** changed.

Packet path:

    V2Ray clients -> Xray (inbound sockets, unclassified replies stay on main table)
                  -> Xray outbound sockets
                  -> OUTPUT hook of our own nft table (or our iptables chain)
                  -> fwmark 0x1a2b
                  -> ip rule fwmark -> table 1000
                  -> default route dev wg-arta -> MikroTik -> Internet

Key concepts:

* **Classifier** (`CLASSIFIER`): how an outbound packet is recognised as Xray's.
  - `cgroup`   : nft `socket cgroupv2` match against the Xray systemd slice (preferred).
  - `uid`      : `meta skuid` match (dedicated service user).
  - `xray-mark`: Xray itself sets SO_MARK on outbounds (`sockopt.mark`); we only route.
  - `auto`     : pick cgroup when nft/kernel support it, else uid, else xray-mark.
* **connmark restore**: the mark is saved into conntrack for NEW packets, so both the
  first packet and every ESTABLISHED packet of the *outbound* connection are routed via
  the tunnel, while replies of **inbound** connections have ct mark 0 and stay on the
  main table. This is what keeps clients connected.
* **Loop guard**: packets to the tunnel endpoints, the tunnel subnet, excluded
  destinations and excluded interfaces are never marked.
* **Ownership**: every object we create is identifiable. nft: our own tables
  `arta_gw` / `arta_gw_nat` (never touch other tables). iptables: chains named
  `ARTA_GW_*` plus comment `arta-gateway`. ip rules/routes: numeric table and
  fwmark; snapshot+teardown only removes what matches our config.
* **Safe apply**: snapshot -> apply -> verify -> user confirms within
  `SAFE_APPLY_TIMEOUT` seconds, otherwise a detached rollback guard restores the
  snapshot. Never flush a firewall, never replace the default route.

## 2. Layout

    arta-gateway/
      install.sh                  installer (root, deps, copy tree, seed config)
      uninstall.sh                safe removal
      arta-gateway.sh             entrypoint + CLI dispatch
      lib/common.sh               shared helpers             [FROZEN - do not edit]
      lib/config.sh               config schema/persistence  [FROZEN - do not edit]
      lib/ui.sh                   whiptail helpers           [FROZEN - do not edit]
      lib/detect.sh               environment detection
      lib/xray.sh                 3x-ui/Xray discovery + classifier preparation
      lib/tunnel.sh               tunnel lifecycle (wg/gre/ipip)
      lib/routing.sh              policy routing engine
      lib/firewall.sh             backend dispatcher (nft/iptables)
      lib/firewall_nft.sh         nftables implementation
      lib/firewall_ipt.sh         iptables implementation
      lib/exclusions.sh           exclusion table (CRUD + export)
      lib/safeapply.sh            snapshots, verification, rollback guard
      lib/mikrotik.sh             RouterOS v6/v7 script generation
      lib/diagnostics.sh          network tests
      lib/monitor.sh              live statistics
      lib/backup.sh               backup/restore/export
      lib/service.sh              systemd unit management
      lib/menu.sh                 interactive menus
      templates/                  config.example, systemd units, mikrotik templates
      docs/                       Persian docs
      tests/                      unit + privileged integration tests

Runtime paths (overridable through environment variables, tests rely on that):
`ARTA_ROOT=/opt/arta-gateway`, `ARTA_ETC=/etc/arta-v2ray-gateway`,
`ARTA_STATE=/var/lib/arta-gateway`, `ARTA_RUN=/run/arta-gateway`,
`ARTA_LOG=$ARTA_ETC/logs/arta-gateway.log`.

## 3. Coding rules

1. Bash 5 (`#!/usr/bin/env bash`), 4-space indent, functions `snake_case`,
   every public module function prefixed with the module (`tunnel_`, `routing_`, ...).
2. Libraries are **sourced**, never executed. No top-level side effects beyond
   definitions; end the file with `:`.
3. Never `eval` user input, never build a command from unquoted user data, never
   `bash -c "$user_input"`. Use arrays.
4. Validate every value before use (`valid_*` in common.sh) and fail with a clear
   message, never silently.
5. Use `arta_run "<description>" cmd args...` for mutating commands (it logs, redacts
   and honours `ARTA_DRY_RUN=1`), `arta_capture` for read-only queries.
6. Idempotency: applying twice must not duplicate rules, routes or units.
   Teardown must be safe when nothing was applied.
7. Only touch objects owned by this tool. Never flush tables/chains, never delete
   rules you did not tag, never edit `/etc/ssh/sshd_config`.
8. Secrets (private keys, PSKs, passwords) must never be logged or shown; files
   containing them are written with mode 0600 through `arta_atomic_write`.
9. All user-facing output goes through `arta_info/arta_ok/arta_warn/arta_err`;
   use `ui_menu/ui_inputbox/ui_yesno` for interaction.
10. Functions return status and set a human readable `ARTA_LAST_ERROR` when they
    fail; the menu prints it. Do not `exit` from library functions.
11. Write commands so they work on Ubuntu 22.04/24.04 and Debian 12 (nft >= 1.0.6,
    bash 5.1, iproute2 >= 5.15).
12. Every function that changes system state must have a matching teardown/revert
    path and must be listed in the module header comment.

## 4. Configuration keys

All keys live in `lib/config.sh` (schema, validators, defaults, file mapping). Read
values with `${KEY:-}` after `arta_config_load`, persist with
`arta_config_set KEY VALUE`. Never hardcode a path, interface name or port.
The files are `config.conf`, `tunnel.conf`, `routing.conf`, `firewall.conf`,
`exclusions.conf`.

## 5. Module API (exact names other modules call)

### lib/detect.sh

    detect_environment              # sets DETECT_* globals, prints a summary
    detect_summary                  # human readable multi-line report
    detect_interfaces               # prints: iface|state|ipv4|ipv6|mtu|mac
    detect_routes                   # prints ip route / ip rule output
    detect_firewall                 # prints backend + firewall daemon state, sets FW_BACKEND
    detect_services                 # prints active management-relevant services
    detect_ssh                      # sets SSH_SERVICE, SSH_PORT, SSH_LISTEN_ADDR
    detect_kernel_features          # prints feature|yes/no (wireguard, nft_cgroupv2, conntrack, policy_routing, ipv6)
    detect_save                     # persists detected values into config.conf
    detect_private_networks         # prints CIDR per interface address

### lib/xray.sh

    xray_detect                     # sets XRAY_KIND, XRAY_SERVICE, XRAY_PANEL_SERVICE,
                                    # XRAY_BIN, XRAY_USER, XRAY_UID, XRAY_GROUP,
                                    # PANEL_PORT, PANEL_API_PORT; never assumes paths
    xray_summary                    # human readable detection report
    xray_uid                        # echoes uid of the process running Xray
    xray_prepare_classifier         # for CLASSIFIER=cgroup|uid: creates slice/drop-in or
                                    # user/drop-in, restarts service, verifies, persists
    xray_revert_classifier          # removes drop-ins/slice, restores service
    xray_classifier_state           # prints classifier readiness: ready|missing|<detail>
    xray_mark_snippet               # echoes Xray JSON snippet for CLASSIFIER=xray-mark
    xray_verify_mark                # 0 when marked packets are observed for the process
    xray_restart                    # restart detected service
    xray_health                     # 0 when the xray process and panel are running
    xray_listeners                  # prints listening ports of panel/xray

### lib/tunnel.sh

    tunnel_validate                 # config + collision validation, 0/1, sets ARTA_LAST_ERROR
    tunnel_type_info <type>         # prints explanation: pros/cons/security/perf/overhead/requirements
    tunnel_propose_subnet           # echoes a free /30 CIDR
    tunnel_check_subnet <cidr>      # echoes conflicts, returns 1 if any
    tunnel_generate_keys            # wg keypair -> WG_PRIVATE_KEY/WG_PUBLIC_KEY (0600)
    tunnel_render_conf              # renders runtime config to stdout (wg conf / ip commands)
    tunnel_up                       # idempotent bring-up, persists nothing but runtime
    tunnel_down                     # idempotent removal of runtime objects
    tunnel_status                   # prints interface state, addresses, handshake, rx/tx, mtu
    tunnel_test                     # ping both ends, prints result, 0/1
    tunnel_set_mtu <mtu>            # validate + apply + persist
    tunnel_write_unit               # writes + enables the gre/ipip systemd unit
    tunnel_remove_unit
    tunnel_supported_types          # echoes "wireguard gre ipip"

### lib/routing.sh, lib/firewall*.sh (owned by lead)

### lib/mikrotik.sh

    mt_validate                     # 0/1 for current config
    mt_render <v6|v7>               # full RouterOS script, one command per line
    mt_render_import <path>         # writes .rsc import file (0600)
    mt_render_summary               # human readable explanation + checklist
    mt_save                         # writes all generated files under $ARTA_ETC/mikrotik/
    mt_compat_warnings <version>    # echoes version specific warnings
    mt_requirements                 # prerequisites per tunnel type

### lib/exclusions.sh

    excl_add <kind> <proto> <port> <address> <iface> <comment>   # kind: dst|src|dport|sport|iface
    excl_delete <id>
    excl_toggle <id>
    excl_edit <id> <key=value>...
    excl_list                       # prints: id|kind|proto|port|address|iface|comment|enabled
    excl_show                       # formatted table
    excl_export_nft                 # normalized records for firewall_nft
    excl_export_ipt                 # normalized records for firewall_ipt
    excl_exists <kind> <proto> <port> <address> <iface>
    excl_count

### lib/diagnostics.sh

    diag_menu
    diag_ping_tunnel
    diag_interfaces
    diag_routing
    diag_firewall
    diag_mtu
    diag_loss
    diag_traceroute
    diag_dns
    diag_via_tunnel
    diag_via_main
    diag_all

### lib/monitor.sh

    mon_dashboard                   # one screen refresh
    mon_snapshot                    # key=value lines for scripts
    mon_traffic [interval] [count]  # live rx/tx
    mon_json

### lib/backup.sh

    backup_create [label]           # stores under $ARTA_ETC/backups
    backup_list                     # id|date|size|label
    backup_restore <id>
    backup_delete <id>
    backup_prune
    backup_export <path>
    backup_menu

### lib/service.sh

    svc_install_units               # renders + installs systemd units from templates
    svc_remove_units
    svc_start|svc_stop|svc_restart|svc_enable|svc_disable
    svc_status
    svc_logs [lines]
    svc_menu
    svc_apply_runtime               # entrypoint verb helper (apply now)

## 6. Side effects policy

* `*_up/*_apply` functions may modify routes, ip rules, nft/iptables, sysctls and
  systemd units — but only their own objects, and only after validation.
* Everything must be reversible without a reboot.
* No function may write outside `ARTA_ETC`, `ARTA_STATE`, `ARTA_RUN`,
  `/etc/systemd/system`, `/etc/wireguard`, `/etc/sysctl.d` (prefix `90-arta-`),
  `/etc/iproute2/rt_tables.d` (prefix `90-arta-`), and the network stack itself.
* WireGuard conf: `/etc/wireguard/${TUN_NAME}.conf`, mode 0600, `Table = off`.

## 7. Testing

Local macOS has no Linux networking; **all functional tests run in Docker**:

    docker build -t arta-gateway-test arta-gateway/tests/docker
    docker run --rm -v "$PWD/arta-gateway:/w" -w /w arta-gateway-test bash -n lib/<file>.sh
    docker run --rm -v "$PWD/arta-gateway:/w" -w /w arta-gateway-test shellcheck -S warning lib/<file>.sh
    docker run --rm --privileged -v "$PWD/arta-gateway:/w" -w /w arta-gateway-test bash tests/test_<module>.sh

Privileged containers are allowed; the test image contains iproute2, nftables,
iptables, wireguard-tools, shellcheck, whiptail, conntrack. `systemd` is installed but
not running as PID 1: use `--privileged` containers with `unshare`/mock systemctl for
service unit tests, or detect `HAS_SYSTEMD`.

Tests are plain bash (no bats): `tests/lib/harness.sh` provides `t_assert_eq`,
`t_assert_ok`, `t_setup`, `t_report`. Each test file exits non-zero on failure.

## 8. Deliverable quality bar

* `bash -n` clean and `shellcheck -S warning` clean for every file (or documented
  justified exceptions inline with `# shellcheck disable=...`).
* No placeholder/TODO text, no "not implemented" branches in user-facing menus.
* Persian docs must match the actual CLI and generated RouterOS commands.

