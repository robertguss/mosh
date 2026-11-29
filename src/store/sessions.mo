## Mosh Session & Turn Event Persistence over `Modb.Ledger`, `Modb.Table`, and `Modb.Fts`.
module Store.Sessions
expose SessionStoreError(..),
to_text,
create_session,
get_session,
list_sessions,
update_session_config,
update_session_usage,
record_turn_event,
list_turn_events,
append_messages,
list_messages,
store_blob,
get_blob,
search_blobs,
save_folio,
list_folios,
save_fold_cursor,
get_fold_cursor
use Json
use Modb.Fts
use Modb.Ledger{Db, LedgerError, WriteMeta}
use Modb.Table{TableError}
use Store.Schema
use Types{
  CostBreakdown,
  FoldCursorRec,
  FolioEntry,
  OffloadedBlob,
  SessionConfig,
  SessionMessageRec,
  SessionMeta,
  SessionStatus,
  TokenUsage,
  TurnEvent,
  TurnMessage
}

enum SessionStoreError
  SessLedgerErr(LedgerError)
  SessTableErr(TableError)
  SessFtsErr(Fts.FtsError)
  SessionNotFound(id: Text)
end

fn to_text(err: SessionStoreError) : Text
  case err
    SessLedgerErr(e): e.to_text
    SessTableErr(e): e.to_text
    SessFtsErr(e): e.to_text
    SessionNotFound(id: s): "session '#{s}' not found"
  end
end

fn turn_key(session_id: Text, seq: Int) : Text
  "#{session_id}:#{seq.to_text.pad_left(10)}"
end

## Creates and persists a new coding session atomically in MoDB + `_modb_audit`.
fn create_session(
  db: Db,
  id: Text,
  title: Text,
  config: SessionConfig,
  world_id: Option(Text),
  parent_session_id: Option(Text),
  now: Time
) : Result((Db, SessionMeta), SessionStoreError)
  meta = WriteMeta(
    principal: "mosh:kernel",
    action: "session_create",
    reason: "create #{id}",
    at: now
  )
  rec = SessionMeta(
    id: id,
    title: title,
    config: config,
    status: Idle,
    world_id: world_id,
    parent_session_id: parent_session_id,
    total_input_tokens: 0,
    total_output_tokens: 0,
    total_cache_read_tokens: 0,
    total_cache_write_tokens: 0,
    total_cost_usd: 0.to_decimal,
    turn_count: 0,
    created_at: now,
    updated_at: now
  )
  Ledger.transact(
    db,
    meta,
    "create session '#{id}'",
    Json.Object({"id": Json.String(id), "title": Json.String(title)}),
    fn(e) SessLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.sessions_table(), id, rec)
      Ok((t1, rec))
    end
  )
end

fn get_session(db: Db, id: Text) : Result(Option(SessionMeta), SessionStoreError)
  Table.get(Ledger.store(db), Schema.sessions_table(), id).map_error(fn(e) SessTableErr(e) end)
end

fn list_sessions(db: Db) : Result(List(SessionMeta), SessionStoreError)
  rows = try Table.scan(Ledger.store(db), Schema.sessions_table(), None, None, 0).map_error(
    fn(e) SessTableErr(e) end
  )
  Ok(rows.map(fn(p) p.1 end))
end

## Atomically updates `SessionConfig` (provider, model_id, base_url, etc.) for an existing session.
fn update_session_config(db: Db, id: Text, next_config: SessionConfig, now: Time) : Result(
  (Db, SessionMeta),
  SessionStoreError
)
  meta = WriteMeta(
    principal: "mosh:kernel",
    action: "session_config",
    reason: "update config #{id} -> #{next_config.root_model.model_id}",
    at: now
  )
  Ledger.transact(
    db,
    meta,
    "config update '#{id}'",
    Json.Object({"id": Json.String(id), "model_id": Json.String(next_config.root_model.model_id)}),
    fn(e) SessLedgerErr(e) end,
    fn(tx)
      s_opt = try Table.tx_get(tx, Schema.sessions_table(), id)
      case s_opt
        None: Error(SessionNotFound(id: id))
        Some(cur):
          next_meta = SessionMeta(
            id: cur.id,
            title: cur.title,
            config: next_config,
            status: cur.status,
            world_id: cur.world_id,
            parent_session_id: cur.parent_session_id,
            total_input_tokens: cur.total_input_tokens,
            total_output_tokens: cur.total_output_tokens,
            total_cache_read_tokens: cur.total_cache_read_tokens,
            total_cache_write_tokens: cur.total_cache_write_tokens,
            total_cost_usd: cur.total_cost_usd,
            turn_count: cur.turn_count,
            created_at: cur.created_at,
            updated_at: now
          )
          t1 = try Table.put(tx, Schema.sessions_table(), id, next_meta)
          Ok((t1, next_meta))
      end
    end
  )
end

## Atomically updates session token/USD totals, status, and turn count.
fn update_session_usage(
  db: Db,
  id: Text,
  usage: TokenUsage,
  cost: CostBreakdown,
  next_status: SessionStatus,
  inc_turn?: Bool,
  now: Time
) : Result((Db, SessionMeta), SessionStoreError)
  meta = WriteMeta(
    principal: "mosh:kernel",
    action: "session_usage",
    reason: "update #{id}",
    at: now
  )
  Ledger.transact(
    db,
    meta,
    "usage update '#{id}'",
    Json.Object({"id": Json.String(id), "cost_usd": Json.String(cost.total_usd.to_text)}),
    fn(e) SessLedgerErr(e) end,
    fn(tx)
      s_opt = try Table.tx_get(tx, Schema.sessions_table(), id)
      case s_opt
        None: Error(SessionNotFound(id: id))
        Some(cur):
          next_turns = if inc_turn?: cur.turn_count + 1 else: cur.turn_count
          next_meta = SessionMeta(
            id: cur.id,
            title: cur.title,
            config: cur.config,
            status: next_status,
            world_id: cur.world_id,
            parent_session_id: cur.parent_session_id,
            total_input_tokens: cur.total_input_tokens + usage.input_tokens,
            total_output_tokens: cur.total_output_tokens + usage.output_tokens,
            total_cache_read_tokens: cur.total_cache_read_tokens + usage.cache_read_tokens,
            total_cache_write_tokens: cur.total_cache_write_tokens + usage.cache_write_tokens,
            total_cost_usd: cur.total_cost_usd + cost.total_usd,
            turn_count: next_turns,
            created_at: cur.created_at,
            updated_at: now
          )
          t1 = try Table.put(tx, Schema.sessions_table(), id, next_meta)
          Ok((t1, next_meta))
      end
    end
  )
end

## Appends one immutable `TurnEvent` into `mosh_turns` + audit log.
fn record_turn_event(db: Db, ev: TurnEvent) : Result(Db, SessionStoreError)
  meta = WriteMeta(
    principal: "mosh:kernel",
    action: "turn_event",
    reason: "#{ev.session_id} seq=#{ev.seq} kind=#{ev.kind}",
    at: ev.created_at
  )
  Ledger.transact(
    db,
    meta,
    "turn #{ev.kind} ##{ev.seq}",
    Json.Object({"session_id": Json.String(ev.session_id), "seq": Json.int(ev.seq)}),
    fn(e) SessLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.turns_table(), turn_key(ev.session_id, ev.seq), ev)
      Ok((t1, Unit))
    end
  ).map(fn(p) p.0 end)
end

fn list_turn_events(db: Db, session_id: Text) : Result(List(TurnEvent), SessionStoreError)
  rows = try Table.lookup(
    Ledger.store(db),
    Schema.turns_table(),
    Schema.turns_by_session_index(),
    session_id
  ).map_error(fn(e) SessTableErr(e) end)
  Ok(rows.map(fn(p) p.1 end))
end

fn msg_key(session_id: Text, seq: Int) : Text
  "#{session_id}:#{seq.to_text.pad_left(10)}"
end

## Atomically appends conversation `TurnMessage` records for durable multi-turn session history.
fn append_messages(db: Db, session_id: Text, msgs: List(TurnMessage), now: Time) : Result(
  Db,
  SessionStoreError
)
  if msgs.empty?
    return Ok(db)
  end
  existing = try Table.lookup(
    Ledger.store(db),
    Schema.messages_table(),
    Schema.messages_by_session_index(),
    session_id
  ).map_error(fn(e) SessTableErr(e) end)
  var next_seq = 1
  for p in existing
    if p.1.seq >= next_seq
      next_seq = p.1.seq + 1
    end
  end
  meta = WriteMeta(
    principal: "mosh:kernel",
    action: "append_messages",
    reason: "append #{msgs.size} msgs to #{session_id}",
    at: now
  )
  Ledger.transact(
    db,
    meta,
    "append #{msgs.size} messages '#{session_id}'",
    Json.Object({"session_id": Json.String(session_id), "count": Json.int(msgs.size)}),
    fn(e) SessLedgerErr(e) end,
    fn(tx)
      var t = tx
      var seq = next_seq
      for m in msgs
        rec = SessionMessageRec(session_id: session_id, seq: seq, msg: m, created_at: now)
        t = try Table.put(t, Schema.messages_table(), msg_key(session_id, seq), rec)
        seq += 1
      end
      Ok((t, Unit))
    end
  ).map(fn(p) p.0 end)
end

fn list_messages(db: Db, session_id: Text) : Result(List(SessionMessageRec), SessionStoreError)
  rows = try Table.lookup(
    Ledger.store(db),
    Schema.messages_table(),
    Schema.messages_by_session_index(),
    session_id
  ).map_error(fn(e) SessTableErr(e) end)
  Ok(rows.map(fn(p) p.1 end).sort_by(fn(r) r.seq end))
end

## Persists an offloaded large output (`OffloadedBlob`) AND indexes its content & outline in FTS5/BM25.
fn store_blob(db: Db, blob: OffloadedBlob) : Result(Db, SessionStoreError)
  meta = WriteMeta(
    principal: "mosh:shaper",
    action: "blob_offload",
    reason: "store #{blob.ref_id}",
    at: blob.created_at
  )
  doc = Fts.DocumentInput(
    doc_id: blob.ref_id,
    scope: blob.session_id,
    fields: [
      Fts.FieldInput(name: "tool", text: blob.tool_name, weight: 3),
      Fts.FieldInput(name: "outline", text: blob.outline, weight: 2),
      Fts.FieldInput(name: "content", text: blob.content, weight: 1)
    ]
  )
  Ledger.transact(
    db,
    meta,
    "store blob #{blob.ref_id}",
    Json.Object({"ref_id": Json.String(blob.ref_id), "bytes": Json.int(blob.byte_count)}),
    fn(e) SessLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.blobs_table(), blob.ref_id, blob)
      Fts.tx_index_document(t1, Schema.blobs_fts(), doc).map(fn(t2) (t2, Unit) end).map_error(
        fn(fe) SessFtsErr(fe) end
      )
    end
  ).map(fn(p) p.0 end)
end

fn get_blob(db: Db, ref_id: Text) : Result(Option(OffloadedBlob), SessionStoreError)
  Table.get(Ledger.store(db), Schema.blobs_table(), ref_id).map_error(fn(e) SessTableErr(e) end)
end

fn search_blobs(db: Db, session_id: Text, query_text: Text, limit: Int) : Result(
  List(Fts.SearchHit),
  SessionStoreError
)
  opts = Fts.SearchOptions(limit: limit, prefix_last_term?: true, required_scope: Some(session_id))
  Fts.search(Ledger.store(db), Schema.blobs_fts(), query_text, opts).map_error(
    fn(e) SessFtsErr(e) end
  )
end

fn save_folio(db: Db, folio: FolioEntry) : Result(Db, SessionStoreError)
  meta = WriteMeta(
    principal: "mosh:folio",
    action: "save_folio",
    reason: "fold #{folio.id}",
    at: folio.created_at
  )
  Ledger.transact(
    db,
    meta,
    "save folio #{folio.id}",
    Json.Object({"id": Json.String(folio.id)}),
    fn(e) SessLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.folios_table(), folio.id, folio)
      Ok((t1, Unit))
    end
  ).map(fn(p) p.0 end)
end

fn list_folios(db: Db, session_id: Text) : Result(List(FolioEntry), SessionStoreError)
  rows = try Table.lookup(
    Ledger.store(db),
    Schema.folios_table(),
    Schema.folios_by_session_index(),
    session_id
  ).map_error(fn(e) SessTableErr(e) end)
  Ok(rows.map(fn(p) p.1 end))
end

fn save_fold_cursor(db: Db, rec: FoldCursorRec, now: Time) : Result(Db, SessionStoreError)
  meta = WriteMeta(
    principal: "mosh:folio",
    action: "save_fold_cursor",
    reason: "fold cursor #{rec.session_id} msg<=#{rec.folded_up_to_msg_seq}",
    at: now
  )
  Ledger.transact(
    db,
    meta,
    "fold cursor #{rec.session_id}",
    Json.Object({
      "session_id": Json.String(rec.session_id),
      "msg_seq": Json.int(rec.folded_up_to_msg_seq)
    }),
    fn(e) SessLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.fold_cursors_table(), rec.session_id, rec)
      Ok((t1, Unit))
    end
  ).map(fn(p) p.0 end)
end

fn get_fold_cursor(db: Db, session_id: Text) : Result(Option(FoldCursorRec), SessionStoreError)
  Table.get(Ledger.store(db), Schema.fold_cursors_table(), session_id).map_error(
    fn(e) SessTableErr(e) end
  )
end
