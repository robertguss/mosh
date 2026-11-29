//! Ratatui chat workbench renderer and non-blocking interactive event loop.
use std::io;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, SyncSender};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crossterm::event::{
    self, DisableBracketedPaste, DisableMouseCapture, EnableBracketedPaste, EnableMouseCapture,
    Event, KeyCode, KeyModifiers, MouseButton, MouseEvent, MouseEventKind,
};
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
use crate::app::{
    ActivePanel, AppState, ApprovalModalState, CompletionState, DiagnosticsModalState,
    DiffModalState, ExtModalState, McpModalState, SessionsPickerState,
};
use crate::client::{
    CompleteReplyDto, CostBreakdownDto, DaemonClient, DelegationDto, ExtensionDto, FoldReply,
    GitStatusDto, IndexReply, LandWorldReply, McpServerDto, RunTurnReply, RunWorldReply,
    SessionMessageDto, SessionSummary, SpeculationDto, StreamMessage, TurnMessageDto,
};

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
    CancelSent(Result<String, String>),
    ApprovalDecided(Result<RunTurnReply, String>),
    DiffLoaded(Result<DiffModalState, String>),
    GitStatusLoaded(Result<GitStatusDto, String>),
    Compacted(Result<FoldReply, String>),
    CostLoaded(Result<CostBreakdownDto, String>),
    CompleteLoaded {
        prefix_start: usize,
        token: String,
        res: Result<CompleteReplyDto, String>,
    },
    McpServersLoaded(Result<Vec<McpServerDto>, String>),
    McpApproved(Result<Vec<McpServerDto>, String>),
    ExtensionsLoaded(Result<Vec<ExtensionDto>, String>),
    ExtensionMutated(Result<Vec<ExtensionDto>, String>),
    SpeculationDone(Result<SpeculationDto, String>),
    WorldWinnerLanded(Result<LandWorldReply, String>),
    DelegationsLoaded(Result<Vec<DelegationDto>, String>),
    DiagnosticsLoaded(Result<DiagnosticsModalState, String>),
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

fn is_code_keyword(lang: &str, tok: &str) -> bool {
    let low_lang = lang.trim().to_ascii_lowercase();
    match low_lang.as_str() {
        "mo" | "mosh" => matches!(
            tok,
            "module"
                | "expose"
                | "use"
                | "fn"
                | "struct"
                | "enum"
                | "var"
                | "let"
                | "if"
                | "else"
                | "case"
                | "end"
                | "for"
                | "in"
                | "while"
                | "return"
                | "try"
                | "assert"
                | "test"
                | "examples"
                | "promise"
                | "true"
                | "false"
                | "and"
                | "or"
                | "not"
                | "is"
                | "break"
                | "continue"
        ),
        "rs" | "rust" => matches!(
            tok,
            "pub"
                | "fn"
                | "struct"
                | "enum"
                | "impl"
                | "trait"
                | "use"
                | "mod"
                | "let"
                | "mut"
                | "if"
                | "else"
                | "match"
                | "for"
                | "in"
                | "while"
                | "loop"
                | "return"
                | "async"
                | "await"
                | "true"
                | "false"
                | "self"
                | "Self"
        ),
        "ts" | "tsx" | "js" | "jsx" | "typescript" | "javascript" => matches!(
            tok,
            "import"
                | "export"
                | "function"
                | "const"
                | "let"
                | "var"
                | "if"
                | "else"
                | "return"
                | "interface"
                | "type"
                | "async"
                | "await"
                | "try"
                | "catch"
                | "true"
                | "false"
                | "null"
        ),
        "py" | "python" => matches!(
            tok,
            "def"
                | "class"
                | "import"
                | "from"
                | "if"
                | "elif"
                | "else"
                | "for"
                | "in"
                | "while"
                | "return"
                | "with"
                | "as"
                | "try"
                | "except"
                | "True"
                | "False"
                | "None"
        ),
        "json" => matches!(tok, "true" | "false" | "null"),
        "sh" | "bash" | "zsh" => matches!(
            tok,
            "if" | "then" | "else" | "fi" | "for" | "do" | "done" | "case" | "esac" | "export"
        ),
        _ => false,
    }
}

fn find_line_comment_start(lang: &str, line: &str) -> Option<usize> {
    let low = lang.trim().to_ascii_lowercase();
    let bytes = line.as_bytes();
    let mut in_dq = false;
    let mut in_sq = false;
    let mut esc = false;
    let mut i = 0usize;
    while i < bytes.len() {
        let b = bytes[i];
        if esc {
            esc = false;
            i += 1;
            continue;
        }
        if b == b'\\' && (in_dq || in_sq) {
            esc = true;
            i += 1;
            continue;
        }
        if b == b'"' && !in_sq {
            in_dq = !in_dq;
        } else if b == b'\'' && !in_dq {
            in_sq = !in_sq;
        } else if !in_dq && !in_sq {
            if b == b'#'
                && matches!(
                    low.as_str(),
                    "mo" | "mosh" | "py" | "python" | "sh" | "bash" | "zsh"
                )
            {
                return Some(i);
            }
            if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'/' {
                return Some(i);
            }
        }
        i += 1;
    }
    None
}

/// Tokenizes one line of a fenced code block into color-coded spans cleanly without allocations per char.
#[must_use]
pub fn highlight_code_line(lang: &str, line: &str) -> Vec<Span<'static>> {
    let comment_idx = find_line_comment_start(lang, line);
    let (code_part, comment_part) = match comment_idx {
        Some(idx) => (&line[..idx], Some(&line[idx..])),
        None => (line, None),
    };

    let mut spans: Vec<Span<'static>> = Vec::new();
    let mut chars = code_part.char_indices().peekable();
    while let Some((start, ch)) = chars.next() {
        if ch == '"' || ch == '\'' {
            let quote = ch;
            let mut end = start + ch.len_utf8();
            let mut esc = false;
            for (idx, c2) in chars.by_ref() {
                end = idx + c2.len_utf8();
                if esc {
                    esc = false;
                } else if c2 == '\\' {
                    esc = true;
                } else if c2 == quote {
                    break;
                }
            }
            spans.push(Span::styled(
                code_part[start..end].to_string(),
                Style::default().fg(Color::Green),
            ));
        } else if ch.is_ascii_digit() {
            let mut end = start + ch.len_utf8();
            while let Some(&(idx, c2)) = chars.peek() {
                if c2.is_ascii_alphanumeric() || c2 == '_' || c2 == '.' {
                    end = idx + c2.len_utf8();
                    chars.next();
                } else {
                    break;
                }
            }
            spans.push(Span::styled(
                code_part[start..end].to_string(),
                Style::default().fg(Color::Yellow),
            ));
        } else if ch.is_ascii_alphabetic() || ch == '_' {
            let mut end = start + ch.len_utf8();
            while let Some(&(idx, c2)) = chars.peek() {
                if c2.is_ascii_alphanumeric() || c2 == '_' || c2 == '?' {
                    end = idx + c2.len_utf8();
                    chars.next();
                } else {
                    break;
                }
            }
            let tok = &code_part[start..end];
            let style = if is_code_keyword(lang, tok) {
                Style::default()
                    .fg(Color::Magenta)
                    .add_modifier(Modifier::BOLD)
            } else {
                Style::default().fg(Color::LightCyan)
            };
            spans.push(Span::styled(tok.to_string(), style));
        } else {
            let mut end = start + ch.len_utf8();
            while let Some(&(idx, c2)) = chars.peek() {
                if c2 == '"'
                    || c2 == '\''
                    || c2.is_ascii_digit()
                    || c2.is_ascii_alphabetic()
                    || c2 == '_'
                {
                    break;
                }
                end = idx + c2.len_utf8();
                chars.next();
            }
            spans.push(Span::styled(
                code_part[start..end].to_string(),
                Style::default().fg(Color::Gray),
            ));
        }
    }

    if let Some(c) = comment_part {
        spans.push(Span::styled(
            c.to_string(),
            Style::default()
                .fg(Color::DarkGray)
                .add_modifier(Modifier::ITALIC),
        ));
    }
    if spans.is_empty() {
        spans.push(Span::raw(String::new()));
    }
    spans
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
    let mut code_lang = String::new();
    for part in body.lines() {
        let trimmed = part.trim_start();
        if rich_markdown && trimmed.starts_with("```") {
            let lang = trimmed.trim_start_matches('`').trim();
            in_code = !in_code;
            if in_code {
                code_lang = lang.to_string();
                in_diff = lang == "diff";
            } else {
                code_lang.clear();
                in_diff = false;
            }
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
        if rich_markdown && in_code && !in_diff {
            let mut row_spans = if first {
                first = false;
                vec![Span::styled(prefix.to_string(), prefix_style)]
            } else {
                vec![Span::styled("  │ ", Style::default().fg(Color::DarkGray))]
            };
            row_spans.extend(highlight_code_line(&code_lang, part));
            lines.push(Line::from(row_spans));
            continue;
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

/// Last rendered bounding rectangles used for mouse hit-testing and wheel scrolling.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct LayoutRects {
    /// Chat panel rectangle.
    pub chat: Rect,
    /// Recon Orient panel rectangle.
    pub orient: Rect,
    /// Worlds & Sub-Agents panel rectangle.
    pub worlds: Rect,
    /// Input bar rectangle.
    pub input: Rect,
    /// Approval modal rectangle when `pending_approval.is_some()`.
    pub approval_modal: Option<Rect>,
}

/// Renders Mosh's workbench layout (`Telemetry`, `Chat`, `Recon PEEK`, `Worlds`, `Prompt`).
pub fn render_ui(frame: &mut Frame<'_>, app: &AppState) {
    let _ = render_ui_with_layout(frame, app);
}

/// Renders Mosh's workbench layout and returns hit-testable panel rectangles.
pub fn render_ui_with_layout(frame: &mut Frame<'_>, app: &AppState) -> LayoutRects {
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
    let header_style = if app.pending_approval.is_some() || app.tainted {
        Style::default()
            .fg(Color::Yellow)
            .add_modifier(Modifier::BOLD)
    } else {
        Style::default()
            .fg(Color::Cyan)
            .add_modifier(Modifier::BOLD)
    };
    let sse_badge = if app.sse_connected { "LIVE" } else { "SYNC" };
    let run_badge = if app.pending_approval.is_some() {
        "APPROVAL"
    } else if app.cancelling {
        "CANCELLING"
    } else if app.busy {
        "THINKING"
    } else {
        "READY"
    };
    let telemetry = Paragraph::new(format!(
        " {} | sess={} | ${} | in:{} out:{} cr:{} ({}%) | {} | {} | {} ",
        app.model_id,
        app.session_id,
        app.spent_usd,
        app.input_tokens,
        app.output_tokens,
        app.cache_read_tokens,
        app.cache_hit_pct(),
        run_badge,
        sse_badge,
        taint_badge
    ))
    .style(header_style)
    .block(Block::default().borders(Borders::ALL).title("Mosh v0.4"));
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

    // Panel 3: Speculative Worlds, Sub-Agents & Events summary
    let w_border = border_style(app.focus == ActivePanel::Worlds);
    let selected_world = app.selected_world.min(app.worlds.len().saturating_sub(1));
    let w_items: Vec<ListItem<'_>> = if !app.worlds.is_empty() || !app.delegations.is_empty() {
        let mut items: Vec<ListItem<'_>> = app
            .worlds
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
            .collect();
        for d in app.delegations.iter().rev().take(4).rev() {
            let taint_tag = if d.tainted { " [TAINT]" } else { "" };
            let world_tag = d
                .world_id
                .as_deref()
                .map(|wid| format!(" w={wid}"))
                .unwrap_or_default();
            let d_style = if d.status == "running" {
                Style::default().fg(Color::Yellow)
            } else if d.tainted || d.status.starts_with("failed") || d.status.starts_with("blocked")
            {
                Style::default().fg(Color::Red)
            } else {
                Style::default().fg(Color::Cyan)
            };
            items.push(ListItem::new(Line::from(Span::styled(
                format!(
                    "  └ {}:{} [{} | ${}{world_tag}]{taint_tag}",
                    d.role, d.id, d.status, d.cost_usd
                ),
                d_style,
            ))));
        }
        items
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
    let worlds_title = if !app.delegations.is_empty() {
        "3. Worlds & Sub-Agents (v/l/d)"
    } else if app.worlds.is_empty() {
        "3. Worlds & Activity"
    } else {
        "3. Worlds (v=Diff l=Land d=Drop)"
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

    let mut approval_modal = None;
    if let Some(ref appr) = app.pending_approval {
        approval_modal = Some(render_approval_modal(frame, appr));
    } else if let Some(ref diff) = app.diff_modal {
        render_diff_modal(frame, diff);
    } else if let Some(ref diag) = app.diagnostics_modal {
        render_diagnostics_modal(frame, diag);
    } else if let Some(ref mcp) = app.mcp_modal {
        render_mcp_modal(frame, mcp);
    } else if let Some(ref ext) = app.ext_modal {
        render_ext_modal(frame, ext);
    } else if let Some(ref picker) = app.sessions_modal {
        render_sessions_modal(frame, picker);
    } else {
        if let Some(ref comp) = app.completion {
            render_completion_popup(frame, outer[2], comp);
        }
        if app.focus == ActivePanel::Input {
            let rel_row = crow.saturating_sub(input_scroll);
            let max_cx = outer[2].x + outer[2].width.saturating_sub(2);
            let max_cy = outer[2].y + outer[2].height.saturating_sub(2);
            let cx = (outer[2].x + 3 + u16::try_from(ccol).unwrap_or(0)).min(max_cx);
            let cy = (outer[2].y + 1 + u16::try_from(rel_row).unwrap_or(0)).min(max_cy);
            frame.set_cursor_position((cx, cy));
        }
    }
    LayoutRects {
        chat: chat_area,
        orient: right[0],
        worlds: right[1],
        input: outer[2],
        approval_modal,
    }
}

fn render_approval_modal(frame: &mut Frame<'_>, appr: &ApprovalModalState) -> Rect {
    let area = frame.area();
    let w = area.width.saturating_sub(10).clamp(44, 86);
    let h = 11u16.min(area.height.saturating_sub(2)).max(8);
    let x = area.x + area.width.saturating_sub(w) / 2;
    let y = area.y + area.height.saturating_sub(h) / 2;
    let rect = Rect::new(x, y, w, h);

    frame.render_widget(Clear, rect);
    let lines = vec![
        Line::from(vec![
            Span::styled(
                format!("Tool: {} ", appr.tool_name),
                Style::default()
                    .fg(Color::Yellow)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::styled(
                format!("[risk: {}]", appr.risk_level),
                Style::default().fg(Color::Red),
            ),
        ]),
        Line::from(""),
        Line::from(format!("Reason: {}", appr.risk_reason)),
        Line::from(format!("Args:   {}", truncate_line(&appr.args_preview, 72))),
        Line::from(""),
        Line::from(Span::styled(
            " [y] Allow once   [a] Allow for session   [n / Esc] Deny ",
            Style::default()
                .fg(Color::Green)
                .add_modifier(Modifier::BOLD),
        )),
    ];
    let box_w = Paragraph::new(Text::from(lines))
        .wrap(Wrap { trim: false })
        .block(
            Block::default()
                .borders(Borders::ALL)
                .border_style(Style::default().fg(Color::Yellow))
                .title(format!("Approval Required ({})", appr.approval_id)),
        );
    frame.render_widget(box_w, rect);
    rect
}

fn render_diagnostics_modal(frame: &mut Frame<'_>, diag: &DiagnosticsModalState) {
    let area = frame.area();
    let w = area.width.saturating_sub(6).clamp(50, 120);
    let h = area.height.saturating_sub(4).clamp(12, 42);
    let x = area.x + area.width.saturating_sub(w) / 2;
    let y = area.y + area.height.saturating_sub(h) / 2;
    let rect = Rect::new(x, y, w, h);

    frame.render_widget(Clear, rect);
    let body: Vec<Line<'_>> = if diag.body.trim().is_empty() {
        vec![Line::from("(no diagnostics reported)")]
    } else {
        diag.body
            .lines()
            .map(|ln| {
                let low = ln.to_ascii_lowercase();
                let st = if low.contains("[error]") || low.contains("error:") {
                    Style::default().fg(Color::Red)
                } else if low.contains("[warning]") || low.contains("warning:") {
                    Style::default().fg(Color::Yellow)
                } else if low.contains("0 issues") || low.contains("exit=0") {
                    Style::default().fg(Color::Green)
                } else {
                    Style::default()
                };
                Line::from(Span::styled(ln.to_string(), st))
            })
            .collect()
    };
    let widget = Paragraph::new(Text::from(body))
        .scroll((diag.scroll, 0))
        .wrap(Wrap { trim: false })
        .block(
            Block::default()
                .borders(Borders::ALL)
                .border_style(Style::default().fg(Color::Cyan))
                .title(format!(
                    "{} (Up/Down/PgUp/PgDn=scroll | r=refresh | Esc/q=close)",
                    diag.title
                )),
        );
    frame.render_widget(widget, rect);
}

fn render_diff_modal(frame: &mut Frame<'_>, diff: &DiffModalState) {
    let area = frame.area();
    let w = area.width.saturating_sub(6).clamp(50, 120);
    let h = area.height.saturating_sub(4).clamp(12, 42);
    let x = area.x + area.width.saturating_sub(w) / 2;
    let y = area.y + area.height.saturating_sub(h) / 2;
    let rect = Rect::new(x, y, w, h);

    frame.render_widget(Clear, rect);
    let body = if diff.diff_text.trim().is_empty() {
        vec![Line::from("(no diff changes)")]
    } else {
        diff.diff_text
            .lines()
            .map(|ln| {
                let st = if ln.starts_with('+') && !ln.starts_with("+++") {
                    Style::default().fg(Color::Green)
                } else if ln.starts_with('-') && !ln.starts_with("---") {
                    Style::default().fg(Color::Red)
                } else if ln.starts_with("@@") || ln.starts_with("---") || ln.starts_with("+++") {
                    Style::default().fg(Color::Cyan)
                } else {
                    Style::default()
                };
                Line::from(Span::styled(ln.to_string(), st))
            })
            .collect()
    };
    let mut hint = String::from("Up/Down/PgUp/PgDn=scroll");
    if diff.world_id.is_some() {
        hint.push_str(" | l=Land | d=Drop");
    }
    if diff.checkpoint_id.is_some() {
        hint.push_str(" | u=Undo");
    }
    hint.push_str(" | Esc/q=close");

    let widget = Paragraph::new(Text::from(body))
        .scroll((diff.scroll, 0))
        .wrap(Wrap { trim: false })
        .block(
            Block::default()
                .borders(Borders::ALL)
                .border_style(Style::default().fg(Color::Cyan))
                .title(format!("{} ({hint})", diff.title)),
        );
    frame.render_widget(widget, rect);
}

fn render_mcp_modal(frame: &mut Frame<'_>, mcp: &McpModalState) {
    let area = frame.area();
    let w = area.width.saturating_sub(10).clamp(44, 92);
    let h = u16::try_from(mcp.servers.len().saturating_add(4))
        .unwrap_or(14)
        .clamp(7, area.height.saturating_sub(4).max(7));
    let x = area.x + area.width.saturating_sub(w) / 2;
    let y = area.y + area.height.saturating_sub(h) / 2;
    let rect = Rect::new(x, y, w, h);

    frame.render_widget(Clear, rect);
    let items: Vec<ListItem<'_>> = if mcp.servers.is_empty() {
        vec![ListItem::new(Line::from(
            "No servers configured in .mosh/mcp.json.",
        ))]
    } else {
        mcp.servers
            .iter()
            .enumerate()
            .map(|(idx, s)| {
                let sel = idx == mcp.selected;
                let prefix = if sel { "> " } else { "  " };
                let badge = if s.approved {
                    let short_sha: String = s.manifest_sha256.chars().take(12).collect();
                    format!("PINNED({short_sha})")
                } else {
                    "UNAPPROVED".to_string()
                };
                let style = if sel {
                    Style::default()
                        .fg(Color::Cyan)
                        .add_modifier(Modifier::BOLD)
                } else if s.approved {
                    Style::default().fg(Color::Green)
                } else {
                    Style::default().fg(Color::Yellow)
                };
                ListItem::new(Line::from(Span::styled(
                    format!(
                        "{prefix}{} [{}] | {} | tools=[{}]",
                        s.id,
                        s.transport,
                        badge,
                        s.tool_names.join(", ")
                    ),
                    style,
                )))
            })
            .collect()
    };
    let modal = List::new(items).block(
        Block::default()
            .borders(Borders::ALL)
            .border_style(Style::default().fg(Color::Cyan))
            .title("MCP Servers (Up/Down=select, a=Approve & SHA-pin, Esc/q=close)"),
    );
    frame.render_widget(modal, rect);
}

fn render_ext_modal(frame: &mut Frame<'_>, emodal: &ExtModalState) {
    let area = frame.area();
    let w = area.width.saturating_sub(8).clamp(48, 102);
    let h = u16::try_from(emodal.extensions.len().saturating_add(4))
        .unwrap_or(14)
        .clamp(7, area.height.saturating_sub(4).max(7));
    let x = area.x + area.width.saturating_sub(w) / 2;
    let y = area.y + area.height.saturating_sub(h) / 2;
    let rect = Rect::new(x, y, w, h);

    frame.render_widget(Clear, rect);
    let items: Vec<ListItem<'_>> = if emodal.extensions.is_empty() {
        vec![ListItem::new(Line::from(
            "No extensions proposed yet. Use `ext` tool or `mosh ext propose <id> <path>`.",
        ))]
    } else {
        emodal
            .extensions
            .iter()
            .enumerate()
            .map(|(idx, ext)| {
                let sel = idx == emodal.selected;
                let prefix = if sel { "> " } else { "  " };
                let state = if ext.active {
                    "ACTIVE"
                } else if ext.approved {
                    "DISABLED"
                } else {
                    "PENDING"
                };
                let caps = if ext.capabilities.is_empty() {
                    "pure".to_string()
                } else {
                    ext.capabilities.join(",")
                };
                let short_sha: String = ext.sha256.chars().take(10).collect();
                let style = if sel {
                    Style::default()
                        .fg(Color::Cyan)
                        .add_modifier(Modifier::BOLD)
                } else if ext.active {
                    Style::default().fg(Color::Green)
                } else if ext.approved {
                    Style::default().fg(Color::DarkGray)
                } else {
                    Style::default().fg(Color::Yellow)
                };
                ListItem::new(Line::from(Span::styled(
                    format!(
                        "{prefix}{} [{state} | risk={} | caps={caps} | sha={short_sha}] -> {}",
                        ext.id, ext.risk_level, ext.module_path
                    ),
                    style,
                )))
            })
            .collect()
    };
    let modal = List::new(items).block(
        Block::default()
            .borders(Borders::ALL)
            .border_style(Style::default().fg(Color::Cyan))
            .title("Extensions (j/k=select, a=Approve, d=Disable, r=Refresh, Esc/q=close)"),
    );
    frame.render_widget(modal, rect);
}

fn render_completion_popup(frame: &mut Frame<'_>, input_rect: Rect, comp: &CompletionState) {
    if comp.items.is_empty() || input_rect.y < 3 {
        return;
    }
    let max_vis = comp.items.len().min(7);
    let h = u16::try_from(max_vis + 2).unwrap_or(9).min(input_rect.y);
    let w = input_rect.width.min(72);
    let rect = Rect::new(input_rect.x, input_rect.y.saturating_sub(h), w, h);
    frame.render_widget(Clear, rect);

    let items: Vec<ListItem<'_>> = comp
        .items
        .iter()
        .enumerate()
        .take(7)
        .map(|(idx, it)| {
            let sel = idx == comp.selected;
            let prefix = if sel { "> " } else { "  " };
            let st = if sel {
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD)
            } else {
                Style::default()
            };
            let txt = if it.detail.is_empty() {
                format!("{prefix}{}", it.label)
            } else {
                format!("{prefix}{} — {}", it.label, truncate_line(&it.detail, 42))
            };
            ListItem::new(Line::from(Span::styled(txt, st)))
        })
        .collect();
    let list = List::new(items).block(
        Block::default()
            .borders(Borders::ALL)
            .border_style(Style::default().fg(Color::DarkGray))
            .title("Complete (Tab=accept, Up/Down=select, Esc=close)"),
    );
    frame.render_widget(list, rect);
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

struct TerminalRestoreGuard;

impl Drop for TerminalRestoreGuard {
    fn drop(&mut self) {
        let _ = disable_raw_mode();
        let mut out = io::stdout();
        let _ = execute!(
            out,
            DisableMouseCapture,
            DisableBracketedPaste,
            LeaveAlternateScreen
        );
    }
}

/// High-level side effect requested by a mouse click or scroll gesture.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MouseAction {
    /// Scroll / focus updated purely in `AppState`.
    None,
    /// User clicked an approval modal action button (`allow_once`, `allow_session`, `deny`).
    DecideApproval(&'static str),
}

fn point_in_rect(r: Rect, x: u16, y: u16) -> bool {
    x >= r.x && x < r.x.saturating_add(r.width) && y >= r.y && y < r.y.saturating_add(r.height)
}

/// Applies mouse wheel scrolling and panel/row/approval click gestures purely against `LayoutRects`.
pub fn handle_mouse_event(
    app: &mut AppState,
    rects: LayoutRects,
    mouse: MouseEvent,
) -> MouseAction {
    match mouse.kind {
        MouseEventKind::ScrollUp => {
            if let Some(ref mut d) = app.diff_modal {
                d.scroll = d.scroll.saturating_sub(3);
            } else if let Some(ref mut diag) = app.diagnostics_modal {
                diag.scroll = diag.scroll.saturating_sub(3);
            } else {
                app.scroll_from_bottom = app.scroll_from_bottom.saturating_add(3);
            }
            MouseAction::None
        }
        MouseEventKind::ScrollDown => {
            if let Some(ref mut d) = app.diff_modal {
                d.scroll = d.scroll.saturating_add(3);
            } else if let Some(ref mut diag) = app.diagnostics_modal {
                diag.scroll = diag.scroll.saturating_add(3);
            } else {
                app.scroll_from_bottom = app.scroll_from_bottom.saturating_sub(3);
            }
            MouseAction::None
        }
        MouseEventKind::Down(MouseButton::Left) => {
            if app.pending_approval.is_some()
                && let Some(ar) = rects.approval_modal
                && point_in_rect(ar, mouse.column, mouse.row)
            {
                let rel_x = mouse.column.saturating_sub(ar.x);
                let third = ar.width / 3;
                let dec = if rel_x < third {
                    "allow_once"
                } else if rel_x < third.saturating_mul(2) {
                    "allow_session"
                } else {
                    "deny"
                };
                return MouseAction::DecideApproval(dec);
            }
            if app.pending_approval.is_some()
                || app.diff_modal.is_some()
                || app.diagnostics_modal.is_some()
                || app.mcp_modal.is_some()
                || app.ext_modal.is_some()
                || app.sessions_modal.is_some()
            {
                return MouseAction::None;
            }
            if point_in_rect(rects.chat, mouse.column, mouse.row) {
                app.focus = ActivePanel::Chat;
            } else if point_in_rect(rects.orient, mouse.column, mouse.row) {
                app.focus = ActivePanel::Orient;
            } else if point_in_rect(rects.worlds, mouse.column, mouse.row) {
                app.focus = ActivePanel::Worlds;
                let row_idx =
                    usize::from(mouse.row.saturating_sub(rects.worlds.y.saturating_add(1)));
                if row_idx < app.worlds.len() {
                    app.selected_world = row_idx;
                }
            } else if point_in_rect(rects.input, mouse.column, mouse.row) {
                app.focus = ActivePanel::Input;
            }
            MouseAction::None
        }
        _ => MouseAction::None,
    }
}

/// Launches the interactive Mosh chat TUI connected to `base_url`.
pub fn run_tui_loop(
    base_url: &str,
    session_id: &str,
    provider: &str,
    model: &str,
) -> Result<(), MoshError> {
    run_tui_loop_with_options(base_url, session_id, provider, model, false)
}

/// Launches the interactive Mosh chat TUI with optional `--yes` auto-approve mode.
pub fn run_tui_loop_with_options(
    base_url: &str,
    session_id: &str,
    provider: &str,
    model: &str,
    auto_approve: bool,
) -> Result<(), MoshError> {
    let client = DaemonClient::new(base_url)?;
    let _ = client.ensure_session_with_model(session_id, session_id, provider, model);
    let mut app = AppState::new(session_id);
    app.daemon_url = base_url.to_string();
    app.provider_id = provider.to_string();
    app.model_id = model.to_string();
    app.auto_approve = auto_approve;
    refresh_snapshot(&client, &mut app);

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
            sse_client.stream_sse_loop_dynamic_live(&sse_sess, &sse_gen, &stop_sse, &sse_tx);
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
    execute!(
        stdout,
        EnterAlternateScreen,
        EnableBracketedPaste,
        EnableMouseCapture
    )?;
    let _restore_guard = TerminalRestoreGuard;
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

    drop(_restore_guard);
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
    auto_approve: bool,
    ui_tx: SyncSender<UiEvent>,
) {
    let _ = thread::Builder::new()
        .name("mosh-turn".to_string())
        .spawn(move || {
            let res = client
                .run_turn_with_options(&session_id, "queue", "tui", &prompt, 8, auto_approve)
                .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::TurnFinished(res));
        });
}

fn spawn_cancel_job(client: DaemonClient, session_id: String, ui_tx: SyncSender<UiEvent>) {
    let _ = thread::Builder::new()
        .name("mosh-cancel".to_string())
        .spawn(move || {
            let res = client
                .cancel_session(&session_id)
                .map(|r| {
                    if r.cancelling {
                        "Cancelling active turn...".to_string()
                    } else {
                        "Cancel signal acknowledged".to_string()
                    }
                })
                .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::CancelSent(res));
        });
}

fn spawn_approval_decision(
    client: DaemonClient,
    session_id: String,
    approval_id: String,
    decision: &'static str,
    auto_approve: bool,
    ui_tx: SyncSender<UiEvent>,
) {
    let _ = thread::Builder::new()
        .name("mosh-appr".to_string())
        .spawn(move || {
            let res = client
                .decide_approval(&session_id, &approval_id, decision, auto_approve, 8)
                .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::ApprovalDecided(res));
        });
}

fn spawn_diff_job(
    client: DaemonClient,
    session_id: String,
    arg: String,
    ui_tx: SyncSender<UiEvent>,
) {
    let _ = thread::Builder::new()
        .name("mosh-diff".to_string())
        .spawn(move || {
            let trimmed = arg.trim();
            let res = if trimmed.eq_ignore_ascii_case("staged") {
                client.git_diff(true).map(|g| DiffModalState {
                    title: "Git Diff (--cached)".to_string(),
                    diff_text: g.diff,
                    scroll: 0,
                    world_id: None,
                    spec_id: None,
                    checkpoint_id: None,
                })
            } else if trimmed.eq_ignore_ascii_case("git") {
                client.git_diff(false).map(|g| DiffModalState {
                    title: "Git Diff (working tree)".to_string(),
                    diff_text: g.diff,
                    scroll: 0,
                    world_id: None,
                    spec_id: None,
                    checkpoint_id: None,
                })
            } else {
                let cp = if trimmed.is_empty() {
                    "latest"
                } else {
                    trimmed
                };
                client
                    .checkpoint_diff(&session_id, cp)
                    .map(|d| DiffModalState {
                        title: format!("Checkpoint {} ({})", d.checkpoint_id, d.file_path),
                        diff_text: d.diff,
                        scroll: 0,
                        world_id: None,
                        spec_id: None,
                        checkpoint_id: Some(d.checkpoint_id),
                    })
            }
            .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::DiffLoaded(res));
        });
}

fn spawn_world_diff_job(
    client: DaemonClient,
    world_id: String,
    spec_id: Option<String>,
    ui_tx: SyncSender<UiEvent>,
) {
    let _ = thread::Builder::new()
        .name("mosh-wdiff".to_string())
        .spawn(move || {
            let res = client
                .world_diff(&world_id)
                .map(|wd| DiffModalState {
                    title: format!("World {} Diff — {}", wd.world_id, wd.summary),
                    diff_text: wd.diff,
                    scroll: 0,
                    world_id: Some(wd.world_id),
                    spec_id,
                    checkpoint_id: None,
                })
                .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::DiffLoaded(res));
        });
}

fn spawn_git_status_job(client: DaemonClient, ui_tx: SyncSender<UiEvent>) {
    let _ = thread::Builder::new()
        .name("mosh-gitst".to_string())
        .spawn(move || {
            let res = client.git_status().map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::GitStatusLoaded(res));
        });
}

fn spawn_compact_job(client: DaemonClient, session_id: String, ui_tx: SyncSender<UiEvent>) {
    let _ = thread::Builder::new()
        .name("mosh-fold".to_string())
        .spawn(move || {
            let res = client
                .fold_session(&session_id, 1)
                .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::Compacted(res));
        });
}

fn spawn_cost_job(client: DaemonClient, session_id: String, ui_tx: SyncSender<UiEvent>) {
    let _ = thread::Builder::new()
        .name("mosh-cost".to_string())
        .spawn(move || {
            let res = client.session_cost(&session_id).map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::CostLoaded(res));
        });
}

fn spawn_delegations_job(client: DaemonClient, session_id: String, ui_tx: SyncSender<UiEvent>) {
    let _ = thread::Builder::new()
        .name("mosh-dels".to_string())
        .spawn(move || {
            let res = client
                .list_delegations(&session_id)
                .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::DelegationsLoaded(res));
        });
}

fn spawn_diagnostics_job(client: DaemonClient, path: Option<String>, ui_tx: SyncSender<UiEvent>) {
    let _ = thread::Builder::new()
        .name("mosh-diag".to_string())
        .spawn(move || {
            let res = client
                .diagnostics(path.as_deref())
                .map(|d| {
                    let status_txt = if d.ok { "OK" } else { "ISSUES" };
                    let title = format!("Diagnostics ({}) [{}]", d.path, status_txt);
                    let mut body = d.output;
                    if !d.uniforms.is_empty() {
                        let u_list: Vec<String> = d
                            .uniforms
                            .iter()
                            .map(|u| {
                                format!(
                                    "{} ({}={})",
                                    u.language,
                                    u.lsp_program,
                                    if u.lsp_available { "ready" } else { "missing" }
                                )
                            })
                            .collect();
                        body = format!("Uniforms: {}\n\n{body}", u_list.join(", "));
                    }
                    DiagnosticsModalState {
                        title,
                        body,
                        scroll: 0,
                        path,
                    }
                })
                .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::DiagnosticsLoaded(res));
        });
}

fn spawn_complete_job(
    client: DaemonClient,
    prefix_start: usize,
    token: String,
    ui_tx: SyncSender<UiEvent>,
) {
    let query = token.strip_prefix('@').unwrap_or(&token).to_string();
    let _ = thread::Builder::new()
        .name("mosh-complete".to_string())
        .spawn(move || {
            let res = client.complete_query(&query).map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::CompleteLoaded {
                prefix_start,
                token,
                res,
            });
        });
}

fn spawn_mcp_list_job(client: DaemonClient, ui_tx: SyncSender<UiEvent>) {
    let _ = thread::Builder::new()
        .name("mosh-mcpls".to_string())
        .spawn(move || {
            let res = client.list_mcp_servers().map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::McpServersLoaded(res));
        });
}

fn spawn_mcp_approve_job(client: DaemonClient, server_id: String, ui_tx: SyncSender<UiEvent>) {
    let _ = thread::Builder::new()
        .name("mosh-mcpapp".to_string())
        .spawn(move || {
            let res = client
                .approve_mcp_server(&server_id)
                .and_then(|_| client.list_mcp_servers())
                .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::McpApproved(res));
        });
}

fn spawn_ext_list_job(client: DaemonClient, ui_tx: SyncSender<UiEvent>) {
    let _ = thread::Builder::new()
        .name("mosh-extls".to_string())
        .spawn(move || {
            let res = client.list_extensions().map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::ExtensionsLoaded(res));
        });
}

fn spawn_ext_approve_job(client: DaemonClient, id: String, ui_tx: SyncSender<UiEvent>) {
    let _ = thread::Builder::new()
        .name("mosh-extapp".to_string())
        .spawn(move || {
            let res = client
                .approve_extension(&id, "owner")
                .and_then(|_| client.list_extensions())
                .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::ExtensionMutated(res));
        });
}

fn spawn_ext_disable_job(client: DaemonClient, id: String, ui_tx: SyncSender<UiEvent>) {
    let _ = thread::Builder::new()
        .name("mosh-extdis".to_string())
        .spawn(move || {
            let res = client
                .disable_extension(&id, "owner")
                .and_then(|_| client.list_extensions())
                .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::ExtensionMutated(res));
        });
}

fn spawn_speculate_job(
    client: DaemonClient,
    session_id: String,
    prompt: String,
    ui_tx: SyncSender<UiEvent>,
) {
    let _ = thread::Builder::new()
        .name("mosh-spec".to_string())
        .spawn(move || {
            let labels = vec!["approach-1".to_string(), "approach-2".to_string()];
            let res = (|| -> Result<SpeculationDto, MoshError> {
                let spec = client.create_speculation(&session_id, &prompt, &labels)?;
                let spec_id = spec.id.clone();
                let mut results: Vec<Result<RunWorldReply, MoshError>> =
                    Vec::with_capacity(spec.branches.len());
                thread::scope(|scope| {
                    let mut handles = Vec::new();
                    for br in &spec.branches {
                        let c = client.clone();
                        let wid = br.world_id.clone();
                        let sid = spec_id.clone();
                        handles.push(scope.spawn(move || c.run_world_turn(&wid, &sid, None, 6)));
                    }
                    for h in handles {
                        match h.join() {
                            Ok(r) => results.push(r),
                            Err(_) => {
                                results.push(Err(MoshError::CheckFailed("worker panicked".into())));
                            }
                        }
                    }
                });
                let latest = client
                    .list_speculations(&session_id)?
                    .into_iter()
                    .find(|s| s.id == spec_id)
                    .unwrap_or(spec);
                let _ = results;
                Ok(latest)
            })()
            .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::SpeculationDone(res));
        });
}

fn spawn_land_world_winner(
    client: DaemonClient,
    world_id: String,
    spec_id: Option<String>,
    ui_tx: SyncSender<UiEvent>,
) {
    let _ = thread::Builder::new()
        .name("mosh-land".to_string())
        .spawn(move || {
            let res = client
                .land_world_winner(&world_id, spec_id.as_deref(), false)
                .map_err(|e| e.to_string());
            let _ = ui_tx.send(UiEvent::WorldWinnerLanded(res));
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
    if let Ok(apprs) = client.list_approvals(&app.session_id)
        && let Some(pending) = apprs.approvals.into_iter().find(|a| a.status == "pending")
    {
        app.pending_approval = Some(ApprovalModalState {
            approval_id: pending.id,
            tool_name: pending.tool_name,
            risk_level: pending.risk_level,
            risk_reason: pending.risk_reason,
            args_preview: pending.args_json,
        });
    }
    if let Ok(specs) = client.list_speculations(&app.session_id) {
        app.active_speculation = specs.into_iter().last();
    }
    if let Ok(dels) = client.list_delegations(&app.session_id) {
        app.delegations = dels;
    }
}

fn find_spec_id(app: &AppState, world_id: &str) -> Option<String> {
    app.active_speculation
        .as_ref()
        .filter(|s| s.status == "open" && s.branches.iter().any(|b| b.world_id == world_id))
        .map(|s| s.id.clone())
}

fn handle_turn_reply(client: &DaemonClient, app: &mut AppState, reply: RunTurnReply) {
    app.busy = false;
    app.cancelling = false;
    app.pending_user_prompt = None;
    app.streaming_buf.clear();
    app.active_tools.clear();
    app.scroll_from_bottom = 0;
    if let Some(ref s) = reply.session {
        app.apply_session(s);
    }
    if reply.outcome == "paused_approval"
        && let Some(info) = reply.approval
    {
        app.status_line = format!("Approval required for {} [y/a/n]", info.tool_name);
        app.pending_approval = Some(ApprovalModalState {
            approval_id: info.approval_id,
            tool_name: info.tool_name,
            risk_level: "high".to_string(),
            risk_reason: info.risk_reason,
            args_preview: String::new(),
        });
        refresh_snapshot(client, app);
        return;
    }
    refresh_snapshot(client, app);
    app.status_line = if reply.outcome == "cancelled" {
        "Turn cancelled by user.".to_string()
    } else if let Some(err) = reply.error {
        format!("Stopped ({}): {err}", reply.outcome)
    } else {
        "Done | Esc=cancel | /help /diff /cost /compact /speculate /mcp /quit".to_string()
    };
}

fn append_system_note(app: &mut AppState, text: String) {
    let next_seq = app.messages.last().map_or(1, |m| m.seq + 1);
    app.messages.push(SessionMessageDto {
        session_id: app.session_id.clone(),
        seq: next_seq,
        msg: TurnMessageDto {
            role: "system".to_string(),
            text,
            tool_calls: Vec::new(),
            tool_result: None,
            tainted: false,
        },
    });
    app.scroll_from_bottom = 0;
}

fn trigger_completion_if_needed(
    client: &DaemonClient,
    app: &mut AppState,
    ui_tx: &SyncSender<UiEvent>,
) {
    match app.current_completion_trigger() {
        Some((start, tok)) if tok.starts_with('/') => {
            app.open_slash_completion(&tok);
            let _ = start;
        }
        Some((start, tok)) if tok.starts_with('@') && tok.len() >= 2 => {
            spawn_complete_job(client.clone(), start, tok, ui_tx.clone());
        }
        _ => {
            app.completion = None;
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
    app.delegations.clear();
    app.streaming_buf.clear();
    app.active_tools.clear();
    app.pending_user_prompt = None;
    app.busy = false;
    app.tainted = false;
    app.scroll_from_bottom = 0;
    refresh_snapshot(client, app);
}

fn is_known_provider_prefix(raw: &str) -> bool {
    matches!(
        raw.trim().to_ascii_lowercase().as_str(),
        "anthropic"
            | "gemini"
            | "google"
            | "openai"
            | "openai-compat"
            | "openrouter"
            | "deepseek"
            | "ollama"
            | "local"
            | "vllm"
            | "lmstudio"
    )
}

fn parse_model_arg(arg: &str) -> (Option<String>, String) {
    let trimmed = arg.trim();
    if let Some((left, right)) = trimmed.split_once(char::is_whitespace)
        && is_known_provider_prefix(left)
        && !right.trim().is_empty()
    {
        return (
            Some(left.trim().to_ascii_lowercase()),
            right.trim().to_string(),
        );
    }
    if let Some((prov, mid)) = trimmed.split_once('/')
        && is_known_provider_prefix(prov)
        && !mid.trim().is_empty()
    {
        return (
            Some(prov.trim().to_ascii_lowercase()),
            mid.trim().to_string(),
        );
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
                UiEvent::TurnFinished(Ok(reply)) | UiEvent::ApprovalDecided(Ok(reply)) => {
                    handle_turn_reply(client, app, reply);
                }
                UiEvent::TurnFinished(Err(err)) | UiEvent::ApprovalDecided(Err(err)) => {
                    app.busy = false;
                    app.cancelling = false;
                    app.pending_user_prompt = None;
                    app.streaming_buf.clear();
                    app.active_tools.clear();
                    refresh_snapshot(client, app);
                    app.status_line = format!("Turn failed: {err}");
                }
                UiEvent::CancelSent(Ok(msg)) => app.status_line = msg,
                UiEvent::CancelSent(Err(err)) => {
                    app.cancelling = false;
                    app.status_line = format!("Cancel failed: {err}");
                }
                UiEvent::DiffLoaded(Ok(modal)) => {
                    app.status_line = modal.title.clone();
                    app.diff_modal = Some(modal);
                }
                UiEvent::DiffLoaded(Err(err)) => {
                    app.status_line = format!("Diff unavailable: {err}");
                }
                UiEvent::DiagnosticsLoaded(Ok(modal)) => {
                    app.status_line = modal.title.clone();
                    app.diagnostics_modal = Some(modal);
                }
                UiEvent::DiagnosticsLoaded(Err(err)) => {
                    app.status_line = format!("Diagnostics failed: {err}");
                }
                UiEvent::GitStatusLoaded(Ok(gs)) => {
                    let body = if gs.output.trim().is_empty() {
                        "clean working tree".to_string()
                    } else {
                        gs.output
                    };
                    append_system_note(app, format!("[git status]\n{body}"));
                    app.status_line = "Loaded git status".to_string();
                }
                UiEvent::GitStatusLoaded(Err(err)) => {
                    app.status_line = format!("git status failed: {err}");
                }
                UiEvent::Compacted(Ok(fold)) => {
                    if fold.folded {
                        refresh_snapshot(client, app);
                        app.status_line = format!(
                            "Compacted folio {} (active msgs: {})",
                            fold.folio_id.as_deref().unwrap_or("folio"),
                            fold.active_messages.unwrap_or(0)
                        );
                    } else {
                        app.status_line = fold
                            .message
                            .unwrap_or_else(|| "Nothing old enough to fold cleanly".to_string());
                    }
                }
                UiEvent::Compacted(Err(err)) => {
                    app.status_line = format!("Compact failed: {err}");
                }
                UiEvent::CostLoaded(Ok(c)) => {
                    let del_part = if c.delegation_cost_usd.is_empty() {
                        "0"
                    } else {
                        c.delegation_cost_usd.as_str()
                    };
                    let summary = format!(
                        "[Cost Breakdown: {} ({})]\nTotal: ${} USD (RLM sub-calls: ${} | delegations: ${})\nTokens: in={} out={} cache_read={} cache_write={} (cache hit {}%)\nEstimated cache savings: ${} USD | Folios compacted: {}",
                        c.session_id,
                        c.model_id,
                        c.total_usd,
                        c.rlm_cost_usd,
                        del_part,
                        c.input_tokens,
                        c.output_tokens,
                        c.cache_read_tokens,
                        c.cache_write_tokens,
                        c.cache_hit_ratio_pct,
                        c.estimated_cache_savings_usd,
                        c.folded_spans_count
                    );
                    append_system_note(app, summary);
                    app.status_line = format!(
                        "Cost: ${} USD | cache hit {}%",
                        c.total_usd, c.cache_hit_ratio_pct
                    );
                }
                UiEvent::CostLoaded(Err(err)) => {
                    app.status_line = format!("Cost lookup failed: {err}");
                }
                UiEvent::DelegationsLoaded(Ok(dels)) => {
                    app.delegations = dels.clone();
                    if dels.is_empty() {
                        append_system_note(
                            app,
                            format!(
                                "[Delegations: {}]\nNo child delegations recorded.",
                                app.session_id
                            ),
                        );
                        app.status_line = "No child delegations recorded".to_string();
                    } else {
                        let rows: Vec<String> = dels
                            .iter()
                            .map(|d| {
                                let indent =
                                    "  ".repeat(usize::try_from(d.depth.max(0)).unwrap_or(0));
                                let taint_tag = if d.tainted { " [TAINTED]" } else { "" };
                                let w_tag = d
                                    .world_id
                                    .as_deref()
                                    .map(|w| format!(" world={w}"))
                                    .unwrap_or_default();
                                format!(
                                    "{indent}└─ {} [{} | {} | ${}/{}${w_tag}]{taint_tag}: {}",
                                    d.id,
                                    d.role,
                                    d.status,
                                    d.cost_usd,
                                    d.budget_usd,
                                    truncate_line(&d.prompt, 72)
                                )
                            })
                            .collect();
                        append_system_note(
                            app,
                            format!(
                                "[Delegations: {} ({})]\n{}",
                                app.session_id,
                                dels.len(),
                                rows.join("\n")
                            ),
                        );
                        app.status_line = format!("Loaded {} delegation(s)", dels.len());
                    }
                }
                UiEvent::DelegationsLoaded(Err(err)) => {
                    app.status_line = format!("Delegation lookup failed: {err}");
                }
                UiEvent::CompleteLoaded {
                    prefix_start,
                    token,
                    res: Ok(reply),
                } => {
                    if app
                        .current_completion_trigger()
                        .is_some_and(|(s, t)| s == prefix_start && t == token)
                    {
                        app.set_remote_completion(prefix_start, &reply);
                    }
                }
                UiEvent::CompleteLoaded { res: Err(_), .. } => {}
                UiEvent::McpServersLoaded(Ok(servers)) | UiEvent::McpApproved(Ok(servers)) => {
                    app.status_line = format!("Loaded {} MCP server(s)", servers.len());
                    app.mcp_modal = Some(McpModalState {
                        servers,
                        selected: 0,
                    });
                }
                UiEvent::McpServersLoaded(Err(err)) | UiEvent::McpApproved(Err(err)) => {
                    app.status_line = format!("MCP error: {err}");
                }
                UiEvent::ExtensionsLoaded(Ok(extensions))
                | UiEvent::ExtensionMutated(Ok(extensions)) => {
                    app.status_line = format!("Loaded {} extension(s)", extensions.len());
                    let prev_sel = app.ext_modal.as_ref().map(|m| m.selected).unwrap_or(0);
                    let selected = if extensions.is_empty() {
                        0
                    } else {
                        prev_sel.min(extensions.len() - 1)
                    };
                    app.ext_modal = Some(ExtModalState {
                        extensions,
                        selected,
                    });
                }
                UiEvent::ExtensionsLoaded(Err(err)) | UiEvent::ExtensionMutated(Err(err)) => {
                    app.status_line = format!("Extension error: {err}");
                }
                UiEvent::SpeculationDone(Ok(spec)) => {
                    let lines: Vec<String> = spec
                        .branches
                        .iter()
                        .map(|b| {
                            let badge = if b.verify_passed { "PASS" } else { "FAIL" };
                            format!(
                                "- {} ({}) [{} | {} | ${}]: {}",
                                b.world_id, b.label, b.status, badge, b.spent_usd, b.diff_summary
                            )
                        })
                        .collect();
                    append_system_note(
                        app,
                        format!(
                            "[Speculate {}]\n{}\nInspect Panel 3 with v=Diff, l=Land, d=Drop",
                            spec.id,
                            lines.join("\n")
                        ),
                    );
                    app.active_speculation = Some(spec);
                    refresh_snapshot(client, app);
                    app.status_line =
                        "Speculative branches finished — inspect Panel 3!".to_string();
                }
                UiEvent::SpeculationDone(Err(err)) => {
                    app.status_line = format!("Speculation failed: {err}");
                }
                UiEvent::WorldWinnerLanded(Ok(landed)) => {
                    refresh_snapshot(client, app);
                    app.status_line = format!(
                        "Landed {} ({} files updated)",
                        landed.world_id,
                        landed.touched.len()
                    );
                }
                UiEvent::WorldWinnerLanded(Err(err)) => {
                    app.status_line = format!("World land failed: {err}");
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

        let mut last_rects = LayoutRects::default();
        terminal.draw(|f| {
            last_rects = render_ui_with_layout(f, app);
        })?;
        if event::poll(Duration::from_millis(80))? {
            let ev = event::read()?;
            if let Event::Mouse(mouse) = ev {
                if let MouseAction::DecideApproval(dec) = handle_mouse_event(app, last_rects, mouse)
                    && let Some(appr) = app.pending_approval.take()
                {
                    app.busy = true;
                    app.status_line =
                        format!("Resuming turn after '{dec}' for {}...", appr.tool_name);
                    spawn_approval_decision(
                        client.clone(),
                        app.session_id.clone(),
                        appr.approval_id,
                        dec,
                        app.auto_approve,
                        ui_tx.clone(),
                    );
                }
                continue;
            }
            if let Event::Paste(pasted) = ev {
                if app.pending_approval.is_none()
                    && app.diff_modal.is_none()
                    && app.diagnostics_modal.is_none()
                    && app.mcp_modal.is_none()
                    && app.ext_modal.is_none()
                    && app.sessions_modal.is_none()
                    && app.focus == ActivePanel::Input
                {
                    app.insert_str(&pasted);
                    trigger_completion_if_needed(client, app, ui_tx);
                }
                continue;
            }
            let Event::Key(key) = ev else {
                continue;
            };
            if key.modifiers.contains(KeyModifiers::CONTROL) && key.code == KeyCode::Char('c') {
                if app.busy && !app.cancelling {
                    app.cancelling = true;
                    app.status_line =
                        "Cancelling active turn... (Ctrl+C again to quit)".to_string();
                    spawn_cancel_job(client.clone(), app.session_id.clone(), ui_tx.clone());
                    continue;
                }
                break;
            }

            if let Some(appr) = app.pending_approval.take() {
                let decision = match key.code {
                    KeyCode::Char('y') | KeyCode::Enter => Some("allow_once"),
                    KeyCode::Char('a') => Some("allow_session"),
                    KeyCode::Char('n') | KeyCode::Esc => Some("deny"),
                    _ => None,
                };
                if let Some(dec) = decision {
                    app.busy = true;
                    app.status_line =
                        format!("Resuming turn after '{dec}' for {}...", appr.tool_name);
                    spawn_approval_decision(
                        client.clone(),
                        app.session_id.clone(),
                        appr.approval_id,
                        dec,
                        app.auto_approve,
                        ui_tx.clone(),
                    );
                } else {
                    app.pending_approval = Some(appr);
                }
                continue;
            }

            if let Some(mut dmodal) = app.diff_modal.take() {
                match key.code {
                    KeyCode::Esc | KeyCode::Char('q') => {
                        app.status_line = "Closed diff viewer".to_string();
                    }
                    KeyCode::Up | KeyCode::Char('k') => {
                        dmodal.scroll = dmodal.scroll.saturating_sub(1);
                        app.diff_modal = Some(dmodal);
                    }
                    KeyCode::Down | KeyCode::Char('j') => {
                        dmodal.scroll = dmodal.scroll.saturating_add(1);
                        app.diff_modal = Some(dmodal);
                    }
                    KeyCode::PageUp => {
                        dmodal.scroll = dmodal.scroll.saturating_sub(12);
                        app.diff_modal = Some(dmodal);
                    }
                    KeyCode::PageDown => {
                        dmodal.scroll = dmodal.scroll.saturating_add(12);
                        app.diff_modal = Some(dmodal);
                    }
                    KeyCode::Char('l') if dmodal.world_id.is_some() => {
                        if let Some(wid) = dmodal.world_id {
                            app.status_line = format!("Landing world {wid}...");
                            spawn_land_world_winner(
                                client.clone(),
                                wid,
                                dmodal.spec_id,
                                ui_tx.clone(),
                            );
                        }
                    }
                    KeyCode::Char('d') if dmodal.world_id.is_some() => {
                        if let Some(wid) = dmodal.world_id {
                            app.status_line = format!("Dropping world {wid}...");
                            spawn_world_action(client.clone(), wid, false, ui_tx.clone());
                        }
                    }
                    KeyCode::Char('u') if dmodal.checkpoint_id.is_some() => {
                        app.status_line = "Undoing checkpoint...".to_string();
                        spawn_undo(
                            client.clone(),
                            app.session_id.clone(),
                            dmodal.checkpoint_id,
                            ui_tx.clone(),
                        );
                    }
                    _ => {
                        app.diff_modal = Some(dmodal);
                    }
                }
                continue;
            }

            if let Some(mut diag) = app.diagnostics_modal.take() {
                match key.code {
                    KeyCode::Esc | KeyCode::Char('q') => {
                        app.status_line = "Closed diagnostics viewer".to_string();
                    }
                    KeyCode::Up | KeyCode::Char('k') => {
                        diag.scroll = diag.scroll.saturating_sub(1);
                        app.diagnostics_modal = Some(diag);
                    }
                    KeyCode::Down | KeyCode::Char('j') => {
                        diag.scroll = diag.scroll.saturating_add(1);
                        app.diagnostics_modal = Some(diag);
                    }
                    KeyCode::PageUp => {
                        diag.scroll = diag.scroll.saturating_sub(12);
                        app.diagnostics_modal = Some(diag);
                    }
                    KeyCode::PageDown => {
                        diag.scroll = diag.scroll.saturating_add(12);
                        app.diagnostics_modal = Some(diag);
                    }
                    KeyCode::Char('r') => {
                        let p = diag.path.clone();
                        app.status_line = "Refreshing diagnostics...".to_string();
                        app.diagnostics_modal = Some(diag);
                        spawn_diagnostics_job(client.clone(), p, ui_tx.clone());
                    }
                    _ => {
                        app.diagnostics_modal = Some(diag);
                    }
                }
                continue;
            }

            if let Some(mut mmodal) = app.mcp_modal.take() {
                match key.code {
                    KeyCode::Esc | KeyCode::Char('q') => {
                        app.status_line = "Closed MCP inspector".to_string();
                    }
                    KeyCode::Up => {
                        mmodal.selected = mmodal.selected.saturating_sub(1);
                        app.mcp_modal = Some(mmodal);
                    }
                    KeyCode::Down => {
                        if mmodal.selected + 1 < mmodal.servers.len() {
                            mmodal.selected += 1;
                        }
                        app.mcp_modal = Some(mmodal);
                    }
                    KeyCode::Char('a') | KeyCode::Enter => {
                        if let Some(srv) = mmodal.servers.get(mmodal.selected).cloned() {
                            app.status_line = format!("Pinning MCP server {}...", srv.id);
                            spawn_mcp_approve_job(client.clone(), srv.id, ui_tx.clone());
                        }
                    }
                    _ => {
                        app.mcp_modal = Some(mmodal);
                    }
                }
                continue;
            }

            if let Some(mut emodal) = app.ext_modal.take() {
                match key.code {
                    KeyCode::Esc | KeyCode::Char('q') => {
                        app.status_line = "Closed extension manager".to_string();
                    }
                    KeyCode::Up | KeyCode::Char('k') => {
                        emodal.selected = emodal.selected.saturating_sub(1);
                        app.ext_modal = Some(emodal);
                    }
                    KeyCode::Down | KeyCode::Char('j') => {
                        if emodal.selected + 1 < emodal.extensions.len() {
                            emodal.selected += 1;
                        }
                        app.ext_modal = Some(emodal);
                    }
                    KeyCode::Char('a') | KeyCode::Enter => {
                        let sel_id = emodal.extensions.get(emodal.selected).map(|e| e.id.clone());
                        app.ext_modal = Some(emodal);
                        if let Some(id) = sel_id {
                            app.status_line = format!("Approving extension {id}...");
                            spawn_ext_approve_job(client.clone(), id, ui_tx.clone());
                        }
                    }
                    KeyCode::Char('d') => {
                        let sel_id = emodal.extensions.get(emodal.selected).map(|e| e.id.clone());
                        app.ext_modal = Some(emodal);
                        if let Some(id) = sel_id {
                            app.status_line = format!("Disabling extension {id}...");
                            spawn_ext_disable_job(client.clone(), id, ui_tx.clone());
                        }
                    }
                    KeyCode::Char('r') => {
                        app.status_line = "Refreshing extensions...".to_string();
                        app.ext_modal = Some(emodal);
                        spawn_ext_list_job(client.clone(), ui_tx.clone());
                    }
                    _ => {
                        app.ext_modal = Some(emodal);
                    }
                }
                continue;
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
                KeyCode::Esc => {
                    if app.completion.take().is_some() {
                        continue;
                    }
                    if app.busy && !app.cancelling {
                        app.cancelling = true;
                        app.status_line = "Cancelling active turn...".to_string();
                        spawn_cancel_job(client.clone(), app.session_id.clone(), ui_tx.clone());
                        continue;
                    }
                    break;
                }
                KeyCode::Char('q') if app.focus != ActivePanel::Input => break,
                KeyCode::Char('r') if app.focus != ActivePanel::Input => {
                    refresh_snapshot(client, app);
                    app.status_line = "Refreshed snapshot".to_string();
                }
                KeyCode::Char('i') if app.focus != ActivePanel::Input => {
                    app.status_line = "Indexing workspace...".to_string();
                    spawn_index_job(client.clone(), ui_tx.clone());
                }
                KeyCode::Char('v') if app.focus == ActivePanel::Worlds => {
                    if let Some(w) = app.worlds.get(app.selected_world) {
                        let wid = w.world_id.clone();
                        let sid = find_spec_id(app, &wid);
                        app.status_line = format!("Loading diff for world {wid}...");
                        spawn_world_diff_job(client.clone(), wid, sid, ui_tx.clone());
                    }
                }
                KeyCode::Char('l') if app.focus == ActivePanel::Worlds => {
                    if let Some(w) = app.worlds.get(app.selected_world)
                        && w.status == "open"
                    {
                        let wid = w.world_id.clone();
                        let sid = find_spec_id(app, &wid);
                        app.status_line = format!("Landing world {wid}...");
                        if sid.is_some() {
                            spawn_land_world_winner(client.clone(), wid, sid, ui_tx.clone());
                        } else {
                            spawn_world_action(client.clone(), wid, true, ui_tx.clone());
                        }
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
                KeyCode::Up => {
                    if let Some(ref mut comp) = app.completion
                        && app.focus == ActivePanel::Input
                    {
                        comp.selected = comp.selected.saturating_sub(1);
                        continue;
                    }
                    match app.focus {
                        ActivePanel::Worlds => {
                            app.selected_world = app.selected_world.saturating_sub(1);
                        }
                        ActivePanel::Input if !app.input_buf.contains('\n') => {
                            app.history_prev();
                        }
                        _ => {
                            app.scroll_from_bottom = app.scroll_from_bottom.saturating_add(2);
                        }
                    }
                }
                KeyCode::Down => {
                    if let Some(ref mut comp) = app.completion
                        && app.focus == ActivePanel::Input
                    {
                        if comp.selected + 1 < comp.items.len() {
                            comp.selected += 1;
                        }
                        continue;
                    }
                    match app.focus {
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
                    }
                }
                KeyCode::Tab => {
                    if app.focus == ActivePanel::Input && app.apply_selected_completion() {
                        continue;
                    }
                    app.cycle_focus();
                }
                KeyCode::Left if app.focus == ActivePanel::Input => app.move_left(),
                KeyCode::Right if app.focus == ActivePanel::Input => app.move_right(),
                KeyCode::Home if app.focus == ActivePanel::Input => app.move_home(),
                KeyCode::End if app.focus == ActivePanel::Input => app.move_end(),
                KeyCode::Char('a') if ctrl && app.focus == ActivePanel::Input => app.move_home(),
                KeyCode::Char('e') if ctrl && app.focus == ActivePanel::Input => app.move_end(),
                KeyCode::Char('w') if ctrl && app.focus == ActivePanel::Input => {
                    app.delete_word_left();
                    trigger_completion_if_needed(client, app, ui_tx);
                }
                KeyCode::Char('u') if ctrl && app.focus == ActivePanel::Input => {
                    app.clear_to_line_start();
                    trigger_completion_if_needed(client, app, ui_tx);
                }
                KeyCode::Delete if app.focus == ActivePanel::Input => {
                    app.delete_char();
                    trigger_completion_if_needed(client, app, ui_tx);
                }
                KeyCode::Backspace if app.focus == ActivePanel::Input => {
                    app.backspace();
                    trigger_completion_if_needed(client, app, ui_tx);
                }
                KeyCode::Enter => {
                    if app.focus == ActivePanel::Worlds {
                        if let Some(w) = app.worlds.get(app.selected_world) {
                            let wid = w.world_id.clone();
                            let sid = find_spec_id(app, &wid);
                            app.status_line = format!("Loading diff for world {wid}...");
                            spawn_world_diff_job(client.clone(), wid, sid, ui_tx.clone());
                        }
                        continue;
                    }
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
                    if let Some(ref comp) = app.completion
                        && app.focus == ActivePanel::Input
                    {
                        let exact_slash = comp
                            .items
                            .get(comp.selected)
                            .is_some_and(|it| it.insert_text == app.input_buf.trim());
                        if !exact_slash && app.apply_selected_completion() {
                            continue;
                        }
                    }
                    app.completion = None;
                    let raw = app.take_input();
                    if raw == "/quit" || raw == "/exit" {
                        break;
                    } else if raw == "/help" {
                        app.status_line =
                            "/diff /diagnostics /status /compact /cost /delegations /speculate /mcp /ext /steer /undo /sessions /model /quit"
                                .to_string();
                    } else if raw == "/cancel" {
                        if app.busy && !app.cancelling {
                            app.cancelling = true;
                            app.status_line = "Cancelling active turn...".to_string();
                            spawn_cancel_job(client.clone(), app.session_id.clone(), ui_tx.clone());
                        } else {
                            app.status_line = "No active turn to cancel".to_string();
                        }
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
                    } else if raw == "/status" {
                        app.status_line = "Checking git status...".to_string();
                        spawn_git_status_job(client.clone(), ui_tx.clone());
                    } else if raw == "/compact" {
                        app.status_line =
                            "Compacting older turns with Context.Folio...".to_string();
                        spawn_compact_job(client.clone(), app.session_id.clone(), ui_tx.clone());
                    } else if raw == "/cost" {
                        app.status_line = "Fetching session cost breakdown...".to_string();
                        spawn_cost_job(client.clone(), app.session_id.clone(), ui_tx.clone());
                    } else if raw == "/delegations" {
                        app.status_line = "Loading child delegation tree...".to_string();
                        spawn_delegations_job(
                            client.clone(),
                            app.session_id.clone(),
                            ui_tx.clone(),
                        );
                    } else if raw == "/mcp" {
                        app.status_line = "Loading .mosh/mcp.json servers...".to_string();
                        spawn_mcp_list_job(client.clone(), ui_tx.clone());
                    } else if raw == "/ext" || raw == "/extensions" {
                        app.status_line = "Loading verifiable extensions...".to_string();
                        spawn_ext_list_job(client.clone(), ui_tx.clone());
                    } else if let Some(rest) = raw.strip_prefix("/diagnostics") {
                        let trimmed = rest.trim();
                        let path_opt = if trimmed.is_empty() {
                            None
                        } else {
                            Some(trimmed.to_string())
                        };
                        app.status_line = "Running live LSP / Uniform diagnostics...".to_string();
                        spawn_diagnostics_job(client.clone(), path_opt, ui_tx.clone());
                    } else if let Some(rest) = raw.strip_prefix("/diff") {
                        app.status_line = "Loading diff...".to_string();
                        spawn_diff_job(
                            client.clone(),
                            app.session_id.clone(),
                            rest.trim().to_string(),
                            ui_tx.clone(),
                        );
                    } else if let Some(rest) = raw.strip_prefix("/speculate") {
                        let task = rest.trim();
                        if task.is_empty() {
                            app.status_line = "Usage: /speculate <task description>".to_string();
                        } else {
                            app.status_line = format!("Running 2 parallel branches: {task}...");
                            spawn_speculate_job(
                                client.clone(),
                                app.session_id.clone(),
                                task.to_string(),
                                ui_tx.clone(),
                            );
                        }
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
                                "Current model: {}/{} (usage: /model <model_id>, /model <provider> <model_id>, or /model <provider>/<model_id>)",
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
                                "Turn already running — press Esc to cancel or `/steer <note>`"
                                    .to_string();
                            app.set_input(&raw);
                        } else {
                            app.push_history(&raw);
                            app.busy = true;
                            app.cancelling = false;
                            app.streaming_buf.clear();
                            app.active_tools.clear();
                            app.pending_user_prompt = Some(raw.clone());
                            app.scroll_from_bottom = 0;
                            app.status_line = "Running agent turn (Esc=cancel)...".to_string();
                            spawn_turn_job(
                                client.clone(),
                                app.session_id.clone(),
                                raw,
                                app.auto_approve,
                                ui_tx.clone(),
                            );
                        }
                    }
                }
                KeyCode::Char(c) if !ctrl => {
                    app.focus = ActivePanel::Input;
                    app.insert_char(c);
                    trigger_completion_if_needed(client, app, ui_tx);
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

    #[test]
    fn renders_approval_diff_mcp_and_completion_overlays() {
        let mut app = AppState::new("ov");
        app.pending_approval = Some(ApprovalModalState {
            approval_id: "appr_ov_1".into(),
            tool_name: "shell".into(),
            risk_level: "high".into(),
            risk_reason: "Execute shell command: ls".into(),
            args_preview: "{\"command\":\"ls\"}".into(),
        });
        let backend = TestBackend::new(110, 32);
        let mut terminal = Terminal::new(backend).unwrap();
        terminal.draw(|f| render_ui(f, &app)).unwrap();
        let s1: String = terminal
            .backend()
            .buffer()
            .content()
            .iter()
            .map(|c| c.symbol())
            .collect();
        assert!(s1.contains("Approval Required (appr_ov_1)"));
        assert!(s1.contains("[y] Allow once"));

        app.pending_approval = None;
        app.diff_modal = Some(DiffModalState {
            title: "World spec_b1 Diff".into(),
            diff_text: "--- a/src/a.mo\n+++ b/src/a.mo\n-old\n+new".into(),
            scroll: 0,
            world_id: Some("spec_b1".into()),
            spec_id: Some("spec_1".into()),
            checkpoint_id: None,
        });
        terminal.draw(|f| render_ui(f, &app)).unwrap();
        let s2: String = terminal
            .backend()
            .buffer()
            .content()
            .iter()
            .map(|c| c.symbol())
            .collect();
        assert!(s2.contains("World spec_b1 Diff"));
        assert!(s2.contains("l=Land"));

        app.diff_modal = None;
        app.mcp_modal = Some(McpModalState {
            servers: vec![McpServerDto {
                id: "github".into(),
                transport: "http".into(),
                approved: true,
                manifest_sha256: "abcdef1234567890".into(),
                tool_names: vec!["search_issues".into()],
            }],
            selected: 0,
        });
        terminal.draw(|f| render_ui(f, &app)).unwrap();
        let s3: String = terminal
            .backend()
            .buffer()
            .content()
            .iter()
            .map(|c| c.symbol())
            .collect();
        assert!(s3.contains("MCP Servers"));
        assert!(s3.contains("PINNED(abcdef123456)"));

        app.mcp_modal = None;
        app.open_slash_completion("/co");
        terminal.draw(|f| render_ui(f, &app)).unwrap();
        let s4: String = terminal
            .backend()
            .buffer()
            .content()
            .iter()
            .map(|c| c.symbol())
            .collect();
        assert!(s4.contains("Complete (Tab=accept"));
        assert!(s4.contains("/compact"));
    }

    #[test]
    fn parses_v04_model_args_highlights_code_handles_mouse_and_renders_v04_modals() {
        assert_eq!(
            parse_model_arg("openrouter anthropic/claude-sonnet-4"),
            (
                Some("openrouter".to_string()),
                "anthropic/claude-sonnet-4".to_string()
            )
        );
        assert_eq!(
            parse_model_arg("openrouter/anthropic/claude-sonnet-4"),
            (
                Some("openrouter".to_string()),
                "anthropic/claude-sonnet-4".to_string()
            )
        );
        assert_eq!(
            parse_model_arg("ollama/qwen2.5-coder:7b"),
            (Some("ollama".to_string()), "qwen2.5-coder:7b".to_string())
        );
        assert_eq!(
            parse_model_arg("meta-llama/llama-3.3-70b-instruct"),
            (None, "meta-llama/llama-3.3-70b-instruct".to_string())
        );

        let hl = highlight_code_line("mo", "fn main(x: Int) -> Bool // ok");
        assert!(hl.iter().any(|s| s.style.fg == Some(Color::Magenta)));
        assert!(hl.iter().any(|s| s.style.fg == Some(Color::DarkGray)));

        let mut app = AppState::new("v04");
        let rects = LayoutRects {
            chat: Rect::new(0, 3, 60, 15),
            orient: Rect::new(60, 3, 40, 8),
            worlds: Rect::new(60, 11, 40, 7),
            input: Rect::new(0, 18, 100, 4),
            approval_modal: Some(Rect::new(10, 8, 60, 8)),
        };
        let mut click = crossterm::event::MouseEvent {
            kind: crossterm::event::MouseEventKind::Down(crossterm::event::MouseButton::Left),
            column: 5,
            row: 5,
            modifiers: KeyModifiers::NONE,
        };
        assert_eq!(
            handle_mouse_event(&mut app, rects, click),
            MouseAction::None
        );
        assert_eq!(app.focus, ActivePanel::Chat);

        app.pending_approval = Some(ApprovalModalState {
            approval_id: "ap1".into(),
            tool_name: "shell".into(),
            risk_level: "high".into(),
            risk_reason: "run".into(),
            args_preview: "{}".into(),
        });
        click.column = 15;
        click.row = 10;
        assert_eq!(
            handle_mouse_event(&mut app, rects, click),
            MouseAction::DecideApproval("allow_once")
        );
        click.column = 55;
        assert_eq!(
            handle_mouse_event(&mut app, rects, click),
            MouseAction::DecideApproval("deny")
        );
        app.pending_approval = None;

        let scroll_up = crossterm::event::MouseEvent {
            kind: crossterm::event::MouseEventKind::ScrollUp,
            column: 5,
            row: 5,
            modifiers: KeyModifiers::NONE,
        };
        handle_mouse_event(&mut app, rects, scroll_up);
        assert_eq!(app.scroll_from_bottom, 3);

        let backend = TestBackend::new(110, 32);
        let mut terminal = Terminal::new(backend).unwrap();
        app.diagnostics_modal = Some(DiagnosticsModalState {
            title: "LSP Diagnostics".into(),
            body: "Uniform mo: exit=0\n0 issues".into(),
            scroll: 0,
            path: None,
        });
        terminal.draw(|f| render_ui(f, &app)).unwrap();
        let d_buf: String = terminal
            .backend()
            .buffer()
            .content()
            .iter()
            .map(|c| c.symbol())
            .collect();
        assert!(d_buf.contains("Mosh v0.4"));
        assert!(d_buf.contains("LSP Diagnostics"));

        app.diagnostics_modal = None;
        app.ext_modal = Some(ExtModalState {
            extensions: vec![ExtensionDto {
                id: "sum_ext".into(),
                module_path: "ext/sum.mo".into(),
                sha256: "abcdef1234567890".into(),
                capabilities: vec!["Console".into()],
                exports: Vec::new(),
                risk_level: "medium".into(),
                proposal_id: None,
                approved: true,
                approved_by: "owner".into(),
                active: true,
                updated_at: String::new(),
            }],
            selected: 0,
        });
        terminal.draw(|f| render_ui(f, &app)).unwrap();
        let e_buf: String = terminal
            .backend()
            .buffer()
            .content()
            .iter()
            .map(|c| c.symbol())
            .collect();
        assert!(e_buf.contains("Extensions (j/k=select"));
        assert!(e_buf.contains("sum_ext [ACTIVE"));
    }
}
