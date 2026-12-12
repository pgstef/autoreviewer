module UsageHelper
  def short_count(n)
    return n.to_s if n < 1000
    return "#{format("%g", (n / 1000.0).round(1))}k" if n < 1_000_000

    "#{format("%g", (n / 1_000_000.0).round(2))}M"
  end

  # in / cache read / cache write / out, reasoning part of out
  def token_split(tokens, reasoning = nil)
    t = UsageEstimate.tokens(tokens)
    parts = ["in #{short_count(t["input"])}", "cache read #{short_count(t["cache_read"])}"]
    parts << "cache write #{short_count(t["cache_write"])}" if t["cache_write"] > 0
    parts << "out #{short_count(t["output"])}#{" (reasoning #{short_count(reasoning)})" if reasoning.is_a?(Integer) && reasoning > 0}"
    parts.join(" · ")
  end

  def phase_reasoning(ph)
    [ph["reasoning_tokens"], ph["thinking_tokens"]].find { |v| v.is_a?(Integer) }
  end

  # a skipped phase says why
  def phase_status(ph)
    return ph["status"].to_s unless ph["status"] == "skipped" && ph["reason"].is_a?(String)

    "skipped (#{ph["reason"].truncate(40)})"
  end

  # reported cost, ~estimate from list prices, or -
  def phase_money(ph)
    return format("$%.2f", ph["cost_usd"]) if ph["cost_usd"].is_a?(Numeric)

    est = UsageEstimate.tokens(ph["tokens"]).values.sum.zero? ? nil : UsageEstimate.phase_cost(ph)
    est ? format("~$%.2f", est) : "-"
  end
end
