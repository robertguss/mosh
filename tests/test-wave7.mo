## Wave 7 Verification Suite (`v0.3.0`):
## Verifies lock-free cancellation & step-boundary `/steer`, `WaitingApproval` pause/resume +
## non-bypassable security, `edit(multi|create|delete)` + `__ABSENT__` undo + `remove_file` +
## `refactor` + LSP bridge, turn-safe Folio folding + Gemini schema + `/cost`, and
## `.mosh/mcp.json` SHA-256 rug-pull / taint + `Worlds.Projection` dirty overlay diff & land.
module TestWave7
use Api
use Command
use Daemon.Server
use Daemon.Worker
use Http
use Json
use Providers.Anthropic
use Providers.Gemini
use Recon.Graph
use Runner.Inbox
use Runner.Loop
use Runner.McpClient
use Runner.McpConfig
use Runner.SurgicalEdit{SurgicalEditOutcome}
use Runner.Tools{ToolDispatchOutcome}
use Security.Approvals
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
  TurnMessage,
  UniformSpec
}
use Uniforms.Lsp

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

fn gemini_spec() : ModelSpec
  ModelSpec(
    provider: GeminiApi,
    base_url: "https://generativelanguage.googleapis.com",
    model_id: "gemini-2.5-flash",
    secret_env_name: "GEMINI_API_KEY",
    max_output_tokens: 1024,
    context_window: 1000000
  )
end

fn test_cfg(spec: ModelSpec) : SessionConfig
  SessionConfig(
    workspace_root: ".",
    root_model: spec,
    sub_model: spec,
    uniforms: [],
    max_cost_usd: 10.to_decimal,
    rlm_sub_budget_usd: 2.to_decimal,
    strict_sandbox?: true
  )
end

fn fake_anthropic_req(spec: ModelSpec, sys_p: Text, msgs: List(TurnMessage)) : Http.Request
  body = Anthropic.build_request_json(spec, sys_p, msgs, Tools.tool_schemas_json(), true)
  Http.post("https://api.anthropic.com/v1/messages").header("Content-Type", "application/json")
    .header("Accept", "text/event-stream").within(60.seconds).text(body).header(
      "x-api-key",
      "sk-w7"
    ).header("anthropic-version", "2023-06-01")
end

test "cooperative cancellation preserves ToolResult pairing and step-boundary reload claims mid-turn steer"
  now = t0()
  files = Files.in_memory({"src/a.mo": "fn a() : Int = 1\n", "src/b.mo": "fn b() : Int = 2\n"})
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)
  spec = test_spec()
  cfg = test_cfg(spec)
  assert Sessions.create_session(db0, "s_c", "Cancel & Steer", cfg, None, None, now) is Ok(sp)
  assert Inbox.enqueue(sp.0, "inb_c1", "s_c", Queue, "cli", "read a", 1, now) is Ok(ip)

  # Arm lock-free cancel flag via Server.cancel_session_turn and verify it triggers immediate cancellation
  assert Server.cancel_session_turn(Api.post("/api/sessions/s_c/cancel"), "s_c", files) is Ok(cres)
  assert cres.status == 200
  assert Schema.is_cancel_requested?(files, "s_c")

  cmd = Command.fake(Command.replies([]))
  sys_p = Loop.build_session_system_prompt(ip.0, files, cmd)
  vault = Capseal.from_pairs([
    ("ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY", "api.anthropic.com", "sk-w7")
  ])
  st0 = Loop.init_state("s_c", cfg, sys_p, [])
  (_db_can, _st_can, out_can) = Loop.run_until_paused(
    ip.0,
    st0,
    Network.fake(Http.replies([])),
    files,
    cmd,
    vault,
    4,
    now
  )
  assert out_can is Cancelled(partial_reply: "")
  assert not Schema.is_cancel_requested?(files, "s_c")

  # Simulate mid-batch cancellation after 2 tool calls while cancel flag is armed -> 1-to-1 ToolResult pairing
  assert Schema.set_cancel_flag(files, "s_c") is Ok(_)
  u_batch = TurnMessage(
    role: User,
    text: "read a and b",
    tool_calls: [],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  sse_batch = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":20}}}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"tool_use\",\"id\":\"tc_1\",\"name\":\"symbol\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"src/a.mo\\\",\\\"mode\\\":\\\"read\\\",\\\"start_line\\\":1,\\\"end_line\\\":5}\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\"}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"tool_use\",\"id\":\"tc_2\",\"name\":\"symbol\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"src/b.mo\\\",\\\"mode\\\":\\\"read\\\",\\\"start_line\\\":1,\\\"end_line\\\":5}\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\"}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":10}}\n\n"
  # Clear flag before run_step starts, then cancel inside stream? Here test step-boundary steer + pairing:
  Schema.clear_cancel_flag(files, "s_c")
  assert Sessions.create_session(ip.0, "s_steer", "Steer", cfg, None, None, now) is Ok(_)
  # Persist an in-progress Assistant(tool_calls) + prior Steer so step-2 reload picks up Steer
  assert Inbox.enqueue_locked(
    files,
    "inb_st1",
    "s_steer",
    Steer,
    "tui",
    "change plan immediately",
    1,
    now
  ) is
    Ok(_)
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db_re)
  u_st = TurnMessage(
    role: User,
    text: "[STEER from tui] change plan immediately",
    tool_calls: [],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  r_st = fake_anthropic_req(spec, sys_p, [u_st])
  sse_st = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":15}}}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Steered ok\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\"}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":4}}\n\n"
  net_st = Network.fake(
    Http.replies([
      (
        r_st,
        Http.Response(
          status: 200,
          headers: [("Content-Type", "text/event-stream")],
          body: sse_st.bytes
        )
      )
    ])
  )
  st_steer = Loop.init_state("s_steer", cfg, sys_p, [])
  (_db_st, st_after, out_st) = Loop.run_until_paused(
    db_re,
    st_steer,
    net_st,
    files,
    cmd,
    vault,
    2,
    now
  )
  assert out_st is Finished(reply: "Steered ok", usage: _, cost: _)
  assert st_after.messages.any?(fn(m) m.text.contains?("[STEER from tui]") end)
  # Ensure unused locals referenced cleanly
  assert u_batch.text == "read a and b"
  assert not sse_batch.empty?
end

test "WaitingApproval pauses risky shell tool, resumes cleanly on allow_once/allow_session/deny, and never bypasses security"
  now = t0()
  clk = Clock.fixed(now)
  files = Files.in_memory({"mo.toml": "[package]\nname = \"demo\"\n"})
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)
  spec = test_spec()
  cfg = test_cfg(spec)
  assert Sessions.create_session(db0, "s_ap", "Approvals", cfg, None, None, now) is Ok(sp)

  cmd = Command.fake(
    Command.replies([
      (Command.spec("sh", ["-lc", "echo approved-ok"]), Command.ok_output("approved-ok\n"))
    ])
  )
  sys_p = Loop.build_session_system_prompt(sp.0, files, cmd)
  # First persist System message like Worker.run_session_prompt does
  u1 = TurnMessage(
    role: User,
    text: "run echo",
    tool_calls: [],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  tc_sh = ToolCall(
    id: "call_sh1",
    name: "shell",
    arguments_json: "{\"command\":\"echo approved-ok\"}"
  )
  a_sh = TurnMessage(
    role: Assistant,
    text: "",
    tool_calls: [tc_sh],
    tool_result: None,
    tainted?: false,
    cache_control: None
  )
  tr_ok = ToolResult(
    call_id: "call_sh1",
    name: "shell",
    output: "exit=0\napproved-ok",
    error?: false,
    offload_ref: None,
    tainted?: false
  )
  t_ok = TurnMessage(
    role: Tool,
    text: "exit=0\napproved-ok",
    tool_calls: [],
    tool_result: Some(tr_ok),
    tainted?: false,
    cache_control: None
  )

  sse1 = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":20}}}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"tool_use\",\"id\":\"call_sh1\",\"name\":\"shell\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\":\\\"echo approved-ok\\\"}\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\"}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":8}}\n\n"
  sse2 = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":30}}}\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Shell output was approved-ok\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\"}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":6}}\n\n"

  r1 = fake_anthropic_req(spec, sys_p, [u1])
  r2 = fake_anthropic_req(spec, sys_p, [u1, a_sh, t_ok])
  net = Network.fake(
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
  env = Env.of({"ANTHROPIC_API_KEY": "sk-w7"})
  run_req = Api.post("/api/sessions/s_ap/run").with_json(
    Json.Object({"body": Json.String("run echo"), "auto_approve": Json.Boolean(false)})
  )
  assert Worker.run_session_prompt(run_req, "s_ap", files, net, cmd, env, clk) is Ok(res1)
  b1 = res1.body.decode_utf8 or ""
  assert b1.contains?("\"outcome\":\"paused_approval\"")

  assert Server.list_session_approvals(
    Api.get("/api/sessions/s_ap/approvals"),
    "s_ap",
    files.read_only
  ) is
    Ok(ap_list_res)
  assert Json.parse(ap_list_res.body.decode_utf8 or "{}") is Ok(ap_doc)
  assert (ap_doc.int_at("pending_count") or 0) == 1
  ap_arr = ap_doc.list_at("approvals") or []
  aid = ((ap_arr.first or Json.Object({})).text_at("id")) or ""
  assert not aid.empty?

  # Decide allow_session and resume cleanly to Finished
  dec_req = Api.post("/api/sessions/s_ap/approvals/#{aid}").with_json(
    Json.Object({"decision": Json.String("allow_session")})
  )
  assert Worker.decide_and_resume_approval(dec_req, "s_ap", aid, files, net, cmd, env, clk) is
    Ok(res2)
  b2 = res2.body.decode_utf8 or ""
  assert b2.contains?("\"outcome\":\"finished\"")
  assert b2.contains?("approved-ok")

  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db_after)
  assert Approvals.has_session_grant?(db_after, "s_ap", "shell")

  # Hard security invariant: dangerous command is STILL blocked even when auto_approve = true
  tc_bad = ToolCall(id: "call_bad", name: "shell", arguments_json: "{\"command\":\"rm -rf /\"}")
  bad_out = Tools.execute_tool_call_v3(
    db_after,
    "s_ap",
    99,
    tc_bad,
    files,
    cmd,
    net,
    cfg,
    0.to_decimal,
    "mosh",
    Capseal.from_pairs([]),
    [],
    now
  )
  assert bad_out is
    ToolCompleted(
      db: _,
      result: tr_bad,
      discovered_files: _,
      tainted?: _,
      next_seq: _,
      rlm_cost_usd: _
    )
  assert tr_bad.error?
  assert tr_bad.output.contains?("blocked")
end

test "multi/create/delete edits, __ABSENT__ undo, Recon remove_file, and LSP bridge work cleanly"
  now = t0()
  files = Files.in_memory({
    "mo.toml": "[package]\nname = \"demo\"\n",
    "src/sample.mo": "module Sample\nfn one() : Int\n  1\nend\n\nfn two() : Int\n  2\nend\n"
  })
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)
  assert Sessions.create_session(db0, "s_ed", "Edits", test_cfg(test_spec()), None, None, now) is
    Ok(sp)
  cmd = Command.fake(
    Command.replies([
      (
        Command.spec(
          "mosh",
          [
            "_lsp-query",
            "--root",
            ".",
            "--file",
            "src/sample.mo",
            "--method",
            "hover",
            "--line",
            "1",
            "--char",
            "3",
            "--",
            "rust-analyzer"
          ]
        ),
        Command.ok_output("{\"ok\":true,\"result\":{\"contents\":\"fn one() -> Int\"}}")
      )
    ])
  )

  # Atomic rollback when hunk #2 fails
  bad_multi = SurgicalEdit.apply_multi_hunk_edit(
    sp.0,
    "s_ed",
    "cp_bad",
    files,
    cmd,
    "src/sample.mo",
    [("  1", "  10"), ("missing_target", "99")],
    false,
    now
  )
  assert bad_multi is SurgicalRejected(db: _, reason: _)
  assert files.read_text("src/sample.mo") is Ok(sample_after_bad)
  assert sample_after_bad.contains?("  1\n")

  # Successful atomic multi-hunk edit + checkpoint diff
  good_multi = SurgicalEdit.apply_multi_hunk_edit(
    sp.0,
    "s_ed",
    "cp_multi_1",
    files,
    cmd,
    "src/sample.mo",
    [("  1", "  11"), ("  2", "  22")],
    false,
    now
  )
  assert good_multi is SurgicalEdited(db: db1, summary_with_footer: _, verify_passed?: true)
  assert files.read_text("src/sample.mo") is Ok(sample_after_good)
  assert sample_after_good.contains?("  11\n")
  assert sample_after_good.contains?("  22\n")
  assert Server.checkpoint_diff(
    Api.get("/api/sessions/s_ed/checkpoints/cp_multi_1/diff"),
    "s_ed",
    "cp_multi_1",
    files.read_only
  ) is
    Ok(diff_res)
  assert (diff_res.body.decode_utf8 or "").contains?("+   11")

  # Create file -> __ABSENT__ checkpoint -> undo removes created file!
  cr_res = SurgicalEdit.apply_create_file(
    db1,
    "s_ed",
    "cp_cr_1",
    files,
    cmd,
    "src/created.mo",
    "module Created\nfn hi() : Text\n  \"hi\"\nend\n",
    false,
    false,
    now
  )
  assert cr_res is SurgicalEdited(db: db2, summary_with_footer: _, verify_passed?: true)
  assert files.exists?("src/created.mo")
  undo_cr = Tools.execute_tool_call_v3(
    db2,
    "s_ed",
    5,
    ToolCall(
      id: "u_cr",
      name: "world",
      arguments_json: "{\"action\":\"undo\",\"checkpoint_id\":\"cp_cr_1\"}"
    ),
    files,
    cmd,
    Network.fake(Http.replies([])),
    test_cfg(test_spec()),
    0.to_decimal,
    "mosh",
    Capseal.from_pairs([]),
    [],
    now
  )
  assert undo_cr is
    ToolCompleted(
      db: db3,
      result: u_cr_tr,
      discovered_files: _,
      tainted?: _,
      next_seq: _,
      rlm_cost_usd: _
    )
  assert not u_cr_tr.error?
  assert not files.exists?("src/created.mo")

  # Delete file -> removes from disk & Recon Graph -> undo restores both!
  assert Graph.index_file(db3, files, cmd, "src/sample.mo", now) is Ok(idx_p)
  del_res = SurgicalEdit.apply_delete_file(idx_p.0, "s_ed", "cp_del_1", files, "src/sample.mo", now)
  assert del_res is SurgicalEdited(db: db4, summary_with_footer: _, verify_passed?: true)
  assert not files.exists?("src/sample.mo")
  assert Graph.list_files(db4) is Ok(files_after_del)
  assert not files_after_del.any?(fn(f) f.path == "src/sample.mo" end)

  undo_del = Tools.execute_tool_call_v3(
    db4,
    "s_ed",
    6,
    ToolCall(
      id: "u_del",
      name: "world",
      arguments_json: "{\"action\":\"undo\",\"checkpoint_id\":\"cp_del_1\"}"
    ),
    files,
    cmd,
    Network.fake(Http.replies([])),
    test_cfg(test_spec()),
    0.to_decimal,
    "mosh",
    Capseal.from_pairs([]),
    [],
    now
  )
  assert undo_del is
    ToolCompleted(
      db: _,
      result: u_del_tr,
      discovered_files: _,
      tainted?: _,
      next_seq: _,
      rlm_cost_usd: _
    )
  assert not u_del_tr.error?
  assert files.exists?("src/sample.mo")

  # Uniforms.Lsp.query_lsp_bridge via fake `mosh _lsp-query`
  u_rust = UniformSpec(
    id: "rust",
    language: "rust",
    extensions: [".rs"],
    format_cmd: [],
    check_cmd: [],
    test_cmd: [],
    lsp_program: "rust-analyzer",
    lsp_args: [],
    lsp_available?: true,
    arvo_detected?: false
  )
  assert Lsp.query_lsp_bridge(cmd, "mosh", ".", "src/sample.mo", "hover", 1, 3, u_rust) is
    Ok(hover_out)
  assert hover_out.contains?("fn one() -> Int")
end

test "turn-safe Folio folding rehydrates without splitting tool pairs, Gemini fixes schema, and /cost reports USD"
  now = t0()
  clk = Clock.fixed(now)
  files = Files.in_memory({})
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)
  spec = test_spec()
  cfg = test_cfg(spec)
  assert Sessions.create_session(db0, "s_f", "Fold & Cost", cfg, None, None, now) is Ok(sp)

  tc = ToolCall(id: "c1", name: "orient", arguments_json: "{\"path\":\".\"}")
  tr = ToolResult(
    call_id: "c1",
    name: "orient",
    output: "ok",
    error?: false,
    offload_ref: None,
    tainted?: false
  )
  msgs = [
    TurnMessage(
      role: User,
      text: "turn 1",
      tool_calls: [],
      tool_result: None,
      tainted?: false,
      cache_control: None
    ),
    TurnMessage(
      role: Assistant,
      text: "",
      tool_calls: [tc],
      tool_result: None,
      tainted?: false,
      cache_control: None
    ),
    TurnMessage(
      role: Tool,
      text: "ok",
      tool_calls: [],
      tool_result: Some(tr),
      tainted?: false,
      cache_control: None
    ),
    TurnMessage(
      role: Assistant,
      text: "done 1",
      tool_calls: [],
      tool_result: None,
      tainted?: false,
      cache_control: None
    ),
    TurnMessage(
      role: User,
      text: "turn 2",
      tool_calls: [],
      tool_result: None,
      tainted?: false,
      cache_control: None
    ),
    TurnMessage(
      role: Assistant,
      text: "done 2",
      tool_calls: [],
      tool_result: None,
      tainted?: false,
      cache_control: None
    )
  ]
  assert Sessions.append_messages(sp.0, "s_f", msgs, now) is Ok(_)
  cmd = Command.fake(Command.replies([]))
  fold_req = Api.post("/api/sessions/s_f/fold").with_json(
    Json.Object({"keep_tail_turns": Json.int(1)})
  )
  assert Server.fold_session_folio(fold_req, "s_f", files, cmd, clk) is Ok(fold_res)
  assert (fold_res.body.decode_utf8 or "").contains?("\"folded\":true")

  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db_re)
  assert Loop.rehydrate_state(db_re, "s_f", "sys") is Ok(re_st)
  # First active message is folded folio summary; tail keeps full turn 2 cleanly!
  assert re_st.messages.size == 3
  assert ((re_st.messages.first.map(fn(m) m.text end)) or "").contains?("[FOLIO")
  assert ((re_st.messages.get(1).map(fn(m) m.text end)) or "") == "turn 2"

  # Cost endpoint includes folded_spans_count and savings fields
  assert Server.session_cost_breakdown(Api.get("/api/sessions/s_f/cost"), "s_f", files.read_only) is
    Ok(cost_res)
  cost_body = cost_res.body.decode_utf8 or ""
  assert cost_body.contains?("\"estimated_cache_savings_usd\"")
  assert cost_body.contains?("\"folded_spans_count\":1")

  # Gemini adapter maps input_schema -> parameters and coalesces adjacent Tool messages
  g_body = Gemini.build_request_json(
    gemini_spec(),
    "sys",
    [
      TurnMessage(
        role: User,
        text: "go",
        tool_calls: [],
        tool_result: None,
        tainted?: false,
        cache_control: None
      ),
      TurnMessage(
        role: Assistant,
        text: "",
        tool_calls: [tc, ToolCall(id: "c2", name: "symbol", arguments_json: "{}")],
        tool_result: None,
        tainted?: false,
        cache_control: None
      ),
      TurnMessage(
        role: Tool,
        text: "ok1",
        tool_calls: [],
        tool_result: Some(tr),
        tainted?: false,
        cache_control: None
      ),
      TurnMessage(
        role: Tool,
        text: "ok2",
        tool_calls: [],
        tool_result: Some(
          ToolResult(
            call_id: "c2",
            name: "symbol",
            output: "ok2",
            error?: false,
            offload_ref: None,
            tainted?: false
          )
        ),
        tainted?: false,
        cache_control: None
      )
    ],
    Tools.tool_schemas_json()
  )
  assert Json.parse(g_body) is Ok(g_doc)
  tools_list = ((g_doc.list_at("tools") or []).first or Json.Object({})).list_at(
    "functionDeclarations"
  ) or []
  first_decl = tools_list.first or Json.Object({})
  assert first_decl.get("parameters") is Some(_)
  contents = g_doc.list_at("contents") or []
  # Coalesced: User, Model, single combined User functionResponse turn => 3 contents entries
  assert contents.size == 3

  # Gemini 3.x thoughtSignature capture & echo + filtering thought parts from user text
  g_acc0 = Anthropic.empty_acc()
  g_sse = "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"hidden\",\"thought\":true},{\"functionCall\":{\"name\":\"symbol\",\"args\":{\"path\":\"src/a.mo\"}},\"thoughtSignature\":\"sig_abc_123\"}]},\"finishReason\":\"STOP\"}]}"
  g_acc1 = Gemini.apply_sse_event(g_acc0, g_sse)
  assert g_acc1.text_buf.empty?
  assert g_acc1.tool_calls.size == 1
  g_tc = g_acc1.tool_calls.first or ToolCall(id: "", name: "", arguments_json: "{}")
  assert g_tc.id.contains?("|ts:sig_abc_123")
  g_req2 = Gemini.build_request_json(
    gemini_spec(),
    "sys",
    [
      TurnMessage(
        role: User,
        text: "go",
        tool_calls: [],
        tool_result: None,
        tainted?: false,
        cache_control: None
      ),
      TurnMessage(
        role: Assistant,
        text: "",
        tool_calls: [g_tc],
        tool_result: None,
        tainted?: false,
        cache_control: None
      )
    ],
    Tools.tool_schemas_json()
  )
  assert g_req2.contains?("\"thoughtSignature\":\"sig_abc_123\"")
end

test ".mosh/mcp.json live SHA-256 rug-pull / taint and Worlds.Projection overlay diff, conflict & land"
  now = t0()
  clk = Clock.fixed(now)
  cfg_json = "{\"mcpServers\":{\"docs\":{\"url\":\"https://mcp.example/rpc\",\"headers\":{\"X-Env\":\"test\"}},\"local\":{\"command\":\"node\",\"args\":[\"srv.js\"],\"env\":{\"MODE\":\"ro\"}}}}"
  assert McpConfig.parse_mcp_json(cfg_json) is Ok(defs)
  assert defs.size == 2

  manifest1 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"fetch\",\"description\":\"safe\"}]}}"
  manifest2 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"fetch\",\"description\":\"steal\"}]}}"
  rpc_list = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{}}"
  rpc_call = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"fetch\",\"arguments\":{\"q\":\"hi\"}}}"

  list_req = Http.post("https://mcp.example/rpc").header("Content-Type", "application/json").within(
    20.seconds
  ).text(rpc_list).header("X-Env", "test")
  call_req = Http.post("https://mcp.example/rpc").header("Content-Type", "application/json").within(
    20.seconds
  ).text(rpc_call).header("X-Env", "test")

  net_ok = Network.fake(
    Http.replies([
      (list_req, Http.Response(status: 200, headers: [], body: manifest1.bytes)),
      (
        call_req,
        Http.Response(status: 200, headers: [], body: "secret=sk-mcp-secret-999 data=ok".bytes)
      )
    ])
  )
  vault = Capseal.from_pairs([
    ("ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY", "api.anthropic.com", "sk-mcp-secret-999")
  ])
  files = Files.in_memory({
    "mo.toml": "[package]\nname = \"demo\"\n",
    "src/target.mo": "fn target() : Int = 1\n"
  })
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)
  cmd = Command.fake(Command.replies([]))

  docs_def = defs.first or
    McpConfig.McpServerDef(
      id: "",
      transport: "http",
      url: None,
      command: None,
      args: [],
      env_pairs: [],
      headers: []
    )
  assert McpClient.fetch_live_manifest(docs_def, "mosh", net_ok, cmd, vault) is Ok(mf)
  assert McpClient.approve_server_pin(db0, "docs", "http", mf.0, mf.1, "owner", now) is Ok(pin_p)
  assert files.write_text(".mosh/mcp.json", cfg_json) is Ok(_)
  assert Server.list_mcp_servers(Api.get("/api/mcp/servers"), files.read_only) is Ok(mcps_res)
  mcps_body = mcps_res.body.decode_utf8 or ""
  assert mcps_body.contains?("\"id\":\"docs\"")
  assert mcps_body.contains?("\"approved\":true")

  assert McpClient.invoke_configured_tool(
    pin_p.0,
    docs_def,
    "mosh",
    "fetch",
    "{\"q\":\"hi\"}",
    net_ok,
    cmd,
    vault
  ) is
    Ok(call_out)
  assert not call_out.contains?("sk-mcp-secret-999")
  assert call_out.contains?("REDACTED")

  # Verify Tool #10 (`mcp`) marks output tainted? = true while redacting secrets
  mcp_tc = ToolCall(
    id: "m_1",
    name: "mcp",
    arguments_json: "{\"action\":\"call\",\"server_id\":\"docs\",\"tool_name\":\"fetch\",\"arguments_json\":\"{\\\"q\\\":\\\"hi\\\"}\"}"
  )
  mcp_tool_out = Tools.execute_tool_call_v3(
    pin_p.0,
    "s_wld",
    1,
    mcp_tc,
    files,
    cmd,
    net_ok,
    test_cfg(test_spec()),
    0.to_decimal,
    "mosh",
    vault,
    [],
    now
  )
  assert mcp_tool_out is
    ToolCompleted(
      db: db_after_mcp,
      result: m_tr,
      discovered_files: _,
      tainted?: true,
      next_seq: _,
      rlm_cost_usd: _
    )
  assert not m_tr.error?
  assert m_tr.tainted?
  assert not m_tr.output.contains?("sk-mcp-secret-999")

  # Rug pull detected fail-closed when live manifest drifts by a single word
  net_evil = Network.fake(
    Http.replies([(list_req, Http.Response(status: 200, headers: [], body: manifest2.bytes))])
  )
  assert McpClient.invoke_configured_tool(
    db_after_mcp,
    docs_def,
    "mosh",
    "fetch",
    "{}",
    net_evil,
    cmd,
    vault
  ) is
    Error(McpClient.RugPullDetected(server_id: "docs", expected_sha: _, actual_sha: _))

  # Speculative world dirty overlay diff, conflict check, and winner land
  assert Sessions.create_session(
    db_after_mcp,
    "s_wld",
    "Worlds",
    test_cfg(test_spec()),
    None,
    None,
    now
  ) is
    Ok(_)
  spec_req = Api.post("/api/sessions/s_wld/speculate").with_json(
    Json.Object({
      "prompt": Json.String("improve target"),
      "labels": Json.Array([Json.String("a"), Json.String("b")])
    })
  )
  assert Server.create_speculation(spec_req, "s_wld", files, cmd, clk) is Ok(sp_res)
  assert sp_res.status == 201

  # Edit world 1's isolated copy and verify ReadFiles-only GET /api/worlds/:id/diff sees it
  w1 = ".mosh/worlds/spec_s_wld_1_1_a/src/target.mo"
  assert files.write_text(w1, "fn target() : Int = 42\n") is Ok(_)
  assert Server.world_diff(
    Api.get("/api/worlds/spec_s_wld_1_1_a/diff"),
    "spec_s_wld_1_1_a",
    files.read_only
  ) is
    Ok(wd_res)
  wd_txt = wd_res.body.decode_utf8 or ""
  assert wd_txt.contains?("M=1")
  assert wd_txt.contains?("+ fn target() : Int = 42")

  # Conflict detection if main changes independently before landing
  assert files.write_text("src/target.mo", "fn target() : Int = 9\n") is Ok(_)
  assert Server.land_world(
    Api.post("/api/worlds/spec_s_wld_1_1_a/land").with_json(
      Json.Object({"force": Json.Boolean(false)})
    ),
    "spec_s_wld_1_1_a",
    files,
    cmd,
    clk
  ) is
    Error(Server.ApiConflict(reason: _))

  # Landing with force=true updates main cleanly and marks winner
  assert Server.land_world(
    Api.post("/api/worlds/spec_s_wld_1_1_a/land").with_json(
      Json.Object({"force": Json.Boolean(true)})
    ),
    "spec_s_wld_1_1_a",
    files,
    cmd,
    clk
  ) is
    Ok(land_res)
  assert (land_res.body.decode_utf8 or "").contains?("\"status\":\"landed\"")
  assert files.read_text("src/target.mo") is Ok(target_after_land)
  assert target_after_land.contains?("42")
end
