use std::path::{Path, PathBuf};
use caissa_core::{agent, config::load_config};

const AGENT_DOCKERFILE: &str = include_str!("../../../sandbox/Dockerfile.agent");
const AGENT_ENTRYPOINT: &str = include_str!("../../../sandbox/entrypoint.sh");
const AGENT_SIDECAR: &str = include_str!("../../../sandbox/agent-sidecar.js");
const AGENT_MINT_TOKEN_SCRIPT: &str = include_str!("../../../sandbox/mint-github-token.sh");
const AGENT_VALIDATE_ENDPOINT: &str = include_str!("../../../sandbox/validate-endpoint.py");

/// Static files written verbatim into the build context. This table and `sandbox/Dockerfile.agent`
/// must agree: every file the Dockerfile COPYs from the context is either listed here or generated in
/// `stage_context` (`claude.md`, `fondament_domains/`, `fondament_roles/`). The tests below fail when
/// they drift, which is how #65's `COPY validate-endpoint.py` broke every main build (Caissa#97).
/// Executable bits come from the Dockerfile's own `chmod`, not from the staged file's mode.
const STATIC_FILES: &[(&str, &str)] = &[
    ("Dockerfile", AGENT_DOCKERFILE),
    ("entrypoint.sh", AGENT_ENTRYPOINT),
    ("agent-sidecar.js", AGENT_SIDECAR),
    ("mint-github-token.sh", AGENT_MINT_TOKEN_SCRIPT),
    ("validate-endpoint.py", AGENT_VALIDATE_ENDPOINT),
];

pub async fn run(generation: &str, fondament_path: Option<&str>) -> anyhow::Result<()> {
    let config = load_config()?;
    let fondament = fondament_path
        .unwrap_or(&config.fondament_path)
        .to_string();

    eprintln!("[caissa] loading definition: fondament/{}", generation);
    let def = agent::load_definition(&fondament, generation)?;
    let claude_md = agent::assemble_claude_md(&def);

    // Build context under target/ so it is gitignored and reproducible.
    let build_dir = PathBuf::from("target")
        .join("build-contexts")
        .join(generation);
    std::fs::create_dir_all(&build_dir)?;

    stage_context(&build_dir, &claude_md, Path::new(&fondament))?;

    // Skills/plugins (e.g. Superpowers) are deliberately not baked into the
    // image yet — see Dockerfile.agent's comment for why. The sidecar runs
    // with skills: [] until a real decision is made on how a CI runner
    // (no local ~/.claude/plugins/) provisions third-party plugin code.

    let tag = format!("caissa-sandbox:{}", generation);
    eprintln!("[caissa] building image: {}", tag);

    let status = tokio::process::Command::new("docker")
        .args(["build", "-t", &tag, build_dir.to_str().unwrap()])
        .status()
        .await?;

    if !status.success() {
        anyhow::bail!("docker build failed for {}", tag);
    }

    eprintln!("[caissa] built: {}", tag);
    Ok(())
}

/// Write everything `sandbox/Dockerfile.agent` COPYs from the build context into `build_dir`.
fn stage_context(build_dir: &Path, claude_md: &str, fondament: &Path) -> anyhow::Result<()> {
    std::fs::create_dir_all(build_dir)?;
    std::fs::write(build_dir.join("claude.md"), claude_md)?;
    for (name, content) in STATIC_FILES {
        std::fs::write(build_dir.join(name), content)?;
    }

    // Copy Fondament domain + role definitions into the build context so they
    // are baked into the image at /fondament/domains/ and /fondament/roles/.
    copy_dir_into(
        &fondament.join("definitions").join("domains"),
        &build_dir.join("fondament_domains"),
    )?;
    copy_dir_into(
        &fondament.join("definitions").join("fondament"),
        &build_dir.join("fondament_roles"),
    )?;
    Ok(())
}

/// Copy all files from `src` into `dst`, creating `dst` if needed.
/// Non-recursive: only copies top-level files (definitions are flat directories).
fn copy_dir_into(src: &Path, dst: &Path) -> anyhow::Result<()> {
    if !src.exists() {
        eprintln!("[caissa] warning: fondament dir not found, skipping: {}", src.display());
        return Ok(());
    }
    std::fs::create_dir_all(dst)?;
    for entry in std::fs::read_dir(src)? {
        let entry = entry?;
        if entry.file_type()?.is_file() {
            std::fs::copy(entry.path(), dst.join(entry.file_name()))?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Source paths of every `COPY`/`ADD` that reads from the build context (not `--from=` stages, not URLs).
    fn context_copy_sources(dockerfile: &str) -> Vec<String> {
        let mut joined = String::new();
        let mut instructions = Vec::new();
        for line in dockerfile.lines() {
            let line = line.trim();
            if line.starts_with('#') {
                continue;
            }
            if let Some(stripped) = line.strip_suffix('\\') {
                joined.push_str(stripped);
                joined.push(' ');
                continue;
            }
            joined.push_str(line);
            instructions.push(std::mem::take(&mut joined));
        }
        let mut out = Vec::new();
        for ins in instructions {
            let mut it = ins.split_whitespace();
            let Some(kw) = it.next() else { continue };
            if !(kw.eq_ignore_ascii_case("COPY") || kw.eq_ignore_ascii_case("ADD")) {
                continue;
            }
            let args: Vec<&str> = it.collect();
            if args.iter().any(|a| a.starts_with("--from")) {
                continue;
            }
            let paths: Vec<&str> = args.into_iter().filter(|a| !a.starts_with("--")).collect();
            if paths.len() < 2 {
                continue;
            }
            for src in &paths[..paths.len() - 1] {
                if !src.starts_with("http://") && !src.starts_with("https://") {
                    out.push(src.to_string());
                }
            }
        }
        out
    }

    fn fake_fondament(root: &Path) {
        for sub in ["definitions/domains", "definitions/fondament"] {
            std::fs::create_dir_all(root.join(sub)).unwrap();
            std::fs::write(root.join(sub).join("x.yaml"), "name: x\n").unwrap();
        }
    }

    fn scratch(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("caissa-build-test-{}-{}", tag, std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    /// The regression: Dockerfile.agent COPYs `validate-endpoint.py`, the stager did not write it, and
    /// `docker build` failed with "/validate-endpoint.py: not found" on every main build (Caissa#97).
    #[test]
    fn every_context_copy_in_the_dockerfile_is_written_by_the_stager() {
        let root = scratch("stage");
        fake_fondament(&root.join("fondament"));
        let ctx = root.join("ctx");
        stage_context(&ctx, "# persona\n", &root.join("fondament")).unwrap();

        let sources = context_copy_sources(AGENT_DOCKERFILE);
        assert!(!sources.is_empty(), "parsed no COPY sources from Dockerfile.agent: the parser is broken");
        for src in &sources {
            let p = ctx.join(src.trim_end_matches('/'));
            assert!(p.exists(), "Dockerfile.agent COPYs `{src}` but `caissa build` does not stage it ({p:?})");
        }
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn staged_files_are_all_used_by_the_dockerfile() {
        let sources = context_copy_sources(AGENT_DOCKERFILE);
        for (name, _) in STATIC_FILES.iter().filter(|(n, _)| *n != "Dockerfile") {
            assert!(
                sources.iter().any(|s| s == name),
                "`{name}` is staged but Dockerfile.agent never COPYs it (stale entry in STATIC_FILES)"
            );
        }
    }

    #[test]
    fn staged_content_is_the_real_sandbox_file() {
        let root = scratch("content");
        fake_fondament(&root.join("fondament"));
        let ctx = root.join("ctx");
        stage_context(&ctx, "x", &root.join("fondament")).unwrap();
        assert_eq!(std::fs::read_to_string(ctx.join("validate-endpoint.py")).unwrap(), AGENT_VALIDATE_ENDPOINT);
        assert!(AGENT_VALIDATE_ENDPOINT.contains("def main"), "validate-endpoint.py looks empty");
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn copy_parser_handles_flags_continuations_and_other_stages() {
        let df = "FROM a AS b\n# COPY ignored.txt /x\nCOPY --from=b /bin/x /bin/x\nCOPY one.sh /usr/bin/one.sh\nCOPY --chown=1:1 two a/ /dst/\nCOPY \\\n  three.txt \\\n  /dst/\nADD https://e.com/f /f\nRUN echo COPY not-an-instruction /x\n";
        assert_eq!(context_copy_sources(df), vec!["one.sh", "two", "a/", "three.txt"]);
    }
}
