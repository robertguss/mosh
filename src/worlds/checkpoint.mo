## Tier-1 Workspace Checkpoints (`/diff`, `/undo`):
## Stores pre-edit content & SHA-256 hashes in `.mosh/state.modb` (including `__ABSENT__` sentinels
## for file creation/deletion) and enforces strict external-edit refusal on SHA mismatch.
module Worlds.Checkpoint
expose CheckpointError(..),
absent_sentinel,
to_text,
capture_checkpoint,
capture_create_checkpoint,
capture_delete_checkpoint,
get_checkpoint,
list_session_checkpoints,
diff_checkpoint,
render_checkpoint_unified_diff,
undo_checkpoint
use Context.Shaper
use Crypto
use Json
use Modb.Ledger{Db, LedgerError, WriteMeta}
use Modb.Table{TableError}
use Store.Schema
use Types{CheckpointRec}

absent_sentinel = "__ABSENT__"

enum CheckpointError
  CpLedgerErr(LedgerError)
  CpTableErr(TableError)
  CpFileErr(Text)
  CheckpointNotFound(id: Text)
  ExternalModificationDetected(path: Text, expected_sha: Text, actual_sha: Text)
end

fn to_text(err: CheckpointError) : Text
  case err
    CpLedgerErr(e): e.to_text
    CpTableErr(e): e.to_text
    CpFileErr(r): "checkpoint file error: #{r}"
    CheckpointNotFound(id: s): "checkpoint '#{s}' not found"
    ExternalModificationDetected(path: p, expected_sha: e, actual_sha: a): "undo refused on '#{p}': file modified externally (expected #{e}, got #{a})"
  end
end

fn save_cp_rec(db0: Db, rec: CheckpointRec, action_tag: Text, now: Time) : Result(
  (Db, CheckpointRec),
  CheckpointError
)
  meta = WriteMeta(
    principal: "mosh:checkpoint",
    action: action_tag,
    reason: "snapshot #{rec.file_path} (#{rec.id})",
    at: now
  )
  Ledger.transact(
    db0,
    meta,
    "checkpoint '#{rec.id}'",
    Json.Object({"id": Json.String(rec.id), "file": Json.String(rec.file_path)}),
    fn(e) CpLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.checkpoints_table(), rec.id, rec).map_error(
        fn(te) CpTableErr(te) end
      )
      Ok((t1, rec))
    end
  )
end

fn capture_checkpoint(
  db0: Db,
  id: Text,
  session_id: Text,
  file_path: Text,
  before_content: Text,
  after_content: Text,
  now: Time
) : Result((Db, CheckpointRec), CheckpointError)
  rec = CheckpointRec(
    id: id,
    session_id: session_id,
    file_path: file_path,
    before_sha256: Crypto.sha256(before_content.bytes).to_hex,
    after_sha256: Crypto.sha256(after_content.bytes).to_hex,
    before_content: before_content,
    created_at: now
  )
  save_cp_rec(db0, rec, "checkpoint_save", now)
end

fn capture_create_checkpoint(
  db0: Db,
  id: Text,
  session_id: Text,
  file_path: Text,
  after_content: Text,
  now: Time
) : Result((Db, CheckpointRec), CheckpointError)
  rec = CheckpointRec(
    id: id,
    session_id: session_id,
    file_path: file_path,
    before_sha256: absent_sentinel,
    after_sha256: Crypto.sha256(after_content.bytes).to_hex,
    before_content: "",
    created_at: now
  )
  save_cp_rec(db0, rec, "checkpoint_create", now)
end

fn capture_delete_checkpoint(
  db0: Db,
  id: Text,
  session_id: Text,
  file_path: Text,
  before_content: Text,
  now: Time
) : Result((Db, CheckpointRec), CheckpointError)
  rec = CheckpointRec(
    id: id,
    session_id: session_id,
    file_path: file_path,
    before_sha256: Crypto.sha256(before_content.bytes).to_hex,
    after_sha256: absent_sentinel,
    before_content: before_content,
    created_at: now
  )
  save_cp_rec(db0, rec, "checkpoint_delete", now)
end

fn get_checkpoint(db: Db, id: Text) : Result(Option(CheckpointRec), CheckpointError)
  Table.get(Ledger.store(db), Schema.checkpoints_table(), id).map_error(fn(te) CpTableErr(te) end)
end

fn list_session_checkpoints(db: Db, session_id: Text) : Result(List(CheckpointRec), CheckpointError)
  rows = try Table.lookup(
    Ledger.store(db),
    Schema.checkpoints_table(),
    Schema.checkpoints_by_session_index(),
    session_id
  ).map_error(fn(te) CpTableErr(te) end)
  Ok(rows.map(fn(p) p.1 end).sort_by(fn(cp) cp.id end))
end

fn current_disk_state(files: Files, rel_path: Text) : Result(Option(Text), CheckpointError)
  if not files.exists?(rel_path)
    return Ok(None)
  end
  case files.read_text(rel_path)
    Ok(txt): Ok(Some(txt))
    Error(fe): Error(CpFileErr(fe.to_text))
  end
end

fn diff_checkpoint(db: Db, id: Text, files: Files) : Result(Text, CheckpointError)
  cp_opt = try get_checkpoint(db, id)
  cp = try cp_opt.or_fail(CheckpointNotFound(id: id))
  cur_opt = try current_disk_state(files, cp.file_path)
  (cur_txt, cur_sha) = case cur_opt
    Some(txt): (txt, Crypto.sha256(txt.bytes).to_hex)
    None: ("", absent_sentinel)
  end
  clean_note = if cur_sha == cp.after_sha256
    "clean (matches post-edit state)"
  else
    "MODIFIED EXTERNALLY (sha mismatch)"
  end
  delta = if cp.before_sha256 == absent_sentinel
    "created (#{cur_txt.lines.size} lines)"
  else if cp.after_sha256 == absent_sentinel
    "deleted (#{cp.before_content.lines.size} lines)"
  else
    Shaper.line_diff_summary(cp.before_content, cur_txt)
  end
  Ok("checkpoint #{id} on #{cp.file_path}: #{delta} [#{clean_note}]")
end

## Renders a unified-diff view between `before_content` and current disk bytes for `id`.
fn render_checkpoint_unified_diff(db: Db, id: Text, files: Files) : Result(Text, CheckpointError)
  cp_opt = try get_checkpoint(db, id)
  cp = try cp_opt.or_fail(CheckpointNotFound(id: id))
  cur_opt = try current_disk_state(files, cp.file_path)
  cur_txt = cur_opt or ""
  Ok(Shaper.compact_unified_diff(cp.file_path, cp.before_content, cur_txt, 160))
end

## Restores pre-edit workspace state unless an external edit altered disk bytes since `after_sha256`.
fn undo_checkpoint(db: Db, id: Text, files: Files, force?: Bool, _now: Time) : Result(
  Text,
  CheckpointError
)
  cp_opt = try get_checkpoint(db, id)
  cp = try cp_opt.or_fail(CheckpointNotFound(id: id))
  cur_opt = try current_disk_state(files, cp.file_path)
  actual_sha = case cur_opt
    Some(txt): Crypto.sha256(txt.bytes).to_hex
    None: absent_sentinel
  end
  if not force? and actual_sha != cp.after_sha256
    return Error(
      ExternalModificationDetected(
        path: cp.file_path,
        expected_sha: cp.after_sha256,
        actual_sha: actual_sha
      )
    )
  end
  if cp.before_sha256 == absent_sentinel
    if files.exists?(cp.file_path)
      case files.remove(cp.file_path)
        Error(fe): Error(CpFileErr(fe.to_text))
        Ok(_): Ok("removed created file #{cp.file_path} (undo checkpoint #{id})")
      end
    else
      Ok("created file #{cp.file_path} already absent (checkpoint #{id})")
    end
  else
    case files.write_text(cp.file_path, cp.before_content)
      Error(fe): Error(CpFileErr(fe.to_text))
      Ok(_): Ok("restored #{cp.file_path} to pre-edit checkpoint #{id} (sha=#{cp.before_sha256})")
    end
  end
end
