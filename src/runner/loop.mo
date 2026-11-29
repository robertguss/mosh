## Effect-Sandwich Agent Execution Loop (`v0.3.0`):
## 1. Reloads committed MoDB state between steps & claims prioritized `Steer` / `Queue` items.
## 2. Checks lock-free cancellation flags across SSE streaming & between tool executions.
## 3. Enforces pause-and-resume `WaitingApproval` gates for risky actions (never bypassing security).
## 4. Deterministically folds old complete user turns via 0-LLM `Context.Folio` + `FoldCursorRec`.
## 5. Supports isolated `run_world_scoped_turn` execution inside `Files.within` / `Command.within` sandboxes.
module Runner.Loop
expose LoopState(..),
build_session_system_prompt,
init_state,
rehydrate_state,
maybe_fold_folio,
force_fold_folio,
run_step,
run_step_with_bus,
run_until_paused,
run_until_paused_with_bus,
resume_after_approval,
run_world_scoped_turn,
run_delegated_child_api
use Command
use Context.CachePhysics{CacheGateVerdict, PrefixAnchor}
use Context.Folio
use Context.Shaper
use Daemon.SseBus
use Json
use Modb.Ledger{Db}
use Modb.Table
use Providers.Client
use Providers.Pricing
use Recon.Orient
use Runner.Delegate
use Runner.Inbox
use Runner.Tools{ToolDispatchOutcome}
use Security.Approvals
use Security.Capseal
use Security.Policy{PolicyVerdict}
use Store.Schema
use Store.Sessions
use Store.Taint
use Types{
  AgentStepOutcome,
  ApprovalStatus,
  DelegationRec,
  FoldCursorRec,
  InboxKind,
  ModelSpec,
  PendingApprovalRec,
  ProviderKind,
  Role,
  SessionConfig,
  SessionMessageRec,
  SessionStatus,
  TokenUsage,
  ToolCall,
  ToolResult,
  TurnEvent,
  TurnMessage,
  WorldWorkspaceRec,
  add_usage,
  approval_status_to_text,
  empty_usage
}
use Uniforms.Registry
use Worlds.Projection

struct LoopState
  session_id: Text
  config: SessionConfig
  system_prompt: Text
  anchor: PrefixAnchor
  messages: List(TurnMessage)
  seen_governance: List(Text)
  next_seq: Int
  total_usage: TokenUsage
  spent_usd: Decimal
  spent_rlm_usd: Decimal
  folded_up_to_seq: Int
  auto_approve?: Bool
  mosh_bin: Text
  delegation_depth: Int
  allowed_tools: Option(List(Text))
end

## Builds Mosh's cache-anchored session system prompt combining 12-tool engineering rules
## and the live Recon-in-MoDB `PEEK` orientation snapshot.
fn build_session_system_prompt(db: Db, files: Files, cmd: Command) : Text
  uniforms = Registry.detect_uniforms(files, cmd)
  peek = Orient.build_peek_map(db, uniforms, 30)
  rules = [
    "You are Mosh, a surgical, deterministic-first software engineer running inside a confined MoDB-backed harness.",
    "Core operating protocol (preserve prefix determinism; verify every claim from actual files and command output):",
    "1. Orientation & Navigation: Use the Recon PEEK orientation map below first instead of blind tree walks. Use `orient(path, mode=\"list\"|\"peek\"|\"impact\"|\"search\"|\"diagnostics\", ...)` for directory/outline browsing, reverse-caller impact, BM25 symbol search, and LSP diagnostics.",
    "2. Bounded Reading & LSP: Use `symbol(path, mode=\"read\"|\"definition\"|\"references\"|\"hover\"|\"diagnostics\", ...)` to slice 1-based line ranges or inspect live LSP metadata instead of dumping whole files.",
    "3. Surgical Edits & Undo Safety: Use `edit(path, mode=\"replace\"|\"multi\"|\"create\"|\"delete\", ...)` for atomic single/multi-hunk edits or file creation/deletion (auto-captures Tier-1 SHA-256 checkpoints and emits compact diffs + impact footers), or `refactor(paths, target, replacement)` for cross-file renames.",
    "4. Verification Discipline: Run `verify(program, args)` (`mo`, `cargo`, `npm`, `pytest`, `git`) after code edits and report only exact observed output and counts. Never fabricate file paths, symbols, or test results.",
    "5. Context Offloading & Mo-RLM: Oversized tool outputs are losslessly offloaded to MoDB blobs (`ref_id`). Use `ctx_query(mode=\"get\"|\"search\"|\"script\"|\"sub_lm\", ...)` cleanly.",
    "6. Verified Memory & Speculative Worlds: Use `memory(action=\"search\"|\"save\"|\"verify\", ...)` for drift-checked architectural decisions/patterns/dead ends, and `world(action=\"list\"|\"open\"|\"diff\"|\"land\"|\"drop\"|\"undo\", ...)` for isolated worktrees or checkpoint rollback.",
    "7. Governance, Approvals & MCP: `AGENTS.md` and `SKILL.md` rules auto-load on directory touch. External MCP servers are accessed through `mcp(action=\"list\"|\"search\"|\"call\", ...)` under SHA-256 pinning and mandatory taint tracking. Risky actions may prompt for user confirmation.",
    "8. Scoped Sub-Agents & Extensions: Use `delegate(role=\"research\"|\"implement\"|\"verify\", task, isolated_world?, max_cost_usd?)` to delegate bounded child subtasks, and `ext(action=\"list\"|\"propose\"|\"run\", ...)` for sandboxed admin-approved Mo extensions."
  ].join("\n")
  "#{rules}\n\n#{peek}"
end

fn init_state(
  session_id: Text,
  config: SessionConfig,
  system_prompt: Text,
  initial_messages: List(TurnMessage)
) : LoopState
  schemas_txt = Tools.tool_schemas_canonical_text()
  LoopState(
    session_id: session_id,
    config: config,
    system_prompt: system_prompt,
    anchor: CachePhysics.anchor_prefix(system_prompt, schemas_txt),
    messages: initial_messages,
    seen_governance: [],
    next_seq: 1,
    total_usage: empty_usage(),
    spent_usd: 0.to_decimal,
    spent_rlm_usd: 0.to_decimal,
    folded_up_to_seq: 0,
    auto_approve?: false,
    mosh_bin: "mosh",
    delegation_depth: 0,
    allowed_tools: None
  )
end

## Rehydrates `LoopState` from durable MoDB session metadata, `mosh_fold_cursors`, `mosh_messages`,
## `mosh_turns`, and `mosh_rlm_queries`, preserving any persisted `Role.System` prompt for KV pinning.
fn rehydrate_state(db: Db, session_id: Text, default_system_prompt: Text) : Result(LoopState, Text)
  sess = case Sessions.get_session(db, session_id)
    Error(se): return Error(Sessions.to_text(se))
    Ok(None): return Error("session '#{session_id}' not found")
    Ok(Some(s)): s
  end
  msg_recs = case Sessions.list_messages(db, session_id)
    Error(se): return Error(Sessions.to_text(se))
    Ok(recs): recs
  end
  events = case Sessions.list_turn_events(db, session_id)
    Error(se): return Error(Sessions.to_text(se))
    Ok(evs): evs
  end
  fold_opt = case Sessions.get_fold_cursor(db, session_id)
    Error(se): return Error(Sessions.to_text(se))
    Ok(fc): fc
  end
  folios = case Sessions.list_folios(db, session_id)
    Error(se): return Error(Sessions.to_text(se))
    Ok(fs): fs
  end

  var pinned_sys = default_system_prompt
  var first_checked? = false
  for rec in msg_recs
    if not first_checked?
      if (rec.msg.role is System) and not rec.msg.text.trim.empty?
        pinned_sys = rec.msg.text
      end
      first_checked? = true
    end
  end

  msg_cut_seq = case fold_opt
    Some(fc): fc.folded_up_to_msg_seq
    None: 0
  end
  var conv_msgs = []
  case fold_opt
    Some(fc): conv_msgs = conv_msgs.append(
      TurnMessage(
        role: User,
        text: fc.rendered_summary,
        tool_calls: [],
        tool_result: None,
        tainted?: fc.preserved_untrusted_warning?,
        cache_control: None
      )
    )
    None: Unit
  end
  for rec in msg_recs
    if not (rec.msg.role is System) and rec.seq > msg_cut_seq
      conv_msgs = conv_msgs.append(rec.msg)
    end
  end

  var max_ev_seq = 0
  var seen_gov = []
  for ev in events
    if ev.seq > max_ev_seq
      max_ev_seq = ev.seq
    end
    if ev.kind == "governance_loaded" and
      not ev.summary.empty? and
      not seen_gov.contains?(ev.summary)
      seen_gov = seen_gov.append(ev.summary)
    end
  end

  var max_folio_seq = case fold_opt
    Some(fc): fc.folded_up_to_event_seq
    None: 0
  end
  for f in folios
    if f.span_end_seq > max_folio_seq
      max_folio_seq = f.span_end_seq
    end
  end

  var rlm_spent = 0.to_decimal
  case Table.scan(Ledger.store(db), Schema.rlm_queries_table(), None, None, 0)
    Ok(rows):
      for pair in rows
        qrec = pair.1
        if qrec.parent_session_id == session_id
          rlm_spent += qrec.cost_usd
        end
      end
    Error(_): Unit
  end

  var del_spent = 0.to_decimal
  case Delegate.list_delegations(db, session_id)
    Ok(dels):
      for drec in dels
        del_spent += drec.cost_usd
      end
    Error(_): Unit
  end

  schemas_txt = Tools.tool_schemas_canonical_text()
  total_usage = TokenUsage(
    input_tokens: sess.total_input_tokens,
    output_tokens: sess.total_output_tokens,
    cache_read_tokens: sess.total_cache_read_tokens,
    cache_write_tokens: sess.total_cache_write_tokens
  )
  Ok(
    LoopState(
      session_id: session_id,
      config: sess.config,
      system_prompt: pinned_sys,
      anchor: CachePhysics.anchor_prefix(pinned_sys, schemas_txt),
      messages: conv_msgs,
      seen_governance: seen_gov,
      next_seq: max_ev_seq + 1,
      total_usage: total_usage,
      spent_usd: sess.total_cost_usd + rlm_spent + del_spent,
      spent_rlm_usd: rlm_spent,
      folded_up_to_seq: max_folio_seq,
      auto_approve?: false,
      mosh_bin: "mosh",
      delegation_depth: 0,
      allowed_tools: None
    )
  )
end

fn append_all_msgs(a: List(TurnMessage), b: List(TurnMessage)) : List(TurnMessage)
  var out = a
  for m in b
    out = out.append(m)
  end
  out
end

fn chars_in_messages(msgs: List(TurnMessage)) : Int
  var n = 0
  for m in msgs
    n += m.text.byte_count
    case m.tool_result
      Some(tr): n += tr.output.byte_count
      None: Unit
    end
  end
  n
end

fn clean_user_turn_start?(rec: SessionMessageRec) : Bool
  (rec.msg.role is User) and (rec.msg.tool_result is None) and
    not rec.msg.text.starts_with?("[GOVERNANCE AUTO-LOADED:") and
    not rec.msg.text.starts_with?("[FOLIO ")
end

## Returns the highest `SessionMessageRec.seq` strictly preceding `keep_tail_turns` complete
## user turns so folding never separates an `Assistant(tool_calls)` from its `Tool(tool_result)`.
fn find_safe_fold_cut(recs: List(SessionMessageRec), keep_tail_turns: Int) : Option(Int)
  var starts = []
  for r in recs
    if clean_user_turn_start?(r)
      starts = starts.append(r.seq)
    end
  end
  k = Int.max(1, keep_tail_turns)
  if starts.size <= k
    return None
  end
  tail_idx = starts.size - k
  case starts.get(tail_idx)
    Some(tail_start_seq):
      var prev_seq = 0
      for r in recs
        if not (r.msg.role is System) and r.seq < tail_start_seq
          prev_seq = r.seq
        end
      end
      if prev_seq > 0: Some(prev_seq) else: None
    None: None
  end
end

fn fold_byte_threshold(cfg: SessionConfig) : Int
  by_window = (cfg.root_model.context_window * 8) / 5
  Int.min(48000, Int.max(16000, by_window))
end

fn fallback_session_config() : SessionConfig
  SessionConfig(
    workspace_root: ".",
    root_model: ModelSpec(
      provider: AnthropicApi,
      base_url: "https://api.anthropic.com",
      model_id: "claude-sonnet-4-5",
      secret_env_name: "ANTHROPIC_API_KEY",
      max_output_tokens: 4096,
      context_window: 200000
    ),
    sub_model: ModelSpec(
      provider: GeminiApi,
      base_url: "https://generativelanguage.googleapis.com",
      model_id: "gemini-3.8-flash",
      secret_env_name: "GEMINI_API_KEY",
      max_output_tokens: 2048,
      context_window: 1000000
    ),
    uniforms: [],
    max_cost_usd: 10.to_decimal,
    rlm_sub_budget_usd: 2.to_decimal,
    strict_sandbox?: true
  )
end

fn execute_folio_fold(
  db0: Db,
  st: LoopState,
  min_events: Int,
  keep_tail_turns: Int,
  force?: Bool,
  now: Time
) : (Db, LoopState, Option(FoldCursorRec))
  byte_count = chars_in_messages(st.messages)
  if not force? and byte_count < fold_byte_threshold(st.config)
    return (db0, st, None)
  end
  recs = case Sessions.list_messages(db0, st.session_id)
    Ok(rs): rs
    Error(_): return (db0, st, None)
  end
  cut_seq = case find_safe_fold_cut(recs, keep_tail_turns)
    Some(s): s
    None: return (db0, st, None)
  end
  prev_msg_cut = case Sessions.get_fold_cursor(db0, st.session_id)
    Ok(Some(fc)): fc.folded_up_to_msg_seq
    Ok(None) | Error(_): 0
  end
  if cut_seq <= prev_msg_cut
    return (db0, st, None)
  end

  events = case Sessions.list_turn_events(db0, st.session_id)
    Ok(evs): evs
    Error(_): []
  end
  var unfolded = []
  var max_ev_seq = st.folded_up_to_seq
  for ev in events
    if ev.seq > st.folded_up_to_seq
      unfolded = unfolded.append(ev)
      if ev.seq > max_ev_seq
        max_ev_seq = ev.seq
      end
    end
  end
  if not force? and unfolded.size < min_events
    return (db0, st, None)
  end
  fold_evs = if unfolded.empty?
    [
      TurnEvent(
        session_id: st.session_id,
        seq: st.folded_up_to_seq + 1,
        kind: "turn_fold",
        summary: "folded msgs up to seq #{cut_seq}",
        payload_json: "{}",
        tokens: empty_usage(),
        cost_usd: 0.to_decimal,
        tainted?: st.messages.any?(fn(m) m.tainted? end),
        created_at: now
      )
    ]
  else
    unfolded
  end
  entry = Folio.fold_span(st.session_id, fold_evs, now)
  db1 = case Sessions.save_folio(db0, entry)
    Ok(d): d
    Error(_): return (db0, st, None)
  end
  fc = FoldCursorRec(
    session_id: st.session_id,
    folded_up_to_msg_seq: cut_seq,
    folded_up_to_event_seq: max_ev_seq,
    folio_id: entry.id,
    rendered_summary: entry.rendered_summary,
    preserved_untrusted_warning?: entry.preserved_untrusted_warning?,
    updated_at: now
  )
  db2 = case Sessions.save_fold_cursor(db1, fc, now)
    Ok(d): d
    Error(_): return (db1, st, None)
  end
  folio_msg = TurnMessage(
    role: User,
    text: entry.rendered_summary,
    tool_calls: [],
    tool_result: None,
    tainted?: entry.preserved_untrusted_warning?,
    cache_control: None
  )
  var tail_msgs = []
  for r in recs
    if not (r.msg.role is System) and r.seq > cut_seq
      tail_msgs = tail_msgs.append(r.msg)
    end
  end
  var next_st = st
  next_st.folded_up_to_seq = max_ev_seq
  next_st.messages = append_all_msgs([folio_msg], tail_msgs)
  (db2, next_st, Some(fc))
end

## Deterministically folds unfolded turns when prompt size crosses threshold with ZERO LLM calls.
fn maybe_fold_folio(db0: Db, st: LoopState, fold_window: Int, now: Time) : (Db, LoopState)
  res = execute_folio_fold(db0, st, fold_window, 4, false, now)
  (res.0, res.1)
end

## Forces turn-boundary-safe `Context.Folio` compaction for `/compact` (`POST /api/sessions/:id/fold`).
fn force_fold_folio(db0: Db, st: LoopState, keep_tail_turns: Int, now: Time) : (
  Db,
  LoopState,
  Option(FoldCursorRec)
)
  execute_folio_fold(db0, st, 1, keep_tail_turns, true, now)
end

fn truncate_preview(raw: Text, max_chars: Int) : Text
  clean = raw.replace("\r", " ").replace("\n", " ").trim
  if clean.char_count <= max_chars
    clean
  else
    "#{Text.from_chars(clean.chars.take(max_chars))}..."
  end
end

fn cap_governance_body(raw: Text, path: Text, max_bytes: Int) : Text
  if raw.byte_count <= max_bytes
    return raw
  end
  var out_chars = []
  var used = 0
  for ch in raw.chars
    ch_bytes = ch.to_text.byte_count
    if used + ch_bytes > max_bytes
      break
    end
    out_chars = out_chars.append(ch)
    used += ch_bytes
  end
  "#{Text.from_chars(out_chars)}\n... (truncated at #{max_bytes}B; use symbol(path: \"#{path}\") to inspect further)"
end

fn record_loop_event(
  db: Db,
  st0: LoopState,
  kind: Text,
  summary: Text,
  tokens: TokenUsage,
  cost_usd: Decimal,
  tainted?: Bool,
  now: Time
) : (Db, LoopState)
  ev = TurnEvent(
    session_id: st0.session_id,
    seq: st0.next_seq,
    kind: kind,
    summary: summary,
    payload_json: "{}",
    tokens: tokens,
    cost_usd: cost_usd,
    tainted?: tainted?,
    created_at: now
  )
  var st = st0
  case Sessions.record_turn_event(db, ev)
    Ok(d1):
      st.next_seq += 1
      (d1, st)
    Error(_): (db, st)
  end
end

fn emit_step_done(bus: SseBus.Publisher, st: LoopState, step_idx: Int) : Unit
  SseBus.emit(
    bus,
    "session:#{st.session_id}",
    "mosh.step.done",
    Json.Object({
      "session_id": Json.String(st.session_id),
      "step": Json.int(step_idx),
      "spent_usd": Json.String(st.spent_usd.to_text),
      "input_tokens": Json.int(st.total_usage.input_tokens),
      "output_tokens": Json.int(st.total_usage.output_tokens),
      "cache_read_tokens": Json.int(st.total_usage.cache_read_tokens),
      "cache_write_tokens": Json.int(st.total_usage.cache_write_tokens)
    })
  )
end

fn encode_tool_calls_json(calls: List(ToolCall)) : Text
  var arr = []
  for tc in calls
    arr = arr.append(
      Json.Object({
        "id": Json.String(tc.id),
        "name": Json.String(tc.name),
        "arguments_json": Json.String(tc.arguments_json)
      })
    )
  end
  Json.Array(arr).to_text
end

fn decode_tool_calls_json(raw: Text) : List(ToolCall)
  case Json.parse(raw)
    Error(_): []
    Ok(Json.Array(items)):
      var out = []
      for it in items
        id = it.text_at("id") or ""
        name = it.text_at("name") or ""
        args = it.text_at("arguments_json") or "{}"
        if not name.empty?
          out = out.append(ToolCall(id: id, name: name, arguments_json: args))
        end
      end
      out
    Ok(Json.Null) | Ok(Json.Boolean(_)) | Ok(Json.Number(_)) | Ok(Json.String(_)) | Ok(
      Json.Object(_)
    ): []
  end
end

fn handle_cancel(
  db0: Db,
  st0: LoopState,
  files: Files,
  prior_msgs: List(TurnMessage),
  partial_text: Text,
  claimed_id: Option(Text),
  bus: SseBus.Publisher,
  now: Time
) : (Db, LoopState, AgentStepOutcome)
  Schema.clear_cancel_flag(files, st0.session_id)
  var db = db0
  var st = st0
  var to_save = prior_msgs
  if not partial_text.trim.empty?
    partial_msg = TurnMessage(
      role: Assistant,
      text: partial_text,
      tool_calls: [],
      tool_result: None,
      tainted?: false,
      cache_control: None
    )
    st.messages = st.messages.append(partial_msg)
    to_save = to_save.append(partial_msg)
  end
  case claimed_id
    Some(cid):
      case Inbox.mark_delivered(db, cid, now)
        Ok(d_ok): db = d_ok
        Error(_): Unit
      end
    None: Unit
  end
  case Sessions.append_messages(db, st.session_id, to_save, now)
    Ok(dm): db = dm
    Error(_): Unit
  end
  (db_ev, st_ev) = record_loop_event(
    db,
    st,
    "cancelled",
    if partial_text.trim.empty?: "cancelled by user" else: truncate_preview(partial_text, 140),
    empty_usage(),
    0.to_decimal,
    false,
    now
  )
  db = db_ev
  st = st_ev
  case Sessions.update_session_usage(
    db,
    st.session_id,
    empty_usage(),
    Pricing.compute_cost(
      empty_usage(),
      Pricing.catalog_price(st.config.root_model.provider, st.config.root_model.model_id)
    ),
    Idle,
    false,
    now
  )
    Ok(pu): db = pu.0
    Error(_): Unit
  end
  SseBus.emit(
    bus,
    "session:#{st.session_id}",
    "mosh.turn.cancelled",
    Json.Object({
      "session_id": Json.String(st.session_id),
      "partial_reply": Json.String(partial_text)
    })
  )
  (db, st, Cancelled(partial_reply: partial_text))
end

fn inject_discovered_governance(
  db0: Db,
  st0: LoopState,
  discovered: List(Text),
  files: Files,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  now: Time
) : (Db, LoopState, List(TurnMessage))
  if discovered.empty?
    return (db0, st0, [])
  end
  var db = db0
  var st = st0
  var gov_msgs = []
  var loaded_paths = []
  for df in discovered
    case files.read_text(df)
      Ok(raw_gov):
        redacted = Capseal.redact_secrets(vault, raw_gov)
        capped = cap_governance_body(redacted, df, 8192)
        gov_msgs = gov_msgs.append(
          TurnMessage(
            role: User,
            text: "[GOVERNANCE AUTO-LOADED: #{df}]\n#{capped}",
            tool_calls: [],
            tool_result: None,
            tainted?: false,
            cache_control: None
          )
        )
        (db_g, st_g) = record_loop_event(
          db,
          st,
          "governance_loaded",
          df,
          empty_usage(),
          0.to_decimal,
          false,
          now
        )
        db = db_g
        st = st_g
        loaded_paths = loaded_paths.append(Json.String(df))
      Error(_): Unit
    end
  end
  if not loaded_paths.empty?
    SseBus.emit(
      bus,
      "session:#{st.session_id}",
      "mosh.governance.loaded",
      Json.Object({"session_id": Json.String(st.session_id), "files": Json.Array(loaded_paths)})
    )
  end
  (db, st, gov_msgs)
end

fn parse_json_decimal(obj: Json, key: Text) : Option(Decimal)
  case obj.get(key)
    Some(Json.String(s)): s.trim.to_decimal
    Some(v) if v is Json.Number(_): v.to_text.trim.to_decimal
    Some(_) | None: None
  end
end

fn filtered_tool_schemas(allowed_opt: Option(List(Text))) : List(Json)
  all = Tools.tool_schemas_json()
  case allowed_opt
    None: all
    Some(allow): all.filter(fn(t)
      name = t.text_at("name") or ""
      allow.contains?(name)
    end)
  end
end

fn schemas_canonical_for(allowed_opt: Option(List(Text))) : Text
  case allowed_opt
    None: Tools.tool_schemas_canonical_text()
    Some(_): Json.Array(filtered_tool_schemas(allowed_opt)).to_text
  end
end

fn record_shaped_tool_output(
  db0: Db,
  st0: LoopState,
  tc: ToolCall,
  raw_output: Text,
  ev_kind: Text,
  err?: Bool,
  tainted?: Bool,
  vault: Capseal.Vault,
  now: Time
) : (Db, LoopState, ToolResult)
  clean = Capseal.redact_secrets(vault, raw_output)
  shaped = Shaper.shape_output(
    st0.session_id,
    st0.next_seq,
    tc.name,
    clean,
    tainted?,
    Shaper.default_config(),
    now
  )
  var db = db0
  var st = st0
  var off_ref = None
  case shaped.offloaded
    Some(blob):
      off_ref = Some(blob.ref_id)
      case Sessions.store_blob(db, blob)
        Ok(d1): db = d1
        Error(_): Unit
      end
      (db_b, st_b) = record_loop_event(
        db,
        st,
        "blob_offload",
        blob.ref_id,
        empty_usage(),
        0.to_decimal,
        tainted?,
        now
      )
      db = db_b
      st = st_b
    None: Unit
  end
  ev_summary = if err?: truncate_preview(clean, 140) else: tc.name
  (db_e, st_e) = record_loop_event(
    db,
    st,
    if err?: "error" else: ev_kind,
    ev_summary,
    empty_usage(),
    0.to_decimal,
    tainted?,
    now
  )
  tr = ToolResult(
    call_id: tc.id,
    name: tc.name,
    output: shaped.inline_text,
    error?: err?,
    offload_ref: off_ref,
    tainted?: tainted?
  )
  (db_e, st_e, tr)
end

struct DelegateExecResult
  db: Db
  child_st: LoopState
  outcome: AgentStepOutcome
  tainted?: Bool
  diff_note: Text
end

fn outcome_to_delegation_summary(out: AgentStepOutcome, max_steps: Int, tainted?: Bool) : (
  Text,
  Text,
  Bool
)
  case out
    Finished(reply: r, usage: _, cost: _): (
      if tainted?: "completed_tainted" else: "completed",
      r,
      false
    )
    Continued(tool_count: n, usage: _, cost: _): (
      "completed",
      "child delegation reached max_steps=#{max_steps} after #{n} tool calls",
      false
    )
    StoppedBudget(spent_usd: s, limit_usd: l): (
      "budget_stopped",
      "child delegation budget exceeded ($#{s.to_text} >= $#{l.to_text})",
      true
    )
    BlockedSecurity(reason: r): ("blocked_security", "child blocked by security: #{r}", true)
    PausedDiscovery(new_files: fs): (
      "completed",
      "child discovered governance files: #{fs.join(", ")}",
      false
    )
    PausedApproval(approval_id: aid, tool_name: tname, risk_reason: rr): (
      "paused_approval",
      "child paused for approval #{aid} (#{tname}): #{rr}",
      true
    )
    Cancelled(partial_reply: p): ("cancelled", "child cancelled: #{p}", true)
    FailedStep(reason: r): ("failed", r, true)
  end
end

fn execute_delegated_child(
  db0: Db,
  del_rec: DelegationRec,
  parent_cfg: SessionConfig,
  ws_opt: Option(WorldWorkspaceRec),
  files: Files,
  cmd: Command,
  net: Network,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  mosh_bin: Text,
  max_steps: Int,
  parent_auto_approve?: Bool,
  now: Time
) : DelegateExecResult
  child_cfg = Delegate.build_child_config(parent_cfg, del_rec.budget_usd)
  allow = Delegate.allowed_tools_for_role(del_rec.role, del_rec.depth)
  allow_opt = Some(allow)
  schemas_txt = schemas_canonical_for(allow_opt)

  case ws_opt
    Some(ws):
      ws_files = files.within(ws.workspace_path)
      ws_cmd = cmd.within(ws.workspace_path)
      ws_db_path = ".mosh/worlds/#{ws.world_id}.run.modb"
      if files.exists?(ws_db_path)
        _rm0 = files.remove(ws_db_path)
      end
      var ws_db = case Schema.open_state(files, ws_db_path, now)
        Ok(d): d
        Error(le): return DelegateExecResult(
          db: db0,
          child_st: init_state(del_rec.child_session_id, child_cfg, "error", []),
          outcome: FailedStep(reason: "delegated world db init error: #{le.to_text}"),
          tainted?: del_rec.tainted?,
          diff_note: ""
        )
      end
      case Sessions.create_session(
        ws_db,
        del_rec.child_session_id,
        del_rec.id,
        child_cfg,
        Some(ws.world_id),
        Some(del_rec.parent_session_id),
        now
      )
        Ok(sp): ws_db = sp.0
        Error(_): Unit
      end
      if del_rec.tainted?
        case Taint.ensure_session(ws_db, del_rec.child_session_id, now)
          Ok(tp):
            case Taint.record_untrusted(
              tp.0,
              del_rec.child_session_id,
              "inherited:#{del_rec.parent_session_id}",
              now
            )
              Ok(tp2): ws_db = tp2.0
              Error(_): ws_db = tp.0
            end
          Error(_): Unit
        end
      end
      case Inbox.enqueue(
        ws_db,
        "inb_#{del_rec.id}_1",
        del_rec.child_session_id,
        Queue,
        "delegate",
        del_rec.prompt,
        1,
        now
      )
        Ok(ip): ws_db = ip.0
        Error(_): Unit
      end
      child_sys = build_session_system_prompt(ws_db, ws_files, ws_cmd)
      var child_st = init_state(del_rec.child_session_id, child_cfg, child_sys, [])
      child_st.anchor = CachePhysics.anchor_prefix(child_sys, schemas_txt)
      child_st.auto_approve? = true
      child_st.mosh_bin = mosh_bin
      child_st.delegation_depth = del_rec.depth
      child_st.allowed_tools = allow_opt
      (ws_db_end, child_st_end, out) = run_until_paused_with_bus(
        ws_db,
        child_st,
        net,
        ws_files,
        ws_cmd,
        vault,
        bus,
        max_steps,
        now
      )
      msg_taint? = child_st_end.messages.any?(fn(m) m.tainted? end)
      db_taint? = case Taint.ensure_session(ws_db_end, del_rec.child_session_id, now)
        Ok(tp): Taint.session_tainted?(tp.1)
        Error(_): false
      end
      if files.exists?(ws_db_path)
        _rm1 = files.remove(ws_db_path)
      end
      (diff_sum, _diff_body) = case Projection.diff_speculative_world(db0, files, ws.world_id)
        Ok(p): p
        Error(_): ("no diff", "")
      end
      DelegateExecResult(
        db: db0,
        child_st: child_st_end,
        outcome: out,
        tainted?: del_rec.tainted? or msg_taint? or db_taint?,
        diff_note: "world=#{ws.world_id} (#{diff_sum})"
      )
    None:
      child_sys = build_session_system_prompt(db0, files, cmd)
      sys_msg = TurnMessage(
        role: System,
        text: child_sys,
        tool_calls: [],
        tool_result: None,
        tainted?: false,
        cache_control: None
      )
      var db_in = case Sessions.append_messages(db0, del_rec.child_session_id, [sys_msg], now)
        Ok(d_m): d_m
        Error(_): db0
      end
      case Inbox.enqueue(
        db_in,
        "inb_#{del_rec.id}_1",
        del_rec.child_session_id,
        Queue,
        "delegate",
        del_rec.prompt,
        1,
        now
      )
        Ok(ip): db_in = ip.0
        Error(_): Unit
      end
      var child_st = init_state(del_rec.child_session_id, child_cfg, child_sys, [])
      child_st.anchor = CachePhysics.anchor_prefix(child_sys, schemas_txt)
      child_st.auto_approve? = parent_auto_approve? or (del_rec.role != "implement")
      child_st.mosh_bin = mosh_bin
      child_st.delegation_depth = del_rec.depth
      child_st.allowed_tools = allow_opt
      (db_end, child_st_end, out) = run_until_paused_with_bus(
        db_in,
        child_st,
        net,
        files,
        cmd,
        vault,
        bus,
        max_steps,
        now
      )
      msg_taint? = child_st_end.messages.any?(fn(m) m.tainted? end)
      (db_tcheck, db_taint?) = case Taint.ensure_session(db_end, del_rec.child_session_id, now)
        Ok(tp): (tp.0, Taint.session_tainted?(tp.1))
        Error(_): (db_end, false)
      end
      DelegateExecResult(
        db: db_tcheck,
        child_st: child_st_end,
        outcome: out,
        tainted?: del_rec.tainted? or msg_taint? or db_taint?,
        diff_note: ""
      )
  end
end

fn dispatch_delegate_tool(
  db0: Db,
  st0: LoopState,
  tc: ToolCall,
  files: Files,
  cmd: Command,
  net: Network,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  step_idx: Int,
  now: Time
) : (Db, LoopState, TurnMessage, List(Text))
  args = case Json.parse(tc.arguments_json)
    Ok(v): v
    Error(_): Json.Object({})
  end
  raw_role = args.text_at("role") or "research"
  task = args.text_at("task") or ""
  isolated? = args.bool_at("isolated_world") or (args.bool_at("isolated_world?") or false)
  req_budget_opt = parse_json_decimal(args, "max_cost_usd")
  max_steps = Int.max(1, Int.min(6, args.int_at("max_steps") or 4))

  del_id = "del_#{st0.session_id}_#{st0.next_seq}"
  prep = Delegate.prepare_delegation(
    db0,
    files,
    cmd,
    del_id,
    st0.session_id,
    st0.config,
    st0.spent_usd,
    st0.delegation_depth,
    raw_role,
    task,
    isolated?,
    req_budget_opt,
    now
  )
  case prep
    Error(de):
      (db_err, st_err, tr_err) = record_shaped_tool_output(
        db0,
        st0,
        tc,
        Delegate.to_text(de),
        "error",
        true,
        false,
        vault,
        now
      )
      SseBus.emit(
        bus,
        "session:#{st0.session_id}",
        "mosh.tool.done",
        Json.Object({
          "session_id": Json.String(st0.session_id),
          "step": Json.int(step_idx),
          "call_id": Json.String(tc.id),
          "name": Json.String(tc.name),
          "ok": Json.Boolean(false),
          "tainted": Json.Boolean(false),
          "summary": Json.String(truncate_preview(tr_err.output, 140))
        })
      )
      tmsg_err = TurnMessage(
        role: Tool,
        text: tr_err.output,
        tool_calls: [],
        tool_result: Some(tr_err),
        tainted?: false,
        cache_control: None
      )
      (db_err, st_err, tmsg_err, [])
    Ok((db_p, del_rec, ws_opt)):
      SseBus.emit(bus, "session:#{st0.session_id}", "mosh.delegation.started", del_rec.to_json)
      dres = execute_delegated_child(
        db_p,
        del_rec,
        st0.config,
        ws_opt,
        files,
        cmd,
        net,
        vault,
        bus,
        st0.mosh_bin,
        max_steps,
        st0.auto_approve?,
        now
      )
      var db = dres.db
      var st = st0
      st.spent_usd += dres.child_st.spent_usd
      child_tainted? = dres.tainted?
      if child_tainted?
        case Taint.record_untrusted(db, st.session_id, "delegate:#{del_rec.id}", now)
          Ok(tp): db = tp.0
          Error(_): Unit
        end
      end
      (status_txt, raw_sum, err?) = outcome_to_delegation_summary(
        dres.outcome,
        max_steps,
        child_tainted?
      )
      clean_sum = Capseal.redact_secrets(vault, raw_sum)
      (db_comp, final_rec) = case Delegate.complete_delegation(
        db,
        del_rec.id,
        status_txt,
        clean_sum,
        dres.child_st.spent_usd,
        child_tainted?,
        now
      )
        Ok(pair): pair
        Error(_): (db, del_rec)
      end
      db = db_comp
      SseBus.emit(bus, "session:#{st.session_id}", "mosh.delegation.completed", final_rec.to_json)
      world_line = if dres.diff_note.empty?
        ""
      else
        "\n#{dres.diff_note}"
      end
      header = "[DELEGATION #{final_rec.id} | role=#{final_rec.role} | status=#{final_rec.status} | cost=$#{final_rec
        .cost_usd.to_text} USD | tainted=#{final_rec.tainted?}]#{world_line}"
      full_out = if clean_sum.empty?: header else: "#{header}\n#{clean_sum}"
      (db_out, st_out, tr) = record_shaped_tool_output(
        db,
        st,
        tc,
        full_out,
        "delegation_done",
        err?,
        child_tainted?,
        vault,
        now
      )
      SseBus.emit(
        bus,
        "session:#{st_out.session_id}",
        "mosh.tool.done",
        Json.Object({
          "session_id": Json.String(st_out.session_id),
          "step": Json.int(step_idx),
          "call_id": Json.String(tc.id),
          "name": Json.String(tc.name),
          "ok": Json.Boolean(not tr.error?),
          "tainted": Json.Boolean(tr.tainted?),
          "summary": Json.String(truncate_preview(tr.output, 140))
        })
      )
      tmsg = TurnMessage(
        role: Tool,
        text: tr.output,
        tool_calls: [],
        tool_result: Some(tr),
        tainted?: tr.tainted?,
        cache_control: None
      )
      (db_out, st_out, tmsg, [])
  end
end

fn dispatch_single_tool(
  db0: Db,
  st0: LoopState,
  tc: ToolCall,
  files: Files,
  cmd: Command,
  net: Network,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  step_idx: Int,
  now: Time
) : (Db, LoopState, TurnMessage, List(Text))
  var db = db0
  var st = st0
  SseBus.emit(
    bus,
    "session:#{st.session_id}",
    "mosh.tool.start",
    Json.Object({
      "session_id": Json.String(st.session_id),
      "step": Json.int(step_idx),
      "call_id": Json.String(tc.id),
      "name": Json.String(tc.name),
      "args_preview": Json.String(truncate_preview(tc.arguments_json, 120))
    })
  )
  case st.allowed_tools
    Some(allow) if not allow.contains?(tc.name):
      msg = "tool '#{tc.name}' is not allowed in scoped delegation (allowed: #{allow.join(", ")})"
      (db_r, st_r, tr_r) = record_shaped_tool_output(
        db,
        st,
        tc,
        msg,
        "error",
        true,
        false,
        vault,
        now
      )
      SseBus.emit(
        bus,
        "session:#{st_r.session_id}",
        "mosh.tool.done",
        Json.Object({
          "session_id": Json.String(st_r.session_id),
          "step": Json.int(step_idx),
          "call_id": Json.String(tc.id),
          "name": Json.String(tc.name),
          "ok": Json.Boolean(false),
          "tainted": Json.Boolean(false),
          "summary": Json.String(truncate_preview(tr_r.output, 140))
        })
      )
      tmsg_r = TurnMessage(
        role: Tool,
        text: tr_r.output,
        tool_calls: [],
        tool_result: Some(tr_r),
        tainted?: false,
        cache_control: None
      )
      return (db_r, st_r, tmsg_r, [])
    Some(_) | None: Unit
  end
  if tc.name == "delegate"
    return dispatch_delegate_tool(db, st, tc, files, cmd, net, vault, bus, step_idx, now)
  end
  outcome = Tools.execute_tool_call_v3(
    db,
    st.session_id,
    st.next_seq,
    tc,
    files,
    cmd,
    net,
    st.config,
    st.spent_rlm_usd,
    st.mosh_bin,
    vault,
    st.seen_governance,
    now
  )
  case outcome
    ToolCompleted(
      db: d_after,
      result: tr,
      tainted?: tainted_hit,
      discovered_files: disc,
      next_seq: nseq,
      rlm_cost_usd: rlm_c
    ):
      db = d_after
      st.next_seq = nseq
      st.spent_rlm_usd += rlm_c
      st.spent_usd += rlm_c
      if tainted_hit
        case Taint.record_untrusted(db, st.session_id, tc.name, now)
          Ok(tpair): db = tpair.0
          Error(_): Unit
        end
      end
      var fresh_disc = []
      for df in disc
        if not st.seen_governance.contains?(df)
          st.seen_governance = st.seen_governance.append(df)
          fresh_disc = fresh_disc.append(df)
        end
      end
      SseBus.emit(
        bus,
        "session:#{st.session_id}",
        "mosh.tool.done",
        Json.Object({
          "session_id": Json.String(st.session_id),
          "step": Json.int(step_idx),
          "call_id": Json.String(tc.id),
          "name": Json.String(tc.name),
          "ok": Json.Boolean(not tr.error?),
          "tainted": Json.Boolean(tr.tainted?),
          "summary": Json.String(truncate_preview(tr.output, 140))
        })
      )
      tmsg = TurnMessage(
        role: Tool,
        text: tr.output,
        tool_calls: [],
        tool_result: Some(tr),
        tainted?: tr.tainted?,
        cache_control: None
      )
      (db, st, tmsg, fresh_disc)
  end
end

fn zero_cost(st: LoopState) : Types.CostBreakdown
  rate = Pricing.catalog_price(st.config.root_model.provider, st.config.root_model.model_id)
  Pricing.compute_cost(empty_usage(), rate)
end

enum BatchExecResult
  BatchCompleted(db: Db, st: LoopState, msgs: List(TurnMessage))
  BatchPausedApproval(
    db: Db,
    st: LoopState,
    msgs: List(TurnMessage),
    approval_id: Text,
    tool_name: Text,
    risk_reason: Text
  )
  BatchCancelled(db: Db, st: LoopState, msgs: List(TurnMessage))
end

fn execute_tool_batch(
  db0: Db,
  st0: LoopState,
  calls: List(ToolCall),
  initial_msgs: List(TurnMessage),
  skip_first_gate?: Bool,
  files: Files,
  cmd: Command,
  net: Network,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  step_idx: Int,
  now: Time
) : BatchExecResult
  var db = db0
  var st = st0
  var batch_msgs = initial_msgs
  var discovered_all = []
  policy = Policy.load_workspace_policy(files)

  for (idx, tc) in calls.enumerate
    if Schema.is_cancel_requested?(files, st.session_id)
      for rem_tc in calls.drop(idx)
        c_tr = ToolResult(
          call_id: rem_tc.id,
          name: rem_tc.name,
          output: "[Cancelled by user before execution]",
          error?: true,
          offload_ref: None,
          tainted?: false
        )
        batch_msgs = batch_msgs.append(
          TurnMessage(
            role: Tool,
            text: c_tr.output,
            tool_calls: [],
            tool_result: Some(c_tr),
            tainted?: false,
            cache_control: None
          )
        )
      end
      (db_g, st_g, gov_m) = inject_discovered_governance(
        db,
        st,
        discovered_all,
        files,
        vault,
        bus,
        now
      )
      return BatchCancelled(db: db_g, st: st_g, msgs: append_all_msgs(batch_msgs, gov_m))
    end

    p_verdict = Policy.evaluate_tool_policy(policy, tc)
    var skip_approval_by_policy? = false
    var policy_risk_opt = None
    case p_verdict
      VerdictHardBlocked(reason: br) | VerdictDenied(reason: br):
        SseBus.emit(
          bus,
          "session:#{st.session_id}",
          "mosh.tool.start",
          Json.Object({
            "session_id": Json.String(st.session_id),
            "step": Json.int(step_idx),
            "call_id": Json.String(tc.id),
            "name": Json.String(tc.name),
            "args_preview": Json.String(truncate_preview(tc.arguments_json, 120))
          })
        )
        block_msg = "Policy/security blocked '#{tc.name}': #{br}"
        (db_blk, st_blk, tr_blk) = record_shaped_tool_output(
          db,
          st,
          tc,
          block_msg,
          "error",
          true,
          false,
          vault,
          now
        )
        db = db_blk
        st = st_blk
        SseBus.emit(
          bus,
          "session:#{st.session_id}",
          "mosh.tool.done",
          Json.Object({
            "session_id": Json.String(st.session_id),
            "step": Json.int(step_idx),
            "call_id": Json.String(tc.id),
            "name": Json.String(tc.name),
            "ok": Json.Boolean(false),
            "tainted": Json.Boolean(false),
            "summary": Json.String(truncate_preview(tr_blk.output, 140))
          })
        )
        batch_msgs = batch_msgs.append(
          TurnMessage(
            role: Tool,
            text: tr_blk.output,
            tool_calls: [],
            tool_result: Some(tr_blk),
            tainted?: false,
            cache_control: None
          )
        )
        continue
      VerdictAllowed(reason: _): skip_approval_by_policy? = true
      VerdictAsk(scope: sc, risk_level: rl, reason: rr): policy_risk_opt = Some((sc, rl, rr))
      VerdictDefault: Unit
    end

    gate_check? = not (idx == 0 and skip_first_gate?) and
      not st.auto_approve? and
      not skip_approval_by_policy?
    if gate_check?
      effective_risk = case policy_risk_opt
        Some(r): Some(r)
        None: Approvals.classify_tool_risk(tc)
      end
      case effective_risk
        Some(rinfo):
          scope = rinfo.0
          rlevel = rinfo.1
          rreason = rinfo.2
          if not Approvals.has_session_grant?(db, st.session_id, scope)
            (db_g, st_g, gov_m) = inject_discovered_governance(
              db,
              st,
              discovered_all,
              files,
              vault,
              bus,
              now
            )
            db = db_g
            st = st_g
            batch_msgs = append_all_msgs(batch_msgs, gov_m)
            appr_id = "appr_#{st.session_id}_#{st.next_seq}"
            rem_json = encode_tool_calls_json(calls.drop(idx + 1))
            prec = PendingApprovalRec(
              id: appr_id,
              session_id: st.session_id,
              call_id: tc.id,
              tool_name: tc.name,
              args_json: tc.arguments_json,
              risk_level: rlevel,
              risk_reason: rreason,
              remaining_calls_json: rem_json,
              status: ApprovalPending,
              created_at: now,
              decided_at: None
            )
            case Approvals.create_pending_approval(db, prec)
              Ok(ap): db = ap.0
              Error(_): Unit
            end
            SseBus.emit(
              bus,
              "session:#{st.session_id}",
              "mosh.approval.requested",
              Json.Object({
                "session_id": Json.String(st.session_id),
                "approval_id": Json.String(appr_id),
                "call_id": Json.String(tc.id),
                "tool_name": Json.String(tc.name),
                "risk_level": Json.String(rlevel),
                "risk_reason": Json.String(rreason),
                "args_preview": Json.String(truncate_preview(tc.arguments_json, 140))
              })
            )
            return BatchPausedApproval(
              db: db,
              st: st,
              msgs: batch_msgs,
              approval_id: appr_id,
              tool_name: tc.name,
              risk_reason: rreason
            )
          end
        None: Unit
      end
    end

    (db1, st1, tmsg, disc) = dispatch_single_tool(
      db,
      st,
      tc,
      files,
      cmd,
      net,
      vault,
      bus,
      step_idx,
      now
    )
    db = db1
    st = st1
    batch_msgs = batch_msgs.append(tmsg)
    for d in disc
      if not discovered_all.contains?(d)
        discovered_all = discovered_all.append(d)
      end
    end
  end

  (db_g, st_g, gov_m) = inject_discovered_governance(db, st, discovered_all, files, vault, bus, now)
  BatchCompleted(db: db_g, st: st_g, msgs: append_all_msgs(batch_msgs, gov_m))
end

fn run_step_internal(
  db0: Db,
  st0: LoopState,
  net: Network,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  step_idx: Int,
  sub_task?: Bool,
  now: Time
) : (Db, LoopState, AgentStepOutcome)
  if Schema.is_cancel_requested?(files, st0.session_id)
    return handle_cancel(db0, st0, files, [], "", None, bus, now)
  end

  var db = case Taint.ensure_session(db0, st0.session_id, now)
    Ok(pair): pair.0
    Error(te): return (db0, st0, BlockedSecurity(reason: te.to_text))
  end

  var st = st0
  var step_msgs = []
  var claimed_id = None
  case Inbox.claim_next_prioritized(db, st.session_id, now)
    Ok(pair):
      db = pair.0
      case pair.1
        Some(item):
          claimed_id = Some(item.id)
          is_steer? = item.kind is Steer
          prefix = if is_steer?: "[STEER from #{item.sender}] " else: ""
          user_msg = TurnMessage(
            role: User,
            text: "#{prefix}#{item.body}",
            tool_calls: [],
            tool_result: None,
            tainted?: false,
            cache_control: None
          )
          st.messages = st.messages.append(user_msg)
          step_msgs = step_msgs.append(user_msg)
          if is_steer?
            SseBus.emit(
              bus,
              "session:#{st.session_id}",
              "mosh.steer.applied",
              Json.Object({
                "session_id": Json.String(st.session_id),
                "sender": Json.String(item.sender),
                "preview": Json.String(truncate_preview(item.body, 100))
              })
            )
          end
        None: Unit
      end
    Error(_): Unit
  end

  (db1, st1, fold_opt) = execute_folio_fold(db, st, 12, 4, false, now)
  db = db1
  st = st1
  case fold_opt
    Some(fc): SseBus.emit(
      bus,
      "session:#{st.session_id}",
      "mosh.folio.folded",
      Json.Object({
        "session_id": Json.String(st.session_id),
        "folio_id": Json.String(fc.folio_id),
        "msg_seq": Json.int(fc.folded_up_to_msg_seq)
      })
    )
    None: Unit
  end

  spec = Client.choose_model(st.config, sub_task?)
  rate = Pricing.catalog_price(spec.provider, spec.model_id)
  schemas = filtered_tool_schemas(st.allowed_tools)
  schemas_txt = schemas_canonical_for(st.allowed_tools)
  verdict = CachePhysics.evaluate_turn_budget(
    st.spent_usd,
    st.config.max_cost_usd,
    st.anchor,
    st.system_prompt,
    schemas_txt,
    chars_in_messages(st.messages),
    rate
  )
  case verdict
    BudgetRefused(spent_usd: s, limit_usd: l):
      (db_b, st_b) = record_loop_event(
        db,
        st,
        "error",
        "budget stopped ($#{s} >= $#{l})",
        empty_usage(),
        0.to_decimal,
        false,
        now
      )
      return (db_b, st_b, StoppedBudget(spent_usd: s, limit_usd: l))
    CacheHitExpected(estimated_cost_usd: _, estimated_savings_usd: _): Unit
    CacheMissWarning(reason: _, estimated_miss_cost_usd: _): Unit
  end

  cancel_p = Schema.cancel_flag_path(st.session_id)
  case Client.complete_turn_cancellable(
    net,
    vault,
    spec,
    st.system_prompt,
    st.messages,
    schemas,
    bus,
    st.session_id,
    step_idx,
    Some(files),
    Some(cancel_p)
  )
    Error(pe):
      if pe is Client.StreamCancelled(partial_text: ptxt)
        return handle_cancel(db, st, files, step_msgs, ptxt, claimed_id, bus, now)
      end
      err_txt = Client.to_text(pe)
      case claimed_id
        Some(cid):
          case Inbox.mark_failed(db, cid, err_txt, now)
            Ok(d_fail): db = d_fail
            Error(_): Unit
          end
        None: Unit
      end
      (db_e, st_e) = record_loop_event(
        db,
        st,
        "error",
        err_txt,
        empty_usage(),
        0.to_decimal,
        false,
        now
      )
      return (db_e, st_e, FailedStep(reason: err_txt))
    Ok(reply):
      st.total_usage = add_usage(st.total_usage, reply.usage)
      st.spent_usd += reply.cost.total_usd

      assistant_msg = TurnMessage(
        role: Assistant,
        text: reply.text,
        tool_calls: reply.tool_calls,
        tool_result: None,
        tainted?: false,
        cache_control: None
      )
      st.messages = st.messages.append(assistant_msg)
      step_msgs = step_msgs.append(assistant_msg)

      case claimed_id
        Some(cid):
          case Inbox.mark_delivered(db, cid, now)
            Ok(d_ok): db = d_ok
            Error(_): Unit
          end
        None: Unit
      end

      if reply.tool_calls.empty?
        case Sessions.append_messages(db, st.session_id, step_msgs, now)
          Ok(d_m): db = d_m
          Error(_): Unit
        end
        (db_r, st_r) = record_loop_event(
          db,
          st,
          "assistant_reply",
          reply.text,
          reply.usage,
          reply.cost.total_usd,
          false,
          now
        )
        db = db_r
        st = st_r
        case Sessions.update_session_usage(
          db,
          st.session_id,
          reply.usage,
          reply.cost,
          Completed,
          true,
          now
        )
          Ok(pair_u): db = pair_u.0
          Error(_): Unit
        end
        emit_step_done(bus, st, step_idx)
        return (db, st, Finished(reply: reply.text, usage: reply.usage, cost: reply.cost))
      end

      case execute_tool_batch(
        db,
        st,
        reply.tool_calls,
        [],
        false,
        files,
        cmd,
        net,
        vault,
        bus,
        step_idx,
        now
      )
        BatchCancelled(db: db_c, st: st_c, msgs: done_tail):
          to_save_c = append_all_msgs(step_msgs, done_tail)
          var st_c2 = st_c
          st_c2.messages = append_all_msgs(st_c.messages, done_tail)
          return handle_cancel(db_c, st_c2, files, to_save_c, "", None, bus, now)
        BatchPausedApproval(
          db: db_p,
          st: st_p,
          msgs: partial_tail,
          approval_id: aid,
          tool_name: tname,
          risk_reason: rreason
        ):
          var st_next = st_p
          st_next.messages = append_all_msgs(st_p.messages, partial_tail)
          to_save = append_all_msgs(step_msgs, partial_tail)
          db_saved = case Sessions.append_messages(db_p, st_next.session_id, to_save, now)
            Ok(d_m): d_m
            Error(_): db_p
          end
          db_u = case Sessions.update_session_usage(
            db_saved,
            st_next.session_id,
            reply.usage,
            reply.cost,
            WaitingApproval,
            false,
            now
          )
            Ok(pair_u): pair_u.0
            Error(_): db_saved
          end
          emit_step_done(bus, st_next, step_idx)
          return (
            db_u,
            st_next,
            PausedApproval(approval_id: aid, tool_name: tname, risk_reason: rreason)
          )
        BatchCompleted(db: db_b, st: st_b, msgs: combined_tail):
          var st_done = st_b
          st_done.messages = append_all_msgs(st_b.messages, combined_tail)
          to_save = append_all_msgs(step_msgs, combined_tail)
          var db_fin = case Sessions.append_messages(db_b, st_done.session_id, to_save, now)
            Ok(d_m): d_m
            Error(_): db_b
          end
          db_fin = case Sessions.update_session_usage(
            db_fin,
            st_done.session_id,
            reply.usage,
            reply.cost,
            Running,
            true,
            now
          )
            Ok(pair_u): pair_u.0
            Error(_): db_fin
          end
          emit_step_done(bus, st_done, step_idx)
          (
            db_fin,
            st_done,
            Continued(tool_count: reply.tool_calls.size, usage: reply.usage, cost: reply.cost)
          )
      end
  end
end

## Executes a single bounded agent turn step without live SSE bus emission (unit test / offline path).
fn run_step(
  db0: Db,
  st0: LoopState,
  net: Network,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  sub_task?: Bool,
  now: Time
) : (Db, LoopState, AgentStepOutcome)
  run_step_internal(db0, st0, net, files, cmd, vault, SseBus.disabled(net), 1, sub_task?, now)
end

## Executes a single bounded agent turn step with live mid-turn SSE bus streaming.
fn run_step_with_bus(
  db0: Db,
  st0: LoopState,
  net: Network,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  step_idx: Int,
  sub_task?: Bool,
  now: Time
) : (Db, LoopState, AgentStepOutcome)
  run_step_internal(db0, st0, net, files, cmd, vault, bus, step_idx, sub_task?, now)
end

## Executes consecutive bounded turn steps (`Continued`), reloading latest committed MoDB state
## before step 2+ so concurrent `/steer` items claim immediately, until pause/cancel/completion.
fn run_until_paused_with_bus(
  db0: Db,
  st0: LoopState,
  net: Network,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  max_steps: Int,
  now: Time
) : (Db, LoopState, AgentStepOutcome)
  var db = db0
  var st = st0
  var step = 0
  var last_outcome = FailedStep(reason: "max_steps <= 0")
  while step < max_steps
    if step > 0 and files.exists?(Schema.state_file_path)
      case Schema.open_state(files, Schema.state_file_path, now)
        Ok(fresh_db): db = fresh_db
        Error(_): Unit
      end
    end
    (d1, s1, out) = run_step_with_bus(db, st, net, files, cmd, vault, bus, step + 1, false, now)
    db = d1
    st = s1
    last_outcome = out
    step += 1
    case out
      Continued(tool_count: _, usage: _, cost: _): Unit
      Finished(reply: _, usage: _, cost: _): return (db, st, out)
      StoppedBudget(spent_usd: _, limit_usd: _): return (db, st, out)
      BlockedSecurity(reason: _): return (db, st, out)
      PausedDiscovery(new_files: _): return (db, st, out)
      PausedApproval(approval_id: _, tool_name: _, risk_reason: _): return (db, st, out)
      Cancelled(partial_reply: _): return (db, st, out)
      FailedStep(reason: _): return (db, st, out)
    end
  end
  (db, st, last_outcome)
end

## Executes consecutive bounded turn steps (`Continued`) up to `max_steps` cleanly.
fn run_until_paused(
  db0: Db,
  st0: LoopState,
  net: Network,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  max_steps: Int,
  now: Time
) : (Db, LoopState, AgentStepOutcome)
  run_until_paused_with_bus(db0, st0, net, files, cmd, vault, SseBus.disabled(net), max_steps, now)
end

## Records a user approval decision (`allow_once`, `allow_session`, `deny`), runs the gated tool
## plus any remaining calls from the paused step, and resumes multi-step execution.
fn resume_after_approval(
  db0: Db,
  files: Files,
  cmd: Command,
  net: Network,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  mosh_bin: Text,
  session_id: Text,
  approval_id: Text,
  decision: ApprovalStatus,
  approver: Text,
  auto_approve?: Bool,
  max_steps: Int,
  now: Time
) : (Db, LoopState, AgentStepOutcome)
  case Approvals.get_approval(db0, approval_id)
    Ok(Some(existing)) if existing.session_id != session_id:
      fallback_sys = build_session_system_prompt(db0, files, cmd)
      st_err = case rehydrate_state(db0, session_id, fallback_sys)
        Ok(s): s
        Error(_): init_state(session_id, fallback_session_config(), fallback_sys, [])
      end
      return (
        db0,
        st_err,
        FailedStep(reason: "approval '#{approval_id}' does not belong to session '#{session_id}'")
      )
    Ok(Some(_)) | Ok(None) | Error(_): Unit
  end
  (db1, rec) = case Approvals.decide_approval(db0, approval_id, decision, approver, now)
    Error(ae):
      fallback_sys = build_session_system_prompt(db0, files, cmd)
      st_err = case rehydrate_state(db0, session_id, fallback_sys)
        Ok(s): s
        Error(_): init_state(session_id, fallback_session_config(), fallback_sys, [])
      end
      return (db0, st_err, FailedStep(reason: Approvals.to_text(ae)))
    Ok(pair): pair
  end

  SseBus.emit(
    bus,
    "session:#{session_id}",
    "mosh.approval.decided",
    Json.Object({
      "session_id": Json.String(session_id),
      "approval_id": Json.String(approval_id),
      "decision": Json.String(approval_status_to_text(decision)),
      "tool_name": Json.String(rec.tool_name)
    })
  )

  default_sys = build_session_system_prompt(db1, files, cmd)
  var st = case rehydrate_state(db1, session_id, default_sys)
    Ok(s): s
    Error(err): return (
      db1,
      init_state(session_id, fallback_session_config(), default_sys, []),
      FailedStep(reason: err)
    )
  end
  st.auto_approve? = auto_approve?
  st.mosh_bin = mosh_bin

  gated_call = ToolCall(id: rec.call_id, name: rec.tool_name, arguments_json: rec.args_json)
  rem_calls = decode_tool_calls_json(rec.remaining_calls_json)

  (db2, st2, initial_tail, queue_calls, skip_first?) = if decision is ApprovalDenied
    denied_tr = ToolResult(
      call_id: rec.call_id,
      name: rec.tool_name,
      output: "Tool '#{rec.tool_name}' was denied by user (#{rec.risk_reason}). Do not retry identical denied call.",
      error?: true,
      offload_ref: None,
      tainted?: false
    )
    (db_d, st_d) = record_loop_event(
      db1,
      st,
      "approval_denied",
      "denied #{rec.tool_name}",
      empty_usage(),
      0.to_decimal,
      false,
      now
    )
    denied_msg = TurnMessage(
      role: Tool,
      text: denied_tr.output,
      tool_calls: [],
      tool_result: Some(denied_tr),
      tainted?: false,
      cache_control: None
    )
    (db_d, st_d, [denied_msg], rem_calls, false)
  else
    all_calls = [gated_call]
    var full = all_calls
    for rc in rem_calls
      full = full.append(rc)
    end
    (db1, st, [], full, true)
  end

  if queue_calls.empty?
    var st_ready = st2
    st_ready.messages = append_all_msgs(st2.messages, initial_tail)
    db_saved = case Sessions.append_messages(db2, session_id, initial_tail, now)
      Ok(d_m): d_m
      Error(_): db2
    end
    return run_until_paused_with_bus(
      db_saved,
      st_ready,
      net,
      files,
      cmd,
      vault,
      bus,
      max_steps,
      now
    )
  end

  case execute_tool_batch(
    db2,
    st2,
    queue_calls,
    initial_tail,
    skip_first?,
    files,
    cmd,
    net,
    vault,
    bus,
    1,
    now
  )
    BatchCancelled(db: db_c, st: st_c, msgs: done_tail):
      var st_c2 = st_c
      st_c2.messages = append_all_msgs(st_c.messages, done_tail)
      handle_cancel(db_c, st_c2, files, done_tail, "", None, bus, now)
    BatchPausedApproval(
      db: db_p,
      st: st_p,
      msgs: partial_tail,
      approval_id: next_aid,
      tool_name: tname,
      risk_reason: rreason
    ):
      var st_next = st_p
      st_next.messages = append_all_msgs(st_p.messages, partial_tail)
      db_saved = case Sessions.append_messages(db_p, session_id, partial_tail, now)
        Ok(d_m): d_m
        Error(_): db_p
      end
      db_u = case Sessions.update_session_usage(
        db_saved,
        session_id,
        empty_usage(),
        zero_cost(st_next),
        WaitingApproval,
        false,
        now
      )
        Ok(pair_u): pair_u.0
        Error(_): db_saved
      end
      (db_u, st_next, PausedApproval(approval_id: next_aid, tool_name: tname, risk_reason: rreason))
    BatchCompleted(db: db_b, st: st_b, msgs: combined_tail):
      var st_done = st_b
      st_done.messages = append_all_msgs(st_b.messages, combined_tail)
      db_saved = case Sessions.append_messages(db_b, session_id, combined_tail, now)
        Ok(d_m): d_m
        Error(_): db_b
      end
      run_until_paused_with_bus(db_saved, st_done, net, files, cmd, vault, bus, max_steps, now)
  end
end

## Executes an isolated speculative agent turn inside `Files.within(ws_dir)` + `Command.within(ws_dir)`
## backed by a separate `.mosh/worlds/<world_id>.run.modb` ledger outside the worktree.
fn run_world_scoped_turn(
  root_files: Files,
  ws_files: Files,
  ws_cmd: Command,
  net: Network,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  world_id: Text,
  cfg: SessionConfig,
  prompt: Text,
  mosh_bin: Text,
  max_steps: Int,
  now: Time
) : (LoopState, AgentStepOutcome)
  ws_db_path = ".mosh/worlds/#{world_id}.run.modb"
  if root_files.exists?(ws_db_path)
    _rm0 = root_files.remove(ws_db_path)
  end
  var ws_db = case Schema.open_state(root_files, ws_db_path, now)
    Ok(d): d
    Error(le): return (
      init_state(world_id, cfg, "error", []),
      FailedStep(reason: "world db init error: #{le.to_text}")
    )
  end
  case Sessions.create_session(ws_db, world_id, world_id, cfg, Some(world_id), None, now)
    Ok(sp): ws_db = sp.0
    Error(_): Unit
  end
  case Inbox.enqueue(ws_db, "inb_#{world_id}_1", world_id, Queue, "speculate", prompt, 1, now)
    Ok(ip): ws_db = ip.0
    Error(_): Unit
  end
  sys_p = build_session_system_prompt(ws_db, ws_files, ws_cmd)
  var st0 = init_state(world_id, cfg, sys_p, [])
  st0.auto_approve? = true
  st0.mosh_bin = mosh_bin
  (_db_end, st_end, out) = run_until_paused_with_bus(
    ws_db,
    st0,
    net,
    ws_files,
    ws_cmd,
    vault,
    bus,
    max_steps,
    now
  )
  if root_files.exists?(ws_db_path)
    _rm1 = root_files.remove(ws_db_path)
  end
  (st_end, out)
end

## HTTP/worker entrypoint (`POST /api/sessions/:id/delegations`): prepares a scoped child
## delegation under `parent_session_id`, executes it concurrently-safely, and completes record.
fn run_delegated_child_api(
  files: Files,
  cmd: Command,
  net: Network,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  mosh_bin: Text,
  parent_session_id: Text,
  del_id: Text,
  raw_role: Text,
  task: Text,
  isolated_world?: Bool,
  requested_budget_opt: Option(Decimal),
  max_steps: Int,
  auto_approve?: Bool,
  now: Time
) : Result((DelegationRec, Text), Delegate.DelegateError)
  db0 = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) Delegate.DelLedgerErr(e) end
  )
  parent_meta = case Sessions.get_session(db0, parent_session_id)
    Ok(Some(sm)): sm
    Ok(None): return Error(Delegate.DelNotFound(id: parent_session_id))
    Error(se): return Error(Delegate.DelSessionErr(se))
  end
  var rlm_spent = 0.to_decimal
  case Table.scan(Ledger.store(db0), Schema.rlm_queries_table(), None, None, 0)
    Ok(rows):
      for pair in rows
        if pair.1.parent_session_id == parent_session_id
          rlm_spent += pair.1.cost_usd
        end
      end
    Error(_): Unit
  end
  existing_dels = try Delegate.list_delegations(db0, parent_session_id)
  var del_spent = 0.to_decimal
  for drec in existing_dels
    del_spent += drec.cost_usd
  end
  parent_spent = parent_meta.total_cost_usd + rlm_spent + del_spent

  (db1, del_rec, ws_opt) = try Delegate.prepare_delegation(
    db0,
    files,
    cmd,
    del_id,
    parent_session_id,
    parent_meta.config,
    parent_spent,
    0,
    raw_role,
    task,
    isolated_world?,
    requested_budget_opt,
    now
  )
  SseBus.emit(bus, "session:#{parent_session_id}", "mosh.delegation.started", del_rec.to_json)

  dres = execute_delegated_child(
    db1,
    del_rec,
    parent_meta.config,
    ws_opt,
    files,
    cmd,
    net,
    vault,
    bus,
    mosh_bin,
    max_steps,
    auto_approve?,
    now
  )
  (status_txt, raw_sum, _err?) = outcome_to_delegation_summary(
    dres.outcome,
    max_steps,
    dres.tainted?
  )
  clean_sum = Capseal.redact_secrets(vault, raw_sum)
  if dres.tainted?
    case Schema.open_state(files, Schema.state_file_path, now)
      Ok(fresh_db): _t = Taint.record_untrusted(
        fresh_db,
        parent_session_id,
        "delegate:#{del_rec.id}",
        now
      )
      Error(_): Unit
    end
  end
  final_rec = try Delegate.complete_delegation_locked(
    files,
    del_rec.id,
    status_txt,
    clean_sum,
    dres.child_st.spent_usd,
    dres.tainted?,
    now
  )
  SseBus.emit(bus, "session:#{parent_session_id}", "mosh.delegation.completed", final_rec.to_json)
  Ok((final_rec, dres.diff_note))
end
