//! Pure safe Rust TUI/CLI thin client for the local-first Mosh daemon.
#![forbid(unsafe_code)]

pub mod app;
pub mod cli;
pub mod client;
pub mod daemon;
pub mod sse;
pub mod ui;

use std::env;
use std::fs;
use std::io::{self, BufRead, Write};
use std::path::Path;
use std::process::Command;

use thiserror::Error;

/// Typed top-level errors across CLI dispatch, HTTP client, SSE streaming, and TUI loop.
#[derive(Debug, Error)]
pub enum MoshError {
    /// Failed to establish HTTP connection or read socket response from Mosh daemon.
    #[error("daemon connection error: {0}")]
    Http(String),
    /// Server returned a non-2xx HTTP status code.
    #[error("daemon returned HTTP {status}: {body}")]
    ApiStatus { status: u16, body: String },
    /// Malformed JSON payload received from daemon.
    #[error("invalid JSON payload: {0}")]
    Json(#[from] serde_json::Error),
    /// Terminal or local process I/O failure.
    #[error("I/O error: {0}")]
    Io(#[from] io::Error),
    /// Missing required binary or project precondition.
    #[error("precondition check failed: {0}")]
    CheckFailed(String),
}

fn resolve_server(
    server: Option<String>,
    data_dir: &Path,
) -> Result<(String, Option<daemon::EphemeralDaemon>), MoshError> {
    if let Some(url) = server {
        return Ok((url, None));
    }
    let managed = daemon::EphemeralDaemon::start(data_dir)?;
    let url = managed.url().to_string();
    Ok((url, Some(managed)))
}

fn execute_sync_turn(
    http: &client::DaemonClient,
    session_id: &str,
    provider: &str,
    model: &str,
    prompt: &str,
    auto_index: bool,
) -> Result<(), MoshError> {
    if auto_index {
        let _ = http.trigger_index(500);
    }
    http.ensure_session_with_model(session_id, session_id, provider, model)?;
    let reply = http.run_turn(session_id, "queue", "cli", prompt)?;
    if !reply.reply.trim().is_empty() {
        println!("{}", reply.reply);
    }
    if let Some(err) = reply.error {
        return Err(MoshError::CheckFailed(format!("{} ({err})", reply.outcome)));
    }
    if let Some(sess) = reply.session {
        eprintln!(
            "[mosh | {} | turns={} | in={} out={} cache_read={} | ${} USD]",
            sess.id,
            sess.turn_count,
            sess.total_input_tokens,
            sess.total_output_tokens,
            sess.total_cache_read_tokens,
            sess.total_cost_usd
        );
    }
    Ok(())
}

/// Executes parsed CLI command and returns clean status exit or `MoshError`.
pub fn execute_cli(args: cli::CliArgs) -> Result<(), MoshError> {
    let cwd = Path::new(".");
    match args.command {
        None => {
            if !daemon::has_any_api_key() && args.server.is_none() {
                eprintln!(
                    "Note: No API key found in env or ~/.config/mosh/env. Run `mosh login` to save one."
                );
            }
            let (url, _managed) = resolve_server(args.server, cwd)?;
            let http = client::DaemonClient::new(&url)?;
            if let Some(prompt) = args.prompt {
                execute_sync_turn(
                    &http,
                    &args.session,
                    &args.provider,
                    &args.model,
                    &prompt,
                    true,
                )
            } else {
                ui::run_tui_loop(&url, &args.session, &args.provider, &args.model)
            }
        }
        Some(cli::Command::Login { provider, key }) => {
            let env_name = daemon::provider_env_var(&provider);
            let raw_key = match key {
                Some(k) => k,
                None => {
                    eprint!("Paste {env_name} (saved with mode 0600, hidden on Ctrl+D): ");
                    io::stderr().flush()?;
                    let mut line = String::new();
                    io::stdin().lock().read_line(&mut line)?;
                    line
                }
            };
            let saved_path = daemon::save_credential(env_name, raw_key.trim())?;
            println!(
                "Saved {env_name} to {} (mode 0600). Run `mosh` in any repository to start.",
                saved_path.display()
            );
            Ok(())
        }
        Some(cli::Command::Doctor) => {
            let report = run_doctor(cwd);
            println!("{report}");
            Ok(())
        }
        Some(cli::Command::Orient { refresh }) => {
            let (url, managed) = resolve_server(args.server, cwd)?;
            let http = client::DaemonClient::new(&url)?;
            let peek = if refresh || managed.is_some() {
                http.trigger_index(500)?.peek
            } else {
                http.orient()?
            };
            println!("{peek}");
            Ok(())
        }
        Some(cli::Command::Index { max_files }) => {
            let (url, _managed) = resolve_server(args.server, cwd)?;
            let http = client::DaemonClient::new(&url)?;
            let reply = http.trigger_index(max_files)?;
            println!(
                "Indexed workspace: scanned={} updated={} skipped={} symbols={} edges={} test_links={} uniforms={}\n{}",
                reply.report.files_scanned,
                reply.report.files_updated,
                reply.report.files_skipped_unchanged,
                reply.report.symbols_indexed,
                reply.report.edges_indexed,
                reply.report.test_links_created,
                reply.uniforms_count,
                reply.peek
            );
            Ok(())
        }
        Some(cli::Command::Worlds) => {
            let (url, _managed) = resolve_server(args.server, cwd)?;
            let http = client::DaemonClient::new(&url)?;
            let worlds = http.list_worlds()?;
            if worlds.is_empty() {
                println!("No active speculative worlds.");
            } else {
                for w in worlds {
                    println!("{} [{}]: {}", w.world_id, w.status, w.workspace_path);
                }
            }
            Ok(())
        }
        Some(cli::Command::Run {
            session_id,
            steer,
            no_wait,
            prompt,
        }) => {
            let (url, managed) = resolve_server(args.server, cwd)?;
            let http = client::DaemonClient::new(&url)?;
            if steer || no_wait {
                let kind = if steer { "steer" } else { "queue" };
                let _ = http.ensure_session_with_model(
                    &session_id,
                    &session_id,
                    &args.provider,
                    &args.model,
                );
                let item = http.post_inbox(&session_id, kind, "cli", &prompt)?;
                println!("Enqueued [{kind}] -> id={} seq={}", item.id, item.seq);
                Ok(())
            } else {
                execute_sync_turn(
                    &http,
                    &session_id,
                    &args.provider,
                    &args.model,
                    &prompt,
                    managed.is_some(),
                )
            }
        }
        Some(cli::Command::Serve { port, data_dir }) => {
            let main_mo = daemon::resolve_mosh_main_mo()?;
            let mosh_home = main_mo
                .parent()
                .and_then(Path::parent)
                .ok_or_else(|| MoshError::CheckFailed("cannot determine Mosh repo root".into()))?;
            let data_path = Path::new(&data_dir);
            let canon_data =
                fs::canonicalize(data_path).unwrap_or_else(|_| data_path.to_path_buf());
            println!(
                "Mosh daemon listening on http://127.0.0.1:{port} (Web UI: http://127.0.0.1:{port}/app)"
            );
            let mut cmd = Command::new(daemon::mo_binary());
            cmd.current_dir(mosh_home)
                .args(["serve", main_mo.to_string_lossy().as_ref()])
                .args(["--port", &port.to_string()])
                .arg("--data")
                .arg(&canon_data);
            for (k, v) in daemon::load_saved_env() {
                if env::var_os(&k).is_none() {
                    cmd.env(k, v);
                }
            }
            let status = cmd.status()?;
            if !status.success() {
                return Err(MoshError::CheckFailed(format!(
                    "mo serve exited with status {status}"
                )));
            }
            Ok(())
        }
        Some(cli::Command::Attach { session_id }) => {
            let (url, _managed) = resolve_server(args.server, cwd)?;
            ui::run_tui_loop(&url, &session_id, &args.provider, &args.model)
        }
    }
}

/// Checks local installation health (`mo`, `rust-analyzer`, `node`, `git`, `.mosh/state.modb`).
#[must_use]
pub fn run_doctor(workspace: &Path) -> String {
    let mo_bin = daemon::mo_binary();
    let mo_found = Command::new(&mo_bin)
        .arg("--version")
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false);
    let mut lines = vec![
        "Mosh Doctor Report".to_string(),
        "==================".to_string(),
        format!(
            "  {:<15} : {}",
            "mo",
            if mo_found { "OK" } else { "MISSING" }
        ),
    ];
    let tools = ["cargo", "rust-analyzer", "node", "git"];
    for bin in tools {
        let found = Command::new(bin)
            .arg("--version")
            .output()
            .map(|o| o.status.success())
            .unwrap_or(false);
        let mark = if found { "OK" } else { "MISSING" };
        lines.push(format!("  {bin:<15} : {mark}"));
    }
    match daemon::resolve_mosh_main_mo() {
        Ok(p) => lines.push(format!("  mosh entrypoint : {}", p.display())),
        Err(_) => lines.push("  mosh entrypoint : MISSING (set MOSH_HOME)".to_string()),
    }
    let cred_status = if daemon::has_any_api_key() {
        "configured"
    } else {
        "not set (run `mosh login` or export ANTHROPIC_API_KEY)"
    };
    lines.push(format!("  API credentials : {cred_status}"));
    let state_exists = workspace.join(".mosh/state.modb").exists();
    lines.push(format!(
        "  .mosh/state.modb: {}",
        if state_exists {
            "present"
        } else {
            "not initialized yet"
        }
    ));
    lines.join("\n")
}
