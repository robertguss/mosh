## Wave 2 Verification Suite:
## Deterministically verifies `mo index --json` ingestion, SHA-256 delta skipping,
## reverse-caller impact & `CoverageTag`, `PEEK` Orientation Map, `VerifiedMemory` drift checks
## and precision-gated surfacing, polyglot Uniform detection (`mo`+`rust`+`ts`+`py`),
## LSP `Content-Length` framing over fake Command, and Surgical Edit 3-line Impact Footer.
module TestWave2
use Command
use Recon.Graph
use Recon.Memory
use Recon.Orient
use Runner.SurgicalEdit{SurgicalEditOutcome}
use Store.Schema
use Types{CoverageTag, MemoryKind, VerifiedMemoryRec}
use Uniforms.Lsp
use Uniforms.Registry

fn t0() : Time
  Time.parse("2026-11-28T02:00:00Z") or stop "time"
end

test "recon ingests mo index JSON, skips unchanged SHA-256, and traces reverse callers"
  now = t0()
  files = Files.in_memory({})
  assert Schema.open_state(files, ".mosh/state.modb", now) is Ok(db0)

  idx_json = "{\"schema_version\":1,\"entry_module\":\"App.Main\",\"modules\":[{\"name\":\"App.Core\",\"path\":\"src/core.mo\",\"sha256\":\"aaa111\",\"library\":false,\"dependency\":false,\"uses\":[],\"exports\":[\"compute_tax\"],\"structs\":[],\"enums\":[],\"functions\":[{\"name\":\"compute_tax\",\"signature\":\"(Int) : Int\",\"exported\":true,\"line\":10,\"end_line\":14,\"calls\":[]}]},{\"name\":\"App.Main\",\"path\":\"src/main.mo\",\"sha256\":\"bbb222\",\"library\":false,\"dependency\":false,\"uses\":[\"App.Core\"],\"exports\":[\"handle_order\"],\"structs\":[],\"enums\":[],\"functions\":[{\"name\":\"handle_order\",\"signature\":\"() : Int\",\"exported\":true,\"line\":5,\"end_line\":9,\"calls\":[\"App.Core.compute_tax\"]}]}]}"

  assert Graph.sync_mo_index_json(db0, idx_json, now) is Ok(p1)
  assert p1.1.files_updated == 2
  assert p1.1.symbols_indexed == 2
  assert p1.1.edges_indexed == 2

  # Re-syncing identical JSON skips both files via SHA-256 delta check
  assert Graph.sync_mo_index_json(p1.0, idx_json, now) is Ok(p2)
  assert p2.1.files_updated == 0
  assert p2.1.files_skipped_unchanged == 2

  assert Graph.link_test(p2.0, "src/core.mo", "tests/test-core.mo", true, now) is Ok(db3)
  assert Graph.mark_file_coverage(db3, "src/core.mo", CoverageVerified, now) is Ok(db4)

  assert Graph.impact_for_file(db4, "src/core.mo") is Ok(rep)
  assert rep.callers.contains?("App.Main.handle_order")
  assert rep.linked_tests.contains?("tests/test-core.mo")
  assert rep.coverage is CoverageVerified
end

test "verified memory detects path & command drift and gates precision surfacing"
  now = t0()
  files = Files.in_memory({"src/core.mo": "module App.Core\nfn ok() : Bool\n  true\nend\n"})
  assert Schema.open_state(files, ".mosh/state.modb", now) is Ok(db0)

  d_ok = VerifiedMemoryRec(
    id: "mem_ok",
    kind: MemDecision,
    title: "Use integer cents for tax",
    body: "All amounts must stay integer cents.",
    linked_paths: ["src/core.mo"],
    check_cmd: Some("mo check src/core.mo"),
    confidence_pct: 95,
    drifted?: false,
    drift_reason: None,
    updated_at: now
  )
  d_dead = VerifiedMemoryRec(
    id: "mem_stale",
    kind: MemDeadEnd,
    title: "Avoid legacy_helper.mo",
    body: "Removed helper module",
    linked_paths: ["src/missing_legacy.mo"],
    check_cmd: None,
    confidence_pct: 90,
    drifted?: false,
    drift_reason: None,
    updated_at: now
  )

  assert Memory.save_memory(db0, d_ok) is Ok(p1)
  assert Memory.save_memory(p1.0, d_dead) is Ok(p2)

  cmd = Command.fake(
    Command.replies([(Command.spec("mo", ["check", "src/core.mo"]), Command.ok_output(""))])
  )
  assert Memory.verify_memory_drift(p2.0, "mem_ok", files, cmd, now) is Ok(v_ok)
  assert not v_ok.1.drifted?

  assert Memory.verify_memory_drift(v_ok.0, "mem_stale", files, cmd, now) is Ok(v_bad)
  assert v_bad.1.drifted?

  assert Memory.surface_relevant_memories(
    v_bad.0,
    ["src/core.mo", "src/missing_legacy.mo"],
    "tax",
    75
  ) is
    Ok(surfaced)
  assert surfaced.size == 1
  assert (surfaced.first.map(fn(m) m.id end)) == Some("mem_ok")
end

test "polyglot uniforms compose Mo+Arvo, Rust, TypeScript, and Python and LSP framing round-trips"
  files = Files.in_memory({
    "mo.toml": "[package]\nname = \"app\"\n[dependencies]\narvo = { path = \"../arvo\" }\n",
    "Cargo.toml": "[package]\nname = \"tui\"\n",
    "package.json": "{\"name\":\"web\"}",
    "pyproject.toml": "[project]\nname = \"ml\"\n"
  })
  cmd = Command.fake(
    Command.replies([
      (Command.spec("mo", ["--version"]), Command.ok_output("mo 0.3.0")),
      (Command.spec("rust-analyzer", ["--version"]), Command.ok_output("rust-analyzer 1.0"))
    ])
  )
  uniforms = Registry.detect_uniforms(files, cmd)
  assert uniforms.size == 4
  assert (uniforms.first.map(fn(u) u.id end)) == Some("mo+arvo")
  assert Registry.uniform_for_path(uniforms, "src/app.rs").map(fn(u) u.language end) == Some("rust")

  req = Lsp.build_position_request(7, "textDocument/definition", "file:///src/main.rs", 12, 4)
  framed = Lsp.encode_frame(req)
  assert framed.starts_with?("Content-Length:")
  decoded = Lsp.decode_frames(framed)
  assert decoded.size == 1
  assert (decoded.first.map(fn(j) j.text_at("method") end)) == Some(Some("textDocument/definition"))
end

test "surgical edit updates code, runs verify pipeline, refreshes coverage, and emits 3-line impact footer"
  now = t0()
  files = Files.in_memory({
    "mo.toml": "[package]\nname = \"demo\"\n",
    "src/calc.mo": "module Calc\nfn tax(x: Int) : Int\n  x\nend\n",
    "src/main.mo": "module Main\nfn total() : Int\n  tax(10)\nend\n"
  })
  assert Schema.open_state(files, ".mosh/state.modb", now) is Ok(db0)
  cmd = Command.fake(
    Command.replies([
      (Command.spec("mo", ["--version"]), Command.ok_output("mo 0.3.0")),
      (Command.spec("mo", ["format", "src/calc.mo"]), Command.ok_output("")),
      (Command.spec("mo", ["check", "src/calc.mo"]), Command.ok_output("")),
      (Command.spec("mo", ["test", "src/calc.mo"]), Command.ok_output("1 passed"))
    ])
  )
  assert Graph.index_file(db0, files, cmd, "src/calc.mo", now) is Ok(p1)
  assert Graph.index_file(p1.0, files, cmd, "src/main.mo", now) is Ok(p2)

  mem = VerifiedMemoryRec(
    id: "m_tax",
    kind: MemDecision,
    title: "Tax uses 10% floor",
    body: "Keep integer floor.",
    linked_paths: ["src/calc.mo"],
    check_cmd: None,
    confidence_pct: 90,
    drifted?: false,
    drift_reason: None,
    updated_at: now
  )
  assert Memory.save_memory(p2.0, mem) is Ok(p3)

  outcome = SurgicalEdit.apply_surgical_edit(
    p3.0,
    files,
    cmd,
    "src/calc.mo",
    "  x\n",
    "  x / 10\n",
    true,
    now
  )
  assert outcome is SurgicalEdited(db: db_after, summary_with_footer: footer, verify_passed?: v_ok)
  assert v_ok
  assert footer.contains?("Delta:")
  assert footer.contains?("Coverage: VERIFIED")
  assert footer.contains?("Impact callers: total")
  assert footer.contains?("Tax uses 10% floor")

  peek = Orient.build_peek_map(db_after, Registry.detect_uniforms(files, cmd), 10)
  assert peek.contains?("[PEEK ORIENTATION MAP]")
  assert peek.contains?("VERIFIED=1")
end
