# MikroTik RouterOS templates

This directory belongs to the arta-gateway source tree. It documents how the
RouterOS v6/v7 scripts are generated and applied; the real `.rsc` files are
produced at runtime from the Linux-side configuration, so no static RouterOS
template is stored here.

The generator lives in `lib/mikrotik.sh` and never connects to the MikroTik.
Everything is rendered, reviewed and applied by the operator.

## Generated files

`mt_save` writes these files under `$ARTA_ETC/mikrotik/`
(default `/etc/arta-v2ray-gateway/mikrotik/`):

| File | Mode | Purpose |
| --- | --- | --- |
| `arta-mikrotik-v7.rsc` | 0600 | RouterOS v7 import file (default dialect) |
| `arta-mikrotik-v6.rsc` | 0600 | RouterOS v6 import file, or a comment-only notice for WireGuard |
| `commands.txt` | 0600 | v7 commands only, one per line, for manual paste |
| `README.txt` | 0640 | generated checklist (no secrets) |

`mt_render_import <path> [v6|v7]` writes a single import file to an explicit
path with mode 0600. It refuses to overwrite an existing file unless
`ARTA_MT_OVERWRITE=1` is set. The file always starts with a `#` header block, so
it is safe to review, paste or `/import`.

## Generating and applying

```bash
# inside the tool (menu or shell with the libraries sourced)
mt_validate v7                  # 0/1 for the current configuration
mt_render v7                    # print the full script, one command per line
mt_render_import /root/arta-mikrotik-v7.rsc
mt_save                         # write all four artefacts
mt_render_summary               # checklist: order, verification, no secrets
mt_requirements                 # RouterOS features/packages/ports per type
mt_compat_warnings 7.15.3       # version-specific warnings
```

On the router, after a configuration backup:

```text
/system backup save name=before-arta
/file print
/import file-name=arta-mikrotik-v7.rsc
/log print
```

Upload the file with SCP/SFTP (or the Winbox Files window). Never import both
the v6 and v7 scripts on the same router.

## Tunables

These environment variables change the generated content. They are read when
`lib/mikrotik.sh` is sourced; export them before starting the tool.

| Variable | Default | Meaning |
| --- | --- | --- |
| `MT_WAN_IF` | `ether1` | RouterOS WAN interface used by the NAT rule and the optional input filter. The default is a **placeholder**; set your real name (`pppoe-out1`, `ether2`, ...). |
| `MT_GRE_KEEPALIVE` | `1` | Emit `keepalive=Ns,retries` on the GRE interface. The Linux peer must set `net.ipv4.conf.<tun>.accept_local=1` (and `rp_filter=0`) or RouterOS marks the tunnel down. Set `0` to omit. |
| `MT_IPIP_KEEPALIVE` | `0` | Emit keepalive on the IPIP interface. RouterOS IPIP probes are not answered by a Linux `ipip` tunnel, so this stays off. |
| `MT_KEEPALIVE_RETRIES` | `3` | Retry count used in `keepalive=Ns,retries` (1..10). |
| `MT_INPUT_FILTER` | `1` | Emit additive input-chain accepts for the tunnel protocol/port (and UDP 500/4500 with IPsec). |
| `MT_TUNNEL_LOCAL_IP` | empty | Optional `local-address` for GRE/IPIP. Empty lets RouterOS use the outgoing interface address. |
| `ARTA_MT_OVERWRITE` | `0` | Allow `mt_render_import` to replace an existing file. |

## Version support

| RouterOS | WireGuard | GRE | IPIP | Notes |
| --- | --- | --- | --- | --- |
| 6.x (< 6.44) | no | yes | yes | old: different IPsec identity/peer behaviour; upgrade to 6.44+ |
| 6.44 - 6.49 | no | yes | yes | recommended 6.x baseline; IPv6 needs the `ipv6` package |
| 7.0 | no | yes | yes | WireGuard requires 7.1+ |
| 7.1+ | yes | yes | yes | preshared-key supported from the first stable WireGuard release |

## Design notes

* **No default route is installed on the MikroTik.** The Linux server sends
  its default traffic into the tunnel; the router only needs the connected
  tunnel address, performs source NAT on its WAN and sends replies back over
  the connected route. A default route on the router would break the return
  path.
* **The WireGuard peer `allowed-address` is the Linux tunnel address**
  (`LINUX_TUN_IP/32`, plus `LINUX_TUN_IP6/128` when enabled), never
  `0.0.0.0/0`. On the MikroTik, `allowed-address` is the set of sources
  accepted from that peer and the destinations routed to it.
* **WAN name is a placeholder.** `ether1` is only an example and is clearly
  marked in the generated script; set `MT_WAN_IF` before applying.
* **GRE/IPIP are unencrypted** unless `IPSEC_ENABLED=1`. Prefer WireGuard.
* **EoIP is not used.** It is a layer-2 bridge tunnel; this gateway tunnels IP
  packets.
* **No secrets in reports.** `mt_render_summary` and `README.txt` only say
  whether a key is set; the values appear only inside the 0600 `.rsc` and
  `commands.txt` files.

See `docs/MIKROTIK-GUIDE.fa.md` for the complete operator guide (Persian).

