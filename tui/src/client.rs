//! Minimal pure-Rust HTTP/1.1 client for talking to local `mo serve` endpoints.
use std::io::{BufRead, BufReader, ErrorKind, Read, Write};
use std::net::TcpStream;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::SyncSender;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::MoshError;
use crate::sse::{SseDecoder, SseFrame};

/// Session summary JSON view returned by `/api/sessions`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SessionSummary {
    /// Unique session identifier.
    pub id: String,
    /// Human-readable session title.
    pub title: String,
    /// Lifecycle status (`idle`, `running`, `completed`, ...).
    #[serde(default)]
    pub status: String,
    /// Total USD cost formatted as exact decimal string.
    #[serde(default)]
    pub total_cost_usd: String,
    /// Turn counter.
    #[serde(default)]
    pub turn_count: i64,
    /// Cumulative input tokens.
    #[serde(default)]
    pub total_input_tokens: i64,
    /// Cumulative output tokens.
    #[serde(default)]
    pub total_output_tokens: i64,
    /// Cumulative cached-read tokens.
    #[serde(default)]
    pub total_cache_read_tokens: i64,
    /// Cumulative cached-write tokens.
    #[serde(default)]
    pub total_cache_write_tokens: i64,
    /// Optional nested `config` JSON carrying `root_model.model_id`.
    #[serde(default)]
    pub config: Value,
}

impl SessionSummary {
    /// Returns the configured root model identifier if present in `config`.
    #[must_use]
    pub fn model_id(&self) -> Option<&str> {
        self.config
            .get("root_model")
            .and_then(|m| m.get("model_id"))
            .and_then(Value::as_str)
    }
}

/// Model tool call payload inside `TurnMessageDto`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ToolCallDto {
    /// Tool call identifier.
    pub id: String,
    /// Tool name (`orient`, `symbol`, `edit`, ...).
    pub name: String,
    /// JSON arguments string.
    #[serde(default)]
    pub arguments_json: String,
}

/// Tool execution result payload inside `TurnMessageDto`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ToolResultDto {
    /// Matching tool call ID.
    pub call_id: String,
    /// Tool name.
    pub name: String,
    /// Shaped tool output text.
    #[serde(default)]
    pub output: String,
    /// Whether tool execution reported an error.
    #[serde(default, rename = "error?", alias = "error")]
    pub is_error: bool,
    /// Whether tool output introduced untrusted taint.
    #[serde(default, rename = "tainted?", alias = "tainted")]
    pub tainted: bool,
}

/// Normalized conversation turn message (`User`, `Assistant`, `Tool`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TurnMessageDto {
    /// Message role (`user`, `assistant`, `tool`, `system`).
    pub role: String,
    /// Plain text content.
    #[serde(default)]
    pub text: String,
    /// Tool calls invoked in this message.
    #[serde(default)]
    pub tool_calls: Vec<ToolCallDto>,
    /// Tool execution output (when `role == "tool"`).
    #[serde(default)]
    pub tool_result: Option<ToolResultDto>,
    /// Untrusted taint flag.
    #[serde(default, rename = "tainted?", alias = "tainted")]
    pub tainted: bool,
}

/// Persisted row returned inside `GET /api/sessions/:id/messages`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SessionMessageDto {
    /// Session identifier.
    pub session_id: String,
    /// Monotonic message sequence number.
    pub seq: i64,
    /// Underlying normalized message.
    pub msg: TurnMessageDto,
}

/// Pending approval details returned inline when `outcome == "paused_approval"`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RunApprovalInfo {
    /// Approval request identifier (`appr_...`).
    pub approval_id: String,
    /// Name of the gated tool (`shell`, `edit`, `world`, `mcp`).
    pub tool_name: String,
    /// Human-readable description of the gated operation.
    #[serde(default)]
    pub risk_reason: String,
}

/// Response returned by `POST /api/sessions/:id/run` and `POST /api/sessions/:id/approvals/:aid`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RunTurnReply {
    /// Session identifier.
    pub session_id: String,
    /// Outcome tag (`finished`, `continued`, `stopped_budget`, `blocked_security`, `paused_discovery`, `paused_approval`, `cancelled`, `failed`).
    pub outcome: String,
    /// Final assistant reply text when `outcome == "finished"`.
    #[serde(default)]
    pub reply: String,
    /// Optional failure or stop explanation.
    #[serde(default)]
    pub error: Option<String>,
    /// Inline approval request details when `outcome == "paused_approval"`.
    #[serde(default)]
    pub approval: Option<RunApprovalInfo>,
    /// Cumulative USD spent on the session as exact decimal string.
    #[serde(default)]
    pub spent_usd: String,
    /// Updated session metadata snapshot.
    #[serde(default)]
    pub session: Option<SessionSummary>,
}

/// Pending or decided tool confirmation record returned by `/api/sessions/:id/approvals`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PendingApprovalDto {
    /// Approval identifier.
    pub id: String,
    /// Owning session identifier.
    pub session_id: String,
    /// LLM tool call identifier.
    pub call_id: String,
    /// Gated tool name.
    pub tool_name: String,
    /// Raw tool arguments JSON string.
    #[serde(default)]
    pub args_json: String,
    /// Risk severity tier (`medium`, `high`).
    #[serde(default)]
    pub risk_level: String,
    /// Human-readable confirmation summary.
    #[serde(default)]
    pub risk_reason: String,
    /// Decision status (`pending`, `allowed_once`, `allowed_session`, `denied`).
    #[serde(default)]
    pub status: String,
    /// ISO-8601 creation timestamp.
    #[serde(default)]
    pub created_at: String,
}

/// Response payload returned by `GET /api/sessions/:id/approvals`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ApprovalsListReply {
    /// Session identifier.
    pub session_id: String,
    /// Count of approvals currently awaiting user decision.
    #[serde(default)]
    pub pending_count: usize,
    /// All recorded approvals for the session.
    #[serde(default)]
    pub approvals: Vec<PendingApprovalDto>,
}

/// Response returned by `POST /api/sessions/:id/cancel`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CancelReply {
    /// Session identifier.
    pub session_id: String,
    /// Whether cooperative cancellation flag was armed.
    #[serde(default)]
    pub cancelling: bool,
}

/// Response returned by `POST /api/sessions/:id/fold`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct FoldReply {
    /// Session identifier.
    pub session_id: String,
    /// Whether at least one span was compacted.
    #[serde(default)]
    pub folded: bool,
    /// Generated `Folio` identifier when `folded == true`.
    #[serde(default)]
    pub folio_id: Option<String>,
    /// Folded message sequence watermark.
    #[serde(default)]
    pub msg_seq: Option<i64>,
    /// Whether untrusted-content warning bit was preserved.
    #[serde(default)]
    pub preserved_taint: Option<bool>,
    /// Active message count remaining after folding.
    #[serde(default)]
    pub active_messages: Option<i64>,
    /// Informational message when `folded == false`.
    #[serde(default)]
    pub message: Option<String>,
}

/// Exact 128-bit USD cost & KV cache savings breakdown returned by `GET /api/sessions/:id/cost`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CostBreakdownDto {
    /// Session identifier.
    pub session_id: String,
    /// Active root model identifier.
    #[serde(default)]
    pub model_id: String,
    /// Cumulative uncached input tokens.
    #[serde(default)]
    pub input_tokens: i64,
    /// Cumulative output tokens.
    #[serde(default)]
    pub output_tokens: i64,
    /// Cumulative cache-read tokens.
    #[serde(default)]
    pub cache_read_tokens: i64,
    /// Cumulative cache-write tokens.
    #[serde(default)]
    pub cache_write_tokens: i64,
    /// Cache hit percentage formatted as decimal string.
    #[serde(default)]
    pub cache_hit_ratio_pct: String,
    /// USD spent on uncached input tokens.
    #[serde(default)]
    pub input_usd: String,
    /// USD spent on output tokens.
    #[serde(default)]
    pub output_usd: String,
    /// USD spent on cached-read tokens.
    #[serde(default)]
    pub cache_read_usd: String,
    /// USD spent on cached-write tokens.
    #[serde(default)]
    pub cache_write_usd: String,
    /// Total cumulative USD spent (including sub-LM calls).
    #[serde(default)]
    pub total_usd: String,
    /// USD spent on Mo-RLM sub-LM queries.
    #[serde(default)]
    pub rlm_cost_usd: String,
    /// USD spent across scoped child delegations.
    #[serde(default)]
    pub delegation_cost_usd: String,
    /// Estimated USD saved from prompt caching.
    #[serde(default)]
    pub estimated_cache_savings_usd: String,
    /// Number of folded `Context.Folio` spans recorded.
    #[serde(default)]
    pub folded_spans_count: i64,
}

/// Unified diff response returned by `GET /api/sessions/:id/checkpoints/:cp_id/diff`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CheckpointDiffDto {
    /// Session identifier.
    pub session_id: String,
    /// Checkpoint identifier.
    pub checkpoint_id: String,
    /// Workspace-relative file path.
    pub file_path: String,
    /// Whether on-disk content matches the pre-edit snapshot.
    #[serde(default)]
    pub clean: bool,
    /// Rendered unified diff string.
    #[serde(default)]
    pub diff: String,
}

/// Git working-tree summary returned by `GET /api/git/status`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GitStatusDto {
    /// Whether `git status` exited cleanly.
    #[serde(default)]
    pub ok: bool,
    /// Compact branch + status text.
    #[serde(default)]
    pub output: String,
}

/// Git unified diff returned by `GET /api/git/diff`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GitDiffDto {
    /// Whether cached/staged diff was requested.
    #[serde(default)]
    pub staged: bool,
    /// Unified diff text.
    #[serde(default)]
    pub diff: String,
}

/// Indexed symbol match returned inside `GET /api/complete`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CompleteSymbolDto {
    /// Symbol identifier.
    pub name: String,
    /// Declaring file path.
    pub file: String,
    /// 1-based start line.
    #[serde(default)]
    pub line: i64,
    /// Symbol kind (`fn`, `struct`, `enum`, ...).
    #[serde(default)]
    pub kind: String,
}

/// Fuzzy file + symbol completion response returned by `GET /api/complete?q=...`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CompleteReplyDto {
    /// Echoed completion prefix query.
    #[serde(default)]
    pub query: String,
    /// Matching indexed workspace file paths.
    #[serde(default)]
    pub files: Vec<String>,
    /// Matching indexed symbols.
    #[serde(default)]
    pub symbols: Vec<CompleteSymbolDto>,
}

/// Summary entry for a detected language uniform inside `/api/diagnostics`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DiagnosticUniformDto {
    /// Language identifier (`mo`, `rust`, `typescript`, `python`).
    pub language: String,
    /// Configured LSP executable name.
    #[serde(default)]
    pub lsp_program: String,
    /// Whether the LSP server binary is available on `PATH`.
    #[serde(default)]
    pub lsp_available: bool,
}

/// Live LSP / Uniform diagnostics response returned by `GET /api/diagnostics`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DiagnosticsReplyDto {
    /// Whether diagnostics check succeeded with zero compiler/check errors.
    #[serde(default)]
    pub ok: bool,
    /// Inspected target file or `"."` for workspace check.
    #[serde(default)]
    pub path: String,
    /// Detected language uniforms.
    #[serde(default)]
    pub uniforms: Vec<DiagnosticUniformDto>,
    /// Rendered diagnostics or compiler check report text.
    #[serde(default)]
    pub output: String,
}

/// Configured `.mosh/mcp.json` servers list reply.
/// Configured MCP server status entry returned by `GET /api/mcp/servers`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct McpServerDto {
    /// Server key inside `.mosh/mcp.json`.
    pub id: String,
    /// Transport (`http` or `stdio`).
    #[serde(default)]
    pub transport: String,
    /// Whether SHA-256 manifest pin is approved.
    #[serde(default)]
    pub approved: bool,
    /// Pinned SHA-256 manifest hex digest (empty if unpinned).
    #[serde(default)]
    pub manifest_sha256: String,
    /// Tool names present in the pinned manifest.
    #[serde(default)]
    pub tool_names: Vec<String>,
}

/// Response returned by `GET /api/mcp/servers`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct McpServersReply {
    /// Server status entries.
    #[serde(default)]
    pub servers: Vec<McpServerDto>,
}

fn deserialize_decimal_string<'de, D>(deserializer: D) -> Result<String, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let val = Value::deserialize(deserializer)?;
    match val {
        Value::Null => Ok("0".to_string()),
        Value::String(s) => Ok(s),
        Value::Number(n) => Ok(n.to_string()),
        other => Ok(other.to_string()),
    }
}

/// One branch inside a coordinated `/speculate` experiment.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SpeculationBranchDto {
    /// Isolated world identifier (`spec_..._bN`).
    pub world_id: String,
    /// Short branch label (`approach-1`, `approach-2`, ...).
    #[serde(default)]
    pub label: String,
    /// Branch-specific prompt instruction hint.
    #[serde(default)]
    pub prompt_hint: String,
    /// Current branch lifecycle status (`open`, `running`, `passed`, `failed_verify`, `landed`, `dropped`, `failed`).
    #[serde(default)]
    pub status: String,
    /// Whether automated Uniform verification passed after running.
    #[serde(default, rename = "verify_passed?", alias = "verify_passed")]
    pub verify_passed: bool,
    /// Compact summary of touched files.
    #[serde(default)]
    pub diff_summary: String,
    /// USD spent executing this branch.
    #[serde(default, deserialize_with = "deserialize_decimal_string")]
    pub spent_usd: String,
    /// Last update timestamp string.
    #[serde(default)]
    pub updated_at: String,
}

/// Coordinated multi-branch `/speculate` experiment record.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SpeculationDto {
    /// Speculation identifier (`spec_...`).
    pub id: String,
    /// Owning session identifier.
    pub session_id: String,
    /// Shared experimentation task prompt.
    #[serde(default)]
    pub prompt: String,
    /// Branch workspaces participating in this speculation.
    #[serde(default)]
    pub branches: Vec<SpeculationBranchDto>,
    /// Landed winning world ID when `status == "landed"`.
    #[serde(default)]
    pub winner_world_id: Option<String>,
    /// Lifecycle status (`open`, `landed`, `dropped`).
    #[serde(default)]
    pub status: String,
}

/// Response returned by `GET /api/sessions/:id/speculations`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SpeculationsListReply {
    /// Session identifier.
    #[serde(default)]
    pub session_id: String,
    /// Speculation experiments for this session.
    #[serde(default)]
    pub speculations: Vec<SpeculationDto>,
}

/// Response returned by `POST /api/worlds/:id/run`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RunWorldReply {
    /// Owning speculation identifier.
    pub spec_id: String,
    /// Branch world identifier.
    pub world_id: String,
    /// Resulting branch status (`passed`, `failed_verify`, `cancelled`, `failed`).
    #[serde(default)]
    pub status: String,
    /// Whether Uniform checks passed in the isolated branch.
    #[serde(default)]
    pub verify_passed: bool,
    /// Compact diff summary.
    #[serde(default)]
    pub diff_summary: String,
    /// USD spent inside this branch.
    #[serde(default, deserialize_with = "deserialize_decimal_string")]
    pub spent_usd: String,
    /// Updated full speculation snapshot.
    #[serde(default)]
    pub speculation: Option<SpeculationDto>,
}

/// Speculative world diff response returned by `GET /api/worlds/:id/diff`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WorldDiffDto {
    /// World identifier.
    pub world_id: String,
    /// Compact summary header.
    #[serde(default)]
    pub summary: String,
    /// Rendered unified diff across changed files.
    #[serde(default)]
    pub diff: String,
}

/// Result returned by `POST /api/worlds/:id/land`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LandWorldReply {
    /// Landed world identifier.
    pub world_id: String,
    /// Owning speculation identifier if landed via speculation.
    #[serde(default)]
    pub spec_id: Option<String>,
    /// Final status (`landed`).
    #[serde(default)]
    pub status: String,
    /// Workspace-relative file paths updated/created/deleted on land.
    #[serde(default)]
    pub touched: Vec<String>,
}

/// Scoped child sub-agent delegation record returned by `/api/sessions/:id/delegations`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DelegationDto {
    /// Delegation identifier (`del_...`).
    pub id: String,
    /// Owning parent session identifier.
    #[serde(default)]
    pub parent_session_id: String,
    /// Dedicated child session identifier.
    #[serde(default)]
    pub child_session_id: String,
    /// Scoped role (`research`, `implement`, `verify`).
    #[serde(default)]
    pub role: String,
    /// Task prompt delegated to the child.
    #[serde(default)]
    pub prompt: String,
    /// Allocated USD budget cap.
    #[serde(default, deserialize_with = "deserialize_decimal_string")]
    pub budget_usd: String,
    /// Optional isolated speculative world identifier.
    #[serde(default)]
    pub world_id: Option<String>,
    /// Nesting depth (`1..=2`).
    #[serde(default)]
    pub depth: i64,
    /// Current lifecycle status (`running`, `completed`, `completed_tainted`, `failed`, ...).
    #[serde(default)]
    pub status: String,
    /// Redacted summary / child reply.
    #[serde(default)]
    pub summary: String,
    /// Exact decimal USD spent executing this child delegation.
    #[serde(default, deserialize_with = "deserialize_decimal_string")]
    pub cost_usd: String,
    /// Monotonic untrusted taint flag inherited or acquired by child.
    #[serde(default, rename = "tainted?", alias = "tainted")]
    pub tainted: bool,
    /// ISO-8601 creation timestamp.
    #[serde(default)]
    pub created_at: String,
    /// Optional ISO-8601 completion timestamp.
    #[serde(default)]
    pub finished_at: Option<String>,
}

/// Response returned by `GET /api/sessions/:id/delegations`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DelegationsListReply {
    /// Parent session identifier.
    #[serde(default)]
    pub session_id: String,
    /// Recorded child delegations sorted by ID.
    #[serde(default)]
    pub delegations: Vec<DelegationDto>,
}

/// Verified self-growing Mo extension metadata returned by `/api/extensions*`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ExtensionDto {
    /// Extension identifier.
    pub id: String,
    /// Workspace-relative `.mo` module path.
    #[serde(default)]
    pub module_path: String,
    /// Verified SHA-256 hex digest at proposal/approval time.
    #[serde(default)]
    pub sha256: String,
    /// Capabilities extracted via `mo index --json`.
    #[serde(default)]
    pub capabilities: Vec<String>,
    /// Exported symbol names extracted via `mo index --json`.
    #[serde(default)]
    pub exports: Vec<String>,
    /// Risk tier (`low`, `medium`, `high`).
    #[serde(default)]
    pub risk_level: String,
    /// Optional linked `Modb.Proposals` governance proposal ID.
    #[serde(default)]
    pub proposal_id: Option<String>,
    /// Whether an admin approved the extension.
    #[serde(default, rename = "approved?", alias = "approved")]
    pub approved: bool,
    /// Principal who last approved or disabled the extension.
    #[serde(default)]
    pub approved_by: String,
    /// Whether the extension is currently hot-activated for execution.
    #[serde(default, rename = "active?", alias = "active")]
    pub active: bool,
    /// ISO-8601 last update timestamp.
    #[serde(default)]
    pub updated_at: String,
}

/// Wrapper returned by `GET /api/extensions`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ExtensionsListReply {
    /// Registered extensions sorted by ID.
    #[serde(default)]
    pub extensions: Vec<ExtensionDto>,
}

/// Turn event item returned by `/api/sessions/:id/events`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TurnEventDto {
    /// Session identifier.
    #[serde(default)]
    pub session_id: String,
    /// Event sequence number.
    pub seq: i64,
    /// Event kind (`edit`, `tool_call`, `tool_result`, `verify_pass`, `error`, ...).
    #[serde(default)]
    pub kind: String,
    /// Short summary text.
    #[serde(default)]
    pub summary: String,
    /// Untrusted taint status flag.
    #[serde(default, rename = "tainted?", alias = "tainted")]
    pub tainted: bool,
}

/// Crawl summary counters returned inside `POST /api/index`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct IndexReportDto {
    /// Source files discovered by the crawler.
    pub files_scanned: i64,
    /// Files newly parsed and written to Recon-in-MoDB.
    pub files_updated: i64,
    /// Unchanged files skipped via SHA-256 delta cache.
    pub files_skipped_unchanged: i64,
    /// Symbols stored across updated files.
    pub symbols_indexed: i64,
    /// Call-graph edges stored across updated files.
    pub edges_indexed: i64,
    /// Test stem links created.
    #[serde(default)]
    pub test_links_created: i64,
}

/// Response payload returned by `POST /api/index`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct IndexReply {
    /// Structured crawler counters.
    pub report: IndexReportDto,
    /// Count of active Language Uniforms detected.
    #[serde(default)]
    pub uniforms_count: i64,
    /// Updated Recon PEEK orientation map.
    pub peek: String,
}

/// Message sent by background SSE streaming worker to the TUI event loop.
#[derive(Debug, Clone)]
pub enum StreamMessage {
    /// Live SSE connection state (`true` when attached to stream).
    Connected(bool),
    /// Decoded WHATWG SSE frame.
    Frame(SseFrame),
    /// Non-blocking connection/retry status notice.
    Status(String),
}

/// Inbox item DTO returned by `POST /api/sessions/:id/inbox`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct InboxItemDto {
    /// Item identifier.
    pub id: String,
    /// Priority sequence number.
    pub seq: i64,
    /// Message text body.
    pub body: String,
}

/// Speculative world projection DTO returned by `/api/worlds`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WorldDto {
    /// Speculative world identifier.
    pub world_id: String,
    /// Isolated projection directory path.
    pub workspace_path: String,
    /// Lifecycle status (`open`, `landed`, `dropped`).
    pub status: String,
}

#[derive(Debug, Deserialize)]
struct OrientReply {
    peek: String,
}

#[derive(Debug, Deserialize)]
struct WorldsReply {
    worlds: Vec<WorldDto>,
}

#[derive(Debug, Deserialize)]
struct EventsReply {
    events: Vec<TurnEventDto>,
}

#[derive(Debug, Deserialize)]
struct SessionsReply {
    sessions: Vec<SessionSummary>,
}

#[derive(Debug, Deserialize)]
struct MessagesReply {
    messages: Vec<SessionMessageDto>,
}

#[derive(Debug, Deserialize)]
struct UndoReply {
    message: String,
}

/// Pure-std HTTP/1.1 client targeting `host:port` over local loopback TCP.
#[derive(Debug, Clone)]
pub struct DaemonClient {
    host_port: String,
}

impl DaemonClient {
    /// Parses an `http://host:port` base URL into a loopback/TCP client.
    pub fn new(base_url: &str) -> Result<Self, MoshError> {
        let stripped = base_url
            .trim()
            .strip_prefix("http://")
            .ok_or_else(|| MoshError::Http(format!("unsupported URL scheme in '{base_url}'")))?;
        let authority = stripped.split('/').next().unwrap_or("");
        if authority.is_empty() {
            return Err(MoshError::Http(format!(
                "missing host:port in '{base_url}'"
            )));
        }
        let host_port = if authority.contains(':') {
            authority.to_string()
        } else {
            format!("{authority}:80")
        };
        Ok(Self { host_port })
    }

    fn connect_with_timeout(&self, timeout: Duration) -> Result<TcpStream, MoshError> {
        let stream = TcpStream::connect(&self.host_port)
            .map_err(|e| MoshError::Http(format!("connect {}: {e}", self.host_port)))?;
        let _ = stream.set_read_timeout(Some(timeout));
        let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));
        Ok(stream)
    }

    fn connect(&self) -> Result<TcpStream, MoshError> {
        self.connect_with_timeout(Duration::from_secs(10))
    }

    fn request(
        &self,
        method: &str,
        path: &str,
        json_body: Option<&str>,
    ) -> Result<String, MoshError> {
        self.request_with_timeout(method, path, json_body, Duration::from_secs(10))
    }

    fn request_with_timeout(
        &self,
        method: &str,
        path: &str,
        json_body: Option<&str>,
        timeout: Duration,
    ) -> Result<String, MoshError> {
        let mut stream = self.connect_with_timeout(timeout)?;
        let body_bytes = json_body.map(str::as_bytes).unwrap_or(&[]);
        let req_head = if json_body.is_some() {
            format!(
                "{method} {path} HTTP/1.1\r\nHost: {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                self.host_port,
                body_bytes.len()
            )
        } else {
            format!(
                "{method} {path} HTTP/1.1\r\nHost: {}\r\nConnection: close\r\n\r\n",
                self.host_port
            )
        };
        stream.write_all(req_head.as_bytes())?;
        if !body_bytes.is_empty() {
            stream.write_all(body_bytes)?;
        }
        stream.flush()?;

        let mut raw = String::new();
        stream.read_to_string(&mut raw)?;
        let (head, body) = raw.split_once("\r\n\r\n").ok_or_else(|| {
            MoshError::Http("malformed HTTP response (missing header separator)".into())
        })?;
        let status_line = head.lines().next().unwrap_or("");
        let status: u16 = status_line
            .split_whitespace()
            .nth(1)
            .and_then(|s| s.parse().ok())
            .ok_or_else(|| MoshError::Http(format!("invalid status line: {status_line}")))?;

        let decoded_body = if head
            .to_ascii_lowercase()
            .contains("transfer-encoding: chunked")
        {
            decode_chunked_body(body)?
        } else {
            body.to_string()
        };
        if !(200..300).contains(&status) {
            return Err(MoshError::ApiStatus {
                status,
                body: decoded_body,
            });
        }
        Ok(decoded_body)
    }

    /// Calls `GET /health`.
    pub fn health(&self) -> Result<bool, MoshError> {
        let body = self.request("GET", "/health", None)?;
        let v: Value = serde_json::from_str(&body)?;
        Ok(v.get("ok").and_then(Value::as_bool).unwrap_or(false))
    }

    /// Calls `GET /api/orient` and returns rendered `PEEK` orientation map text.
    pub fn orient(&self) -> Result<String, MoshError> {
        let body = self.request("GET", "/api/orient", None)?;
        let rep: OrientReply = serde_json::from_str(&body)?;
        Ok(rep.peek)
    }

    /// Calls `POST /api/index` to crawl workspace sources and refresh Recon-in-MoDB.
    pub fn trigger_index(&self, max_files: u32) -> Result<IndexReply, MoshError> {
        let payload = serde_json::json!({ "max_files": max_files }).to_string();
        let raw = self.request("POST", "/api/index", Some(&payload))?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Calls `GET /api/worlds`.
    pub fn list_worlds(&self) -> Result<Vec<WorldDto>, MoshError> {
        let body = self.request("GET", "/api/worlds", None)?;
        let rep: WorldsReply = serde_json::from_str(&body)?;
        Ok(rep.worlds)
    }

    /// Calls `GET /api/sessions/:id/events`.
    pub fn list_events(&self, session_id: &str) -> Result<Vec<TurnEventDto>, MoshError> {
        let body = self.request("GET", &format!("/api/sessions/{session_id}/events"), None)?;
        let rep: EventsReply = serde_json::from_str(&body)?;
        Ok(rep.events)
    }

    /// Lists scoped child sub-agent delegations via `GET /api/sessions/:id/delegations`.
    pub fn list_delegations(&self, session_id: &str) -> Result<Vec<DelegationDto>, MoshError> {
        let body = self.request(
            "GET",
            &format!("/api/sessions/{session_id}/delegations"),
            None,
        )?;
        let rep: DelegationsListReply = serde_json::from_str(&body)?;
        Ok(rep.delegations)
    }

    /// Calls `GET /api/sessions/:id/messages`.
    pub fn list_messages(&self, session_id: &str) -> Result<Vec<SessionMessageDto>, MoshError> {
        let body = self.request("GET", &format!("/api/sessions/{session_id}/messages"), None)?;
        let rep: MessagesReply = serde_json::from_str(&body)?;
        Ok(rep.messages)
    }

    /// Lists all persisted sessions from `GET /api/sessions`.
    pub fn list_sessions(&self) -> Result<Vec<SessionSummary>, MoshError> {
        let body = self.request("GET", "/api/sessions", None)?;
        let rep: SessionsReply = serde_json::from_str(&body)?;
        Ok(rep.sessions)
    }

    /// Looks up one session summary from `GET /api/sessions`.
    pub fn get_session(&self, session_id: &str) -> Result<Option<SessionSummary>, MoshError> {
        let sessions = self.list_sessions()?;
        Ok(sessions.into_iter().find(|s| s.id == session_id))
    }

    /// Hot-swaps root model / optional provider on an existing session via `POST /api/sessions/:id/config`.
    pub fn update_session_model(
        &self,
        session_id: &str,
        provider: Option<&str>,
        model_id: &str,
    ) -> Result<SessionSummary, MoshError> {
        let mut obj = serde_json::json!({ "model_id": model_id });
        if let Some(p) = provider
            && let Some(map) = obj.as_object_mut()
        {
            map.insert("provider".to_string(), Value::String(p.to_string()));
        }
        let raw = self.request(
            "POST",
            &format!("/api/sessions/{session_id}/config"),
            Some(&obj.to_string()),
        )?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Lands an open speculative world via `POST /api/worlds/:id/land`.
    pub fn land_world(&self, world_id: &str, reason: &str) -> Result<(), MoshError> {
        let payload = serde_json::json!({
            "principal": "owner",
            "reason": reason,
        })
        .to_string();
        let _ = self.request(
            "POST",
            &format!("/api/worlds/{world_id}/land"),
            Some(&payload),
        )?;
        Ok(())
    }

    /// Drops an open speculative world via `POST /api/worlds/:id/drop`.
    pub fn drop_world(&self, world_id: &str) -> Result<(), MoshError> {
        let payload = serde_json::json!({ "principal": "owner" }).to_string();
        let _ = self.request(
            "POST",
            &format!("/api/worlds/{world_id}/drop"),
            Some(&payload),
        )?;
        Ok(())
    }

    /// Restores a Tier-1 edit checkpoint via `POST /api/sessions/:id/undo`.
    pub fn undo_session(
        &self,
        session_id: &str,
        checkpoint_id: Option<&str>,
        force: bool,
    ) -> Result<String, MoshError> {
        let mut obj = serde_json::json!({ "force": force });
        if let Some(cp) = checkpoint_id
            && !cp.trim().is_empty()
            && let Some(map) = obj.as_object_mut()
        {
            map.insert(
                "checkpoint_id".to_string(),
                Value::String(cp.trim().to_string()),
            );
        }
        let raw = self.request(
            "POST",
            &format!("/api/sessions/{session_id}/undo"),
            Some(&obj.to_string()),
        )?;
        let rep: UndoReply = serde_json::from_str(&raw)?;
        Ok(rep.message)
    }

    /// Ensures session exists via `POST /api/sessions` (ignores 409 conflict).
    pub fn ensure_session(&self, id: &str, title: &str) -> Result<(), MoshError> {
        self.ensure_session_with_model(id, title, "anthropic", "claude-sonnet-4-5")
    }

    /// Ensures session exists with explicit provider & model via `POST /api/sessions`.
    pub fn ensure_session_with_model(
        &self,
        id: &str,
        title: &str,
        provider: &str,
        model_id: &str,
    ) -> Result<(), MoshError> {
        let payload = serde_json::json!({
            "id": id,
            "title": title,
            "provider": provider,
            "model_id": model_id,
        })
        .to_string();
        match self.request("POST", "/api/sessions", Some(&payload)) {
            Ok(_) | Err(MoshError::ApiStatus { status: 409, .. }) => Ok(()),
            Err(e) => Err(e),
        }
    }

    /// Executes one multi-step agent turn synchronously via `POST /api/sessions/:id/run`.
    pub fn run_turn(
        &self,
        session_id: &str,
        kind: &str,
        sender: &str,
        body: &str,
    ) -> Result<RunTurnReply, MoshError> {
        self.run_turn_with_options(session_id, kind, sender, body, 8, false)
    }

    /// Executes one multi-step agent turn with explicit `max_steps` and `--yes` `auto_approve`.
    pub fn run_turn_with_options(
        &self,
        session_id: &str,
        kind: &str,
        sender: &str,
        body: &str,
        max_steps: i64,
        auto_approve: bool,
    ) -> Result<RunTurnReply, MoshError> {
        let payload = serde_json::json!({
            "kind": kind,
            "sender": sender,
            "body": body,
            "max_steps": max_steps,
            "auto_approve": auto_approve,
        })
        .to_string();
        let raw = self.request_with_timeout(
            "POST",
            &format!("/api/sessions/{session_id}/run"),
            Some(&payload),
            Duration::from_secs(180),
        )?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Requests cooperative lock-free turn cancellation via `POST /api/sessions/:id/cancel`.
    pub fn cancel_session(&self, session_id: &str) -> Result<CancelReply, MoshError> {
        let raw = self.request(
            "POST",
            &format!("/api/sessions/{session_id}/cancel"),
            Some("{}"),
        )?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Lists approval records for a session via `GET /api/sessions/:id/approvals`.
    pub fn list_approvals(&self, session_id: &str) -> Result<ApprovalsListReply, MoshError> {
        let raw = self.request(
            "GET",
            &format!("/api/sessions/{session_id}/approvals"),
            None,
        )?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Records an approval decision (`allow_once`, `allow_session`, `deny`) and resumes turn execution.
    pub fn decide_approval(
        &self,
        session_id: &str,
        approval_id: &str,
        decision: &str,
        auto_approve: bool,
        max_steps: i64,
    ) -> Result<RunTurnReply, MoshError> {
        let payload = serde_json::json!({
            "decision": decision,
            "approver": "owner",
            "auto_approve": auto_approve,
            "max_steps": max_steps,
        })
        .to_string();
        let raw = self.request_with_timeout(
            "POST",
            &format!("/api/sessions/{session_id}/approvals/{approval_id}"),
            Some(&payload),
            Duration::from_secs(180),
        )?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Forces deterministic 0-LLM `Context.Folio` folding via `POST /api/sessions/:id/fold`.
    pub fn fold_session(
        &self,
        session_id: &str,
        keep_tail_turns: i64,
    ) -> Result<FoldReply, MoshError> {
        let payload = serde_json::json!({ "keep_tail_turns": keep_tail_turns }).to_string();
        let raw = self.request(
            "POST",
            &format!("/api/sessions/{session_id}/fold"),
            Some(&payload),
        )?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Fetches exact 128-bit USD cost & cache savings breakdown via `GET /api/sessions/:id/cost`.
    pub fn session_cost(&self, session_id: &str) -> Result<CostBreakdownDto, MoshError> {
        let raw = self.request("GET", &format!("/api/sessions/{session_id}/cost"), None)?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Fetches rendered unified diff against a Tier-1 checkpoint (`"latest"` or explicit ID).
    pub fn checkpoint_diff(
        &self,
        session_id: &str,
        cp_id: &str,
    ) -> Result<CheckpointDiffDto, MoshError> {
        let raw = self.request(
            "GET",
            &format!("/api/sessions/{session_id}/checkpoints/{cp_id}/diff"),
            None,
        )?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Fetches git working tree status via `GET /api/git/status`.
    pub fn git_status(&self) -> Result<GitStatusDto, MoshError> {
        let raw = self.request("GET", "/api/git/status", None)?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Fetches unstaged or staged git unified diff via `GET /api/git/diff?staged=...`.
    pub fn git_diff(&self, staged: bool) -> Result<GitDiffDto, MoshError> {
        let flag = if staged { "true" } else { "false" };
        let raw = self.request("GET", &format!("/api/git/diff?staged={flag}"), None)?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Queries Recon-in-MoDB `@file` and `@symbol` fuzzy completions via `GET /api/complete`.
    pub fn complete_query(&self, query: &str) -> Result<CompleteReplyDto, MoshError> {
        let encoded = encode_query_component(query);
        let raw = self.request("GET", &format!("/api/complete?q={encoded}"), None)?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Queries live LSP / Uniform compiler diagnostics via `GET /api/diagnostics`.
    pub fn diagnostics(&self, path: Option<&str>) -> Result<DiagnosticsReplyDto, MoshError> {
        let endpoint = match path.map(str::trim).filter(|s| !s.is_empty()) {
            Some(p) => format!("/api/diagnostics?path={}", encode_query_component(p)),
            None => "/api/diagnostics".to_string(),
        };
        let raw = self.request("GET", &endpoint, None)?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Lists configured `.mosh/mcp.json` servers & SHA-256 pin state via `GET /api/mcp/servers`.
    pub fn list_mcp_servers(&self) -> Result<Vec<McpServerDto>, MoshError> {
        let raw = self.request("GET", "/api/mcp/servers", None)?;
        let rep: McpServersReply = serde_json::from_str(&raw)?;
        Ok(rep.servers)
    }

    /// Approves & SHA-256 pins a configured MCP server via `POST /api/mcp/approve`.
    pub fn approve_mcp_server(&self, server_id: &str) -> Result<Value, MoshError> {
        let payload = serde_json::json!({
            "server_id": server_id,
            "principal": "owner",
        })
        .to_string();
        let raw = self.request("POST", "/api/mcp/approve", Some(&payload))?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Lists verified, pending, and disabled Mo extensions via `GET /api/extensions`.
    pub fn list_extensions(&self) -> Result<Vec<ExtensionDto>, MoshError> {
        let raw = self.request("GET", "/api/extensions", None)?;
        let rep: ExtensionsListReply = serde_json::from_str(&raw)?;
        Ok(rep.extensions)
    }

    /// Verifies and proposes a workspace `.mo` extension via `POST /api/extensions/propose`.
    pub fn propose_extension(
        &self,
        id: &str,
        module_path: &str,
        proposer: &str,
    ) -> Result<ExtensionDto, MoshError> {
        let payload = serde_json::json!({
            "id": id,
            "module_path": module_path,
            "proposer": proposer,
        })
        .to_string();
        let raw = self.request("POST", "/api/extensions/propose", Some(&payload))?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Admin-approves and hot-activates an extension via `POST /api/extensions/:id/approve`.
    pub fn approve_extension(&self, id: &str, reviewer: &str) -> Result<ExtensionDto, MoshError> {
        let payload = serde_json::json!({
            "reviewer": reviewer,
            "is_admin": true,
        })
        .to_string();
        let raw = self.request(
            "POST",
            &format!("/api/extensions/{}/approve", id.trim()),
            Some(&payload),
        )?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Disables an extension via `POST /api/extensions/:id/disable`.
    pub fn disable_extension(&self, id: &str, reviewer: &str) -> Result<ExtensionDto, MoshError> {
        let payload = serde_json::json!({
            "reviewer": reviewer,
        })
        .to_string();
        let raw = self.request(
            "POST",
            &format!("/api/extensions/{}/disable", id.trim()),
            Some(&payload),
        )?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Creates a multi-branch parallel `/speculate` experiment via `POST /api/sessions/:id/speculate`.
    pub fn create_speculation(
        &self,
        session_id: &str,
        prompt: &str,
        labels: &[String],
    ) -> Result<SpeculationDto, MoshError> {
        let payload = serde_json::json!({
            "prompt": prompt,
            "labels": labels,
        })
        .to_string();
        let raw = self.request(
            "POST",
            &format!("/api/sessions/{session_id}/speculate"),
            Some(&payload),
        )?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Lists speculation experiments for a session via `GET /api/sessions/:id/speculations`.
    pub fn list_speculations(&self, session_id: &str) -> Result<Vec<SpeculationDto>, MoshError> {
        let raw = self.request(
            "GET",
            &format!("/api/sessions/{session_id}/speculations"),
            None,
        )?;
        let rep: SpeculationsListReply = serde_json::from_str(&raw)?;
        Ok(rep.speculations)
    }

    /// Executes an isolated agent turn inside a speculative world branch via `POST /api/worlds/:id/run`.
    pub fn run_world_turn(
        &self,
        world_id: &str,
        spec_id: &str,
        prompt: Option<&str>,
        max_steps: i64,
    ) -> Result<RunWorldReply, MoshError> {
        let mut obj = serde_json::json!({
            "spec_id": spec_id,
            "max_steps": max_steps,
        });
        if let Some(p) = prompt
            && !p.trim().is_empty()
            && let Some(map) = obj.as_object_mut()
        {
            map.insert("prompt".to_string(), Value::String(p.trim().to_string()));
        }
        let raw = self.request_with_timeout(
            "POST",
            &format!("/api/worlds/{world_id}/run"),
            Some(&obj.to_string()),
            Duration::from_secs(240),
        )?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Fetches rendered diff summary and unified diff for a speculative world via `GET /api/worlds/:id/diff`.
    pub fn world_diff(&self, world_id: &str) -> Result<WorldDiffDto, MoshError> {
        let raw = self.request("GET", &format!("/api/worlds/{world_id}/diff"), None)?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Lands a speculative world (and drops sibling branches when `spec_id` is present).
    pub fn land_world_winner(
        &self,
        world_id: &str,
        spec_id: Option<&str>,
        force: bool,
    ) -> Result<LandWorldReply, MoshError> {
        let mut obj = serde_json::json!({
            "principal": "owner",
            "reason": format!("land winner {world_id}"),
            "force": force,
        });
        if let Some(sid) = spec_id
            && !sid.trim().is_empty()
            && let Some(map) = obj.as_object_mut()
        {
            map.insert("spec_id".to_string(), Value::String(sid.trim().to_string()));
        }
        let raw = self.request(
            "POST",
            &format!("/api/worlds/{world_id}/land"),
            Some(&obj.to_string()),
        )?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Enqueues a `steer` or `queue` message via `POST /api/sessions/:id/inbox`.
    pub fn post_inbox(
        &self,
        session_id: &str,
        kind: &str,
        sender: &str,
        body: &str,
    ) -> Result<InboxItemDto, MoshError> {
        let payload = serde_json::json!({
            "kind": kind,
            "sender": sender,
            "body": body,
        })
        .to_string();
        let raw = self.request(
            "POST",
            &format!("/api/sessions/{session_id}/inbox"),
            Some(&payload),
        )?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Reads initial SSE catchup frames from `/api/sessions/:id/stream` with optional `Last-Event-ID`.
    pub fn poll_sse_frames(
        &self,
        session_id: &str,
        last_event_id: Option<&str>,
    ) -> Result<Vec<SseFrame>, MoshError> {
        let mut stream = self.connect()?;
        let _ = stream.set_read_timeout(Some(Duration::from_millis(250)));
        let id_hdr = match last_event_id {
            Some(id) if !id.is_empty() => format!("Last-Event-ID: {id}\r\n"),
            _ => String::new(),
        };
        let req = format!(
            "GET /api/sessions/{session_id}/stream HTTP/1.1\r\nHost: {}\r\nAccept: text/event-stream\r\n{id_hdr}Connection: close\r\n\r\n",
            self.host_port
        );
        stream.write_all(req.as_bytes())?;
        stream.flush()?;

        let mut reader = BufReader::new(stream);
        let (status_ok, chunked) = read_sse_headers(&mut reader, None)?;
        if !status_ok {
            return Ok(Vec::new());
        }
        let mut dec = SseDecoder::new();
        let mut collected = Vec::new();
        loop {
            match read_sse_piece(&mut reader, chunked) {
                Ok(None) => break,
                Ok(Some(piece)) => collected.extend(dec.push_chunk(&piece)),
                Err(e) if e.kind() == ErrorKind::WouldBlock || e.kind() == ErrorKind::TimedOut => {
                    break;
                }
                Err(e) => return Err(MoshError::Io(e)),
            }
        }
        Ok(collected)
    }

    /// Streams live SSE frames continuously (`?live_only=1`) without replaying old turn catchup.
    pub fn stream_sse_loop_live(
        &self,
        session_id: &str,
        stop: &AtomicBool,
        tx: &SyncSender<StreamMessage>,
    ) {
        let active_session = Arc::new(Mutex::new(session_id.to_string()));
        let session_gen = Arc::new(AtomicU64::new(1));
        self.stream_sse_loop_dynamic_live(&active_session, &session_gen, stop, tx);
    }

    /// Streams live SSE frames continuously with `Last-Event-ID` reconnects until `stop` is set.
    pub fn stream_sse_loop(
        &self,
        session_id: &str,
        initial_last_event_id: Option<String>,
        stop: &AtomicBool,
        tx: &SyncSender<StreamMessage>,
    ) {
        let active_session = Arc::new(Mutex::new(session_id.to_string()));
        let session_gen = Arc::new(AtomicU64::new(1));
        self.stream_sse_loop_dynamic(
            &active_session,
            &session_gen,
            initial_last_event_id,
            stop,
            tx,
        );
    }

    /// Streams live-only SSE frames (`?live_only=1`), rebinding immediately on `session_gen` bumps.
    pub fn stream_sse_loop_dynamic_live(
        &self,
        active_session: &Arc<Mutex<String>>,
        session_gen: &Arc<AtomicU64>,
        stop: &AtomicBool,
        tx: &SyncSender<StreamMessage>,
    ) {
        self.stream_sse_loop_dynamic_inner(active_session, session_gen, None, stop, tx, true);
    }

    /// Streams live SSE frames continuously, immediately rebinding whenever `session_gen` bumps.
    pub fn stream_sse_loop_dynamic(
        &self,
        active_session: &Arc<Mutex<String>>,
        session_gen: &Arc<AtomicU64>,
        initial_last_event_id: Option<String>,
        stop: &AtomicBool,
        tx: &SyncSender<StreamMessage>,
    ) {
        self.stream_sse_loop_dynamic_inner(
            active_session,
            session_gen,
            initial_last_event_id,
            stop,
            tx,
            false,
        );
    }

    fn stream_sse_loop_dynamic_inner(
        &self,
        active_session: &Arc<Mutex<String>>,
        session_gen: &Arc<AtomicU64>,
        initial_last_event_id: Option<String>,
        stop: &AtomicBool,
        tx: &SyncSender<StreamMessage>,
        live_only: bool,
    ) {
        let mut last_id = initial_last_event_id;
        let mut cur_gen = session_gen.load(Ordering::Relaxed);
        while !stop.load(Ordering::Relaxed) {
            let latest_gen = session_gen.load(Ordering::Relaxed);
            if latest_gen != cur_gen {
                cur_gen = latest_gen;
                last_id = None;
            }
            let session_id = active_session
                .lock()
                .map(|g| g.clone())
                .unwrap_or_else(|e| e.into_inner().clone());

            let stream = match self.connect() {
                Ok(s) => s,
                Err(e) => {
                    let _ = tx.try_send(StreamMessage::Connected(false));
                    let _ = tx.try_send(StreamMessage::Status(format!("SSE reconnect: {e}")));
                    sleep_interruptible(stop, Duration::from_millis(300));
                    continue;
                }
            };
            let _ = stream.set_read_timeout(Some(Duration::from_millis(200)));
            let id_hdr = match last_id.as_deref() {
                Some(id) if !id.is_empty() => format!("Last-Event-ID: {id}\r\n"),
                _ => String::new(),
            };
            let suffix = if live_only { "?live_only=1" } else { "" };
            let req = format!(
                "GET /api/sessions/{session_id}/stream{suffix} HTTP/1.1\r\nHost: {}\r\nAccept: text/event-stream\r\n{id_hdr}Connection: keep-alive\r\n\r\n",
                self.host_port
            );
            let mut stream = stream;
            if stream.write_all(req.as_bytes()).is_err() || stream.flush().is_err() {
                let _ = tx.try_send(StreamMessage::Connected(false));
                sleep_interruptible(stop, Duration::from_millis(250));
                continue;
            }

            let mut reader = BufReader::new(stream);
            let (status_ok, chunked) = match read_sse_headers(&mut reader, Some(stop)) {
                Ok(pair) => pair,
                Err(_) => {
                    let _ = tx.try_send(StreamMessage::Connected(false));
                    sleep_interruptible(stop, Duration::from_millis(300));
                    continue;
                }
            };
            if !status_ok {
                let _ = tx.try_send(StreamMessage::Connected(false));
                sleep_interruptible(stop, Duration::from_millis(300));
                continue;
            }

            let _ = tx.try_send(StreamMessage::Connected(true));
            let mut dec = SseDecoder::new();
            while !stop.load(Ordering::Relaxed) {
                if session_gen.load(Ordering::Relaxed) != cur_gen {
                    let _ = tx.try_send(StreamMessage::Connected(false));
                    break;
                }
                match read_sse_piece(&mut reader, chunked) {
                    Ok(None) => {
                        let _ = tx.try_send(StreamMessage::Connected(false));
                        break;
                    }
                    Ok(Some(piece)) => {
                        for frame in dec.push_chunk(&piece) {
                            let _ = tx.try_send(StreamMessage::Frame(frame));
                        }
                        if let Some(ref cur) = dec.last_event_id {
                            last_id = Some(cur.clone());
                        }
                    }
                    Err(e)
                        if e.kind() == ErrorKind::WouldBlock || e.kind() == ErrorKind::TimedOut => {
                    }
                    Err(e) => {
                        let _ = tx.try_send(StreamMessage::Connected(false));
                        let _ = tx.try_send(StreamMessage::Status(format!("SSE read error: {e}")));
                        break;
                    }
                }
            }
            if !stop.load(Ordering::Relaxed) && session_gen.load(Ordering::Relaxed) == cur_gen {
                sleep_interruptible(stop, Duration::from_millis(200));
            }
        }
    }
}

fn read_sse_headers(
    reader: &mut BufReader<TcpStream>,
    stop: Option<&AtomicBool>,
) -> Result<(bool, bool), MoshError> {
    let mut status_ok = false;
    let mut chunked = false;
    let mut first_line = true;
    loop {
        let mut line = String::new();
        match reader.read_line(&mut line) {
            Ok(0) => break,
            Ok(_) => {
                if first_line {
                    status_ok = line.contains(" 200 ");
                    first_line = false;
                } else if line
                    .to_ascii_lowercase()
                    .contains("transfer-encoding: chunked")
                {
                    chunked = true;
                }
                if line == "\r\n" || line == "\n" {
                    break;
                }
            }
            Err(e) if e.kind() == ErrorKind::WouldBlock || e.kind() == ErrorKind::TimedOut => {
                if stop.is_some_and(|flag| flag.load(Ordering::Relaxed)) {
                    return Ok((false, false));
                }
            }
            Err(e) => return Err(MoshError::Io(e)),
        }
    }
    Ok((status_ok, chunked))
}

fn read_sse_piece(
    reader: &mut BufReader<TcpStream>,
    chunked: bool,
) -> std::io::Result<Option<String>> {
    if !chunked {
        let mut line = String::new();
        let n = reader.read_line(&mut line)?;
        if n == 0 {
            return Ok(None);
        }
        return Ok(Some(line));
    }

    loop {
        let mut size_line = String::new();
        let n = reader.read_line(&mut size_line)?;
        if n == 0 {
            return Ok(None);
        }
        let hex = size_line.split(';').next().unwrap_or("").trim();
        if hex.is_empty() {
            continue;
        }
        let len = usize::from_str_radix(hex, 16).map_err(|_| {
            std::io::Error::new(
                ErrorKind::InvalidData,
                format!("invalid SSE chunk size '{hex}'"),
            )
        })?;
        if len == 0 {
            let mut trailer = String::new();
            let _ = reader.read_line(&mut trailer);
            return Ok(None);
        }
        let mut buf = vec![0u8; len];
        reader.read_exact(&mut buf)?;
        let mut crlf = String::new();
        let _ = reader.read_line(&mut crlf);
        return Ok(Some(String::from_utf8_lossy(&buf).into_owned()));
    }
}

fn sleep_interruptible(stop: &AtomicBool, total: Duration) {
    let step = Duration::from_millis(40);
    let mut elapsed = Duration::ZERO;
    while elapsed < total && !stop.load(Ordering::Relaxed) {
        thread::sleep(step);
        elapsed += step;
    }
}

fn decode_chunked_body(raw: &str) -> Result<String, MoshError> {
    let mut rest = raw;
    let mut out = String::new();
    while let Some((hex_len, after_len)) = rest.split_once("\r\n") {
        let len = usize::from_str_radix(hex_len.trim(), 16)
            .map_err(|_| MoshError::Http(format!("invalid chunk size '{hex_len}'")))?;
        if len == 0 {
            break;
        }
        if after_len.len() < len {
            return Err(MoshError::Http("truncated chunked response".into()));
        }
        out.push_str(&after_len[..len]);
        rest = after_len[len..]
            .strip_prefix("\r\n")
            .unwrap_or_else(|| &after_len[len..]);
    }
    Ok(out)
}

fn encode_query_component(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for byte in raw.as_bytes() {
        if byte.is_ascii_alphanumeric() || matches!(*byte, b'-' | b'_' | b'.' | b'~') {
            out.push(char::from(*byte));
        } else {
            out.push('%');
            let hi = (byte >> 4) & 0x0f;
            let lo = byte & 0x0f;
            let to_hex = |n: u8| match n {
                0..=9 => char::from(b'0' + n),
                _ => char::from(b'A' + (n - 10)),
            };
            out.push(to_hex(hi));
            out.push(to_hex(lo));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::thread;

    use super::*;

    #[test]
    fn client_talks_to_real_local_http_and_sse_mock_server() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();

        let server = thread::spawn(move || {
            for stream_res in listener.incoming().take(3) {
                let mut stream = stream_res.unwrap();
                let mut buf = [0u8; 2048];
                let n = stream.read(&mut buf).unwrap();
                let req = String::from_utf8_lossy(&buf[..n]);
                let first = req.lines().next().unwrap_or("");
                let (status, ctype, body) = if first.starts_with("GET /health") {
                    ("200 OK", "application/json", "{\"ok\":true}")
                } else if first.starts_with("GET /api/orient") {
                    (
                        "200 OK",
                        "application/json",
                        "{\"peek\":\"[PEEK ORIENTATION MAP]\\nIndexed files: 3\"}",
                    )
                } else {
                    (
                        "200 OK",
                        "text/event-stream",
                        "id: 7\nevent: mosh.turn\ndata: {\"seq\":7,\"kind\":\"edit\"}\n\n",
                    )
                };
                let resp = format!(
                    "HTTP/1.1 {status}\r\nContent-Type: {ctype}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                stream.write_all(resp.as_bytes()).unwrap();
            }
        });

        let client = DaemonClient::new(&format!("http://{addr}")).unwrap();
        assert!(client.health().unwrap());
        let peek = client.orient().unwrap();
        assert!(peek.contains("Indexed files: 3"));
        let frames = client.poll_sse_frames("demo", Some("5")).unwrap();
        assert_eq!(frames.len(), 1);
        assert_eq!(frames[0].id.as_deref(), Some("7"));
        server.join().unwrap();
    }

    #[test]
    fn trigger_index_and_chunked_sse_loop_reconnects_with_last_event_id() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();

        let server = thread::spawn(move || {
            // 1. POST /api/index (drain headers + JSON body cleanly so drop(s0) sends FIN, not RST)
            let (mut s0, _) = listener.accept().unwrap();
            let mut req0 = Vec::new();
            let mut tmp = [0u8; 2048];
            loop {
                let n = s0.read(&mut tmp).unwrap();
                if n == 0 {
                    break;
                }
                req0.extend_from_slice(&tmp[..n]);
                let text = String::from_utf8_lossy(&req0);
                if text.contains("\r\n\r\n") && text.contains('}') {
                    break;
                }
            }
            let req0_str = String::from_utf8_lossy(&req0);
            assert!(req0_str.starts_with("POST /api/index"));
            let idx_body = r#"{"report":{"files_scanned":4,"files_updated":4,"files_skipped_unchanged":0,"symbols_indexed":12,"edges_indexed":6,"test_links_created":1},"uniforms_count":4,"peek":"[PEEK]"}"#;
            let resp0 = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{idx_body}",
                idx_body.len()
            );
            s0.write_all(resp0.as_bytes()).unwrap();
            s0.flush().unwrap();
            let _ = s0.shutdown(std::net::Shutdown::Write);
            drop(s0);

            // 2. First chunked SSE connection -> emits id 11 then closes
            let (mut s1, _) = listener.accept().unwrap();
            let mut buf1 = [0u8; 2048];
            let n1 = s1.read(&mut buf1).unwrap();
            let req1 = String::from_utf8_lossy(&buf1[..n1]);
            assert!(req1.contains("GET /api/sessions/demo/stream"));
            let f1 = "id: 11\nevent: mosh.turn\ndata: {\"seq\":11,\"kind\":\"edit\",\"summary\":\"src/a.mo\",\"tainted\":false}\n\n";
            let c1 = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n{:x}\r\n{f1}\r\n0\r\n\r\n",
                f1.len()
            );
            s1.write_all(c1.as_bytes()).unwrap();
            drop(s1);

            // 3. Reconnect must send Last-Event-ID: 11 and emit id 12
            let (mut s2, _) = listener.accept().unwrap();
            let mut buf2 = [0u8; 2048];
            let n2 = s2.read(&mut buf2).unwrap();
            let req2 = String::from_utf8_lossy(&buf2[..n2]);
            assert!(req2.contains("Last-Event-ID: 11"));
            let f2 = "id: 12\nevent: mosh.recon.indexed\ndata: {}\n\n";
            let c2 = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n{:x}\r\n{f2}\r\n0\r\n\r\n",
                f2.len()
            );
            s2.write_all(c2.as_bytes()).unwrap();
            drop(s2);
        });

        let client = DaemonClient::new(&format!("http://{addr}")).unwrap();
        let idx = client.trigger_index(500).unwrap();
        assert_eq!(idx.report.files_updated, 4);
        assert_eq!(idx.uniforms_count, 4);

        let (tx, rx) = std::sync::mpsc::sync_channel(16);
        let stop = AtomicBool::new(false);
        let c_clone = client.clone();
        let s_clone = &stop;
        thread::scope(|scope| {
            scope.spawn(|| {
                c_clone.stream_sse_loop("demo", None, s_clone, &tx);
            });
            let mut frames = Vec::new();
            let deadline = std::time::Instant::now() + Duration::from_secs(3);
            while std::time::Instant::now() < deadline && frames.len() < 2 {
                if let Ok(StreamMessage::Frame(f)) = rx.recv_timeout(Duration::from_millis(100)) {
                    frames.push(f);
                }
            }
            stop.store(true, Ordering::Relaxed);
            assert_eq!(frames.len(), 2);
            assert_eq!(frames[0].id.as_deref(), Some("11"));
            assert_eq!(frames[1].id.as_deref(), Some("12"));
        });
        server.join().unwrap();
    }

    #[test]
    fn dynamic_sse_loop_rebinds_to_new_session_and_resets_last_event_id() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();

        let server = thread::spawn(move || {
            let (mut s1, _) = listener.accept().unwrap();
            let mut b1 = [0u8; 2048];
            let n1 = s1.read(&mut b1).unwrap();
            let req1 = String::from_utf8_lossy(&b1[..n1]);
            assert!(req1.contains("GET /api/sessions/sess_a/stream"));
            let f1 = "id: 5\nevent: mosh.token.delta\ndata: {\"delta\":\"hi\"}\n\n";
            let c1 = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n{:x}\r\n{f1}\r\n",
                f1.len()
            );
            s1.write_all(c1.as_bytes()).unwrap();

            let (mut s2, _) = listener.accept().unwrap();
            let mut b2 = [0u8; 2048];
            let n2 = s2.read(&mut b2).unwrap();
            let req2 = String::from_utf8_lossy(&b2[..n2]);
            assert!(req2.contains("GET /api/sessions/sess_b/stream"));
            assert!(!req2.contains("Last-Event-ID: 5"));
            let f2 = "id: 1\nevent: mosh.turn.done\ndata: {}\n\n";
            let c2 = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n{:x}\r\n{f2}\r\n0\r\n\r\n",
                f2.len()
            );
            s2.write_all(c2.as_bytes()).unwrap();
            drop(s1);
            drop(s2);
        });

        let client = DaemonClient::new(&format!("http://{addr}")).unwrap();
        let (tx, rx) = std::sync::mpsc::sync_channel(16);
        let active_session = Arc::new(Mutex::new("sess_a".to_string()));
        let session_gen = Arc::new(AtomicU64::new(1));
        let stop = AtomicBool::new(false);

        thread::scope(|scope| {
            scope.spawn(|| {
                client.stream_sse_loop_dynamic(&active_session, &session_gen, None, &stop, &tx);
            });
            let mut saw_first = false;
            let mut saw_second = false;
            let deadline = std::time::Instant::now() + Duration::from_secs(4);
            while std::time::Instant::now() < deadline && (!saw_first || !saw_second) {
                if let Ok(StreamMessage::Frame(f)) = rx.recv_timeout(Duration::from_millis(100)) {
                    if f.event.as_deref() == Some("mosh.token.delta") && !saw_first {
                        saw_first = true;
                        if let Ok(mut g) = active_session.lock() {
                            *g = "sess_b".to_string();
                        }
                        session_gen.fetch_add(1, Ordering::Relaxed);
                    } else if f.event.as_deref() == Some("mosh.turn.done") {
                        saw_second = true;
                    }
                }
            }
            stop.store(true, Ordering::Relaxed);
            assert!(saw_first);
            assert!(saw_second);
        });
        server.join().unwrap();
    }

    #[test]
    fn v03_endpoints_roundtrip_and_deserialize_mo_speculation_fields() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();

        let server = thread::spawn(move || {
            for stream_res in listener.incoming().take(5) {
                let mut stream = stream_res.unwrap();
                let mut raw = Vec::new();
                let mut buf = [0u8; 4096];
                loop {
                    let n = stream.read(&mut buf).unwrap();
                    if n == 0 {
                        break;
                    }
                    raw.extend_from_slice(&buf[..n]);
                    let txt = String::from_utf8_lossy(&raw);
                    if let Some((head, bpart)) = txt.split_once("\r\n\r\n") {
                        let clen: usize = head
                            .lines()
                            .find_map(|l| {
                                let (k, v) = l.split_once(':')?;
                                k.trim()
                                    .eq_ignore_ascii_case("content-length")
                                    .then(|| v.trim().parse::<usize>().ok())
                                    .flatten()
                            })
                            .unwrap_or(0);
                        if bpart.len() >= clen {
                            break;
                        }
                    }
                }
                let req = String::from_utf8_lossy(&raw);
                let first = req.lines().next().unwrap_or("");
                let body = if first.starts_with("POST /api/sessions/s1/cancel") {
                    r#"{"session_id":"s1","cancelling":true}"#.to_string()
                } else if first.starts_with("POST /api/sessions/s1/run") {
                    r#"{"session_id":"s1","outcome":"paused_approval","reply":"","error":null,"approval":{"approval_id":"appr_1","tool_name":"shell","risk_reason":"Execute shell command: echo hi"},"spent_usd":"0.001"}"#.to_string()
                } else if first.starts_with("GET /api/sessions/s1/cost") {
                    r#"{"session_id":"s1","model_id":"claude-sonnet-4-5","input_tokens":500,"output_tokens":40,"cache_read_tokens":400,"cache_write_tokens":100,"cache_hit_ratio_pct":"40.0","input_usd":"0.001","output_usd":"0.001","cache_read_usd":"0.0001","cache_write_usd":"0.0004","total_usd":"0.0025","rlm_cost_usd":"0","estimated_cache_savings_usd":"0.001","folded_spans_count":1}"#.to_string()
                } else if first.starts_with("GET /api/complete?q=src%2Fmain%20fn") {
                    r#"{"query":"src/main fn","files":["src/main.mo"],"symbols":[{"name":"router","file":"src/main.mo","line":10,"kind":"fn"}]}"#.to_string()
                } else {
                    r#"{"id":"spec_1","session_id":"s1","prompt":"fix","branches":[{"world_id":"spec_1_b1","label":"a","prompt_hint":"h","status":"passed","verify_passed?":true,"diff_summary":"1 file","spent_usd":"0.02","updated_at":"2026-11-29T00:00:00Z"}],"winner_world_id":null,"status":"open"}"#.to_string()
                };
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                stream.write_all(resp.as_bytes()).unwrap();
                stream.flush().unwrap();
                let _ = stream.shutdown(std::net::Shutdown::Write);
            }
        });

        let client = DaemonClient::new(&format!("http://{addr}")).unwrap();
        let c = client.cancel_session("s1").unwrap();
        assert!(c.cancelling);

        let run = client
            .run_turn_with_options("s1", "queue", "cli", "run echo", 4, true)
            .unwrap();
        assert_eq!(run.outcome, "paused_approval");
        assert_eq!(
            run.approval.as_ref().map(|a| a.approval_id.as_str()),
            Some("appr_1")
        );

        let cost = client.session_cost("s1").unwrap();
        assert_eq!(cost.cache_hit_ratio_pct, "40.0");
        assert_eq!(cost.folded_spans_count, 1);

        let comp = client.complete_query("src/main fn").unwrap();
        assert_eq!(comp.files, vec!["src/main.mo"]);
        assert_eq!(comp.symbols[0].name, "router");

        let spec = client
            .create_speculation("s1", "fix", &["a".to_string()])
            .unwrap();
        assert_eq!(spec.branches.len(), 1);
        assert!(spec.branches[0].verify_passed);
        assert_eq!(spec.branches[0].spent_usd, "0.02");
        server.join().unwrap();
    }

    #[test]
    fn v04_extensions_diagnostics_delegations_and_live_sse_url_roundtrip() {
        let mo_style = r#"{"id":"ext_1","module_path":"ext/sum.mo","sha256":"abc","capabilities":["Console"],"exports":[],"risk_level":"medium","proposal_id":null,"approved?":true,"approved_by":"owner","active?":true,"updated_at":"2026-11-29T00:00:00Z"}"#;
        let dto1: ExtensionDto = serde_json::from_str(mo_style).unwrap();
        assert!(dto1.approved);
        assert!(dto1.active);
        let plain_style = r#"{"id":"ext_2","approved":true,"active":false}"#;
        let dto2: ExtensionDto = serde_json::from_str(plain_style).unwrap();
        assert!(dto2.approved);
        assert!(!dto2.active);

        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let sse_done = Arc::new(AtomicBool::new(false));
        let sse_done_srv = Arc::clone(&sse_done);
        let server = thread::spawn(move || {
            for _ in 0..7 {
                let (mut stream, _) = listener.accept().unwrap();
                let mut raw = Vec::new();
                let mut buf = [0u8; 4096];
                loop {
                    let n = stream.read(&mut buf).unwrap();
                    if n == 0 {
                        break;
                    }
                    raw.extend_from_slice(&buf[..n]);
                    let txt = String::from_utf8_lossy(&raw);
                    if let Some((head, bpart)) = txt.split_once("\r\n\r\n") {
                        let clen: usize = head
                            .lines()
                            .find_map(|l| {
                                let (k, v) = l.split_once(':')?;
                                k.trim()
                                    .eq_ignore_ascii_case("content-length")
                                    .then(|| v.trim().parse::<usize>().ok())
                                    .flatten()
                            })
                            .unwrap_or(0);
                        if bpart.len() >= clen {
                            break;
                        }
                    }
                }
                let req = String::from_utf8_lossy(&raw);
                let first = req.lines().next().unwrap_or("");
                if first.starts_with("GET /api/sessions/s1/stream?live_only=1") {
                    let sse = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\nevent: mosh.turn.done\ndata: {}\n\n";
                    stream.write_all(sse.as_bytes()).unwrap();
                    stream.flush().unwrap();
                    for _ in 0..40 {
                        if sse_done_srv.load(Ordering::SeqCst) {
                            break;
                        }
                        thread::sleep(Duration::from_millis(25));
                    }
                    let _ = stream.shutdown(std::net::Shutdown::Both);
                    continue;
                }
                let body = if first.starts_with("GET /api/extensions") {
                    format!(r#"{{"extensions":[{mo_style}]}}"#)
                } else if first.starts_with("POST /api/extensions/propose") {
                    r#"{"id":"ext_new","module_path":"ext/new.mo","sha256":"def","capabilities":[],"exports":[],"risk_level":"low","approved?":false,"active?":false}"#.to_string()
                } else if first.starts_with("POST /api/extensions/ext_new/approve") {
                    r#"{"id":"ext_new","module_path":"ext/new.mo","sha256":"def","capabilities":[],"exports":[],"risk_level":"low","approved?":true,"approved_by":"owner","active?":true}"#.to_string()
                } else if first.starts_with("POST /api/extensions/ext_new/disable") {
                    r#"{"id":"ext_new","module_path":"ext/new.mo","sha256":"def","capabilities":[],"exports":[],"risk_level":"low","approved?":true,"approved_by":"owner","active?":false}"#.to_string()
                } else if first.starts_with("GET /api/diagnostics?path=src%2Fmain.mo") {
                    r#"{"ok":true,"path":"src/main.mo","uniforms":[],"output":"0 issues"}"#
                        .to_string()
                } else {
                    r#"{"session_id":"s1","delegations":[{"id":"del_1","parent_session_id":"s1","child_session_id":"del_1_sess","role":"research","prompt":"check","budget_usd":"0.5","status":"completed","summary":"ok","cost_usd":"0.01","tainted?":false}]}"#.to_string()
                };
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                stream.write_all(resp.as_bytes()).unwrap();
                stream.flush().unwrap();
                let _ = stream.shutdown(std::net::Shutdown::Write);
            }
        });

        let client = DaemonClient::new(&format!("http://{addr}")).unwrap();
        assert_eq!(client.list_extensions().unwrap().len(), 1);
        let prop = client
            .propose_extension("ext_new", "ext/new.mo", "owner")
            .unwrap();
        assert!(!prop.active);
        let app = client.approve_extension("ext_new", "owner").unwrap();
        assert!(app.active);
        let dis = client.disable_extension("ext_new", "owner").unwrap();
        assert!(!dis.active);

        let diag = client.diagnostics(Some("src/main.mo")).unwrap();
        assert!(diag.ok);
        assert_eq!(diag.output, "0 issues");

        let dels = client.list_delegations("s1").unwrap();
        assert_eq!(dels.len(), 1);
        assert_eq!(dels[0].cost_usd, "0.01");

        let (tx, rx) = std::sync::mpsc::sync_channel(16);
        let stop = Arc::new(AtomicBool::new(false));
        let stop_loop = Arc::clone(&stop);
        let loop_h = thread::spawn(move || {
            client.stream_sse_loop_live("s1", &stop_loop, &tx);
        });
        let mut saw_done = false;
        while let Ok(msg) = rx.recv_timeout(Duration::from_secs(3)) {
            if let StreamMessage::Frame(f) = msg
                && f.event.as_deref() == Some("mosh.turn.done")
            {
                saw_done = true;
                stop.store(true, Ordering::SeqCst);
                sse_done.store(true, Ordering::SeqCst);
                break;
            }
        }
        assert!(saw_done);
        let _ = loop_h.join();
        server.join().unwrap();
    }
}
