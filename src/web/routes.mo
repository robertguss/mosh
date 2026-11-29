## Arvo v1 Web & Mobile Companion Routes:
## Serves Inertia v2 pages (`Sessions/Index`, `Sessions/Show`, `Recon/Index`, `Worlds/Index`),
## CR/LF-safe `Arvo.Sse` live event feeds, FTS memory/blob search, `Arvo.Auth` allowlist guards,
## and `Modb.Ledger.verify_all`-checked `.mosh/state.modb` binary backups.
module Web.Routes
expose WebError(..),
to_text,
companion_config,
authorize_viewer,
sessions_index,
session_show,
recon_index,
worlds_index,
extensions_index,
session_sse_feed,
search_memories,
export_verified_backup
use Api
use Arvo.Auth
use Arvo.Inertia
use Arvo.Sse
use Extensions.Host
use Json
use Modb.Ledger
use Modb.Table
use Recon.Graph
use Recon.Memory
use Recon.Orient
use Runner.Delegate
use Store.Schema
use Store.Sessions

enum WebError
  WebUnauthorized(reason: Text)
  WebNotFound(reason: Text)
  WebStorageErr(reason: Text)
end

fn to_text(err: WebError) : Text
  case err
    WebUnauthorized(reason: r): "unauthorized: #{r}"
    WebNotFound(reason: r): "not found: #{r}"
    WebStorageErr(reason: r): "storage error: #{r}"
  end
end

fn companion_config(rf: ReadFiles) : Inertia.InertiaConfig
  manifest_path = "web/frontend/dist/manifest.json"
  if rf.exists?(manifest_path)
    case rf.read_bytes(manifest_path)
      Ok(raw):
        case Inertia.config_from_manifest("Mosh Companion", raw, "src/main.tsx", "")
          Ok(cfg): return cfg
          Error(_): Unit
        end
      Error(_): Unit
    end
  end
  Inertia.dev_config("Mosh Companion", "http://127.0.0.1:5173", "src/main.tsx", "")
end

## Checks `X-Mosh-User` email against `MOSH_WEB_USERS` allowlist via `Arvo.Auth.email_allowed?`
## (open to local loopback owner if `MOSH_WEB_USERS` is unset).
fn authorize_viewer(req: Api.Request, env: Env) : Result(Text, WebError)
  allow_raw = (env.get("MOSH_WEB_USERS") or "").trim
  viewer = (Api.header(req, "X-Mosh-User") or "owner@local").trim
  if allow_raw.empty?
    return Ok(Auth.normalize_email(viewer))
  end
  allowlist = allow_raw.split(",").map(fn(e) e.trim end)
  if Auth.email_allowed?(viewer, allowlist)
    Ok(Auth.normalize_email(viewer))
  else
    Error(WebUnauthorized(reason: "viewer '#{viewer}' is not in MOSH_WEB_USERS allowlist"))
  end
end

fn open_ro(rf: ReadFiles) : Result(Option(Ledger.Db), WebError)
  if not rf.exists?(Schema.state_file_path)
    return Ok(None)
  end
  case Schema.open_state_ro(rf, Schema.state_file_path)
    Ok(db): Ok(Some(db))
    Error(le): Error(WebStorageErr(reason: Ledger.to_text(le)))
  end
end

fn shared_props(viewer_email: Text) : Map(Text, Json)
  {"viewer": Json.String(viewer_email), "appName": Json.String("Mosh")}
end

fn sessions_index(req: Api.Request, rf: ReadFiles, env: Env) : Result(Api.Response, WebError)
  viewer = try authorize_viewer(req, env)
  cfg = companion_config(rf)
  var sess_json = []
  case try open_ro(rf)
    Some(db):
      case Sessions.list_sessions(db)
        Ok(xs):
          for s in xs
            sess_json = sess_json.append(s.to_json)
          end
        Error(se): return Error(WebStorageErr(reason: Sessions.to_text(se)))
      end
    None: Unit
  end
  Ok(
    Inertia.render(
      req,
      cfg,
      "Sessions/Index",
      {"sessions": Json.Array(sess_json)},
      shared_props(viewer)
    )
  )
end

fn session_show(req: Api.Request, id: Text, rf: ReadFiles, env: Env) : Result(
  Api.Response,
  WebError
)
  viewer = try authorize_viewer(req, env)
  cfg = companion_config(rf)
  db_opt = try open_ro(rf)
  db = try db_opt.or_fail(WebNotFound(reason: "store uninitialized"))
  sess_opt = try Sessions.get_session(db, id).map_error(
    fn(se) WebStorageErr(reason: Sessions.to_text(se)) end
  )
  sess = try sess_opt.or_fail(WebNotFound(reason: "session '#{id}' not found"))
  evs = try Sessions.list_turn_events(db, id).map_error(
    fn(se) WebStorageErr(reason: Sessions.to_text(se)) end
  )
  folios = try Sessions.list_folios(db, id).map_error(
    fn(se) WebStorageErr(reason: Sessions.to_text(se)) end
  )
  dels = case Delegate.list_delegations(db, id)
    Ok(ds): ds
    Error(_): []
  end
  Ok(
    Inertia.render(
      req,
      cfg,
      "Sessions/Show",
      {
        "session": sess.to_json,
        "events": Json.Array(evs.map(fn(e) e.to_json end)),
        "folios": Json.Array(folios.map(fn(f) f.to_json end)),
        "delegations": Json.Array(dels.map(fn(d) d.to_json end))
      },
      shared_props(viewer)
    )
  )
end

fn recon_index(req: Api.Request, rf: ReadFiles, env: Env) : Result(Api.Response, WebError)
  viewer = try authorize_viewer(req, env)
  cfg = companion_config(rf)
  var peek = "[PEEK ORIENTATION MAP]\nStore not initialized."
  var files_json = []
  var mem_json = []
  case try open_ro(rf)
    Some(db):
      peek = Orient.build_peek_map(db, [], 30)
      case Graph.list_files(db)
        Ok(fs): files_json = fs.map(fn(f) f.to_json end)
        Error(_): Unit
      end
      case Memory.list_memories(db)
        Ok(ms): mem_json = ms.map(fn(m) m.to_json end)
        Error(_): Unit
      end
    None: Unit
  end
  Ok(
    Inertia.render(
      req,
      cfg,
      "Recon/Index",
      {"peek": Json.String(peek), "files": Json.Array(files_json), "memories": Json.Array(mem_json)},
      shared_props(viewer)
    )
  )
end

fn worlds_index(req: Api.Request, rf: ReadFiles, env: Env) : Result(Api.Response, WebError)
  viewer = try authorize_viewer(req, env)
  cfg = companion_config(rf)
  var ws_json = []
  case try open_ro(rf)
    Some(db):
      case Table.scan(Ledger.store(db), Schema.world_workspaces_table(), None, None, 0)
        Ok(rows): ws_json = rows.map(fn(p) p.1.to_json end)
        Error(te): return Error(WebStorageErr(reason: te.to_text))
      end
    None: Unit
  end
  Ok(
    Inertia.render(req, cfg, "Worlds/Index", {"worlds": Json.Array(ws_json)}, shared_props(viewer))
  )
end

fn extensions_index(req: Api.Request, rf: ReadFiles, env: Env) : Result(Api.Response, WebError)
  viewer = try authorize_viewer(req, env)
  cfg = companion_config(rf)
  var exts_json = []
  case try open_ro(rf)
    Some(db):
      case Host.list_all_extensions(db)
        Ok(xs): exts_json = xs.map(fn(x) x.to_json end)
        Error(_): Unit
      end
    None: Unit
  end
  Ok(
    Inertia.render(
      req,
      cfg,
      "Extensions/Index",
      {"extensions": Json.Array(exts_json)},
      shared_props(viewer)
    )
  )
end

## Streams session events over sanitized WHATWG SSE (`Arvo.Sse`) honoring `Last-Event-ID`.
fn session_sse_feed(req: Api.Request, id: Text, rf: ReadFiles, env: Env) : Result(
  Api.Response,
  WebError
)
  _viewer = try authorize_viewer(req, env)
  last_seq = case Sse.last_event_id(req)
    Some(s): s.to_int or 0
    None: 0
  end
  var frames = []
  case try open_ro(rf)
    Some(db):
      evs = try Sessions.list_turn_events(db, id).map_error(
        fn(se) WebStorageErr(reason: Sessions.to_text(se)) end
      )
      for ev in evs
        if ev.seq > last_seq
          frames = frames.append(Sse.json_event(Some(ev.seq.to_text), "mosh.turn", ev.to_json))
        end
      end
    None: Unit
  end
  Ok(Sse.response(frames))
end

## Searches Verified Memories over FTS (`GET /app/search?q=...`).
fn search_memories(req: Api.Request, rf: ReadFiles, env: Env) : Result(Api.Response, WebError)
  _viewer = try authorize_viewer(req, env)
  q = Api.query_param(req, "q") or ""
  var results = []
  case try open_ro(rf)
    Some(db):
      case Memory.surface_relevant_memories(db, [], q, 50)
        Ok(ms): results = ms.map(fn(m) m.to_json end)
        Error(me): return Error(WebStorageErr(reason: Memory.to_text(me)))
      end
    None: Unit
  end
  Ok(Api.json_response(200, Json.Object({"query": Json.String(q), "results": Json.Array(results)})))
end

## Verifies `Modb.Ledger` hash chain before streaming raw `.mosh/state.modb` snapshot bytes (`Arvo.Modb.Backup` flow).
fn export_verified_backup(req: Api.Request, rf: ReadFiles, env: Env) : Result(
  Api.Response,
  WebError
)
  _viewer = try authorize_viewer(req, env)
  db_opt = try open_ro(rf)
  db = try db_opt.or_fail(WebNotFound(reason: "no state database exists"))
  case Ledger.verify_all(db)
    Error(le): return Error(
      WebStorageErr(reason: "backup refused; ledger verification failed: #{Ledger.to_text(le)}")
    )
    Ok(_v): Unit
  end
  raw = case rf.read_bytes(Schema.state_file_path)
    Ok(b): b
    Error(fe): return Error(WebStorageErr(reason: fe.to_text))
  end
  Ok(
    Api.response(
      200,
      [
        ("Content-Type", "application/octet-stream"),
        ("Content-Disposition", "attachment; filename=\"state.modb\""),
        ("X-Mosh-Audit-Verified", "true")
      ],
      raw
    )
  )
end
