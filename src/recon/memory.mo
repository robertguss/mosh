## Verified Curated Repository Memory (`Decisions`, `Patterns`, `DeadEnds`):
## Persisted in MoDB `mosh_memory` + BM25 FTS with executable drift verification
## (`verify_memory_drift`) and precision-gated surfacing so stale/broken rules never mislead sessions.
module Recon.Memory
expose MemoryError(..),
to_text,
save_memory,
get_memory,
list_memories,
verify_memory_drift,
surface_relevant_memories
use Command
use Json
use Modb.Fts
use Modb.Ledger{Db, LedgerError, WriteMeta}
use Modb.Table{TableError}
use Store.Schema
use Types{VerifiedMemoryRec, memory_kind_to_text}

enum MemoryError
  MemLedgerErr(LedgerError)
  MemTableErr(TableError)
  MemFtsErr(Fts.FtsError)
  MemoryNotFound(id: Text)
end

fn to_text(err: MemoryError) : Text
  case err
    MemLedgerErr(e): e.to_text
    MemTableErr(e): e.to_text
    MemFtsErr(e): e.to_text
    MemoryNotFound(id: s): "memory '#{s}' not found"
  end
end

fn save_memory(db0: Db, rec: VerifiedMemoryRec) : Result((Db, VerifiedMemoryRec), MemoryError)
  meta = WriteMeta(
    principal: "mosh:memory",
    action: "memory_save",
    reason: "save #{rec.id}",
    at: rec.updated_at
  )
  fdoc = Fts.DocumentInput(
    doc_id: rec.id,
    scope: memory_kind_to_text(rec.kind),
    fields: [
      Fts.FieldInput(name: "title", text: rec.title, weight: 3),
      Fts.FieldInput(name: "paths", text: rec.linked_paths.join(" "), weight: 2),
      Fts.FieldInput(name: "body", text: rec.body, weight: 1)
    ]
  )
  Ledger.transact(
    db0,
    meta,
    "save memory '#{rec.id}'",
    Json.Object({"id": Json.String(rec.id), "title": Json.String(rec.title)}),
    fn(e) MemLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.memory_table(), rec.id, rec).map_error(
        fn(te) MemTableErr(te) end
      )
      t2 = try Fts.tx_index_document(t1, Schema.memory_fts(), fdoc).map_error(
        fn(fe) MemFtsErr(fe) end
      )
      Ok((t2, rec))
    end
  )
end

fn get_memory(db: Db, id: Text) : Result(Option(VerifiedMemoryRec), MemoryError)
  Table.get(Ledger.store(db), Schema.memory_table(), id).map_error(fn(e) MemTableErr(e) end)
end

fn list_memories(db: Db) : Result(List(VerifiedMemoryRec), MemoryError)
  rows = try Table.scan(Ledger.store(db), Schema.memory_table(), None, None, 0).map_error(
    fn(e) MemTableErr(e) end
  )
  Ok(rows.map(fn(p) p.1 end))
end

## Verifies that every linked path still exists and any attached executable check passes.
fn verify_memory_drift(db0: Db, mem_id: Text, files: Files, cmd: Command, now: Time) : Result(
  (Db, VerifiedMemoryRec),
  MemoryError
)
  rec_opt = try get_memory(db0, mem_id)
  rec = try rec_opt.or_fail(MemoryNotFound(id: mem_id))

  var reason_opt = None
  for p in rec.linked_paths
    if not files.exists?(p)
      reason_opt = Some("linked path missing: #{p}")
      break
    end
  end

  if reason_opt is None
    case rec.check_cmd
      Some(cmd_line):
        parts = cmd_line.trim.split(" ")
        prog = parts.first or ""
        cargs = parts.drop(1)
        if not prog.empty?
          case Command.run(cmd, prog, cargs, 30.seconds)
            Error(ce): reason_opt = Some("drift check failed to spawn '#{prog}': #{ce.to_text}")
            Ok(out):
              if not Command.ok?(out)
                reason_opt = Some("drift check exited #{out.status}: #{out.stderr}")
              end
          end
        end
      None: Unit
    end
  end

  drifted? = reason_opt is Some(_)
  next_conf = if drifted?
    0
  else
    rec.confidence_pct
  end
  updated = VerifiedMemoryRec(
    id: rec.id,
    kind: rec.kind,
    title: rec.title,
    body: rec.body,
    linked_paths: rec.linked_paths,
    check_cmd: rec.check_cmd,
    confidence_pct: next_conf,
    drifted?: drifted?,
    drift_reason: reason_opt,
    updated_at: now
  )
  save_memory(db0, updated)
end

## Precision-gated surfacing: returns non-drifted memories with confidence >= `min_confidence`
## whose linked paths intersect `touched_paths` or match FTS `query_text`.
fn surface_relevant_memories(
  db: Db,
  touched_paths: List(Text),
  query_text: Text,
  min_confidence: Int
) : Result(List(VerifiedMemoryRec), MemoryError)
  all = try list_memories(db)
  var fts_ids = Set.empty
  if not query_text.trim.empty?
    opts = Fts.SearchOptions(limit: 10, prefix_last_term?: true, required_scope: None)
    case Fts.search(Ledger.store(db), Schema.memory_fts(), query_text, opts)
      Ok(hits):
        for h in hits
          fts_ids = fts_ids.add(h.doc_id)
        end
      Error(_): Unit
    end
  end

  var out = []
  for m in all
    if m.drifted? or m.confidence_pct < min_confidence
      continue
    end
    path_match = m.linked_paths.any?(fn(lp) touched_paths.contains?(lp) end)
    fts_match = fts_ids.has?(m.id)
    if path_match or fts_match
      out = out.append(m)
    end
  end
  Ok(out)
end
