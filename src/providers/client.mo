## Unified Multi-Provider Model Router & CapSeal-Gated SSE Client:
## Routes between `root_model` and `sub_model` across Anthropic, Gemini, and OpenAI-compatible
## endpoints using incremental `Http.open_stream` + `Http.next_sse_event` and exact 128-bit billing.
module Providers.Client
expose ModelReply(..),
ProviderError(..),
to_text,
choose_model,
resolve_provider_preset,
complete_turn,
complete_turn_streaming,
complete_turn_cancellable
use Daemon.SseBus
use Http
use Json
use Providers.Anthropic
use Providers.Gemini
use Providers.OpenaiCompat
use Providers.Pricing
use Security.Capseal{SealError}
use Types{CostBreakdown, ModelSpec, ProviderKind, SessionConfig, TokenUsage, ToolCall, TurnMessage}

struct ModelReply
  text: Text
  tool_calls: List(ToolCall)
  stop_reason: Option(Text)
  usage: TokenUsage
  cost: CostBreakdown
end

enum ProviderError
  AuthDenied(SealError)
  HttpFailed(reason: Text)
  StreamApiError(reason: Text)
  StreamCancelled(partial_text: Text)
end

fn to_text(err: ProviderError) : Text
  case err
    AuthDenied(se): Capseal.to_text(se)
    HttpFailed(reason: r): "provider http failure: #{r}"
    StreamApiError(reason: r): "provider api error: #{r}"
    StreamCancelled(partial_text: _): "turn cancelled by user"
  end
end

fn choose_model(cfg: SessionConfig, sub_task?: Bool) : ModelSpec
  if sub_task?
    cfg.sub_model
  else
    cfg.root_model
  end
end

## Resolves canonical `(ProviderKind, default_base_url, default_secret_env_name, default_model_id)`
## presets for supported cloud and local providers.
fn resolve_provider_preset(raw_provider: Text) : (ProviderKind, Text, Text, Text)
  low = raw_provider.trim.ascii_lowercase
  if low == "gemini" or low == "google"
    (GeminiApi, "https://generativelanguage.googleapis.com", "GEMINI_API_KEY", "gemini-3.8-flash")
  else if low == "openai" or low == "openai-compat"
    (OpenAiCompatApi, "https://api.openai.com", "OPENAI_API_KEY", "gpt-4.1")
  else if low == "openrouter"
    (
      OpenAiCompatApi,
      "https://openrouter.ai/api/v1",
      "OPENROUTER_API_KEY",
      "anthropic/claude-sonnet-4"
    )
  else if low == "deepseek"
    (OpenAiCompatApi, "https://api.deepseek.com", "DEEPSEEK_API_KEY", "deepseek-chat")
  else if low == "ollama" or low == "local"
    (OpenAiCompatApi, "http://127.0.0.1:11434", "LOCAL_NO_AUTH", "qwen2.5-coder:7b")
  else if low == "vllm"
    (OpenAiCompatApi, "http://127.0.0.1:8000", "LOCAL_NO_AUTH", "Qwen/Qwen2.5-Coder-7B-Instruct")
  else if low == "lmstudio"
    (OpenAiCompatApi, "http://127.0.0.1:1234", "LOCAL_NO_AUTH", "local-model")
  else
    (AnthropicApi, "https://api.anthropic.com", "ANTHROPIC_API_KEY", "claude-sonnet-4-5")
  end
end

fn finalize_acc(acc: Anthropic.StreamAcc) : Anthropic.StreamAcc
  var next = acc
  case (next.cur_tool_id, next.cur_tool_name)
    (Some(tid), Some(tname)):
      args = if next.cur_tool_args.trim.empty?
        "{}"
      else
        next.cur_tool_args
      end
      next.tool_calls = next.tool_calls.append(ToolCall(id: tid, name: tname, arguments_json: args))
      next.cur_tool_id = None
      next.cur_tool_name = None
      next.cur_tool_args = ""
    (None, _): Unit
    (_, None): Unit
  end
  next
end

fn emit_token_chunk(
  bus: SseBus.Publisher,
  vault: Capseal.Vault,
  session_id: Text,
  step: Int,
  chunk: Text
) : Unit
  if session_id.empty? or chunk.empty?
    return Unit
  end
  clean = Capseal.redact_secrets(vault, chunk)
  SseBus.emit(
    bus,
    "session:#{session_id}",
    "mosh.token.delta",
    Json.Object({
      "session_id": Json.String(session_id),
      "step": Json.int(step),
      "delta": Json.String(clean)
    })
  )
end

fn cancel_requested?(files_opt: Option(Files), cancel_path: Option(Text)) : Bool
  case (files_opt, cancel_path)
    (Some(fs), Some(p)): fs.exists?(p)
    (None, _) | (_, None): false
  end
end

fn fold_sse_stream(
  stream: Http.Stream,
  provider: ProviderKind,
  acc: Anthropic.StreamAcc,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  session_id: Text,
  step: Int,
  files_opt: Option(Files),
  cancel_path: Option(Text)
) : Result(Anthropic.StreamAcc, ProviderError)
  var cur_stream = stream
  var cur_acc = acc
  var pending = ""
  while true
    if cancel_requested?(files_opt, cancel_path)
      emit_token_chunk(bus, vault, session_id, step, pending)
      return Error(StreamCancelled(partial_text: Capseal.redact_secrets(vault, cur_acc.text_buf)))
    end
    case Http.next_sse_event(cur_stream)
      Error(he):
        emit_token_chunk(bus, vault, session_id, step, pending)
        return Error(HttpFailed(reason: Capseal.redact_secrets(vault, he.to_text)))
      Ok(pair):
        case pair.0
          None:
            emit_token_chunk(bus, vault, session_id, step, pending)
            return Ok(finalize_acc(cur_acc))
          Some(ev):
            cur_stream = pair.1
            cur_acc = case provider
              AnthropicApi: Anthropic.apply_sse_event(cur_acc, ev.event, ev.data)
              GeminiApi: Gemini.apply_sse_event(cur_acc, ev.data)
              OpenAiCompatApi: OpenaiCompat.apply_sse_event(cur_acc, ev.data)
            end
            if not cur_acc.last_delta.empty?
              pending = "#{pending}#{cur_acc.last_delta}"
            end
            should_flush = pending.byte_count >= 32 or
              pending.contains?("\n") or (cur_acc.cur_tool_id is Some(_))
            if should_flush and not pending.empty?
              emit_token_chunk(bus, vault, session_id, step, pending)
              pending = ""
            end
            case cur_acc.error_msg
              Some(emsg):
                emit_token_chunk(bus, vault, session_id, step, pending)
                return Error(StreamApiError(reason: Capseal.redact_secrets(vault, emsg)))
              None: Unit
            end
        end
    end
  end
  emit_token_chunk(bus, vault, session_id, step, pending)
  Ok(finalize_acc(cur_acc))
end

## Sends a streaming SSE turn request gated by `CapSeal.authorize_header`, checks an optional
## lock-free cancellation file between SSE events, emits `mosh.token.delta`, and computes cost.
fn complete_turn_cancellable(
  net: Network,
  vault: Capseal.Vault,
  spec: ModelSpec,
  system_prompt: Text,
  messages: List(TurnMessage),
  tools_schema: List(Json),
  bus: SseBus.Publisher,
  session_id: Text,
  step: Int,
  files_opt: Option(Files),
  cancel_path: Option(Text)
) : Result(ModelReply, ProviderError)
  if cancel_requested?(files_opt, cancel_path)
    return Error(StreamCancelled(partial_text: ""))
  end
  url = case spec.provider
    AnthropicApi: Anthropic.endpoint_url(spec)
    GeminiApi: Gemini.endpoint_url(spec, true)
    OpenAiCompatApi: OpenaiCompat.endpoint_url(spec)
  end

  secret_opt = try Capseal.authorize_header_or_local(vault, spec.secret_env_name, url).map_error(
    fn(se) AuthDenied(se) end
  )

  body_json = case spec.provider
    AnthropicApi: Anthropic.build_request_json(spec, system_prompt, messages, tools_schema, true)
    GeminiApi: Gemini.build_request_json(spec, system_prompt, messages, tools_schema)
    OpenAiCompatApi: OpenaiCompat.build_request_json(
      spec,
      system_prompt,
      messages,
      tools_schema,
      true
    )
  end

  var base_req = Http.post(url).header("Content-Type", "application/json").header(
    "Accept",
    "text/event-stream"
  ).within(60.seconds).text(body_json)
  if url.contains?("openrouter.ai")
    base_req = base_req.header("HTTP-Referer", "https://github.com/robertguss/mosh").header(
      "X-Title",
      "mosh"
    )
  end

  authed_req = case (spec.provider, secret_opt)
    (AnthropicApi, Some(sec)): base_req.header("x-api-key", sec).header(
      "anthropic-version",
      "2023-06-01"
    )
    (GeminiApi, Some(sec)): base_req.header("x-goog-api-key", sec)
    (AnthropicApi, None) | (GeminiApi, None): return Error(
      AuthDenied(Capseal.MissingSecret(env_name: spec.secret_env_name))
    )
    (OpenAiCompatApi, Some(sec)): base_req.header("Authorization", "Bearer #{sec}")
    (OpenAiCompatApi, None): base_req
  end

  case Http.open_stream(authed_req, net)
    Error(he): Error(HttpFailed(reason: Capseal.redact_secrets(vault, he.to_text)))
    Ok(st0):
      status = Http.stream_status(st0)
      if status < 200 or status >= 300
        return case Http.collect(st0)
          Ok(resp):
            txt = resp.body.decode_utf8 or "status #{status}"
            Error(HttpFailed(reason: "HTTP #{status}: #{Capseal.redact_secrets(vault, txt)}"))
          Error(_): Error(HttpFailed(reason: "HTTP #{status}"))
        end
      end
      final_acc = try fold_sse_stream(
        st0,
        spec.provider,
        Anthropic.empty_acc(),
        vault,
        bus,
        session_id,
        step,
        files_opt,
        cancel_path
      )
      rate = Pricing.catalog_price_for_spec(spec)
      cost = Pricing.compute_cost(final_acc.usage, rate)
      Ok(
        ModelReply(
          text: final_acc.text_buf,
          tool_calls: final_acc.tool_calls,
          stop_reason: final_acc.stop_reason,
          usage: final_acc.usage,
          cost: cost
        )
      )
  end
end

## Sends a streaming SSE turn request gated by `CapSeal.authorize_header`, emits batched live
## `mosh.token.delta` events over `bus`, and computes exact USD cost.
fn complete_turn_streaming(
  net: Network,
  vault: Capseal.Vault,
  spec: ModelSpec,
  system_prompt: Text,
  messages: List(TurnMessage),
  tools_schema: List(Json),
  bus: SseBus.Publisher,
  session_id: Text,
  step: Int
) : Result(ModelReply, ProviderError)
  complete_turn_cancellable(
    net,
    vault,
    spec,
    system_prompt,
    messages,
    tools_schema,
    bus,
    session_id,
    step,
    None,
    None
  )
end

## Sends a streaming SSE turn request gated by `CapSeal.authorize_header` and computes exact USD cost.
fn complete_turn(
  net: Network,
  vault: Capseal.Vault,
  spec: ModelSpec,
  system_prompt: Text,
  messages: List(TurnMessage),
  tools_schema: List(Json)
) : Result(ModelReply, ProviderError)
  complete_turn_streaming(
    net,
    vault,
    spec,
    system_prompt,
    messages,
    tools_schema,
    SseBus.disabled(net),
    "",
    0
  )
end
