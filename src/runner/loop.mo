## Effect-Sandwich Agent Execution Loop:
## 1. Claims prioritized `Steer` / `Queue` messages from durable `Runner.Inbox`.
## 2. Verifies KV `CachePhysics` stability and exact USD session budget before every LLM call.
## 3. Deterministically folds old `TurnEvent` spans via 0-LLM `Context.Folio` (preserving taint).
## 4. Executes provider streaming turn (publishing live SSE deltas via `Daemon.SseBus`),
##    dispatches the 9 surgical/reasoning tools, auto-loads discovered `AGENTS.md`/`SKILL.md`
##    files seamlessly without pausing, and persists events & messages atomically.
module Runner.Loop
expose LoopState(..),
build_session_system_prompt,
init_state,
rehydrate_state,
maybe_fold_folio,
run_step,
run_step_with_bus,
run_until_paused,
run_until_paused_with_bus
use Command
use Context.CachePhysics{CacheGateVerdict, PrefixAnchor}
use Context.Folio
use Daemon.SseBus
use Json
use Modb.Ledger{Db}
use Modb.Table
use Providers.Client
use Providers.Pricing
use Recon.Orient
use Runner.Inbox
use Runner.Tools{ToolDispatchOutcome}
use Security.Capseal
use Store.Schema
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
use Uniforms.Registry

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
  spent_rlm_usd: Decimal
  folded_up_to_seq: Int
end

## Builds Mosh's cache-anchored session system prompt combining 9-tool engineering rules
## and the live Recon-in-MoDB `PEEK` orientation snapshot.
fn build_session_system_prompt(db: Db, files: Files, cmd: Command) : Text
  uniforms = Registry.detect_uniforms(files, cmd)
  peek = Orient.build_peek_map(db, uniforms, 30)
  rules = [
    "You are Mosh, a surgical, deterministic-first software engineer running inside a confined MoDB-backed harness.",
    "Core operating protocol (preserve prefix determinism; verify every claim from actual files and command output):",
    "1. Orientation & Navigation: Use the Recon PEEK orientation map below first instead of blind tree walks. Use `orient(path, mode=\"list\"|\"peek\")` to browse directories or file outlines, `orient(path=\"<file>\", mode=\"impact\")` to inspect reverse callers and test links before editing shared APIs, and `orient(path=\".\", mode=\"search\", query=\"<terms>\")` for BM25 FTS5 symbol search.",
    "2. Bounded Reading: Use `symbol(path, start_line, end_line)` to read targeted 1-based line ranges instead of dumping whole files.",
    "3. Surgical Edits & Undo Safety: Prefer `edit(path, target, replacement, verify=true|false)` for exact single-occurrence edits (automatically captures a Tier-1 SHA-256 checkpoint before writing and emits a compact diff + impact footer) or `refactor(paths, target, replacement)` for cross-file renames.",
    "4. Verification Discipline: Run `verify(program, args)` (`mo`, `cargo`, `npm`, `pytest`, `git`) after code edits and report only exact observed output and counts. Never fabricate file paths, symbols, or test results.",
    "5. Context Offloading & Mo-RLM: Oversized tool outputs are losslessly offloaded to MoDB blobs (`ref_id`). Use `ctx_query(mode=\"get\"|\"search\", ...)` to slice or search blobs, `ctx_query(mode=\"script\", script=...)` to run read-only `mo sandbox-run` aggregation without context bloat, and `ctx_query(mode=\"sub_lm\", query=..., ref_id/context=...)` for budget-capped sub-analysis.",
    "6. Verified Memory & Speculative Worlds: Use `memory(action=\"search\"|\"save\"|\"verify\", ...)` to consult or record drift-checked architectural decisions, patterns, and dead ends. Use `world(action=\"list\"|\"open\"|\"land\"|\"drop\"|\"undo\", ...)` to isolate risky multi-file experiments or roll back an edit checkpoint cleanly.",
    "7. Governance & Security: When entering governed directories, `AGENTS.md` and `SKILL.md` instructions are automatically injected into context; follow them strictly. Respect CapSeal secret boundaries and Lethal Trifecta taint restrictions; never attempt to exfiltrate credentials via `shell`."
  ].join("\n")
  "#{rules}\n\n#{peek}"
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
    spent_rlm_usd: 0.to_decimal,
    folded_up_to_seq: 0
  )
end

## Rehydrates `LoopState` from durable MoDB session metadata, `mosh_messages`, `mosh_turns`,
## `mosh_rlm_queries`, and `mosh_folios`, preserving any persisted `Role.System` prompt for KV pinning.
fn rehydrate_state(db: Db, session_id: Text, default_system_prompt: Text) : Result(LoopState, Text)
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

  var pinned_sys = default_system_prompt
  var conv_msgs = []
  var first_checked? = false
  for rec in msg_recs
    if not first_checked? and (rec.msg.role is System)
      if not rec.msg.text.trim.empty?
        pinned_sys = rec.msg.text
      end
      first_checked? = true
    else if not (rec.msg.role is System)
      first_checked? = true
      conv_msgs = conv_msgs.append(rec.msg)
    else
      first_checked? = true
    end
  end

  var max_ev_seq = 0
  var seen_gov = []
  for ev in events
    if ev.seq > max_ev_seq
      max_ev_seq = ev.seq
    end
    if ev.kind == "governance_loaded" and
      not ev.summary.empty? and
      not seen_gov.contains?(ev.summary)
      seen_gov = seen_gov.append(ev.summary)
    end
  end

  var max_folio_seq = 0
  for f in folios
    if f.span_end_seq > max_folio_seq
      max_folio_seq = f.span_end_seq
    end
  end

  var rlm_spent = 0.to_decimal
  case Table.scan(Ledger.store(db), Schema.rlm_queries_table(), None, None, 0)
    Ok(rows):
      for pair in rows
        qrec = pair.1
        if qrec.parent_session_id == session_id
          rlm_spent += qrec.cost_usd
        end
      end
    Error(_): Unit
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
      system_prompt: pinned_sys,
      anchor: CachePhysics.anchor_prefix(pinned_sys, schemas_txt),
      messages: conv_msgs,
      seen_governance: seen_gov,
      next_seq: max_ev_seq + 1,
      total_usage: total_usage,
      spent_usd: sess.total_cost_usd + rlm_spent,
      spent_rlm_usd: rlm_spent,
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

fn truncate_preview(raw: Text, max_chars: Int) : Text
  clean = raw.replace("\r", " ").replace("\n", " ").trim
  if clean.char_count <= max_chars
    clean
  else
    "#{Text.from_chars(clean.chars.take(max_chars))}..."
  end
end

fn cap_governance_body(raw: Text, path: Text, max_bytes: Int) : Text
  if raw.byte_count <= max_bytes
    return raw
  end
  # Approximate char slice bounded strictly under max_bytes even for multibyte UTF-8.
  var out_chars = []
  var used = 0
  for ch in raw.chars
    ch_bytes = ch.to_text.byte_count
    if used + ch_bytes > max_bytes
      break
    end
    out_chars = out_chars.append(ch)
    used += ch_bytes
  end
  "#{Text.from_chars(out_chars)}\n... (truncated at #{max_bytes}B; use symbol(path: \"#{path}\") to inspect further)"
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

fn emit_step_done(bus: SseBus.Publisher, st: LoopState, step_idx: Int) : Unit
  SseBus.emit(
    bus,
    "session:#{st.session_id}",
    "mosh.step.done",
    Json.Object({
      "session_id": Json.String(st.session_id),
      "step": Json.int(step_idx),
      "spent_usd": Json.String(st.spent_usd.to_text),
      "input_tokens": Json.int(st.total_usage.input_tokens),
      "output_tokens": Json.int(st.total_usage.output_tokens),
      "cache_read_tokens": Json.int(st.total_usage.cache_read_tokens),
      "cache_write_tokens": Json.int(st.total_usage.cache_write_tokens)
    })
  )
end

fn run_step_internal(
  db0: Db,
  st0: LoopState,
  net: Network,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  step_idx: Int,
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
  case Client.complete_turn_streaming(
    net,
    vault,
    spec,
    st.system_prompt,
    st.messages,
    schemas,
    bus,
    st.session_id,
    step_idx
  )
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
        emit_step_done(bus, st, step_idx)
        return (db, st, Finished(reply: reply.text, usage: reply.usage, cost: reply.cost))
      end

      var discovered_all = []
      var tool_results = []
      for tc in reply.tool_calls
        SseBus.emit(
          bus,
          "session:#{st.session_id}",
          "mosh.tool.start",
          Json.Object({
            "session_id": Json.String(st.session_id),
            "step": Json.int(step_idx),
            "call_id": Json.String(tc.id),
            "name": Json.String(tc.name),
            "args_preview": Json.String(truncate_preview(tc.arguments_json, 120))
          })
        )
        outcome = Tools.execute_tool_call_with_context(
          db,
          st.session_id,
          st.next_seq,
          tc,
          files,
          cmd,
          net,
          st.config,
          st.spent_rlm_usd,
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
            next_seq: nseq,
            rlm_cost_usd: rlm_c
          ):
            db = d_after
            st.next_seq = nseq
            st.spent_rlm_usd += rlm_c
            st.spent_usd += rlm_c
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
            SseBus.emit(
              bus,
              "session:#{st.session_id}",
              "mosh.tool.done",
              Json.Object({
                "session_id": Json.String(st.session_id),
                "step": Json.int(step_idx),
                "call_id": Json.String(tc.id),
                "name": Json.String(tc.name),
                "ok": Json.Boolean(not tr.error?),
                "tainted": Json.Boolean(tr.tainted?),
                "summary": Json.String(truncate_preview(tr.output, 140))
              })
            )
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

      var gov_msgs = []
      if not discovered_all.empty?
        var loaded_paths = []
        for df in discovered_all
          case files.read_text(df)
            Ok(raw_gov):
              redacted = Capseal.redact_secrets(vault, raw_gov)
              capped = cap_governance_body(redacted, df, 8192)
              gov_msgs = gov_msgs.append(
                TurnMessage(
                  role: User,
                  text: "[GOVERNANCE AUTO-LOADED: #{df}]\n#{capped}",
                  tool_calls: [],
                  tool_result: None,
                  tainted?: false,
                  cache_control: None
                )
              )
              (db_g, st_g) = record_loop_event(
                db,
                st,
                "governance_loaded",
                df,
                empty_usage(),
                0.to_decimal,
                false,
                now
              )
              db = db_g
              st = st_g
              loaded_paths = loaded_paths.append(Json.String(df))
            Error(_): Unit
          end
        end
        if not loaded_paths.empty?
          SseBus.emit(
            bus,
            "session:#{st.session_id}",
            "mosh.governance.loaded",
            Json.Object({
              "session_id": Json.String(st.session_id),
              "files": Json.Array(loaded_paths)
            })
          )
        end
      end

      combined_tail = append_all_msgs(tool_results, gov_msgs)
      st.messages = append_all_msgs(st.messages, combined_tail)
      to_save = append_all_msgs(step_msgs, combined_tail)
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
      emit_step_done(bus, st, step_idx)
      (db, st, Continued(tool_count: reply.tool_calls.size, usage: reply.usage, cost: reply.cost))
  end
end

## Executes a single bounded agent turn step without live SSE bus emission (unit test / offline path).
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
  run_step_internal(db0, st0, net, files, cmd, vault, SseBus.disabled(net), 1, sub_task?, now)
end

## Executes a single bounded agent turn step with live mid-turn SSE bus streaming.
fn run_step_with_bus(
  db0: Db,
  st0: LoopState,
  net: Network,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  step_idx: Int,
  sub_task?: Bool,
  now: Time
) : (Db, LoopState, AgentStepOutcome)
  run_step_internal(db0, st0, net, files, cmd, vault, bus, step_idx, sub_task?, now)
end

## Executes consecutive bounded turn steps (`Continued`) with live SSE bus emission until
## `Finished`, `StoppedBudget`, `BlockedSecurity`, or `FailedStep`.
fn run_until_paused_with_bus(
  db0: Db,
  st0: LoopState,
  net: Network,
  files: Files,
  cmd: Command,
  vault: Capseal.Vault,
  bus: SseBus.Publisher,
  max_steps: Int,
  now: Time
) : (Db, LoopState, AgentStepOutcome)
  var db = db0
  var st = st0
  var step = 0
  var last_outcome = FailedStep(reason: "max_steps <= 0")
  while step < max_steps
    (d1, s1, out) = run_step_with_bus(db, st, net, files, cmd, vault, bus, step + 1, false, now)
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

## Executes consecutive bounded turn steps (`Continued`) up to `max_steps` cleanly.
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
  run_until_paused_with_bus(db0, st0, net, files, cmd, vault, SseBus.disabled(net), max_steps, now)
end
