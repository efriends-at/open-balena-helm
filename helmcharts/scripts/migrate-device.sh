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
#   --clean-dir <dir> --clean-match <regex>
#                      before the backup, delete the files in <dir> (relative to each volume of the app) whose content
#                      matches the extended regex, e.g. logs that only slow the move down. All other files stay
#   --yes              do not ask before touching the device (run)
#   --fleet-synced <dir>  internal, used by `migrate-fleets.sh prepare-devices` (prepare every device of a fleet):
#                      fleet, releases and OS releases are there already, only the device itself is prepared.
#                      <dir> is shared by the parallel calls (lock, Supervisor release ids)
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
#   0. checks the storage for read errors (kernel log, reads the files the join needs) and stops if there are any: a bad
#      sector under openssl breaks the join halfway
#      checks the CA bundle, and that the device trusts and reaches the new API and registry with it. If not, nothing is
#      changed. The checked bundle is kept and put back if the join breaks the device's bundle
#   1. deletes the files selected with --clean-dir/--clean-match, stops the app, copies config.json and every volume
#      of the app to /mnt/data/ob-migration, restarts it
#   2. writes the new config (os section and SSH keys of the old one kept, logsEndpoint set)
#   3. starts a transient systemd unit that: os-config join -> waits for the CA store and the target API
#      (rolls back to the balenaCloud config if the API stays unreachable for 10 min) -> update-balena-supervisor
#      -> restarts balenaEngine (reload CAs) -> waits for the new fleet's volumes -> moves the backup into them
#      -> waits until the new app's containers exist and the old fleet's are gone -> forgets balenaCloud's registry
#      (image names and the Supervisor's image rows; layers stay) -> verifies the host CA bundle (repairs it)
#      -> reboots the device
#   Progress on the device: /mnt/data/ob-migration/{status,post-join.log}
#
# Why the CA bundle check: os-config join makes extract-balena-ca run update-ca-certificates. A second
# update-ca-certificates at the same time (or one cut short) leaves /etc/ssl/certs/ca-certificates.crt with
# certificates spliced mid-line, while /etc/ssl/certs still holds every file. The Supervisor (node) does not
# notice, but every curl on the host fails (error 77): update-balena-supervisor never reaches the API (stuck
# Supervisor updates, an endless core-next takeover loop with Supervisor 20) and cloud-public-sshkeys returns
# no keys (host SSH: "All configured authentication methods failed"). The script therefore never runs
# update-ca-certificates next to another one, and checks that the bundle parses before it reboots.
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

[ $# -ge 2 ] || { sed -n '2,41p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
CMD=$1 UUID=$2; shift 2
case "$CMD" in plan|prepare|run|status|render) ;; *) die "unknown command $CMD" ;; esac
[[ "$UUID" =~ ^[0-9a-f]{32}$|^[0-9a-f]{62}$ ]] || die "pass the full device UUID (32 or 62 hex characters)"

TLD="" ORG="" FLEET="" CA="" SSH_KEY="" OVERWRITE=0 YES=0 COPY_RELEASE=1 SYNCED="" CLEAN_DIR="" CLEAN_MATCH=""
while [ $# -gt 0 ]; do
  case "$1" in
    --target) TLD=$2; shift 2 ;;
    --org) ORG=$2; shift 2 ;;
    --fleet) FLEET=$2; shift 2 ;;
    --ca) CA=$2; shift 2 ;;
    --ssh-key) SSH_KEY=$2; shift 2 ;;
    --overwrite) OVERWRITE=1; shift ;;
    --no-release-copy) COPY_RELEASE=0; shift ;;
    --clean-dir) CLEAN_DIR=$2; shift 2 ;;
    --clean-match) CLEAN_MATCH=$2; shift 2 ;;
    --yes) YES=1; shift ;;
    --fleet-synced) SYNCED=$2; shift 2 ;;
    *) die "unknown option $1" ;;
  esac
done
[ -z "$SYNCED" ] || { [ "$CMD" = prepare ] && [ -d "$SYNCED" ]; } || die "--fleet-synced is for prepare, with an existing directory"
if [ -n "$CLEAN_DIR$CLEAN_MATCH" ]; then
  [ -n "$CLEAN_DIR" ] && [ -n "$CLEAN_MATCH" ] || die "--clean-dir and --clean-match belong together"
  [[ "$CLEAN_DIR" =~ ^[A-Za-z0-9_][A-Za-z0-9_./-]*$ && "/$CLEAN_DIR/" != */../* ]] || die "--clean-dir: a plain path inside the volume"
fi
[ -z "$SSH_KEY" ] || [ -f "$SSH_KEY" ] || die "SSH key $SSH_KEY not found"

MIGRATION_TAG=${MIGRATION_TAG:-migrated-to-openbalena}
. "$(dirname "$0")/migrate-common.sh"

# ---------------------------------------------------------------- read balenaCloud
read_cloud() {
  info "balenaCloud: device $UUID"
  C_DEV=$(get cloud "device?\$filter=uuid eq $(q "$UUID")&\$select=id,uuid,device_name,note,os_version,os_variant,supervisor_version,api_heartbeat_state,is_online&\$expand=belongs_to__application(\$select=id,app_name,slug),is_of__device_type(\$select=slug),is_running__release(\$select=id,commit),is_pinned_on__release(\$select=commit)" | jq -c '.[0] // empty')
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
  if [ -n "$SYNCED" ]; then
    C_APP_ENV="[]" C_APP_CFG="[]" C_APP_TAG="[]" C_SVC_ENV="[]"
  else
    C_APP_ENV=$(get cloud "application_environment_variable?\$filter=application eq $id&\$select=name,value" | jq -c 'map({key:.name,value})')
    C_APP_CFG=$(get cloud "application_config_variable?\$filter=application eq $id&\$select=name,value" | jq -c 'map({key:.name,value})')
    C_APP_TAG=$(get cloud "application_tag?\$filter=application eq $id&\$select=tag_key,value" | jq -c 'map({key:.tag_key,value})')
    C_SVC_ENV=$(get cloud "service_environment_variable?\$filter=service/any(s:s/application eq $id)&\$select=name,value&\$expand=service(\$select=service_name)" | jq -c 'map({service:.service[0].service_name,key:.name,value})')
  fi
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

prepare() {
  info "prepare openBalena fleet $ORG/$FLEET"
  if [ -z "$T_APP_ID" ]; then
    T_APP_ID=$(req target POST application "$(jq -nc --arg n "$FLEET" --argjson o "$T_ORG_ID" --argjson d "$T_DT_ID" '{app_name: $n, organization: $o, is_for__device_type: $d}')" | jq -r .id)
    note "+ fleet $ORG/$FLEET (id $T_APP_ID)"
  fi
  upsert application_environment_variable application "$T_APP_ID" name "$C_APP_ENV"
  upsert application_config_variable application "$T_APP_ID" name "$C_APP_CFG"
  upsert application_tag application "$T_APP_ID" tag_key "$C_APP_TAG"

  if [ $COPY_RELEASE = 1 ] && [ -n "$C_RUN_COMMIT" ] && [ -n "$SYNCED" ]; then
    # never copied here: parallel copies of one release would remove each other's unfinished copy
    [ -n "$T_RUN_REL_ID" ] || die "release ${C_RUN_COMMIT:0:7} is not on the target (copy failed?)"
  elif [ $COPY_RELEASE = 1 ] && [ -n "$C_RUN_COMMIT" ]; then
    T_RUN_REL_ID=$(copy_release "$C_RUN_REL_ID" "$T_APP_ID")
    T_REL=$(get target "application($T_APP_ID)?\$select=id&\$expand=should_be_running__release(\$select=commit)" | jq -r '.[0].should_be_running__release[0].commit // empty')
  fi
  [ -n "$T_REL" ] || die "fleet $ORG/$FLEET has no release. Deploy the app first, then run again:
    BALENARC_DATA_DIRECTORY=$TARGET_DATA_DIR BALENARC_BALENA_URL=$TLD ${CA:+NODE_EXTRA_CA_CERTS=$CA }balena deploy $ORG/$FLEET --build"
  WANT_REL=$T_REL

  local svc sid
  for svc in $(jq -r 'map(.service) | unique | .[]' <<<"$C_SVC_ENV"); do
    sid=$(target_service_id "$T_APP_ID" "$svc")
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
  # name and note (openBalena has no custom location fields)
  req target PATCH "device($T_DEV_ID)" "$(jq -c '{device_name, note}' <<<"$C_DEV")" >/dev/null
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
    sid=$(target_service_id "$T_APP_ID" "$svc")
    [ -n "$sid" ] || { note "! service $svc not in the target release, its device service variables are skipped"; continue; }
    si=$(get target "service_install?\$select=id&\$filter=device eq $T_DEV_ID and installs__service eq $sid" | jq -r '.[0].id // empty')
    [ -n "$si" ] || si=$(req target POST service_install "{\"device\":$T_DEV_ID,\"installs__service\":$sid}" | jq -r .id)
    upsert device_service_environment_variable service_install "$si" name "$(jq -c --arg s "$svc" 'map(select(.service == $s))' <<<"$C_DEV_SVC_ENV")"
  done

  # host OS release the device reports (else every state report is rejected with 401)
  if target_has_os "$DT" "$OS_VERSION"; then
    note "= balenaOS $OS_VERSION release exists"
  elif [ -n "$SYNCED" ]; then
    die "balenaOS $OS_VERSION is not on the target"
  else
    info "BalenaOS sync of $OS_VERSION (dashboard)"
    sync_os "$OS_VERSION"
  fi
  # Supervisor target = running version: creates the Supervisor release and switches the image name
  info "Supervisor target $SUP_VERSION"
  if [ -n "$SYNCED" ]; then
    supervisor_target_shared
  else
    supervisor_target
  fi
  note "= Supervisor target set"
}

supervisor_target() {
  req ui POST device-supervisor-target "$(jq -nc --argjson d "$T_DEV_ID" --arg v "$SUP_VERSION" '{deviceId: $d, version: $v}')" >/dev/null
}

# Many devices: the dashboard looks up and creates the Supervisor release only for the first device of a device type
# and version, one call at a time. The others get the same release id directly.
supervisor_target_shared() {
  local f=$SYNCED/supervisor-$DT-$SUP_VERSION w=0 rc=0
  if [ ! -s "$f" ]; then
    until mkdir "$SYNCED/lock" 2>/dev/null; do
      w=$((w + 1)); [ $w -lt 900 ] || die "waited 15 min for another Supervisor release"
      sleep 1
    done
    if [ ! -s "$f" ]; then
      (supervisor_target
       get target "device($T_DEV_ID)?\$select=id&\$expand=should_be_managed_by__release(\$select=id)" \
         | jq -er '.[0].should_be_managed_by__release[0].id' >"$f.new" && mv "$f.new" "$f") || rc=$?
      rmdir "$SYNCED/lock"
      [ $rc = 0 ] || die "Supervisor $SUP_VERSION could not be set as target"
      return 0
    fi
    rmdir "$SYNCED/lock"
  fi
  req target PATCH "device($T_DEV_ID)" "{\"should_be_managed_by__release\":$(cat "$f")}" >/dev/null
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
CA=/etc/ssl/certs/ca-certificates.crt
# another update-ca-certificates (extract-balena-ca after os-config join) is still writing the bundle
ca_busy() { systemctl is-active -q extract-balena-ca.service || ps -eo args 2>/dev/null | grep -q '[u]pdate-ca-certificates'; }
ca_wait_idle() { _w=0; while ca_busy && [ $_w -lt 90 ]; do sleep 2; _w=$((_w + 1)); done; }
# every certificate of the bundle parses, it is not cut short (Mozilla's store alone has well over 100 roots), and
# the API's certificate verifies with it: a spliced bundle can still parse but miss roots (curl 60). curl 60/77 =
# bad bundle; network errors say nothing about the bundle.
ca_certs() { grep -c '^-----BEGIN CERTIFICATE-----' $CA 2>/dev/null || true; }
ca_parsed() { openssl crl2pkcs7 -nocrl -certfile $CA 2>/dev/null | openssl pkcs7 -print_certs -noout 2>/dev/null | grep -c '^subject'; }
ca_tls_ok() { curl -sS -m 15 --cacert $CA -o /dev/null "$API/ping" 2>/dev/null; case $? in 60 | 77) return 1 ;; esac; return 0; }
ca_ends() { grep -c "^-----END CERTIFICATE-----" $CA 2>/dev/null; } # a splice can also swallow a BEGIN line
ca_ok() { [ -s $CA ] && [ "$(ca_certs)" -ge 100 ] && [ "$(ca_parsed)" = "$(ca_certs)" ] && [ "$(ca_ends)" = "$(ca_certs)" ] && ca_tls_ok; }
ca_regen() { # rebuild the bundle, never next to another writer
  ca_wait_idle
  update-ca-certificates --fresh >>$D/post-join.log 2>&1
  sync
}
# The bundle that was checked before the join (the device's own one plus the new balenaRootCA) replaces a broken one in
# one step. More reliable than building it again, which is what broke it.
ca_restore() {
  [ -s $D/ca-certificates.crt.good ] || return 1
  systemctl start bind-etc-ssl-certs.service >>$D/post-join.log 2>&1 # makes /etc/ssl/certs writable
  rm -f $CA.new                                                      # left over from a killed update-ca-certificates
  cp $D/ca-certificates.crt.good $CA.ob-migration && mv -f $CA.ob-migration $CA && sync
}
CA_REPAIRED=0
ca_ensure() { # $1: where, for the log. 0 = bundle valid (repaired if needed)
  _n=0
  while [ $_n -lt 3 ]; do
    ca_wait_idle
    ca_ok && return 0
    log "CA bundle $CA invalid ($1): $(ca_certs) certificates, $(ca_parsed) parse"
    cp -f $CA $D/ca-certificates.crt.invalid 2>/dev/null
    CA_REPAIRED=1
    if [ $_n -eq 0 ] && ca_restore 2>>$D/post-join.log; then
      log "put the CA bundle from before the join back"
    else
      log "regenerating the CA bundle"
      ca_regen
    fi
    _n=$((_n + 1))
  done
  ca_ok
}
# Images the device pulled from balenaCloud's registry keep their names there, and the Supervisor's
# image table keeps rows with those names. For apps that have the same uuid and release on both sides
# (the Supervisor's own app with core-next/service-relay from Supervisor 20 on) the Supervisor keeps the
# running containers and reports them under the balenaCloud names, which openBalena does not know:
# every state report gets a 401. Drop those rows and names; the layers stay, the Supervisor re-tags
# the images from the new registry (no download) and reports the openBalena names.
# Not only the registryEndpoint of the old config: devices set up in the resin.io days still have registry2.resin.io
# there, while their images are named registry2.balena-cloud.com. Never the new registry.
old_registries() {
  new=$(jq -r '.registryEndpoint // empty' $D/new-config.json)
  { jq -r '.registryEndpoint // empty' $D/config.json.balenacloud; echo registry2.balena-cloud.com; echo registry2.resin.io; } \
    | grep . | grep -vxF "${new:-none}" | sort -u
}
forget_old_registry() {
  regs=$(old_registries)
  sv=$(balena-engine inspect -f '{{.Config.Image}}' balena_supervisor 2>/dev/null)
  [ -n "$sv" ] || { log "no balena_supervisor container, image cleanup skipped"; return 0; }
  st forgetting-old-images
  systemctl stop balena-supervisor >>$D/post-join.log 2>&1
  balena-engine run --rm --network none --entrypoint node --env REGS="$(echo $regs)" \
    -v /mnt/data/resin-data/balena-supervisor:/data "$sv" -e '
      const s = require("/usr/src/app/node_modules/sqlite3");
      const db = new s.Database("/data/database.sqlite", s.OPEN_READWRITE);
      for (const reg of process.env.REGS.split(" "))
        db.run("DELETE FROM image WHERE name LIKE ?", [reg + "/%"], function (e) {
          console.log(e ? "image table cleanup failed: " + e.message : "removed " + this.changes + " image rows of " + reg);
        });
      db.close();' >>$D/post-join.log 2>&1 || log "image table cleanup failed"
  [ "$APP_READY" = 1 ] || { log "app not created yet, old image names kept"; return 0; }
  for reg in $regs; do
    for ref in $(balena-engine images --digests --format '{{.Repository}}@{{.Digest}}' | grep "^$reg/" | grep -v '@<none>$' | sort -u); do
      balena-engine rmi "$ref" >>$D/post-join.log 2>&1 || log "could not remove $ref"
    done
    for ref in $(balena-engine images --format '{{.Repository}}:{{.Tag}}' | grep "^$reg/" | grep -v ':<none>$' | sort -u); do
      balena-engine rmi "$ref" >>$D/post-join.log 2>&1 || log "could not remove $ref"
    done
  done
}
# The Supervisor's own app and the host app have the same uuid on balenaCloud and openBalena but another app id.
# Their networks (<app uuid>_default, label io.balena.app-id = balenaCloud id) then differ from the target only in
# that label: the Supervisor loops on "Trying to create network with name: default, but a network with that name
# and a different configuration already exists". Remove every Supervisor network that is not the new fleet's
# (Supervisor stopped by forget_old_registry); the Supervisor creates the ones its target needs.
forget_old_networks() {
  for n in $(balena-engine network ls -q --filter label=io.balena.supervised); do
    id=$(balena-engine network inspect -f '{{index .Labels "io.balena.app-id"}}' "$n" 2>/dev/null)
    [ "$id" = "$NEW" ] && continue
    name=$(balena-engine network inspect -f '{{.Name}}' "$n" 2>/dev/null)
    if balena-engine network rm "$n" >>$D/post-join.log 2>&1; then
      log "removed network $name (app id $id)"
    else
      log "could not remove network $name (app id $id), still in use?"
    fi
  done
}
# Move the backup into place instead of copying it: same partition, so this is a rename. Copying hundreds of MB made
# devices reset themselves half way (the card stalls the system, 10 s hardware watchdog), with an incomplete volume.
# Through /mnt/data/docker, not /var/lib/docker: that is a bind mount of it, and mv copies between two mounts.
restore_volume() { # $1: volume name without the app id
  dst=/mnt/data/docker/volumes/${NEW}_$1/_data
  [ "$dst" -ef "/var/lib/docker/volumes/${NEW}_$1/_data" ] || dst=/var/lib/docker/volumes/${NEW}_$1/_data
  ino=$(stat -c %i $D/volumes/$1)
  rm -rf "$dst.fresh"
  if mv "$dst" "$dst.fresh" && mv $D/volumes/$1 "$dst"; then
    sync
    [ "$(stat -c %i "$dst")" = "$ino" ] && log "restored volume $1 (moved)" || log "restored volume $1 (copied)"
    rm -rf "$dst.fresh"
  else
    log "RESTORE OF $1 FAILED"
    [ -d "$dst" ] || mv "$dst.fresh" "$dst"
  fi
}
# The new app's containers exist only once its images carry the new registry's name. Before that, the balenaCloud name is
# the only one: removing it deletes the layers and the device downloads the whole app again (hours on a slow line).
data_used() { df -Pk /mnt/data | awk 'NR==2 {print $3}'; }
wait_new_app() {
  st waiting-new-app
  APP_READY=0; _a=0; _used=$(data_used)
  while [ $_a -lt 2160 ]; do
    [ -n "$(balena-engine ps -aq --filter label=io.balena.app-id=$NEW)" ] && { APP_READY=1; return 0; }
    sleep 10; _a=$((_a + 1))
    # every 10 min. After 60 min only wait on (up to 6 h) while the download goes on: the reboot would start it over
    if [ $((_a % 60)) -eq 0 ]; then
      _now=$(data_used)
      [ $_a -lt 360 ] || [ $((_now - _used)) -ge 1024 ] || break
      _used=$_now
    fi
  done
  log "no container of the new app after $((_a / 6)) min"
}
finish() {
  wait_new_app
  st waiting-old-app
  i=0
  while [ $i -lt 180 ] && [ -n "$(balena-engine ps -aq --filter label=io.balena.app-id=$OLD)" ]; do sleep 10; i=$((i + 1)); done
  [ $i -lt 180 ] || log "balenaCloud app containers still present after 30 min, rebooting anyway"
  forget_old_registry
  forget_old_networks
  if ca_ensure before-reboot && curl -fsS -m 15 "$API/ping" >/dev/null 2>>$D/post-join.log; then
    log "CA bundle valid ($(grep -c 'BEGIN CERTIFICATE' $CA) certificates), host curl reaches $API"
    st done
  else
    # the device still runs on openBalena (the Supervisor has its own CAs), but host curl, Supervisor updates
    # and host SSH do not work until the bundle is rebuilt: update-ca-certificates --fresh on the host
    log "CA BUNDLE STILL INVALID: host curl, Supervisor updates and host SSH will fail"
    st done-ca-broken
  fi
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
  # extract-balena-ca's update-ca-certificates can be cut short; repair the bundle, but only if it really is broken
  if [ $((i % 5)) -eq 0 ]; then ca_ensure waiting-api; fi
  sleep 10; i=$((i + 1))
done
if [ $ok -ne 1 ]; then
  st rolling-back
  # a single failed attempt would leave the device between both sides, so keep trying for about 30 min
  n=0
  until os-config join "$(cat $D/config.json.balenacloud)" >>$D/post-join.log 2>&1; do
    n=$((n + 1))
    [ $n -lt 30 ] || { st rollback-failed; exit 1; }
    ca_ensure rolling-back
    sleep 60
  done
  st rolled-back
  exit 1
fi
# update-balena-supervisor below uses curl with the host bundle
ca_ensure after-join || log "CA bundle still invalid after join, update-balena-supervisor will fail"
# a Supervisor that started with the broken bundle keeps it
[ $CA_REPAIRED -eq 0 ] || systemctl restart balena-supervisor >>$D/post-join.log 2>&1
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
  restore_volume $v
done
[ -n "$ids" ] && balena-engine start $ids >>$D/post-join.log 2>&1
systemctl start balena-supervisor >>$D/post-join.log 2>&1
finish
EOS
}

ca_precheck_root() { jq -r '.balenaRootCA // empty' "$WORK/target.json" | tr -d '\n'; }

card_check_script() { # part of stage_script: storage check, before anything on the device changes and before openssl runs
  cat <<'EOS'
# A device can run for years with an unreadable spot on its SD card, as long as nothing reads it. The join reads files the
# device hardly ever uses (openssl to rebuild the CA bundle): one bad sector there stalls the device for minutes and leaves
# it without a CA bundle, so it trusts neither side. Look for logged errors, then read those files once.
disk=$(df -P /mnt/data | awk 'NR==2 {print $1}' | sed -E 's,^/dev/,,; s,^((mmcblk|nvme[0-9]+n)[0-9]+)p[0-9]+$,\1,; s,^(sd[a-z]+)[0-9]+$,\1,')
storage_errors() {
  { dmesg; journalctl -k -q --no-pager; } 2>/dev/null \
    | grep -E "(I/O|critical medium) error, dev $disk(p?[0-9]+)?,|EXT4-fs error|Remounting filesystem read-only" || true
}
storage_fail() { echo "OBM_ERR storage check: $1. Replace the SD card (or the storage) before the move, do not run openssl or update-ca-certificates on the device"; exit 1; }
storage_check_log() {
  e=$(storage_errors)
  [ -z "$e" ] || storage_fail "the kernel reports errors on $disk: $(echo "$e" | tail -1 | sed -E 's/^.*(critical medium error|I\/O error|EXT4-fs error|Remounting)/\1/' | cut -c1-100)"
}
storage_check_log
t=$(mktemp)
( for f in $(for c in openssl os-config update-ca-certificates curl jq systemd-run update-balena-supervisor; do command -v $c || true; done) \
    /usr/lib/libssl.so* /usr/lib/libcrypto.so* /lib/libssl.so* /lib/libcrypto.so* /usr/lib/libcurl.so* \
    /usr/lib/ossl-modules/* /usr/lib/ssl*/openssl.cnf /etc/ssl/openssl.cnf /etc/ca-certificates.conf /etc/ssl/certs/ca-certificates.crt; do
    [ ! -f "$f" ] || md5sum "$f" >/dev/null 2>&1 || echo "$f"
  done ) >$t &
p=$! w=0
# a healthy card needs seconds. A read that hangs cannot be killed, so do not wait for it
while kill -0 $p 2>/dev/null; do
  [ $w -lt 60 ] || storage_fail "reading the system files hangs"
  [ $((w % 10)) -ne 0 ] || echo OBM_TICK
  sleep 1; w=$((w + 1))
done
[ ! -s $t ] || storage_fail "cannot read $(head -1 $t)"
rm -f $t
storage_check_log
echo "OBM_INFO storage check: no errors on $disk"
EOS
}

stage_script() { # sent through balenaCloud SSH: backup, write config, start the unit
  local keys=[]
  [ -n "$SSH_KEY" ] && keys=$(jq -Rsc '[rtrimstr("\n")]' "$SSH_KEY")
  cat <<EOS
set -e
D=/mnt/data/ob-migration
OLD=$C_APP_ID
for t in os-config jq systemd-run balena-engine curl openssl; do command -v \$t >/dev/null || { echo "OBM_ERR missing \$t"; exit 1; }; done
$(card_check_script)
if [ -f \$D/status ]; then case \$(cat \$D/status) in rolled-back|join-failed) ;; *) echo "OBM_ERR previous migration state: \$(cat \$D/status)"; exit 1 ;; esac; fi
mkdir -p \$D/volumes && chmod 700 \$D
# CA check before anything changes. The join adds openBalena's balenaRootCA, which makes the device rewrite its whole CA
# bundle. Build the expected bundle here (own bundle plus balenaRootCA), check it against the new API and registry, and
# keep it: the unit puts it back if the rewrite breaks the bundle.
CA=/etc/ssl/certs/ca-certificates.crt GOOD=\$D/ca-certificates.crt.good
rm -f \$GOOD
echo '$(ca_precheck_root)' | base64 -d >\$D/balenaRootCA.crt
{ cat \$CA; echo; cat \$D/balenaRootCA.crt; echo; } | grep -v '^\$' >\$GOOD.tmp || true
nc=\$(grep -c '^-----BEGIN CERTIFICATE-----' \$GOOD.tmp || true) ne=\$(grep -c '^-----END CERTIFICATE-----' \$GOOD.tmp || true)
np=\$(openssl crl2pkcs7 -nocrl -certfile \$GOOD.tmp 2>/dev/null | openssl pkcs7 -print_certs -noout 2>/dev/null | grep -c '^subject' || true)
[ "\$nc" -ge 100 ] && [ "\$nc" = "\$np" ] && [ "\$nc" = "\$ne" ] || { echo "OBM_ERR CA bundle of the device is damaged (\$nc certificates, \$np parse), repair it first: update-ca-certificates --fresh"; exit 1; }
for u in $T_API/ping https://$(jq -r '.registryEndpoint // empty' "$WORK/target.json")/v2/; do
  [ "\$u" != https:///v2/ ] || continue
  n=0
  while :; do
    rc=0; curl -sS -m 20 --cacert \$GOOD.tmp -o /dev/null "\$u" 2>\$D/ca-check.log || rc=\$?
    [ \$rc -ne 0 ] || break
    case \$rc in 60 | 77) echo "OBM_ERR the device does not trust the certificate of \$u (curl \$rc)"; exit 1 ;; esac
    n=\$((n + 1)); [ \$n -lt 4 ] || { echo "OBM_ERR the device cannot reach \$u (curl \$rc)"; exit 1; }
    sleep 5
  done
done
[ "\$(df -Pk /mnt/state | awk 'NR==2 {print \$4}')" -ge 2048 ] || { echo "OBM_ERR less than 2 MiB free on /mnt/state, the CA bundle cannot be rewritten"; exit 1; }
mv \$GOOD.tmp \$GOOD; sync
echo "OBM_INFO CA check: \$nc certificates, API and registry trusted"
[ -f \$D/config.json.balenacloud ] || cp /mnt/boot/config.json \$D/config.json.balenacloud
chmod 600 \$D/config.json.balenacloud
CLEAN_DIR='$CLEAN_DIR'
if [ -n "\$CLEAN_DIR" ]; then
  echo '$(printf %s "$CLEAN_MATCH" | base64 | tr -d '\n')' | base64 -d >\$D/clean.match
  for c in /var/lib/docker/volumes/\${OLD}_*/_data/"\$CLEAN_DIR"; do
    [ -d "\$c" ] || continue
    # only files grep reports as matching are deleted, so a failed search deletes nothing. In the background with a line
    # every 10 s, see the backup below; the app keeps running. balenaOS' xargs has no -0: files with odd names stay
    n=\$(find "\$c" -type f | wc -l)
    ( find "\$c" -type f -exec grep -lE -f \$D/clean.match {} + | grep -E '^[A-Za-z0-9_./-]+\$' | xargs -r rm -f ) 2>\$D/clean.log &
    p=\$! w=0
    while kill -0 \$p 2>/dev/null; do [ \$((w % 10)) -ne 0 ] || echo OBM_TICK; sleep 1; w=\$((w + 1)); done
    wait \$p || echo "OBM_INFO cleaning \$CLEAN_DIR failed (\$D/clean.log)"
    echo "OBM_INFO \$CLEAN_DIR: \$n files, \$(find "\$c" -type f | wc -l) left after cleaning (\$w s)"
  done
fi
need=\$(du -sk /var/lib/docker/volumes/\${OLD}_*/_data 2>/dev/null | awk '{s+=\$1} END {print s+0}')
free=\$(df -Pk /mnt/data | awk 'NR==2 {print \$4}')
echo "OBM_INFO volumes \${need} KiB, free \${free} KiB"
[ "\$need" -lt \$((free - 204800)) ] || { echo "OBM_ERR not enough space on /mnt/data"; exit 1; }
# The app is stopped while its volumes are copied, about 13 min for 45000 small files (3 MiB of directory). Beyond about
# 150000 files in one directory the copy even fails: ext4 with small blocks says "No space left on device"
# A directory never shrinks when files are deleted, so the size only selects the ones to count
find /var/lib/docker/volumes/\${OLD}_*/_data -type d -size +2048k 2>/dev/null >\$D/large || true
while IFS= read -r d; do
  n=\$(find "\$d" -maxdepth 1 | wc -l)
  [ "\$n" -le 45000 ] || { echo "OBM_ERR too many files in \$d (\$n), clean it up first"; exit 1; }
done <\$D/large
# The backup (app stopped, volumes copied, app started) runs as its own unit: balenaCloud's SSH proxy closes a
# session after about 60 s without output, and an aborted session must not leave the app stopped. This session only
# waits for the unit and prints a line every 10 s.
cat >\$D/backup.sh <<'EOB'
D=/mnt/data/ob-migration
. \$D/backup.env
# write in small portions: a large backlog of dirty pages can stall the card until the hardware watchdog resets the device
r1=\$(sysctl -n vm.dirty_background_ratio) r2=\$(sysctl -n vm.dirty_ratio)
sysctl -w vm.dirty_background_bytes=1048576 vm.dirty_bytes=4194304 >/dev/null
ids=\$(balena-engine ps -q --filter label=io.balena.app-id=\$OLD)
[ -n "\$ids" ] && balena-engine stop \$ids >/dev/null
rc=0
for v in /var/lib/docker/volumes/\${OLD}_*; do
  [ -d "\$v/_data" ] || continue
  n=\${v##*/}; n=\${n#\${OLD}_}
  rm -rf \$D/volumes/\$n && cp -a "\$v/_data" \$D/volumes/\$n || rc=1
  echo "OBM_VOL \$n \$(du -sk \$D/volumes/\$n | cut -f1) KiB"
done
sync
[ -n "\$ids" ] && balena-engine start \$ids >/dev/null
sysctl -w vm.dirty_background_ratio=\$r1 vm.dirty_ratio=\$r2 >/dev/null
echo \$rc >\$D/backup.rc
EOB
echo "OLD=\$OLD" >\$D/backup.env
rm -f \$D/backup.rc \$D/backup.log
systemd-run --unit=ob-migration-backup-\$(date +%s) --description="openBalena migration: volume backup" \\
  /bin/sh -c "sh \$D/backup.sh >\$D/backup.log 2>&1" >/dev/null
w=0
while [ ! -f \$D/backup.rc ] && [ \$w -lt 360 ]; do echo OBM_TICK; sleep 10; w=\$((w + 1)); done
cat \$D/backup.log 2>/dev/null
[ "\$(cat \$D/backup.rc 2>/dev/null)" = 0 ] || { echo "OBM_ERR volume backup failed or timed out (\$D/backup.log)"; exit 1; }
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
  grep '^OBM_' <<<"$out" | grep -v '^OBM_TICK' | sed 's/^OBM_/    /' >&2 || true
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
      note "progress: /mnt/data/ob-migration/status (should end in 'done'; 'done-ca-broken': run"
      note "  update-ca-certificates --fresh on the host, see post-join.log)"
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
    read_cloud; read_target
    if [ -n "$SYNCED" ]; then
      [ -n "$T_APP_ID" ] || die "fleet $ORG/$FLEET is not on the target"
      jq -e '. == null or (.os_version == null and .api_heartbeat_state == "unknown")' <<<"${T_DEV:-null}" >/dev/null \
        || die "device is already on openBalena, left alone"
      prepare; exit 0
    fi
    summary; prepare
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
