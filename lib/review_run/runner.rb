require 'open3'
require 'fileutils'
require 'json'
require 'yaml'
require 'shellwords'
require 'time'

require_relative 'manifest'
require_relative 'prompt'
require_relative 'usage'
require_relative 'findings_dir'
require_relative 'session'
require_relative 'codex_session'
require_relative 'agy_session'
require_relative 'pause'
require_relative 'agents'
require_relative 'carry'
require_relative 'triage'

module ReviewRun
  class RunError < StandardError; end

  class Runner
    GIT_RETRIES = 5
    GIT_RETRY_WAIT = 2
    LIMIT_RETRIES = 5
    LIMIT_GRACE = 120
    LIMIT_FALLBACK_WAIT = 3600
    LIMIT_MIN_WAIT = 300
    CHILD_ENV = Session::CHILD_ENV
    API_KEY_WARNING = 'WARNING: ANTHROPIC_API_KEY is set; claude -p will bill the API key'.freeze
    KEY_WARNINGS = {
      'codex' => [%w[OPENAI_API_KEY CODEX_API_KEY],
                  'WARNING: OPENAI_API_KEY/CODEX_API_KEY is set; codex exec may bill the API key'],
      'agy' => [%w[GEMINI_API_KEY], 'WARNING: GEMINI_API_KEY is set; agy may bill the API key']
    }.freeze
    DISCOVERY = 'discovery-'.freeze
    DISCOVERY_OUTPUT = '02-code-review.md'.freeze
    DISCOVERY_SKIP = 'usage limit (long)'.freeze
    DISCOVERY_SKIP_SHORT = 'usage limit'.freeze
    DISCOVERY_REFUSED = 'refused'.freeze
    # what a format-2 discovery may add, relative to the outdir
    DISCOVERY_ADDS = %r{\A(?:findings/F\d+\.md|tests/F\d+(?:\.sh|/.+)|discussion\.txt|patches/.+|00-overview\.md)\z}
    IDENTICAL_FILES = %w[assessment.md 02-checks.md 00-overview.md 01-design-review.md].freeze

    # agent: the one running now, phases run on it; a usage limit may switch it
    # refused: agents whose provider refused this review's content
    # skip_long: give up instead of waiting once the agent is long-limited
    Review = Struct.new(:project, :topic, :version, :route, :yaml, :manifest, :phases,
                        :outdir, :prev_dir, :window, :agents, :agent, :refused, :format, :triage,
                        :skip_long, keyword_init: true)
    CommitPhase = Struct.new(:name, :model, :effort)

    # agent: force one agent for every run, no switching
    def initialize(base_dir:, workspace_dir:, state_dir:, claude_bin: 'claude', codex_bin: 'codex', agy_bin: 'agy',
                   agent: nil, out: $stdout, sleeper: ->(s) { sleep s }, clock: -> { Time.now }, replay: false)
      raise ArgumentError, "unknown agent #{agent.inspect}" if agent && !Agents::NAMES.include?(agent)

      @replay = replay
      @base_dir = base_dir
      @workspace_dir = workspace_dir
      @state_dir = state_dir
      @forced = agent
      @bins = { 'claude' => claude_bin, 'codex' => codex_bin, 'agy' => agy_bin }
      @out = out
      @sleeper = sleeper
      @clock = clock
      env = { 'REVIEW_BIN' => File.expand_path(File.join(base_dir, 'bin')) }
      @sessions = {
        'claude' => Session.new(claude_bin: claude_bin, workspace_dir: workspace_dir, out: out, env: env),
        'codex' => CodexSession.new(codex_bin: codex_bin, workspace_dir: workspace_dir, out: out, env: env),
        'agy' => AgySession.new(agy_bin: agy_bin, workspace_dir: workspace_dir, out: out, env: env)
      }
      @versions = {}
      @pauses = Agents::NAMES.to_h { |a| [a, Pause.for(state_dir, a)] }
    end

    def run_topic(project:, topic:, route: nil)
      warn_api_key
      rv = load_review(project, topic, route)
      rv.phases = multi_phases(rv) if multi?(rv)
      warn_agent_keys(rv)
      rel = FindingsDir.prepare(base_dir: @base_dir, project_dir: project_dir(project), topic: topic)
      raise RunError, 'could not prepare findings dir' unless rel

      rv.outdir = File.join(project, rel)
      outdir_abs = File.join(@workspace_dir, rv.outdir)
      usage = Usage.new(path: File.join(outdir_abs, 'usage.json'), route: rv.route,
                        claude_version: version('claude'), out: @out, agent_mode: rv.agents.mode,
                        agents: (rv.agents.pool if !@forced && !single_agent?(rv)))
      rv.agent = pick_agent(rv, usage)
      say "=== review #{project}/#{topic} v#{rv.version}, route #{rv.route}, #{rv.phases.size} phases, " \
          "#{agent_desc(rv)}"
      return false if format2?(rv) && !run_carry(rv)

      triage = run_triage(rv, usage) if format2?(rv)
      return false if triage == false
      return run_identical(rv, usage, triage['previous']) if triage&.dig('class') == 'identical'

      skip_small_discovery(rv, usage, triage)
      rv.phases.each_with_index do |phase, idx|
        if (why = skip_reason(rv, phase, outdir_abs, usage))
          say "skip #{phase.name}: #{why}"
          next if commit_output(rv, phase)

          return fail_review(project, topic, "could not commit #{File.join(rv.outdir, phase.output.to_s)}")
        end
        return false unless run_phase(rv, phase, idx, usage)
      end
      finish(rv, usage)
    rescue StandardError => e
      msg = e.is_a?(RunError) || e.is_a?(ManifestError) ? e.message : "#{e.class}: #{e.message} (#{e.backtrace&.first})"
      fail_review(project, topic, msg)
    end

    def run_commits(project:, range:)
      warn_api_key
      from, to = range.split('..', 2)
      raise RunError, "bad range #{range.inspect}, expected FROM..TO" if from.to_s.empty? || to.to_s.empty?

      window = "#{project}-commits-#{from[0, 7]}-#{to[0, 7]}"
      path = commit_command_path(project)
      begin
        agents = Agents::Config.commits(YAML.safe_load_file(File.join(project_dir(project), 'project.yaml')))
      rescue Agents::ConfigError => e
        raise RunError, "#{project}/project.yaml: #{e.message}"
      end
      each = !@forced && agents.multi?
      runs = each ? agents.pool.map { |a| agents.solo(a) } : [agents]
      results = runs.map { |cfg| commit_run(project, range, window, path, cfg, each) }
      fails = results.grep(String)
      fails = ['every agent long-limited, batch not reviewed'] if results.all?(:skipped)
      return fail_review(project, window.delete_prefix("#{project}-"), fails.join('; ')) if fails.any?

      fill_commit_people(project)
      say "=== commit review #{project} #{range} done"
      true
    rescue StandardError => e
      msg = e.is_a?(RunError) ? e.message : "#{e.class}: #{e.message} (#{e.backtrace&.first})"
      fail_review(project, 'commits', msg)
    end

    def render(project:, topic:, phase:, route: nil)
      rv = load_review(project, topic, route, use_mode: false)
      idx = rv.phases.index { |p| p.name == phase }
      raise RunError, "phase #{phase} not in route #{rv.route}" unless idx

      Prompt.render(manifest: rv.manifest, phase: rv.phases[idx], ctx: context(rv, idx))
    end

    private

    def project_dir(project)
      File.join(@workspace_dir, project)
    end

    def load_review(project, topic, route, use_mode: true)
      yaml = File.join(project_dir(project), 'project.yaml')
      raise RunError, "project.yaml not found: #{yaml}" unless File.exist?(yaml)

      config = YAML.safe_load_file(yaml) || {}
      family = config.dig('review', 'phases')
      raise RunError, "#{yaml}: review.phases not set" if family.to_s.empty?

      route ||= config.dig('review', 'route') || 'full'
      mpath = File.join(@workspace_dir, '.claude', 'review-phases', family, 'phases.yaml')
      raise RunError, "phase manifest not found: #{mpath}" unless File.exist?(mpath)

      begin
        # route rule of the mode only when the mode runs: not forced, not rendered
        agents = Agents::Config.from_project(config, route: use_mode && !@forced ? route : nil)
      rescue Agents::ConfigError => e
        raise RunError, "#{yaml}: #{e.message}"
      end
      manifest = Manifest.load(mpath)
      meta = File.join(project_dir(project), 'review', topic, 'metadata.json')
      raise RunError, "#{meta} not found" unless File.exist?(meta)

      version = JSON.parse(File.read(meta))['version']
      raise RunError, "version missing in #{meta}" if version.nil?

      prev = FindingsDir.previous_version(project_dir: project_dir(project), topic: topic, version: version)
      Review.new(project: project, topic: topic, version: version, route: route, yaml: yaml,
                 manifest: manifest, phases: manifest.route(route), format: manifest.route(route).first&.format,
                 outdir: File.join(project, 'findings', topic, "v#{version}"), window: "#{project}-#{topic}",
                 prev_dir: prev && File.join(project, prev), agents: agents, refused: [],
                 triage: config.dig('review', 'triage') != false)
    end

    def format2?(rv)
      rv.format == 2
    end

    # carried findings of the previous version, committed before any agent runs;
    # also commits what an earlier run carried but did not commit
    def run_carry(rv)
      config = YAML.safe_load_file(rv.yaml) || {}
      cfg = config.dig('build', 'default_config')
      bin = ->(t) { File.join(@workspace_dir, rv.project, 'builds', t, cfg || 'no-default-config', 'install', 'bin') }
      carry = Carry.new(workspace_dir: @workspace_dir, project: rv.project, topic: rv.topic, version: rv.version,
                        outdir: rv.outdir, prev_dir: rv.prev_dir, pgbin: bin.call(rv.topic),
                        master_pgbin: bin.call('master'), timeout: config.dig('review', 'repro_timeout') || 300,
                        out: @out)
      carry.run unless carry.done?
      paths = %w[rerun.json findings tests].map { |f| File.join(rv.outdir, f) }
      return true if !carry.done? || commit(paths, "review(#{rv.topic}): carry findings (runner)")

      fail_review(rv.project, rv.topic, "could not commit carried findings in #{rv.outdir}")
    rescue StandardError => e
      fail_review(rv.project, rv.topic, "carry: #{e.class}: #{e.message}")
    end

    # false: triage.json not committed; nil: no triage, also for a review begun without one
    # replay: full review, comparable to the original
    def run_triage(rv, usage)
      return drop_triage(rv) if !rv.triage || @replay
      return nil if rv.prev_dir.nil?

      started = @clock.call
      log = File.join(@state_dir, 'logs', "#{rv.window}-v#{rv.version}", '00-triage.jsonl')
      triage = Triage.new(workspace_dir: @workspace_dir, project: rv.project, topic: rv.topic, version: rv.version,
                          outdir: rv.outdir, prev_dir: rv.prev_dir, session: @sessions['claude'],
                          paused: -> { @pauses['claude'].active?(@clock.call) }, log: log, out: @out)
      return nil if !triage.done? && rv.phases.any? { |p| usage.last_status(p.name) }

      begin
        data = triage.run
      rescue StandardError => e
        say "WARNING: triage: #{e.class}: #{e.message}, full review"
        error = "#{e.class}: #{e.message}"
      end
      log_triage(rv, usage, error || data&.dig('fallback'), triage.result, started) if triage.result
      return nil if error
      return data if commit([File.join(rv.outdir, 'triage.json')], "review(#{rv.topic}): triage (runner)")

      fail_review(rv.project, rv.topic, "could not commit #{File.join(rv.outdir, 'triage.json')}")
    rescue StandardError => e
      say "WARNING: triage: #{e.class}: #{e.message}, full review"
      nil
    end

    # a triage.json left from a run with triage on would scope this review
    def drop_triage(rv)
      rel = File.join(rv.outdir, 'triage.json')
      return nil unless File.exist?(File.join(@workspace_dir, rel))

      say "triage off, removing #{rel}"
      FileUtils.rm_f(File.join(@workspace_dir, rel))
      tracked, out = git('ls-files', '--', rel)
      return nil if tracked && out.strip.empty?
      return nil if git('rm', '-q', '--cached', '--', rel).first &&
                    git('commit', '-q', '-m', "review(#{rv.topic}): drop triage (runner)", '--', rel).first

      fail_review(rv.project, rv.topic, "could not commit removal of #{rel}")
    end

    # failure: why triage fell back to a full review, nil when it classified
    def log_triage(rv, usage, failure, result, started)
      phase = CommitPhase.new(Usage::TRIAGE, Triage::MODEL, nil)
      if failure
        log_usage(rv, phase, 'failed', result, agent: 'claude', model: Triage::MODEL)
        usage.fail(phase: phase.name, reason: failure, result: result, started_at: started, agent: 'claude')
      else
        log_usage(rv, phase, 'ok', result, agent: 'claude', model: Triage::MODEL)
        usage.add(phase: phase.name, model: Triage::MODEL, result: result, started_at: started, agent: 'claude')
      end
      usage.write
    end

    # rebase only: previous review files carried, no agent
    def run_identical(rv, usage, prev)
      src = File.join(@workspace_dir, rv.prev_dir)
      dst = File.join(@workspace_dir, rv.outdir)
      say "triage: identical to v#{prev}, no agent"
      unless File.exist?(File.join(dst, 'assessment.md')) || !File.file?(File.join(src, 'assessment.md'))
        File.write(File.join(dst, 'assessment.md'),
                   identical_assessment(File.read(File.join(src, 'assessment.md')), prev))
      end
      %w[02-checks.md 00-overview.md].each do |f|
        FileUtils.cp(File.join(src, f), dst) if File.file?(File.join(src, f)) && !File.exist?(File.join(dst, f))
      end
      design = File.join(src, '01-design-review.md')
      if File.file?(design) && !File.exist?(File.join(dst, '01-design-review.md'))
        File.write(File.join(dst, '01-design-review.md'), carried_design(File.read(design), prev))
      end
      paths = IDENTICAL_FILES.map { |f| File.join(rv.outdir, f) }
      unless commit(paths, "review(#{rv.topic}): identical to v#{prev} (runner)")
        return fail_review(rv.project, rv.topic, "could not commit #{paths.join(', ')}")
      end

      rv.phases.each do |phase|
        next if usage.last_status(phase.name) == 'skipped'

        usage.skip(phase: phase.name, agent: discovery_agent(rv, phase) || rv.agent,
                   reason: "identical to v#{prev}", started_at: @clock.call)
      end
      usage.write
      finish(rv, usage)
    end

    # small change: the review runs on the primary alone, discovery phases recorded as skipped
    def skip_small_discovery(rv, usage, triage)
      why = no_discovery_reason(rv, usage, triage) or return

      discovery = rv.phases.select { |p| discovery?(rv, p) }
      agents = discovery.to_h { |p| [p.name, discovery_agent(rv, p)] }
      rv.phases -= discovery
      say "#{why}: discovery skipped"
      return if usage.last_status(rv.phases.last.name) == 'ok'

      fresh = agents.reject { |name, _| usage.last_status(name) == 'skipped' }
      fresh.each { |name, agent| usage.skip(phase: name, agent: agent, reason: why, started_at: @clock.call) }
      usage.write if fresh.any?
    end

    # nil: discovery runs. A review begun with discovery keeps it.
    def no_discovery_reason(rv, usage, triage)
      list = rv.agents.discovery_on
      return nil unless multi?(rv) && list && rv.prev_dir
      return nil unless format2?(rv) && rv.triage && !@replay
      return nil if usage.discovery_base
      return nil if rv.phases.any? { |p| discovery?(rv, p) && ![nil, 'skipped'].include?(usage.last_status(p.name)) }
      return 'no triage' unless triage
      return 'triage fallback' if triage['fallback']

      "triage #{triage['class']}" unless list.include?(triage['class'])
    end

    def carried_design(text, prev)
      lines = text.lines
      lines.shift if lines.first&.start_with?('Carried from v')
      "Carried from v#{prev}, triage identical: design review not rerun.\n#{lines.join}"
    end

    # note after the first 4 non-empty lines (the header), replacing an older one
    def identical_assessment(text, prev)
      lines = text.lines
      if (old = lines.index { |l| l.start_with?('Unchanged since v') })
        lines.delete_at(old)
        lines.delete_at(old - 1) if old.positive? && lines[old - 1].strip.empty?
        text = lines.join
      end
      seen = 0
      at = lines.index { |l| (seen += 1 unless l.strip.empty?) == 4 }
      note = "Unchanged since v#{prev} (rebase only); findings carried, reproducers rerun.\n"
      return "#{text.chomp}\n\n#{note}" unless at

      lines[at] = "#{lines[at].chomp}\n"
      lines.insert(at + 1, "\n", note)
      lines.join
    end

    def pick_agent(rv, usage)
      return @forced if @forced

      mode = rv.agents.mode
      return mode if Agents::NAMES.include?(mode)
      return rv.agents.primary unless mode == 'alternate'

      now = @clock.call
      prev = rv.prev_dir && (previous_agent(rv.prev_dir) || 'claude')
      Agents.pick_alternate(topic: rv.topic, current: usage&.last_agent, previous: prev, pool: rv.agents.pool,
                            paused: ->(a) { @pauses[a].active?(now) })
    end

    # agent of the last review that ran one; identical versions ran none
    def previous_agent(dir)
      loop do
        agent = Usage.review_agent(File.join(@workspace_dir, dir, 'usage.json'))
        return agent if agent

        t = JSON.parse(File.read(File.join(@workspace_dir, dir, 'triage.json')))
        prev = t['previous']
        cur = File.basename(dir)[/\Av(\d+)\z/, 1]&.to_i
        return nil unless t['class'] == 'identical' && prev.is_a?(Integer) && cur && prev < cur

        dir = File.join(File.dirname(dir), "v#{prev}")
      end
    rescue SystemCallError, JSON::ParserError, NoMethodError, TypeError
      nil
    end

    def agent_desc(rv)
      desc = rv.agents.mode
      desc += ', forced' if @forced
      desc += ", discovery on #{rv.agents.secondaries.join(', ')}" if multi?(rv) && rv.agents.secondaries.any?
      if switchable?(rv)
        now = @clock.call
        paused = Agents::NAMES.select { |a| @pauses[a].active?(now) }
        desc += ", #{paused.join(' and ')} paused" unless paused.empty?
      end
      "agent #{rv.agent} (#{desc})"
    end

    def switchable?(rv)
      !@forced && rv.agents.mode == 'alternate'
    end

    def single_agent?(rv)
      @forced || Agents::NAMES.include?(rv.agents.mode)
    end

    # each: one of several agents reviewing the batch, skipped while long-limited;
    # failure reason, :skipped, or nil when done
    def commit_run(project, range, window, path, agents, each)
      rv = Review.new(project: project, topic: range, version: nil, route: 'commits', window: window,
                      agents: agents, refused: [], skip_long: each)
      rv.agent = pick_agent(rv, nil)
      phase = CommitPhase.new('commits', 'opus', nil)
      return skip_commits(rv, phase) if each && @pauses[rv.agent].long?(@clock.call)

      log = File.join(@state_dir, 'logs', window, each ? "commits-#{rv.agent}.jsonl" : 'commits.jsonl')
      say "=== commit review #{project} #{range}, #{agent_desc(rv)}, model #{rv.agents.model(rv.agent, phase)}"
      _started, result, status, reason = run_past_limit(rv, phase, log) do
        Prompt.render_command(path: path, args: range, agent: rv.agent)
      end
      return skip_commits(rv, phase) if reason == DISCOVERY_SKIP

      reason ||= session_failure(rv.agent, result, status)
      log_usage(rv, phase, reason ? 'failed' : 'ok', result)
      reason && (each ? "#{rv.agent}: #{reason}" : reason)
    end

    def skip_commits(rv, phase)
      t = @pauses[rv.agent].until_time
      say "#{rv.agent} long-limited#{" until #{fmt_time(t)}" if t}, commit review skipped"
      log_usage(rv, phase, 'skipped', nil)
      :skipped
    end

    def commit_command_path(project)
      yaml = File.join(project_dir(project), 'project.yaml')
      raise RunError, "project.yaml not found: #{yaml}" unless File.exist?(yaml)

      command = (YAML.safe_load_file(yaml) || {}).dig('commit_review', 'command')
      raise RunError, "#{yaml}: commit_review.command not set" if command.to_s.empty?

      ns, name = command.split(':', 2)
      raise RunError, "commit_review.command #{command.inspect} is not <ns>:<name>" if name.to_s.empty?

      path = File.join(@workspace_dir, '.claude', 'commands', ns, "#{name}.md")
      raise RunError, "command file not found: #{path}" unless File.exist?(path)

      path
    end

    def session_failure(agent, result, status)
      return "no result event (#{exit_desc(status, agent)})" unless result
      return "#{agent} error (#{result.subtype}): #{result.text[0, 300]}" if result.is_error
      return "#{agent} #{exit_desc(status, agent)}" unless status&.success?

      nil
    end

    def context(rv, idx)
      Context.new(project: rv.project, topic: rv.topic, version: "v#{rv.version}", outdir: rv.outdir,
                  prev_dir: rv.prev_dir, index: idx + 1, total: rv.phases.size, replay: @replay, agent: rv.agent)
    end

    # resume: phase skipped before, or output present and last run of the phase was not cut short;
    # discovery also when the route phase is done; never a discovery whose try is pending: its guard must run
    def skip_reason(rv, phase, outdir_abs, usage)
      if discovery?(rv, phase)
        return nil if pending_discovery(rv, usage) == phase.name

        why = skip_reason(rv, rv.phases.last, outdir_abs, usage)
        return "#{rv.phases.last.name}: #{why}" if why
      end
      return 'skipped earlier' if usage.last_status(phase.name) == 'skipped'
      return 'done earlier' if format2?(rv) && discovery?(rv, phase) && usage.last_status(phase.name) == 'ok'

      if phase.output && File.exist?(File.join(outdir_abs, phase.output)) &&
         !%w[failed limit refused].include?(usage.last_status(phase.name))
        return "#{phase.output} exists"
      end

      'skip_if matched' if phase.skip?(outdir_abs)
    end

    def commit_output(rv, phase)
      if (agent = discovery_agent(rv, phase))
        return commit([discovery_dir(rv, agent)], "review(#{rv.topic}): #{agent} discovery (runner)")
      end
      return true unless phase.output

      commit([File.join(rv.outdir, phase.output)], "review(#{rv.topic}): #{phase.name} output (runner)")
    end

    def run_phase(rv, phase, idx, usage)
      found_by = discovery_agent(rv, phase)
      discovery = !found_by.nil?
      rv.agent = found_by || rv.agents.primary if multi?(rv)
      log = File.join(@state_dir, 'logs', "#{rv.window}-v#{rv.version}", format('%02d-%s.jsonl', idx + 1, phase.name))
      effort = rv.agents.effort(rv.agent, phase)
      say "=== phase #{phase.name} (#{idx + 1} of #{rv.phases.size}), agent #{rv.agent}, " \
          "model #{rv.agents.model(rv.agent, phase)}#{", effort #{effort}" if effort}"
      base = discovery_base(rv, found_by, phase, usage) if discovery
      started, result, status, reason = run_past_limit(rv, phase, log, usage) do
        seed_discussion(rv, found_by) if discovery && @replay
        Prompt.render(manifest: rv.manifest, phase: phase, ctx: phase_context(rv, phase, idx, usage))
      end
      stray = discovery_guard(rv, found_by, base, usage.discovery_dirty.to_a) if discovery
      if [DISCOVERY_SKIP, DISCOVERY_REFUSED].include?(reason) && !stray
        return skip_discovery(rv, phase, usage, refused: reason == DISCOVERY_REFUSED ? result : nil)
      end

      reason = stray || reason || phase_failure(rv, phase, result, status)
      log_usage(rv, phase, reason ? 'failed' : 'ok', result)
      if reason
        usage.fail(phase: phase.name, reason: reason, result: result, started_at: started, agent: rv.agent)
        save_usage(rv, usage)
        fail_review(rv.project, rv.topic, "phase #{phase.name}: #{reason}")
        return false
      end
      usage.discovery_base = nil if discovery
      usage.add(phase: phase.name, model: rv.agents.model(rv.agent, phase), result: result, started_at: started,
                agent: rv.agent)
      usage.write
      @sessions['agy'].forget(result.session_id) if rv.agent == 'agy'
      true
    end

    def phase_failure(rv, phase, result, status)
      reason = session_failure(rv.agent, result, status)
      return reason if reason
      if format2?(rv) && discovery?(rv, phase)
        return commit_output(rv, phase) ? nil : "could not commit #{rv.outdir}"
      end
      return nil unless phase.output

      # the route's output may come from findings-build, which the agent may have failed to run;
      # it writes the summary even for an agent that stopped early, so the assessment marks a finished review
      if format2?(rv)
        return 'assessment.md missing' unless File.file?(File.join(@workspace_dir, rv.outdir, 'assessment.md'))

        run_findings_tool(rv, 'findings-build')
      end
      file = File.join(rv.outdir, phase.output)
      return "output #{file} missing" unless File.exist?(File.join(@workspace_dir, file))

      commit_output(rv, phase) ? nil : "could not commit #{file}"
    end

    def exit_desc(status, agent)
      return "#{agent} did not start" unless status

      status.exited? ? "exit #{status.exitstatus}" : status.to_s
    end

    # usage limit: pause the agent, then switch (alternate) or wait for the reset and re-run;
    # reason set once retries run out. The block gives the prompt for the agent of each try.
    def run_past_limit(rv, phase, log, usage = nil)
      hits = 0
      notified = false
      loop do
        return [@clock.call, nil, nil, DISCOVERY_SKIP] unless multi_pick(rv, phase, usage)

        pause = @pauses[rv.agent]
        started = @clock.call
        result, status, rate_limit = run_session(rv, phase, yield, log, usage)
        if usage && result&.refused?
          return [started, result, status, DISCOVERY_REFUSED] if discovery?(rv, phase)
          next if hand_over_refused(rv, phase, result, started, usage)

          return [started, result, status, nil]
        end
        unless limit_hit?(result, status, rate_limit)
          pause.clear if hits.positive? && pause.by == rv.window
          return [started, result, status, nil]
        end

        hits += 1
        until_t = limit_until(result, rate_limit)
        pause.set(until_t, by: rv.window)
        return [started, result, status, 'usage limit, retries exhausted'] if hits > LIMIT_RETRIES

        log_usage(rv, phase, 'limit', result)
        if usage
          usage.limit(phase: phase.name, model: rv.agents.model(rv.agent, phase), result: result,
                      started_at: started, agent: rv.agent)
          usage.write
        end
        return [started, result, status, DISCOVERY_SKIP] if rv.skip_long && @pauses[rv.agent].long?(@clock.call)
        next if switch_agent(rv) || multi_dropped?(rv, phase, until_t)

        notified ||= notify_long_limit(rv, until_t)
        wait_for_reset(rv, phase, until_t, hits)
      end
    end

    # refused content goes to an agent that has not refused it; false: the mode has none left
    def hand_over_refused(rv, phase, result, started, usage)
      return false unless switchable?(rv) || multi?(rv)

      left = Agents.rotate(rv.agents.pool, rv.agent) - rv.refused - [rv.agent]
      return false if left.empty?

      rv.refused << rv.agent
      log_usage(rv, phase, 'refused', result)
      usage.refuse(phase: phase.name, model: rv.agents.model(rv.agent, phase), result: result, started_at: started,
                   agent: rv.agent, reason: refusal(result))
      usage.write
      return true if multi?(rv)

      now = @clock.call
      nxt = left.find { |a| !@pauses[a].active?(now) } || left.first
      say "#{rv.agent} refused the content, switching to #{nxt}"
      rv.agent = nxt
      true
    end

    def refusal(result)
      "refused: #{result.text[0, 300]}"
    end

    def switch_agent(rv)
      return false unless switchable?(rv)

      now = @clock.call
      nxt = (Agents.rotate(rv.agents.pool, rv.agent) - [rv.agent]).find { |a| !@pauses[a].active?(now) }
      return false unless nxt

      say "usage limit on #{rv.agent}, switching to #{nxt}"
      rv.agent = nxt
      true
    end

    # alternate with all paused: wait for the earliest reset and go on with that agent
    def wait_for_reset(rv, phase, until_t, hits)
      say "#{rv.agent} usage limit in phase #{phase.name}, paused until #{fmt_time(until_t)} " \
          "(retry #{hits}/#{LIMIT_RETRIES})"
      if switchable?(rv)
        other, other_t = (rv.agents.pool - [rv.agent]).filter_map { |a| (t = @pauses[a].until_time) && [a, t] }
                                                      .min_by(&:last)
        if other_t && other_t < until_t
          say "#{other} paused until #{fmt_time(other_t)}, waiting for #{other}"
          rv.agent = other
          until_t = other_t
        end
      end
      @sleeper.call([(until_t - @clock.call).ceil, 0].max)
    end

    def notify_long_limit(rv, until_t)
      return false unless single_agent?(rv) && until_t - @clock.call > Pause::LONG

      notify("LIMIT-#{rv.agent}", "#{rv.agent} usage limit until #{fmt_time(until_t)}")
      true
    end

    def fmt_time(t)
      t.strftime('%Y-%m-%d %H:%M:%S')
    end

    # rejected rate_limit_event, unless the run still ended clean (e.g. carried by overage)
    def limit_hit?(result, status, rate_limit)
      return result&.limit_hit? || false unless rate_limit

      clean = result && !result.is_error && status&.success?
      !clean
    end

    def limit_until(result, rate_limit)
      now = @clock.call
      reset = begin
        rate_limit&.resets_at || (result ? result.limit_reset(now) : now + LIMIT_FALLBACK_WAIT)
      rescue StandardError
        now + LIMIT_FALLBACK_WAIT
      end
      [reset + LIMIT_GRACE, now + LIMIT_MIN_WAIT].max
    end

    def run_session(rv, phase, prompt, log, usage)
      agent = rv.agent
      opts = agent == 'agy' ? { effort_set: rv.agents.effort_set?(agent) } : {}
      ret = @sessions[agent].run(prompt, model: rv.agents.model(agent, phase), effort: rv.agents.effort(agent, phase),
                                         log: log, **opts)
      usage&.set_version(agent, version(agent))
      ret
    rescue SystemCallError => e
      say "ERROR: could not run #{@bins[agent]}: #{e.message}"
      [nil, nil, nil]
    end

    def version(agent)
      @versions[agent] ||= @sessions[agent].version
    end

    # all/both: the route's one phase runs as discovery on each secondary into <outdir>/<agent>/
    # (format 2: into <outdir>), pool order, then as itself on the primary

    def multi?(rv)
      !@forced && rv.agents.multi?
    end

    # agent of a discovery phase, nil for other phases
    def discovery_agent(rv, phase)
      phase.name.delete_prefix(DISCOVERY) if multi?(rv) && phase.name.start_with?(DISCOVERY)
    end

    def discovery?(rv, phase)
      !discovery_agent(rv, phase).nil?
    end

    def discovery_dir(rv, agent)
      format2?(rv) ? rv.outdir : File.join(rv.outdir, agent)
    end

    def multi_phases(rv)
      raise RunError, "review.agent #{rv.agents.mode} needs a one-phase route" unless rv.phases.size == 1

      ph = rv.phases.first
      rv.agents.secondaries.map do |a|
        Phase.new(**ph.to_h.merge(name: "#{DISCOVERY}#{a}", output: format2?(rv) ? nil : "#{a}/#{DISCOVERY_OUTPUT}"))
      end + [ph]
    end

    # each session runs the whole one-phase prompt, so the header says 1 of 1
    def phase_context(rv, phase, idx, usage)
      ctx = context(rv, idx)
      return ctx unless multi?(rv)

      ctx.index = ctx.total = 1
      if (agent = discovery_agent(rv, phase))
        ctx.outdir = discovery_dir(rv, agent)
        ctx.note = format2?(rv) ? Prompt::DISCOVERY_NOTE_V2 : Prompt::DISCOVERY_NOTE
      elsif format2?(rv)
        ctx.note = Prompt.primary_note_v2(discovered_agents(rv, usage))
      elsif (dirs = discovered_dirs(rv, usage)).any?
        ctx.note = Prompt.primary_note(dirs)
      end
      ctx
    end

    # finished discoveries of the other agents, fed to the review
    def discovered_dirs(rv, usage)
      rv.agents.secondaries.filter_map do |a|
        next if a == rv.agent || usage.last_status("#{DISCOVERY}#{a}") == 'skipped'

        dir = discovery_dir(rv, a)
        dir if File.exist?(File.join(@workspace_dir, dir, DISCOVERY_OUTPUT))
      end
    end

    def discovered_agents(rv, usage)
      rv.agents.secondaries.select { |a| a != rv.agent && usage.last_status("#{DISCOVERY}#{a}") == 'ok' }
    end

    # sets the agent before each try; false: skip the discovery, its agent is dropped.
    # The review runs on the primary unless it is dropped, then on the first other pool agent
    # that is not; all dropped: wait for the earliest reset.
    def multi_pick(rv, phase, usage)
      return true unless multi?(rv)

      now = @clock.call
      return !dropped?(rv, rv.agent, now) if discovery?(rv, phase)

      primary = rv.agents.primary
      order = [primary] + rv.agents.secondaries - rv.refused
      agent = order.find { |a| !dropped?(rv, a, now) } || wait_for_earliest(order, now)
      if agent != primary && rv.agent != agent
        why = if rv.refused.include?(primary) then 'refused the content'
              else @pauses[primary].long?(now) ? 'long-limited' : 'limited'
              end
        say "primary #{primary} #{why}, review runs on #{agent}"
        usage.degraded!
      end
      rv.agent = agent
      true
    end

    def dropped?(rv, agent, now)
      states = rv.agents.pool.to_h { |a| [a, @pauses[a].state(now)] }
      Agents.dropped?(agent, rv.agents.pool, states, rv.agents.max_paused)
    end

    # not waited out: multi_pick degrades on the next try
    def multi_dropped?(rv, phase, until_t)
      return false unless multi?(rv) && dropped?(rv, rv.agent, @clock.call)

      say "#{rv.agent} usage limit in phase #{phase.name}, paused until #{fmt_time(until_t)}"
      true
    end

    def wait_for_earliest(agents, now)
      agent, t = agents.map { |a| [a, @pauses[a].until_time || now] }.min_by(&:last)
      say "#{agents.join(' and ')} paused, waiting for #{agent} until #{fmt_time(t)}"
      @sleeper.call([(t - now).ceil, 0].max)
      agent
    end

    # refused: the refused result, nil for a long limit
    def skip_discovery(rv, phase, usage, refused: nil)
      if refused
        say "#{rv.agent} refused the content, discovery skipped"
        log_usage(rv, phase, 'refused', refused)
      else
        long = @pauses[rv.agent].long?(@clock.call)
        t = @pauses[rv.agent].until_time
        say "#{rv.agent} #{long ? 'long-limited' : 'limited'}#{" until #{fmt_time(t)}" if t}, discovery skipped"
        reason = long ? DISCOVERY_SKIP : DISCOVERY_SKIP_SHORT
      end
      usage.skip(phase: phase.name, agent: rv.agent, reason: refused ? refusal(refused) : reason,
                 started_at: @clock.call, result: refused)
      usage.discovery_base = nil
      usage.degraded!
      usage.write
      return true if commit_output(rv, phase)

      fail_review(rv.project, rv.topic, "could not commit #{discovery_dir(rv, rv.agent)}")
    end

    # replay: the discussion as of the original review, where discovery looks for it
    def seed_discussion(rv, agent)
      src = File.join(@workspace_dir, rv.outdir, 'discussion.txt')
      dst = File.join(@workspace_dir, discovery_dir(rv, agent), 'discussion.txt')
      return if !File.file?(src) || File.exist?(dst)

      FileUtils.mkdir_p(File.dirname(dst))
      FileUtils.cp(src, dst)
    end

    # kept in usage.json until discovery is done, so a resumed discovery still sees
    # strays committed by an earlier try; so are the paths dirty before the first try
    def discovery_base(rv, agent, phase, usage)
      own = pending_discovery(rv, usage) == phase.name
      base = own ? usage.discovery_base : nil
      if base && !git('cat-file', '-e', "#{base}^{commit}").first
        say "WARNING: discovery base #{base[0, 12]} not in history, guard starts from HEAD"
        base = nil
      end
      unless own
        dirty = dirty_paths(rv)
        raise RunError, 'git status failed' unless dirty

        usage.discovery_dirty = outside_discovery(rv, agent, dirty)
      end
      usage.discovery_base = base || head
      usage.discovery_phase = phase.name
      usage.write
      usage.discovery_base
    end

    # discovery phase with a try pending; a base without an owner (older usage.json) is the first discovery's
    def pending_discovery(rv, usage)
      return nil unless usage.discovery_base

      usage.discovery_phase || rv.phases.find { |p| discovery?(rv, p) }&.name
    end

    # runs on every discovery exit: changes under outdir since base (committed, staged, untracked)
    # outside the discovery subdir; no revert, the agent may have committed them
    def discovery_guard(rv, agent, base, dirty_before)
      return findings_guard(rv, base, dirty_before) if format2?(rv)

      ok, committed = git('diff', '--name-only', '--no-renames', '-z', base, 'HEAD', '--', rv.outdir,
                          stdout_only: true)
      status = dirty_paths(rv)
      return 'discovery guard: git failed' unless ok && status

      stray = outside_discovery(rv, agent, committed.split("\0") + status) - dirty_before
      "discovery wrote outside #{discovery_dir(rv, agent)}: #{stray.join(', ')}" unless stray.empty?
    end

    # format 2: only added files matching DISCOVERY_ADDS, tests only of findings new since base;
    # any change to a file present at base is stray
    def findings_guard(rv, base, dirty_before)
      ok, diff = git('diff', '--name-status', '--no-renames', '-z', base, 'HEAD', '--', rv.outdir, stdout_only: true)
      st_ok, status = git('status', '--porcelain', '--no-renames', '-z', '--untracked-files=all', '--', rv.outdir,
                          stdout_only: true)
      ls_ok, tree = git('ls-tree', '--name-only', '-z', base, '--', "#{rv.outdir}/findings/", stdout_only: true)
      return 'discovery guard: git failed' unless ok && st_ok && ls_ok

      existing = tree.split("\0") + dirty_before
      added = diff.split("\0").each_slice(2).to_h { |st, path| [path, st == 'A'] }
      status.split("\0").each { |e| added[e[3..]] = e.start_with?('??', 'A') unless added.key?(e[3..]) }
      stray = added.reject { |path, add| add && discovery_add?(rv, path, existing) }.keys
      stray = (outside_discovery(rv, nil, stray) - dirty_before).sort
      "discovery modified or wrote outside findings: #{stray.join(', ')}" unless stray.empty?
    end

    def discovery_add?(rv, path, existing)
      rel = path.delete_prefix("#{rv.outdir}/")
      return false unless rel.match?(DISCOVERY_ADDS)

      id = rel[%r{\Atests/(F\d+)(?:\.sh|/)}, 1]
      id.nil? || !existing.include?(File.join(rv.outdir, 'findings', "#{id}.md"))
    end

    # staged, modified or untracked under outdir; false when git fails
    def dirty_paths(rv)
      ok, status = git('status', '--porcelain', '--no-renames', '-z', '--untracked-files=all', '--', rv.outdir,
                       stdout_only: true)
      ok && status.split("\0").map { |e| e[3..] }
    end

    # agent nil or format 2: all paths but the exempt ones
    def outside_discovery(rv, agent, paths)
      own = "#{discovery_dir(rv, agent)}/" if agent && !format2?(rv)
      exempt = %w[metadata.json usage.json].map { |f| File.join(rv.outdir, f) }
      paths.uniq.reject { |f| (own && f.start_with?(own)) || exempt.include?(f) }
    end

    def head
      ok, out = git('rev-parse', 'HEAD', stdout_only: true)
      raise RunError, 'git rev-parse HEAD failed' unless ok

      out.strip
    end

    def finish(rv, usage)
      run_findings_tool(rv, 'findings-build') if format2?(rv)
      run_findings_tool(rv, 'findings-metadata')
      return fail_review(rv.project, rv.topic, 'could not commit usage.json') unless save_usage(rv, usage, done: true)

      say "=== review #{rv.project}/#{rv.topic} done"
      true
    end

    # usage.json only when this run recorded a phase: a re-run of a finished review leaves none behind
    # done: the review finished; findings.json (rewritten by findings-metadata) is committed only then,
    # format 2 also the review files the agent left uncommitted
    def save_usage(rv, usage, done: false)
      meta = File.join(rv.outdir, 'metadata.json')
      paths = [meta]
      paths << File.join(rv.outdir, 'findings.json') if done
      if done && format2?(rv)
        paths += %w[05-summary.md findings tests assessment.md 02-checks.md 00-overview.md 01-design-review.md].map do |f|
          File.join(rv.outdir, f)
        end
      end
      return commit(paths, "review(#{rv.topic}): update metadata") unless usage.changed?

      usage.write
      commit([File.join(rv.outdir, 'usage.json')] + paths, "review(#{rv.topic}): add usage")
    end

    def run_findings_tool(rv, name)
      out, st = Open3.capture2e(File.join(@base_dir, 'bin', name), '--project', rv.yaml, rv.topic)
      out.each_line { |l| @out.print "  #{l}" }
      say "WARNING: #{name} failed (continuing)" unless st.success?
    rescue SystemCallError => e
      say "WARNING: #{name}: #{e.message}"
    end

    def fill_commit_people(project)
      yaml = File.join(project_dir(project), 'project.yaml')
      out, st = Open3.capture2e(File.join(@base_dir, 'bin', 'findings-metadata'), '--commit-people', '--project', yaml)
      out.each_line { |l| @out.print "  #{l}" }
      return say 'WARNING: findings-metadata --commit-people failed (continuing)' unless st.success?

      prefix = "#{@workspace_dir}/"
      paths = out.scan(/^findings-metadata: wrote (.+)$/).flatten.select { |p| p.start_with?(prefix) }
      commit(paths.map { |p| p.delete_prefix(prefix) }, 'review(commits): people (runner)')
    rescue StandardError => e
      say "WARNING: findings-metadata --commit-people: #{e.message}"
    end

    def log_usage(rv, phase, status, result, agent: rv.agent, model: rv.agents.model(agent, phase))
      Usage.append_log(File.join(@state_dir, 'usage.log'), {
                         'time' => @clock.call.iso8601, 'project' => rv.project, 'topic' => rv.topic,
                         'version' => rv.version, 'route' => rv.route, 'phase' => phase.name, 'agent' => agent,
                         'model' => model, 'effort' => result.respond_to?(:effort) ? result.effort : nil,
                         'status' => status, 'cost_usd' => Usage.cost(result, agent),
                         'tokens' => result&.tokens || Usage::TOKEN_KEYS.to_h { |k| [k, 0] },
                         'reasoning_tokens' => result.respond_to?(:extra) ? result.extra['reasoning_tokens'] : nil
                       })
    end

    # paths relative to the workspace; commits only these paths, other staged changes stay staged
    def commit(paths, msg)
      paths = paths.select { |p| File.exist?(File.join(@workspace_dir, p)) }
      return true if paths.empty?

      return true if clean?(paths)
      return true if git('add', '--', *paths).first && git('commit', '-q', '-m', msg, '--', *paths).first
      return false unless clean?(paths)

      say "#{paths.join(', ')} committed by another session"
      true
    end

    def clean?(paths)
      ok, out = git('status', '--porcelain', '--', *paths)
      ok && out.strip.empty?
    end

    # stdout_only: output without stderr, so a git warning never reads as a path
    def git(*args, stdout_only: false)
      tries = 0
      loop do
        out, err, st = Open3.capture3('git', *args, chdir: @workspace_dir)
        return [true, stdout_only ? out : out + err] if st.success?

        out += err

        if out.include?('index.lock') && tries < GIT_RETRIES
          tries += 1
          say "git #{args.first}: index.lock held, retry #{tries}/#{GIT_RETRIES}"
          @sleeper.call(GIT_RETRY_WAIT)
          next
        end
        say "ERROR: git #{args.first} failed: #{out.strip}"
        return [false, out]
      end
    end

    def warn_api_key
      say API_KEY_WARNING unless ENV['ANTHROPIC_API_KEY'].to_s.empty?
    end

    def warn_agent_keys(rv)
      (@forced ? [@forced] : rv.agents.pool).each do |agent|
        keys, msg = KEY_WARNINGS[agent]
        say msg if keys&.any? { |k| !ENV[k].to_s.empty? }
      end
    end

    def fail_review(project, topic, msg)
      say "FAILED: #{msg}"
      notify("FAIL-#{project}-#{topic}", msg)
      false
    end

    def notify(window, msg)
      return if ENV['TMUX'].to_s.empty?

      system('tmux', 'new-window', '-d', '-n', window, "echo #{Shellwords.escape(msg)}; read")
    end

    def say(msg)
      @out.puts "[#{@clock.call.strftime('%H:%M:%S')}] #{msg}"
    end
  end
end
