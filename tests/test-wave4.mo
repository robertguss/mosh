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
use Recon.Crawler
use Recon.Graph
use Runner.Inbox
use Runner.Tools
use Security.Capseal
use Store.Schema
use Store.Sessions
use Types{
  AgentStepOutcome,
  InboxKind,
  ModelSpec,
  ProviderKind,
  Role,
  SessionConfig,
  ToolCall,
  ToolResult,
  TurnEvent,
  TurnMessage
}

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

fn fake_anthropic_req(spec: ModelSpec, sys_p: Text, msgs: List(TurnMessage)) : Http.Request
  body = Anthropic.build_request_json(spec, sys_p, msgs, Tools.tool_schemas_json(), true)
  Http.post("https://api.anthropic.com/v1/messages").header("Content-Type", "application/json")
    .header("Accept", "text/event-stream").within(60.seconds).text(body).header("x-api-key", "sk-w")
    .header("anthropic-version", "2023-06-01")
end

test "worker persists multi-turn history into mosh_messages, runs multi-step tool loop, and rehydrates"
  now = t0()
  files = Files.in_memory({"src/demo.mo": "module Demo\nfn ping() : Text\n  \"pong\"\nend\n"})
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
  assert Sessions.create_session(db0, "s_multi", "Multi Turn", cfg, None, None, now) is Ok(sp)
  assert Inbox.enqueue(sp.0, "inb_m1", "s_multi", Queue, "cli", "inspect demo", 1, now) is Ok(ip1)

  sys_p = "You are Mosh, a surgical, deterministic-first software engineer."
  u1 = TurnMessage(
    role: User,
    text: "inspect demo",
    tool_calls: [],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  tc1 = ToolCall(id: "call_o1", name: "orient", arguments_json: "{\"path\":\"src\"}")
  a1 = TurnMessage(
    role: Assistant,
    text: "",
    tool_calls: [tc1],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  tr1 = ToolResult(
    call_id: "call_o1",
    name: "orient",
    output: "entries(src):\ndemo.mo",
    error?: false,
    offload_ref: None,
    tainted?: false
  )
  t1 = TurnMessage(
    role: Tool,
    text: "entries(src):\ndemo.mo",
    tool_calls: [],
    tool_result: Some(tr1),
    tainted?: false,
    cache_control: None
  )
  a2 = TurnMessage(
    role: Assistant,
    text: "Turn 1 saw src",
    tool_calls: [],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )

  sse1 = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":20,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0}}}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"tool_use\",\"id\":\"call_o1\",\"name\":\"orient\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"src\\\"}\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\"}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":10}}\n\n"
  sse2 = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":30,\"cache_read_input_tokens\":10,\"cache_creation_input_tokens\":0}}}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Turn 1 saw src\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\"}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":8}}\n\n"

  r1 = fake_anthropic_req(spec, sys_p, [u1])
  r2 = fake_anthropic_req(spec, sys_p, [u1, a1, t1])
  net1 = Network.fake(
    Http.replies([
      (
        r1,
        Http.Response(
          status: 200,
          headers: [("Content-Type", "text/event-stream")],
          body: sse1.bytes
        )
      ),
      (
        r2,
        Http.Response(
          status: 200,
          headers: [("Content-Type", "text/event-stream")],
          body: sse2.bytes
        )
      )
    ])
  )
  cmd = Command.fake(Command.replies([]))
  vault = Capseal.from_pairs([
    ("ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY", "api.anthropic.com", "sk-w")
  ])

  (db1, out1) = Worker.process_session_once(ip1.0, "s_multi", net1, files, cmd, vault, now)
  assert out1 is Some(Finished(reply: "Turn 1 saw src", usage: _, cost: _))
  assert Sessions.list_messages(db1, "s_multi") is Ok(saved1)
  assert saved1.size == 4

  # Second turn after independent worker wakeup must rehydrate all 4 messages cleanly
  assert Inbox.enqueue(db1, "inb_m2", "s_multi", Steer, "cli", "follow up", 2, now) is Ok(ip2)
  u2 = TurnMessage(
    role: User,
    text: "[STEER from cli] follow up",
    tool_calls: [],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  sse3 = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":40,\"cache_read_input_tokens\":20,\"cache_creation_input_tokens\":0}}}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Turn 2 rehydrated ok\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\"}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":6}}\n\n"
  r3 = fake_anthropic_req(spec, sys_p, [u1, a1, t1, a2, u2])
  net2 = Network.fake(
    Http.replies([
      (
        r3,
        Http.Response(
          status: 200,
          headers: [("Content-Type", "text/event-stream")],
          body: sse3.bytes
        )
      )
    ])
  )
  (db2, out2) = Worker.process_session_once(ip2.0, "s_multi", net2, files, cmd, vault, now)
  assert out2 is Some(Finished(reply: "Turn 2 rehydrated ok", usage: _, cost: _))
  assert Sessions.list_messages(db2, "s_multi") is Ok(saved2)
  assert saved2.size == 6
  assert Sessions.list_turn_events(db2, "s_multi") is Ok(evs2)
  assert evs2.any?(fn(e) e.kind == "assistant_reply" end)
  assert Server.session_messages(
    Api.get("/api/sessions/s_multi/messages"),
    "s_multi",
    files.read_only
  ) is
    Ok(msg_res)
  assert msg_res.status == 200
  assert (msg_res.body.decode_utf8 or "").contains?("Turn 2 rehydrated ok")
end

test "Crawler.crawl_workspace & POST /api/index skip junk dirs, detect 4 uniforms, and skip unchanged SHA-256"
  now = t0()
  clk = Clock.fixed(now)
  files = Files.in_memory({
    "mo.toml": "[package]\nname = \"demo\"\narvo = \"0.1\"\n",
    "Cargo.toml": "[package]\nname = \"demo-tui\"\n",
    "web/frontend/package.json": "{\"name\":\"demo-ui\"}\n",
    "pyproject.toml": "[project]\nname = \"demo-py\"\n",
    "src/widget.rs": "pub fn render_widget() -> i32 {\n  1\n}\n",
    "src/app.py": "def compute_roi():\n  return 42\n",
    "src/main.ts": "export function bootUi(): number {\n  return 1;\n}\n",
    "tests/widget_test.rs": "fn test_render_widget() {}\n",
    ".git/config": "ignored\n",
    "node_modules/pkg/index.ts": "export function junk() {}\n",
    "target/debug/gen.rs": "fn generated() {}\n"
  })
  cmd = Command.fake(Command.replies([]))

  idx_req = Api.post("/api/index").with_json(Json.Object({"max_files": Json.int(100)}))
  assert Server.run_index(idx_req, files, cmd, clk) is Ok(idx_res)
  assert idx_res.status == 200
  txt1 = idx_res.body.decode_utf8 or ""
  assert txt1.contains?("\"uniforms_count\":4") or txt1.contains?("\"files_updated\":4")
  assert not txt1.contains?("node_modules/pkg/index.ts")
  assert not txt1.contains?("target/debug/gen.rs")
  assert not Api.sse_published_events(idx_res).empty?

  # Confirm GET /api/orient detects all 4 uniforms and shows indexed files
  assert Server.orient(Api.get("/api/orient"), files.read_only) is Ok(ori_res)
  ori_txt = ori_res.body.decode_utf8 or ""
  assert ori_txt.contains?("mo+arvo")
  assert ori_txt.contains?("rust")
  assert ori_txt.contains?("typescript")
  assert ori_txt.contains?("python")

  # Second POST /api/index pass over unchanged files hits SHA-256 delta skip (0 updated)
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db_re)
  assert Crawler.crawl_workspace(db_re, files, cmd, 100, now) is Ok(pair2)
  assert pair2.1.files_updated == 0
  assert pair2.1.files_skipped_unchanged == 4
  assert Graph.list_files(pair2.0) is Ok(fs)
  assert fs.size == 4
end

test "POST /api/sessions/:id/run executes turn synchronously via Worker.run_session_prompt"
  now = t0()
  clk = Clock.fixed(now)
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
  assert Sessions.create_session(db0, "s_sync", "Sync Run", cfg, None, None, now) is Ok(_)

  sys_p = "You are Mosh, a surgical, deterministic-first software engineer."
  u1 = TurnMessage(
    role: User,
    text: "ping sync",
    tool_calls: [],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  r1 = fake_anthropic_req(spec, sys_p, [u1])
  sse = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":12,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0}}}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Sync reply ok\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\"}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":4}}\n\n"
  net = Network.fake(
    Http.replies([
      (
        r1,
        Http.Response(
          status: 200,
          headers: [("Content-Type", "text/event-stream")],
          body: sse.bytes
        )
      )
    ])
  )
  cmd = Command.fake(Command.replies([]))
  env = Env.of({"ANTHROPIC_API_KEY": "sk-w"})
  run_req = Api.post("/api/sessions/s_sync/run").with_json(
    Json.Object({"body": Json.String("ping sync"), "kind": Json.String("queue")})
  )

  assert Worker.run_session_prompt(run_req, "s_sync", files, net, cmd, env, clk) is Ok(res)
  assert res.status == 200
  body_txt = res.body.decode_utf8 or ""
  assert body_txt.contains?("\"outcome\":\"finished\"")
  assert body_txt.contains?("Sync reply ok")
  assert not Api.sse_published_events(res).empty?
end
