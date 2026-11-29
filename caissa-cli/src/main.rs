mod commands;

use clap::{Parser, Subcommand};

#[derive(Parser)]
#[command(name = "caissa", about = "Caissa — agent image toolbox + sandbox runner")]
struct Cli {
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Build an agent image from a Fondament definition.
    /// Tags the image as caissa-sandbox:<generation>.
    Build {
        /// Generation name (must match a Fondament definition, e.g. "guilhem").
        generation: String,
        /// Override the Fondament repo path (default: from caissa.toml or ../Fondament).
        #[arg(long)]
        fondament_path: Option<String>,
        /// Image the `caissa` binary is copied from, `ghcr.io/miegjorn/caissa:<tag>` (default `:latest`). CI passes the sha tag it just built.
        #[arg(long)]
        caissa_image: Option<String>,
    },
    /// Push a built agent image to the configured registry.
    Push {
        /// Generation name (e.g. "guilhem").
        generation: String,
        /// Override the registry prefix (e.g. "ghcr.io/miegjorn").
        #[arg(long)]
        registry: Option<String>,
    },
    /// Spawn an interactive Claude Code session as a named agent.
    ///
    /// AGENT can be:
    ///   guilhem             — org agent (generation image, no domain injection)
    ///   farga               — Farga domain agent (uses current generation image)
    ///   farga/architect     — Farga domain + architect facet
    ///   farga/developer     — Farga domain + developer facet
    ///   farga/qa            — Farga domain + QA facet
    ///
    /// Facet names: architect, developer, qa, infra, db, security, moderator
    Spawn {
        /// Agent spec: generation name, domain name, or domain/facet.
        agent: String,
        /// Farga project for live context. Defaults to the domain name if specified.
        #[arg(long)]
        project: Option<String>,
        /// Session identifier. Creates an isolated workspace mounted at /workspace.
        #[arg(long)]
        session: Option<String>,
        /// Override the generation image to use (default: from caissa.toml).
        #[arg(long)]
        generation: Option<String>,
    },
    /// Start the Guilhem webhook listener daemon.
    /// Accepts POST /trigger/chronicle to run a non-interactive chronicle session.
    Listen {
        /// Port to listen on (default: 8080).
        #[arg(long, default_value_t = 8080)]
        port: u16,
    },
    /// Run the agent dispatcher — MCP server that creates k8s Jobs for sub-agents.
    /// Runs in k8s with a ServiceAccount that can create Jobs in the agents namespace.
    /// Guilhem calls this via the dispatcher MCP server to invoke domain/facet agents.
    Dispatch {
        /// Port to listen on (default: 9090).
        #[arg(long, default_value_t = 9090)]
        port: u16,
    },
    /// Run a command inside the Caissa sandbox container.
    Sandbox {
        /// Session identifier (e.g. Matrix room ID). Creates an isolated workspace
        /// at <workspaces_dir>/<session> and mounts it at /workspace in the container.
        #[arg(long)]
        session: Option<String>,
        /// Arguments forwarded verbatim to `docker run <image> <args...>`.
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
    /// Check reachability of the Farga signals endpoint.
    Report {
        #[arg(long, default_value = "http://localhost:7500")]
        farga_url: String,
        #[arg(long, default_value = "default")]
        project: String,
    },
    /// Run the SRE watchdog — no-LLM health probe loop.
    /// Checks /health on all stack services and Farga signal presence.
    /// Writes a bug-signal to Farga on any anomaly.
    /// Runs as a sidecar in the Guilhem pod (independent of the main process).
    Watch,
    /// Shared tick-poller: fires self-scheduled periodic-skill wakes
    /// (chronicle/dream/mission-pulse) by polling Farga's /kv/schedule
    /// namespace and publishing to each due component's tick subject.
    TickPoller {
        #[arg(long, env = "NATS_URL", default_value = "nats://nervi-nats.occitan-system.svc.cluster.local:4222")]
        nats_url: String,
        #[arg(long, env = "FARGA_URL", default_value = "http://farga.occitan-system.svc.cluster.local:7500")]
        farga_url: String,
        #[arg(long, default_value = "120")]
        poll_interval_secs: u64,
    },
    /// GitHub → NATS polling bridge (Occitan#36).
    /// Polls GitHub API for new/updated issues on tracked miegjorn/* repos
    /// and publishes them to occitan.github.issues.<component> NATS subjects.
    /// Runs as a sidecar in the Guilhem pod alongside the SRE watchdog.
    /// Configure via GITHUB_TOKEN, GITHUB_POLL_REPOS, GITHUB_POLL_INTERVAL_SECS env vars.
    Sync,
    /// Seed Farga's role-scoped context graph from GitHub repos.
    /// Fetches CLAUDE.md and README, synthesizes architecture via Claude,
    /// and writes typed context nodes: [component][codebase] and [component][architecture].
    Ingest {
        /// Specific component to ingest (e.g. "gardian"). Omit to ingest all.
        #[arg(long)]
        component: Option<String>,
    },
    /// Deploy-time minter for the Farga write secret (Caissa#80, Option C).
    /// Walks Gardian's credential chain (/auth -> /tokens -> /credentials/resolve), writes ONLY the
    /// resolved `farga_write` secret into a k8s Secret in each consumer namespace, and always
    /// revokes its root token at the end (except `--mode agent-token`, see below). Reads GARDIAN_API_KEY and GARDIAN_ROOT_TOKEN from files
    /// (never argv/env) and holds them for this run only; run it as the dedicated minter Job.
    MintToken {
        #[arg(long, env = "GARDIAN_URL", default_value = "http://gardian.occitan-system.svc.cluster.local:7400")]
        gardian_url: String,
        /// Scoped Gardian identity whose capability is resolved (default `occitan/farga-writer`). REQUIRED with
        /// `--mode agent-token`, where it must be an allow-listed identity.
        #[arg(long)]
        address: Option<String>,
        #[arg(long, default_value = "farga_write")]
        capability: String,
        /// Credential key inside the resolved capability.
        #[arg(long, default_value = "farga_api_token")]
        credential_key: String,
        /// Secret to write (default `farga-write-token`). REQUIRED with `--mode agent-token`, where it must not be
        /// the Farga write-token Secret.
        #[arg(long)]
        secret_name: Option<String>,
        /// Consumer namespaces to write the Secret into (repeatable).
        #[arg(long = "namespace", default_values_t = ["agents".to_string(), "occitan-system".to_string(), "nervi".to_string()])]
        namespaces: Vec<String>,
        /// File holding GARDIAN_API_KEY (accepted by POST /auth).
        #[arg(long, default_value = "/admin/api-key")]
        api_key_file: String,
        /// File holding GARDIAN_ROOT_TOKEN (the root bearer gating POST/DELETE /tokens).
        #[arg(long, default_value = "/admin/root-token")]
        root_bearer_file: String,
        /// Drop the `previous` key (end of a rotation overlap window).
        #[arg(long)]
        clear_previous: bool,
        /// Attempts per Gardian call (transport errors and 5xx are retried with backoff).
        #[arg(long, default_value_t = 4)]
        attempts: u32,
        #[arg(long, default_value_t = 2)]
        backoff_secs: u64,
        /// `resolve` (default): write a resolved static secret and always revoke the root. `agent-token`:
        /// write the minted agent token itself (one Secret, one namespace) and do NOT revoke the root after
        /// a successful write, because revoking cascades to the token just written (Caissa#151).
        #[arg(long, value_enum, default_value_t = commands::mint_token::MintMode::Resolve)]
        mode: commands::mint_token::MintMode,
    },
    /// Fondament registry operations.
    Fondament {
        #[command(subcommand)]
        action: FondamentAction,
    },
}

#[derive(Subcommand)]
enum FondamentAction {
    /// Publish definition(s) to the Fondament registry (MinIO/S3).
    Publish {
        /// Path to a single definition YAML file (mutually exclusive with --all).
        #[arg(long)]
        file: Option<String>,
        /// Publish all definitions in the definitions directory.
        #[arg(long)]
        all: bool,
        /// Path to the definitions directory (default: ./definitions).
        #[arg(long, default_value = "definitions")]
        definitions_dir: String,
        /// Registry URL.
        #[arg(long, default_value = "http://minio.occitan-system.svc.cluster.local:9000")]
        registry_url: String,
        /// Bucket name.
        #[arg(long, default_value = "fondament-registry")]
        bucket: String,
        /// Overwrite existing published versions.
        #[arg(long)]
        force: bool,
    },
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    // rustls 0.23+ requires an explicit crypto provider; install ring as the default.
    let _ = rustls::crypto::ring::default_provider().install_default();
    tracing_subscriber::fmt::init();
    let cli = Cli::parse();
    let cfg = caissa_core::config::load_config().unwrap_or_default();
    match cli.command {
        Commands::Build { generation, fondament_path, caissa_image } => {
            commands::build::run(&generation, fondament_path.as_deref(), caissa_image.as_deref()).await
        }
        Commands::Push { generation, registry } => {
            commands::push::run(&generation, registry.as_deref()).await
        }
        Commands::Spawn { agent, project, session, generation } => {
            commands::spawn::run(&agent, project.as_deref(), session.as_deref(), generation.as_deref()).await
        }
        Commands::Listen { port } => commands::listen::run(port).await,
        Commands::Dispatch { port } => commands::dispatch::run(port).await,
        Commands::Sandbox { session, args } => {
            commands::sandbox::run(session.as_deref(), &args).await
        }
        Commands::Report { farga_url, project } => {
            let url = if farga_url == "http://localhost:7500" { cfg.farga_url } else { farga_url };
            let proj = if project == "default" { cfg.project } else { project };
            commands::report::run(&url, &proj).await
        }
        Commands::Watch => commands::watch::run().await,
        Commands::TickPoller { nats_url, farga_url, poll_interval_secs } => {
            commands::tick_poller::run(&nats_url, &farga_url, poll_interval_secs).await
        }
        Commands::Sync => commands::sync::run().await,
        Commands::Ingest { component } => {
            commands::ingest::run(component.as_deref()).await
        }
        Commands::MintToken {
            gardian_url, address, capability, credential_key, secret_name, namespaces,
            api_key_file, root_bearer_file, clear_previous, attempts, backoff_secs, mode,
        } => {
            let (address, secret_name) = commands::mint_token::resolve_identity(mode, address, secret_name)?;
            let args = commands::mint_token::MintArgs {
                gardian_url, address, capability, credential_key, secret_name, namespaces,
                clear_previous, attempts, backoff: std::time::Duration::from_secs(backoff_secs), mode,
            };
            commands::mint_token::run(args, &api_key_file, &root_bearer_file).await
        }
        Commands::Fondament { action } => match action {
            FondamentAction::Publish {
                file,
                all,
                definitions_dir,
                registry_url,
                bucket,
                force,
            } => {
                commands::fondament::publish(
                    file.as_deref(),
                    all,
                    &definitions_dir,
                    &registry_url,
                    &bucket,
                    force,
                )
                .await
            }
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::Parser;

    #[test]
    fn mint_token_defaults_to_resolve_mode_with_no_explicit_identity() {
        let cli = Cli::try_parse_from(["caissa", "mint-token"]).unwrap();
        match cli.command {
            Commands::MintToken { mode, address, secret_name, .. } => {
                assert_eq!(mode, commands::mint_token::MintMode::Resolve);
                assert!(address.is_none() && secret_name.is_none());
            }
            _ => panic!("expected mint-token"),
        }
    }

    #[test]
    fn mint_token_agent_mode_parses() {
        let cli = Cli::try_parse_from(["caissa", "mint-token", "--mode", "agent-token"]).unwrap();
        match cli.command {
            Commands::MintToken { mode, .. } => assert_eq!(mode, commands::mint_token::MintMode::AgentToken),
            _ => panic!("expected mint-token"),
        }
    }
}
