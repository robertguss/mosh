## Scoped Sub-Agent Delegation (`Runner.Delegate`):
## Validates delegation depth & role-scoped tool allowlists, enforces sub-budgets in exact
## 128-bit `Decimal` USD, opens optional isolated `Worlds.Projection` workspaces, forks
## `Modb.Taint` monotonically, and persists `DelegationRec` rows in MoDB schema v3.
module Runner.Delegate
expose DelegateError(..),
to_text,
max_delegation_depth,
normalize_role,
allowed_tools_for_role,
compute_child_budget,
build_child_config,
prepare_delegation,
complete_delegation,
complete_delegation_locked,
get_delegation,
list_delegations
use Command
use Json
use Modb.Ledger{Db, LedgerError, WriteMeta}
use Modb.Table{TableError}
use Store.Schema
use Store.Sessions{SessionStoreError}
use Store.Taint
use Types{DelegationRec, SessionConfig, WorldWorkspaceRec}
use Worlds.Projection{ProjectionError}

max_delegation_depth = 2

enum DelegateError
  DelLedgerErr(LedgerError)
  DelTableErr(TableError)
  DelSessionErr(SessionStoreError)
  DelProjErr(ProjectionError)
  DelInvalidRole(role: Text)
  DelInvalidPrompt
  DelDepthLimit(depth: Int, max_depth: Int)
  DelBudgetRefused(reason: Text)
  DelSecurityErr(reason: Text)
  DelNotFound(id: Text)
end

fn to_text(err: DelegateError) : Text
  case err
    DelLedgerErr(e): e.to_text
    DelTableErr(e): e.to_text
    DelSessionErr(e): Sessions.to_text(e)
    DelProjErr(e): Projection.to_text(e)
    DelInvalidRole(role: r): "invalid delegation role '#{r}' (expected research, implement, or verify)"
    DelInvalidPrompt: "delegation task prompt cannot be empty"
    DelDepthLimit(depth: d, max_depth: m): "delegation depth limit reached (#{d} >= #{m})"
    DelBudgetRefused(reason: r): "delegation budget refused: #{r}"
    DelSecurityErr(reason: r): "delegation security error: #{r}"
    DelNotFound(id: i): "delegation '#{i}' not found"
  end
end

fn normalize_role(raw: Text) : Result(Text, DelegateError)
  low = raw.trim.ascii_lowercase
  if low == "research" or low == "implement" or low == "verify"
    Ok(low)
  else
    Error(DelInvalidRole(role: raw))
  end
end

## Returns deterministic role-scoped tool allowlist; never grants `shell` or `mcp` to children.
fn allowed_tools_for_role(role: Text, child_depth: Int) : List(Text)
  low = role.trim.ascii_lowercase
  if low == "research"
    ["orient", "symbol", "ctx_query", "memory"]
  else if low == "verify"
    ["orient", "symbol", "verify", "ctx_query", "memory"]
  else
    base = ["orient", "symbol", "edit", "refactor", "verify", "ctx_query", "memory", "world"]
    if child_depth < max_delegation_depth
      base.append("delegate")
    else
      base
    end
  end
end

fn compute_child_budget(
  parent_spent: Decimal,
  parent_limit: Decimal,
  requested_opt: Option(Decimal)
) : Result(Decimal, DelegateError)
  remaining = parent_limit - parent_spent
  if remaining <= 0.to_decimal
    return Error(
      DelBudgetRefused(
        reason: "parent session has no remaining USD budget ($#{parent_spent.to_text} >= $#{parent_limit
          .to_text})"
      )
    )
  end
  case requested_opt
    Some(req):
      if req <= 0.to_decimal
        Error(DelBudgetRefused(reason: "requested max_cost_usd must be > 0"))
      else if req > remaining
        Error(
          DelBudgetRefused(
            reason: "requested max_cost_usd ($#{req.to_text}) exceeds remaining parent budget ($#{remaining
              .to_text})"
          )
        )
      else
        Ok(req)
      end
    None: Ok(Decimal.min(remaining, 1.to_decimal))
  end
end

## Builds child `SessionConfig` preserving parent `root_model` credentials with capped budget.
fn build_child_config(parent_cfg: SessionConfig, budget_usd: Decimal) : SessionConfig
  SessionConfig(
    workspace_root: parent_cfg.workspace_root,
    root_model: parent_cfg.root_model,
    sub_model: parent_cfg.sub_model,
    uniforms: parent_cfg.uniforms,
    max_cost_usd: budget_usd,
    rlm_sub_budget_usd: Decimal.min(parent_cfg.rlm_sub_budget_usd, budget_usd),
    strict_sandbox?: parent_cfg.strict_sandbox?
  )
end

## Validates depth/role/budget, forks taint, opens optional isolated world, and persists
## initial `running` `DelegationRec` alongside a child `SessionMeta`.
fn prepare_delegation(
  db0: Db,
  files: Files,
  cmd: Command,
  del_id: Text,
  parent_session_id: Text,
  parent_cfg: SessionConfig,
  parent_spent: Decimal,
  current_depth: Int,
  raw_role: Text,
  raw_prompt: Text,
  isolated_world?: Bool,
  requested_budget_opt: Option(Decimal),
  now: Time
) : Result((Db, DelegationRec, Option(WorldWorkspaceRec)), DelegateError)
  if current_depth >= max_delegation_depth
    return Error(DelDepthLimit(depth: current_depth, max_depth: max_delegation_depth))
  end
  role = try normalize_role(raw_role)
  prompt = raw_prompt.trim
  if prompt.empty?
    return Error(DelInvalidPrompt)
  end
  budget_usd = try compute_child_budget(parent_spent, parent_cfg.max_cost_usd, requested_budget_opt)
  child_cfg = build_child_config(parent_cfg, budget_usd)
  child_depth = current_depth + 1
  child_sid = "#{del_id}_sess"

  (db1, _p_taint) = try Taint.ensure_session(db0, parent_session_id, now).map_error(
    fn(te) DelSecurityErr(reason: te.to_text) end
  )
  (db2, child_taint) = try Taint.fork_session(db1, parent_session_id, child_sid, now).map_error(
    fn(te) DelSecurityErr(reason: te.to_text) end
  )
  inherited_taint? = Taint.session_tainted?(child_taint)

  # Read-only research children never need a writeable speculative worktree projection.
  use_world? = isolated_world? and (role != "research")
  (db3, world_id_opt, ws_opt) = if use_world?
    wid = "w_#{del_id}"
    gid = "g_#{wid}"
    principal = "del:#{parent_session_id}"
    exp = now + 3600.seconds
    (dg, _grant) = try Projection.issue_world_grant(
      db2,
      gid,
      principal,
      ["write", "verify"],
      128,
      now,
      exp
    ).map_error(fn(pe) DelProjErr(pe) end)
    (dw, _wr, ws_rec) = try Projection.open_isolated_world_with_files(
      dg,
      files,
      cmd,
      wid,
      gid,
      principal,
      ["world:#{wid}"],
      now,
      exp
    ).map_error(fn(pe) DelProjErr(pe) end)
    (dw, Some(wid), Some(ws_rec))
  else
    (db2, None, None)
  end

  (db4, _child_meta) = try Sessions.create_session(
    db3,
    child_sid,
    "delegate:#{role}:#{del_id}",
    child_cfg,
    world_id_opt,
    Some(parent_session_id),
    now
  ).map_error(fn(se) DelSessionErr(se) end)

  rec = DelegationRec(
    id: del_id,
    parent_session_id: parent_session_id,
    child_session_id: child_sid,
    role: role,
    prompt: prompt,
    budget_usd: budget_usd,
    world_id: world_id_opt,
    depth: child_depth,
    status: "running",
    summary: "",
    cost_usd: 0.to_decimal,
    tainted?: inherited_taint?,
    created_at: now,
    finished_at: None
  )
  meta = WriteMeta(
    principal: "mosh:delegate",
    action: "delegation_start",
    reason: "delegate #{del_id} role=#{role} parent=#{parent_session_id}",
    at: now
  )
  (db5, saved) = try Ledger.transact(
    db4,
    meta,
    "start delegation '#{del_id}'",
    Json.Object({
      "id": Json.String(del_id),
      "parent_session_id": Json.String(parent_session_id),
      "role": Json.String(role),
      "budget_usd": Json.String(budget_usd.to_text)
    }),
    fn(e) DelLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.delegations_table(), del_id, rec).map_error(
        fn(te) DelTableErr(te) end
      )
      Ok((t1, rec))
    end
  )
  Ok((db5, saved, ws_opt))
end

fn apply_completion(
  cur: DelegationRec,
  status: Text,
  summary: Text,
  cost_usd: Decimal,
  tainted?: Bool,
  now: Time
) : DelegationRec
  DelegationRec(
    id: cur.id,
    parent_session_id: cur.parent_session_id,
    child_session_id: cur.child_session_id,
    role: cur.role,
    prompt: cur.prompt,
    budget_usd: cur.budget_usd,
    world_id: cur.world_id,
    depth: cur.depth,
    status: status,
    summary: summary,
    cost_usd: cost_usd,
    tainted?: cur.tainted? or tainted?,
    created_at: cur.created_at,
    finished_at: Some(now)
  )
end

fn complete_delegation(
  db0: Db,
  id: Text,
  status: Text,
  summary: Text,
  cost_usd: Decimal,
  tainted?: Bool,
  now: Time
) : Result((Db, DelegationRec), DelegateError)
  cur_opt = try get_delegation(db0, id)
  cur = try cur_opt.or_fail(DelNotFound(id: id))
  next_rec = apply_completion(cur, status, summary, cost_usd, tainted?, now)
  meta = WriteMeta(
    principal: "mosh:delegate",
    action: "delegation_complete",
    reason: "complete #{id} status=#{status}",
    at: now
  )
  Ledger.transact(
    db0,
    meta,
    "complete delegation '#{id}'",
    Json.Object({
      "id": Json.String(id),
      "status": Json.String(status),
      "cost_usd": Json.String(cost_usd.to_text),
      "tainted": Json.Boolean(next_rec.tainted?)
    }),
    fn(e) DelLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.delegations_table(), id, next_rec).map_error(
        fn(te) DelTableErr(te) end
      )
      Ok((t1, next_rec))
    end
  )
end

fn complete_delegation_locked(
  files: Files,
  id: Text,
  status: Text,
  summary: Text,
  cost_usd: Decimal,
  tainted?: Bool,
  now: Time
) : Result(DelegationRec, DelegateError)
  meta = WriteMeta(
    principal: "mosh:delegate",
    action: "delegation_complete",
    reason: "locked complete #{id} status=#{status}",
    at: now
  )
  Ledger.transact_locked(
    files,
    Schema.state_file_path,
    Schema.schema(),
    meta,
    "complete delegation '#{id}'",
    Json.Object({"id": Json.String(id), "status": Json.String(status)}),
    fn(e) DelLedgerErr(e) end,
    fn(tx)
      cur_opt = try Table.tx_get(tx, Schema.delegations_table(), id).map_error(
        fn(te) DelTableErr(te) end
      )
      cur = try cur_opt.or_fail(DelNotFound(id: id))
      next_rec = apply_completion(cur, status, summary, cost_usd, tainted?, now)
      t1 = try Table.put(tx, Schema.delegations_table(), id, next_rec).map_error(
        fn(te) DelTableErr(te) end
      )
      Ok((t1, next_rec))
    end
  )
end

fn get_delegation(db: Db, id: Text) : Result(Option(DelegationRec), DelegateError)
  Table.get(Ledger.store(db), Schema.delegations_table(), id).map_error(fn(te) DelTableErr(te) end)
end

fn list_delegations(db: Db, parent_session_id: Text) : Result(List(DelegationRec), DelegateError)
  rows = try Table.lookup(
    Ledger.store(db),
    Schema.delegations_table(),
    Schema.delegations_by_parent_index(),
    parent_session_id
  ).map_error(fn(te) DelTableErr(te) end)
  Ok(rows.map(fn(p) p.1 end).sort_by(fn(d) d.id end))
end
