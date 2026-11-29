{{- define "guilhem.configmap" -}}
apiVersion: v1
kind: ConfigMap
metadata:
  name: guilhem-caissa
  namespace: agents
  labels:
    app.kubernetes.io/name: guilhem
data:
  caissa.toml: |
    [caissa]
    farga_url = {{ .Values.farga.url | quote }}
    project = {{ .Values.farga.project | quote }}
    pii_patterns = ["email", "phone"]
    workspaces_dir = "workspaces"
    fondament_path = "/fondament"
    fondament_url = {{ .Values.fondament.url | quote }}
    generation = {{ .Values.generation | quote }}
    farga_mcp_url = "http://farga.occitan-system.svc.cluster.local:7500/mcp"
    dispatcher_mcp_url = "http://dispatcher.agents.svc.cluster.local:9090/mcp"
    charradissa_mcp_url = "http://charradissa.occitan-system.svc.cluster.local:8448/mcp"
    nervi_mcp_url = "http://nervi.occitan-system.svc.cluster.local:8080/mcp"
    # Haiku for routine chronicle runs — cheapest model, right for observation tasks.
    # Override: CHRONICLE_MODEL env or set chronicle_model here for a different model.
    # A-8: cost-aware model selection — Haiku tier for observation/chronicle tasks.
    # Stable alias (no date stamp) so the chart tracks the current Haiku 4.5 model
    # head without requiring a chart bump on each model snapshot release.
    chronicle_model = "claude-haiku-4-5"
    # Sonnet for dream runs — synthesis requires more capability than chronicle.
    dream_model = {{ .Values.dream.model | quote }}

    # SRE watchdog thresholds (Caissa#15)
    sre_health_timeout_secs = {{ .Values.sre.healthTimeoutSecs }}
    sre_watchdog_interval_secs = {{ .Values.sre.watchdogIntervalSecs }}
    sre_chronicle_max_age_hours = {{ .Values.sre.chronicleMaxAgeHours }}

    [sandbox]
    image = "caissa-sandbox:latest"
    network = "none"
    memory_limit = "2g"
{{- end }}
