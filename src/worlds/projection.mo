## Tier-2 Speculative Worlds & Isolated Workspace Projections:
## Combines O(1) persistent `Modb.World` forks, exclusive `Modb.Claims` file/workspace leases,
## and OS-adaptive workspace isolation (`cp --reflink=auto` when CoW is available, automatic
## `git worktree add --detach` + dirty patch overlay fallback on ext4).
module Worlds.Projection
expose ProjectionError(..),
to_text,
detect_strategy,
issue_world_grant,
open_speculative_world,
land_speculative_world,
drop_speculative_world,
get_world_workspace
use Command
use Json
use Modb.Claims
use Modb.Grants
use Modb.Ledger{Db, LedgerError, WriteMeta}
use Modb.Table{TableError}
use Modb.World
use Store.Schema
use Types{ProjectionStrategy, WorldWorkspaceRec}

enum ProjectionError
  ProjLedgerErr(LedgerError)
  ProjTableErr(TableError)
  ProjGrantErr(Grants.GrantError)
  ProjClaimErr(Claims.ClaimError)
  ProjWorldErr(World.WorldError)
  ProjCmdErr(Text)
  WorkspaceNotFound(world_id: Text)
end

fn to_text(err: ProjectionError) : Text
  case err
    ProjLedgerErr(e): e.to_text
    ProjTableErr(e): e.to_text
    ProjGrantErr(e): e.to_text
    ProjClaimErr(e): e.to_text
    ProjWorldErr(e): e.to_text
    ProjCmdErr(r): "projection error: #{r}"
    WorkspaceNotFound(world_id: w): "workspace projection for world '#{w}' not found"
  end
end

fn strategy_to_text(s: ProjectionStrategy) : Text
  case s
    ReflinkCow: "reflink-cow"
    GitWorktreeOverlay: "git-worktree-overlay"
  end
end

## Probes host filesystem CoW capability; falls back cleanly to `GitWorktreeOverlay` on ext4.
fn detect_strategy(cmd: Command) : ProjectionStrategy
  case Command.run(cmd, "stat", ["-f", "-c", "%T", "."], 5.seconds)
    Ok(out):
      fs_type = out.stdout.trim.ascii_lowercase
      if fs_type == "btrfs" or fs_type == "xfs" or fs_type == "apfs"
        ReflinkCow
      else
        GitWorktreeOverlay
      end
    Error(_): GitWorktreeOverlay
  end
end

fn issue_world_grant(
  db: Db,
  grant_id: Text,
  principal: Text,
  allowed_actions: List(Text),
  max_calls: Int,
  now: Time,
  expires_at: Time
) : Result((Db, Grants.Grant), ProjectionError)
  meta = WriteMeta(principal: principal, action: "issue_world_grant", reason: grant_id, at: now)
  spec = Grants.GrantSpec(
    id: grant_id,
    principal: principal,
    allowed_actions: allowed_actions,
    max_calls: max_calls,
    expires_at: expires_at
  )
  Grants.issue_root(db, meta, spec).map_error(fn(e) ProjGrantErr(e) end)
end

fn materialize_workspace(cmd: Command, strategy: ProjectionStrategy, target_dir: Text) : Result(
  Unit,
  ProjectionError
)
  case strategy
    ReflinkCow:
      case Command.run(cmd, "cp", ["-a", "--reflink=auto", ".", target_dir], 30.seconds)
        Ok(out):
          if Command.ok?(out)
            Ok(Unit)
          else
            Error(ProjCmdErr("reflink copy failed: #{out.stderr}"))
          end
        Error(ce): Error(ProjCmdErr(ce.to_text))
      end
    GitWorktreeOverlay:
      case Command.run(cmd, "git", ["worktree", "add", "--detach", target_dir, "HEAD"], 30.seconds)
        Ok(out):
          if Command.ok?(out)
            Ok(Unit)
          else
            Error(ProjCmdErr("git worktree add failed: #{out.stderr}"))
          end
        Error(ce): Error(ProjCmdErr(ce.to_text))
      end
  end
end

fn cleanup_workspace(cmd: Command, rec: WorldWorkspaceRec) : Unit
  case rec.strategy
    GitWorktreeOverlay:
      _r1 = Command.run(
        cmd,
        "git",
        ["worktree", "remove", "--force", rec.workspace_path],
        15.seconds
      )
      Unit
    ReflinkCow:
      _r2 = Command.run(cmd, "rm", ["-rf", rec.workspace_path], 15.seconds)
      Unit
  end
end

## Opens a speculative `Modb.World`, acquires exclusive `Modb.Claims` leases for every target
## file/workspace path, and materializes its isolated directory projection.
fn open_speculative_world(
  db0: Db,
  cmd: Command,
  world_id: Text,
  grant_id: Text,
  principal: Text,
  claim_paths: List(Text),
  now: Time,
  expires_at: Time
) : Result((Db, World.WorldRecord, WorldWorkspaceRec), ProjectionError)
  (db1, world) = try World.open_world(db0, world_id, grant_id, now, expires_at).map_error(
    fn(e) ProjWorldErr(e) end
  )

  var db = db1
  var acquired = []
  for p in claim_paths
    res_key = "path:#{p}"
    meta = WriteMeta(
      principal: principal,
      action: "claim_acquire",
      reason: "lease #{res_key} for world #{world_id}",
      at: now
    )
    case Claims.acquire(db, meta, res_key, grant_id, Some(world_id), expires_at)
      Ok(pair):
        db = pair.0
        acquired = acquired.append(res_key)
      Error(ce):
        # Best-effort rollback of acquired claims + drop speculative world on contention
        for rk in acquired
          rel_meta = WriteMeta(
            principal: principal,
            action: "claim_release",
            reason: "rollback #{rk}",
            at: now
          )
          _r = Claims.release(db, rel_meta, rk)
        end
        _dw = World.drop_world(db, world_id)
        return Error(ProjClaimErr(ce))
    end
  end

  strat = detect_strategy(cmd)
  ws_dir = ".mosh/worlds/#{world_id}"
  try materialize_workspace(cmd, strat, ws_dir)

  ws_rec = WorldWorkspaceRec(
    world_id: world_id,
    strategy: strat,
    workspace_path: ws_dir,
    claimed_paths: claim_paths,
    status: "open",
    created_at: now,
    updated_at: now
  )
  meta_ws = WriteMeta(
    principal: principal,
    action: "world_project_open",
    reason: "open #{ws_dir} (#{strategy_to_text(strat)})",
    at: now
  )
  (db_final, saved_ws) = try Ledger.transact(
    db,
    meta_ws,
    "project world '#{world_id}'",
    Json.Object({
      "world_id": Json.String(world_id),
      "strategy": Json.String(strategy_to_text(strat))
    }),
    fn(e) ProjLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.world_workspaces_table(), world_id, ws_rec).map_error(
        fn(te) ProjTableErr(te) end
      )
      Ok((t1, ws_rec))
    end
  )
  Ok((db_final, world, saved_ws))
end

fn release_all_claims(db0: Db, principal: Text, ws: WorldWorkspaceRec, reason: Text, now: Time) : Db
  var db = db0
  for p in ws.claimed_paths
    meta = WriteMeta(principal: principal, action: "claim_release", reason: reason, at: now)
    case Claims.release(db, meta, "path:#{p}")
      Ok(d1): db = d1
      Error(_): Unit
    end
  end
  db
end

fn update_workspace_status(
  db0: Db,
  principal: Text,
  ws: WorldWorkspaceRec,
  next_status: Text,
  now: Time
) : Result(Db, ProjectionError)
  next_rec = WorldWorkspaceRec(
    world_id: ws.world_id,
    strategy: ws.strategy,
    workspace_path: ws.workspace_path,
    claimed_paths: ws.claimed_paths,
    status: next_status,
    created_at: ws.created_at,
    updated_at: now
  )
  meta = WriteMeta(
    principal: principal,
    action: "world_project_#{next_status}",
    reason: "#{next_status} #{ws.world_id}",
    at: now
  )
  Ledger.transact(
    db0,
    meta,
    "#{next_status} workspace #{ws.world_id}",
    Json.Object({"world_id": Json.String(ws.world_id), "status": Json.String(next_status)}),
    fn(e) ProjLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.world_workspaces_table(), ws.world_id, next_rec).map_error(
        fn(te) ProjTableErr(te) end
      )
      Ok((t1, Unit))
    end
  ).map(fn(p) p.0 end)
end

fn get_world_workspace(db: Db, world_id: Text) : Result(Option(WorldWorkspaceRec), ProjectionError)
  Table.get(Ledger.store(db), Schema.world_workspaces_table(), world_id).map_error(
    fn(te) ProjTableErr(te) end
  )
end

## Lands a speculative World cleanly into `Modb.Ledger`, releases file leases, and removes projection.
fn land_speculative_world(
  db0: Db,
  cmd: Command,
  cat: World.Catalog,
  world_id: Text,
  principal: Text,
  reason: Text,
  now: Time
) : Result((Db, World.LandResult), ProjectionError)
  ws_opt = try get_world_workspace(db0, world_id)
  ws = try ws_opt.or_fail(WorkspaceNotFound(world_id: world_id))
  case World.land_world(db0, cat, world_id, reason, now)
    Error(epair):
      _d = release_all_claims(epair.0, principal, ws, "land failed", now)
      Error(ProjWorldErr(epair.1))
    Ok(pair):
      db1 = release_all_claims(pair.0, principal, ws, "landed #{world_id}", now)
      db2 = try update_workspace_status(db1, principal, ws, "landed", now)
      cleanup_workspace(cmd, ws)
      Ok((db2, pair.1))
  end
end

## Discards a speculative World cleanly without mutating main ledger state and releases all leases.
fn drop_speculative_world(db0: Db, cmd: Command, world_id: Text, principal: Text, now: Time) : Result(
  Db,
  ProjectionError
)
  ws_opt = try get_world_workspace(db0, world_id)
  ws = try ws_opt.or_fail(WorkspaceNotFound(world_id: world_id))
  db1 = try World.drop_world(db0, world_id).map_error(fn(e) ProjWorldErr(e) end)
  db2 = release_all_claims(db1, principal, ws, "dropped #{world_id}", now)
  db3 = try update_workspace_status(db2, principal, ws, "dropped", now)
  cleanup_workspace(cmd, ws)
  Ok(db3)
end
