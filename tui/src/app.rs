//! Pure state reducer driving the Mosh TUI chat workbench without side effects.

use crate::client::{SessionMessageDto, SessionSummary, TurnEventDto, WorldDto};
use crate::sse::SseFrame;

/// Active focus panel inside Mosh's workbench UI.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ActivePanel {
    /// Panel 1: Readable wrapped Chat conversation (`You`, `Tool`, `Mosh`).
    Chat,
    /// Panel 2: Recon orientation map & impact summary.
    Orient,
    /// Panel 3: Speculative MoDB worlds & file claims.
    Worlds,
    /// Panel 5: Prompt / `/steer` command input bar.
    Input,
}

/// Pure application state rendered into Ratatui's panels.
#[derive(Debug, Clone)]
pub struct AppState {
    /// Daemon HTTP base URL (used for `/web` hint).
    pub daemon_url: String,
    /// Attached session identifier.
    pub session_id: String,
    /// Active model identifier shown in telemetry bar.
    pub model_id: String,
    /// Chronological persisted conversation messages.
    pub messages: Vec<SessionMessageDto>,
    /// Ordered turn events.
    pub events: Vec<TurnEventDto>,
    /// Current Recon PEEK orientation text.
    pub orient_peek: String,
    /// Active speculative worlds / projections.
    pub worlds: Vec<WorldDto>,
    /// Current exact-decimal cost readout.
    pub spent_usd: String,
    /// Cumulative input tokens.
    pub input_tokens: i64,
    /// Cumulative output tokens.
    pub output_tokens: i64,
    /// Cumulative cache-read tokens.
    pub cache_read_tokens: i64,
    /// KV-cache prefix stability indicator.
    pub kv_cache_status: String,
    /// Dynamic session taint badge (`CLEAN` or `TAINTED`).
    pub tainted: bool,
    /// True while background WHATWG SSE stream is attached.
    pub sse_connected: bool,
    /// True while a synchronous or multi-step turn is actively running.
    pub busy: bool,
    /// Prompt currently in-flight before `mosh_messages` reloads.
    pub pending_user_prompt: Option<String>,
    /// Lines scrolled upward from the bottom of the chat view (`0` = pinned to newest).
    pub scroll_from_bottom: u16,
    /// Current command input buffer.
    pub input_buf: String,
    /// Active UI focus panel.
    pub focus: ActivePanel,
    /// Non-blocking status notification line.
    pub status_line: String,
}

impl AppState {
    /// Initializes clean TUI state for `session_id`.
    #[must_use]
    pub fn new(session_id: &str) -> Self {
        Self {
            daemon_url: "http://127.0.0.1:7700".to_string(),
            session_id: session_id.to_string(),
            model_id: "claude-sonnet-4-5".to_string(),
            messages: Vec::new(),
            events: Vec::new(),
            orient_peek: "[PEEK ORIENTATION MAP]\nIndexing workspace...".to_string(),
            worlds: Vec::new(),
            spent_usd: "0.0000".to_string(),
            input_tokens: 0,
            output_tokens: 0,
            cache_read_tokens: 0,
            kv_cache_status: "KV:PINNED".to_string(),
            tainted: false,
            sse_connected: false,
            busy: false,
            pending_user_prompt: None,
            scroll_from_bottom: 0,
            input_buf: String::new(),
            focus: ActivePanel::Input,
            status_line: "Enter=send | /steer /index /web /quit | Up/Down=scroll | Tab=panel"
                .to_string(),
        }
    }

    /// Updates cost, token counters, and model name from a `SessionSummary`.
    pub fn apply_session(&mut self, sess: &SessionSummary) {
        if !sess.total_cost_usd.is_empty() {
            self.spent_usd.clone_from(&sess.total_cost_usd);
        }
        self.input_tokens = sess.total_input_tokens;
        self.output_tokens = sess.total_output_tokens;
        self.cache_read_tokens = sess.total_cache_read_tokens;
        if let Some(mid) = sess.model_id() {
            self.model_id = mid.to_string();
        }
    }

    /// Rotates focus deterministically across panels.
    pub fn cycle_focus(&mut self) {
        self.focus = match self.focus {
            ActivePanel::Chat => ActivePanel::Orient,
            ActivePanel::Orient => ActivePanel::Worlds,
            ActivePanel::Worlds => ActivePanel::Input,
            ActivePanel::Input => ActivePanel::Chat,
        };
    }

    /// Merges a received `TurnEventDto` idempotently (updating monotonic taint flag).
    pub fn push_event(&mut self, ev: TurnEventDto) {
        if ev.tainted {
            self.tainted = true;
        }
        if !self.events.iter().any(|existing| existing.seq == ev.seq) {
            self.events.push(ev);
        }
    }

    /// Applies one decoded WHATWG `SseFrame` cleanly into pure TUI state.
    pub fn apply_sse_frame(&mut self, frame: &SseFrame) {
        match frame.event.as_deref() {
            Some("mosh.turn") | None => {
                if let Ok(ev) = serde_json::from_str::<TurnEventDto>(&frame.data) {
                    self.push_event(ev);
                }
            }
            Some("mosh.turn.done") => {
                self.busy = false;
                self.pending_user_prompt = None;
                self.status_line = "Turn completed".to_string();
            }
            Some("mosh.inbox") => {
                self.status_line = "SSE: inbox message published".to_string();
            }
            Some("mosh.recon.indexed") => {
                self.status_line = "SSE: workspace Recon index updated".to_string();
            }
            Some("mosh.world.landed") => {
                self.status_line = "SSE: speculative world landed".to_string();
            }
            Some("mosh.world.dropped") => {
                self.status_line = "SSE: speculative world dropped".to_string();
            }
            Some(other) => {
                self.status_line = format!("SSE event: {other}");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reducer_cycles_focus_and_tracks_taint_monotonically() {
        let mut app = AppState::new("s1");
        assert!(!app.tainted);
        app.push_event(TurnEventDto {
            session_id: "s1".into(),
            seq: 1,
            kind: "mcp_call".into(),
            summary: "web fetch".into(),
            tainted: true,
        });
        assert!(app.tainted);
        app.cycle_focus();
        assert_eq!(app.focus, ActivePanel::Chat);
    }

    #[test]
    fn apply_sse_frame_handles_turn_both_taint_keys_and_status_events() {
        let mut app = AppState::new("s2");
        app.apply_sse_frame(&SseFrame {
            id: Some("1".into()),
            event: Some("mosh.turn".into()),
            data: "{\"session_id\":\"s2\",\"seq\":1,\"kind\":\"edit\",\"summary\":\"src/a.mo\",\"tainted\":true}".into(),
        });
        assert_eq!(app.events.len(), 1);
        assert!(app.tainted);

        app.apply_sse_frame(&SseFrame {
            id: Some("2".into()),
            event: Some("mosh.turn".into()),
            data: "{\"seq\":2,\"kind\":\"verify_pass\",\"summary\":\"ok\",\"tainted?\":false}"
                .into(),
        });
        assert_eq!(app.events.len(), 2);

        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.inbox".into()),
            data: "{}".into(),
        });
        assert!(app.status_line.contains("inbox"));

        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.recon.indexed".into()),
            data: "{}".into(),
        });
        assert!(app.status_line.contains("Recon"));

        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.world.landed".into()),
            data: "{}".into(),
        });
        assert!(app.status_line.contains("landed"));
    }
}
