## Supervised Background Inbox Worker for `mo serve`:
## Claims pending `Steer`/`Queue` items per session and executes agent turns cleanly with
## CapSeal environment loading (`CapSeal.from_pairs`) and bounded per-tick recovery.
module Daemon.Worker
expose process_session_once, drain_tick
use Command
use Daemon.Server
use Json
use Modb.Ledger{Db}
use Runner.Inbox
use Runner.Loop
use Security.Capseal
use Store.Schema
use Store.Sessions
use Types{AgentStepOutcome}

fn build_vault_from_env(env: Env) : Capseal.Vault
  var specs = []
  case env.get("ANTHROPIC_API_KEY")
    Some(v) if not v.trim.empty?: specs = specs.append((
      "ANTHROPIC_API_KEY",
      "ANTHROPIC_API_KEY",
      "api.anthropic.com",
      v.trim
    ))
    Some(_) | None: Unit
  end
  case env.get("GEMINI_API_KEY")
    Some(v) if not v.trim.empty?: specs = specs.append((
      "GEMINI_API_KEY",
      "GEMINI_API_KEY",
      "generativelanguage.googleapis.com",
      v.trim
    ))
    Some(_) | None: Unit
  end
  case env.get("OPENAI_API_KEY")
    Some(v) if not v.trim.empty?: specs = specs.append((
      "OPENAI_API_KEY",
      "OPENAI_API_KEY",
      "api.openai.com",
      v.trim
    ))
    Some(_) | None: Unit
  end
  Capseal.from_pairs(specs)
end

## Executes up to `max_steps` for `session_id` if pending inbox work exists.
fn process_session_once(
  db0: Db,
  session_id: Text,
  net: Network,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  now: Time
) : (Db, Option(AgentStepOutcome))
  pending = case Inbox.list_pending(db0, session_id)
    Ok(items): items
    Error(_): []
  end
  if pending.empty?
    return (db0, None)
  end
  sess_opt = case Sessions.get_session(db0, session_id)
    Ok(s): s
    Error(_): None
  end
  case sess_opt
    None: (db0, None)
    Some(sess):
      st = Loop.init_state(
        session_id,
        sess.config,
        "You are Mosh, a surgical, deterministic-first software engineer.",
        []
      )
      (db1, _st1, outcome) = Loop.run_step(db0, st, net, files, cmd, vault, false, now)
      (db1, Some(outcome))
  end
end

## Periodic `mo serve` job handler draining pending inbox prompts across active sessions.
fn drain_tick(_payload: Json, files: Files, net: Network, cmd: Command, env: Env, clock: Clock) : Result(
  Unit,
  Server.DaemonError
)
  if not files.exists?(Schema.state_file_path)
    return Ok(Unit)
  end
  now = clock.now
  var db = try Schema.open_state(files, Schema.state_file_path, now).map_error(
    fn(e) Server.ApiStorageFailed(reason: e.to_text) end
  )
  sessions = try Sessions.list_sessions(db).map_error(
    fn(e) Server.ApiStorageFailed(reason: Sessions.to_text(e)) end
  )
  vault = build_vault_from_env(env)
  for s in sessions
    (next_db, _out_opt) = process_session_once(db, s.id, net, files, cmd, vault, now)
    db = next_db
  end
  Ok(Unit)
end
