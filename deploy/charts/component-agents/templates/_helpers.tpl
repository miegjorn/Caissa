{{- define "component-agents.configmap" -}}
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ .name }}-agent-caissa
  namespace: agents
  labels:
    app.kubernetes.io/name: {{ .name }}-agent
    app.kubernetes.io/part-of: occitan
    occitan/component: {{ .name }}
data:
  caissa.toml: |
    [caissa]
    farga_url = {{ $.Values.farga.url | quote }}
    project = {{ .name | quote }}
    pii_patterns = ["email", "phone"]
    workspaces_dir = "workspaces"
    fondament_path = "/fondament"
    fondament_url = {{ $.Values.fondament.url | quote }}
    generation = "{{ .name }}-agent"
    farga_mcp_url = {{ $.Values.farga.url | quote | replace "\"" "" | printf "%s/mcp" | quote }}
    dispatcher_mcp_url = "http://dispatcher.agents.svc.cluster.local:9090/mcp"
    nervi_mcp_url = "http://nervi.occitan-system.svc.cluster.local:8080/mcp"
    charradissa_mcp_url = "http://charradissa.occitan-system.svc.cluster.local:8448/mcp"
    chronicle_model = "claude-haiku-4-5-20251001"

    [sandbox]
    image = "caissa-sandbox:latest"
    network = "none"
    memory_limit = "2g"
{{- end }}
