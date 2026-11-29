## Shared domain types across Mosh store, security, providers, context engine, and runner.
module Types
expose ProviderKind(..),
ModelSpec(..),
Role(..),
ToolCall(..),
ToolResult(..),
TurnMessage(..),
TrustLevel(..),
SessionStatus(..),
SessionConfig(..),
SessionMeta(..),
TurnEvent(..),
TokenUsage(..),
CostBreakdown(..),
OffloadedBlob(..),
FolioEntry(..),
InboxKind(..),
InboxStatus(..),
InboxItem(..),
McpServerPin(..),
AgentStepOutcome(..),
CoverageTag(..),
CodeFileRec(..),
CodeSymbolRec(..),
CodeEdgeRec(..),
TestLinkRec(..),
MemoryKind(..),
VerifiedMemoryRec(..),
UniformSpec(..),
ImpactReport(..),
CheckpointRec(..),
ProjectionStrategy(..),
WorldWorkspaceRec(..),
ExtensionRec(..),
RlmSubQueryRec(..),
SessionMessageRec(..),
ApprovalStatus(..),
PendingApprovalRec(..),
ApprovalGrantRec(..),
FoldCursorRec(..),
SpeculationBranchRec(..),
SpeculationRec(..),
DelegationRec(..),
provider_to_text,
provider_from_text,
trust_level_rank,
trust_level_max,
role_to_text,
coverage_to_text,
memory_kind_to_text,
approval_status_to_text,
empty_usage,
add_usage

## Supported LLM wire API providers.
enum ProviderKind
  AnthropicApi
  GeminiApi
  OpenAiCompatApi
end

fn provider_to_text(p: ProviderKind) : Text
  case p
    AnthropicApi: "anthropic"
    GeminiApi: "gemini"
    OpenAiCompatApi: "openai-compat"
  end
end

fn provider_from_text(raw: Text) : Option(ProviderKind)
  low = raw.trim.ascii_lowercase
  if low == "anthropic"
    Some(AnthropicApi)
  else if low == "gemini" or low == "google"
    Some(GeminiApi)
  else if low == "openai-compat" or
    low == "openai" or
    low == "openrouter" or
    low == "deepseek" or
    low == "ollama" or
    low == "local" or
    low == "vllm" or
    low == "lmstudio"
    Some(OpenAiCompatApi)
  else
    None
  end
end

## Provider, endpoint base URL, API model identifier, and context limits.
struct ModelSpec
  provider: ProviderKind
  base_url: Text
  model_id: Text
  secret_env_name: Text
  max_output_tokens: Int
  context_window: Int
end

## Conversation message role across provider adapters.
enum Role
  System
  User
  Assistant
  Tool
end

fn role_to_text(r: Role) : Text
  case r
    System: "system"
    User: "user"
    Assistant: "assistant"
    Tool: "tool"
  end
end

## Requested tool invocation emitted by an LLM turn.
struct ToolCall
  id: Text
  name: Text
  arguments_json: Text
end

## Structured result returned from tool execution back to the conversation.
struct ToolResult
  call_id: Text
  name: Text
  output: Text
  error?: Bool
  offload_ref: Option(Text)
  tainted?: Bool
end

## Single normalized message in a session thread (tool calls/results stored inline).
struct TurnMessage
  role: Role
  text: Text
  tool_calls: List(ToolCall)
  tool_result: Option(ToolResult)
  tainted?: Bool
  cache_control: Option(Text)
end

## Security trust tier tracked across reads, tool outputs, and context virtualization.
enum TrustLevel
  Owner
  VerifiedCode
  UntrustedExternal
end

fn trust_level_rank(t: TrustLevel) : Int
  case t
    Owner: 0
    VerifiedCode: 1
    UntrustedExternal: 2
  end
end

fn trust_level_max(a: TrustLevel, b: TrustLevel) : TrustLevel
  if trust_level_rank(a) >= trust_level_rank(b): a else: b
end

## Session lifecycle status.
enum SessionStatus
  Idle
  Running
  WaitingApproval
  Completed
  SessionFailed(reason: Text)
end

## Session runtime & dual-model routing configuration.
struct SessionConfig
  workspace_root: Text
  root_model: ModelSpec
  sub_model: ModelSpec
  uniforms: List(Text)
  max_cost_usd: Decimal
  rlm_sub_budget_usd: Decimal
  strict_sandbox?: Bool
end

## Summary metadata persisted for each coding session in MoDB.
struct SessionMeta
  id: Text
  title: Text
  config: SessionConfig
  status: SessionStatus
  world_id: Option(Text)
  parent_session_id: Option(Text)
  total_input_tokens: Int
  total_output_tokens: Int
  total_cache_read_tokens: Int
  total_cache_write_tokens: Int
  total_cost_usd: Decimal
  turn_count: Int
  created_at: Time
  updated_at: Time
end

## Per-call token accounting reported by providers (128-bit exact cost computed separately).
struct TokenUsage
  input_tokens: Int
  output_tokens: Int
  cache_read_tokens: Int
  cache_write_tokens: Int
end

fn empty_usage() : TokenUsage
  TokenUsage(input_tokens: 0, output_tokens: 0, cache_read_tokens: 0, cache_write_tokens: 0)
end

fn add_usage(a: TokenUsage, b: TokenUsage) : TokenUsage
  TokenUsage(
    input_tokens: a.input_tokens + b.input_tokens,
    output_tokens: a.output_tokens + b.output_tokens,
    cache_read_tokens: a.cache_read_tokens + b.cache_read_tokens,
    cache_write_tokens: a.cache_write_tokens + b.cache_write_tokens
  )
end

## Exact 128-bit `Decimal` dollar breakdown per provider request.
struct CostBreakdown
  input_usd: Decimal
  output_usd: Decimal
  cache_read_usd: Decimal
  cache_write_usd: Decimal
  total_usd: Decimal
  cache_hit_ratio_pct: Decimal
end

## Immutable session turn event stored in `_mosh_turns` and indexed in `_mosh_events`.
struct TurnEvent
  session_id: Text
  seq: Int
  kind: Text
  summary: Text
  payload_json: Text
  tokens: TokenUsage
  cost_usd: Decimal
  tainted?: Bool
  created_at: Time
end

## Offloaded large tool/file output stored losslessly in MoDB (`mosh_blobs`).
struct OffloadedBlob
  ref_id: Text
  session_id: Text
  tool_name: Text
  sha256_hex: Text
  byte_count: Int
  line_count: Int
  content: Text
  outline: Text
  tainted?: Bool
  created_at: Time
end

## Deterministic 0-LLM span summary produced by `Context.Folio` (immune to Compaction Laundering).
struct FolioEntry
  id: Text
  session_id: Text
  span_start_seq: Int
  span_end_seq: Int
  files_touched: List(Text)
  tools_used: List(Text)
  errors_seen: List(Text)
  decisions_linked: List(Text)
  blob_refs: List(Text)
  preserved_untrusted_warning?: Bool
  rendered_summary: Text
  created_at: Time
end

## Durable queue/steer delivery mode (`InboxKind`).
enum InboxKind
  Queue
  Steer
end

## Lifecycle status of a durable user/subagent inbox message.
enum InboxStatus
  Pending
  Claimed
  Delivered
  InboxFailed(reason: Text)
end

## Durable inbox entry stored in MoDB so queued prompts survive crashes.
struct InboxItem
  id: Text
  session_id: Text
  kind: InboxKind
  sender: Text
  body: Text
  status: InboxStatus
  seq: Int
  created_at: Time
  updated_at: Time
end

## Cryptographically pinned MCP server tool definition (rug-pull detection via SHA-256).
struct McpServerPin
  server_id: Text
  transport: Text
  manifest_sha256: Text
  tool_names: List(Text)
  approved?: Bool
  approved_by: Text
  updated_at: Time
end

## Outcome returned by one agent turn step in `Runner.Loop`.
enum AgentStepOutcome
  Finished(reply: Text, usage: TokenUsage, cost: CostBreakdown)
  Continued(tool_count: Int, usage: TokenUsage, cost: CostBreakdown)
  StoppedBudget(spent_usd: Decimal, limit_usd: Decimal)
  BlockedSecurity(reason: Text)
  PausedDiscovery(new_files: List(Text))
  PausedApproval(approval_id: Text, tool_name: Text, risk_reason: Text)
  Cancelled(partial_reply: Text)
  FailedStep(reason: Text)
end

## Test/verification freshness tag tracked per indexed file in Recon-in-MoDB.
enum CoverageTag
  CoverageVerified
  CoverageStale
  CoverageUnknown
end

fn coverage_to_text(tag: CoverageTag) : Text
  case tag
    CoverageVerified: "VERIFIED"
    CoverageStale: "STALE"
    CoverageUnknown: "UNKNOWN"
  end
end

## Indexed source file summary stored in `mosh_code_files`.
struct CodeFileRec
  path: Text
  sha256: Text
  language: Text
  line_count: Int
  module_name: Text
  exports: List(Text)
  uses: List(Text)
  coverage: CoverageTag
  indexed_at: Time
end

## Extracted code symbol (function/struct/enum/class) stored in `mosh_code_symbols`.
struct CodeSymbolRec
  id: Text
  file_path: Text
  module_name: Text
  name: Text
  kind: Text
  signature: Text
  start_line: Int
  end_line: Int
  exported?: Bool
end

## Directional call/import relationship stored in `mosh_code_edges`.
struct CodeEdgeRec
  id: Text
  from_symbol: Text
  from_file: Text
  to_symbol: Text
  kind: Text
end

## Explicit source-file to test-file link stored in `mosh_test_links`.
struct TestLinkRec
  id: Text
  source_path: Text
  test_path: Text
  verified?: Bool
  updated_at: Time
end

## Category of curated, drift-checked repository memory.
enum MemoryKind
  MemDecision
  MemPattern
  MemDeadEnd
end

fn memory_kind_to_text(k: MemoryKind) : Text
  case k
    MemDecision: "DECISION"
    MemPattern: "PATTERN"
    MemDeadEnd: "DEAD_END"
  end
end

## Curated verified memory item persisted in `mosh_memory` and indexed in `mosh_memory` FTS.
struct VerifiedMemoryRec
  id: Text
  kind: MemoryKind
  title: Text
  body: Text
  linked_paths: List(Text)
  check_cmd: Option(Text)
  confidence_pct: Int
  drifted?: Bool
  drift_reason: Option(Text)
  updated_at: Time
end

## Language-adaptive toolchain & LSP configuration for a detected project Uniform.
struct UniformSpec
  id: Text
  language: Text
  extensions: List(Text)
  format_cmd: List(Text)
  check_cmd: List(Text)
  test_cmd: List(Text)
  lsp_program: Text
  lsp_args: List(Text)
  lsp_available?: Bool
  arvo_detected?: Bool
end

## Reverse-caller impact and coverage summary computed deterministically from Recon-in-MoDB.
struct ImpactReport
  target_path: Text
  callers: List(Text)
  caller_files: List(Text)
  linked_tests: List(Text)
  coverage: CoverageTag
end

## Tier-1 atomic pre-edit file snapshot persisted in `mosh_checkpoints` for safe `/undo`.
struct CheckpointRec
  id: Text
  session_id: Text
  file_path: Text
  before_sha256: Text
  after_sha256: Text
  before_content: Text
  created_at: Time
end

## Workspace isolation projection strategy chosen per host filesystem.
enum ProjectionStrategy
  ReflinkCow
  GitWorktreeOverlay
end

## Persistent OS workspace projection & exclusive lease record backing a Speculative World.
struct WorldWorkspaceRec
  world_id: Text
  strategy: ProjectionStrategy
  workspace_path: Text
  claimed_paths: List(Text)
  status: Text
  created_at: Time
  updated_at: Time
end

## Candidate or hot-activated self-growing Mo extension tracked with capability audit.
struct ExtensionRec
  id: Text
  module_path: Text
  sha256: Text
  capabilities: List(Text)
  exports: List(Text)
  risk_level: Text
  proposal_id: Option(Text)
  approved?: Bool
  approved_by: Text
  active?: Bool
  updated_at: Time
end

## Audit record for a cache-warmed, taint-propagating Mo-RLM `sub_lm_query`.
struct RlmSubQueryRec
  id: Text
  parent_session_id: Text
  child_session_id: Text
  prompt: Text
  answer: Text
  cost_usd: Decimal
  tainted?: Bool
  created_at: Time
end

## Persistent multi-turn conversation message stored in `mosh_messages`.
struct SessionMessageRec
  session_id: Text
  seq: Int
  msg: TurnMessage
  created_at: Time
end

## Approval decision status for interactive tool confirmation gates (`WaitingApproval`).
enum ApprovalStatus
  ApprovalPending
  ApprovalAllowedOnce
  ApprovalAllowedSession
  ApprovalDenied
end

fn approval_status_to_text(s: ApprovalStatus) : Text
  case s
    ApprovalPending: "pending"
    ApprovalAllowedOnce: "allowed_once"
    ApprovalAllowedSession: "allowed_session"
    ApprovalDenied: "denied"
  end
end

## Persisted pending or decided tool confirmation request for pause-and-resume turn control.
struct PendingApprovalRec
  id: Text
  session_id: Text
  call_id: Text
  tool_name: Text
  args_json: Text
  risk_level: Text
  risk_reason: Text
  remaining_calls_json: Text
  status: ApprovalStatus
  created_at: Time
  decided_at: Option(Time)
end

## Session-scoped standing approval grant (e.g., `"shell"`, `"mcp:github"`).
struct ApprovalGrantRec
  key: Text
  session_id: Text
  scope: Text
  granted_by: Text
  created_at: Time
end

## Durable cursor recording the active 0-LLM `Context.Folio` message & event watermark.
struct FoldCursorRec
  session_id: Text
  folded_up_to_msg_seq: Int
  folded_up_to_event_seq: Int
  folio_id: Text
  rendered_summary: Text
  preserved_untrusted_warning?: Bool
  updated_at: Time
end

## Status & diff/verification summary for one parallel speculative branch workspace.
struct SpeculationBranchRec
  world_id: Text
  label: Text
  prompt_hint: Text
  status: Text
  verify_passed?: Bool
  diff_summary: Text
  spent_usd: Decimal
  updated_at: Time
end

## Coordinated multi-branch `/speculate` experiment tracked per session in `mosh_speculations`.
struct SpeculationRec
  id: Text
  session_id: Text
  prompt: Text
  branches: List(SpeculationBranchRec)
  winner_world_id: Option(Text)
  status: Text
  created_at: Time
  updated_at: Time
end

## Scoped sub-agent delegation record persisted in `mosh_delegations`.
struct DelegationRec
  id: Text
  parent_session_id: Text
  child_session_id: Text
  role: Text
  prompt: Text
  budget_usd: Decimal
  world_id: Option(Text)
  depth: Int
  status: Text
  summary: Text
  cost_usd: Decimal
  tainted?: Bool
  created_at: Time
  finished_at: Option(Time)
end
