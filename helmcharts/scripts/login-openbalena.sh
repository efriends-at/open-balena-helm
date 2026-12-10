#!/usr/bin/env bash
# Log the balena CLI in to an openBalena instance.
# Usage: login-openbalena.sh <dnsTld> [--default] [--ca <file>] [--env | extra balena login args]
#   login-openbalena.sh openbalena.example.com            # separate login (~/.balena-<dnsTld>), as migrate-device.sh uses
#   login-openbalena.sh openbalena.example.com --default  # replaces the normal login: plain `balena` then talks to it
#   eval "$(login-openbalena.sh openbalena.example.com --env)"  # only this shell uses the separate login
# CA (private openBalena CA, for NODE_EXTRA_CA_CERTS): --ca <file>, else $OPENBALENA_CA, else
# helmcharts/ca-bundle-<dnsTld>.pem, else helmcharts/ca-bundle.pem (`make ca`), if present.
# Override the separate directory with TARGET_DATA_DIR. Back to balenaCloud: login-cloud.sh --default.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
usage() { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
[ $# -ge 1 ] && [ "${1#-}" = "$1" ] || usage
TLD=$1; shift
DEFAULT=0 ENV=0 CA=""
args=()
while [ $# -gt 0 ]; do
  case $1 in
    --default) DEFAULT=1; shift ;;
    --env) ENV=1; shift ;;
    --ca) CA=$2; shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
if [ -z "$CA" ]; then
  if [ -n "${OPENBALENA_CA:-}" ]; then CA=$OPENBALENA_CA
  elif [ -f "$here/ca-bundle-$TLD.pem" ]; then CA=$here/ca-bundle-$TLD.pem
  elif [ -f "$here/ca-bundle.pem" ]; then CA=$here/ca-bundle.pem; fi
fi
[ -z "$CA" ] || [ -f "$CA" ] || { echo "CA file not found: $CA" >&2; exit 1; }
[ -z "$CA" ] || CA=$(cd "$(dirname "$CA")" && pwd)/$(basename "$CA")
SEP_DIR=${TARGET_DATA_DIR:-$HOME/.balena-$TLD}
. "$here/scripts/login-common.sh"

if [ $ENV = 1 ]; then
  printf 'export BALENARC_DATA_DIRECTORY=%q BALENARC_BALENA_URL=%q\n' "$SEP_DIR" "$TLD"
  if [ -n "$CA" ]; then printf 'export NODE_EXTRA_CA_CERTS=%q\n' "$CA"; else echo 'unset NODE_EXTRA_CA_CERTS'; fi
  exit 0
fi

[ -z "$CA" ] || export NODE_EXTRA_CA_CERTS=$CA
if [ $DEFAULT = 1 ]; then
  warn_shell_env
  set_rc_balena_url "$TLD"
  unset BALENARC_DATA_DIRECTORY BALENARC_BALENA_URL
  balena login ${args[@]+"${args[@]}"}
  balena whoami
  # keep the separate login (migrate-device.sh) in step
  mkdir -p "$SEP_DIR" && cp "$HOME/.balena/token" "$SEP_DIR/token"
  echo >&2
  echo "Plain \`balena\` now uses $TLD (balenaUrl in $RC, login in ~/.balena). Back: login-cloud.sh --default" >&2
  [ -z "$CA" ] || echo "Commands that reach the private-CA hosts (e.g. deploy) also need: export NODE_EXTRA_CA_CERTS=$CA" >&2
else
  mkdir -p "$SEP_DIR"
  export BALENARC_DATA_DIRECTORY=$SEP_DIR BALENARC_BALENA_URL=$TLD
  balena login ${args[@]+"${args[@]}"}
  balena whoami
  echo >&2
  echo "Logged in under $SEP_DIR (separate). For plain \`balena\` use --default, or in this shell only:" >&2
  echo "  eval \"\$($0 $TLD --env)\"" >&2
fi
