//! 5-Panel Ratatui terminal renderer and crossterm event loop.
use std::io;
use std::time::Duration;

use crossterm::event::{self, Event, KeyCode};
use crossterm::execute;
use crossterm::terminal::{
    EnterAlternateScreen, LeaveAlternateScreen, disable_raw_mode, enable_raw_mode,
};
use ratatui::backend::CrosstermBackend;
use ratatui::layout::{Constraint, Direction, Layout};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::Line;
use ratatui::widgets::{Block, Borders, List, ListItem, Paragraph, Wrap};
use ratatui::{Frame, Terminal};

use crate::MoshError;
use crate::app::{ActivePanel, AppState};
use crate::client::DaemonClient;

/// Renders Mosh's 5-panel layout:
/// 1. Transcript Stream (left top)
/// 2. Recon PEEK Orientation Map (right top)
/// 3. Speculative Worlds & Claims (right bottom)
/// 4. Cost / KV-Cache Physics & Taint Status Bar (header)
/// 5. Steer/Queue Command Input (footer)
pub fn render_ui(frame: &mut Frame<'_>, app: &AppState) {
    let outer = Layout::default()
        .direction(Direction::Vertical)
        .constraints([
            Constraint::Length(3),
            Constraint::Min(8),
            Constraint::Length(3),
        ])
        .split(frame.area());

    // Panel 4: Cost / KV-Cache / Taint telemetry bar
    let taint_badge = if app.tainted {
        "TAINTED (Lethal-Trifecta Armed)"
    } else {
        "CLEAN"
    };
    let header_style = if app.tainted {
        Style::default()
            .fg(Color::Yellow)
            .add_modifier(Modifier::BOLD)
    } else {
        Style::default()
            .fg(Color::Cyan)
            .add_modifier(Modifier::BOLD)
    };
    let telemetry = Paragraph::new(format!(
        " Session: {} | Cost: ${} USD | {} | Security: {} ",
        app.session_id, app.spent_usd, app.kv_cache_status, taint_badge
    ))
    .style(header_style)
    .block(
        Block::default()
            .borders(Borders::ALL)
            .title("Mosh Telemetry"),
    );
    frame.render_widget(telemetry, outer[0]);

    // Middle split: Transcript left vs Recon + Worlds right
    let mid = Layout::default()
        .direction(Direction::Horizontal)
        .constraints([Constraint::Percentage(55), Constraint::Percentage(45)])
        .split(outer[1]);

    let right = Layout::default()
        .direction(Direction::Vertical)
        .constraints([Constraint::Percentage(60), Constraint::Percentage(40)])
        .split(mid[1]);

    // Panel 1: Transcript Stream
    let t_border = border_style(app.focus == ActivePanel::Transcript);
    let ev_items: Vec<ListItem<'_>> = if app.events.is_empty() {
        vec![ListItem::new(Line::from("No events recorded yet."))]
    } else {
        app.events
            .iter()
            .map(|e| ListItem::new(Line::from(format!("#{} [{}] {}", e.seq, e.kind, e.summary))))
            .collect()
    };
    let transcript = List::new(ev_items).block(
        Block::default()
            .borders(Borders::ALL)
            .border_style(t_border)
            .title("1. Session Stream"),
    );
    frame.render_widget(transcript, mid[0]);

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

    // Panel 3: Speculative Worlds & Claims
    let w_border = border_style(app.focus == ActivePanel::Worlds);
    let w_items: Vec<ListItem<'_>> = if app.worlds.is_empty() {
        vec![ListItem::new(Line::from("No open speculative worlds."))]
    } else {
        app.worlds
            .iter()
            .map(|w| ListItem::new(Line::from(format!("{} [{}]", w.world_id, w.status))))
            .collect()
    };
    let worlds = List::new(w_items).block(
        Block::default()
            .borders(Borders::ALL)
            .border_style(w_border)
            .title("3. Speculative Worlds"),
    );
    frame.render_widget(worlds, right[1]);

    // Panel 5: Input / Steer / Queue command bar
    let i_border = border_style(app.focus == ActivePanel::Input);
    let input_box = Paragraph::new(format!("> {}  [{}]", app.input_buf, app.status_line)).block(
        Block::default()
            .borders(Borders::ALL)
            .border_style(i_border)
            .title("5. Steer / Queue Prompt"),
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

/// Launches the interactive 5-panel Ratatui event loop connected to the Mosh daemon.
pub fn run_tui_loop(base_url: &str, session_id: &str) -> Result<(), MoshError> {
    let client = DaemonClient::new(base_url)?;
    let _ = client.ensure_session(session_id, session_id);
    let mut app = AppState::new(session_id);
    if let Ok(peek) = client.orient() {
        app.orient_peek = peek;
    }
    if let Ok(worlds) = client.list_worlds() {
        app.worlds = worlds;
    }
    if let Ok(evs) = client.list_events(session_id) {
        for ev in evs {
            app.push_event(ev);
        }
    }

    enable_raw_mode()?;
    let mut stdout = io::stdout();
    execute!(stdout, EnterAlternateScreen)?;
    let backend = CrosstermBackend::new(stdout);
    let mut terminal = Terminal::new(backend)?;

    let res = run_event_loop(&mut terminal, &client, &mut app);

    let _ = disable_raw_mode();
    let _ = execute!(terminal.backend_mut(), LeaveAlternateScreen);
    let _ = terminal.show_cursor();
    res
}

fn run_event_loop(
    terminal: &mut Terminal<CrosstermBackend<io::Stdout>>,
    client: &DaemonClient,
    app: &mut AppState,
) -> Result<(), MoshError> {
    loop {
        terminal.draw(|f| render_ui(f, app))?;
        if event::poll(Duration::from_millis(250))?
            && let Event::Key(key) = event::read()?
        {
            match key.code {
                KeyCode::Esc => break,
                KeyCode::Char('q') if app.focus != ActivePanel::Input => break,
                KeyCode::Tab => app.cycle_focus(),
                KeyCode::Backspace => {
                    let _ = app.input_buf.pop();
                }
                KeyCode::Enter => {
                    let raw = app.input_buf.trim().to_string();
                    app.input_buf.clear();
                    if !raw.is_empty() {
                        let (kind, body) = match raw.strip_prefix("/steer ") {
                            Some(rest) => ("steer", rest),
                            None => ("queue", raw.as_str()),
                        };
                        match client.post_inbox(&app.session_id, kind, "tui", body) {
                            Ok(item) => {
                                app.status_line = format!("Sent {kind} #{}", item.seq);
                            }
                            Err(e) => {
                                app.status_line = format!("Send failed: {e}");
                            }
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

    use crate::client::TurnEventDto;

    use super::*;

    #[test]
    fn renders_all_five_panels_cleanly() {
        let mut app = AppState::new("demo");
        app.events.push(TurnEventDto {
            session_id: "demo".into(),
            seq: 1,
            kind: "edit".into(),
            summary: "src/lib.rs".into(),
            tainted: false,
        });
        let backend = TestBackend::new(100, 30);
        let mut terminal = Terminal::new(backend).unwrap();
        terminal.draw(|f| render_ui(f, &app)).unwrap();
        let buffer_str: String = terminal
            .backend()
            .buffer()
            .content()
            .iter()
            .map(|c| c.symbol())
            .collect();
        assert!(buffer_str.contains("Mosh Telemetry"));
        assert!(buffer_str.contains("1. Session Stream"));
        assert!(buffer_str.contains("2. Recon Orient Map"));
        assert!(buffer_str.contains("3. Speculative Worlds"));
        assert!(buffer_str.contains("5. Steer / Queue Prompt"));
    }
}
