#!/bin/sh
# Entry point. DEVICES_PER_POD=1 (default): this container is one device (sim-device).
# DEVICES_PER_POD=K: K devices in this container, each in its own network namespace (own eth0,
# own OpenVPN tunnel device, own port 80), bridged and NATed to the container's network. Needs a
# privileged container. State per device in /data/<i>, so a restarted container keeps its devices.
#   SIM_SUBNET   /16 prefix for the namespaces (default 10.254); must not contain the API's or the
#                DNS server's address
#   SPAWN_DELAY  seconds between device starts (default 0.5)
set -u
K=${DEVICES_PER_POD:-1}
[ "$K" -gt 1 ] 2>/dev/null || exec /usr/local/bin/sim-device

NET=${SIM_SUBNET:-10.254}
SPAWN_DELAY=${SPAWN_DELAY:-0.5}
log() { echo "$(date -u +%FT%TZ) [pod] $*"; }
fail() { log "ERROR: $*"; exit 1; }

command -v iptables >/dev/null || fail "iptables missing"
ip netns list >/dev/null 2>&1 || fail "ip netns not available (privileged container?)"
sysctl -qw net.ipv4.ip_forward=1 || fail "cannot enable ip_forward (privileged container?)"

# a restarted container keeps /run but not its namespaces: start from scratch (state stays in /data)
for ns in $(ip netns list 2>/dev/null | awk '{print $1}'); do ip netns del "$ns" 2>/dev/null; done
rm -rf /run/netns/dev* /run/sim

OUT=$(ip -4 route show default | awk '{print $5; exit}')
[ -n "$OUT" ] || fail "no default route"
# fixed bridge MAC: a bridge otherwise takes the lowest port MAC, which changes while devices are added
BR_MAC=02:42:0a:fe:00:01
ip link show br0 >/dev/null 2>&1 || {
  ip link add br0 type bridge && ip link set br0 address $BR_MAC &&
    ip addr add "$NET.0.1/16" dev br0 && ip link set br0 up
} || fail "bridge setup failed"
iptables -t nat -C POSTROUTING -s "$NET.0.0/16" -o "$OUT" -j MASQUERADE 2>/dev/null \
  || iptables -t nat -A POSTROUTING -s "$NET.0.0/16" -o "$OUT" -j MASQUERADE || fail "NAT rule failed"
log "$K devices, namespaces $NET.0.0/16 via $OUT"

i=1
while [ "$i" -le "$K" ]; do
  ns=dev$i
  ip link del "veth$i" 2>/dev/null
  ip netns add "$ns" &&
    ip link add "veth$i" type veth peer name eth0 netns "$ns" &&
    ip link set "veth$i" master br0 up &&
    ip -n "$ns" link set lo up &&
    ip -n "$ns" addr add "$NET.$((i / 250)).$((i % 250 + 2))/16" dev eth0 &&
    ip -n "$ns" link set eth0 up &&
    ip -n "$ns" route add default via "$NET.0.1" || fail "namespace $ns setup failed"
  # Static ARP entries both ways. The kernel's neighbour table is shared by all network namespaces of
  # the node and holds gc_thresh3 (default 1024) learned entries: 2 per device, so a node with ~500
  # devices overflowed ("neighbor table overflow!") and new namespaces dropped all their packets.
  # Permanent entries do not count against that limit.
  addr="$NET.$((i / 250)).$((i % 250 + 2))"
  mac=$(ip -n "$ns" -o link show eth0 | grep -oE 'link/ether [0-9a-f:]+' | cut -d' ' -f2)
  ip -n "$ns" neigh replace "$NET.0.1" lladdr $BR_MAC dev eth0 nud permanent &&
    ip neigh replace "$addr" lladdr "$mac" dev br0 nud permanent || fail "static ARP for $ns failed"
  mkdir -p "/data/$i"
  (
    while :; do
      ip netns exec "$ns" env DATA_DIR="/data/$i" RUN_DIR="/run/sim/$i" /usr/local/bin/sim-device
      log "device $i exited, restarting in 10 s"; sleep 10
    done
  ) &
  sleep "$SPAWN_DELAY"
  i=$((i + 1))
done
log "all $K devices started"
wait
