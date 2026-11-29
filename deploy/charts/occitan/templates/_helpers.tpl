{{/*
Common labels applied to all resources.
*/}}
{{- define "occitan.labels" -}}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
app.kubernetes.io/part-of: occitan
{{- end }}

{{/*
Selector labels for a given component.
Usage: include "occitan.selectorLabels" (dict "component" "farga" "context" .)
*/}}
{{- define "occitan.selectorLabels" -}}
app.kubernetes.io/name: {{ .component }}
app.kubernetes.io/instance: {{ .context.Release.Name }}
{{- end }}

{{/*
PostgreSQL service hostname (bitnami subchart convention).
*/}}
{{- define "occitan.postgresHost" -}}
{{- printf "%s-postgresql" .Release.Name }}
{{- end }}

{{- define "occitan.openbao.configmap" -}}
apiVersion: v1
kind: ConfigMap
metadata:
  name: openbao-config
  annotations:
    argocd.argoproj.io/sync-wave: "-2"
  namespace: occitan-system
  labels:
    {{- include "occitan.labels" . | nindent 4 }}
data:
  config.hcl: |
    ui            = false
    disable_mlock = true

    storage "file" {
      path = "/bao/data"
    }

    listener "tcp" {
      address     = "0.0.0.0:8200"
      tls_disable = true
    }

    api_addr = "http://openbao:8200"

  entrypoint.sh: |
    #!/bin/sh
    # Tools available in openbao/openbao image: sh, bao, nc.  No curl/wget/python/grep.
    export BAO_ADDR=http://127.0.0.1:8200
    UNSEAL_FILE=/bao/data/.unseal-key
    TOKEN_FILE=/bao/data/.root-token

    bao server -config=/bao-config/config.hcl &
    BAO_PID=$!

    # Wait until TCP port 8200 accepts connections (nc -z exits 0 when open).
    while ! nc -z 127.0.0.1 8200 2>/dev/null; do sleep 0.3; done

    # bao status exits 0=unsealed, 1=error, 2=sealed, 3=standby.
    # Code 1 on uninitialized server — treat anything other than 0 as sealed/uninit.
    if bao status 2>/dev/null; then
      echo "[openbao] already initialised and unsealed"
    else
      if [ -f "$UNSEAL_FILE" ]; then
        # Initialised but sealed (normal pod restart): unseal with stored key.
        echo "[openbao] unsealing..."
        # The key is sent on stdin (`key=-`), never as an argument: `bao operator unseal <key>` would put it in the
        # process command line (readable via /proc by anything in the container). `operator unseal` cannot read
        # a non-terminal stdin, so use the equivalent write to sys/unseal.
        # Exit 0 from sys/unseal does not prove the pod is unsealed if the key threshold is above 1 (it is 1 here: init -key-shares=1
        # -key-threshold=1). The exit status is checked: a wrong or empty key must not print "unsealed" and leave the pod sealed and never Ready.
        if bao write sys/unseal key=- < "$UNSEAL_FILE" >/dev/null; then echo "[openbao] unsealed"
        else echo "[openbao] ERROR: unseal failed (wrong or empty key?)" >&2; kill $BAO_PID; exit 1; fi
      else
        # First run: initialise, save keys to PVC, unseal.
        echo "[openbao] first run — initialising..."
        INIT=$(bao operator init -key-shares=1 -key-threshold=1)
        # Parse table-format output using parameter expansion (no grep/awk needed).
        UNSEAL="" ; ROOT=""
        while IFS= read -r line; do
          case "$line" in
            "Unseal Key 1: "*)  UNSEAL="${line#Unseal Key 1: }" ;;
            "Initial Root Token: "*) ROOT="${line#Initial Root Token: }" ;;
          esac
        done <<EOF
    $INIT
    EOF
        if [ -z "$UNSEAL" ] || [ -z "$ROOT" ]; then
          # Never echo $INIT: it holds the unseal key and the root token, and pod logs are readable by
          # anything with log access (and shipped by log collectors).
          echo "[openbao] ERROR: could not parse init output (withheld: it contains the unseal key and root token)" >&2
          kill $BAO_PID; exit 1
        fi
        umask 077   # never world-readable, not even for the instant before the explicit chmod below (kept as a second guard)
        printf '%s' "$UNSEAL" > "$UNSEAL_FILE"
        printf '%s' "$ROOT"   > "$TOKEN_FILE"
        chmod 600 "$UNSEAL_FILE" "$TOKEN_FILE"
        echo "[openbao] keys written to PVC — run scripts/init-openbao.sh to sync k8s secret"
        if printf '%s' "$UNSEAL" | bao write sys/unseal key=- >/dev/null; then :
        else echo "[openbao] ERROR: unseal failed after init" >&2; kill $BAO_PID; exit 1; fi
        # Do not print the root token: it is on the PVC ($TOKEN_FILE) and is synced by scripts/init-openbao.sh.
        echo "[openbao] init + unseal complete"
      fi
    fi

    wait $BAO_PID
{{- end }}

{{- define "occitan.gardian.configmap" -}}
apiVersion: v1
kind: ConfigMap
metadata:
  name: gardian-oidc-policy
  annotations:
    argocd.argoproj.io/sync-wave: "-2"
  namespace: occitan-system
  labels:
    {{- include "occitan.labels" . | nindent 4 }}
data:
  oidc-policy.yaml: |
    issuer: "http://authentik:{{ .Values.authentik.port }}/application/o/gardian/"
    audience: "{{ .Values.authentik.gardianClientId }}"
    jwks_ttl_seconds: 300
    rules:
      - match:
          claim: groups
          value: occitan-admins
        grant:
          - "*"
      - match:
          claim: groups
          value: occitan-operators
        grant:
          - workspace:provision
          - audit:read
{{- end }}

{{- define "occitan.element.configmap" -}}
apiVersion: v1
kind: ConfigMap
metadata:
  name: element-config
  annotations:
    argocd.argoproj.io/sync-wave: "-2"
  namespace: occitan-system
  labels:
    {{- include "occitan.labels" . | nindent 4 }}
data:
  config.json: |
    {
      "default_server_config": {
        "m.homeserver": {
          "base_url": {{ default .Values.synapse.publicBaseurl .Values.element.homeserverBaseUrl | quote }}
        }
      },
      "disable_custom_urls": false,
      "disable_guests": false,
      "disable_3pid_login": true,
      "brand": {{ .Values.element.brand | quote }},
      "integrations_ui_url": null,
      "integrations_rest_url": null,
      "integrations_widgets_urls": [],
      "bug_report_endpoint_url": null,
      "show_labs_settings": true,
      "features": {
        "feature_mermaid": true
      }
    }
{{- end }}

{{- define "occitan.charradissa.configmap" -}}
apiVersion: v1
kind: ConfigMap
metadata:
  name: charradissa-config
  annotations:
    argocd.argoproj.io/sync-wave: "-2"
  namespace: occitan-system
  labels:
    {{- include "occitan.labels" . | nindent 4 }}
data:
  charradissa.toml: |
    [org]
    name = {{ .Values.charradissa.config.org.name | quote }}
    homeserver = {{ .Values.charradissa.config.org.homeserver | quote }}

    [backend]
    type = {{ .Values.charradissa.config.backend.type | quote }}

    [concierge]
    archival_interval_hours = {{ .Values.charradissa.config.concierge.archival_interval_hours }}
    convergence_interval_hours = {{ .Values.charradissa.config.concierge.convergence_interval_hours }}
    daily_token_budget = {{ .Values.charradissa.config.concierge.daily_token_budget }}

    [approval]
    timeout_minutes = {{ .Values.charradissa.config.approval.timeout_minutes }}

    [tasks]
    type = {{ .Values.charradissa.config.tasks.type | quote }}

    [projects]
    autodiscover = {{ .Values.charradissa.config.projects.autodiscover }}

    # Per-room agent routing. A blank default sends unrouted rooms nowhere (it wins over the GUILHEM_URL env var).
    # Each component room routes to its independent agent pod in the agents namespace.
    [agents]
    default = {{ .Values.charradissa.config.agents.default | quote }}

    [agents.routes]
    {{- range .Values.charradissa.config.agents.routes }}
    {{ .roomId | quote }} = {{ .agentUrl | quote }}
    {{- end }}
{{- end }}

{{/* Service type for a component (Caissa#132): LoadBalancer (default, unchanged), ClusterIP or NodePort. Anything else fails the render. */}}
{{- define "occitan.serviceType" -}}
{{- $t := default "LoadBalancer" . -}}
{{- if not (has $t (list "LoadBalancer" "ClusterIP" "NodePort")) -}}
{{- fail (printf "service.type must be LoadBalancer, ClusterIP or NodePort, got %q" $t) -}}
{{- end -}}
{{- $t -}}
{{- end }}
