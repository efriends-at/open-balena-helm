#!/usr/bin/env bash
# Prepare an openBalena install of these charts for moving balenaCloud fleets: fleets, releases and fleet
# settings. Repeatable: run `sync` again while devices are being moved (migrate-device.sh) to bring over new
# releases, new fleets and new settings.
#
#   migrate-fleets.sh plan --target <dnsTld> [options]   # read only: what sync would do
#   migrate-fleets.sh sync --target <dnsTld> [options]
#   migrate-fleets.sh plan-devices    --fleet <name> --target <dnsTld> [options]   # read only
#   migrate-fleets.sh prepare-devices --fleet <name> --target <dnsTld> [options]
#
# prepare-devices: `sync` of the fleet, then `migrate-device.sh prepare` for each of its devices (register, name, note,
#   device variables and tags, pin, OS and Supervisor release). openBalena side only: the devices stay on balenaCloud
#   until `migrate-device.sh run <uuid>`, which prepares again and so also brings settings added since then.
#   Skipped: devices already on openBalena, already prepared ones (--refresh: again), devices that never
#   reported an OS or Supervisor version, devices registered in another fleet of the target.
#   Interrupted or partly failed: run it again, it continues with the missing devices.
#
# Options:
#   --org <handle>        target organization (default: the only one besides balena_os)
#   --cloud-org <handle>  only fleets of this balenaCloud organization (default: all fleets of the login)
#   --fleet <name>        only this fleet (repeatable)
#   --ca <file>           CA bundle for the target (private openBalena CA); system CAs are added
#   --overwrite           replace fleet variables/tags whose value differs on the target
#   --no-release-copy     fleets and settings only
#   --release-meta-only   releases already on the target: version, variant, note and tags as on balenaCloud
#                         (copies made before had 0.0.0). Copies nothing, changes no fleet or setting.
#   --jobs <n>            prepare-devices: devices at the same time (default 4)
#   --limit <n>           prepare-devices: at most n devices, to try it or go in batches
#   --refresh             prepare-devices: also devices that are prepared already
#   --yes                 prepare-devices: do not ask before preparing the devices
#
# Per balenaCloud fleet:
#   - creates the fleet on the target (same name and device type) if it is missing. A fleet whose device type the
#     target does not offer (contractAllowlist) is skipped and listed at the end; that is not an error (exit 0).
#   - copies every release a device of the fleet runs or is pinned to, the newest release and the fleet's
#     target release, with crane (same digests, see copy_release in migrate-common.sh). Devices then download
#     nothing when migrate-device.sh moves them. Releases already on the target are skipped.
#   - never changes the release target of a fleet that has one on the target. A fleet without one gets the
#     copy of the balenaCloud target.
#   - creates missing fleet environment and configuration variables, services, service variables and tags.
#     Values that differ on the target are kept and listed (--overwrite replaces them). Nothing is deleted.
# Device settings, the device registration and the OS/Supervisor releases are per device: migrate-device.sh.
# Logins: as migrate-device.sh (login-cloud.sh, login-openbalena.sh). Needs crane for the release copy.
set -euo pipefail
die() { echo "error: $*" >&2; exit 1; }

[ $# -ge 1 ] || { sed -n '2,43p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
CMD=$1; shift
case "$CMD" in plan|sync|plan-devices|prepare-devices) ;; *) die "unknown command $CMD" ;; esac

TLD="" ORG="" CLOUD_ORG="" CA="" OVERWRITE=0 COPY_RELEASE=1 DRY_RUN="" META_ONLY=0 JOBS=4 LIMIT=0 REFRESH=0 YES=0 DEVICES=0
FLEETS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --target) TLD=$2; shift 2 ;;
    --org) ORG=$2; shift 2 ;;
    --cloud-org) CLOUD_ORG=$2; shift 2 ;;
    --fleet) FLEETS+=("$2"); shift 2 ;;
    --ca) CA=$2; shift 2 ;;
    --overwrite) OVERWRITE=1; shift ;;
    --no-release-copy) COPY_RELEASE=0; shift ;;
    --release-meta-only) META_ONLY=1; shift ;;
    --jobs) JOBS=$2; shift 2 ;;
    --limit) LIMIT=$2; shift 2 ;;
    --refresh) REFRESH=1; shift ;;
    --yes) YES=1; shift ;;
    *) die "unknown option $1" ;;
  esac
done
case "$CMD" in
  *-devices)
    DEVICES=1
    [ ${#FLEETS[@]} = 1 ] || die "$CMD needs exactly one --fleet <name>"
    [ $META_ONLY = 0 ] || die "--release-meta-only is for plan and sync"
    [[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || die "--jobs needs a number"
    [[ "$LIMIT" =~ ^[0-9]+$ ]] || die "--limit needs a number" ;;
esac
. "$(dirname "$0")/migrate-common.sh"
case "$CMD" in plan*) DRY_RUN=1 ;; esac
[ -n "$DRY_RUN" ] || [ $COPY_RELEASE = 0 ] || [ $META_ONLY = 1 ] || command -v crane >/dev/null || die "crane is required (brew install crane), or pass --no-release-copy"

# ---------------------------------------------------------------- target organization
if [ -z "$ORG" ]; then
  ORG=$(get target "organization?\$select=handle&\$filter=handle ne 'balena_os'" | jq -r 'if length == 1 then .[0].handle else empty end')
  [ -n "$ORG" ] || die "several organizations on the target: pass --org"
fi
T_ORG_ID=$(get target "organization?\$select=id&\$filter=handle eq $(q "$ORG")" | jq -r '.[0].id // empty')
[ -n "$T_ORG_ID" ] || die "organization $ORG not found on the target"

# ---------------------------------------------------------------- balenaCloud fleets
filter="is_host eq false and is_of__class eq 'fleet'"
[ -z "$CLOUD_ORG" ] || filter+=" and organization/any(o:o/handle eq $(q "$CLOUD_ORG"))"
C_APPS=$(get cloud "application?\$select=id,app_name&\$filter=$filter&\$expand=is_for__device_type(\$select=slug),should_be_running__release(\$select=id,commit),organization(\$select=handle)" \
  | jq -c 'sort_by(.app_name) | map({id, name: .app_name, org: .organization[0].handle, dt: .is_for__device_type[0].slug, target: .should_be_running__release[0]})
           | map(select(.org != null))')  # fleets of foreign organizations (public fleets) have no readable organization
if [ ${#FLEETS[@]} -gt 0 ]; then
  C_APPS=$(jq -c --args '[.[] | select(.name as $n | $ARGS.positional | index($n))]' "${FLEETS[@]}" <<<"$C_APPS")
  for f in "${FLEETS[@]}"; do jq -e --arg n "$f" 'any(.[]; .name == $n)' <<<"$C_APPS" >/dev/null || die "fleet $f not found on balenaCloud"; done
fi
info "balenaCloud: $(jq length <<<"$C_APPS") fleet(s) -> $ORG on $TLD${DRY_RUN:+ (plan, nothing is changed)}"
jq -e 'map(.name | ascii_downcase) | group_by(.) | all(length == 1)' <<<"$C_APPS" >/dev/null \
  || die "fleet names repeat across balenaCloud organizations ($(jq -r 'map(.org) | group_by(.) | map("\(.[0]): \(length)") | join(", ")' <<<"$C_APPS")): pass --cloud-org"

# ---------------------------------------------------------------- one fleet
# releases to copy, as JSON [{id, commit, devices}]: in use (running or pinned), newest, target (last)
cloud_releases() { # <cloud app id> <target release id>
  local devs newest
  devs=$(get cloud "device?\$select=is_running__release,is_pinned_on__release&\$filter=belongs_to__application eq $1" \
    | jq -c '[.[] | [.is_running__release.__id, .is_pinned_on__release.__id] | map(select(. != null)) | unique[]] | group_by(.) | map({id: .[0], devices: length})')
  newest=$(get cloud "release?\$select=id&\$filter=belongs_to__application eq $1 and status eq 'success'&\$orderby=created_at desc&\$top=1" | jq -c '.[0].id // empty')
  jq -c --argjson n "${newest:-null}" --argjson t "${2:-null}" \
    '(. + ([$n, $t] | map(select(. != null) | {id: ., devices: 0})))
     | group_by(.id) | map({id: .[0].id, devices: (map(.devices) | max)})
     | sort_by(.id == $t, .id)' <<<"$devs"
}

sync_fleet() { # <cloud app json>; returns 2 if the fleet is skipped (device type not offered)
  local app name dt cid ctarget tapp tdt ttarget rels n i r rid commits svc sid tt
  app=$1
  name=$(jq -r .name <<<"$app") dt=$(jq -r .dt <<<"$app") cid=$(jq -r .id <<<"$app")
  ctarget=$(jq -r '.target.id // empty' <<<"$app")
  info "$name ($(jq -r .org <<<"$app")/$name, $dt)"

  tapp=$(get target "application?\$select=id,should_track_latest_release&\$filter=app_name eq $(q "$name") and organization eq $T_ORG_ID&\$expand=is_for__device_type(\$select=slug),should_be_running__release(\$select=id,commit)" | jq -c '.[0] // empty')
  T_APP_ID=$(jq -r '.id // empty' <<<"${tapp:-null}")
  ttarget=$(jq -r '.should_be_running__release[0].commit // empty' <<<"${tapp:-null}")
  if [ $META_ONLY = 1 ]; then
    [ -n "$T_APP_ID" ] || { note "- not on the target, skipped"; return 0; }
  elif [ -z "$T_APP_ID" ]; then
    T_DT_ID=$(get target "device_type?\$select=id&\$filter=slug eq $(q "$dt")" | jq -r '.[0].id // empty')
    [ -n "$T_DT_ID" ] || { note "- device type $dt not offered by the target (contractAllowlist), fleet skipped"; return 2; }
    if [ -n "${DRY_RUN:-}" ]; then
      note "+ fleet $ORG/$name (would be created)"
    else
      T_APP_ID=$(req target POST application "$(jq -nc --arg n "$name" --argjson o "$T_ORG_ID" --argjson d "$T_DT_ID" '{app_name: $n, organization: $o, is_for__device_type: $d}')" | jq -r .id)
      note "+ fleet $ORG/$name (id $T_APP_ID)"
    fi
  else
    tdt=$(jq -r '.is_for__device_type[0].slug' <<<"$tapp")
    [ "$tdt" = "$dt" ] || note "! device type differs: target $tdt, balenaCloud $dt"
  fi

  # settings (fleet level); on a fleet that does not exist yet (plan) everything is new
  local env cfg tags svcs
  [ $META_ONLY = 1 ] || {
  env=$(get cloud "application_environment_variable?\$filter=application eq $cid&\$select=name,value" | jq -c 'map({key:.name,value})')
  cfg=$(get cloud "application_config_variable?\$filter=application eq $cid&\$select=name,value" | jq -c 'map({key:.name,value})')
  tags=$(get cloud "application_tag?\$filter=application eq $cid&\$select=tag_key,value" | jq -c 'map({key:.tag_key,value})')
  svcs=$(get cloud "service?\$filter=application eq $cid&\$select=service_name&\$expand=service_environment_variable(\$select=name,value)" \
    | jq -c 'map({name: .service_name, vars: (.service_environment_variable | map({key:.name,value}))})')
  if [ -z "$T_APP_ID" ]; then
    note "+ $(jq length <<<"$env") env, $(jq length <<<"$cfg") config, $(jq length <<<"$tags") tags, $(jq length <<<"$svcs") services with $(jq '[.[].vars[]] | length' <<<"$svcs") service vars"
  else
    upsert application_environment_variable application "$T_APP_ID" name "$env"
    upsert application_config_variable application "$T_APP_ID" name "$cfg"
    upsert application_tag application "$T_APP_ID" tag_key "$tags"
    for svc in $(jq -r '.[].name' <<<"$svcs"); do
      sid=$(target_service_id "$T_APP_ID" "$svc")
      if [ -z "$sid" ]; then
        if [ -n "${DRY_RUN:-}" ]; then
          note "+ service $svc (would be created, $(jq --arg s "$svc" '.[] | select(.name == $s) | .vars | length' <<<"$svcs") vars)"; continue
        fi
        sid=$(req target POST service "$(jq -nc --argjson a "$T_APP_ID" --arg s "$svc" '{application: $a, service_name: $s}')" | jq -r .id)
        note "+ service $svc"
      fi
      upsert service_environment_variable service "$sid" name "$(jq -c --arg s "$svc" '.[] | select(.name == $s) | .vars' <<<"$svcs")"
    done
  fi
  }

  # releases
  [ $COPY_RELEASE = 1 ] || return 0
  rels=$(cloud_releases "$cid" "$ctarget")
  n=$(jq length <<<"$rels")
  [ "$n" -gt 0 ] || { note "= no release on balenaCloud"; return 0; }
  # by id: devices can run a release of another fleet; releases balenaCloud deleted are not returned
  commits=$(get cloud "release?\$select=id,commit&\$filter=status eq 'success' and id in ($(jq -r 'map(.id) | join(",")' <<<"$rels"))" | jq -c 'map({(.id|tostring): .commit}) | add // {}')
  local have=0 missing=() failed=0 gone=0 gone_devices=0
  for ((i = 0; i < n; i++)); do
    r=$(jq -c ".[$i]" <<<"$rels")
    local id commit devices
    id=$(jq -r .id <<<"$r") devices=$(jq -r .devices <<<"$r")
    commit=$(jq -r --arg i "$id" '.[$i] // empty' <<<"$commits")
    [ -n "$commit" ] || { gone=$((gone + 1)) gone_devices=$((gone_devices + devices)); continue; }
    local trid=""
    [ -z "$T_APP_ID" ] || trid=$(get target "release?\$select=id&\$filter=belongs_to__application eq $T_APP_ID and commit eq $(q "$commit") and status eq 'success'" | jq -r '.[0].id // empty')
    if [ -n "$trid" ]; then
      have=$((have + 1)); release_meta "$id" "$trid"; continue
    fi
    missing+=("${commit:0:7}")
    [ -z "${DRY_RUN:-}" ] && [ $META_ONLY = 0 ] || continue
    note "copy ${commit:0:7} ($devices device(s)$([ "$id" = "$ctarget" ] && echo ", fleet target"))"
    # one failing release (e.g. an old one without digests) must not stop the others
    set +e
    rid=$(set -e; copy_release "$id" "$T_APP_ID")
    [ $? = 0 ] || { failed=$((failed + 1)); note "! copy of ${commit:0:7} failed"; }
    set -e
  done
  [ $gone = 0 ] || note "! $gone release(s) used by $gone_devices device(s) no longer exist on balenaCloud (deleted): those devices get the fleet's release"
  note "= releases: $have on the target, ${#missing[@]} $([ $META_ONLY = 1 ] && echo "not copied (--release-meta-only)" || { [ -n "${DRY_RUN:-}" ] && echo "to copy" || echo copied; })${missing[*]+ (${missing[*]})}$([ $failed = 0 ] || echo ", $failed FAILED")"
  [ $META_ONLY = 0 ] || return 0

  # release target: only for a fleet that has none on the target
  local ccommit
  ccommit=$(jq -r --arg i "${ctarget:-x}" '.[$i] // empty' <<<"$commits")
  if [ -n "$ttarget" ]; then
    note "= fleet target ${ttarget:0:7} kept$([ "$ttarget" = "$ccommit" ] || echo " (balenaCloud: ${ccommit:0:7})")"
  elif [ -n "$ccommit" ]; then
    if [ -n "${DRY_RUN:-}" ]; then
      note "+ fleet target ${ccommit:0:7} (balenaCloud's)"
    else
      tt=$(get target "release?\$select=id&\$filter=belongs_to__application eq $T_APP_ID and commit eq $(q "$ccommit") and status eq 'success'" | jq -r '.[0].id // empty')
      if [ -n "$tt" ]; then
        [ "$(get target "application($T_APP_ID)?\$select=id&\$expand=should_be_running__release(\$select=id)" | jq -r '.[0].should_be_running__release[0].id // empty')" = "$tt" ] \
          || req target PATCH "application($T_APP_ID)" "{\"should_be_running__release\":$tt}" >/dev/null
        note "+ fleet target ${ccommit:0:7} (balenaCloud's)"
      fi
    fi
  fi
  [ $failed = 0 ]
}

# ---------------------------------------------------------------- devices of a fleet
# one device, called by xargs: prints one line (and warnings), leaves ok/<uuid> or failed/<uuid>
prepare_one='
  uuid=$1 name=$(cat "$DIR/name/$1")
  if "$DEVICE_SH" prepare "$@" </dev/null >"$DIR/log/$uuid" 2>&1; then r=ok; else r=failed; fi
  mv "$DIR/log/$uuid" "$DIR/$r/$uuid"
  n=$(ls "$DIR/ok" "$DIR/failed" | grep -c "^[0-9a-f]")
  if [ $r = ok ]; then echo "    [$n/$TOTAL] ok $name $uuid"; grep "^ *!" "$DIR/ok/$uuid" | sed "s/^ */        /"
  else echo "    [$n/$TOTAL] FAILED $name $uuid: $( (grep "^error:" "$DIR/failed/$uuid" || grep -v "^ *$" "$DIR/failed/$uuid") | tail -1 | cut -c1-300)"; fi
  exit 0'

prepare_devices() { # <cloud app json>
  local app=$1 name cid org c t todo n v dt bad ok failed
  name=$(jq -r .name <<<"$app") cid=$(jq -r .id <<<"$app")
  export DIR=$WORK/devices
  mkdir -p "$DIR"/{name,log,ok,failed,shared}
  info "devices of $name"
  # files, not variables: thousands of devices exceed the argument limit
  get cloud "device?\$select=uuid,device_name,os_version,supervisor_version&\$filter=belongs_to__application eq $cid&\$expand=is_of__device_type(\$select=slug)&\$orderby=device_name asc" >"$DIR/cloud.json"
  # no fleet filter: a device can be registered in another fleet of the target
  get target "device?\$select=uuid,os_version,api_heartbeat_state&\$expand=belongs_to__application(\$select=slug,app_name),should_be_managed_by__release(\$select=id)" >"$DIR/target.json"
  # prepared = has a Supervisor target, the last step of migrate-device.sh prepare
  jq -c --slurpfile t "$DIR/target.json" --arg slug "$(tr '[:upper:]' '[:lower:]' <<<"$ORG/$name")" --argjson refresh $REFRESH '
    ($t[0] | map({key: .uuid, value: .}) | from_entries) as $t
    | map(. + {dt: .is_of__device_type[0].slug, os: ((.os_version // "") | sub("^balenaOS "; "")), t: $t[.uuid]}
      | .state = (if .t != null and (.t.os_version != null or .t.api_heartbeat_state != "unknown") then "moved"
          elif .t != null and .t.belongs_to__application[0].slug != $slug then "other"
          elif .os == "" or (.supervisor_version // "") == "" then "noversion"
          elif .t != null and (.t.should_be_managed_by__release | length) > 0 and $refresh == 0 then "prepared"
          else "todo" end))' "$DIR/cloud.json" >"$DIR/all.json"
  c() { jq --arg s "$1" 'map(select(.state == $s)) | length' "$DIR/all.json"; }
  note "$(jq length "$DIR/all.json") on balenaCloud: $(c todo) to prepare, $(c prepared) prepared already, $(c moved) already on openBalena, $(c noversion) without OS/Supervisor version, $(c other) in another fleet of the target"
  jq -r '.[] | select(.state == "noversion" or .state == "other") | "    - skipped: \(.device_name) \(.uuid) (\(if .state == "other" then "registered in " + .t.belongs_to__application[0].slug else "never reported a version" end))"' "$DIR/all.json" >&2
  jq -c --argjson l "$LIMIT" 'map(select(.state == "todo")) | if $l > 0 then .[:$l] else . end' "$DIR/all.json" >"$DIR/todo.json"
  todo=$(jq length "$DIR/todo.json")
  [ "$LIMIT" = 0 ] || note "limited to $todo device(s) (--limit)"
  [ "$todo" -gt 0 ] || return 0

  # host OS releases, one sync per version (all device types)
  get target "release?\$select=raw_version&\$filter=belongs_to__application/any(a:startswith(a/slug,'balena_os/'))&\$expand=belongs_to__application(\$select=slug)" \
    | jq -c 'map("\(.belongs_to__application[0].slug | sub("^balena_os/"; "")) \(.raw_version)")' >"$DIR/os.json"
  jq -r --slurpfile h "$DIR/os.json" '($h[0] | map({key: ., value: 1}) | from_entries) as $h | map(select($h["\(.dt) \(.os)"] == null) | .os) | group_by(.)[] | "\(.[0]) \(length)"' "$DIR/todo.json" >"$DIR/os-missing"
  if [ -n "$DRY_RUN" ]; then
    while read -r v n; do note "+ balenaOS $v would be synced ($n device(s))"; done <"$DIR/os-missing"
    return 0
  fi
  if [ $YES != 1 ]; then
    { : </dev/tty; } 2>/dev/null || die "no terminal to ask on: pass --yes"
    read -r -p "Prepare $todo device(s) of $name on $TLD now (they stay on balenaCloud)? [y/N] " v </dev/tty || v=""
    [ "$v" = y ] || [ "$v" = Y ] || die "aborted"
  fi
  while read -r v n; do
    info "BalenaOS sync of $v ($n device(s))"
    # a version the catalog no longer has must not stop the others; its devices fail below, before they are registered
    (sync_os "$v") </dev/null || note "! balenaOS $v could not be synced"
  done <"$DIR/os-missing"
  : >"$DIR/uuids"
  while IFS=$'\t' read -r v dt n name; do
    printf '%s' "$name" >"$DIR/name/$v"
    if grep -q "^$(sed 's/[.]/\\./g' <<<"$n") " "$DIR/os-missing" && ! target_has_os "$dt" "$n"; then
      echo "error: balenaOS $n for $dt could not be synced" >"$DIR/failed/$v"
      note "FAILED $name $v: balenaOS $n for $dt is not on the target"
    else
      echo "$v" >>"$DIR/uuids"
    fi
  done < <(jq -r '.[] | [.uuid, .dt, .os, .device_name] | @tsv' "$DIR/todo.json")

  info "preparing $(wc -l <"$DIR/uuids" | tr -d ' ') device(s), $JOBS at a time"
  local -a opts=(--target "$TLD" --org "$ORG" --fleet-synced "$DIR/shared")
  [ -z "$CA" ] || opts+=(--ca "$CA")
  [ $OVERWRITE = 0 ] || opts+=(--overwrite)
  [ $COPY_RELEASE = 1 ] || opts+=(--no-release-copy)
  export TOTAL=$todo DEVICE_SH
  DEVICE_SH=$(cd "$(dirname "$0")" && pwd)/migrate-device.sh
  xargs -P "$JOBS" -I '{}' bash -c "$prepare_one" prepare '{}' "${opts[@]}" <"$DIR/uuids" >&2
  ok=$(find "$DIR/ok" -type f | wc -l | tr -d ' ') failed=$(find "$DIR/failed" -type f | wc -l | tr -d ' ')
  info "$ok device(s) prepared, $failed failed"
  [ "$failed" = 0 ]
}

# ---------------------------------------------------------------- main
failed=() skipped=()
for ((k = 0; k < $(jq length <<<"$C_APPS"); k++)); do
  a=$(jq -c ".[$k]" <<<"$C_APPS")
  # each fleet in its own subshell: an error in one fleet is reported and the next one runs
  set +e
  (set -e; sync_fleet "$a")
  rc=$?
  set -e
  case $rc in
    0) ;;
    2) skipped+=("$(jq -r .name <<<"$a")") ;;
    *) failed+=("$(jq -r .name <<<"$a")") ;;
  esac
  [ $DEVICES = 1 ] && [ $rc != 2 ] || continue
  # also after an error above (e.g. one release that cannot be copied): only its devices fail then
  set +e
  (set -e; trap - EXIT; prepare_devices "$a")
  rc=$?
  set -e
  [ $rc = 0 ] || [ ${#failed[@]} -gt 0 ] || failed+=("$(jq -r .name <<<"$a")")
done
echo >&2
[ ${#skipped[@]} = 0 ] || info "skipped (device type not offered by the target): ${skipped[*]}"
if [ ${#failed[@]} -gt 0 ]; then
  info "done with errors in: ${failed[*]} (run again to retry)"; exit 1
fi
info "done${DRY_RUN:+ (plan only, nothing changed)}"
