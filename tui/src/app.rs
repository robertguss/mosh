//! Pure state reducer driving the Mosh TUI chat workbench without side effects.

use serde_json::Value;

use crate::client::{
    CompleteReplyDto, DelegationDto, ExtensionDto, McpServerDto, SessionMessageDto, SessionSummary,
    SpeculationDto, TurnEventDto, WorldDto,
};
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

/// Live in-flight tool execution telemetry displayed in Panel 1 during turns.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LiveToolStatus {
    /// Model-issued tool call ID.
    pub call_id: String,
    /// Tool name (`orient`, `symbol`, `edit`, ...).
    pub name: String,
    /// Short JSON argument preview.
    pub args_preview: String,
    /// Whether tool execution finished.
    pub done: bool,
    /// Whether completed tool execution succeeded.
    pub ok: bool,
    /// Short result preview once `done == true`.
    pub summary: String,
}

/// Interactive `/sessions` picker modal state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionsPickerState {
    /// Available persisted sessions loaded from daemon.
    pub items: Vec<SessionSummary>,
    /// Currently highlighted index inside `items`.
    pub selected: usize,
}

/// Interactive confirmation modal triggered by `WaitingApproval` / `mosh.approval.requested`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApprovalModalState {
    /// Approval request ID (`appr_...`).
    pub approval_id: String,
    /// Gated tool name (`shell`, `edit`, `world`, `mcp`).
    pub tool_name: String,
    /// Risk tier (`medium`, `high`).
    pub risk_level: String,
    /// Human-readable operation summary.
    pub risk_reason: String,
    /// Short argument preview.
    pub args_preview: String,
}

/// Scrollable unified diff viewer modal state (`/diff` or Panel 3 `v`/`Enter`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiffModalState {
    /// Modal border title.
    pub title: String,
    /// Unified diff body lines.
    pub diff_text: String,
    /// Vertical line scroll offset.
    pub scroll: u16,
    /// Optional speculative world ID (enables `l`=Land, `d`=Drop shortcuts).
    pub world_id: Option<String>,
    /// Optional owning speculation ID for sibling cleanup on Land.
    pub spec_id: Option<String>,
    /// Optional checkpoint ID (enables `u`=Undo shortcut).
    pub checkpoint_id: Option<String>,
}

/// Interactive `/mcp` server list & SHA-256 pinning modal state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct McpModalState {
    /// Server entries loaded from `/api/mcp/servers`.
    pub servers: Vec<McpServerDto>,
    /// Currently highlighted index inside `servers`.
    pub selected: usize,
}

/// Interactive `/ext` verifiable extension manager modal state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExtModalState {
    /// Registered extensions loaded from `/api/extensions`.
    pub extensions: Vec<ExtensionDto>,
    /// Currently highlighted index inside `extensions`.
    pub selected: usize,
}

/// Scrollable live LSP / Uniform compiler diagnostics modal state (`/diagnostics [path]`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiagnosticsModalState {
    /// Modal border title.
    pub title: String,
    /// Rendered diagnostic report lines.
    pub body: String,
    /// Vertical line scroll offset.
    pub scroll: u16,
    /// Optional queried path for `r`=refresh.
    pub path: Option<String>,
}

/// Single `/` command or `@file`/`@symbol` completion suggestion.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CompletionItem {
    /// Primary display label.
    pub label: String,
    /// Text inserted into the prompt on `Tab`/`Enter`.
    pub insert_text: String,
    /// Secondary hint/location text.
    pub detail: String,
}

/// Floating autocomplete popup anchored above Panel 5 Input.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CompletionState {
    /// Unicode scalar start offset inside `input_buf` replaced on accept.
    pub prefix_start: usize,
    /// Ranked candidate items.
    pub items: Vec<CompletionItem>,
    /// Highlighted candidate index.
    pub selected: usize,
}

const SLASH_COMMANDS: [(&str, &str); 17] = [
    ("/help", "Show keybindings and slash commands"),
    (
        "/diff",
        "Inspect latest checkpoint or staged git diff (/diff staged)",
    ),
    (
        "/diagnostics",
        "Inspect live LSP / Uniform compiler diagnostics (/diagnostics [path])",
    ),
    ("/status", "Show compact git working tree status"),
    ("/compact", "Fold older completed turns with 0-LLM Folio"),
    ("/cost", "Show exact USD cost & KV cache savings breakdown"),
    (
        "/delegations",
        "Inspect child sub-agent delegation tree and budgets",
    ),
    (
        "/speculate",
        "Run parallel speculative branches (/speculate <task>)",
    ),
    (
        "/mcp",
        "Inspect & SHA-256 approve configured .mosh/mcp.json servers",
    ),
    (
        "/ext",
        "Inspect, approve, or disable verifiable Mo extensions",
    ),
    (
        "/steer",
        "Inject mid-turn steering note (/steer <instruction>)",
    ),
    ("/undo", "Rollback latest Tier-1 edit checkpoint"),
    ("/index", "Re-crawl workspace into Recon-in-MoDB"),
    (
        "/model",
        "Switch provider/model (/model <provider> <model>)",
    ),
    ("/sessions", "Open persisted session picker"),
    ("/clear", "Start a fresh session"),
    ("/quit", "Exit Mosh TUI"),
];

/// Pure application state rendered into Ratatui's panels.
#[derive(Debug, Clone)]
pub struct AppState {
    /// Daemon HTTP base URL (used for `/web` hint).
    pub daemon_url: String,
    /// Attached session identifier.
    pub session_id: String,
    /// Active provider identifier (`anthropic`, `gemini`, `openai-compat`).
    pub provider_id: String,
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
    /// Selected row index inside Panel 3 Worlds.
    pub selected_world: usize,
    /// Current exact-decimal cost readout.
    pub spent_usd: String,
    /// Cumulative input tokens.
    pub input_tokens: i64,
    /// Cumulative output tokens.
    pub output_tokens: i64,
    /// Cumulative cache-read tokens.
    pub cache_read_tokens: i64,
    /// Cumulative cache-write tokens.
    pub cache_write_tokens: i64,
    /// KV-cache prefix stability indicator.
    pub kv_cache_status: String,
    /// Dynamic session taint badge (`CLEAN` or `TAINTED`).
    pub tainted: bool,
    /// True while background WHATWG SSE stream is attached.
    pub sse_connected: bool,
    /// True while a synchronous or multi-step turn is actively running.
    pub busy: bool,
    /// True while cooperative cancellation has been sent for the active turn.
    pub cancelling: bool,
    /// Whether `--yes` auto-approve mode is enabled for non-security gates.
    pub auto_approve: bool,
    /// Prompt currently in-flight before `mosh_messages` reloads.
    pub pending_user_prompt: Option<String>,
    /// Live streamed assistant tokens accumulated during an active step.
    pub streaming_buf: String,
    /// Live in-flight & completed tool calls during the active turn.
    pub active_tools: Vec<LiveToolStatus>,
    /// Lines scrolled upward from the bottom of the chat view (`0` = pinned to newest).
    pub scroll_from_bottom: u16,
    /// Current multi-line command input buffer.
    pub input_buf: String,
    /// Unicode scalar (`char`) offset of the cursor inside `input_buf`.
    pub input_cursor: usize,
    /// Previously submitted prompts for Up/Down history recall.
    pub input_history: Vec<String>,
    /// Active history cursor (`None` when editing fresh input).
    pub history_idx: Option<usize>,
    /// Optional interactive `/sessions` modal overlay.
    pub sessions_modal: Option<SessionsPickerState>,
    /// Optional interactive `WaitingApproval` confirmation modal.
    pub pending_approval: Option<ApprovalModalState>,
    /// Optional scrollable unified diff modal.
    pub diff_modal: Option<DiffModalState>,
    /// Optional interactive `/mcp` approval modal.
    pub mcp_modal: Option<McpModalState>,
    /// Optional interactive `/ext` verifiable extension modal.
    pub ext_modal: Option<ExtModalState>,
    /// Optional scrollable `/diagnostics` modal.
    pub diagnostics_modal: Option<DiagnosticsModalState>,
    /// Optional `/` or `@` autocomplete popup.
    pub completion: Option<CompletionState>,
    /// Latest coordinated `/speculate` run status for this session.
    pub active_speculation: Option<SpeculationDto>,
    /// Scoped child sub-agent delegations for this session.
    pub delegations: Vec<DelegationDto>,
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
            provider_id: "anthropic".to_string(),
            model_id: "claude-sonnet-4-5".to_string(),
            messages: Vec::new(),
            events: Vec::new(),
            orient_peek: "[PEEK ORIENTATION MAP]\nIndexing workspace...".to_string(),
            worlds: Vec::new(),
            selected_world: 0,
            spent_usd: "0.0000".to_string(),
            input_tokens: 0,
            output_tokens: 0,
            cache_read_tokens: 0,
            cache_write_tokens: 0,
            kv_cache_status: "KV:PINNED".to_string(),
            tainted: false,
            sse_connected: false,
            busy: false,
            cancelling: false,
            auto_approve: false,
            pending_user_prompt: None,
            streaming_buf: String::new(),
            active_tools: Vec::new(),
            scroll_from_bottom: 0,
            input_buf: String::new(),
            input_cursor: 0,
            input_history: Vec::new(),
            history_idx: None,
            sessions_modal: None,
            pending_approval: None,
            diff_modal: None,
            mcp_modal: None,
            ext_modal: None,
            diagnostics_modal: None,
            completion: None,
            active_speculation: None,
            delegations: Vec::new(),
            focus: ActivePanel::Input,
            status_line: "Enter=send | Esc=cancel | /help /diff /cost /compact /speculate /mcp"
                .to_string(),
        }
    }

    /// Computes rounded prompt-cache read hit ratio percentage (`0..=100`).
    #[must_use]
    pub fn cache_hit_pct(&self) -> i64 {
        let total_in = self.input_tokens + self.cache_read_tokens + self.cache_write_tokens;
        if total_in <= 0 {
            0
        } else {
            (self.cache_read_tokens * 100) / total_in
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
        self.cache_write_tokens = sess.total_cache_write_tokens;
        if let Some(mid) = sess.model_id() {
            self.model_id = mid.to_string();
        }
        if let Some(prov) = sess
            .config
            .get("root_model")
            .and_then(|m| m.get("provider"))
            .and_then(Value::as_str)
        {
            self.provider_id = prov.to_string();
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

    /// Clamps `input_cursor` to `input_buf.chars().count()`.
    #[must_use]
    pub fn char_count(&self) -> usize {
        self.input_buf.chars().count()
    }

    /// Translates a char offset into a UTF-8 byte index in `input_buf`.
    #[must_use]
    pub fn char_to_byte_idx(&self, char_idx: usize) -> usize {
        self.input_buf
            .char_indices()
            .nth(char_idx)
            .map_or(self.input_buf.len(), |(idx, _)| idx)
    }

    /// Replaces the full input buffer and moves cursor to the end.
    pub fn set_input(&mut self, text: &str) {
        self.input_buf = text.to_string();
        self.input_cursor = self.char_count();
    }

    /// Inserts one character at `input_cursor` without breaking UTF-8 boundaries.
    pub fn insert_char(&mut self, c: char) {
        let clamped = self.input_cursor.min(self.char_count());
        let byte_idx = self.char_to_byte_idx(clamped);
        self.input_buf.insert(byte_idx, c);
        self.input_cursor = clamped + 1;
        self.history_idx = None;
    }

    /// Inserts a multi-line or pasted string cleanly at `input_cursor` (normalizing `\r\n`).
    pub fn insert_str(&mut self, text: &str) {
        let normalized = text.replace("\r\n", "\n").replace('\r', "\n");
        let clamped = self.input_cursor.min(self.char_count());
        let byte_idx = self.char_to_byte_idx(clamped);
        self.input_buf.insert_str(byte_idx, &normalized);
        self.input_cursor = clamped + normalized.chars().count();
        self.history_idx = None;
    }

    /// Inserts a newline at `input_cursor` for multi-line prompts.
    pub fn insert_newline(&mut self) {
        self.insert_char('\n');
    }

    /// Detects an active `/` command or `@file`/`@symbol` completion token immediately before cursor.
    #[must_use]
    pub fn current_completion_trigger(&self) -> Option<(usize, String)> {
        let clamped = self.input_cursor.min(self.char_count());
        let chars: Vec<char> = self.input_buf.chars().take(clamped).collect();
        if chars.first().copied() == Some('/') && !chars.iter().any(|c| c.is_whitespace()) {
            return Some((0, chars.into_iter().collect()));
        }
        let mut start = chars.len();
        while start > 0 && !chars[start - 1].is_whitespace() {
            start -= 1;
        }
        if start < chars.len() && chars[start] == '@' {
            let tok: String = chars[start..].iter().collect();
            return Some((start, tok));
        }
        None
    }

    /// Filters built-in slash commands into the floating completion popup.
    pub fn open_slash_completion(&mut self, prefix: &str) {
        let low = prefix.to_ascii_lowercase();
        let items: Vec<CompletionItem> = SLASH_COMMANDS
            .iter()
            .filter(|(cmd, _)| cmd.starts_with(&low))
            .map(|(cmd, desc)| CompletionItem {
                label: (*cmd).to_string(),
                insert_text: (*cmd).to_string(),
                detail: (*desc).to_string(),
            })
            .collect();
        if items.is_empty() {
            self.completion = None;
        } else {
            self.completion = Some(CompletionState {
                prefix_start: 0,
                items,
                selected: 0,
            });
        }
    }

    /// Populates `@file` / `@symbol` autocomplete suggestions returned by `GET /api/complete`.
    pub fn set_remote_completion(&mut self, prefix_start: usize, reply: &CompleteReplyDto) {
        let mut items = Vec::new();
        for f in &reply.files {
            items.push(CompletionItem {
                label: format!("@{f}"),
                insert_text: format!("@{f}"),
                detail: "file".to_string(),
            });
        }
        for s in &reply.symbols {
            items.push(CompletionItem {
                label: format!("@{}", s.name),
                insert_text: format!("@{}", s.name),
                detail: format!("{} {}:{}", s.kind, s.file, s.line),
            });
        }
        if items.is_empty() {
            self.completion = None;
        } else {
            self.completion = Some(CompletionState {
                prefix_start,
                items,
                selected: 0,
            });
        }
    }

    /// Applies the highlighted completion candidate at `[prefix_start..input_cursor]` cleanly.
    pub fn apply_selected_completion(&mut self) -> bool {
        let Some(comp) = self.completion.take() else {
            return false;
        };
        let Some(item) = comp.items.get(comp.selected) else {
            return false;
        };
        let clamped_end = self.input_cursor.min(self.char_count());
        let start_char = comp.prefix_start.min(clamped_end);
        let b_start = self.char_to_byte_idx(start_char);
        let b_end = self.char_to_byte_idx(clamped_end);
        let mut replacement = item.insert_text.clone();
        if !replacement.ends_with(' ') {
            replacement.push(' ');
        }
        let rep_chars = replacement.chars().count();
        self.input_buf.replace_range(b_start..b_end, &replacement);
        self.input_cursor = start_char + rep_chars;
        self.history_idx = None;
        true
    }

    /// Deletes the character immediately before `input_cursor`.
    pub fn backspace(&mut self) {
        let clamped = self.input_cursor.min(self.char_count());
        if clamped == 0 {
            self.input_cursor = 0;
            return;
        }
        let start = self.char_to_byte_idx(clamped - 1);
        let end = self.char_to_byte_idx(clamped);
        self.input_buf.replace_range(start..end, "");
        self.input_cursor = clamped - 1;
        self.history_idx = None;
    }

    /// Deletes the character at `input_cursor` (`Delete` key).
    pub fn delete_char(&mut self) {
        let count = self.char_count();
        let clamped = self.input_cursor.min(count);
        if clamped >= count {
            return;
        }
        let start = self.char_to_byte_idx(clamped);
        let end = self.char_to_byte_idx(clamped + 1);
        self.input_buf.replace_range(start..end, "");
        self.input_cursor = clamped;
        self.history_idx = None;
    }

    /// Moves `input_cursor` left by one Unicode scalar.
    pub fn move_left(&mut self) {
        let clamped = self.input_cursor.min(self.char_count());
        self.input_cursor = clamped.saturating_sub(1);
    }

    /// Moves `input_cursor` right by one Unicode scalar.
    pub fn move_right(&mut self) {
        let count = self.char_count();
        self.input_cursor = (self.input_cursor + 1).min(count);
    }

    /// Moves `input_cursor` to the start of input (`Home` / `Ctrl+A`).
    pub fn move_home(&mut self) {
        self.input_cursor = 0;
    }

    /// Moves `input_cursor` to the end of input (`End` / `Ctrl+E`).
    pub fn move_end(&mut self) {
        self.input_cursor = self.char_count();
    }

    /// Deletes the previous whitespace-delimited word before `input_cursor` (`Ctrl+W`).
    pub fn delete_word_left(&mut self) {
        let clamped = self.input_cursor.min(self.char_count());
        if clamped == 0 {
            return;
        }
        let chars: Vec<char> = self.input_buf.chars().take(clamped).collect();
        let mut idx = chars.len();
        while idx > 0 && chars[idx - 1].is_whitespace() {
            idx -= 1;
        }
        while idx > 0 && !chars[idx - 1].is_whitespace() {
            idx -= 1;
        }
        let start = self.char_to_byte_idx(idx);
        let end = self.char_to_byte_idx(clamped);
        self.input_buf.replace_range(start..end, "");
        self.input_cursor = idx;
        self.history_idx = None;
    }

    /// Clears text from the start of input up to `input_cursor` (`Ctrl+U`).
    pub fn clear_to_line_start(&mut self) {
        let clamped = self.input_cursor.min(self.char_count());
        if clamped == 0 {
            return;
        }
        let end = self.char_to_byte_idx(clamped);
        self.input_buf.replace_range(0..end, "");
        self.input_cursor = 0;
        self.history_idx = None;
    }

    /// Records a submitted non-empty prompt into history (deduplicating consecutive entries).
    pub fn push_history(&mut self, entry: &str) {
        let trimmed = entry.trim();
        if trimmed.is_empty() {
            return;
        }
        if self.input_history.last().map(String::as_str) != Some(trimmed) {
            self.input_history.push(trimmed.to_string());
        }
        self.history_idx = None;
    }

    /// Recalls older prompt from `input_history`.
    pub fn history_prev(&mut self) {
        if self.input_history.is_empty() {
            return;
        }
        let next_idx = match self.history_idx {
            None => self.input_history.len() - 1,
            Some(i) => i.saturating_sub(1),
        };
        self.history_idx = Some(next_idx);
        if let Some(item) = self.input_history.get(next_idx).cloned() {
            self.set_input(&item);
        }
    }

    /// Recalls newer prompt from `input_history`, clearing when past newest.
    pub fn history_next(&mut self) {
        let Some(cur) = self.history_idx else {
            return;
        };
        if cur + 1 < self.input_history.len() {
            let next_idx = cur + 1;
            self.history_idx = Some(next_idx);
            if let Some(item) = self.input_history.get(next_idx).cloned() {
                self.set_input(&item);
            }
        } else {
            self.history_idx = None;
            self.set_input("");
        }
    }

    /// Clears `input_buf` and returns its trimmed string, resetting cursor.
    pub fn take_input(&mut self) -> String {
        let out = self.input_buf.trim().to_string();
        self.input_buf.clear();
        self.input_cursor = 0;
        self.history_idx = None;
        out
    }

    /// Computes `(row, col)` character coordinates of `input_cursor` inside `input_buf`.
    #[must_use]
    pub fn cursor_row_col(&self) -> (usize, usize) {
        let clamped = self.input_cursor.min(self.char_count());
        let mut row = 0usize;
        let mut col = 0usize;
        for ch in self.input_buf.chars().take(clamped) {
            if ch == '\n' {
                row += 1;
                col = 0;
            } else {
                col += 1;
            }
        }
        (row, col)
    }

    /// Inserts or updates a child delegation record cleanly in insertion order.
    pub fn upsert_delegation(&mut self, del: DelegationDto) {
        if del.tainted {
            self.tainted = true;
        }
        if let Some(existing) = self.delegations.iter_mut().find(|d| d.id == del.id) {
            *existing = del;
        } else {
            self.delegations.push(del);
        }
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
            Some("mosh.token.delta") => {
                if let Ok(v) = serde_json::from_str::<Value>(&frame.data)
                    && let Some(delta) = v.get("delta").and_then(Value::as_str)
                {
                    self.streaming_buf.push_str(delta);
                }
            }
            Some("mosh.tool.start") => {
                if let Ok(v) = serde_json::from_str::<Value>(&frame.data) {
                    let call_id = v
                        .get("call_id")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    let name = v
                        .get("name")
                        .and_then(Value::as_str)
                        .unwrap_or("tool")
                        .to_string();
                    let args_preview = v
                        .get("args_preview")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    self.active_tools.push(LiveToolStatus {
                        call_id,
                        name: name.clone(),
                        args_preview,
                        done: false,
                        ok: true,
                        summary: String::new(),
                    });
                    self.status_line = format!("Running tool: {name}...");
                }
            }
            Some("mosh.tool.done") => {
                if let Ok(v) = serde_json::from_str::<Value>(&frame.data) {
                    let call_id = v.get("call_id").and_then(Value::as_str).unwrap_or("");
                    let name = v.get("name").and_then(Value::as_str).unwrap_or("tool");
                    let ok = v.get("ok").and_then(Value::as_bool).unwrap_or(true);
                    let tainted = v.get("tainted").and_then(Value::as_bool).unwrap_or(false);
                    let summary = v
                        .get("summary")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    if tainted {
                        self.tainted = true;
                    }
                    if let Some(entry) = self
                        .active_tools
                        .iter_mut()
                        .rev()
                        .find(|t| (!call_id.is_empty() && t.call_id == call_id) || !t.done)
                    {
                        entry.done = true;
                        entry.ok = ok;
                        entry.summary.clone_from(&summary);
                    } else {
                        self.active_tools.push(LiveToolStatus {
                            call_id: call_id.to_string(),
                            name: name.to_string(),
                            args_preview: String::new(),
                            done: true,
                            ok,
                            summary,
                        });
                    }
                }
            }
            Some("mosh.governance.loaded") => {
                if let Ok(v) = serde_json::from_str::<Value>(&frame.data)
                    && let Some(arr) = v.get("files").and_then(Value::as_array)
                {
                    let names: Vec<&str> = arr.iter().filter_map(Value::as_str).collect();
                    if !names.is_empty() {
                        self.status_line = format!("Auto-loaded governance: {}", names.join(", "));
                    }
                }
            }
            Some("mosh.step.done") => {
                if let Ok(v) = serde_json::from_str::<Value>(&frame.data) {
                    if let Some(spent) = v.get("spent_usd").and_then(Value::as_str) {
                        self.spent_usd = spent.to_string();
                    }
                    if let Some(n) = v.get("input_tokens").and_then(Value::as_i64) {
                        self.input_tokens = n;
                    }
                    if let Some(n) = v.get("output_tokens").and_then(Value::as_i64) {
                        self.output_tokens = n;
                    }
                    if let Some(n) = v.get("cache_read_tokens").and_then(Value::as_i64) {
                        self.cache_read_tokens = n;
                    }
                    if let Some(n) = v.get("cache_write_tokens").and_then(Value::as_i64) {
                        self.cache_write_tokens = n;
                    }
                }
                self.streaming_buf.clear();
            }
            Some("mosh.session.updated") => {
                if let Ok(sess) = serde_json::from_str::<SessionSummary>(&frame.data) {
                    self.apply_session(&sess);
                    self.status_line = format!("Model updated: {}", self.model_id);
                }
            }
            Some("mosh.checkpoint.undone") => {
                if let Ok(v) = serde_json::from_str::<Value>(&frame.data)
                    && let Some(msg) = v.get("message").and_then(Value::as_str)
                {
                    self.status_line = msg.to_string();
                }
            }
            Some("mosh.approval.requested") => {
                if let Ok(v) = serde_json::from_str::<Value>(&frame.data) {
                    let approval_id = v
                        .get("approval_id")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    let tool_name = v
                        .get("tool_name")
                        .and_then(Value::as_str)
                        .unwrap_or("tool")
                        .to_string();
                    let risk_level = v
                        .get("risk_level")
                        .and_then(Value::as_str)
                        .unwrap_or("high")
                        .to_string();
                    let risk_reason = v
                        .get("risk_reason")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    let args_preview = v
                        .get("args_preview")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    self.busy = false;
                    self.cancelling = false;
                    self.status_line = format!("Approval required for {tool_name} [y/a/n]");
                    self.pending_approval = Some(ApprovalModalState {
                        approval_id,
                        tool_name,
                        risk_level,
                        risk_reason,
                        args_preview,
                    });
                }
            }
            Some("mosh.approval.decided") => {
                self.pending_approval = None;
                if let Ok(v) = serde_json::from_str::<Value>(&frame.data) {
                    let dec = v.get("decision").and_then(Value::as_str).unwrap_or("");
                    let tool = v.get("tool_name").and_then(Value::as_str).unwrap_or("");
                    self.status_line = format!("Approval decided ({dec}) for {tool}");
                }
            }
            Some("mosh.turn.cancelling") => {
                self.cancelling = true;
                self.status_line = "Cancelling active turn...".to_string();
            }
            Some("mosh.turn.cancelled") => {
                self.busy = false;
                self.cancelling = false;
                self.pending_user_prompt = None;
                self.streaming_buf.clear();
                self.active_tools.clear();
                self.status_line = "Turn cancelled.".to_string();
            }
            Some("mosh.steer.applied") => {
                if let Ok(v) = serde_json::from_str::<Value>(&frame.data)
                    && let Some(prev) = v.get("preview").and_then(Value::as_str)
                {
                    self.status_line = format!("Steer injected mid-turn: {prev}");
                }
            }
            Some("mosh.folio.folded") => {
                if let Ok(v) = serde_json::from_str::<Value>(&frame.data) {
                    let fid = v.get("folio_id").and_then(Value::as_str).unwrap_or("folio");
                    self.status_line = format!("Context folded cleanly ({fid})");
                }
            }
            Some("mosh.speculate.updated") => {
                if let Ok(v) = serde_json::from_str::<Value>(&frame.data) {
                    if let Some(spec_val) = v.get("speculation")
                        && let Ok(spec) = serde_json::from_value::<SpeculationDto>(spec_val.clone())
                    {
                        self.active_speculation = Some(spec);
                    }
                    let wid = v.get("world_id").and_then(Value::as_str).unwrap_or("");
                    let st = v.get("status").and_then(Value::as_str).unwrap_or("updated");
                    self.status_line = if wid.is_empty() {
                        "Speculative branches updated".to_string()
                    } else {
                        format!("Speculate {wid}: {st}")
                    };
                }
            }
            Some("mosh.delegation.started") => {
                if let Ok(del) = serde_json::from_str::<DelegationDto>(&frame.data) {
                    self.status_line = format!("Delegated {} ({})", del.role, del.id);
                    self.upsert_delegation(del);
                }
            }
            Some("mosh.delegation.completed") => {
                if let Ok(del) = serde_json::from_str::<DelegationDto>(&frame.data) {
                    self.status_line =
                        format!("Delegation {} [{} | ${}]", del.id, del.status, del.cost_usd);
                    self.upsert_delegation(del);
                }
            }
            Some("mosh.turn.done") => {
                self.busy = false;
                self.cancelling = false;
                self.pending_user_prompt = None;
                self.streaming_buf.clear();
                self.active_tools.clear();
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
            Some("mosh.extension.updated") => {
                if let Ok(ext) = serde_json::from_str::<ExtensionDto>(&frame.data) {
                    let st_label = if ext.active {
                        "active"
                    } else if ext.approved {
                        "disabled"
                    } else {
                        "pending"
                    };
                    self.status_line = format!("Extension {} ({st_label})", ext.id);
                    if let Some(ref mut modal) = self.ext_modal {
                        if let Some(existing) = modal.extensions.iter_mut().find(|e| e.id == ext.id)
                        {
                            *existing = ext;
                        } else {
                            modal.extensions.push(ext);
                        }
                    }
                } else {
                    self.status_line = "SSE: Extension registry updated".to_string();
                }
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
    fn apply_sse_frame_handles_streaming_tokens_tools_and_step_telemetry() {
        let mut app = AppState::new("s2");
        app.busy = true;

        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.token.delta".into()),
            data: "{\"session_id\":\"s2\",\"step\":1,\"delta\":\"Hello \"}".into(),
        });
        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.token.delta".into()),
            data: "{\"session_id\":\"s2\",\"step\":1,\"delta\":\"world!\"}".into(),
        });
        assert_eq!(app.streaming_buf, "Hello world!");

        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.tool.start".into()),
            data: "{\"call_id\":\"c1\",\"name\":\"edit\",\"args_preview\":\"src/a.mo\"}".into(),
        });
        assert_eq!(app.active_tools.len(), 1);
        assert!(!app.active_tools[0].done);

        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.tool.done".into()),
            data: "{\"call_id\":\"c1\",\"name\":\"edit\",\"ok\":true,\"tainted\":false,\"summary\":\"edited src/a.mo\"}".into(),
        });
        assert!(app.active_tools[0].done);
        assert_eq!(app.active_tools[0].summary, "edited src/a.mo");

        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.governance.loaded".into()),
            data: "{\"files\":[\"AGENTS.md\"]}".into(),
        });
        assert!(app.status_line.contains("AGENTS.md"));

        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.step.done".into()),
            data: "{\"spent_usd\":\"0.0123\",\"input_tokens\":1200,\"output_tokens\":45,\"cache_read_tokens\":1024}".into(),
        });
        assert_eq!(app.spent_usd, "0.0123");
        assert_eq!(app.cache_read_tokens, 1024);
        assert!(app.streaming_buf.is_empty());

        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.turn.done".into()),
            data: "{}".into(),
        });
        assert!(!app.busy);
        assert!(app.active_tools.is_empty());
    }

    #[test]
    fn cursor_editing_utf8_multiline_and_history_work_without_panics() {
        let mut app = AppState::new("ed");
        app.insert_char('h');
        app.insert_char('é');
        app.insert_char('y');
        assert_eq!(app.input_buf, "héy");
        assert_eq!(app.input_cursor, 3);

        app.move_left();
        app.insert_char('!');
        assert_eq!(app.input_buf, "hé!y");
        app.backspace();
        assert_eq!(app.input_buf, "héy");
        app.move_home();
        app.delete_char();
        assert_eq!(app.input_buf, "éy");
        app.move_end();
        app.insert_char(' ');
        app.insert_char('z');
        app.delete_word_left();
        assert_eq!(app.input_buf, "éy ");
        app.clear_to_line_start();
        assert_eq!(app.input_buf, "");

        app.push_history("first prompt");
        app.push_history("second prompt");
        app.history_prev();
        assert_eq!(app.input_buf, "second prompt");
        app.history_prev();
        assert_eq!(app.input_buf, "first prompt");
        app.history_next();
        assert_eq!(app.input_buf, "second prompt");
        app.history_next();
        assert_eq!(app.input_buf, "");

        app.insert_char('a');
        app.insert_newline();
        app.insert_char('b');
        app.insert_char('c');
        assert_eq!(app.cursor_row_col(), (1, 2));
    }

    #[test]
    fn paste_completion_cache_pct_and_v03_sse_events_work_cleanly() {
        let mut app = AppState::new("v03");
        app.input_tokens = 300;
        app.cache_read_tokens = 600;
        app.cache_write_tokens = 100;
        assert_eq!(app.cache_hit_pct(), 60);

        app.insert_str("line1\r\n/di");
        assert_eq!(app.input_buf, "line1\n/di");
        app.set_input("/co");
        assert_eq!(
            app.current_completion_trigger(),
            Some((0, "/co".to_string()))
        );
        app.open_slash_completion("/co");
        assert!(app.completion.is_some());
        assert!(app.apply_selected_completion());
        assert_eq!(app.input_buf, "/compact ");

        app.set_input("check @src");
        assert_eq!(
            app.current_completion_trigger(),
            Some((6, "@src".to_string()))
        );
        app.set_remote_completion(
            6,
            &CompleteReplyDto {
                query: "src".into(),
                files: vec!["src/main.mo".into()],
                symbols: Vec::new(),
            },
        );
        assert!(app.apply_selected_completion());
        assert_eq!(app.input_buf, "check @src/main.mo ");

        app.busy = true;
        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.approval.requested".into()),
            data: r#"{"approval_id":"a1","tool_name":"shell","risk_level":"high","risk_reason":"run ls","args_preview":"{}"}"#.into(),
        });
        assert!(!app.busy);
        assert_eq!(
            app.pending_approval
                .as_ref()
                .map(|m| m.approval_id.as_str()),
            Some("a1")
        );

        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.approval.decided".into()),
            data: r#"{"approval_id":"a1","decision":"allowed_once","tool_name":"shell"}"#.into(),
        });
        assert!(app.pending_approval.is_none());

        app.busy = true;
        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.turn.cancelling".into()),
            data: "{}".into(),
        });
        assert!(app.cancelling);
        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.turn.cancelled".into()),
            data: "{}".into(),
        });
        assert!(!app.busy);
        assert!(!app.cancelling);

        // v0.4.0 delegation & extension SSE updates + /ext /diagnostics completions
        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.delegation.started".into()),
            data: r#"{"id":"del_9","role":"research","prompt":"audit","status":"running","cost_usd":"0"}"#.into(),
        });
        assert_eq!(app.delegations.len(), 1);
        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.delegation.completed".into()),
            data: r#"{"id":"del_9","role":"research","prompt":"audit","status":"completed","summary":"ok","cost_usd":"0.12","tainted?":true}"#.into(),
        });
        assert_eq!(app.delegations[0].status, "completed");
        assert!(app.delegations[0].tainted);

        app.ext_modal = Some(ExtModalState {
            extensions: Vec::new(),
            selected: 0,
        });
        app.apply_sse_frame(&SseFrame {
            id: None,
            event: Some("mosh.extension.updated".into()),
            data: r#"{"id":"sum_ext","module_path":"ext/sum.mo","sha256":"abc","approved?":true,"active?":true}"#.into(),
        });
        assert_eq!(app.ext_modal.as_ref().map(|m| m.extensions.len()), Some(1));
        app.open_slash_completion("/e");
        assert!(
            app.completion
                .as_ref()
                .is_some_and(|c| c.items.iter().any(|i| i.insert_text == "/ext"))
        );
        app.open_slash_completion("/di");
        assert!(
            app.completion
                .as_ref()
                .is_some_and(|c| c.items.iter().any(|i| i.insert_text == "/diagnostics"))
        );
    }
}
