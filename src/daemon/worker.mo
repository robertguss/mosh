## Supervised Background Inbox Worker, Approval Resume & Parallel World Runner for `mo serve`:
## Claims pending `Steer`/`Queue` items per session, injects pinned session system prompts,
## manages interactive pause-and-resume approval decisions, and runs isolated speculative branches.
module Daemon.Worker
expose process_session_once,
drain_tick,
run_session_prompt,
decide_and_resume_approval,
run_speculative_world_turn,
run_session_delegation
use Api
use Command
use Daemon.Server
use Daemon.SseBus
use Json
use Modb.Ledger{Db}
use Runner.Delegate
use Runner.Inbox
use Runner.Loop
use Security.Capseal
use Store.Schema
use Store.Sessions
use Types{AgentStepOutcome, ApprovalStatus, InboxKind, Role, SessionStatus, TurnMessage}
use Uniforms.Registry
use Worlds.Projection
use Worlds.Speculate

fn build_vault_from_env(env: Env) : Capseal.Vault
  Server.build_vault_from_env(env)
end

fn resolve_mosh_bin(env: Env) : Text
  raw = (env.get("MOSH_BIN") or "mosh").trim
  if raw.empty?: "mosh" else: raw
end

fn process_session_with_bus(
  db0: Db,
  session_id: Text,
  net: Network,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  mosh_bin: Text,
  now: Time
) : (Db, Option(AgentStepOutcome))
  case Sessions.get_session(db0, session_id)
    Ok(Some(sm)) if sm.status is WaitingApproval: return (db0, None)
    Ok(Some(_)) | Ok(None) | Error(_): Unit
  end
  pending = case Inbox.list_pending(db0, session_id)
    Ok(items): items
    Error(_): []
  end
  if pending.empty?
    return (db0, None)
  end
  prompt = Loop.build_session_system_prompt(db0, files, cmd)
  case Loop.rehydrate_state(db0, session_id, prompt)
    Error(_): (db0, None)
    Ok(st0):
      var st = st0
      st.mosh_bin = mosh_bin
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
  process_session_with_bus(
    db0,
    session_id,
    net,
    files,
    cmd,
    vault,
    SseBus.disabled(net),
    "mosh",
    now
  )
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
  mbin = resolve_mosh_bin(env)
  for s in sessions
    (next_db, _out_opt) = process_session_with_bus(db, s.id, net, files, cmd, vault, bus, mbin, now)
    db = next_db
  end
  Ok(Unit)
end

fn clamp_steps(raw_max: Int) : Int
  if raw_max < 1
    1
  else if raw_max > 16
    16
  else
    raw_max
  end
end

fn format_outcome_response(db2: Db, id: Text, st2: Loop.LoopState, outcome: AgentStepOutcome) : Api
  .Response
  sess_json = case Sessions.get_session(db2, id)
    Ok(Some(sm)): sm.to_json
    Ok(None) | Error(_): Json.Null
  end
  (out_tag, reply_txt, err_json, appr_json) = case outcome
    Finished(reply: r, usage: _, cost: _): ("finished", r, Json.Null, Json.Null)
    Continued(tool_count: _, usage: _, cost: _): ("continued", "", Json.Null, Json.Null)
    StoppedBudget(spent_usd: s, limit_usd: l): (
      "stopped_budget",
      "",
      Json.String("budget limit reached ($#{s} >= $#{l})"),
      Json.Null
    )
    BlockedSecurity(reason: r): ("blocked_security", "", Json.String(r), Json.Null)
    PausedDiscovery(new_files: fs): (
      "paused_discovery",
      "",
      Json.String("discovered governance files: #{fs.join(", ")}"),
      Json.Null
    )
    PausedApproval(approval_id: aid, tool_name: tname, risk_reason: rr): (
      "paused_approval",
      "",
      Json.Null,
      Json.Object({
        "approval_id": Json.String(aid),
        "tool_name": Json.String(tname),
        "risk_reason": Json.String(rr)
      })
    )
    Cancelled(partial_reply: ptxt): ("cancelled", ptxt, Json.Null, Json.Null)
    FailedStep(reason: r): ("failed", "", Json.String(r), Json.Null)
  end

  payload = Json.Object({
    "session_id": Json.String(id),
    "outcome": Json.String(out_tag),
    "reply": Json.String(reply_txt),
    "error": err_json,
    "approval": appr_json,
    "spent_usd": Json.String(st2.spent_usd.to_text),
    "session": sess_json
  })
  res = Api.json_response(200, payload)
  Api.with_sse_publish_json(res, "session:#{id}", "mosh.turn.done", payload)
end

## Synchronous `POST /api/sessions/:id/run`: enqueues prompt, supports cancellation + approval pause.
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
  kind = if kind_txt == "steer": Steer else: Queue
  sender = (doc.text_at("sender") or "cli").trim
  max_steps = clamp_steps(doc.int_at("max_steps") or 8)
  auto_approve? = doc.bool_at("auto_approve") or false

  Schema.clear_cancel_flag(files, id)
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
  _locked_item = try Inbox.enqueue_locked(files, item_id, id, kind, sender, body, seq, now)
    .map_error(fn(e) Server.ApiStorageFailed(reason: Inbox.to_text(e)) end)
  db1 = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) Server.ApiStorageFailed(reason: e.to_text) end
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
  st0_raw = try Loop.rehydrate_state(db_sys, id, default_sys).map_error(
    fn(e) Server.ApiStorageFailed(reason: e) end
  )
  var st0 = st0_raw
  st0.auto_approve? = auto_approve?
  st0.mosh_bin = resolve_mosh_bin(env)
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
  Ok(format_outcome_response(db2, id, st2, outcome))
end

## `POST /api/sessions/:id/approvals/:aid` — records allow_once/allow_session/deny and resumes turn.
fn decide_and_resume_approval(
  req: Api.Request,
  id: Text,
  aid: Text,
  files: Files,
  net: Network,
  cmd: Command,
  env: Env,
  clock: Clock
) : Result(Api.Response, Server.DaemonError)
  doc = try Server.parse_req_json(req)
  dec_raw = (doc.text_at("decision") or "").trim.ascii_lowercase
  decision = if dec_raw == "allow_once" or dec_raw == "once" or dec_raw == "yes"
    ApprovalAllowedOnce
  else if dec_raw == "allow_session" or dec_raw == "session" or dec_raw == "always"
    ApprovalAllowedSession
  else if dec_raw == "deny" or dec_raw == "no"
    ApprovalDenied
  else
    return Error(
      Server.ApiBadRequest(reason: "decision must be allow_once, allow_session, or deny")
    )
  end
  approver = (doc.text_at("approver") or "owner").trim
  auto_approve? = doc.bool_at("auto_approve") or false
  max_steps = clamp_steps(doc.int_at("max_steps") or 8)

  Schema.clear_cancel_flag(files, id)
  now = clock.now
  db0 = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) Server.ApiStorageFailed(reason: e.to_text) end
  )
  vault = build_vault_from_env(env)
  bus = SseBus.from_env(env, net)
  (db2, st2, outcome) = Loop.resume_after_approval(
    db0,
    files,
    cmd,
    net,
    vault,
    bus,
    resolve_mosh_bin(env),
    id,
    aid,
    decision,
    approver,
    auto_approve?,
    max_steps,
    now
  )
  Ok(format_outcome_response(db2, id, st2, outcome))
end

fn verify_speculative_world(ws_files: Files, ws_cmd: Command) : Bool
  uniforms = Registry.detect_uniforms(ws_files, ws_cmd)
  var passed? = true
  for u in uniforms.take(2)
    if not u.check_cmd.empty?
      prog = u.check_cmd.first or ""
      var args = u.check_cmd.drop(1)
      if u.language == "mo" and args.size == 1 and (args.first or "") == "check"
        if ws_files.exists?("src/main.mo")
          args = args.append("src/main.mo")
        else
          continue
        end
      end
      case Command.run(ws_cmd, prog, args, 45.seconds)
        Ok(out):
          if not Command.ok?(out)
            passed? = false
          end
        Error(_): passed? = false
      end
    end
  end
  passed?
end

## `POST /api/worlds/:id/run` — runs an isolated speculative turn inside `.mosh/worlds/:id`.
## Safe to invoke concurrently across `mo serve`'s 8 workers using `update_branch_result_locked`.
fn run_speculative_world_turn(
  req: Api.Request,
  id: Text,
  files: Files,
  net: Network,
  cmd: Command,
  env: Env,
  clock: Clock
) : Result(Api.Response, Server.DaemonError)
  wid = id
  doc = case Server.parse_req_json(req)
    Ok(j): j
    Error(_): Json.Object({})
  end
  spec_id = (doc.text_at("spec_id") or "").trim
  if spec_id.empty?
    return Error(Server.ApiBadRequest(reason: "spec_id is required"))
  end
  max_steps = clamp_steps(doc.int_at("max_steps") or 6)
  now = clock.now
  db0 = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) Server.ApiStorageFailed(reason: e.to_text) end
  )
  ws_opt = try Projection.get_world_workspace(db0, wid).map_error(
    fn(e) Server.ApiStorageFailed(reason: Projection.to_text(e)) end
  )
  ws = try ws_opt.or_fail(Server.ApiNotFound(reason: "world '#{wid}' not found"))
  spec_opt = try Speculate.get_speculation(db0, spec_id).map_error(
    fn(e) Server.ApiStorageFailed(reason: Speculate.to_text(e)) end
  )
  spec = try spec_opt.or_fail(Server.ApiNotFound(reason: "speculation '#{spec_id}' not found"))
  sess_opt = try Sessions.get_session(db0, spec.session_id).map_error(
    fn(e) Server.ApiStorageFailed(reason: Sessions.to_text(e)) end
  )
  sess = try sess_opt.or_fail(Server.ApiNotFound(reason: "session '#{spec.session_id}' not found"))
  branch = try spec.branches.find(fn(b) b.world_id == wid end).or_fail(
    Server.ApiNotFound(reason: "branch '#{wid}' not in speculation '#{spec_id}'")
  )

  _r0 = Speculate.update_branch_result_locked(
    files,
    spec_id,
    wid,
    "running",
    false,
    "",
    0.to_decimal,
    now
  )

  ws_files = files.within(ws.workspace_path)
  ws_cmd = cmd.within(ws.workspace_path)
  vault = build_vault_from_env(env)
  bus = SseBus.from_env(env, net)
  override_prompt = (doc.text_at("prompt") or "").trim
  full_prompt = if override_prompt.empty?
    "#{spec.prompt}\n\n#{branch.prompt_hint}\nWork strictly inside this isolated workspace, run verification, and summarize your exact changes."
  else
    override_prompt
  end
  (st_end, out) = Loop.run_world_scoped_turn(
    files,
    ws_files,
    ws_cmd,
    net,
    vault,
    bus,
    wid,
    sess.config,
    full_prompt,
    resolve_mosh_bin(env),
    max_steps,
    now
  )

  verify_ok? = case out
    Finished(reply: _, usage: _, cost: _): verify_speculative_world(ws_files, ws_cmd)
    Continued(tool_count: _, usage: _, cost: _): verify_speculative_world(ws_files, ws_cmd)
    StoppedBudget(spent_usd: _, limit_usd: _) | BlockedSecurity(reason: _) | PausedDiscovery(
      new_files: _
    ) | PausedApproval(approval_id: _, tool_name: _, risk_reason: _) | Cancelled(partial_reply: _) | FailedStep(
      reason: _
    ): false
  end
  status_txt = case out
    Finished(reply: _, usage: _, cost: _) | Continued(tool_count: _, usage: _, cost: _): if verify_ok?: "passed" else: "failed_verify"
    Cancelled(partial_reply: _): "cancelled"
    StoppedBudget(spent_usd: _, limit_usd: _) | BlockedSecurity(reason: _) | PausedDiscovery(
      new_files: _
    ) | PausedApproval(approval_id: _, tool_name: _, risk_reason: _) | FailedStep(reason: _): "failed"
  end

  (diff_sum, _diff_txt) = case Projection.diff_speculative_world(db0, files, wid)
    Ok(p): p
    Error(_): ("no diff", "")
  end
  updated_spec = try Speculate.update_branch_result_locked(
    files,
    spec_id,
    wid,
    status_txt,
    verify_ok?,
    diff_sum,
    st_end.spent_usd,
    clock.now
  ).map_error(fn(e) Server.ApiStorageFailed(reason: Speculate.to_text(e)) end)

  payload = Json.Object({
    "spec_id": Json.String(spec_id),
    "world_id": Json.String(wid),
    "status": Json.String(status_txt),
    "verify_passed": Json.Boolean(verify_ok?),
    "diff_summary": Json.String(diff_sum),
    "spent_usd": Json.String(st_end.spent_usd.to_text),
    "speculation": updated_spec.to_json
  })
  SseBus.emit(bus, "session:#{spec.session_id}", "mosh.speculate.updated", payload)
  res = Api.json_response(200, payload)
  Ok(Api.with_sse_publish_json(res, "sessions", "mosh.speculate.updated", payload))
end

fn map_delegate_err(de: Delegate.DelegateError) : Server.DaemonError
  case de
    Delegate.DelNotFound(id: _): Server.ApiNotFound(reason: Delegate.to_text(de))
    Delegate.DelInvalidRole(role: _) | Delegate.DelInvalidPrompt | Delegate.DelDepthLimit(
      depth: _,
      max_depth: _
    ) | Delegate.DelBudgetRefused(reason: _): Server.ApiBadRequest(reason: Delegate.to_text(de))
    Delegate.DelSecurityErr(reason: _): Server.ApiConflict(reason: Delegate.to_text(de))
    Delegate.DelLedgerErr(_) | Delegate.DelTableErr(_) | Delegate.DelSessionErr(_) | Delegate
      .DelProjErr(_): Server.ApiStorageFailed(reason: Delegate.to_text(de))
  end
end

## `POST /api/sessions/:id/delegations` — spawns a scoped child delegation turn and records it.
fn run_session_delegation(
  req: Api.Request,
  id: Text,
  files: Files,
  net: Network,
  cmd: Command,
  env: Env,
  clock: Clock
) : Result(Api.Response, Server.DaemonError)
  doc = try Server.parse_req_json(req)
  role = (doc.text_at("role") or "research").trim
  task = (doc.text_at("task") or "").trim
  if task.empty?
    return Error(Server.ApiBadRequest(reason: "delegation task cannot be empty"))
  end
  isolated? = doc.bool_at("isolated_world") or (doc.bool_at("isolated_world?") or false)
  req_budget_opt = case doc.get("max_cost_usd")
    Some(Json.String(s)): s.trim.to_decimal
    Some(v) if v is Json.Number(_): v.to_text.trim.to_decimal
    Some(_) | None: None
  end
  max_steps = Int.max(1, Int.min(6, doc.int_at("max_steps") or 4))
  auto_approve? = doc.bool_at("auto_approve") or false
  now = clock.now
  db0 = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) Server.ApiStorageFailed(reason: e.to_text) end
  )
  existing = case Delegate.list_delegations(db0, id)
    Ok(xs): xs
    Error(_): []
  end
  stamp = now.to_text.replace(":", "")
  del_id = "del_#{id}_#{existing.size + 1}_#{stamp}"
  (rec, diff_note) = try Loop.run_delegated_child_api(
    files,
    cmd,
    net,
    build_vault_from_env(env),
    SseBus.from_env(env, net),
    resolve_mosh_bin(env),
    id,
    del_id,
    role,
    task,
    isolated?,
    req_budget_opt,
    max_steps,
    auto_approve?,
    now
  ).map_error(map_delegate_err)
  payload = Json.Object({"delegation": rec.to_json, "diff_note": Json.String(diff_note)})
  res = Api.json_response(200, payload)
  Ok(Api.with_sse_publish_json(res, "session:#{id}", "mosh.delegation.completed", rec.to_json))
end
