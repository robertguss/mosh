## Surgical Edit Pipeline (`Runner.SurgicalEdit`):
## Performs confined exact-target or 1-based line-range edits, updates Recon coverage state,
## runs optional `format -> check -> test` uniform commands in 1 turn, and emits a compact
## 3-line Impact & Linked-Decision Footer so models never re-read entire files unnecessarily.
module Runner.SurgicalEdit
expose SurgicalEditOutcome(..),
format_impact_footer,
apply_surgical_edit,
apply_surgical_edit_with_checkpoint
use Command
use Context.Shaper
use Modb.Ledger{Db}
use Recon.Graph
use Recon.Memory
use Security.Confinement
use Types{CoverageTag, coverage_to_text, memory_kind_to_text}
use Uniforms.Registry
use Worlds.Checkpoint

enum SurgicalEditOutcome
  SurgicalEdited(db: Db, summary_with_footer: Text, verify_passed?: Bool)
  SurgicalRejected(db: Db, reason: Text)
end

## Formats the deterministic 3-line Impact & Linked-Decision Footer attached after edits.
fn format_impact_footer(
  delta_summary: Text,
  impact: Types.ImpactReport,
  memories: List(Types.VerifiedMemoryRec)
) : Text
  callers_str = if impact.callers.empty?
    "none indexed"
  else
    impact.callers.take(5).join(", ")
  end
  tests_str = if impact.linked_tests.empty?
    "none"
  else
    impact.linked_tests.take(3).join(", ")
  end
  var mem_bits = []
  for m in memories.take(3)
    mem_bits = mem_bits.append("[#{memory_kind_to_text(m.kind)}] #{m.title}")
  end
  mem_str = if mem_bits.empty?
    "none"
  else
    mem_bits.join(" | ")
  end
  line1 = "Delta: #{delta_summary} | Coverage: #{coverage_to_text(impact.coverage)}"
  line2 = "Impact callers: #{callers_str} | Tests: #{tests_str}"
  line3 = "Linked Memory: #{mem_str}"
  "#{line1}\n#{line2}\n#{line3}"
end

fn run_uniform_pipeline(cmd: Command, rel_path: Text, u: Types.UniformSpec) : (Bool, Text)
  var logs = []
  for step in [u.format_cmd, u.check_cmd, u.test_cmd]
    if step.empty?
      continue
    end
    prog = step.first or ""
    args = step.drop(1).append(rel_path)
    case Command.run(cmd, prog, args, 60.seconds)
      Error(ce): return (false, "verify error on #{prog}: #{ce.to_text}")
      Ok(out):
        if not Command.ok?(out)
          return (
            false,
            "verify failed on '#{prog} #{args.join(" ")}' (exit #{out.status}): #{out.stderr}"
          )
        end
        logs = logs.append("#{prog}:ok")
    end
  end
  (true, logs.join(" -> "))
end

fn apply_surgical_edit_internal(
  db0: Db,
  session_id: Text,
  checkpoint_id_opt: Option(Text),
  files: Files,
  cmd: Command,
  raw_path: Text,
  target: Text,
  replacement: Text,
  run_verify?: Bool,
  now: Time
) : SurgicalEditOutcome
  rel = case Confinement.resolve_under_workspace(raw_path)
    Error(ce): return SurgicalRejected(db: db0, reason: Confinement.to_text(ce))
    Ok(r): r
  end

  old_txt = case files.read_text(rel)
    Ok(t): t
    Error(fe): return SurgicalRejected(db: db0, reason: "read error: #{fe.to_text}")
  end

  if target.empty?
    return SurgicalRejected(db: db0, reason: "surgical edit target cannot be empty")
  end
  occ = old_txt.split(target).size - 1
  if occ != 1
    return SurgicalRejected(
      db: db0,
      reason: "surgical edit refused: target matched #{occ} times in #{rel} (must be unique)"
    )
  end

  new_txt = old_txt.replace(target, replacement)
  case files.write_text(rel, new_txt)
    Error(fe): return SurgicalRejected(db: db0, reason: "write error: #{fe.to_text}")
    Ok(_): Unit
  end

  var db = case checkpoint_id_opt
    Some(cp_id):
      case Checkpoint.capture_checkpoint(db0, cp_id, session_id, rel, old_txt, new_txt, now)
        Ok(pair_cp): pair_cp.0
        Error(_): db0
      end
    None: db0
  end

  db = case Graph.index_file(db, files, cmd, rel, now)
    Ok(pair): pair.0
    Error(_): db
  end

  uniforms = Registry.detect_uniforms(files, cmd)
  var verify_ok = true
  var verify_note = "verify=skipped"
  if run_verify?
    case Registry.uniform_for_path(uniforms, rel)
      Some(u):
        (vok, vmsg) = run_uniform_pipeline(cmd, rel, u)
        verify_ok = vok
        verify_note = vmsg
        if vok
          case Graph.mark_file_coverage(db, rel, CoverageVerified, now)
            Ok(d2): db = d2
            Error(_): Unit
          end
        end
      None: verify_note = "no matching uniform"
    end
  end

  impact = case Graph.impact_for_file(db, rel)
    Ok(rep): rep
    Error(_): Types.ImpactReport(
      target_path: rel,
      callers: [],
      caller_files: [],
      linked_tests: [],
      coverage: Types.CoverageUnknown
    )
  end
  mems = case Memory.surface_relevant_memories(db, [rel], rel, 70)
    Ok(ms): ms
    Error(_): []
  end

  delta = Shaper.line_diff_summary(old_txt, new_txt)
  footer = format_impact_footer("#{delta} (#{verify_note})", impact, mems)
  cp_note = case checkpoint_id_opt
    Some(cp_id): " [checkpoint: #{cp_id}]"
    None: ""
  end
  diff_block = Shaper.compact_unified_diff(rel, target, replacement, 24)
  SurgicalEdited(
    db: db,
    summary_with_footer: "edited #{rel}#{cp_note}\n#{footer}\n#{diff_block}",
    verify_passed?: verify_ok
  )
end

fn apply_surgical_edit(
  db0: Db,
  files: Files,
  cmd: Command,
  raw_path: Text,
  target: Text,
  replacement: Text,
  run_verify?: Bool,
  now: Time
) : SurgicalEditOutcome
  apply_surgical_edit_internal(
    db0,
    "",
    None,
    files,
    cmd,
    raw_path,
    target,
    replacement,
    run_verify?,
    now
  )
end

fn apply_surgical_edit_with_checkpoint(
  db0: Db,
  session_id: Text,
  checkpoint_id: Text,
  files: Files,
  cmd: Command,
  raw_path: Text,
  target: Text,
  replacement: Text,
  run_verify?: Bool,
  now: Time
) : SurgicalEditOutcome
  apply_surgical_edit_internal(
    db0,
    session_id,
    Some(checkpoint_id),
    files,
    cmd,
    raw_path,
    target,
    replacement,
    run_verify?,
    now
  )
end
