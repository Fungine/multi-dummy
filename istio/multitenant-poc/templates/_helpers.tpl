{{/* ------------------------------------------------------------------ */}}
{{/* Derived hostnames                                                    */}}
{{/* ------------------------------------------------------------------ */}}
{{- define "mt.authHost" -}}
{{- if .Values.hosts.auth -}}{{ .Values.hosts.auth }}{{- else -}}auth.{{ .Release.Namespace }}{{- end -}}
{{- end -}}

{{/* Browsers lower-case the Host header, so every match target — VirtualService */}}
{{/* authority, Keycloak redirect URIs, oauth2-proxy whitelist_domains — must be  */}}
{{/* lower case. Use mt.tenantAId / mt.tenantBId for the mixed-case display form  */}}
{{/* used in X-Tenant-Id and group paths.                                         */}}
{{- define "mt.tenantAHost" -}}
{{- if .Values.hosts.tenantA -}}{{ .Values.hosts.tenantA }}{{- else -}}tenanta.{{ .Release.Namespace }}{{- end -}}
{{- end -}}

{{- define "mt.tenantBHost" -}}
{{- if .Values.hosts.tenantB -}}{{ .Values.hosts.tenantB }}{{- else -}}tenantb.{{ .Release.Namespace }}{{- end -}}
{{- end -}}

{{- define "mt.tenantAId" -}}tenantA{{- end -}}
{{- define "mt.tenantBId" -}}tenantB{{- end -}}

{{/* In-cluster Service URL for Keycloak (server-to-server).             */}}
{{- define "mt.keycloakClusterUrl" -}}
http://keycloak.{{ .Release.Namespace }}.svc.cluster.local:8080
{{- end -}}

{{/* Canonical issuer URL (must match both browser-facing AND the `iss`  */}}
{{/* claim Keycloak puts into tokens when KC_HOSTNAME is set).           */}}
{{- define "mt.issuer" -}}
http://{{ include "mt.authHost" . }}/realms/{{ .Values.keycloak.realm }}
{{- end -}}

{{/* Common labels                                                       */}}
{{- define "mt.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{- end -}}
