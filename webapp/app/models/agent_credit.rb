class AgentCredit < ApplicationRecord
  AGENTS = %w[claude codex agy].freeze

  belongs_to :review_version
end
