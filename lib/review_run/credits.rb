module ReviewRun
  module Credits
    AGENTS = %w[claude codex agy].freeze

    # unique: no other agent reported it, counted only when several agents took part
    def self.credits(findings, participants)
      agents = AGENTS & (participants + findings.flat_map { |f| f['found_by'] })
      agents.to_h do |a|
        mine = findings.select { |f| f['found_by'].include?(a) }
        live, gone = mine.partition { |f| f['section'] != 'withdrawn' }
        unique = agents.size > 1 ? live.count { |f| f['found_by'] == [a] } : 0
        [a, { 'reported' => live.size, 'unique' => unique,
              'post' => live.count { |f| f['post']&.start_with?('POST') }, 'withdrawn' => gone.size }]
      end
    end
  end
end
