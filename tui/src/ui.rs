//! Ratatui chat workbench renderer and non-blocking interactive event loop.
use std::io;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, SyncSender};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crossterm::event::{self, Event, KeyCode, KeyModifiers};
use crossterm::execute;
use crossterm::terminal::{
    EnterAlternateScreen, LeaveAlternateScreen, disable_raw_mode, enable_raw_mode,
};
use ratatui::backend::CrosstermBackend;
use ratatui::layout::{Constraint, Direction, Layout, Rect};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span, Text};
use ratatui::widgets::{Block, Borders, Clear, List, ListItem, Paragraph, Wrap};
use ratatui::{Frame, Terminal};

use crate::MoshError;
use crate::app::{ActivePanel, AppState, SessionsPickerState};
use crate::client::{DaemonClient, IndexReply, RunTurnReply, SessionSummary, StreamMessage};

#[derive(Debug)]
struct SessionBind {
    active: Arc<Mutex<String>>,
    generation: Arc<AtomicU64>,
}

#[derive(Debug)]
enum UiEvent {
    Sse(StreamMessage),
    Indexed(Result<IndexReply, String>),
    TurnFinished(Result<RunTurnReply, String>),
    WorldActed(Result<String, String>),
    ModelSwitched(Result<SessionSummary, String>),
    Undone(Result<String, String>),
    SessionsLoaded(Result<Vec<SessionSummary>, String>),
}

/// Builds color-coded wrapped chat lines from persisted conversation history and live status.
#[must_use]
pub fn build_chat_lines(app: &AppState) -> Vec<Line<'static>> {
    let mut lines: Vec<Line<'static>> = Vec::new();
    if app.messages.is_empty() && app.pending_user_prompt.is_none() && !app.busy {
        lines.push(Line::from(Span::styled(
            "Ask Mosh anything about this repository below (e.g. \"summarize the architecture\").",
            Style::default().fg(Color::DarkGray),
        )));
        lines.push(Line::from(Span::styled(
            "Commands: /help | /sessions | /model <id> | /undo | /steer <note> | /index | /quit",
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
                    false,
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
                        true,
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
                    let preview = first_lines_preview(&tr.output, 3, 140);
                    let badge_style = if tr.is_error {
                        Style::default().fg(Color::Red)
                    } else {
                        Style::default().fg(Color::DarkGray)
                    };
                    lines.push(Line::from(Span::styled(
                        format!("  <- {}: {preview}", tr.name),
                        badge_style,
                    )));
                    if (tr.name == "edit" || tr.name == "refactor" || tr.output.contains("--- a/"))
                        && tr.output.contains("--- a/")
                    {
                        push_diff_lines(&mut lines, &tr.output, 14);
                    }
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
            false,
        );
    }

    if app.busy {
        for tool in &app.active_tools {
            if tool.done {
                let (mark, style) = if tool.ok {
                    ("✓", Style::default().fg(Color::Green))
                } else {
                    ("✗", Style::default().fg(Color::Red))
                };
                lines.push(Line::from(vec![
                    Span::styled(format!("  {mark} [{}] ", tool.name), style),
                    Span::styled(
                        truncate_line(&tool.summary, 110),
                        Style::default().fg(Color::DarkGray),
                    ),
                ]));
            } else {
                lines.push(Line::from(vec![
                    Span::styled(
                        format!("  ⚙ [{}] ", tool.name),
                        Style::default().fg(Color::Yellow),
                    ),
                    Span::styled(
                        truncate_line(&tool.args_preview, 110),
                        Style::default().fg(Color::DarkGray),
                    ),
                ]));
            }
        }
        if !app.streaming_buf.is_empty() {
            let live_body = format!("{}▌", app.streaming_buf);
            push_prefixed_block(
                &mut lines,
                "Mosh> ",
                &live_body,
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
                Style::default().fg(Color::Gray),
                true,
            );
        } else if app.active_tools.is_empty() {
            lines.push(Line::from(Span::styled(
                "Mosh is thinking and running tools...",
                Style::default()
                    .fg(Color::Yellow)
                    .add_modifier(Modifier::ITALIC),
            )));
        }
    }
    lines
}

fn push_diff_lines(lines: &mut Vec<Line<'static>>, output: &str, max_lines: usize) {
    let mut in_diff = false;
    let mut shown = 0usize;
    for raw in output.lines() {
        if raw.starts_with("--- a/") {
            in_diff = true;
        }
        if !in_diff {
            continue;
        }
        if shown >= max_lines {
            lines.push(Line::from(Span::styled(
                "    ... (diff truncated)",
                Style::default().fg(Color::DarkGray),
            )));
            break;
        }
        let style = diff_or_markdown_style(raw, true, false, Style::default().fg(Color::DarkGray));
        lines.push(Line::from(Span::styled(format!("    {raw}"), style)));
        shown += 1;
    }
}

fn diff_or_markdown_style(raw: &str, in_diff: bool, in_code: bool, default_style: Style) -> Style {
    if raw.starts_with("--- ") || raw.starts_with("+++ ") {
        Style::default()
            .fg(Color::Yellow)
            .add_modifier(Modifier::BOLD)
    } else if raw.starts_with("@@ ") {
        Style::default().fg(Color::Magenta)
    } else if in_diff && raw.starts_with('+') {
        Style::default().fg(Color::Green)
    } else if in_diff && raw.starts_with('-') {
        Style::default().fg(Color::Red)
    } else if in_code {
        Style::default().fg(Color::LightCyan)
    } else if raw.starts_with("# ") || raw.starts_with("## ") || raw.starts_with("### ") {
        Style::default()
            .fg(Color::Cyan)
            .add_modifier(Modifier::BOLD)
    } else {
        default_style
    }
}

fn push_prefixed_block(
    lines: &mut Vec<Line<'static>>,
    prefix: &str,
    body: &str,
    prefix_style: Style,
    body_style: Style,
    rich_markdown: bool,
) {
    let mut first = true;
    let mut in_code = false;
    let mut in_diff = false;
    for part in body.lines() {
        let trimmed = part.trim_start();
        if rich_markdown && trimmed.starts_with("```") {
            let lang = trimmed.trim_start_matches('`').trim();
            in_code = !in_code;
            in_diff = in_code && lang == "diff";
            let fence_span = Span::styled(part.to_string(), Style::default().fg(Color::DarkGray));
            if first {
                lines.push(Line::from(vec![
                    Span::styled(prefix.to_string(), prefix_style),
                    fence_span,
                ]));
                first = false;
            } else {
                lines.push(Line::from(fence_span));
            }
            continue;
        }
        if trimmed.starts_with("--- a/") || trimmed.starts_with("+++ b/") {
            in_diff = true;
        }
        let line_style = if rich_markdown {
            diff_or_markdown_style(part, in_diff, in_code, body_style)
        } else {
            body_style
        };
        if first {
            lines.push(Line::from(vec![
                Span::styled(prefix.to_string(), prefix_style),
                Span::styled(part.to_string(), line_style),
            ]));
            first = false;
        } else if in_code {
            lines.push(Line::from(vec![
                Span::styled("  │ ", Style::default().fg(Color::DarkGray)),
                Span::styled(part.to_string(), line_style),
            ]));
        } else {
            lines.push(Line::from(Span::styled(part.to_string(), line_style)));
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
    let input_line_count = app.input_buf.split('\n').count().max(1);
    let input_height = u16::try_from((input_line_count + 2).clamp(3, 7)).unwrap_or(3);

    let outer = Layout::default()
        .direction(Direction::Vertical)
        .constraints([
            Constraint::Length(3),
            Constraint::Min(6),
            Constraint::Length(input_height),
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
    let selected_world = app.selected_world.min(app.worlds.len().saturating_sub(1));
    let w_items: Vec<ListItem<'_>> = if !app.worlds.is_empty() {
        app.worlds
            .iter()
            .enumerate()
            .map(|(idx, w)| {
                let is_sel = app.focus == ActivePanel::Worlds && idx == selected_world;
                let prefix = if is_sel { "> " } else { "  " };
                let style = if is_sel {
                    Style::default()
                        .fg(Color::Green)
                        .add_modifier(Modifier::BOLD)
                } else {
                    Style::default()
                };
                ListItem::new(Line::from(Span::styled(
                    format!("{prefix}{} [{}]", w.world_id, w.status),
                    style,
                )))
            })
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
    let worlds_title = if app.worlds.is_empty() {
        "3. Worlds & Activity"
    } else {
        "3. Worlds (l=Land d=Drop)"
    };
    let worlds = List::new(w_items).block(
        Block::default()
            .borders(Borders::ALL)
            .border_style(w_border)
            .title(worlds_title),
    );
    frame.render_widget(worlds, right[1]);

    // Panel 5: Multi-line cursor-aware prompt input bar
    let i_border = border_style(app.focus == ActivePanel::Input);
    let rendered_input: Vec<Line<'_>> = app
        .input_buf
        .split('\n')
        .enumerate()
        .map(|(idx, line)| {
            let pfx = if idx == 0 { "> " } else { "  " };
            Line::from(format!("{pfx}{line}"))
        })
        .collect();
    let (crow, ccol) = app.cursor_row_col();
    let visible_rows = usize::from(outer[2].height.saturating_sub(2)).max(1);
    let input_scroll = crow.saturating_sub(visible_rows.saturating_sub(1));
    let input_scroll_u16 = u16::try_from(input_scroll).unwrap_or(u16::MAX);
    let input_box = Paragraph::new(Text::from(rendered_input))
        .scroll((input_scroll_u16, 0))
        .block(
            Block::default()
                .borders(Borders::ALL)
                .border_style(i_border)
                .title(app.status_line.as_str()),
        );
    frame.render_widget(input_box, outer[2]);

    if let Some(ref picker) = app.sessions_modal {
        render_sessions_modal(frame, picker);
    } else if app.focus == ActivePanel::Input {
        let rel_row = crow.saturating_sub(input_scroll);
        let max_cx = outer[2].x + outer[2].width.saturating_sub(2);
        let max_cy = outer[2].y + outer[2].height.saturating_sub(2);
        let cx = (outer[2].x + 3 + u16::try_from(ccol).unwrap_or(0)).min(max_cx);
        let cy = (outer[2].y + 1 + u16::try_from(rel_row).unwrap_or(0)).min(max_cy);
        frame.set_cursor_position((cx, cy));
    }
}

fn render_sessions_modal(frame: &mut Frame<'_>, picker: &SessionsPickerState) {
    let area = frame.area();
    let w = area.width.saturating_sub(12).clamp(40, 86);
    let h = u16::try_from(picker.items.len().saturating_add(4))
        .unwrap_or(14)
        .clamp(7, area.height.saturating_sub(4).max(7));
    let x = area.x + area.width.saturating_sub(w) / 2;
    let y = area.y + area.height.saturating_sub(h) / 2;
    let rect = Rect::new(x, y, w, h);

    frame.render_widget(Clear, rect);
    let items: Vec<ListItem<'_>> = if picker.items.is_empty() {
        vec![ListItem::new(Line::from("No sessions available."))]
    } else {
        picker
            .items
            .iter()
            .enumerate()
            .map(|(idx, s)| {
                let sel = idx == picker.selected;
                let prefix = if sel { "> " } else { "  " };
                let mid = s.model_id().unwrap_or("default");
                let text = format!(
                    "{prefix}{} | {} | turns={} | ${}",
                    s.id, mid, s.turn_count, s.total_cost_usd
                );
                let style = if sel {
                    Style::default()
                        .fg(Color::Cyan)
                        .add_modifier(Modifier::BOLD)
                } else {
                    Style::default()
                };
                ListItem::new(Line::from(Span::styled(text, style)))
            })
            .collect()
    };
    let modal = List::new(items).block(
        Block::default()
            .borders(Borders::ALL)
            .border_style(Style::default().fg(Color::Cyan))
            .title("Sessions (Up/Down=select, Enter=switch, Esc=close)"),
    );
    frame.render_widget(modal, rect);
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
    app.provider_id = provider.to_string();
    app.model_id = model.to_string();
    refresh_snapshot(&client, &mut app);

    let initial_last_id = app.events.last().map(|e| e.seq.to_string());
    let (ui_tx, ui_rx) = mpsc::sync_channel::<UiEvent>(256);

    let active_session = Arc::new(Mutex::new(session_id.to_string()));
    let session_gen = Arc::new(AtomicU64::new(1));
    let bind = SessionBind {
        active: Arc::clone(&active_session),
        generation: Arc::clone(&session_gen),
    };

    // Background SSE thread supporting dynamic session rebinding (/clear, /sessions)
    let (sse_tx, sse_rx) = mpsc::sync_channel::<StreamMessage>(256);
    let stop = Arc::new(AtomicBool::new(false));
    let stop_sse = Arc::clone(&stop);
    let sse_client = client.clone();
    let sse_sess = Arc::clone(&active_session);
    let sse_gen = Arc::clone(&session_gen);
    let sse_handle = thread::Builder::new()
        .name("mosh-sse".to_string())
        .spawn(move || {
            sse_client.stream_sse_loop_dynamic(
                &sse_sess,
                &sse_gen,
                initial_last_id,
                &stop_sse,
                &sse_tx,
            );
        })
        .map_err(MoshError::Io)?;

    let ui_tx_sse = ui_tx.clone();
    let stop_fwd = Arc::clone(&stop);
    let fwd_handle = thread::Builder::new()
        .name("mosh-sse-fwd".to_string())
        .spawn(move || {
            while !stop_fwd.load(Ordering::Relaxed) {
                match sse_rx.recv_timeout(Duration::from_millis(100)) {
                    Ok(msg) => {
                        let _ = ui_tx_sse.try_send(UiEvent::Sse(msg));
                    }
                    Err(mpsc::RecvTimeoutError::Timeout) => {}
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                }
            }
        })
        .map_err(MoshError::Io)?;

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
        &bind,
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

fn spawn_world_action(
    client: DaemonClient,
    world_id: String,
    land: bool,
    ui_tx: SyncSender<UiEvent>,
) {
    let _ = thread::Builder::new()
        .name("mosh-world".to_string())
        .spawn(move || {
            let res = if land {
                client
                    .land_world(&world_id, "tui land")
                    .map(|()| format!("Landed world {world_id}"))
            } else {
                client
                    .drop_world(&world_id)
                    .map(|()| format!("Dropped world {world_id}"))
            }
            .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::WorldActed(res));
        });
}

fn spawn_model_switch(
    client: DaemonClient,
    session_id: String,
    provider: Option<String>,
    model_id: String,
    ui_tx: SyncSender<UiEvent>,
) {
    let _ = thread::Builder::new()
        .name("mosh-model".to_string())
        .spawn(move || {
            let res = client
                .update_session_model(&session_id, provider.as_deref(), &model_id)
                .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::ModelSwitched(res));
        });
}

fn spawn_undo(
    client: DaemonClient,
    session_id: String,
    checkpoint_id: Option<String>,
    ui_tx: SyncSender<UiEvent>,
) {
    let _ = thread::Builder::new()
        .name("mosh-undo".to_string())
        .spawn(move || {
            let res = client
                .undo_session(&session_id, checkpoint_id.as_deref(), false)
                .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::Undone(res));
        });
}

fn spawn_load_sessions(client: DaemonClient, ui_tx: SyncSender<UiEvent>) {
    let _ = thread::Builder::new()
        .name("mosh-sessions".to_string())
        .spawn(move || {
            let res = client.list_sessions().map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::SessionsLoaded(res));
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

fn switch_session(client: &DaemonClient, app: &mut AppState, bind: &SessionBind, next_id: String) {
    if let Ok(mut guard) = bind.active.lock() {
        guard.clone_from(&next_id);
    }
    bind.generation.fetch_add(1, Ordering::Relaxed);
    app.session_id = next_id;
    app.messages.clear();
    app.events.clear();
    app.streaming_buf.clear();
    app.active_tools.clear();
    app.pending_user_prompt = None;
    app.busy = false;
    app.tainted = false;
    app.scroll_from_bottom = 0;
    refresh_snapshot(client, app);
}

fn parse_model_arg(arg: &str) -> (Option<String>, String) {
    let trimmed = arg.trim();
    if let Some((prov, mid)) = trimmed.split_once('/')
        && !prov.trim().is_empty()
        && !mid.trim().is_empty()
    {
        return (Some(prov.trim().to_string()), mid.trim().to_string());
    }
    (None, trimmed.to_string())
}

#[expect(
    clippy::too_many_arguments,
    reason = "keeps explicit TUI state & SSE rebind channel args"
)]
fn run_event_loop(
    terminal: &mut Terminal<CrosstermBackend<io::Stdout>>,
    client: &DaemonClient,
    app: &mut AppState,
    ui_rx: &Receiver<UiEvent>,
    ui_tx: &SyncSender<UiEvent>,
    bind: &SessionBind,
    provider: &str,
    model: &str,
) -> Result<(), MoshError> {
    loop {
        while let Ok(ev) = ui_rx.try_recv() {
            match ev {
                UiEvent::Indexed(Ok(reply)) => {
                    app.orient_peek = reply.peek;
                    app.status_line = format!(
                        "Indexed {} files ({} updated, {} syms) | Enter=send /help=cmds",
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
                    app.streaming_buf.clear();
                    app.active_tools.clear();
                    app.scroll_from_bottom = 0;
                    if let Some(ref s) = reply.session {
                        app.apply_session(s);
                    }
                    refresh_snapshot(client, app);
                    app.status_line = match reply.error {
                        Some(err) => format!("Stopped ({}): {err}", reply.outcome),
                        None => "Done | /help /sessions /model /undo /steer /quit".to_string(),
                    };
                }
                UiEvent::TurnFinished(Err(err)) => {
                    app.busy = false;
                    app.pending_user_prompt = None;
                    app.streaming_buf.clear();
                    app.active_tools.clear();
                    refresh_snapshot(client, app);
                    app.status_line = format!("Turn failed: {err}");
                }
                UiEvent::WorldActed(Ok(msg)) => {
                    if let Ok(worlds) = client.list_worlds() {
                        app.worlds = worlds;
                    }
                    app.status_line = msg;
                }
                UiEvent::WorldActed(Err(err)) => {
                    app.status_line = format!("World action failed: {err}");
                }
                UiEvent::ModelSwitched(Ok(sess)) => {
                    app.apply_session(&sess);
                    app.status_line = format!("Model -> {} ({})", app.model_id, app.provider_id);
                }
                UiEvent::ModelSwitched(Err(err)) => {
                    app.status_line = format!("Model switch failed: {err}");
                }
                UiEvent::Undone(Ok(msg)) => {
                    refresh_snapshot(client, app);
                    app.status_line = msg;
                }
                UiEvent::Undone(Err(err)) => {
                    app.status_line = format!("Undo failed: {err}");
                }
                UiEvent::SessionsLoaded(Ok(items)) => {
                    let selected = items
                        .iter()
                        .position(|s| s.id == app.session_id)
                        .unwrap_or(0);
                    app.sessions_modal = Some(SessionsPickerState { items, selected });
                }
                UiEvent::SessionsLoaded(Err(err)) => {
                    app.status_line = format!("Could not load sessions: {err}");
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
        if event::poll(Duration::from_millis(80))?
            && let Event::Key(key) = event::read()?
        {
            if key.modifiers.contains(KeyModifiers::CONTROL) && key.code == KeyCode::Char('c') {
                break;
            }
            if let Some(mut modal) = app.sessions_modal.take() {
                match key.code {
                    KeyCode::Esc | KeyCode::Char('q') => {
                        app.status_line = "Closed session switcher".to_string();
                    }
                    KeyCode::Up => {
                        modal.selected = modal.selected.saturating_sub(1);
                        app.sessions_modal = Some(modal);
                    }
                    KeyCode::Down => {
                        if modal.selected + 1 < modal.items.len() {
                            modal.selected += 1;
                        }
                        app.sessions_modal = Some(modal);
                    }
                    KeyCode::Enter => {
                        if let Some(chosen) = modal.items.get(modal.selected).cloned() {
                            let id = chosen.id.clone();
                            switch_session(client, app, bind, id.clone());
                            app.status_line = format!("Switched to session: {id}");
                        }
                    }
                    _ => {
                        app.sessions_modal = Some(modal);
                    }
                }
                continue;
            }

            let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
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
                KeyCode::Char('l') if app.focus == ActivePanel::Worlds => {
                    if let Some(w) = app.worlds.get(app.selected_world)
                        && w.status == "open"
                    {
                        app.status_line = format!("Landing world {}...", w.world_id);
                        spawn_world_action(client.clone(), w.world_id.clone(), true, ui_tx.clone());
                    }
                }
                KeyCode::Char('d') if app.focus == ActivePanel::Worlds => {
                    if let Some(w) = app.worlds.get(app.selected_world)
                        && w.status == "open"
                    {
                        app.status_line = format!("Dropping world {}...", w.world_id);
                        spawn_world_action(
                            client.clone(),
                            w.world_id.clone(),
                            false,
                            ui_tx.clone(),
                        );
                    }
                }
                KeyCode::PageUp => {
                    app.scroll_from_bottom = app.scroll_from_bottom.saturating_add(10);
                }
                KeyCode::PageDown => {
                    app.scroll_from_bottom = app.scroll_from_bottom.saturating_sub(10);
                }
                KeyCode::Up => match app.focus {
                    ActivePanel::Worlds => {
                        app.selected_world = app.selected_world.saturating_sub(1);
                    }
                    ActivePanel::Input if !app.input_buf.contains('\n') => {
                        app.history_prev();
                    }
                    _ => {
                        app.scroll_from_bottom = app.scroll_from_bottom.saturating_add(2);
                    }
                },
                KeyCode::Down => match app.focus {
                    ActivePanel::Worlds => {
                        if app.selected_world + 1 < app.worlds.len() {
                            app.selected_world += 1;
                        }
                    }
                    ActivePanel::Input if !app.input_buf.contains('\n') => {
                        app.history_next();
                    }
                    _ => {
                        app.scroll_from_bottom = app.scroll_from_bottom.saturating_sub(2);
                    }
                },
                KeyCode::Tab => app.cycle_focus(),
                KeyCode::Left if app.focus == ActivePanel::Input => app.move_left(),
                KeyCode::Right if app.focus == ActivePanel::Input => app.move_right(),
                KeyCode::Home if app.focus == ActivePanel::Input => app.move_home(),
                KeyCode::End if app.focus == ActivePanel::Input => app.move_end(),
                KeyCode::Char('a') if ctrl && app.focus == ActivePanel::Input => app.move_home(),
                KeyCode::Char('e') if ctrl && app.focus == ActivePanel::Input => app.move_end(),
                KeyCode::Char('w') if ctrl && app.focus == ActivePanel::Input => {
                    app.delete_word_left();
                }
                KeyCode::Char('u') if ctrl && app.focus == ActivePanel::Input => {
                    app.clear_to_line_start();
                }
                KeyCode::Delete if app.focus == ActivePanel::Input => app.delete_char(),
                KeyCode::Backspace if app.focus == ActivePanel::Input => app.backspace(),
                KeyCode::Enter => {
                    if (key.modifiers.contains(KeyModifiers::SHIFT)
                        || key.modifiers.contains(KeyModifiers::ALT))
                        && app.focus == ActivePanel::Input
                    {
                        app.insert_newline();
                        continue;
                    }
                    if app.input_buf.ends_with('\\') && app.focus == ActivePanel::Input {
                        app.backspace();
                        app.insert_newline();
                        continue;
                    }
                    let raw = app.take_input();
                    if raw == "/quit" || raw == "/exit" {
                        break;
                    } else if raw == "/help" {
                        app.status_line =
                            "/sessions /model <id> /undo [cp] /steer <note> /index /clear /web /quit"
                                .to_string();
                    } else if raw == "/web" {
                        app.status_line = format!("Open in browser: {}/app", app.daemon_url);
                    } else if raw == "/index" {
                        app.status_line = "Indexing workspace...".to_string();
                        spawn_index_job(client.clone(), ui_tx.clone());
                    } else if raw == "/refresh" {
                        refresh_snapshot(client, app);
                        app.status_line = "Refreshed snapshot".to_string();
                    } else if raw == "/sessions" {
                        app.status_line = "Loading sessions...".to_string();
                        spawn_load_sessions(client.clone(), ui_tx.clone());
                    } else if raw == "/clear" {
                        let ts = SystemTime::now()
                            .duration_since(UNIX_EPOCH)
                            .map(|d| d.as_secs())
                            .unwrap_or(1);
                        let next_id = format!("chat_{ts}");
                        let _ =
                            client.ensure_session_with_model(&next_id, &next_id, provider, model);
                        switch_session(client, app, bind, next_id.clone());
                        app.status_line = format!("Started new session: {next_id}");
                    } else if let Some(rest) = raw.strip_prefix("/model") {
                        let arg = rest.trim();
                        if arg.is_empty() {
                            app.status_line = format!(
                                "Current model: {}/{} (usage: /model <model_id> or /model <provider>/<model_id>)",
                                app.provider_id, app.model_id
                            );
                        } else {
                            let (prov_opt, model_id) = parse_model_arg(arg);
                            app.status_line = format!("Switching model -> {model_id}...");
                            spawn_model_switch(
                                client.clone(),
                                app.session_id.clone(),
                                prov_opt,
                                model_id,
                                ui_tx.clone(),
                            );
                        }
                    } else if let Some(rest) = raw.strip_prefix("/undo") {
                        let cp = rest.trim();
                        let cp_opt = if cp.is_empty() {
                            None
                        } else {
                            Some(cp.to_string())
                        };
                        app.status_line = "Restoring Tier-1 checkpoint...".to_string();
                        spawn_undo(
                            client.clone(),
                            app.session_id.clone(),
                            cp_opt,
                            ui_tx.clone(),
                        );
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
                            app.set_input(&raw);
                        } else {
                            app.push_history(&raw);
                            app.busy = true;
                            app.streaming_buf.clear();
                            app.active_tools.clear();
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
                KeyCode::Char(c) if !ctrl => {
                    app.focus = ActivePanel::Input;
                    app.insert_char(c);
                }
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

    use crate::app::LiveToolStatus;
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

    #[test]
    fn renders_live_streaming_tokens_tool_badges_diff_and_sessions_modal() {
        let mut app = AppState::new("live");
        app.busy = true;
        app.active_tools.push(LiveToolStatus {
            call_id: "c1".into(),
            name: "edit".into(),
            args_preview: "src/a.mo".into(),
            done: true,
            ok: true,
            summary: "--- a/src/a.mo\n+++ b/src/a.mo\n- old\n+ new".into(),
        });
        app.streaming_buf = "Streaming live tokens".into();
        app.insert_char('l');
        app.insert_newline();
        app.insert_char('2');

        let lines = build_chat_lines(&app);
        let joined: Vec<String> = lines
            .iter()
            .map(|l| {
                l.spans
                    .iter()
                    .map(|s| s.content.as_ref())
                    .collect::<String>()
            })
            .collect();
        assert!(joined.iter().any(|l| l.contains("✓ [edit]")));
        assert!(joined.iter().any(|l| l.contains("Streaming live tokens▌")));

        app.sessions_modal = Some(SessionsPickerState {
            items: vec![SessionSummary {
                id: "live".into(),
                title: "live".into(),
                status: "running".into(),
                total_cost_usd: "0.01".into(),
                turn_count: 2,
                total_input_tokens: 100,
                total_output_tokens: 20,
                total_cache_read_tokens: 0,
                total_cache_write_tokens: 0,
                config: serde_json::json!({"root_model": {"model_id": "claude-sonnet-4-5"}}),
            }],
            selected: 0,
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
        assert!(buffer_str.contains("Sessions (Up/Down=select"));
        assert!(buffer_str.contains("claude-sonnet-4-5"));
    }
}
