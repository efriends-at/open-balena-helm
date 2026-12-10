#!/usr/bin/env bash
# Generate the openBalena secret manifest for `existingSecret` (GitOps: encrypt the output with
# SOPS / seal it with kubeseal - never commit it in plain text).
#
#   scripts/generate-secret.sh [name] [namespace] > openbalena-secrets.yaml
#   DB_PASSWORD=... scripts/generate-secret.sh ...   # adds the external database password
#
# Keys match helmcharts/openbalena/templates/secret.yaml (TOKENS_CONFIG of upstream openBalena).
set -euo pipefail

name="${1:-openbalena-secrets}"
namespace="${2:-openbalena}"
rand() { openssl rand -hex 16; }

API_SERVICE_API_KEY=$(rand)
TOKEN_AUTH_BUILDER_TOKEN=$(rand)
REGISTRY2_S3_KEY=$(rand)
REGISTRY2_S3_SECRET=$(rand)

cat <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: ${name}
  namespace: ${namespace}
type: Opaque
stringData:
  API_SERVICE_API_KEY: "${API_SERVICE_API_KEY}"
  AUTH_RESINOS_REGISTRY_CODE: "$(rand)"
  COOKIE_SESSION_SECRET: "$(rand)"
  JSON_WEB_TOKEN_SECRET: "$(rand)"
  MIXPANEL_TOKEN: "$(rand)"
  SUPERUSER_PASSWORD: "$(rand)"
  TOKEN_AUTH_BUILDER_TOKEN: "${TOKEN_AUTH_BUILDER_TOKEN}"
  VPN_GUEST_API_KEY: "$(rand)"
  VPN_SERVICE_API_KEY: "$(rand)"
  REGISTRY2_SECRETKEY: "$(rand)"
  REGISTRY2_S3_KEY: "${REGISTRY2_S3_KEY}"
  REGISTRY2_S3_SECRET: "${REGISTRY2_S3_SECRET}"
  HAPROXY_STATS_PASSWORD: "$(rand)"
  # aliases (TOKENS_CONFIG "A:B" entries) - must stay equal to their source
  API_VPN_SERVICE_API_KEY: "${API_SERVICE_API_KEY}"
  REGISTRY2_TOKEN: "${TOKEN_AUTH_BUILDER_TOKEN}"
  S3_MINIO_ACCESS_KEY: "${REGISTRY2_S3_KEY}"
  S3_MINIO_SECRET_KEY: "${REGISTRY2_S3_SECRET}"
  WEBRESOURCES_S3_ACCESS_KEY: "${REGISTRY2_S3_KEY}"
  WEBRESOURCES_S3_SECRET_KEY: "${REGISTRY2_S3_SECRET}"
YAML
if [ -n "${DB_PASSWORD:-}" ]; then
  printf '  DB_PASSWORD: "%s"\n' "${DB_PASSWORD}"
fi
