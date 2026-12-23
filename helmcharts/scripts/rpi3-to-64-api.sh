#!/usr/bin/env bash
# API side of moving a Raspberry Pi 3 or Zero 2 W from balenaOS raspberrypi3 (32-bit) to 64-bit, the device side being
# migrate-rpi3-to-64.sh (runs on the device). The API never changes a device type by itself, and its rules only accept
# the three fields together (the Supervisor release must match the type's architecture, the host OS release the type),
# so `switch` sets them in one PATCH:
#   is_of__device_type             raspberrypi3-64, or raspberrypi0-2w-64 for a Zero 2 W (told apart by the memory the
#                                  device reports, 512 MB or 1 GB; --device-type to say it yourself)
#   should_be_managed_by__release  aarch64-supervisor release of the version the device runs (never a downgrade)
#   should_be_operated_by__release balena_os/<device type> release of --os-version
#
#   rpi3-to-64-api.sh plan     <uuid> --target <dnsTld> [--ca <file>] [--device-type <type>] [--os-version <v>]
#   rpi3-to-64-api.sh switch   <uuid> --target <dnsTld> [--ca <file>] [--device-type <type>] [--os-version <v>]
#   rpi3-to-64-api.sh rollback <uuid> --target <dnsTld> [--ca <file>] --os-version <32-bit version, e.g. 6.7.7>
#   rpi3-to-64-api.sh logs     <uuid> --target <dnsTld> [--ca <file>] [--dir <dir>]
#
# --os-version: default is the image migrate-rpi3-to-64.sh writes (raspberrypi3-64 6.10.24+rev2,
# raspberrypi0-2w-64 6.10.24+rev1).
# plan only reads and prints what switch would set (and the current values, for the record).
# logs downloads the device's log bundle (/mnt/data/migrate64-logs/bundle.tar.gz, refreshed by every run of
# migrate-rpi3-to-64.sh) through the dashboard's file transfer and unpacks it into <dir>/<device name>_<uuid>/
# (default dir: ./rpi3-64-logs), together with api.txt (the device in the API now). Repeatable: files are replaced.
# Login: helmcharts/scripts/login-openbalena.sh <dnsTld> [--ca <ca>]
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }
info() { echo "==> $*" >&2; }

CMD=${1:-}; UUID=${2:-}
[ -n "$CMD" ] && [ -n "$UUID" ] || die "usage: $0 plan|switch|rollback|logs <uuid> --target <dnsTld> [--ca <file>] [--device-type <type>] [--os-version <v>] [--dir <dir>]"
shift 2
TLD=""; CA=""; OS_VERSION=""; DT=""; DIR=./rpi3-64-logs
while [ $# -gt 0 ]; do
  case "$1" in
    --target) TLD=$2; shift 2 ;;
    --ca) CA=$2; shift 2 ;;
    --os-version) OS_VERSION=$2; shift 2 ;;
    --device-type) DT=$2; shift 2 ;;
    --dir) DIR=$2; shift 2 ;;
    *) die "unknown option $1" ;;
  esac
done
[ -n "$TLD" ] || die "--target <dnsTld> is required"
case "$CMD" in
  plan|switch) ARCH=aarch64
    case "$DT" in ""|raspberrypi3-64|raspberrypi0-2w-64) ;; *) die "--device-type is raspberrypi3-64 or raspberrypi0-2w-64" ;; esac ;;
  logs) ;;
  rollback) DT=raspberrypi3; ARCH=armv7hf; [ -n "$OS_VERSION" ] || die "rollback needs --os-version (the 32-bit OS, e.g. 6.7.7)" ;;
  *) die "unknown command $CMD" ;;
esac
for t in curl jq tar; do command -v $t >/dev/null || die "$t is required"; done

DATA_DIR=${TARGET_DATA_DIR:-$HOME/.balena-$TLD}
[ -s "$DATA_DIR/token" ] || die "not logged in ($DATA_DIR). Run: $(dirname "$0")/login-openbalena.sh $TLD${CA:+ --ca $CA}"
TOKEN=$(cat "$DATA_DIR/token")
API=https://api.$TLD/v7
trap 'rm -f "${BUNDLE:-}" "${TGZ:-}"' EXIT
CURL=(curl -sS -m 60 -H "Authorization: Bearer $TOKEN")
if [ -n "$CA" ]; then
  [ -f "$CA" ] || die "CA file $CA not found"
  BUNDLE=$(mktemp)
  { for f in /etc/ssl/cert.pem /etc/ssl/certs/ca-certificates.crt; do [ -f $f ] && cat $f; done; cat "$CA"; } >"$BUNDLE"
  CURL+=(--cacert "$BUNDLE")
fi

enc() { printf '%s' "$1" | sed -e 's/%/%25/g' -e 's/ /%20/g' -e "s/'/%27/g" -e 's/#/%23/g' -e 's/+/%2B/g'; }
req() { # <METHOD> <path> [body]
  local out code
  out=$("${CURL[@]}" -X "$1" ${3:+-H 'Content-Type: application/json' --data "$3"} -w $'\n%{http_code}' "$API/$(enc "$2")") \
    || die "$1 $2 failed"
  code=${out##*$'\n'}; out=${out%$'\n'*}
  [ "$code" -lt 400 ] || die "$1 $2 -> HTTP $code: $out"
  printf '%s' "$out"
}
get() { req GET "$1" | jq -c '.d'; }
one() { # <what> <json array> -> id
  [ "$(jq length <<<"$2")" = 1 ] || die "$1: expected exactly one match, got $(jq -c 'map(.id)' <<<"$2")"
  jq -r '.[0].id' <<<"$2"
}

DEV=$(get "device?\$filter=uuid eq '$UUID'&\$select=id,device_name,os_version,supervisor_version,is_online,memory_total&\$expand=is_of__device_type(\$select=id,slug),should_be_managed_by__release(\$select=id,raw_version),should_be_operated_by__release(\$select=id,raw_version)" | jq -c '.[0] // empty')
[ -n "$DEV" ] || die "no device $UUID on $TLD"
DEV_ID=$(jq -r .id <<<"$DEV")
state() {
  jq -r '"device   \(.device_name) (id \(.id)), online: \(.is_online), runs \(.os_version) / Supervisor \(.supervisor_version)",
    "now      type \(.is_of__device_type[0].slug) (\(.is_of__device_type[0].id)), Supervisor release \(.should_be_managed_by__release[0].id // "-") (\(.should_be_managed_by__release[0].raw_version // "-")), OS release \(.should_be_operated_by__release[0].id // "-") (\(.should_be_operated_by__release[0].raw_version // "-"))"' <<<"$DEV"
}

if [ "$CMD" = logs ]; then
  name=$(jq -r .device_name <<<"$DEV" | tr -c 'A-Za-z0-9._-' '_' | sed 's/_*$//')
  out=$DIR/${name}_$UUID
  TGZ=$(mktemp)
  code=$("${CURL[@]}" -o "$TGZ" -w '%{http_code}' \
    "https://admin.$TLD/remote/sftp/download?deviceUuid=$UUID&path=/mnt/data/migrate64-logs/bundle.tar.gz") || die "download failed"
  [ "$code" = 200 ] || die "download -> HTTP $code: $(head -c 300 "$TGZ") (device online? script run at least once?)"
  mkdir -p "$out"
  tar -xzf "$TGZ" -C "$out"
  { echo "fetched $(date -u +%FT%TZ)"; state; } >"$out/api.txt"
  info "$(ls "$out" | wc -l | tr -d ' ') files in $out"
  ls -1 "$out" >&2
  exit 0
fi

SUP=$(jq -r '.supervisor_version // empty' <<<"$DEV")
[ -n "$SUP" ] || die "the device has not reported a Supervisor version yet"

if [ -z "$DT" ]; then
  MEM=$(jq -r '.memory_total // 0' <<<"$DEV")
  if [ "$MEM" -gt 700 ]; then DT=raspberrypi3-64
  elif [ "$MEM" -gt 0 ]; then DT=raspberrypi0-2w-64
  else die "the device has not reported its memory: pass --device-type raspberrypi3-64 or raspberrypi0-2w-64 (see migrate-rpi3-to-64.sh check)"; fi
  info "$MEM MB memory -> $DT"
fi
case "$DT" in
  raspberrypi3-64) OS_VERSION=${OS_VERSION:-6.10.24+rev2} ;;
  raspberrypi0-2w-64) OS_VERSION=${OS_VERSION:-6.10.24+rev1} ;;
esac

DT_ID=$(one "device type $DT" "$(get "device_type?\$select=id&\$filter=slug eq '$DT'")")
SUP_REL=$(one "$ARCH-supervisor $SUP" "$(get "release?\$select=id&\$filter=belongs_to__application/any(a:a/slug eq 'balena_os/$ARCH-supervisor') and raw_version eq '$SUP' and status eq 'success'")")
OS_REL=$(one "balena_os/$DT $OS_VERSION" "$(get "release?\$select=id&\$filter=belongs_to__application/any(a:a/slug eq 'balena_os/$DT') and raw_version eq '$OS_VERSION' and status eq 'success'")")

state
echo "$CMD   type $DT ($DT_ID), Supervisor release $SUP_REL ($ARCH $SUP), OS release $OS_REL ($OS_VERSION)"

[ "$CMD" = plan ] && exit 0
BODY=$(jq -nc --argjson t "$DT_ID" --argjson s "$SUP_REL" --argjson o "$OS_REL" \
  '{is_of__device_type: $t, should_be_managed_by__release: $s, should_be_operated_by__release: $o}')
req PATCH "device($DEV_ID)" "$BODY" >/dev/null
info "device $DEV_ID set to $DT"
