//! Ratatui chat workbench renderer and non-blocking interactive event loop.
use std::io;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, SyncSender};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crossterm::event::{self, Event, KeyCode, KeyModifiers};
use crossterm::execute;
use crossterm::terminal::{
    EnterAlternateScreen, LeaveAlternateScreen, disable_raw_mode, enable_raw_mode,
};
use ratatui::backend::CrosstermBackend;
use ratatui::layout::{Constraint, Direction, Layout};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span, Text};
use ratatui::widgets::{Block, Borders, List, ListItem, Paragraph, Wrap};
use ratatui::{Frame, Terminal};

use crate::MoshError;
use crate::app::{ActivePanel, AppState};
use crate::client::{DaemonClient, IndexReply, RunTurnReply, StreamMessage};

#[derive(Debug)]
enum UiEvent {
    Sse(StreamMessage),
    Indexed(Result<IndexReply, String>),
    TurnFinished(Result<RunTurnReply, String>),
}

/// Builds color-coded wrapped chat lines from persisted conversation history and live status.
#[must_use]
pub fn build_chat_lines(app: &AppState) -> Vec<Line<'static>> {
    let mut lines: Vec<Line<'static>> = Vec::new();
    if app.messages.is_empty() && app.pending_user_prompt.is_none() {
        lines.push(Line::from(Span::styled(
            "Ask Mosh anything about this repository below (e.g. \"summarize the architecture\").",
            Style::default().fg(Color::DarkGray),
        )));
        lines.push(Line::from(Span::styled(
            "Commands: /steer <note> | /index | /refresh | /web | /clear | /quit",
            Style::default().fg(Color::DarkGray),
        )));
        return lines;
    }

    for rec in &app.messages {
        let m = &rec.msg;
        match m.role.as_str() {
            "user" => {
                push_prefixed_block(
                    &mut lines,
                    "You> ",
                    &m.text,
                    Style::default()
                        .fg(Color::Green)
                        .add_modifier(Modifier::BOLD),
                    Style::default().fg(Color::White),
                );
                lines.push(Line::default());
            }
            "assistant" => {
                if !m.text.trim().is_empty() {
                    push_prefixed_block(
                        &mut lines,
                        "Mosh> ",
                        &m.text,
                        Style::default()
                            .fg(Color::Cyan)
                            .add_modifier(Modifier::BOLD),
                        Style::default().fg(Color::Gray),
                    );
                }
                for tc in &m.tool_calls {
                    lines.push(Line::from(vec![
                        Span::styled(
                            format!("  [tool: {}] ", tc.name),
                            Style::default().fg(Color::Yellow),
                        ),
                        Span::styled(
                            truncate_line(&tc.arguments_json, 120),
                            Style::default().fg(Color::DarkGray),
                        ),
                    ]));
                }
                if m.tool_calls.is_empty() {
                    lines.push(Line::default());
                }
            }
            "tool" => {
                if let Some(ref tr) = m.tool_result {
                    let preview = first_lines_preview(&tr.output, 4, 140);
                    let badge_style = if tr.is_error {
                        Style::default().fg(Color::Red)
                    } else {
                        Style::default().fg(Color::DarkGray)
                    };
                    lines.push(Line::from(Span::styled(
                        format!("  <- {}: {preview}", tr.name),
                        badge_style,
                    )));
                }
            }
            _ => {}
        }
    }

    if let Some(ref pending) = app.pending_user_prompt {
        push_prefixed_block(
            &mut lines,
            "You> ",
            pending,
            Style::default()
                .fg(Color::Green)
                .add_modifier(Modifier::BOLD),
            Style::default().fg(Color::White),
        );
    }
    if app.busy {
        lines.push(Line::from(Span::styled(
            "Mosh is thinking and running tools...",
            Style::default()
                .fg(Color::Yellow)
                .add_modifier(Modifier::ITALIC),
        )));
    }
    lines
}

fn push_prefixed_block(
    lines: &mut Vec<Line<'static>>,
    prefix: &str,
    body: &str,
    prefix_style: Style,
    body_style: Style,
) {
    let mut first = true;
    for part in body.lines() {
        if first {
            lines.push(Line::from(vec![
                Span::styled(prefix.to_string(), prefix_style),
                Span::styled(part.to_string(), body_style),
            ]));
            first = false;
        } else {
            lines.push(Line::from(Span::styled(part.to_string(), body_style)));
        }
    }
    if first {
        lines.push(Line::from(Span::styled(prefix.to_string(), prefix_style)));
    }
}

fn truncate_line(s: &str, max_chars: usize) -> String {
    let clean = s.replace('\n', " ");
    let mut chars = clean.chars();
    let head: String = chars.by_ref().take(max_chars).collect();
    if chars.next().is_some() {
        format!("{head}...")
    } else {
        head
    }
}

fn first_lines_preview(s: &str, max_lines: usize, max_chars: usize) -> String {
    let joined: Vec<&str> = s.lines().take(max_lines).collect();
    truncate_line(&joined.join(" | "), max_chars)
}

/// Renders Mosh's workbench layout (`Telemetry`, `Chat`, `Recon PEEK`, `Worlds`, `Prompt`).
pub fn render_ui(frame: &mut Frame<'_>, app: &AppState) {
    let outer = Layout::default()
        .direction(Direction::Vertical)
        .constraints([
            Constraint::Length(3),
            Constraint::Min(8),
            Constraint::Length(3),
        ])
        .split(frame.area());

    // Telemetry header bar
    let taint_badge = if app.tainted { "TAINTED" } else { "CLEAN" };
    let header_style = if app.tainted {
        Style::default()
            .fg(Color::Yellow)
            .add_modifier(Modifier::BOLD)
    } else {
        Style::default()
            .fg(Color::Cyan)
            .add_modifier(Modifier::BOLD)
    };
    let sse_badge = if app.sse_connected { "LIVE" } else { "SYNC" };
    let run_badge = if app.busy { "THINKING" } else { "READY" };
    let telemetry = Paragraph::new(format!(
        " {} | sess={} | ${} | in:{} out:{} cr:{} | {} | {} | {} ",
        app.model_id,
        app.session_id,
        app.spent_usd,
        app.input_tokens,
        app.output_tokens,
        app.cache_read_tokens,
        run_badge,
        sse_badge,
        taint_badge
    ))
    .style(header_style)
    .block(Block::default().borders(Borders::ALL).title("Mosh"));
    frame.render_widget(telemetry, outer[0]);

    // Middle split: Chat left (62%) vs Recon + Worlds right (38%)
    let mid = Layout::default()
        .direction(Direction::Horizontal)
        .constraints([Constraint::Percentage(62), Constraint::Percentage(38)])
        .split(outer[1]);

    let right = Layout::default()
        .direction(Direction::Vertical)
        .constraints([Constraint::Percentage(65), Constraint::Percentage(35)])
        .split(mid[1]);

    // Panel 1: Wrapped Chat Conversation with auto-scroll to latest
    let chat_area = mid[0];
    let chat_lines = build_chat_lines(app);
    let inner_width = usize::from(chat_area.width.saturating_sub(2));
    let inner_height = usize::from(chat_area.height.saturating_sub(2));
    let total_visual_lines: usize = chat_lines
        .iter()
        .map(|l| {
            let w = l.width();
            if inner_width == 0 {
                1
            } else {
                w.div_ceil(inner_width).max(1)
            }
        })
        .sum();
    let max_scroll = total_visual_lines.saturating_sub(inner_height);
    let scroll_y = max_scroll.saturating_sub(usize::from(app.scroll_from_bottom));
    let scroll_u16 = u16::try_from(scroll_y).unwrap_or(u16::MAX);

    let chat_border = border_style(app.focus == ActivePanel::Chat);
    let chat = Paragraph::new(Text::from(chat_lines))
        .wrap(Wrap { trim: false })
        .scroll((scroll_u16, 0))
        .block(
            Block::default()
                .borders(Borders::ALL)
                .border_style(chat_border)
                .title(format!("1. Chat ({} msgs)", app.messages.len())),
        );
    frame.render_widget(chat, chat_area);

    // Panel 2: Recon Orient Map
    let o_border = border_style(app.focus == ActivePanel::Orient);
    let orient = Paragraph::new(app.orient_peek.as_str())
        .wrap(Wrap { trim: false })
        .block(
            Block::default()
                .borders(Borders::ALL)
                .border_style(o_border)
                .title("2. Recon Orient Map"),
        );
    frame.render_widget(orient, right[0]);

    // Panel 3: Speculative Worlds & Events summary
    let w_border = border_style(app.focus == ActivePanel::Worlds);
    let w_items: Vec<ListItem<'_>> = if !app.worlds.is_empty() {
        app.worlds
            .iter()
            .map(|w| ListItem::new(Line::from(format!("{} [{}]", w.world_id, w.status))))
            .collect()
    } else if !app.events.is_empty() {
        app.events
            .iter()
            .rev()
            .take(5)
            .map(|e| {
                ListItem::new(Line::from(format!(
                    "#{} [{}] {}",
                    e.seq,
                    e.kind,
                    truncate_line(&e.summary, 42)
                )))
            })
            .collect()
    } else {
        vec![ListItem::new(Line::from("No open worlds or events yet."))]
    };
    let worlds = List::new(w_items).block(
        Block::default()
            .borders(Borders::ALL)
            .border_style(w_border)
            .title("3. Worlds & Activity"),
    );
    frame.render_widget(worlds, right[1]);

    // Panel 5: Prompt input bar
    let i_border = border_style(app.focus == ActivePanel::Input);
    let input_box = Paragraph::new(format!("> {}", app.input_buf)).block(
        Block::default()
            .borders(Borders::ALL)
            .border_style(i_border)
            .title(app.status_line.as_str()),
    );
    frame.render_widget(input_box, outer[2]);
}

fn border_style(focused: bool) -> Style {
    if focused {
        Style::default()
            .fg(Color::Green)
            .add_modifier(Modifier::BOLD)
    } else {
        Style::default()
    }
}

/// Launches the interactive Mosh chat TUI connected to `base_url`.
pub fn run_tui_loop(
    base_url: &str,
    session_id: &str,
    provider: &str,
    model: &str,
) -> Result<(), MoshError> {
    let client = DaemonClient::new(base_url)?;
    let _ = client.ensure_session_with_model(session_id, session_id, provider, model);
    let mut app = AppState::new(session_id);
    app.daemon_url = base_url.to_string();
    app.model_id = model.to_string();
    refresh_snapshot(&client, &mut app);

    let initial_last_id = app.events.last().map(|e| e.seq.to_string());
    let (ui_tx, ui_rx) = mpsc::sync_channel::<UiEvent>(256);

    // Background SSE thread forwarding into UiEvent channel
    let (sse_tx, sse_rx) = mpsc::sync_channel::<StreamMessage>(256);
    let stop = Arc::new(AtomicBool::new(false));
    let stop_sse = Arc::clone(&stop);
    let sse_client = client.clone();
    let sess_owned = session_id.to_string();
    let sse_handle = thread::Builder::new()
        .name("mosh-sse".to_string())
        .spawn(move || {
            sse_client.stream_sse_loop(&sess_owned, initial_last_id, &stop_sse, &sse_tx);
        })
        .map_err(MoshError::Io)?;

    let ui_tx_sse = ui_tx.clone();
    let stop_fwd = Arc::clone(&stop);
    let fwd_handle = thread::Builder::new()
        .name("mosh-sse-fwd".to_string())
        .spawn(move || {
            while !stop_fwd.load(Ordering::Relaxed) {
                match sse_rx.recv_timeout(Duration::from_millis(150)) {
                    Ok(msg) => {
                        let _ = ui_tx_sse.try_send(UiEvent::Sse(msg));
                    }
                    Err(mpsc::RecvTimeoutError::Timeout) => {}
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                }
            }
        })
        .map_err(MoshError::Io)?;

    // Auto-index workspace asynchronously on startup so PEEK map populates cleanly
    spawn_index_job(client.clone(), ui_tx.clone());

    enable_raw_mode()?;
    let mut stdout = io::stdout();
    execute!(stdout, EnterAlternateScreen)?;
    let backend = CrosstermBackend::new(stdout);
    let mut terminal = Terminal::new(backend)?;

    let res = run_event_loop(
        &mut terminal,
        &client,
        &mut app,
        &ui_rx,
        &ui_tx,
        provider,
        model,
    );

    stop.store(true, Ordering::Relaxed);
    let _ = sse_handle.join();
    let _ = fwd_handle.join();

    let _ = disable_raw_mode();
    let _ = execute!(terminal.backend_mut(), LeaveAlternateScreen);
    let _ = terminal.show_cursor();
    res
}

fn spawn_index_job(client: DaemonClient, ui_tx: SyncSender<UiEvent>) {
    let _ = thread::Builder::new()
        .name("mosh-index".to_string())
        .spawn(move || {
            let res = client.trigger_index(500).map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::Indexed(res));
        });
}

fn spawn_turn_job(
    client: DaemonClient,
    session_id: String,
    prompt: String,
    ui_tx: SyncSender<UiEvent>,
) {
    let _ = thread::Builder::new()
        .name("mosh-turn".to_string())
        .spawn(move || {
            let res = client
                .run_turn(&session_id, "queue", "tui", &prompt)
                .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::TurnFinished(res));
        });
}

fn refresh_snapshot(client: &DaemonClient, app: &mut AppState) {
    if let Ok(peek) = client.orient() {
        app.orient_peek = peek;
    }
    if let Ok(worlds) = client.list_worlds() {
        app.worlds = worlds;
    }
    if let Ok(Some(sess)) = client.get_session(&app.session_id) {
        app.apply_session(&sess);
    }
    if let Ok(msgs) = client.list_messages(&app.session_id) {
        app.messages = msgs;
    }
    if let Ok(evs) = client.list_events(&app.session_id) {
        for ev in evs {
            app.push_event(ev);
        }
    }
}

fn run_event_loop(
    terminal: &mut Terminal<CrosstermBackend<io::Stdout>>,
    client: &DaemonClient,
    app: &mut AppState,
    ui_rx: &Receiver<UiEvent>,
    ui_tx: &SyncSender<UiEvent>,
    provider: &str,
    model: &str,
) -> Result<(), MoshError> {
    loop {
        while let Ok(ev) = ui_rx.try_recv() {
            match ev {
                UiEvent::Indexed(Ok(reply)) => {
                    app.orient_peek = reply.peek;
                    app.status_line = format!(
                        "Indexed {} files ({} updated, {} syms) | Enter=send /quit=exit",
                        reply.report.files_scanned,
                        reply.report.files_updated,
                        reply.report.symbols_indexed
                    );
                }
                UiEvent::Indexed(Err(err)) => {
                    app.status_line = format!("Index skipped: {err}");
                }
                UiEvent::TurnFinished(Ok(reply)) => {
                    app.busy = false;
                    app.pending_user_prompt = None;
                    app.scroll_from_bottom = 0;
                    if let Some(ref s) = reply.session {
                        app.apply_session(s);
                    }
                    refresh_snapshot(client, app);
                    app.status_line = match reply.error {
                        Some(err) => format!("Stopped ({}): {err}", reply.outcome),
                        None => "Done | Enter=follow up | Up/Down=scroll | /quit=exit".to_string(),
                    };
                }
                UiEvent::TurnFinished(Err(err)) => {
                    app.busy = false;
                    app.pending_user_prompt = None;
                    refresh_snapshot(client, app);
                    app.status_line = format!("Turn failed: {err}");
                }
                UiEvent::Sse(msg) => match msg {
                    StreamMessage::Connected(c) => app.sse_connected = c,
                    StreamMessage::Status(s) => app.status_line = s,
                    StreamMessage::Frame(f) => {
                        let ev_name = f.event.as_deref();
                        if ev_name == Some("mosh.recon.indexed") {
                            if let Ok(peek) = client.orient() {
                                app.orient_peek = peek;
                            }
                        } else if matches!(
                            ev_name,
                            Some("mosh.world.landed") | Some("mosh.world.dropped")
                        ) && let Ok(worlds) = client.list_worlds()
                        {
                            app.worlds = worlds;
                        }
                        app.apply_sse_frame(&f);
                    }
                },
            }
        }

        terminal.draw(|f| render_ui(f, app))?;
        if event::poll(Duration::from_millis(150))?
            && let Event::Key(key) = event::read()?
        {
            if key.modifiers.contains(KeyModifiers::CONTROL) && key.code == KeyCode::Char('c') {
                break;
            }
            match key.code {
                KeyCode::Esc => break,
                KeyCode::Char('q') if app.focus != ActivePanel::Input => break,
                KeyCode::Char('r') if app.focus != ActivePanel::Input => {
                    refresh_snapshot(client, app);
                    app.status_line = "Refreshed snapshot".to_string();
                }
                KeyCode::Char('i') if app.focus != ActivePanel::Input => {
                    app.status_line = "Indexing workspace...".to_string();
                    spawn_index_job(client.clone(), ui_tx.clone());
                }
                KeyCode::Up => {
                    app.scroll_from_bottom = app.scroll_from_bottom.saturating_add(2);
                }
                KeyCode::Down => {
                    app.scroll_from_bottom = app.scroll_from_bottom.saturating_sub(2);
                }
                KeyCode::PageUp => {
                    app.scroll_from_bottom = app.scroll_from_bottom.saturating_add(10);
                }
                KeyCode::PageDown => {
                    app.scroll_from_bottom = app.scroll_from_bottom.saturating_sub(10);
                }
                KeyCode::Tab => app.cycle_focus(),
                KeyCode::Backspace => {
                    let _ = app.input_buf.pop();
                }
                KeyCode::Enter => {
                    let raw = app.input_buf.trim().to_string();
                    app.input_buf.clear();
                    if raw == "/quit" || raw == "/exit" {
                        break;
                    } else if raw == "/web" {
                        app.status_line = format!("Open in browser: {}/app", app.daemon_url);
                    } else if raw == "/index" {
                        app.status_line = "Indexing workspace...".to_string();
                        spawn_index_job(client.clone(), ui_tx.clone());
                    } else if raw == "/refresh" {
                        refresh_snapshot(client, app);
                        app.status_line = "Refreshed snapshot".to_string();
                    } else if raw == "/clear" {
                        let ts = SystemTime::now()
                            .duration_since(UNIX_EPOCH)
                            .map(|d| d.as_secs())
                            .unwrap_or(1);
                        let next_id = format!("chat_{ts}");
                        let _ =
                            client.ensure_session_with_model(&next_id, &next_id, provider, model);
                        app.session_id = next_id.clone();
                        app.messages.clear();
                        app.events.clear();
                        app.pending_user_prompt = None;
                        app.busy = false;
                        app.scroll_from_bottom = 0;
                        app.status_line = format!("Started new session: {next_id}");
                    } else if let Some(rest) = raw.strip_prefix("/steer ") {
                        match client.post_inbox(&app.session_id, "steer", "tui", rest) {
                            Ok(item) => {
                                app.status_line = format!("Queued urgent steer #{}", item.seq);
                            }
                            Err(e) => {
                                app.status_line = format!("Steer failed: {e}");
                            }
                        }
                    } else if !raw.is_empty() {
                        if app.busy {
                            app.status_line =
                                "Turn already running — wait or type `/steer <note>`".to_string();
                            app.input_buf = raw;
                        } else {
                            app.busy = true;
                            app.pending_user_prompt = Some(raw.clone());
                            app.scroll_from_bottom = 0;
                            app.status_line = "Running agent turn...".to_string();
                            spawn_turn_job(
                                client.clone(),
                                app.session_id.clone(),
                                raw,
                                ui_tx.clone(),
                            );
                        }
                    }
                }
                KeyCode::Char(c) => app.input_buf.push(c),
                _ => {}
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use ratatui::Terminal;
    use ratatui::backend::TestBackend;

    use crate::client::{SessionMessageDto, TurnEventDto, TurnMessageDto};

    use super::*;

    #[test]
    fn renders_all_workbench_panels_and_chat_bubbles_cleanly() {
        let mut app = AppState::new("demo");
        app.messages.push(SessionMessageDto {
            session_id: "demo".into(),
            seq: 1,
            msg: TurnMessageDto {
                role: "user".into(),
                text: "Explain math.mo".into(),
                tool_calls: Vec::new(),
                tool_result: None,
                tainted: false,
            },
        });
        app.messages.push(SessionMessageDto {
            session_id: "demo".into(),
            seq: 2,
            msg: TurnMessageDto {
                role: "assistant".into(),
                text: "It doubles integers cleanly.".into(),
                tool_calls: Vec::new(),
                tool_result: None,
                tainted: false,
            },
        });
        app.events.push(TurnEventDto {
            session_id: "demo".into(),
            seq: 1,
            kind: "edit".into(),
            summary: "src/lib.rs".into(),
            tainted: false,
        });
        let backend = TestBackend::new(110, 32);
        let mut terminal = Terminal::new(backend).unwrap();
        terminal.draw(|f| render_ui(f, &app)).unwrap();
        let buffer_str: String = terminal
            .backend()
            .buffer()
            .content()
            .iter()
            .map(|c| c.symbol())
            .collect();
        assert!(buffer_str.contains("Mosh"));
        assert!(buffer_str.contains("1. Chat"));
        assert!(buffer_str.contains("Explain math.mo"));
        assert!(buffer_str.contains("It doubles integers"));
        assert!(buffer_str.contains("2. Recon Orient Map"));
        assert!(buffer_str.contains("3. Worlds & Activity"));
    }
}
