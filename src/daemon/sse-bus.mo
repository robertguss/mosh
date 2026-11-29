## Leaf Loopback SSE Publisher for Mid-Turn Streaming (`mo serve`):
## Sends best-effort delta/tool events over `MO_SERVE_BIND:MO_SERVE_PORT` to `/internal/sse`
## using an isolated loopback-pinned `Network` capability and `MOSH_INTERNAL_TOKEN`.
module Daemon.SseBus
expose Publisher(..), disabled, from_env, emit
use Http
use Json

struct Publisher
  base_url: Option(Text)
  token: Option(Text)
  net: Network
end

fn disabled(net: Network) : Publisher
  Publisher(base_url: None, token: None, net: net)
end

fn from_env(env: Env, net: Network) : Publisher
  port = (env.get("MO_SERVE_PORT") or "").trim
  if port.empty?
    return disabled(net)
  end
  raw_bind = (env.get("MO_SERVE_BIND") or "127.0.0.1").trim
  bind = if raw_bind.empty? or raw_bind == "0.0.0.0"
    "127.0.0.1"
  else
    raw_bind
  end
  tok_opt = case env.get("MOSH_INTERNAL_TOKEN")
    Some(t) if not t.trim.empty?: Some(t.trim)
    Some(_) | None: None
  end
  host_port = "#{bind}:#{port}"
  pinned = net.allow_hosts([host_port])
  Publisher(base_url: Some("http://#{host_port}"), token: tok_opt, net: pinned)
end

fn emit(pub: Publisher, topic: Text, event_name: Text, payload: Json) : Unit
  case pub.base_url
    None: Unit
    Some(base):
      body = Json.Object({
        "topic": Json.String(topic),
        "event": Json.String(event_name),
        "payload": payload
      })
      req0 = Http.post("#{base}/internal/sse").within(400.milliseconds).json(body)
      req = case pub.token
        Some(tok): req0.header("X-Mosh-Internal-Token", tok)
        None: req0
      end
      case req.send(pub.net)
        Ok(_): Unit
        Error(_): Unit
      end
  end
end
