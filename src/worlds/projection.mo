## Tier-2 Speculative Worlds & Isolated Workspace Projections:
## Combines O(1) persistent `Modb.World` forks, exclusive `Modb.Claims` file/workspace leases,
## OS-adaptive workspace isolation (`cp --reflink=auto` or `git worktree add --detach`),
## dirty-tree SHA base snapshots (`.base.json`), unified diffing, and atomic verified Landing.
module Worlds.Projection
expose ProjectionError(..),
to_text,
detect_strategy,
issue_world_grant,
open_speculative_world,
open_isolated_world_with_files,
diff_speculative_world,
diff_speculative_world_ro,
land_speculative_world,
land_speculative_world_to_files,
drop_speculative_world,
get_world_workspace,
should_skip_rel_path
use Command
use Context.Shaper
use Crypto
use Json
use Modb.Claims
use Modb.Grants
use Modb.Ledger{Db, LedgerError, WriteMeta}
use Modb.Table{TableError}
use Modb.World
use Recon.Graph
use Security.Confinement
use Store.Schema
use Types{ProjectionStrategy, WorldWorkspaceRec}

enum ProjectionError
  ProjLedgerErr(LedgerError)
  ProjTableErr(TableError)
  ProjGrantErr(Grants.GrantError)
  ProjClaimErr(Claims.ClaimError)
  ProjWorldErr(World.WorldError)
  ProjCmdErr(Text)
  ProjConflict(reason: Text)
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
    ProjConflict(reason: r): "world landing conflict: #{r}"
    WorkspaceNotFound(world_id: w): "workspace projection for world '#{w}' not found"
  end
end

fn strategy_to_text(s: ProjectionStrategy) : Text
  case s
    ReflinkCow: "reflink-cow"
    GitWorktreeOverlay: "git-worktree-overlay"
  end
end

fn should_skip_dir_name?(name: Text) : Bool
  name.empty? or
    name == "." or
    name == ".." or
    name == ".git" or
    name == ".mosh" or
    name == "node_modules" or
    name == "target" or
    name == "dist" or
    name == "build" or
    name == "__pycache__" or
    name.starts_with?(".")
end

fn should_skip_rel_path(rel: Text) : Bool
  clean = rel.drop_prefix("./") or rel
  clean == ".git" or
    clean.starts_with?(".git/") or
    clean == ".mosh" or
    clean.starts_with?(".mosh/") or
    clean == "node_modules" or
    clean.starts_with?("node_modules/") or
    clean.contains?("/node_modules/") or
    clean == "target" or
    clean.starts_with?("target/") or
    clean == "tui/target" or
    clean.starts_with?("tui/target/") or
    clean == "dist" or
    clean.starts_with?("dist/") or
    clean == "build" or
    clean.starts_with?("build/") or
    clean == "__pycache__" or
    clean.contains?("/__pycache__/")
end

fn ensure_parent_dir(files: Files, path: Text) : Unit
  parts = path.split("/")
  if parts.size <= 1
    return Unit
  end
  var acc = ""
  limit = parts.size - 1
  for (i, seg) in parts.enumerate
    if i >= limit
      break
    end
    if not seg.empty? and seg != "."
      acc = if acc.empty?: seg else: "#{acc}/#{seg}"
      _mk = files.make_folder(acc)
    end
  end
  Unit
end

fn base_manifest_path(world_id: Text) : Text
  ".mosh/worlds/#{world_id}.base.json"
end

## Bounded BFS collecting `(rel_path, full_path)` files under `base_dir` while pruning heavy/ignored dirs.
fn collect_tree_files(files: Files, base_dir: Text, max_files: Int) : List((Text, Text))
  var queue = [""]
  var idx = 0
  var out = []
  while idx < queue.size and out.size < max_files
    rel_dir = case queue.get(idx)
      Some(d): d
      None: break
    end
    idx += 1
    scan_dir = if rel_dir.empty?: base_dir else: "#{base_dir}/#{rel_dir}"
    entries = case files.entries(scan_dir)
      Ok(es): es
      Error(_): []
    end
    for ent in entries
      rel = if rel_dir.empty?: ent.name else: "#{rel_dir}/#{ent.name}"
      full = if base_dir == ".": rel else: "#{base_dir}/#{rel}"
      case ent.kind
        Folder:
          if not should_skip_dir_name?(ent.name) and not should_skip_rel_path(rel)
            queue = queue.append(rel)
          end
        File:
          if not should_skip_rel_path(rel) and Confinement.resolve_under_workspace(rel) is Ok(_)
            out = out.append((rel, full))
          end
        Link: Unit
        Other: Unit
      end
      if out.size >= max_files
        break
      end
    end
  end
  out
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
      _r2 = Command.run(cmd, "rm", ["-rf", rec.workspace_path], 15.seconds)
      Unit
    ReflinkCow:
      _r3 = Command.run(cmd, "rm", ["-rf", rec.workspace_path], 15.seconds)
      Unit
  end
end

fn save_base_and_overlay(files: Files, world_id: Text, ws_dir: Text) : Unit
  var base_shas = {}
  for pair in collect_tree_files(files, ".", 2000)
    rel = pair.0
    case files.read_bytes(rel)
      Ok(raw):
        sha = Crypto.sha256(raw).to_hex
        base_shas = base_shas.set(rel, Json.String(sha))
        dst = "#{ws_dir}/#{rel}"
        dst_sha = case files.read_bytes(dst)
          Ok(existing): Crypto.sha256(existing).to_hex
          Error(_): ""
        end
        if dst_sha != sha
          ensure_parent_dir(files, dst)
          _w = files.write_bytes(dst, raw)
        end
      Error(_): Unit
    end
  end
  _mk = files.make_folder(".mosh/worlds")
  _wb = files.write_text(base_manifest_path(world_id), Json.Object(base_shas).to_text)
  Unit
end

fn acquire_claims_loop(
  db0: Db,
  world_id: Text,
  grant_id: Text,
  principal: Text,
  claim_paths: List(Text),
  now: Time,
  expires_at: Time
) : Result(Db, ProjectionError)
  var db = db0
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
  Ok(db)
end

fn persist_world_ws_rec(
  db: Db,
  world_id: Text,
  strat: ProjectionStrategy,
  ws_dir: Text,
  claim_paths: List(Text),
  principal: Text,
  now: Time
) : Result((Db, WorldWorkspaceRec), ProjectionError)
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
  Ledger.transact(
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
  db = try acquire_claims_loop(db1, world_id, grant_id, principal, claim_paths, now, expires_at)
  strat = detect_strategy(cmd)
  ws_dir = ".mosh/worlds/#{world_id}"
  try materialize_workspace(cmd, strat, ws_dir)
  (db_final, saved_ws) = try persist_world_ws_rec(
    db,
    world_id,
    strat,
    ws_dir,
    claim_paths,
    principal,
    now
  )
  Ok((db_final, world, saved_ws))
end

## Opens an isolated world workspace using `Files` overlay + `.base.json` SHA manifest
## (creating parent `.mosh/worlds` before worktree materialization, with directory fallback).
fn open_isolated_world_with_files(
  db0: Db,
  files: Files,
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
  db = try acquire_claims_loop(db1, world_id, grant_id, principal, claim_paths, now, expires_at)
  strat = detect_strategy(cmd)
  ws_dir = ".mosh/worlds/#{world_id}"
  _mk_parent = files.make_folder(".mosh/worlds")
  case materialize_workspace(cmd, strat, ws_dir)
    Ok(_): Unit
    Error(_):
      _mk_ws = files.make_folder(ws_dir)
      Unit
  end
  save_base_and_overlay(files, world_id, ws_dir)
  (db_final, saved_ws) = try persist_world_ws_rec(
    db,
    world_id,
    strat,
    ws_dir,
    claim_paths,
    principal,
    now
  )
  Ok((db_final, world, saved_ws))
end

fn load_base_shas(files: Files, world_id: Text) : Map(Text, Text)
  var out = {}
  p = base_manifest_path(world_id)
  if not files.exists?(p)
    return out
  end
  case files.read_text(p)
    Error(_): out
    Ok(raw):
      case Json.parse(raw)
        Error(_): out
        Ok(Json.Object(m)):
          for pair in m.entries
            case pair.1
              Json.String(s): out = out.set(pair.0, s)
              Json.Null | Json.Boolean(_) | Json.Number(_) | Json.Array(_) | Json.Object(_): Unit
            end
          end
          out
        Ok(Json.Null) | Ok(Json.Boolean(_)) | Ok(Json.Number(_)) | Ok(Json.String(_)) | Ok(
          Json.Array(_)
        ): out
      end
  end
end

fn scan_world_shas(files: Files, ws_dir: Text) : Map(Text, Text)
  var out = {}
  for pair in collect_tree_files(files, ws_dir, 2000)
    rel = pair.0
    full = pair.1
    case files.read_bytes(full)
      Ok(raw): out = out.set(rel, Crypto.sha256(raw).to_hex)
      Error(_): Unit
    end
  end
  out
end

fn collect_world_changes(files: Files, world_id: Text, ws_dir: Text) : (
  List(Text),
  List(Text),
  List(Text),
  Map(Text, Text)
)
  base_map = load_base_shas(files, world_id)
  world_map = scan_world_shas(files, ws_dir)
  var modified = []
  var created = []
  var deleted = []
  for pair in world_map.entries
    rel = pair.0
    w_sha = pair.1
    case base_map.get(rel)
      Some(b_sha):
        if w_sha != b_sha
          modified = modified.append(rel)
        end
      None: created = created.append(rel)
    end
  end
  for pair in base_map.entries
    rel = pair.0
    if not (world_map.get(rel) is Some(_))
      deleted = deleted.append(rel)
    end
  end
  (modified.sort, created.sort, deleted.sort, base_map)
end

## Computes an exact unified diff and file summary between a speculative world and its base.
fn diff_speculative_world(db: Db, files: Files, world_id: Text) : Result(
  (Text, Text),
  ProjectionError
)
  ws_opt = try get_world_workspace(db, world_id)
  ws = try ws_opt.or_fail(WorkspaceNotFound(world_id: world_id))
  (modified, created, deleted, _base_map) = collect_world_changes(
    files,
    world_id,
    ws.workspace_path
  )
  if modified.empty? and created.empty? and deleted.empty?
    return Ok(("no changes in world #{world_id}", ""))
  end
  summary = "M=#{modified.size} A=#{created.size} D=#{deleted.size}"
  var blocks = []
  for rel in modified
    old_t = case files.read_text(rel)
      Ok(t): t
      Error(_): ""
    end
    new_t = case files.read_text("#{ws.workspace_path}/#{rel}")
      Ok(t): t
      Error(_): ""
    end
    blocks = blocks.append(Shaper.compact_unified_diff(rel, old_t, new_t, 60))
  end
  for rel in created
    new_t = case files.read_text("#{ws.workspace_path}/#{rel}")
      Ok(t): t
      Error(_): ""
    end
    blocks = blocks.append(Shaper.compact_unified_diff(rel, "", new_t, 60))
  end
  for rel in deleted
    old_t = case files.read_text(rel)
      Ok(t): t
      Error(_): ""
    end
    blocks = blocks.append(Shaper.compact_unified_diff(rel, old_t, "", 40))
  end
  Ok((summary, blocks.join("\n\n")))
end

fn collect_tree_files_ro(rf: ReadFiles, base_dir: Text, max_files: Int) : List((Text, Text))
  var queue = [""]
  var idx = 0
  var out = []
  while idx < queue.size and out.size < max_files
    rel_dir = case queue.get(idx)
      Some(d): d
      None: break
    end
    idx += 1
    scan_dir = if rel_dir.empty?: base_dir else: "#{base_dir}/#{rel_dir}"
    entries = case rf.entries(scan_dir)
      Ok(es): es
      Error(_): []
    end
    for ent in entries
      rel = if rel_dir.empty?: ent.name else: "#{rel_dir}/#{ent.name}"
      full = if base_dir == ".": rel else: "#{base_dir}/#{rel}"
      case ent.kind
        Folder:
          if not should_skip_dir_name?(ent.name) and not should_skip_rel_path(rel)
            queue = queue.append(rel)
          end
        File:
          if not should_skip_rel_path(rel) and Confinement.resolve_under_workspace(rel) is Ok(_)
            out = out.append((rel, full))
          end
        Link: Unit
        Other: Unit
      end
      if out.size >= max_files
        break
      end
    end
  end
  out
end

## `ReadFiles`-only unified diff between a speculative world projection and its `.base.json` snapshot.
fn diff_speculative_world_ro(db: Db, rf: ReadFiles, world_id: Text) : Result(
  (Text, Text),
  ProjectionError
)
  ws_opt = try get_world_workspace(db, world_id)
  ws = try ws_opt.or_fail(WorkspaceNotFound(world_id: world_id))
  var base_map = {}
  p = base_manifest_path(world_id)
  if rf.exists?(p)
    case rf.read_text(p)
      Ok(raw):
        case Json.parse(raw)
          Ok(Json.Object(m)):
            for pair in m.entries
              case pair.1
                Json.String(s): base_map = base_map.set(pair.0, s)
                Json.Null | Json.Boolean(_) | Json.Number(_) | Json.Array(_) | Json.Object(_): Unit
              end
            end
          Ok(Json.Null) | Ok(Json.Boolean(_)) | Ok(Json.Number(_)) | Ok(Json.String(_)) | Ok(
            Json.Array(_)
          ) | Error(_): Unit
        end
      Error(_): Unit
    end
  end
  var world_map = {}
  for pair in collect_tree_files_ro(rf, ws.workspace_path, 2000)
    case rf.read_bytes(pair.1)
      Ok(raw): world_map = world_map.set(pair.0, Crypto.sha256(raw).to_hex)
      Error(_): Unit
    end
  end
  var modified = []
  var created = []
  var deleted = []
  for pair in world_map.entries
    case base_map.get(pair.0)
      Some(b_sha):
        if pair.1 != b_sha
          modified = modified.append(pair.0)
        end
      None: created = created.append(pair.0)
    end
  end
  for pair in base_map.entries
    if not (world_map.get(pair.0) is Some(_))
      deleted = deleted.append(pair.0)
    end
  end
  if modified.empty? and created.empty? and deleted.empty?
    return Ok(("no changes in world #{world_id}", ""))
  end
  summary = "M=#{modified.size} A=#{created.size} D=#{deleted.size}"
  var blocks = []
  for rel in modified.sort
    old_t = case rf.read_text(rel)
      Ok(t): t
      Error(_): ""
    end
    new_t = case rf.read_text("#{ws.workspace_path}/#{rel}")
      Ok(t): t
      Error(_): ""
    end
    blocks = blocks.append(Shaper.compact_unified_diff(rel, old_t, new_t, 60))
  end
  for rel in created.sort
    new_t = case rf.read_text("#{ws.workspace_path}/#{rel}")
      Ok(t): t
      Error(_): ""
    end
    blocks = blocks.append(Shaper.compact_unified_diff(rel, "", new_t, 60))
  end
  for rel in deleted.sort
    old_t = case rf.read_text(rel)
      Ok(t): t
      Error(_): ""
    end
    blocks = blocks.append(Shaper.compact_unified_diff(rel, old_t, "", 40))
  end
  Ok((summary, blocks.join("\n\n")))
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

fn apply_world_files_to_main(
  db0: Db,
  files: Files,
  cmd: Command,
  world_id: Text,
  ws: WorldWorkspaceRec,
  force?: Bool,
  now: Time
) : Result((Db, List(Text)), ProjectionError)
  (modified, created, deleted, base_map) = collect_world_changes(files, world_id, ws.workspace_path)
  if not force?
    for rel in modified
      expected = base_map.get(rel) or ""
      cur_sha = case files.read_bytes(rel)
        Ok(b): Crypto.sha256(b).to_hex
        Error(_): ""
      end
      if cur_sha != expected
        return Error(
          ProjConflict(reason: "'#{rel}' was modified in main workspace since world opened")
        )
      end
    end
    for rel in created
      if files.exists?(rel)
        return Error(ProjConflict(reason: "'#{rel}' already exists in main workspace"))
      end
    end
    for rel in deleted
      expected = base_map.get(rel) or ""
      if files.exists?(rel)
        cur_sha = case files.read_bytes(rel)
          Ok(b): Crypto.sha256(b).to_hex
          Error(_): ""
        end
        if cur_sha != expected
          return Error(ProjConflict(reason: "'#{rel}' changed externally before deletion landing"))
        end
      end
    end
  end

  var db = db0
  var touched = []
  for rel in modified
    src = "#{ws.workspace_path}/#{rel}"
    raw = try files.read_bytes(src).map_error(fn(fe) ProjCmdErr(fe.to_text) end)
    ensure_parent_dir(files, rel)
    _w = try files.write_bytes(rel, raw).map_error(fn(fe) ProjCmdErr(fe.to_text) end)
    db = case Graph.index_file(db, files, cmd, rel, now)
      Ok(p): p.0
      Error(_): db
    end
    touched = touched.append(rel)
  end
  for rel in created
    src = "#{ws.workspace_path}/#{rel}"
    raw = try files.read_bytes(src).map_error(fn(fe) ProjCmdErr(fe.to_text) end)
    ensure_parent_dir(files, rel)
    _w = try files.write_bytes(rel, raw).map_error(fn(fe) ProjCmdErr(fe.to_text) end)
    db = case Graph.index_file(db, files, cmd, rel, now)
      Ok(p): p.0
      Error(_): db
    end
    touched = touched.append(rel)
  end
  for rel in deleted
    if files.exists?(rel)
      _rm = try files.remove(rel).map_error(fn(fe) ProjCmdErr(fe.to_text) end)
      db = case Graph.remove_file(db, rel, now)
        Ok(d): d
        Error(_): db
      end
      touched = touched.append(rel)
    end
  end
  Ok((db, touched))
end

## Lands a speculative World cleanly into main disk files (verifying `.base.json` drift),
## updates `Recon.Graph`, lands `Modb.World`, releases leases, and cleans up the projection.
fn land_speculative_world_to_files(
  db0: Db,
  files: Files,
  cmd: Command,
  cat: World.Catalog,
  world_id: Text,
  principal: Text,
  reason: Text,
  force?: Bool,
  now: Time
) : Result((Db, World.LandResult, List(Text)), ProjectionError)
  ws_opt = try get_world_workspace(db0, world_id)
  ws = try ws_opt.or_fail(WorkspaceNotFound(world_id: world_id))
  (db_files, touched) = try apply_world_files_to_main(db0, files, cmd, world_id, ws, force?, now)
  case World.land_world(db_files, cat, world_id, reason, now)
    Error(epair):
      _d = release_all_claims(epair.0, principal, ws, "land failed", now)
      Error(ProjWorldErr(epair.1))
    Ok(pair):
      db1 = release_all_claims(pair.0, principal, ws, "landed #{world_id}", now)
      db2 = try update_workspace_status(db1, principal, ws, "landed", now)
      cleanup_workspace(cmd, ws)
      bp = base_manifest_path(world_id)
      if files.exists?(bp)
        _rmb = files.remove(bp)
      end
      Ok((db2, pair.1, touched))
  end
end

## Backwards-compatible `Modb.World` land + lease release + projection cleanup (Wave 3 tests).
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
