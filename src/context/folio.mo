## Deterministic 0-LLM Context Folding (`Folio`):
## Collapses older contiguous tool/turn spans into lossless, pointer-backed `FolioEntry`
## digests with ZERO LLM calls and **zero Compaction Laundering** (untrusted provenance,
## error states, and active security constraints remain permanently pinned).
module Context.Folio
expose fold_span, contains_untrusted_warning?, render_folio
use Types{FolioEntry, TurnEvent}

fn contains_untrusted_warning?(text: Text) : Bool
  low = text.ascii_lowercase
  low.contains?("untrusted") or
    low.contains?("lethal trifecta") or
    low.contains?("blocked") or
    low.contains?("injection") or
    low.contains?("refused")
end

## Renders a canonical, non-launderable summary block for an offloaded turn span.
fn render_folio(entry: FolioEntry) : Text
  sec = if entry.preserved_untrusted_warning?
    "SECURITY_PINNED: span read untrusted data or security refusal (taint preserved)"
  else
    "clean"
  end
  files_line = if entry.files_touched.empty?: "none" else: entry.files_touched.join(", ")
  tools_line = if entry.tools_used.empty?: "none" else: entry.tools_used.join(", ")
  errs_line = if entry.errors_seen.empty?: "none" else: entry.errors_seen.join(" | ")
  decs_line = if entry.decisions_linked.empty?: "none" else: entry.decisions_linked.join(", ")
  refs_line = if entry.blob_refs.empty?: "none" else: entry.blob_refs.join(", ")
  "[FOLIO #{entry.id} | seq #{entry.span_start_seq}..#{entry.span_end_seq} | #{sec}]\n  files: #{files_line}\n  tools: #{tools_line}\n  errors: #{errs_line}\n  decisions: #{decs_line}\n  blobs: #{refs_line}"
end

## Deterministically folds a non-empty contiguous list of `TurnEvent`s into a single `FolioEntry`.
fn fold_span(session_id: Text, events: List(TurnEvent), now: Time) : FolioEntry
  promise "tainted input events always preserve security warning in folded folio"
    events.any?(fn(e) e.tainted? end) implies result.preserved_untrusted_warning?
  end

  var min_seq = 0
  var max_seq = 0
  var first = true
  var files = []
  var tools = []
  var errors = []
  var decisions = []
  var blobs = []
  var warned = false

  for ev in events
    if first
      min_seq = ev.seq
      max_seq = ev.seq
      first = false
    else
      if ev.seq < min_seq
        min_seq = ev.seq
      end
      if ev.seq > max_seq
        max_seq = ev.seq
      end
    end

    if ev.tainted? or
      contains_untrusted_warning?(ev.summary) or
      contains_untrusted_warning?(ev.payload_json)
      warned = true
    end

    if ev.kind == "tool_call" or ev.kind == "tool_result"
      if not ev.summary.empty? and not tools.contains?(ev.summary)
        tools = tools.append(ev.summary)
      end
    end
    if ev.kind == "edit" or ev.kind == "file_touch"
      if not ev.summary.empty? and not files.contains?(ev.summary)
        files = files.append(ev.summary)
      end
    end
    if ev.kind == "error" or ev.kind == "security_block"
      if not ev.summary.empty? and not errors.contains?(ev.summary)
        errors = errors.append(ev.summary)
      end
    end
    if ev.kind == "decision"
      if not ev.summary.empty? and not decisions.contains?(ev.summary)
        decisions = decisions.append(ev.summary)
      end
    end
    if ev.kind == "blob_offload"
      if not ev.summary.empty? and not blobs.contains?(ev.summary)
        blobs = blobs.append(ev.summary)
      end
    end
  end

  fid = "folio:#{session_id}:#{min_seq}-#{max_seq}"
  draft = FolioEntry(
    id: fid,
    session_id: session_id,
    span_start_seq: min_seq,
    span_end_seq: max_seq,
    files_touched: files,
    tools_used: tools,
    errors_seen: errors,
    decisions_linked: decisions,
    blob_refs: blobs,
    preserved_untrusted_warning?: warned,
    rendered_summary: "",
    created_at: now
  )
  FolioEntry(
    id: fid,
    session_id: session_id,
    span_start_seq: min_seq,
    span_end_seq: max_seq,
    files_touched: files,
    tools_used: tools,
    errors_seen: errors,
    decisions_linked: decisions,
    blob_refs: blobs,
    preserved_untrusted_warning?: warned,
    rendered_summary: render_folio(draft),
    created_at: now
  )
end
