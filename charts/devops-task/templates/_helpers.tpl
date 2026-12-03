{{- define "devops-task.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "devops-task.fullname" -}}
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

{{- define "devops-task.selectorLabels" -}}
app.kubernetes.io/name: {{ include "devops-task.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "devops-task.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "devops-task.selectorLabels" . }}
app.kubernetes.io/version: {{ include "devops-task.version" . | quote }}
app.kubernetes.io/part-of: devops-task
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/* Version label: the tag, or the short digest when deploying by digest. */}}
{{- define "devops-task.version" -}}
{{- if .Values.image.digest }}
{{- .Values.image.digest | trimPrefix "sha256:" | trunc 12 }}
{{- else }}
{{- default .Chart.AppVersion .Values.image.tag | trunc 63 }}
{{- end }}
{{- end }}

{{/* repository@digest when a digest is given (immutable), else repository:tag. */}}
{{- define "devops-task.image" -}}
{{- if .Values.image.digest }}
{{- printf "%s@%s" .Values.image.repository .Values.image.digest }}
{{- else }}
{{- printf "%s:%s" .Values.image.repository (default .Chart.AppVersion .Values.image.tag) }}
{{- end }}
{{- end }}

{{- define "devops-task.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "devops-task.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{- define "devops-task.metricsSecretName" -}}
{{- default (printf "%s-metrics" (include "devops-task.fullname" .)) .Values.metricsToken.existingSecret }}
{{- end }}
