# Arta V2Ray Traffic Gateway

Production-oriented Bash toolkit that routes **only the Xray/V2Ray egress** of a Linux
server through a WireGuard (or GRE/IPIP) tunnel to a MikroTik router, using policy
routing. SSH, the 3x-ui panel, monitoring and every other service keep using the
server's normal gateway. The system default route is never modified.

```
V2Ray clients -> 3x-ui/Xray -> OUTPUT classification (cgroup v2 / uid / SO_MARK)
              -> fwmark 0x1a2b -> ip rule -> table 1000 -> wg-arta -> MikroTik -> Internet
```

## Install

```bash
sudo bash install.sh          # copies to /opt/arta-gateway, seeds /etc/arta-v2ray-gateway
sudo arta-gateway             # interactive menu (13 entries + Exit)
```

The first-run wizard detects the host, lets you pick the tunnel type, allocates a
/30, generates WireGuard keys, prepares the Xray classifier, seeds management
exclusions, prints the RouterOS commands and applies everything behind a rollback
guard that automatically restores the previous state if you lose the session.

## Layout

| Path | Purpose |
| --- | --- |
| `install.sh` / `uninstall.sh` | install, upgrade, safe removal |
| `arta-gateway.sh` | entrypoint, interactive menu and CLI verbs |
| `lib/` | modules (detect, xray, tunnel, routing, firewall, safeapply, ...) |
| `templates/` | `config.example`, systemd units, MikroTik helpers |
| `docs/` | Persian documentation (installation, architecture, MikroTik, troubleshooting, tests) |
| `tests/` | unit suites and the two-container end-to-end test |

## Safety model

* Policy routing only; `ip route add default` is never touched.
* Only objects tagged `arta-gateway` are created/removed; firewalls are never flushed.
* `safe_apply`: snapshot -> apply -> connectivity verification -> confirm, with a
  detached rollback guard armed for `SAFE_APPLY_TIMEOUT` seconds.
* Secrets live in 0600 files and are redacted from logs.
* MikroTik is never contacted; commands/import files are generated for review.

## Non-interactive verbs

```bash
arta-gateway status | apply [--yes] | teardown | confirm | rollback [last|ID]
arta-gateway snapshots | backup [label] | restore ID | diagnose | monitor
arta-gateway mikrotik [v6|v7] | mikrotik import | version | help
```

## Tests

```bash
docker build -t arta-gateway-test tests/docker
docker run --rm --privileged -v "$PWD:/w" -w /w arta-gateway-test bash tests/test_routing.sh
bash tests/e2e/run-e2e.sh       # two privileged containers: server + simulated MikroTik
```

Persian documentation starts at [docs/README.fa.md](docs/README.fa.md).
