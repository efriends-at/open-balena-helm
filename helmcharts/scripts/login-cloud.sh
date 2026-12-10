#!/usr/bin/env bash
# Log the balena CLI in to balenaCloud.
# Usage: login-cloud.sh [--default] [--env | extra balena login args, e.g. --token <key>]
#   login-cloud.sh             # separate login (~/.balena-cloud), as migrate-device.sh uses
#   login-cloud.sh --default   # plain `balena` talks to balenaCloud again (removes balenaUrl from ~/.balenarc.yml)
#   eval "$(login-cloud.sh --env)"   # only this shell uses the separate login
# Override the separate directory with CLOUD_DATA_DIR.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
DEFAULT=0 ENV=0
args=()
while [ $# -gt 0 ]; do
  case $1 in
    --default) DEFAULT=1; shift ;;
    --env) ENV=1; shift ;;
    *) args+=("$1"); shift ;;
  esac
done
SEP_DIR=${CLOUD_DATA_DIR:-$HOME/.balena-cloud}
. "$here/scripts/login-common.sh"

if [ $ENV = 1 ]; then
  printf 'export BALENARC_DATA_DIRECTORY=%q\nexport BALENARC_BALENA_URL=balena-cloud.com\nunset NODE_EXTRA_CA_CERTS\n' "$SEP_DIR"
  exit 0
fi

if [ $DEFAULT = 1 ]; then
  warn_shell_env
  set_rc_balena_url ""
  unset BALENARC_DATA_DIRECTORY BALENARC_BALENA_URL NODE_EXTRA_CA_CERTS
  balena login ${args[@]+"${args[@]}"}
  balena whoami
  mkdir -p "$SEP_DIR" && cp "$HOME/.balena/token" "$SEP_DIR/token"
  echo >&2
  echo "Plain \`balena\` now uses balenaCloud again (login in ~/.balena)." >&2
else
  mkdir -p "$SEP_DIR"
  # explicit: ~/.balenarc.yml may point plain `balena` at an openBalena (login-openbalena.sh --default)
  export BALENARC_DATA_DIRECTORY=$SEP_DIR BALENARC_BALENA_URL=balena-cloud.com
  unset NODE_EXTRA_CA_CERTS
  balena login ${args[@]+"${args[@]}"}
  balena whoami
  echo >&2
  echo "Logged in under $SEP_DIR (separate). For plain \`balena\` use --default, or in this shell only:" >&2
  echo "  eval \"\$($0 --env)\"" >&2
fi
