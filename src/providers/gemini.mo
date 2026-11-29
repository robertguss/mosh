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

fn append_parts(a: List(Json), b: List(Json)) : List(Json)
  var out = a
  for item in b
    out = out.append(item)
  end
  out
end

fn encode_gemini_call_id(idx: Int, sig: Text) : Text
  clean = sig.trim
  if clean.empty?
    "gem_call_#{idx}"
  else
    "gem_call_#{idx}|ts:#{clean}"
  end
end

fn extract_thought_signature(call_id: Text) : Text
  if call_id.contains?("|ts:")
    call_id.split("|ts:").drop(1).join("|ts:").trim
  else
    ""
  end
end

fn encode_gemini_parts(m: TurnMessage) : List(Json)
  case m.role
    System: []
    User: [Json.Object({"text": Json.String(m.text)})]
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
        fc_obj = Json.Object({"name": Json.String(tc.name), "args": args_val})
        sig = extract_thought_signature(tc.id)
        part_obj = if sig.empty?
          Json.Object({"functionCall": fc_obj})
        else
          Json.Object({"functionCall": fc_obj, "thoughtSignature": Json.String(sig)})
        end
        parts = parts.append(part_obj)
      end
      if parts.empty?
        parts = [Json.Object({"text": Json.String("")})]
      end
      parts
    Tool:
      case m.tool_result
        Some(tr): [
          Json.Object({
            "functionResponse": Json.Object({
              "name": Json.String(tr.name),
              "response": Json.Object({"output": Json.String(tr.output)})
            })
          })
        ]
        None: [Json.Object({"text": Json.String(m.text)})]
      end
  end
end

fn to_gemini_tool_decl(t: Json) : Json
  tname = t.text_at("name") or "tool"
  tdesc = t.text_at("description") or ""
  tparams = case t.get("input_schema")
    Some(s): s
    None: t.get("parameters") or
      Json.Object({"type": Json.String("object"), "properties": Json.Object({})})
  end
  Json.Object({"name": Json.String(tname), "description": Json.String(tdesc), "parameters": tparams})
end

fn build_request_json(
  spec: ModelSpec,
  system_prompt: Text,
  messages: List(TurnMessage),
  tools_schema: List(Json)
) : Text
  var wire_turns = []
  var cur_role = ""
  var cur_parts = []
  for m in messages
    if not (m.role is System)
      wr = case m.role
        Assistant: "model"
        User | Tool | System: "user"
      end
      ps = encode_gemini_parts(m)
      if cur_role == wr
        cur_parts = append_parts(cur_parts, ps)
      else
        if not cur_role.empty?
          wire_turns = wire_turns.append((cur_role, cur_parts))
        end
        cur_role = wr
        cur_parts = ps
      end
    end
  end
  if not cur_role.empty?
    wire_turns = wire_turns.append((cur_role, cur_parts))
  end

  var contents = []
  for wt in wire_turns
    contents = contents.append(Json.Object({"role": Json.String(wt.0), "parts": Json.Array(wt.1)}))
  end

  var root = {
    "system_instruction": Json.Object({
      "parts": Json.Array([Json.Object({"text": Json.String(system_prompt)})])
    }),
    "contents": Json.Array(contents),
    "generationConfig": Json.Object({"maxOutputTokens": Json.int(spec.max_output_tokens)})
  }
  if not tools_schema.empty?
    decls = tools_schema.map(to_gemini_tool_decl)
    root = root.set("tools", Json.Array([Json.Object({"functionDeclarations": Json.Array(decls)})]))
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
                var pending_sig = ""
                for p in parts
                  part_sig = (
                    p.text_at("thoughtSignature") or (p.text_at("thought_signature") or "")
                  )
                    .trim
                  is_thought? = p.bool_at("thought") or false
                  if not is_thought?
                    if p.text_at("text") is Some(t)
                      next.text_buf = "#{next.text_buf}#{t}"
                      next.last_delta = "#{next.last_delta}#{t}"
                    end
                  end
                  case p.get("functionCall")
                    Some(fc):
                      fname = fc.text_at("name") or "unknown"
                      fargs = case fc.get("args")
                        Some(av): av.to_text
                        None: "{}"
                      end
                      eff_sig = if not part_sig.empty?: part_sig else: pending_sig
                      pending_sig = ""
                      tc_id = encode_gemini_call_id(next.tool_calls.size + 1, eff_sig)
                      next.tool_calls = next.tool_calls.append(
                        ToolCall(id: tc_id, name: fname, arguments_json: fargs)
                      )
                    None:
                      if not part_sig.empty?
                        pending_sig = part_sig
                      end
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
