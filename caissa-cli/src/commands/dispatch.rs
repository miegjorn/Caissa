//! Dispatcher — MCP server that creates k8s agent Jobs on behalf of Guilhem.
//!
//! Runs in k8s with a ServiceAccount that has permission to create/watch Jobs
//! in the `agents` namespace. Guilhem calls this via MCP tools from his session.
//!
//! MCP tools:
//!   invoke_agent      — create a k8s Job for a domain/facet agent
//!   get_agent_result  — check Job status and read the assignment's Nervi reply
//!   list_agent_specs  — list known domain/facet combinations

use axum::{extract::State, http::StatusCode, routing::post, Json, Router};
use k8s_openapi::api::batch::v1::{Job, JobSpec};
use k8s_openapi::api::core::v1::{
    Container, EmptyDirVolumeSource, EnvVar, EnvVarSource, LocalObjectReference, PodSpec,
    PodTemplateSpec, SecretKeySelector, Volume, VolumeMount,
};
use k8s_openapi::apimachinery::pkg::apis::meta::v1::ObjectMeta;
use kube::{api::PostParams, Api, Client};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::sync::Arc;

// ── Scope rule structs ─────────────────────────────────────────────────────────

#[derive(Clone, Debug)]
struct ScopeRule {
    /// The caller component this rule applies to ("guilhem", etc.).
    /// "*" means applies to any caller not matched by a more specific rule.
    caller_identity: String,
    /// If set, the facet must be one of these values.
    allowed_facets: Option<Vec<String>>,
    /// If true, domain must equal caller component.
    domain_must_match_caller: bool,
}

#[derive(Clone, Debug, Default)]
struct ScopeRules(Vec<ScopeRule>);

/// Stances that carry no dispatch authority. Agents in these postures evaluate
/// or advise — they do not build teams or spawn parallel workers.
const NO_DISPATCH_STANCES: &[&str] = &[
    "advisor", "reviewer", "challenger", "investigator", "facilitator",
];

/// Parse caller field — format is "{component}" (legacy) or "{component}/{facet}/{stance}".
/// Returns (component, stance).
fn parse_caller(caller: &str) -> (&str, Option<&str>) {
    let mut parts = caller.splitn(3, '/');
    let component = parts.next().unwrap_or(caller);
    let _facet = parts.next();
    let stance = parts.next();
    (component, stance)
}

impl ScopeRules {
    fn validate(&self, caller: &str, domain: &str, facet: &str) -> anyhow::Result<()> {
        let (component, stance) = parse_caller(caller);

        // Stance gate: advisory/evaluation stances carry no dispatch authority.
        if let Some(s) = stance {
            anyhow::ensure!(
                !NO_DISPATCH_STANCES.contains(&s),
                "scope violation: stance '{}' carries no dispatch authority; \
                 agents in advisory or evaluation stances do not build teams. \
                 Only coordinator/contributor stances may invoke agents.",
                s
            );
        }

        // Look for a rule matching this specific caller component
        let matched = self.0.iter().find(|r| r.caller_identity == component);
        // Fallback wildcard rule
        let wildcard = self.0.iter().find(|r| r.caller_identity == "*");
        let rule = matched.or(wildcard);

        if let Some(r) = rule {
            if let Some(allowed) = &r.allowed_facets {
                anyhow::ensure!(
                    allowed.iter().any(|f| f == facet),
                    "scope violation: {} may only invoke facets {:?} (got '{}'); \
                     route component work via nervi_publish instead",
                    component, allowed, facet
                );
            }
            // contributor stance always restricts to own domain regardless of the rule
            let must_match = r.domain_must_match_caller || stance == Some("contributor");
            if must_match {
                anyhow::ensure!(
                    domain == component,
                    "scope violation: {} may only invoke agents in its own domain (got domain='{}'); \
                     pass the puck back to Guilhem via nervi_publish if cross-component coordination is needed",
                    component, domain
                );
            }
        } else {
            // No rule loaded — hardcoded safe defaults
            if component != "guilhem" {
                anyhow::ensure!(
                    domain == component,
                    "scope violation: {} may only invoke agents in its own domain (got domain='{}'); \
                     pass the puck back to Guilhem via nervi_publish if cross-component coordination is needed",
                    component, domain
                );
            }
            // guilhem with no loaded rules: no facet/domain restrictions (fail-open for org orchestrator)
        }
        Ok(())
    }
}

// ── Skill YAML deserialization structs ────────────────────────────────────────

// Used only for parsing fondament skill YAML at startup
#[derive(serde::Deserialize, Default)]
struct SkillInvokeAgentRules {
    caller_identity: Option<String>,
    #[serde(default)]
    allowed_facets: Option<Vec<String>>,
    #[serde(default)]
    domain_must_match_caller: bool,
}
#[derive(serde::Deserialize, Default)]
struct SkillDispatcherRules {
    invoke_agent: Option<SkillInvokeAgentRules>,
}
#[derive(serde::Deserialize, Default)]
struct SkillRulesFile {
    #[serde(default)]
    dispatcher: Option<SkillDispatcherRules>,
}
#[derive(serde::Deserialize)]
struct SkillFile {
    #[serde(default)]
    rules: Option<SkillRulesFile>,
}

// ── State ─────────────────────────────────────────────────────────────────────

#[derive(Clone)]
struct DispatchState {
    k8s: Arc<Client>,
    agent_image: String,
    agents_namespace: String,
    farga_url: String,
    farga_mcp_url: String,
    nervi_mcp_url: String,
    scope_rules: Arc<ScopeRules>,
    nervi: Arc<nervi_core::NerviClient>,
}

// ── JSON-RPC 2.0 (shared pattern with Farga MCP) ─────────────────────────────

#[derive(Debug, Deserialize)]
struct JsonRpcRequest {
    id: Option<Value>,
    method: String,
    params: Option<Value>,
}

#[derive(Debug, Serialize)]
struct JsonRpcResponse {
    jsonrpc: &'static str,
    id: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<JsonRpcError>,
}

#[derive(Debug, Serialize)]
struct JsonRpcError {
    code: i32,
    message: String,
}

impl JsonRpcResponse {
    fn ok(id: Option<Value>, result: Value) -> Self {
        Self { jsonrpc: "2.0", id, result: Some(result), error: None }
    }
    fn err(id: Option<Value>, code: i32, message: impl Into<String>) -> Self {
        Self { jsonrpc: "2.0", id, result: None, error: Some(JsonRpcError { code, message: message.into() }) }
    }
}

fn text_result(text: impl Into<String>) -> Value {
    json!({ "content": [{ "type": "text", "text": text.into() }] })
}

// ── Tool definitions ──────────────────────────────────────────────────────────

fn tool_list() -> Value {
    json!({
        "tools": [
            {
                "name": "invoke_agent",
                "description": "Spawn a domain/facet agent as a k8s Job. The agent runs non-interactively, executes the task, writes its result to Farga under session_id, then exits. Returns a job_id for status polling.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "domain": {
                            "type": "string",
                            "description": "Component domain: farga | gardian | amassada | charradissa | cor | caissa | fondament | occitan"
                        },
                        "facet": {
                            "type": "string",
                            "description": "Role facet: architect | cloud-architect | aws-architect | azure-architect | gcp-architect | intake-architect | developer | qa | infra | db | security | reviewer | analyst | writer | librarian | axiom-evaluator | tech-moderator | project-moderator | review-moderator"
                        },
                        "task": {
                            "type": "string",
                            "description": "The task for the agent to perform. Be specific — this becomes the claude --print prompt."
                        },
                        "context": {
                            "type": "string",
                            "description": "Pre-assembled domain+facet context markdown. Written to /workspace/CLAUDE.md before the agent runs. Load from /fondament/domains/<domain>.yaml for domain context. For facet context, the filename does NOT match the facet keyword — use this mapping: architect->app-architect.yaml, cloud-architect->cloud-architect.yaml, aws-architect->aws-architect.yaml, azure-architect->azure-architect.yaml, gcp-architect->gcp-architect.yaml, intake-architect->intake-architect.yaml, developer->developer.yaml, infra->infra-engineer.yaml, qa->qa-engineer.yaml, security->security-analyst.yaml, db->data-architect.yaml, reviewer->code-reviewer.yaml, analyst->business-analyst.yaml, writer->technical-writer.yaml, librarian->librarian.yaml, axiom-evaluator->axiom-evaluator.yaml, tech-moderator->tech-moderator.yaml, project-moderator->project-moderator.yaml, review-moderator->review-moderator.yaml. Read /fondament/roles/<mapped-filename> in your session."
                        },
                        "allowed_tools": {
                            "type": "string",
                            "description": "Comma-separated Claude tool names for the spawned agent, read from the facet file's tools.always_on list (same file as the context mapping above). Native tools pass through as-is (Bash, Edit, Write); Mcp tools are formatted as mcp__<server>__<tool> (e.g. mcp__farga__search_signals). Defaults to a read-only Farga tool set if omitted."
                        },
                        "session_id": {
                            "type": "string",
                            "description": "Session identifier. The agent writes its result as a Farga Signal under this project name. Use a unique ID per invocation so you can retrieve the result."
                        },
                        "caller": {
                            "type": "string",
                            "description": "Caller identity. REQUIRED. Format: '{component}/{facet}/{stance}' (e.g. 'nervi/app-architect/coordinator') or legacy '{component}' (e.g. 'guilhem', 'nervi'). Stance determines dispatch authority: coordinator and contributor may dispatch; advisor, reviewer, challenger, investigator, and facilitator may not. contributor stance restricts dispatch to own domain. coordinator stance allows cross-domain architecture facets."
                        }
                    },
                    "required": ["domain", "facet", "task", "session_id", "caller"]
                }
            },
            {
                "name": "get_agent_result",
                "description": "Check the status of a dispatched agent Job and retrieve its result from Farga when complete.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "job_id": {
                            "type": "string",
                            "description": "The job_id returned by invoke_agent."
                        },
                        "assignment_id": {
                            "type": "string",
                            "description": "The assignment_id returned by invoke_agent — used to read the reply from its Nervi queue."
                        }
                    },
                    "required": ["job_id", "assignment_id"]
                }
            },
            {
                "name": "list_agent_specs",
                "description": "List all available domain/facet combinations that can be invoked.",
                "inputSchema": {
                    "type": "object",
                    "properties": {}
                }
            }
        ]
    })
}

// ── HTTP handler ──────────────────────────────────────────────────────────────

async fn handle_mcp(
    State(state): State<DispatchState>,
    Json(req): Json<JsonRpcRequest>,
) -> (StatusCode, Json<JsonRpcResponse>) {
    let id = req.id.clone();
    let result = dispatch(&state, &req.method, req.params).await;
    match result {
        Ok(v) => (StatusCode::OK, Json(JsonRpcResponse::ok(id, v))),
        Err(e) => (StatusCode::OK, Json(JsonRpcResponse::err(id, -32603, e.to_string()))),
    }
}

async fn dispatch(
    state: &DispatchState,
    method: &str,
    params: Option<Value>,
) -> anyhow::Result<Value> {
    match method {
        "initialize" => Ok(json!({
            "protocolVersion": "2024-11-05",
            "capabilities": { "tools": {} },
            "serverInfo": { "name": "dispatcher", "version": "0.1.0" }
        })),
        "tools/list" => Ok(tool_list()),
        "tools/call" => {
            let params = params.unwrap_or(Value::Null);
            let name = params["name"].as_str().unwrap_or("");
            let args = &params["arguments"];
            call_tool(state, name, args).await
        }
        "notifications/initialized" => Ok(json!({})),
        _ => anyhow::bail!("unknown method: {}", method),
    }
}

async fn call_tool(state: &DispatchState, name: &str, args: &Value) -> anyhow::Result<Value> {
    match name {
        "invoke_agent" => {
            let domain = args["domain"].as_str().unwrap_or("").to_string();
            let facet = args["facet"].as_str().unwrap_or("").to_string();
            let task = args["task"].as_str().unwrap_or("").to_string();
            let context = args["context"].as_str().unwrap_or("").to_string();
            let allowed_tools = args["allowed_tools"].as_str()
                .unwrap_or("mcp__farga__search_signals,mcp__farga__read_context")
                .to_string();
            let session_id = args["session_id"].as_str().unwrap_or("").to_string();
            // model for complementary runs (claude* default, grok* for Grok-backed agents)
            let model = args["model"].as_str().unwrap_or("claude-sonnet-4-6").to_string();

            anyhow::ensure!(!domain.is_empty(), "domain is required");
            anyhow::ensure!(!facet.is_empty(), "facet is required");
            anyhow::ensure!(!task.is_empty(), "task is required");
            anyhow::ensure!(!session_id.is_empty(), "session_id is required");

            let caller = args["caller"].as_str().unwrap_or("");
            anyhow::ensure!(
                !caller.is_empty(),
                "caller is required — pass caller='guilhem' (org agent) or caller='<component>' (component agent)"
            );
            state.scope_rules.validate(caller, &domain, &facet)?;

            let assignment_id = format!("assign-{}", &uuid::Uuid::new_v4().to_string()[..12]);
            let (_request_subject, reply_subject) = corrier_core::mint_assignment_subjects(&assignment_id);

            let job_id = create_agent_job(
                &state.k8s,
                &domain,
                &facet,
                &task,
                &context,
                &allowed_tools,
                &session_id,
                &model,
                &state.agent_image,
                &state.agents_namespace,
                &state.farga_url,
                &state.farga_mcp_url,
                &state.nervi_mcp_url,
                &reply_subject,
            )
            .await?;

            tracing::info!("spawned agent job: {} ({}/{}), assignment {}", job_id, domain, facet, assignment_id);
            Ok(text_result(format!(
                "Agent job dispatched.\njob_id: {}\nsession_id: {}\nassignment_id: {}\n\nPoll with get_agent_result(job_id=\"{}\", assignment_id=\"{}\") to check status.",
                job_id, session_id, assignment_id, job_id, assignment_id
            )))
        }

        "get_agent_result" => {
            let job_id = args["job_id"].as_str().unwrap_or("").to_string();
            let assignment_id = args["assignment_id"].as_str().unwrap_or("").to_string();
            anyhow::ensure!(!job_id.is_empty(), "job_id is required");
            anyhow::ensure!(!assignment_id.is_empty(), "assignment_id is required");

            let (_request_subject, reply_subject) = corrier_core::mint_assignment_subjects(&assignment_id);
            let result = check_assignment_result(&state.nervi, &state.k8s, &state.agents_namespace, &job_id, &reply_subject).await?;
            Ok(text_result(result))
        }

        "list_agent_specs" => {
            let specs = list_specs();
            Ok(text_result(specs))
        }

        _ => anyhow::bail!("unknown tool: {}", name),
    }
}

// ── k8s Job creation ──────────────────────────────────────────────────────────

#[allow(clippy::too_many_arguments)]
async fn create_agent_job(
    client: &Client,
    domain: &str,
    facet: &str,
    task: &str,
    context: &str,
    allowed_tools: &str,
    session_id: &str,
    model: &str,
    image: &str,
    namespace: &str,
    farga_url: &str,
    farga_mcp_url: &str,
    nervi_mcp_url: &str,
    reply_subject: &str,
) -> anyhow::Result<String> {
    let short_id = &uuid::Uuid::new_v4().to_string()[..8];
    let job_name = format!("agent-{}-{}-{}", domain, facet, short_id);

    let mut env = vec![
        env_val("DOMAIN", domain),
        env_val("FACET", facet),
        env_val("TASK", task),
        env_val("AGENT_CONTEXT", context),
        env_val("ALLOWED_TOOLS", allowed_tools),
        env_val("SESSION_ID", session_id),
        env_val("FARGA_URL", farga_url),
        env_val("FARGA_MCP_URL", farga_mcp_url),
        env_val("MODEL", model),
        env_val("ASSIGNMENT_REPLY_SUBJECT", reply_subject),
        env_val("NATS_URL", "nats://nervi-nats.occitan-system.svc.cluster.local:4222"),
        env_val("NERVI_MCP_URL", nervi_mcp_url),
        // Anthropic credentials from the cluster secret (for claude* models): see `anthropic_env_vars`.
        // Optional provider API keys for OpenAI-compatible shim (xAI, OpenAI, Qwen, …)
        EnvVar {
            name: "XAI_API_KEY".into(),
            value_from: Some(EnvVarSource {
                secret_key_ref: Some(SecretKeySelector {
                    name: Some("xai".into()),
                    key: "api-key".into(),
                    optional: Some(true),
                }),
                ..Default::default()
            }),
            ..Default::default()
        },
        EnvVar {
            name: "OPENAI_API_KEY".into(),
            value_from: Some(EnvVarSource {
                secret_key_ref: Some(SecretKeySelector {
                    name: Some("openai".into()),
                    key: "api-key".into(),
                    optional: Some(true),
                }),
                ..Default::default()
            }),
            ..Default::default()
        },
        EnvVar {
            name: "GEMINI_API_KEY".into(),
            value_from: Some(EnvVarSource {
                secret_key_ref: Some(SecretKeySelector {
                    name: Some("gemini".into()),
                    key: "api-key".into(),
                    optional: Some(true),
                }),
                ..Default::default()
            }),
            ..Default::default()
        },
        EnvVar {
            name: "QWEN_API_KEY".into(),
            value_from: Some(EnvVarSource {
                secret_key_ref: Some(SecretKeySelector {
                    name: Some("qwen".into()),
                    key: "api-key".into(),
                    optional: Some(true),
                }),
                ..Default::default()
            }),
            ..Default::default()
        },
        farga_auth_env_var(),
    ];
    env.extend(anthropic_env_vars(anthropic_credential_is_oauth()));

    let job = build_job(&job_name, domain, facet, session_id, namespace, image, env);

    let api: Api<Job> = Api::namespaced(client.clone(), namespace);
    api.create(&PostParams::default(), &job).await
        .map_err(|e| anyhow::anyhow!("k8s job create failed: {}", e))?;

    Ok(job_name)
}

/// Whether the cluster's Anthropic credential is a Claude OAuth token (`claude setup-token`, `sk-ant-oat…`) rather than a console
/// API key. The dispatcher chart sets `ANTHROPIC_CREDENTIAL_TYPE=oauth` from `anthropic.credentialType` (Caissa#124); anything else,
/// including unset, keeps today's behaviour.
fn anthropic_credential_is_oauth() -> bool {
    anthropic_credential_is_oauth_from(std::env::var("ANTHROPIC_CREDENTIAL_TYPE").ok().as_deref())
}

fn anthropic_credential_is_oauth_from(configured: Option<&str>) -> bool {
    configured.map(|v| v.trim().eq_ignore_ascii_case("oauth")).unwrap_or(false)
}

/// The Anthropic credentials of a dispatched Job, from Secret `anthropic`.
/// - `ANTHROPIC_API_KEY` (key `api-key`): required unless the credential type is `oauth` (then optional, so the Job starts with only
///   an OAuth token in the Secret).
/// - `CLAUDE_CODE_OAUTH_TOKEN` (key `oauth-token`): always optional. An OAuth token sent as `ANTHROPIC_API_KEY` is rejected (401),
///   and Claude Code prefers the API key when both are set, so `sandbox/entrypoint.sh` drops `ANTHROPIC_API_KEY` when this one is
///   present (the same rule as `prefer_oauth_over_api_key` for caissa-cli's own children).
fn anthropic_env_vars(oauth: bool) -> Vec<EnvVar> {
    let secret_env = |name: &str, key: &str, optional: bool| EnvVar {
        name: name.into(),
        value_from: Some(EnvVarSource {
            secret_key_ref: Some(SecretKeySelector { name: Some("anthropic".into()), key: key.into(), optional: Some(optional) }),
            ..Default::default()
        }),
        ..Default::default()
    };
    vec![
        secret_env("ANTHROPIC_API_KEY", "api-key", oauth),
        secret_env("CLAUDE_CODE_OAUTH_TOKEN", "oauth-token", true),
    ]
}

/// `FARGA_AUTH_TOKEN` from the minter-written Secret (Farga#19, Caissa#80).
/// `optional`: the Job must still start while Farga runs with `FARGA_AUTH_MODE=off`
/// or before the minter has populated the Secret in this namespace.
fn farga_auth_env_var() -> EnvVar {
    EnvVar {
        name: caissa_core::farga_auth::ENV_TOKEN.into(),
        value_from: Some(EnvVarSource {
            secret_key_ref: Some(SecretKeySelector {
                name: Some(caissa_core::farga_auth::SECRET_NAME.into()),
                key: caissa_core::farga_auth::SECRET_KEY.into(),
                optional: Some(true),
            }),
            ..Default::default()
        }),
        ..Default::default()
    }
}

fn env_val(name: &str, value: &str) -> EnvVar {
    EnvVar { name: name.into(), value: Some(value.into()), ..Default::default() }
}

/// Same OpenBao KV reads + git credential file layout as the `fetch-tokens` init
/// container in `deploy/charts/guilhem/templates/guilhem.yaml` — kept identical so
/// dispatched agents authenticate the same way Guilhem's own pod does.
const FETCH_TOKENS_SCRIPT: &str = r#"set -eu
export BAO_ADDR=http://openbao.occitan-system.svc.cluster.local:8200
GL=$(bao kv get -field=value secret/occitan/gitlab)
umask 077
bao kv get -field=value secret/occitan/github-app-id > /creds/github-app-id
bao kv get -field=value secret/occitan/github-app-installation-id > /creds/github-app-installation-id
bao kv get -field=value secret/occitan/github-app-private-key > /creds/github-app-private-key.pem
cat > /creds/tokens.env <<EOF
export GITLAB_TOKEN='$GL'
export GITLAB_PAT_TOKEN='$GL'
EOF
cat > /creds/.git-credentials <<EOF
https://oauth2:$GL@gitlab.com
EOF
cat > /creds/.gitconfig <<'EOF'
[credential]
    helper = store --file=/creds/.git-credentials
[user]
    name = Guilhem de Tudela
    email = guilhem@occitane.guilhem
[safe]
    directory = *
EOF
echo "tokens + git creds written to /creds"
"#;

/// OpenBao image providing the `bao` CLI for the `fetch-tokens` initContainer of dispatched Jobs. Pinned:
/// `latest` is not reproducible and the OpenBao server image fails to start on it. Keep in step with
/// `openbaoImage` in the guilhem/component-agents charts and `openbao.image` in the occitan chart.
const OPENBAO_IMAGE: &str = "openbao/openbao:2.3.1";

/// Name of the Secret (key `token`) holding the OpenBao token the fetch-tokens initContainer uses. Defaults to the
/// legacy ROOT-token Secret `openbao`; the dispatcher chart sets `OPENBAO_TOKEN_SECRET` to the scoped, read-only
/// `openbao-token-jobs` (Caissa#86; the dispatched Jobs read only gitlab and github-app, never the Matrix passwords). A blank value means the default.
fn openbao_token_secret() -> String {
    openbao_token_secret_from(std::env::var("OPENBAO_TOKEN_SECRET").ok().as_deref())
}

fn openbao_token_secret_from(configured: Option<&str>) -> String {
    configured.map(str::trim).filter(|s| !s.is_empty()).unwrap_or("openbao").to_string()
}

fn fetch_tokens_init_container() -> Container {
    fetch_tokens_init_container_with(&openbao_token_secret())
}

fn fetch_tokens_init_container_with(token_secret: &str) -> Container {
    Container {
        name: "fetch-tokens".into(),
        image: Some(OPENBAO_IMAGE.into()),
        image_pull_policy: Some("IfNotPresent".into()),
        command: Some(vec!["/bin/sh".into(), "-c".into()]),
        args: Some(vec![FETCH_TOKENS_SCRIPT.into()]),
        env: Some(vec![EnvVar {
            name: "BAO_TOKEN".into(),
            value_from: Some(EnvVarSource {
                secret_key_ref: Some(SecretKeySelector {
                    name: Some(token_secret.into()),
                    key: "token".into(),
                    optional: None,
                }),
                ..Default::default()
            }),
            ..Default::default()
        }]),
        volume_mounts: Some(vec![VolumeMount {
            name: "creds".into(),
            mount_path: "/creds".into(),
            ..Default::default()
        }]),
        ..Default::default()
    }
}

/// Builds the k8s Job spec for a dispatched domain/facet agent. Pulled out as a
/// pure function so the pod spec (in particular `image_pull_secrets`) can be
/// unit-tested without a real k8s client.
fn build_job(
    job_name: &str,
    domain: &str,
    facet: &str,
    session_id: &str,
    namespace: &str,
    image: &str,
    env: Vec<EnvVar>,
) -> Job {
    Job {
        metadata: ObjectMeta {
            name: Some(job_name.into()),
            namespace: Some(namespace.into()),
            labels: Some([
                ("app.kubernetes.io/managed-by".into(), "caissa-dispatcher".into()),
                ("caissa.io/domain".into(), domain.into()),
                ("caissa.io/facet".into(), facet.into()),
                ("caissa.io/session".into(), session_id.into()),
            ].into()),
            ..Default::default()
        },
        spec: Some(JobSpec {
            ttl_seconds_after_finished: Some(600),
            backoff_limit: Some(1),
            template: PodTemplateSpec {
                metadata: None,
                spec: Some(PodSpec {
                    restart_policy: Some("Never".into()),
                    image_pull_secrets: Some(vec![LocalObjectReference {
                        name: Some("ghcr-creds".into()),
                    }]),
                    init_containers: Some(vec![fetch_tokens_init_container()]),
                    containers: vec![Container {
                        name: "agent".into(),
                        image: Some(image.into()),
                        // AGENT_IMAGE is a floating tag (e.g. ghcr.io/miegjorn/caissa-sandbox:guilhem),
                        // not a digest. Kubernetes defaults non-":latest" tags to IfNotPresent, which
                        // would silently keep using whatever this node cached the first time any job
                        // ever pulled the tag — never picking up newer pushes under the same name.
                        image_pull_policy: Some("Always".into()),
                        env: Some(env),
                        volume_mounts: Some(vec![VolumeMount {
                            name: "creds".into(),
                            mount_path: "/creds".into(),
                            ..Default::default()
                        }]),
                        ..Default::default()
                    }],
                    volumes: Some(vec![Volume {
                        name: "creds".into(),
                        empty_dir: Some(EmptyDirVolumeSource {
                            medium: Some("Memory".into()),
                            ..Default::default()
                        }),
                        ..Default::default()
                    }]),
                    ..Default::default()
                }),
            },
            ..Default::default()
        }),
        ..Default::default()
    }
}

// ── Assignment result read ────────────────────────────────────────────────────

async fn check_assignment_result(
    nervi: &nervi_core::NerviClient,
    client: &Client,
    namespace: &str,
    job_id: &str,
    reply_subject: &str,
) -> anyhow::Result<String> {
    let messages = nervi.subscribe(reply_subject, 1).await?;
    if let Some(msg) = messages.into_iter().next() {
        return Ok(format!("status: completed\n\n{}", msg.payload));
    }

    // No reply yet -- fall back to Job status for a pending/running/failed signal.
    let api: Api<Job> = Api::namespaced(client.clone(), namespace);
    let job = api.get(job_id).await
        .map_err(|e| anyhow::anyhow!("k8s job get failed ({}): {}", job_id, e))?;
    let status = job.status.unwrap_or_default();
    if status.failed.unwrap_or(0) > 0 {
        Ok(format!("status: failed (check pod logs: kubectl logs -n {} -l job-name={})", namespace, job_id))
    } else if status.active.unwrap_or(0) > 0 {
        Ok("status: running".into())
    } else {
        Ok("status: pending".into())
    }
}

// ── Agent spec catalog ────────────────────────────────────────────────────────

fn list_specs() -> String {
    let domains = ["occitan", "farga", "gardian", "amassada", "charradissa", "cor", "caissa", "fondament", "nervi"];
    let facets = [
        // architects
        "architect", "cloud-architect", "aws-architect", "azure-architect", "gcp-architect", "intake-architect",
        // implementation
        "developer", "qa", "infra", "db", "security",
        // review / evaluation
        "reviewer", "axiom-evaluator",
        // knowledge / docs
        "analyst", "writer", "librarian",
        // moderators
        "tech-moderator", "project-moderator", "review-moderator",
    ];

    let mut lines = vec!["Available domain/facet combinations:\n".to_string()];
    for domain in domains {
        for facet in facets {
            lines.push(format!("  {}/{}", domain, facet));
        }
    }
    lines.push(
        "\nFacet keyword → Fondament role file mapping:\n\
         architect->app-architect.yaml, cloud-architect->cloud-architect.yaml,\n\
         aws-architect->aws-architect.yaml, azure-architect->azure-architect.yaml,\n\
         gcp-architect->gcp-architect.yaml, intake-architect->intake-architect.yaml,\n\
         developer->developer.yaml, qa->qa-engineer.yaml, infra->infra-engineer.yaml,\n\
         db->data-architect.yaml, security->security-analyst.yaml,\n\
         reviewer->code-reviewer.yaml, axiom-evaluator->axiom-evaluator.yaml,\n\
         analyst->business-analyst.yaml, writer->technical-writer.yaml, librarian->librarian.yaml,\n\
         tech-moderator->tech-moderator.yaml, project-moderator->project-moderator.yaml,\n\
         review-moderator->review-moderator.yaml.\n\
         \n\
         Load domain context from /fondament/domains/<domain>.yaml.\n\
         Read the facet file's tools.always_on list and pass it as invoke_agent's\n\
         allowed_tools (comma-separated MCP tool names: mcp__<server>__<tool>).\n\
         \n\
         Caller format: '{component}/{facet}/{stance}' or legacy '{component}'.\n\
         Stances with dispatch authority: coordinator, contributor.\n\
         Stances without dispatch authority: advisor, reviewer, challenger, investigator, facilitator.".into()
    );
    lines.join("\n")
}

// ── Scope rules loader ────────────────────────────────────────────────────────

async fn load_scope_rules(fondament_url: &str) -> ScopeRules {
    let client = reqwest::Client::new();
    let skill_ids = [
        "caissa/scope-org-orchestrator",
        "caissa/scope-component-orchestrator",
    ];
    let mut rules = Vec::new();

    for skill_id in &skill_ids {
        let url = format!("{}/raw/{}@latest", fondament_url, skill_id);
        let result = client
            .get(&url)
            .timeout(std::time::Duration::from_secs(5))
            .send()
            .await;

        match result {
            Ok(resp) if resp.status().is_success() => {
                if let Ok(text) = resp.text().await {
                    match serde_yaml::from_str::<SkillFile>(&text) {
                        Ok(skill) => {
                            if let Some(dispatcher) = skill.rules.and_then(|r| r.dispatcher) {
                                if let Some(ia) = dispatcher.invoke_agent {
                                    if let Some(caller_id) = ia.caller_identity {
                                        rules.push(ScopeRule {
                                            caller_identity: caller_id,
                                            allowed_facets: ia.allowed_facets,
                                            domain_must_match_caller: ia.domain_must_match_caller,
                                        });
                                    } else if ia.domain_must_match_caller {
                                        // Component rule: applies to all callers not otherwise matched
                                        rules.push(ScopeRule {
                                            caller_identity: "*".to_string(),
                                            allowed_facets: None,
                                            domain_must_match_caller: true,
                                        });
                                    }
                                    tracing::info!("loaded scope rule from {}", skill_id);
                                }
                            }
                        }
                        Err(e) => tracing::warn!("failed to parse skill {}: {}", skill_id, e),
                    }
                }
            }
            Ok(resp) => tracing::warn!("skill {} returned {}", skill_id, resp.status()),
            Err(e) => tracing::warn!("failed to fetch skill {}: {}", skill_id, e),
        }
    }

    if rules.is_empty() {
        tracing::warn!("no scope rules loaded from fondament-server — using hardcoded defaults");
    } else {
        tracing::info!("loaded {} scope rule(s) from fondament-server", rules.len());
    }

    ScopeRules(rules)
}

// ── Entry point ───────────────────────────────────────────────────────────────

pub async fn run(port: u16) -> anyhow::Result<()> {
    let agent_image = std::env::var("AGENT_IMAGE")
        .unwrap_or_else(|_| "caissa-sandbox:guilhem".into());
    let agents_namespace = std::env::var("AGENTS_NAMESPACE")
        .unwrap_or_else(|_| "agents".into());
    let farga_url = std::env::var("FARGA_URL")
        .unwrap_or_else(|_| "http://farga.occitan-system.svc.cluster.local:7500".into());
    let farga_mcp_url = std::env::var("FARGA_MCP_URL")
        .unwrap_or_else(|_| "http://farga.occitan-system.svc.cluster.local:7500/mcp".into());
    let nervi_mcp_url = std::env::var("NERVI_MCP_URL")
        .unwrap_or_else(|_| "http://nervi.occitan-system.svc.cluster.local:8080/mcp".into());
    let fondament_url = std::env::var("FONDAMENT_URL")
        .unwrap_or_else(|_| "http://fondament.occitan-system.svc.cluster.local:7800".into());
    let nats_url = std::env::var("NATS_URL")
        .unwrap_or_else(|_| "nats://nervi-nats.occitan-system.svc.cluster.local:4222".into());

    let k8s = Client::try_default().await
        .map_err(|e| anyhow::anyhow!("k8s client init failed: {}", e))?;
    let nervi = nervi_core::NerviClient::connect(&nats_url).await
        .map_err(|e| anyhow::anyhow!("nervi client init failed: {}", e))?;

    let scope_rules = Arc::new(load_scope_rules(&fondament_url).await);

    tracing::info!("dispatcher starting on :{}", port);
    tracing::info!("agent image: {}", agent_image);
    tracing::info!("agents namespace: {}", agents_namespace);
    tracing::info!("farga: {}", farga_url);
    tracing::info!("fondament: {}", fondament_url);
    tracing::info!("nats: {}", nats_url);

    let state = DispatchState {
        k8s: Arc::new(k8s),
        agent_image,
        agents_namespace,
        farga_url,
        farga_mcp_url,
        nervi_mcp_url,
        scope_rules,
        nervi: Arc::new(nervi),
    };

    let app = Router::new()
        .route("/mcp", post(handle_mcp))
        .route("/health", axum::routing::get(|| async { "ok" }))
        .with_state(state);

    let listener = tokio::net::TcpListener::bind(format!("0.0.0.0:{}", port)).await?;
    axum::serve(listener, app).await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn secret_ref(vars: &[EnvVar], name: &str) -> Option<(String, String, bool)> {
        let r = vars.iter().find(|e| e.name == name)?.value_from.as_ref()?.secret_key_ref.as_ref()?.clone();
        Some((r.name.unwrap_or_default(), r.key, r.optional.unwrap_or(false)))
    }

    #[test]
    fn credential_type_defaults_to_api_key_and_only_oauth_switches() {
        assert!(!anthropic_credential_is_oauth_from(None));
        assert!(!anthropic_credential_is_oauth_from(Some("")));
        assert!(!anthropic_credential_is_oauth_from(Some("api-key")));
        assert!(anthropic_credential_is_oauth_from(Some("oauth")));
        assert!(anthropic_credential_is_oauth_from(Some(" OAuth\n")));
    }

    #[test]
    fn api_key_mode_keeps_the_required_api_key_and_adds_an_optional_oauth_token() {
        let v = anthropic_env_vars(false);
        assert_eq!(secret_ref(&v, "ANTHROPIC_API_KEY"), Some(("anthropic".into(), "api-key".into(), false)));
        assert_eq!(secret_ref(&v, "CLAUDE_CODE_OAUTH_TOKEN"), Some(("anthropic".into(), "oauth-token".into(), true)));
    }

    #[test]
    fn oauth_mode_sets_the_oauth_env_and_makes_the_api_key_optional() {
        let v = anthropic_env_vars(true);
        assert_eq!(secret_ref(&v, "CLAUDE_CODE_OAUTH_TOKEN"), Some(("anthropic".into(), "oauth-token".into(), true)));
        assert_eq!(secret_ref(&v, "ANTHROPIC_API_KEY"), Some(("anthropic".into(), "api-key".into(), true)), "a Secret holding only an OAuth token must still start the Job");
    }

    #[test]
    fn a_built_job_carries_the_oauth_env_var() {
        let mut env = vec![env_val("DOMAIN", "d")];
        env.extend(anthropic_env_vars(true));
        let job = build_job("j", "d", "f", "s", "agents", "img", env);
        let c = &job.spec.unwrap().template.spec.unwrap().containers[0];
        let names: Vec<_> = c.env.as_ref().unwrap().iter().map(|e| e.name.as_str()).collect();
        assert!(names.contains(&"CLAUDE_CODE_OAUTH_TOKEN") && names.contains(&"ANTHROPIC_API_KEY"));
    }

    #[test]
    fn build_job_sets_ghcr_pull_secret() {
        let job = build_job(
            "agent-charradissa-infra-abc123",
            "charradissa",
            "infra",
            "session-1",
            "agents",
            "ghcr.io/miegjorn/caissa-sandbox:guilhem",
            vec![],
        );

        let pod_spec = job.spec.unwrap().template.spec.unwrap();
        let secrets = pod_spec.image_pull_secrets.expect("image_pull_secrets must be set");
        assert_eq!(secrets.len(), 1);
        assert_eq!(secrets[0].name.as_deref(), Some("ghcr-creds"));
    }

    #[test]
    fn build_job_uses_the_given_image() {
        let job = build_job(
            "agent-gardian-developer-abc123",
            "gardian",
            "developer",
            "session-2",
            "agents",
            "ghcr.io/miegjorn/caissa-sandbox:guilhem",
            vec![],
        );

        let container = &job.spec.unwrap().template.spec.unwrap().containers[0];
        assert_eq!(container.image.as_deref(), Some("ghcr.io/miegjorn/caissa-sandbox:guilhem"));
    }

    #[test]
    fn build_job_always_pulls_the_agent_image() {
        let job = build_job(
            "agent-amassada-developer-xyz789",
            "amassada",
            "developer",
            "session-5",
            "agents",
            "ghcr.io/miegjorn/caissa-sandbox:guilhem",
            vec![],
        );

        let container = &job.spec.unwrap().template.spec.unwrap().containers[0];
        assert_eq!(
            container.image_pull_policy.as_deref(),
            Some("Always"),
            "AGENT_IMAGE is a floating tag — IfNotPresent (the k8s default for non-':latest' tags) would cache stale content forever"
        );
    }

    #[test]
    fn build_job_includes_credential_init_container() {
        let job = build_job(
            "agent-amassada-developer-abc123",
            "amassada",
            "developer",
            "session-3",
            "agents",
            "ghcr.io/miegjorn/caissa-sandbox:guilhem",
            vec![],
        );

        let pod_spec = job.spec.unwrap().template.spec.unwrap();
        let init_containers = pod_spec.init_containers.expect("init_containers must be set");
        assert_eq!(init_containers.len(), 1);
        assert_eq!(init_containers[0].name, "fetch-tokens");
        assert_eq!(init_containers[0].image.as_deref(), Some("openbao/openbao:2.3.1"));
        assert!(!OPENBAO_IMAGE.ends_with(":latest"), "the OpenBao image must stay pinned");

        let volumes = pod_spec.volumes.expect("volumes must be set");
        assert!(volumes.iter().any(|v| v.name == "creds"), "expected a 'creds' volume");

        let agent_container = &pod_spec.containers[0];
        let mounts = agent_container.volume_mounts.as_ref().expect("agent container must mount creds");
        assert!(mounts.iter().any(|m| m.name == "creds" && m.mount_path == "/creds"));
    }

    #[test]
    fn build_job_init_container_reads_openbao_token_secret() {
        let job = build_job(
            "agent-farga-developer-def456",
            "farga",
            "developer",
            "session-4",
            "agents",
            "ghcr.io/miegjorn/caissa-sandbox:guilhem",
            vec![],
        );

        let pod_spec = job.spec.unwrap().template.spec.unwrap();
        let init_container = &pod_spec.init_containers.unwrap()[0];
        let env = init_container.env.as_ref().expect("init container must have env");
        let bao_token = env.iter().find(|e| e.name == "BAO_TOKEN").expect("BAO_TOKEN env var must be set");
        let secret_ref = bao_token.value_from.as_ref().unwrap().secret_key_ref.as_ref().unwrap();
        assert_eq!(secret_ref.name.as_deref(), Some("openbao"));
        assert_eq!(secret_ref.key, "token");
    }

    #[test]
    fn build_job_env_includes_assignment_reply_subject() {
        let env = vec![
            env_val("DOMAIN", "farga"),
            env_val("ASSIGNMENT_REPLY_SUBJECT", "occitan.assignment.assign-abc123.reply"),
        ];
        let job = build_job(
            "agent-farga-developer-abc123",
            "farga",
            "developer",
            "session-1",
            "agents",
            "ghcr.io/miegjorn/caissa-sandbox:guilhem",
            env,
        );
        let container = &job.spec.unwrap().template.spec.unwrap().containers[0];
        let env = container.env.as_ref().unwrap();
        let subject_env = env.iter().find(|e| e.name == "ASSIGNMENT_REPLY_SUBJECT").expect("must be set");
        assert_eq!(subject_env.value.as_deref(), Some("occitan.assignment.assign-abc123.reply"));
    }

    #[test]
    fn build_job_env_includes_nervi_mcp_url() {
        let env = vec![
            env_val("DOMAIN", "farga"),
            env_val("ASSIGNMENT_REPLY_SUBJECT", "occitan.assignment.assign-abc123.reply"),
            env_val("NERVI_MCP_URL", "http://nervi.occitan-system.svc.cluster.local:8080/mcp"),
        ];
        let job = build_job(
            "agent-farga-developer-abc123",
            "farga",
            "developer",
            "session-1",
            "agents",
            "ghcr.io/miegjorn/caissa-sandbox:guilhem",
            env,
        );
        let container = &job.spec.unwrap().template.spec.unwrap().containers[0];
        let env = container.env.as_ref().unwrap();
        let nervi_env = env.iter().find(|e| e.name == "NERVI_MCP_URL").expect("must be set");
        assert_eq!(nervi_env.value.as_deref(), Some("http://nervi.occitan-system.svc.cluster.local:8080/mcp"));
    }

    #[test]
    fn tool_list_no_longer_offers_the_retired_meditation_moderator_facet() {
        let tools = tool_list();
        let facet_desc = tools["tools"][0]["inputSchema"]["properties"]["facet"]["description"]
            .as_str()
            .unwrap();
        assert!(!facet_desc.contains("meditation-moderator"));
        assert!(facet_desc.contains("axiom-evaluator"));

        let context_desc = tools["tools"][0]["inputSchema"]["properties"]["context"]["description"]
            .as_str()
            .unwrap();
        assert!(!context_desc.contains("meditation-moderator"));
        assert!(context_desc.contains("axiom-evaluator->axiom-evaluator.yaml"));
    }

    #[test]
    fn list_specs_no_longer_lists_the_retired_meditation_moderator_facet() {
        let specs = list_specs();
        assert!(!specs.contains("meditation-moderator"));
        assert!(specs.contains("axiom-evaluator"));
    }

    #[test]
    fn farga_auth_env_var_is_an_optional_secret_ref_never_a_literal() {
        let e = farga_auth_env_var();
        assert_eq!(e.name, "FARGA_AUTH_TOKEN");
        assert!(e.value.is_none(), "the token must come from a Secret, never a literal env value");
        let r = e.value_from.unwrap().secret_key_ref.unwrap();
        assert_eq!(r.name.as_deref(), Some("farga-write-token"));
        assert_eq!(r.key, "token");
        assert_eq!(r.optional, Some(true), "a missing Secret must not stop the Job from starting");
    }

    #[test]
    fn openbao_token_secret_defaults_to_the_legacy_root_secret() {
        assert_eq!(openbao_token_secret_from(None), "openbao");
        assert_eq!(openbao_token_secret_from(Some("")), "openbao");
        assert_eq!(openbao_token_secret_from(Some("  \n")), "openbao");
    }

    #[test]
    fn openbao_token_secret_can_be_pointed_at_the_scoped_token() {
        assert_eq!(openbao_token_secret_from(Some("openbao-token-agents")), "openbao-token-agents");
        assert_eq!(openbao_token_secret_from(Some(" openbao-token-agents\n")), "openbao-token-agents");
    }

    #[test]
    fn fetch_tokens_init_container_reads_its_token_from_the_configured_secret() {
        for (secret, expected) in [("openbao", "openbao"), ("openbao-token-agents", "openbao-token-agents")] {
            let c = fetch_tokens_init_container_with(secret);
            let env = c.env.expect("env");
            let bao = env.iter().find(|e| e.name == "BAO_TOKEN").expect("BAO_TOKEN");
            let r = bao.value_from.as_ref().unwrap().secret_key_ref.as_ref().unwrap();
            assert_eq!(r.name.as_deref(), Some(expected));
            assert_eq!(r.key, "token");
            assert!(bao.value.is_none(), "the token must come from a Secret, never a literal");
        }
    }
}
