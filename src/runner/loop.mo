## Effect-Sandwich Agent Execution Loop:
## 1. Claims prioritized `Steer` / `Queue` messages from durable `Runner.Inbox`.
## 2. Verifies KV `CachePhysics` stability and exact USD session budget before every LLM call.
## 3. deterministically folds old `TurnEvent` spans via 0-LLM `Context.Folio` (preserving taint).
## 4. Executes provider streaming turn -> dispatches surgical tools -> persists events atomically.
module Runner.Loop
expose LoopState(..), init_state, rehydrate_state, maybe_fold_folio, run_step, run_until_paused
use Command
use Context.CachePhysics{CacheGateVerdict, PrefixAnchor}
use Context.Folio
use Modb.Ledger{Db}
use Providers.Client
use Providers.Pricing
use Runner.Inbox
use Runner.Tools{ToolDispatchOutcome}
use Security.Capseal
use Store.Sessions
use Store.Taint
use Types{
  AgentStepOutcome,
  InboxKind,
  Role,
  SessionConfig,
  SessionStatus,
  TokenUsage,
  TurnEvent,
  TurnMessage,
  add_usage,
  empty_usage
}

struct LoopState
  session_id: Text
  config: SessionConfig
  system_prompt: Text
  anchor: PrefixAnchor
  messages: List(TurnMessage)
  seen_governance: List(Text)
  next_seq: Int
  total_usage: TokenUsage
  spent_usd: Decimal
  folded_up_to_seq: Int
end

fn init_state(
  session_id: Text,
  config: SessionConfig,
  system_prompt: Text,
  initial_messages: List(TurnMessage)
) : LoopState
  schemas_txt = Tools.tool_schemas_canonical_text()
  LoopState(
    session_id: session_id,
    config: config,
    system_prompt: system_prompt,
    anchor: CachePhysics.anchor_prefix(system_prompt, schemas_txt),
    messages: initial_messages,
    seen_governance: [],
    next_seq: 1,
    total_usage: empty_usage(),
    spent_usd: 0.to_decimal,
    folded_up_to_seq: 0
  )
end

## Rehydrates `LoopState` from durable MoDB session metadata, `mosh_messages`, `mosh_turns`, and folios.
fn rehydrate_state(db: Db, session_id: Text, system_prompt: Text) : Result(LoopState, Text)
  sess = case Sessions.get_session(db, session_id)
    Error(se): return Error(Sessions.to_text(se))
    Ok(None): return Error("session '#{session_id}' not found")
    Ok(Some(s)): s
  end
  msg_recs = case Sessions.list_messages(db, session_id)
    Error(se): return Error(Sessions.to_text(se))
    Ok(recs): recs
  end
  events = case Sessions.list_turn_events(db, session_id)
    Error(se): return Error(Sessions.to_text(se))
    Ok(evs): evs
  end
  folios = case Sessions.list_folios(db, session_id)
    Error(se): return Error(Sessions.to_text(se))
    Ok(fs): fs
  end

  var max_ev_seq = 0
  for ev in events
    if ev.seq > max_ev_seq
      max_ev_seq = ev.seq
    end
  end
  var max_folio_seq = 0
  for f in folios
    if f.span_end_seq > max_folio_seq
      max_folio_seq = f.span_end_seq
    end
  end

  schemas_txt = Tools.tool_schemas_canonical_text()
  total_usage = TokenUsage(
    input_tokens: sess.total_input_tokens,
    output_tokens: sess.total_output_tokens,
    cache_read_tokens: sess.total_cache_read_tokens,
    cache_write_tokens: sess.total_cache_write_tokens
  )
  Ok(
    LoopState(
      session_id: session_id,
      config: sess.config,
      system_prompt: system_prompt,
      anchor: CachePhysics.anchor_prefix(system_prompt, schemas_txt),
      messages: msg_recs.map(fn(r) r.msg end),
      seen_governance: [],
      next_seq: max_ev_seq + 1,
      total_usage: total_usage,
      spent_usd: sess.total_cost_usd,
      folded_up_to_seq: max_folio_seq
    )
  )
end

fn append_all_msgs(a: List(TurnMessage), b: List(TurnMessage)) : List(TurnMessage)
  var out = a
  for m in b
    out = out.append(m)
  end
  out
end

## Deterministically folds unfolded spans >= `fold_window` with ZERO LLM calls.
fn maybe_fold_folio(db0: Db, st: LoopState, fold_window: Int, now: Time) : (Db, LoopState)
  case Sessions.list_turn_events(db0, st.session_id)
    Error(_): (db0, st)
    Ok(events):
      var unfolded = []
      var max_seq = st.folded_up_to_seq
      for ev in events
        if ev.seq > st.folded_up_to_seq
          unfolded = unfolded.append(ev)
          if ev.seq > max_seq
            max_seq = ev.seq
          end
        end
      end
      if unfolded.size < fold_window
        return (db0, st)
      end
      entry = Folio.fold_span(st.session_id, unfolded, now)
      case Sessions.save_folio(db0, entry)
        Error(_): (db0, st)
        Ok(db1):
          folio_msg = TurnMessage(
            role: User,
            text: entry.rendered_summary,
            tool_calls: [],
            tool_result: None,
            tainted?: entry.preserved_untrusted_warning?,
            cache_control: None
          )
          var next_st = st
          next_st.folded_up_to_seq = max_seq
          next_st.messages = append_all_msgs([folio_msg], st.messages.drop(2))
          (db1, next_st)
      end
  end
end

fn chars_in_messages(msgs: List(TurnMessage)) : Int
  var n = 0
  for m in msgs
    n += m.text.byte_count
    case m.tool_result
      Some(tr): n += tr.output.byte_count
      None: Unit
    end
  end
  n
end

fn record_loop_event(
  db: Db,
  st0: LoopState,
  kind: Text,
  summary: Text,
  tokens: TokenUsage,
  cost_usd: Decimal,
  tainted?: Bool,
  now: Time
) : (Db, LoopState)
  ev = TurnEvent(
    session_id: st0.session_id,
    seq: st0.next_seq,
    kind: kind,
    summary: summary,
    payload_json: "{}",
    tokens: tokens,
    cost_usd: cost_usd,
    tainted?: tainted?,
    created_at: now
  )
  var st = st0
  case Sessions.record_turn_event(db, ev)
    Ok(d1):
      st.next_seq += 1
      (d1, st)
    Error(_): (db, st)
  end
end

## Executes a single bounded agent turn step and returns `(next_db, next_state, AgentStepOutcome)`.
fn run_step(
  db0: Db,
  st0: LoopState,
  net: Network,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  sub_task?: Bool,
  now: Time
) : (Db, LoopState, AgentStepOutcome)
  var db = case Taint.ensure_session(db0, st0.session_id, now)
    Ok(pair): pair.0
    Error(te): return (db0, st0, BlockedSecurity(reason: te.to_text))
  end

  var st = st0
  var step_msgs = []
  var claimed_id = None
  case Inbox.claim_next_prioritized(db, st.session_id, now)
    Ok(pair):
      db = pair.0
      case pair.1
        Some(item):
          claimed_id = Some(item.id)
          prefix = case item.kind
            Steer: "[STEER from #{item.sender}] "
            Queue: ""
          end
          user_msg = TurnMessage(
            role: User,
            text: "#{prefix}#{item.body}",
            tool_calls: [],
            tool_result: None,
            tainted?: false,
            cache_control: None
          )
          st.messages = st.messages.append(user_msg)
          step_msgs = step_msgs.append(user_msg)
        None: Unit
      end
    Error(_): Unit
  end

  (db1, st1) = maybe_fold_folio(db, st, 12, now)
  db = db1
  st = st1

  spec = Client.choose_model(st.config, sub_task?)
  rate = Pricing.catalog_price(spec.provider, spec.model_id)
  verdict = CachePhysics.evaluate_turn_budget(
    st.spent_usd,
    st.config.max_cost_usd,
    st.anchor,
    st.system_prompt,
    Tools.tool_schemas_canonical_text(),
    chars_in_messages(st.messages),
    rate
  )
  case verdict
    BudgetRefused(spent_usd: s, limit_usd: l):
      (db_b, st_b) = record_loop_event(
        db,
        st,
        "error",
        "budget stopped ($#{s} >= $#{l})",
        empty_usage(),
        0.to_decimal,
        false,
        now
      )
      return (db_b, st_b, StoppedBudget(spent_usd: s, limit_usd: l))
    CacheHitExpected(estimated_cost_usd: _, estimated_savings_usd: _): Unit
    CacheMissWarning(reason: _, estimated_miss_cost_usd: _): Unit
  end

  schemas = Tools.tool_schemas_json()
  case Client.complete_turn(net, vault, spec, st.system_prompt, st.messages, schemas)
    Error(pe):
      err_txt = Client.to_text(pe)
      case claimed_id
        Some(cid):
          case Inbox.mark_failed(db, cid, err_txt, now)
            Ok(d_fail): db = d_fail
            Error(_): Unit
          end
        None: Unit
      end
      (db_e, st_e) = record_loop_event(
        db,
        st,
        "error",
        err_txt,
        empty_usage(),
        0.to_decimal,
        false,
        now
      )
      return (db_e, st_e, FailedStep(reason: err_txt))
    Ok(reply):
      st.total_usage = add_usage(st.total_usage, reply.usage)
      st.spent_usd += reply.cost.total_usd

      assistant_msg = TurnMessage(
        role: Assistant,
        text: reply.text,
        tool_calls: reply.tool_calls,
        tool_result: None,
        tainted?: false,
        cache_control: None
      )
      st.messages = st.messages.append(assistant_msg)
      step_msgs = step_msgs.append(assistant_msg)

      case claimed_id
        Some(cid):
          case Inbox.mark_delivered(db, cid, now)
            Ok(d_ok): db = d_ok
            Error(_): Unit
          end
        None: Unit
      end

      if reply.tool_calls.empty?
        case Sessions.append_messages(db, st.session_id, step_msgs, now)
          Ok(d_m): db = d_m
          Error(_): Unit
        end
        (db_r, st_r) = record_loop_event(
          db,
          st,
          "assistant_reply",
          reply.text,
          reply.usage,
          reply.cost.total_usd,
          false,
          now
        )
        db = db_r
        st = st_r
        case Sessions.update_session_usage(
          db,
          st.session_id,
          reply.usage,
          reply.cost,
          Completed,
          true,
          now
        )
          Ok(pair_u): db = pair_u.0
          Error(_): Unit
        end
        return (db, st, Finished(reply: reply.text, usage: reply.usage, cost: reply.cost))
      end

      var discovered_all = []
      var tool_results = []
      for tc in reply.tool_calls
        outcome = Tools.execute_tool_call(
          db,
          st.session_id,
          st.next_seq,
          tc,
          files,
          cmd,
          vault,
          st.seen_governance,
          now
        )
        case outcome
          ToolCompleted(
            db: d_after,
            result: tr,
            tainted?: tainted_hit,
            discovered_files: disc,
            next_seq: nseq
          ):
            db = d_after
            st.next_seq = nseq
            if tainted_hit
              case Taint.record_untrusted(db, st.session_id, tc.name, now)
                Ok(tpair): db = tpair.0
                Error(_): Unit
              end
            end
            for df in disc
              if not st.seen_governance.contains?(df)
                st.seen_governance = st.seen_governance.append(df)
                discovered_all = discovered_all.append(df)
              end
            end
            tool_results = tool_results.append(
              TurnMessage(
                role: Tool,
                text: tr.output,
                tool_calls: [],
                tool_result: Some(tr),
                tainted?: tr.tainted?,
                cache_control: None
              )
            )
        end
      end

      st.messages = append_all_msgs(st.messages, tool_results)
      to_save = append_all_msgs(step_msgs, tool_results)
      case Sessions.append_messages(db, st.session_id, to_save, now)
        Ok(d_m): db = d_m
        Error(_): Unit
      end
      case Sessions.update_session_usage(
        db,
        st.session_id,
        reply.usage,
        reply.cost,
        Running,
        true,
        now
      )
        Ok(pair_u): db = pair_u.0
        Error(_): Unit
      end

      if not discovered_all.empty?
        return (db, st, PausedDiscovery(new_files: discovered_all))
      end
      (db, st, Continued(tool_count: reply.tool_calls.size, usage: reply.usage, cost: reply.cost))
  end
end

## Executes consecutive bounded turn steps (`Continued`) up to `max_steps` until
## `Finished`, `StoppedBudget`, `BlockedSecurity`, `PausedDiscovery`, or `FailedStep`.
fn run_until_paused(
  db0: Db,
  st0: LoopState,
  net: Network,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  max_steps: Int,
  now: Time
) : (Db, LoopState, AgentStepOutcome)
  var db = db0
  var st = st0
  var step = 0
  var last_outcome = FailedStep(reason: "max_steps <= 0")
  while step < max_steps
    (d1, s1, out) = run_step(db, st, net, files, cmd, vault, false, now)
    db = d1
    st = s1
    last_outcome = out
    step += 1
    case out
      Continued(tool_count: _, usage: _, cost: _): Unit
      Finished(reply: _, usage: _, cost: _): return (db, st, out)
      StoppedBudget(spent_usd: _, limit_usd: _): return (db, st, out)
      BlockedSecurity(reason: _): return (db, st, out)
      PausedDiscovery(new_files: _): return (db, st, out)
      FailedStep(reason: _): return (db, st, out)
    end
  end
  (db, st, last_outcome)
end
