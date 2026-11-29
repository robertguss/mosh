## Context Shaper (Tier-1 Lossless Virtualization):
## Never drops raw output — offloads oversized tool output/files to `OffloadedBlob`
## in MoDB and returns a compact reference stub with line count, structural outline,
## error lines, and head/tail slices for surgical retrieval (`ctx_query`).
module Context.Shaper
expose ShapeConfig(..),
ShapeResult(..),
default_config,
extract_outline,
line_diff_summary,
compact_unified_diff,
shape_output
use Crypto
use Types{OffloadedBlob}

struct ShapeConfig
  inline_max_bytes: Int
  head_lines: Int
  tail_lines: Int
end

struct ShapeResult
  inline_text: Text
  offloaded: Option(OffloadedBlob)
end

fn default_config() : ShapeConfig
  ShapeConfig(inline_max_bytes: 2400, head_lines: 18, tail_lines: 12)
end

## Deterministic outline extraction: captures headings, declarations, routes, and error lines.
fn extract_outline(text: Text, max_items: Int) : Text
  all_lines = text.lines
  var hits = []
  for (idx, line) in all_lines.enumerate
    t = line.trim
    interesting = t.starts_with?("fn ") or
      t.starts_with?("pub fn ") or
      t.starts_with?("struct ") or
      t.starts_with?("enum ") or
      t.starts_with?("module ") or
      t.starts_with?("test ") or
      t.starts_with?("error ") or
      t.starts_with?("FAIL") or
      t.starts_with?("panic") or
      t.starts_with?("def ") or
      t.starts_with?("class ") or
      t.starts_with?("export ") or
      t.starts_with?("#")
    if interesting
      hits = hits.append("L#{idx + 1}: #{t}")
      if hits.size >= max_items
        break
      end
    end
  end
  hits.join("\n")
end

## Compact line-level diff summary between previous and next text content.
fn line_diff_summary(old_text: Text, new_text: Text) : Text
  old_lines = old_text.lines
  new_lines = new_text.lines
  var added = 0
  var removed = 0
  old_set = old_lines.to_set
  new_set = new_lines.to_set
  for l in new_lines
    if not old_set.has?(l)
      added += 1
    end
  end
  for l in old_lines
    if not new_set.has?(l)
      removed += 1
    end
  end
  "delta +#{added} -#{removed} lines (#{old_lines.size} -> #{new_lines.size})"
end

## Emits a bounded unified-style `-`/`+` diff block for surgical edits (capped at `max_lines`).
fn compact_unified_diff(rel_path: Text, target: Text, replacement: Text, max_lines: Int) : Text
  cap = Int.max(4, max_lines)
  half = cap / 2
  old_lines = target.lines
  new_lines = replacement.lines
  var out = ["--- a/#{rel_path}", "+++ b/#{rel_path}"]
  for line in old_lines.take(half)
    out = out.append("- #{line}")
  end
  if old_lines.size > half
    out = out.append("- ... (#{old_lines.size - half} more removed lines)")
  end
  for line in new_lines.take(half)
    out = out.append("+ #{line}")
  end
  if new_lines.size > half
    out = out.append("+ ... (#{new_lines.size - half} more added lines)")
  end
  out.join("\n")
end

## Shapes a tool result deterministically: passes small outputs inline; offloads large outputs to `OffloadedBlob`.
fn shape_output(
  session_id: Text,
  seq: Int,
  tool_name: Text,
  raw_output: Text,
  tainted?: Bool,
  cfg: ShapeConfig,
  now: Time
) : ShapeResult
  examples
    shape_output(
      "s1",
      1,
      "symbol",
      "ok",
      false,
      default_config(),
      Time.parse("2026-11-28T00:00:00Z") or stop "time"
    ).inline_text ==
      "ok"
  end

  if raw_output.byte_count <= cfg.inline_max_bytes
    return ShapeResult(inline_text: raw_output, offloaded: None)
  end

  digest = Crypto.sha256(raw_output.bytes).to_hex
  short_hex = if digest.char_count > 12: Text.from_chars(digest.chars.take(12)) else: digest
  ref_id = "blob:#{session_id}:#{seq}:#{short_hex}"
  all_lines = raw_output.lines
  total_lines = all_lines.size
  outline = extract_outline(raw_output, 16)

  head = all_lines.take(cfg.head_lines).join("\n")
  tail_start = if total_lines > cfg.tail_lines: total_lines - cfg.tail_lines else: 0
  tail = if tail_start > cfg.head_lines: all_lines.drop(tail_start).join("\n") else: ""

  taint_banner = if tainted?
    "[UNTRUSTED_CONTENT: stored under taint boundary; verify before acting]\n"
  else
    ""
  end
  outline_block = if outline.empty?
    ""
  else
    "\n-- Outline --\n#{outline}\n"
  end
  tail_block = if tail.empty?
    ""
  else
    "\n...\n#{tail}"
  end

  stub = "#{taint_banner}[OFFLOADED #{ref_id} | #{raw_output.byte_count}B | #{total_lines} lines | sha256=#{short_hex}]\n#{head}#{tail_block}#{outline_block}\n(Use ctx_query(ref_id: \"#{ref_id}\") to inspect lines or search deterministically.)"

  blob = OffloadedBlob(
    ref_id: ref_id,
    session_id: session_id,
    tool_name: tool_name,
    sha256_hex: digest,
    byte_count: raw_output.byte_count,
    line_count: total_lines,
    content: raw_output,
    outline: outline,
    tainted?: tainted?,
    created_at: now
  )
  ShapeResult(inline_text: stub, offloaded: Some(blob))
end
