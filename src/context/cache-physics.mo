## KV Cache Physics Engine (`Context.CachePhysics`):
## Computes stable prefix hashes over `(system_prompt, tool_schemas)`, detects silent
## mid-session cache invalidations, and gates turns against session budget & cache economics.
module Context.CachePhysics
expose PrefixAnchor(..),
CacheGateVerdict(..),
compute_prefix_hash,
anchor_prefix,
check_prefix_stability,
evaluate_turn_budget
use Crypto
use Providers.Pricing{PricePerMillion}

## Pinned immutable prefix digest for KV-cache preservation across turns.
struct PrefixAnchor
  prefix_sha256: Text
  approx_prefix_tokens: Int
end

## Verdict returned before dispatching an LLM turn.
enum CacheGateVerdict
  CacheHitExpected(estimated_cost_usd: Decimal, estimated_savings_usd: Decimal)
  CacheMissWarning(reason: Text, estimated_miss_cost_usd: Decimal)
  BudgetRefused(spent_usd: Decimal, limit_usd: Decimal)
end

fn estimate_tokens(text: Text) : Int
  (text.byte_count + 3) / 4
end

fn compute_prefix_hash(system_prompt: Text, tools_schema_json: Text) : Text
  combined = "#{system_prompt}\u{0000}#{tools_schema_json}"
  Crypto.sha256(combined.bytes).to_hex
end

fn anchor_prefix(system_prompt: Text, tools_schema_json: Text) : PrefixAnchor
  PrefixAnchor(
    prefix_sha256: compute_prefix_hash(system_prompt, tools_schema_json),
    approx_prefix_tokens: estimate_tokens(system_prompt) + estimate_tokens(tools_schema_json)
  )
end

## Verifies that neither system prompt nor tool schema mutated mid-session.
fn check_prefix_stability(pinned: PrefixAnchor, system_prompt: Text, tools_schema_json: Text) : Bool
  examples
    check_prefix_stability(
      anchor_prefix("sys v1", "[{\"name\":\"orient\"}]"),
      "sys v1",
      "[{\"name\":\"orient\"}]"
    )
    not check_prefix_stability(
      anchor_prefix("sys v1", "[{\"name\":\"orient\"}]"),
      "sys v2",
      "[{\"name\":\"orient\"}]"
    )
  end

  compute_prefix_hash(system_prompt, tools_schema_json) == pinned.prefix_sha256
end

## Estimates next-turn prompt cost cleanly in exact 128-bit USD and flags prefix breaks.
fn evaluate_turn_budget(
  spent_usd: Decimal,
  max_cost_usd: Decimal,
  pinned: PrefixAnchor,
  system_prompt: Text,
  tools_schema_json: Text,
  delta_chars: Int,
  rate: PricePerMillion
) : CacheGateVerdict
  if spent_usd >= max_cost_usd
    return BudgetRefused(spent_usd: spent_usd, limit_usd: max_cost_usd)
  end

  million = 1000000.to_decimal
  delta_tokens = ((delta_chars + 3) / 4).to_decimal
  delta_cost = (delta_tokens * rate.input_usd / million).round(8)

  if check_prefix_stability(pinned, system_prompt, tools_schema_json)
    warm_cost = (pinned.approx_prefix_tokens.to_decimal * rate.cache_read_usd / million).round(8)
    cold_cost = (pinned.approx_prefix_tokens.to_decimal * rate.input_usd / million).round(8)
    saved = if cold_cost > warm_cost: cold_cost - warm_cost else: 0.to_decimal
    total = warm_cost + delta_cost
    if spent_usd + total > max_cost_usd
      BudgetRefused(spent_usd: spent_usd + total, limit_usd: max_cost_usd)
    else
      CacheHitExpected(estimated_cost_usd: total, estimated_savings_usd: saved)
    end
  else
    miss_cost = (pinned.approx_prefix_tokens.to_decimal * rate.input_usd / million).round(8) +
      delta_cost
    CacheMissWarning(
      reason: "system prompt or tool schema changed mid-session; KV prefix cache invalidated",
      estimated_miss_cost_usd: miss_cost
    )
  end
end
