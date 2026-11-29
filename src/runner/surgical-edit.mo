## Surgical Edit Pipeline (`Runner.SurgicalEdit`):
## Performs confined exact single/multi-hunk edits, file creation, and file deletion,
## captures Tier-1 SHA-256 checkpoints, refreshes Recon-in-MoDB, runs optional
## `format -> check -> test` verification, and emits compact diffs + 3-line Impact Footers.
module Runner.SurgicalEdit
expose SurgicalEditOutcome(..),
format_impact_footer,
apply_surgical_edit,
apply_surgical_edit_with_checkpoint,
apply_multi_hunk_edit,
apply_create_file,
apply_delete_file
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

fn ensure_parent_folders(files: Files, rel_path: Text) : Unit
  parts = rel_path.split("/")
  if parts.size <= 1
    return Unit
  end
  var acc = ""
  limit = parts.size - 1
  for (i, seg) in parts.enumerate
    if i >= limit
      break
    end
    if not seg.empty? and seg != "."
      acc = if acc.empty?: seg else: "#{acc}/#{seg}"
      _mk = files.make_folder(acc)
    end
  end
  Unit
end

fn finalize_edit_feedback(
  db0: Db,
  files: Files,
  cmd: Command,
  rel: Text,
  cp_note: Text,
  verb: Text,
  delta: Text,
  diff_block: Text,
  run_verify?: Bool,
  now: Time
) : SurgicalEditOutcome
  var db = case Graph.index_file(db0, files, cmd, rel, now)
    Ok(pair): pair.0
    Error(_): db0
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

  footer = format_impact_footer("#{delta} (#{verify_note})", impact, mems)
  SurgicalEdited(
    db: db,
    summary_with_footer: "#{verb} #{rel}#{cp_note}\n#{footer}\n#{diff_block}",
    verify_passed?: verify_ok
  )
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

  db = case checkpoint_id_opt
    Some(cp_id):
      case Checkpoint.capture_checkpoint(db0, cp_id, session_id, rel, old_txt, new_txt, now)
        Ok(pair_cp): pair_cp.0
        Error(_): db0
      end
    None: db0
  end
  cp_note = case checkpoint_id_opt
    Some(cp_id): " [checkpoint: #{cp_id}]"
    None: ""
  end
  delta = Shaper.line_diff_summary(old_txt, new_txt)
  diff_block = Shaper.compact_unified_diff(rel, target, replacement, 24)
  finalize_edit_feedback(
    db,
    files,
    cmd,
    rel,
    cp_note,
    "edited",
    delta,
    diff_block,
    run_verify?,
    now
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

## Validates every `(target, replacement)` hunk uniquely in memory before touching disk once
## (all-or-nothing atomicity), captures one Tier-1 checkpoint, re-indexes, and returns diff+footer.
fn apply_multi_hunk_edit(
  db0: Db,
  session_id: Text,
  checkpoint_id: Text,
  files: Files,
  cmd: Command,
  raw_path: Text,
  hunks: List((Text, Text)),
  run_verify?: Bool,
  now: Time
) : SurgicalEditOutcome
  rel = case Confinement.resolve_under_workspace(raw_path)
    Error(ce): return SurgicalRejected(db: db0, reason: Confinement.to_text(ce))
    Ok(r): r
  end
  if hunks.empty?
    return SurgicalRejected(db: db0, reason: "multi-hunk edit requires at least 1 hunk")
  end
  old_txt = case files.read_text(rel)
    Ok(t): t
    Error(fe): return SurgicalRejected(db: db0, reason: "read error: #{fe.to_text}")
  end

  var working = old_txt
  var diff_parts = []
  for (idx, h) in hunks.enumerate
    tgt = h.0
    rep = h.1
    if tgt.empty?
      return SurgicalRejected(db: db0, reason: "hunk ##{idx + 1} target cannot be empty")
    end
    occ = working.split(tgt).size - 1
    if occ != 1
      return SurgicalRejected(
        db: db0,
        reason: "multi-hunk edit aborted atomically: hunk ##{idx + 1} matched #{occ} times in #{rel}"
      )
    end
    working = working.replace(tgt, rep)
    diff_parts = diff_parts.append(Shaper.compact_unified_diff(rel, tgt, rep, 12))
  end

  case files.write_text(rel, working)
    Error(fe): return SurgicalRejected(db: db0, reason: "write error: #{fe.to_text}")
    Ok(_): Unit
  end
  db = case Checkpoint.capture_checkpoint(
    db0,
    checkpoint_id,
    session_id,
    rel,
    old_txt,
    working,
    now
  )
    Ok(pair_cp): pair_cp.0
    Error(_): db0
  end
  delta = "#{hunks.size} hunks, #{Shaper.line_diff_summary(old_txt, working)}"
  finalize_edit_feedback(
    db,
    files,
    cmd,
    rel,
    " [checkpoint: #{checkpoint_id}]",
    "multi-edited",
    delta,
    diff_parts.join("\n"),
    run_verify?,
    now
  )
end

## Creates a new confined workspace file (refusing overwrite unless requested), captures a
## Tier-1 create checkpoint (`__ABSENT__`), indexes in Recon, and runs optional verification.
fn apply_create_file(
  db0: Db,
  session_id: Text,
  checkpoint_id: Text,
  files: Files,
  cmd: Command,
  raw_path: Text,
  content: Text,
  overwrite?: Bool,
  run_verify?: Bool,
  now: Time
) : SurgicalEditOutcome
  rel = case Confinement.resolve_under_workspace(raw_path)
    Error(ce): return SurgicalRejected(db: db0, reason: Confinement.to_text(ce))
    Ok(r): r
  end
  already? = files.exists?(rel)
  if already? and not overwrite?
    return SurgicalRejected(
      db: db0,
      reason: "create refused: #{rel} already exists (pass overwrite=true or use edit replace)"
    )
  end
  old_opt = if already?
    case files.read_text(rel)
      Ok(t): Some(t)
      Error(_): None
    end
  else
    None
  end
  ensure_parent_folders(files, rel)
  case files.write_text(rel, content)
    Error(fe): return SurgicalRejected(db: db0, reason: "create write error: #{fe.to_text}")
    Ok(_): Unit
  end
  db = case old_opt
    Some(prev):
      case Checkpoint.capture_checkpoint(db0, checkpoint_id, session_id, rel, prev, content, now)
        Ok(p): p.0
        Error(_): db0
      end
    None:
      case Checkpoint.capture_create_checkpoint(db0, checkpoint_id, session_id, rel, content, now)
        Ok(p): p.0
        Error(_): db0
      end
  end
  old_diff = old_opt or ""
  delta = "created #{content.lines.size} lines"
  diff_block = Shaper.compact_unified_diff(rel, old_diff, content, 24)
  finalize_edit_feedback(
    db,
    files,
    cmd,
    rel,
    " [checkpoint: #{checkpoint_id}]",
    "created",
    delta,
    diff_block,
    run_verify?,
    now
  )
end

## Deletes a confined workspace file, captures a reversible Tier-1 delete checkpoint (`__ABSENT__`),
## and prunes the file from Recon-in-MoDB.
fn apply_delete_file(
  db0: Db,
  session_id: Text,
  checkpoint_id: Text,
  files: Files,
  raw_path: Text,
  now: Time
) : SurgicalEditOutcome
  rel = case Confinement.resolve_under_workspace(raw_path)
    Error(ce): return SurgicalRejected(db: db0, reason: Confinement.to_text(ce))
    Ok(r): r
  end
  old_txt = case files.read_text(rel)
    Ok(t): t
    Error(fe): return SurgicalRejected(db: db0, reason: "delete read error: #{fe.to_text}")
  end
  db1 = case Checkpoint.capture_delete_checkpoint(db0, checkpoint_id, session_id, rel, old_txt, now)
    Ok(pair): pair.0
    Error(_): db0
  end
  case files.remove(rel)
    Error(fe): return SurgicalRejected(db: db1, reason: "delete error: #{fe.to_text}")
    Ok(_): Unit
  end
  db2 = case Graph.remove_file(db1, rel, now)
    Ok(d): d
    Error(_): db1
  end
  footer = "deleted #{rel} [checkpoint: #{checkpoint_id}] (#{old_txt.lines.size} lines removed)\nUse world(action=\"undo\", checkpoint_id=\"#{checkpoint_id}\") to restore."
  SurgicalEdited(db: db2, summary_with_footer: footer, verify_passed?: true)
end
