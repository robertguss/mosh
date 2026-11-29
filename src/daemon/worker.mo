## Supervised Background Inbox Worker for `mo serve`:
## Claims pending `Steer`/`Queue` items per session and executes agent turns cleanly with
## CapSeal environment loading (`CapSeal.from_pairs`) and bounded per-tick recovery.
module Daemon.Worker
expose process_session_once, drain_tick, run_session_prompt
use Api
use Command
use Daemon.Server
use Daemon.SseBus
use Json
use Modb.Ledger{Db}
use Runner.Inbox
use Runner.Loop
use Security.Capseal
use Store.Schema
use Store.Sessions
use Types{AgentStepOutcome, InboxKind, Role, TurnMessage}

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
  Capseal.from_pairs(specs)
end

fn process_session_with_bus(
  db0: Db,
  session_id: Text,
  net: Network,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  now: Time
) : (Db, Option(AgentStepOutcome))
  pending = case Inbox.list_pending(db0, session_id)
    Ok(items): items
    Error(_): []
  end
  if pending.empty?
    return (db0, None)
  end
  prompt = "You are Mosh, a surgical, deterministic-first software engineer."
  case Loop.rehydrate_state(db0, session_id, prompt)
    Error(_): (db0, None)
    Ok(st):
      (db1, _st1, outcome) = Loop.run_until_paused_with_bus(
        db0,
        st,
        net,
        files,
        cmd,
        vault,
        bus,
        8,
        now
      )
      (db1, Some(outcome))
  end
end

## Executes up to `8` tool-call steps for `session_id` after rehydrating persisted history.
fn process_session_once(
  db0: Db,
  session_id: Text,
  net: Network,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  now: Time
) : (Db, Option(AgentStepOutcome))
  process_session_with_bus(db0, session_id, net, files, cmd, vault, SseBus.disabled(net), now)
end

## Periodic `mo serve` job handler draining pending inbox prompts across active sessions.
fn drain_tick(_payload: Json, files: Files, net: Network, cmd: Command, env: Env, clock: Clock) : Result(
  Unit,
  Server.DaemonError
)
  if not files.exists?(Schema.state_file_path)
    return Ok(Unit)
  end
  now = clock.now
  var db = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) Server.ApiStorageFailed(reason: e.to_text) end
  )
  sessions = try Sessions.list_sessions(db).map_error(
    fn(e) Server.ApiStorageFailed(reason: Sessions.to_text(e)) end
  )
  vault = build_vault_from_env(env)
  bus = SseBus.from_env(env, net)
  for s in sessions
    (next_db, _out_opt) = process_session_with_bus(db, s.id, net, files, cmd, vault, bus, now)
    db = next_db
  end
  Ok(Unit)
end

## Synchronous `POST /api/sessions/:id/run`: enqueues prompt and runs bounded steps with live SSE.
fn run_session_prompt(
  req: Api.Request,
  id: Text,
  files: Files,
  net: Network,
  cmd: Command,
  env: Env,
  clock: Clock
) : Result(Api.Response, Server.DaemonError)
  doc = try Server.parse_req_json(req)
  body = (doc.text_at("body") or "").trim
  if body.empty?
    return Error(Server.ApiBadRequest(reason: "prompt body cannot be empty"))
  end
  kind_txt = (doc.text_at("kind") or "queue").trim.ascii_lowercase
  kind = if kind_txt == "steer"
    Steer
  else
    Queue
  end
  sender = (doc.text_at("sender") or "cli").trim
  raw_max = doc.int_at("max_steps") or 8
  max_steps = if raw_max < 1
    1
  else if raw_max > 16
    16
  else
    raw_max
  end

  now = clock.now
  db0 = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) Server.ApiStorageFailed(reason: e.to_text) end
  )
  _sess = try (
    try Sessions.get_session(db0, id).map_error(
      fn(e) Server.ApiStorageFailed(reason: Sessions.to_text(e)) end
    )
  ).or_fail(Server.ApiNotFound(reason: "session '#{id}' not found"))
  pending = try Inbox.list_pending(db0, id).map_error(
    fn(e) Server.ApiStorageFailed(reason: Inbox.to_text(e)) end
  )
  seq = pending.size + 1
  item_id = "inb_#{id}_#{now.to_text}_#{seq}"
  (db1, _item) = try Inbox.enqueue(db0, item_id, id, kind, sender, body, seq, now).map_error(
    fn(e) Server.ApiStorageFailed(reason: Inbox.to_text(e)) end
  )

  # Pin the session's cache-warm system prompt once at seq=1 so all subsequent turns stay KV-pinned.
  existing_msgs = try Sessions.list_messages(db1, id).map_error(
    fn(e) Server.ApiStorageFailed(reason: Sessions.to_text(e)) end
  )
  default_sys = Loop.build_session_system_prompt(db1, files, cmd)
  db_sys = if existing_msgs.empty?
    sys_msg = TurnMessage(
      role: System,
      text: default_sys,
      tool_calls: [],
      tool_result: None,
      tainted?: false,
      cache_control: None
    )
    try Sessions.append_messages(db1, id, [sys_msg], now).map_error(
      fn(e) Server.ApiStorageFailed(reason: Sessions.to_text(e)) end
    )
  else
    db1
  end

  vault = build_vault_from_env(env)
  bus = SseBus.from_env(env, net)
  st0 = try Loop.rehydrate_state(db_sys, id, default_sys).map_error(
    fn(e) Server.ApiStorageFailed(reason: e) end
  )
  (db2, st2, outcome) = Loop.run_until_paused_with_bus(
    db_sys,
    st0,
    net,
    files,
    cmd,
    vault,
    bus,
    max_steps,
    now
  )

  sess_json = case Sessions.get_session(db2, id)
    Ok(Some(sm)): sm.to_json
    Ok(None): Json.Null
    Error(_): Json.Null
  end
  (out_tag, reply_txt, err_json) = case outcome
    Finished(reply: r, usage: _, cost: _): ("finished", r, Json.Null)
    Continued(tool_count: _, usage: _, cost: _): ("continued", "", Json.Null)
    StoppedBudget(spent_usd: s, limit_usd: l): (
      "stopped_budget",
      "",
      Json.String("budget limit reached ($#{s} >= $#{l})")
    )
    BlockedSecurity(reason: r): ("blocked_security", "", Json.String(r))
    PausedDiscovery(new_files: fs): (
      "paused_discovery",
      "",
      Json.String("discovered governance files: #{fs.join(", ")}")
    )
    FailedStep(reason: r): ("failed", "", Json.String(r))
  end

  payload = Json.Object({
    "session_id": Json.String(id),
    "outcome": Json.String(out_tag),
    "reply": Json.String(reply_txt),
    "error": err_json,
    "spent_usd": Json.String(st2.spent_usd.to_text),
    "session": sess_json
  })
  res = Api.json_response(200, payload)
  Ok(Api.with_sse_publish_json(res, "session:#{id}", "mosh.turn.done", payload))
end
