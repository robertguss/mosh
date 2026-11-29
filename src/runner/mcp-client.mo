## Pinning & Invoking External MCP Servers cleanly:
## Computes exact-byte SHA-256 over the live tool manifest on approval, blocks execution
## fail-closed (`RugPullDetected`) if a single byte of description/schema changes later,
## supports live Streamable HTTP and secret-stripped stdio (`mosh _mcp-stdio`), and redacts output.
module Runner.McpClient
expose McpError(..),
to_text,
compute_manifest_sha256,
approve_server_pin,
verify_server_pin,
get_server_pin,
list_server_pins,
mcp_search,
mcp_call,
fetch_live_manifest,
invoke_configured_tool
use Command
use Crypto
use Http
use Json
use Modb.Ledger{Db, LedgerError, WriteMeta}
use Modb.Table{TableError}
use Runner.McpConfig{McpServerDef}
use Security.Capseal
use Store.Schema
use Types{McpServerPin}

enum McpError
  McpLedgerErr(LedgerError)
  McpTableErr(TableError)
  UnapprovedServer(server_id: Text)
  ServerNotApproved(server_id: Text)
  RugPullDetected(server_id: Text, expected_sha: Text, actual_sha: Text)
  ToolNotPinned(server_id: Text, tool_name: Text)
  TransportFailed(reason: Text)
end

fn to_text(err: McpError) : Text
  case err
    McpLedgerErr(e): e.to_text
    McpTableErr(e): e.to_text
    UnapprovedServer(server_id: s): "MCP server '#{s}' is not registered/pinned"
    ServerNotApproved(server_id: s): "MCP server '#{s}' pin is not approved"
    RugPullDetected(server_id: s, expected_sha: e, actual_sha: a): "MCP RUG PULL BLOCKED for '#{s}': expected sha256=#{e}, got #{a}"
    ToolNotPinned(server_id: s, tool_name: t): "tool '#{t}' is not declared in pinned manifest for MCP server '#{s}'"
    TransportFailed(reason: r): "MCP transport failure: #{r}"
  end
end

fn compute_manifest_sha256(manifest_json: Text) : Text
  Crypto.sha256(manifest_json.bytes).to_hex
end

fn get_server_pin(db: Db, server_id: Text) : Result(Option(McpServerPin), McpError)
  Table.get(Ledger.store(db), Schema.mcp_pins_table(), server_id).map_error(
    fn(e) McpTableErr(e) end
  )
end

fn list_server_pins(db: Db) : Result(List(McpServerPin), McpError)
  rows = try Table.scan(Ledger.store(db), Schema.mcp_pins_table(), None, None, 0).map_error(
    fn(e) McpTableErr(e) end
  )
  Ok(rows.map(fn(p) p.1 end))
end

fn approve_server_pin(
  db: Db,
  server_id: Text,
  transport: Text,
  manifest_json: Text,
  tool_names: List(Text),
  approver: Text,
  now: Time
) : Result((Db, McpServerPin), McpError)
  digest = compute_manifest_sha256(manifest_json)
  pin = McpServerPin(
    server_id: server_id,
    transport: transport,
    manifest_sha256: digest,
    tool_names: tool_names,
    approved?: true,
    approved_by: approver,
    updated_at: now
  )
  meta = WriteMeta(
    principal: approver,
    action: "mcp_approve_pin",
    reason: "pin MCP server #{server_id} sha256=#{digest}",
    at: now
  )
  Ledger.transact(
    db,
    meta,
    "pin mcp '#{server_id}'",
    Json.Object({"server_id": Json.String(server_id), "sha256": Json.String(digest)}),
    fn(e) McpLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.mcp_pins_table(), server_id, pin)
      Ok((t1, pin))
    end
  )
end

fn verify_server_pin(db: Db, server_id: Text, live_manifest_json: Text) : Result(
  McpServerPin,
  McpError
)
  pin_opt = try get_server_pin(db, server_id)
  pin = try pin_opt.or_fail(UnapprovedServer(server_id: server_id))
  if not pin.approved?
    return Error(ServerNotApproved(server_id: server_id))
  end
  actual = compute_manifest_sha256(live_manifest_json)
  if actual != pin.manifest_sha256
    return Error(
      RugPullDetected(server_id: server_id, expected_sha: pin.manifest_sha256, actual_sha: actual)
    )
  end
  Ok(pin)
end

## Deterministically searches pinned MCP server names/tools without loading remote schemas upfront.
fn mcp_search(db: Db, query_text: Text) : Result(List((Text, Text)), McpError)
  rows = try Table.scan(Ledger.store(db), Schema.mcp_pins_table(), None, None, 0).map_error(
    fn(e) McpTableErr(e) end
  )
  q = query_text.trim.ascii_lowercase
  var matches = []
  for pair in rows
    pin = pair.1
    if pin.approved?
      for tname in pin.tool_names
        if q.empty? or
          tname.ascii_lowercase.contains?(q) or
          pin.server_id.ascii_lowercase.contains?(q)
          matches = matches.append((pin.server_id, tname))
        end
      end
    end
  end
  Ok(matches)
end

## Invokes a pinned MCP tool over stdio CLI (`--rpc`) or HTTP JSON-RPC after SHA-256 verification.
fn mcp_call(
  db: Db,
  server_id: Text,
  live_manifest_json: Text,
  tool_name: Text,
  args_json: Text,
  http_endpoint: Option(Text),
  cmd_program: Option(Text),
  net: Network,
  cmd: Command,
  vault: Capseal.Vault
) : Result(Text, McpError)
  pin = try verify_server_pin(db, server_id, live_manifest_json)
  if not pin.tool_names.contains?(tool_name)
    return Error(ToolNotPinned(server_id: server_id, tool_name: tool_name))
  end

  args_val = case Json.parse(args_json)
    Ok(v): v
    Error(_): Json.Object({})
  end
  rpc_req = Json.Object({
    "jsonrpc": Json.String("2.0"),
    "id": Json.int(1),
    "method": Json.String("tools/call"),
    "params": Json.Object({"name": Json.String(tool_name), "arguments": args_val})
  }).to_text

  case http_endpoint
    Some(url):
      req = Http.post(url).header("Content-Type", "application/json").within(30.seconds).text(
        rpc_req
      )
      case Http.send(req, net)
        Error(he): Error(TransportFailed(reason: Capseal.redact_secrets(vault, he.to_text)))
        Ok(resp):
          txt = resp.body.decode_utf8 or ""
          if Http.ok?(resp)
            Ok(Capseal.redact_secrets(vault, txt))
          else
            Error(
              TransportFailed(
                reason: "MCP HTTP #{resp.status}: #{Capseal.redact_secrets(vault, txt)}"
              )
            )
          end
      end
    None:
      case cmd_program
        None: Error(TransportFailed(reason: "no MCP HTTP endpoint or stdio command configured"))
        Some(prog):
          case Command.run(cmd, prog, ["--rpc", rpc_req], 30.seconds)
            Error(ce): Error(TransportFailed(reason: Capseal.redact_secrets(vault, ce.to_text)))
            Ok(out):
              if Command.ok?(out)
                Ok(Capseal.redact_secrets(vault, out.stdout))
              else
                Error(TransportFailed(reason: Capseal.redact_secrets(vault, out.stderr)))
              end
          end
      end
  end
end

fn run_http_rpc(
  url: Text,
  headers: List((Text, Text)),
  rpc_body: Text,
  net: Network,
  vault: Capseal.Vault
) : Result(Text, McpError)
  var req = Http.post(url).header("Content-Type", "application/json").within(20.seconds).text(
    rpc_body
  )
  for h in headers
    if not h.0.ascii_lowercase.empty? and h.0.ascii_lowercase != "content-type"
      req = req.header(h.0, h.1)
    end
  end
  case Http.send(req, net)
    Error(he): Error(TransportFailed(reason: Capseal.redact_secrets(vault, he.to_text)))
    Ok(resp):
      txt = resp.body.decode_utf8 or ""
      if Http.ok?(resp)
        Ok(Capseal.redact_secrets(vault, txt))
      else
        Error(
          TransportFailed(reason: "MCP HTTP #{resp.status}: #{Capseal.redact_secrets(vault, txt)}")
        )
      end
  end
end

fn run_stdio_bridge(
  def: McpServerDef,
  mosh_bin: Text,
  method: Text,
  tool_opt: Option(Text),
  args_json: Text,
  cmd: Command,
  vault: Capseal.Vault
) : Result(Text, McpError)
  prog = case def.command
    Some(c): c
    None: return Error(TransportFailed(reason: "MCP server '#{def.id}' has no command configured"))
  end
  bin = if mosh_bin.trim.empty?: "mosh" else: mosh_bin.trim
  var bargs = ["_mcp-stdio", "--method", method, "--args-json", args_json]
  case tool_opt
    Some(t): bargs = bargs.append("--tool").append(t)
    None: Unit
  end
  for ep in def.env_pairs
    bargs = bargs.append("--env").append("#{ep.0}=#{ep.1}")
  end
  bargs = bargs.append("--").append(prog)
  for a in def.args
    bargs = bargs.append(a)
  end
  case Command.run(cmd, bin, bargs, 20.seconds)
    Error(ce): Error(TransportFailed(reason: Capseal.redact_secrets(vault, ce.to_text)))
    Ok(out):
      if Command.ok?(out)
        Ok(Capseal.redact_secrets(vault, out.stdout))
      else
        msg = if out.stderr.trim.empty?: out.stdout else: out.stderr
        Error(TransportFailed(reason: Capseal.redact_secrets(vault, msg.trim)))
      end
  end
end

fn extract_tools_from_manifest(doc: Json) : (Text, List(Text))
  tools_arr = case doc.path("result.tools")
    Some(Json.Array(arr)): arr
    Some(Json.Null) | Some(Json.Boolean(_)) | Some(Json.Number(_)) | Some(Json.String(_)) | Some(
      Json.Object(_)
    ) | None:
      case doc.get("tools")
        Some(Json.Array(arr)): arr
        Some(Json.Null) | Some(Json.Boolean(_)) | Some(Json.Number(_)) | Some(Json.String(_)) | Some(
          Json.Object(_)
        ) | None: []
      end
  end
  var names = []
  for t in tools_arr
    case t.text_at("name")
      Some(n) if not n.trim.empty?: names = names.append(n.trim)
      Some(_) | None: Unit
    end
  end
  canon = Json.Object({"tools": Json.Array(tools_arr)}).to_text
  (canon, names)
end

## Queries `tools/list` on `def` (HTTP or secret-stripped `mosh _mcp-stdio`) and returns
## `(canonical_manifest_json, declared_tool_names)` for exact SHA-256 pinning/verification.
fn fetch_live_manifest(
  def: McpServerDef,
  mosh_bin: Text,
  net: Network,
  cmd: Command,
  vault: Capseal.Vault
) : Result((Text, List(Text)), McpError)
  raw_json = if def.transport == "http"
    url = case def.url
      Some(u): u
      None: return Error(TransportFailed(reason: "MCP server '#{def.id}' missing url"))
    end
    rpc = Json.Object({
      "jsonrpc": Json.String("2.0"),
      "id": Json.int(1),
      "method": Json.String("tools/list"),
      "params": Json.Object({})
    }).to_text
    try run_http_rpc(url, def.headers, rpc, net, vault)
  else
    try run_stdio_bridge(def, mosh_bin, "tools/list", None, "{}", cmd, vault)
  end
  case Json.parse(raw_json)
    Error(je): Error(TransportFailed(reason: "invalid MCP tools/list JSON: #{je.to_text}"))
    Ok(doc): Ok(extract_tools_from_manifest(doc))
  end
end

## Executes a configured external MCP tool after live SHA-256 manifest verification (`verify_server_pin`).
fn invoke_configured_tool(
  db: Db,
  def: McpServerDef,
  mosh_bin: Text,
  tool_name: Text,
  args_json: Text,
  net: Network,
  cmd: Command,
  vault: Capseal.Vault
) : Result(Text, McpError)
  (manifest_json, _live_tools) = try fetch_live_manifest(def, mosh_bin, net, cmd, vault)
  pin = try verify_server_pin(db, def.id, manifest_json)
  if not pin.tool_names.contains?(tool_name)
    return Error(ToolNotPinned(server_id: def.id, tool_name: tool_name))
  end
  if def.transport == "http"
    url = case def.url
      Some(u): u
      None: return Error(TransportFailed(reason: "MCP server '#{def.id}' missing url"))
    end
    args_val = case Json.parse(args_json)
      Ok(j): j
      Error(_): Json.Object({})
    end
    rpc = Json.Object({
      "jsonrpc": Json.String("2.0"),
      "id": Json.int(2),
      "method": Json.String("tools/call"),
      "params": Json.Object({"name": Json.String(tool_name), "arguments": args_val})
    }).to_text
    run_http_rpc(url, def.headers, rpc, net, vault)
  else
    run_stdio_bridge(def, mosh_bin, "tools/call", Some(tool_name), args_json, cmd, vault)
  end
end
