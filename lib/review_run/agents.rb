require 'zlib'

module ReviewRun
  module Agents
    NAMES = %w[claude codex agy].freeze
    MULTI = %w[all both].freeze
    MODES = (NAMES + %w[alternate] + MULTI).freeze
    MULTI_ROUTES = %w[single findings].freeze
    BOTH_POOL = %w[claude codex].freeze
    DEFAULTS = {
      'codex' => { 'model' => 'gpt-6.2-astra', 'effort' => 'xhigh' },
      'agy' => { 'model' => 'gemini-4-neon', 'effort' => 'xhigh' }
    }.freeze
    CODEX_MODEL = DEFAULTS['codex']['model']
    CODEX_EFFORT = DEFAULTS['codex']['effort']
    AGY_MODEL = DEFAULTS['agy']['model']
    AGY_EFFORT = DEFAULTS['agy']['effort']

    class ConfigError < StandardError; end

    # pool from the agent after `from`, `from` last; `from` outside the pool: pool as is
    def self.rotate(pool, from)
      i = pool.index(from)
      i ? pool.rotate(i + 1) : pool.dup
    end

    class Config
      attr_reader :mode, :primary, :pool

      def self.from_project(config, route:)
        new((config || {})['review'] || {}, route)
      end

      # one run, no discovery passes: all/both pick one pool agent like alternate
      def self.single_run(config)
        review = (config || {})['review'] || {}
        mode = review['agent'].to_s
        if MULTI.include?(mode)
          review = review.merge('agent' => 'alternate',
                                'agents' => review['agents'] || (mode == 'both' ? BOTH_POOL : NAMES))
        end
        new(review, nil)
      end

      def initialize(review, route)
        @mode = (review['agent'] || 'claude').to_s
        unless MODES.include?(@mode)
          raise ConfigError, "review.agent: unknown '#{@mode}' (expected #{MODES.join(', ')})"
        end

        @per_agent = NAMES.to_h { |a| [a, review[a].is_a?(Hash) ? review[a] : {}] }
        @pool = NAMES.include?(@mode) ? [@mode] : load_pool(review['agents'])
        @primary = (review['primary'] || (@pool.include?('claude') ? 'claude' : @pool.first)).to_s
        unless NAMES.include?(@primary)
          raise ConfigError, "review.primary: unknown '#{@primary}' (expected #{NAMES.join(', ')})"
        end
        if multi? && !@pool.include?(@primary)
          raise ConfigError, "review.primary: '#{@primary}' not in review.agents (#{@pool.join(', ')})"
        end
        # route nil: the mode is not used, its route rule not checked
        if multi? && route && !MULTI_ROUTES.include?(route)
          raise ConfigError, "review.agent: '#{@mode}' needs route #{MULTI_ROUTES.join(' or ')}, got '#{route}'"
        end
      end

      def multi?
        MULTI.include?(@mode)
      end

      def secondaries
        multi? ? @pool - [@primary] : []
      end

      def model(agent, phase)
        @per_agent.dig(agent, 'model') || (agent == 'claude' ? phase.model : DEFAULTS.dig(agent, 'model'))
      end

      def effort(agent, phase)
        @per_agent.dig(agent, 'effort') || (agent == 'claude' ? phase.effort : DEFAULTS.dig(agent, 'effort'))
      end

      def effort_set?(agent)
        !@per_agent.dig(agent, 'effort').nil?
      end

      private

      def load_pool(list)
        return (@mode == 'both' ? BOTH_POOL : NAMES).dup if list.nil?

        unless list.is_a?(Array) && !list.empty?
          raise ConfigError, "review.agents: expected a non-empty list of #{NAMES.join(', ')}"
        end

        names = list.map(&:to_s)
        unknown = names - NAMES
        raise ConfigError, "review.agents: unknown #{unknown.join(', ')} (expected #{NAMES.join(', ')})" if unknown.any?
        raise ConfigError, "review.agents: duplicate entries in #{names.join(', ')}" if names.uniq.size != names.size

        NAMES & names
      end
    end

    def self.parity(topic, pool = BOTH_POOL)
      digits = topic.to_s[/(\d+)\D*\z/, 1]
      n = digits ? digits.to_i : Zlib.crc32(topic.to_s)
      pool[n % pool.size]
    end

    def self.pick_alternate(topic:, current:, previous:, pool:, paused:)
      start = (current if pool.include?(current))
      start ||= pool.include?(previous) ? rotate(pool, previous).first : parity(topic, pool)
      rotate(pool, start).rotate(-1).find { |a| !paused.call(a) } || start
    end

    def self.held?(mode, pool, states)
      s = pool.map { |a| states[a] || :none }
      case mode
      when 'alternate' then s.all? { |x| x != :none }
      when *MULTI then s.include?(:short) || s.all?(:long)
      else (states[mode] || :none) != :none
      end
    end
  end
end
