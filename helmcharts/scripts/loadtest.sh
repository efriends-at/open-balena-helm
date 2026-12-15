#!/usr/bin/env bash
# Load test for an openBalena install of these charts: N simulated devices (images/loadtest-device),
# each with its own OpenVPN tunnel, a hello-world page on its public device URL, and Supervisor-like
# API traffic. See README "Load test".
#
#   loadtest.sh prepare --target <dnsTld>            fleet "loadtest", fleet tag public-url=true, provisioning key
#   loadtest.sh up <N>  --target <dnsTld>            start containers until N devices run here (Docker); ramps up
#   loadtest.sh logs [<n>] --target <dnsTld>         follow the logs of n containers (default 20, 0 = all)
#   loadtest.sh status  --target <dnsTld>            containers here + devices online / on the VPN (API)
#   loadtest.sh check   --target <dnsTld>            GET every device's public URL, summary + latency
#   loadtest.sh down    --target <dnsTld>            remove the containers here and ALL devices of the fleet
#   loadtest.sh k8s <N> --target <dnsTld> [--namespace <ns>]   print a Secret + Deployment for N devices
#                                                    (50 devices per pod: a node allows ~110 pods)
#
# Options:
#   --org <handle>       organization (default: the only one besides balena_os)
#   --fleet <name>       fleet name (default loadtest)
#   --ca <file>          CA bundle for the target (private openBalena CA)
#   --rate <n>           containers started per second by `up` (default 2)
#   --image <ref>        device image (default: built locally from images/loadtest-device)
#   --namespace <ns>     namespace for `k8s` (default openbalena-loadtest)
#   --per-pod <k>        devices per container/pod, each in its own network namespace (privileged);
#                        default 1 for `up`, 50 for `k8s`
# Device behaviour (env, passed to the devices): POLL_INTERVAL (600), REPORT_INTERVAL (300),
# LOG_INTERVAL (60), LOG_LINES (5), START_JITTER (30). Lower them to compress hours of traffic.
#
# Login: helmcharts/scripts/login-openbalena.sh <dnsTld> [--ca <ca>] (TARGET_DATA_DIR overrides ~/.balena-<dnsTld>).
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }
info() { echo "==> $*" >&2; }

[ $# -ge 1 ] || { sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
CMD=$1; shift
N=""
case "$CMD" in
  up|k8s) [[ "${1:-}" =~ ^[0-9]+$ ]] || die "$CMD needs a device count"; N=$1; shift ;;
  logs) if [[ "${1:-}" =~ ^[0-9]+$ ]]; then N=$1; shift; else N=20; fi ;;
  prepare|status|check|down) ;;
  *) die "unknown command $CMD" ;;
esac

TLD="" ORG="" FLEET=loadtest CA="" RATE=2 IMAGE="" NS=openbalena-loadtest PER_POD=""
while [ $# -gt 0 ]; do
  case "$1" in
    --target) TLD=$2; shift 2 ;;
    --org) ORG=$2; shift 2 ;;
    --fleet) FLEET=$2; shift 2 ;;
    --ca) CA=$2; shift 2 ;;
    --rate) RATE=$2; shift 2 ;;
    --image) IMAGE=$2; shift 2 ;;
    --namespace) NS=$2; shift 2 ;;
    --per-pod) PER_POD=$2; shift 2 ;;
    *) die "unknown option $1" ;;
  esac
done
[ -n "$TLD" ] || die "--target <dnsTld> is required"
if [ -z "$PER_POD" ]; then
  PER_POD=1
  [ "$CMD" = k8s ] && PER_POD=$(( ${N:-1} < 50 ? ${N:-1} : 50 ))
fi
[[ "$PER_POD" =~ ^[0-9]+$ ]] && [ "$PER_POD" -ge 1 ] || die "--per-pod must be a positive number"
PODS=$(( (${N:-0} + PER_POD - 1) / PER_POD ))
# resources for PER_POD devices (~4 MiB each measured)
MEM_REQ=$((5 * PER_POD + 16))Mi MEM_LIM=$((8 * PER_POD + 64))Mi
CPU_REQ=$((2 * PER_POD > 10 ? 2 * PER_POD : 10))m CPU_LIM=$((20 * PER_POD > 200 ? 20 * PER_POD : 200))m
for t in curl jq; do command -v $t >/dev/null || die "$t is required"; done

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
TARGET_DATA_DIR=${TARGET_DATA_DIR:-$HOME/.balena-$TLD}
STATE=$TARGET_DATA_DIR/loadtest-$FLEET.json   # fleet id + provisioning key (secret)
API=https://api.$TLD
LABEL=openbalena-loadtest=$TLD
PREFIX=obsim-$(printf '%s' "$TLD/$FLEET" | cksum | cut -c1-6)

[ -s "$TARGET_DATA_DIR/token" ] || die "not logged in. Run: $HERE/login-openbalena.sh $TLD${CA:+ --ca $CA}"
TOKEN=$(cat "$TARGET_DATA_DIR/token")
CURL_CA=()
if [ -n "$CA" ]; then
  [ -f "$CA" ] || die "CA file $CA not found"
  BUNDLE=$(mktemp); trap 'rm -f "$BUNDLE"' EXIT
  { for f in /etc/ssl/cert.pem /etc/ssl/certs/ca-certificates.crt; do [ -f $f ] && cat $f; done; cat "$CA"; } >"$BUNDLE"
  CURL_CA=(--cacert "$BUNDLE")
fi

enc() { printf '%s' "$1" | sed -e 's/ /%20/g' -e "s/'/%27/g"; }
q() { printf "'%s'" "${1//\'/\'\'}"; }
req() { # <METHOD> <path> [json] -> body; dies on HTTP >= 400
  local out code
  out=$(curl -sS -m 120 "${CURL_CA[@]+"${CURL_CA[@]}"}" -X "$1" -H "Authorization: Bearer $TOKEN" \
    ${3:+-H 'Content-Type: application/json' --data "$3"} -w $'\n%{http_code}' "$API/$(enc "$2")") || die "$1 $2 failed"
  code=${out##*$'\n'}; out=${out%$'\n'*}
  [ "$code" -lt 400 ] || die "$1 $2 -> HTTP $code: $out"
  printf '%s' "$out"
}
get() { req GET "v7/$1" | jq -c '.d'; }

state() { [ -s "$STATE" ] || die "run: $0 prepare --target $TLD${CA:+ --ca $CA}"; jq -r ".$1" "$STATE"; }

# ---------------------------------------------------------------- prepare
prepare() {
  if [ -z "$ORG" ]; then
    ORG=$(get "organization?\$select=handle&\$filter=handle ne 'balena_os'" | jq -r 'if length == 1 then .[0].handle else empty end')
    [ -n "$ORG" ] || die "several organizations: pass --org"
  fi
  local org dt app key
  org=$(get "organization?\$select=id&\$filter=handle eq $(q "$ORG")" | jq -r '.[0].id // empty')
  [ -n "$org" ] || die "organization $ORG not found"
  app=$(get "application?\$select=id&\$filter=app_name eq $(q "$FLEET") and organization eq $org" | jq -r '.[0].id // empty')
  if [ -z "$app" ]; then
    dt=$(get "device_type?\$select=id&\$filter=slug eq 'generic-amd64'" | jq -r '.[0].id // empty')
    [ -n "$dt" ] || die "device type generic-amd64 not offered (contractAllowlist?)"
    app=$(req POST v7/application "$(jq -nc --arg n "$FLEET" --argjson o "$org" --argjson d "$dt" '{app_name: $n, organization: $o, is_for__device_type: $d}')" | jq -r .id)
    info "fleet $ORG/$FLEET created (id $app)"
  else
    info "fleet $ORG/$FLEET exists (id $app)"
  fi
  if [ "$(get "application_tag?\$select=id&\$filter=application eq $app and tag_key eq 'public-url'" | jq length)" = 0 ]; then
    req POST v7/application_tag "$(jq -nc --argjson a "$app" '{application: $a, tag_key: "public-url", value: "true"}')" >/dev/null
    info "fleet tag public-url=true"
  fi
  if [ -s "$STATE" ] && [ "$(jq -r .fleetId "$STATE")" = "$app" ]; then
    info "provisioning key: $STATE (kept)"
  else
    key=$(req POST "api-key/application/$app/provisioning" '{"name":"loadtest"}' | jq -r .)
    mkdir -p "$TARGET_DATA_DIR"
    (umask 077; jq -n --argjson f "$app" --arg k "$key" --arg o "$ORG" '{fleetId: $f, provisioningKey: $k, org: $o}' >"$STATE")
    info "provisioning key created: $STATE"
  fi
}

# ---------------------------------------------------------------- docker (this machine)
image() {
  if [ -n "$IMAGE" ]; then echo "$IMAGE"; return; fi
  local v; v=$(cat "$REPO/images/loadtest-device/VERSION")
  docker build -q -t "open-balena-loadtest-device:$v" "$REPO/images/loadtest-device" >/dev/null
  echo "open-balena-loadtest-device:$v"
}

device_env() { # KEY=VALUE lines for the devices
  local ca_b64=""
  [ -n "$CA" ] && ca_b64=$(base64 <"$CA" | tr -d '\n')
  printf '%s\n' "API=$API" "FLEET_ID=$(state fleetId)" "PROVISIONING_KEY=$(state provisioningKey)" "CA_B64=$ca_b64"
  for v in POLL_INTERVAL REPORT_INTERVAL LOG_INTERVAL LOG_LINES START_JITTER DEVICE_TYPE SUPERVISOR_VERSION OS_VERSION OS_VARIANT; do
    [ -n "${!v:-}" ] && echo "$v=${!v}"
  done
  return 0
}

containers() { docker ps -a --filter "label=$LABEL" --format '{{.Names}}' | sort; }

up() {
  command -v docker >/dev/null || die "docker is required"
  local img envf have i name started=0
  img=$(image)
  envf=$(mktemp); device_env >"$envf"; chmod 600 "$envf"
  have=$(containers | wc -l | tr -d ' ')
  info "image $img; $have containers exist, target $N devices = $PODS containers x $PER_POD, $RATE/s"
  local -a net=(--cap-add NET_ADMIN --device /dev/net/tun)
  if [ "$PER_POD" -gt 1 ]; then
    net=(--privileged)
    echo "DEVICES_PER_POD=$PER_POD" >>"$envf"
  fi
  for ((i = 1; i <= PODS; i++)); do
    name=$(printf '%s-%05d' "$PREFIX" "$i")
    if docker inspect "$name" >/dev/null 2>&1; then
      [ "$(docker inspect -f '{{.State.Running}}' "$name")" = true ] || docker start "$name" >/dev/null
      continue
    fi
    docker run -d --name "$name" --label "$LABEL" --env-file "$envf" \
      "${net[@]}" -v "$name:/data" \
      --memory "${MEM_LIM%Mi}m" --restart unless-stopped --log-opt max-size=1m --log-opt max-file=2 \
      "$img" >/dev/null
    started=$((started + 1))
    [ $((started % RATE)) = 0 ] && sleep 1
    [ $((started % 50)) = 0 ] && info "$started started"
  done
  rm -f "$envf"
  info "$started started, $(containers | wc -l | tr -d ' ') containers. Logs: $0 logs --target $TLD"
}

logs() {
  local names
  names=$(containers)
  [ -n "$names" ] || die "no containers"
  [ "$N" -gt 0 ] && names=$(head -n "$N" <<<"$names")
  info "following $(wc -l <<<"$names" | tr -d ' ') containers (Ctrl-C to stop)"
  trap 'kill $(jobs -p) 2>/dev/null; exit 0' INT TERM
  for c in $names; do docker logs -f --tail 20 "$c" 2>&1 & done
  wait
}

status() {
  if command -v docker >/dev/null; then
    info "containers here: $(docker ps --filter "label=$LABEL" -q | wc -l | tr -d ' ') running, $(containers | wc -l | tr -d ' ') total"
  fi
  local fid; fid=$(state fleetId)
  get "device?\$select=api_heartbeat_state,is_connected_to_vpn&\$filter=belongs_to__application eq $fid&\$expand=is_managed_by__service_instance(\$select=ip_address)" \
    | jq -r '"devices in the fleet: \(length), heartbeat online \(map(select(.api_heartbeat_state == "online")) | length), on the VPN \(map(select(.is_connected_to_vpn)) | length)",
             (map(select(.is_connected_to_vpn)) | group_by(.is_managed_by__service_instance[0].ip_address)[]
              | "  vpn pod \(.[0].is_managed_by__service_instance[0].ip_address // "?"): \(length) devices")' >&2
}

check() {
  local fid out
  fid=$(state fleetId)
  out=$(mktemp)
  get "device?\$select=uuid&\$filter=belongs_to__application eq $fid and is_connected_to_vpn" | jq -r '.[].uuid' \
    | xargs -P 20 -I{} curl -s -o /dev/null -m 30 -w '%{http_code} %{time_total} {}\n' "https://devices.$TLD/{}/" >"$out" || true
  [ -s "$out" ] || { rm -f "$out"; die "no device on the VPN"; }
  sort -k2 -n "$out" | awk '
    { n++; c[$1]++; t[n] = $2 } $1 != 200 { bad[++b] = $0 }
    END {
      printf "public URLs: %d checked", n; for (k in c) printf ", HTTP %s: %d", k, c[k]; printf "\n"
      printf "latency s: p50 %.2f  p90 %.2f  p99 %.2f  max %.2f\n", t[int(n*.5)+(n*.5>int(n*.5))], t[int(n*.9)+(n*.9>int(n*.9))], t[int(n*.99)+(n*.99>int(n*.99))], t[n]
      for (i = 1; i <= b && i <= 10; i++) print "  failed: " bad[i]
    }' >&2
  rm -f "$out"
}

down() {
  local names fid n
  if command -v docker >/dev/null; then
    names=$(containers)
    if [ -n "$names" ]; then
      info "removing $(wc -l <<<"$names" | tr -d ' ') containers"
      # shellcheck disable=SC2086
      docker rm -f $names >/dev/null
      # shellcheck disable=SC2086
      docker volume rm $names >/dev/null 2>&1 || true
    fi
  fi
  fid=$(state fleetId)
  n=$(get "device?\$select=id&\$filter=belongs_to__application eq $fid" | jq length)
  if [ "$n" -gt 0 ]; then
    req DELETE "v7/device?\$filter=belongs_to__application eq $fid" >/dev/null
    info "deleted $n devices of fleet $(state org)/$FLEET (fleet and provisioning key kept)"
  fi
}

# IPv4 address of a host name, resolved here once (see k8s: hostAliases)
resolve4() {
  local ip
  ip=$(dig +short "$1" A 2>/dev/null | grep -E '^[0-9]+(\.[0-9]+){3}$' | tail -1)
  [ -n "$ip" ] || ip=$(getent ahostsv4 "$1" 2>/dev/null | awk '{print $1; exit}')
  [ -n "$ip" ] || die "cannot resolve $1"
  echo "$ip"
}

k8s() {
  local v img; v=$(cat "$REPO/images/loadtest-device/VERSION")
  img=${IMAGE:-ghcr.io/efriends-at/open-balena-loadtest-device:$v}
  # The devices resolve api./vpn. through /etc/hosts, not the cluster DNS: PER_POD devices per pod, each
  # in its own network namespace behind NAT, with musl's parallel A/AAAA lookups and ndots:5 search
  # expansion overran a single CoreDNS ("Could not resolve host", openvpn "Could not determine IPv4/IPv6
  # protocol") - a failure of the load generator, not of openBalena. Real devices use their own resolver.
  # host names the devices use: the API and the OpenVPN remote(s) of the OS config (e.g. cloudlink.<tld>)
  local hosts h aliases="" ip
  hosts=$(printf '%s\n' "api.$TLD" "vpn.$TLD"
    curl -fsS -m 20 ${CA:+--cacert "$CA"} "$API/os/v1/config" 2>/dev/null |
      jq -r '.services.openvpn.config // ""' | awk '$1 == "remote" {print $2}')
  for h in $(echo "$hosts" | sort -u); do ip=$(resolve4 "$h"); aliases+="$ip $h"$'\n'; done
  # one hostAliases entry per address
  aliases=$(echo -n "$aliases" | awk '{h[$1] = h[$1] (h[$1] ? ", " : "") "\"" $2 "\""} END {for (i in h) printf "        - {ip: \"%s\", hostnames: [%s]}\n", i, h[i]}')
  cat <<EOF
# $N simulated devices for $TLD ($PODS pods x $PER_POD). Apply to a cluster that is NOT the one running openBalena:
#   $0 k8s $N --target $TLD ... | kubectl --context <ctx> apply -f -
# Scale: kubectl -n $NS scale deploy/sim-device --replicas=<pods> ($PER_POD devices each). A pod that is
# recreated registers new devices; '$0 down' deletes all devices of the fleet.
apiVersion: v1
kind: Namespace
metadata: {name: $NS}
---
apiVersion: v1
kind: Secret
metadata: {name: sim-device, namespace: $NS}
stringData:
$(device_env | while IFS='=' read -r k val; do printf '  %s: %s\n' "$k" "$(jq -Rn --arg v "$val" '$v')"; done)
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: sim-device, namespace: $NS}
spec:
  replicas: $PODS
  selector: {matchLabels: {app: sim-device}}
  template:
    metadata: {labels: {app: sim-device}}
    spec:
      enableServiceLinks: false
      hostAliases:
$aliases
      dnsConfig: {options: [{name: ndots, value: "1"}]}
      containers:
        - name: device
          image: $img
          envFrom: [{secretRef: {name: sim-device}}]
          env: [{name: DEVICES_PER_POD, value: "$PER_POD"}]
          securityContext: {privileged: true}   # /dev/net/tun, NET_ADMIN, network namespaces
          resources: {requests: {cpu: $CPU_REQ, memory: $MEM_REQ}, limits: {cpu: $CPU_LIM, memory: $MEM_LIM}}
          volumeMounts: [{name: data, mountPath: /data}]
      volumes: [{name: data, emptyDir: {}}]
EOF
}

case "$CMD" in
  prepare) prepare ;;
  up) up ;;
  logs) logs ;;
  status) status ;;
  check) check ;;
  down) down ;;
  k8s) k8s ;;
esac
