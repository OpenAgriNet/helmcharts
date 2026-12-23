{{- define "knowledge-provider.ui.service" -}}
apiVersion: v1
kind: Service
metadata:
  name: {{ include "knowledge-provider-ui.fullname" . }}
  labels:
    {{- include "knowledge-provider-ui.labels" . | nindent 4 }}
  {{- with (merge (dict) .Values.service.annotations (.Values.commonAnnotations | default dict)) }}
  annotations:
    {{- toYaml . | nindent 4 }}
  {{- end }}
spec:
  type: {{ .Values.service.type }}
  ports:
    - port: {{ .Values.service.port }}
      targetPort: http
      protocol: TCP
      name: http
  selector:
    {{- include "knowledge-provider-ui.selectorLabels" . | nindent 4 }}
{{- end -}}
