{{- define "template.podSpec" -}}
{{- if .Values.serviceAccount.enabled }}
serviceAccountName: {{ include "template.serviceAccountName" . }}
automountServiceAccountToken: {{ .Values.serviceAccount.automountServiceAccountToken }}
{{- end }}
{{- with (include "common.imagePullSecrets" . | trim) }}
{{- . | nindent 0 }}
{{- end }}
{{- with (include "common.podSecurityContext" .) }}
securityContext:
  {{- . | nindent 2 }}
{{- end }}
containers:
  - name: {{ .Chart.Name }}
    image: {{ include "template.image" . }}
    imagePullPolicy: {{ .Values.image.pullPolicy }}
    {{- with (include "common.securityContext" .) }}
    securityContext:
      {{- . | nindent 6 }}
    {{- end }}
    {{- if not .Values.cronJob.enabled }}
    ports:
      - name: http
        containerPort: {{ .Values.service.targetPort }}
        protocol: TCP
    {{- end }}
    {{- with .Values.command }}
    command:
      {{- toYaml . | nindent 6 }}
    {{- end }}
    {{- with .Values.args }}
    args:
      {{- toYaml . | nindent 6 }}
    {{- end }}
    {{- with .Values.extraVolumeMounts }}
    volumeMounts:
      {{- toYaml . | nindent 6 }}
    {{- end }}
    {{- with (include "common.env" . | trim) }}
    env:
      {{- . | nindent 6 }}
    {{- end }}
    envFrom:
      - configMapRef:
          name: {{ include "template.envConfigMapName" . }}
      {{- range .Values.envFromSecrets }}
      - secretRef:
          name: {{ . }}
      {{- end }}
{{- if not .Values.cronJob.enabled }}
    {{- with (include "common.probes" . | trim) }}
    {{- . | nindent 4 }}
    {{- end }}
{{- end }}
    resources:
      {{- include "common.resources" . | nindent 6 }}
{{- with .Values.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.affinity }}
affinity:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.extraVolumes }}
volumes:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end -}}
