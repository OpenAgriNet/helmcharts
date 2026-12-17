{{- define "knowledge-provider.componentValues" -}}
{{- $values := deepCopy (index .root.Values .role) -}}
{{- if ne .role "ui" -}}
  {{- $_ := set $values "image" (mergeOverwrite (deepCopy .root.Values.backendImage) ($values.image | default dict)) -}}
{{- end -}}
{{- toYaml $values -}}
{{- end -}}

{{- define "knowledge-provider.labels" -}}
{{- $labels := include "common.labels" . | fromYaml -}}
{{- $_ := set $labels "helm.sh/chart" (include "common.chart" (dict "Chart" .ParentChart)) -}}
{{- toYaml $labels -}}
{{- end -}}
