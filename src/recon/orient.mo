## Progressive `PEEK` Orientation Map Generator:
## Produces a dense, token-efficient structural overview directly from Recon-in-MoDB,
## Adaptive Uniforms, CoverageTag ratios, and active Verified Memories — eliminating wasteful raw scans.
module Recon.Orient
expose build_peek_map
use Modb.Ledger{Db}
use Recon.Graph
use Recon.Memory
use Types{CoverageTag, UniformSpec, coverage_to_text, memory_kind_to_text}

fn build_peek_map(db: Db, uniforms: List(UniformSpec), max_files: Int) : Text
  files = case Graph.list_files(db)
    Ok(fs): fs
    Error(_): []
  end
  mems = case Memory.list_memories(db)
    Ok(ms): ms
    Error(_): []
  end

  var verified_cnt = 0
  var stale_cnt = 0
  var unknown_cnt = 0
  for f in files
    case f.coverage
      CoverageVerified: verified_cnt += 1
      CoverageStale: stale_cnt += 1
      CoverageUnknown: unknown_cnt += 1
    end
  end

  var uni_labels = []
  for u in uniforms
    lsp_tag = if u.lsp_available?
      "+lsp"
    else
      "-ast"
    end
    arvo_tag = if u.arvo_detected?
      "+arvo"
    else
      ""
    end
    uni_labels = uni_labels.append("#{u.id}(#{u.language}#{lsp_tag}#{arvo_tag})")
  end
  uni_line = if uni_labels.empty?
    "none"
  else
    uni_labels.join(", ")
  end

  var lines = [
    "[PEEK ORIENTATION MAP]",
    "Uniforms: #{uni_line}",
    "Indexed files: #{files.size} (VERIFIED=#{verified_cnt}, STALE=#{stale_cnt}, UNKNOWN=#{unknown_cnt})"
  ]

  var shown = 0
  if not files.empty?
    lines = lines.append("Key modules:")
    for f in files
      if shown >= max_files
        break
      end
      exps = if f.exports.empty?
        "internal"
      else
        f.exports.take(6).join(", ")
      end
      lines = lines.append(
        "  - #{f.path} [#{f.language}|#{coverage_to_text(f.coverage)}|#{f.line_count}L]: #{exps}"
      )
      shown += 1
    end
  end

  var active_mems = []
  for m in mems
    if not m.drifted? and m.confidence_pct >= 70
      active_mems = active_mems.append("  - [#{memory_kind_to_text(m.kind)}] #{m.title}")
    end
  end
  if not active_mems.empty?
    lines = lines.append("Active Verified Memory:")
    for am in active_mems.take(8)
      lines = lines.append(am)
    end
  end
  lines.join("\n")
end
