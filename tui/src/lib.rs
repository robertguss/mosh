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
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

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
    let initial_last_id = http
        .list_events(session_id)
        .ok()
        .and_then(|evs| evs.last().map(|e| e.seq.to_string()));

    let stop = Arc::new(AtomicBool::new(false));
    let connected = Arc::new(AtomicBool::new(false));
    let streamed_any = Arc::new(AtomicBool::new(false));
    let ends_with_nl = Arc::new(AtomicBool::new(true));
    let turn_done = Arc::new(AtomicBool::new(false));

    let (tx, rx) = mpsc::sync_channel::<client::StreamMessage>(256);
    let sse_client = http.clone();
    let sid_owned = session_id.to_string();
    let stop_sse = Arc::clone(&stop);
    let sse_handle = thread::Builder::new()
        .name("mosh-cli-sse".to_string())
        .spawn(move || {
            sse_client.stream_sse_loop(&sid_owned, initial_last_id, &stop_sse, &tx);
        })
        .map_err(MoshError::Io)?;

    let conn_flag = Arc::clone(&connected);
    let any_flag = Arc::clone(&streamed_any);
    let nl_flag = Arc::clone(&ends_with_nl);
    let done_flag = Arc::clone(&turn_done);
    let stop_print = Arc::clone(&stop);
    let print_handle = thread::Builder::new()
        .name("mosh-cli-print".to_string())
        .spawn(move || {
            while !stop_print.load(Ordering::Relaxed) || !done_flag.load(Ordering::Relaxed) {
                match rx.recv_timeout(Duration::from_millis(50)) {
                    Ok(client::StreamMessage::Connected(c)) => {
                        conn_flag.store(c, Ordering::Relaxed);
                    }
                    Ok(client::StreamMessage::Status(_)) => {}
                    Ok(client::StreamMessage::Frame(f)) => match f.event.as_deref() {
                        Some("mosh.token.delta") => {
                            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&f.data)
                                && let Some(delta) = v.get("delta").and_then(|d| d.as_str())
                                && !delta.is_empty()
                            {
                                let _ = io::stdout().write_all(delta.as_bytes());
                                let _ = io::stdout().flush();
                                any_flag.store(true, Ordering::Relaxed);
                                nl_flag.store(delta.ends_with('\n'), Ordering::Relaxed);
                            }
                        }
                        Some("mosh.tool.start") => {
                            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&f.data) {
                                let name = v.get("name").and_then(|x| x.as_str()).unwrap_or("tool");
                                let args =
                                    v.get("args_preview").and_then(|x| x.as_str()).unwrap_or("");
                                if any_flag.load(Ordering::Relaxed)
                                    && !nl_flag.load(Ordering::Relaxed)
                                {
                                    eprintln!();
                                    nl_flag.store(true, Ordering::Relaxed);
                                }
                                eprintln!("  [tool: {name}] {args}");
                            }
                        }
                        Some("mosh.tool.done") => {
                            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&f.data) {
                                let name = v.get("name").and_then(|x| x.as_str()).unwrap_or("tool");
                                let ok = v.get("ok").and_then(|x| x.as_bool()).unwrap_or(true);
                                let mark = if ok { "✓" } else { "✗" };
                                eprintln!("  {mark} [{name}]");
                            }
                        }
                        Some("mosh.governance.loaded") => {
                            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&f.data)
                                && let Some(files) = v.get("files").and_then(|x| x.as_array())
                            {
                                let names: Vec<&str> =
                                    files.iter().filter_map(|x| x.as_str()).collect();
                                if !names.is_empty() {
                                    eprintln!("  [governance] auto-loaded {}", names.join(", "));
                                }
                            }
                        }
                        Some("mosh.step.done") => {
                            if any_flag.load(Ordering::Relaxed) && !nl_flag.load(Ordering::Relaxed)
                            {
                                println!();
                                nl_flag.store(true, Ordering::Relaxed);
                            }
                        }
                        Some("mosh.turn.done") => {
                            done_flag.store(true, Ordering::Relaxed);
                            if stop_print.load(Ordering::Relaxed) {
                                break;
                            }
                        }
                        _ => {}
                    },
                    Err(mpsc::RecvTimeoutError::Timeout) => {
                        if stop_print.load(Ordering::Relaxed) {
                            break;
                        }
                    }
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                }
            }
        })
        .map_err(MoshError::Io)?;

    let conn_deadline = Instant::now() + Duration::from_millis(250);
    while !connected.load(Ordering::Relaxed) && Instant::now() < conn_deadline {
        thread::sleep(Duration::from_millis(10));
    }

    let reply_res = http.run_turn(session_id, "queue", "cli", prompt);
    if reply_res.is_ok() {
        let flush_deadline = Instant::now() + Duration::from_millis(150);
        while !turn_done.load(Ordering::Relaxed) && Instant::now() < flush_deadline {
            thread::sleep(Duration::from_millis(10));
        }
    }
    stop.store(true, Ordering::Relaxed);
    turn_done.store(true, Ordering::Relaxed);
    let _ = sse_handle.join();
    let _ = print_handle.join();

    let reply = reply_res?;
    if !streamed_any.load(Ordering::Relaxed) && !reply.reply.trim().is_empty() {
        println!("{}", reply.reply);
    } else if streamed_any.load(Ordering::Relaxed) && !ends_with_nl.load(Ordering::Relaxed) {
        println!();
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
            cmd.env("MOSH_INTERNAL_TOKEN", daemon::generate_internal_token());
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
