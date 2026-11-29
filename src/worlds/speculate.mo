## Multi-Branch Parallel Speculative Execution Coordinator (`Worlds.Speculate`):
## Opens 2+ isolated `Worlds.Projection` worktree sandboxes per task, tracks each branch's
## verification pass/fail, unified diff summary, and cost in `mosh_speculations`, and
## atomically lands a selected winning branch while dropping sibling branches.
module Worlds.Speculate
expose SpecError(..),
to_text,
create_speculation,
get_speculation,
list_speculations,
update_branch_result,
update_branch_result_locked,
select_winner
use Command
use Json
use Modb.Ledger{Db, LedgerError, WriteMeta}
use Modb.Table{TableError}
use Modb.World
use Store.Schema
use Types{SpeculationBranchRec, SpeculationRec}
use Worlds.Projection{ProjectionError}

enum SpecError
  SpecLedgerErr(LedgerError)
  SpecTableErr(TableError)
  SpecProjErr(ProjectionError)
  SpecNotFound(id: Text)
  BranchNotFound(spec_id: Text, world_id: Text)
end

fn to_text(err: SpecError) : Text
  case err
    SpecLedgerErr(e): e.to_text
    SpecTableErr(e): e.to_text
    SpecProjErr(e): Projection.to_text(e)
    SpecNotFound(id: s): "speculation '#{s}' not found"
    BranchNotFound(spec_id: s, world_id: w): "branch '#{w}' not in speculation '#{s}'"
  end
end

fn sanitize_label(raw: Text) : Text
  clean = raw.trim.ascii_lowercase.replace(" ", "_").replace("/", "_")
  if clean.empty?: "branch" else: clean
end

## Creates an N-branch speculation experiment and materializes each branch's isolated world.
fn create_speculation(
  db0: Db,
  files: Files,
  cmd: Command,
  spec_id: Text,
  session_id: Text,
  prompt: Text,
  labels: List(Text),
  now: Time
) : Result((Db, SpeculationRec), SpecError)
  eff_labels = if labels.empty?
    ["approach_a", "approach_b"]
  else
    labels
  end
  exp = now + 3600.seconds
  var db = db0
  var branches = []
  for (idx, lbl) in eff_labels.enumerate
    clean_lbl = sanitize_label(lbl)
    wid = "#{spec_id}_#{idx + 1}_#{clean_lbl}"
    gid = "g_#{wid}"
    hint = if idx == 0
      "Branch A (#{lbl}): solve the task with a direct, minimal-diff implementation preserving existing patterns."
    else
      "Branch B (#{lbl}): explore an alternative clean architecture or edge-case-hardened design."
    end
    gp = try Projection.issue_world_grant(
      db,
      gid,
      "spec:#{session_id}",
      ["write", "verify"],
      128,
      now,
      exp
    ).map_error(fn(e) SpecProjErr(e) end)
    op = try Projection.open_isolated_world_with_files(
      gp.0,
      files,
      cmd,
      wid,
      gid,
      "spec:#{session_id}",
      ["world:#{wid}"],
      now,
      exp
    ).map_error(fn(e) SpecProjErr(e) end)
    db = op.0
    branches = branches.append(
      SpeculationBranchRec(
        world_id: wid,
        label: lbl,
        prompt_hint: hint,
        status: "ready",
        verify_passed?: false,
        diff_summary: "",
        spent_usd: 0.to_decimal,
        updated_at: now
      )
    )
  end

  rec = SpeculationRec(
    id: spec_id,
    session_id: session_id,
    prompt: prompt,
    branches: branches,
    winner_world_id: None,
    status: "open",
    created_at: now,
    updated_at: now
  )
  meta = WriteMeta(
    principal: "mosh:speculate",
    action: "speculate_create",
    reason: "open #{branches.size} speculative branches for #{session_id}",
    at: now
  )
  Ledger.transact(
    db,
    meta,
    "speculate '#{spec_id}'",
    Json.Object({"spec_id": Json.String(spec_id), "branches": Json.int(branches.size)}),
    fn(e) SpecLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.speculations_table(), spec_id, rec).map_error(
        fn(te) SpecTableErr(te) end
      )
      Ok((t1, rec))
    end
  )
end

fn get_speculation(db: Db, id: Text) : Result(Option(SpeculationRec), SpecError)
  Table.get(Ledger.store(db), Schema.speculations_table(), id).map_error(
    fn(te) SpecTableErr(te) end
  )
end

fn list_speculations(db: Db, session_id: Text) : Result(List(SpeculationRec), SpecError)
  rows = try Table.lookup(
    Ledger.store(db),
    Schema.speculations_table(),
    Schema.speculations_by_session_index(),
    session_id
  ).map_error(fn(te) SpecTableErr(te) end)
  Ok(rows.map(fn(p) p.1 end).sort_by(fn(s) s.id end))
end

fn update_branch_result(
  db0: Db,
  spec_id: Text,
  world_id: Text,
  status: Text,
  verify_passed?: Bool,
  diff_summary: Text,
  spent_usd: Decimal,
  now: Time
) : Result((Db, SpeculationRec), SpecError)
  cur_opt = try get_speculation(db0, spec_id)
  cur = try cur_opt.or_fail(SpecNotFound(id: spec_id))
  var found? = false
  var next_branches = []
  for b in cur.branches
    if b.world_id == world_id
      found? = true
      next_branches = next_branches.append(
        SpeculationBranchRec(
          world_id: b.world_id,
          label: b.label,
          prompt_hint: b.prompt_hint,
          status: status,
          verify_passed?: verify_passed?,
          diff_summary: diff_summary,
          spent_usd: spent_usd,
          updated_at: now
        )
      )
    else
      next_branches = next_branches.append(b)
    end
  end
  if not found?
    return Error(BranchNotFound(spec_id: spec_id, world_id: world_id))
  end
  next_rec = SpeculationRec(
    id: cur.id,
    session_id: cur.session_id,
    prompt: cur.prompt,
    branches: next_branches,
    winner_world_id: cur.winner_world_id,
    status: cur.status,
    created_at: cur.created_at,
    updated_at: now
  )
  meta = WriteMeta(
    principal: "mosh:speculate",
    action: "speculate_branch",
    reason: "update #{world_id} -> #{status}",
    at: now
  )
  Ledger.transact(
    db0,
    meta,
    "update branch #{world_id}",
    Json.Object({"world_id": Json.String(world_id), "status": Json.String(status)}),
    fn(e) SpecLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.speculations_table(), spec_id, next_rec).map_error(
        fn(te) SpecTableErr(te) end
      )
      Ok((t1, next_rec))
    end
  )
end

## Concurrent-safe advisory-locked branch update for parallel `mo serve` `/api/worlds/:id/run` workers.
fn update_branch_result_locked(
  files: Files,
  spec_id: Text,
  world_id: Text,
  status: Text,
  verify_passed?: Bool,
  diff_summary: Text,
  spent_usd: Decimal,
  now: Time
) : Result(SpeculationRec, SpecError)
  meta = WriteMeta(
    principal: "mosh:speculate",
    action: "speculate_branch",
    reason: "locked update #{world_id} -> #{status}",
    at: now
  )
  Ledger.transact_locked(
    files,
    Schema.state_file_path,
    Schema.schema(),
    meta,
    "update branch #{world_id}",
    Json.Object({"world_id": Json.String(world_id), "status": Json.String(status)}),
    fn(e) SpecLedgerErr(e) end,
    fn(tx)
      cur_opt = try Table.tx_get(tx, Schema.speculations_table(), spec_id).map_error(
        fn(te) SpecTableErr(te) end
      )
      cur = try cur_opt.or_fail(SpecNotFound(id: spec_id))
      var found? = false
      var next_branches = []
      for b in cur.branches
        if b.world_id == world_id
          found? = true
          next_branches = next_branches.append(
            SpeculationBranchRec(
              world_id: b.world_id,
              label: b.label,
              prompt_hint: b.prompt_hint,
              status: status,
              verify_passed?: verify_passed?,
              diff_summary: diff_summary,
              spent_usd: spent_usd,
              updated_at: now
            )
          )
        else
          next_branches = next_branches.append(b)
        end
      end
      if not found?
        return Error(BranchNotFound(spec_id: spec_id, world_id: world_id))
      end
      next_rec = SpeculationRec(
        id: cur.id,
        session_id: cur.session_id,
        prompt: cur.prompt,
        branches: next_branches,
        winner_world_id: cur.winner_world_id,
        status: cur.status,
        created_at: cur.created_at,
        updated_at: now
      )
      t1 = try Table.put(tx, Schema.speculations_table(), spec_id, next_rec).map_error(
        fn(te) SpecTableErr(te) end
      )
      Ok((t1, next_rec))
    end
  )
end

## Lands `winner_world_id` into main workspace (failing on external drift unless `force?`),
## drops all sibling branches, and marks the speculation `"landed"`.
fn select_winner(
  db0: Db,
  files: Files,
  cmd: Command,
  spec_id: Text,
  winner_world_id: Text,
  principal: Text,
  force?: Bool,
  now: Time
) : Result((Db, SpeculationRec, List(Text)), SpecError)
  cur_opt = try get_speculation(db0, spec_id)
  cur = try cur_opt.or_fail(SpecNotFound(id: spec_id))
  if not cur.branches.any?(fn(b) b.world_id == winner_world_id end)
    return Error(BranchNotFound(spec_id: spec_id, world_id: winner_world_id))
  end

  lp = try Projection.land_speculative_world_to_files(
    db0,
    files,
    cmd,
    World.catalog(),
    winner_world_id,
    principal,
    "speculate winner #{winner_world_id}",
    force?,
    now
  ).map_error(fn(e) SpecProjErr(e) end)
  var db = lp.0
  touched = lp.2

  var next_branches = []
  for b in cur.branches
    if b.world_id == winner_world_id
      next_branches = next_branches.append(
        SpeculationBranchRec(
          world_id: b.world_id,
          label: b.label,
          prompt_hint: b.prompt_hint,
          status: "landed",
          verify_passed?: b.verify_passed?,
          diff_summary: b.diff_summary,
          spent_usd: b.spent_usd,
          updated_at: now
        )
      )
    else
      case Projection.drop_speculative_world(db, cmd, b.world_id, principal, now)
        Ok(d_drop): db = d_drop
        Error(_): Unit
      end
      next_branches = next_branches.append(
        SpeculationBranchRec(
          world_id: b.world_id,
          label: b.label,
          prompt_hint: b.prompt_hint,
          status: "dropped",
          verify_passed?: b.verify_passed?,
          diff_summary: b.diff_summary,
          spent_usd: b.spent_usd,
          updated_at: now
        )
      )
    end
  end

  next_rec = SpeculationRec(
    id: cur.id,
    session_id: cur.session_id,
    prompt: cur.prompt,
    branches: next_branches,
    winner_world_id: Some(winner_world_id),
    status: "landed",
    created_at: cur.created_at,
    updated_at: now
  )
  meta = WriteMeta(
    principal: principal,
    action: "speculate_winner",
    reason: "landed #{winner_world_id}",
    at: now
  )
  Ledger.transact(
    db,
    meta,
    "land winner #{winner_world_id}",
    Json.Object({"spec_id": Json.String(spec_id), "winner": Json.String(winner_world_id)}),
    fn(e) SpecLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.speculations_table(), spec_id, next_rec).map_error(
        fn(te) SpecTableErr(te) end
      )
      Ok((t1, next_rec))
    end
  ).map(fn(p) (p.0, p.1, touched) end)
end
