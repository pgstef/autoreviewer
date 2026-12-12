require 'zlib'

require_relative 'triage'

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
      attr_reader :mode, :primary, :pool, :discovery_on, :max_paused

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

      # commit batches: commit_review.agents each review every batch, without it one run like single_run.
      # Held like all with max_paused 0: waits for a short pause, goes on without a long-paused agent
      def self.commits(config)
        config ||= {}
        list = config.dig('commit_review', 'agents')
        return single_run(config) if list.nil?

        unless list.is_a?(Array) && !list.empty? && (list.map(&:to_s) - NAMES).empty?
          raise ConfigError, "commit_review.agents: expected a non-empty list of #{NAMES.join(', ')}"
        end

        review = config['review'] || {}
        names = NAMES & list.map(&:to_s)
        return new(review.merge('agent' => names.first), nil) if names.size == 1

        new(review.merge('agent' => 'all', 'agents' => names, 'primary' => names.first, 'max_paused' => 0)
                  .except('discovery_on'), nil)
      end

      def initialize(review, route)
        @review = review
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
        @discovery_on = load_discovery_on(review['discovery_on']) if multi?
        @max_paused = multi? ? load_max_paused(review['max_paused']) : 0
      end

      def multi?
        MULTI.include?(@mode)
      end

      # same per-agent settings, mode one agent
      def solo(agent)
        Config.new(@review.merge('agent' => agent), nil)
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

      def load_discovery_on(list)
        return nil if list.nil?

        classes = Triage::MODEL_CLASSES
        unless list.is_a?(Array) && (list.map(&:to_s) - classes).empty?
          raise ConfigError, "review.discovery_on: expected a list of #{classes.join(', ')}"
        end

        list.map(&:to_s)
      end

      def load_max_paused(count)
        return 0 if count.nil?
        raise ConfigError, 'review.max_paused: expected an integer >= 0' unless count.is_a?(Integer) && count >= 0

        count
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

    # multi modes leave a paused agent out: a long pause always, a short one while
    # no more than max_paused agents of the pool are paused; brief pauses do not count
    def self.dropped?(agent, pool, states, max_paused)
      s = states[agent] || :none
      return s == :long unless s == :short

      away(pool.map { |a| states[a] }) <= max_paused
    end

    def self.away(states)
      states.count { |x| %i[short long].include?(x) }
    end

    def self.held?(mode, pool, states, max_paused = 0)
      s = pool.map { |a| states[a] || :none }
      case mode
      when 'alternate' then s.all? { |x| x != :none }
      when *MULTI then s.none?(:none) || s.include?(:brief) || (s.include?(:short) && away(s) > max_paused)
      else (states[mode] || :none) != :none
      end
    end
  end
end
