# review cost at API list prices: reported cost when the agent gives one, else tokens x config/prices.yml
class UsageEstimate
  TOKEN_KEYS = %w[input cache_read cache_write output].freeze
  PRICES = YAML.safe_load_file(Rails.root.join("config/prices.yml")).freeze

  def self.price_for(model)
    return nil unless model.is_a?(String)

    key = PRICES.keys.select { |k| model.start_with?(k) }.max_by(&:length)
    key && PRICES[key]
  end

  def self.tokens(h)
    h = h.is_a?(Hash) ? h : {}
    TOKEN_KEYS.to_h { |k| [k, h[k].is_a?(Integer) ? h[k] : 0] }
  end

  # nil: tokens of a model with no price
  def self.phase_cost(ph)
    return ph["cost_usd"].to_f if ph["cost_usd"].is_a?(Numeric)

    t = tokens(ph["tokens"])
    return 0.0 if t.values.sum.zero?

    price = price_for(ph["model"])
    return nil unless price

    t.sum { |k, n| n * (price[k] || price["input"]).to_f } / 1_000_000.0
  end

  def self.total(usage)
    phases = usage.is_a?(Hash) && usage["phases"].is_a?(Array) ? usage["phases"].grep(Hash) : []
    return nil if phases.empty?

    costs = phases.map { |ph| phase_cost(ph) }
    costs.include?(nil) ? nil : costs.sum
  end
end
