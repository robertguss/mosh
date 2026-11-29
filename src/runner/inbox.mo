## Durable `Queue`/`Steer` Session Inbox stored atomically in `.mosh/state.modb`.
## Claims `Steer` items ahead of `Queue` items by ascending `seq` so interrupts survive restarts.
module Runner.Inbox
expose InboxError(..),
to_text,
enqueue,
enqueue_locked,
list_pending,
claim_next_prioritized,
mark_delivered,
mark_failed
use Json
use Modb.Ledger{Db, LedgerError, WriteMeta}
use Modb.Table{TableError}
use Store.Schema
use Types{InboxItem, InboxKind, InboxStatus}

enum InboxError
  InboxLedgerErr(LedgerError)
  InboxTableErr(TableError)
  ItemNotFound(id: Text)
end

fn to_text(err: InboxError) : Text
  case err
    InboxLedgerErr(e): e.to_text
    InboxTableErr(e): e.to_text
    ItemNotFound(id: s): "inbox item '#{s}' not found"
  end
end

fn enqueue(
  db: Db,
  id: Text,
  session_id: Text,
  kind: InboxKind,
  sender: Text,
  body: Text,
  seq: Int,
  now: Time
) : Result((Db, InboxItem), InboxError)
  item = InboxItem(
    id: id,
    session_id: session_id,
    kind: kind,
    sender: sender,
    body: body,
    status: Pending,
    seq: seq,
    created_at: now,
    updated_at: now
  )
  meta = WriteMeta(principal: sender, action: "inbox_enqueue", reason: "enqueue #{id}", at: now)
  Ledger.transact(
    db,
    meta,
    "enqueue inbox '#{id}'",
    Json.Object({"id": Json.String(id), "session_id": Json.String(session_id)}),
    fn(e) InboxLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.inbox_table(), id, item)
      Ok((t1, item))
    end
  )
end

## Advisory-locked concurrent inbox enqueue (`POST /api/sessions/:id/inbox`) safe across workers.
fn enqueue_locked(
  files: Files,
  id: Text,
  session_id: Text,
  kind: InboxKind,
  sender: Text,
  body: Text,
  seq: Int,
  now: Time
) : Result(InboxItem, InboxError)
  item = InboxItem(
    id: id,
    session_id: session_id,
    kind: kind,
    sender: sender,
    body: body,
    status: Pending,
    seq: seq,
    created_at: now,
    updated_at: now
  )
  meta = WriteMeta(principal: sender, action: "inbox_enqueue", reason: "enqueue #{id}", at: now)
  Ledger.transact_locked(
    files,
    Schema.state_file_path,
    Schema.schema(),
    meta,
    "enqueue inbox '#{id}'",
    Json.Object({"id": Json.String(id), "session_id": Json.String(session_id)}),
    fn(e) InboxLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.inbox_table(), id, item)
      Ok((t1, item))
    end
  )
end

fn list_pending(db: Db, session_id: Text) : Result(List(InboxItem), InboxError)
  rows = try Table.lookup(
    Ledger.store(db),
    Schema.inbox_table(),
    Schema.inbox_by_session_index(),
    session_id
  ).map_error(fn(e) InboxTableErr(e) end)

  var steers = []
  var queues = []
  for pair in rows
    item = pair.1
    if item.status is Pending
      case item.kind
        Steer: steers = steers.append(item)
        Queue: queues = queues.append(item)
      end
    end
  end
  sorted_steers = steers.sort_by(fn(a) a.seq end)
  sorted_queues = queues.sort_by(fn(a) a.seq end)
  var combined = sorted_steers
  for q in sorted_queues
    combined = combined.append(q)
  end
  Ok(combined)
end

fn claim_next_prioritized(db: Db, session_id: Text, now: Time) : Result(
  (Db, Option(InboxItem)),
  InboxError
)
  pending = try list_pending(db, session_id)
  case pending.first
    None: Ok((db, None))
    Some(target):
      meta = WriteMeta(
        principal: "mosh:runner",
        action: "inbox_claim",
        reason: "claim #{target.id}",
        at: now
      )
      Ledger.transact(
        db,
        meta,
        "claim inbox '#{target.id}'",
        Json.Object({"id": Json.String(target.id)}),
        fn(e) InboxLedgerErr(e) end,
        fn(tx)
          cur_opt = try Table.tx_get(tx, Schema.inbox_table(), target.id)
          case cur_opt
            None: Ok((tx, None))
            Some(cur):
              claimed = InboxItem(
                id: cur.id,
                session_id: cur.session_id,
                kind: cur.kind,
                sender: cur.sender,
                body: cur.body,
                status: Claimed,
                seq: cur.seq,
                created_at: cur.created_at,
                updated_at: now
              )
              t1 = try Table.put(tx, Schema.inbox_table(), cur.id, claimed)
              Ok((t1, Some(claimed)))
          end
        end
      )
  end
end

fn update_status(db: Db, id: Text, next_status: InboxStatus, action: Text, now: Time) : Result(
  Db,
  InboxError
)
  meta = WriteMeta(principal: "mosh:runner", action: action, reason: "update #{id}", at: now)
  Ledger.transact(
    db,
    meta,
    "#{action} '#{id}'",
    Json.Object({"id": Json.String(id)}),
    fn(e) InboxLedgerErr(e) end,
    fn(tx)
      cur_opt = try Table.tx_get(tx, Schema.inbox_table(), id)
      case cur_opt
        None: Error(ItemNotFound(id: id))
        Some(cur):
          next_item = InboxItem(
            id: cur.id,
            session_id: cur.session_id,
            kind: cur.kind,
            sender: cur.sender,
            body: cur.body,
            status: next_status,
            seq: cur.seq,
            created_at: cur.created_at,
            updated_at: now
          )
          t1 = try Table.put(tx, Schema.inbox_table(), id, next_item)
          Ok((t1, Unit))
      end
    end
  ).map(fn(p) p.0 end)
end

fn mark_delivered(db: Db, id: Text, now: Time) : Result(Db, InboxError)
  update_status(db, id, Delivered, "inbox_delivered", now)
end

fn mark_failed(db: Db, id: Text, reason: Text, now: Time) : Result(Db, InboxError)
  update_status(db, id, InboxFailed(reason: reason), "inbox_failed", now)
end
