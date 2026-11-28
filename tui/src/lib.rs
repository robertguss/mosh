//! Pure safe Rust TUI/CLI thin client for the local-first Mosh daemon.
#![forbid(unsafe_code)]

pub mod app;
pub mod cli;
pub mod client;
pub mod sse;
pub mod ui;

use std::io;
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

/// Executes parsed CLI command and returns clean status exit or `MoshError`.
pub fn execute_cli(args: cli::CliArgs) -> Result<(), MoshError> {
    let base_url = args.server.clone();
    match args.command {
        cli::Command::Doctor => {
            let report = run_doctor(Path::new("."));
            println!("{report}");
            Ok(())
        }
        cli::Command::Orient { refresh } => {
            let http = client::DaemonClient::new(&base_url)?;
            let peek = if refresh {
                http.trigger_index(500)?.peek
            } else {
                http.orient()?
            };
            println!("{peek}");
            Ok(())
        }
        cli::Command::Index { max_files } => {
            let http = client::DaemonClient::new(&base_url)?;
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
        cli::Command::Worlds => {
            let http = client::DaemonClient::new(&base_url)?;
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
        cli::Command::Run {
            session_id,
            prompt,
            steer,
        } => {
            let http = client::DaemonClient::new(&base_url)?;
            let kind = if steer { "steer" } else { "queue" };
            let _ = http.ensure_session(&session_id, &session_id);
            let item = http.post_inbox(&session_id, kind, "cli", &prompt)?;
            println!("Enqueued [{kind}] -> id={} seq={}", item.id, item.seq);
            Ok(())
        }
        cli::Command::Serve { port, data_dir } => {
            let status = Command::new("mo")
                .args([
                    "serve",
                    "src/main.mo",
                    "--port",
                    &port.to_string(),
                    "--data",
                    &data_dir,
                ])
                .status()?;
            if !status.success() {
                return Err(MoshError::CheckFailed(format!(
                    "mo serve exited with status {status}"
                )));
            }
            Ok(())
        }
        cli::Command::Attach { session_id } => ui::run_tui_loop(&base_url, &session_id),
    }
}

/// Checks local installation health (`mo`, `rust-analyzer`, `node`, `git`, `.mosh/state.modb`).
#[must_use]
pub fn run_doctor(workspace: &Path) -> String {
    let tools = ["mo", "cargo", "rust-analyzer", "node", "git"];
    let mut lines = vec![
        "Mosh Doctor Report".to_string(),
        "==================".to_string(),
    ];
    for bin in tools {
        let found = Command::new(bin)
            .arg("--version")
            .output()
            .map(|o| o.status.success())
            .unwrap_or(false);
        let mark = if found { "OK" } else { "MISSING" };
        lines.push(format!("  {bin:<15} : {mark}"));
    }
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
