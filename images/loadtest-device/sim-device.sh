#!/bin/sh
# Simulated balena device. Every line it logs starts with the short UUID, so the output of many
# devices can be read side by side.
#
# Environment:
#   API                https://api.<dnsTld>                       (required)
#   PROVISIONING_KEY   fleet provisioning key                      (required)
#   FLEET_ID           fleet (application) id                      (required)
#   DEVICE_TYPE        default generic-amd64
#   CA_B64             base64 PEM the API certificate chains to (private CA); empty = system CAs
#   POLL_INTERVAL      seconds between target state polls          (default 600, Supervisor: 600-900)
#   REPORT_INTERVAL    seconds between state reports               (default 300)
#   LOG_INTERVAL       seconds between log batches                 (default 60, 0 = no logs)
#   LOG_LINES          lines per log batch                         (default 5)
#   START_JITTER       random delay before the first request, s    (default 30)
#   SUPERVISOR_VERSION reported Supervisor version                 (default 17.0.0)
#   OS_VERSION         reported host OS                            (default "balenaOS 9.1.2"; the api refuses a
#                      Supervisor version without an OS version)
#   OS_VARIANT         default prod
# State ($DATA_DIR, default /data): uuid + device API key, so a restarted container is the same device.
set -u

API=${API:?API is required}
PROVISIONING_KEY=${PROVISIONING_KEY:?PROVISIONING_KEY is required}
FLEET_ID=${FLEET_ID:?FLEET_ID is required}
DEVICE_TYPE=${DEVICE_TYPE:-generic-amd64}
POLL_INTERVAL=${POLL_INTERVAL:-600}
REPORT_INTERVAL=${REPORT_INTERVAL:-300}
LOG_INTERVAL=${LOG_INTERVAL:-60}
LOG_LINES=${LOG_LINES:-5}
START_JITTER=${START_JITTER:-30}
SUPERVISOR_VERSION=${SUPERVISOR_VERSION:-17.0.0}
OS_VERSION=${OS_VERSION:-balenaOS 9.1.2}
OS_VARIANT=${OS_VARIANT:-prod}
# DATA_DIR / RUN_DIR: set per device when one container runs several (sim-entry, DEVICES_PER_POD)
D=${DATA_DIR:-/data}
R=${RUN_DIR:-/run/sim}
mkdir -p "$D" "$R/www"

hex() { head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; }
rnd() { echo $(( $(hex 2 | sed 's/^/0x/') % ($1 + 1) )); } # 0..$1
[ -s $D/uuid ] || hex 16 >$D/uuid
[ -s $D/key ] || hex 16 >$D/key
UUID=$(cat $D/uuid) KEY=$(cat $D/key) SHORT=$(cut -c1-7 $D/uuid)

log() { echo "$(date -u +%FT%TZ) [$SHORT] $*"; }

CURL_CA=""
if [ -n "${CA_B64:-}" ]; then
  echo "$CA_B64" | base64 -d >$R/ca.pem
  cat /etc/ssl/certs/ca-certificates.crt $R/ca.pem >$R/ca-all.pem
  CURL_CA="--cacert $R/ca-all.pem"
fi

# api <METHOD> <path> [json] [etag] [bearer]: response body in $R/body; sets CODE, SECS, ERR
api() {
  local r
  # shellcheck disable=SC2086
  r=$(curl -sS -m 30 $CURL_CA -X "$1" -H "Authorization: Bearer ${5:-$KEY}" \
    ${3:+-H 'Content-Type: application/json' --data "$3"} ${4:+-H "If-None-Match: $4"} \
    -D $R/headers -o $R/body -w '%{http_code} %{time_total}' "$API$2" 2>$R/curl.err) \
    || r="000 0"
  CODE=${r%% *} SECS=${r#* } ERR=$(tr '\n' ' ' <$R/curl.err | head -c 200)
  : >$R/curl.err
}
body_head() { head -c 200 $R/body 2>/dev/null; }

log "device $UUID (fleet $FLEET_ID, $DEVICE_TYPE)"
sleep "$(rnd "$START_JITTER")"

# ---------------------------------------------------------------- register (provisioning key)
if [ ! -f $D/registered ]; then
  while :; do
    body=$(jq -nc --argjson a "$FLEET_ID" --arg t "$DEVICE_TYPE" --arg u "$UUID" --arg k "$KEY" --arg s "$SUPERVISOR_VERSION" \
      --arg o "$OS_VERSION" '{application: $a, device_type: $t, uuid: $u, api_key: $k, supervisor_version: $s, os_version: $o}')
    api POST /device/register "$body" "" "$PROVISIONING_KEY"
    case $CODE in
      201) log "registered (${SECS}s)"; touch $D/registered; break ;;
      409) log "already registered"; touch $D/registered; break ;;
      *) log "register failed: HTTP $CODE $(body_head) $ERR"; sleep $((30 + $(rnd 30))) ;;
    esac
  done
fi

# ---------------------------------------------------------------- hello world (public device URL)
cat >$R/www/index.html <<EOF
<!doctype html><title>openBalena load test</title>
<h1>Hello world</h1>
<p>Simulated device <code>$UUID</code>, up since $(date -u +%FT%TZ).</p>
EOF
# -f foreground, -v logs each request (seen through the VPN tunnel)
httpd -f -v -p 80 -h $R/www 2>&1 | while IFS= read -r l; do log "http: $l"; done &

# ---------------------------------------------------------------- OpenVPN (config from /os/v1/config, like os-config)
vpn_config() {
  while :; do
    api GET /os/v1/config/
    [ "$CODE" = 200 ] && break
    log "os config: HTTP $CODE $ERR"; sleep 30
  done
  jq -r .services.openvpn.ca $R/body >$R/vpn-ca.crt
  printf '%s\n%s\n' "$UUID" "$KEY" >$R/vpn-auth
  chmod 600 $R/vpn-auth
  # paths of this container; no up/down scripts, no user switch
  jq -r .services.openvpn.config $R/body | sed \
    -e "s|^ca .*|ca $R/vpn-ca.crt|" \
    -e "s|^auth-user-pass .*|auth-user-pass $R/vpn-auth|" \
    -E -e '/^(up|down|up-restart|user|group|script-security)( |$)/d' \
    >$R/openvpn.conf
  log "vpn: $(grep '^remote ' $R/openvpn.conf)"
}
vpn_config
(
  while :; do
    openvpn --config $R/openvpn.conf --allow-compression asym 2>&1 | while IFS= read -r l; do
      case $l in
        # the pushed "route <gateway>" duplicates the p2p peer route (same on balenaOS): harmless
        *"route add command failed"*) ;;
        *"Initialization Sequence Completed"*) log "vpn: connected $(ip -4 -o addr show dev resin-vpn 2>/dev/null | awk '{print $4}')" ;;
        *AUTH_FAILED*|*"Connection reset"*|*"SIGTERM"*|*"SIGUSR1"*|*"Inactivity timeout"*|*ERROR*|*"Exiting"*) log "vpn: ${l#* * }" ;;
      esac
    done
    log "vpn: openvpn exited, reconnecting in 10 s"; sleep 10
  done
) &

# ---------------------------------------------------------------- Supervisor-like loop
now() { date +%s; }
ip_address() { ip -4 -o addr show dev eth0 2>/dev/null | awk '{sub("/.*","",$4); print $4}'; }
mac() { cat /sys/class/net/eth0/address 2>/dev/null || echo 02:00:00:00:00:00; }

report() {
  body=$(jq -nc --arg u "$UUID" --arg s "$SUPERVISOR_VERSION" --arg os "$OS_VERSION" --arg ov "$OS_VARIANT" --arg ip "$(ip_address)" --arg mac "$(mac)" \
    --argjson cpu "$(rnd 40)" --argjson mem "$((200 + $(rnd 100)))" \
    '{($u): {status: "Idle", supervisor_version: $s, os_version: $os, os_variant: $ov, ip_address: $ip, mac_address: $mac, api_port: 48484,
             cpu_usage: $cpu, memory_usage: $mem, memory_total: 1024, is_online: true}}')
  api PATCH /device/v3/state "$body"
  log "report: HTTP $CODE (${SECS}s)${ERR:+ $ERR}$([ "$CODE" = 200 ] || echo " $(body_head)")"
}

poll() {
  api GET "/device/v3/$UUID/state" "" "$ETAG"
  case $CODE in
    200) ETAG=$(grep -i '^etag:' $R/headers | cut -d' ' -f2 | tr -d '\r'); log "state: 200 (${SECS}s)" ;;
    304) log "state: 304 (${SECS}s)" ;;
    *) log "state: HTTP $CODE (${SECS}s) $(body_head)${ERR:+ $ERR}" ;;
  esac
}

send_logs() {
  ts=$(now)000
  body=$(i=0; while [ $i -lt "$LOG_LINES" ]; do
      jq -nc --argjson t "$((ts + i))" --arg m "load test log line $i, $(hex 8)" '{timestamp: $t, message: $m, isSystem: true}'
      i=$((i + 1)); done | jq -sc .)
  api POST "/device/v2/$UUID/logs" "$body"
  case $CODE in 2??) ;; *) log "logs: HTTP $CODE (${SECS}s) $(body_head)${ERR:+ $ERR}" ;; esac
}

ETAG=""
poll
report
next_poll=$(( $(now) + POLL_INTERVAL - $(rnd $((POLL_INTERVAL / 10))) ))
next_report=$(( $(now) + REPORT_INTERVAL - $(rnd $((REPORT_INTERVAL / 10))) ))
next_logs=$(( $(now) + $(rnd "${LOG_INTERVAL:-60}") ))
while :; do
  t=$(now)
  if [ "$t" -ge "$next_poll" ]; then poll; next_poll=$((t + POLL_INTERVAL)); fi
  if [ "$t" -ge "$next_report" ]; then report; next_report=$((t + REPORT_INTERVAL)); fi
  if [ "$LOG_INTERVAL" -gt 0 ] && [ "$t" -ge "$next_logs" ]; then send_logs; next_logs=$((t + LOG_INTERVAL)); fi
  sleep 1
done
