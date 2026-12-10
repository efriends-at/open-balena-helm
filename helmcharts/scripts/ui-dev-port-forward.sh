#!/usr/bin/env bash
# Port-forwards for a local open-balena-ui (see ui-dev-env.sh): PostgREST on 127.0.0.1:18000 and
# the VPN CONNECT tunnel (dashboard SSH/terminal) on 127.0.0.1:13128. Runs until interrupted and
# restarts a forward when it drops (pod restarts).
# Usage: ui-dev-port-forward.sh <kube-context> <namespace>
set -uo pipefail
CTX=${1:?kube context}
NS=${2:?namespace}

forward() { # <svc> <local:remote>
  while true; do
    kubectl --context "$CTX" -n "$NS" port-forward "svc/$1" "$2" --address 127.0.0.1
    echo "port-forward $1 ended, restarting in 2s" >&2
    sleep 2
  done
}

trap 'kill 0' EXIT INT TERM
forward postgrest 18000:8000 &
forward vpn 13128:3128 &
# report readiness only when both ports accept connections (VS Code waits for this line)
until nc -z 127.0.0.1 18000 2>/dev/null && nc -z 127.0.0.1 13128 2>/dev/null; do sleep 1; done
echo "forwarding postgrest -> 127.0.0.1:18000, vpn tunnel -> 127.0.0.1:13128 (Ctrl+C to stop)"
wait
