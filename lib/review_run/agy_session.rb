require 'open3'
require 'fileutils'
require 'json'
require 'time'
require 'timeout'

require_relative 'session'
require_relative 'stream'
require_relative 'agy_stream'

module ReviewRun
  # one `agy --print=` run: prompt as one stream-json message on stdin, raw stream appended to log, formatted to out
  class AgySession
    CHILD_ENV = Session::CHILD_ENV.merge('AGY_CLI_DISABLE_AUTO_UPDATE' => '1').freeze
    EFFORT_SUFFIX = /-(?:low|medium|high|xhigh|max)\z/
    QUOTA_TIMEOUT = 60
    WINDOWS = { '5h' => 'five_hour', 'weekly' => 'weekly' }.freeze

    def self.quota_group(model)
      model.to_s.start_with?('gemini') ? 'Gemini Models' : 'Claude and GPT models'
    end

    def initialize(agy_bin:, workspace_dir:, out:, env: {})
      @agy_bin = agy_bin
      @env = CHILD_ENV.merge(env)
      @workspace_dir = workspace_dir
      @out = out
    end

    # -> [AgyResult or nil, Process::Status, nil]; raises SystemCallError when agy cannot start.
    # effort_set: effort came from project.yaml; a default effort is not passed to a model name with an effort suffix
    def run(prompt, model:, effort:, log:, effort_set: false)
      cmd = [@agy_bin, '--print=', '--input-format', 'stream-json', '--output-format', 'stream-json',
             '--dangerously-skip-permissions', '--disable-slash-commands', '--model', model]
      effort = nil unless effort_set || !model.to_s.match?(EFFORT_SUFFIX)
      cmd += ['--effort', effort] if effort
      cmd += ['--log-file', log.sub(/\.jsonl\z/, '') + '.agy.log']
      FileUtils.mkdir_p(File.dirname(log))
      before = quota(model)
      events = []
      status = nil
      fmt = AgyStream.new
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      File.open(log, 'a') do |lf|
        Open3.popen2e(@env, *cmd, chdir: @workspace_dir, unsetenv_others: false) do |stdin, io, wait|
          begin
            stdin.write(JSON.generate('event' => 'user', 'message' => { 'role' => 'user', 'content' => prompt }) + "\n")
          rescue Errno::EPIPE
            nil
          end
          stdin.close
          io.set_encoding(Encoding::UTF_8)
          io.each_line do |line|
            lf.write(line)
            lf.flush
            ev = show(fmt, line)
            events << ev if ev
          end
          status = wait.value
        end
      end
      ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
      result = to_result(events, model, ms)
      if result
        result.effort = effort
        result.quota_before = before
        result.quota_after = quota(model)
      end
      [result, status, nil]
    end

    def version
      out, = Open3.capture2e(@env, @agy_bin, '--version', unsetenv_others: false)
      out.split.last || 'unknown'
    rescue SystemCallError
      'unknown'
    end

    # remaining fraction per window of the model's quota group, with reset times (nil when unused);
    # nil when agy cannot tell
    def quota(model)
      data = JSON.parse(capture('--print=/usage', '--output-format', 'json') || return)
      group = AgySession.quota_group(model)
      g = Array(data.dig('command', 'data', 'groups')).find { |x| x.is_a?(Hash) && x['name'] == group }
      buckets = Array(g && g['buckets']).select { |b| b.is_a?(Hash) && WINDOWS.key?(b['window']) }
      return nil if buckets.empty?

      q = { 'group' => group, 'resets' => {} }
      buckets.each do |b|
        key = WINDOWS[b['window']]
        q[key] = b['remaining_fraction'].to_f.round(4)
        t = Time.iso8601(b['reset_time'].to_s) rescue nil
        q['resets'][key] = t && t.to_i.positive? ? t : nil
      end
      q
    rescue JSON::ParserError, TypeError, NoMethodError
      nil
    end

    # deletes a saved conversation and its subagents; never raises
    def forget(conversation_id)
      return if conversation_id.to_s.empty?

      capture('conversations', 'clean', '--yes', conversation_id)
    end

    private

    # stdout of a short agy command, nil on failure or timeout
    def capture(*args)
      out = nil
      Open3.popen3(@env, @agy_bin, *args, chdir: @workspace_dir, unsetenv_others: false) do |i, o, e, w|
        i.close
        e_reader = Thread.new { e.read }
        begin
          Timeout.timeout(QUOTA_TIMEOUT) { out = o.read }
        rescue Timeout::Error
          Process.kill('KILL', w.pid) rescue nil
          return nil
        ensure
          e_reader.join(1)
        end
        return w.value.success? ? out : nil
      end
    rescue SystemCallError
      nil
    end

    def show(fmt, line)
      ev = Stream.parse_line(line)
      text = ev ? fmt.format(ev) : line.chomp
      @out.puts(text) unless text.nil? || text.strip.empty?
      ev
    rescue StandardError
      @out.puts(line.chomp)
      ev
    end

    def to_result(events, model, duration_ms)
      return nil if events.none? { |e| e['event'] == 'result' }

      AgyResult.new(events, model: model, duration_ms: duration_ms)
    rescue StandardError
      nil
    end
  end
end
