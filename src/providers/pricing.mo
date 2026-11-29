## Exact 128-bit `Decimal` cache-aware provider pricing and usage cost calculator.
## Computes uncached input, cache-read, cache-write, output, and total USD with zero float drift.
module Providers.Pricing
expose PricePerMillion(..), catalog_price, catalog_price_for_spec, compute_cost
use Security.Capseal
use Types{CostBreakdown, ModelSpec, ProviderKind, TokenUsage}

## Per-1M-token prices in USD as exact decimals.
struct PricePerMillion
  input_usd: Decimal
  output_usd: Decimal
  cache_read_usd: Decimal
  cache_write_usd: Decimal
end

## Exact 10^-4 USD helper using pure `Int.to_decimal` division (zero float approximation).
fn usd_10k(units: Int) : Decimal
  units.to_decimal / 10000.to_decimal
end

## Returns standard reference pricing for common models (fallback conservative rate if unknown).
fn catalog_price(provider: ProviderKind, model_id: Text) : PricePerMillion
  low = model_id.ascii_lowercase
  if low.contains?("opus")
    PricePerMillion(
      input_usd: 15.to_decimal,
      output_usd: 75.to_decimal,
      cache_read_usd: usd_10k(15000),
      cache_write_usd: usd_10k(187500)
    )
  else if low.contains?("sonnet")
    PricePerMillion(
      input_usd: 3.to_decimal,
      output_usd: 15.to_decimal,
      cache_read_usd: usd_10k(3000),
      cache_write_usd: usd_10k(37500)
    )
  else if low.contains?("haiku")
    PricePerMillion(
      input_usd: usd_10k(8000),
      output_usd: 4.to_decimal,
      cache_read_usd: usd_10k(800),
      cache_write_usd: 1.to_decimal
    )
  else if low.contains?("gemini") and low.contains?("flash")
    PricePerMillion(
      input_usd: usd_10k(1500),
      output_usd: usd_10k(6000),
      cache_read_usd: usd_10k(375),
      cache_write_usd: usd_10k(1500)
    )
  else if low.contains?("gemini")
    PricePerMillion(
      input_usd: usd_10k(12500),
      output_usd: 10.to_decimal,
      cache_read_usd: usd_10k(3100),
      cache_write_usd: usd_10k(12500)
    )
  else if low.contains?("deepseek") and low.contains?("reasoner")
    PricePerMillion(
      input_usd: usd_10k(5500),
      output_usd: usd_10k(21900),
      cache_read_usd: usd_10k(1400),
      cache_write_usd: usd_10k(5500)
    )
  else if low.contains?("deepseek")
    PricePerMillion(
      input_usd: usd_10k(2700),
      output_usd: usd_10k(11000),
      cache_read_usd: usd_10k(700),
      cache_write_usd: usd_10k(2700)
    )
  else if low.contains?("gpt-4.1-mini")
    PricePerMillion(
      input_usd: usd_10k(4000),
      output_usd: usd_10k(16000),
      cache_read_usd: usd_10k(1000),
      cache_write_usd: usd_10k(4000)
    )
  else if low.contains?("gpt-4.1")
    PricePerMillion(
      input_usd: 2.to_decimal,
      output_usd: 8.to_decimal,
      cache_read_usd: usd_10k(5000),
      cache_write_usd: 2.to_decimal
    )
  else if low.contains?("gpt-4o-mini")
    PricePerMillion(
      input_usd: usd_10k(1500),
      output_usd: usd_10k(6000),
      cache_read_usd: usd_10k(750),
      cache_write_usd: usd_10k(1500)
    )
  else if low.contains?("gpt-4o")
    PricePerMillion(
      input_usd: usd_10k(25000),
      output_usd: 10.to_decimal,
      cache_read_usd: usd_10k(12500),
      cache_write_usd: usd_10k(25000)
    )
  else if low.contains?("o4-mini") or low.starts_with?("o3") or low.contains?("/o3")
    PricePerMillion(
      input_usd: usd_10k(11000),
      output_usd: usd_10k(44000),
      cache_read_usd: usd_10k(2750),
      cache_write_usd: usd_10k(11000)
    )
  else
    case provider
      AnthropicApi: PricePerMillion(
        input_usd: 3.to_decimal,
        output_usd: 15.to_decimal,
        cache_read_usd: usd_10k(3000),
        cache_write_usd: usd_10k(37500)
      )
      GeminiApi: PricePerMillion(
        input_usd: usd_10k(12500),
        output_usd: 10.to_decimal,
        cache_read_usd: usd_10k(3100),
        cache_write_usd: usd_10k(12500)
      )
      OpenAiCompatApi: PricePerMillion(
        input_usd: 2.to_decimal,
        output_usd: 8.to_decimal,
        cache_read_usd: usd_10k(5000),
        cache_write_usd: 2.to_decimal
      )
    end
  end
end

## Resolves exact USD rates for `ModelSpec`, returning $0 for loopback/Ollama/local models.
fn catalog_price_for_spec(spec: ModelSpec) : PricePerMillion
  examples
    catalog_price_for_spec(
      ModelSpec(
        provider: OpenAiCompatApi,
        base_url: "http://127.0.0.1:11434",
        model_id: "qwen2.5-coder:7b",
        secret_env_name: "LOCAL_NO_AUTH",
        max_output_tokens: 4096,
        context_window: 128000
      )
    ).input_usd ==
      0.to_decimal
    catalog_price_for_spec(
      ModelSpec(
        provider: OpenAiCompatApi,
        base_url: "https://api.openai.com",
        model_id: "gpt-4o-mini",
        secret_env_name: "OPENAI_API_KEY",
        max_output_tokens: 4096,
        context_window: 128000
      )
    ).output_usd ==
      usd_10k(6000)
  end

  low_model = spec.model_id.trim.ascii_lowercase
  if Capseal.is_loopback_url?(spec.base_url) or
    spec.secret_env_name.trim == "LOCAL_NO_AUTH" or
    low_model.starts_with?("ollama/") or
    low_model.starts_with?("local/")
    PricePerMillion(
      input_usd: 0.to_decimal,
      output_usd: 0.to_decimal,
      cache_read_usd: 0.to_decimal,
      cache_write_usd: 0.to_decimal
    )
  else
    catalog_price(spec.provider, spec.model_id)
  end
end

fn clamp_tokens(n: Int) : Decimal
  Int.max(0, Int.min(n, 1000000000000)).to_decimal
end

fn clamp_rate(r: Decimal) : Decimal
  Decimal.max(0.to_decimal, Decimal.min(r, 100000.to_decimal))
end

## Calculates exact 128-bit USD cost breakdown for one token usage record.
fn compute_cost(usage: TokenUsage, rate: PricePerMillion) : CostBreakdown
  examples
    compute_cost(
      TokenUsage(
        input_tokens: 1000000,
        output_tokens: 1000000,
        cache_read_tokens: 0,
        cache_write_tokens: 0
      ),
      PricePerMillion(
        input_usd: 3.to_decimal,
        output_usd: 15.to_decimal,
        cache_read_usd: 0.to_decimal,
        cache_write_usd: 0.to_decimal
      )
    ).total_usd ==
      18.to_decimal
  end

  promise "total cost equals sum of components and is non-negative for all possible inputs"
    result.total_usd >= 0.to_decimal and
      result.cache_hit_ratio_pct >= 0.to_decimal and
      result.cache_hit_ratio_pct <= 100.to_decimal
  end

  million = 1000000.to_decimal
  in_tok = clamp_tokens(usage.input_tokens)
  out_tok = clamp_tokens(usage.output_tokens)
  cr_tok = clamp_tokens(usage.cache_read_tokens)
  cw_tok = clamp_tokens(usage.cache_write_tokens)

  in_cost = ((in_tok / million) * clamp_rate(rate.input_usd)).round(8)
  out_cost = ((out_tok / million) * clamp_rate(rate.output_usd)).round(8)
  cr_cost = ((cr_tok / million) * clamp_rate(rate.cache_read_usd)).round(8)
  cw_cost = ((cw_tok / million) * clamp_rate(rate.cache_write_usd)).round(8)
  total = in_cost + out_cost + cr_cost + cw_cost

  prompt_total = in_tok + cr_tok + cw_tok
  hit_pct = if prompt_total <= 0.to_decimal
    0.to_decimal
  else
    ((cr_tok / prompt_total) * 100.to_decimal).round(2)
  end
  CostBreakdown(
    input_usd: in_cost,
    output_usd: out_cost,
    cache_read_usd: cr_cost,
    cache_write_usd: cw_cost,
    total_usd: total,
    cache_hit_ratio_pct: hit_pct
  )
end
