## Tier-1 Workspace Checkpoints (`/diff`, `/undo`):
## Stores pre-edit content & SHA-256 hashes in `.mosh/state.modb` and enforces strict
## external-edit refusal if a file on disk was modified externally since the checkpointed edit.
module Worlds.Checkpoint
expose CheckpointError(..),
to_text,
capture_checkpoint,
get_checkpoint,
list_session_checkpoints,
diff_checkpoint,
undo_checkpoint
use Context.Shaper
use Crypto
use Json
use Modb.Ledger{Db, LedgerError, WriteMeta}
use Modb.Table{TableError}
use Store.Schema
use Types{CheckpointRec}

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
    ExternalModificationDetected(path: p, expected_sha: e, actual_sha: a): "undo refused on '#{p}': file modified externally (expected sha256=#{e}, got #{a})"
  end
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
  meta = WriteMeta(
    principal: "mosh:checkpoint",
    action: "checkpoint_save",
    reason: "snapshot #{file_path} (#{id})",
    at: now
  )
  Ledger.transact(
    db0,
    meta,
    "checkpoint '#{id}'",
    Json.Object({"id": Json.String(id), "file": Json.String(file_path)}),
    fn(e) CpLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.checkpoints_table(), id, rec).map_error(
        fn(te) CpTableErr(te) end
      )
      Ok((t1, rec))
    end
  )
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

fn diff_checkpoint(db: Db, id: Text, files: Files) : Result(Text, CheckpointError)
  cp_opt = try get_checkpoint(db, id)
  cp = try cp_opt.or_fail(CheckpointNotFound(id: id))
  cur = case files.read_text(cp.file_path)
    Ok(txt): txt
    Error(fe): return Error(CpFileErr(fe.to_text))
  end
  cur_sha = Crypto.sha256(cur.bytes).to_hex
  clean_note = if cur_sha == cp.after_sha256
    "clean (matches post-edit sha)"
  else
    "MODIFIED EXTERNALLY (sha mismatch)"
  end
  delta = Shaper.line_diff_summary(cp.before_content, cur)
  Ok("checkpoint #{id} on #{cp.file_path}: #{delta} [#{clean_note}]")
end

## Restores pre-edit file content unless an external edit altered disk bytes since `after_sha256`.
fn undo_checkpoint(db: Db, id: Text, files: Files, force?: Bool, _now: Time) : Result(
  Text,
  CheckpointError
)
  cp_opt = try get_checkpoint(db, id)
  cp = try cp_opt.or_fail(CheckpointNotFound(id: id))
  cur = case files.read_text(cp.file_path)
    Ok(txt): txt
    Error(fe): return Error(CpFileErr(fe.to_text))
  end
  actual_sha = Crypto.sha256(cur.bytes).to_hex
  if not force? and actual_sha != cp.after_sha256
    return Error(
      ExternalModificationDetected(
        path: cp.file_path,
        expected_sha: cp.after_sha256,
        actual_sha: actual_sha
      )
    )
  end
  case files.write_text(cp.file_path, cp.before_content)
    Error(fe): Error(CpFileErr(fe.to_text))
    Ok(_): Ok("restored #{cp.file_path} to pre-edit checkpoint #{id} (sha=#{cp.before_sha256})")
  end
end
