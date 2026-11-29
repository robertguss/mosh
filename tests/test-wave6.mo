## Wave 6 Verification Suite (`v0.2.0`):
## Tests rolling Anthropic prompt-cache breakpoints, cross-provider `last_delta` streaming with
## CapSeal redaction over `Daemon.SseBus`, seamless `AGENTS.md` auto-loading & rehydration,
## all 9 tools (`orient` impact/search, checkpointed `edit`, `memory`, `world`, `ctx_query`),
## authenticated `/internal/sse`, live `/api/sessions/:id/config`, and `/api/sessions/:id/undo`.
module TestWave6
use Api
use Command
use Context.CachePhysics
use Daemon.Server{DaemonError}
use Daemon.SseBus
use Http
use Json
use Providers.Anthropic
use Providers.Client
use Providers.Gemini
use Providers.OpenaiCompat
use Recon.Graph
use Runner.Inbox
use Runner.Loop
use Runner.Tools{ToolDispatchOutcome}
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
  TurnMessage
}
use Worlds.Checkpoint

fn t0() : Time
  Time.parse("2026-11-29T01:00:00Z") or stop "time"
end

fn test_spec() : ModelSpec
  ModelSpec(
    provider: AnthropicApi,
    base_url: "https://api.anthropic.com",
    model_id: "claude-sonnet-4-5",
    secret_env_name: "ANTHROPIC_API_KEY",
    max_output_tokens: 1024,
    context_window: 200000
  )
end

fn test_cfg(spec: ModelSpec) : SessionConfig
  SessionConfig(
    workspace_root: ".",
    root_model: spec,
    sub_model: spec,
    uniforms: [],
    max_cost_usd: 5.to_decimal,
    rlm_sub_budget_usd: 1.to_decimal,
    strict_sandbox?: true
  )
end

fn count_msg_breakpoints(msgs: List(Json)) : Int
  var count = 0
  for m in msgs
    for blk in (m.list_at("content") or [])
      if blk.get("cache_control") is Some(_)
        count += 1
      end
    end
  end
  count
end

test "Anthropic rolling cache_control anchors system plus at most the last 2 user messages"
  spec = test_spec()
  u1 = TurnMessage(
    role: User,
    text: "turn 1 prompt",
    tool_calls: [],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  a1 = TurnMessage(
    role: Assistant,
    text: "turn 1 reply",
    tool_calls: [],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  u2 = TurnMessage(
    role: User,
    text: "turn 2 prompt",
    tool_calls: [],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  a2 = TurnMessage(
    role: Assistant,
    text: "turn 2 reply",
    tool_calls: [],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  u3 = TurnMessage(
    role: User,
    text: "turn 3 prompt",
    tool_calls: [],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )

  encoded = Anthropic.build_request_json(
    spec,
    "Pinned system",
    [u1, a1, u2, a2, u3],
    Tools.tool_schemas_json(),
    true
  )
  assert Json.parse(encoded) is Ok(doc)
  sys_arr = doc.list_at("system") or []
  assert sys_arr.size == 1
  sys0 = sys_arr.first or Json.Null
  assert sys0.get("cache_control") is Some(_)

  wire_msgs = doc.list_at("messages") or []
  assert wire_msgs.size == 5
  assert count_msg_breakpoints(wire_msgs) == 2

  m0_blk = ((wire_msgs.get(0) or Json.Null).list_at("content") or []).first or Json.Null
  m2_blk = ((wire_msgs.get(2) or Json.Null).list_at("content") or []).first or Json.Null
  m4_blk = ((wire_msgs.get(4) or Json.Null).list_at("content") or []).first or Json.Null
  assert m0_blk.get("cache_control") is None
  assert m2_blk.get("cache_control") is Some(_)
  assert m4_blk.get("cache_control") is Some(_)
end

test "adapters track last_delta and complete_turn_streaming batches and redacts secrets over SseBus"
  a0 = Anthropic.empty_acc()
  a1 = Anthropic.apply_sse_event(
    a0,
    Some("content_block_delta"),
    "{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi \"}}"
  )
  assert a1.last_delta == "Hi "
  a2 = Anthropic.apply_sse_event(a1, Some("message_stop"), "{\"type\":\"message_stop\"}")
  assert a2.last_delta == ""

  g1 = Gemini.apply_sse_event(
    Anthropic.empty_acc(),
    "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Gem\"}]}}]}"
  )
  assert g1.last_delta == "Gem"

  o1 = OpenaiCompat.apply_sse_event(
    Anthropic.empty_acc(),
    "{\"choices\":[{\"delta\":{\"content\":\"Oai\"}}]}"
  )
  assert o1.last_delta == "Oai"

  # Streaming turn must publish redacted chunks to /internal/sse with X-Mosh-Internal-Token
  secret = "sk-ant-topsecret-999"
  stream_sse = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0}}}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Streaming output line with leak sk-ant-topsecret-999 here\\nDone.\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\"}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":9}}\n\n"
  net = Network.fake_scripted([
    (
      "POST",
      "https://api.anthropic.com/v1/messages",
      [
        Network.Respond(
          response: Http.Response(
            status: 200,
            headers: [("Content-Type", "text/event-stream")],
            body: stream_sse.bytes
          )
        )
      ]
    ),
    (
      "POST",
      "http://127.0.0.1:7799/internal/sse",
      [
        Network.Respond(response: Http.reply(200, "{\"ok\":true}")),
        Network.Respond(response: Http.reply(200, "{\"ok\":true}")),
        Network.Respond(response: Http.reply(200, "{\"ok\":true}"))
      ]
    )
  ])
  vault = Capseal.from_pairs([
    ("ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY", "api.anthropic.com", secret)
  ])
  bus_env = Env.of({
    "MO_SERVE_PORT": "7799",
    "MO_SERVE_BIND": "127.0.0.1",
    "MOSH_INTERNAL_TOKEN": "tok-123"
  })
  bus = SseBus.from_env(bus_env, net)
  u = TurnMessage(
    role: User,
    text: "hi",
    tool_calls: [],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  res = Client.complete_turn_streaming(net, vault, test_spec(), "sys", [u], [], bus, "s_str", 1)
  assert res is Ok(rep)
  assert rep.text.contains?("Done.")

  calls = net.recorded_calls()
  sse_calls = calls.filter(fn(c) c.url.contains?("/internal/sse") end)
  assert not sse_calls.empty?
  for c in sse_calls
    body_txt = c.body.decode_utf8 or ""
    assert not body_txt.contains?(secret)
    assert c.headers.any?(fn(h) h.0 == "X-Mosh-Internal-Token" and h.1 == "tok-123" end)
  end
  assert sse_calls.any?(fn(c) (c.body.decode_utf8 or "").contains?("[REDACTED:") end)
end

test "seamless governance autoload injects once, continues turn, and preserves pinned Role.System"
  now = t0()
  files = Files.in_memory({
    "pkg/AGENTS.md": "# Package Rule\nUse integer cents.\n",
    "pkg/mod.mo": "module Pkg\nfn val() : Int\n  1\nend\n"
  })
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)
  spec = test_spec()
  cfg = test_cfg(spec)
  assert Sessions.create_session(db0, "s_gov", "Gov", cfg, None, None, now) is Ok(sp)
  assert Inbox.enqueue(sp.0, "inb_g1", "s_gov", Queue, "cli", "check pkg", 1, now) is Ok(ip1)

  cmd = Command.fake(Command.replies([]))
  sys_p = Loop.build_session_system_prompt(ip1.0, files, cmd)
  sys_msg = TurnMessage(
    role: System,
    text: sys_p,
    tool_calls: [],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  assert Sessions.append_messages(ip1.0, "s_gov", [sys_msg], now) is Ok(db_sys)
  assert Loop.rehydrate_state(db_sys, "s_gov", "fallback-ignored") is Ok(st0)
  assert st0.system_prompt == sys_p

  sse1 = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":50,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":120}}}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"tool_use\",\"id\":\"call_s1\",\"name\":\"symbol\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"pkg/mod.mo\\\",\\\"start_line\\\":1,\\\"end_line\\\":5}\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\"}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":12}}\n\n"
  sse2 = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10,\"cache_read_input_tokens\":150,\"cache_creation_input_tokens\":0}}}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Applied package rule ok.\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\"}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":6}}\n\n"

  net = Network.fake_scripted([
    (
      "POST",
      "https://api.anthropic.com/v1/messages",
      [
        Network.Respond(
          response: Http.Response(
            status: 200,
            headers: [("Content-Type", "text/event-stream")],
            body: sse1.bytes
          )
        ),
        Network.Respond(
          response: Http.Response(
            status: 200,
            headers: [("Content-Type", "text/event-stream")],
            body: sse2.bytes
          )
        )
      ]
    )
  ])
  vault = Capseal.from_pairs([
    ("ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY", "api.anthropic.com", "sk-g")
  ])
  (db1, st1, outcome) = Loop.run_until_paused(db_sys, st0, net, files, cmd, vault, 4, now)
  assert outcome is Finished(reply: "Applied package rule ok.", usage: _, cost: _)
  assert st1.seen_governance.contains?("pkg/AGENTS.md")
  assert st1.messages.any?(fn(m) m.text.contains?("[GOVERNANCE AUTO-LOADED: pkg/AGENTS.md]") end)

  # Rehydrate in a fresh turn: system_prompt must remain byte-identical and seen_governance preserved.
  assert Loop.rehydrate_state(db1, "s_gov", "other") is Ok(st2)
  assert st2.system_prompt == sys_p
  assert CachePhysics.check_prefix_stability(
    st0.anchor,
    st2.system_prompt,
    Tools.tool_schemas_canonical_text()
  )
  assert st2.seen_governance.contains?("pkg/AGENTS.md")
  assert Tools.discover_governance_files(files, "pkg/mod.mo", st2.seen_governance).empty?
end

test "all 12 tools dispatch impact, search, checkpointed edit, undo, memory, and RLM script"
  schemas = Tools.tool_schemas_json()
  assert schemas.size == 12
  for s in schemas
    props = case s.path("input_schema.properties")
      Some(Json.Object(m)): m
      Some(Json.Null) | Some(Json.Boolean(_)) | Some(Json.Number(_)) | Some(Json.String(_)) | Some(
        Json.Array(_)
      ) | None: {}
    end
    for pair in props.entries
      assert not pair.0.contains?("?")
    end
  end

  now = t0()
  files = Files.in_memory({
    "mo.toml": "[package]\nname = \"demo\"\n",
    "src/lib.mo": "module Lib\nfn compute_fee(x: Int) : Int\n  x + 1\nend\n",
    "src/main.mo": "module Main\nfn run_order() : Int\n  compute_fee(5)\nend\n"
  })
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)
  cmd = Command.fake(
    Command.replies([
      (Command.spec("mo", ["--version"]), Command.ok_output("mo 0.4.2")),
      (
        Command.spec(
          "mo",
          [
            "sandbox-run",
            "--read-only",
            "--max-work",
            "1000000",
            "--timeout",
            "15",
            "--json",
            ".mosh/tmp/rlm_s9_7.mo"
          ]
        ),
        Command.ok_output("{\"answer\":42}")
      )
    ])
  )
  assert Graph.index_file(db0, files, cmd, "src/lib.mo", now) is Ok(p1)
  assert Graph.index_file(p1.0, files, cmd, "src/main.mo", now) is Ok(p2)
  vault = Capseal.from_pairs([])

  # orient impact + search
  o_imp = Tools.execute_tool_call(
    p2.0,
    "s9",
    1,
    ToolCall(
      id: "c1",
      name: "orient",
      arguments_json: "{\"path\":\"src/lib.mo\",\"mode\":\"impact\"}"
    ),
    files,
    cmd,
    vault,
    [],
    now
  )
  assert o_imp is
    ToolCompleted(
      db: db1,
      result: r_imp,
      tainted?: _,
      discovered_files: _,
      next_seq: seq1,
      rlm_cost_usd: _
    )
  assert not r_imp.error?
  assert r_imp.output.contains?("run_order")

  o_sch = Tools.execute_tool_call(
    db1,
    "s9",
    seq1,
    ToolCall(
      id: "c2",
      name: "orient",
      arguments_json: "{\"path\":\".\",\"mode\":\"search\",\"query\":\"compute_fee\"}"
    ),
    files,
    cmd,
    vault,
    [],
    now
  )
  assert o_sch is
    ToolCompleted(
      db: db2,
      result: r_sch,
      tainted?: _,
      discovered_files: _,
      next_seq: seq2,
      rlm_cost_usd: _
    )
  assert not r_sch.error?
  assert r_sch.output.contains?("src/lib.mo")

  # checkpointed edit + compact diff + world(action="undo")
  ed_res = Tools.execute_tool_call(
    db2,
    "s9",
    seq2,
    ToolCall(
      id: "c3",
      name: "edit",
      arguments_json: "{\"path\":\"src/lib.mo\",\"target\":\"  x + 1\",\"replacement\":\"  x + 2\",\"verify\":false}"
    ),
    files,
    cmd,
    vault,
    [],
    now
  )
  assert ed_res is
    ToolCompleted(
      db: db3,
      result: r_ed,
      tainted?: _,
      discovered_files: _,
      next_seq: seq3,
      rlm_cost_usd: _
    )
  assert not r_ed.error?
  assert r_ed.output.contains?("[checkpoint:")
  assert r_ed.output.contains?("--- a/src/lib.mo")
  assert files.read_text("src/lib.mo") is Ok(lib_edited)
  assert lib_edited.contains?("x + 2")

  un_res = Tools.execute_tool_call(
    db3,
    "s9",
    seq3,
    ToolCall(id: "c4", name: "world", arguments_json: "{\"action\":\"undo\"}"),
    files,
    cmd,
    vault,
    [],
    now
  )
  assert un_res is
    ToolCompleted(
      db: db4,
      result: r_un,
      tainted?: _,
      discovered_files: _,
      next_seq: seq4,
      rlm_cost_usd: _
    )
  assert not r_un.error?
  assert files.read_text("src/lib.mo") is Ok(lib_restored)
  assert lib_restored.contains?("x + 1")

  # memory save + search + verify
  ms_res = Tools.execute_tool_call(
    db4,
    "s9",
    seq4,
    ToolCall(
      id: "c5",
      name: "memory",
      arguments_json: "{\"action\":\"save\",\"id\":\"m_fee\",\"kind\":\"decision\",\"title\":\"Fee rule\",\"body\":\"Add fixed base fee\",\"linked_paths\":[\"src/lib.mo\"]}"
    ),
    files,
    cmd,
    vault,
    [],
    now
  )
  assert ms_res is
    ToolCompleted(
      db: db5,
      result: r_ms,
      tainted?: _,
      discovered_files: _,
      next_seq: seq5,
      rlm_cost_usd: _
    )
  assert not r_ms.error?

  mf_res = Tools.execute_tool_call(
    db5,
    "s9",
    seq5,
    ToolCall(id: "c6", name: "memory", arguments_json: "{\"action\":\"search\",\"query\":\"fee\"}"),
    files,
    cmd,
    vault,
    [],
    now
  )
  assert mf_res is
    ToolCompleted(
      db: db6,
      result: r_mf,
      tainted?: _,
      discovered_files: _,
      next_seq: seq6,
      rlm_cost_usd: _
    )
  assert r_mf.output.contains?("m_fee")

  mv_res = Tools.execute_tool_call(
    db6,
    "s9",
    seq6,
    ToolCall(id: "c7", name: "memory", arguments_json: "{\"action\":\"verify\",\"id\":\"m_fee\"}"),
    files,
    cmd,
    vault,
    [],
    now
  )
  assert mv_res is
    ToolCompleted(
      db: db7,
      result: r_mv,
      tainted?: _,
      discovered_files: _,
      next_seq: _,
      rlm_cost_usd: _
    )
  assert not r_mv.error?
  assert r_mv.output.contains?("conf=90%")

  # ctx_query(mode="script") executes sandbox-run cleanly
  sc_res = Tools.execute_tool_call(
    db7,
    "s9",
    7,
    ToolCall(
      id: "c8",
      name: "ctx_query",
      arguments_json: "{\"mode\":\"script\",\"script\":\"fn main(): Int = 42\\n\"}"
    ),
    files,
    cmd,
    vault,
    [],
    now
  )
  assert sc_res is
    ToolCompleted(
      db: _,
      result: r_sc,
      tainted?: _,
      discovered_files: _,
      next_seq: _,
      rlm_cost_usd: _
    )
  assert not r_sc.error?
  assert r_sc.output.contains?("42")
end

test "HTTP internal SSE guard, /api/sessions/:id/config model switch, and /api/sessions/:id/undo work"
  now = t0()
  clk = Clock.fixed(now)
  env = Env.of({"MOSH_INTERNAL_TOKEN": "sec_tok"})

  bad_peer = Api.post("/internal/sse").with_header("X-Mo-Peer-Ip", "10.0.0.5").with_json(
    Json.Object({
      "topic": Json.String("session:s1"),
      "event": Json.String("mosh.token.delta"),
      "payload": Json.Object({"delta": Json.String("x")})
    })
  )
  assert Server.publish_internal_sse(bad_peer, env) is Error(ApiUnauthorized(reason: _))

  bad_tok = Api.post("/internal/sse").with_header("X-Mo-Peer-Ip", "127.0.0.1").with_header(
    "X-Mosh-Internal-Token",
    "wrong"
  ).with_json(
    Json.Object({
      "topic": Json.String("session:s1"),
      "event": Json.String("mosh.token.delta"),
      "payload": Json.Object({"delta": Json.String("x")})
    })
  )
  assert Server.publish_internal_sse(bad_tok, env) is Error(ApiUnauthorized(reason: _))

  good_pub = Api.post("/internal/sse").with_header("X-Mo-Peer-Ip", "127.0.0.1").with_header(
    "X-Mosh-Internal-Token",
    "sec_tok"
  ).with_json(
    Json.Object({
      "topic": Json.String("session:s1"),
      "event": Json.String("mosh.token.delta"),
      "payload": Json.Object({"delta": Json.String("live!")})
    })
  )
  assert Server.publish_internal_sse(good_pub, env) is Ok(pub_res)
  assert pub_res.status == 200
  assert not Api.sse_published_events(pub_res).empty?

  files = Files.in_memory({"src/app.mo": "fn f() : Int = 1\n"})
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)
  assert Sessions.create_session(db0, "s_cfg", "Cfg", test_cfg(test_spec()), None, None, now) is
    Ok(sp)

  cfg_req = Api.post("/api/sessions/s_cfg/config").with_json(
    Json.Object({"provider": Json.String("gemini"), "model_id": Json.String("gemini-2.5-pro")})
  )
  assert Server.update_session_config(cfg_req, "s_cfg", files, clk) is Ok(cfg_res)
  assert cfg_res.status == 200
  assert (cfg_res.body.decode_utf8 or "").contains?("gemini-2.5-pro")

  assert Checkpoint.capture_checkpoint(
    sp.0,
    "cp_s_cfg_01",
    "s_cfg",
    "src/app.mo",
    "fn f() : Int = 1\n",
    "fn f() : Int = 2\n",
    now
  ) is
    Ok(_)
  assert files.write_text("src/app.mo", "fn f() : Int = 2\n") is Ok(_)

  assert Server.list_session_checkpoints(
    Api.get("/api/sessions/s_cfg/checkpoints"),
    "s_cfg",
    files.read_only
  ) is
    Ok(cps_res)
  assert (cps_res.body.decode_utf8 or "").contains?("cp_s_cfg_01")

  assert Server.undo_session_checkpoint(
    Api.post("/api/sessions/s_cfg/undo").with_json(Json.Object({})),
    "s_cfg",
    files,
    clk
  ) is
    Ok(undo_res)
  assert undo_res.status == 200
  assert files.read_text("src/app.mo") == Ok("fn f() : Int = 1\n")

  # Modifying file externally triggers 409 conflict on non-forced undo
  assert files.write_text("src/app.mo", "fn f() : Int = 999\n") is Ok(_)
  assert Server.undo_session_checkpoint(
    Api.post("/api/sessions/s_cfg/undo").with_json(Json.Object({})),
    "s_cfg",
    files,
    clk
  ) is
    Error(ApiConflict(reason: _))
end
