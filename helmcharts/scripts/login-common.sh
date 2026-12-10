# Shared by login-cloud.sh and login-openbalena.sh (sourced, not run).

RC=${BALENARC_FILE:-$HOME/.balenarc.yml}

# Set (or with an empty value remove) balenaUrl in ~/.balenarc.yml, keeping every other setting.
set_rc_balena_url() {
  local url=$1 tmp
  tmp=$(mktemp)
  [ -f "$RC" ] && grep -v '^balenaUrl:' "$RC" > "$tmp" || true
  [ -z "$url" ] || echo "balenaUrl: $url" >> "$tmp"
  if [ -s "$tmp" ]; then mv "$tmp" "$RC"; else rm -f "$tmp" "$RC"; fi
}

# Variables from an earlier `eval ... --env` in the calling shell beat ~/.balenarc.yml and ~/.balena.
warn_shell_env() {
  if [ -n "${BALENARC_DATA_DIRECTORY:-}${BALENARC_BALENA_URL:-}" ]; then
    echo "Note: your shell still sets BALENARC_DATA_DIRECTORY/BALENARC_BALENA_URL (from an earlier --env)." >&2
    echo "      They override this default. Remove them there with:" >&2
    echo "      unset BALENARC_DATA_DIRECTORY BALENARC_BALENA_URL NODE_EXTRA_CA_CERTS" >&2
  fi
}
