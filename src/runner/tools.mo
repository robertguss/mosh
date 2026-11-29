## Lean 9-Tool Execution Engine + Progressive Governance Discovery (`AGENTS.md` / `SKILL.md`):
## Enforces path confinement, Lethal Trifecta taint checks, CapSeal secret redaction,
## Tier-1 Checkpoints, Verified Memory, Speculative Worlds, Mo-RLM, and automatic `Context.Shaper` offloading.
module Runner.Tools
expose ToolDispatchOutcome(..),
tool_schemas_json,
tool_schemas_canonical_text,
discover_governance_files,
execute_tool_call,
execute_tool_call_with_context
use Command
use Context.Shaper
use Json
use Modb.Ledger{Db}
use Modb.Table
use Modb.World
use Recon.Graph
use Recon.Memory
use Recon.Orient
use Rlm.Engine
use Runner.SurgicalEdit{SurgicalEditOutcome}
use Security.Capseal
use Security.Confinement
use Store.Schema
use Store.Sessions
use Store.Taint
use Types{
  MemoryKind,
  SessionConfig,
  ToolCall,
  ToolResult,
  TurnEvent,
  VerifiedMemoryRec,
  empty_usage,
  memory_kind_to_text
}
use Uniforms.Registry
use Worlds.Checkpoint
use Worlds.Projection

enum ToolDispatchOutcome
  ToolCompleted(
    db: Db,
    result: ToolResult,
    tainted?: Bool,
    discovered_files: List(Text),
    next_seq: Int,
    rlm_cost_usd: Decimal
  )
end

fn make_tool_def(name: Text, desc: Text, props: Map(Text, Json), req: List(Text)) : Json
  var req_arr = []
  for r in req
    req_arr = req_arr.append(Json.String(r))
  end
  Json.Object({
    "name": Json.String(name),
    "description": Json.String(desc),
    "input_schema": Json.Object({
      "type": Json.String("object"),
      "properties": Json.Object(props),
      "required": Json.Array(req_arr)
    })
  })
end

## Stable ordered schema for Mosh's 9 surgical & reasoning tools (hashed by `CachePhysics`).
## Property names strictly obey Anthropic's `^[a-zA-Z0-9_.-]{1,64}$` constraint.
fn tool_schemas_json() : List(Json)
  str_arr = Json.Object({
    "type": Json.String("array"),
    "items": Json.Object({"type": Json.String("string")})
  })
  [
    make_tool_def(
      "orient",
      "Inspect workspace directory, file outline, PEEK map (mode=peek), reverse-caller impact (mode=impact), or BM25 symbol search (mode=search + query).",
      {
        "path": Json.Object({"type": Json.String("string")}),
        "mode": Json.Object({"type": Json.String("string")}),
        "query": Json.Object({"type": Json.String("string")})
      },
      ["path"]
    ),
    make_tool_def(
      "symbol",
      "Read bounded line slices (1-based start_line..end_line) from a workspace file.",
      {
        "path": Json.Object({"type": Json.String("string")}),
        "start_line": Json.Object({"type": Json.String("integer")}),
        "end_line": Json.Object({"type": Json.String("integer")})
      },
      ["path"]
    ),
    make_tool_def(
      "edit",
      "Replace an exact target snippet inside a workspace file, capture a Tier-1 undo checkpoint, and report line delta + impact footer.",
      {
        "path": Json.Object({"type": Json.String("string")}),
        "target": Json.Object({"type": Json.String("string")}),
        "replacement": Json.Object({"type": Json.String("string")}),
        "verify": Json.Object({"type": Json.String("boolean")})
      },
      ["path", "target", "replacement"]
    ),
    make_tool_def(
      "refactor",
      "Deterministically replace an exact symbol/text across multiple workspace files.",
      {
        "paths": str_arr,
        "target": Json.Object({"type": Json.String("string")}),
        "replacement": Json.Object({"type": Json.String("string")})
      },
      ["paths", "target", "replacement"]
    ),
    make_tool_def(
      "verify",
      "Run allowed verification command (`mo`, `cargo`, `npm`, `pytest`, `git`) inside workspace.",
      {"program": Json.Object({"type": Json.String("string")}), "args": str_arr},
      ["program", "args"]
    ),
    make_tool_def(
      "ctx_query",
      "Query offloaded blobs (mode=get|search), run read-only Mo analysis scripts (mode=script + script), or run budget-capped RLM sub-queries (mode=sub_lm + query + ref_id/context).",
      {
        "mode": Json.Object({"type": Json.String("string")}),
        "ref_id": Json.Object({"type": Json.String("string")}),
        "query": Json.Object({"type": Json.String("string")}),
        "script": Json.Object({"type": Json.String("string")}),
        "context": Json.Object({"type": Json.String("string")}),
        "start_line": Json.Object({"type": Json.String("integer")}),
        "end_line": Json.Object({"type": Json.String("integer")})
      },
      ["mode"]
    ),
    make_tool_def(
      "shell",
      "Run a confined shell command guarded by Lethal Trifecta taint and Confinement rules.",
      {
        "command": Json.Object({"type": Json.String("string")}),
        "network": Json.Object({"type": Json.String("boolean")})
      },
      ["command"]
    ),
    make_tool_def(
      "memory",
      "Search, save, or drift-verify curated repository memories (`decision`, `pattern`, `dead_end`) in MoDB FTS5.",
      {
        "action": Json.Object({"type": Json.String("string")}),
        "id": Json.Object({"type": Json.String("string")}),
        "kind": Json.Object({"type": Json.String("string")}),
        "title": Json.Object({"type": Json.String("string")}),
        "body": Json.Object({"type": Json.String("string")}),
        "query": Json.Object({"type": Json.String("string")}),
        "linked_paths": str_arr,
        "check_cmd": Json.Object({"type": Json.String("string")})
      },
      ["action"]
    ),
    make_tool_def(
      "world",
      "Manage Speculative Worlds & file leases (`list`, `open`, `land`, `drop`) or restore Tier-1 edit checkpoints (`undo`).",
      {
        "action": Json.Object({"type": Json.String("string")}),
        "world_id": Json.Object({"type": Json.String("string")}),
        "claim_paths": str_arr,
        "checkpoint_id": Json.Object({"type": Json.String("string")}),
        "reason": Json.Object({"type": Json.String("string")}),
        "force": Json.Object({"type": Json.String("boolean")})
      },
      ["action"]
    )
  ]
end

fn tool_schemas_canonical_text() : Text
  Json.Array(tool_schemas_json()).to_text
end

fn parent_dirs(rel_path: Text) : List(Text)
  parts = rel_path.split("/")
  var dirs = ["."]
  if parts.size <= 1
    return dirs
  end
  var acc = ""
  limit = parts.size - 1
  for (i, seg) in parts.enumerate
    if i >= limit
      break
    end
    acc = if acc.empty?
      seg
    else
      "#{acc}/#{seg}"
    end
    dirs = dirs.append(acc)
  end
  dirs
end

## Scans ancestor directories of `touched_path` for unseen `AGENTS.md` or `SKILL.md` files.
fn discover_governance_files(files: Files, touched_path: Text, already_loaded: List(Text)) : List(
  Text
)
  var found = []
  for d in parent_dirs(touched_path)
    for name in ["AGENTS.md", "SKILL.md"]
      cand = if d == "."
        name
      else
        "#{d}/#{name}"
      end
      if not already_loaded.contains?(cand) and not found.contains?(cand) and files.exists?(cand)
        found = found.append(cand)
      end
    end
  end
  found
end

fn append_ev(
  db: Db,
  session_id: Text,
  seq: Int,
  kind: Text,
  summary: Text,
  tainted?: Bool,
  now: Time
) : Db
  ev = TurnEvent(
    session_id: session_id,
    seq: seq,
    kind: kind,
    summary: summary,
    payload_json: "{}",
    tokens: empty_usage(),
    cost_usd: 0.to_decimal,
    tainted?: tainted?,
    created_at: now
  )
  case Sessions.record_turn_event(db, ev)
    Ok(next_db): next_db
    Error(_): db
  end
end

fn shape_and_record_with_cost(
  db0: Db,
  session_id: Text,
  seq0: Int,
  call: ToolCall,
  raw_text: Text,
  err?: Bool,
  tainted?: Bool,
  discovered: List(Text),
  rlm_cost_usd: Decimal,
  vault: Capseal.Vault,
  now: Time
) : ToolDispatchOutcome
  clean = Capseal.redact_secrets(vault, raw_text)
  shaped = Shaper.shape_output(
    session_id,
    seq0,
    call.name,
    clean,
    tainted?,
    Shaper.default_config(),
    now
  )
  var db = db0
  var seq = seq0
  var off_ref = None
  case shaped.offloaded
    Some(blob):
      off_ref = Some(blob.ref_id)
      case Sessions.store_blob(db, blob)
        Ok(d1): db = d1
        Error(_): Unit
      end
      db = append_ev(db, session_id, seq, "blob_offload", blob.ref_id, tainted?, now)
      seq += 1
    None: Unit
  end
  ev_kind = if err?
    "error"
  else
    "tool_result"
  end
  ev_summary = if err?
    clean
  else
    call.name
  end
  db = append_ev(db, session_id, seq, ev_kind, ev_summary, tainted?, now)
  seq += 1
  tr = ToolResult(
    call_id: call.id,
    name: call.name,
    output: shaped.inline_text,
    error?: err?,
    offload_ref: off_ref,
    tainted?: tainted?
  )
  ToolCompleted(
    db: db,
    result: tr,
    tainted?: tainted?,
    discovered_files: discovered,
    next_seq: seq,
    rlm_cost_usd: rlm_cost_usd
  )
end

fn shape_and_record(
  db0: Db,
  session_id: Text,
  seq0: Int,
  call: ToolCall,
  raw_text: Text,
  err?: Bool,
  tainted?: Bool,
  discovered: List(Text),
  vault: Capseal.Vault,
  now: Time
) : ToolDispatchOutcome
  shape_and_record_with_cost(
    db0,
    session_id,
    seq0,
    call,
    raw_text,
    err?,
    tainted?,
    discovered,
    0.to_decimal,
    vault,
    now
  )
end

fn count_occurrences(haystack: Text, needle: Text) : Int
  if needle.empty?
    return 0
  end
  haystack.split(needle).size - 1
end

fn json_text_list(obj: Json, key: Text) : List(Text)
  var out = []
  case obj.list_at(key)
    Some(items):
      for it in items
        case it
          Json.String(s): out = out.append(s)
          Json.Null: Unit
          Json.Boolean(_): Unit
          Json.Number(_): Unit
          Json.Array(_): Unit
          Json.Object(_): Unit
        end
      end
    None: Unit
  end
  out
end

fn slice_lines(text: Text, start_1: Int, end_1: Int) : Text
  all = text.lines
  if all.empty?
    return ""
  end
  lo = Int.max(1, start_1) - 1
  hi = if end_1 <= 0
    all.size
  else
    Int.min(all.size, end_1)
  end
  if lo >= hi
    return ""
  end
  var out = []
  for (idx, line) in all.enumerate
    if idx >= lo and idx < hi
      out = out.append("#{idx + 1}: #{line}")
    end
  end
  out.join("\n")
end

fn format_memory_row(m: VerifiedMemoryRec) : Text
  drift_tag = if m.drifted?
    " [DRIFTED: #{m.drift_reason or "unknown"}]"
  else
    ""
  end
  paths_txt = if m.linked_paths.empty?
    "none"
  else
    m.linked_paths.join(", ")
  end
  "- #{m.id} [#{memory_kind_to_text(m.kind)} conf=#{m.confidence_pct}%#{drift_tag}]: #{m.title} — #{m
    .body} (paths: #{paths_txt})"
end

fn dispatch_memory(
  db0: Db,
  session_id: Text,
  seq0: Int,
  call: ToolCall,
  args: Json,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  now: Time
) : ToolDispatchOutcome
  action = (args.text_at("action") or "search").trim.ascii_lowercase
  if action == "save"
    mid = (args.text_at("id") or "mem_#{session_id}_#{seq0}").trim
    title = (args.text_at("title") or "").trim
    body = (args.text_at("body") or "").trim
    if title.empty? or body.empty?
      return shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        "memory(action=save) requires non-empty title and body",
        true,
        false,
        [],
        vault,
        now
      )
    end
    k_raw = (args.text_at("kind") or "decision").trim.ascii_lowercase
    mkind = if k_raw == "pattern"
      MemPattern
    else if k_raw == "dead_end" or k_raw == "deadend"
      MemDeadEnd
    else
      MemDecision
    end
    paths = json_text_list(args, "linked_paths")
    chk_opt = case args.text_at("check_cmd")
      Some(c):
        ct = c.trim
        if ct.empty?: None else: Some(ct)
      None: None
    end
    rec = VerifiedMemoryRec(
      id: mid,
      kind: mkind,
      title: title,
      body: body,
      linked_paths: paths,
      check_cmd: chk_opt,
      confidence_pct: 90,
      drifted?: false,
      drift_reason: None,
      updated_at: now
    )
    case Memory.save_memory(db0, rec)
      Error(me): return shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        Memory.to_text(me),
        true,
        false,
        [],
        vault,
        now
      )
      Ok(pair):
        db1 = append_ev(pair.0, session_id, seq0, "memory_save", pair.1.id, false, now)
        return shape_and_record(
          db1,
          session_id,
          seq0 + 1,
          call,
          "saved #{format_memory_row(pair.1)}",
          false,
          false,
          [],
          vault,
          now
        )
    end
  else if action == "verify"
    mid = (args.text_at("id") or "").trim
    if mid.empty?
      return shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        "memory(action=verify) requires id",
        true,
        false,
        [],
        vault,
        now
      )
    end
    case Memory.verify_memory_drift(db0, mid, files, cmd, now)
      Error(me): return shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        Memory.to_text(me),
        true,
        false,
        [],
        vault,
        now
      )
      Ok(pair): return shape_and_record(
        pair.0,
        session_id,
        seq0,
        call,
        "verified #{format_memory_row(pair.1)}",
        false,
        false,
        [],
        vault,
        now
      )
    end
  else
    q = (args.text_at("query") or "").trim
    paths = json_text_list(args, "linked_paths")
    res = if q.empty? and paths.empty?
      Memory.list_memories(db0)
    else
      Memory.surface_relevant_memories(db0, paths, q, 50)
    end
    case res
      Error(me): return shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        Memory.to_text(me),
        true,
        false,
        [],
        vault,
        now
      )
      Ok(ms):
        var lines = []
        for m in ms
          lines = lines.append(format_memory_row(m))
        end
        out = if lines.empty?
          "no matching verified memories"
        else
          lines.join("\n")
        end
        return shape_and_record(db0, session_id, seq0, call, out, false, false, [], vault, now)
    end
  end
end

fn dispatch_world(
  db0: Db,
  session_id: Text,
  seq0: Int,
  call: ToolCall,
  args: Json,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  now: Time
) : ToolDispatchOutcome
  action = (args.text_at("action") or "list").trim.ascii_lowercase
  principal = "mosh:#{session_id}"
  if action == "open"
    wid = (args.text_at("world_id") or "w_#{session_id}_#{seq0}").trim
    claims = json_text_list(args, "claim_paths")
    grant_id = "grant_#{wid}"
    expires_at = now + 3600.seconds
    case Projection.issue_world_grant(
      db0,
      grant_id,
      principal,
      ["world:open", "path:lease"],
      32,
      now,
      expires_at
    )
      Error(pe): return shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        Projection.to_text(pe),
        true,
        false,
        [],
        vault,
        now
      )
      Ok(gpair):
        case Projection.open_speculative_world(
          gpair.0,
          cmd,
          wid,
          grant_id,
          principal,
          claims,
          now,
          expires_at
        )
          Error(pe): return shape_and_record(
            gpair.0,
            session_id,
            seq0,
            call,
            Projection.to_text(pe),
            true,
            false,
            [],
            vault,
            now
          )
          Ok(wp):
            ws = wp.2
            db1 = append_ev(wp.0, session_id, seq0, "world_open", ws.world_id, false, now)
            return shape_and_record(
              db1,
              session_id,
              seq0 + 1,
              call,
              "opened speculative world #{ws.world_id} at #{ws.workspace_path} (claims=#{ws
                .claimed_paths.join(", ")})",
              false,
              false,
              [],
              vault,
              now
            )
        end
    end
  else if action == "land"
    wid = (args.text_at("world_id") or "").trim
    if wid.empty?
      return shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        "world(action=land) requires world_id",
        true,
        false,
        [],
        vault,
        now
      )
    end
    reason = (args.text_at("reason") or "land #{wid}").trim
    case Projection.land_speculative_world(db0, cmd, World.catalog(), wid, principal, reason, now)
      Error(pe): shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        Projection.to_text(pe),
        true,
        false,
        [],
        vault,
        now
      )
      Ok(pair):
        db1 = append_ev(pair.0, session_id, seq0, "world_land", wid, false, now)
        shape_and_record(
          db1,
          session_id,
          seq0 + 1,
          call,
          "landed speculative world #{wid}",
          false,
          false,
          [],
          vault,
          now
        )
    end
  else if action == "drop"
    wid = (args.text_at("world_id") or "").trim
    if wid.empty?
      return shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        "world(action=drop) requires world_id",
        true,
        false,
        [],
        vault,
        now
      )
    end
    case Projection.drop_speculative_world(db0, cmd, wid, principal, now)
      Error(pe): shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        Projection.to_text(pe),
        true,
        false,
        [],
        vault,
        now
      )
      Ok(db1):
        db2 = append_ev(db1, session_id, seq0, "world_drop", wid, false, now)
        shape_and_record(
          db2,
          session_id,
          seq0 + 1,
          call,
          "dropped speculative world #{wid}",
          false,
          false,
          [],
          vault,
          now
        )
    end
  else if action == "undo"
    raw_cp = (args.text_at("checkpoint_id") or "").trim
    force? = args.bool_at("force") or (args.bool_at("force?") or false)
    cp_id = if raw_cp.empty?
      case Checkpoint.list_session_checkpoints(db0, session_id)
        Error(ce): return shape_and_record(
          db0,
          session_id,
          seq0,
          call,
          Checkpoint.to_text(ce),
          true,
          false,
          [],
          vault,
          now
        )
        Ok(cps):
          case cps.last
            Some(cp): cp.id
            None: return shape_and_record(
              db0,
              session_id,
              seq0,
              call,
              "no checkpoints found for session '#{session_id}'",
              true,
              false,
              [],
              vault,
              now
            )
          end
      end
    else
      raw_cp
    end
    case Checkpoint.undo_checkpoint(db0, cp_id, files, force?, now)
      Error(ce): shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        Checkpoint.to_text(ce),
        true,
        false,
        [],
        vault,
        now
      )
      Ok(msg):
        db1 = append_ev(db0, session_id, seq0, "undo", cp_id, false, now)
        shape_and_record(db1, session_id, seq0 + 1, call, msg, false, false, [], vault, now)
    end
  else
    case Table.scan(Ledger.store(db0), Schema.world_workspaces_table(), None, None, 0)
      Error(te): shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        te.to_text,
        true,
        false,
        [],
        vault,
        now
      )
      Ok(rows):
        var lines = []
        for p in rows
          w = p.1
          lines = lines.append(
            "- #{w.world_id} [#{w.status}] dir=#{w.workspace_path} claims=#{w.claimed_paths.join(
              ", "
            )}"
          )
        end
        out = if lines.empty?
          "no speculative worlds recorded"
        else
          lines.join("\n")
        end
        shape_and_record(db0, session_id, seq0, call, out, false, false, [], vault, now)
    end
  end
end

fn dispatch_orient_search(
  db0: Db,
  session_id: Text,
  seq0: Int,
  call: ToolCall,
  args: Json,
  vault: Capseal.Vault,
  now: Time
) : ToolDispatchOutcome
  q = (args.text_at("query") or "").trim
  if q.empty?
    return shape_and_record(
      db0,
      session_id,
      seq0,
      call,
      "orient(mode=search) requires non-empty query",
      true,
      false,
      [],
      vault,
      now
    )
  end
  case Graph.search_symbols(db0, q, 15)
    Error(re): shape_and_record(
      db0,
      session_id,
      seq0,
      call,
      Graph.to_text(re),
      true,
      false,
      [],
      vault,
      now
    )
    Ok(hits):
      var lines = []
      for h in hits
        line = case Table.get(Ledger.store(db0), Schema.code_symbols_table(), h.doc_id)
          Ok(sym_opt):
            case sym_opt
              Some(sym): "#{sym.file_path}:#{sym.start_line} [#{sym.kind}] #{sym.signature} (score=#{h
                .score})"
              None: "#{h.doc_id} (score=#{h.score}, terms=#{h.matched_terms.join(", ")})"
            end
          Error(_): "#{h.doc_id} (score=#{h.score})"
        end
        lines = lines.append(line)
      end
      out = if lines.empty?
        "no indexed symbols matched '#{q}'"
      else
        lines.join("\n")
      end
      shape_and_record(db0, session_id, seq0, call, out, false, false, [], vault, now)
  end
end

fn dispatch_orient(
  db0: Db,
  session_id: Text,
  seq0: Int,
  call: ToolCall,
  args: Json,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  seen_governance: List(Text),
  now: Time
) : ToolDispatchOutcome
  raw_path = args.text_at("path") or "."
  mode = (args.text_at("mode") or "list").trim.ascii_lowercase
  if mode == "peek"
    uniforms = Registry.detect_uniforms(files, cmd)
    peek_txt = Orient.build_peek_map(db0, uniforms, 20)
    return shape_and_record(db0, session_id, seq0, call, peek_txt, false, false, [], vault, now)
  end
  if mode == "search"
    return dispatch_orient_search(db0, session_id, seq0, call, args, vault, now)
  end

  case Confinement.resolve_under_workspace(raw_path)
    Error(ce): shape_and_record(
      db0,
      session_id,
      seq0,
      call,
      Confinement.to_text(ce),
      true,
      false,
      [],
      vault,
      now
    )
    Ok(rel):
      discovered = discover_governance_files(files, rel, seen_governance)
      if mode == "impact"
        return case Graph.impact_for_file(db0, rel)
          Error(re): shape_and_record(
            db0,
            session_id,
            seq0,
            call,
            Graph.to_text(re),
            true,
            false,
            discovered,
            vault,
            now
          )
          Ok(rep):
            txt = SurgicalEdit.format_impact_footer("impact #{rel}", rep, [])
            shape_and_record(db0, session_id, seq0, call, txt, false, false, discovered, vault, now)
        end
      end
      target = if rel == "."
        "."
      else
        rel
      end
      case files.list(target)
        Ok(entries):
          listed = entries.join("\n")
          shape_and_record(
            db0,
            session_id,
            seq0,
            call,
            "entries(#{rel}):\n#{listed}",
            false,
            false,
            discovered,
            vault,
            now
          )
        Error(_):
          case files.read_text(rel)
            Ok(content):
              outline = Shaper.extract_outline(content, 40)
              shape_and_record(
                db0,
                session_id,
                seq0,
                call,
                "outline(#{rel}, #{content.lines.size} lines):\n#{outline}",
                false,
                false,
                discovered,
                vault,
                now
              )
            Error(fe): shape_and_record(
              db0,
              session_id,
              seq0,
              call,
              "orient error: #{fe.to_text}",
              true,
              false,
              discovered,
              vault,
              now
            )
          end
      end
  end
end

fn dispatch_tool_internal(
  db0: Db,
  session_id: Text,
  seq0: Int,
  call: ToolCall,
  files: Files,
  cmd: Command,
  net_opt: Option(Network),
  cfg_opt: Option(SessionConfig),
  spent_rlm_usd: Decimal,
  vault: Capseal.Vault,
  seen_governance: List(Text),
  now: Time
) : ToolDispatchOutcome
  args = case Json.parse(call.arguments_json)
    Ok(v): v
    Error(_): Json.Object({})
  end

  if call.name == "orient"
    return dispatch_orient(
      db0,
      session_id,
      seq0,
      call,
      args,
      files,
      cmd,
      vault,
      seen_governance,
      now
    )
  else if call.name == "symbol"
    raw_path = args.text_at("path") or ""
    case Confinement.resolve_under_workspace(raw_path)
      Error(ce): return shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        Confinement.to_text(ce),
        true,
        false,
        [],
        vault,
        now
      )
      Ok(rel):
        discovered = discover_governance_files(files, rel, seen_governance)
        case files.read_text(rel)
          Error(fe): return shape_and_record(
            db0,
            session_id,
            seq0,
            call,
            "read error: #{fe.to_text}",
            true,
            false,
            discovered,
            vault,
            now
          )
          Ok(content):
            s_line = args.int_at("start_line") or 1
            e_line = args.int_at("end_line") or (s_line + 80)
            sliced = slice_lines(content, s_line, e_line)
            return shape_and_record(
              db0,
              session_id,
              seq0,
              call,
              "#{rel} L#{s_line}..L#{e_line}:\n#{sliced}",
              false,
              false,
              discovered,
              vault,
              now
            )
        end
    end
  else if call.name == "edit"
    raw_path = args.text_at("path") or ""
    target = args.text_at("target") or ""
    repl = args.text_at("replacement") or ""
    verify? = args.bool_at("verify") or (args.bool_at("verify?") or false)
    case Confinement.resolve_under_workspace(raw_path)
      Error(ce): return shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        Confinement.to_text(ce),
        true,
        false,
        [],
        vault,
        now
      )
      Ok(rel):
        discovered = discover_governance_files(files, rel, seen_governance)
        cp_id = "cp_#{session_id}_#{seq0.to_text.pad_left(10)}"
        case SurgicalEdit.apply_surgical_edit_with_checkpoint(
          db0,
          session_id,
          cp_id,
          files,
          cmd,
          rel,
          target,
          repl,
          verify?,
          now
        )
          SurgicalRejected(db: db_err, reason: msg): return shape_and_record(
            db_err,
            session_id,
            seq0,
            call,
            msg,
            true,
            false,
            discovered,
            vault,
            now
          )
          SurgicalEdited(db: db_ed, summary_with_footer: footer, verify_passed?: v_ok):
            db1 = append_ev(db_ed, session_id, seq0, "edit", rel, false, now)
            return shape_and_record(
              db1,
              session_id,
              seq0 + 1,
              call,
              footer,
              not v_ok,
              false,
              discovered,
              vault,
              now
            )
        end
    end
  else if call.name == "refactor"
    paths = json_text_list(args, "paths")
    target = args.text_at("target") or ""
    repl = args.text_at("replacement") or ""
    if target.empty? or paths.empty?
      return shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        "refactor requires non-empty paths and target",
        true,
        false,
        [],
        vault,
        now
      )
    end
    var db = db0
    var seq = seq0
    var summaries = []
    var discovered_all = []
    for raw_p in paths
      case Confinement.resolve_under_workspace(raw_p)
        Error(ce): return shape_and_record(
          db,
          session_id,
          seq,
          call,
          Confinement.to_text(ce),
          true,
          false,
          discovered_all,
          vault,
          now
        )
        Ok(rel):
          for d in discover_governance_files(files, rel, seen_governance)
            if not discovered_all.contains?(d)
              discovered_all = discovered_all.append(d)
            end
          end
          case files.read_text(rel)
            Ok(old_txt):
              if count_occurrences(old_txt, target) > 0
                new_txt = old_txt.replace(target, repl)
                case files.write_text(rel, new_txt)
                  Ok(_):
                    db = append_ev(db, session_id, seq, "edit", rel, false, now)
                    seq += 1
                    summaries = summaries.append(
                      "#{rel}: #{Shaper.line_diff_summary(old_txt, new_txt)}"
                    )
                  Error(fe): return shape_and_record(
                    db,
                    session_id,
                    seq,
                    call,
                    "refactor write error on #{rel}: #{fe.to_text}",
                    true,
                    false,
                    discovered_all,
                    vault,
                    now
                  )
                end
              end
            Error(fe): return shape_and_record(
              db,
              session_id,
              seq,
              call,
              "refactor read error on #{rel}: #{fe.to_text}",
              true,
              false,
              discovered_all,
              vault,
              now
            )
          end
      end
    end
    msg = if summaries.empty?
      "refactor matched 0 occurrences across #{paths.size} files"
    else
      diff_block = Shaper.compact_unified_diff(paths.first or "refactor", target, repl, 16)
      "refactored #{summaries.size} files:\n#{summaries.join("\n")}\n#{diff_block}"
    end
    return shape_and_record(
      db,
      session_id,
      seq,
      call,
      msg,
      false,
      false,
      discovered_all,
      vault,
      now
    )
  else if call.name == "verify"
    prog = args.text_at("program") or "mo"
    cargs = json_text_list(args, "args")
    if prog != "mo" and prog != "cargo" and prog != "npm" and prog != "pytest" and prog != "git"
      return shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        "verify blocked: program '#{prog}' is not in verify allowlist (mo, cargo, npm, pytest, git)",
        true,
        false,
        [],
        vault,
        now
      )
    end
    case Command.run(cmd, prog, cargs, 120.seconds)
      Error(ce): return shape_and_record(
        db0,
        session_id,
        seq0,
        call,
        "verify command error: #{ce.to_text}",
        true,
        false,
        [],
        vault,
        now
      )
      Ok(out):
        ok? = Command.ok?(out)
        summary_cmd = "#{prog} #{cargs.join(" ")}"
        ev_k = if ok?
          "verify_pass"
        else
          "error"
        end
        db1 = append_ev(db0, session_id, seq0, ev_k, summary_cmd, false, now)
        rendered = "exit=#{out.status}\n#{out.stdout}\n#{out.stderr}".trim
        return shape_and_record(
          db1,
          session_id,
          seq0 + 1,
          call,
          rendered,
          not ok?,
          false,
          [],
          vault,
          now
        )
    end
  else if call.name == "ctx_query"
    mode = (args.text_at("mode") or "get").trim.ascii_lowercase
    if mode == "search"
      q = args.text_at("query") or ""
      case Sessions.search_blobs(db0, session_id, q, 10)
        Error(se): return shape_and_record(
          db0,
          session_id,
          seq0,
          call,
          Sessions.to_text(se),
          true,
          false,
          [],
          vault,
          now
        )
        Ok(hits):
          var lines = []
          for h in hits
            lines = lines.append(
              "#{h.doc_id} (score=#{h.score}, terms=#{h.matched_terms.join(", ")})"
            )
          end
          out = if lines.empty?
            "no matches in session blobs for '#{q}'"
          else
            lines.join("\n")
          end
          return shape_and_record(db0, session_id, seq0, call, out, false, false, [], vault, now)
      end
    else if mode == "script"
      script_src = args.text_at("script") or ""
      if script_src.trim.empty?
        return shape_and_record(
          db0,
          session_id,
          seq0,
          call,
          "ctx_query(mode=script) requires non-empty script source",
          true,
          false,
          [],
          vault,
          now
        )
      end
      _mk = files.make_folder(".mosh/tmp")
      tmp_path = ".mosh/tmp/rlm_#{session_id}_#{seq0}.mo"
      case Engine.run_ctx_query_script(files, cmd, tmp_path, script_src, 1000000, 15)
        Ok(out): return shape_and_record(
          db0,
          session_id,
          seq0,
          call,
          out,
          false,
          false,
          [],
          vault,
          now
        )
        Error(re): return shape_and_record(
          db0,
          session_id,
          seq0,
          call,
          Engine.to_text(re),
          true,
          false,
          [],
          vault,
          now
        )
      end
    else if mode == "sub_lm"
      q = (args.text_at("query") or "").trim
      if q.empty?
        return shape_and_record(
          db0,
          session_id,
          seq0,
          call,
          "ctx_query(mode=sub_lm) requires non-empty query",
          true,
          false,
          [],
          vault,
          now
        )
      end
      case (net_opt, cfg_opt)
        (Some(net), Some(cfg)):
          var ctx_slice = args.text_at("context") or ""
          var sub_taint = false
          ref_id = (args.text_at("ref_id") or "").trim
          if not ref_id.empty?
            case Sessions.get_blob(db0, ref_id)
              Ok(Some(blob)):
                ctx_slice = if ctx_slice.empty?
                  blob.content
                else
                  "#{ctx_slice}\n#{blob.content}"
                end
                sub_taint = blob.tainted?
              Ok(None) | Error(_): Unit
            end
          end
          qid = "rlm_#{session_id}_#{seq0}"
          case Engine.sub_lm_query(
            db0,
            cfg,
            session_id,
            qid,
            spent_rlm_usd,
            net,
            vault,
            q,
            ctx_slice,
            now
          )
            Error(re): return shape_and_record(
              db0,
              session_id,
              seq0,
              call,
              Engine.to_text(re),
              true,
              sub_taint,
              [],
              vault,
              now
            )
            Ok(pair):
              rec = pair.1
              tainted_res = sub_taint or rec.tainted?
              header_note = "[sub_lm #{rec.id} cost=$#{rec.cost_usd.to_text}]\n#{rec.answer}"
              return shape_and_record_with_cost(
                pair.0,
                session_id,
                seq0,
                call,
                header_note,
                false,
                tainted_res,
                [],
                rec.cost_usd,
                vault,
                now
              )
          end
        (_, _): return shape_and_record(
          db0,
          session_id,
          seq0,
          call,
          "ctx_query(mode=sub_lm) requires active network & session configuration",
          true,
          false,
          [],
          vault,
          now
        )
      end
    else
      ref_id = args.text_at("ref_id") or ""
      case Sessions.get_blob(db0, ref_id)
        Error(se): return shape_and_record(
          db0,
          session_id,
          seq0,
          call,
          Sessions.to_text(se),
          true,
          false,
          [],
          vault,
          now
        )
        Ok(None): return shape_and_record(
          db0,
          session_id,
          seq0,
          call,
          "blob '#{ref_id}' not found",
          true,
          false,
          [],
          vault,
          now
        )
        Ok(Some(blob)):
          s_l = args.int_at("start_line") or 1
          e_l = args.int_at("end_line") or (s_l + 60)
          sliced = slice_lines(blob.content, s_l, e_l)
          return shape_and_record(
            db0,
            session_id,
            seq0,
            call,
            "[#{blob.ref_id} L#{s_l}..L#{e_l}]\n#{sliced}",
            false,
            blob.tainted?,
            [],
            vault,
            now
          )
      end
    end
  else if call.name == "shell"
    raw_cmd = args.text_at("command") or ""
    if Confinement.dangerous_command?(raw_cmd)
      db1 = append_ev(db0, session_id, seq0, "security_block", raw_cmd, false, now)
      return shape_and_record(
        db1,
        session_id,
        seq0 + 1,
        call,
        "security refusal: dangerous shell command blocked: #{raw_cmd}",
        true,
        false,
        [],
        vault,
        now
      )
    end
    net_flag = raw_cmd.ascii_lowercase.contains?("http") or (
      args.bool_at("network") or (args.bool_at("network?") or false)
    )
    var db = db0
    if net_flag
      case Taint.check_action(db, session_id, "shell_network", now)
        Error(te):
          db = append_ev(
            db,
            session_id,
            seq0,
            "security_block",
            "Lethal Trifecta: #{te.to_text}",
            true,
            now
          )
          return shape_and_record(
            db,
            session_id,
            seq0 + 1,
            call,
            "SECURITY BLOCKED (Lethal Trifecta): #{te.to_text}",
            true,
            true,
            [],
            vault,
            now
          )
        Ok(pair): db = pair.0
      end
    end
    case Command.run(cmd, "sh", ["-lc", raw_cmd], 60.seconds)
      Error(ce): return shape_and_record(
        db,
        session_id,
        seq0,
        call,
        "shell error: #{ce.to_text}",
        true,
        false,
        [],
        vault,
        now
      )
      Ok(out):
        ok? = Command.ok?(out)
        rendered = "exit=#{out.status}\n#{out.stdout}\n#{out.stderr}".trim
        return shape_and_record(
          db,
          session_id,
          seq0,
          call,
          rendered,
          not ok?,
          false,
          [],
          vault,
          now
        )
    end
  else if call.name == "memory"
    return dispatch_memory(db0, session_id, seq0, call, args, files, cmd, vault, now)
  else if call.name == "world"
    return dispatch_world(db0, session_id, seq0, call, args, files, cmd, vault, now)
  else
    return shape_and_record(
      db0,
      session_id,
      seq0,
      call,
      "unknown tool '#{call.name}'",
      true,
      false,
      [],
      vault,
      now
    )
  end
end

## Full context-aware tool dispatcher (supports Mo-RLM `sub_lm` queries, Tier-1 checkpoints,
## Verified Memory, Speculative Worlds, Recon Impact/Search, and progressive governance discovery).
fn execute_tool_call_with_context(
  db0: Db,
  session_id: Text,
  seq0: Int,
  call: ToolCall,
  files: Files,
  cmd: Command,
  net: Network,
  cfg: SessionConfig,
  spent_rlm_usd: Decimal,
  vault: Capseal.Vault,
  seen_governance: List(Text),
  now: Time
) : ToolDispatchOutcome
  dispatch_tool_internal(
    db0,
    session_id,
    seq0,
    call,
    files,
    cmd,
    Some(net),
    Some(cfg),
    spent_rlm_usd,
    vault,
    seen_governance,
    now
  )
end

## Backwards-compatible tool dispatcher (used in unit tests without live `Network` sub-LM calls).
fn execute_tool_call(
  db0: Db,
  session_id: Text,
  seq0: Int,
  call: ToolCall,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  seen_governance: List(Text),
  now: Time
) : ToolDispatchOutcome
  dispatch_tool_internal(
    db0,
    session_id,
    seq0,
    call,
    files,
    cmd,
    None,
    None,
    0.to_decimal,
    vault,
    seen_governance,
    now
  )
end
