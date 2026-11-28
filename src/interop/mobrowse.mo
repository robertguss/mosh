## Confined `mobrowse` Verification Bridge:
## Executes bounded DOM/console snapshot checks via `Command` (failing cleanly if `mobrowse`
## is unavailable on host) and ALWAYS marks inspected web output as `UntrustedExternal` via
## `Store.Taint.record_untrusted` so scraped pages can never escalate to exfiltration sinks.
module Interop.Mobrowse
expose BrowseError(..), BrowseSnapshot(..), to_text, capture_snapshot
use Command
use Json
use Modb.Ledger{Db}
use Store.Taint

enum BrowseError
  MobrowseUnavailable(reason: Text)
  BrowseFailed(reason: Text)
  TaintRecordingFailed(reason: Text)
end

fn to_text(err: BrowseError) : Text
  case err
    MobrowseUnavailable(reason: r): "mobrowse unavailable: #{r}"
    BrowseFailed(reason: r): "mobrowse snapshot failed: #{r}"
    TaintRecordingFailed(reason: r): "taint enforcement failed: #{r}"
  end
end

struct BrowseSnapshot
  url: Text
  title: Text
  dom_excerpt: Text
  console_errors: List(Text)
  tainted?: Bool
end

fn extract_str_list(obj: Json, key: Text) : List(Text)
  var out = []
  case obj.list_at(key)
    Some(items):
      for it in items
        case it
          Json.String(s): out = out.append(s)
          Json.Null | Json.Boolean(_) | Json.Number(_) | Json.Array(_) | Json.Object(_): Unit
        end
      end
    None: Unit
  end
  out
end

## Captures a DOM/console snapshot from `url` and monotonically taints `session_id` via `Modb.Taint`.
fn capture_snapshot(db0: Db, cmd: Command, session_id: Text, url: Text, now: Time) : Result(
  (Db, BrowseSnapshot),
  BrowseError
)
  clean_url = url.trim
  if not clean_url.starts_with?("http://") and not clean_url.starts_with?("https://")
    return Error(BrowseFailed(reason: "URL must start with http:// or https://"))
  end

  out = case Command.run(cmd, "mobrowse", ["snapshot", "--json", clean_url], 20.seconds)
    Error(Command.NotPermitted(program: p)): return Error(
      MobrowseUnavailable(reason: "program '#{p}' not permitted")
    )
    Error(Command.SpawnFailed(reason: r)): return Error(MobrowseUnavailable(reason: r))
    Error(ce): return Error(BrowseFailed(reason: ce.to_text))
    Ok(o): o
  end

  if not Command.ok?(out)
    return Error(BrowseFailed(reason: "exit #{out.status}: #{out.stderr}"))
  end

  doc = case Json.parse(out.stdout)
    Ok(j): j
    Error(_): Json.Object({"text": Json.String(out.stdout)})
  end
  title = doc.text_at("title") or clean_url
  excerpt = doc.text_at("text") or (doc.text_at("dom") or out.stdout)
  cerrs = extract_str_list(doc, "console_errors")

  (db1, _tsess) = try Taint.ensure_session(db0, session_id, now).map_error(
    fn(te) TaintRecordingFailed(reason: te.to_text) end
  )
  (db2, tsess2) = try Taint.record_untrusted(db1, session_id, "mobrowse:#{clean_url}", now)
    .map_error(fn(te) TaintRecordingFailed(reason: te.to_text) end)

  Ok((
    db2,
    BrowseSnapshot(
      url: clean_url,
      title: title,
      dom_excerpt: excerpt,
      console_errors: cerrs,
      tainted?: Taint.session_tainted?(tsess2)
    )
  ))
end
