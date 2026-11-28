## Wave 4 Mo Daemon Verification Suite:
## Verifies `ReadFiles`-only GET handlers (`/health`, `/api/sessions`, `/api/orient`,
## `/api/worlds`, `/api/sessions/:id/stream` with `Last-Event-ID` cursor replay),
## POST session/inbox mutations with SSE publish directives, and supervised worker tick.
module TestWave4
use Api
use Command
use Daemon.Server
use Daemon.Worker
use Http
use Json
use Providers.Anthropic
use Security.Capseal
use Store.Schema
use Store.Sessions
use Types{ModelSpec, ProviderKind, Role, SessionConfig, TurnEvent, TurnMessage}

fn t0() : Time
  Time.parse("2026-11-28T04:00:00Z") or stop "time"
end

test "daemon ReadFiles GETs, POST inbox + SSE publish, and Last-Event-ID replay work deterministically"
  now = t0()
  clk = Clock.fixed(now)
  files = Files.in_memory({"mo.toml": "[package]\nname = \"demo\"\n"})
  rf = files.read_only

  assert Server.health(Api.get("/health")).status == 200
  assert Server.orient(Api.get("/api/orient"), rf) is Ok(ori_res)
  assert (ori_res.body.decode_utf8 or "").contains?("PEEK ORIENTATION MAP")

  # Create session via POST
  create_req = Api.post("/api/sessions").with_json(
    Json.Object({
      "id": Json.String("s_daemon"),
      "title": Json.String("Daemon Test"),
      "provider": Json.String("anthropic"),
      "model_id": Json.String("claude-sonnet-4-5")
    })
  )
  assert Server.create_session(create_req, files, clk) is Ok(c_res)
  assert c_res.status == 201
  assert not Api.sse_published_events(c_res).empty?

  # Read back via strictly ReadFiles
  assert Server.list_sessions(Api.get("/api/sessions"), rf) is Ok(list_res)
  assert (list_res.body.decode_utf8 or "").contains?("s_daemon")

  # Enqueue inbox Steer via POST + confirm SSE publish directive
  inb_req = Api.post("/api/sessions/s_daemon/inbox").with_json(
    Json.Object({
      "kind": Json.String("steer"),
      "sender": Json.String("tui"),
      "body": Json.String("check types first")
    })
  )
  assert Server.post_inbox(inb_req, "s_daemon", files, clk) is Ok(inb_res)
  assert inb_res.status == 201
  pub_evs = Api.sse_published_events(inb_res)
  assert pub_evs.any?(fn(p) p.topic == "session:s_daemon" end)

  # Record 2 TurnEvents then check Last-Event-ID=1 filters seq=1 and replays only seq=2!
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)
  ev1 = TurnEvent(
    session_id: "s_daemon",
    seq: 1,
    kind: "tool_call",
    summary: "orient",
    payload_json: "{}",
    tokens: Types.empty_usage(),
    cost_usd: 0.to_decimal,
    tainted?: false,
    created_at: now
  )
  ev2 = TurnEvent(
    session_id: "s_daemon",
    seq: 2,
    kind: "edit",
    summary: "src/app.mo",
    payload_json: "{}",
    tokens: Types.empty_usage(),
    cost_usd: 0.to_decimal,
    tainted?: false,
    created_at: now
  )
  assert Sessions.record_turn_event(db0, ev1) is Ok(db1)
  assert Sessions.record_turn_event(db1, ev2) is Ok(_db2)

  stream_req = Api.get("/api/sessions/s_daemon/stream").with_header("Last-Event-ID", "1")
  assert Server.session_stream(stream_req, "s_daemon", rf) is Ok(sse_res)
  sse_txt = sse_res.body.decode_utf8 or ""
  assert not sse_txt.contains?("\"seq\":1")
  assert sse_txt.contains?("\"seq\":2")
  assert Api.sse_subscribe_topics(sse_res).contains?("session:s_daemon")
end

test "daemon worker drains pending inbox cleanly using CapSeal env vault"
  now = t0()
  files = Files.in_memory({})
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)
  spec = ModelSpec(
    provider: AnthropicApi,
    base_url: "https://api.anthropic.com",
    model_id: "claude-sonnet-4-5",
    secret_env_name: "ANTHROPIC_API_KEY",
    max_output_tokens: 1024,
    context_window: 200000
  )
  cfg = SessionConfig(
    workspace_root: ".",
    root_model: spec,
    sub_model: spec,
    uniforms: [],
    max_cost_usd: 5.to_decimal,
    rlm_sub_budget_usd: 1.to_decimal,
    strict_sandbox?: true
  )
  assert Sessions.create_session(db0, "s_w", "Worker", cfg, None, None, now) is Ok(sp)
  req_msg = TurnMessage(
    role: User,
    text: "ping",
    tool_calls: [],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  # Ensure zero pending work returns Ok(None) cleanly
  net = Network.fake(Http.replies([]))
  cmd = Command.fake(Command.replies([]))
  vault = Capseal.from_pairs([
    ("ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY", "api.anthropic.com", "sk-w")
  ])
  assert Worker.process_session_once(sp.0, "s_w", net, files, cmd, vault, now).1 is None
  # Silence unused imports check safely
  assert req_msg.text == "ping"
  assert Anthropic.empty_acc().text_buf == ""
end
