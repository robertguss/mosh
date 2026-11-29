## Wave 8 Verification Suite (`v0.4.0`):
## Verifies all 4 v0.4.0 workstreams deterministically:
## 1. Scoped sub-agent delegation (role allowlists, depth limit 2, exact USD budget, taint fork, isolated world, HTTP cost roll-up).
## 2. `.mosh/policy.json` engine (globs, precedence, shell-chaining/refactor smuggling rejection, `auto_approve` enforcement, `/api/policy`, `/api/diagnostics`, `?live_only=1` SSE).
## 3. Multi-provider parity & local loopback models (`Capseal.is_loopback_url?`, `authorize_header_or_local`, presets, `$0` pricing, `update_session_config`).
## 4. Self-growing extensions UX (confinement, verification gate, admin approval, `mo sandbox-run`, `HashDriftDetected`, `disable_extension`, HTTP/tool integration).
module TestWave8
use Api
use Command
use Daemon.Server
use Extensions.Host{ExtError}
use Http
use Json
use Providers.Anthropic
use Providers.Client
use Providers.Pricing
use Runner.Delegate{DelegateError}
use Runner.Inbox
use Runner.Loop
use Runner.Tools{ToolDispatchOutcome}
use Security.Approvals
use Security.Capseal{SealError}
use Security.Policy{PolicyVerdict}
use Store.Schema
use Store.Sessions
use Store.Taint
use Types{
  AgentStepOutcome,
  InboxKind,
  ModelSpec,
  ProviderKind,
  Role,
  SessionConfig,
  ToolCall,
  ToolResult,
  TurnMessage
}

fn t0() : Time
  Time.parse("2026-11-29T12:00:00Z") or stop "time"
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

fn test_cfg(spec: ModelSpec, budget: Decimal) : SessionConfig
  SessionConfig(
    workspace_root: ".",
    root_model: spec,
    sub_model: spec,
    uniforms: [],
    max_cost_usd: budget,
    rlm_sub_budget_usd: 1.to_decimal,
    strict_sandbox?: true
  )
end

fn fake_anthropic_req(spec: ModelSpec, sys_p: Text, msgs: List(TurnMessage)) : Http.Request
  body = Anthropic.build_request_json(spec, sys_p, msgs, Tools.tool_schemas_json(), true)
  Http.post("https://api.anthropic.com/v1/messages").header("Content-Type", "application/json")
    .header("Accept", "text/event-stream").within(60.seconds).text(body).header(
      "x-api-key",
      "sk-w8"
    ).header("anthropic-version", "2023-06-01")
end

test "scoped sub-agent delegation enforces role allowlists, depth, budget, taint fork, isolated world, and HTTP cost roll-up"
  now = t0()
  files = Files.in_memory({"src/main.mo": "module Main\nfn run() : Int = 0\n"})
  cmd = Command.fake(Command.replies([]))
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)

  # Role allowlists never expose `shell` or `mcp`, and disable nested `delegate` at depth 2.
  for r in ["research", "implement", "verify"]
    ts = Delegate.allowed_tools_for_role(r, 1)
    assert not ts.contains?("shell")
    assert not ts.contains?("mcp")
  end
  assert not Delegate.allowed_tools_for_role("research", 1).contains?("edit")
  assert not Delegate.allowed_tools_for_role("verify", 1).contains?("edit")
  assert Delegate.allowed_tools_for_role("implement", 1).contains?("delegate")
  assert not Delegate.allowed_tools_for_role("implement", 2).contains?("delegate")

  cfg = test_cfg(test_spec(), 5.to_decimal)
  assert Sessions.create_session(db0, "p1", "Parent", cfg, None, None, now) is Ok(sp)
  assert Taint.ensure_session(sp.0, "p1", now) is Ok(tp0)
  assert Taint.record_untrusted(tp0.0, "p1", "mcp:github", now) is Ok(tp1)

  # Depth limit >= 2 is rejected fail-closed.
  assert Delegate.prepare_delegation(
    tp1.0,
    files,
    cmd,
    "del_deep",
    "p1",
    cfg,
    0.to_decimal,
    Delegate.max_delegation_depth,
    "research",
    "inspect",
    false,
    None,
    now
  ) is
    Error(DelDepthLimit(depth: 2, max_depth: 2))

  # Parent budget exhaustion refused cleanly.
  assert Delegate.prepare_delegation(
    tp1.0,
    files,
    cmd,
    "del_broke",
    "p1",
    cfg,
    5.to_decimal,
    0,
    "research",
    "inspect",
    false,
    None,
    now
  ) is
    Error(DelBudgetRefused(reason: _))

  # Valid implement delegation with isolated world inherits parent taint monotonically.
  assert Delegate.prepare_delegation(
    tp1.0,
    files,
    cmd,
    "del_1",
    "p1",
    cfg,
    1.to_decimal,
    0,
    "implement",
    "refactor helper",
    true,
    Some(3.to_decimal),
    now
  ) is
    Ok(prep)
  db1 = prep.0
  rec = prep.1
  ws_opt = prep.2
  assert rec.depth == 1
  assert rec.budget_usd == 3.to_decimal
  assert rec.tainted?
  assert rec.world_id is Some("w_del_1")
  assert ws_opt is Some(_)

  cost_usd = 25.to_decimal / 100.to_decimal
  assert Delegate.complete_delegation_locked(
    files,
    "del_1",
    "completed",
    "refactored ok",
    cost_usd,
    true,
    now
  ) is
    Ok(done_rec)
  assert done_rec.cost_usd == cost_usd
  assert done_rec.tainted?

  # HTTP GET /api/sessions/:id/delegations & /api/sessions/:id/cost roll up delegation cost.
  rf = files.read_only
  assert Server.list_session_delegations(Api.get("/api/sessions/p1/delegations"), "p1", rf) is
    Ok(del_res)
  del_body = del_res.body.decode_utf8 or ""
  assert del_body.contains?("\"del_1\"")
  assert del_body.contains?("\"refactored ok\"")

  assert Server.session_cost_breakdown(Api.get("/api/sessions/p1/cost"), "p1", rf) is Ok(cost_res)
  assert Json.parse(cost_res.body.decode_utf8 or "") is Ok(cost_json)
  assert (cost_json.text_at("delegation_cost_usd") or "") == "0.25"
  # Confirm db1 handle cleanly referenced
  assert Delegate.list_delegations(db1, "p1").map(fn(ds) ds.size end) == Ok(1)
end

test "policy.json precedence, shell-chaining/refactor smuggling guards, auto_approve enforcement, diagnostics, and live_only SSE"
  assert Policy.glob_match?("docs/**/*.md", "docs/guides/v04.md")
  assert not Policy.glob_match?("docs/*.md", "docs/guides/v04.md")
  assert Policy.glob_match?("src/test?.mo", "src/test8.mo")

  policy_json = "{\"rules\":[{\"tool\":\"*\",\"effect\":\"allow\",\"reason\":\"wildcard allow test\"},{\"tool\":\"shell\",\"command_prefix\":\"cargo test\",\"effect\":\"allow\",\"reason\":\"safe test runs\"},{\"tool\":\"edit\",\"path_glob\":\"docs/**\",\"effect\":\"allow\",\"reason\":\"docs freely editable\"},{\"tool\":\"edit\",\"path_glob\":\"docs/locked.md\",\"effect\":\"deny\",\"reason\":\"locked doc\"},{\"tool\":\"shell\",\"command_prefix\":\"cargo publish\",\"effect\":\"ask\",\"reason\":\"confirm release publish\"}]}"
  cfg = Policy.parse_policy_json(policy_json)

  # 1. Hard invariants beat even wildcard Allow rules (rm -rf /, path traversal, .env, ext path escape).
  assert Policy.evaluate_tool_policy(
    cfg,
    ToolCall(id: "t1", name: "shell", arguments_json: "{\"command\":\"rm -rf /\"}")
  ) is
    VerdictHardBlocked(reason: _)
  assert Policy.evaluate_tool_policy(
    cfg,
    ToolCall(id: "t2", name: "edit", arguments_json: "{\"path\":\"../etc/passwd\"}")
  ) is
    VerdictHardBlocked(reason: _)
  assert Policy.evaluate_tool_policy(
    cfg,
    ToolCall(id: "t3", name: "orient", arguments_json: "{\"path\":\".env\"}")
  ) is
    VerdictHardBlocked(reason: _)
  assert Policy.evaluate_tool_policy(
    cfg,
    ToolCall(
      id: "t4",
      name: "ext",
      arguments_json: "{\"action\":\"propose\",\"id\":\"bad\",\"module_path\":\"../escape.mo\"}"
    )
  ) is
    VerdictHardBlocked(reason: _)

  # 2. Deny beats Ask beats Allow; Ask beats Allow (`cargo publish` -> VerdictAsk despite wildcard Allow).
  assert Policy.evaluate_tool_policy(
    cfg,
    ToolCall(id: "t5", name: "edit", arguments_json: "{\"path\":\"docs/locked.md\"}")
  ) is
    VerdictDenied(reason: "locked doc")
  assert Policy.evaluate_tool_policy(
    cfg,
    ToolCall(id: "t6", name: "shell", arguments_json: "{\"command\":\"cargo publish\"}")
  ) is
    VerdictAsk(scope: "policy:shell", risk_level: "medium", reason: _)

  # 3. Shell chaining is rejected by a command_prefix Allow rule (so wildcard Allow isn't bypassed via `&&`).
  no_wild_cfg = Policy.parse_policy_json(
    "{\"rules\":[{\"tool\":\"shell\",\"command_prefix\":\"cargo test\",\"effect\":\"allow\",\"reason\":\"cargo test\"},{\"tool\":\"refactor\",\"path_glob\":\"docs/**\",\"effect\":\"allow\",\"reason\":\"docs refactor\"}]}"
  )
  assert Policy.evaluate_tool_policy(
    no_wild_cfg,
    ToolCall(id: "t7", name: "shell", arguments_json: "{\"command\":\"cargo test\"}")
  ) is
    VerdictAllowed(reason: _)
  assert Policy.evaluate_tool_policy(
    no_wild_cfg,
    ToolCall(id: "t8", name: "shell", arguments_json: "{\"command\":\"cargo test && echo pwned\"}")
  ) is
    VerdictDefault

  # 4. Multi-file refactor path smuggling (`["docs/a.md", "src/secret.mo"]`) never matches `docs/**` Allow.
  assert Policy.evaluate_tool_policy(
    no_wild_cfg,
    ToolCall(
      id: "t9",
      name: "refactor",
      arguments_json: "{\"paths\":[\"docs/a.md\",\"src/secret.mo\"],\"target\":\"x\",\"replacement\":\"y\"}"
    )
  ) is
    VerdictDefault

  # 5. End-to-end Loop execution with auto_approve = true STILL blocks VerdictDenied!
  now = t0()
  files = Files.in_memory({
    ".mosh/policy.json": "{\"rules\":[{\"tool\":\"edit\",\"path_glob\":\"src/locked.mo\",\"effect\":\"deny\",\"reason\":\"frozen core file\"}]}",
    "src/locked.mo": "fn stay() : Int = 1\n"
  })
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)
  spec = test_spec()
  scfg = test_cfg(spec, 10.to_decimal)
  assert Sessions.create_session(db0, "s_pol", "Policy Loop", scfg, None, None, now) is Ok(sp)
  assert Inbox.enqueue(sp.0, "inb_pol", "s_pol", Queue, "cli", "edit locked", 1, now) is Ok(ip)

  cmd = Command.fake(Command.replies([]))
  sys_p = Loop.build_session_system_prompt(ip.0, files, cmd)
  vault = Capseal.from_pairs([
    ("ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY", "api.anthropic.com", "sk-w8")
  ])
  u1 = TurnMessage(
    role: User,
    text: "edit locked",
    tool_calls: [],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  tc_deny = ToolCall(
    id: "c_deny",
    name: "edit",
    arguments_json: "{\"path\":\"src/locked.mo\",\"target\":\"1\",\"replacement\":\"2\"}"
  )
  a1 = TurnMessage(
    role: Assistant,
    text: "",
    tool_calls: [tc_deny],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  tr_blk = ToolResult(
    call_id: "c_deny",
    name: "edit",
    output: "Policy/security blocked 'edit': frozen core file",
    error?: true,
    offload_ref: None,
    tainted?: false
  )
  t_blk = TurnMessage(
    role: Tool,
    text: tr_blk.output,
    tool_calls: [],
    tool_result: Some(tr_blk),
    tainted?: false,
    cache_control: None
  )
  sse_step1 = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10}}}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"tool_use\",\"id\":\"c_deny\",\"name\":\"edit\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"src/locked.mo\\\",\\\"target\\\":\\\"1\\\",\\\"replacement\\\":\\\"2\\\"}\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\"}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":8}}\n\n"
  sse_step2 = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":20}}}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Respecting policy block\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\"}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":5}}\n\n"
  net = Network.fake(
    Http.replies([
      (
        fake_anthropic_req(spec, sys_p, [u1]),
        Http.Response(
          status: 200,
          headers: [("Content-Type", "text/event-stream")],
          body: sse_step1.bytes
        )
      ),
      (
        fake_anthropic_req(spec, sys_p, [u1, a1, t_blk]),
        Http.Response(
          status: 200,
          headers: [("Content-Type", "text/event-stream")],
          body: sse_step2.bytes
        )
      )
    ])
  )
  var st0 = Loop.init_state("s_pol", scfg, sys_p, [])
  st0.auto_approve? = true
  (db_after, _st_after, out) = Loop.run_until_paused(ip.0, st0, net, files, cmd, vault, 4, now)
  assert out is Finished(reply: "Respecting policy block", usage: _, cost: _)
  # File must remain untouched despite auto_approve = true!
  assert files.read_text("src/locked.mo") == Ok("fn stay() : Int = 1\n")

  # 6. HTTP /api/policy, /api/diagnostics, and ?live_only=1 SSE stream skipping MoDB replay
  rf = files.read_only
  assert Server.get_policy(Api.get("/api/policy"), rf) is Ok(pol_res)
  assert (pol_res.body.decode_utf8 or "").contains?("frozen core file")

  assert Server.workspace_diagnostics(Api.get("/api/diagnostics"), files, cmd, Env.of({})) is
    Ok(diag_res)
  assert diag_res.status == 200
  assert (diag_res.body.decode_utf8 or "").contains?("\"uniforms\"")

  # Persist one turn event so non-live catchup has content, while ?live_only=1 returns clean live header only.
  assert Sessions.record_turn_event(
    db_after,
    Types.TurnEvent(
      session_id: "s_pol",
      seq: 1,
      kind: "assistant",
      summary: "old replay event",
      payload_json: "{}",
      tokens: Types.empty_usage(),
      cost_usd: 0.to_decimal,
      tainted?: false,
      created_at: now
    )
  ) is
    Ok(_)
  assert Server.session_stream(Api.get("/api/sessions/s_pol/stream"), "s_pol", rf) is Ok(replay_sse)
  replay_txt = replay_sse.body.decode_utf8 or ""
  assert replay_txt.contains?("old replay event")

  assert Server.session_stream(Api.get("/api/sessions/s_pol/stream?live_only=1"), "s_pol", rf) is
    Ok(live_sse)
  live_txt = live_sse.body.decode_utf8 or ""
  assert live_txt == "retry: 2000\n\n"
end

test "multi-provider parity, strict loopback CapSeal guard, $0 local pricing, and session preset switching"
  # 1. Loopback SSRF / host-spoofing resistance
  assert Capseal.is_loopback_url?("http://127.0.0.1:11434/v1/chat/completions")
  assert Capseal.is_loopback_url?("http://localhost:8000/v1")
  assert Capseal.is_loopback_url?("http://[::1]:11434/v1")
  assert not Capseal.is_loopback_url?("http://127.0.0.1.evil.com/v1")
  assert not Capseal.is_loopback_url?("http://localhost.attacker.org/v1")
  assert not Capseal.is_loopback_url?("http://127.0.0.1@evil.com/v1")
  assert not Capseal.is_loopback_url?("https://openrouter.ai/api/v1")

  # 2. authorize_header_or_local permits keyless loopback ONLY, enforces OpenRouter/DeepSeek pinning
  vault = Capseal.from_pairs([
    ("OPENROUTER_API_KEY", "OPENROUTER_API_KEY", "openrouter.ai", "or-secret-xyz")
  ])
  assert Capseal.authorize_header_or_local(
    vault,
    "LOCAL_NO_AUTH",
    "http://127.0.0.1:11434/v1/chat/completions"
  ) ==
    Ok(None)
  assert Capseal.authorize_header_or_local(vault, "LOCAL_NO_AUTH", "https://api.openai.com/v1") is
    Error(UnauthorizedHost(handle: _, expected_host: _, actual_host: _))
  assert Capseal.authorize_header_or_local(
    vault,
    "OPENROUTER_API_KEY",
    "https://openrouter.ai/api/v1/chat/completions"
  ) ==
    Ok(Some("or-secret-xyz"))
  assert Capseal.authorize_header_or_local(
    vault,
    "OPENROUTER_API_KEY",
    "https://evil.example/api/v1/chat/completions"
  ) is
    Error(UnauthorizedHost(handle: _, expected_host: _, actual_host: _))

  # 3. Provider presets & $0 local pricing
  or_p = Client.resolve_provider_preset("openrouter")
  assert or_p.0 is OpenAiCompatApi
  assert or_p.1 == "https://openrouter.ai/api/v1"
  assert or_p.2 == "OPENROUTER_API_KEY"

  ds_p = Client.resolve_provider_preset("deepseek")
  assert ds_p.0 is OpenAiCompatApi
  assert ds_p.1 == "https://api.deepseek.com"
  assert ds_p.2 == "DEEPSEEK_API_KEY"

  ol_p = Client.resolve_provider_preset("ollama")
  assert ol_p.0 is OpenAiCompatApi
  assert ol_p.1 == "http://127.0.0.1:11434"
  assert ol_p.2 == "LOCAL_NO_AUTH"

  local_rate = Pricing.catalog_price_for_spec(
    ModelSpec(
      provider: OpenAiCompatApi,
      base_url: "http://127.0.0.1:11434",
      model_id: "qwen2.5-coder:7b",
      secret_env_name: "LOCAL_NO_AUTH",
      max_output_tokens: 4096,
      context_window: 128000
    )
  )
  assert local_rate.input_usd == 0.to_decimal
  assert local_rate.output_usd == 0.to_decimal
  gpt_rate = Pricing.catalog_price_for_spec(
    ModelSpec(
      provider: OpenAiCompatApi,
      base_url: "https://api.openai.com",
      model_id: "gpt-4.1",
      secret_env_name: "OPENAI_API_KEY",
      max_output_tokens: 4096,
      context_window: 128000
    )
  )
  assert gpt_rate.input_usd == 2.to_decimal

  # 4. Daemon.Server session creation + OpenAI-compat preset switching updates base_url & secret_env_name
  now = t0()
  clk = Clock.fixed(now)
  files = Files.in_memory({})
  req_create = Api.post("/api/sessions").with_json(
    Json.Object({
      "id": Json.String("s_mp"),
      "title": Json.String("Multi"),
      "provider": Json.String("openai")
    })
  )
  assert Server.create_session(req_create, files, clk) is Ok(_)
  req_or = Api.post("/api/sessions/s_mp/config").with_json(
    Json.Object({
      "provider": Json.String("openrouter"),
      "model_id": Json.String("anthropic/claude-sonnet-4")
    })
  )
  assert Server.update_session_config(req_or, "s_mp", files, clk) is Ok(or_res)
  or_body = or_res.body.decode_utf8 or ""
  assert or_body.contains?("https://openrouter.ai/api/v1")
  assert or_body.contains?("OPENROUTER_API_KEY")

  req_ol = Api.post("/api/sessions/s_mp/config").with_json(
    Json.Object({"provider": Json.String("ollama"), "model_id": Json.String("qwen2.5-coder:7b")})
  )
  assert Server.update_session_config(req_ol, "s_mp", files, clk) is Ok(ol_res)
  ol_body = ol_res.body.decode_utf8 or ""
  assert ol_body.contains?("http://127.0.0.1:11434")
  assert ol_body.contains?("LOCAL_NO_AUTH")
end

test "self-growing extension lifecycle: confinement, approval, sandboxed execution, hash drift detection, disable, and HTTP/Tools UX"
  now = t0()
  clk = Clock.fixed(now)
  ext_src = "module Ext.Sum\nuse Console\nfn main(c: Console) : Int\n  Console.write_line(c, \"ext_result=42\")\n  0\nend\n"
  files = Files.in_memory({"ext/sum.mo": ext_src})
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)

  idx_json = "{\"schema_version\":1,\"modules\":[{\"name\":\"Ext.Sum\",\"library\":false,\"dependency\":false,\"exports\":[],\"functions\":[{\"name\":\"main\",\"capabilities\":[\"Console\"]}]}]}"
  cmd = Command.fake(
    Command.replies([
      (Command.spec("mo", ["index", "--json", "ext/sum.mo"]), Command.ok_output(idx_json)),
      (Command.spec("mo", ["check", "ext/sum.mo"]), Command.ok_output("")),
      (Command.spec("mo", ["test", "ext/sum.mo"]), Command.ok_output("1 passed")),
      (
        Command.spec(
          "mo",
          [
            "sandbox-run",
            "--max-work",
            "200000",
            "--timeout",
            "15",
            "--read-only",
            "ext/sum.mo",
            "{\"n\":21}"
          ]
        ),
        Command.ok_output("ext_result=42\n")
      ),
      (
        Command.spec(
          "mo",
          [
            "sandbox-run",
            "--max-work",
            "200000",
            "--timeout",
            "15",
            "--read-only",
            "ext/sum.mo",
            "{\"n\":9}"
          ]
        ),
        Command.ok_output("ext_result=42\n")
      )
    ])
  )

  # 1. Path confinement rejects traversal outside workspace
  assert Host.propose_extension(db0, files, cmd, "bad_ext", "../escape.mo", "agent", None, now) is
    Error(ExtensionPathErr(reason: _))

  # 2. Propose succeeds but leaves inactive; execute_extension blocks until approved
  assert Host.propose_extension(db0, files, cmd, "sum_ext", "ext/sum.mo", "agent", None, now) is
    Ok(prop_pair)
  assert not prop_pair.1.active?
  assert Host.execute_extension(prop_pair.0, files, cmd, "sum_ext", "{}") is
    Error(ExtensionInactive(id: "sum_ext"))

  # 3. Approvals classifies `ext(run)` and `ext:<id>` cleanly
  assert Approvals.classify_tool_risk(
    ToolCall(id: "a1", name: "ext", arguments_json: "{\"action\":\"run\",\"id\":\"sum_ext\"}")
  ) is
    Some(("ext:sum_ext", "medium", _))
  assert Approvals.classify_tool_risk(
    ToolCall(id: "a2", name: "ext:sum_ext", arguments_json: "{\"n\":1}")
  ) is
    Some(("ext:sum_ext", "medium", _))

  # 4. Admin approval activates, then execute_extension & Runner.Tools run it
  assert Host.approve_extension(prop_pair.0, "sum_ext", "agent", false, now) is
    Error(AdminRequired(id: "sum_ext"))
  assert Host.approve_extension(prop_pair.0, "sum_ext", "owner", true, now) is Ok(act_pair)
  assert act_pair.1.active?
  assert Host.execute_extension(act_pair.0, files, cmd, "sum_ext", "{\"n\":21}") ==
    Ok("ext_result=42")

  tool_out = Tools.execute_tool_call(
    act_pair.0,
    "s_ext",
    1,
    ToolCall(id: "te1", name: "ext:sum_ext", arguments_json: "{\"args_json\":\"{\\\"n\\\":9}\"}"),
    files,
    cmd,
    Capseal.empty_vault(),
    [],
    now
  )
  assert tool_out is
    ToolCompleted(
      db: _,
      result: tr_ext,
      tainted?: false,
      discovered_files: _,
      next_seq: _,
      rlm_cost_usd: _
    )
  assert not tr_ext.error?
  assert tr_ext.output.contains?("ext_result=42")

  # 5. HashDriftDetected when file content changes after approval!
  assert files.write_text("ext/sum.mo", "#{ext_src}\n# tampered\n") is Ok(_)
  assert Host.execute_extension(act_pair.0, files, cmd, "sum_ext", "{}") is
    Error(HashDriftDetected(id: "sum_ext", expected: _, actual: _))

  # 6. HTTP /api/extensions* lifecycle (list, propose, approve, disable) & SSE publish
  assert Server.list_extensions(Api.get("/api/extensions"), files.read_only) is Ok(ls_res)
  assert (ls_res.body.decode_utf8 or "").contains?("\"sum_ext\"")
  assert Server.disable_extension_by_id(
    Api.post("/api/extensions/sum_ext/disable").with_json(
      Json.Object({"reviewer": Json.String("owner")})
    ),
    "sum_ext",
    files,
    clk
  ) is
    Ok(dis_res)
  assert (dis_res.body.decode_utf8 or "").contains?("\"active?\":false")
  assert Api.sse_published_events(dis_res).size == 1
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db_dis)
  assert Host.execute_extension(db_dis, files, cmd, "sum_ext", "{}") is
    Error(ExtensionInactive(id: "sum_ext"))
end
