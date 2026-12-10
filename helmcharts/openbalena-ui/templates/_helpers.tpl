{{/* Pod placement; mirrors the core chart's ob.podScheduling (keep in sync). */}}
{{- define "obui.podScheduling" -}}
{{- $v := .root.Values -}}
{{- with $v.nodeSelector }}
nodeSelector: {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $v.tolerations }}
tolerations: {{- toYaml . | nindent 2 }}
{{- end }}
{{- if and .shared $v.colocateSharedPods }}
affinity:
  podAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      - topologyKey: kubernetes.io/hostname
        labelSelector:
          matchExpressions:
            - {key: app.kubernetes.io/part-of, operator: In, values: [openbalena]}
            - key: app.kubernetes.io/component
              operator: In
              values: ["api", "registry", "vpn", "s3", "balena-ca", "cert-manager", "haproxy", "ui"]
{{- end }}
{{- end }}

{{- define "obui.resources" -}}
{{- with (get (.root.Values.resources | default dict) .component) }}
resources: {{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}

{{/*
Database access for postgrest and the bootstrap job; mirrors the core chart's db.* values
(keep the same values in both charts). libpq clients: sslmode=require = TLS, no verification.
*/}}
{{- define "obui.db" -}}
{{- $ext := (.Values.db).external | default dict -}}
{{- if $ext.enabled -}}
{{- dict "host" $ext.host "port" (toString ($ext.port | default 5432)) "name" $ext.name "user" $ext.user "sslmode" ($ext.sslmode | default "disable") "external" true | toJson -}}
{{- else -}}
{{- dict "host" "db" "port" "5432" "name" "resin" "user" "docker" "sslmode" "disable" "external" false | toJson -}}
{{- end -}}
{{- end }}

{{- define "obui.dbPasswordEnv" -}}
{{- $db := include "obui.db" . | fromJson -}}
{{- if $db.external }}
- name: DB_PASSWORD
  {{- $ps := (((.Values.db).external).passwordSecret) | default dict }}
  {{- if $ps.name }}
  valueFrom: {secretKeyRef: {name: {{ $ps.name }}, key: {{ $ps.key | default "password" }}}}
  {{- else }}
  valueFrom: {secretKeyRef: {name: {{ .Values.secretName }}, key: DB_PASSWORD}}
  {{- end }}
{{- else }}
- {name: DB_PASSWORD, value: docker}
{{- end }}
{{- end }}
