## Local-First Mosh HTTP/SSE API Handlers (`mo serve`):
## Strictly enforces `ReadFiles`-only isolation on every `GET` endpoint and routes state
## mutations through ACID `Modb.Ledger` + `Runner.Inbox` + `Api.with_sse_publish_json`.
module Daemon.Server
expose DaemonError(..),
to_text,
parse_req_json,
health,
list_sessions,
create_session,
update_session_config,
list_session_checkpoints,
undo_session_checkpoint,
session_events,
session_messages,
session_stream,
post_inbox,
orient,
run_index,
list_worlds,
land_world,
drop_world,
approve_extension,
publish_internal_sse
use Api
use Command
use Extensions.Host
use Json
use Modb.Ledger
use Modb.Table
use Modb.World
use Recon.Crawler
use Recon.Graph
use Recon.Orient
use Runner.Inbox
use Store.Schema
use Store.Sessions
use Types{
  InboxKind,
  ModelSpec,
  ProviderKind,
  SessionConfig,
  TurnEvent,
  empty_usage,
  provider_from_text
}
use Uniforms.Registry
use Worlds.Checkpoint{CheckpointError}
use Worlds.Projection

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
  case Ledger.open_read_only(rf, Schema.state_file_path, Schema.schema())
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
  prov = provider_from_text(prov_txt) or AnthropicApi
  model_id = body.text_at("model_id") or "claude-sonnet-4-5"
  base_url = body.text_at("base_url") or (
    case prov
      AnthropicApi: "https://api.anthropic.com"
      GeminiApi: "https://generativelanguage.googleapis.com"
      OpenAiCompatApi: "https://api.openai.com"
    end
  )
  sec_env = body.text_at("secret_env_name") or (
    case prov
      AnthropicApi: "ANTHROPIC_API_KEY"
      GeminiApi: "GEMINI_API_KEY"
      OpenAiCompatApi: "OPENAI_API_KEY"
    end
  )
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
    model_id: "gemini-2.5-flash",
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
  next_prov = case doc.text_at("provider")
    Some(pt) if not pt.trim.empty?: provider_from_text(pt) or old_root.provider
    Some(_) | None: old_root.provider
  end
  same_prov? = case (old_root.provider, next_prov)
    (AnthropicApi, AnthropicApi): true
    (GeminiApi, GeminiApi): true
    (OpenAiCompatApi, OpenAiCompatApi): true
    (_, _): false
  end
  default_base = case next_prov
    AnthropicApi: "https://api.anthropic.com"
    GeminiApi: "https://generativelanguage.googleapis.com"
    OpenAiCompatApi: "https://api.openai.com"
  end
  default_sec = case next_prov
    AnthropicApi: "ANTHROPIC_API_KEY"
    GeminiApi: "GEMINI_API_KEY"
    OpenAiCompatApi: "OPENAI_API_KEY"
  end
  next_base = doc.text_at("base_url") or (if same_prov?: old_root.base_url else: default_base)
  next_sec = doc.text_at("secret_env_name") or (
    if same_prov?: old_root.secret_env_name else: default_sec
  )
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

## `ReadFiles`-only GET `/api/sessions/:id/events`
fn session_events(_req: Api.Request, id: Text, rf: ReadFiles) : Result(Api.Response, DaemonError)
  if not rf.exists?(Schema.state_file_path)
    return Error(ApiNotFound(reason: "no state store initialized yet"))
  end
  db = try Ledger.open_read_only(rf, Schema.state_file_path, Schema.schema()).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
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

## `ReadFiles`-only GET `/api/sessions/:id/stream` supporting `Last-Event-ID` catchup replay + SSE subscription.
fn session_stream(req: Api.Request, id: Text, rf: ReadFiles) : Result(Api.Response, DaemonError)
  last_raw = case Api.header(req, "Last-Event-ID")
    Some(v): Some(v)
    None: Api.query_param(req, "last_event_id")
  end
  last_seq = case last_raw
    Some(s): s.trim.to_int or 0
    None: 0
  end

  var catchup = []
  if rf.exists?(Schema.state_file_path)
    db = try Ledger.open_read_only(rf, Schema.state_file_path, Schema.schema()).map_error(
      fn(e) ApiStorageFailed(reason: e.to_text) end
    )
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

## POST `/api/sessions/:id/inbox` — enqueues prioritized `Steer` or `Queue` message and publishes SSE delta.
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
  item_id = (doc.text_at("id") or "inb_#{id}_#{seq}").trim
  (_db1, item) = try Inbox.enqueue(db, item_id, id, kind, sender, body, seq, now).map_error(
    fn(e) ApiStorageFailed(reason: Inbox.to_text(e)) end
  )
  res = Api.json_response(201, item.to_json)
  Ok(Api.with_sse_publish_json(res, "session:#{id}", "mosh.inbox", item.to_json))
end

## `ReadFiles`-only GET `/api/orient`
fn orient(_req: Api.Request, rf: ReadFiles) : Result(Api.Response, DaemonError)
  uniforms = Registry.detect_uniforms_ro(rf, true)
  peek = if rf.exists?(Schema.state_file_path)
    db = try Ledger.open_read_only(rf, Schema.state_file_path, Schema.schema()).map_error(
      fn(e) ApiStorageFailed(reason: e.to_text) end
    )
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
  max_files = if raw_max <= 0
    500
  else
    raw_max
  end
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

## `ReadFiles`-only GET `/api/worlds`
fn list_worlds(_req: Api.Request, rf: ReadFiles) : Result(Api.Response, DaemonError)
  if not rf.exists?(Schema.state_file_path)
    return Ok(Api.json_response(200, empty_list_json("worlds")))
  end
  db = try Ledger.open_read_only(rf, Schema.state_file_path, Schema.schema()).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  rows = try Table.scan(Ledger.store(db), Schema.world_workspaces_table(), None, None, 0).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  var arr = []
  for p in rows
    arr = arr.append(p.1.to_json)
  end
  Ok(Api.json_response(200, Json.Object({"worlds": Json.Array(arr)})))
end

fn empty_world_catalog() : World.Catalog
  World.catalog()
end

## POST `/api/worlds/:id/land`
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
  now = clock.now
  db = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) ApiStorageFailed(reason: e.to_text) end
  )
  case Projection.land_speculative_world(db, cmd, empty_world_catalog(), id, who, reason, now)
    Error(pe): Error(ApiConflict(reason: Projection.to_text(pe)))
    Ok(_pair):
      res = Api.json_response(
        200,
        Json.Object({"world_id": Json.String(id), "status": Json.String("landed")})
      )
      Ok(
        Api.with_sse_publish_json(
          res,
          "sessions",
          "mosh.world.landed",
          Json.Object({"world_id": Json.String(id)})
        )
      )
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
    Ok(pair): Ok(Api.json_response(200, pair.1.to_json))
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
