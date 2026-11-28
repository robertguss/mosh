## Pinning & Invoking External MCP Servers cleanly:
## Computes exact-byte SHA-256 over the server tool manifest on approval and blocks execution
## fail-closed (`RugPullDetected`) if a single byte of description/schema changes later.
module Runner.McpClient
expose McpError(..),
to_text,
compute_manifest_sha256,
approve_server_pin,
verify_server_pin,
mcp_search,
mcp_call
use Command
use Crypto
use Http
use Json
use Modb.Ledger{Db, LedgerError, WriteMeta}
use Modb.Table{TableError}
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
  pin_opt = try Table.get(Ledger.store(db), Schema.mcp_pins_table(), server_id).map_error(
    fn(e) McpTableErr(e) end
  )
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

## Invokes a pinned MCP tool over stdio CLI or HTTP JSON-RPC after SHA-256 verification.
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
