## Self-Growing Verifiable Mo Extension Host:
## 1. Extracts exact capabilities + exports via `mo index --json` to build a `CapabilityDiff`.
## 2. Rejects any extension whose `mo check` or `mo test` (`examples`/`promise`) gate fails.
## 3. Links optional `Modb.Proposals` governance checks and requires explicit `is_admin`
##    human approval before hot-activating in `mosh_extensions`.
module Extensions.Host
expose ExtError(..),
to_text,
inspect_extension,
propose_extension,
approve_extension,
disable_extension,
list_active_extensions,
list_all_extensions,
get_extension,
execute_extension
use Command
use Crypto
use Json
use Modb.Ledger{Db, LedgerError, WriteMeta}
use Modb.Policy
use Modb.Proposals
use Modb.Table{TableError}
use Modb.Views
use Security.Confinement
use Store.Schema
use Types{ExtensionRec}

enum ExtError
  ExtLedgerErr(LedgerError)
  ExtTableErr(TableError)
  ExtProposalErr(Proposals.ProposalError)
  VerificationFailed(reason: Text)
  AdminRequired(id: Text)
  ExtensionNotFound(id: Text)
  HashDriftDetected(id: Text, expected: Text, actual: Text)
  ExtensionInactive(id: Text)
  ExtensionExecErr(reason: Text)
  ExtensionPathErr(reason: Text)
end

fn to_text(err: ExtError) : Text
  case err
    ExtLedgerErr(e): e.to_text
    ExtTableErr(e): e.to_text
    ExtProposalErr(e): e.to_text
    VerificationFailed(reason: r): "extension verification gate failed: #{r}"
    AdminRequired(id: s): "human admin approval required to activate extension '#{s}'"
    ExtensionNotFound(id: s): "extension '#{s}' not found"
    HashDriftDetected(id: s, expected: exp, actual: act): "extension '#{s}' hash drift detected (expected #{exp}, got #{act}); re-approval required"
    ExtensionInactive(id: s): "extension '#{s}' is not approved/active"
    ExtensionExecErr(reason: r): "extension execution failed: #{r}"
    ExtensionPathErr(reason: r): "extension path error: #{r}"
  end
end

fn extract_str_array(obj: Json, key: Text) : List(Text)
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

fn classify_risk(caps: List(Text)) : Text
  for c in caps
    low = c.ascii_lowercase
    if low == "command" or low == "network" or low == "files"
      return "high"
    end
  end
  if not caps.empty?
    "medium"
  else
    "low"
  end
end

## Inspects `module_path` with `mo index --json` AND runs `mo check` + `mo test` gates.
fn inspect_extension(files: Files, cmd: Command, id: Text, module_path: Text, now: Time) : Result(
  ExtensionRec,
  ExtError
)
  rel = try Confinement.resolve_under_workspace(module_path).map_error(
    fn(ce) ExtensionPathErr(reason: Confinement.to_text(ce)) end
  )
  src = case files.read_text(rel)
    Ok(t): t
    Error(fe): return Error(VerificationFailed(reason: "cannot read #{rel}: #{fe.to_text}"))
  end
  sha = Crypto.sha256(src.bytes).to_hex

  idx_out = case Command.run(cmd, "mo", ["index", "--json", rel], 15.seconds)
    Error(ce): return Error(VerificationFailed(reason: "mo index failed: #{ce.to_text}"))
    Ok(o):
      if not Command.ok?(o)
        return Error(VerificationFailed(reason: "mo index exited #{o.status}: #{o.stderr}"))
      end
      o.stdout
  end

  doc = case Json.parse(idx_out)
    Ok(d): d
    Error(je): return Error(VerificationFailed(reason: "invalid index JSON: #{je.to_text}"))
  end
  mods = doc.list_at("modules") or []
  var caps = []
  var exports = []
  for m in mods
    is_lib = m.bool_at("library") or false
    is_dep = m.bool_at("dependency") or false
    if is_lib or is_dep
      continue
    end
    for e in extract_str_array(m, "exports")
      if not exports.contains?(e)
        exports = exports.append(e)
      end
    end
    for fobj in (m.list_at("functions") or [])
      for c in extract_str_array(fobj, "capabilities")
        if not caps.contains?(c)
          caps = caps.append(c)
        end
      end
    end
  end

  case Command.run(cmd, "mo", ["check", rel], 20.seconds)
    Error(ce): return Error(VerificationFailed(reason: "mo check failed: #{ce.to_text}"))
    Ok(o):
      if not Command.ok?(o)
        return Error(VerificationFailed(reason: "mo check failed: #{o.stderr}"))
      end
  end
  case Command.run(cmd, "mo", ["test", rel], 30.seconds)
    Error(ce): return Error(VerificationFailed(reason: "mo test failed: #{ce.to_text}"))
    Ok(o):
      if not Command.ok?(o)
        return Error(VerificationFailed(reason: "mo test examples/promises failed: #{o.stderr}"))
      end
  end

  Ok(
    ExtensionRec(
      id: id,
      module_path: rel,
      sha256: sha,
      capabilities: caps,
      exports: exports,
      risk_level: classify_risk(caps),
      proposal_id: None,
      approved?: false,
      approved_by: "",
      active?: false,
      updated_at: now
    )
  )
end

## Verifies, computes risk + MoDB governance proposal if supplied, and stores extension as pending.
fn propose_extension(
  db0: Db,
  files: Files,
  cmd: Command,
  id: Text,
  module_path: Text,
  proposer: Text,
  invariant_rule: Option(Proposals.DynamicInvariantSpec),
  now: Time
) : Result((Db, ExtensionRec), ExtError)
  rec0 = try inspect_extension(files, cmd, id, module_path, now)
  var db = db0
  var prop_id_opt = None
  case invariant_rule
    Some(ispec):
      pid = "ext_prop_#{id}"
      (d1, _gp) = try Proposals.submit_proposal(
        db,
        Views.catalog(),
        Policy.policy(),
        pid,
        Proposals.ProposeInvariant(spec: ispec),
        proposer,
        None,
        "companion invariant for extension #{id}",
        now
      ).map_error(fn(pe) ExtProposalErr(pe) end)
      db = d1
      prop_id_opt = Some(pid)
    None: Unit
  end

  rec = ExtensionRec(
    id: rec0.id,
    module_path: rec0.module_path,
    sha256: rec0.sha256,
    capabilities: rec0.capabilities,
    exports: rec0.exports,
    risk_level: rec0.risk_level,
    proposal_id: prop_id_opt,
    approved?: false,
    approved_by: "",
    active?: false,
    updated_at: now
  )
  meta = WriteMeta(
    principal: proposer,
    action: "extension_propose",
    reason: "propose extension #{id} risk=#{rec.risk_level}",
    at: now
  )
  Ledger.transact(
    db,
    meta,
    "propose extension '#{id}'",
    Json.Object({
      "id": Json.String(id),
      "risk": Json.String(rec.risk_level),
      "sha256": Json.String(rec.sha256)
    }),
    fn(e) ExtLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.extensions_table(), id, rec).map_error(
        fn(te) ExtTableErr(te) end
      )
      Ok((t1, rec))
    end
  )
end

## Admin-only hot activation: fails closed if `is_admin == false`, commits proposal + sets `active?: true`.
fn approve_extension(db0: Db, id: Text, reviewer: Text, is_admin?: Bool, now: Time) : Result(
  (Db, ExtensionRec),
  ExtError
)
  if not is_admin?
    return Error(AdminRequired(id: id))
  end
  cur_opt = try Table.get(Ledger.store(db0), Schema.extensions_table(), id).map_error(
    fn(te) ExtTableErr(te) end
  )
  cur = try cur_opt.or_fail(ExtensionNotFound(id: id))

  var db = db0
  case cur.proposal_id
    Some(pid):
      (d1, _gp) = try Proposals.approve_proposal(
        db,
        Views.catalog(),
        Policy.policy(),
        pid,
        reviewer,
        true,
        "approved alongside extension #{id}",
        now
      ).map_error(fn(pe) ExtProposalErr(pe) end)
      db = d1
    None: Unit
  end

  active_rec = ExtensionRec(
    id: cur.id,
    module_path: cur.module_path,
    sha256: cur.sha256,
    capabilities: cur.capabilities,
    exports: cur.exports,
    risk_level: cur.risk_level,
    proposal_id: cur.proposal_id,
    approved?: true,
    approved_by: reviewer,
    active?: true,
    updated_at: now
  )
  meta = WriteMeta(
    principal: reviewer,
    action: "extension_activate",
    reason: "activate #{id}",
    at: now
  )
  Ledger.transact(
    db,
    meta,
    "activate extension '#{id}'",
    Json.Object({"id": Json.String(id), "approved_by": Json.String(reviewer)}),
    fn(e) ExtLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.extensions_table(), id, active_rec).map_error(
        fn(te) ExtTableErr(te) end
      )
      Ok((t1, active_rec))
    end
  )
end

fn list_active_extensions(db: Db) : Result(List(ExtensionRec), ExtError)
  rows = try Table.scan(Ledger.store(db), Schema.extensions_table(), None, None, 0).map_error(
    fn(te) ExtTableErr(te) end
  )
  var out = []
  for pair in rows
    if pair.1.active?
      out = out.append(pair.1)
    end
  end
  Ok(out)
end

fn list_all_extensions(db: Db) : Result(List(ExtensionRec), ExtError)
  rows = try Table.scan(Ledger.store(db), Schema.extensions_table(), None, None, 0).map_error(
    fn(te) ExtTableErr(te) end
  )
  var out = []
  for pair in rows
    out = out.append(pair.1)
  end
  Ok(out)
end

fn get_extension(db: Db, id: Text) : Result(Option(ExtensionRec), ExtError)
  Table.get(Ledger.store(db), Schema.extensions_table(), id).map_error(fn(te) ExtTableErr(te) end)
end

## Deactivates an active or pending extension and records an audited ledger entry.
fn disable_extension(db0: Db, id: Text, reviewer: Text, now: Time) : Result(
  (Db, ExtensionRec),
  ExtError
)
  cur_opt = try get_extension(db0, id)
  cur = try cur_opt.or_fail(ExtensionNotFound(id: id))
  disabled_rec = ExtensionRec(
    id: cur.id,
    module_path: cur.module_path,
    sha256: cur.sha256,
    capabilities: cur.capabilities,
    exports: cur.exports,
    risk_level: cur.risk_level,
    proposal_id: cur.proposal_id,
    approved?: cur.approved?,
    approved_by: reviewer,
    active?: false,
    updated_at: now
  )
  meta = WriteMeta(
    principal: reviewer,
    action: "extension_disable",
    reason: "disable #{id}",
    at: now
  )
  Ledger.transact(
    db0,
    meta,
    "disable extension '#{id}'",
    Json.Object({"id": Json.String(id), "disabled_by": Json.String(reviewer)}),
    fn(e) ExtLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.extensions_table(), id, disabled_rec).map_error(
        fn(te) ExtTableErr(te) end
      )
      Ok((t1, disabled_rec))
    end
  )
end

## Runs a verified, approved, active extension inside `mo sandbox-run` after verifying its SHA-256 hash.
fn execute_extension(db: Db, files: Files, cmd: Command, id: Text, input_json: Text) : Result(
  Text,
  ExtError
)
  rec_opt = try get_extension(db, id)
  rec = try rec_opt.or_fail(ExtensionNotFound(id: id))
  if not rec.approved? or not rec.active?
    return Error(ExtensionInactive(id: id))
  end
  rel = try Confinement.resolve_under_workspace(rec.module_path).map_error(
    fn(ce) ExtensionPathErr(reason: Confinement.to_text(ce)) end
  )
  src = case files.read_text(rel)
    Ok(t): t
    Error(fe): return Error(ExtensionExecErr(reason: "cannot read extension #{rel}: #{fe.to_text}"))
  end
  actual_sha = Crypto.sha256(src.bytes).to_hex
  if actual_sha != rec.sha256
    return Error(HashDriftDetected(id: id, expected: rec.sha256, actual: actual_sha))
  end

  needs_rw? = rec.capabilities.any?(fn(c)
    low = c.trim.ascii_lowercase
    low == "files" or low == "command" or low == "sqlite"
  end)
  var run_args = ["sandbox-run", "--max-work", "200000", "--timeout", "15"]
  if not needs_rw?
    run_args = run_args.append("--read-only")
  end
  run_args = run_args.append(rel)
  trimmed_in = input_json.trim
  if not trimmed_in.empty? and trimmed_in != "{}"
    run_args = run_args.append(trimmed_in)
  end

  case Command.run(cmd, "mo", run_args, 20.seconds)
    Error(ce): Error(ExtensionExecErr(reason: ce.to_text))
    Ok(out):
      if Command.ok?(out)
        Ok(out.stdout.trim)
      else
        err_msg = out.stderr.trim
        out_msg = out.stdout.trim
        detail = if err_msg.empty?: out_msg else: err_msg
        Error(ExtensionExecErr(reason: "exit #{out.status}: #{detail}"))
      end
  end
end
