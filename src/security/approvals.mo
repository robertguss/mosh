## Interactive Tool Approval Engine (`Security.Approvals`):
## Classifies risky operations (`shell`, `edit(delete)`, `world(land)`, `mcp(call)`), manages
## durable `PendingApprovalRec` pause-and-resume gates, and persists session-scoped grants.
## Hard security invariants (`Confinement`, `Modb.Taint`, `McpClient` pins) remain non-bypassable.
module Security.Approvals
expose ApprovalError(..),
to_text,
classify_tool_risk,
has_session_grant?,
create_pending_approval,
get_approval,
list_session_approvals,
decide_approval
use Json
use Modb.Ledger{Db, LedgerError, WriteMeta}
use Modb.Table{TableError}
use Store.Schema
use Types{ApprovalGrantRec, ApprovalStatus, PendingApprovalRec, ToolCall}

enum ApprovalError
  ApprLedgerErr(LedgerError)
  ApprTableErr(TableError)
  ApprovalNotFound(id: Text)
  ApprovalAlreadyDecided(id: Text)
end

fn to_text(err: ApprovalError) : Text
  case err
    ApprLedgerErr(e): e.to_text
    ApprTableErr(e): e.to_text
    ApprovalNotFound(id: i): "approval '#{i}' not found"
    ApprovalAlreadyDecided(id: i): "approval '#{i}' has already been decided"
  end
end

fn preview_txt(raw: Text, limit: Int) : Text
  clean = raw.replace("\r", " ").replace("\n", " ").trim
  if clean.char_count <= limit
    clean
  else
    "#{Text.from_chars(clean.chars.take(limit))}..."
  end
end

## Returns `Some((scope, risk_level, reason))` when a tool call requires interactive confirmation.
fn classify_tool_risk(call: ToolCall) : Option((Text, Text, Text))
  args = case Json.parse(call.arguments_json)
    Ok(j): j
    Error(_): Json.Object({})
  end
  if call.name == "shell"
    raw_cmd = (args.text_at("command") or "").trim
    Some(("shell", "high", "Execute shell command: #{preview_txt(raw_cmd, 120)}"))
  else if call.name == "edit"
    mode = (args.text_at("mode") or "replace").trim.ascii_lowercase
    if mode == "delete"
      p = args.text_at("path") or ""
      Some(("edit:delete", "medium", "Delete workspace file: #{p}"))
    else
      None
    end
  else if call.name == "world"
    act = (args.text_at("action") or "list").trim.ascii_lowercase
    if act == "land"
      wid = args.text_at("world_id") or ""
      Some(("world:land", "high", "Land speculative world '#{wid}' into main workspace"))
    else
      None
    end
  else if call.name == "mcp"
    act = (args.text_at("action") or "list").trim.ascii_lowercase
    if act == "call"
      sid = (args.text_at("server_id") or "").trim
      tname = (args.text_at("tool_name") or "").trim
      scope = if sid.empty?: "mcp" else: "mcp:#{sid}"
      Some((scope, "high", "Call external MCP tool '#{tname}' on server '#{sid}'"))
    else
      None
    end
  else if call.name == "ext"
    act = (args.text_at("action") or "list").trim.ascii_lowercase
    if act == "run"
      eid = (args.text_at("id") or "").trim
      scope = if eid.empty?: "ext" else: "ext:#{eid}"
      Some((scope, "medium", "Execute verified Mo extension '#{eid}' in sandbox"))
    else if act == "propose"
      mp = (args.text_at("module_path") or "").trim
      Some(("ext:propose", "low", "Propose & verify Mo extension '#{mp}'"))
    else
      None
    end
  else if call.name.starts_with?("ext:")
    eid = (call.name.drop_prefix("ext:") or "").trim
    scope = if eid.empty?: "ext" else: "ext:#{eid}"
    Some((scope, "medium", "Execute verified Mo extension '#{eid}' in sandbox"))
  else
    None
  end
end

fn grant_key(session_id: Text, scope: Text) : Text
  "#{session_id}:#{scope}"
end

fn has_session_grant?(db: Db, session_id: Text, scope: Text) : Bool
  case Table.get(Ledger.store(db), Schema.approval_grants_table(), grant_key(session_id, scope))
    Ok(Some(_)): true
    Ok(None): false
    Error(_): false
  end
end

fn create_pending_approval(db: Db, rec: PendingApprovalRec) : Result(
  (Db, PendingApprovalRec),
  ApprovalError
)
  meta = WriteMeta(
    principal: "mosh:kernel",
    action: "approval_request",
    reason: "gate #{rec.tool_name} (#{rec.risk_level})",
    at: rec.created_at
  )
  Ledger.transact(
    db,
    meta,
    "approval '#{rec.id}' pending for #{rec.tool_name}",
    Json.Object({
      "approval_id": Json.String(rec.id),
      "session_id": Json.String(rec.session_id),
      "tool": Json.String(rec.tool_name)
    }),
    fn(e) ApprLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.approvals_table(), rec.id, rec).map_error(
        fn(te) ApprTableErr(te) end
      )
      Ok((t1, rec))
    end
  )
end

fn get_approval(db: Db, id: Text) : Result(Option(PendingApprovalRec), ApprovalError)
  Table.get(Ledger.store(db), Schema.approvals_table(), id).map_error(fn(te) ApprTableErr(te) end)
end

fn list_session_approvals(db: Db, session_id: Text) : Result(
  List(PendingApprovalRec),
  ApprovalError
)
  rows = try Table.lookup(
    Ledger.store(db),
    Schema.approvals_table(),
    Schema.approvals_by_session_index(),
    session_id
  ).map_error(fn(te) ApprTableErr(te) end)
  Ok(rows.map(fn(p) p.1 end).sort_by(fn(r) r.id end))
end

fn decide_approval(db0: Db, id: Text, decision: ApprovalStatus, approver: Text, now: Time) : Result(
  (Db, PendingApprovalRec),
  ApprovalError
)
  cur_opt = try get_approval(db0, id)
  cur = try cur_opt.or_fail(ApprovalNotFound(id: id))
  case cur.status
    ApprovalPending: Unit
    ApprovalAllowedOnce | ApprovalAllowedSession | ApprovalDenied: return Error(
      ApprovalAlreadyDecided(id: id)
    )
  end
  next_rec = PendingApprovalRec(
    id: cur.id,
    session_id: cur.session_id,
    call_id: cur.call_id,
    tool_name: cur.tool_name,
    args_json: cur.args_json,
    risk_level: cur.risk_level,
    risk_reason: cur.risk_reason,
    remaining_calls_json: cur.remaining_calls_json,
    status: decision,
    created_at: cur.created_at,
    decided_at: Some(now)
  )
  scope_opt = classify_tool_risk(
    ToolCall(id: cur.call_id, name: cur.tool_name, arguments_json: cur.args_json)
  )
  save_grant? = (decision is ApprovalAllowedSession) and (scope_opt is Some(_))
  g_scope = case scope_opt
    Some(p): p.0
    None: cur.tool_name
  end
  g_rec = ApprovalGrantRec(
    key: grant_key(cur.session_id, g_scope),
    session_id: cur.session_id,
    scope: g_scope,
    granted_by: approver,
    created_at: now
  )
  meta = WriteMeta(
    principal: approver,
    action: "approval_decide",
    reason: "decided #{id} for #{cur.tool_name}",
    at: now
  )
  Ledger.transact(
    db0,
    meta,
    "decide approval '#{id}'",
    Json.Object({
      "approval_id": Json.String(id),
      "tool": Json.String(cur.tool_name),
      "save_grant": Json.Boolean(save_grant?)
    }),
    fn(e) ApprLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.approvals_table(), cur.id, next_rec).map_error(
        fn(te) ApprTableErr(te) end
      )
      t2 = if save_grant?
        try Table.put(t1, Schema.approval_grants_table(), g_rec.key, g_rec).map_error(
          fn(te) ApprTableErr(te) end
        )
      else
        t1
      end
      Ok((t2, next_rec))
    end
  )
end
