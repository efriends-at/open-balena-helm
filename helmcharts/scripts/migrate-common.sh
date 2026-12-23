# Shared by migrate-device.sh and migrate-fleets.sh (sourced after their options are parsed: TLD, CA,
# OVERWRITE). Logins, API helpers, idempotent upserts and the release copy from balenaCloud.

die() { echo "error: $*" >&2; exit 1; }
info() { echo "==> $*" >&2; }
note() { echo "    $*" >&2; }

[ -n "$TLD" ] || die "--target <dnsTld> is required"
for t in curl jq balena base64; do command -v $t >/dev/null || die "$t is required"; done

CLOUD_API=${CLOUD_API:-https://api.balena-cloud.com}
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
# Retried up to 4 times: 429 always (nothing was done), network errors and 5xx only for GET.
req() {
  local side=$1 method=$2 path=$3 body=${4:-} base tok out code try
  local -a extra=()
  case $side in
    cloud) base=$CLOUD_API/v7; tok=$CLOUD_TOKEN ;;
    target) base=$T_API/v7; tok=$T_TOKEN ;;
    ui) base=$T_UI; tok=$T_TOKEN ;;
  esac
  [ "$side" != cloud ] && [ -n "$CA_BUNDLE" ] && extra+=(--cacert "$CA_BUNDLE")
  [ -n "$body" ] && extra+=(-H 'Content-Type: application/json' --data "$body")
  for try in 1 2 3 4 5; do
    if out=$(curl -sS -m 60 -X "$method" -H "Authorization: Bearer $tok" ${extra[@]+"${extra[@]}"} \
      -w $'\n%{http_code}' "$base/$(enc "$path")"); then code=${out##*$'\n'}; else code=000; fi
    case $method/$code in */429 | GET/000 | GET/5??) [ $try = 5 ] || { sleep $((try * try * 2)); continue; } ;; esac
    break
  done
  [ "$code" != 000 ] || die "$method $side $path failed"
  out=${out%$'\n'*}
  [ "$code" -lt 400 ] || die "$method $side $path -> HTTP $code: $out"
  printf '%s' "$out"
}
get() { req "$1" GET "$2" | jq -c '.d'; }

# ---------------------------------------------------------------- write helpers
# upsert <resource> <parent field> <parent id> <key field> <items [{key,value}]>
# Creates missing keys; a differing value is kept and listed unless OVERWRITE=1. DRY_RUN=1: only lists.
upsert() {
  local res=$1 pf=$2 pid=$3 kf=$4 items=$5 existing n i key value cur
  n=$(jq length <<<"$items")
  [ "$n" -gt 0 ] || return 0
  existing=$(get target "$res?\$filter=$pf eq $pid&\$select=id,$kf,value")
  for ((i = 0; i < n; i++)); do
    key=$(jq -r ".[$i].key" <<<"$items")
    value=$(jq -r ".[$i].value" <<<"$items")
    cur=$(jq -c --arg k "$key" --arg kf "$kf" 'map(select(.[$kf] == $k))[0] // empty' <<<"$existing")
    if [ -z "$cur" ] && [ -n "${DRY_RUN:-}" ]; then
      note "+ $res $key (would be created)"
    elif [ -z "$cur" ]; then
      req target POST "$res" "$(jq -nc --arg pf "$pf" --argjson pid "$pid" --arg kf "$kf" --arg k "$key" --arg v "$value" '{($pf): $pid, ($kf): $k, value: $v}')" >/dev/null
      note "+ $res $key"
    elif [ "$(jq -r .value <<<"$cur")" != "$value" ]; then
      if [ $OVERWRITE = 1 ] && [ -n "${DRY_RUN:-}" ]; then
        note "~ $res $key (would be overwritten)"
      elif [ $OVERWRITE = 1 ]; then
        req target PATCH "$res($(jq -r .id <<<"$cur"))" "$(jq -nc --arg v "$value" '{value: $v}')" >/dev/null
        note "~ $res $key (overwritten)"
      else
        note "! $res $key differs on the target, kept (use --overwrite)"
      fi
    fi
  done
}

target_service_id() { # <target app id> <service name>
  get target "service?\$select=id&\$filter=application eq $1 and service_name eq $(q "$2")" | jq -r '.[0].id // empty'
}

# ---------------------------------------------------------------- host OS releases
target_has_os() { # <device type slug> <version>
  [ "$(get target "release?\$select=id&\$filter=belongs_to__application/any(a:a/slug eq $(q "balena_os/$1")) and raw_version eq $(q "$2")" | jq length)" != 0 ]
}

# sync_os <version>: the dashboard's BalenaOS sync; runs one sync at a time, so never call it in parallel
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

# ---------------------------------------------------------------- release copy
# release_meta <cloud release id> <target release id>: version, variant, note, dates (created_at, start/end
# timestamp) and release tags as on balenaCloud.
# The version (semver) is set; the revision is always counted by the target API per fleet and version (not
# settable), so 1.0.0+rev302 on balenaCloud becomes 1.0.0+rev1 for the first copy of 1.0.0 in a fleet. The
# balenaCloud version with its revision is kept in the release tag balena-cloud-version.
# Repeatable; DRY_RUN=1: only lists. Fixes copies made before (they were all 0.0.0).
release_meta() {
  local crel=$1 rid=$2 c t sv csv tsv body tags
  c=$(get cloud "release($crel)?\$select=commit,semver_major,semver_minor,semver_patch,semver_prerelease,semver_build,revision,variant,note,created_at,start_timestamp,end_timestamp&\$expand=release_tag(\$select=tag_key,value)" | jq -c '.[0]')
  t=$(get target "release($rid)?\$select=semver_major,semver_minor,semver_patch,semver_prerelease,semver_build,revision,variant,note,created_at,start_timestamp,end_timestamp" | jq -c '.[0]')
  sv='"\(.semver_major).\(.semver_minor).\(.semver_patch)" + (if (.semver_prerelease // "") != "" then "-" + .semver_prerelease else "" end) + (if (.semver_build // "") != "" then "+" + .semver_build else "" end)'
  csv=$(jq -r "$sv" <<<"$c") tsv=$(jq -r "$sv" <<<"$t")
  body=$(jq -nc --argjson c "$c" --argjson t "$t" --arg csv "$csv" --arg tsv "$tsv" '
    (if $csv != $tsv then {semver: $csv} else {} end)
    + (if ($c.variant // "") != ($t.variant // "") then {variant: ($c.variant // "")} else {} end)
    + (if $c.note != null and $c.note != $t.note then {note: $c.note} else {} end)
    # dates: the release list and "created" show when it was built, not when it was copied
    + ([("created_at", "start_timestamp", "end_timestamp") as $k
        | select($c[$k] != null and (($c[$k] | .[0:19]) != (($t[$k] // "") | .[0:19]))) | {($k): $c[$k]}] | add // {})')
  if [ "$body" != "{}" ]; then
    local what
    what="$(jq -r 'keys | join(", ")' <<<"$body"): $tsv -> $csv, created $(jq -r '.created_at[0:10]' <<<"$c")"
    if [ -n "${DRY_RUN:-}" ]; then
      note "~ release $(jq -r '.commit[0:7]' <<<"$c") $what (would be set)"
    else
      req target PATCH "release($rid)" "$body" >/dev/null
      t=$(get target "release($rid)?\$select=raw_version,created_at" | jq -c '.[0]')
      note "~ release $(jq -r '.commit[0:7]' <<<"$c") $what -> $(jq -r '.raw_version + ", created " + .created_at[0:10]' <<<"$t")"
      [ "$(jq -r '.created_at[0:19]' <<<"$t")" = "$(jq -r '.created_at[0:19]' <<<"$c")" ] \
        || note "! created_at not taken by the target API (kept: $(jq -r .created_at <<<"$t"))"
    fi
  fi
  tags=$(jq -c --arg v "$csv" '[.release_tag[] | {key: .tag_key, value}]
    + (if .revision != null then [{key: "balena-cloud-version", value: ($v + (if ($v | contains("+")) then "." else "+" end) + "rev\(.revision)")}] else [] end)' <<<"$c")
  upsert release_tag release "$rid" tag_key "$tags"
}

# copy_release <cloud release id> <target app id> -> target release id on stdout
# Creates the balenaCloud release in the target fleet like `balena deploy` does (release, services, images, same
# commit), but copies the images with crane, byte for byte: manifest digests and image IDs stay the same, so devices
# that run the release already download nothing. Keeps the fleet's target if it had one (a fleet that tracks the
# latest release would jump to the copy). Returns the existing release if the commit is already there.
copy_release() {
  local crel=$1 app=$2 rel commit imgs n i im svc src hash sid new img_id dst prev me rid
  rel=$(get cloud "release($crel)?\$select=commit,composition" | jq -c '.[0]')
  commit=$(jq -r .commit <<<"$rel")
  rid=$(get target "release?\$select=id&\$filter=belongs_to__application eq $app and commit eq $(q "$commit") and status eq 'success'" | jq -r '.[0].id // empty')
  [ -z "$rid" ] || { note "= release ${commit:0:7} exists"; release_meta "$crel" "$rid"; echo "$rid"; return; }
  # leftover of an interrupted copy (status running/failed): remove it, then copy again
  for rid in $(get target "release?\$select=id&\$filter=belongs_to__application eq $app and commit eq $(q "$commit") and status ne 'success'" | jq -r '.[].id'); do
    req target DELETE "release($rid)" >/dev/null
    note "- unfinished copy of ${commit:0:7} removed (release id $rid)"
  done
  command -v crane >/dev/null || die "crane is required to copy releases (brew install crane)"
  imgs=$(get cloud "image?\$select=is_stored_at__image_location,content_hash,image_size&\$filter=release_image/any(ri:ri/is_part_of__release eq $crel)&\$expand=is_a_build_of__service(\$select=service_name)" \
    | jq -c 'map({svc: .is_a_build_of__service[0].service_name, loc: .is_stored_at__image_location, hash: .content_hash, size: .image_size})')
  n=$(jq length <<<"$imgs")
  [ "$n" -gt 0 ] || die "release $commit has no images on balenaCloud"
  jq -e 'all(.[]; .hash != null and .loc != null)' <<<"$imgs" >/dev/null || die "release $commit has images without digest on balenaCloud"
  info "copy release $commit ($n image(s)) from balenaCloud"
  prev=$(get target "application($app)?\$select=should_track_latest_release&\$expand=should_be_running__release(\$select=id)" | jq -c '.[0]')
  me=$(curl -sS -m 60 ${CA_BUNDLE:+--cacert "$CA_BUNDLE"} -H "Authorization: Bearer $T_TOKEN" "$T_API/user/v1/whoami" | jq -r '.id // empty')
  [ -n "$me" ] || die "could not read the target user (whoami)"
  rid=$(req target POST release "$(jq -nc --argjson a "$app" --argjson u "$me" --arg c "$commit" --argjson comp "$(jq -c '.composition // {}' <<<"$rel")" --arg t "$(date -u +%FT%TZ)" \
    '{belongs_to__application: $a, is_created_by__user: $u, commit: $c, composition: $comp, status: "running", source: "local", start_timestamp: $t}')" | jq -r .id)
  mkdir -p "$WORK/docker"
  for ((i = 0; i < n; i++)); do
    im=$(jq -c ".[$i]" <<<"$imgs")
    svc=$(jq -r .svc <<<"$im") src=$(jq -r .loc <<<"$im") hash=$(jq -r .hash <<<"$im")
    sid=$(target_service_id "$app" "$svc")
    [ -n "$sid" ] || sid=$(req target POST service "$(jq -nc --argjson a "$app" --arg s "$svc" '{application: $a, service_name: $s}')" | jq -r .id)
    new=$(req target POST image "$(jq -nc --argjson s "$sid" --arg t "$(date -u +%FT%TZ)" '{is_a_build_of__service: $s, status: "running", start_timestamp: $t}')")
    img_id=$(jq -r .id <<<"$new") dst=$(jq -r .is_stored_at__image_location <<<"$new")
    req target POST release_image "{\"image\":$img_id,\"is_part_of__release\":$rid}" >/dev/null
    # registry tokens of both sides, only for this crane call
    jq -n --arg sh "${src%%/*}" --arg st "$(regtoken cloud "${src%%/*}" "${src#*/}" pull)" \
          --arg dh "${dst%%/*}" --arg dt "$(regtoken target "${dst%%/*}" "${dst#*/}" push,pull)" \
      '{auths: {($sh): {registrytoken: $st}, ($dh): {registrytoken: $dt}}}' >"$WORK/docker/config.json"
    # crane first tries a cross-repository mount, which cannot work between two registries ("retrying without mount")
    # one blob at a time by default: the registry buffers uploads to S3 in memory (OOM with crane's default)
    DOCKER_CONFIG=$WORK/docker crane copy --jobs "${CRANE_JOBS:-1}" "$src@$hash" "$dst:latest" >"$WORK/crane.log" 2>&1 \
      || { grep -v 'retrying without mount' "$WORK/crane.log" | tail -5 >&2; die "crane copy of $svc failed"; }
    [ "$(DOCKER_CONFIG=$WORK/docker crane digest "$dst:latest")" = "$hash" ] || die "$svc: digest on the target differs from $hash"
    rm -f "$WORK/docker/config.json"
    req target PATCH "image($img_id)" "$(jq -nc --arg h "$hash" --arg z "$(jq -r .size <<<"$im")" --arg t "$(date -u +%FT%TZ)" \
      '{status: "success", content_hash: $h, image_size: $z, push_timestamp: $t, end_timestamp: $t, dockerfile: ""}')" >/dev/null
    note "+ $svc: $hash -> $dst"
  done
  req target PATCH "release($rid)" "$(jq -nc --arg t "$(date -u +%FT%TZ)" '{status: "success", end_timestamp: $t}')" >/dev/null
  note "+ release ${commit:0:7} (id $rid)"
  release_meta "$crel" "$rid"
  # the copy must not move a fleet that already had a release (a fleet tracking latest jumps to it)
  local was now
  was=$(jq -r '.should_be_running__release[0].id // empty' <<<"$prev")
  now=$(get target "application($app)?\$select=id&\$expand=should_be_running__release(\$select=id)" | jq -r '.[0].should_be_running__release[0].id // empty')
  if [ -n "$was" ] && [ "$now" != "$was" ]; then
    req target PATCH "application($app)" "{\"should_be_running__release\":$was}" >/dev/null
    req target PATCH "application($app)" "{\"should_track_latest_release\":$(jq .should_track_latest_release <<<"$prev")}" >/dev/null
    note "= fleet target kept (release id $was)"
  fi
  echo "$rid"
}

regtoken() { # <cloud|target> <registry host> <repository> <actions> -> registry bearer token
  local api tok
  local -a extra=()
  case $1 in cloud) api=$CLOUD_API tok=$CLOUD_TOKEN ;; target) api=$T_API tok=$T_TOKEN; [ -n "$CA_BUNDLE" ] && extra+=(--cacert "$CA_BUNDLE") ;; esac
  curl -sS -m 60 --fail ${extra[@]+"${extra[@]}"} -H "Authorization: Bearer $tok" \
    "$api/auth/v1/token?service=$2&scope=repository:$3:$4" | jq -r '.token // empty'
}
