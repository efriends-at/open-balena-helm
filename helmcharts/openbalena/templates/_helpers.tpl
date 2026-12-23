{{- define "ob.labels" -}}
app.kubernetes.io/part-of: openbalena
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}

{{- define "ob.selector" -}}
app.kubernetes.io/part-of: openbalena
app.kubernetes.io/component: {{ . }}
{{- end }}

{{- define "ob.secretName" -}}{{ default "openbalena-secrets" .Values.existingSecret }}{{- end }}

{{/*
Pod placement. Components that mount the shared /certs + /balena volume can be forced onto
one node (storage.colocateSharedPods) - required when that volume is ReadWriteOnce on a
multi-node cluster. Uses required podAffinity on the other shared components; the first pod
is schedulable because a pod satisfying its own affinity term is allowed when no match exists.
Usage: include "ob.podScheduling" (dict "root" $ "component" "api" "shared" true)
*/}}
{{- define "ob.sharedComponents" -}}
{{- list "api" "registry" "registry-cache" "device-proxy" "device-webhook" "delta" "vpn" "s3" "balena-ca" "cert-manager" "haproxy" "ui" | toJson -}}
{{- end }}
{{- define "ob.podScheduling" -}}
{{- $v := .root.Values -}}
{{- if gt (int (.replicas | default 1)) 1 }}
# several replicas: spread them over the nodes (soft, so a small cluster still schedules them)
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: kubernetes.io/hostname
    whenUnsatisfiable: ScheduleAnyway
    labelSelector:
      matchLabels: {{- include "ob.selector" .component | nindent 8 }}
{{- end }}
{{- with $v.nodeSelector }}
nodeSelector: {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $v.tolerations }}
tolerations: {{- toYaml . | nindent 2 }}
{{- end }}
{{- if and .shared $v.storage.colocateSharedPods }}
affinity:
  podAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      - topologyKey: kubernetes.io/hostname
        labelSelector:
          matchExpressions:
            - {key: app.kubernetes.io/part-of, operator: In, values: [openbalena]}
            - key: app.kubernetes.io/component
              operator: In
              values: {{ include "ob.sharedComponents" . }}
{{- end }}
{{- end }}

{{/*
Update strategy. One replica: Recreate (as before). Several: replace one pod at a time without a
surge pod, so the DB connection budget (replicas x workers x poolSize) is never exceeded and the
other replicas keep serving. Usage: include "ob.strategy" 2
*/}}
{{- define "ob.strategy" -}}
{{- if gt (int .) 1 -}}
strategy: {type: RollingUpdate, rollingUpdate: {maxSurge: 0, maxUnavailable: 1}}
{{- else -}}
strategy: {type: Recreate}
{{- end -}}
{{- end }}

{{- define "ob.resources" -}}
{{- with (get (.root.Values.resources | default dict) .component) }}
resources: {{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}

{{- define "ob.superuserEmail" -}}
{{- default (printf "admin@%s" .Values.dnsTld) .Values.superuserEmail -}}
{{- end }}

{{/* Public hostnames resolve to the haproxy Service inside the cluster */}}
{{- define "ob.hostAliases" -}}
hostAliases:
  - ip: {{ .Values.haproxyClusterIP | quote }}
    hostnames:
      {{- range list "api" "registry2" "s3" "cloudlink" "tunnel" "ca" "ocsp" "minio" "logs" "delta" "admin" "dashboard" }}
      - {{ printf "%s.%s" . $.Values.dnsTld | quote }}
      {{- end }}
{{- end }}

{{/* Block until cert-manager has populated /certs (replaces compose ordering) */}}
{{- define "ob.waitForCerts" -}}
- name: wait-for-certs
  image: {{ .Values.images.wait }}
  imagePullPolicy: {{ .Values.images.pullPolicy }}
  {{- include "ob.resources" (dict "root" . "component" "init") | nindent 2 }}
  command:
    - sh
    - -c
    - |
      TLD={{ .Values.dnsTld }}
      until [ -s /certs/export/chain.pem ] \
        && [ -s /certs/ca-bundle.pem ] \
        && [ -s "/certs/private/api.${TLD}.kid" ] \
        && [ -s "/certs/private/vpn.${TLD}.pem" ] \
        && [ -s "/certs/private/dhparam.${TLD}.pem" ]; do
        echo "waiting for certificates from cert-manager..."; sleep 5
      done
      echo "certificates present"
  volumeMounts:
    - name: shared
      mountPath: /certs
      subPath: certs
{{- end }}

{{- define "ob.sharedVolumeMounts" -}}
- name: shared
  mountPath: /certs
  subPath: certs
- name: shared
  mountPath: /balena
  subPath: balena
{{- end }}

{{- define "ob.sharedVolume" -}}
- name: shared
  persistentVolumeClaim:
    claimName: {{ include "ob.claimName" (dict "root" . "name" "shared") }}
{{- end }}

{{- define "ob.commonEnv" -}}
- name: DNS_TLD
  value: {{ .Values.dnsTld | quote }}
- name: PRODUCTION_MODE
  value: "true"
- name: LOG_LEVEL
  value: {{ .Values.logLevel | quote }}
{{- end }}

{{/* Database connection (bundled db pod or external managed PostgreSQL) */}}
{{- define "ob.dbExternal" -}}{{ if ((.Values.db).external).enabled }}true{{ end }}{{- end }}

{{- define "ob.dbEnv" -}}
{{- $ext := (.Values.db).external | default dict -}}
{{- if $ext.enabled }}
{{- if not (and $ext.host $ext.user $ext.name) }}{{ fail "db.external.host, user and name are required" }}{{ end }}
- {name: DB_HOST, value: {{ $ext.host | quote }}}
- {name: DB_PORT, value: {{ $ext.port | default 5432 | quote }}}
- {name: DB_USER, value: {{ $ext.user | quote }}}
# DB_NAME is appended to DATABASE_URL by the api's confd template, which is the only place to
# pass connection options. node-postgres: sslmode=no-verify = TLS without cert verification
# (its "require" would verify the certificate).
- {name: DB_NAME, value: {{ ternary (printf "%s?sslmode=no-verify" $ext.name) $ext.name (eq ($ext.sslmode | default "disable") "require") | quote }}}
- name: DB_PASSWORD
  valueFrom: {secretKeyRef: {{ include "ob.dbPasswordRef" . }}}
{{- else }}
# bundled open-balena-db (credentials hardcoded upstream, cluster-internal only)
- {name: DB_HOST, value: db}
- {name: DB_PORT, value: "5432"}
- {name: DB_USER, value: docker}
- {name: DB_NAME, value: resin}
- {name: DB_PASSWORD, value: docker}
{{- end }}
- {name: DB_POOL_SIZE, value: {{ (.Values.db).poolSize | default 20 | quote }}}
{{- end }}

{{/* PVC name for a volume: an existing claim (storage.existingClaims.<name>) or the chart's own */}}
{{- define "ob.claimName" -}}
{{- $existing := ((.root.Values.storage).existingClaims) | default dict -}}
{{- default (printf "openbalena-%s" .name) (get $existing .name) -}}
{{- end }}

{{/* Secret holding the external DB password: db.external.passwordSecret or the chart Secret */}}
{{- define "ob.dbPasswordRef" -}}
{{- $ps := (((.Values.db).external).passwordSecret) | default dict -}}
{{- if $ps.name -}}
{name: {{ $ps.name }}, key: {{ $ps.key | default "password" }}}
{{- else -}}
{name: {{ include "ob.secretName" . }}, key: DB_PASSWORD}
{{- end -}}
{{- end }}

{{- /* Traefik service entry for haproxy (traefik.yaml): .root, .pp = PROXY protocol port */}}
{{- define "ob.traefikHaproxyService" -}}
- name: haproxy
  {{- if .pp }}
  port: {{ .root.Values.haproxy.service.proxyProtocolPort }}
  serversTransport: openbalena-proxy-protocol
  {{- else }}
  port: {{ .root.Values.haproxy.service.httpsPort }}
  {{- end }}
{{- end }}
