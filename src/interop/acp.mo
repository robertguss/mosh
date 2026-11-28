## Stdio Agent Client Protocol (ACP) JSON-RPC 2.0 Bridge:
## Handles `initialize`, `session/new`, `session/prompt`, and `session/cancel` requests
## deterministically over `Modb.Ledger` + `Store.Sessions` + `Runner.Inbox`.
module Interop.Acp
expose handle_rpc_line
use Json
use Modb.Ledger{Db}
use Runner.Inbox
use Store.Sessions
use Types{InboxKind, ModelSpec, ProviderKind, SessionConfig, SessionStatus}

fn rpc_ok(id_val: Json, result: Json) : Text
  Json.Object({"jsonrpc": Json.String("2.0"), "id": id_val, "result": result}).to_text
end

fn rpc_err(id_val: Json, code: Int, message: Text) : Text
  Json.Object({
    "jsonrpc": Json.String("2.0"),
    "id": id_val,
    "error": Json.Object({"code": Json.int(code), "message": Json.String(message)})
  }).to_text
end

fn default_acp_config() : SessionConfig
  m = ModelSpec(
    provider: AnthropicApi,
    base_url: "https://api.anthropic.com",
    model_id: "claude-sonnet-4-5",
    secret_env_name: "ANTHROPIC_API_KEY",
    max_output_tokens: 4096,
    context_window: 200000
  )
  SessionConfig(
    workspace_root: ".",
    root_model: m,
    sub_model: m,
    uniforms: ["mo"],
    max_cost_usd: 10.to_decimal,
    rlm_sub_budget_usd: 2.to_decimal,
    strict_sandbox?: true
  )
end

## Processes one newline-delimited JSON-RPC 2.0 ACP request line against `db0`.
fn handle_rpc_line(db0: Db, raw_line: Text, now: Time) : (Db, Text)
  doc = case Json.parse(raw_line)
    Ok(d): d
    Error(je): return (db0, rpc_err(Json.Null, -32700, "parse error: #{je.to_text}"))
  end
  id_val = doc.get("id") or Json.Null
  method = (doc.text_at("method") or "").trim
  params = doc.get("params") or Json.Object({})

  if method == "initialize"
    reply = rpc_ok(
      id_val,
      Json.Object({
        "protocolVersion": Json.int(1),
        "agentInfo": Json.Object({"name": Json.String("mosh"), "version": Json.String("0.1.0")}),
        "agentCapabilities": Json.Object({"loadSession": Json.Boolean(true)})
      })
    )
    return (db0, reply)
  else if method == "session/new"
    sid = (params.text_at("sessionId") or "acp_default").trim
    title = (params.text_at("title") or "ACP Session #{sid}").trim
    case Sessions.create_session(db0, sid, title, default_acp_config(), None, None, now)
      Error(se): return (db0, rpc_err(id_val, -32000, Sessions.to_text(se)))
      Ok(pair): return (pair.0, rpc_ok(id_val, Json.Object({"sessionId": Json.String(sid)})))
    end
  else if method == "session/prompt"
    sid = (params.text_at("sessionId") or "").trim
    prompt_txt = (params.text_at("prompt") or "").trim
    if sid.empty? or prompt_txt.empty?
      return (
        db0,
        rpc_err(id_val, -32602, "session/prompt requires non-empty sessionId and prompt")
      )
    end
    pending = case Inbox.list_pending(db0, sid)
      Ok(xs): xs
      Error(_): []
    end
    seq = pending.size + 1
    steer? = params.bool_at("steer") or false
    kind = if steer?
      Steer
    else
      Queue
    end
    case Inbox.enqueue(db0, "acp_#{sid}_#{seq}", sid, kind, "acp-client", prompt_txt, seq, now)
      Error(ie): return (db0, rpc_err(id_val, -32000, Inbox.to_text(ie)))
      Ok(pair): return (
        pair.0,
        rpc_ok(
          id_val,
          Json.Object({"stopReason": Json.String("queued"), "inboxItemId": Json.String(pair.1.id)})
        )
      )
    end
  else if method == "session/cancel"
    sid = (params.text_at("sessionId") or "").trim
    case Sessions.update_session_usage(
      db0,
      sid,
      Types.empty_usage(),
      Types.CostBreakdown(
        input_usd: 0.to_decimal,
        output_usd: 0.to_decimal,
        cache_read_usd: 0.to_decimal,
        cache_write_usd: 0.to_decimal,
        total_usd: 0.to_decimal,
        cache_hit_ratio_pct: 0.to_decimal
      ),
      Idle,
      false,
      now
    )
      Error(se): return (db0, rpc_err(id_val, -32000, Sessions.to_text(se)))
      Ok(pair): return (pair.0, rpc_ok(id_val, Json.Object({"cancelled": Json.Boolean(true)})))
    end
  else
    return (db0, rpc_err(id_val, -32601, "unknown ACP method '#{method}'"))
  end
end
