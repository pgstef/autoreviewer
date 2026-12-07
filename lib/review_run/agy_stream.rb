require 'json'

require_relative 'usage'

module ReviewRun
  # tmux lines for `agy --output-format stream-json`; agent text comes in deltas, shown once its step is done
  class AgyStream
    PARAM_KEYS = %w[CommandLine Path AbsolutePath SearchPath Query Url DirectoryPath].freeze

    def initialize
      @text = Hash.new { |h, k| h[k] = +'' }
    end

    def format(event)
      out = body(event)
      out.nil? || out.strip.empty? ? nil : out
    end

    private

    def body(event)
      case event['event']
      when 'init'
        "== conversation #{event['conversation_id']}"
      when 'step_update'
        step(event['step_update'] || {})
      when 'result'
        r = event['result'] || {}
        u = r['usage'] || {}
        return "== result: ok, #{u['input_tokens'].to_i + u['output_tokens'].to_i} tokens" if r['status'] == 'SUCCESS'

        "== result: #{r['status'] || 'ERROR'}: #{r['error']}"
      end
    end

    def step(s)
      case s['step_type']
      when 'agent_response'
        @text[s['step_index']] << s['text_delta'].to_s
        @text.delete(s['step_index']).strip[0, 2000] if s['state'] == 'DONE'
      when 'tool'
        tool(s) if s['state'] == 'ACTIVE' || s['error']
      when 'subagent'
        roles = Array(s.dig('subagent_info', 'subagents')).filter_map { |a| a['role'] if a.is_a?(Hash) }
        "-> subagent: #{roles.join(', ')}" if s['state'] == 'ACTIVE'
      end
    end

    def tool(s)
      return "!! #{s['tool_name']}: #{s['error']}" if s['error']

      params = s.dig('tool_info', 'parameters') || {}
      key = PARAM_KEYS.find { |k| params.key?(k) } || params.keys.first
      "-> #{s['tool_name']}#{": #{params[key].to_s[0, 120]}" if key}"
    end
  end

  # result usage covers the main conversation only; direct subagents' tokens are read from
  # their transcripts (log_uri of the done subagent step)
  class AgyResult
    # agy's own quota matcher plus capacity errors; capacity and rate ones exhaust no window, so they wait briefly
    LIMIT_RE = /RESOURCE_EXHAUSTED|CAPACITY_EXHAUSTED|quota|\b429\b|exhausted your capacity|rate.?limit/i
    REFUSED_RE = /blocked by content safety filters|PROHIBITED_CONTENT/i

    FALLBACK_WAIT = 3600

    attr_reader :is_error, :subtype, :text, :cost_usd, :duration_ms,
                :num_turns, :session_id, :models, :tokens, :thinking, :subagents
    # AgySession#quota around the run
    attr_accessor :quota_before, :quota_after
    # what the session passed, nil when none
    attr_accessor :effort

    def initialize(events, model:, duration_ms:)
      res = events.reverse_each.find { |e| e['event'] == 'result' }&.fetch('result', nil) || {}
      steps = events.filter_map { |e| e['step_update'] if e['event'] == 'step_update' }
      @duration_ms = duration_ms
      @cost_usd = nil
      @session_id = res['conversation_id']
      @num_turns = steps.count { |s| s['step_type'] == 'agent_response' && s['state'] == 'DONE' }
      @is_error = res['status'] != 'SUCCESS'
      @subtype = @is_error ? 'error' : 'success'
      @text = (@is_error ? res['error'] : res['response']).to_s
      u = res['usage'].is_a?(Hash) ? res['usage'] : {}
      # part of output, main conversation only
      @thinking = u['thinking_tokens'].to_i
      @tokens = { 'input' => u['input_tokens'].to_i, 'output' => u['output_tokens'].to_i,
                  'cache_read' => u['cache_read_tokens'].to_i, 'cache_write' => 0 }
      logs = subagent_logs(steps)
      @subagents = logs.size
      logs.each { |path| add_transcript(path) }
      @models = { model => @tokens.merge('cost_usd' => nil) }
    end

    def limit_hit?
      is_error && text.match?(LIMIT_RE) && !refused?
    end

    def refused?
      is_error && text.match?(REFUSED_RE)
    end

    # latest reset of an exhausted window; none exhausted: now (rate or capacity, retry soon);
    # quota unknown: an hour
    def limit_reset(now)
      return now + FALLBACK_WAIT unless quota_after

      resets = quota_after['resets'] || {}
      quota_after.filter_map { |k, v| resets[k] if v.is_a?(Numeric) && v <= 0 && resets[k] && resets[k] > now }.max || now
    end

    # usage.json fields
    def extra
      h = { 'reasoning_tokens' => thinking }
      q = { 'before' => quota_before, 'after' => quota_after }.compact
      unless q.empty?
        h['quota'] = { 'group' => (quota_after || quota_before)['group'] }
                     .merge(q.transform_values { |x| x.slice('five_hour', 'weekly') })
      end
      h
    end

    private

    def subagent_logs(steps)
      steps.select { |s| s['step_type'] == 'subagent' && s['state'] == 'DONE' }
           .flat_map { |s| Array(s.dig('subagent_info', 'subagents')) }
           .filter_map { |a| a['log_uri'].to_s.delete_prefix('file://') if a.is_a?(Hash) && a['log_uri'] }
           .uniq
    end

    def add_transcript(path)
      File.foreach(path) do |line|
        e = JSON.parse(line)
        next unless e.is_a?(Hash) && e['type'] == 'PLANNER_RESPONSE'

        @tokens['input'] += e['input_tokens'].to_i
        @tokens['cache_read'] += e['cache_read_tokens'].to_i
        @tokens['output'] += e['output_tokens'].to_i
      rescue JSON::ParserError
        next
      end
    rescue SystemCallError
      nil
    end
  end
end
