## Mo-RLM (Recursive Language Model) Engine:
## 1. Deterministic `run_ctx_query_script`: offloads code/data exploration to an isolated
##    `mo sandbox-run --read-only --max-work --timeout --json` child process (zero LLM bloat).
## 2. Cache-Warmed, Budget-Capped, Taint-Propagating `sub_lm_query`: dispatches sub-queries
##    to `config.sub_model` AFTER checking `rlm_sub_budget_usd` and forking taint monotonically.
module Rlm.Engine
expose RlmError(..), to_text, run_ctx_query_script, sub_lm_query
use Command
use Json
use Modb.Ledger{Db, LedgerError, WriteMeta}
use Modb.Table{TableError}
use Providers.Client
use Security.Capseal
use Security.Confinement
use Store.Schema
use Store.Taint
use Types{RlmSubQueryRec, Role, SessionConfig, TurnMessage}

enum RlmError
  RlmLedgerErr(LedgerError)
  RlmTableErr(TableError)
  RlmSecurityErr(Text)
  RlmBudgetExceeded(spent_usd: Decimal, limit_usd: Decimal)
  RlmProviderErr(Client.ProviderError)
  RlmSandboxErr(Text)
end

fn to_text(err: RlmError) : Text
  case err
    RlmLedgerErr(e): e.to_text
    RlmTableErr(e): e.to_text
    RlmSecurityErr(r): "RLM security error: #{r}"
    RlmBudgetExceeded(spent_usd: s, limit_usd: l): "RLM sub-model budget exceeded (#{s.to_text} >= #{l
      .to_text} USD)"
    RlmProviderErr(pe): Client.to_text(pe)
    RlmSandboxErr(r): "RLM sandbox execution error: #{r}"
  end
end

## Writes a temporary read-only analysis script and executes it via Wave 0's `mo sandbox-run --read-only`.
fn run_ctx_query_script(
  files: Files,
  cmd: Command,
  script_rel_path: Text,
  script_source: Text,
  max_work: Int,
  timeout_secs: Int
) : Result(Text, RlmError)
  rel = try Confinement.resolve_under_workspace(script_rel_path).map_error(
    fn(ce) RlmSecurityErr(Confinement.to_text(ce)) end
  )
  case files.write_text(rel, script_source)
    Error(fe): return Error(RlmSandboxErr("failed writing script #{rel}: #{fe.to_text}"))
    Ok(_): Unit
  end
  args = [
    "sandbox-run",
    "--read-only",
    "--max-work",
    max_work.to_text,
    "--timeout",
    timeout_secs.to_text,
    "--json",
    rel
  ]
  case Command.run(cmd, "mo", args, (timeout_secs + 5).seconds)
    Error(ce): Error(RlmSandboxErr(ce.to_text))
    Ok(out):
      if Command.ok?(out)
        Ok(out.stdout)
      else
        Error(RlmSandboxErr("sandbox-run exited #{out.status}: #{out.stderr}"))
      end
  end
end

## Executes a cache-warmed `sub_model` query while enforcing `rlm_sub_budget_usd` and
## monotonically inheriting parent session taint (`Store.Taint.fork_session`).
fn sub_lm_query(
  db0: Db,
  cfg: SessionConfig,
  parent_session_id: Text,
  query_id: Text,
  spent_rlm_usd: Decimal,
  net: Network,
  vault: Capseal.Vault,
  prompt: Text,
  context_slice: Text,
  now: Time
) : Result((Db, RlmSubQueryRec), RlmError)
  if spent_rlm_usd >= cfg.rlm_sub_budget_usd
    return Error(RlmBudgetExceeded(spent_usd: spent_rlm_usd, limit_usd: cfg.rlm_sub_budget_usd))
  end

  (db1, _p_sess) = try Taint.ensure_session(db0, parent_session_id, now).map_error(
    fn(te) RlmSecurityErr(te.to_text) end
  )
  child_sid = "#{parent_session_id}:rlm:#{query_id}"
  (db2, child_sess) = try Taint.fork_session(db1, parent_session_id, child_sid, now).map_error(
    fn(te) RlmSecurityErr(te.to_text) end
  )

  # Keep identical system prompt so `sub_model` benefits from cached repeated system prompts
  sys_p = "You are a concise Mosh RLM sub-analyzer. Answer strictly from the provided context slice."
  user_msg = TurnMessage(
    role: User,
    text: "Query: #{prompt}\n\n--- Context ---\n#{context_slice}",
    tool_calls: [],
    tool_result: None,
    tainted?: Taint.session_tainted?(child_sess),
    cache_control: None
  )

  sub_spec = Client.choose_model(cfg, true)
  reply = try Client.complete_turn(net, vault, sub_spec, sys_p, [user_msg], []).map_error(
    fn(pe) RlmProviderErr(pe) end
  )

  rec = RlmSubQueryRec(
    id: query_id,
    parent_session_id: parent_session_id,
    child_session_id: child_sid,
    prompt: prompt,
    answer: reply.text,
    cost_usd: reply.cost.total_usd,
    tainted?: Taint.session_tainted?(child_sess),
    created_at: now
  )
  meta = WriteMeta(
    principal: "mosh:rlm",
    action: "rlm_sub_query",
    reason: "sub-query #{query_id} child=#{child_sid}",
    at: now
  )
  Ledger.transact(
    db2,
    meta,
    "rlm sub query '#{query_id}'",
    Json.Object({
      "query_id": Json.String(query_id),
      "tainted": Json.Boolean(rec.tainted?),
      "cost_usd": Json.String(rec.cost_usd.to_text)
    }),
    fn(e) RlmLedgerErr(e) end,
    fn(tx)
      t1 = try Table.put(tx, Schema.rlm_queries_table(), query_id, rec).map_error(
        fn(te) RlmTableErr(te) end
      )
      Ok((t1, rec))
    end
  )
end
