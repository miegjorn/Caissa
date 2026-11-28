//! Bearer authentication for Farga's write routes (miegjorn/Farga#19, Caissa#80).
//!
//! Farga compares `Authorization: Bearer <token>` against its own `FARGA_WRITE_TOKEN`. Every
//! caller in this repo reads the token from the `FARGA_AUTH_TOKEN` env var, which the chart fills
//! from a k8s Secret with `secretKeyRef` (`optional: true`, so a pod starts fine while Farga is
//! still in `FARGA_AUTH_MODE=off`). No env var means no header and requests go out exactly as before.
//!
//! The token is a static shared secret, not a Gardian agent token: callers never talk to Gardian.
//! It is never logged and never written to disk (MCP configs reference `${FARGA_AUTH_TOKEN}`
//! rather than embedding the value).

/// Environment variable carrying the Farga write token.
pub const ENV_TOKEN: &str = "FARGA_AUTH_TOKEN";

/// Name and key of the k8s Secret the deploy-time minter writes in each consumer namespace
/// (Caissa#80). Shared by the minter and every consumer's `secretKeyRef` so they cannot drift.
pub const SECRET_NAME: &str = "farga-write-token";
pub const SECRET_KEY: &str = "token";

/// The configured token, if the env var is set to a non-blank value.
pub fn token() -> Option<String> {
    clean(std::env::var(ENV_TOKEN).ok().as_deref())
}

fn clean(raw: Option<&str>) -> Option<String> {
    raw.map(str::trim).filter(|t| !t.is_empty()).map(str::to_string)
}

/// Attach `Authorization: Bearer <token>` to a Farga request when a token is configured.
/// `reqwest` marks the header sensitive, so it is redacted from debug output.
pub fn authorize(req: reqwest::RequestBuilder) -> reqwest::RequestBuilder {
    authorize_with(req, token().as_deref())
}

fn authorize_with(req: reqwest::RequestBuilder, token: Option<&str>) -> reqwest::RequestBuilder {
    match clean(token) {
        Some(t) => req.bearer_auth(t),
        None => req,
    }
}

/// An MCP server entry (Claude Code `--mcp-config` shape) for Farga's `/mcp` endpoint.
/// When a token is configured the entry carries `headers.Authorization` as a `${FARGA_AUTH_TOKEN}`
/// reference that Claude Code expands from the environment, so the secret never lands in the config
/// file. Without a token the entry is the plain `{type, url}` it always was (Claude Code fails to
/// parse a config that references an unset variable, so the header is only added when it is set).
pub fn mcp_server(url: &str) -> serde_json::Value {
    mcp_server_with(url, token().is_some())
}

fn mcp_server_with(url: &str, has_token: bool) -> serde_json::Value {
    let mut entry = serde_json::json!({ "type": "http", "url": url });
    if has_token {
        entry["headers"] = serde_json::json!({ "Authorization": format!("Bearer ${{{ENV_TOKEN}}}") });
    }
    entry
}

#[cfg(test)]
mod tests {
    use super::*;

    fn built(token: Option<&str>) -> reqwest::Request {
        let client = reqwest::Client::new();
        authorize_with(client.post("http://farga.invalid/signals"), token).build().unwrap()
    }

    #[test]
    fn no_token_adds_no_header() {
        assert!(built(None).headers().get("authorization").is_none());
    }

    #[test]
    fn blank_token_adds_no_header() {
        assert!(built(Some("")).headers().get("authorization").is_none());
        assert!(built(Some("  \n")).headers().get("authorization").is_none());
    }

    #[test]
    fn token_becomes_bearer_header_and_is_sensitive() {
        let req = built(Some("s3cret-value"));
        let h = req.headers().get("authorization").expect("authorization header");
        assert_eq!(h.to_str().unwrap(), "Bearer s3cret-value");
        assert!(h.is_sensitive(), "header must be marked sensitive so it is redacted from Debug output");
        assert!(!format!("{req:?}").contains("s3cret-value"), "token leaked into Debug output");
    }

    #[test]
    fn token_is_trimmed() {
        // A trailing newline (e.g. from a mounted secret file) must not corrupt the header.
        assert_eq!(built(Some("abc\n")).headers().get("authorization").unwrap().to_str().unwrap(), "Bearer abc");
    }

    #[test]
    fn mcp_entry_is_plain_without_token() {
        assert_eq!(mcp_server_with("http://f/mcp", false), serde_json::json!({"type": "http", "url": "http://f/mcp"}));
    }

    #[test]
    fn mcp_entry_references_env_not_the_value() {
        let e = mcp_server_with("http://f/mcp", true);
        assert_eq!(e["headers"]["Authorization"], "Bearer ${FARGA_AUTH_TOKEN}");
        assert_eq!(e["url"], "http://f/mcp");
    }
}
