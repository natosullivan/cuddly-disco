{{/* Fail early if the app's config.yaml is missing required fields */}}
{{- define "app-config.validate" -}}
{{- if not .Values.name }}{{ fail "config.yaml: name is required" }}{{ end -}}
{{- if not .Values.namespace }}{{ fail "config.yaml: namespace is required" }}{{ end -}}
{{- if not .Values.environment }}{{ fail "environment parameter is required" }}{{ end -}}
{{- end -}}

{{/* Path to the app's Helm chart in the repo */}}
{{- define "app-config.chartPath" -}}
k8s/team-apps/{{ .Values.name }}
{{- end -}}

{{/* Labels added to every generated ArgoCD resource */}}
{{- define "app-config.labels" -}}
cuddly-disco.ai/app: {{ .Values.name }}
cuddly-disco.ai/environment: {{ .Values.environment }}
cuddly-disco.ai/managed-by: app-config
{{- end -}}

{{/*
The branch identifier, as an ApplicationSet (Go template) expression evaluated
by the target cluster's ArgoCD, NOT by Helm. One value is used everywhere for a
branch deployment: instance name, X-Version header, version.name and image tag
prefix. CI computes the same value with infrastructure/sanitize-branch-name.sh;
keep the two rules identical (infrastructure/test-sanitize-branch-name.sh).

Rule: lowercase, strip a type prefix (feature/, fix/, ...), replace runs of
anything that isn't [a-z0-9] with "-", trim "-", truncate to 40 characters.
*/}}
{{- define "app-config.branchSlug" -}}
{{`{{ regexReplaceAll "[^a-z0-9]+" (regexReplaceAll "^(feature|bugfix|hotfix|release|feat|fix|chore|docs|test|refactor)/" (lower .branch) "") "-" | trimAll "-" | trunc 40 | trimAll "-" }}`}}
{{- end -}}
