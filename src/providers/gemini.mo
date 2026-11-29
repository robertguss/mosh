## Google Gemini (`generateContent` / `streamGenerateContent?alt=sse`) Wire Adapter.
module Providers.Gemini
expose endpoint_url, build_request_json, apply_sse_event
use Json
use Providers.Anthropic{StreamAcc}
use Types{ModelSpec, Role, TokenUsage, ToolCall, TurnMessage}

fn endpoint_url(spec: ModelSpec, stream?: Bool) : Text
  base = if spec.base_url.ends_with?("/"): spec.base_url.drop_suffix("/") or spec.base_url else: spec
    .base_url
  action = if stream?: "streamGenerateContent?alt=sse" else: "generateContent"
  "#{base}/v1beta/models/#{spec.model_id}:#{action}"
end

fn build_request_json(
  spec: ModelSpec,
  system_prompt: Text,
  messages: List(TurnMessage),
  tools_schema: List(Json)
) : Text
  var contents = []
  for m in messages
    case m.role
      System: Unit
      User: contents = contents.append(
        Json.Object({
          "role": Json.String("user"),
          "parts": Json.Array([Json.Object({"text": Json.String(m.text)})])
        })
      )
      Assistant:
        var parts = []
        if not m.text.empty?
          parts = parts.append(Json.Object({"text": Json.String(m.text)}))
        end
        for tc in m.tool_calls
          args_val = case Json.parse(tc.arguments_json)
            Ok(j): j
            Error(_): Json.Object({})
          end
          parts = parts.append(
            Json.Object({
              "functionCall": Json.Object({"name": Json.String(tc.name), "args": args_val})
            })
          )
        end
        contents = contents.append(
          Json.Object({"role": Json.String("model"), "parts": Json.Array(parts)})
        )
      Tool:
        case m.tool_result
          Some(tr):
            resp_part = Json.Object({
              "functionResponse": Json.Object({
                "name": Json.String(tr.name),
                "response": Json.Object({"output": Json.String(tr.output)})
              })
            })
            contents = contents.append(
              Json.Object({"role": Json.String("user"), "parts": Json.Array([resp_part])})
            )
          None: Unit
        end
    end
  end

  var root = {
    "system_instruction": Json.Object({
      "parts": Json.Array([Json.Object({"text": Json.String(system_prompt)})])
    }),
    "contents": Json.Array(contents),
    "generationConfig": Json.Object({"maxOutputTokens": Json.int(spec.max_output_tokens)})
  }
  if not tools_schema.empty?
    root = root.set(
      "tools",
      Json.Array([Json.Object({"functionDeclarations": Json.Array(tools_schema)})])
    )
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
      case doc.list_at("candidates")
        Some(cands):
          if cands.first is Some(c0)
            if c0.text_at("finishReason") is Some(fr)
              next.stop_reason = Some(fr)
            end
            parts_opt = case c0.get("content")
              Some(content_obj): content_obj.list_at("parts")
              None: None
            end
            case parts_opt
              Some(parts):
                for p in parts
                  if p.text_at("text") is Some(t)
                    next.text_buf = "#{next.text_buf}#{t}"
                    next.last_delta = "#{next.last_delta}#{t}"
                  end
                  case p.get("functionCall")
                    Some(fc):
                      fname = fc.text_at("name") or "unknown"
                      fargs = case fc.get("args")
                        Some(av): av.to_text
                        None: "{}"
                      end
                      tc_id = "gem_call_#{next.tool_calls.size + 1}"
                      next.tool_calls = next.tool_calls.append(
                        ToolCall(id: tc_id, name: fname, arguments_json: fargs)
                      )
                    None: Unit
                  end
                end
              None: Unit
            end
          end
        None: Unit
      end

      case doc.get("usageMetadata")
        Some(um):
          in_tok = um.int_at("promptTokenCount") or 0
          out_tok = um.int_at("candidatesTokenCount") or 0
          cr_tok = um.int_at("cachedContentTokenCount") or 0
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
