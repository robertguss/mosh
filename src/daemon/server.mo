## Local-First Mosh HTTP/SSE API Handlers (`mo serve`, `v0.4.0`):
## Enforces `ReadFiles`-only isolation on `GET` endpoints and routes mutations
## through ACID `Modb.Ledger`, `Runner.Inbox`, `Security.Approvals`, `Runner.Loop`,
## `Runner.McpClient`, `Extensions.Host`, `Worlds.Projection`, and `Worlds.Speculate`.
module Daemon.Server
expose DaemonError(..),
to_text,
parse_req_json,
build_vault_from_env,
health,
list_sessions,
create_session,
update_session_config,
list_session_checkpoints,
checkpoint_diff,
undo_session_checkpoint,
cancel_session_turn,
list_session_approvals,
fold_session_folio,
session_cost_breakdown,
session_events,
session_messages,
session_stream,
list_session_delegations,
post_inbox,
orient,
run_index,
get_policy,
workspace_diagnostics,
git_status,
git_diff,
complete_symbols_and_files,
list_mcp_servers,
approve_mcp_server,
create_speculation,
list_speculations,
list_worlds,
world_diff,
land_world,
drop_world,
list_extensions,
propose_extension,
approve_extension,
approve_extension_by_id,
disable_extension_by_id,
publish_internal_sse
use Api
use Command
use Context.Shaper
use Crypto
use Extensions.Host
use Json
use Modb.Ledger
use Modb.Table
use Modb.World
use Providers.Client
use Providers.Pricing
use Recon.Crawler
use Recon.Graph
use Recon.Orient
use Runner.Delegate
use Runner.Inbox
use Runner.Loop
use Runner.McpClient
use Runner.McpConfig
use Security.Approvals
use Security.Capseal
use Security.Confinement
use Security.Policy
use Store.Schema
use Store.Sessions
use Types{
  InboxKind,
  ModelSpec,
  ProviderKind,
  SessionConfig,
  TokenUsage,
  TurnEvent,
  approval_status_to_text,
  empty_usage
}
use Uniforms.Lsp
use Uniforms.Registry
use Worlds.Checkpoint{CheckpointError}
use Worlds.Projection{ProjectionError}
use Worlds.Speculate{SpecError}

enum DaemonError
  ApiBadRequest(reason: Text)
  ApiUnauthorized(reason: Text)
  ApiNotFound(reason: Text)
  ApiConflict(reason: Text)
  ApiStorageFailed(reason: Text)
end

fn to_text(err: DaemonError) : Text
  case err
    ApiBadRequest(reason: r): "bad request: #{r}"
    ApiUnauthorized(reason: r): "unauthorized: #{r}"
    ApiNotFound(reason: r): "not found: #{r}"
    ApiConflict(reason: r): "conflict: #{r}"
    ApiStorageFailed(reason: r): "storage error: #{r}"
  end
end

fn empty_list_json(key: Text) : Json
  Json.Object({key: Json.Array([])})
end

fn open_db_ro(rf: ReadFiles) : Result(Ledger.Db, DaemonError)
  case Schema.open_state_ro(rf, Schema.state_file_path)
    Ok(db): Ok(db)
    Error(le): Error(ApiStorageFailed(reason: Ledger.to_text(le)))
  end
end

fn parse_req_json(req: Api.Request) : Result(Json, DaemonError)
  txt = case req.body.decode_utf8
    Some(s): s
    None: return Error(ApiBadRequest(reason: "request body is not valid UTF-8"))
  end
  case Json.parse(txt)
    Ok(j): Ok(j)
    Error(je): Error(ApiBadRequest(reason: "invalid JSON body: #{je.to_text}"))
  end
end

fn build_vault_from_env(env: Env) : Capseal.Vault
  var specs = []
  case env.get("ANTHROPIC_API_KEY")
    Some(v) if not v.trim.empty?: specs = specs.append((
      "ANTHROPIC_API_KEY",
      "ANTHROPIC_API_KEY",
      "api.anthropic.com",
      v.trim
    ))
    Some(_) | None: Unit
  end
  case env.get("GEMINI_API_KEY")
    Some(v) if not v.trim.empty?: specs = specs.append((
      "GEMINI_API_KEY",
      "GEMINI_API_KEY",
      "generativelanguage.googleapis.com",
      v.trim
    ))
    Some(_) | None: Unit
  end
  case env.get("OPENAI_API_KEY")
    Some(v) if not v.trim.empty?: specs = specs.append((
      "OPENAI_API_KEY",
      "OPENAI_API_KEY",
      "api.openai.com",
      v.trim
    ))
    Some(_) | None: Unit
  end
  case env.get("OPENROUTER_API_KEY")
    Some(v) if not v.trim.empty?: specs = specs.append((
      "OPENROUTER_API_KEY",
      "OPENROUTER_API_KEY",
      "openrouter.ai",
      v.trim
    ))
    Some(_) | None: Unit
  end
  case env.get("DEEPSEEK_API_KEY")
    Some(v) if not v.trim.empty?: specs = specs.append((
      "DEEPSEEK_API_KEY",
      "DEEPSEEK_API_KEY",
      "api.deepseek.com",
      v.trim
    ))
    Some(_) | None: Unit
  end
  Capseal.from_pairs(specs)
end

fn health(_req: Api.Request) : Api.Response
  Api.json_response(200, Json.Object({"ok": Json.Boolean(true), "service": Json.String("mosh")}))
end

## `ReadFiles`-only GET `/api/sessions`
fn list_sessions(_req: Api.Request, rf: ReadFiles) : Result(Api.Response, DaemonError)
  if not rf.exists?(Schema.state_file_path)
    return Ok(Api.json_response(200, empty_list_json("sessions")))
  end
  db = try open_db_ro(rf)
  sessions = try Sessions.list_sessions(db).map_error(
    fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
  )
  var items = []
  for s in sessions
    items = items.append(s.to_json)
  end
  Ok(Api.json_response(200, Json.Object({"sessions": Json.Array(items)})))
end

fn default_session_config(body: Json) : SessionConfig
  prov_txt = body.text_at("provider") or "anthropic"
  preset = Client.resolve_provider_preset(prov_txt)
  prov = preset.0
  model_id = case body.text_at("model_id")
    Some(m) if not m.trim.empty?: m.trim
    Some(_) | None: preset.3
  end
  base_url = case body.text_at("base_url")
    Some(b) if not b.trim.empty?: b.trim
    Some(_) | None: preset.1
  end
  sec_env = case body.text_at("secret_env_name")
    Some(s) if not s.trim.empty?: s.trim
    Some(_) | None: preset.2
  end
  root = ModelSpec(
    provider: prov,
    base_url: base_url,
    model_id: model_id,
    secret_env_name: sec_env,
    max_output_tokens: 4096,
    context_window: 200000
  )
  sub = ModelSpec(
    provider: GeminiApi,
    base_url: "https://generativelanguage.googleapis.com",
    model_id: "gemini-3.8-flash",
    secret_env_name: "GEMINI_API_KEY",
    max_output_tokens: 2048,
    context_window: 1000000
  )
  SessionConfig(
    workspace_root: ".",
    root_model: root,
    sub_model: sub,
    uniforms: [],
    max_cost_usd: 10.to_decimal,
    rlm_sub_budget_usd: 2.to_decimal,
    strict_sandbox?: true
  )
end

## POST `/api/sessions`
fn create_session(req: Api.Request, files: Files, clock: Clock) : Result(Api.Response, DaemonError)
  doc = try parse_req_json(req)
  sid = (doc.text_at("id") or "").trim
  if sid.empty?
    return Error(ApiBadRequest(reason: "session id is required"))
  end
  title = (doc.text_at("title") or sid).trim
  cfg = default_session_config(doc)
  now = clock.now
  db = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  existing = try Sessions.get_session(db, sid).map_error(
    fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
  )
  if existing is Some(_)
    return Error(ApiConflict(reason: "session '#{sid}' already exists"))
  end
  (_db1, meta) = try Sessions.create_session(db, sid, title, cfg, None, None, now).map_error(
    fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
  )
  res = Api.json_response(201, meta.to_json)
  Ok(Api.with_sse_publish_json(res, "sessions", "mosh.session.created", meta.to_json))
end

## POST `/api/sessions/:id/config` — hot-swaps root model / provider for an existing session.
fn update_session_config(req: Api.Request, id: Text, files: Files, clock: Clock) : Result(
  Api.Response,
  DaemonError
)
  doc = try parse_req_json(req)
  new_model = (doc.text_at("model_id") or "").trim
  if new_model.empty?
    return Error(ApiBadRequest(reason: "model_id cannot be empty"))
  end
  now = clock.now
  db = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  cur_opt = try Sessions.get_session(db, id).map_error(
    fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
  )
  cur = try cur_opt.or_fail(ApiNotFound(reason: "session '#{id}' not found"))
  old_root = cur.config.root_model
  prov_opt = case doc.text_at("provider")
    Some(pt) if not pt.trim.empty?: Some(pt.trim)
    Some(_) | None: None
  end
  (next_prov, default_base, default_sec) = case prov_opt
    Some(pt):
      preset = Client.resolve_provider_preset(pt)
      (preset.0, preset.1, preset.2)
    None: (old_root.provider, old_root.base_url, old_root.secret_env_name)
  end
  next_base = case doc.text_at("base_url")
    Some(b) if not b.trim.empty?: b.trim
    Some(_) | None: default_base
  end
  next_sec = case doc.text_at("secret_env_name")
    Some(s) if not s.trim.empty?: s.trim
    Some(_) | None: default_sec
  end
  next_root = ModelSpec(
    provider: next_prov,
    base_url: next_base,
    model_id: new_model,
    secret_env_name: next_sec,
    max_output_tokens: old_root.max_output_tokens,
    context_window: old_root.context_window
  )
  next_cfg = SessionConfig(
    workspace_root: cur.config.workspace_root,
    root_model: next_root,
    sub_model: cur.config.sub_model,
    uniforms: cur.config.uniforms,
    max_cost_usd: cur.config.max_cost_usd,
    rlm_sub_budget_usd: cur.config.rlm_sub_budget_usd,
    strict_sandbox?: cur.config.strict_sandbox?
  )
  (_db1, updated) = try Sessions.update_session_config(db, id, next_cfg, now).map_error(
    fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
  )
  res = Api.json_response(200, updated.to_json)
  Ok(Api.with_sse_publish_json(res, "session:#{id}", "mosh.session.updated", updated.to_json))
end

## `ReadFiles`-only GET `/api/sessions/:id/checkpoints`
fn list_session_checkpoints(_req: Api.Request, id: Text, rf: ReadFiles) : Result(
  Api.Response,
  DaemonError
)
  if not rf.exists?(Schema.state_file_path)
    return Error(ApiNotFound(reason: "no state store initialized yet"))
  end
  db = try open_db_ro(rf)
  _sess = try (
    try Sessions.get_session(db, id).map_error(
      fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
    )
  ).or_fail(ApiNotFound(reason: "session '#{id}' not found"))
  cps = try Checkpoint.list_session_checkpoints(db, id).map_error(
    fn(e) ApiStorageFailed(reason: Checkpoint.to_text(e)) end
  )
  var arr = []
  for cp in cps
    arr = arr.append(
      Json.Object({
        "id": Json.String(cp.id),
        "session_id": Json.String(cp.session_id),
        "file_path": Json.String(cp.file_path),
        "before_sha256": Json.String(cp.before_sha256),
        "after_sha256": Json.String(cp.after_sha256),
        "created_at": Json.String(cp.created_at.to_text)
      })
    )
  end
  Ok(
    Api.json_response(
      200,
      Json.Object({"session_id": Json.String(id), "checkpoints": Json.Array(arr)})
    )
  )
end

## `ReadFiles`-only GET `/api/sessions/:id/checkpoints/:cp_id/diff`
fn checkpoint_diff(_req: Api.Request, id: Text, cp_id: Text, rf: ReadFiles) : Result(
  Api.Response,
  DaemonError
)
  if not rf.exists?(Schema.state_file_path)
    return Error(ApiNotFound(reason: "no state store initialized yet"))
  end
  db = try open_db_ro(rf)
  _sess = try (
    try Sessions.get_session(db, id).map_error(
      fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
    )
  ).or_fail(ApiNotFound(reason: "session '#{id}' not found"))

  cp = if cp_id == "latest"
    cps = try Checkpoint.list_session_checkpoints(db, id).map_error(
      fn(e) ApiStorageFailed(reason: Checkpoint.to_text(e)) end
    )
    try cps.last.or_fail(ApiNotFound(reason: "no checkpoints recorded for session '#{id}'"))
  else
    cp_opt = try Checkpoint.get_checkpoint(db, cp_id).map_error(
      fn(e) ApiStorageFailed(reason: Checkpoint.to_text(e)) end
    )
    try cp_opt.or_fail(ApiNotFound(reason: "checkpoint '#{cp_id}' not found"))
  end

  (cur_txt, cur_sha) = if rf.exists?(cp.file_path)
    txt = case rf.read_text(cp.file_path)
      Ok(s): s
      Error(fe): return Error(ApiStorageFailed(reason: fe.to_text))
    end
    (txt, Crypto.sha256(txt.bytes).to_hex)
  else
    ("", Checkpoint.absent_sentinel)
  end
  clean? = cur_sha == cp.after_sha256
  diff = Shaper.compact_unified_diff(cp.file_path, cp.before_content, cur_txt, 160)
  Ok(
    Api.json_response(
      200,
      Json.Object({
        "session_id": Json.String(id),
        "checkpoint_id": Json.String(cp.id),
        "file_path": Json.String(cp.file_path),
        "clean": Json.Boolean(clean?),
        "diff": Json.String(diff)
      })
    )
  )
end

## POST `/api/sessions/:id/undo` — restores explicit or latest Tier-1 checkpoint for session.
fn undo_session_checkpoint(req: Api.Request, id: Text, files: Files, clock: Clock) : Result(
  Api.Response,
  DaemonError
)
  doc = case parse_req_json(req)
    Ok(j): j
    Error(_): Json.Object({})
  end
  raw_cp = (doc.text_at("checkpoint_id") or "").trim
  force? = doc.bool_at("force") or false
  now = clock.now
  db = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  _sess = try (
    try Sessions.get_session(db, id).map_error(
      fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
    )
  ).or_fail(ApiNotFound(reason: "session '#{id}' not found"))

  cp_id = if raw_cp.empty?
    cps = try Checkpoint.list_session_checkpoints(db, id).map_error(
      fn(e) ApiStorageFailed(reason: Checkpoint.to_text(e)) end
    )
    case cps.last
      Some(cp): cp.id
      None: return Error(ApiNotFound(reason: "no checkpoints recorded for session '#{id}'"))
    end
  else
    raw_cp
  end

  msg = case Checkpoint.undo_checkpoint(db, cp_id, files, force?, now)
    Error(ce): return case ce
      CheckpointNotFound(id: _): Error(ApiNotFound(reason: Checkpoint.to_text(ce)))
      ExternalModificationDetected(path: _, expected_sha: _, actual_sha: _): Error(
        ApiConflict(reason: Checkpoint.to_text(ce))
      )
      CpLedgerErr(_) | CpTableErr(_) | CpFileErr(_): Error(
        ApiStorageFailed(reason: Checkpoint.to_text(ce))
      )
    end
    Ok(m): m
  end

  evs = case Sessions.list_turn_events(db, id)
    Ok(xs): xs
    Error(_): []
  end
  var max_seq = 0
  for e in evs
    if e.seq > max_seq
      max_seq = e.seq
    end
  end
  ev = TurnEvent(
    session_id: id,
    seq: max_seq + 1,
    kind: "undo",
    summary: cp_id,
    payload_json: "{}",
    tokens: empty_usage(),
    cost_usd: 0.to_decimal,
    tainted?: false,
    created_at: now
  )
  _d1 = Sessions.record_turn_event(db, ev)

  payload = Json.Object({
    "session_id": Json.String(id),
    "checkpoint_id": Json.String(cp_id),
    "message": Json.String(msg)
  })
  res = Api.json_response(200, payload)
  Ok(Api.with_sse_publish_json(res, "session:#{id}", "mosh.checkpoint.undone", payload))
end

## POST `/api/sessions/:id/cancel` — writes lock-free runtime cancellation flag checked mid-stream.
fn cancel_session_turn(_req: Api.Request, id: Text, files: Files) : Result(
  Api.Response,
  DaemonError
)
  case Schema.set_cancel_flag(files, id)
    Error(fe): return Error(ApiStorageFailed(reason: fe.to_text))
    Ok(_): Unit
  end
  payload = Json.Object({"session_id": Json.String(id), "cancelling": Json.Boolean(true)})
  res = Api.json_response(200, payload)
  Ok(Api.with_sse_publish_json(res, "session:#{id}", "mosh.turn.cancelling", payload))
end

## `ReadFiles`-only GET `/api/sessions/:id/approvals`
fn list_session_approvals(_req: Api.Request, id: Text, rf: ReadFiles) : Result(
  Api.Response,
  DaemonError
)
  if not rf.exists?(Schema.state_file_path)
    return Error(ApiNotFound(reason: "no state store initialized yet"))
  end
  db = try open_db_ro(rf)
  _sess = try (
    try Sessions.get_session(db, id).map_error(
      fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
    )
  ).or_fail(ApiNotFound(reason: "session '#{id}' not found"))
  items = try Approvals.list_session_approvals(db, id).map_error(
    fn(e) ApiStorageFailed(reason: Approvals.to_text(e)) end
  )
  var arr = []
  var pending_count = 0
  for a in items
    if a.status is Types.ApprovalPending
      pending_count += 1
    end
    arr = arr.append(
      Json.Object({
        "id": Json.String(a.id),
        "session_id": Json.String(a.session_id),
        "call_id": Json.String(a.call_id),
        "tool_name": Json.String(a.tool_name),
        "args_json": Json.String(a.args_json),
        "risk_level": Json.String(a.risk_level),
        "risk_reason": Json.String(a.risk_reason),
        "status": Json.String(approval_status_to_text(a.status)),
        "created_at": Json.String(a.created_at.to_text)
      })
    )
  end
  Ok(
    Api.json_response(
      200,
      Json.Object({
        "session_id": Json.String(id),
        "pending_count": Json.int(pending_count),
        "approvals": Json.Array(arr)
      })
    )
  )
end

## POST `/api/sessions/:id/fold` — forces deterministic 0-LLM `Context.Folio` folding (`/compact`).
fn fold_session_folio(req: Api.Request, id: Text, files: Files, cmd: Command, clock: Clock) : Result(
  Api.Response,
  DaemonError
)
  doc = case parse_req_json(req)
    Ok(j): j
    Error(_): Json.Object({})
  end
  keep = doc.int_at("keep_tail_turns") or 1
  now = clock.now
  db0 = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  default_sys = Loop.build_session_system_prompt(db0, files, cmd)
  st0 = try Loop.rehydrate_state(db0, id, default_sys).map_error(fn(e) ApiNotFound(reason: e) end)
  (_db1, st1, fc_opt) = Loop.force_fold_folio(db0, st0, keep, now)
  case fc_opt
    None: Ok(
      Api.json_response(
        200,
        Json.Object({
          "session_id": Json.String(id),
          "folded": Json.Boolean(false),
          "message": Json.String("not enough older turns to fold cleanly")
        })
      )
    )
    Some(fc):
      payload = Json.Object({
        "session_id": Json.String(id),
        "folded": Json.Boolean(true),
        "folio_id": Json.String(fc.folio_id),
        "msg_seq": Json.int(fc.folded_up_to_msg_seq),
        "preserved_taint": Json.Boolean(fc.preserved_untrusted_warning?),
        "active_messages": Json.int(st1.messages.size)
      })
      res = Api.json_response(200, payload)
      Ok(Api.with_sse_publish_json(res, "session:#{id}", "mosh.folio.folded", payload))
  end
end

## `ReadFiles`-only GET `/api/sessions/:id/cost` — exact 128-bit `Decimal` usage & cache savings.
fn session_cost_breakdown(_req: Api.Request, id: Text, rf: ReadFiles) : Result(
  Api.Response,
  DaemonError
)
  if not rf.exists?(Schema.state_file_path)
    return Error(ApiNotFound(reason: "no state store initialized yet"))
  end
  db = try open_db_ro(rf)
  sess_opt = try Sessions.get_session(db, id).map_error(
    fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
  )
  sess = try sess_opt.or_fail(ApiNotFound(reason: "session '#{id}' not found"))
  rate = Pricing.catalog_price_for_spec(sess.config.root_model)
  usage = TokenUsage(
    input_tokens: sess.total_input_tokens,
    output_tokens: sess.total_output_tokens,
    cache_read_tokens: sess.total_cache_read_tokens,
    cache_write_tokens: sess.total_cache_write_tokens
  )
  bd = Pricing.compute_cost(usage, rate)
  million = 1000000.to_decimal
  diff_per_m = Decimal.max(0.to_decimal, rate.input_usd - rate.cache_read_usd)
  est_savings = (usage.cache_read_tokens.to_decimal * diff_per_m) / million

  var rlm_spent = 0.to_decimal
  case Table.scan(Ledger.store(db), Schema.rlm_queries_table(), None, None, 0)
    Ok(rows):
      for pair in rows
        if pair.1.parent_session_id == id
          rlm_spent += pair.1.cost_usd
        end
      end
    Error(_): Unit
  end
  var del_spent = 0.to_decimal
  case Delegate.list_delegations(db, id)
    Ok(dels):
      for d in dels
        del_spent += d.cost_usd
      end
    Error(_): Unit
  end
  folios = case Sessions.list_folios(db, id)
    Ok(fs): fs
    Error(_): []
  end
  Ok(
    Api.json_response(
      200,
      Json.Object({
        "session_id": Json.String(id),
        "model_id": Json.String(sess.config.root_model.model_id),
        "input_tokens": Json.int(usage.input_tokens),
        "output_tokens": Json.int(usage.output_tokens),
        "cache_read_tokens": Json.int(usage.cache_read_tokens),
        "cache_write_tokens": Json.int(usage.cache_write_tokens),
        "cache_hit_ratio_pct": Json.String(bd.cache_hit_ratio_pct.to_text),
        "input_usd": Json.String(bd.input_usd.to_text),
        "output_usd": Json.String(bd.output_usd.to_text),
        "cache_read_usd": Json.String(bd.cache_read_usd.to_text),
        "cache_write_usd": Json.String(bd.cache_write_usd.to_text),
        "total_usd": Json.String((sess.total_cost_usd + rlm_spent + del_spent).to_text),
        "rlm_cost_usd": Json.String(rlm_spent.to_text),
        "delegation_cost_usd": Json.String(del_spent.to_text),
        "estimated_cache_savings_usd": Json.String(est_savings.to_text),
        "folded_spans_count": Json.int(folios.size)
      })
    )
  )
end

## `ReadFiles`-only GET `/api/sessions/:id/delegations`
fn list_session_delegations(_req: Api.Request, id: Text, rf: ReadFiles) : Result(
  Api.Response,
  DaemonError
)
  if not rf.exists?(Schema.state_file_path)
    return Error(ApiNotFound(reason: "no state store initialized yet"))
  end
  db = try open_db_ro(rf)
  _sess = try (
    try Sessions.get_session(db, id).map_error(
      fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
    )
  ).or_fail(ApiNotFound(reason: "session '#{id}' not found"))
  dels = try Delegate.list_delegations(db, id).map_error(
    fn(e) ApiStorageFailed(reason: Delegate.to_text(e)) end
  )
  Ok(
    Api.json_response(
      200,
      Json.Object({
        "session_id": Json.String(id),
        "delegations": Json.Array(dels.map(fn(d) d.to_json end))
      })
    )
  )
end

## `ReadFiles`-only GET `/api/sessions/:id/events`
fn session_events(_req: Api.Request, id: Text, rf: ReadFiles) : Result(Api.Response, DaemonError)
  if not rf.exists?(Schema.state_file_path)
    return Error(ApiNotFound(reason: "no state store initialized yet"))
  end
  db = try open_db_ro(rf)
  _sess = try (
    try Sessions.get_session(db, id).map_error(
      fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
    )
  ).or_fail(ApiNotFound(reason: "session '#{id}' not found"))
  events = try Sessions.list_turn_events(db, id).map_error(
    fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
  )
  var arr = []
  for ev in events
    arr = arr.append(ev.to_json)
  end
  Ok(
    Api.json_response(200, Json.Object({"session_id": Json.String(id), "events": Json.Array(arr)}))
  )
end

## `ReadFiles`-only GET `/api/sessions/:id/messages`
fn session_messages(_req: Api.Request, id: Text, rf: ReadFiles) : Result(Api.Response, DaemonError)
  if not rf.exists?(Schema.state_file_path)
    return Error(ApiNotFound(reason: "no state store initialized yet"))
  end
  db = try open_db_ro(rf)
  _sess = try (
    try Sessions.get_session(db, id).map_error(
      fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
    )
  ).or_fail(ApiNotFound(reason: "session '#{id}' not found"))
  recs = try Sessions.list_messages(db, id).map_error(
    fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
  )
  var arr = []
  for r in recs
    arr = arr.append(r.to_json)
  end
  Ok(
    Api.json_response(
      200,
      Json.Object({"session_id": Json.String(id), "messages": Json.Array(arr)})
    )
  )
end

## `ReadFiles`-only GET `/api/sessions/:id/stream` supporting `live_only=1` and `Last-Event-ID` SSE.
fn session_stream(req: Api.Request, id: Text, rf: ReadFiles) : Result(Api.Response, DaemonError)
  live_raw = (Api.query_param(req, "live_only") or "0").trim.ascii_lowercase
  live_only? = live_raw == "1" or live_raw == "true"
  hdr_last = case Api.header(req, "Last-Event-ID")
    Some(v) if not v.trim.empty?: Some(v.trim)
    Some(_) | None: None
  end
  if live_only?
    return Ok(Api.sse_stream_with(["session:#{id}", "sessions"], hdr_last, Some(2000), []))
  end

  last_raw = case hdr_last
    Some(v): Some(v)
    None: Api.query_param(req, "last_event_id")
  end
  last_seq = case last_raw
    Some(s): s.trim.to_int or 0
    None: 0
  end

  var catchup = []
  if rf.exists?(Schema.state_file_path)
    db = try open_db_ro(rf)
    events = try Sessions.list_turn_events(db, id).map_error(
      fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
    )
    for ev in events
      if ev.seq > last_seq
        payload = Json.Object({
          "id": Json.int(ev.seq),
          "session_id": Json.String(ev.session_id),
          "seq": Json.int(ev.seq),
          "kind": Json.String(ev.kind),
          "summary": Json.String(ev.summary),
          "tainted": Json.Boolean(ev.tainted?)
        }).to_text
        catchup = catchup.append((Some("mosh.turn"), payload))
      end
    end
  end

  last_id_opt = if last_seq > 0
    Some(last_seq.to_text)
  else
    None
  end
  Ok(Api.sse_stream_with(["session:#{id}", "sessions"], last_id_opt, Some(2000), catchup))
end

## POST `/api/sessions/:id/inbox` — advisory-locked concurrent enqueue for `Steer` or `Queue`.
fn post_inbox(req: Api.Request, id: Text, files: Files, clock: Clock) : Result(
  Api.Response,
  DaemonError
)
  doc = try parse_req_json(req)
  body = (doc.text_at("body") or "").trim
  if body.empty?
    return Error(ApiBadRequest(reason: "inbox body cannot be empty"))
  end
  sender = (doc.text_at("sender") or "user").trim
  kind_txt = (doc.text_at("kind") or "queue").trim.ascii_lowercase
  kind = if kind_txt == "steer"
    Steer
  else
    Queue
  end
  now = clock.now
  db = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  _sess = try (
    try Sessions.get_session(db, id).map_error(
      fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
    )
  ).or_fail(ApiNotFound(reason: "session '#{id}' not found"))
  existing = try Inbox.list_pending(db, id).map_error(
    fn(e) ApiStorageFailed(reason: Inbox.to_text(e)) end
  )
  seq = doc.int_at("seq") or (existing.size + 1)
  item_id = (doc.text_at("id") or "inb_#{id}_#{seq}_#{now.to_text}").trim
  item = try Inbox.enqueue_locked(files, item_id, id, kind, sender, body, seq, now).map_error(
    fn(e) ApiStorageFailed(reason: Inbox.to_text(e)) end
  )
  res = Api.json_response(201, item.to_json)
  Ok(Api.with_sse_publish_json(res, "session:#{id}", "mosh.inbox", item.to_json))
end

## `ReadFiles`-only GET `/api/orient`
fn orient(_req: Api.Request, rf: ReadFiles) : Result(Api.Response, DaemonError)
  uniforms = Registry.detect_uniforms_ro(rf, true)
  peek = if rf.exists?(Schema.state_file_path)
    db = try open_db_ro(rf)
    Orient.build_peek_map(db, uniforms, 25)
  else
    "[PEEK ORIENTATION MAP]\nUniforms: #{uniforms.size}\nIndexed files: 0 (store uninitialized)"
  end
  Ok(Api.json_response(200, Json.Object({"peek": Json.String(peek)})))
end

## POST `/api/index` — runs `Recon.Crawler` + `Registry.detect_uniforms` and emits SSE update.
fn run_index(req: Api.Request, files: Files, cmd: Command, clock: Clock) : Result(
  Api.Response,
  DaemonError
)
  doc = case parse_req_json(req)
    Ok(j): j
    Error(_): Json.Object({})
  end
  raw_max = doc.int_at("max_files") or 500
  max_files = if raw_max <= 0: 500 else: raw_max
  now = clock.now
  db0 = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  (db1, report) = try Crawler.crawl_workspace(db0, files, cmd, max_files, now).map_error(
    fn(e) ApiStorageFailed(reason: Graph.to_text(e)) end
  )
  uniforms = Registry.detect_uniforms(files, cmd)
  peek = Orient.build_peek_map(db1, uniforms, 25)
  report_json = report.to_json
  payload = Json.Object({
    "report": report_json,
    "uniforms_count": Json.int(uniforms.size),
    "peek": Json.String(peek)
  })
  res = Api.json_response(200, payload)
  Ok(Api.with_sse_publish_json(res, "sessions", "mosh.recon.indexed", report_json))
end

## `ReadFiles`-only GET `/api/policy` — inspects active `.mosh/policy.json` permission rules.
fn get_policy(_req: Api.Request, rf: ReadFiles) : Result(Api.Response, DaemonError)
  exists? = rf.exists?(Policy.policy_file_path)
  cfg = Policy.load_workspace_policy_ro(rf)
  Ok(
    Api.json_response(
      200,
      Json.Object({
        "exists": Json.Boolean(exists?),
        "path": Json.String(Policy.policy_file_path),
        "rules": Policy.policy_rules_json(cfg)
      })
    )
  )
end

fn run_uniform_check_diag(u: Types.UniformSpec, rel: Text, files: Files, cmd: Command) : (
  Bool,
  Text
)
  if u.check_cmd.empty?
    return (true, "#{u.language}: LSP '#{u.lsp_program}' unavailable and no check_cmd configured")
  end
  prog = u.check_cmd.first or ""
  var args = u.check_cmd.drop(1)
  if u.language == "mo" and args.size == 1 and (args.first or "") == "check"
    if rel != "."
      args = args.append(rel)
    else if files.exists?("src/main.mo")
      args = args.append("src/main.mo")
    else
      return (true, "mo: no target .mo file specified")
    end
  end
  case Command.run(cmd, prog, args, 20.seconds)
    Error(ce): (false, "#{u.language} check error: #{ce.to_text}")
    Ok(out):
      ok? = Command.ok?(out)
      body = "#{out.stdout}\n#{out.stderr}".trim
      summary = if body.empty?
        if ok?: "0 issues" else: "exit #{out.status}"
      else
        body
      end
      (ok?, "Uniform #{u.language} (#{prog} #{args.join(" ")}): exit=#{out.status}\n#{summary}")
  end
end

## GET `/api/diagnostics?path=...` — queries live LSP diagnostics (with Uniform check fallback).
fn workspace_diagnostics(req: Api.Request, files: Files, cmd: Command, env: Env) : Result(
  Api.Response,
  DaemonError
)
  raw_path = (Api.query_param(req, "path") or "").trim
  target_rel = if raw_path.empty?
    "."
  else
    try Confinement.resolve_under_workspace(raw_path).map_error(
      fn(ce) ApiBadRequest(reason: Confinement.to_text(ce)) end
    )
  end
  uniforms = Registry.detect_uniforms(files, cmd)
  mbin = (env.get("MOSH_BIN") or "mosh").trim
  eff_bin = if mbin.empty?: "mosh" else: mbin

  var u_arr = []
  for u in uniforms
    u_arr = u_arr.append(
      Json.Object({
        "language": Json.String(u.language),
        "lsp_program": Json.String(u.lsp_program),
        "lsp_available": Json.Boolean(u.lsp_available?)
      })
    )
  end

  if uniforms.empty?
    return Ok(
      Api.json_response(
        200,
        Json.Object({
          "ok": Json.Boolean(true),
          "path": Json.String(target_rel),
          "uniforms": Json.Array(u_arr),
          "output": Json.String("No language uniforms detected in workspace.")
        })
      )
    )
  end

  if target_rel != "."
    u_opt = case Registry.uniform_for_path(uniforms, target_rel)
      Some(u): Some(u)
      None: uniforms.first
    end
    return case u_opt
      None: Ok(
        Api.json_response(
          200,
          Json.Object({
            "ok": Json.Boolean(true),
            "path": Json.String(target_rel),
            "uniforms": Json.Array(u_arr),
            "output": Json.String("No matching uniform for #{target_rel}")
          })
        )
      )
      Some(u):
        if u.lsp_available?
          case Lsp.query_lsp_bridge(cmd, eff_bin, ".", target_rel, "diagnostics", 0, 0, u)
            Ok(txt): return Ok(
              Api.json_response(
                200,
                Json.Object({
                  "ok": Json.Boolean(true),
                  "path": Json.String(target_rel),
                  "uniforms": Json.Array(u_arr),
                  "output": Json.String(txt)
                })
              )
            )
            Error(_): Unit
          end
        end
        (ok?, diag_txt) = run_uniform_check_diag(u, target_rel, files, cmd)
        Ok(
          Api.json_response(
            200,
            Json.Object({
              "ok": Json.Boolean(ok?),
              "path": Json.String(target_rel),
              "uniforms": Json.Array(u_arr),
              "output": Json.String(diag_txt)
            })
          )
        )
    end
  end

  var all_ok? = true
  var sections = []
  for u in uniforms.take(2)
    (ok?, diag_txt) = run_uniform_check_diag(u, ".", files, cmd)
    if not ok?
      all_ok? = false
    end
    sections = sections.append(diag_txt)
  end
  Ok(
    Api.json_response(
      200,
      Json.Object({
        "ok": Json.Boolean(all_ok?),
        "path": Json.String("."),
        "uniforms": Json.Array(u_arr),
        "output": Json.String(sections.join("\n\n"))
      })
    )
  )
end

## GET `/api/git/status` — runs `git status --short --branch` safely inside workspace.
fn git_status(_req: Api.Request, cmd: Command) : Result(Api.Response, DaemonError)
  case Command.run(cmd, "git", ["status", "--short", "--branch"], 5.seconds)
    Error(ce): Ok(
      Api.json_response(
        200,
        Json.Object({"ok": Json.Boolean(false), "output": Json.String(ce.to_text)})
      )
    )
    Ok(out):
      txt = if out.stdout.trim.empty?: out.stderr.trim else: out.stdout.trim
      Ok(
        Api.json_response(
          200,
          Json.Object({"ok": Json.Boolean(Command.ok?(out)), "output": Json.String(txt)})
        )
      )
  end
end

## GET `/api/git/diff?staged=true|false`
fn git_diff(req: Api.Request, cmd: Command) : Result(Api.Response, DaemonError)
  st_raw = (Api.query_param(req, "staged") or "false").trim.ascii_lowercase
  staged? = st_raw == "true" or st_raw == "1"
  args = if staged?: ["diff", "--cached"] else: ["diff"]
  case Command.run(cmd, "git", args, 8.seconds)
    Error(ce): Ok(
      Api.json_response(
        200,
        Json.Object({"staged": Json.Boolean(staged?), "diff": Json.String(ce.to_text)})
      )
    )
    Ok(out):
      txt = if out.stdout.trim.empty?: out.stderr.trim else: out.stdout
      Ok(
        Api.json_response(
          200,
          Json.Object({"staged": Json.Boolean(staged?), "diff": Json.String(txt)})
        )
      )
  end
end

## `ReadFiles`-only GET `/api/complete?q=...` — fuzzy `@file` & `@symbol` completion from Recon.
fn complete_symbols_and_files(req: Api.Request, rf: ReadFiles) : Result(Api.Response, DaemonError)
  q = (Api.query_param(req, "q") or "").trim
  q_low = q.ascii_lowercase
  if not rf.exists?(Schema.state_file_path)
    return Ok(
      Api.json_response(
        200,
        Json.Object({"query": Json.String(q), "files": Json.Array([]), "symbols": Json.Array([])})
      )
    )
  end
  db = try open_db_ro(rf)
  all_files = case Graph.list_files(db)
    Ok(fs): fs
    Error(_): []
  end
  var f_arr = []
  for f in all_files
    if q_low.empty? or f.path.ascii_lowercase.contains?(q_low)
      f_arr = f_arr.append(Json.String(f.path))
      if f_arr.size >= 15
        break
      end
    end
  end

  var s_arr = []
  if not q.empty?
    case Graph.search_symbols(db, q, 15)
      Ok(hits):
        for h in hits
          case Table.get(Ledger.store(db), Schema.code_symbols_table(), h.doc_id)
            Ok(Some(sym)): s_arr = s_arr.append(
              Json.Object({
                "name": Json.String(sym.name),
                "file": Json.String(sym.file_path),
                "line": Json.int(sym.start_line),
                "kind": Json.String(sym.kind)
              })
            )
            Ok(None) | Error(_): Unit
          end
        end
      Error(_): Unit
    end
  else
    case Table.scan(Ledger.store(db), Schema.code_symbols_table(), None, None, 15)
      Ok(rows):
        for pair in rows
          sym = pair.1
          s_arr = s_arr.append(
            Json.Object({
              "name": Json.String(sym.name),
              "file": Json.String(sym.file_path),
              "line": Json.int(sym.start_line),
              "kind": Json.String(sym.kind)
            })
          )
        end
      Error(_): Unit
    end
  end

  Ok(
    Api.json_response(
      200,
      Json.Object({
        "query": Json.String(q),
        "files": Json.Array(f_arr),
        "symbols": Json.Array(s_arr)
      })
    )
  )
end

## `ReadFiles`-only GET `/api/mcp/servers` — lists `.mosh/mcp.json` servers with SHA-256 pin status.
fn list_mcp_servers(_req: Api.Request, rf: ReadFiles) : Result(Api.Response, DaemonError)
  defs = case McpConfig.load_servers_ro(rf)
    Ok(xs): xs
    Error(msg): return Error(ApiBadRequest(reason: msg))
  end
  pins = if rf.exists?(Schema.state_file_path)
    db = try open_db_ro(rf)
    case McpClient.list_server_pins(db)
      Ok(ps): ps
      Error(_): []
    end
  else
    []
  end
  var arr = []
  for def in defs
    pin_opt = pins.find(fn(p) p.server_id == def.id end)
    (approved?, sha, tools_arr) = case pin_opt
      Some(p): (p.approved?, p.manifest_sha256, p.tool_names.map(fn(t) Json.String(t) end))
      None: (false, "", [])
    end
    arr = arr.append(
      Json.Object({
        "id": Json.String(def.id),
        "transport": Json.String(def.transport),
        "approved": Json.Boolean(approved?),
        "manifest_sha256": Json.String(sha),
        "tool_names": Json.Array(tools_arr)
      })
    )
  end
  Ok(Api.json_response(200, Json.Object({"servers": Json.Array(arr)})))
end

## POST `/api/mcp/approve` — fetches live manifest, computes SHA-256, and saves `McpServerPin`.
fn approve_mcp_server(
  req: Api.Request,
  files: Files,
  net: Network,
  cmd: Command,
  env: Env,
  clock: Clock
) : Result(Api.Response, DaemonError)
  doc = try parse_req_json(req)
  sid = (doc.text_at("server_id") or "").trim
  if sid.empty?
    return Error(ApiBadRequest(reason: "server_id is required"))
  end
  approver = (doc.text_at("principal") or "owner").trim
  defs = case McpConfig.load_servers(files)
    Ok(xs): xs
    Error(msg): return Error(ApiBadRequest(reason: msg))
  end
  def = try McpConfig.find_server(defs, sid).or_fail(
    ApiNotFound(reason: "MCP server '#{sid}' not found in #{McpConfig.mcp_config_path}")
  )
  vault = build_vault_from_env(env)
  mbin = (env.get("MOSH_BIN") or "mosh").trim
  (manifest_json, tool_names) = try McpClient.fetch_live_manifest(
    def,
    if mbin.empty?: "mosh" else: mbin,
    net,
    cmd,
    vault
  ).map_error(fn(e) ApiConflict(reason: McpClient.to_text(e)) end)

  now = clock.now
  db = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  (_db1, pin) = try McpClient.approve_server_pin(
    db,
    def.id,
    def.transport,
    manifest_json,
    tool_names,
    approver,
    now
  ).map_error(fn(e) ApiStorageFailed(reason: McpClient.to_text(e)) end)
  Ok(Api.json_response(200, pin.to_json))
end

## POST `/api/sessions/:id/speculate` — opens 2+ isolated world branches for parallel experimentation.
fn create_speculation(req: Api.Request, id: Text, files: Files, cmd: Command, clock: Clock) : Result(
  Api.Response,
  DaemonError
)
  doc = try parse_req_json(req)
  prompt = (doc.text_at("prompt") or "").trim
  if prompt.empty?
    return Error(ApiBadRequest(reason: "speculation prompt is required"))
  end
  var labels = []
  case doc.list_at("labels")
    Some(items):
      for it in items
        case it
          Json.String(s) if not s.trim.empty?: labels = labels.append(s.trim)
          Json.Null | Json.Boolean(_) | Json.Number(_) | Json.String(_) | Json.Array(_) | Json
            .Object(_): Unit
        end
      end
    None: Unit
  end
  now = clock.now
  db = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  _sess = try (
    try Sessions.get_session(db, id).map_error(
      fn(e) ApiStorageFailed(reason: Sessions.to_text(e)) end
    )
  ).or_fail(ApiNotFound(reason: "session '#{id}' not found"))
  existing = case Speculate.list_speculations(db, id)
    Ok(xs): xs
    Error(_): []
  end
  spec_id = "spec_#{id}_#{existing.size + 1}"
  (_db1, rec) = try Speculate.create_speculation(db, files, cmd, spec_id, id, prompt, labels, now)
    .map_error(fn(e) ApiStorageFailed(reason: Speculate.to_text(e)) end)
  j = rec.to_json
  res = Api.json_response(201, j)
  Ok(Api.with_sse_publish_json(res, "session:#{id}", "mosh.speculate.updated", j))
end

## `ReadFiles`-only GET `/api/sessions/:id/speculations`
fn list_speculations(_req: Api.Request, id: Text, rf: ReadFiles) : Result(Api.Response, DaemonError)
  if not rf.exists?(Schema.state_file_path)
    return Ok(Api.json_response(200, empty_list_json("speculations")))
  end
  db = try open_db_ro(rf)
  items = try Speculate.list_speculations(db, id).map_error(
    fn(e) ApiStorageFailed(reason: Speculate.to_text(e)) end
  )
  Ok(
    Api.json_response(
      200,
      Json.Object({
        "session_id": Json.String(id),
        "speculations": Json.Array(items.map(fn(s) s.to_json end))
      })
    )
  )
end

## `ReadFiles`-only GET `/api/worlds`
fn list_worlds(_req: Api.Request, rf: ReadFiles) : Result(Api.Response, DaemonError)
  if not rf.exists?(Schema.state_file_path)
    return Ok(Api.json_response(200, empty_list_json("worlds")))
  end
  db = try open_db_ro(rf)
  rows = try Table.scan(Ledger.store(db), Schema.world_workspaces_table(), None, None, 0).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  var arr = []
  for p in rows
    arr = arr.append(p.1.to_json)
  end
  Ok(Api.json_response(200, Json.Object({"worlds": Json.Array(arr)})))
end

## `ReadFiles`-only GET `/api/worlds/:id/diff`
fn world_diff(_req: Api.Request, id: Text, rf: ReadFiles) : Result(Api.Response, DaemonError)
  if not rf.exists?(Schema.state_file_path)
    return Error(ApiNotFound(reason: "no state store initialized yet"))
  end
  db = try open_db_ro(rf)
  case Projection.diff_speculative_world_ro(db, rf, id)
    Error(pe):
      if pe is Projection.WorkspaceNotFound(world_id: _)
        Error(ApiNotFound(reason: Projection.to_text(pe)))
      else
        Error(ApiStorageFailed(reason: Projection.to_text(pe)))
      end
    Ok(pair): Ok(
      Api.json_response(
        200,
        Json.Object({
          "world_id": Json.String(id),
          "summary": Json.String(pair.0),
          "diff": Json.String(pair.1)
        })
      )
    )
  end
end

fn map_proj_err(pe: ProjectionError) : DaemonError
  if pe is Projection.WorkspaceNotFound(world_id: _)
    ApiNotFound(reason: Projection.to_text(pe))
  else
    ApiConflict(reason: Projection.to_text(pe))
  end
end

fn map_spec_err(se: SpecError) : DaemonError
  case se
    Speculate.BranchNotFound(spec_id: _, world_id: _) | Speculate.SpecNotFound(id: _): ApiNotFound(
      reason: Speculate.to_text(se)
    )
    Speculate.SpecProjErr(pe): map_proj_err(pe)
    Speculate.SpecLedgerErr(_) | Speculate.SpecTableErr(_): ApiConflict(
      reason: Speculate.to_text(se)
    )
  end
end

fn empty_world_catalog() : World.Catalog
  World.catalog()
end

fn find_owning_speculation(db: Ledger.Db, world_id: Text) : Option(Text)
  case Table.scan(Ledger.store(db), Schema.speculations_table(), None, None, 0)
    Ok(rows):
      for pair in rows
        if pair.1.status == "open" and pair.1.branches.any?(fn(b) b.world_id == world_id end)
          return Some(pair.1.id)
        end
      end
      None
    Error(_): None
  end
end

## POST `/api/worlds/:id/land` — applies changed files to main workspace (and drops siblings if spec).
fn land_world(req: Api.Request, id: Text, files: Files, cmd: Command, clock: Clock) : Result(
  Api.Response,
  DaemonError
)
  doc = case parse_req_json(req)
    Ok(j): j
    Error(_): Json.Object({})
  end
  who = doc.text_at("principal") or "owner"
  reason = doc.text_at("reason") or "api land #{id}"
  force? = doc.bool_at("force") or false
  now = clock.now
  db = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  spec_id_opt = case doc.text_at("spec_id")
    Some(s) if not s.trim.empty?: Some(s.trim)
    Some(_) | None: find_owning_speculation(db, id)
  end

  case spec_id_opt
    Some(spec_id):
      case Speculate.select_winner(db, files, cmd, spec_id, id, who, force?, now)
        Error(se): return Error(map_spec_err(se))
        Ok(triple):
          touched = triple.2.map(fn(p) Json.String(p) end)
          payload = Json.Object({
            "world_id": Json.String(id),
            "spec_id": Json.String(spec_id),
            "status": Json.String("landed"),
            "touched": Json.Array(touched)
          })
          res = Api.json_response(200, payload)
          return Ok(Api.with_sse_publish_json(res, "sessions", "mosh.world.landed", payload))
      end
    None:
      case Projection.land_speculative_world_to_files(
        db,
        files,
        cmd,
        empty_world_catalog(),
        id,
        who,
        reason,
        force?,
        now
      )
        Error(pe): return Error(map_proj_err(pe))
        Ok(triple):
          touched = triple.2.map(fn(p) Json.String(p) end)
          payload = Json.Object({
            "world_id": Json.String(id),
            "status": Json.String("landed"),
            "touched": Json.Array(touched)
          })
          res = Api.json_response(200, payload)
          return Ok(Api.with_sse_publish_json(res, "sessions", "mosh.world.landed", payload))
      end
  end
end

## POST `/api/worlds/:id/drop`
fn drop_world(req: Api.Request, id: Text, files: Files, cmd: Command, clock: Clock) : Result(
  Api.Response,
  DaemonError
)
  doc = case parse_req_json(req)
    Ok(j): j
    Error(_): Json.Object({})
  end
  who = doc.text_at("principal") or "owner"
  now = clock.now
  db = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  case Projection.drop_speculative_world(db, cmd, id, who, now)
    Error(pe): Error(ApiConflict(reason: Projection.to_text(pe)))
    Ok(_db2):
      res = Api.json_response(
        200,
        Json.Object({"world_id": Json.String(id), "status": Json.String("dropped")})
      )
      Ok(
        Api.with_sse_publish_json(
          res,
          "sessions",
          "mosh.world.dropped",
          Json.Object({"world_id": Json.String(id)})
        )
      )
  end
end

## `ReadFiles`-only GET `/api/extensions` — lists verified/pending/disabled Mo extensions.
fn list_extensions(_req: Api.Request, rf: ReadFiles) : Result(Api.Response, DaemonError)
  if not rf.exists?(Schema.state_file_path)
    return Ok(Api.json_response(200, empty_list_json("extensions")))
  end
  db = try open_db_ro(rf)
  exts = try Host.list_all_extensions(db).map_error(
    fn(ee) ApiStorageFailed(reason: Host.to_text(ee)) end
  )
  var items = []
  for x in exts
    items = items.append(x.to_json)
  end
  Ok(Api.json_response(200, Json.Object({"extensions": Json.Array(items)})))
end

## POST `/api/extensions/propose` — verifies a workspace `.mo` extension and registers it pending admin approval.
fn propose_extension(req: Api.Request, files: Files, cmd: Command, clock: Clock) : Result(
  Api.Response,
  DaemonError
)
  doc = try parse_req_json(req)
  eid = (doc.text_at("id") or "").trim
  mpath = (doc.text_at("module_path") or "").trim
  if eid.empty? or mpath.empty?
    return Error(ApiBadRequest(reason: "extension 'id' and 'module_path' are required"))
  end
  proposer = (doc.text_at("proposer") or "owner").trim
  now = clock.now
  db = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  case Host.propose_extension(db, files, cmd, eid, mpath, proposer, None, now)
    Error(ee): Error(ApiConflict(reason: Host.to_text(ee)))
    Ok(pair):
      payload = pair.1.to_json
      res = Api.json_response(200, payload)
      Ok(Api.with_sse_publish_json(res, "sessions", "mosh.extension.updated", payload))
  end
end

fn approve_extension_with_id(req: Api.Request, eid: Text, files: Files, clock: Clock) : Result(
  Api.Response,
  DaemonError
)
  doc = case parse_req_json(req)
    Ok(j): j
    Error(_): Json.Object({})
  end
  reviewer = (doc.text_at("reviewer") or "owner").trim
  is_admin? = case doc.bool_at("is_admin")
    Some(b): b
    None: true
  end
  now = clock.now
  db = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  case Host.approve_extension(db, eid, reviewer, is_admin?, now)
    Error(ee): Error(ApiConflict(reason: Host.to_text(ee)))
    Ok(pair):
      payload = pair.1.to_json
      res = Api.json_response(200, payload)
      Ok(Api.with_sse_publish_json(res, "sessions", "mosh.extension.updated", payload))
  end
end

## POST `/api/extensions/approve`
fn approve_extension(req: Api.Request, files: Files, clock: Clock) : Result(
  Api.Response,
  DaemonError
)
  doc = try parse_req_json(req)
  eid = (doc.text_at("id") or "").trim
  if eid.empty?
    return Error(ApiBadRequest(reason: "extension id is required"))
  end
  reviewer = (doc.text_at("reviewer") or "owner").trim
  is_admin? = doc.bool_at("is_admin") or false
  now = clock.now
  db = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  case Host.approve_extension(db, eid, reviewer, is_admin?, now)
    Error(ee): Error(ApiConflict(reason: Host.to_text(ee)))
    Ok(pair):
      payload = pair.1.to_json
      res = Api.json_response(200, payload)
      Ok(Api.with_sse_publish_json(res, "sessions", "mosh.extension.updated", payload))
  end
end

## POST `/api/extensions/:id/approve`
fn approve_extension_by_id(req: Api.Request, id: Text, files: Files, clock: Clock) : Result(
  Api.Response,
  DaemonError
)
  approve_extension_with_id(req, id.trim, files, clock)
end

## POST `/api/extensions/:id/disable`
fn disable_extension_by_id(req: Api.Request, id: Text, files: Files, clock: Clock) : Result(
  Api.Response,
  DaemonError
)
  doc = case parse_req_json(req)
    Ok(j): j
    Error(_): Json.Object({})
  end
  reviewer = (doc.text_at("reviewer") or "owner").trim
  now = clock.now
  db = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  case Host.disable_extension(db, id.trim, reviewer, now)
    Error(ee): Error(ApiConflict(reason: Host.to_text(ee)))
    Ok(pair):
      payload = pair.1.to_json
      res = Api.json_response(200, payload)
      Ok(Api.with_sse_publish_json(res, "sessions", "mosh.extension.updated", payload))
  end
end

## Authenticated loopback-only `POST /internal/sse` bridge publishing live turn/tool deltas.
fn publish_internal_sse(req: Api.Request, env: Env) : Result(Api.Response, DaemonError)
  peer = (Api.header(req, "X-Mo-Peer-Ip") or "").trim
  if peer != "127.0.0.1" and peer != "::1"
    return Error(ApiUnauthorized(reason: "internal sse publish restricted to loopback"))
  end
  expected = (env.get("MOSH_INTERNAL_TOKEN") or "").trim
  if not expected.empty?
    got = (Api.header(req, "X-Mosh-Internal-Token") or "").trim
    if got != expected
      return Error(ApiUnauthorized(reason: "invalid internal sse token"))
    end
  end

  doc = try parse_req_json(req)
  topic = (doc.text_at("topic") or "").trim
  ev_name = (doc.text_at("event") or "").trim
  payload = doc.get("payload") or Json.Object({})

  valid_topic? = topic == "sessions" or topic.starts_with?("session:")
  valid_event? = ev_name.starts_with?("mosh.")
  if not valid_topic? or not valid_event?
    return Error(ApiBadRequest(reason: "invalid sse topic or event name"))
  end

  res = Api.json_response(200, Json.Object({"ok": Json.Boolean(true)}))
  Ok(Api.with_sse_publish_json(res, topic, ev_name, payload))
end
