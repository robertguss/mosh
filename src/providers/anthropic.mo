## Anthropic Messages API Adapter: builds cache-control-aware JSON payloads and decodes
## Anthropic SSE stream events (`message_start`, `content_block_*`, `message_delta`, `message_stop`).
module Providers.Anthropic
expose endpoint_url, build_request_json, apply_sse_event, StreamAcc(..), empty_acc
use Json
use Types{ModelSpec, Role, TokenUsage, ToolCall, TurnMessage, empty_usage}

struct StreamAcc
  text_buf: Text
  last_delta: Text
  tool_calls: List(ToolCall)
  cur_tool_id: Option(Text)
  cur_tool_name: Option(Text)
  cur_tool_args: Text
  stop_reason: Option(Text)
  usage: TokenUsage
  error_msg: Option(Text)
end

fn empty_acc() : StreamAcc
  StreamAcc(
    text_buf: "",
    last_delta: "",
    tool_calls: [],
    cur_tool_id: None,
    cur_tool_name: None,
    cur_tool_args: "",
    stop_reason: None,
    usage: empty_usage(),
    error_msg: None
  )
end

fn endpoint_url(spec: ModelSpec) : Text
  base = if spec.base_url.ends_with?("/"): spec.base_url.drop_suffix("/") or spec.base_url else: spec
    .base_url
  if base.ends_with?("/v1/messages")
    base
  else
    "#{base}/v1/messages"
  end
end

fn wire_role(r: Role) : Text
  case r
    Assistant: "assistant"
    System: "user"
    User: "user"
    Tool: "user"
  end
end

fn encode_blocks(m: TurnMessage) : List(Json)
  case m.role
    System: [Json.Object({"type": Json.String("text"), "text": Json.String(m.text)})]
    User: [Json.Object({"type": Json.String("text"), "text": Json.String(m.text)})]
    Assistant:
      var blocks = []
      if not m.text.empty?
        blocks = blocks.append(
          Json.Object({"type": Json.String("text"), "text": Json.String(m.text)})
        )
      end
      for tc in m.tool_calls
        parsed_input = case Json.parse(tc.arguments_json)
          Ok(j): j
          Error(_): Json.Object({})
        end
        blocks = blocks.append(
          Json.Object({
            "type": Json.String("tool_use"),
            "id": Json.String(tc.id),
            "name": Json.String(tc.name),
            "input": parsed_input
          })
        )
      end
      if blocks.empty?
        blocks = [Json.Object({"type": Json.String("text"), "text": Json.String("")})]
      end
      blocks
    Tool:
      case m.tool_result
        Some(tr): [
          Json.Object({
            "type": Json.String("tool_result"),
            "tool_use_id": Json.String(tr.call_id),
            "content": Json.String(tr.output),
            "is_error": Json.Boolean(tr.error?)
          })
        ]
        None: [Json.Object({"type": Json.String("text"), "text": Json.String(m.text)})]
      end
  end
end

fn append_blocks(a: List(Json), b: List(Json)) : List(Json)
  var out = a
  for item in b
    out = out.append(item)
  end
  out
end

fn attach_ephemeral_cache(block: Json) : Json
  case block
    Json.Object(entries): Json.Object(
      entries.set("cache_control", Json.Object({"type": Json.String("ephemeral")}))
    )
    Json.Null | Json.Boolean(_) | Json.Number(_) | Json.String(_) | Json.Array(_): block
  end
end

## Encodes Anthropic `/v1/messages` request JSON with system + rolling 2-user ephemeral
## prompt-cache anchors (<= 3 breakpoints total) and alternating user/assistant role merging.
fn build_request_json(
  spec: ModelSpec,
  system_prompt: Text,
  messages: List(TurnMessage),
  tools_schema: List(Json),
  stream?: Bool
) : Text
  sys_blocks = [
    Json.Object({
      "type": Json.String("text"),
      "text": Json.String(system_prompt),
      "cache_control": Json.Object({"type": Json.String("ephemeral")})
    })
  ]
  var wire_msgs = []
  var cur_role = ""
  var cur_blocks = []
  for m in messages
    if not (m.role is System)
      wr = wire_role(m.role)
      bs = encode_blocks(m)
      if cur_role == wr
        cur_blocks = append_blocks(cur_blocks, bs)
      else
        if not cur_role.empty?
          wire_msgs = wire_msgs.append((cur_role, cur_blocks))
        end
        cur_role = wr
        cur_blocks = bs
      end
    end
  end
  if not cur_role.empty?
    wire_msgs = wire_msgs.append((cur_role, cur_blocks))
  end

  var user_indices = []
  for (idx, wm) in wire_msgs.enumerate
    if wm.0 == "user"
      user_indices = user_indices.append(idx)
    end
  end
  target_indices = if user_indices.size <= 2
    user_indices
  else
    user_indices.drop(user_indices.size - 2)
  end

  var msg_list = []
  for (idx, wm) in wire_msgs.enumerate
    blocks = if target_indices.contains?(idx) and not wm.1.empty?
      n = wm.1.size
      prefix = wm.1.take(n - 1)
      last_b = wm.1.last or Json.Null
      prefix.append(attach_ephemeral_cache(last_b))
    else
      wm.1
    end
    msg_list = msg_list.append(
      Json.Object({"role": Json.String(wm.0), "content": Json.Array(blocks)})
    )
  end

  body = Json.Object({
    "model": Json.String(spec.model_id),
    "max_tokens": Json.int(spec.max_output_tokens),
    "stream": Json.Boolean(stream?),
    "system": Json.Array(sys_blocks),
    "tools": Json.Array(tools_schema),
    "messages": Json.Array(msg_list)
  })
  body.to_text
end

## Folds one decoded SSE `data` JSON object from Anthropic Messages streaming into `StreamAcc`.
fn apply_sse_event(acc: StreamAcc, event_name: Option(Text), data_json: Text) : StreamAcc
  var clean_acc = acc
  clean_acc.last_delta = ""
  trimmed = data_json.trim
  if trimmed.empty? or trimmed == "[DONE]"
    return clean_acc
  end
  case Json.parse(trimmed)
    Error(_): return clean_acc
    Ok(doc):
      ev_type = (event_name or (doc.text_at("type") or ""))
      var next = clean_acc
      if ev_type == "message_start"
        case doc.path("message.usage")
          Some(u):
            in_tok = u.int_at("input_tokens") or 0
            cr_tok = u.int_at("cache_read_input_tokens") or 0
            cw_tok = u.int_at("cache_creation_input_tokens") or 0
            next.usage = TokenUsage(
              input_tokens: next.usage.input_tokens + in_tok,
              output_tokens: next.usage.output_tokens,
              cache_read_tokens: next.usage.cache_read_tokens + cr_tok,
              cache_write_tokens: next.usage.cache_write_tokens + cw_tok
            )
          None: Unit
        end
      else if ev_type == "content_block_start"
        case doc.get("content_block")
          Some(cb):
            if (cb.text_at("type") or "") == "tool_use"
              next.cur_tool_id = cb.text_at("id")
              next.cur_tool_name = cb.text_at("name")
              next.cur_tool_args = ""
            end
          None: Unit
        end
      else if ev_type == "content_block_delta"
        case doc.get("delta")
          Some(delta):
            dt = delta.text_at("type") or ""
            if dt == "text_delta"
              txt = delta.text_at("text") or ""
              next.text_buf = "#{next.text_buf}#{txt}"
              next.last_delta = "#{next.last_delta}#{txt}"
            else if dt == "input_json_delta"
              pj = delta.text_at("partial_json") or ""
              next.cur_tool_args = "#{next.cur_tool_args}#{pj}"
            end
          None: Unit
        end
      else if ev_type == "content_block_stop"
        case (next.cur_tool_id, next.cur_tool_name)
          (Some(tid), Some(tname)):
            args = if next.cur_tool_args.trim.empty?: "{}" else: next.cur_tool_args
            next.tool_calls = next.tool_calls.append(
              ToolCall(id: tid, name: tname, arguments_json: args)
            )
            next.cur_tool_id = None
            next.cur_tool_name = None
            next.cur_tool_args = ""
          _: Unit
        end
      else if ev_type == "message_delta"
        case doc.get("delta")
          Some(delta):
            if delta.text_at("stop_reason") is Some(sr)
              next.stop_reason = Some(sr)
            end
          None: Unit
        end
        case doc.get("usage")
          Some(u):
            out_tok = u.int_at("output_tokens") or 0
            next.usage = TokenUsage(
              input_tokens: next.usage.input_tokens,
              output_tokens: next.usage.output_tokens + out_tok,
              cache_read_tokens: next.usage.cache_read_tokens,
              cache_write_tokens: next.usage.cache_write_tokens
            )
          None: Unit
        end
      else if ev_type == "error"
        err_t = case doc.get("error")
          Some(err_obj): err_obj.text_at("message") or "anthropic stream error"
          None: "anthropic stream error"
        end
        next.error_msg = Some(err_t)
      end
      next
  end
end
