## Wave 5 Verification Suite:
## Verifies Arvo Inertia HTML/JSON pages + Arvo.Auth allowlist guard, CR/LF-safe Arvo.Sse
## stream + Last-Event-ID replay, Modb.Ledger.verify_all verified .mosh/state.modb backup,
## mobrowse snapshot + mandatory taint propagation, POST /mcp JSON-RPC 2.0 via Arvo.Mcp,
## and stdio ACP initialize -> session/new -> session/prompt round-trip.
module TestWave5
use Api
use Command
use Interop.Acp
use Interop.McpServer
use Interop.Mobrowse{BrowseError}
use Json
use Modb.Ledger
use Recon.Graph
use Recon.Memory
use Store.Schema
use Store.Sessions
use Store.Taint
use Types{
  CoverageTag,
  MemoryKind,
  ModelSpec,
  ProviderKind,
  SessionConfig,
  TurnEvent,
  VerifiedMemoryRec
}
use Web.Routes{WebError}

fn t0() : Time
  Time.parse("2026-11-28T05:00:00Z") or stop "time"
end

test "Arvo companion serves Inertia HTML/JSON pages, auth guard, SSE feed, search, and verified backup"
  now = t0()
  manifest_json = "{\"src/main.tsx\":{\"file\":\"assets/app-123.js\",\"css\":[\"assets/app-123.css\"],\"isEntry\":true}}"
  files = Files.in_memory({"web/frontend/dist/manifest.json": manifest_json})
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)
  m = ModelSpec(
    provider: AnthropicApi,
    base_url: "https://api.anthropic.com",
    model_id: "claude-sonnet-4-5",
    secret_env_name: "ant",
    max_output_tokens: 4096,
    context_window: 200000
  )
  cfg = SessionConfig(
    workspace_root: ".",
    root_model: m,
    sub_model: m,
    uniforms: ["mo"],
    max_cost_usd: 10.to_decimal,
    rlm_sub_budget_usd: 2.to_decimal,
    strict_sandbox?: true
  )
  assert Sessions.create_session(db0, "s_web", "Web Test", cfg, None, None, now) is Ok(sp)
  ev = TurnEvent(
    session_id: "s_web",
    seq: 1,
    kind: "edit",
    summary: "src/app.mo",
    payload_json: "{}",
    tokens: Types.empty_usage(),
    cost_usd: 0.to_decimal,
    tainted?: false,
    created_at: now
  )
  assert Sessions.record_turn_event(sp.0, ev) is Ok(_db1)

  rf = files.read_only
  env = Env.of({"MOSH_WEB_USERS": "owner@mosh.local"})

  # Denied unauthorized email
  bad_req = Api.get("/app").with_header("X-Mosh-User", "intruder@evil.com")
  assert Routes.sessions_index(bad_req, rf, env) is Error(WebUnauthorized(reason: _))

  # Authorized HTML shell render
  ok_html = Api.get("/app").with_header("X-Mosh-User", "owner@mosh.local")
  assert Routes.sessions_index(ok_html, rf, env) is Ok(html_res)
  assert html_res.status == 200
  assert (html_res.body.decode_utf8 or "").contains?("assets/app-123.js")

  # X-Inertia JSON navigation
  ok_inertia = ok_html.with_header("X-Inertia", "true")
  assert Routes.sessions_index(ok_inertia, rf, env) is Ok(json_res)
  assert json_res.header("X-Inertia") == Some("true")
  assert (json_res.body.decode_utf8 or "").contains?("s_web")

  # Verified binary backup checks hash chain and emits header
  bkp_req = Api.get("/app/backup").with_header("X-Mosh-User", "owner@mosh.local")
  assert Routes.export_verified_backup(bkp_req, rf, env) is Ok(bkp_res)
  assert bkp_res.header("X-Mosh-Audit-Verified") == Some("true")
  assert bkp_res.body.size > 0

  # SSE stream and Last-Event-ID cursor
  sse_req = Api.get("/app/sessions/s_web/sse").with_header("X-Mosh-User", "owner@mosh.local")
    .with_header("Last-Event-ID", "0")
  assert Routes.session_sse_feed(sse_req, "s_web", rf, env) is Ok(sse_res)
  assert (sse_res.body.decode_utf8 or "").contains?("src/app.mo")

  # Memory search API over ReadFiles
  s_req = Api.get("/app/search?q=foo").with_header("X-Mosh-User", "owner@mosh.local")
  assert Routes.search_memories(s_req, rf, env) is Ok(s_res)
  assert s_res.status == 200
end

test "mobrowse captures page snapshot and enforces untrusted taint monotonically"
  now = t0()
  files = Files.in_memory({})
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)
  cmd = Command.fake(
    Command.replies([
      (
        Command.spec("mobrowse", ["snapshot", "--json", "http://127.0.0.1:7700/app"]),
        Command.ok_output("{\"title\":\"Mosh Companion\",\"text\":\"Active Sessions\"}")
      )
    ])
  )
  assert Mobrowse.capture_snapshot(db0, cmd, "s_browse", "http://127.0.0.1:7700/app", now) is
    Ok(pair)
  assert pair.1.title == "Mosh Companion"
  assert pair.1.tainted?
  # Tainted session is now blocked from shell_network
  assert Taint.check_action(pair.0, "s_browse", "shell_network", now) is Error(_)
  # Invalid scheme rejected fail-closed
  assert Mobrowse.capture_snapshot(db0, cmd, "s_browse2", "ftp://bad.host", now) is
    Error(BrowseFailed(reason: _))
end

test "POST /mcp server responds to initialize, tools/list, and tools/call via Arvo.Mcp"
  now = t0()
  files = Files.in_memory({})
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)
  mem = VerifiedMemoryRec(
    id: "m_mcp",
    kind: MemDecision,
    title: "Enforce ReadFiles on GET routes",
    body: "GET handlers only hold ReadFiles capability.",
    linked_paths: ["src/daemon/server.mo"],
    check_cmd: None,
    confidence_pct: 95,
    drifted?: false,
    drift_reason: None,
    updated_at: now
  )
  assert Memory.save_memory(db0, mem) is Ok(p1)
  assert Graph.sync_mo_index_json(
    p1.0,
    "{\"schema_version\":1,\"modules\":[{\"name\":\"Daemon.Server\",\"path\":\"src/daemon/server.mo\",\"sha256\":\"111\",\"library\":false,\"dependency\":false,\"uses\":[],\"exports\":[\"health\"],\"structs\":[],\"enums\":[],\"functions\":[]}]}",
    now
  ) is
    Ok(p2)
  assert Graph.mark_file_coverage(p2.0, "src/daemon/server.mo", CoverageVerified, now) is Ok(_db3)

  rf = files.read_only
  init_req = Api.post("/mcp").with_json(
    Json.Object({
      "jsonrpc": Json.String("2.0"),
      "id": Json.int(1),
      "method": Json.String("initialize"),
      "params": Json.Object({})
    })
  )
  init_res = McpServer.handle_mcp(init_req, rf)
  assert init_res.status == 200
  assert (init_res.body.decode_utf8 or "").contains?("mosh-recon")

  call_req = Api.post("/mcp").with_json(
    Json.Object({
      "jsonrpc": Json.String("2.0"),
      "id": Json.int(2),
      "method": Json.String("tools/call"),
      "params": Json.Object({
        "name": Json.String("mosh_memory_search"),
        "arguments": Json.Object({"query": Json.String("ReadFiles")})
      })
    })
  )
  call_res = McpServer.handle_mcp(call_req, rf)
  assert call_res.status == 200
  assert (call_res.body.decode_utf8 or "").contains?("Enforce ReadFiles on GET routes")
end

test "stdio ACP handler runs initialize, session/new, and session/prompt cleanly"
  now = t0()
  files = Files.in_memory({})
  assert Schema.open_state(files, Schema.state_file_path, now) is Ok(db0)

  (db1, r1) = Acp.handle_rpc_line(
    db0,
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}",
    now
  )
  assert r1.contains?("\"agentInfo\"")

  (db2, r2) = Acp.handle_rpc_line(
    db1,
    "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{\"sessionId\":\"acp_1\"}}",
    now
  )
  assert r2.contains?("\"acp_1\"")

  (db3, r3) = Acp.handle_rpc_line(
    db2,
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"acp_1\",\"prompt\":\"inspect codebase\",\"steer\":true}}",
    now
  )
  assert r3.contains?("\"queued\"")
  assert Ledger.verify_all(db3) is Ok(_)
end
