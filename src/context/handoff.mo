## Deterministic Handoff Generator: produces a compact, clean-slate cross-session
## handoff document directly from `SessionMeta` + `TurnEvent`s + `FolioEntry`s without LLM waste.
module Context.Handoff
expose HandoffPacket(..), build_handoff, render_markdown
use Types{FolioEntry, SessionMeta, TurnEvent}

struct HandoffPacket
  session_id: Text
  title: Text
  goal: Text
  files_changed: List(Text)
  verified_checks: List(Text)
  open_errors: List(Text)
  decisions: List(Text)
  blob_refs: List(Text)
  spent_usd: Decimal
  tainted?: Bool
end

fn build_handoff(
  session: SessionMeta,
  goal: Text,
  events: List(TurnEvent),
  folios: List(FolioEntry)
) : HandoffPacket
  var files = []
  var verified = []
  var errors = []
  var decisions = []
  var blobs = []
  var tainted = false

  for f in folios
    if f.preserved_untrusted_warning?
      tainted = true
    end
    for x in f.files_touched
      if not files.contains?(x)
        files = files.append(x)
      end
    end
    for x in f.errors_seen
      if not errors.contains?(x)
        errors = errors.append(x)
      end
    end
    for x in f.decisions_linked
      if not decisions.contains?(x)
        decisions = decisions.append(x)
      end
    end
    for x in f.blob_refs
      if not blobs.contains?(x)
        blobs = blobs.append(x)
      end
    end
  end

  for ev in events
    if ev.tainted?
      tainted = true
    end
    if (ev.kind == "edit" or ev.kind == "file_touch") and not files.contains?(ev.summary)
      files = files.append(ev.summary)
    end
    if ev.kind == "verify_pass" and not verified.contains?(ev.summary)
      verified = verified.append(ev.summary)
    end
    if (ev.kind == "error" or ev.kind == "security_block") and not errors.contains?(ev.summary)
      errors = errors.append(ev.summary)
    end
    if ev.kind == "decision" and not decisions.contains?(ev.summary)
      decisions = decisions.append(ev.summary)
    end
    if ev.kind == "blob_offload" and not blobs.contains?(ev.summary)
      blobs = blobs.append(ev.summary)
    end
  end

  HandoffPacket(
    session_id: session.id,
    title: session.title,
    goal: goal,
    files_changed: files,
    verified_checks: verified,
    open_errors: errors,
    decisions: decisions,
    blob_refs: blobs,
    spent_usd: session.total_cost_usd,
    tainted?: tainted
  )
end

fn render_markdown(pkt: HandoffPacket) : Text
  taint_str = if pkt.tainted?: "TAINTED (preserved)" else: "clean"
  files_str = if pkt.files_changed.empty?: "none" else: pkt.files_changed.join(", ")
  checks_str = if pkt.verified_checks.empty?: "none" else: pkt.verified_checks.join(", ")
  errs_str = if pkt.open_errors.empty?: "none" else: pkt.open_errors.join(" | ")
  decs_str = if pkt.decisions.empty?: "none" else: pkt.decisions.join(", ")
  blobs_str = if pkt.blob_refs.empty?: "none" else: pkt.blob_refs.join(", ")
  lines = [
    "# Mosh Session Handoff (#{pkt.session_id})",
    "- Title: #{pkt.title}",
    "- Goal: #{pkt.goal}",
    "- Cost USD: #{pkt.spent_usd.to_text}",
    "- Security Taint: #{taint_str}",
    "- Files Modified: #{files_str}",
    "- Checks Passing: #{checks_str}",
    "- Open Errors/Blocks: #{errs_str}",
    "- Linked Decisions: #{decs_str}",
    "- Virtualized Blobs: #{blobs_str}"
  ]
  lines.join("\n")
end
