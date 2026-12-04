{{/*
Expand the name of the chart.
*/}}
{{- define "syntho-core.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "syntho-core.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "syntho-core.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "syntho-core.labels" -}}
helm.sh/chart: {{ include "syntho-core.chart" . }}
{{ include "syntho-core.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "syntho-core.selectorLabels" -}}
app.kubernetes.io/name: {{ include "syntho-core.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Create the name of the service account to use
*/}}
{{- define "syntho-core.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "syntho-core.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
Databricks workload identity federation: a projected ServiceAccount token that core-api exchanges for short-lived
Databricks OAuth tokens.
*/}}
{{- define "syntho-core.databricksTokenDir" -}}
/var/run/secrets/syntho/databricks
{{- end }}

{{- define "syntho-core.databricksEnv" -}}
{{- with .Values.databricks.workloadIdentity }}
{{- if .enabled }}
- name: DATABRICKS_OIDC_TOKEN_FILE
  value: {{ include "syntho-core.databricksTokenDir" $ }}/token
{{- if .clientId }}
- name: DATABRICKS_CLIENT_ID
  value: {{ .clientId | quote }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{- define "syntho-core.databricksVolumes" -}}
{{- with .Values.databricks.workloadIdentity }}
{{- if .enabled }}
- name: databricks-token
  projected:
    sources:
      - serviceAccountToken:
          path: token
          audience: {{ required "databricks.workloadIdentity.audience is required when Databricks workload identity is enabled" .audience | quote }}
          expirationSeconds: {{ .expirationSeconds | default 3600 }}
{{- end }}
{{- end }}
{{- end }}

{{- define "syntho-core.databricksVolumeMounts" -}}
{{- if .Values.databricks.workloadIdentity.enabled }}
- name: databricks-token
  mountPath: {{ include "syntho-core.databricksTokenDir" . }}
  readOnly: true
{{- end }}
{{- end }}

{{/*
Volumes and volume mounts of the core-api containers: the user-provided ones plus the Databricks token.
*/}}
{{- define "syntho-core.coreVolumes" -}}
{{- $volumes := .Values.core.volumes | default list -}}
{{- if .Values.databricks.workloadIdentity.enabled -}}
{{- $volumes = concat $volumes (include "syntho-core.databricksVolumes" . | fromYamlArray) -}}
{{- end -}}
{{- toYaml $volumes }}
{{- end }}

{{- define "syntho-core.coreVolumeMounts" -}}
{{- $mounts := .Values.core.volumeMounts | default list -}}
{{- if .Values.databricks.workloadIdentity.enabled -}}
{{- $mounts = concat $mounts (include "syntho-core.databricksVolumeMounts" . | fromYamlArray) -}}
{{- end -}}
{{- toYaml $mounts }}
{{- end }}

{{/*
Number of bytes in a Kubernetes quantity such as 10Gi, 0.5Gi, 1e9 or the API's canonical 1181116006400m.
*/}}
{{- define "syntho-core.storageBytes" -}}
{{- $quantity := toString . -}}
{{- if not (regexMatch "^([0-9]+\\.?[0-9]*|\\.[0-9]+)([eE][+-]?[0-9]+|[KMGTPE]i|[numkMGTPE])?$" $quantity) -}}
{{- fail (printf "invalid storage quantity %q" $quantity) -}}
{{- end -}}
{{- $number := regexFind "^([0-9]+\\.?[0-9]*|\\.[0-9]+)" $quantity -}}
{{- $suffix := trimPrefix $number $quantity -}}
{{- if regexMatch "^[eE][+-]?[0-9]+$" $suffix -}}
{{- float64 $quantity -}}
{{- else -}}
{{- $multipliers := dict "" 1 "n" 0.000000001 "u" 0.000001 "m" 0.001 "k" 1000 "M" 1000000 "G" 1000000000 "T" 1000000000000 "P" 1000000000000000 "E" 1000000000000000000 "Ki" 1024 "Mi" 1048576 "Gi" 1073741824 "Ti" 1099511627776 "Pi" 1125899906842624 "Ei" 1152921504606846976 -}}
{{- mulf $number (get $multipliers $suffix) -}}
{{- end -}}
{{- end }}

{{/*
Stop an upgrade that Kubernetes would reject or that would leave Redis with a data volume smaller than
redis.persistence.size. lookup returns nothing without cluster access (helm template, Argo CD), so the check is
skipped there.
*/}}
{{- define "syntho-core.redisDataVolumeCheck" -}}
{{- $size := toString .Values.redis.persistence.size -}}
{{- $sizeBytes := include "syntho-core.storageBytes" $size | float64 -}}
{{- $docs := "https://docs.syntho.ai/deploy-syntho/deploy-syntho-using-kubernetes/operations#resize-the-redis-data-pvc" -}}
{{- $pvc := lookup "v1" "PersistentVolumeClaim" .Release.Namespace "redis-data-redis-0" -}}
{{- if and $pvc (eq (dig "status" "phase" "" $pvc) "Bound") -}}
{{- $capacity := dig "status" "capacity" "storage" "0" $pvc | toString -}}
{{- if lt (addf (include "syntho-core.storageBytes" $capacity | float64) 1) $sizeBytes -}}
{{- fail (printf "\n\nThe Redis data PVC redis-data-redis-0 has %s, less than redis.persistence.size %s.\nExpand the PVC and recreate the redis StatefulSet object as described in %s, then run the upgrade again.\nTo keep the current volume, set redis.persistence.size to %s.\n" $capacity $size $docs $capacity) -}}
{{- end -}}
{{- end -}}
{{- $statefulSet := lookup "apps/v1" "StatefulSet" .Release.Namespace "redis" -}}
{{- if $statefulSet -}}
{{- $templateSize := "" -}}
{{- range (dig "spec" "volumeClaimTemplates" list $statefulSet) -}}
{{- if eq (dig "metadata" "name" "" .) "redis-data" -}}
{{- $templateSize = dig "spec" "resources" "requests" "storage" "" . | toString -}}
{{- end -}}
{{- end -}}
{{- $templateMatches := false -}}
{{- if $templateSize -}}
{{- $templateBytes := include "syntho-core.storageBytes" $templateSize | float64 -}}
{{- $templateMatches = not (or (lt (addf $templateBytes 1) $sizeBytes) (lt (addf $sizeBytes 1) $templateBytes)) -}}
{{- end -}}
{{- if not $templateMatches -}}
{{- $current := "has no data volume" -}}
{{- if $templateSize -}}
{{- $current = printf "requests %s for its data volume" $templateSize -}}
{{- end -}}
{{- fail (printf "\n\nThe redis StatefulSet %s, but redis.persistence.size is %s, and Kubernetes cannot change a StatefulSet's volume claim templates.\nDelete the StatefulSet object while keeping its pod and volumes, then run the upgrade again:\n\n  kubectl delete statefulset redis -n %s --cascade=orphan\n\nSee %s.\n" $current $size .Release.Namespace $docs) -}}
{{- end -}}
{{- end -}}
{{- end }}
