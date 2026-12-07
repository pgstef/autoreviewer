require "test_helper"

class UsageEstimateTest < ActiveSupport::TestCase
  def tokens(input: 0, cache_read: 0, cache_write: 0, output: 0)
    { "input" => input, "cache_read" => cache_read, "cache_write" => cache_write, "output" => output }
  end

  test "price by longest model prefix" do
    assert_equal 3.0, UsageEstimate.price_for("gemini-4-neon")["input"]
    assert_equal 3.0, UsageEstimate.price_for("gemini-4-neon-high")["input"]
    assert_equal 8.0, UsageEstimate.price_for("gpt-6.2-astra")["input"]
    assert_nil UsageEstimate.price_for("opus")
    assert_nil UsageEstimate.price_for(nil)
  end

  test "reported cost wins" do
    ph = { "agent" => "claude", "model" => "opus", "cost_usd" => 1.5, "tokens" => tokens(input: 10**6) }
    assert_in_delta 1.5, UsageEstimate.phase_cost(ph)
  end

  test "list price for codex and agy, cache write as input" do
    ph = { "agent" => "codex", "model" => "gpt-6.2-astra", "cost_usd" => nil,
           "tokens" => tokens(input: 10**6, cache_read: 10**6, cache_write: 10**6, output: 10**6) }
    assert_in_delta 8.0 + 0.40 + 8.0 + 40.0, UsageEstimate.phase_cost(ph)
    ph = { "agent" => "agy", "model" => "gemini-4-neon", "tokens" => tokens(input: 500_000, cache_read: 2 * 10**6, output: 100_000) }
    assert_in_delta 1.5 + 0.30 + 1.5, UsageEstimate.phase_cost(ph)
  end

  test "no tokens costs nothing, unknown model with tokens is unknown" do
    assert_equal 0.0, UsageEstimate.phase_cost({ "agent" => "agy", "status" => "skipped", "tokens" => tokens })
    assert_equal 0.0, UsageEstimate.phase_cost({ "agent" => "agy", "status" => "skipped" })
    assert_nil UsageEstimate.phase_cost({ "agent" => "x", "model" => "mystery", "tokens" => tokens(output: 5) })
  end

  test "total sums phases, nil when any phase unknown or no phases" do
    ok = { "model" => "gemini-4-neon", "tokens" => tokens(output: 10**6) }
    assert_in_delta 16.0, UsageEstimate.total({ "phases" => [ok, { "cost_usd" => 1.0 }] })
    assert_nil UsageEstimate.total({ "phases" => [ok, { "model" => "mystery", "tokens" => tokens(input: 1) }] })
    assert_nil UsageEstimate.total({ "phases" => [] })
    assert_nil UsageEstimate.total({})
    assert_nil UsageEstimate.total({ "phases" => "x" })
  end

  test "bad token values are skipped" do
    ph = { "model" => "gemini-4-neon", "tokens" => { "input" => "x", "output" => 10**6 } }
    assert_in_delta 15.0, UsageEstimate.phase_cost(ph)
    assert_equal 0.0, UsageEstimate.phase_cost({ "model" => "gemini-4-neon", "tokens" => [] })
  end
end
