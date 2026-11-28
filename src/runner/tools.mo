## Lean 7-Tool Execution Engine + Progressive Governance Discovery (`AGENTS.md` / `SKILL.md`):
## Enforces path confinement, Lethal Trifecta taint checks, CapSeal secret redaction,
## and automatic `Context.Shaper` MoDB offloading on every oversized tool output.
module Runner.Tools
expose ToolDispatchOutcome(..),
tool_schemas_json,
tool_schemas_canonical_text,
discover_governance_files,
execute_tool_call
use Command
use Context.Shaper
use Json
use Modb.Ledger{Db}
use Security.Capseal
use Security.Confinement
use Store.Sessions
use Store.Taint
use Types{ToolCall, ToolResult, TurnEvent, empty_usage}

enum ToolDispatchOutcome
  ToolCompleted(
    db: Db,
    result: ToolResult,
    tainted?: Bool,
    discovered_files: List(Text),
    next_seq: Int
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

## Stable ordered schema for Mosh's 7 core surgical tools (hashed by `CachePhysics`).
fn tool_schemas_json() : List(Json)
  [
    make_tool_def(
      "orient",
      "Inspect repository structure, file outline, or directory entries inside workspace.",
      {
        "path": Json.Object({"type": Json.String("string")}),
        "mode": Json.Object({"type": Json.String("string")})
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
      "Replace an exact target snippet inside a workspace file and report line delta.",
      {
        "path": Json.Object({"type": Json.String("string")}),
        "target": Json.Object({"type": Json.String("string")}),
        "replacement": Json.Object({"type": Json.String("string")})
      },
      ["path", "target", "replacement"]
    ),
    make_tool_def(
      "refactor",
      "Deterministically replace an exact symbol/text across multiple workspace files.",
      {
        "paths": Json.Object({"type": Json.String("array")}),
        "target": Json.Object({"type": Json.String("string")}),
        "replacement": Json.Object({"type": Json.String("string")})
      },
      ["paths", "target", "replacement"]
    ),
    make_tool_def(
      "verify",
      "Run allowed verification command (`mo`, `cargo`, `npm`, `pytest`, `git`) inside workspace.",
      {
        "program": Json.Object({"type": Json.String("string")}),
        "args": Json.Object({"type": Json.String("array")})
      },
      ["program", "args"]
    ),
    make_tool_def(
      "ctx_query",
      "Deterministically search or read offloaded MoDB blobs without inflating context.",
      {
        "mode": Json.Object({"type": Json.String("string")}),
        "ref_id": Json.Object({"type": Json.String("string")}),
        "query": Json.Object({"type": Json.String("string")}),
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
        "network?": Json.Object({"type": Json.String("boolean")})
      },
      ["command"]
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
  ToolCompleted(db: db, result: tr, tainted?: tainted?, discovered_files: discovered, next_seq: seq)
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

## Dispatches one surgical tool call with confinement, taint checking, discovery scan, and shaping.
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
  args = case Json.parse(call.arguments_json)
    Ok(v): v
    Error(_): Json.Object({})
  end

  if call.name == "orient"
    raw_path = args.text_at("path") or "."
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
        target = if rel == "."
          "."
        else
          rel
        end
        case files.list(target)
          Ok(entries):
            listed = entries.join("\n")
            return shape_and_record(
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
                return shape_and_record(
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
              Error(fe): return shape_and_record(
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
            "edit read error: #{fe.to_text}",
            true,
            false,
            discovered,
            vault,
            now
          )
          Ok(old_txt):
            occ = count_occurrences(old_txt, target)
            if occ != 1
              return shape_and_record(
                db0,
                session_id,
                seq0,
                call,
                "edit refused: target matched #{occ} times in #{rel} (must match exactly once)",
                true,
                false,
                discovered,
                vault,
                now
              )
            end
            new_txt = old_txt.replace(target, repl)
            case files.write_text(rel, new_txt)
              Error(fe): return shape_and_record(
                db0,
                session_id,
                seq0,
                call,
                "edit write error: #{fe.to_text}",
                true,
                false,
                discovered,
                vault,
                now
              )
              Ok(_):
                db1 = append_ev(db0, session_id, seq0, "edit", rel, false, now)
                delta = Shaper.line_diff_summary(old_txt, new_txt)
                return shape_and_record(
                  db1,
                  session_id,
                  seq0 + 1,
                  call,
                  "edited #{rel}: #{delta}",
                  false,
                  false,
                  discovered,
                  vault,
                  now
                )
            end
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
      "refactored #{summaries.size} files:\n#{summaries.join("\n")}"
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
    mode = args.text_at("mode") or "get"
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
    net_flag = raw_cmd.ascii_lowercase.contains?("http")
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
