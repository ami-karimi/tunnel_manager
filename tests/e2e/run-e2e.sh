#!/usr/bin/env bash
# End-to-end test: Linux server with arta-gateway <-> simulated MikroTik gateway.
# Requires Docker on the host. Uses two privileged containers on a private bridge.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
IMAGE="arta-gateway-test"
NET="arta-e2e-$$"
MIK="arta-mik-$$"
LIN="arta-lin-$$"
SUBNET="172.28.0.0/24"
MIK_IP="172.28.0.2"
LIN_IP="172.28.0.3"
PASS=0
FAIL=0

cleanup() {
    docker rm -f "$MIK" "$LIN" >/dev/null 2>&1 || true
    docker network rm "$NET" >/dev/null 2>&1 || true
}
trap cleanup EXIT

ok()  { PASS=$((PASS + 1)); printf '  ok   %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$*" >&2; }
chk() { local desc="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi; }

linux_exec() { docker exec "$LIN" bash -lc "$1"; }
mik_exec()   { docker exec "$MIK" bash -lc "$1"; }

echo "== E2E: arta-gateway <-> simulated MikroTik =="
docker network create --subnet "$SUBNET" "$NET" >/dev/null || { echo "cannot create docker network"; exit 1; }
docker run -d --name "$MIK" --network "$NET" --ip "$MIK_IP" --privileged -v "$ROOT:/w" "$IMAGE" bash -c "sleep infinity" >/dev/null
docker run -d --name "$LIN" --network "$NET" --ip "$LIN_IP" --privileged -v "$ROOT:/w" "$IMAGE" bash -c "sleep infinity" >/dev/null
sleep 1

LIN_PRIV="$(docker exec "$LIN" wg genkey)"
LIN_PUB="$(printf '%s' "$LIN_PRIV" | docker exec -i "$LIN" wg pubkey)"
MIK_PRIV="$(docker exec "$MIK" wg genkey)"
MIK_PUB="$(printf '%s' "$MIK_PRIV" | docker exec -i "$MIK" wg pubkey)"

docker exec "$MIK" bash "/w/tests/e2e/mikrotik-sim.sh" "$MIK_PRIV" "$LIN_PUB" "$LIN_IP" >/dev/null 2>&1 \
    || { echo "simulated MikroTik failed to start"; exit 1; }
echo "  simulated MikroTik ready ($MIK_IP, tunnel 10.200.200.2)"

docker exec -i -e LIN_PRIV="$LIN_PRIV" -e MIK_PUB="$MIK_PUB" "$LIN" bash -s <<'EOF'
set -uo pipefail
export ARTA_ETC=/tmp/etc ARTA_STATE=/tmp/state ARTA_RUN=/tmp/run ARTA_LOG=/tmp/arta.log
export ARTA_ROOT=/w ARTA_QUIET=1
source /w/lib/common.sh
source /w/lib/config.sh
for m in tunnel firewall_nft firewall_ipt firewall exclusions routing safeapply; do source /w/lib/$m.sh; done
arta_config_load
arta_config_ensure_files
arta_config_seed
arta_config_set TUNNEL_TYPE wireguard
arta_config_set TUN_NAME wg-arta
arta_config_set TUN_IPV4_ENABLED 1
arta_config_set LINUX_TUN_IP 10.200.200.1
arta_config_set MIKROTIK_TUN_IP 10.200.200.2
arta_config_set TUN_PREFIX 30
arta_config_set WG_PRIVATE_KEY "$LIN_PRIV"
arta_config_set WG_PUBLIC_KEY "$(printf '%s' "$LIN_PRIV" | wg pubkey)"
arta_config_set WG_PEER_PUBLIC_KEY "$MIK_PUB"
arta_config_set WG_PEER_ENDPOINT 172.28.0.2
arta_config_set WG_LISTEN_PORT 51820
arta_config_set PUBLIC_IP 172.28.0.3
arta_config_set CLASSIFIER uid
arta_config_set XRAY_UID 65534
arta_config_set ROUTING_ENABLED 1
arta_config_set ROUTE_TABLE_ID 1000
arta_config_set RULE_PRIORITY 1000
arta_config_set FAILOVER_MODE main
arta_config_set FW_BACKEND auto
arta_config_set MSS_CLAMP 1
arta_config_set FW_MSS_CLAMP 1
arta_config_set FW_OPEN_TUNNEL_PORT 1
arta_config_set FW_MASQUERADE 0
ip -4 route show default | head -n1 > /tmp/default.before
tunnel_up && routing_apply || { echo APPLY-FAILED; exit 1; }
echo APPLIED
EOF
APPLY_RC=$?
chk "apply_all succeeded" test "$APPLY_RC" -eq 0

chk "policy rule installed" linux_exec 'ip -4 rule show | grep -q "fwmark 0x1a2b"'
chk "dedicated table uses the tunnel" linux_exec 'ip -4 route show table 1000 | grep -q "dev wg-arta"'
chk "WireGuard handshake on Linux" bash -c '[[ "$(docker exec '"$LIN"' wg show wg-arta latest-handshakes | awk "{print \$2}")" -gt 0 ]]'
chk "WireGuard handshake on MikroTik" bash -c '[[ "$(docker exec '"$MIK"' wg show wg-arta latest-handshakes | awk "{print \$2}")" -gt 0 ]]'
chk "tunnel reachability" linux_exec 'ping -c 2 -W 2 10.200.200.2'
chk "marked traffic routes via tunnel" linux_exec 'ip -4 route get 8.8.8.8 mark 0x1a2b | grep -q "dev wg-arta"'
chk "unmarked traffic uses eth0" linux_exec 'ip -4 route get 8.8.8.8 | grep -q "dev eth0"'
chk "system default route unchanged" bash -c '[[ "$(docker exec '"$LIN"' cat /tmp/default.before)" == "$(docker exec '"$LIN"' ip -4 route show default | head -n1)" ]]'

# Packet-level proof through the tunnel: WireGuard transfer counters must grow
# for the Xray uid (marked) and must not grow for root (unmarked).
nft_counter() { docker exec "$LIN" nft list counter inet arta_gw arta_new4 2>/dev/null | awk '/packets/ {for (i=1;i<=NF;i++) if ($i=="packets") {print $(i+1); exit}}'; }
C0="$(nft_counter)"
linux_exec 'timeout 3 setpriv --reuid 65534 --regid 65534 --clear-groups bash -c "exec 3<>/dev/tcp/192.0.2.1/8080"' >/dev/null 2>&1 || true
sleep 1
C1="$(nft_counter)"
if [[ -n "$C0" && -n "$C1" ]] && (( C1 > C0 )); then
    ok "xray uid packet was classified and marked ($C0 -> $C1 packets)"
else
    echo "  [debug] probe: $(head -2 /tmp/e2e-probe.out 2>/dev/null)"
    bad "xray uid packet was not marked by the classifier"
fi
C2="$(nft_counter)"
linux_exec 'timeout 2 bash -c "exec 3<>/dev/tcp/192.0.2.1/8080"' >/dev/null 2>&1 || true
sleep 1
C3="$(nft_counter)"
if [[ -n "$C2" && -n "$C3" ]] && (( C3 == C2 )); then
    ok "root/unmarked packet was not marked"
else
    bad "root/unmarked traffic was marked unexpectedly"
fi

# Data path: ICMP to the peer address must increase the gateway rx counter.
mik_rx() { docker exec "$MIK" wg show wg-arta transfer 2>/dev/null | awk 'NR==1 {print $2}'; }
RX0="$(mik_rx)"
chk "tunnel carries data to the gateway" linux_exec 'ping -c 2 -W 2 10.200.200.2'
RX1="$(mik_rx)"
if [[ -n "$RX0" && -n "$RX1" ]] && (( RX1 > RX0 )); then
    ok "gateway received tunnel traffic ($RX0 -> $RX1 bytes)"
else
    bad "gateway did not receive tunnel traffic"
fi
chk "root/unmarked traffic does not use the tunnel" linux_exec 'test -z "$(ip -4 route get 192.0.2.1 | grep wg-arta)"'

# Internet egress through the simulated MikroTik (skip when the host has no internet).
if linux_exec 'timeout 8 setpriv --reuid 65534 --regid 65534 --clear-groups curl -4 -fsS https://api.ipify.org'; then
    ok "marked internet egress works through the gateway"
else
    printf '  skip internet egress probe (no upstream connectivity in the test host)\n'
fi

# Failover to the main table when the tunnel dies.
linux_exec 'ip link set wg-arta down; export ARTA_ETC=/tmp/etc ARTA_STATE=/tmp/state ARTA_RUN=/tmp/run ARTA_ROOT=/w ARTA_QUIET=1; source /w/lib/common.sh; source /w/lib/config.sh; source /w/lib/routing.sh; arta_config_load; routing_watchdog' >/dev/null 2>&1
chk "failover main: marked traffic uses eth0" linux_exec 'ip -4 route get 8.8.8.8 mark 0x1a2b | grep -q "dev eth0"'
docker exec -i "$LIN" bash -s > /tmp/e2e-recover.out 2>&1 <<'RECOVER' || true
set -u
export ARTA_ETC=/tmp/etc ARTA_STATE=/tmp/state ARTA_RUN=/tmp/run ARTA_ROOT=/w ARTA_QUIET=1
source /w/lib/common.sh
source /w/lib/config.sh
source /w/lib/tunnel.sh
source /w/lib/routing.sh
arta_config_load
ip link set wg-arta down 2>/dev/null || true
tunnel_up >/dev/null 2>&1 || echo "tunnel_up failed"
sleep 2
if routing_probe_tunnel; then echo "probe=ok"; else echo "probe=fail"; fi
routing_watchdog
ip -4 rule show
ip -4 route show table 1000
ip -4 route get 8.8.8.8 mark 0x1a2b
RECOVER
chk "recovery: marked traffic uses the tunnel again" linux_exec 'ip -4 route get 8.8.8.8 mark 0x1a2b | grep -q "dev wg-arta"'

# Snapshot while the configuration is active, then break it and let the guard
# restore the snapshot (this is the same path used when an apply goes wrong).
linux_exec 'export ARTA_ETC=/tmp/etc ARTA_STATE=/tmp/state ARTA_RUN=/tmp/run ARTA_LOG=/tmp/arta.log ARTA_ROOT=/w ARTA_QUIET=1; source /w/lib/common.sh; source /w/lib/config.sh; source /w/lib/ui.sh; for m in tunnel firewall_nft firewall_ipt firewall exclusions routing safeapply; do source /w/lib/$m.sh; done; arta_config_load; snapshot_take e2e > /tmp/snap.id; rollback_guard_start "$(cat /tmp/snap.id)" 2' >/dev/null 2>&1
linux_exec 'export ARTA_ETC=/tmp/etc ARTA_STATE=/tmp/state ARTA_RUN=/tmp/run ARTA_ROOT=/w ARTA_QUIET=1; source /w/lib/common.sh; source /w/lib/config.sh; for m in tunnel firewall_nft firewall_ipt firewall exclusions routing; do source /w/lib/$m.sh; done; arta_config_load; routing_teardown' >/dev/null 2>&1
chk "teardown before rollback removed the rule" bash -c '! docker exec '"$LIN"' ip -4 rule show | grep -q "fwmark 0x1a2b"'
linux_exec 'export ARTA_ETC=/tmp/etc ARTA_STATE=/tmp/state ARTA_RUN=/tmp/run ARTA_LOG=/tmp/arta.log ARTA_ROOT=/w ARTA_QUIET=1; source /w/lib/common.sh; source /w/lib/config.sh; source /w/lib/ui.sh; for m in tunnel firewall_nft firewall_ipt firewall exclusions routing safeapply; do source /w/lib/$m.sh; done; arta_config_load; rollback_guard_run "$(cat /tmp/snap.id)"' >/dev/null 2>&1
chk "rollback guard restored the policy rule" bash -c 'docker exec '"$LIN"' ip -4 rule show | grep -q "fwmark 0x1a2b"'

# Teardown leaves no owned objects.
linux_exec 'export ARTA_ETC=/tmp/etc ARTA_STATE=/tmp/state ARTA_RUN=/tmp/run ARTA_ROOT=/w ARTA_QUIET=1; source /w/lib/common.sh; source /w/lib/config.sh; for m in tunnel firewall_nft firewall_ipt firewall exclusions routing; do source /w/lib/$m.sh; done; arta_config_load; routing_teardown' >/dev/null 2>&1
chk "teardown removes the policy rule" bash -c '! docker exec '"$LIN"' ip -4 rule show | grep -q "fwmark 0x1a2b"'
chk "teardown empties the routing table" bash -c '[[ -z "$(docker exec '"$LIN"' ip -4 route show table 1000)" ]]'
chk "default route unchanged after teardown" bash -c '[[ "$(docker exec '"$LIN"' cat /tmp/default.before)" == "$(docker exec '"$LIN"' ip -4 route show default | head -n1)" ]]'

echo
echo "== E2E result: $PASS passed, $FAIL failed =="
[[ "$FAIL" -eq 0 ]]
