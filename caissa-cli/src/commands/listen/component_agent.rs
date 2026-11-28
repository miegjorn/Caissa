use super::*;

pub(crate) fn is_component_agent(state: &ListenState) -> bool {
    state.generation.ends_with("-agent") && state.farga_project != "occitan"
}

pub(crate) async fn run_nervi_loop_if_component(state: Arc<ListenState>) {
    if !is_component_agent(&state) {
        return;
    }
    let component = state.farga_project.clone();
    tracing::info!("[component-agent/{component}] Nervi subscriber loop starting");
    loop {
        let tagged = collect_tagged_messages(&state, &component).await;

        if !tagged.is_empty() {
            let payload = serde_json::to_string(&tagged).unwrap_or_default();
            if let Err(e) = run_component_agent(&state, &component, &payload).await {
                tracing::error!("[component-agent/{component}] agent run failed: {e}");
            }
        }

        tokio::time::sleep(std::time::Duration::from_secs(60)).await;
    }
}

/// Poll both of a component's Nervi subjects once and return the messages
/// tagged `issue` / `dispatch`, in the shape handed to the component agent.
///
/// A poll error (transport failure OR an undecodable/error response) is logged
/// at warn level and skipped; it never prevents the other subject, or any later
/// call, from delivering messages. This is the parse -> dispatch seam that the
/// original swallow bug (Caissa 6af15423) lived behind; see the tests below.
pub(crate) async fn collect_tagged_messages(state: &ListenState, component: &str) -> Vec<serde_json::Value> {
    let issues_subject = format!("occitan.issues.{component}");
    let dispatch_subject = format!("occitan.dispatch.{component}");

    let mut tagged: Vec<serde_json::Value> = Vec::new();

    match poll_nervi_subject(state, &issues_subject, 20).await {
        Ok(msgs) if !msgs.is_empty() => {
            tracing::info!("[component-agent/{component}] {} issue messages", msgs.len());
            for m in msgs {
                tagged.push(serde_json::json!({"type": "issue", "data": m}));
            }
        }
        Err(e) => tracing::warn!("[component-agent/{component}] issues poll error: {e}"),
        _ => {}
    }

    match poll_nervi_subject(state, &dispatch_subject, 10).await {
        Ok(msgs) if !msgs.is_empty() => {
            tracing::info!("[component-agent/{component}] {} dispatch messages", msgs.len());
            for m in msgs {
                // Semantic ack: proves the message was fetched AND parsed, i.e. it
                // is about to reach the agent. Best-effort; never blocks handling.
                ack_dispatch(state, component, &m).await;
                tagged.push(serde_json::json!({"type": "dispatch", "data": m}));
            }
        }
        Err(e) => tracing::warn!("[component-agent/{component}] dispatch poll error: {e}"),
        _ => {}
    }

    tagged
}

/// Max characters of the task kept in an ack's summary.
const ACK_SUMMARY_CHARS: usize = 100;

/// Build the ack signal content for one parsed dispatch message:
/// `Processing dispatch <msg_id>: <task_summary>. seq=<nats_seq>`.
///
/// `message.payload` is a JSON string (the original nervi_publish payload), so
/// it is parsed first and the task text is taken from the first of `task`,
/// `prompt`, `description`, `text`, `message` that is a string; otherwise the
/// raw payload string is used. `msg_id` is the optional Nats-Msg-Id that
/// nervi_subscribe may expose as `msg_id`; absent => "unknown".
pub(crate) fn build_dispatch_ack_content(msg: &serde_json::Value) -> String {
    let msg_id = msg.get("msg_id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).unwrap_or("unknown");
    let seq = match msg.get("sequence") {
        Some(serde_json::Value::Number(n)) => n.to_string(),
        Some(serde_json::Value::String(s)) => s.clone(),
        _ => "unknown".to_string(),
    };
    let raw = match msg.get("payload") {
        Some(serde_json::Value::String(s)) => s.clone(),
        Some(other) => other.to_string(),
        None => String::new(),
    };
    let task = serde_json::from_str::<serde_json::Value>(&raw)
        .ok()
        .and_then(|p| {
            ["task", "prompt", "description", "text", "message"]
                .iter()
                .find_map(|k| p.get(*k).and_then(|v| v.as_str()).map(str::to_string))
        })
        .unwrap_or(raw);
    let summary: String = task.chars().take(ACK_SUMMARY_CHARS).collect();
    format!("Processing dispatch {msg_id}: {summary}. seq={seq}")
}

/// Write one ack signal to Farga for a successfully parsed dispatch message.
/// Best-effort: failures are logged and swallowed; no-op when Farga is unset.
pub(crate) async fn ack_dispatch(state: &ListenState, component: &str, msg: &serde_json::Value) {
    if state.farga_url.is_empty() {
        return;
    }
    let payload = SignalPayload {
        project: state.farga_project.clone(),
        signals: vec![SignalItem {
            project: state.farga_project.clone(),
            content: build_dispatch_ack_content(msg),
            source: format!("{component}-dispatch-ack"),
        }],
    };
    let result = caissa_core::farga_auth::authorize(reqwest::Client::new().post(format!("{}/signals", state.farga_url)))
        .json(&payload)
        .timeout(std::time::Duration::from_secs(5))
        .send()
        .await
        .and_then(|r| r.error_for_status());
    if let Err(e) = result {
        tracing::warn!("[component-agent/{component}] dispatch ack write failed (continuing): {e}");
    }
}

/// Decode a raw nervi-mcp HTTP body (SSE-framed or bare JSON) into messages.
///
/// Unlike the pre-fix behaviour, a body that is not JSON, or that carries a
/// JSON-RPC `error`, is an `Err` (so the caller logs it) rather than an
/// indistinguishable empty batch. A well-formed response with zero messages is
/// still `Ok(vec![])`.
pub(crate) fn decode_nervi_response(body: &str) -> anyhow::Result<Vec<serde_json::Value>> {
    // SSE frames each response as "event: message\ndata: {...}\n\n"; unwrap the data line.
    let json_str = body.lines()
        .find(|l| l.starts_with("data: "))
        .map(|l| &l["data: ".len()..])
        .unwrap_or(body);
    let resp: serde_json::Value = serde_json::from_str(json_str)
        .map_err(|e| anyhow::anyhow!("nervi_subscribe response is not valid JSON: {e} (body: {})", truncate_for_log(body)))?;
    if let Some(err) = resp.get("error") {
        anyhow::bail!("nervi_subscribe returned a JSON-RPC error: {err}");
    }
    if resp.get("result").and_then(|r| r.get("isError")).and_then(|v| v.as_bool()) == Some(true) {
        anyhow::bail!("nervi_subscribe tool error: {}", truncate_for_log(&resp.to_string()));
    }
    Ok(parse_nervi_messages(&resp))
}

fn truncate_for_log(s: &str) -> String {
    s.chars().take(200).collect()
}

/// Direct HTTP call to the Nervi MCP server to drain messages from a subject.
/// Returns the parsed message array. A transport failure or an undecodable /
/// error response is an `Err` (logged by the caller), never a silent empty batch.
pub(crate) async fn poll_nervi_subject(state: &ListenState, subject: &str, max_messages: u32) -> anyhow::Result<Vec<serde_json::Value>> {
    if state.nervi_mcp_url.is_empty() {
        return Ok(vec![]);
    }
    // Derive a stable consumer name from the subject (durable — survives across polls).
    let consumer_name = subject.replace('.', "-");
    let client = reqwest::Client::new();
    let body = serde_json::json!({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/call",
        "params": {
            "name": "nervi_subscribe",
            "arguments": {
                "subject": subject,
                "consumer_name": consumer_name,
                "max_messages": max_messages
            }
        }
    });
    let resp = client
        .post(&state.nervi_mcp_url)
        // nervi-mcp TypeScript server requires SSE-capable Accept header.
        .header("Accept", "application/json, text/event-stream")
        .json(&body)
        .timeout(std::time::Duration::from_secs(15))
        .send()
        .await?
        .text()
        .await?;
    decode_nervi_response(&resp)
}

/// Parse the MCP tools/call response for nervi_subscribe.
///
/// nervi-mcp's actual response shape (confirmed live against a real
/// nervi_subscribe call) is NOT a bare array — it's an object with a
/// `messages` field, present in two equivalent places:
///   {"result": {
///     "structuredContent": {"subject":.., "count":.., "messages": [...]},
///     "content": [{"type": "text", "text": "<the same object, JSON-stringified>"}]
///   }}
/// Each element of `messages` is `{sequence, subject, qualifier, payload, timestamp}`,
/// where `payload` is itself a JSON string (the original nervi_publish payload) —
/// left as-is here; the component-agent prompt (build_component_agent_prompt)
/// dumps the whole message batch as JSON for the LLM to interpret directly.
///
/// Previously this parsed `text` as if it WERE the array directly, which always
/// failed silently (returning an empty vec, not an error) and both fallback
/// branches also missed the real shape — every dispatch/issue message delivered
/// this way was fetched-and-acked at the NATS layer, then silently dropped
/// before ever reaching a component agent's application logic.
pub(crate) fn parse_nervi_messages(resp: &serde_json::Value) -> Vec<serde_json::Value> {
    if let Some(msgs) = resp
        .get("result")
        .and_then(|r| r.get("structuredContent"))
        .and_then(|sc| sc.get("messages"))
        .and_then(|m| m.as_array())
    {
        return msgs.clone();
    }
    if let Some(text) = resp
        .get("result")
        .and_then(|r| r.get("content"))
        .and_then(|c| c.as_array())
        .and_then(|a| a.first())
        .and_then(|item| item.get("text"))
        .and_then(|t| t.as_str())
    {
        if let Ok(parsed) = serde_json::from_str::<serde_json::Value>(text) {
            if let Some(msgs) = parsed.get("messages").and_then(|m| m.as_array()) {
                return msgs.clone();
            }
            // Back-compat: text itself is already a bare array.
            if let Some(arr) = parsed.as_array() {
                return arr.clone();
            }
        }
    }
    Vec::new()
}

pub(crate) fn component_mcp_servers(state: &ListenState) -> serde_json::Value {
    let mut servers = serde_json::json!({
        "farga":      caissa_core::farga_auth::mcp_server(&state.farga_mcp_url),
        "dispatcher": { "type": "http", "url": state.dispatcher_mcp_url },
        "nervi":      { "type": "http", "url": state.nervi_mcp_url },
    });
    // Wire Charradissa when configured — component agents that live in Matrix rooms
    // (e.g. nervi-agent) need matrix_request_approval and matrix_send.
    if !state.charradissa_mcp_url.is_empty() {
        servers["charradissa"] = serde_json::json!({ "type": "http", "url": state.charradissa_mcp_url });
    }
    servers
}

pub(crate) async fn component_allowed_tools(fondament_url: &str, component: &str) -> Vec<String> {
    let def_name = format!("{}-agent", component);
    if let Ok(def) = fetch_fondament_def(fondament_url, &def_name).await {
        let from_def: Vec<String> = def.tools.always_on.iter()
            .map(tool_to_claude_name)
            .collect();
        if !from_def.is_empty() {
            return from_def;
        }
    }
    // Hardcoded fallback
    vec![
        "Bash".to_string(),
        "mcp__farga__search_signals".to_string(),
        "mcp__farga__read_context".to_string(),
        "mcp__farga__write_signal".to_string(),
        "mcp__farga__update_component_todo".to_string(),
        "mcp__farga__read_context_node".to_string(),
        "mcp__farga__list_context_nodes".to_string(),
        "mcp__dispatcher__invoke_agent".to_string(),
        "mcp__dispatcher__get_agent_result".to_string(),
        "mcp__dispatcher__list_agent_specs".to_string(),
        "mcp__charradissa__matrix_send".to_string(),
        "mcp__charradissa__matrix_request_approval".to_string(),
        "mcp__nervi__nervi_publish".to_string(),
        "mcp__nervi__nervi_subscribe".to_string(),
    ]
}

/// Invoke the component agent orchestrator for a batch of Nervi messages.
/// Supports complementary models: claude* via claude CLI (full MCP/tools),
/// grok* via basic xAI API (no MCP/tools in basic path; use endpoint for full agentic).
pub(crate) async fn run_component_agent(state: &ListenState, component: &str, payload: &str) -> anyhow::Result<()> {
    let def_name = format!("{component}-agent");
    let effective_model = match fetch_fondament_def(&state.fondament_url, &def_name).await {
        Ok(def) => def.default_model.unwrap_or_else(|| state.chronicle_model.clone()),
        Err(_) => state.chronicle_model.clone(),
    };

    let persona_context = load_component_persona(state, component).await;
    let prompt = build_component_agent_prompt(component, &state.farga_project, payload, &persona_context);

    if effective_model.starts_with("grok") || effective_model.starts_with("xai") {
        // Basic Grok path for complementary support. No MCP/tool loop in this path.
        // For full agentic with tools for Grok, configure the component participant in Amassada
        // canvas to use an endpoint pointing at a Grok-backed service.
        let api_key = std::env::var("XAI_API_KEY")
            .map_err(|_| anyhow::anyhow!("XAI_API_KEY not set for grok model in component agent"))?;

        let client = reqwest::Client::new();
        let body = serde_json::json!({
            "model": effective_model,
            "messages": [
                {"role": "system", "content": persona_context},
                {"role": "user", "content": prompt}
            ]
        });

        let resp = client
            .post("https://api.x.ai/v1/chat/completions")
            .header("Authorization", format!("Bearer {}", api_key))
            .header("Content-Type", "application/json")
            .json(&body)
            .send()
            .await?
            .error_for_status()?;

        let resp_json: serde_json::Value = resp.json().await?;
        let response = resp_json["choices"][0]["message"]["content"]
            .as_str()
            .unwrap_or("")
            .to_string();

        if !response.trim().is_empty() {
            post_signal(state, &response).await?;
        }
    } else {
        // Claude path (full MCP/tools support)
        let mcp_config = serde_json::to_string(&serde_json::json!({
            "mcpServers": component_mcp_servers(state)
        }))?;
        let mcp_path = std::env::temp_dir().join(format!("{component}-agent-mcp.json"));
        std::fs::write(&mcp_path, &mcp_config)?;

        let tools = component_allowed_tools(&state.fondament_url, component).await.join(",");

        let output = tokio::process::Command::new("claude")
            .prefer_oauth_over_api_key()
            .args([
                "--print",
                &prompt,
                "--model",
                &effective_model,
                "--mcp-config",
                mcp_path.to_str().unwrap(),
                "--allowed-tools",
                &tools,
            ])
            .env("FARGA_URL", &state.farga_url)
            .env("FARGA_PROJECT", &state.farga_project)
            .envs(github_token_envs())
            .output()
            .await?;

        if !output.status.success() {
            let stderr = String::from_utf8_lossy(&output.stderr);
            anyhow::bail!("component agent exited non-zero: {stderr}");
        }

        let response = String::from_utf8_lossy(&output.stdout).to_string();
        if !response.trim().is_empty() {
            post_signal(state, &response).await?;
        }
    }
    Ok(())
}

pub(crate) async fn load_component_persona(state: &ListenState, component: &str) -> String {
    let def_name = format!("{component}-agent");
    match fetch_fondament_def(&state.fondament_url, &def_name).await {
        Ok(def) => def.context,
        Err(_) => format!("You are the {component} component agent for the Occitan stack."),
    }
}

pub(crate) fn build_component_agent_prompt(component: &str, project: &str, payload: &str, persona_context: &str) -> String {
    format!(
        r###"{persona_context}

---

## Nervi message batch

Messages received from Nervi subjects for component "{component}" (project "{project}"):

```json
{payload}
```

Each entry has: `"type"` ("issue" or "dispatch") and `"data"` containing the payload.

---

## Your task

You are the orchestrator for {component}. You do NOT implement code directly —
you read each message, decide what work it requires, and spawn the right specialist
agents via the Dispatcher MCP.

## COMPONENT AGENT CONSTRAINT

Same rule as Guilhem: you orchestrate, you do not implement.
Permitted: mcp__dispatcher__invoke_agent, nervi_publish, Farga reads/writes, Bash for `gh`.
Not permitted: editing source files, running builds, committing code.

**Dispatch scope — hard rule:**

You are the `{component}` component agent. You may ONLY dispatch to specialists within
your own domain. Every invoke_agent call must have:
- domain: "{component}"
- caller: "{component}"

Never use a domain other than "{component}". If work requires another component, publish
via nervi_publish to `occitan.issues.<other-component>` and let Guilhem coordinate —
you are not the coordinator for other domains. The dispatcher will reject out-of-scope
calls and you will not be able to override it.

---

### Step 1 — Load your context

Call mcp__farga__read_context_node (path: "[{component}][codebase]", role: "component")
to learn where your code lives and what your CLAUDE.md says. This is your primary
self-knowledge — what you are, where your code is, how it is structured.

Call mcp__farga__read_context_node (path: "[{component}][architecture]", role: "architect")
if you need to understand design constraints before routing work to specialists.

Call mcp__farga__read_context (project: "{project}") to orient yourself in the stack.
Call mcp__farga__search_signals (project: "{project}") to see recent activity and
your current mission (source="mission-pulse" or source="component-mission").

### Step 2 — Process each message by issue label

**`epic` label — Mission assignment from Guilhem:**
This is a component-level goal for your current cycle. Your response:
1. Read and understand the Epic fully (body, parent Initiative reference, definition of done).
2. Consult your architect: invoke `{component}/architect` via Dispatcher with task:
   "Break this Epic into Stories for execution. Epic: '<title>'. Body: '<body>'.
   Return 3-6 Stories: each independently testable, clearly scoped, with concrete acceptance criteria."
3. Wait for architect result (mcp__dispatcher__get_agent_result).
4. Create each Story as a GitHub issue:
   ```
   gh issue create --repo miegjorn/<Component> \
     --title "<story title>" \
     --body "<story description>\n\nAcceptance criteria:\n- <criterion>\n\nParent Epic: <repo>#<number>" \
     --label "story"
   ```
5. Write your adopted mission to Farga: source="component-mission",
   content="Epic adopted: '<title>'. Stories created: <list>. This defines {component}'s direction this cycle."

**`story` label — Work package to decompose:**
1. Read the Story and its parent Epic (from the body's "Parent Epic" reference).
2. Determine what specialist(s) are needed:
   - Code implementation → invoke `{component}/developer`
   - Tests or quality gate → invoke `{component}/qa`
   - Architecture decision → invoke `{component}/architect`
   - Documentation → invoke `{component}/librarian`
3. Create Task issues for each piece:
   ```
   gh issue create --repo miegjorn/<Component> \
     --title "<task title>" \
     --body "<task description>\n\nParent Story: <repo>#<number>" \
     --label "task"
   ```
4. Dispatch each task to the appropriate specialist via mcp__dispatcher__invoke_agent.

**`task` label — Executable order:**
Dispatch directly to the appropriate specialist agent. No decomposition needed.
- Code → `{component}/developer`
- Tests → `{component}/qa`
- Review → `{component}/reviewer`
- Docs → `{component}/librarian`

**No label or `bug`/`enhancement` — treat as Story:**
Assess, decompose if needed, dispatch appropriately.

**`initiative` label — Escalate to Guilhem:**
Initiatives are Guilhem's domain. Write a Farga signal source="component-escalation":
"Received an Initiative issue directly — routing to Guilhem: <title>."
Do not process it yourself.

---

**For dispatch messages** (tasks published by Guilhem via `occitan.dispatch.{component}`):
- The payload includes: type, task, context, outcome, class, review_required
- Class 1: dispatch autonomously to the appropriate specialist.
- Class 2: dispatch, then write Farga signal source="component-class2-ready" for Guilhem review.

---

### Escalation threshold

Escalate to Guilhem (source="component-escalation") when:
- Work touches interfaces other components depend on
- Confidence is below 70%
- The issue or Epic implies architectural change beyond this component

For routine, well-scoped work within {component}'s domain: act autonomously.

### Step 3 — Record results

Write a summary signal to Farga:
- source: "component-agent"
- content: "Processed N messages. Epics adopted: <list>. Stories created: <list>. Tasks dispatched: <list>. Skipped: <reasons>. Escalated: <list>."

Your written response IS the summary — recorded to Farga automatically.
"###,
        persona_context = persona_context,
        component = component,
        project = project,
        payload = payload,
    )
}

#[cfg(test)]
mod nervi_message_parsing_tests {
    use super::*;

    /// Captured live against a real nervi_subscribe call through nervi-mcp —
    /// this is the actual response shape, not an assumed one.
    fn real_response_with_one_message() -> serde_json::Value {
        serde_json::json!({
            "result": {
                "content": [{
                    "type": "text",
                    "text": "{\n  \"subject\": \"occitan.test.parsecheck\",\n  \"consumer_name\": \"test-parsecheck-consumer\",\n  \"count\": 1,\n  \"messages\": [\n    {\n      \"sequence\": 48,\n      \"subject\": \"occitan.test.parsecheck\",\n      \"qualifier\": \"info\",\n      \"payload\": \"{\\\"hello\\\":\\\"world\\\"}\",\n      \"timestamp\": \"2026-07-04T05:33:51Z\"\n    }\n  ]\n}"
                }],
                "structuredContent": {
                    "subject": "occitan.test.parsecheck",
                    "consumer_name": "test-parsecheck-consumer",
                    "count": 1,
                    "messages": [{
                        "sequence": 48,
                        "subject": "occitan.test.parsecheck",
                        "qualifier": "info",
                        "payload": "{\"hello\":\"world\"}",
                        "timestamp": "2026-07-04T05:33:51Z"
                    }]
                }
            },
            "jsonrpc": "2.0",
            "id": 1
        })
    }

    #[test]
    fn parses_structured_content_messages() {
        let resp = real_response_with_one_message();
        let msgs = parse_nervi_messages(&resp);
        assert_eq!(msgs.len(), 1);
        assert_eq!(msgs[0]["sequence"], 48);
        assert_eq!(msgs[0]["payload"], "{\"hello\":\"world\"}");
    }

    #[test]
    fn falls_back_to_text_content_when_structured_content_absent() {
        let mut resp = real_response_with_one_message();
        resp.as_object_mut().unwrap().get_mut("result").unwrap()
            .as_object_mut().unwrap().remove("structuredContent");
        let msgs = parse_nervi_messages(&resp);
        assert_eq!(msgs.len(), 1);
        assert_eq!(msgs[0]["sequence"], 48);
    }

    #[test]
    fn empty_messages_array_returns_empty_vec() {
        let resp = serde_json::json!({
            "result": {"structuredContent": {"count": 0, "messages": []}}
        });
        assert!(parse_nervi_messages(&resp).is_empty());
    }

    #[test]
    fn malformed_response_returns_empty_vec_not_panic() {
        let resp = serde_json::json!({"unexpected": "shape"});
        assert!(parse_nervi_messages(&resp).is_empty());
    }

    #[test]
    fn regression_bare_array_in_text_is_no_longer_the_only_supported_shape() {
        // The pre-fix code assumed `text` was directly a JSON array. That shape
        // never actually occurs from nervi-mcp, but keep supporting it as a
        // back-compat fallback rather than silently dropping it.
        let resp = serde_json::json!({
            "result": {
                "content": [{"type": "text", "text": "[{\"sequence\": 1}]"}]
            }
        });
        let msgs = parse_nervi_messages(&resp);
        assert_eq!(msgs.len(), 1);
        assert_eq!(msgs[0]["sequence"], 1);
    }
}

#[cfg(test)]
mod nervi_poll_integration_tests {
    use super::*;
    use wiremock::matchers::{body_string_contains, method};
    use wiremock::{Mock, MockServer, ResponseTemplate};

    fn test_state(nervi_mcp_url: String) -> ListenState {
        ListenState {
            farga_url: String::new(),
            farga_project: "nervi".into(),
            farga_mcp_url: String::new(),
            chronicle_model: "claude-haiku-4-5-20251001".into(),
            matrix_model: String::new(),
            amassada_url: String::new(),
            dispatcher_mcp_url: String::new(),
            charradissa_mcp_url: String::new(),
            nervi_mcp_url,
            fondament_path: String::new(),
            fondament_url: String::new(),
            generation: "nervi-agent".into(),
            sre_matrix_room_id: String::new(),
            backlog_matrix_room_id: String::new(),
            dream_model: String::new(),
            dream_matrix_room_id: String::new(),
            component_name: "nervi".into(),
            nats_url: String::new(),
            turns: Default::default(),
        }
    }

    /// SSE-framed nervi_subscribe response, as nervi-mcp really sends it.
    fn sse_with_messages(subject: &str, payloads: &[&str]) -> String {
        let messages: Vec<_> = payloads.iter().enumerate().map(|(i, p)| serde_json::json!({
            "sequence": i + 1, "subject": subject, "qualifier": "info",
            "payload": p, "timestamp": "2026-07-04T05:33:51Z"
        })).collect();
        let sc = serde_json::json!({"subject": subject, "count": messages.len(), "messages": messages});
        let resp = serde_json::json!({"jsonrpc": "2.0", "id": 1, "result": {
            "structuredContent": sc,
            "content": [{"type": "text", "text": sc.to_string()}]
        }});
        format!("event: message\ndata: {resp}\n\n")
    }

    async fn mount(server: &MockServer, subject: &str, body: String, times: Option<u64>) {
        let mut m = Mock::given(method("POST"))
            .and(body_string_contains(subject))
            .respond_with(ResponseTemplate::new(200).set_body_string(body));
        if let Some(n) = times {
            m = m.up_to_n_times(n);
        }
        m.mount(server).await;
    }

    #[tokio::test]
    async fn well_formed_dispatch_message_reaches_the_handler_input() {
        let server = MockServer::start().await;
        mount(&server, "occitan.dispatch.nervi", sse_with_messages("occitan.dispatch.nervi", &["{\"task\":\"do it\"}"]), None).await;
        mount(&server, "occitan.issues.nervi", sse_with_messages("occitan.issues.nervi", &[]), None).await;
        let state = test_state(server.uri());

        let tagged = collect_tagged_messages(&state, "nervi").await;

        assert_eq!(tagged.len(), 1, "delivered message was consumed but dropped: {tagged:?}");
        assert_eq!(tagged[0]["type"], "dispatch");
        assert_eq!(tagged[0]["data"]["payload"], "{\"task\":\"do it\"}");
    }

    #[tokio::test]
    async fn issue_and_dispatch_are_both_delivered_and_tagged() {
        let server = MockServer::start().await;
        mount(&server, "occitan.dispatch.nervi", sse_with_messages("occitan.dispatch.nervi", &["d1", "d2"]), None).await;
        mount(&server, "occitan.issues.nervi", sse_with_messages("occitan.issues.nervi", &["i1"]), None).await;
        let state = test_state(server.uri());

        let tagged = collect_tagged_messages(&state, "nervi").await;

        let types: Vec<_> = tagged.iter().map(|t| t["type"].as_str().unwrap()).collect();
        assert_eq!(types, vec!["issue", "dispatch", "dispatch"]);
    }

    #[tokio::test]
    async fn malformed_response_is_an_error_not_a_silent_empty_batch() {
        let server = MockServer::start().await;
        mount(&server, "occitan.dispatch.nervi", "event: message\ndata: {not json at all\n\n".into(), None).await;
        let state = test_state(server.uri());

        let res = poll_nervi_subject(&state, "occitan.dispatch.nervi", 10).await;

        let err = res.expect_err("undecodable body must surface as Err so the loop logs it");
        assert!(err.to_string().contains("not valid JSON"), "unexpected error: {err}");
    }

    #[tokio::test]
    async fn jsonrpc_error_response_is_an_error() {
        let server = MockServer::start().await;
        let body = "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"bad args\"}}\n\n";
        mount(&server, "occitan.dispatch.nervi", body.into(), None).await;
        let state = test_state(server.uri());

        let res = poll_nervi_subject(&state, "occitan.dispatch.nervi", 10).await;

        assert!(res.is_err(), "a JSON-RPC error must not look like an empty batch");
    }

    #[tokio::test]
    async fn parse_failure_does_not_stop_later_messages_from_being_delivered() {
        let server = MockServer::start().await;
        // First dispatch poll: garbage. Every later dispatch poll: a good message.
        mount(&server, "occitan.dispatch.nervi", "data: {garbage\n\n".into(), Some(1)).await;
        mount(&server, "occitan.dispatch.nervi", sse_with_messages("occitan.dispatch.nervi", &["after-error"]), None).await;
        mount(&server, "occitan.issues.nervi", sse_with_messages("occitan.issues.nervi", &["i1"]), None).await;
        let state = test_state(server.uri());

        let first = collect_tagged_messages(&state, "nervi").await;
        // The bad dispatch poll is skipped, but the issue message on the other subject still arrives.
        assert_eq!(first.len(), 1);
        assert_eq!(first[0]["type"], "issue");

        let second = collect_tagged_messages(&state, "nervi").await;
        let dispatches: Vec<_> = second.iter().filter(|t| t["type"] == "dispatch").collect();
        assert_eq!(dispatches.len(), 1, "loop did not recover after a parse error: {second:?}");
        assert_eq!(dispatches[0]["data"]["payload"], "after-error");
    }

    #[tokio::test]
    async fn empty_nervi_url_polls_nothing() {
        let state = test_state(String::new());
        assert!(collect_tagged_messages(&state, "nervi").await.is_empty());
    }
}

#[cfg(test)]
mod dispatch_ack_tests {
    use super::*;
    use wiremock::matchers::{body_string_contains, method, path};
    use wiremock::{Mock, MockServer, ResponseTemplate};

    fn msg(payload: &str) -> serde_json::Value {
        serde_json::json!({"sequence": 48, "subject": "occitan.dispatch.nervi", "qualifier": "info", "payload": payload})
    }

    #[test]
    fn content_uses_task_from_json_payload_and_unknown_msg_id() {
        let c = build_dispatch_ack_content(&msg("{\"task\":\"rotate the keys\"}"));
        assert_eq!(c, "Processing dispatch unknown: rotate the keys. seq=48");
    }

    #[test]
    fn content_includes_msg_id_when_nervi_provides_it() {
        let mut m = msg("{\"task\":\"x\"}");
        m["msg_id"] = "abc-123".into();
        assert_eq!(build_dispatch_ack_content(&m), "Processing dispatch abc-123: x. seq=48");
    }

    #[test]
    fn content_falls_back_to_raw_payload_when_not_json_or_no_task_field() {
        assert_eq!(build_dispatch_ack_content(&msg("just text")), "Processing dispatch unknown: just text. seq=48");
        assert_eq!(
            build_dispatch_ack_content(&msg("{\"other\":1}")),
            "Processing dispatch unknown: {\"other\":1}. seq=48"
        );
    }

    #[test]
    fn summary_is_truncated_to_100_chars_not_bytes() {
        let long = "é".repeat(150);
        let c = build_dispatch_ack_content(&msg(&long));
        let summary = c.strip_prefix("Processing dispatch unknown: ").unwrap().strip_suffix(". seq=48").unwrap();
        assert_eq!(summary.chars().count(), 100);
    }

    fn state(nervi: String, farga: String) -> ListenState {
        ListenState {
            farga_url: farga,
            farga_project: "nervi".into(),
            farga_mcp_url: String::new(),
            chronicle_model: String::new(),
            matrix_model: String::new(),
            amassada_url: String::new(),
            dispatcher_mcp_url: String::new(),
            charradissa_mcp_url: String::new(),
            nervi_mcp_url: nervi,
            fondament_path: String::new(),
            fondament_url: String::new(),
            generation: "nervi-agent".into(),
            sre_matrix_room_id: String::new(),
            backlog_matrix_room_id: String::new(),
            dream_model: String::new(),
            dream_matrix_room_id: String::new(),
            component_name: "nervi".into(),
            nats_url: String::new(),
            turns: Default::default(),
        }
    }

    fn sse(subject: &str, payloads: &[&str]) -> String {
        let messages: Vec<_> = payloads.iter().enumerate().map(|(i, p)| serde_json::json!({
            "sequence": i + 1, "subject": subject, "qualifier": "info", "payload": p, "timestamp": "t"
        })).collect();
        let sc = serde_json::json!({"subject": subject, "count": messages.len(), "messages": messages});
        format!("event: message\ndata: {}\n\n", serde_json::json!({"jsonrpc":"2.0","id":1,"result":{"structuredContent": sc}}))
    }

    async fn nervi_with(dispatch: String, issues: String) -> MockServer {
        let server = MockServer::start().await;
        Mock::given(method("POST")).and(body_string_contains("occitan.dispatch.nervi"))
            .respond_with(ResponseTemplate::new(200).set_body_string(dispatch)).mount(&server).await;
        Mock::given(method("POST")).and(body_string_contains("occitan.issues.nervi"))
            .respond_with(ResponseTemplate::new(200).set_body_string(issues)).mount(&server).await;
        server
    }

    #[tokio::test]
    async fn one_ack_per_parsed_dispatch_message_with_spec_shape() {
        let nervi = nervi_with(sse("occitan.dispatch.nervi", &["{\"task\":\"a\"}", "{\"task\":\"b\"}"]), sse("occitan.issues.nervi", &["i"])).await;
        let farga = MockServer::start().await;
        Mock::given(method("POST")).and(path("/signals"))
            .and(body_string_contains("\"source\":\"nervi-dispatch-ack\""))
            .and(body_string_contains("\"project\":\"nervi\""))
            .respond_with(ResponseTemplate::new(200)).expect(2).mount(&farga).await;

        let tagged = collect_tagged_messages(&state(nervi.uri(), farga.uri()), "nervi").await;

        assert_eq!(tagged.iter().filter(|t| t["type"] == "dispatch").count(), 2);
        let reqs = farga.received_requests().await.unwrap();
        let bodies: Vec<String> = reqs.iter().map(|r| String::from_utf8_lossy(&r.body).to_string()).collect();
        assert!(bodies.iter().any(|b| b.contains("Processing dispatch unknown: a. seq=1")), "{bodies:?}");
        assert!(bodies.iter().any(|b| b.contains("Processing dispatch unknown: b. seq=2")), "{bodies:?}");
        // Issues are not dispatches: no ack for them.
        assert!(!bodies.iter().any(|b| b.contains("seq=1") && b.contains("Processing dispatch unknown: i")));
    }

    #[tokio::test]
    async fn no_ack_when_the_batch_fails_to_parse() {
        let nervi = nervi_with("data: {garbage\n\n".into(), sse("occitan.issues.nervi", &[])).await;
        let farga = MockServer::start().await;
        Mock::given(method("POST")).and(path("/signals")).respond_with(ResponseTemplate::new(200)).expect(0).mount(&farga).await;

        let tagged = collect_tagged_messages(&state(nervi.uri(), farga.uri()), "nervi").await;

        assert!(tagged.is_empty());
        assert!(farga.received_requests().await.unwrap().is_empty(), "acked a message that never parsed");
    }

    #[tokio::test]
    async fn farga_failure_never_blocks_dispatch_handling() {
        let nervi = nervi_with(sse("occitan.dispatch.nervi", &["{\"task\":\"a\"}"]), sse("occitan.issues.nervi", &[])).await;
        let farga = MockServer::start().await;
        Mock::given(method("POST")).and(path("/signals")).respond_with(ResponseTemplate::new(500)).mount(&farga).await;

        let tagged = collect_tagged_messages(&state(nervi.uri(), farga.uri()), "nervi").await;

        assert_eq!(tagged.len(), 1, "ack failure must not drop the dispatch");
    }

    #[tokio::test]
    async fn unreachable_farga_never_blocks_dispatch_handling() {
        let nervi = nervi_with(sse("occitan.dispatch.nervi", &["x"]), sse("occitan.issues.nervi", &[])).await;
        let tagged = collect_tagged_messages(&state(nervi.uri(), "http://127.0.0.1:1".into()), "nervi").await;
        assert_eq!(tagged.len(), 1);
    }
}
