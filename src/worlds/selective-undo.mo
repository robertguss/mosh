## Selective Undo / History Replay over `Modb.Replay`:
## Allows Mosh to exclude specific historical tool/session calls (`ExcludeSeqs`, `ExcludeWorld`,
## `StopBeforeSeq`), verify all schema invariants still hold, and adopt the clean timeline.
module Worlds.SelectiveUndo
expose ReplayBridgeError(..), to_text, record_action, undo_calls_selective
use Json
use Modb.Ledger{Db, WriteMeta}
use Modb.Replay

enum ReplayBridgeError
  ReplayErr(Replay.ReplayError)
end

fn to_text(err: ReplayBridgeError) : Text
  case err
    ReplayErr(e): e.to_text
  end
end

fn record_action(
  db: Db,
  rc: Replay.ReplayCatalog,
  principal: Text,
  action_name: Text,
  args: Json,
  reason: Text,
  now: Time
) : Result((Db, Json, Replay.CallRecord), ReplayBridgeError)
  meta = WriteMeta(principal: principal, action: action_name, reason: reason, at: now)
  Replay.execute(db, rc, meta, args).map_error(fn(e) ReplayErr(e) end)
end

## Simulates excluding `seqs_to_undo` and atomically commits the cleaned database state if valid.
fn undo_calls_selective(
  db0: Db,
  rc: Replay.ReplayCatalog,
  seqs_to_undo: List(Int),
  proposal_id: Text,
  reviewer: Text,
  now: Time
) : Result((Db, Replay.ReplayProposal), ReplayBridgeError)
  filter = Replay.ExcludeSeqs(seqs: seqs_to_undo)
  (db1, _prop) = try Replay.simulate_replay(
    db0,
    rc,
    filter,
    proposal_id,
    "selective undo seqs #{seqs_to_undo.map(fn(s) s.to_text end).join(",")}",
    reviewer,
    now
  ).map_error(fn(e) ReplayErr(e) end)

  admin_meta = WriteMeta(
    principal: reviewer,
    action: "replay_selective_undo",
    reason: "accept selective undo #{proposal_id}",
    at: now
  )
  Replay.accept_proposal(db1, proposal_id, admin_meta).map_error(fn(e) ReplayErr(e) end)
end
