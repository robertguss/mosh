## Mosh MCP JSON-RPC 2.0 Server (`POST /mcp`, built with `Arvo.Mcp`):
## Exposes read-only Recon Orient, Reverse-Caller Impact, Verified Memory Search, and
## Speculative Worlds status directly to external coding tools and IDEs.
module Interop.McpServer
expose handle_mcp, server_info, tool_defs, resource_defs
use Api
use Arvo.Mcp
use Json
use Modb.Ledger
use Modb.Table
use Recon.Graph
use Recon.Memory
use Recon.Orient
use Store.Schema
use Types{coverage_to_text, memory_kind_to_text}

fn server_info() : Mcp.ServerInfo
  Mcp.ServerInfo(
    name: "mosh-recon",
    version: "0.1.0",
    protocol_version: Mcp.default_protocol_version,
    instructions: Some(
      "Use mosh_orient before reading raw files, and mosh_impact before editing symbols."
    )
  )
end

fn tool_defs() : List(Mcp.ToolDef)
  [
    Mcp.ToolDef(
      name: "mosh_orient",
      description: "Return compact Recon PEEK Orientation Map from .mosh/state.modb",
      input_schema: Mcp.object_schema(
        {"max_files": Json.Object({"type": Json.String("integer")})},
        []
      ),
      read_only?: true
    ),
    Mcp.ToolDef(
      name: "mosh_impact",
      description: "Return reverse callers, linked tests, and CoverageTag for a workspace file",
      input_schema: Mcp.object_schema(
        {"path": Json.Object({"type": Json.String("string")})},
        ["path"]
      ),
      read_only?: true
    ),
    Mcp.ToolDef(
      name: "mosh_memory_search",
      description: "Search curated Verified Memories (Decisions, Patterns, DeadEnds) via BM25 FTS",
      input_schema: Mcp.object_schema(
        {"query": Json.Object({"type": Json.String("string")})},
        ["query"]
      ),
      read_only?: true
    ),
    Mcp.ToolDef(
      name: "mosh_worlds",
      description: "List active or historical Speculative Worlds and claimed file paths",
      input_schema: Mcp.object_schema({}, []),
      read_only?: true
    )
  ]
end

fn resource_defs() : List(Mcp.ResourceDef)
  [
    Mcp.ResourceDef(
      uri: "mosh://orient/peek",
      name: "Recon PEEK Map",
      description: "Compact workspace orientation overview",
      mime_type: "text/plain"
    )
  ]
end

fn open_ro_or_none(rf: ReadFiles) : Option(Ledger.Db)
  if not rf.exists?(Schema.state_file_path)
    return None
  end
  case Ledger.open_read_only(rf, Schema.state_file_path, Schema.schema())
    Ok(db): Some(db)
    Error(_): None
  end
end

fn handle_mcp(req: Api.Request, rf: ReadFiles) : Api.Response
  case Mcp.dispatch(req, server_info(), tool_defs(), resource_defs())
    Mcp.Respond(resp): resp
    Mcp.ReadResource(id: rpc_id, uri: uri):
      if uri != "mosh://orient/peek"
        return Mcp.json_rpc_error(
          rpc_id,
          Mcp.RpcError(
            code: Mcp.err_invalid_params,
            message: "unknown resource '#{uri}'",
            data: None
          )
        )
      end
      peek = case open_ro_or_none(rf)
        Some(db): Orient.build_peek_map(db, [], 20)
        None: "[PEEK ORIENTATION MAP]\nStore not initialized."
      end
      Mcp.resource_response(
        rpc_id,
        [Mcp.ResourceContent(uri: uri, mime_type: "text/plain", text: peek)]
      )
    Mcp.CallTool(id: rpc_id, name: name, arguments: args):
      case open_ro_or_none(rf)
        None: Mcp.tool_error(rpc_id, ".mosh/state.modb is not initialized yet")
        Some(db):
          if name == "mosh_orient"
            max_f = args.int_at("max_files") or 20
            peek = Orient.build_peek_map(db, [], max_f)
            Mcp.tool_ok(rpc_id, peek, Some(Json.Object({"peek": Json.String(peek)})))
          else if name == "mosh_impact"
            path = (args.text_at("path") or "").trim
            if path.empty?
              return Mcp.tool_error(rpc_id, "missing required 'path'")
            end
            case Graph.impact_for_file(db, path)
              Error(re): Mcp.tool_error(rpc_id, Graph.to_text(re))
              Ok(rep):
                txt = "file=#{rep.target_path} coverage=#{coverage_to_text(rep.coverage)} callers=#{rep
                  .callers.join(",")} tests=#{rep.linked_tests.join(",")}"
                Mcp.tool_ok(rpc_id, txt, Some(rep.to_json))
            end
          else if name == "mosh_memory_search"
            q = args.text_at("query") or ""
            case Memory.surface_relevant_memories(db, [], q, 50)
              Error(me): Mcp.tool_error(rpc_id, Memory.to_text(me))
              Ok(mems):
                var summary = []
                var jarr = []
                for m in mems
                  summary = summary.append("[#{memory_kind_to_text(m.kind)}] #{m.title}: #{m.body}")
                  jarr = jarr.append(m.to_json)
                end
                txt = if summary.empty?
                  "no verified memories matched '#{q}'"
                else
                  summary.join("\n")
                end
                Mcp.tool_ok(rpc_id, txt, Some(Json.Object({"matches": Json.Array(jarr)})))
            end
          else if name == "mosh_worlds"
            case Table.scan(Ledger.store(db), Schema.world_workspaces_table(), None, None, 0)
              Error(te): Mcp.tool_error(rpc_id, te.to_text)
              Ok(rows):
                var jarr = []
                var lines = []
                for pair in rows
                  ws = pair.1
                  jarr = jarr.append(ws.to_json)
                  lines = lines.append("#{ws.world_id} [#{ws.status}] -> #{ws.workspace_path}")
                end
                txt = if lines.empty?
                  "no speculative worlds recorded"
                else
                  lines.join("\n")
                end
                Mcp.tool_ok(rpc_id, txt, Some(Json.Object({"worlds": Json.Array(jarr)})))
            end
          else
            Mcp.tool_error(rpc_id, "unsupported tool '#{name}'")
          end
      end
  end
end
