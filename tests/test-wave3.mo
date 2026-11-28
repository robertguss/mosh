## Wave 3 Verification Suite:
## Deterministically verifies Tier-1 checkpoints & external-edit refusal, Tier-2 Speculative Worlds
## + `Modb.Claims` lease contention + projection strategies (`GitWorktreeOverlay`),
## `Modb.Replay` selective undo, Mo-RLM sandboxed `ctx_query` + budget/taint-preserving `sub_lm_query`,
## and Self-Growing Mo Extension verification gates & admin-only hot activation.
module TestWave3
use Command
use Extensions.Host{ExtError}
use Http
use Json
use Modb.Ledger
use Modb.Proposals
use Modb.Replay
use Modb.Table
use Modb.World
use Providers.Gemini
use Rlm.Engine{RlmError}
use Security.Capseal
use Store.Schema
use Store.Taint
use Types{ModelSpec, ProjectionStrategy, ProviderKind, Role, SessionConfig, TurnMessage}
use Worlds.Checkpoint{CheckpointError}
use Worlds.Projection{ProjectionError}
use Worlds.SelectiveUndo{record_action, undo_calls_selective}

fn t0() : Time
  Time.parse("2026-11-28T03:00:00Z") or stop "time"
end

fn demo_table() : Table.Table(Text, Int)
  Table.text_key[Int]("demo_counters")
end

fn test_cfg() : SessionConfig
  root = ModelSpec(
    provider: AnthropicApi,
    base_url: "https://api.anthropic.com",
    model_id: "claude-sonnet-4-5",
    secret_env_name: "ant",
    max_output_tokens: 4096,
    context_window: 200000
  )
  sub = ModelSpec(
    provider: GeminiApi,
    base_url: "https://generativelanguage.googleapis.com",
    model_id: "gemini-2.5-flash",
    secret_env_name: "gem",
    max_output_tokens: 2048,
    context_window: 1000000
  )
  SessionConfig(
    workspace_root: "/workspace",
    root_model: root,
    sub_model: sub,
    uniforms: ["mo"],
    max_cost_usd: 10.to_decimal,
    rlm_sub_budget_usd: 2.to_decimal,
    strict_sandbox?: true
  )
end

test "tier-1 checkpoint diff and undo refuse external disk edits unless forced"
  now = t0()
  files = Files.in_memory({"src/app.mo": "line1\nline2\n"})
  assert Schema.open_state(files, ".mosh/state.modb", now) is Ok(db0)
  assert Checkpoint.capture_checkpoint(
    db0,
    "cp_1",
    "sess_cp",
    "src/app.mo",
    "line1\nline2\n",
    "line1\nchanged\n",
    now
  ) is
    Ok(pair)
  db1 = pair.0
  assert files.write_text("src/app.mo", "line1\nchanged\n") is Ok(_)
  assert Checkpoint.diff_checkpoint(db1, "cp_1", files) is Ok(diff_s)
  assert diff_s.contains?("clean")

  # External modification invalidates safe undo
  assert files.write_text("src/app.mo", "line1\nexternal edit!\n") is Ok(_)
  assert Checkpoint.undo_checkpoint(db1, "cp_1", files, false, now) is
    Error(ExternalModificationDetected(path: _, expected_sha: _, actual_sha: _))

  # Forced undo restores original content
  assert Checkpoint.undo_checkpoint(db1, "cp_1", files, true, now) is Ok(_)
  assert files.read_text("src/app.mo") == Ok("line1\nline2\n")
end

test "tier-2 speculative world acquires Modb.Claims lease, blocks conflicting branch, and lands atomically"
  now = t0()
  exp = Time.parse("2026-11-28T04:00:00Z") or stop "time"
  files = Files.in_memory({})
  assert Schema.open_state(files, ".mosh/state.modb", now) is Ok(db0)

  assert Projection.issue_world_grant(db0, "g_w1", "agent_1", ["inc_counter"], 5, now, exp) is
    Ok(gp1)
  assert Projection.issue_world_grant(gp1.0, "g_w2", "agent_2", ["inc_counter"], 5, now, exp) is
    Ok(gp2)
  db1 = gp2.0

  cmd = Command.fake(
    Command.replies([
      (Command.spec("stat", ["-f", "-c", "%T", "."]), Command.ok_output("ext2/ext3\n")),
      (
        Command.spec("git", ["worktree", "add", "--detach", ".mosh/worlds/w1", "HEAD"]),
        Command.ok_output("")
      ),
      (
        Command.spec("git", ["worktree", "remove", "--force", ".mosh/worlds/w1"]),
        Command.ok_output("")
      ),
      (
        Command.spec("git", ["worktree", "add", "--detach", ".mosh/worlds/w2", "HEAD"]),
        Command.ok_output("")
      )
    ])
  )

  assert Projection.open_speculative_world(
    db1,
    cmd,
    "w1",
    "g_w1",
    "agent_1",
    ["src/app.mo"],
    now,
    exp
  ) is
    Ok(opened)
  db2 = opened.0
  ws1 = opened.2
  assert ws1.strategy is GitWorktreeOverlay

  # Second world attempting to claim same path fails contention cleanly via Modb.Claims
  assert Projection.open_speculative_world(
    db2,
    cmd,
    "w2",
    "g_w2",
    "agent_2",
    ["src/app.mo"],
    now,
    exp
  ) is
    Error(ProjClaimErr(_))

  cat = World.catalog().with_action(
    "inc_counter",
    fn(tx, _args)
      t1 = try Table.put(tx, demo_table(), "hits", 42).map_error(fn(e) e.to_text end)
      Ok((t1, Json.Object({"hits": Json.int(42)})))
    end
  )
  assert World.world_call(db2, cat, "w1", "inc_counter", Json.Object({}), "bump", now) is
    Ok(wcalled)
  assert Projection.land_speculative_world(wcalled.0, cmd, cat, "w1", "agent_1", "ship w1", now) is
    Ok(landed)
  assert Table.get(Ledger.store(landed.0), demo_table(), "hits") == Ok(Some(42))
end

test "selective replay undo removes an unwanted call while keeping valid history"
  now = t0()
  files = Files.in_memory({})
  assert Schema.open_state(files, ".mosh/state.modb", now) is Ok(db0)
  rc = Replay.catalog().with_action(
    "set_k",
    fn(tx, args)
      k = args.text_at("k") or "k"
      v = args.int_at("v") or 0
      t1 = try Table.put(tx, demo_table(), k, v).map_error(fn(e) e.to_text end)
      Ok((t1, Json.Object({"ok": Json.Boolean(true)})))
    end
  )
  assert record_action(
    db0,
    rc,
    "agent",
    "set_k",
    Json.Object({"k": Json.String("a"), "v": Json.int(1)}),
    "keep a",
    now
  ) is
    Ok(r1)
  assert record_action(
    r1.0,
    rc,
    "agent",
    "set_k",
    Json.Object({"k": Json.String("b"), "v": Json.int(99)}),
    "bad b",
    now
  ) is
    Ok(r2)
  seq_bad = r2.2.seq
  assert Table.get(Ledger.store(r2.0), demo_table(), "b") == Ok(Some(99))

  assert undo_calls_selective(r2.0, rc, [seq_bad], "undo_b", "owner", now) is Ok(undone)
  assert Table.get(Ledger.store(undone.0), demo_table(), "a") == Ok(Some(1))
  assert Table.get(Ledger.store(undone.0), demo_table(), "b") == Ok(None)
end

test "rlm engine runs read-only sandbox query and enforces sub_model budget & monotonic taint"
  now = t0()
  files = Files.in_memory({})
  assert Schema.open_state(files, ".mosh/state.modb", now) is Ok(db0)
  cmd = Command.fake(
    Command.replies([
      (
        Command.spec(
          "mo",
          [
            "sandbox-run",
            "--read-only",
            "--max-work",
            "100000",
            "--timeout",
            "10",
            "--json",
            ".mosh/rlm_q.mo"
          ]
        ),
        Command.ok_output("{\"ok\":true,\"stdout\":\"matched 3 symbols\"}")
      )
    ])
  )
  assert Engine.run_ctx_query_script(files, cmd, ".mosh/rlm_q.mo", "module Q\n", 100000, 10) is
    Ok(s_out)
  assert s_out.contains?("matched 3 symbols")

  cfg = test_cfg()
  vault = Capseal.from_pairs([
    ("gem", "GEMINI_API_KEY", "generativelanguage.googleapis.com", "gem-secret")
  ])

  # Taint parent session before calling sub_lm_query
  assert Taint.ensure_session(db0, "parent_s", now) is Ok(tp1)
  assert Taint.record_untrusted(tp1.0, "parent_s", "web_dom", now) is Ok(tp2)

  # Budget cap blocks execution when spent >= rlm_sub_budget_usd
  assert Engine.sub_lm_query(
    tp2.0,
    cfg,
    "parent_s",
    "q_over",
    2.to_decimal,
    Network.fake(Http.replies([])),
    vault,
    "summarize",
    "ctx",
    now
  ) is
    Error(RlmBudgetExceeded(spent_usd: _, limit_usd: _))

  sys_p = "You are a concise Mosh RLM sub-analyzer. Answer strictly from the provided context slice."
  user_msg = TurnMessage(
    role: User,
    text: "Query: summarize\n\n--- Context ---\nchunk A",
    tool_calls: [],
    tool_result: None,
    tainted?: true,
    cache_control: None
  )
  body = Gemini.build_request_json(cfg.sub_model, sys_p, [user_msg], [])
  req = Http.post(
    "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse"
  ).header("Content-Type", "application/json").header("Accept", "text/event-stream").within(
    60.seconds
  ).text(body).header("x-goog-api-key", "gem-secret")
  sse = "data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"text\":\"summary ok\"}]}}],\"usageMetadata\":{\"promptTokenCount\":20,\"candidatesTokenCount\":5,\"cachedContentTokenCount\":10}}\n\n"
  net = Network.fake(
    Http.replies([
      (
        req,
        Http.Response(
          status: 200,
          headers: [("Content-Type", "text/event-stream")],
          body: sse.bytes
        )
      )
    ])
  )

  assert Engine.sub_lm_query(
    tp2.0,
    cfg,
    "parent_s",
    "q_1",
    0.to_decimal,
    net,
    vault,
    "summarize",
    "chunk A",
    now
  ) is
    Ok(sub_res)
  # Monotonic taint inheritance: child sub-query inherits parent untrusted taint!
  assert sub_res.1.tainted?
  assert sub_res.1.answer == "summary ok"
end

test "self-growing extension host checks index, requires examples/tests, links Modb.Proposals, and enforces admin approval"
  now = t0()
  files = Files.in_memory({
    "ext/helper.mo": "module Ext.Helper\nfn ping() : Text\n  \"pong\"\nend\n"
  })
  assert Schema.open_state(files, ".mosh/state.modb", now) is Ok(db0)

  idx_json = "{\"schema_version\":1,\"modules\":[{\"name\":\"Ext.Helper\",\"library\":false,\"dependency\":false,\"exports\":[\"ping\"],\"functions\":[{\"name\":\"ping\",\"capabilities\":[]}]}]}"
  cmd_bad = Command.fake(
    Command.replies([
      (Command.spec("mo", ["index", "--json", "ext/helper.mo"]), Command.ok_output(idx_json)),
      (Command.spec("mo", ["check", "ext/helper.mo"]), Command.output(1, "", "type error"))
    ])
  )
  assert Host.propose_extension(db0, files, cmd_bad, "ext_1", "ext/helper.mo", "agent", None, now) is
    Error(VerificationFailed(reason: _))

  cmd_ok = Command.fake(
    Command.replies([
      (Command.spec("mo", ["index", "--json", "ext/helper.mo"]), Command.ok_output(idx_json)),
      (Command.spec("mo", ["check", "ext/helper.mo"]), Command.ok_output("")),
      (Command.spec("mo", ["test", "ext/helper.mo"]), Command.ok_output("1 passed"))
    ])
  )
  inv_spec = Proposals.DynamicInvariantSpec(
    name: "nonempty_ext_title",
    description: "title cannot be empty",
    bucket: "mosh_sessions",
    rule: Proposals.FieldNonEmpty(field: "title")
  )
  assert Host.propose_extension(
    db0,
    files,
    cmd_ok,
    "ext_1",
    "ext/helper.mo",
    "agent",
    Some(inv_spec),
    now
  ) is
    Ok(prop_pair)
  assert not prop_pair.1.active?

  # Non-admin refused
  assert Host.approve_extension(prop_pair.0, "ext_1", "agent", false, now) is
    Error(AdminRequired(id: "ext_1"))
  # Admin approved & activated
  assert Host.approve_extension(prop_pair.0, "ext_1", "owner", true, now) is Ok(act_pair)
  assert act_pair.1.active?
  assert Host.list_active_extensions(act_pair.0).map(fn(xs) xs.size end) == Ok(1)
end
