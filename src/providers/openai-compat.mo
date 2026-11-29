## OpenAI-Compatible Chat Completions Adapter (OpenRouter, DeepSeek, xAI, OpenAI, Ollama/llama.cpp).
module Providers.OpenaiCompat
expose endpoint_url, build_request_json, apply_sse_event
use Json
use Providers.Anthropic{StreamAcc}
use Types{ModelSpec, Role, TokenUsage, ToolCall, TurnMessage}

fn endpoint_url(spec: ModelSpec) : Text
  base = if spec.base_url.ends_with?("/"): spec.base_url.drop_suffix("/") or spec.base_url else: spec
    .base_url
  if base.ends_with?("/chat/completions")
    base
  else if base.ends_with?("/v1")
    "#{base}/chat/completions"
  else
    "#{base}/v1/chat/completions"
  end
end

fn build_request_json(
  spec: ModelSpec,
  system_prompt: Text,
  messages: List(TurnMessage),
  tools_schema: List(Json),
  stream?: Bool
) : Text
  var msgs = [Json.Object({"role": Json.String("system"), "content": Json.String(system_prompt)})]
  for m in messages
    case m.role
      System: Unit
      User: msgs = msgs.append(
        Json.Object({"role": Json.String("user"), "content": Json.String(m.text)})
      )
      Assistant:
        var obj = {"role": Json.String("assistant"), "content": Json.String(m.text)}
        if not m.tool_calls.empty?
          var tcs = []
          for tc in m.tool_calls
            tcs = tcs.append(
              Json.Object({
                "id": Json.String(tc.id),
                "type": Json.String("function"),
                "function": Json.Object({
                  "name": Json.String(tc.name),
                  "arguments": Json.String(tc.arguments_json)
                })
              })
            )
          end
          obj = obj.set("tool_calls", Json.Array(tcs))
        end
        msgs = msgs.append(Json.Object(obj))
      Tool:
        case m.tool_result
          Some(tr): msgs = msgs.append(
            Json.Object({
              "role": Json.String("tool"),
              "tool_call_id": Json.String(tr.call_id),
              "content": Json.String(tr.output)
            })
          )
          None: Unit
        end
    end
  end

  var openai_tools = []
  for t in tools_schema
    tname = t.text_at("name") or "tool"
    tdesc = t.text_at("description") or ""
    tparams = t.get("input_schema") or (t.get("parameters") or Json.Object({}))
    openai_tools = openai_tools.append(
      Json.Object({
        "type": Json.String("function"),
        "function": Json.Object({
          "name": Json.String(tname),
          "description": Json.String(tdesc),
          "parameters": tparams
        })
      })
    )
  end

  var root = {
    "model": Json.String(spec.model_id),
    "max_tokens": Json.int(spec.max_output_tokens),
    "stream": Json.Boolean(stream?),
    "messages": Json.Array(msgs)
  }
  if stream?
    root = root.set("stream_options", Json.Object({"include_usage": Json.Boolean(true)}))
  end
  if not openai_tools.empty?
    root = root.set("tools", Json.Array(openai_tools))
  end
  Json.Object(root).to_text
end

fn apply_sse_event(acc: StreamAcc, data_json: Text) : StreamAcc
  var clean_acc = acc
  clean_acc.last_delta = ""
  trimmed = data_json.trim
  if trimmed.empty? or trimmed == "[DONE]"
    return clean_acc
  end
  case Json.parse(trimmed)
    Error(_): return clean_acc
    Ok(doc):
      var next = clean_acc
      case doc.list_at("choices")
        Some(choices):
          if choices.first is Some(c0)
            if c0.text_at("finish_reason") is Some(fr)
              next.stop_reason = Some(fr)
            end
            case c0.get("delta")
              Some(delta):
                if delta.text_at("content") is Some(txt)
                  next.text_buf = "#{next.text_buf}#{txt}"
                  next.last_delta = "#{next.last_delta}#{txt}"
                end
                case delta.list_at("tool_calls")
                  Some(tcs):
                    for tc in tcs
                      if tc.get("function") is Some(fn_obj)
                        if tc.text_at("id") is Some(tid)
                          case (next.cur_tool_id, next.cur_tool_name)
                            (Some(prev_id), Some(prev_name)):
                              args_prev = if next.cur_tool_args.trim.empty?: "{}" else: next
                                .cur_tool_args
                              next.tool_calls = next.tool_calls.append(
                                ToolCall(id: prev_id, name: prev_name, arguments_json: args_prev)
                              )
                            _: Unit
                          end
                          next.cur_tool_id = Some(tid)
                          next.cur_tool_name = fn_obj.text_at("name")
                          next.cur_tool_args = fn_obj.text_at("arguments") or ""
                        else
                          frag = fn_obj.text_at("arguments") or ""
                          next.cur_tool_args = "#{next.cur_tool_args}#{frag}"
                        end
                      end
                    end
                  None: Unit
                end
              None: Unit
            end
          end
        None: Unit
      end

      case doc.get("usage")
        Some(u):
          in_tok = u.int_at("prompt_tokens") or 0
          out_tok = u.int_at("completion_tokens") or 0
          cr_tok = case u.get("prompt_tokens_details")
            Some(ptd): ptd.int_at("cached_tokens") or 0
            None: 0
          end
          eff_in = if in_tok > cr_tok
            in_tok - cr_tok
          else
            in_tok
          end
          next.usage = TokenUsage(
            input_tokens: eff_in,
            output_tokens: out_tok,
            cache_read_tokens: cr_tok,
            cache_write_tokens: 0
          )
        None: Unit
      end

      case doc.get("error")
        Some(err_obj):
          if err_obj.text_at("message") is Some(msg)
            next.error_msg = Some(msg)
          end
        None: Unit
      end
      next
  end
end
