## Deterministic Workspace Auto-Indexing Crawler:
## Performs BFS traversal over workspace folders via `ReadFiles.entries` while skipping
## `.git`, `.mosh`, `node_modules`, `target`, `dist`, `build`, and hidden folders, indexes
## `.mo`/`.rs`/`.ts`/`.tsx`/`.py` sources into Recon-in-MoDB with SHA-256 delta skipping,
## and wires `Graph.link_test` edges between tests and matching source stems.
module Recon.Crawler
expose CrawlReport(..),
to_json,
should_skip_dir?,
is_indexable_source?,
is_test_file?,
file_stem,
collect_source_paths,
crawl_workspace
use Command
use Json
use Modb.Ledger{Db}
use Recon.Graph

struct CrawlReport
  files_scanned: Int
  files_updated: Int
  files_skipped_unchanged: Int
  symbols_indexed: Int
  edges_indexed: Int
  test_links_created: Int
  indexed_paths: List(Text)
end

fn to_json(r: CrawlReport) : Json
  var ps = []
  for p in r.indexed_paths
    ps = ps.append(Json.String(p))
  end
  Json.Object({
    "files_scanned": Json.int(r.files_scanned),
    "files_updated": Json.int(r.files_updated),
    "files_skipped_unchanged": Json.int(r.files_skipped_unchanged),
    "symbols_indexed": Json.int(r.symbols_indexed),
    "edges_indexed": Json.int(r.edges_indexed),
    "test_links_created": Json.int(r.test_links_created),
    "indexed_paths": Json.Array(ps)
  })
end

fn should_skip_dir?(name: Text) : Bool
  if name.empty? or name == "." or name == ".." or name.starts_with?(".")
    return true
  end
  name == "node_modules" or
    name == "target" or
    name == "dist" or
    name == "build" or
    name == "__pycache__" or
    name == "vendor"
end

fn is_indexable_source?(path: Text) : Bool
  low = path.ascii_lowercase
  low.ends_with?(".mo") or
    low.ends_with?(".rs") or
    low.ends_with?(".ts") or
    low.ends_with?(".tsx") or
    low.ends_with?(".py")
end

fn is_test_file?(path: Text) : Bool
  low = path.ascii_lowercase
  base = low.split("/").last or low
  low.starts_with?("tests/") or
    low.starts_with?("test/") or
    low.contains?("/tests/") or
    low.contains?("/test/") or
    base.starts_with?("test_") or
    base.starts_with?("test-") or
    base.contains?("_test.") or
    base.contains?(".test.") or
    base.contains?("-test.") or
    base.contains?("_spec.") or
    base.contains?(".spec.")
end

fn strip_source_ext(name: Text) : Text
  if name.ends_with?(".tsx")
    return name.drop_suffix(".tsx") or name
  end
  if name.ends_with?(".mo")
    return name.drop_suffix(".mo") or name
  end
  if name.ends_with?(".rs")
    return name.drop_suffix(".rs") or name
  end
  if name.ends_with?(".ts")
    return name.drop_suffix(".ts") or name
  end
  if name.ends_with?(".py")
    return name.drop_suffix(".py") or name
  end
  name
end

fn file_stem(path: Text) : Text
  base = (path.split("/").last or path).ascii_lowercase
  var stem = strip_source_ext(base)
  stem = stem.drop_prefix("test_") or (stem.drop_prefix("test-") or stem)
  stem = stem.drop_suffix("_test") or (
    stem.drop_suffix(".test") or (
      stem.drop_suffix("-test") or (
        stem.drop_suffix("_spec") or (stem.drop_suffix(".spec") or stem)
      )
    )
  )
  stem
end

fn join_rel(dir: Text, name: Text) : Text
  if dir == "."
    name
  else
    "#{dir}/#{name}"
  end
end

## Bounded BFS traversal collecting indexable workspace source paths up to `max_files`.
fn collect_source_paths(rf: ReadFiles, max_files: Int) : List(Text)
  if max_files <= 0
    return []
  end
  var queue = ["."]
  var idx = 0
  var found = []
  while idx < queue.size and found.size < max_files
    dir = case queue.get(idx)
      Some(d): d
      None: break
    end
    idx += 1
    entries = case rf.entries(dir)
      Ok(es): es
      Error(_): []
    end
    for entry in entries
      rel = join_rel(dir, entry.name)
      case entry.kind
        Folder:
          if not should_skip_dir?(entry.name)
            queue = queue.append(rel)
          end
        File:
          if is_indexable_source?(rel) and found.size < max_files
            found = found.append(rel)
          end
        Link: Unit
        Other: Unit
      end
      if found.size >= max_files
        break
      end
    end
  end
  found
end

## Indexes all collected source files via `Recon.Graph` (SHA-256 skip) and links test stems.
fn crawl_workspace(db0: Db, files: Files, cmd: Command, max_files: Int, now: Time) : Result(
  (Db, CrawlReport),
  Graph.ReconError
)
  paths = collect_source_paths(files.read_only, max_files)
  var db = db0
  var updated = 0
  var skipped = 0
  var symbols = 0
  var edges = 0
  var src_paths = []
  var test_paths = []

  for p in paths
    if is_test_file?(p)
      test_paths = test_paths.append(p)
    else
      src_paths = src_paths.append(p)
    end
    case Graph.index_file(db, files, cmd, p, now)
      Ok(pair):
        db = pair.0
        st = pair.1
        updated += st.files_updated
        skipped += st.files_skipped_unchanged
        symbols += st.symbols_indexed
        edges += st.edges_indexed
      Error(_): Unit
    end
  end

  var links = 0
  if updated > 0
    for tp in test_paths
      t_stem = file_stem(tp)
      if t_stem.byte_count >= 2
        for sp in src_paths
          if file_stem(sp) == t_stem
            db = try Graph.link_test(db, sp, tp, false, now)
            links += 1
          end
        end
      end
    end
  end

  Ok((
    db,
    CrawlReport(
      files_scanned: paths.size,
      files_updated: updated,
      files_skipped_unchanged: skipped,
      symbols_indexed: symbols,
      edges_indexed: edges,
      test_links_created: links,
      indexed_paths: paths
    )
  ))
end
