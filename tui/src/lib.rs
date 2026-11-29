//! Pure safe Rust TUI/CLI thin client for the local-first Mosh daemon.
#![forbid(unsafe_code)]

pub mod app;
pub mod bridge;
pub mod cli;
pub mod client;
pub mod daemon;
pub mod sse;
pub mod ui;

use std::env;
use std::fs;
use std::io::{self, BufRead, IsTerminal, Write};
use std::net::{SocketAddr, TcpStream};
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
    auto_approve: bool,
) -> Result<(), MoshError> {
    if auto_index {
        let _ = http.trigger_index(500);
    }
    http.ensure_session_with_model(session_id, session_id, provider, model)?;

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
            sse_client.stream_sse_loop_live(&sid_owned, &stop_sse, &tx);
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

    let mut reply_res =
        http.run_turn_with_options(session_id, "queue", "cli", prompt, 8, auto_approve);
    while let Ok(ref rep) = reply_res
        && rep.outcome == "paused_approval"
    {
        let Some(ref info) = rep.approval else {
            break;
        };
        if !io::stdin().is_terminal() {
            stop.store(true, Ordering::Relaxed);
            turn_done.store(true, Ordering::Relaxed);
            let _ = sse_handle.join();
            let _ = print_handle.join();
            return Err(MoshError::CheckFailed(format!(
                "approval required for {} ({}) — id={}, re-run with `--yes` or POST /api/sessions/{session_id}/approvals/{}",
                info.tool_name, info.risk_reason, info.approval_id, info.approval_id
            )));
        }
        eprint!(
            "\n[Approval Required | tool={} | id={}]\n  Reason: {}\n  Allow? [y] once / [a] always this session / [n] deny: ",
            info.tool_name, info.approval_id, info.risk_reason
        );
        io::stderr().flush()?;
        let mut choice = String::new();
        io::stdin().lock().read_line(&mut choice)?;
        let decision = match choice.trim().to_ascii_lowercase().as_str() {
            "y" | "yes" | "once" => "allow_once",
            "a" | "always" | "session" => "allow_session",
            _ => "deny",
        };
        reply_res = http.decide_approval(session_id, &info.approval_id, decision, auto_approve, 8);
    }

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

struct SpeculateRequest<'a> {
    session_id: &'a str,
    provider: &'a str,
    model: &'a str,
    branches: usize,
    land_winner: bool,
    prompt_words: &'a [String],
    auto_index: bool,
}

fn execute_speculate(
    http: &client::DaemonClient,
    req: &SpeculateRequest<'_>,
) -> Result<(), MoshError> {
    if req.auto_index {
        let _ = http.trigger_index(500);
    }
    http.ensure_session_with_model(req.session_id, req.session_id, req.provider, req.model)?;
    let n = req.branches.clamp(2, 4);
    let labels: Vec<String> = (1..=n).map(|i| format!("approach-{i}")).collect();
    let prompt = req.prompt_words.join(" ");
    let spec = http.create_speculation(req.session_id, &prompt, &labels)?;
    eprintln!(
        "[speculate {} | branches={} | running in parallel across mo serve workers]",
        spec.id,
        spec.branches.len()
    );

    let mut run_results: Vec<Result<client::RunWorldReply, MoshError>> =
        Vec::with_capacity(spec.branches.len());
    thread::scope(|scope| {
        let mut handles = Vec::new();
        for br in &spec.branches {
            let c = http.clone();
            let wid = br.world_id.clone();
            let sid = spec.id.clone();
            handles.push(scope.spawn(move || c.run_world_turn(&wid, &sid, None, 6)));
        }
        for h in handles {
            match h.join() {
                Ok(r) => run_results.push(r),
                Err(_) => run_results.push(Err(MoshError::CheckFailed(
                    "speculation branch thread panicked".into(),
                ))),
            }
        }
    });

    for res in &run_results {
        if let Err(e) = res {
            eprintln!("  [branch error] {e}");
        }
    }

    let final_spec = http
        .list_speculations(req.session_id)?
        .into_iter()
        .find(|s| s.id == spec.id)
        .unwrap_or(spec);

    for br in &final_spec.branches {
        let badge = if br.verify_passed { "PASS" } else { "FAIL" };
        println!(
            "{} ({}) | status={} | verify={} | ${} | {}",
            br.world_id, br.label, br.status, badge, br.spent_usd, br.diff_summary
        );
    }

    if req.land_winner {
        let winner_opt = final_spec
            .branches
            .iter()
            .find(|b| {
                (b.verify_passed || b.status == "passed")
                    && !b.diff_summary.trim().is_empty()
                    && !b.diff_summary.starts_with("no changes")
            })
            .or_else(|| {
                final_spec
                    .branches
                    .iter()
                    .find(|b| b.verify_passed || b.status == "passed")
            });
        if let Some(winner) = winner_opt {
            let landed = http.land_world_winner(&winner.world_id, Some(&final_spec.id), false)?;
            println!(
                "Landed winner {} ({} file(s): {})",
                landed.world_id,
                landed.touched.len(),
                landed.touched.join(", ")
            );
        } else {
            return Err(MoshError::CheckFailed(
                "no branch passed verification; skipped --land-winner".into(),
            ));
        }
    }
    Ok(())
}

/// Executes parsed CLI command and returns clean status exit or `MoshError`.
pub fn execute_cli(args: cli::CliArgs) -> Result<(), MoshError> {
    let cwd = Path::new(".");
    let eff_model = args
        .model
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| daemon::default_model_for_provider(&args.provider))
        .to_string();
    match args.command {
        None => {
            if !daemon::is_local_provider(&args.provider)
                && !daemon::has_any_api_key()
                && args.server.is_none()
            {
                eprintln!(
                    "Note: No API key found in env or ~/.config/mosh/env. Run `mosh login` or use `--provider ollama`."
                );
            }
            let (url, _managed) = resolve_server(args.server, cwd)?;
            let http = client::DaemonClient::new(&url)?;
            if let Some(prompt) = args.prompt {
                execute_sync_turn(
                    &http,
                    &args.session,
                    &args.provider,
                    &eff_model,
                    &prompt,
                    true,
                    args.auto_approve,
                )
            } else {
                ui::run_tui_loop_with_options(
                    &url,
                    &args.session,
                    &args.provider,
                    &eff_model,
                    args.auto_approve,
                )
            }
        }
        Some(cli::Command::Login { provider, key }) => {
            if daemon::is_local_provider(&provider) {
                println!(
                    "Local provider '{provider}' uses loopback endpoints with no API key required (run e.g. `mosh --provider {provider}`)."
                );
                return Ok(());
            }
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
        Some(cli::Command::Ext { action }) => {
            let (url, _managed) = resolve_server(args.server, cwd)?;
            let http = client::DaemonClient::new(&url)?;
            match action {
                cli::ExtAction::List => {
                    let exts = http.list_extensions()?;
                    if exts.is_empty() {
                        println!("No extensions registered.");
                    } else {
                        for x in exts {
                            let status = if x.active {
                                "ACTIVE"
                            } else if x.approved {
                                "DISABLED"
                            } else {
                                "PENDING"
                            };
                            let caps = if x.capabilities.is_empty() {
                                "pure".to_string()
                            } else {
                                x.capabilities.join(",")
                            };
                            let short_sha: String = x.sha256.chars().take(12).collect();
                            println!(
                                "{} [{} | risk={} | caps={}] {} (sha256={}...)",
                                x.id, status, x.risk_level, caps, x.module_path, short_sha
                            );
                        }
                    }
                }
                cli::ExtAction::Propose { id, path } => {
                    let rec = http.propose_extension(&id, &path, "owner")?;
                    println!(
                        "Proposed {} [risk={} | sha256={}] -> pending admin approval",
                        rec.id, rec.risk_level, rec.sha256
                    );
                }
                cli::ExtAction::Approve { id, reviewer } => {
                    let rec = http.approve_extension(&id, &reviewer)?;
                    println!(
                        "Approved & activated {} [approved_by={} | active={}]",
                        rec.id, rec.approved_by, rec.active
                    );
                }
                cli::ExtAction::Disable { id, reviewer } => {
                    let rec = http.disable_extension(&id, &reviewer)?;
                    println!(
                        "Disabled {} [by={} | active={}]",
                        rec.id, rec.approved_by, rec.active
                    );
                }
            }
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
                    &eff_model,
                );
                let item = http.post_inbox(&session_id, kind, "cli", &prompt)?;
                println!("Enqueued [{kind}] -> id={} seq={}", item.id, item.seq);
                Ok(())
            } else {
                execute_sync_turn(
                    &http,
                    &session_id,
                    &args.provider,
                    &eff_model,
                    &prompt,
                    managed.is_some(),
                    args.auto_approve,
                )
            }
        }
        Some(cli::Command::Speculate {
            session_id,
            branches,
            land_winner,
            prompt,
        }) => {
            let (url, managed) = resolve_server(args.server, cwd)?;
            let http = client::DaemonClient::new(&url)?;
            execute_speculate(
                &http,
                &SpeculateRequest {
                    session_id: &session_id,
                    provider: &args.provider,
                    model: &eff_model,
                    branches,
                    land_winner,
                    prompt_words: &prompt,
                    auto_index: managed.is_some(),
                },
            )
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
            if let Ok(exe) = env::current_exe() {
                cmd.env("MOSH_BIN", exe);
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
            ui::run_tui_loop_with_options(
                &url,
                &session_id,
                &args.provider,
                &eff_model,
                args.auto_approve,
            )
        }
        Some(cli::Command::InternalLspQuery {
            root,
            file,
            method,
            line,
            character,
            command,
        }) => {
            let out = bridge::run_lsp_query(&bridge::LspQueryArgs {
                root: Path::new(&root).to_path_buf(),
                file: Path::new(&file).to_path_buf(),
                method,
                line,
                character,
                command,
                timeout: Duration::from_secs(8),
            })?;
            println!("{out}");
            Ok(())
        }
        Some(cli::Command::InternalMcpStdio {
            method,
            tool,
            args_json,
            cwd: child_cwd,
            env_pairs,
            command,
        }) => {
            let parsed_env: Vec<(String, String)> = env_pairs
                .iter()
                .filter_map(|raw| {
                    raw.split_once('=')
                        .map(|(k, v)| (k.trim().to_string(), v.to_string()))
                })
                .collect();
            let out = bridge::run_mcp_stdio(&bridge::McpStdioArgs {
                method,
                tool,
                args_json,
                cwd: child_cwd.map(|p| Path::new(&p).to_path_buf()),
                env_pairs: parsed_env,
                command,
                timeout: Duration::from_secs(15),
            })?;
            println!("{out}");
            Ok(())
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
    let configured_keys = daemon::configured_provider_env_names();
    let cred_status = if configured_keys.is_empty() {
        "not set (run `mosh login` or use `--provider ollama`)".to_string()
    } else {
        format!("configured ({})", configured_keys.join(", "))
    };
    lines.push(format!("  API credentials : {cred_status}"));
    let ollama_addr = SocketAddr::from(([127, 0, 0, 1], 11434));
    let ollama_up = TcpStream::connect_timeout(&ollama_addr, Duration::from_millis(250)).is_ok();
    lines.push(format!(
        "  Local Ollama    : {}",
        if ollama_up {
            "running (http://127.0.0.1:11434)"
        } else {
            "not listening (optional)"
        }
    ));
    let state_exists = workspace.join(".mosh/state.modb").exists();
    lines.push(format!(
        "  .mosh/state.modb: {}",
        if state_exists {
            "present"
        } else {
            "not initialized yet"
        }
    ));
    let policy_exists = workspace.join(".mosh/policy.json").exists();
    lines.push(format!(
        "  .mosh/policy    : {}",
        if policy_exists {
            "present (.mosh/policy.json)"
        } else {
            "none (default workspace approvals)"
        }
    ));
    lines.join("\n")
}
