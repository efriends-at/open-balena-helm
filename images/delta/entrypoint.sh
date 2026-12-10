#!/bin/sh
# Start balena-engine (no containers are run: no bridge, no iptables), then the delta server.
set -eu
TLD=${BALENA_TLD:?}
REGISTRY_HOST=${REGISTRY_HOST:-registry2.$TLD}
CA=${CA_BUNDLE:-/certs/ca-bundle.pem}

# trust the private openBalena CA: registry (certs.d) and token realm api.<tld> (system store)
if [ -s "$CA" ]; then
  mkdir -p "/etc/balena-engine/certs.d/$REGISTRY_HOST" /usr/local/share/ca-certificates
  cp "$CA" "/etc/balena-engine/certs.d/$REGISTRY_HOST/ca.crt"
  cp "$CA" /usr/local/share/ca-certificates/openbalena.crt
  update-ca-certificates >/dev/null 2>&1 || true
fi

balena-engine-daemon \
  --host "unix://${ENGINE_SOCKET:-/var/run/balena-engine.sock}" \
  --data-root /var/lib/balena-engine \
  --storage-driver "${STORAGE_DRIVER:-overlay2}" \
  --bridge none --iptables=false --ip-masq=false \
  ${ENGINE_ARGS:-} &
engine=$!
trap 'kill $engine 2>/dev/null' EXIT INT TERM

i=0
until balena-engine --host "unix://${ENGINE_SOCKET:-/var/run/balena-engine.sock}" version >/dev/null 2>&1; do
  i=$((i + 1))
  [ $i -lt 60 ] || { echo "balena-engine did not start" >&2; exit 1; }
  kill -0 $engine 2>/dev/null || { echo "balena-engine exited" >&2; exit 1; }
  sleep 1
done

node /app/server.mjs &
server=$!
trap 'kill $server $engine 2>/dev/null' EXIT INT TERM
# exit (-> pod restart) when either of them ends
while kill -0 $engine 2>/dev/null && kill -0 $server 2>/dev/null; do sleep 5; done
exit 1
