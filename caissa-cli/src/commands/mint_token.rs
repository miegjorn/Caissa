//! `caissa mint-token`: deploy-time minter for the Farga write secret (Caissa#80, Option C).
//!
//! Walks Gardian's credential chain once and hands consumers **only the resolved static secret**:
//!
//! 1. `POST /auth {api_key}`                               -> RootToken
//! 2. `POST /tokens {root_token, address}` (root bearer)   -> AgentToken for the scoped identity
//! 3. `POST /credentials/resolve {agent_token, capability}`-> the `farga_write` secret
//! 4. write that secret (and nothing else) into a k8s Secret in each consumer namespace
//! 5. `DELETE /tokens/<root token_id>` (root bearer): ALWAYS, also on every failure path, so a run
//!    leaves no live Gardian token (revoking the root cascades to the agent token it minted)
//!
//! Hard rules, each covered by a test:
//! - only `status == "resolved"` is success: a denied or unseeded capability is HTTP 200 with
//!   `status: "degraded"` and no credentials, not a 403;
//! - `/auth` failing closed (HTTP 500 when the audit trail cannot be written) is a hard failure,
//!   retried with backoff, never worked around; 401 is not retried;
//! - no agent token, root token, api key or secret value is ever logged or put in an error;
//! - only the minter holds `GARDIAN_ROOT_TOKEN` and `GARDIAN_API_KEY` (read from files).
//!
//! **Agent-token mode** (`--mode agent-token`, Caissa#151): for a service that must hold the *agent token itself*
//! (Farga's optimizer re-reads it from a file before every resolve) instead of a resolved static secret.
//! Steps 1, 2 and 4 only: no `/credentials/resolve`, no `previous` key, one Secret in one namespace holding the
//! agent token under key `token` plus a `refreshed-at` annotation. The ONE difference in teardown: revoking the
//! root cascades to the agent tokens it minted, so after a SUCCESSFUL write the root is NOT revoked (the minter
//! discards its value at exit and it expires on its own TTL). Every failure path still revokes, so a run that did
//! not hand over a token leaves no live one. Every other mode always revokes, as above.
//!
//! Rotation: when the resolved value differs from the one already in a namespace's Secret, the old
//! value is kept under key `previous` so Farga can accept current + previous
//! (`FARGA_WRITE_TOKEN_PREVIOUS`, Farga#24) while consumers roll. `--clear-previous` drops it.

use std::collections::BTreeMap;
use std::time::Duration;

use anyhow::{anyhow, bail, Context};
use caissa_core::farga_auth::{SECRET_KEY, SECRET_NAME};
use serde::Deserialize;

/// Key holding the previous value during a rotation window.
pub const PREVIOUS_KEY: &str = "previous";

/// Annotation (unix seconds) the agent-token mode stamps on its Secret so a check can alarm on a stale token.
pub const REFRESHED_AT_ANNOTATION: &str = "occitan.miegjorn.io/refreshed-at";

/// What the minter hands to consumers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, clap::ValueEnum)]
pub enum MintMode {
    /// Resolve a capability and write the static secret (Farga write token). Always revokes the root.
    #[default]
    Resolve,
    /// Write the minted agent token itself. Does not revoke the root after a successful write.
    AgentToken,
}

pub struct MintArgs {
    pub gardian_url: String,
    pub address: String,
    pub capability: String,
    pub credential_key: String,
    pub secret_name: String,
    pub namespaces: Vec<String>,
    pub clear_previous: bool,
    pub attempts: u32,
    pub backoff: Duration,
    pub mode: MintMode,
}

impl Default for MintArgs {
    fn default() -> Self {
        Self {
            gardian_url: "http://gardian.occitan-system.svc.cluster.local:7400".into(),
            address: "occitan/farga-writer".into(),
            capability: "farga_write".into(),
            credential_key: "farga_api_token".into(),
            secret_name: SECRET_NAME.into(),
            namespaces: vec!["agents".into(), "occitan-system".into(), "nervi".into()],
            clear_previous: false,
            attempts: 4,
            backoff: Duration::from_secs(2),
            mode: MintMode::Resolve,
        }
    }
}

/// Where the minter writes consumer Secrets. A trait so tests need no cluster.
pub(crate) trait SecretStore {
    async fn get(&self, namespace: &str, name: &str) -> anyhow::Result<Option<BTreeMap<String, String>>>;
    async fn apply(
        &self,
        namespace: &str,
        name: &str,
        data: BTreeMap<String, String>,
        annotations: BTreeMap<String, String>,
    ) -> anyhow::Result<()>;
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum Outcome {
    Created,
    Updated,
    Unchanged,
}

#[derive(Debug)]
pub struct MintReport {
    pub per_namespace: Vec<(String, Outcome)>,
}

#[derive(Deserialize)]
struct RootResp {
    token_id: String,
    value: String,
}

#[derive(Deserialize)]
struct AgentResp {
    value: String,
}

#[derive(Deserialize)]
struct ResolveResp {
    status: String,
    #[serde(default)]
    credentials: BTreeMap<String, String>,
}

struct Gardian<'a> {
    http: reqwest::Client,
    base: String,
    args: &'a MintArgs,
}

impl<'a> Gardian<'a> {
    fn new(args: &'a MintArgs) -> anyhow::Result<Self> {
        Ok(Self {
            http: reqwest::Client::builder().timeout(Duration::from_secs(15)).build()?,
            base: args.gardian_url.trim_end_matches('/').to_string(),
            args,
        })
    }

    /// POST JSON, retrying transport errors and 5xx with exponential backoff. Returns the final
    /// status and body. Error text never includes request or response bodies.
    async fn post_json(
        &self,
        path: &str,
        bearer: Option<&str>,
        body: serde_json::Value,
    ) -> anyhow::Result<(reqwest::StatusCode, serde_json::Value)> {
        let attempts = self.args.attempts.max(1);
        let mut last: Option<String> = None;
        for attempt in 0..attempts {
            if attempt > 0 {
                tokio::time::sleep(self.args.backoff * 2u32.saturating_pow(attempt - 1)).await;
            }
            let mut req = self.http.post(format!("{}{}", self.base, path)).json(&body);
            if let Some(b) = bearer {
                req = req.bearer_auth(b);
            }
            match req.send().await {
                Ok(resp) if resp.status().is_server_error() => {
                    last = Some(format!("HTTP {}", resp.status().as_u16()));
                }
                Ok(resp) => {
                    let status = resp.status();
                    let json = resp.json::<serde_json::Value>().await.unwrap_or(serde_json::Value::Null);
                    return Ok((status, json));
                }
                Err(e) => {
                    // reqwest errors can embed the URL (no secrets in these URLs), never a body.
                    last = Some(format!("transport error: {}", e.without_url()));
                }
            }
        }
        Err(anyhow!(
            "POST {path} failed after {attempts} attempt(s): {}",
            last.unwrap_or_else(|| "unknown".into())
        ))
    }

    async fn auth(&self, api_key: &str) -> anyhow::Result<RootResp> {
        let (status, json) = self.post_json("/auth", None, serde_json::json!({ "api_key": api_key })).await?;
        match status.as_u16() {
            200 => serde_json::from_value(json).map_err(|_| anyhow!("POST /auth returned an unexpected body")),
            401 => bail!("POST /auth rejected the api key (HTTP 401); check GARDIAN_API_KEY"),
            s => bail!("POST /auth failed (HTTP {s})"),
        }
    }

    async fn agent_token(&self, root: &RootResp, root_bearer: &str) -> anyhow::Result<AgentResp> {
        let body = serde_json::json!({ "root_token": root.value, "address": self.args.address });
        let (status, json) = self.post_json("/tokens", Some(root_bearer), body).await?;
        match status.as_u16() {
            200 => serde_json::from_value(json).map_err(|_| anyhow!("POST /tokens returned an unexpected body")),
            401 => bail!("POST /tokens rejected (HTTP 401): wrong GARDIAN_ROOT_TOKEN bearer, or expired root token"),
            400 => bail!("POST /tokens rejected the address '{}' (HTTP 400)", self.args.address),
            s => bail!("POST /tokens failed (HTTP {s})"),
        }
    }

    async fn resolve(&self, agent: &AgentResp) -> anyhow::Result<String> {
        let body = serde_json::json!({ "agent_token": agent.value, "capability": self.args.capability });
        let (status, json) = self.post_json("/credentials/resolve", None, body).await?;
        if status.as_u16() != 200 {
            bail!("POST /credentials/resolve failed (HTTP {})", status.as_u16());
        }
        let resp: ResolveResp =
            serde_json::from_value(json).map_err(|_| anyhow!("POST /credentials/resolve returned an unexpected body"))?;
        // A denial (policy) or an unseeded secret is HTTP 200 with status "degraded", not 403.
        if resp.status != "resolved" {
            bail!(
                "capability '{}' for '{}' did not resolve (status '{}'): it is not allowed for this identity, or its secret is not seeded in OpenBao",
                self.args.capability, self.args.address, resp.status
            );
        }
        let value = resp
            .credentials
            .get(&self.args.credential_key)
            .filter(|v| !v.trim().is_empty())
            .cloned()
            .ok_or_else(|| anyhow!("capability resolved but credential '{}' is missing or empty", self.args.credential_key))?;
        Ok(value)
    }

    /// `DELETE /tokens/<id>` with the root bearer. 404 means already gone, which is fine.
    async fn revoke(&self, token_id: &str, root_bearer: &str) -> anyhow::Result<()> {
        let resp = self
            .http
            .delete(format!("{}/tokens/{}", self.base, token_id))
            .bearer_auth(root_bearer)
            .send()
            .await
            .map_err(|e| anyhow!("transport error: {}", e.without_url()))?;
        let s = resp.status();
        if s.is_success() || s.as_u16() == 404 {
            Ok(())
        } else {
            bail!("DELETE /tokens/<id> failed (HTTP {})", s.as_u16())
        }
    }
}

/// Decide what to write for one namespace given the Secret's current contents.
/// Returns `None` when nothing needs to change (idempotent re-runs).
fn plan(
    existing: Option<&BTreeMap<String, String>>,
    new_value: &str,
    clear_previous: bool,
) -> Option<(BTreeMap<String, String>, Outcome)> {
    let old_token = existing.and_then(|d| d.get(SECRET_KEY)).map(String::as_str);
    let old_previous = existing.and_then(|d| d.get(PREVIOUS_KEY)).map(String::as_str);

    let previous: Option<String> = if clear_previous {
        None
    } else if let Some(old) = old_token.filter(|o| *o != new_value) {
        Some(old.to_string()) // value rotated: keep the old one for the overlap window
    } else {
        old_previous.map(str::to_string) // unchanged value: leave any existing overlap alone
    };

    if old_token == Some(new_value) && previous.as_deref() == old_previous {
        return None;
    }

    let mut data = BTreeMap::new();
    data.insert(SECRET_KEY.to_string(), new_value.to_string());
    if let Some(p) = previous {
        data.insert(PREVIOUS_KEY.to_string(), p);
    }
    let outcome = if existing.is_none() { Outcome::Created } else { Outcome::Updated };
    Some((data, outcome))
}

async fn write_everywhere<S: SecretStore>(
    store: &S,
    args: &MintArgs,
    value: &str,
) -> anyhow::Result<MintReport> {
    let mut per_namespace = Vec::new();
    let mut failed = Vec::new();
    for ns in &args.namespaces {
        let result: anyhow::Result<Outcome> = async {
            let existing = store.get(ns, &args.secret_name).await?;
            match plan(existing.as_ref(), value, args.clear_previous) {
                None => Ok(Outcome::Unchanged),
                Some((data, outcome)) => {
                    store.apply(ns, &args.secret_name, data, BTreeMap::new()).await?;
                    Ok(outcome)
                }
            }
        }
        .await;
        match result {
            Ok(o) => per_namespace.push((ns.clone(), o)),
            // Namespace only: store errors can echo request bodies, which hold the secret.
            Err(_) => failed.push(ns.clone()),
        }
    }
    if !failed.is_empty() {
        bail!(
            "failed to write Secret '{}' in namespace(s): {} (written elsewhere: {})",
            args.secret_name,
            failed.join(", "),
            per_namespace.iter().map(|(n, _)| n.as_str()).collect::<Vec<_>>().join(", ")
        );
    }
    Ok(MintReport { per_namespace })
}

/// The whole flow. `root_bearer` is `GARDIAN_ROOT_TOKEN`; `api_key` is `GARDIAN_API_KEY`.
pub(crate) async fn mint<S: SecretStore>(
    args: &MintArgs,
    api_key: &str,
    root_bearer: &str,
    store: &S,
) -> anyhow::Result<MintReport> {
    let gardian = Gardian::new(args)?;
    if args.mode == MintMode::AgentToken {
        return mint_agent_token(&gardian, args, api_key, root_bearer, store).await;
    }

    // If /auth fails (including the fail-closed 500) no token exists, so there is nothing to revoke.
    let root = gardian.auth(api_key).await?;

    let work: anyhow::Result<MintReport> = async {
        let agent = gardian.agent_token(&root, root_bearer).await?;
        let value = gardian.resolve(&agent).await?;
        write_everywhere(store, args, &value).await
    }
    .await;

    // ALWAYS revoke, success or failure, so a run leaves no live token.
    let revoked = gardian.revoke(&root.token_id, root_bearer).await;

    match (work, revoked) {
        (Ok(report), Ok(())) => Ok(report),
        (Ok(_), Err(r)) => Err(anyhow!("Secret written, but revoking the minter's root token failed: {r}")),
        (Err(w), Ok(())) => Err(w),
        (Err(w), Err(r)) => Err(anyhow!("{w}; additionally, revoking the minter's root token failed: {r}")),
    }
}

/// Agent-token mode: write the minted agent token itself; revoke the root only when that did NOT succeed.
async fn mint_agent_token<S: SecretStore>(
    gardian: &Gardian<'_>,
    args: &MintArgs,
    api_key: &str,
    root_bearer: &str,
    store: &S,
) -> anyhow::Result<MintReport> {
    let root = gardian.auth(api_key).await?;

    let work: anyhow::Result<MintReport> = async {
        if args.namespaces.len() != 1 {
            bail!("agent-token mode writes exactly one Secret in exactly one namespace (got {})", args.namespaces.len());
        }
        let ns = &args.namespaces[0];
        let agent = gardian.agent_token(&root, root_bearer).await?;
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let data = BTreeMap::from([(SECRET_KEY.to_string(), agent.value.clone())]);
        let annotations = BTreeMap::from([(REFRESHED_AT_ANNOTATION.to_string(), now.to_string())]);
        let existed = store.get(ns, &args.secret_name).await.map(|e| e.is_some());
        // Namespace only in the error: store errors can echo request bodies, which hold the token.
        store
            .apply(ns, &args.secret_name, data, annotations)
            .await
            .map_err(|_| anyhow!("failed to write Secret '{}' in namespace {}", args.secret_name, ns))?;
        let outcome = if existed.unwrap_or(false) { Outcome::Updated } else { Outcome::Created };
        Ok(MintReport { per_namespace: vec![(ns.clone(), outcome)] })
    }
    .await;

    match work {
        // The token is in the Secret: revoking the root now would cascade to it, so the root is left to its TTL.
        Ok(report) => Ok(report),
        Err(w) => match gardian.revoke(&root.token_id, root_bearer).await {
            Ok(()) => Err(w),
            Err(r) => Err(anyhow!("{w}; additionally, revoking the minter's root token failed: {r}")),
        },
    }
}

fn read_secret_file(path: &str, what: &str) -> anyhow::Result<String> {
    let raw = std::fs::read_to_string(path).with_context(|| format!("reading {what} from {path}"))?;
    let v = raw.trim().to_string();
    if v.is_empty() {
        bail!("{what} file {path} is empty");
    }
    Ok(v)
}

// ── real k8s store ──────────────────────────────────────────────────────────────────────────

struct KubeStore {
    client: kube::Client,
}

impl SecretStore for KubeStore {
    async fn get(&self, namespace: &str, name: &str) -> anyhow::Result<Option<BTreeMap<String, String>>> {
        let api: kube::Api<k8s_openapi::api::core::v1::Secret> = kube::Api::namespaced(self.client.clone(), namespace);
        let Some(secret) = api.get_opt(name).await? else { return Ok(None) };
        let data = secret
            .data
            .unwrap_or_default()
            .into_iter()
            .filter_map(|(k, v)| String::from_utf8(v.0).ok().map(|s| (k, s)))
            .collect();
        Ok(Some(data))
    }

    async fn apply(
        &self,
        namespace: &str,
        name: &str,
        data: BTreeMap<String, String>,
        annotations: BTreeMap<String, String>,
    ) -> anyhow::Result<()> {
        use k8s_openapi::{api::core::v1::Secret, apimachinery::pkg::apis::meta::v1::ObjectMeta, ByteString};
        use kube::api::{Patch, PatchParams};
        let api: kube::Api<Secret> = kube::Api::namespaced(self.client.clone(), namespace);
        let secret = Secret {
            metadata: ObjectMeta {
                name: Some(name.to_string()),
                namespace: Some(namespace.to_string()),
                labels: Some(BTreeMap::from([(
                    "app.kubernetes.io/managed-by".to_string(),
                    "caissa-mint-token".to_string(),
                )])),
                annotations: if annotations.is_empty() { None } else { Some(annotations) },
                ..Default::default()
            },
            type_: Some("Opaque".into()),
            data: Some(data.into_iter().map(|(k, v)| (k, ByteString(v.into_bytes()))).collect()),
            ..Default::default()
        };
        // Server-side apply owns exactly the keys we send, so dropping `previous` removes it.
        api.patch(name, &PatchParams::apply("caissa-mint-token").force(), &Patch::Apply(&secret)).await?;
        Ok(())
    }
}

pub async fn run(args: MintArgs, api_key_file: &str, root_bearer_file: &str) -> anyhow::Result<()> {
    let api_key = read_secret_file(api_key_file, "Gardian API key")?;
    let root_bearer = read_secret_file(root_bearer_file, "Gardian root bearer")?;
    let client = kube::Client::try_default().await.context("connecting to the Kubernetes API")?;
    let report = mint(&args, &api_key, &root_bearer, &KubeStore { client }).await?;
    for (ns, outcome) in &report.per_namespace {
        eprintln!("[mint-token] Secret {}/{}: {:?}", ns, args.secret_name, outcome);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;
    use wiremock::matchers::{body_json, header, method, path};
    use wiremock::{Mock, MockServer, ResponseTemplate};

    const API_KEY: &str = "api-key-SECRET";
    const ROOT_BEARER: &str = "root-bearer-SECRET";
    const ROOT_VALUE: &str = "root-value-SECRET";
    const AGENT_VALUE: &str = "agent-value-SECRET";
    const FARGA_TOKEN: &str = "farga-token-SECRET";

    #[derive(Default)]
    struct MemStore {
        data: Mutex<BTreeMap<(String, String), BTreeMap<String, String>>>,
        notes: Mutex<BTreeMap<(String, String), BTreeMap<String, String>>>,
        applies: Mutex<u32>,
        fail_ns: Option<String>,
    }

    impl SecretStore for MemStore {
        async fn get(&self, ns: &str, name: &str) -> anyhow::Result<Option<BTreeMap<String, String>>> {
            Ok(self.data.lock().unwrap().get(&(ns.into(), name.into())).cloned())
        }
        async fn apply(
            &self,
            ns: &str,
            name: &str,
            d: BTreeMap<String, String>,
            a: BTreeMap<String, String>,
        ) -> anyhow::Result<()> {
            if self.fail_ns.as_deref() == Some(ns) {
                // A realistic store error that echoes the request body (which holds the secret).
                bail!("apply rejected: body {d:?}");
            }
            *self.applies.lock().unwrap() += 1;
            self.data.lock().unwrap().insert((ns.into(), name.into()), d);
            self.notes.lock().unwrap().insert((ns.into(), name.into()), a);
            Ok(())
        }
    }

    fn args(server: &MockServer) -> MintArgs {
        MintArgs { gardian_url: server.uri(), backoff: Duration::from_millis(1), attempts: 3, ..Default::default() }
    }

    async fn mount_auth_ok(s: &MockServer) {
        Mock::given(method("POST")).and(path("/auth")).and(body_json(serde_json::json!({"api_key": API_KEY})))
            .respond_with(ResponseTemplate::new(200).set_body_json(
                serde_json::json!({"token_id": "root-id-1", "value": ROOT_VALUE, "expires_at": "2099-01-01T00:00:00Z"})))
            .mount(s).await;
    }

    async fn mount_tokens_ok(s: &MockServer) {
        Mock::given(method("POST")).and(path("/tokens")).and(header("authorization", format!("Bearer {ROOT_BEARER}").as_str()))
            .and(body_json(serde_json::json!({"root_token": ROOT_VALUE, "address": "occitan/farga-writer"})))
            .respond_with(ResponseTemplate::new(200).set_body_json(
                serde_json::json!({"token_id": "agent-id-1", "value": AGENT_VALUE, "expires_at": "2099-01-01T00:00:00Z"})))
            .mount(s).await;
    }

    async fn mount_resolve(s: &MockServer, body: serde_json::Value) {
        Mock::given(method("POST")).and(path("/credentials/resolve"))
            .and(body_json(serde_json::json!({"agent_token": AGENT_VALUE, "capability": "farga_write"})))
            .respond_with(ResponseTemplate::new(200).set_body_json(body)).mount(s).await;
    }

    fn resolved() -> serde_json::Value {
        serde_json::json!({"status": "resolved", "credentials": {"farga_api_token": FARGA_TOKEN}, "motd": null})
    }

    async fn mount_revoke(s: &MockServer, status: u16, expect: u64) {
        Mock::given(method("DELETE")).and(path("/tokens/root-id-1"))
            .and(header("authorization", format!("Bearer {ROOT_BEARER}").as_str()))
            .respond_with(ResponseTemplate::new(status)).expect(expect).mount(s).await;
    }

    fn assert_no_secrets(text: &str) {
        for s in [API_KEY, ROOT_BEARER, ROOT_VALUE, AGENT_VALUE, FARGA_TOKEN] {
            assert!(!text.contains(s), "secret value leaked into error text: {text}");
        }
    }

    #[tokio::test]
    async fn happy_path_writes_only_the_resolved_secret_to_every_namespace_and_revokes() {
        let s = MockServer::start().await;
        mount_auth_ok(&s).await; mount_tokens_ok(&s).await; mount_resolve(&s, resolved()).await; mount_revoke(&s, 200, 1).await;
        let store = MemStore::default();

        let report = mint(&args(&s), API_KEY, ROOT_BEARER, &store).await.unwrap();

        assert_eq!(report.per_namespace.len(), 3);
        assert!(report.per_namespace.iter().all(|(_, o)| *o == Outcome::Created));
        let data = store.data.lock().unwrap();
        assert_eq!(data.len(), 3);
        for ns in ["agents", "occitan-system", "nervi"] {
            let d = &data[&(ns.to_string(), "farga-write-token".to_string())];
            assert_eq!(d.get("token").map(String::as_str), Some(FARGA_TOKEN));
            assert_eq!(d.len(), 1, "only the resolved secret may be written, got keys {:?}", d.keys());
            assert!(d.values().all(|v| v != AGENT_VALUE && v != ROOT_VALUE && v != ROOT_BEARER && v != API_KEY));
        }
    }

    #[tokio::test]
    async fn degraded_status_is_a_failure_not_success_and_still_revokes() {
        let s = MockServer::start().await;
        mount_auth_ok(&s).await; mount_tokens_ok(&s).await; mount_revoke(&s, 200, 1).await;
        mount_resolve(&s, serde_json::json!({"status": "degraded", "credentials": {}, "motd": "degraded capabilities: farga_write"})).await;
        let store = MemStore::default();

        let err = mint(&args(&s), API_KEY, ROOT_BEARER, &store).await.unwrap_err().to_string();

        assert!(err.contains("did not resolve"), "{err}");
        assert!(store.data.lock().unwrap().is_empty(), "nothing may be written on a degraded resolve");
        assert_no_secrets(&err);
    }

    #[tokio::test]
    async fn resolved_but_empty_credential_is_rejected() {
        let s = MockServer::start().await;
        mount_auth_ok(&s).await; mount_tokens_ok(&s).await; mount_revoke(&s, 200, 1).await;
        mount_resolve(&s, serde_json::json!({"status": "resolved", "credentials": {"farga_api_token": "  "}})).await;
        let store = MemStore::default();
        assert!(mint(&args(&s), API_KEY, ROOT_BEARER, &store).await.is_err());
        assert!(store.data.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn auth_500_fail_closed_is_retried_then_hard_fails_without_proceeding() {
        let s = MockServer::start().await;
        Mock::given(method("POST")).and(path("/auth")).respond_with(ResponseTemplate::new(500)).expect(3).mount(&s).await;
        Mock::given(method("POST")).and(path("/tokens")).respond_with(ResponseTemplate::new(200)).expect(0).mount(&s).await;
        Mock::given(method("DELETE")).respond_with(ResponseTemplate::new(200)).expect(0).mount(&s).await;
        let store = MemStore::default();

        let err = mint(&args(&s), API_KEY, ROOT_BEARER, &store).await.unwrap_err().to_string();

        assert!(err.contains("after 3 attempt"), "{err}");
        assert!(store.data.lock().unwrap().is_empty());
        assert_no_secrets(&err);
    }

    #[tokio::test]
    async fn auth_500_then_success_is_retried_through() {
        let s = MockServer::start().await;
        Mock::given(method("POST")).and(path("/auth")).respond_with(ResponseTemplate::new(500)).up_to_n_times(2).mount(&s).await;
        mount_auth_ok(&s).await; mount_tokens_ok(&s).await; mount_resolve(&s, resolved()).await; mount_revoke(&s, 200, 1).await;
        assert!(mint(&args(&s), API_KEY, ROOT_BEARER, &MemStore::default()).await.is_ok());
    }

    #[tokio::test]
    async fn auth_401_is_not_retried() {
        let s = MockServer::start().await;
        Mock::given(method("POST")).and(path("/auth")).respond_with(ResponseTemplate::new(401)).expect(1).mount(&s).await;
        let err = mint(&args(&s), API_KEY, ROOT_BEARER, &MemStore::default()).await.unwrap_err().to_string();
        assert!(err.contains("401"), "{err}");
    }

    #[tokio::test]
    async fn tokens_401_still_revokes_the_root_token() {
        let s = MockServer::start().await;
        mount_auth_ok(&s).await; mount_revoke(&s, 200, 1).await;
        Mock::given(method("POST")).and(path("/tokens")).respond_with(ResponseTemplate::new(401)).mount(&s).await;
        let store = MemStore::default();
        let err = mint(&args(&s), API_KEY, ROOT_BEARER, &store).await.unwrap_err().to_string();
        assert!(err.contains("GARDIAN_ROOT_TOKEN"), "{err}");
        assert_no_secrets(&err);
    }

    #[tokio::test]
    async fn resolve_503_fails_and_still_revokes() {
        let s = MockServer::start().await;
        mount_auth_ok(&s).await; mount_tokens_ok(&s).await; mount_revoke(&s, 200, 1).await;
        Mock::given(method("POST")).and(path("/credentials/resolve")).respond_with(ResponseTemplate::new(503)).mount(&s).await;
        assert!(mint(&args(&s), API_KEY, ROOT_BEARER, &MemStore::default()).await.is_err());
    }

    #[tokio::test]
    async fn revoke_failure_after_a_successful_write_is_reported() {
        let s = MockServer::start().await;
        mount_auth_ok(&s).await; mount_tokens_ok(&s).await; mount_resolve(&s, resolved()).await; mount_revoke(&s, 500, 1).await;
        let store = MemStore::default();
        let err = mint(&args(&s), API_KEY, ROOT_BEARER, &store).await.unwrap_err().to_string();
        assert!(err.contains("revoking"), "{err}");
        assert_eq!(store.data.lock().unwrap().len(), 3, "the secret was written; only the cleanup failed");
    }

    #[tokio::test]
    async fn revoke_404_counts_as_already_gone() {
        let s = MockServer::start().await;
        mount_auth_ok(&s).await; mount_tokens_ok(&s).await; mount_resolve(&s, resolved()).await; mount_revoke(&s, 404, 1).await;
        assert!(mint(&args(&s), API_KEY, ROOT_BEARER, &MemStore::default()).await.is_ok());
    }

    #[tokio::test]
    async fn rotation_keeps_the_old_value_as_previous_and_rerun_is_idempotent() {
        let s = MockServer::start().await;
        mount_auth_ok(&s).await; mount_tokens_ok(&s).await; mount_resolve(&s, resolved()).await; mount_revoke(&s, 200, 2).await;
        let store = MemStore::default();
        let key = |ns: &str| (ns.to_string(), "farga-write-token".to_string());
        store.data.lock().unwrap().insert(key("agents"), BTreeMap::from([("token".into(), "OLD".into())]));

        let r1 = mint(&args(&s), API_KEY, ROOT_BEARER, &store).await.unwrap();
        assert_eq!(r1.per_namespace[0], ("agents".to_string(), Outcome::Updated));
        {
            let d = store.data.lock().unwrap();
            assert_eq!(d[&key("agents")]["token"], FARGA_TOKEN);
            assert_eq!(d[&key("agents")]["previous"], "OLD");
            assert!(!d[&key("nervi")].contains_key("previous"), "a fresh namespace has no previous");
        }

        let before = *store.applies.lock().unwrap();
        let r2 = mint(&args(&s), API_KEY, ROOT_BEARER, &store).await.unwrap();
        assert!(r2.per_namespace.iter().all(|(_, o)| *o == Outcome::Unchanged));
        assert_eq!(*store.applies.lock().unwrap(), before, "an unchanged value must not be re-applied");
        assert_eq!(store.data.lock().unwrap()[&key("agents")]["previous"], "OLD", "the overlap value survives a no-op re-run");
    }

    #[tokio::test]
    async fn clear_previous_drops_the_overlap_value() {
        let s = MockServer::start().await;
        mount_auth_ok(&s).await; mount_tokens_ok(&s).await; mount_resolve(&s, resolved()).await; mount_revoke(&s, 200, 1).await;
        let store = MemStore::default();
        let k = ("agents".to_string(), "farga-write-token".to_string());
        store.data.lock().unwrap().insert(k.clone(), BTreeMap::from([("token".into(), FARGA_TOKEN.into()), ("previous".into(), "OLD".into())]));
        let mut a = args(&s);
        a.clear_previous = true;
        mint(&a, API_KEY, ROOT_BEARER, &store).await.unwrap();
        assert!(!store.data.lock().unwrap()[&k].contains_key("previous"));
    }

    #[tokio::test]
    async fn one_namespace_failing_is_reported_without_leaking_the_value_and_still_revokes() {
        let s = MockServer::start().await;
        mount_auth_ok(&s).await; mount_tokens_ok(&s).await; mount_resolve(&s, resolved()).await; mount_revoke(&s, 200, 1).await;
        let store = MemStore { fail_ns: Some("nervi".into()), ..Default::default() };
        let err = mint(&args(&s), API_KEY, ROOT_BEARER, &store).await.unwrap_err().to_string();
        assert!(err.contains("nervi"), "{err}");
        assert_no_secrets(&err);
        assert_eq!(store.data.lock().unwrap().len(), 2, "the other namespaces were still written");
    }

    // ── agent-token mode (Caissa#151) ──────────────────────────────────────────────────────

    fn agent_args(server: &MockServer) -> MintArgs {
        MintArgs {
            address: "occitan/farga-optimizer".into(),
            secret_name: "farga-optimizer-token".into(),
            namespaces: vec!["occitan-system".into()],
            mode: MintMode::AgentToken,
            ..args(server)
        }
    }

    async fn mount_optimizer_tokens_ok(s: &MockServer) {
        Mock::given(method("POST")).and(path("/tokens")).and(header("authorization", format!("Bearer {ROOT_BEARER}").as_str()))
            .and(body_json(serde_json::json!({"root_token": ROOT_VALUE, "address": "occitan/farga-optimizer"})))
            .respond_with(ResponseTemplate::new(200).set_body_json(
                serde_json::json!({"token_id": "agent-id-1", "value": AGENT_VALUE, "expires_at": "2099-01-01T00:00:00Z"})))
            .mount(s).await;
    }

    async fn mount_resolve_never(s: &MockServer) {
        Mock::given(method("POST")).and(path("/credentials/resolve")).respond_with(ResponseTemplate::new(200)).expect(0).mount(s).await;
    }

    #[test]
    fn the_default_mode_is_resolve_which_always_revokes() {
        assert_eq!(MintArgs::default().mode, MintMode::Resolve);
        assert_eq!(MintMode::default(), MintMode::Resolve);
    }

    #[tokio::test]
    async fn agent_token_mode_writes_only_the_agent_token_and_does_not_revoke_the_root() {
        let s = MockServer::start().await;
        mount_auth_ok(&s).await; mount_optimizer_tokens_ok(&s).await; mount_resolve_never(&s).await;
        mount_revoke(&s, 200, 0).await; // revoking the root would cascade to the token just written
        let store = MemStore::default();

        let report = mint(&agent_args(&s), API_KEY, ROOT_BEARER, &store).await.unwrap();

        assert_eq!(report.per_namespace, vec![("occitan-system".to_string(), Outcome::Created)]);
        let data = store.data.lock().unwrap();
        assert_eq!(data.len(), 1);
        let d = &data[&("occitan-system".to_string(), "farga-optimizer-token".to_string())];
        assert_eq!(d.get("token").map(String::as_str), Some(AGENT_VALUE));
        assert_eq!(d.len(), 1, "only the agent token may be written, got keys {:?}", d.keys());
        assert!(d.values().all(|v| v != ROOT_VALUE && v != ROOT_BEARER && v != API_KEY));
        let notes = store.notes.lock().unwrap();
        let a = &notes[&("occitan-system".to_string(), "farga-optimizer-token".to_string())];
        assert!(a.get(REFRESHED_AT_ANNOTATION).is_some_and(|v| v.parse::<u64>().is_ok()), "refreshed-at annotation is unix seconds");
        assert!(a.values().all(|v| v != AGENT_VALUE && v != ROOT_VALUE && v != ROOT_BEARER && v != API_KEY));
    }

    #[tokio::test]
    async fn agent_token_mode_second_run_updates_the_same_secret() {
        let s = MockServer::start().await;
        mount_auth_ok(&s).await; mount_optimizer_tokens_ok(&s).await; mount_revoke(&s, 200, 0).await;
        let store = MemStore::default();
        mint(&agent_args(&s), API_KEY, ROOT_BEARER, &store).await.unwrap();
        let report = mint(&agent_args(&s), API_KEY, ROOT_BEARER, &store).await.unwrap();
        assert_eq!(report.per_namespace[0].1, Outcome::Updated);
        assert_eq!(*store.applies.lock().unwrap(), 2, "a new token is written every run, never skipped as unchanged");
    }

    #[tokio::test]
    async fn agent_token_mode_tokens_401_revokes_the_root_and_writes_nothing() {
        let s = MockServer::start().await;
        mount_auth_ok(&s).await; mount_revoke(&s, 200, 1).await;
        Mock::given(method("POST")).and(path("/tokens")).respond_with(ResponseTemplate::new(401)).mount(&s).await;
        let store = MemStore::default();
        let err = mint(&agent_args(&s), API_KEY, ROOT_BEARER, &store).await.unwrap_err().to_string();
        assert!(err.contains("401"), "{err}");
        assert_no_secrets(&err);
        assert!(store.data.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn agent_token_mode_store_failure_revokes_the_root_and_leaks_nothing() {
        let s = MockServer::start().await;
        mount_auth_ok(&s).await; mount_optimizer_tokens_ok(&s).await; mount_revoke(&s, 200, 1).await;
        let store = MemStore { fail_ns: Some("occitan-system".into()), ..Default::default() };
        let err = mint(&agent_args(&s), API_KEY, ROOT_BEARER, &store).await.unwrap_err().to_string();
        assert!(err.contains("occitan-system"), "{err}");
        assert_no_secrets(&err);
        assert!(store.data.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn agent_token_mode_failure_plus_failed_revoke_reports_both_without_secrets() {
        let s = MockServer::start().await;
        mount_auth_ok(&s).await; mount_revoke(&s, 500, 1).await;
        Mock::given(method("POST")).and(path("/tokens")).respond_with(ResponseTemplate::new(400)).mount(&s).await;
        let err = mint(&agent_args(&s), API_KEY, ROOT_BEARER, &MemStore::default()).await.unwrap_err().to_string();
        assert!(err.contains("revoking"), "{err}");
        assert_no_secrets(&err);
    }

    #[tokio::test]
    async fn agent_token_mode_refuses_more_than_one_namespace_and_revokes() {
        let s = MockServer::start().await;
        mount_auth_ok(&s).await; mount_revoke(&s, 200, 1).await;
        let mut a = agent_args(&s);
        a.namespaces = vec!["occitan-system".into(), "agents".into()];
        let store = MemStore::default();
        let err = mint(&a, API_KEY, ROOT_BEARER, &store).await.unwrap_err().to_string();
        assert!(err.contains("exactly one"), "{err}");
        assert!(store.data.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn agent_token_mode_auth_failure_has_nothing_to_revoke() {
        let s = MockServer::start().await;
        Mock::given(method("POST")).and(path("/auth")).respond_with(ResponseTemplate::new(401)).mount(&s).await;
        mount_revoke(&s, 200, 0).await;
        let err = mint(&agent_args(&s), API_KEY, ROOT_BEARER, &MemStore::default()).await.unwrap_err().to_string();
        assert!(err.contains("401"), "{err}");
        assert_no_secrets(&err);
    }

    #[test]
    fn plan_covers_create_update_and_noop() {
        let d = |pairs: &[(&str, &str)]| pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect::<BTreeMap<_, _>>();
        let (data, o) = plan(None, "N", false).unwrap();
        assert_eq!((data, o), (d(&[("token", "N")]), Outcome::Created));
        let (data, o) = plan(Some(&d(&[("token", "O")])), "N", false).unwrap();
        assert_eq!((data, o), (d(&[("token", "N"), ("previous", "O")]), Outcome::Updated));
        assert!(plan(Some(&d(&[("token", "N")])), "N", false).is_none());
        assert!(plan(Some(&d(&[("token", "N"), ("previous", "O")])), "N", false).is_none());
    }

    #[test]
    fn secret_files_are_trimmed_and_empty_is_rejected() {
        let dir = std::env::temp_dir().join(format!("mint-token-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let ok = dir.join("ok"); std::fs::write(&ok, "value\n").unwrap();
        let empty = dir.join("empty"); std::fs::write(&empty, " \n").unwrap();
        assert_eq!(read_secret_file(ok.to_str().unwrap(), "x").unwrap(), "value");
        assert!(read_secret_file(empty.to_str().unwrap(), "x").is_err());
        assert!(read_secret_file(dir.join("missing").to_str().unwrap(), "x").is_err());
        std::fs::remove_dir_all(&dir).ok();
    }
}
