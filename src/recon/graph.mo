## Recon-in-MoDB Graph Engine:
## Ingests compiler-exact `mo index --json` data plus deterministic Rust/TypeScript/Python
## structural symbol extraction into `.mosh/state.modb` with SHA-256 delta skipping,
## reverse-caller impact tracing, BM25 symbol search, and `CoverageTag` tracking.
module Recon.Graph
expose ReconError(..),
SyncStats(..),
to_text,
index_file,
remove_file,
sync_mo_index_json,
mark_file_coverage,
link_test,
list_files,
list_symbols_in_file,
search_symbols,
impact_callers,
impact_for_file
use Command
use Crypto
use Json
use Modb.Fts
use Modb.Ledger{Db, LedgerError, WriteMeta}
use Modb.Table{TableError}
use Store.Schema
use Types{CodeEdgeRec, CodeFileRec, CodeSymbolRec, CoverageTag, ImpactReport, TestLinkRec}

enum ReconError
  ReconLedgerErr(LedgerError)
  ReconTableErr(TableError)
  ReconFtsErr(Fts.FtsError)
  ReconFileErr(Text)
  ReconJsonErr(Text)
end

fn to_text(err: ReconError) : Text
  case err
    ReconLedgerErr(e): e.to_text
    ReconTableErr(e): e.to_text
    ReconFtsErr(e): e.to_text
    ReconFileErr(r): "recon file error: #{r}"
    ReconJsonErr(r): "recon parse error: #{r}"
  end
end

struct SyncStats
  files_updated: Int
  files_skipped_unchanged: Int
  symbols_indexed: Int
  edges_indexed: Int
end

fn json_string_list_clean(obj: Json, key: Text) : List(Text)
  var out = []
  case obj.list_at(key)
    Some(items):
      for it in items
        case it
          Json.String(s): out = out.append(s)
          Json.Null: Unit
          Json.Boolean(_): Unit
          Json.Number(_): Unit
          Json.Array(_): Unit
          Json.Object(_): Unit
        end
      end
    None: Unit
  end
  out
end

fn extract_ident(after_kw: Text) : Text
  t = after_kw.trim
  var chars = []
  for ch in t.chars
    ok_ch = ch.ascii_letter? or ch.ascii_digit? or ch == '_'
    if not ok_ch
      break
    end
    chars = chars.append(ch)
  end
  Text.from_chars(chars)
end

fn detect_language(path: Text) : Text
  low = path.ascii_lowercase
  if low.ends_with?(".mo")
    "mo"
  else if low.ends_with?(".rs")
    "rust"
  else if low.ends_with?(".ts") or low.ends_with?(".tsx")
    "typescript"
  else if low.ends_with?(".py")
    "python"
  else
    "text"
  end
end

## Deterministic lightweight AST-like symbol + import extraction for Rust, TypeScript, and Python.
fn extract_structural(path: Text, content: Text) : (
  Text,
  List(Text),
  List(CodeSymbolRec),
  List(CodeEdgeRec)
)
  lang = detect_language(path)
  var uses = []
  var syms = []
  var edges = []
  var mod_name = path
  lines = content.lines

  for (idx, raw_line) in lines.enumerate
    lno = idx + 1
    t = raw_line.trim

    if lang == "mo"
      if t.starts_with?("module ")
        mod_name = (t.drop_prefix("module ") or path).trim
      else if t.starts_with?("use ")
        u = extract_ident(t.drop_prefix("use ") or "")
        if not u.empty?
          uses = uses.append(u)
        end
      else if t.starts_with?("fn ")
        nm = extract_ident(t.drop_prefix("fn ") or "")
        if not nm.empty?
          syms = syms.append(
            CodeSymbolRec(
              id: "#{path}::#{nm}",
              file_path: path,
              module_name: mod_name,
              name: nm,
              kind: "fn",
              signature: t,
              start_line: lno,
              end_line: lno,
              exported?: true
            )
          )
        end
      end
    else if lang == "rust"
      if t.starts_with?("use ")
        u = (t.drop_prefix("use ") or "").replace(";", "").trim
        if not u.empty?
          uses = uses.append(u)
        end
      else if t.starts_with?("pub fn ") or t.starts_with?("fn ") or t.starts_with?("pub async fn ")
        exported? = t.starts_with?("pub ")
        after = t.drop_prefix("pub async fn ") or (
          t.drop_prefix("pub fn ") or (t.drop_prefix("fn ") or "")
        )
        nm = extract_ident(after)
        if not nm.empty?
          syms = syms.append(
            CodeSymbolRec(
              id: "#{path}::#{nm}",
              file_path: path,
              module_name: mod_name,
              name: nm,
              kind: "fn",
              signature: t,
              start_line: lno,
              end_line: lno,
              exported?: exported?
            )
          )
        end
      else if t.starts_with?("pub struct ") or
        t.starts_with?("struct ") or
        t.starts_with?("pub enum ") or
        t.starts_with?("enum ")
        exported? = t.starts_with?("pub ")
        after = t.drop_prefix("pub struct ") or (
          t.drop_prefix("struct ") or (t.drop_prefix("pub enum ") or (t.drop_prefix("enum ") or ""))
        )
        nm = extract_ident(after)
        if not nm.empty?
          syms = syms.append(
            CodeSymbolRec(
              id: "#{path}::#{nm}",
              file_path: path,
              module_name: mod_name,
              name: nm,
              kind: "type",
              signature: t,
              start_line: lno,
              end_line: lno,
              exported?: exported?
            )
          )
        end
      end
    else if lang == "typescript"
      if t.starts_with?("import ")
        uses = uses.append(t)
      else if t.starts_with?("export function ") or
        t.starts_with?("function ") or
        t.starts_with?("export async function ") or
        t.starts_with?("export class ") or
        t.starts_with?("export interface ")
        exported? = t.starts_with?("export ")
        after = t.drop_prefix("export async function ") or (
          t.drop_prefix("export function ") or (
            t.drop_prefix("function ") or (
              t.drop_prefix("export class ") or (t.drop_prefix("export interface ") or "")
            )
          )
        )
        nm = extract_ident(after)
        if not nm.empty?
          syms = syms.append(
            CodeSymbolRec(
              id: "#{path}::#{nm}",
              file_path: path,
              module_name: mod_name,
              name: nm,
              kind: "symbol",
              signature: t,
              start_line: lno,
              end_line: lno,
              exported?: exported?
            )
          )
        end
      end
    else if lang == "python"
      if t.starts_with?("import ") or t.starts_with?("from ")
        uses = uses.append(t)
      else if t.starts_with?("def ") or t.starts_with?("async def ") or t.starts_with?("class ")
        after = t.drop_prefix("async def ") or (
          t.drop_prefix("def ") or (t.drop_prefix("class ") or "")
        )
        nm = extract_ident(after)
        if not nm.empty?
          kind = if t.starts_with?("class ")
            "class"
          else
            "def"
          end
          syms = syms.append(
            CodeSymbolRec(
              id: "#{path}::#{nm}",
              file_path: path,
              module_name: mod_name,
              name: nm,
              kind: kind,
              signature: t,
              start_line: lno,
              end_line: lno,
              exported?: not nm.starts_with?("_")
            )
          )
        end
      end
    end

    # Capture cross-symbol call heuristics inside bodies (excluding declaration line itself)
    if t.contains?("(") and
      not t.starts_with?("fn ") and
      not t.starts_with?("def ") and
      not t.starts_with?("function ")
      case syms.last
        Some(cur_fn):
          callee = extract_ident(t.split("=").last or t)
          if not callee.empty? and
            callee != cur_fn.name and
            callee != "if" and
            callee != "for" and
            callee != "while"
            edges = edges.append(
              CodeEdgeRec(
                id: "#{cur_fn.name}->#{callee}@#{path}:#{lno}",
                from_symbol: cur_fn.name,
                from_file: path,
                to_symbol: callee,
                kind: "call"
              )
            )
          end
        None: Unit
      end
    end
  end
  (mod_name, uses, syms, edges)
end

fn persist_indexed_file(
  db0: Db,
  frec: CodeFileRec,
  syms: List(CodeSymbolRec),
  edges: List(CodeEdgeRec),
  now: Time
) : Result((Db, SyncStats), ReconError)
  case Table.get(Ledger.store(db0), Schema.code_files_table(), frec.path)
    Error(te): return Error(ReconTableErr(te))
    Ok(Some(existing)):
      if existing.sha256 == frec.sha256
        return Ok((
          db0,
          SyncStats(
            files_updated: 0,
            files_skipped_unchanged: 1,
            symbols_indexed: 0,
            edges_indexed: 0
          )
        ))
      end
    Ok(None): Unit
  end

  meta = WriteMeta(
    principal: "mosh:recon",
    action: "recon_sync",
    reason: "index #{frec.path} sha=#{frec.sha256}",
    at: now
  )
  Ledger.transact(
    db0,
    meta,
    "index #{frec.path}",
    Json.Object({"path": Json.String(frec.path), "symbols": Json.int(syms.size)}),
    fn(e) ReconLedgerErr(e) end,
    fn(tx0)
      var tx = try Table.put(tx0, Schema.code_files_table(), frec.path, frec).map_error(
        fn(te) ReconTableErr(te) end
      )
      for s in syms
        tx = try Table.put(tx, Schema.code_symbols_table(), s.id, s).map_error(
          fn(te) ReconTableErr(te) end
        )
        fdoc = Fts.DocumentInput(
          doc_id: s.id,
          scope: frec.path,
          fields: [
            Fts.FieldInput(name: "name", text: s.name, weight: 4),
            Fts.FieldInput(name: "signature", text: s.signature, weight: 2),
            Fts.FieldInput(name: "module", text: s.module_name, weight: 1)
          ]
        )
        tx = try Fts.tx_index_document(tx, Schema.symbols_fts(), fdoc).map_error(
          fn(fe) ReconFtsErr(fe) end
        )
      end
      for ed in edges
        tx = try Table.put(tx, Schema.code_edges_table(), ed.id, ed).map_error(
          fn(te) ReconTableErr(te) end
        )
      end
      Ok((
        tx,
        SyncStats(
          files_updated: 1,
          files_skipped_unchanged: 0,
          symbols_indexed: syms.size,
          edges_indexed: edges.size
        )
      ))
    end
  )
end

## Parses compiler-exact `mo index --json` output into `mosh_code_files`, `mosh_code_symbols`, and `mosh_code_edges`.
fn sync_mo_index_json(db0: Db, index_json: Text, now: Time) : Result((Db, SyncStats), ReconError)
  doc = case Json.parse(index_json)
    Ok(d): d
    Error(je): return Error(ReconJsonErr(je.to_text))
  end
  mods = doc.list_at("modules") or []
  var db = db0
  var total = SyncStats(
    files_updated: 0,
    files_skipped_unchanged: 0,
    symbols_indexed: 0,
    edges_indexed: 0
  )

  for m in mods
    is_lib = m.bool_at("library") or false
    is_dep = m.bool_at("dependency") or false
    if is_lib or is_dep
      continue
    end
    mod_name = m.text_at("name") or "Main"
    path = m.text_at("path") or ""
    if path.empty?
      continue
    end
    sha = m.text_at("sha256") or Crypto.sha256(path.bytes).to_hex
    uses = json_string_list_clean(m, "uses")
    exports = json_string_list_clean(m, "exports")

    var syms = []
    var edges = []
    var max_line = 0

    for st_obj in (m.list_at("structs") or [])
      sname = st_obj.text_at("name") or ""
      sline = st_obj.int_at("line") or 0
      eline = st_obj.int_at("end_line") or sline
      max_line = Int.max(max_line, eline)
      if not sname.empty?
        syms = syms.append(
          CodeSymbolRec(
            id: "#{path}::#{sname}",
            file_path: path,
            module_name: mod_name,
            name: sname,
            kind: "struct",
            signature: "struct #{sname}",
            start_line: sline,
            end_line: eline,
            exported?: st_obj.bool_at("exported") or false
          )
        )
      end
    end

    for en_obj in (m.list_at("enums") or [])
      ename = en_obj.text_at("name") or ""
      sline = en_obj.int_at("line") or 0
      eline = en_obj.int_at("end_line") or sline
      max_line = Int.max(max_line, eline)
      if not ename.empty?
        syms = syms.append(
          CodeSymbolRec(
            id: "#{path}::#{ename}",
            file_path: path,
            module_name: mod_name,
            name: ename,
            kind: "enum",
            signature: "enum #{ename}",
            start_line: sline,
            end_line: eline,
            exported?: en_obj.bool_at("exported") or false
          )
        )
      end
    end

    for fn_obj in (m.list_at("functions") or [])
      fname = fn_obj.text_at("name") or ""
      fsig = fn_obj.text_at("signature") or ""
      sline = fn_obj.int_at("line") or 0
      eline = fn_obj.int_at("end_line") or sline
      max_line = Int.max(max_line, eline)
      if not fname.empty?
        qname = "#{mod_name}.#{fname}"
        syms = syms.append(
          CodeSymbolRec(
            id: "#{path}::#{fname}",
            file_path: path,
            module_name: mod_name,
            name: fname,
            kind: "fn",
            signature: "fn #{fname}#{fsig}",
            start_line: sline,
            end_line: eline,
            exported?: fn_obj.bool_at("exported") or false
          )
        )
        for callee in json_string_list_clean(fn_obj, "calls")
          short_callee = (callee.split(".").last or callee).trim
          edges = edges.append(
            CodeEdgeRec(
              id: "#{qname}->#{callee}",
              from_symbol: qname,
              from_file: path,
              to_symbol: short_callee,
              kind: "call"
            )
          )
          if short_callee != callee
            edges = edges.append(
              CodeEdgeRec(
                id: "#{qname}=>#{callee}",
                from_symbol: qname,
                from_file: path,
                to_symbol: callee,
                kind: "call"
              )
            )
          end
        end
      end
    end

    frec = CodeFileRec(
      path: path,
      sha256: sha,
      language: "mo",
      line_count: max_line,
      module_name: mod_name,
      exports: exports,
      uses: uses,
      coverage: CoverageUnknown,
      indexed_at: now
    )
    (d_next, st) = try persist_indexed_file(db, frec, syms, edges, now)
    db = d_next
    total = SyncStats(
      files_updated: total.files_updated + st.files_updated,
      files_skipped_unchanged: total.files_skipped_unchanged + st.files_skipped_unchanged,
      symbols_indexed: total.symbols_indexed + st.symbols_indexed,
      edges_indexed: total.edges_indexed + st.edges_indexed
    )
  end
  Ok((db, total))
end

## Indexes one workspace file (uses `mo index --json` when `.mo`, else structural parser), skipping unchanged SHA-256.
fn index_file(db0: Db, files: Files, cmd: Command, rel_path: Text, now: Time) : Result(
  (Db, SyncStats),
  ReconError
)
  content = case files.read_text(rel_path)
    Ok(txt): txt
    Error(fe): return Error(ReconFileErr(fe.to_text))
  end
  sha = Crypto.sha256(content.bytes).to_hex

  case Table.get(Ledger.store(db0), Schema.code_files_table(), rel_path)
    Error(te): return Error(ReconTableErr(te))
    Ok(Some(existing)):
      if existing.sha256 == sha
        return Ok((
          db0,
          SyncStats(
            files_updated: 0,
            files_skipped_unchanged: 1,
            symbols_indexed: 0,
            edges_indexed: 0
          )
        ))
      end
    Ok(None): Unit
  end

  if rel_path.ends_with?(".mo")
    case Command.run(cmd, "mo", ["index", "--json", rel_path], 15.seconds)
      Ok(out):
        if Command.ok?(out) and not out.stdout.trim.empty?
          return sync_mo_index_json(db0, out.stdout, now)
        end
      Error(_): Unit
    end
  end

  (mod_name, uses, syms, edges) = extract_structural(rel_path, content)
  frec = CodeFileRec(
    path: rel_path,
    sha256: sha,
    language: detect_language(rel_path),
    line_count: content.lines.size,
    module_name: mod_name,
    exports: syms.map(fn(s) s.name end),
    uses: uses,
    coverage: CoverageUnknown,
    indexed_at: now
  )
  persist_indexed_file(db0, frec, syms, edges, now)
end

## Prunes a deleted file's metadata, symbols, FTS entries, and outgoing call edges from Recon.
fn remove_file(db0: Db, rel_path: Text, now: Time) : Result(Db, ReconError)
  syms = case list_symbols_in_file(db0, rel_path)
    Ok(xs): xs
    Error(_): []
  end
  var edge_ids = []
  case Table.scan(Ledger.store(db0), Schema.code_edges_table(), None, None, 0)
    Ok(rows):
      for pair in rows
        if pair.1.from_file == rel_path
          edge_ids = edge_ids.append(pair.0)
        end
      end
    Error(_): Unit
  end
  meta = WriteMeta(
    principal: "mosh:recon",
    action: "recon_remove",
    reason: "remove #{rel_path}",
    at: now
  )
  Ledger.transact(
    db0,
    meta,
    "remove #{rel_path}",
    Json.Object({"path": Json.String(rel_path)}),
    fn(e) ReconLedgerErr(e) end,
    fn(tx0)
      var tx = try Table.delete(tx0, Schema.code_files_table(), rel_path).map_error(
        fn(te) ReconTableErr(te) end
      )
      for s in syms
        tx = try Table.delete(tx, Schema.code_symbols_table(), s.id).map_error(
          fn(te) ReconTableErr(te) end
        )
        tx = try Fts.tx_remove_document(tx, Schema.symbols_fts(), s.id).map_error(
          fn(fe) ReconFtsErr(fe) end
        )
      end
      for eid in edge_ids
        tx = try Table.delete(tx, Schema.code_edges_table(), eid).map_error(
          fn(te) ReconTableErr(te) end
        )
      end
      Ok((tx, Unit))
    end
  ).map(fn(p) p.0 end)
end

fn mark_file_coverage(db0: Db, rel_path: Text, tag: CoverageTag, now: Time) : Result(Db, ReconError)
  meta = WriteMeta(
    principal: "mosh:recon",
    action: "coverage_update",
    reason: "coverage #{rel_path}",
    at: now
  )
  Ledger.transact(
    db0,
    meta,
    "coverage update #{rel_path}",
    Json.Object({"path": Json.String(rel_path)}),
    fn(e) ReconLedgerErr(e) end,
    fn(tx)
      cur_opt = try Table.tx_get(tx, Schema.code_files_table(), rel_path)
      case cur_opt
        None: Ok((tx, Unit))
        Some(cur):
          next_f = CodeFileRec(
            path: cur.path,
            sha256: cur.sha256,
            language: cur.language,
            line_count: cur.line_count,
            module_name: cur.module_name,
            exports: cur.exports,
            uses: cur.uses,
            coverage: tag,
            indexed_at: now
          )
          t1 = try Table.put(tx, Schema.code_files_table(), rel_path, next_f)
          Ok((t1, Unit))
      end
    end
  ).map(fn(p) p.0 end)
end

fn link_test(db0: Db, source_path: Text, test_path: Text, verified?: Bool, now: Time) : Result(
  Db,
  ReconError
)
  rec = TestLinkRec(
    id: "#{source_path}->#{test_path}",
    source_path: source_path,
    test_path: test_path,
    verified?: verified?,
    updated_at: now
  )
  meta = WriteMeta(principal: "mosh:recon", action: "link_test", reason: rec.id, at: now)
  Ledger.transact(
    db0,
    meta,
    "link test #{test_path}",
    Json.Object({"source": Json.String(source_path), "test": Json.String(test_path)}),
    fn(e) ReconLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.test_links_table(), rec.id, rec)
      Ok((t1, Unit))
    end
  ).map(fn(p) p.0 end)
end

fn list_files(db: Db) : Result(List(CodeFileRec), ReconError)
  rows = try Table.scan(Ledger.store(db), Schema.code_files_table(), None, None, 0).map_error(
    fn(e) ReconTableErr(e) end
  )
  Ok(rows.map(fn(p) p.1 end))
end

fn list_symbols_in_file(db: Db, rel_path: Text) : Result(List(CodeSymbolRec), ReconError)
  rows = try Table.lookup(
    Ledger.store(db),
    Schema.code_symbols_table(),
    Schema.code_symbols_by_file_index(),
    rel_path
  ).map_error(fn(e) ReconTableErr(e) end)
  Ok(rows.map(fn(p) p.1 end))
end

fn search_symbols(db: Db, query_text: Text, limit: Int) : Result(List(Fts.SearchHit), ReconError)
  opts = Fts.SearchOptions(limit: limit, prefix_last_term?: true, required_scope: None)
  Fts.search(Ledger.store(db), Schema.symbols_fts(), query_text, opts).map_error(
    fn(e) ReconFtsErr(e) end
  )
end

fn impact_callers(db: Db, target_path: Text, symbol_name: Text) : Result(ImpactReport, ReconError)
  edge_rows = try Table.lookup(
    Ledger.store(db),
    Schema.code_edges_table(),
    Schema.code_edges_by_to_index(),
    symbol_name
  ).map_error(fn(e) ReconTableErr(e) end)

  var callers = []
  var caller_files = []
  for pair in edge_rows
    ed = pair.1
    if not callers.contains?(ed.from_symbol)
      callers = callers.append(ed.from_symbol)
    end
    if not caller_files.contains?(ed.from_file)
      caller_files = caller_files.append(ed.from_file)
    end
  end

  link_rows = try Table.scan(Ledger.store(db), Schema.test_links_table(), None, None, 0).map_error(
    fn(e) ReconTableErr(e) end
  )
  var tests = []
  for pair in link_rows
    lnk = pair.1
    if lnk.source_path == target_path and not tests.contains?(lnk.test_path)
      tests = tests.append(lnk.test_path)
    end
  end

  cov = case try Table.get(Ledger.store(db), Schema.code_files_table(), target_path).map_error(
    fn(e) ReconTableErr(e) end
  )
    Some(f): f.coverage
    None: CoverageUnknown
  end

  Ok(
    ImpactReport(
      target_path: target_path,
      callers: callers,
      caller_files: caller_files,
      linked_tests: tests,
      coverage: cov
    )
  )
end

## Aggregates reverse callers across all symbols exported/defined inside `target_path`.
fn impact_for_file(db: Db, target_path: Text) : Result(ImpactReport, ReconError)
  syms = try list_symbols_in_file(db, target_path)
  var all_callers = []
  var all_files = []
  var all_tests = []
  var cov = CoverageUnknown
  case try Table.get(Ledger.store(db), Schema.code_files_table(), target_path).map_error(
    fn(e) ReconTableErr(e) end
  )
    Some(f): cov = f.coverage
    None: Unit
  end

  for s in syms
    rep = try impact_callers(db, target_path, s.name)
    for c in rep.callers
      if not all_callers.contains?(c)
        all_callers = all_callers.append(c)
      end
    end
    for cf in rep.caller_files
      if cf != target_path and not all_files.contains?(cf)
        all_files = all_files.append(cf)
      end
    end
    for tp in rep.linked_tests
      if not all_tests.contains?(tp)
        all_tests = all_tests.append(tp)
      end
    end
  end

  Ok(
    ImpactReport(
      target_path: target_path,
      callers: all_callers,
      caller_files: all_files,
      linked_tests: all_tests,
      coverage: cov
    )
  )
end
