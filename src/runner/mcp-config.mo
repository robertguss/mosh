## External MCP Server Configuration Reader (`.mosh/mcp.json`):
## Parses Streamable HTTP and stdio MCP server declarations cleanly using `ReadFiles` or `Files`.
module Runner.McpConfig
expose mcp_config_path, McpServerDef(..), parse_mcp_json, load_servers, load_servers_ro, find_server
use Json

mcp_config_path = ".mosh/mcp.json"

struct McpServerDef
  id: Text
  transport: Text
  url: Option(Text)
  command: Option(Text)
  args: List(Text)
  env_pairs: List((Text, Text))
  headers: List((Text, Text))
end

fn json_str_list(obj: Json, key: Text) : List(Text)
  var out = []
  case obj.list_at(key)
    Some(items):
      for it in items
        case it
          Json.String(s): out = out.append(s)
          Json.Null | Json.Boolean(_) | Json.Number(_) | Json.Array(_) | Json.Object(_): Unit
        end
      end
    None: Unit
  end
  out
end

fn json_kv_pairs(obj: Json, key: Text) : List((Text, Text))
  var out = []
  case obj.get(key)
    Some(Json.Object(m)):
      for pair in m.entries
        val_txt = case pair.1
          Json.String(s): s
          Json.Number(_) | Json.Boolean(_): pair.1.to_text
          Json.Null | Json.Array(_) | Json.Object(_): ""
        end
        if not pair.0.trim.empty?
          out = out.append((pair.0.trim, val_txt))
        end
      end
    Some(_) | None: Unit
  end
  out
end

fn parse_one_server(id: Text, obj: Json) : Option(McpServerDef)
  clean_id = id.trim
  if clean_id.empty?
    return None
  end
  url_opt = case obj.text_at("url")
    Some(u) if not u.trim.empty?: Some(u.trim)
    Some(_) | None: None
  end
  cmd_opt = case obj.text_at("command")
    Some(c) if not c.trim.empty?: Some(c.trim)
    Some(_) | None: None
  end
  raw_tr = (obj.text_at("transport") or (obj.text_at("type") or "")).trim.ascii_lowercase
  transport = if not raw_tr.empty?
    raw_tr
  else if url_opt is Some(_)
    "http"
  else
    "stdio"
  end
  if url_opt is None and cmd_opt is None
    return None
  end
  Some(
    McpServerDef(
      id: clean_id,
      transport: transport,
      url: url_opt,
      command: cmd_opt,
      args: json_str_list(obj, "args"),
      env_pairs: json_kv_pairs(obj, "env"),
      headers: json_kv_pairs(obj, "headers")
    )
  )
end

## Parses `.mosh/mcp.json` (`{"mcpServers": {...}}` or flat map) into `List(McpServerDef)`.
fn parse_mcp_json(raw: Text) : Result(List(McpServerDef), Text)
  doc = case Json.parse(raw)
    Error(je): return Error("invalid #{mcp_config_path}: #{je.to_text}")
    Ok(j): j
  end
  servers_obj = case doc.get("mcpServers")
    Some(s): s
    None: doc.get("servers") or doc
  end
  case servers_obj
    Json.Object(m):
      var out = []
      for pair in m.entries
        if pair.1 is Json.Object(_)
          case parse_one_server(pair.0, pair.1)
            Some(def): out = out.append(def)
            None: Unit
          end
        end
      end
      Ok(out.sort_by(fn(d) d.id end))
    Json.Null | Json.Boolean(_) | Json.Number(_) | Json.String(_) | Json.Array(_): Ok([])
  end
end

fn load_servers(files: Files) : Result(List(McpServerDef), Text)
  if not files.exists?(mcp_config_path)
    return Ok([])
  end
  case files.read_text(mcp_config_path)
    Ok(txt): parse_mcp_json(txt)
    Error(fe): Error("read #{mcp_config_path} failed: #{fe.to_text}")
  end
end

fn load_servers_ro(rf: ReadFiles) : Result(List(McpServerDef), Text)
  if not rf.exists?(mcp_config_path)
    return Ok([])
  end
  case rf.read_text(mcp_config_path)
    Ok(txt): parse_mcp_json(txt)
    Error(fe): Error("read #{mcp_config_path} failed: #{fe.to_text}")
  end
end

fn find_server(servers: List(McpServerDef), server_id: Text) : Option(McpServerDef)
  target = server_id.trim
  servers.find(fn(s) s.id == target end)
end
