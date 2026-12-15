#!/usr/bin/env bash
# Move one device from balenaCloud to an openBalena install of these charts, without reflashing and
# keeping its UUID. Automates README "Migrating devices from balenaCloud".
#
#   migrate-device.sh plan    <uuid> --target <dnsTld> [--org <handle>] [--fleet <name>]
#   migrate-device.sh prepare <uuid> --target <dnsTld> ...   # openBalena side only, idempotent
#   migrate-device.sh run     <uuid> --target <dnsTld> ...   # prepare + device backup/join/restore + wait
#   migrate-device.sh status  <uuid> --target <dnsTld>
#
# Options:
#   --org <handle>     target organization (default: the only one besides balena_os)
#   --fleet <name>     target fleet name (default: the balenaCloud fleet's name)
#   --ca <file>        CA bundle for the target (private openBalena CA); system CAs are added
#   --ssh-key <file>   public key added to os.sshKeys on the device (LAN fallback access)
#   --overwrite        overwrite variables/tags that already exist on the target with another value
#   --no-release-copy  do not copy the device's release; the device gets the target fleet's release
#   --yes              do not ask before touching the device (run)
#
# Logins (separate CLI data directories, so both stay logged in):
#   helmcharts/scripts/login-cloud.sh
#   helmcharts/scripts/login-openbalena.sh <dnsTld> [--ca <ca>]
# Override with CLOUD_DATA_DIR / TARGET_DATA_DIR. CLOUD_API defaults to https://api.balena-cloud.com.
#
# Once the device is online on openBalena, `run` sets the device tag MIGRATION_TAG (default
# migrated-to-openbalena) on balenaCloud to "<UTC time> <dnsTld>".
#
# Release: `prepare` copies the release the device runs on balenaCloud into the target fleet if it is
# not there yet (same commit; images copied byte for byte with crane, so the manifest digests and image
# IDs stay the same). The device already has those images: balenaEngine finds them by image ID and
# downloads nothing, the Supervisor only recreates the containers. The copy never moves the fleet: if the
# fleet already has a release, its target stays. If the device's release is not the fleet's target, the
# device is pinned to its release on the target (unpin later: balena device track-fleet <uuid>).
# Needs crane (brew install crane) and a target registry whose certificate this machine trusts.
# With --no-release-copy the device gets the fleet's release instead (downloads it); `prepare` then stops
# and prints the `balena deploy` command if the fleet has none.
#
# On the device, `run` (through balenaCloud's SSH):
#   1. stops the app, copies config.json and every volume of the app to /mnt/data/ob-migration, restarts it
#   2. writes the new config (os section and SSH keys of the old one kept, logsEndpoint set)
#   3. starts a transient systemd unit that: os-config join -> waits for the CA store and the target API
#      (rolls back to the balenaCloud config if the API stays unreachable for 10 min) -> update-balena-supervisor
#      -> restarts balenaEngine (reload CAs) -> waits for the new fleet's volumes -> restores the backup
#      -> waits until the old fleet's containers are gone -> forgets balenaCloud's registry (image names and the
#      Supervisor's image rows; layers stay) -> reboots the device
#   Progress on the device: /mnt/data/ob-migration/{status,post-join.log}
#
# Why the reboot: the Supervisor's first state report on openBalena still lists the balenaCloud app,
# which openBalena does not know, so the API rejects it (401). The Supervisor then only reports changes,
# and the device info of that first report (OS version, Supervisor API port and secret) never arrives:
# the dashboard shows no OS version and Reboot/Restart fail with 502. A Supervisor restart once the
# balenaCloud app is gone sends the full report again; the reboot also starts everything on the new config.
# Why the image cleanup: apps with the same uuid and release on both sides (the Supervisor's own app,
# core-next/service-relay from Supervisor 20 on) keep running and were reported under the balenaCloud image
# names; openBalena rejected every report (401) until the names were gone.
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }
info() { echo "==> $*" >&2; }
note() { echo "    $*" >&2; }

[ $# -ge 2 ] || { sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
CMD=$1 UUID=$2; shift 2
case "$CMD" in plan|prepare|run|status|render) ;; *) die "unknown command $CMD" ;; esac
[[ "$UUID" =~ ^[0-9a-f]{32}$|^[0-9a-f]{62}$ ]] || die "pass the full device UUID (32 or 62 hex characters)"

TLD="" ORG="" FLEET="" CA="" SSH_KEY="" OVERWRITE=0 YES=0 COPY_RELEASE=1
while [ $# -gt 0 ]; do
  case "$1" in
    --target) TLD=$2; shift 2 ;;
    --org) ORG=$2; shift 2 ;;
    --fleet) FLEET=$2; shift 2 ;;
    --ca) CA=$2; shift 2 ;;
    --ssh-key) SSH_KEY=$2; shift 2 ;;
    --overwrite) OVERWRITE=1; shift ;;
    --no-release-copy) COPY_RELEASE=0; shift ;;
    --yes) YES=1; shift ;;
    *) die "unknown option $1" ;;
  esac
done
[ -n "$TLD" ] || die "--target <dnsTld> is required"
[ -z "$SSH_KEY" ] || [ -f "$SSH_KEY" ] || die "SSH key $SSH_KEY not found"
for t in curl jq balena base64; do command -v $t >/dev/null || die "$t is required"; done

CLOUD_API=${CLOUD_API:-https://api.balena-cloud.com}
MIGRATION_TAG=${MIGRATION_TAG:-migrated-to-openbalena}
CLOUD_DATA_DIR=${CLOUD_DATA_DIR:-$HOME/.balena-cloud}
TARGET_DATA_DIR=${TARGET_DATA_DIR:-$HOME/.balena-$TLD}
T_API=https://api.$TLD
T_UI=https://admin.$TLD

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ob-migrate.XXXXXX")
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT

CA_BUNDLE=""
if [ -n "$CA" ]; then
  [ -f "$CA" ] || die "CA file $CA not found"
  CA_BUNDLE=$WORK/ca.pem
  { for f in /etc/ssl/cert.pem /etc/ssl/certs/ca-certificates.crt; do [ -f $f ] && cat $f; done; cat "$CA"; } >"$CA_BUNDLE"
fi

token() { # <data dir> <login hint>
  [ -s "$1/token" ] || die "not logged in ($1). Run: $2"
  cat "$1/token"
}
CLOUD_TOKEN=$(token "$CLOUD_DATA_DIR" "$(dirname "$0")/login-cloud.sh")
T_TOKEN=$(token "$TARGET_DATA_DIR" "$(dirname "$0")/login-openbalena.sh $TLD${CA:+ --ca $CA}")

# balena CLI against the target, with its own login
tbalena() {
  env BALENARC_DATA_DIRECTORY="$TARGET_DATA_DIR" BALENARC_BALENA_URL="$TLD" ${CA:+"NODE_EXTRA_CA_CERTS=$CA"} balena "$@"
}
cbalena() { env -u NODE_EXTRA_CA_CERTS BALENARC_DATA_DIRECTORY="$CLOUD_DATA_DIR" BALENARC_BALENA_URL=balena-cloud.com balena "$@"; }

# pine rejects fully encoded query strings: encode only what breaks the URL
enc() { printf '%s' "$1" | sed -e 's/%/%25/g' -e 's/ /%20/g' -e "s/'/%27/g" -e 's/#/%23/g' -e 's/+/%2B/g'; }
q() { printf "'%s'" "${1//\'/\'\'}"; } # OData string literal

# req <cloud|target|ui> <METHOD> <path> [json body] -> body on stdout, dies on HTTP >= 400
req() {
  local side=$1 method=$2 path=$3 body=${4:-} base tok out code
  local -a extra=()
  case $side in
    cloud) base=$CLOUD_API/v7; tok=$CLOUD_TOKEN ;;
    target) base=$T_API/v7; tok=$T_TOKEN ;;
    ui) base=$T_UI; tok=$T_TOKEN ;;
  esac
  [ "$side" != cloud ] && [ -n "$CA_BUNDLE" ] && extra+=(--cacert "$CA_BUNDLE")
  [ -n "$body" ] && extra+=(-H 'Content-Type: application/json' --data "$body")
  out=$(curl -sS -m 60 -X "$method" -H "Authorization: Bearer $tok" ${extra[@]+"${extra[@]}"} \
    -w $'\n%{http_code}' "$base/$(enc "$path")") || die "$method $side $path failed"
  code=${out##*$'\n'}
  out=${out%$'\n'*}
  [ "$code" -lt 400 ] || die "$method $side $path -> HTTP $code: $out"
  printf '%s' "$out"
}
get() { req "$1" GET "$2" | jq -c '.d'; }

# ---------------------------------------------------------------- read balenaCloud
read_cloud() {
  info "balenaCloud: device $UUID"
  C_DEV=$(get cloud "device?\$filter=uuid eq $(q "$UUID")&\$select=id,uuid,device_name,os_version,os_variant,supervisor_version,api_heartbeat_state,is_online&\$expand=belongs_to__application(\$select=id,app_name,slug),is_of__device_type(\$select=slug),is_running__release(\$select=id,commit),is_pinned_on__release(\$select=commit)" | jq -c '.[0] // empty')
  [ -n "$C_DEV" ] || die "device $UUID not found on balenaCloud (or no access)"
  C_DEV_ID=$(jq -r .id <<<"$C_DEV")
  C_APP_ID=$(jq -r '.belongs_to__application[0].id' <<<"$C_DEV")
  C_APP_NAME=$(jq -r '.belongs_to__application[0].app_name' <<<"$C_DEV")
  DT=$(jq -r '.is_of__device_type[0].slug' <<<"$C_DEV")
  OS_VERSION=$(jq -r '.os_version // ""' <<<"$C_DEV" | sed 's/^balenaOS //')
  SUP_VERSION=$(jq -r '.supervisor_version // ""' <<<"$C_DEV")
  DEV_NAME=$(jq -r .device_name <<<"$C_DEV")
  C_RUN_REL_ID=$(jq -r '.is_running__release[0].id // empty' <<<"$C_DEV")
  C_RUN_COMMIT=$(jq -r '.is_running__release[0].commit // empty' <<<"$C_DEV")
  [ -n "$OS_VERSION" ] && [ -n "$SUP_VERSION" ] || die "device reports no OS/Supervisor version (never online?)"
  FLEET=${FLEET:-$C_APP_NAME}

  local id=$C_APP_ID did=$C_DEV_ID
  C_APP_ENV=$(get cloud "application_environment_variable?\$filter=application eq $id&\$select=name,value" | jq -c 'map({key:.name,value})')
  C_APP_CFG=$(get cloud "application_config_variable?\$filter=application eq $id&\$select=name,value" | jq -c 'map({key:.name,value})')
  C_APP_TAG=$(get cloud "application_tag?\$filter=application eq $id&\$select=tag_key,value" | jq -c 'map({key:.tag_key,value})')
  C_SVC_ENV=$(get cloud "service_environment_variable?\$filter=service/any(s:s/application eq $id)&\$select=name,value&\$expand=service(\$select=service_name)" | jq -c 'map({service:.service[0].service_name,key:.name,value})')
  C_DEV_ENV=$(get cloud "device_environment_variable?\$filter=device eq $did&\$select=name,value" | jq -c 'map({key:.name,value})')
  C_DEV_CFG=$(get cloud "device_config_variable?\$filter=device eq $did&\$select=name,value" | jq -c 'map({key:.name,value})')
  C_DEV_TAG=$(get cloud "device_tag?\$filter=device eq $did&\$select=tag_key,value" | jq -c 'map({key:.tag_key,value})')
  C_DEV_SVC_ENV=$(get cloud "device_service_environment_variable?\$filter=service_install/any(si:si/device eq $did)&\$select=name,value&\$expand=service_install(\$select=id;\$expand=installs__service(\$select=service_name))" | jq -c 'map({service:.service_install[0].installs__service[0].service_name,key:.name,value})')
}

# ---------------------------------------------------------------- read openBalena
read_target() {
  info "openBalena ($TLD)"
  if [ -z "$ORG" ]; then
    ORG=$(get target "organization?\$select=handle&\$filter=handle ne 'balena_os'" | jq -r 'if length == 1 then .[0].handle else empty end')
    [ -n "$ORG" ] || die "several organizations on the target: pass --org"
  fi
  T_ORG_ID=$(get target "organization?\$select=id&\$filter=handle eq $(q "$ORG")" | jq -r '.[0].id // empty')
  [ -n "$T_ORG_ID" ] || die "organization $ORG not found on the target"
  T_DT_ID=$(get target "device_type?\$select=id&\$filter=slug eq $(q "$DT")" | jq -r '.[0].id // empty')
  [ -n "$T_DT_ID" ] || die "device type $DT not offered by the target (contractAllowlist?)"
  local app
  app=$(get target "application?\$select=id,app_name,slug&\$filter=app_name eq $(q "$FLEET") and organization eq $T_ORG_ID&\$expand=should_be_running__release(\$select=id,commit,status),is_for__device_type(\$select=slug)" | jq -c '.[0] // empty')
  T_APP_ID=$(jq -r '.id // empty' <<<"${app:-null}")
  T_APP_DT=$(jq -r '.is_for__device_type[0].slug // empty' <<<"${app:-null}")
  T_REL=$(jq -r '.should_be_running__release[0].commit // empty' <<<"${app:-null}")
  T_DEV=$(get target "device?\$filter=uuid eq $(q "$UUID")&\$select=id,api_heartbeat_state,os_version,supervisor_version&\$expand=belongs_to__application(\$select=id,slug),is_running__release(\$select=commit)" | jq -c '.[0] // empty')
  T_DEV_ID=$(jq -r '.id // empty' <<<"${T_DEV:-null}")
  # the device's balenaCloud release on the target (same commit)
  T_RUN_REL_ID=""
  if [ -n "$T_APP_ID" ] && [ -n "$C_RUN_COMMIT" ]; then
    T_RUN_REL_ID=$(get target "release?\$select=id&\$filter=belongs_to__application eq $T_APP_ID and commit eq $(q "$C_RUN_COMMIT") and status eq 'success'" | jq -r '.[0].id // empty')
  fi
}

release_plan() { # one line for summary
  if [ $COPY_RELEASE = 0 ] || [ -z "$C_RUN_COMMIT" ]; then
    echo "device gets the fleet's release${C_RUN_COMMIT:+ (no copy of ${C_RUN_COMMIT:0:7})}"
  elif [ -n "$T_RUN_REL_ID" ]; then
    echo "${C_RUN_COMMIT:0:7} exists$([ "$C_RUN_COMMIT" = "$T_REL" ] && echo ", fleet's target" || echo ", device will be PINNED to it")"
  else
    echo "${C_RUN_COMMIT:0:7} will be copied from balenaCloud$([ -z "$T_REL" ] || [ "$C_RUN_COMMIT" = "$T_REL" ] || echo ", device will be PINNED to it")"
  fi
}

summary() {
  cat >&2 <<EOF

  Device        $UUID ($DEV_NAME)
  balenaCloud   fleet $(jq -r '.belongs_to__application[0].slug' <<<"$C_DEV") (app id $C_APP_ID), $(jq -r .api_heartbeat_state <<<"$C_DEV")
                $DT, balenaOS $OS_VERSION ($(jq -r '.os_variant // "?"' <<<"$C_DEV")), Supervisor $SUP_VERSION
                release $(jq -r '.is_running__release[0].commit // "-"' <<<"$C_DEV")$(jq -r 'if .is_pinned_on__release[0] then " (device is PINNED)" else "" end' <<<"$C_DEV")
  To copy       fleet: $(jq length <<<"$C_APP_ENV") env, $(jq length <<<"$C_APP_CFG") config, $(jq length <<<"$C_SVC_ENV") service vars, $(jq length <<<"$C_APP_TAG") tags
                device: $(jq length <<<"$C_DEV_ENV") env, $(jq length <<<"$C_DEV_CFG") config, $(jq length <<<"$C_DEV_SVC_ENV") service vars, $(jq length <<<"$C_DEV_TAG") tags
  openBalena    fleet $ORG/$FLEET: $([ -n "$T_APP_ID" ] && echo "exists (id $T_APP_ID, $T_APP_DT)" || echo "will be created")
                fleet release: ${T_REL:-none}
                device release: $(release_plan)
                device: $([ -n "$T_DEV_ID" ] && echo "registered (id $T_DEV_ID, $(jq -r '.belongs_to__application[0].slug + ", " + .api_heartbeat_state' <<<"$T_DEV"))" || echo "will be registered")

EOF
}

# ---------------------------------------------------------------- write helpers
# upsert <resource> <parent field> <parent id> <key field> <items [{key,value}]>
upsert() {
  local res=$1 pf=$2 pid=$3 kf=$4 items=$5 existing n i key value cur
  n=$(jq length <<<"$items")
  [ "$n" -gt 0 ] || return 0
  existing=$(get target "$res?\$filter=$pf eq $pid&\$select=id,$kf,value")
  for ((i = 0; i < n; i++)); do
    key=$(jq -r ".[$i].key" <<<"$items")
    value=$(jq -r ".[$i].value" <<<"$items")
    cur=$(jq -c --arg k "$key" --arg kf "$kf" 'map(select(.[$kf] == $k))[0] // empty' <<<"$existing")
    if [ -z "$cur" ]; then
      req target POST "$res" "$(jq -nc --arg pf "$pf" --argjson pid "$pid" --arg kf "$kf" --arg k "$key" --arg v "$value" '{($pf): $pid, ($kf): $k, value: $v}')" >/dev/null
      note "+ $res $key"
    elif [ "$(jq -r .value <<<"$cur")" != "$value" ]; then
      if [ $OVERWRITE = 1 ]; then
        req target PATCH "$res($(jq -r .id <<<"$cur"))" "$(jq -nc --arg v "$value" '{value: $v}')" >/dev/null
        note "~ $res $key (overwritten)"
      else
        note "! $res $key differs on the target, kept (use --overwrite)"
      fi
    fi
  done
}

target_service_id() { get target "service?\$select=id&\$filter=application eq $T_APP_ID and service_name eq $(q "$1")" | jq -r '.[0].id // empty'; }

prepare() {
  info "prepare openBalena fleet $ORG/$FLEET"
  if [ -z "$T_APP_ID" ]; then
    T_APP_ID=$(req target POST application "$(jq -nc --arg n "$FLEET" --argjson o "$T_ORG_ID" --argjson d "$T_DT_ID" '{app_name: $n, organization: $o, is_for__device_type: $d}')" | jq -r .id)
    note "+ fleet $ORG/$FLEET (id $T_APP_ID)"
  fi
  upsert application_environment_variable application "$T_APP_ID" name "$C_APP_ENV"
  upsert application_config_variable application "$T_APP_ID" name "$C_APP_CFG"
  upsert application_tag application "$T_APP_ID" tag_key "$C_APP_TAG"

  if [ $COPY_RELEASE = 1 ] && [ -n "$C_RUN_COMMIT" ]; then
    [ -n "$T_RUN_REL_ID" ] && note "= release ${C_RUN_COMMIT:0:7} exists" || copy_release
    T_REL=$(get target "application($T_APP_ID)?\$select=id&\$expand=should_be_running__release(\$select=commit)" | jq -r '.[0].should_be_running__release[0].commit // empty')
  fi
  [ -n "$T_REL" ] || die "fleet $ORG/$FLEET has no release. Deploy the app first, then run again:
    BALENARC_DATA_DIRECTORY=$TARGET_DATA_DIR BALENARC_BALENA_URL=$TLD ${CA:+NODE_EXTRA_CA_CERTS=$CA }balena deploy $ORG/$FLEET --build"
  WANT_REL=$T_REL

  local svc sid
  for svc in $(jq -r 'map(.service) | unique | .[]' <<<"$C_SVC_ENV"); do
    sid=$(target_service_id "$svc")
    [ -n "$sid" ] || { note "! service $svc not in the target release, its fleet service variables are skipped"; continue; }
    upsert service_environment_variable service "$sid" name "$(jq -c --arg s "$svc" 'map(select(.service == $s))' <<<"$C_SVC_ENV")"
  done

  if [ -z "$T_DEV_ID" ]; then
    tbalena device register "$ORG/$FLEET" --uuid "$UUID" --deviceType "$DT" >/dev/null
    T_DEV_ID=$(get target "device?\$filter=uuid eq $(q "$UUID")&\$select=id" | jq -r '.[0].id')
    note "+ device $UUID (id $T_DEV_ID)"
  else
    local slug
    slug=$(jq -r '.belongs_to__application[0].slug' <<<"$T_DEV")
    [ "$slug" = "$(tr '[:upper:]' '[:lower:]' <<<"$ORG/$FLEET")" ] || die "device already registered on the target in fleet $slug"
  fi
  req target PATCH "device($T_DEV_ID)" "$(jq -nc --arg n "$DEV_NAME" '{device_name: $n}')" >/dev/null
  upsert device_environment_variable device "$T_DEV_ID" name "$C_DEV_ENV"
  upsert device_config_variable device "$T_DEV_ID" name "$C_DEV_CFG"
  upsert device_tag device "$T_DEV_ID" tag_key "$C_DEV_TAG"
  if [ -n "$T_RUN_REL_ID" ] && [ "$C_RUN_COMMIT" != "$T_REL" ]; then
    req target PATCH "device($T_DEV_ID)" "{\"is_pinned_on__release\":$T_RUN_REL_ID}" >/dev/null
    WANT_REL=$C_RUN_COMMIT
    note "~ device pinned to its release ${C_RUN_COMMIT:0:7} (fleet: ${T_REL:0:7}); later: balena device track-fleet $UUID"
  fi
  local si
  for svc in $(jq -r 'map(.service) | unique | .[]' <<<"$C_DEV_SVC_ENV"); do
    sid=$(target_service_id "$svc")
    [ -n "$sid" ] || { note "! service $svc not in the target release, its device service variables are skipped"; continue; }
    si=$(get target "service_install?\$select=id&\$filter=device eq $T_DEV_ID and installs__service eq $sid" | jq -r '.[0].id // empty')
    [ -n "$si" ] || si=$(req target POST service_install "{\"device\":$T_DEV_ID,\"installs__service\":$sid}" | jq -r .id)
    upsert device_service_environment_variable service_install "$si" name "$(jq -c --arg s "$svc" 'map(select(.service == $s))' <<<"$C_DEV_SVC_ENV")"
  done

  # host OS release the device reports (else every state report is rejected with 401)
  local have
  have=$(get target "release?\$select=id&\$filter=belongs_to__application/any(a:a/slug eq $(q "balena_os/$DT")) and raw_version eq $(q "$OS_VERSION")" | jq length)
  if [ "$have" = 0 ]; then
    info "BalenaOS sync of $OS_VERSION (dashboard)"
    sync_os "$OS_VERSION"
  else
    note "= balenaOS $OS_VERSION release exists"
  fi
  # Supervisor target = running version: creates the Supervisor release and switches the image name
  info "Supervisor target $SUP_VERSION"
  req ui POST device-supervisor-target "$(jq -nc --argjson d "$T_DEV_ID" --arg v "$SUP_VERSION" '{deviceId: $d, version: $v}')" >/dev/null
  note "= Supervisor target set"
}

# Copy the device's balenaCloud release into the target fleet, like `balena deploy` creates one
# (release, services, images), but with the images copied by crane (same digests) instead of built.
copy_release() {
  command -v crane >/dev/null || die "crane is required to copy the release (brew install crane); or deploy a release and pass --no-release-copy"
  local rel imgs n i im svc src hash sid new img_id dst prev me
  rel=$(get cloud "release($C_RUN_REL_ID)?\$select=commit,composition" | jq -c '.[0]')
  imgs=$(get cloud "image?\$select=is_stored_at__image_location,content_hash,image_size&\$filter=release_image/any(ri:ri/is_part_of__release eq $C_RUN_REL_ID)&\$expand=is_a_build_of__service(\$select=service_name)" \
    | jq -c 'map({svc: .is_a_build_of__service[0].service_name, loc: .is_stored_at__image_location, hash: .content_hash, size: .image_size})')
  n=$(jq length <<<"$imgs")
  [ "$n" -gt 0 ] || die "release $C_RUN_COMMIT has no images on balenaCloud"
  jq -e 'all(.[]; .hash != null and .loc != null)' <<<"$imgs" >/dev/null || die "release $C_RUN_COMMIT has images without digest on balenaCloud"
  info "copy release $C_RUN_COMMIT ($n image(s)) from balenaCloud"
  prev=$(get target "application($T_APP_ID)?\$select=should_track_latest_release&\$expand=should_be_running__release(\$select=id)" | jq -c '.[0]')
  me=$(curl -sS -m 60 ${CA_BUNDLE:+--cacert "$CA_BUNDLE"} -H "Authorization: Bearer $T_TOKEN" "$T_API/user/v1/whoami" | jq -r '.id // empty')
  [ -n "$me" ] || die "could not read the target user (whoami)"
  T_RUN_REL_ID=$(req target POST release "$(jq -nc --argjson a "$T_APP_ID" --argjson u "$me" --arg c "$C_RUN_COMMIT" --argjson comp "$(jq -c '.composition // {}' <<<"$rel")" --arg t "$(date -u +%FT%TZ)" \
    '{belongs_to__application: $a, is_created_by__user: $u, commit: $c, composition: $comp, status: "running", source: "local", start_timestamp: $t}')" | jq -r .id)
  mkdir -p "$WORK/docker"
  for ((i = 0; i < n; i++)); do
    im=$(jq -c ".[$i]" <<<"$imgs")
    svc=$(jq -r .svc <<<"$im") src=$(jq -r .loc <<<"$im") hash=$(jq -r .hash <<<"$im")
    sid=$(target_service_id "$svc")
    [ -n "$sid" ] || sid=$(req target POST service "$(jq -nc --argjson a "$T_APP_ID" --arg s "$svc" '{application: $a, service_name: $s}')" | jq -r .id)
    new=$(req target POST image "$(jq -nc --argjson s "$sid" --arg t "$(date -u +%FT%TZ)" '{is_a_build_of__service: $s, status: "running", start_timestamp: $t}')")
    img_id=$(jq -r .id <<<"$new") dst=$(jq -r .is_stored_at__image_location <<<"$new")
    req target POST release_image "{\"image\":$img_id,\"is_part_of__release\":$T_RUN_REL_ID}" >/dev/null
    # registry tokens of both sides, only for this crane call
    jq -n --arg sh "${src%%/*}" --arg st "$(regtoken cloud "${src%%/*}" "${src#*/}" pull)" \
          --arg dh "${dst%%/*}" --arg dt "$(regtoken target "${dst%%/*}" "${dst#*/}" push,pull)" \
      '{auths: {($sh): {registrytoken: $st}, ($dh): {registrytoken: $dt}}}' >"$WORK/docker/config.json"
    # crane first tries a cross-repository mount, which cannot work between two registries ("retrying without mount")
    DOCKER_CONFIG=$WORK/docker crane copy "$src@$hash" "$dst:latest" >"$WORK/crane.log" 2>&1 \
      || { grep -v 'retrying without mount' "$WORK/crane.log" | tail -5 >&2; die "crane copy of $svc failed"; }
    [ "$(DOCKER_CONFIG=$WORK/docker crane digest "$dst:latest")" = "$hash" ] || die "$svc: digest on the target differs from $hash"
    rm -f "$WORK/docker/config.json"
    req target PATCH "image($img_id)" "$(jq -nc --arg h "$hash" --arg z "$(jq -r .size <<<"$im")" --arg t "$(date -u +%FT%TZ)" \
      '{status: "success", content_hash: $h, image_size: $z, push_timestamp: $t, end_timestamp: $t, dockerfile: ""}')" >/dev/null
    note "+ $svc: $hash -> $dst"
  done
  req target PATCH "release($T_RUN_REL_ID)" "$(jq -nc --arg t "$(date -u +%FT%TZ)" '{status: "success", end_timestamp: $t}')" >/dev/null
  note "+ release ${C_RUN_COMMIT:0:7} (id $T_RUN_REL_ID)"
  # the copy must not move a fleet that already had a release (a fleet tracking latest jumps to it)
  local was now
  was=$(jq -r '.should_be_running__release[0].id // empty' <<<"$prev")
  now=$(get target "application($T_APP_ID)?\$select=id&\$expand=should_be_running__release(\$select=id)" | jq -r '.[0].should_be_running__release[0].id // empty')
  if [ -n "$was" ] && [ "$now" != "$was" ]; then
    req target PATCH "application($T_APP_ID)" "{\"should_be_running__release\":$was}" >/dev/null
    req target PATCH "application($T_APP_ID)" "{\"should_track_latest_release\":$(jq .should_track_latest_release <<<"$prev")}" >/dev/null
    note "= fleet target kept (release id $was)"
  fi
}

regtoken() { # <cloud|target> <registry host> <repository> <actions> -> registry bearer token
  local api tok
  local -a extra=()
  case $1 in cloud) api=$CLOUD_API tok=$CLOUD_TOKEN ;; target) api=$T_API tok=$T_TOKEN; [ -n "$CA_BUNDLE" ] && extra+=(--cacert "$CA_BUNDLE") ;; esac
  curl -sS -m 60 --fail ${extra[@]+"${extra[@]}"} -H "Authorization: Bearer $tok" \
    "$api/auth/v1/token?service=$2&scope=repository:$3:$4" | jq -r '.token // empty'
}

sync_os() {
  local i st
  for i in $(seq 1 60); do
    st=$(req ui GET balena-os/status | jq -r .state)
    [ "$st" = running ] || break
    sleep 10
  done
  req ui POST balena-os/sync "$(jq -nc --arg v "$1" '{mode: "single", version: $v}')" >/dev/null
  for i in $(seq 1 180); do
    sleep 5
    st=$(req ui GET balena-os/status)
    case $(jq -r .state <<<"$st") in
      completed) note "= synced ($(jq -r '"\(.created) created, \(.updated) updated, \(.unchanged) unchanged"' <<<"$st"))"; return ;;
      failed) die "BalenaOS sync failed: $(jq -r .error <<<"$st")" ;;
    esac
  done
  die "BalenaOS sync did not finish in 15 min"
}

# record the migration on the balenaCloud device (tag), never fatal
tag_cloud() {
  local value cur
  value="$(date -u +%FT%TZ) $TLD"
  if ( cur=$(get cloud "device_tag?\$filter=device eq $C_DEV_ID and tag_key eq $(q "$MIGRATION_TAG")&\$select=id" | jq -r '.[0].id // empty')
       if [ -n "$cur" ]; then
         req cloud PATCH "device_tag($cur)" "$(jq -nc --arg v "$value" '{value: $v}')" >/dev/null
       else
         req cloud POST device_tag "$(jq -nc --argjson d "$C_DEV_ID" --arg k "$MIGRATION_TAG" --arg v "$value" '{device: $d, tag_key: $k, value: $v}')" >/dev/null
       fi ); then
    note "balenaCloud tag $MIGRATION_TAG=$value"
  else
    note "! could not set the balenaCloud tag $MIGRATION_TAG (set it by hand: balena tag set $MIGRATION_TAG '$value' --device $UUID)"
  fi
}

# ---------------------------------------------------------------- device side
gen_config() {
  info "generate device config"
  tbalena config generate --device "$UUID" --version "$OS_VERSION" --network ethernet \
    --appUpdatePollInterval 10 --output "$WORK/config.json" >/dev/null 2>&1 || die "balena config generate failed"
  chmod 600 "$WORK/config.json"
  # only the keys os-config join replaces (plus endpoints it keeps otherwise); os/network/hostname stay the device's
  jq -c '{applicationId, deviceType, appUpdatePollInterval, listenPort, apiEndpoint, registryEndpoint, deltaEndpoint,
          vpnEndpoint, deviceApiKey, deviceId, registered_at, balenaRootCA, uuid, userId}
         | with_entries(select(.value != null)) | .logsEndpoint = .apiEndpoint' "$WORK/config.json" >"$WORK/target.json"
  jq -e '.deviceApiKey and .apiEndpoint and .vpnEndpoint and .uuid == $u' --arg u "$UUID" "$WORK/target.json" >/dev/null \
    || die "generated config is incomplete (deviceApiKey/apiEndpoint/vpnEndpoint/uuid)"
}

post_join_script() { # runs on the device as a transient systemd unit
  cat <<'EOS'
#!/bin/sh
D=/mnt/data/ob-migration
. $D/env
log() { echo "$(date -u +%FT%TZ) $*" >>$D/post-join.log; }
st() { echo "$1" >$D/status; log "status: $1"; }
# Images the device pulled from balenaCloud's registry keep their names there, and the Supervisor's
# image table keeps rows with those names. For apps that have the same uuid and release on both sides
# (the Supervisor's own app with core-next/service-relay from Supervisor 20 on) the Supervisor keeps the
# running containers and reports them under the balenaCloud names, which openBalena does not know:
# every state report gets a 401. Drop those rows and names; the layers stay, the Supervisor re-tags
# the images from the new registry (no download) and reports the openBalena names.
forget_old_registry() {
  reg=$(jq -r '.registryEndpoint // empty' $D/config.json.balenacloud)
  [ -n "$reg" ] || { log "no registryEndpoint in the balenaCloud config, image cleanup skipped"; return 0; }
  sv=$(balena-engine inspect -f '{{.Config.Image}}' balena_supervisor 2>/dev/null)
  [ -n "$sv" ] || { log "no balena_supervisor container, image cleanup skipped"; return 0; }
  st forgetting-old-images
  systemctl stop balena-supervisor >>$D/post-join.log 2>&1
  balena-engine run --rm --network none --entrypoint node --env REG="$reg" \
    -v /mnt/data/resin-data/balena-supervisor:/data "$sv" -e '
      const s = require("/usr/src/app/node_modules/sqlite3");
      const db = new s.Database("/data/database.sqlite", s.OPEN_READWRITE);
      db.run("DELETE FROM image WHERE name LIKE ?", [process.env.REG + "/%"], function (e) {
        console.log(e ? "image table cleanup failed: " + e.message : "removed " + this.changes + " image rows of " + process.env.REG);
        db.close();
      });' >>$D/post-join.log 2>&1 || log "image table cleanup failed"
  for ref in $(balena-engine images --digests --format '{{.Repository}}@{{.Digest}}' | grep "^$reg/" | grep -v '@<none>$' | sort -u); do
    balena-engine rmi "$ref" >>$D/post-join.log 2>&1 || log "could not remove $ref"
  done
  for ref in $(balena-engine images --format '{{.Repository}}:{{.Tag}}' | grep "^$reg/" | grep -v ':<none>$' | sort -u); do
    balena-engine rmi "$ref" >>$D/post-join.log 2>&1 || log "could not remove $ref"
  done
}
finish() {
  st waiting-old-app
  i=0
  while [ $i -lt 180 ] && [ -n "$(balena-engine ps -aq --filter label=io.balena.app-id=$OLD)" ]; do sleep 10; i=$((i + 1)); done
  [ $i -lt 180 ] || log "balenaCloud app containers still present after 30 min, rebooting anyway"
  forget_old_registry
  st done
  log "rebooting so the Supervisor reports its full state (OS version, API port) to openBalena"
  sleep 5
  systemctl reboot
  exit 0
}
sleep 10
st joining
if ! os-config join "$(cat $D/new-config.json)" >>$D/post-join.log 2>&1; then st join-failed; exit 1; fi
st waiting-api
ok=0; i=0
while [ $i -lt 60 ]; do
  if curl -fsS -m 10 "$API/ping" >/dev/null 2>>$D/post-join.log; then ok=1; break; fi
  # extract-balena-ca's update-ca-certificates can be cut short; redo it
  if [ $i -eq 3 ] || [ $i -eq 20 ]; then update-ca-certificates --fresh >>$D/post-join.log 2>&1; fi
  sleep 10; i=$((i + 1))
done
if [ $ok -ne 1 ]; then
  st rolling-back
  if os-config join "$(cat $D/config.json.balenacloud)" >>$D/post-join.log 2>&1; then st rolled-back; else st rollback-failed; fi
  exit 1
fi
[ "$(ls /etc/ssl/certs | wc -l)" -ge 150 ] || update-ca-certificates --fresh >>$D/post-join.log 2>&1
st switching-supervisor
update-balena-supervisor >>$D/post-join.log 2>&1 || log "update-balena-supervisor failed (the daily timer retries)"
# balenaEngine caches the CA store from its first TLS connection: restart so it trusts the new registry
systemctl restart balena.service >>$D/post-join.log 2>&1 || log "engine restart failed"
VOLS=$(ls $D/volumes 2>/dev/null)
[ -n "$VOLS" ] || finish
st waiting-volumes
i=0
while [ $i -lt 180 ]; do
  all=1
  for v in $VOLS; do [ -d /var/lib/docker/volumes/${NEW}_$v/_data ] || all=0; done
  [ $all -eq 1 ] && break
  sleep 10; i=$((i + 1))
done
if [ $all -ne 1 ]; then st restore-timeout; exit 1; fi
sleep 30
st restoring
systemctl stop balena-supervisor >>$D/post-join.log 2>&1
ids=$(balena-engine ps -q --filter label=io.balena.app-id=$NEW)
[ -n "$ids" ] && balena-engine stop $ids >>$D/post-join.log 2>&1
for v in $VOLS; do
  dst=/var/lib/docker/volumes/${NEW}_$v/_data
  find "$dst" -mindepth 1 -maxdepth 1 -exec rm -rf {} + && cp -a $D/volumes/$v/. "$dst"/ && log "restored volume $v" || log "RESTORE OF $v FAILED"
done
[ -n "$ids" ] && balena-engine start $ids >>$D/post-join.log 2>&1
systemctl start balena-supervisor >>$D/post-join.log 2>&1
finish
EOS
}

stage_script() { # sent through balenaCloud SSH: backup, write config, start the unit
  local keys=[]
  [ -n "$SSH_KEY" ] && keys=$(jq -Rsc '[rtrimstr("\n")]' "$SSH_KEY")
  cat <<EOS
set -e
D=/mnt/data/ob-migration
OLD=$C_APP_ID
for t in os-config jq systemd-run balena-engine curl; do command -v \$t >/dev/null || { echo "OBM_ERR missing \$t"; exit 1; }; done
if [ -f \$D/status ]; then case \$(cat \$D/status) in rolled-back|join-failed) ;; *) echo "OBM_ERR previous migration state: \$(cat \$D/status)"; exit 1 ;; esac; fi
mkdir -p \$D/volumes && chmod 700 \$D
[ -f \$D/config.json.balenacloud ] || cp /mnt/boot/config.json \$D/config.json.balenacloud
chmod 600 \$D/config.json.balenacloud
need=\$(du -sk /var/lib/docker/volumes/\${OLD}_*/_data 2>/dev/null | awk '{s+=\$1} END {print s+0}')
free=\$(df -Pk /mnt/data | awk 'NR==2 {print \$4}')
echo "OBM_INFO volumes \${need} KiB, free \${free} KiB"
[ "\$need" -lt \$((free - 204800)) ] || { echo "OBM_ERR not enough space on /mnt/data"; exit 1; }
ids=\$(balena-engine ps -q --filter label=io.balena.app-id=\$OLD)
[ -n "\$ids" ] && balena-engine stop \$ids >/dev/null
rc=0
for v in /var/lib/docker/volumes/\${OLD}_*; do
  [ -d "\$v/_data" ] || continue
  n=\${v##*/}; n=\${n#\${OLD}_}
  rm -rf \$D/volumes/\$n && cp -a "\$v/_data" \$D/volumes/\$n || rc=1
  echo "OBM_VOL \$n \$(du -sk \$D/volumes/\$n | cut -f1) KiB"
done
[ -n "\$ids" ] && balena-engine start \$ids >/dev/null
[ \$rc = 0 ] || { echo "OBM_ERR volume backup failed"; exit 1; }
printf 'OLD=%s\nNEW=%s\nAPI=%s\n' \$OLD $T_APP_ID $T_API >\$D/env
echo '$(base64 <"$WORK/target.json" | tr -d '\n')' | base64 -d >\$D/target-config.json
chmod 600 \$D/target-config.json
jq -c --slurpfile old \$D/config.json.balenacloud --argjson keys '$keys' '
  . + ((\$old[0].os // {}) as \$os | ((\$os.sshKeys // []) + \$keys | unique) as \$k
       | if (\$os == {} and (\$k | length) == 0) then {} else {os: (\$os + (if (\$k | length) > 0 then {sshKeys: \$k} else {} end))} end)
' \$D/target-config.json >\$D/new-config.json
chmod 600 \$D/new-config.json
rm -f \$D/target-config.json
jq -e '.deviceApiKey and .apiEndpoint' \$D/new-config.json >/dev/null || { echo "OBM_ERR new config invalid"; exit 1; }
echo '$(post_join_script | base64 | tr -d '\n')' | base64 -d >\$D/post-join.sh
rm -f \$D/status
systemd-run --unit=ob-migration-\$(date +%s) --description="openBalena migration" /bin/sh \$D/post-join.sh >/dev/null
echo OBM_STARTED
EOS
}

device_stage() {
  info "device: backup, config and join via balenaCloud SSH"
  [ "$(jq -r .api_heartbeat_state <<<"$C_DEV")" = online ] || die "device is not online on balenaCloud"
  local script out
  script=$(stage_script | base64 | tr -d '\n')
  out=$(printf 'echo %s | base64 -d >/tmp/ob-stage.sh && sh /tmp/ob-stage.sh; rm -f /tmp/ob-stage.sh; exit\n' "$script" \
    | cbalena device ssh "$UUID" 2>&1) || true
  grep '^OBM_' <<<"$out" | sed 's/^OBM_/    /' >&2 || true
  grep -q '^OBM_STARTED' <<<"$out" || { echo "$out" | tail -20 >&2; die "device stage failed, nothing was changed on the device's config"; }
}

wait_target() {
  info "waiting for the device on openBalena (up to 45 min)"
  local i dev hb rel want last=""
  want=$WANT_REL
  for i in $(seq 1 270); do
    dev=$(get target "device($T_DEV_ID)?\$select=api_heartbeat_state,os_version,supervisor_version&\$expand=is_running__release(\$select=commit)" | jq -c '.[0]')
    hb=$(jq -r .api_heartbeat_state <<<"$dev")
    rel=$(jq -r '.is_running__release[0].commit // "-"' <<<"$dev")
    [ "$hb/$rel" != "$last" ] && note "$(date +%T) heartbeat $hb, release $rel" && last="$hb/$rel"
    if [ "$hb" = online ] && [ "$rel" = "$want" ]; then
      info "device is online on openBalena and runs release $want"
      tag_cloud
      note "the device restores its volumes (if any), waits for the balenaCloud app to be removed and then reboots once:"
      note "OS version and Supervisor API (Reboot/Restart in the dashboard) show up after that reboot"
      note "progress: /mnt/data/ob-migration/status (should end in 'done')"
      note "the balenaCloud record is left as is: delete it once everything works"
      return
    fi
    sleep 10
  done
  die "timeout. On the device: /mnt/data/ob-migration/{status,post-join.log}. If the status is rolled-back, it is back on balenaCloud"
}

# ---------------------------------------------------------------- main
case "$CMD" in
  status)
    read_cloud; read_target; summary ;;
  render) # debugging: print the script sent to the device (contains the new deviceApiKey!)
    read_cloud; read_target; [ -n "$T_APP_ID" ] || die "run prepare first"; gen_config; stage_script ;;
  plan)
    read_cloud; read_target; summary
    echo "plan only, nothing changed" >&2 ;;
  prepare)
    read_cloud; read_target; summary; prepare
    info "prepared. Next: $0 run $UUID --target $TLD ..." ;;
  run)
    read_cloud; read_target; summary
    if [ -n "$T_DEV_ID" ] && [ "$(jq -r .api_heartbeat_state <<<"$T_DEV")" = online ]; then
      info "device is already online on openBalena, nothing to do"; exit 0
    fi
    if [ $YES != 1 ]; then
      read -r -p "Migrate this device now (it leaves balenaCloud, app restarts, volumes are restored)? [y/N] " a
      [ "$a" = y ] || [ "$a" = Y ] || die "aborted"
    fi
    prepare; gen_config; device_stage; wait_target ;;
esac
