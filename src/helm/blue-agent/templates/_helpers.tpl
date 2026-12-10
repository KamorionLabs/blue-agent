{{/*
Expand the name of the chart.
*/}}
{{- define "blue-agent.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.

We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec). If release name contains chart name it will be used as a full name.
*/}}
{{- define "blue-agent.fullname" -}}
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
{{- define "blue-agent.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels.
*/}}
{{- define "blue-agent.labels" -}}
helm.sh/chart: {{ include "blue-agent.chart" . }}
app.kubernetes.io/component: agent
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: {{ .Chart.Name }}
{{ include "blue-agent.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
{{- end }}

{{/*
Selector labels.
*/}}
{{- define "blue-agent.selectorLabels" -}}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/name: {{ include "blue-agent.name" . }}
{{- end }}

{{/*
Create the name of the ServiceAccount to use.
*/}}
{{- define "blue-agent.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "blue-agent.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
Create the name of the Secret to use.
*/}}
{{- define "blue-agent.secretName" -}}
{{- if .Values.secret.create }}
{{- default (include "blue-agent.fullname" .) .Values.secret.name }}
{{- else }}
{{- default "default" .Values.secret.name }}
{{- end }}
{{- end }}

{{/*
Validated authentication type of the agent, "pat" or "servicePrincipal".
*/}}
{{- define "blue-agent.agentAuthType" -}}
{{- $type := .Values.pipelines.auth.type | default "pat" }}
{{- if not (has $type (list "pat" "servicePrincipal" "workloadIdentity")) }}
{{- fail (printf "Unsupported .Values.pipelines.auth.type %q, use \"pat\", \"servicePrincipal\" or \"workloadIdentity\"" $type) }}
{{- end }}
{{- $type }}
{{- end }}

{{/*
Validated authentication type of KEDA, "pat", "servicePrincipal" or "workloadIdentity", defaults to the agent one.
*/}}
{{- define "blue-agent.kedaAuthType" -}}
{{- $type := .Values.autoscaling.auth.type | default (include "blue-agent.agentAuthType" .) }}
{{- if not (has $type (list "pat" "servicePrincipal" "workloadIdentity")) }}
{{- fail (printf "Unsupported .Values.autoscaling.auth.type %q, use \"pat\", \"servicePrincipal\" or \"workloadIdentity\"" $type) }}
{{- end }}
{{- $type }}
{{- end }}

{{/*
Pod label required by the Azure Workload Identity webhook to inject the federated token, when the agent registers with a workload identity.
*/}}
{{- define "blue-agent.workloadIdentityPodLabels" -}}
{{- if eq (include "blue-agent.agentAuthType" .) "workloadIdentity" }}
azure.workload.identity/use: "true"
{{- end }}
{{- end }}

{{/*
Default PodSecurytyContext object to apply to containers.

Can be overriden by setting ".Values.podSecurityContext".

See: https://kubernetes.io/docs/reference/generated/kubernetes-api/v1.27/#podsecuritycontext-v1-core
*/}}
{{- define "blue-agent.defaultPodSecurityContext" -}}
# All volumes are owned bu group 0 (root), same as the default user
fsGroup: 0
{{- end }}

{{/*
Default SecurytyContext object to apply to containers.

Can be overriden by setting ".Values.securityContext".

See: https://kubernetes.io/docs/concepts/windows/intro/#compatibility-v1-pod-spec-containers
*/}}
{{- define "blue-agent.defaultSecurityContext" -}}
runAsNonRoot: false
readOnlyRootFilesystem: false
{{- if .Values.image.isWindows }}
windowsOptions:
  runAsUserName: ContainerAdministrator
{{- else }}
allowPrivilegeEscalation: false
runAsUser: 0
capabilities:
  # Add enough default capabilities to allow the agent to unzip files and change file ownership
  # See original project issue: https://github.com/clemlesne/blue-agent/issues/23#issuecomment-2444929885
  add:
    - CHOWN
    - FOWNER
  # Remove all default root capabilities to ensure the container is running with the least privileges
  drop: ["ALL"]
{{- end }}
{{- end }}

{{/*
Convert a Kubernetes quantity of storage to bytes, rounded up: a number, written as a YAML number or a string, with an
optional decimal part and an optional binary (Ki to Ei), decimal (k to E) or exponent (e9) suffix.
*/}}
{{- define "blue-agent.quantityToBytes" -}}
{{- $quantity := kindIs "float64" . | ternary (printf "%.0f" .) (toString .) -}}
{{- $units := dict "" 1 "Ki" 1024 "Mi" 1048576 "Gi" 1073741824 "Ti" 1099511627776 "Pi" 1125899906842624 "Ei" 1152921504606846976 "k" 1000 "M" 1000000 "G" 1000000000 "T" 1000000000000 "P" 1000000000000000 "E" 1000000000000000000 -}}
{{- $number := regexFind "^([0-9]+(\\.[0-9]*)?|\\.[0-9]+)" $quantity -}}
{{- $suffix := trimPrefix $number $quantity -}}
{{- $multiplier := 0 -}}
{{- if hasKey $units $suffix -}}
{{- $multiplier = get $units $suffix -}}
{{- else if regexMatch "^[eE]\\+?[0-9]{1,2}$" $suffix -}}
{{- $multiplier = printf "1%s" (repeat (regexFind "[0-9]+$" $suffix | int) "0") -}}
{{- end -}}
{{- if or (not $number) (not $multiplier) -}}
{{- fail (printf "Unsupported storage quantity %q: use a number with an optional Ki, Mi, Gi, Ti, Pi, Ei, k, M, G, T, P, E or exponent suffix" $quantity) -}}
{{- end -}}
{{- ceil (mulf ($number | float64) ($multiplier | float64)) | int64 -}}
{{- end -}}

{{/*
Format a number of bytes as a quantity: Gi or G when it divides exactly, otherwise Mi rounded up.
*/}}
{{- define "blue-agent.bytesToQuantity" -}}
{{- $bytes := . | int64 -}}
{{- if eq (mod $bytes 1073741824) 0 -}}
{{- printf "%dGi" (div $bytes 1073741824) -}}
{{- else if eq (mod $bytes 1000000000) 0 -}}
{{- printf "%dG" (div $bytes 1000000000) -}}
{{- else -}}
{{- printf "%dMi" (div (add $bytes 1048575) 1048576) -}}
{{- end -}}
{{- end -}}

{{/*
Resources of the agent container. The kubelet counts emptyDir volumes in the Pod ephemeral storage it compares with the
sum of the container limits: when the work directory or the system temporary directory is an emptyDir
(volumeEnabled: false), its size is added to resources.limits.ephemeral-storage, so a job filling it is not evicted.
Nothing is added when no ephemeral-storage limit is set in the values (a default limit from a namespace LimitRange is
not seen). Requests are left as set. The limit set in the values covers the container writable layer and the azp-logs
emptyDir (1Gi), which are always there.
*/}}
{{- define "blue-agent.resources" -}}
{{- $resources := deepCopy (.Values.resources | required "A value for .Values.resources is required") -}}
{{- $emptyDirBytes := 0 | int64 -}}
{{- if not .Values.pipelines.cache.volumeEnabled -}}
{{- $emptyDirBytes = add $emptyDirBytes (include "blue-agent.quantityToBytes" (.Values.pipelines.cache.size | required "A value for .Values.pipelines.cache.size is required") | int64) -}}
{{- end -}}
{{- if and (not .Values.image.isWindows) (not .Values.pipelines.tmpdir.volumeEnabled) -}}
{{- $emptyDirBytes = add $emptyDirBytes (include "blue-agent.quantityToBytes" (.Values.pipelines.tmpdir.size | required "A value for .Values.pipelines.tmpdir.size is required") | int64) -}}
{{- end -}}
{{- $limits := get $resources "limits" -}}
{{- if and (gt $emptyDirBytes 0) $limits (hasKey $limits "ephemeral-storage") -}}
{{- $limitBytes := include "blue-agent.quantityToBytes" (get $limits "ephemeral-storage") | int64 -}}
{{- $_ := set $limits "ephemeral-storage" (include "blue-agent.bytesToQuantity" (add $limitBytes $emptyDirBytes)) -}}
{{- end -}}
{{- toYaml $resources -}}
{{- end -}}

{{/*
Common definition for Pod object.

Usage example:

{{- $data := dict
  "azpAgentName" (dict "value" (include "blue-agent.fullname" .))
  "isTemplateJob" "1"
  "idleTimeout" "0"
  "restartPolicy" "Always"
}}

"idleTimeout" is optional: when set, it is passed to the agent as AZP_IDLE_TIMEOUT (seconds before an idle agent is removed, 0 disables). Omit it to keep the container default.
"doNotDisruptDuringJob" is optional: when true, the agent annotates its own Pod with "karpenter.sh/do-not-disrupt" when it starts a job (auto-scaled agents only).
{{- include "blue-agent.podSharedTemplate" (merge (dict "Args" $data) . ) | nindent 6 }}
*/}}
{{- define "blue-agent.podSharedTemplate" -}}
{{- with .Values.imagePullSecrets }}
imagePullSecrets:
  {{- toYaml . | nindent 2 }}
{{- end }}
serviceAccountName: {{ include "blue-agent.serviceAccountName" . }}
securityContext:
  {{- toYaml (mustMergeOverwrite (include "blue-agent.defaultPodSecurityContext" . | fromYaml) .Values.podSecurityContext) | nindent 2 }}
{{- with .Values.initContainers }}
initContainers:
  {{- toYaml . | nindent 2 }}
{{- end }}
terminationGracePeriodSeconds: {{ .Values.pipelines.timeout | int | required "A value for .Values.pipelines.timeout is required" }}
restartPolicy: {{ .Args.restartPolicy }}
{{- if not (kindIs "invalid" .Values.hostUsers) }}
{{- if and .Values.image.isWindows (not .Values.hostUsers) }}
{{- fail "hostUsers: false (user namespaces) is only supported on Linux nodes, unset it for Windows agents" }}
{{- end }}
hostUsers: {{ .Values.hostUsers }}
{{- end }}
containers:
  {{- if .Values.sidecarContainers -}}
  {{- toYaml .Values.sidecarContainers | trim | nindent 2 }}
  {{- end}}
  - name: azp-agent
    securityContext:
      {{- toYaml (mustMergeOverwrite (include "blue-agent.defaultSecurityContext" . | fromYaml) .Values.securityContext) | nindent 6 }}
    image: "{{ .Values.image.repository | required "A value for .Values.image.repository is required" }}:{{ .Values.image.flavor | required "A value for .Values.image.flavor is required" }}-{{ default .Chart.Version .Values.image.version }}"
    imagePullPolicy: {{ .Values.image.pullPolicy }}
    {{- if .Values.image.isWindows }}
    {{- if not .Values.pipelines.cache.volumeEnabled }}
    lifecycle:
      preStop:
        exec:
          command:
            - powershell
            - -Command
            - |
              # For security reasons, force clean the pipeline workspace at restart -- Sharing data bewteen pipelines is a security risk
              Remove-Item -Recurse -Force $Env:AZP_WORK;
    {{- end }}
    {{- else if or (not .Values.pipelines.cache.volumeEnabled) (not .Values.pipelines.tmpdir.volumeEnabled)}}
    lifecycle:
      preStop:
        exec:
          command:
            - bash
            - -c
            - |
              {{- if not .Values.pipelines.cache.volumeEnabled }}
              # For security reasons, force clean the pipeline workspace at restart -- Sharing data bewteen pipelines is a security risk
              rm -rf ${AZP_WORK};
              {{- end }}
              {{- if not .Values.pipelines.tmpdir.volumeEnabled }}
              # For security reasons, force clean the tmpdir at restart -- Sharing data bewteen pipelines is a security risk
              rm -rf ${TMPDIR};
              {{- end }}
    {{- end }}
    env:
      # File logging, should be in a separate volume for performance reasons
      - name: AGENT_DIAGLOGPATH
        {{- if .Values.image.isWindows }}
        value: C:\\app-root\\azp-logs
        {{- else }}
        value: /app-root/azp-logs
        {{- end }}
      # Hide the agent credentials from the capabilities, for obvious security reasons
      - name: VSO_AGENT_IGNORE
        value: AZP_TOKEN,AZP_CLIENT_SECRET
      {{- if not .Values.image.isWindows }}
      # Allow agent to run as root (Linux only)
      - name: AGENT_ALLOW_RUNASROOT
        value: "1"
      {{- end }}
      # Agent name is dynamically set from arguments
      - name: AZP_AGENT_NAME
        {{- toYaml .Args.azpAgentName | nindent 8 }}
      {{- if and .Values.secret.create .Values.secret.azureKeyVault.enabled (.Capabilities.APIVersions.Has "secrets-store.csi.x-k8s.io/v1") }}
      # Credentials are read from the files mounted by the Secrets Store CSI Driver
      # The synchronized Kubernetes Secret only exists while a Pod mounts the volume, so it cannot be referenced here: KEDA resolves the env of the job template to scale from zero
      - name: AZP_URL_FILE
        {{- if .Values.image.isWindows }}
        value: C:\\secrets-store\\organization-url
        {{- else }}
        value: /mnt/secrets-store/organization-url
        {{- end }}
      - name: AZP_TOKEN_FILE
        {{- if .Values.image.isWindows }}
        value: C:\\secrets-store\\personal-access-token
        {{- else }}
        value: /mnt/secrets-store/personal-access-token
        {{- end }}
      {{- else }}
      # Azure DevOps org URL
      - name: AZP_URL
        valueFrom:
          secretKeyRef:
            name: {{ include "blue-agent.secretName" . }}
            key: organizationURL
      {{- end }}
      # Azure DevOps org pool name
      - name: AZP_POOL
        value: {{ .Values.pipelines.poolName | quote | required "A value for .Values.pipelines.poolName is required" }}
      {{- if eq (include "blue-agent.agentAuthType" .) "servicePrincipal" }}
      # Azure DevOps service principal allowing the agent to register itself to the pool
      - name: AZP_AUTH
        value: SP
      - name: AZP_CLIENT_ID
        value: {{ .Values.pipelines.auth.clientId | required "A value for .Values.pipelines.auth.clientId is required" | quote }}
      - name: AZP_TENANT_ID
        value: {{ .Values.pipelines.auth.tenantId | required "A value for .Values.pipelines.auth.tenantId is required" | quote }}
      - name: AZP_CLIENT_SECRET
        valueFrom:
          secretKeyRef:
            name: {{ include "blue-agent.secretName" . }}
            key: clientSecret
      {{- else if eq (include "blue-agent.agentAuthType" .) "workloadIdentity" }}
      # Microsoft Entra Workload ID allowing the agent to register itself to the pool, the webhook injects the AZURE_* variables
      - name: AZP_AUTH
        value: WI
      {{- else if not (and .Values.secret.create .Values.secret.azureKeyVault.enabled (.Capabilities.APIVersions.Has "secrets-store.csi.x-k8s.io/v1")) }}
      # Azure DevOps PAT allowing the agent to register itself to the pool
      - name: AZP_TOKEN
        valueFrom:
          secretKeyRef:
            name: {{ include "blue-agent.secretName" . }}
            key: personalAccessToken
      {{- end }}
      - name: AZP_TEMPLATE_JOB
        value: {{ .Args.isTemplateJob | quote }}
      {{- if hasKey .Args "idleTimeout" }}
      # Seconds to wait for a job before removing an idle agent, 0 disables the idle timeout
      - name: AZP_IDLE_TIMEOUT
        value: {{ .Args.idleTimeout | quote }}
      {{- end }}
      {{- if .Args.doNotDisruptDuringJob }}
      # The agent annotates its own Pod with "karpenter.sh/do-not-disrupt" when it starts a job
      - name: AZP_DO_NOT_DISRUPT_DURING_JOB
        value: "1"
      - name: AZP_POD_NAME
        valueFrom:
          fieldRef:
            apiVersion: v1
            fieldPath: metadata.name
      - name: AZP_POD_NAMESPACE
        valueFrom:
          fieldRef:
            apiVersion: v1
            fieldPath: metadata.namespace
      {{- end }}
      # Capabilities: START
      # Note: Used to filter the agents that are triggered by the KEDA scaler, allowing developers to select the right agent for their job.
      # OS flavor
      - name: flavor_{{ .Values.image.flavor | required "A value for .Values.image.flavor is required" }}
      # Blue Agent version
      - name: version_{{ default .Chart.Version .Values.image.version }}
      # Custom
      {{- range .Values.pipelines.capabilities }}
      - name: {{ . }}
      {{- end }}
      # Capabilities: END
      # Custom environment variables
      {{- with .Values.extraEnv }}
      {{- toYaml . | nindent 6 }}
      {{- end }}
    resources:
      {{- include "blue-agent.resources" . | nindent 6 }}
    volumeMounts:
      # Separate volume for file logs
      - name: azp-logs
        {{- if .Values.image.isWindows }}
        mountPath: C:\\app-root\\azp-logs
        {{- else }}
        mountPath: /app-root/azp-logs
        {{- end }}
      # Separate volume for job working directory
      - name: azp-work
        {{- if .Values.image.isWindows }}
        mountPath: C:\\app-root\\azp-work
        {{- else }}
        mountPath: /app-root/azp-work
        {{- end }}
      {{- if not .Values.image.isWindows }}
      # Separate volume for system temp files (Linux only)
      - name: local-tmp
        mountPath: /app-root/.local/tmp
      {{- end }}
      {{- if and .Values.secret.create .Values.secret.azureKeyVault.enabled (.Capabilities.APIVersions.Has "secrets-store.csi.x-k8s.io/v1") }}
      # Register the Azure Key Vault secret sync
      - name: secrets-store-inline
        {{- if .Values.image.isWindows }}
        mountPath: C:\\secrets-store
        {{- else }}
        mountPath: /mnt/secrets-store
        {{- end }}
        readOnly: true
      {{- end }}
      {{- with .Values.extraVolumeMounts }}
      {{- toYaml . | nindent 6 }}
      {{- end }}
volumes:
  # Separate volume for file logs
  - name: azp-logs
    emptyDir:
      sizeLimit: 1Gi
  # Separate volume for job working directory
  - name: azp-work
    {{- if .Values.pipelines.cache.volumeEnabled }}
    # Avoid using the host tmpdir for size limitations, performance concerns and data leakage in multi-tenant environments
    ephemeral:
      volumeClaimTemplate:
        spec:
          accessModes: [ "ReadWriteOnce" ]
          {{- with .Values.pipelines.cache.type }}
          storageClassName: {{ . | quote }}
          {{- end }}
          resources:
            requests:
              storage: {{ .Values.pipelines.cache.size | required "A value for .Values.pipelines.cache.size is required" }}
    {{- else }}
    # Host tmpdir is used, be careful with performance and data leakage
    emptyDir:
      sizeLimit: {{ .Values.pipelines.cache.size | required "A value for .Values.pipelines.cache.size is required" }}
    {{- end }}
  {{- if not .Values.image.isWindows }}
  # Separate volume for system temp files (Linux only)
  - name: local-tmp
    {{- if .Values.pipelines.tmpdir.volumeEnabled }}
    # Avoid using the host tmpdir for size limitations, performance concerns and data leakage in multi-tenant environments
    ephemeral:
      volumeClaimTemplate:
        spec:
          accessModes: [ "ReadWriteOnce" ]
          {{- with .Values.pipelines.tmpdir.type }}
          storageClassName: {{ . | quote }}
          {{- end }}
          resources:
            requests:
              storage: {{ .Values.pipelines.tmpdir.size | required "A value for .Values.pipelines.tmpdir.size is required" }}
    {{- else }}
    # Host tmpdir is used, be careful with performance and data leakage
    emptyDir:
      sizeLimit: {{ .Values.pipelines.tmpdir.size | required "A value for .Values.pipelines.tmpdir.size is required" }}
    {{- end }}
  {{- end }}
  {{- if and .Values.secret.create .Values.secret.azureKeyVault.enabled (.Capabilities.APIVersions.Has "secrets-store.csi.x-k8s.io/v1") }}
  # Register the Azure Key Vault secret sync
  - name: secrets-store-inline
    csi:
      driver: secrets-store.csi.k8s.io
      readOnly: true
      volumeAttributes:
        secretProviderClass: {{ include "blue-agent.fullname" . }}-azure
  {{- end }}
  {{- with .Values.extraVolumes }}
  # Custom volumes
  {{- toYaml . | nindent 2 }}
  {{- end }}
nodeSelector:
  {{- if .Values.image.isWindows }}
  # Run on Windows nodes
  kubernetes.io/os: windows
  {{- else }}
  # Run on Linux nodes
  kubernetes.io/os: linux
  {{- end }}
  {{- with .Values.extraNodeSelectors }}
  {{- toYaml . | nindent 2 }}
  {{- end }}
{{- with .Values.affinity }}
affinity:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.topologySpreadConstraints }}
topologySpreadConstraints:
  {{- tpl (toYaml .) $ | nindent 2 }}
{{- end }}
{{- with .Values.priorityClassName }}
priorityClassName: {{ . | quote }}
{{- end }}
{{- end }}
