require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'json'
require 'open3'
require 'stringio'
require 'yaml'
require 'digest'

require_relative '../../lib/review_run/runner'
require_relative '../../lib/review_run/finding'

class RunnerTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  FAKE = File.join(ROOT, 'test', 'fixtures', 'review_run', 'fake-claude')
  FAKE_CODEX = File.join(ROOT, 'test', 'fixtures', 'review_run', 'fake-codex')
  FAKE_AGY = File.join(ROOT, 'test', 'fixtures', 'review_run', 'fake-agy')
  CLI = File.join(ROOT, 'bin', 'review-run')
  ENV_KEYS = %w[FAKE_CLAUDE_PLAN FAKE_CLAUDE_CALLS REVIEW_DONE_FILE ANTHROPIC_API_KEY OPENAI_API_KEY CODEX_API_KEY
                GEMINI_API_KEY FAKE_AGY_USAGE FAKE_AGY_CLEANED TMUX REVIEW_BIN STUB_COMMIT_PEOPLE].freeze
  API_WARNING = 'WARNING: ANTHROPIC_API_KEY is set; claude -p will bill the API key'.freeze
  OUT_REL = 'p/findings/t1/v2'.freeze

  PHASES = [
    { 'name' => 'a', 'prompt' => '01-a.md', 'output' => 'a.md' },
    { 'name' => 'b', 'prompt' => '02-b.md', 'output' => 'b.md', 'model' => 'sonnet', 'effort' => 'high' },
    { 'name' => 'c', 'prompt' => '03-c.md', 'output' => 'c.md' }
  ].freeze

  def setup
    @saved_env = ENV_KEYS.to_h { |k| [k, ENV[k]] }
    ENV_KEYS.each { |k| ENV.delete(k) }
    @root = Dir.mktmpdir
    @base = File.join(@root, 'base')
    @ws = File.join(@root, 'ws')
    @state = File.join(@root, 'state')
    @calls_file = File.join(@root, 'calls.jsonl')
    ENV['FAKE_CLAUDE_CALLS'] = @calls_file
    @slept = []
    build_base
    build_workspace
    plan(default_plan)
  end

  def teardown
    FileUtils.rm_rf(@root)
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  def build_base
    FileUtils.mkdir_p(File.join(@base, 'bin'))
    stub = File.join(@base, 'bin', 'findings-metadata')
    File.write(stub, <<~RB)
      #!/usr/bin/env ruby
      require 'json'
      require 'fileutils'
      if ARGV.include?('--commit-people')
        exit 0 unless ENV['STUB_COMMIT_PEOPLE'] == '1'
        dir = File.join(File.dirname(ARGV[ARGV.index('--project') + 1]), 'findings', 'c1', 'v1')
        FileUtils.mkdir_p(dir)
        File.write(File.join(dir, 'metadata.json'), JSON.generate('authors' => []) + "\\n")
        puts "findings-metadata: wrote \#{File.join(dir, 'metadata.json')}"
        puts "findings-metadata: wrote /elsewhere/metadata.json"
        exit 0
      end
      dir = File.join(File.dirname(ARGV[1]), 'findings', ARGV[2], 'v2')
      File.write(File.join(dir, 'metadata.json'), JSON.generate('stub' => true) + "\\n")
    RB
    File.chmod(0o755, stub)
    build = File.join(@base, 'bin', 'findings-build')
    File.write(build, <<~RB)
      #!/usr/bin/env ruby
      dir = File.join(File.dirname(ARGV[1]), 'findings', ARGV[2], 'v2')
      File.write(File.join(dir, '05-summary.md'), "built\\n")
    RB
    File.chmod(0o755, build)
  end

  def build_workspace
    FileUtils.mkdir_p([File.join(@ws, 'p', 'review', 't1'), @state])
    File.write(File.join(@ws, 'p', 'project.yaml'), "name: p\nreview:\n  phases: p\n")
    File.write(File.join(@ws, 'p', 'review', 't1', 'metadata.json'), JSON.generate('version' => 2))
    File.write(File.join(@ws, '.gitignore'), "p/review/\np/current-reviews/\n")
    write_manifest(PHASES)
    git('init', '-q', '-b', 'main')
    git('config', 'user.email', 'test@example.com')
    git('config', 'user.name', 'test')
    git('config', 'commit.gpgsign', 'false')
    git('add', '-A')
    git('commit', '-q', '-m', 'init')
  end

  def write_manifest(phases, route: 'full')
    dir = File.join(@ws, '.claude', 'review-phases', 'p')
    FileUtils.mkdir_p(dir)
    phases.each { |ph| File.write(File.join(dir, ph['prompt']), "Do #{ph['name']} for $ARGUMENTS into $OUTDIR\n") }
    File.write(File.join(dir, 'phases.yaml'), YAML.dump('default_model' => 'opus', 'routes' => { route => phases }))
  end

  def default_plan
    %w[a b c].to_h { |n| [n, { 'write' => ["#{n}.md"] }] }
  end

  def plan(h)
    path = File.join(@root, 'plan.json')
    File.write(path, JSON.generate(h))
    ENV['FAKE_CLAUDE_PLAN'] = path
  end

  def git(*args)
    out, st = Open3.capture2e('git', *args, chdir: @ws)
    raise "git #{args.join(' ')}: #{out}" unless st.success?
    out
  end

  def runner(sleeper: ->(s) { @slept << s }, clock: -> { Time.now }, **opts)
    @out = StringIO.new
    ReviewRun::Runner.new(base_dir: @base, workspace_dir: @ws, state_dir: @state,
                          claude_bin: FAKE, codex_bin: FAKE_CODEX, agy_bin: FAKE_AGY, out: @out, sleeper: sleeper,
                          clock: clock, **opts)
  end

  def project_yaml(review)
    File.write(File.join(@ws, 'p', 'project.yaml'),
               YAML.dump('name' => 'p', 'review' => { 'phases' => 'p' }.merge(review)))
    git('add', 'p/project.yaml')
    git('commit', '-q', '-m', 'project.yaml')
  end

  # previous reviewed version v1; agent nil: no usage.json
  def prev_usage(agent)
    dir = File.join(@ws, 'p', 'findings', 't1', 'v1')
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, '05-summary.md'), "x\n")
    path = File.join(dir, 'usage.json')
    if agent
      File.write(path, JSON.generate('phases' => [{ 'phase' => 'a', 'agent' => agent, 'status' => 'ok' }]))
    else
      FileUtils.rm_f(path)
    end
    git('add', '-A', '--', 'p/findings/t1/v1')
    git('commit', '-q', '--allow-empty', '-m', 'prev')
  end

  def run_topic(**kw)
    r = runner(**kw)
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    ok
  end

  def output
    @out.string
  end

  def calls
    File.exist?(@calls_file) ? File.readlines(@calls_file).map { |l| JSON.parse(l) } : []
  end

  def outdir(*f)
    File.join(@ws, OUT_REL, *f)
  end

  def usage
    JSON.parse(File.read(outdir('usage.json')))
  end

  def usage_log
    path = File.join(@state, 'usage.log')
    File.exist?(path) ? File.readlines(path).map { |l| JSON.parse(l) } : []
  end

  def dirty(path)
    git('status', '--porcelain', '--', path)
  end

  def test_runs_all_phases_and_commits_usage
    assert run_topic, output
    assert_equal %w[a b c], calls.map { |c| c['phase'] }
    %w[a.md b.md c.md].each { |f| assert File.exist?(outdir(f)), f }

    a, b = calls
    assert_equal OUT_REL, a['outdir']
    assert_equal File.realpath(@ws), File.realpath(a['cwd'])
    %w[-p --dangerously-skip-permissions --verbose].each { |f| assert_includes a['argv'], f }
    assert_equal %w[--disallowedTools AskUserQuestion], a['argv'][a['argv'].index('--disallowedTools'), 2]
    assert_equal %w[--output-format stream-json], a['argv'][a['argv'].index('--output-format'), 2]
    assert_equal %w[--model opus], a['argv'][a['argv'].index('--model'), 2]
    refute_includes a['argv'], '--effort'
    assert_equal %w[--model sonnet --effort high], b['argv'][b['argv'].index('--model'), 4]

    u = usage
    assert_equal %w[a b c], u['phases'].map { |p| p['phase'] }
    assert_equal %w[ok ok ok], u['phases'].map { |p| p['status'] }
    assert_equal %w[opus sonnet opus], u['phases'].map { |p| p['model'] }
    assert_equal [nil, 'high', nil], u['phases'].map { |p| p['effort'] }
    assert_equal 'full', u['route']
    assert_equal '9.9.9', u['claude_version']
    assert_in_delta 1.5, u['total']['cost_usd']

    assert_equal 'review(t1): add usage', git('log', '-1', '--format=%s').strip
    assert_equal '', dirty('p/findings')
    assert_equal ["#{OUT_REL}/metadata.json", "#{OUT_REL}/usage.json"],
                 git('ls-files', "#{OUT_REL}/usage.json", "#{OUT_REL}/metadata.json").lines.map(&:strip).sort

    log = usage_log
    assert_equal 3, log.size
    assert_equal %w[time project topic version route phase agent model effort status cost_usd tokens
                    reasoning_tokens].sort, log[0].keys.sort
    assert_equal [nil, 'high', nil], log.map { |l| l['effort'] }
    assert_equal ['p', 't1', 2, 'full', 'a', 'opus', 'ok'],
                 log[0].values_at('project', 'topic', 'version', 'route', 'phase', 'model', 'status')
    assert_in_delta 0.5, log[0]['cost_usd']
    assert_equal 20, log[0]['tokens']['output']

    raw = File.join(@state, 'logs', 'p-t1-v2', '02-b.jsonl')
    assert File.exist?(raw)
    assert(File.readlines(raw).any? { |l| l.include?('"type":"result"') })
    assert_includes output, '== result: success'
    assert_includes output, '-> Write:'
    refute_includes output, API_WARNING
  end

  def test_resume_skips_phases_with_output
    FileUtils.mkdir_p(outdir)
    File.write(outdir('a.md'), "done\n")
    assert run_topic, output
    assert_equal %w[b c], calls.map { |c| c['phase'] }
    assert_equal %w[b c], usage['phases'].map { |p| p['phase'] }
    assert_equal '', dirty("#{OUT_REL}/a.md")
    assert_includes git('log', '--format=%s'), 'review(t1): a output (runner)'
  end

  def test_resume_reruns_phase_interrupted_by_limit
    FileUtils.mkdir_p(outdir)
    File.write(outdir('a.md'), "partial\n")
    File.write(outdir('usage.json'), JSON.generate('phases' => [
                                                     { 'phase' => 'a', 'status' => 'limit', 'cost_usd' => 0.1, 'duration_ms' => 1,
                                                       'tokens' => { 'input' => 1, 'output' => 1, 'cache_read' => 0, 'cache_write' => 0 } }
                                                   ]))
    assert run_topic, output
    assert_equal %w[a b c], calls.map { |c| c['phase'] }
    assert_equal %w[limit ok ok ok], usage['phases'].map { |p| p['status'] }
  end

  def test_finished_review_without_usage_creates_none
    FileUtils.mkdir_p(outdir)
    %w[a.md b.md c.md].each { |f| File.write(outdir(f), "done\n") }
    git('add', '-f', OUT_REL)
    git('commit', '-q', '-m', 'old review')
    assert run_topic, output
    assert_empty calls
    refute File.exist?(outdir('usage.json'))
    assert_empty git('ls-files', "#{OUT_REL}/usage.json")
    refute_includes git('log', '--format=%s'), 'review(t1): add usage'
  end

  def test_commit_done_by_other_session_counts_as_success
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'commit' => false }))
    r = runner
    ws = @ws
    r.define_singleton_method(:git) do |*args|
      return super(*args) unless args.first == 'commit'

      Open3.capture2e('git', 'commit', '-q', '-m', 'other session', '--', *args.drop_while { |a| a != '--' }.drop(1),
                      chdir: ws)
      [false, 'nothing added to commit']
    end
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    assert ok, output
    assert_equal %w[a b c], calls.map { |c| c['phase'] }
    assert_includes git('log', '--format=%s'), 'other session'
    assert_equal '', dirty('p/findings')
  end

  def test_commit_failure_with_dirty_path_still_fails
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'commit' => false }))
    r = runner
    r.define_singleton_method(:git) do |*args|
      args.first == 'commit' ? [false, 'hook rejected'] : super(*args)
    end
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    refute ok
    assert_match(/FAILED: phase a: could not commit .*a\.md/, output)
  end

  def test_missing_output_fails_and_stops
    plan(default_plan.merge('b' => { 'write' => [] }))
    refute run_topic
    assert_equal %w[a b], calls.map { |c| c['phase'] }
    refute File.exist?(outdir('c.md'))
    a, b = usage['phases']
    assert_equal 'ok', a['status']
    assert_equal 'failed', b['status']
    assert_match(/b\.md/, b['reason'])
    assert_equal %w[ok failed], usage_log.map { |l| l['status'] }
    assert_equal '', dirty("#{OUT_REL}/usage.json")
    assert_match(/FAIL/, output)

    plan(default_plan)
    assert run_topic, output
    assert_equal %w[a b b c], calls.map { |c| c['phase'] }
    assert_equal %w[ok failed ok ok], usage['phases'].map { |p| p['status'] }
  end

  def test_no_result_event_fails
    plan(default_plan.merge('b' => { 'write' => ['b.md'], 'no_result' => true }))
    refute run_topic
    assert_equal %w[a b], calls.map { |c| c['phase'] }
    b = usage['phases'].last
    assert_equal 'failed', b['status']
    assert_match(/no result/, b['reason'])

    plan(default_plan)
    assert run_topic, output
    assert_equal %w[a b b c], calls.map { |c| c['phase'] }
    assert_equal %w[ok failed ok ok], usage['phases'].map { |p| p['status'] }
  end

  def test_nonzero_exit_fails
    plan(default_plan.merge('b' => { 'write' => ['b.md'], 'exit' => 3 }))
    refute run_topic
    assert_equal %w[a b], calls.map { |c| c['phase'] }
    b = usage['phases'].last
    assert_match(/exit 3/, b['reason'])
    assert_in_delta 0.5, b['cost_usd']
  end

  def test_noise_on_stream_is_logged_raw
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'noise' => true }))
    assert run_topic, output
    assert_includes output, 'fake-claude: stderr noise'
    assert_includes File.read(File.join(@state, 'logs', 'p-t1-v2', '01-a.jsonl')), 'fake-claude: stderr noise'
  end

  def test_uncommitted_output_committed_by_runner
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'commit' => false }))
    assert run_topic, output
    assert_includes git('log', '--format=%s'), 'review(t1): a output (runner)'
    assert_equal '', dirty("#{OUT_REL}/a.md")
  end

  def test_child_env_has_no_done_file
    ENV['REVIEW_DONE_FILE'] = File.join(@root, 'done')
    assert run_topic, output
    assert_equal [false, false, false], calls.map { |c| c['done_file_env'] }
    env = { 'REVIEW_RUN' => '1', 'REVIEW_BIN' => File.join(@base, 'bin'),
            'CLAUDE_CODE_DISABLE_BACKGROUND_TASKS' => '1' }
    assert_equal [env] * 3, calls.map { |c| c['env'] }
    refute File.exist?(File.join(@root, 'done'))
  end

  def test_review_bin_reaches_codex_and_agy
    both_setup('agent' => 'all')
    assert run_topic, output
    assert_equal %w[codex agy claude], calls.map { |c| c['agent'] }
    assert_equal [File.join(@base, 'bin')] * 3, calls.map { |c| c['env']['REVIEW_BIN'] }
  end

  def test_replay_flag_reaches_prompt
    assert run_topic(replay: true), output
    assert_equal [true, true, true], calls.map { |c| c['replay_note'] }
  end

  def test_no_replay_note_by_default
    assert run_topic, output
    assert_equal [false, false, false], calls.map { |c| c['replay_note'] }
  end

  def test_skip_if_skips_phase
    phases = PHASES.dup
    phases[2] = phases[2].merge('skip_if' => { 'file' => 'flag.md', 'match' => '^skip' })
    write_manifest(phases)
    FileUtils.mkdir_p(outdir)
    File.write(outdir('flag.md'), "skip\n")
    assert run_topic, output
    assert_equal %w[a b], calls.map { |c| c['phase'] }
    assert_equal %w[a b], usage['phases'].map { |p| p['phase'] }
  end

  def test_git_lock_retried
    plan(%w[a b c].to_h { |n| [n, { 'write' => ["#{n}.md"], 'commit' => false }] })
    lock = File.join(@ws, '.git', 'index.lock')
    File.write(lock, '')
    ok = run_topic(sleeper: lambda { |s|
      @slept << s
      FileUtils.rm_f(lock)
    })
    assert ok, output
    assert_equal [2], @slept
    assert_equal %w[a b c], calls.map { |c| c['phase'] }
    assert_equal '', dirty('p/findings')
  end

  def test_git_lock_gives_up
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'commit' => false }))
    lock = File.join(@ws, '.git', 'index.lock')
    File.write(lock, '')
    refute run_topic
    assert_equal %w[a], calls.map { |c| c['phase'] }
    assert(@slept.all? { |s| s == 2 })
    assert_includes output, 'retry 5/5'
    refute_includes output, 'retry 6/'
    assert_match(/FAILED: phase a: could not commit .*a\.md/, output)

    FileUtils.rm_f(lock)
    assert run_topic, output
    assert_equal %w[a a b c], calls.map { |c| c['phase'] }
    assert_equal '', dirty("#{OUT_REL}/a.md")
    assert_equal '', dirty('p/findings')
  end

  LIMIT_EPOCH = 1_800_000_000
  DOT = "\u00b7".freeze
  LIMIT_TEXT = "You've hit your 5-hour limit #{DOT} resets 3pm (Europe/Budapest)".freeze
  LIMIT_EVENT = { 'status' => 'rejected', 'resetsAt' => LIMIT_EPOCH, 'rateLimitType' => 'five_hour' }.freeze
  NOW = Time.at(LIMIT_EPOCH - 1000)

  def pause_file
    File.join(@state, 'paused')
  end

  def limit_plan(step)
    plan(default_plan.merge('b' => { 'write' => ['b.md'], 'limit_text' => LIMIT_TEXT,
                                     'limit_event' => LIMIT_EVENT }.merge(step)))
  end

  def test_limit_hit_pauses_and_retries
    limit_plan('limit_first' => true)
    seen = []
    ok = run_topic(clock: -> { NOW }, sleeper: lambda { |s|
      @slept << s
      seen << JSON.parse(File.read(pause_file))
    })
    assert ok, output
    assert_equal %w[a b b c], calls.map { |c| c['phase'] }
    assert_equal [1120], @slept
    assert_equal [{ 'until' => Time.at(LIMIT_EPOCH + 120).iso8601, 'by' => 'p-t1' }], seen
    refute File.exist?(pause_file)
    assert_equal %w[a b b c], usage['phases'].map { |p| p['phase'] }
    assert_equal %w[ok limit ok ok], usage['phases'].map { |p| p['status'] }
    lim = usage['phases'][1]
    assert_equal 'sonnet', lim['model']
    assert_in_delta 0.01, lim['cost_usd']
    assert_equal 2, lim['tokens']['output']
    assert_in_delta 1.51, usage['total']['cost_usd']
    assert_equal %w[ok limit ok ok], usage_log.map { |l| l['status'] }
    assert_match(%r{usage limit in phase b, paused until .* \(retry 1/5\)}, output)
  end

  def test_limit_retries_exhausted_fails_phase
    limit_plan('limit_times' => 6)
    refute run_topic(clock: -> { NOW })
    assert_equal %w[a b b b b b b], calls.map { |c| c['phase'] }
    assert_equal [1120] * 5, @slept
    a, *lims, b = usage['phases']
    assert_equal 'ok', a['status']
    assert_equal %w[limit] * 5, lims.map { |l| l['status'] }
    assert_equal ['failed', 'usage limit, retries exhausted'], b.values_at('status', 'reason')
    assert_equal %w[ok limit limit limit limit limit failed], usage_log.map { |l| l['status'] }
    assert_equal Time.at(LIMIT_EPOCH + 120).iso8601, JSON.parse(File.read(pause_file))['until']
    assert_includes output, 'FAILED: phase b: usage limit, retries exhausted'
    refute File.exist?(outdir('c.md'))
  end

  RANGE = 'abcdef1234567..1234567abcdef'.freeze

  def setup_commits
    File.write(File.join(@ws, 'p', 'project.yaml'), "name: p\nreview:\n  phases: p\ncommit_review:\n  command: ns:rev\n")
    dir = File.join(@ws, '.claude', 'commands', 'ns')
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, 'rev.md'), "---\ndescription: x\n---\nReview $ARGUMENTS now\n")
  end

  def run_commits(**kw)
    r = runner(**kw)
    ok = nil
    capture_io { ok = r.run_commits(project: 'p', range: RANGE) }
    ok
  end

  def test_commits_mode_logs_usage_only
    setup_commits
    assert run_commits, output
    assert_equal %w[commits], calls.map { |c| c['phase'] }
    assert_includes calls.first['argv'], 'opus'
    assert_equal 1, usage_log.size
    e = usage_log.first
    assert_equal ['p', RANGE, nil, 'commits', 'commits', 'opus', 'ok', 0.5],
                 e.values_at('project', 'topic', 'version', 'route', 'phase', 'model', 'status', 'cost_usd')
    assert File.exist?(File.join(@state, 'logs', 'p-commits-abcdef1-1234567', 'commits.jsonl'))
    refute File.exist?(File.join(@ws, 'p', 'findings'))
  end

  def test_commits_fill_people
    setup_commits
    ENV['STUB_COMMIT_PEOPLE'] = '1'
    assert run_commits, output
    assert_equal 'review(commits): people (runner)', git('log', '-1', '--format=%s').strip
    assert_includes git('ls-files').split, 'p/findings/c1/v1/metadata.json'
  end

  def commits_agent(review)
    setup_commits
    yaml = File.join(@ws, 'p', 'project.yaml')
    File.write(yaml, YAML.dump(YAML.safe_load_file(yaml).merge('review' => { 'phases' => 'p' }.merge(review))))
  end

  def test_commits_use_project_agent
    commits_agent('agent' => 'codex')
    assert run_commits, output
    assert_equal %w[codex], agents_of(calls)
    assert_equal [%w[codex gpt-6.2-astra ok]], usage_log.map { |e| e.values_at('agent', 'model', 'status') }
  end

  def test_commits_all_mode_runs_once_on_unpaused
    commits_agent('route' => 'single', 'agent' => 'all')
    ReviewRun::Pause.for(@state, 'claude').set(NOW + 86_400, by: 'other')
    ReviewRun::Pause.for(@state, 'codex').set(NOW + 86_400, by: 'other')
    assert run_commits(clock: -> { NOW }), output
    assert_equal %w[agy], agents_of(calls)
    assert_equal %w[commits], calls.map { |c| c['phase'] }
  end

  def commits_each(review = { 'route' => 'findings', 'agent' => 'all', 'primary' => 'agy' })
    commits_agent(review)
    yaml = File.join(@ws, 'p', 'project.yaml')
    cfg = YAML.safe_load_file(yaml)
    cfg['commit_review']['agents'] = %w[agy claude]
    File.write(yaml, YAML.dump(cfg))
    File.write(File.join(@ws, '.claude', 'commands', 'ns', 'rev.md'), "Review $ARGUMENTS as $AGENT\n")
  end

  def prompt_sha(agent)
    Digest::SHA256.hexdigest("Review #{RANGE} as #{agent}\n")
  end

  def test_commits_each_agent_reviews_batch
    commits_each
    assert run_commits, output
    assert_equal %w[claude agy], agents_of(calls)
    assert_equal [prompt_sha('agy')], calls.select { |c| c['agent'] == 'agy' }.map { |c| c['prompt_sha'] }
    assert_equal [%w[claude opus ok], %w[agy gemini-4-neon ok]],
                 usage_log.map { |e| e.values_at('agent', 'model', 'status') }
    logs = File.join(@state, 'logs', 'p-commits-abcdef1-1234567')
    assert_equal %w[commits-agy.jsonl commits-claude.jsonl], Dir.children(logs).sort
  end

  def test_commits_each_skips_long_limited_agent
    commits_each
    ReviewRun::Pause.for(@state, 'claude').set(NOW + 86_400, by: 'other')
    assert run_commits(clock: -> { NOW }), output
    assert_equal %w[agy], agents_of(calls)
    assert_equal [%w[claude skipped], %w[agy ok]], usage_log.map { |e| e.values_at('agent', 'status') }
    assert_includes output, 'claude long-limited until'
  end

  def test_commits_each_all_long_limited_fails
    commits_each
    ReviewRun::Pause.for(@state, 'claude').set(NOW + 86_400, by: 'other')
    ReviewRun::Pause.for(@state, 'agy').set(NOW + 86_400, by: 'other')
    refute run_commits(clock: -> { NOW }), output
    assert_empty calls
    assert_includes output, 'FAILED: every agent long-limited'
  end

  def test_commits_each_skips_agent_long_limited_mid_run
    commits_each
    plan('commits' => { 'limit_first' => true, 'limit_agent' => 'claude', 'limit_text' => LIMIT_TEXT,
                        'limit_event' => LIMIT_EVENT.merge('resetsAt' => LIMIT_EPOCH + 86_400) })
    assert run_commits(clock: -> { NOW }), output
    assert_equal %w[claude agy], agents_of(calls)
    assert_equal [%w[claude limit], %w[claude skipped], %w[agy ok]],
                 usage_log.map { |e| e.values_at('agent', 'status') }
    assert_empty @slept
  end

  def test_commits_each_waits_short_limit
    commits_each
    plan('commits' => { 'limit_first' => true, 'limit_agent' => 'claude', 'limit_text' => LIMIT_TEXT,
                        'limit_event' => LIMIT_EVENT })
    assert run_commits(clock: -> { NOW }), output
    assert_equal %w[claude claude agy], agents_of(calls)
    assert_equal [1120], @slept
  end

  def test_commits_each_failure_still_runs_others
    commits_each
    plan('commits' => { 'fail_text' => 'boom', 'fail_agent' => 'agy' })
    refute run_commits, output
    assert_equal %w[claude agy], agents_of(calls)
    assert_equal [%w[claude ok], %w[agy failed]], usage_log.map { |e| e.values_at('agent', 'status') }
    assert_match(/FAILED: agy: agy error/, output)
  end

  def test_commits_forced_agent_runs_once
    commits_each
    assert run_commits(agent: 'codex'), output
    assert_equal %w[codex], agents_of(calls)
  end

  def test_commits_alternate_switches_on_limit
    commits_agent('agent' => 'alternate', 'agents' => %w[claude codex])
    plan('commits' => { 'limit_times' => 1 })
    assert run_commits(clock: -> { NOW }), output
    first = agents_of(calls).first
    assert_equal [first, (%w[claude codex] - [first]).first], agents_of(calls)
    assert_equal %w[limit ok], usage_log.map { |l| l['status'] }
    assert_empty @slept
  end

  def test_commits_mode_failure_and_missing_command
    setup_commits
    plan('commits' => { 'exit' => 1 })
    refute run_commits
    assert_equal ['failed'], usage_log.map { |l| l['status'] }
    File.write(File.join(@ws, 'p', 'project.yaml'), "name: p\n")
    refute run_commits
    assert_includes output, 'commit_review.command'
  end

  def test_commits_mode_limit_pauses_with_own_window
    setup_commits
    plan('commits' => { 'limit_first' => true, 'limit_text' => LIMIT_TEXT, 'limit_event' => LIMIT_EVENT })
    seen = []
    ok = run_commits(clock: -> { NOW }, sleeper: ->(s) { @slept << s; seen << JSON.parse(File.read(pause_file)) })
    assert ok, output
    assert_equal [1120], @slept
    assert_equal 'p-commits-abcdef1-1234567', seen.first['by']
    refute File.exist?(pause_file)
    assert_equal %w[limit ok], usage_log.map { |l| l['status'] }
  end

  def test_foreign_pause_left_in_place
    limit_plan('limit_first' => true)
    sleeper = lambda do |s|
      @slept << s
      ReviewRun::Pause.new(pause_file).set(Time.at(LIMIT_EPOCH + 5000), by: 'other-window')
    end
    assert run_topic(clock: -> { NOW }, sleeper: sleeper), output
    assert_equal 'other-window', JSON.parse(File.read(pause_file))['by']
  end

  def test_past_reset_still_waits_floor
    limit_plan('limit_first' => true, 'limit_event' => LIMIT_EVENT.merge('resetsAt' => LIMIT_EPOCH - 1500))
    assert run_topic(clock: -> { NOW }), output
    assert_equal [300], @slept
  end

  def test_limit_text_only_reset_from_text
    now = Time.local(2026, 11, 20, 13, 0, 0)
    limit_plan('limit_first' => true, 'limit_event' => nil,
               'limit_text' => "You've hit your weekly limit #{DOT} resets Nov 24, 3pm (Europe/Budapest)")
    assert run_topic(clock: -> { now }), output
    assert_equal [(Time.local(2026, 11, 24, 15, 0, 0) + 120 - now).ceil], @slept
    assert_equal %w[a b b c], calls.map { |c| c['phase'] }
  end

  def test_limit_event_only_pauses_until_resets_at
    limit_plan('limit_first' => true, 'limit_text' => 'API Error: 429 rate_limit_error')
    assert run_topic(clock: -> { NOW }), output
    assert_equal [1120], @slept
    assert_equal %w[a b b c], calls.map { |c| c['phase'] }
  end

  def test_rejected_event_on_successful_run_does_not_pause
    plan(default_plan.merge('b' => { 'write' => ['b.md'], 'rate_limit' => LIMIT_EVENT }))
    assert run_topic(clock: -> { NOW }), output
    assert_empty @slept
    assert_equal %w[a b c], calls.map { |c| c['phase'] }
  end

  def test_limit_reset_unparsable_waits_an_hour
    limit_plan('limit_first' => true, 'limit_event' => nil, 'limit_text' => "You've hit your limit #{DOT} resets 3:75pm")
    assert run_topic(clock: -> { NOW }), output
    assert_equal [3600 + 120], @slept
    assert_equal %w[a b b c], calls.map { |c| c['phase'] }
  end

  def test_limit_text_without_reset_waits_an_hour
    limit_plan('limit_first' => true, 'limit_event' => nil, 'limit_text' => "You've hit your Opus limit")
    assert run_topic(clock: -> { NOW }), output
    assert_equal [3600 + 120], @slept
  end

  def test_error_without_limit_text_fails_without_pause
    ['API Error: 500', 'Server is temporarily limiting requests (not your usage limit)',
     "Context limit reached #{DOT} /compact or /clear to continue"].each do |text|
      FileUtils.rm_rf(outdir)
      FileUtils.rm_f(@calls_file)
      limit_plan('limit_first' => true, 'limit_event' => nil, 'limit_text' => text)
      refute run_topic, text
      assert_equal %w[a b], calls.map { |c| c['phase'] }, text
      assert_empty @slept, text
      refute File.exist?(pause_file), text
      assert_match(/claude error/, usage['phases'].last['reason'])
    end
  end

  def test_warns_on_api_key
    ENV['ANTHROPIC_API_KEY'] = 'sk-test'
    assert run_topic, output
    assert_includes output, API_WARNING
  end

  def test_render_prints_prompt_without_claude
    v1 = File.join(@ws, 'p', 'findings', 't1', 'v1')
    FileUtils.mkdir_p(v1)
    File.write(File.join(v1, '05-summary.md'), "x\n")
    text = runner.render(project: 'p', topic: 't1', phase: 'b')
    assert_includes text, "Phase: b (2 of 3)\n"
    assert_includes text, "Output directory: #{OUT_REL}\n"
    assert_includes text, "Previous reviewed version: p/findings/t1/v1\n"
    assert_includes text, "Do b for t1 into #{OUT_REL}\n"
    assert_empty calls
    refute File.exist?(outdir)
    refute File.exist?(File.join(@ws, 'p', 'current-reviews'))
  end

  def test_render_unknown_phase_raises
    assert_raises(ReviewRun::RunError) { runner.render(project: 'p', topic: 't1', phase: 'zz') }
  end

  def test_missing_phases_config_fails
    File.write(File.join(@ws, 'p', 'project.yaml'), "name: p\n")
    refute run_topic
    assert_includes output, 'review.phases'
    assert_empty calls
  end

  def cli(*args, env: {})
    env = { 'WORKSPACE_DIR' => @ws, 'STATE_DIR' => @state, 'CLAUDE_BIN' => FAKE, 'CODEX_BIN' => FAKE_CODEX,
            'AGY_BIN' => FAKE_AGY, 'TMUX' => nil }.merge(env)
    Open3.capture2e(env, CLI, *args, chdir: @root)
  end

  def test_cli_run_touches_done_file
    done = File.join(@root, 'signals', 'p-t1.done')
    ENV['REVIEW_DONE_FILE'] = done
    out, st = cli('--done-file', done, 'p', 't1')
    assert st.success?, out
    assert File.exist?(done)
    assert_equal [false, false, false], calls.map { |c| c['done_file_env'] }
    assert File.exist?(outdir('metadata.json'))
  end

  def test_cli_commits
    setup_commits
    _out, st = cli('--commits', 'p', RANGE)
    assert st.success?
    assert_equal %w[commits], calls.map { |c| c['phase'] }
  end

  def test_cli_failure_touches_done_file
    plan(default_plan.merge('a' => { 'write' => [] }))
    done = File.join(@root, 'p-t1.done')
    out, st = cli('--done-file', done, 'p', 't1')
    refute st.success?, out
    assert File.exist?(done)
  end

  def test_cli_non_ascii_stream_under_c_locale
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'text' => "caf\u00e9 \u2014 ok" }))
    out, st = Open3.capture2e({ 'WORKSPACE_DIR' => @ws, 'STATE_DIR' => @state, 'CLAUDE_BIN' => FAKE,
                                'TMUX' => nil, 'LC_ALL' => 'C', 'LANG' => 'C' },
                              CLI, 'p', 't1', chdir: @root)
    assert st.success?, out
    assert_equal %w[ok ok ok], usage['phases'].map { |p| p['status'] }
  end

  def test_cli_render
    out, st = cli('--render', 'a', 'p', 't1')
    assert st.success?, out
    assert_includes out, "Phase: a (1 of 3)\n"
    refute_includes out, 'Replay of a past review'
    assert_empty calls
  end

  def test_cli_replay_flag
    out, st = cli('--replay', '--render', 'a', 'p', 't1')
    assert st.success?, out
    assert_includes out, ReviewRun::Prompt::REPLAY_NOTE
    out, st = cli('--replay', 'p', 't1')
    assert st.success?, out
    assert_equal [true, true, true], calls.map { |c| c['replay_note'] }
  end

  def agents_of(list)
    list.map { |c| c['agent'] }
  end

  def reset_run
    FileUtils.rm_rf(outdir)
    FileUtils.rm_f(@calls_file)
  end

  def codex_pause_file
    File.join(@state, 'paused-codex')
  end

  def test_default_mode_is_claude_unchanged
    assert run_topic, output
    assert_equal %w[claude] * 3, agents_of(calls)
    assert_equal %w[claude] * 3, agents_of(usage['phases'])
    assert_equal %w[claude] * 3, agents_of(usage_log)
    refute usage.key?('codex_version')
    assert_includes output, 'agent claude (claude)'
  end

  def test_codex_mode_uses_codex_model_and_effort
    project_yaml('agent' => 'codex')
    assert run_topic, output
    assert_equal %w[codex] * 3, agents_of(calls)
    calls.each do |c|
      assert_equal %w[-m gpt-6.2-astra], c['argv'][c['argv'].index('-m'), 2]
      assert_includes c['argv'], 'model_reasoning_effort=xhigh'
    end
    u = usage
    assert_equal %w[codex] * 3, agents_of(u['phases'])
    assert_equal %w[gpt-6.2-astra] * 3, u['phases'].map { |p| p['model'] }
    assert_equal [nil] * 3, u['phases'].map { |p| p['cost_usd'] }
    assert_equal '9.9.9', u['codex_version']
    assert_nil u['total']['cost_usd']
    assert_equal 'codex', u['agent_mode']
    assert_equal %w[codex] * 3, agents_of(usage_log)
    assert_equal %w[gpt-6.2-astra] * 3, usage_log.map { |l| l['model'] }
    assert_equal %w[xhigh] * 3, u['phases'].map { |p| p['effort'] }
    assert_equal %w[xhigh] * 3, usage_log.map { |l| l['effort'] }
    assert_equal [7] * 3, u['phases'].map { |p| p['reasoning_tokens'] }
    assert_equal [7] * 3, usage_log.map { |l| l['reasoning_tokens'] }
  end

  def test_claude_model_override
    project_yaml('claude' => { 'model' => 'haiku' })
    assert run_topic, output
    assert_equal %w[haiku] * 3, calls.map { |c| c['argv'][c['argv'].index('--model') + 1] }
    assert_equal %w[haiku] * 3, usage['phases'].map { |p| p['model'] }
  end

  def test_alternate_flips_from_previous
    project_yaml('agent' => 'alternate', 'agents' => %w[claude codex])
    { 'claude' => 'codex', 'codex' => 'claude', nil => 'codex' }.each do |prev, want|
      reset_run
      prev_usage(prev)
      assert run_topic, output
      assert_equal [want] * 3, agents_of(calls), "previous #{prev.inspect}"
    end
  end

  def test_alternate_parity_without_previous
    project_yaml('agent' => 'alternate', 'agents' => %w[claude codex])
    assert run_topic, output
    assert_equal %w[codex] * 3, agents_of(calls)
    assert_includes output, 'agent codex (alternate)'
  end

  def test_alternate_resume_keeps_agent
    project_yaml('agent' => 'alternate', 'agents' => %w[claude codex])
    prev_usage('codex')
    FileUtils.mkdir_p(outdir)
    File.write(outdir('usage.json'), JSON.generate('phases' => [
                                                     { 'phase' => 'a', 'agent' => 'codex', 'status' => 'failed',
                                                       'reason' => 'x', 'cost_usd' => nil, 'duration_ms' => 1 }
                                                   ]))
    assert run_topic, output
    assert_equal %w[codex] * 3, agents_of(calls)
    assert_equal %w[a b c], calls.map { |c| c['phase'] }
  end

  def test_alternate_switches_on_limit
    project_yaml('agent' => 'alternate', 'agents' => %w[claude codex])
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'limit_times' => 1 }))
    assert run_topic(clock: -> { NOW }), output
    assert_equal %w[codex claude claude claude], agents_of(calls)
    assert_equal %w[a a b c], calls.map { |c| c['phase'] }
    assert_empty @slept
    ph = usage['phases']
    assert_equal [%w[a codex limit], %w[a claude ok], %w[b claude ok], %w[c claude ok]],
                 ph.map { |p| p.values_at('phase', 'agent', 'status') }
    assert_equal 'opus', ph[1]['model']
    assert File.exist?(codex_pause_file)
    refute File.exist?(pause_file)
    assert_includes output, 'usage limit on codex, switching to claude'
    assert_equal %w[codex claude claude claude], agents_of(usage_log)
  end

  def test_alternate_both_paused_waits_earlier
    project_yaml('agent' => 'alternate', 'agents' => %w[claude codex])
    ReviewRun::Pause.for(@state, 'claude').set(NOW + 7200, by: 'other')
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'limit_times' => 1,
                                      'limit_text' => "You've hit your usage limit." }))
    assert run_topic(clock: -> { NOW }), output
    assert_equal [3720], @slept
    assert_equal %w[codex codex codex codex], agents_of(calls)
    assert_equal %w[a a b c], calls.map { |c| c['phase'] }
    refute_includes output, 'switching to'
    refute File.exist?(codex_pause_file)
    assert_equal 'other', JSON.parse(File.read(pause_file))['by']
  end

  def test_alternate_both_paused_other_earlier_runs_on_it
    project_yaml('agent' => 'alternate', 'agents' => %w[claude codex])
    ReviewRun::Pause.for(@state, 'claude').set(NOW + 1800, by: 'other')
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'limit_times' => 1,
                                      'limit_text' => "You've hit your usage limit." }))
    assert run_topic(clock: -> { NOW }), output
    assert_equal [1800], @slept
    assert_equal %w[codex claude claude claude], agents_of(calls)
  end

  def test_claude_mode_never_switches
    project_yaml('agent' => 'claude')
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'limit_times' => 1 }))
    assert run_topic(clock: -> { NOW }), output
    assert_equal 1, @slept.size
    assert_equal %w[claude] * 4, agents_of(calls)
    refute File.exist?(codex_pause_file)
  end

  def test_forced_agent
    assert run_topic(agent: 'codex'), output
    assert_equal %w[codex] * 3, agents_of(calls)
    assert_includes output, 'agent codex (claude, forced)'

    reset_run
    project_yaml('agent' => 'alternate', 'agents' => %w[claude codex])
    prev_usage('codex')
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'limit_times' => 1 }))
    assert run_topic(agent: 'codex', clock: -> { NOW }), output
    assert_equal %w[codex] * 4, agents_of(calls)
    assert_equal 1, @slept.size
    refute_includes output, 'switching to'
  end

  def test_codex_missing_fails_cleanly
    project_yaml('agent' => 'codex')
    refute run_topic(codex_bin: '/nonexistent/codex')
    assert_includes output, 'ERROR: could not run /nonexistent/codex'
    refute_includes output, 'Errno'
    assert_equal ['failed', 'no result event (codex did not start)'], usage['phases'].last.values_at('status', 'reason')
    refute usage.key?('codex_version')

    done = File.join(@root, 'p-t1.done')
    out, st = cli('--done-file', done, 'p', 't1', env: { 'CODEX_BIN' => '/nonexistent/codex' })
    refute st.success?, out
    assert_includes out, 'could not run /nonexistent/codex'
    assert File.exist?(done)
  end

  def test_codex_unparseable_reset_waits_fallback
    project_yaml('agent' => 'codex')
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'limit_times' => 1,
                                      'limit_text' => "You've hit your usage limit." }))
    assert run_topic(clock: -> { NOW }), output
    assert_equal [3720], @slept
    assert_equal %w[codex] * 4, agents_of(calls)
    assert_equal %w[limit ok ok ok], usage['phases'].map { |p| p['status'] }
    refute File.exist?(codex_pause_file)
  end

  def test_long_limit_notifies_in_single_mode
    path = ENV['PATH']
    stub = File.join(@root, 'stub-bin')
    rec = File.join(@root, 'tmux.args')
    FileUtils.mkdir_p(stub)
    File.write(File.join(stub, 'tmux'), "#!/bin/sh\necho \"$@\" >> #{rec}\n")
    File.chmod(0o755, File.join(stub, 'tmux'))
    ENV['PATH'] = "#{stub}:#{path}"
    ENV['TMUX'] = 'fake'
    reset = (NOW + (3 * 86_400)).to_i
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'limit_times' => 2,
                                      'limit_event' => LIMIT_EVENT.merge('resetsAt' => reset) }))
    assert run_topic(clock: -> { NOW }), output
    assert_equal 2, @slept.size
    windows = File.readlines(rec)
    assert_equal 1, windows.size, windows.join
    assert_includes windows.first, '-n LIMIT-claude '
    assert_includes windows.first, 'claude\ usage\ limit\ until'
  ensure
    ENV['PATH'] = path
  end

  def test_short_limit_does_not_notify
    r = runner(clock: -> { NOW })
    seen = []
    r.define_singleton_method(:notify) { |w, _m| seen << w }
    limit_plan('limit_first' => true)
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    assert ok, output
    assert_empty seen
  end

  def test_bad_agent_config_fails
    project_yaml('agent' => 'both')
    refute run_topic
    assert_includes output, 'review.agent'
    assert_empty calls
  end

  def test_warns_on_codex_key
    ENV['OPENAI_API_KEY'] = 'sk-test'
    assert run_topic, output
    refute_includes output, 'OPENAI_API_KEY'
    reset_run
    project_yaml('agent' => 'alternate', 'agents' => %w[claude codex])
    assert run_topic, output
    assert_includes output, 'WARNING: OPENAI_API_KEY/CODEX_API_KEY is set; codex exec may bill the API key'
  end

  def test_codex_without_result_has_no_cost
    project_yaml('agent' => 'codex')
    refute run_topic(codex_bin: '/nonexistent/codex')
    u = usage
    assert_nil u['phases'].last['cost_usd']
    assert_nil u['total']['cost_usd']
    assert_equal [nil], usage_log.map { |l| l['cost_usd'] }
  end

  def test_cli_agent_flag
    out, st = cli('--agent', 'codex', 'p', 't1')
    assert st.success?, out
    assert_equal %w[codex] * 3, agents_of(calls)
    out, st = cli('--agent', 'gemini', 'p', 't1')
    refute st.success?
    assert_includes out, 'invalid argument'
  end

  def both_setup(review = {})
    write_manifest([{ 'name' => 'review', 'prompt' => '01-review.md', 'output' => '05-summary.md' }], route: 'single')
    project_yaml({ 'route' => 'single', 'agent' => 'both' }.merge(review))
    both_plan
  end

  def both_plan(steps = {})
    discovery = %w[claude codex agy].to_h do |a|
      ["discovery-#{a}", { 'write' => %w[01-design-review.md 02-code-review.md], 'commit' => false }]
    end
    plan(discovery.merge('review' => { 'write' => ['05-summary.md'] }).merge(steps))
  end

  def phase_agents
    calls.map { |c| c.values_at('phase', 'agent') }
  end

  def usage_rows(*keys)
    usage['phases'].map { |p| p.values_at('phase', 'agent', 'status', *keys) }
  end

  def test_both_runs_discovery_then_primary
    both_setup
    r = runner
    prompts = []
    r.define_singleton_method(:run_session) do |rv, phase, prompt, log, usage|
      prompts << prompt
      super(rv, phase, prompt, log, usage)
    end
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    assert ok, output
    assert_equal [%w[discovery-codex codex], %w[review claude]], phase_agents
    d, rev = calls
    assert_equal "#{OUT_REL}/codex", d['outdir']
    assert d['discovery_note']
    refute d['note']
    assert_equal OUT_REL, rev['outdir']
    assert rev['note']
    refute rev['discovery_note']
    assert_includes prompts[0], "Do review for t1 into #{OUT_REL}/codex\n"
    assert_includes prompts[0], ReviewRun::Prompt::DISCOVERY_NOTE
    assert_includes prompts[1], ReviewRun::Prompt.primary_note(["#{OUT_REL}/codex"])
    prompts.each { |pr| assert_includes pr, "\nRun without stopping for user input.\n" }

    assert_equal %W[#{OUT_REL}/codex/01-design-review.md #{OUT_REL}/codex/02-code-review.md],
                 git('ls-files', "#{OUT_REL}/codex").lines.map(&:strip)
    assert_includes git('log', '--format=%s'), 'review(t1): codex discovery (runner)'
    assert_equal '', dirty('p/findings')
    u = usage
    assert_equal [%w[discovery-codex codex ok gpt-6.2-astra], %w[review claude ok opus]], usage_rows('model')
    assert_equal 'both', u['agent_mode']
    refute u.key?('degraded')
    refute u.key?('discovery_base')
    assert_equal %w[01-discovery-codex.jsonl 02-review.jsonl], Dir.children(File.join(@state, 'logs', 'p-t1-v2')).sort
    assert_includes output, 'agent claude (both, discovery on codex)'
    assert_includes output, '=== phase discovery-codex (1 of 2), agent codex'
  end

  def test_both_primary_codex
    both_setup('primary' => 'codex')
    assert run_topic, output
    assert_equal [%w[discovery-claude claude], %w[review codex]], phase_agents
    assert_equal "#{OUT_REL}/claude", calls[0]['outdir']
    assert calls[1]['note']
    assert_equal '', dirty("#{OUT_REL}/claude")
    assert_includes git('log', '--format=%s'), 'review(t1): claude discovery (runner)'
  end

  def test_both_guard_fails_on_stray_write
    both_setup
    stray = "#{OUT_REL}/02-code-review.md"
    both_plan('discovery-codex' => { 'write' => ['02-code-review.md'], 'files' => { File.join(@ws, stray) => 'x' } })
    refute run_topic
    assert_equal %w[discovery-codex], calls.map { |c| c['phase'] }
    msg = "discovery wrote outside #{OUT_REL}/codex: #{stray}"
    assert_includes output, msg
    assert_equal [['discovery-codex', 'codex', 'failed', msg]], usage_rows('reason')
    assert File.exist?(File.join(@ws, stray))
  end

  def test_both_guard_catches_committed_stray
    both_setup
    stray = "#{OUT_REL}/00-overview.md"
    both_plan('discovery-codex' => { 'write' => ['02-code-review.md'], 'files' => { File.join(@ws, stray) => 'x' },
                               'commit_files' => true })
    refute run_topic
    assert_includes output, "discovery wrote outside #{OUT_REL}/codex: #{stray}"
    assert_equal '', dirty(stray)
  end

  def test_both_guard_ignores_other_commits_and_existing_files
    both_setup
    FileUtils.mkdir_p(outdir)
    File.write(outdir('old.md'), "old\n")
    git('add', "#{OUT_REL}/old.md")
    git('commit', '-q', '-m', 'old')
    other = 'p/findings/t2/v1/x.md'
    both_plan('discovery-codex' => { 'write' => ['02-code-review.md'], 'files' => { File.join(@ws, other) => 'x' },
                               'commit_files' => true })
    assert run_topic, output
    assert_equal %w[discovery-codex review], calls.map { |c| c['phase'] }
    assert_equal '', dirty(other)
    assert_includes git('log', '--format=%s'), 'fake discovery-codex files'
  end

  def test_both_resume_skips_discovery
    both_setup
    both_plan('review' => { 'write' => ['05-summary.md'], 'exit' => 1 })
    refute run_topic
    assert_equal %w[discovery-codex review], calls.map { |c| c['phase'] }

    both_plan
    assert run_topic, output
    assert_equal %w[discovery-codex review review], calls.map { |c| c['phase'] }
    assert calls.last['note']
    assert_includes output, 'skip discovery-codex: codex/02-code-review.md exists'
    assert_equal %w[ok failed ok], usage['phases'].map { |p| p['status'] }
  end

  def test_both_discovery_long_limit_skips
    both_setup
    ReviewRun::Pause.for(@state, 'codex').set(NOW + (3 * 86_400), by: 'other')
    assert run_topic(clock: -> { NOW }), output
    assert_equal [%w[review claude]], phase_agents
    refute calls.first['note']
    assert_empty @slept
    assert_equal [['discovery-codex', 'codex', 'skipped', 'usage limit (long)'], ['review', 'claude', 'ok', nil]],
                 usage_rows('reason')
    assert_equal true, usage['degraded']
    refute usage.key?('discovery_base')
  end

  def test_both_resume_after_skipped_discovery
    both_setup
    ReviewRun::Pause.for(@state, 'codex').set(NOW + (3 * 86_400), by: 'other')
    both_plan('review' => { 'write' => ['05-summary.md'], 'exit' => 1 })
    refute run_topic(clock: -> { NOW })
    assert_equal [%w[discovery-codex codex skipped], %w[review claude failed]], usage_rows

    ReviewRun::Pause.for(@state, 'codex').clear
    FileUtils.mkdir_p(outdir('codex'))
    File.write(outdir('codex', '02-code-review.md'), "partial\n")
    both_plan
    assert run_topic(clock: -> { NOW }), output
    assert_equal [%w[review claude], %w[review claude]], phase_agents
    assert_includes output, 'skip discovery-codex: skipped earlier'
    refute calls.last['note']
    assert_equal true, usage['degraded']
  end

  def test_both_stray_of_failed_discovery_never_accepted
    both_setup
    stray = "#{OUT_REL}/05-summary.md"
    msg = "discovery wrote outside #{OUT_REL}/codex: #{stray}"
    both_plan('discovery-codex' => { 'write' => [], 'files' => { File.join(@ws, stray) => 'codex summary' },
                               'commit_files' => true })
    refute run_topic
    assert_includes output, "FAILED: phase discovery-codex: #{msg}"
    assert_equal [['discovery-codex', 'codex', 'failed', msg]], usage_rows('reason')
    assert usage['discovery_base']

    both_plan
    refute run_topic
    assert_includes output, "FAILED: phase discovery-codex: #{msg}"
    refute_includes output, 'skip review'
    assert_equal %w[discovery-codex discovery-codex], calls.map { |c| c['phase'] }

    git('rm', '-q', stray)
    git('commit', '-q', '-m', 'drop stray')
    assert run_topic, output
    assert_equal [%w[discovery-codex codex]] * 3 + [%w[review claude]], phase_agents
    refute usage.key?('discovery_base')
  end

  def test_both_guard_runs_on_session_failure
    both_setup
    stray = "#{OUT_REL}/00-overview.md"
    both_plan('discovery-codex' => { 'write' => ['02-code-review.md'], 'exit' => 1,
                               'files' => { File.join(@ws, stray) => 'x' } })
    refute run_topic
    msg = "discovery wrote outside #{OUT_REL}/codex: #{stray}"
    assert_includes output, "FAILED: phase discovery-codex: #{msg}"
    assert_equal [['discovery-codex', 'codex', 'failed', msg]], usage_rows('reason')
  end

  def test_both_guard_runs_before_long_skip
    both_setup
    base = git('rev-parse', 'HEAD').strip
    stray = "#{OUT_REL}/05-summary.md"
    FileUtils.mkdir_p(outdir)
    File.write(File.join(@ws, stray), "codex summary\n")
    git('add', stray)
    git('commit', '-q', '-m', 'stray of a killed discovery-codex')
    File.write(outdir('usage.json'), JSON.generate('discovery_base' => base, 'phases' => [
                                                     { 'phase' => 'discovery-codex', 'agent' => 'codex', 'status' => 'limit',
                                                       'cost_usd' => nil, 'duration_ms' => 1 }
                                                   ]))
    ReviewRun::Pause.for(@state, 'codex').set(NOW + (3 * 86_400), by: 'other')
    refute run_topic(clock: -> { NOW })
    assert_empty calls
    assert_includes output, "FAILED: phase discovery-codex: discovery wrote outside #{OUT_REL}/codex: #{stray}"
    refute_includes output, 'discovery skipped'
    assert_equal %w[limit failed], usage['phases'].map { |p| p['status'] }
    refute usage.key?('degraded')
  end

  def test_both_base_gone_from_history_starts_over
    both_setup
    FileUtils.mkdir_p(outdir)
    File.write(outdir('usage.json'), JSON.generate('discovery_base' => 'f' * 40, 'phases' => []))
    assert run_topic, output
    assert_includes output, 'WARNING: discovery base ffffffffffff not in history, guard starts from HEAD'
    assert_equal %w[discovery-codex review], calls.map { |c| c['phase'] }
    refute usage.key?('discovery_base')
  end

  def test_both_discovery_long_limit_hit_skips
    both_setup
    both_plan('discovery-codex' => { 'write' => ['02-code-review.md'], 'limit_times' => 1,
                               'limit_text' => "You've hit your usage limit. Try again in 3 days." })
    assert run_topic(clock: -> { NOW }), output
    assert_equal [%w[discovery-codex codex], %w[review claude]], phase_agents
    refute calls.last['note']
    assert_empty @slept
    assert_equal [%w[discovery-codex codex limit], %w[discovery-codex codex skipped], %w[review claude ok]], usage_rows
    assert_equal true, usage['degraded']
    assert File.exist?(codex_pause_file)
  end

  def test_both_discovery_short_limit_waits
    both_setup
    both_plan('discovery-codex' => { 'write' => ['02-code-review.md'], 'limit_times' => 1,
                               'limit_text' => "You've hit your usage limit. Try again in 1 hour." })
    assert run_topic(clock: -> { NOW }), output
    assert_equal [3720], @slept
    assert_equal [%w[discovery-codex codex], %w[discovery-codex codex], %w[review claude]], phase_agents
    assert calls.last['note']
    assert_equal [%w[discovery-codex codex limit], %w[discovery-codex codex ok], %w[review claude ok]], usage_rows
    refute usage.key?('degraded')
    refute File.exist?(codex_pause_file)
  end

  def test_both_primary_long_limit_runs_on_other
    both_setup
    reset = (NOW + (3 * 86_400)).to_i
    both_plan('review' => { 'write' => ['05-summary.md'], 'limit_times' => 1, 'limit_agent' => 'claude',
                            'limit_event' => LIMIT_EVENT.merge('resetsAt' => reset, 'rateLimitType' => 'seven_day') })
    assert run_topic(clock: -> { NOW }), output
    assert_equal [%w[discovery-codex codex], %w[review claude], %w[review codex]], phase_agents
    assert calls[1]['note']
    refute calls[2]['note']
    assert_empty @slept
    assert_equal [%w[discovery-codex codex ok], %w[review claude limit], %w[review codex ok]], usage_rows
    assert_equal true, usage['degraded']
    assert_includes output, 'primary claude long-limited, review runs on codex'
    assert File.exist?(pause_file)
  end

  def test_both_primary_long_paused_at_start_runs_on_other
    both_setup
    ReviewRun::Pause.for(@state, 'claude').set(NOW + (3 * 86_400), by: 'other')
    assert run_topic(clock: -> { NOW }), output
    assert_equal [%w[discovery-codex codex], %w[review codex]], phase_agents
    refute calls.last['note']
    assert_equal true, usage['degraded']
  end

  def test_both_all_long_waits_for_earlier
    both_setup
    ReviewRun::Pause.for(@state, 'claude').set(NOW + (3 * 86_400), by: 'other')
    ReviewRun::Pause.for(@state, 'codex').set(NOW + (2 * 86_400), by: 'other')
    assert run_topic(clock: -> { NOW }), output
    assert_equal [2 * 86_400], @slept
    assert_equal [%w[review codex]], phase_agents
    refute calls.last['note']
    assert_equal [%w[discovery-codex codex skipped], %w[review codex ok]], usage_rows
    assert_equal true, usage['degraded']
  end

  def test_both_short_primary_limit_waits
    both_setup
    both_plan('review' => { 'write' => ['05-summary.md'], 'limit_times' => 1, 'limit_agent' => 'claude',
                            'limit_event' => LIMIT_EVENT })
    assert run_topic(clock: -> { NOW }), output
    assert_equal [1120], @slept
    assert_equal [%w[discovery-codex codex], %w[review claude], %w[review claude]], phase_agents
    assert calls.last['note']
    refute usage.key?('degraded')
  end

  def test_forced_agent_in_both_mode_runs_single
    both_setup
    assert run_topic(agent: 'claude'), output
    assert_equal [%w[review claude]], phase_agents
    assert_equal OUT_REL, calls.first['outdir']
    refute calls.first['note']
    refute calls.first['discovery_note']
    assert_equal %w[review], usage['phases'].map { |p| p['phase'] }
  end

  def test_both_needs_one_phase_route
    write_manifest(PHASES, route: 'single')
    project_yaml('route' => 'single', 'agent' => 'both')
    refute run_topic
    assert_includes output, 'review.agent both needs a one-phase route'
    assert_empty calls
    refute File.exist?(outdir)
  end

  def test_both_guard_reads_git_stdout_only
    both_setup
    path = ENV['PATH']
    real = path.split(File::PATH_SEPARATOR).map { |d| File.join(d, 'git') }.find { |f| File.executable?(f) }
    stub = File.join(@root, 'git-bin')
    FileUtils.mkdir_p(stub)
    File.write(File.join(stub, 'git'), <<~SH)
      #!/bin/sh
      case " $* " in *' -z '*|' rev-parse '*) echo 'warning: noise' >&2 ;; esac
      exec #{real} "$@"
    SH
    File.chmod(0o755, File.join(stub, 'git'))
    ENV['PATH'] = "#{stub}:#{path}"
    assert run_topic, output
    assert_equal %w[discovery-codex review], calls.map { |c| c['phase'] }
  ensure
    ENV['PATH'] = path
  end

  def test_both_guard_exempts_preexisting_dirt
    both_setup
    FileUtils.mkdir_p(outdir)
    File.write(outdir('old.md'), "old\n")
    git('add', "#{OUT_REL}/old.md")
    git('commit', '-q', '-m', 'old')
    File.write(outdir('old.md'), "edited\n")
    File.write(outdir('discussion.txt'), "thread\n")
    assert run_topic, output
    assert_equal [%w[discovery-codex codex], %w[review claude]], phase_agents
    refute File.exist?(outdir('codex', 'discussion.txt'))
    refute usage.key?('discovery_dirty')
  end

  def test_both_dirt_recorded_once_per_discovery
    both_setup
    FileUtils.mkdir_p(outdir)
    File.write(outdir('discussion.txt'), "thread\n")
    stray = "#{OUT_REL}/00-overview.md"
    msg = "discovery wrote outside #{OUT_REL}/codex: #{stray}"
    both_plan('discovery-codex' => { 'write' => ['02-code-review.md'], 'files' => { File.join(@ws, stray) => 'x' } })
    refute run_topic
    assert_includes output, msg
    assert_equal ["#{OUT_REL}/discussion.txt"], usage['discovery_dirty']

    both_plan
    refute run_topic
    assert_includes output, "FAILED: phase discovery-codex: #{msg}"

    FileUtils.rm_f(File.join(@ws, stray))
    assert run_topic, output
    assert_equal %w[discovery-codex discovery-codex discovery-codex review], calls.map { |c| c['phase'] }
    refute usage.key?('discovery_dirty')
  end

  def test_both_replay_discovery_gets_discussion
    both_setup
    FileUtils.mkdir_p(outdir)
    File.write(outdir('discussion.txt'), "thread\n")
    copy = outdir('codex', 'discussion.txt')
    r = runner(replay: true)
    seen = []
    r.define_singleton_method(:run_session) do |rv, phase, prompt, log, usage|
      seen << [phase.name, File.exist?(copy) && File.read(copy)]
      super(rv, phase, prompt, log, usage)
    end
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    assert ok, output
    assert_equal [['discovery-codex', "thread\n"], ['review', "thread\n"]], seen
    assert calls.first['replay_note']
    assert_includes git('ls-files', "#{OUT_REL}/codex"), "#{OUT_REL}/codex/discussion.txt"
    assert_equal '', dirty("#{OUT_REL}/codex")
  end

  def test_both_replay_long_limited_discovery_skips
    both_setup
    FileUtils.mkdir_p(outdir)
    File.write(outdir('discussion.txt'), "thread\n")
    ReviewRun::Pause.for(@state, 'codex').set(NOW + (3 * 86_400), by: 'other')
    assert run_topic(replay: true, clock: -> { NOW }), output
    assert_equal [%w[review claude]], phase_agents
    refute File.exist?(outdir('codex'))
  end

  def test_both_skipped_discovery_commits_subdir
    both_setup
    both_plan('discovery-codex' => { 'write' => ['02-code-review.md'], 'limit_times' => 1,
                               'limit_text' => "You've hit your usage limit. Try again in 3 days." })
    partial = outdir('codex', '00-overview.md')
    r = runner(clock: -> { NOW })
    r.define_singleton_method(:run_session) do |rv, phase, prompt, log, usage|
      if phase.name == 'discovery-codex'
        FileUtils.mkdir_p(File.dirname(partial))
        File.write(partial, "partial\n")
      end
      super(rv, phase, prompt, log, usage)
    end
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    assert ok, output
    assert_equal [%w[discovery-codex codex limit], %w[discovery-codex codex skipped], %w[review claude ok]], usage_rows
    assert_equal "#{OUT_REL}/codex/00-overview.md\n", git('ls-files', "#{OUT_REL}/codex")
    assert_equal '', dirty('p/findings')
  end

  def test_both_skips_discovery_when_review_done
    both_setup
    FileUtils.mkdir_p(outdir)
    File.write(outdir('05-summary.md'), "done\n")
    git('add', "#{OUT_REL}/05-summary.md")
    git('commit', '-q', '-m', 'finished')
    assert run_topic, output
    assert_empty calls
    assert_includes output, 'skip discovery-codex: review: 05-summary.md exists'
    refute File.exist?(outdir('codex'))
    refute File.exist?(outdir('usage.json'))
  end

  def test_forced_agent_skips_both_route_rule
    project_yaml('agent' => 'both')
    assert run_topic(agent: 'claude'), output
    assert_equal [%w[a claude], %w[b claude], %w[c claude]], phase_agents
    assert_includes runner.render(project: 'p', topic: 't1', phase: 'a'), "Do a for t1 into #{OUT_REL}\n"
  end

  def all_setup(review = {})
    both_setup({ 'agent' => 'all' }.merge(review))
  end

  def capture_prompts(r)
    prompts = []
    r.define_singleton_method(:run_session) do |rv, phase, prompt, log, usage|
      prompts << prompt
      super(rv, phase, prompt, log, usage)
    end
    prompts
  end

  def test_all_three_runs_discoveries_then_primary
    all_setup
    r = runner
    prompts = capture_prompts(r)
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    assert ok, output
    assert_equal [%w[discovery-codex codex], %w[discovery-agy agy], %w[review claude]], phase_agents
    assert_equal ["#{OUT_REL}/codex", "#{OUT_REL}/agy", OUT_REL], calls.map { |c| c['outdir'] }
    assert_equal [true, true, false], calls.map { |c| c['discovery_note'] }
    assert_equal [false, false, true], calls.map { |c| c['note'] }
    assert_includes prompts[2], ReviewRun::Prompt.primary_note(["#{OUT_REL}/codex", "#{OUT_REL}/agy"])
    log = git('log', '--format=%s')
    assert_includes log, 'review(t1): codex discovery (runner)'
    assert_includes log, 'review(t1): agy discovery (runner)'
    assert_equal '', dirty('p/findings')
    u = usage
    assert_equal 'all', u['agent_mode']
    assert_equal %w[claude codex agy], u['agents']
    refute u.key?('degraded')
    assert_equal [%w[discovery-codex codex ok], %w[discovery-agy agy ok], %w[review claude ok]], usage_rows
    assert_includes output, 'agent claude (all, discovery on codex, agy)'
    assert_includes output, '=== phase discovery-agy (2 of 3), agent agy'
  end

  def test_all_guard_flags_write_into_other_discovery_dir
    all_setup
    stray = "#{OUT_REL}/codex/x.md"
    both_plan('discovery-agy' => { 'write' => ['02-code-review.md'], 'files' => { File.join(@ws, stray) => 'x' } })
    refute run_topic
    assert_equal %w[discovery-codex discovery-agy], calls.map { |c| c['phase'] }
    assert_includes output, "discovery wrote outside #{OUT_REL}/agy: #{stray}"
  end

  def test_all_long_limited_discovery_skips_only_it
    all_setup
    ReviewRun::Pause.for(@state, 'agy').set(NOW + (3 * 86_400), by: 'other')
    r = runner(clock: -> { NOW })
    prompts = capture_prompts(r)
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    assert ok, output
    assert_equal [%w[discovery-codex codex], %w[review claude]], phase_agents
    assert_includes prompts.last, ReviewRun::Prompt.primary_note(["#{OUT_REL}/codex"])
    assert_equal [%w[discovery-codex codex ok], %w[discovery-agy agy skipped], %w[review claude ok]], usage_rows
    assert_equal true, usage['degraded']
  end

  def test_all_primary_long_limited_runs_on_next
    all_setup
    ReviewRun::Pause.for(@state, 'claude').set(NOW + (3 * 86_400), by: 'other')
    r = runner(clock: -> { NOW })
    prompts = capture_prompts(r)
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    assert ok, output
    assert_equal [%w[discovery-codex codex], %w[discovery-agy agy], %w[review codex]], phase_agents
    assert_includes prompts.last, ReviewRun::Prompt.primary_note(["#{OUT_REL}/agy"])
    refute_includes prompts.last, "#{OUT_REL}/codex/01-design-review.md"
    assert_equal true, usage['degraded']
    assert_includes output, 'primary claude long-limited, review runs on codex'
  end

  def test_max_paused_drops_short_paused_discovery
    all_setup('max_paused' => 1)
    ReviewRun::Pause.for(@state, 'codex').set(NOW + 3600, by: 'other')
    assert run_topic(clock: -> { NOW }), output
    assert_equal [%w[discovery-agy agy], %w[review claude]], phase_agents
    assert_empty @slept
    assert_equal [['discovery-codex', 'codex', 'skipped', 'usage limit'], ['discovery-agy', 'agy', 'ok', nil],
                  ['review', 'claude', 'ok', nil]], usage_rows('reason')
    assert_equal true, usage['degraded']
    assert_includes output, 'codex limited until'
  end

  def test_max_paused_short_paused_primary_replaced
    all_setup('max_paused' => 1)
    ReviewRun::Pause.for(@state, 'claude').set(NOW + 3600, by: 'other')
    assert run_topic(clock: -> { NOW }), output
    assert_equal [%w[discovery-codex codex], %w[discovery-agy agy], %w[review codex]], phase_agents
    assert_empty @slept
    assert_equal true, usage['degraded']
    assert_includes output, 'primary claude limited, review runs on codex'
  end

  def test_max_paused_limit_hit_in_discovery_drops
    all_setup('max_paused' => 1)
    both_plan('discovery-codex' => { 'write' => ['02-code-review.md'], 'limit_times' => 1,
                                     'limit_text' => "You've hit your usage limit. Try again in 1 hour." })
    assert run_topic(clock: -> { NOW }), output
    assert_empty @slept
    assert_equal [%w[discovery-codex codex limit], %w[discovery-codex codex skipped], %w[discovery-agy agy ok],
                  %w[review claude ok]], usage_rows
    assert_equal true, usage['degraded']
  end

  def test_max_paused_limit_hit_in_review_hands_over
    all_setup('max_paused' => 1)
    both_plan('review' => { 'write' => ['05-summary.md'], 'limit_times' => 1, 'limit_agent' => 'claude',
                            'limit_event' => LIMIT_EVENT })
    assert run_topic(clock: -> { NOW }), output
    assert_empty @slept
    assert_equal [%w[discovery-codex codex], %w[discovery-agy agy], %w[review claude], %w[review codex]], phase_agents
    assert_equal true, usage['degraded']
  end

  def test_max_paused_over_allowance_waits
    all_setup('max_paused' => 1)
    ReviewRun::Pause.for(@state, 'agy').set(NOW + (3 * 86_400), by: 'other')
    both_plan('discovery-codex' => { 'write' => ['02-code-review.md'], 'limit_times' => 1,
                                     'limit_text' => "You've hit your usage limit. Try again in 1 hour." })
    assert run_topic(clock: -> { NOW }), output
    assert_equal [3720], @slept
    assert_equal [%w[discovery-codex codex limit], %w[discovery-codex codex ok], %w[discovery-agy agy skipped],
                  %w[review claude ok]], usage_rows
  end

  def test_max_paused_single_agent_pool_waits
    all_setup('max_paused' => 1, 'agents' => %w[claude])
    both_plan('review' => { 'write' => ['05-summary.md'], 'limit_times' => 1, 'limit_event' => LIMIT_EVENT })
    assert run_topic(clock: -> { NOW }), output
    assert_equal [1120], @slept
    assert_equal [%w[review claude], %w[review claude]], phase_agents
  end

  def test_max_paused_brief_pause_of_primary_is_waited_for
    all_setup('primary' => 'agy', 'max_paused' => 1)
    agy_usage
    both_plan('review' => { 'write' => ['05-summary.md'], 'limit_times' => 1, 'limit_agent' => 'agy',
                            'limit_text' => 'CAPACITY_EXHAUSTED: 429 try again' })
    assert run_topic(clock: -> { NOW }), output
    assert_equal [300], @slept
    assert_equal [%w[discovery-claude claude], %w[discovery-codex codex], %w[review agy], %w[review agy]], phase_agents
    refute usage.key?('degraded')
  end

  def test_max_paused_expired_pause_agent_used_again
    all_setup('max_paused' => 1)
    ReviewRun::Pause.for(@state, 'claude').set(NOW + 3600, by: 'other')
    t = NOW
    r = runner(clock: -> { t })
    r.define_singleton_method(:run_session) do |rv, phase, prompt, log, usage|
      ret = super(rv, phase, prompt, log, usage)
      t += 7200 if phase.name == 'discovery-agy'
      ret
    end
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    assert ok, output
    assert_equal [%w[discovery-codex codex], %w[discovery-agy agy], %w[review claude]], phase_agents
    refute usage.key?('degraded')
    assert_empty @slept
  end

  def test_all_single_pool_runs_primary_only
    all_setup('agents' => %w[claude])
    assert run_topic, output
    assert_equal [%w[review claude]], phase_agents
    refute calls.first['note']
    refute calls.first['discovery_note']
    assert_equal [%w[review claude ok]], usage_rows
  end

  # runner killed during the first codex try, after codex committed its files
  def test_all_pending_base_reruns_its_discovery_only
    all_setup
    base = git('rev-parse', 'HEAD').strip
    FileUtils.mkdir_p(outdir('codex'))
    %w[01-design-review.md 02-code-review.md].each { |f| File.write(outdir('codex', f), "partial\n") }
    git('add', '-A', '--', OUT_REL)
    git('commit', '-q', '-m', 'codex discovery files')
    File.write(outdir('usage.json'), JSON.generate('agent_mode' => 'all', 'discovery_base' => base, 'phases' => []))
    assert run_topic, output
    assert_equal [%w[discovery-codex codex], %w[discovery-agy agy], %w[review claude]], phase_agents
    refute usage.key?('discovery_base')
    refute usage.key?('discovery_phase')
  end

  def test_all_failed_discovery_records_its_base_owner
    all_setup
    both_plan('discovery-agy' => { 'write' => ['02-code-review.md'], 'exit' => 1 })
    refute run_topic
    assert_equal 'discovery-agy', usage['discovery_phase']
    both_plan
    assert run_topic, output
    assert_equal %w[discovery-codex discovery-agy discovery-agy review], calls.map { |c| c['phase'] }
    refute usage.key?('discovery_phase')
  end

  def test_old_discovery_entry_resumes_by_output
    both_setup
    FileUtils.mkdir_p(outdir('codex'))
    %w[01-design-review.md 02-code-review.md].each { |f| File.write(outdir('codex', f), "old\n") }
    File.write(outdir('usage.json'), JSON.generate('agent_mode' => 'both', 'phases' => [
                                                     { 'phase' => 'discovery', 'agent' => 'codex', 'status' => 'ok' }
                                                   ]))
    git('add', '-A', '--', OUT_REL)
    git('commit', '-q', '-m', 'old both review, discovery done')
    assert run_topic, output
    assert_equal [%w[review claude]], phase_agents
    assert calls.first['note']
    assert_includes output, 'skip discovery-codex: codex/02-code-review.md exists'
  end

  CYBER = 'This content was flagged for possible cybersecurity risk. If this seems wrong, try rephrasing your request.'.freeze
  CREDITS = 'Your workspace is out of credits. Ask your workspace owner to refill in order to continue.'.freeze

  def test_all_refused_discovery_skips_it
    all_setup
    both_plan('discovery-codex' => { 'fail_text' => CYBER })
    r = runner(clock: -> { NOW })
    prompts = capture_prompts(r)
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    assert ok, output
    assert_equal [%w[discovery-codex codex], %w[discovery-agy agy], %w[review claude]], phase_agents
    row = usage_rows('reason').first
    assert_equal %w[discovery-codex codex skipped], row.first(3)
    assert_match(/\Arefused: This content was flagged/, row[3])
    assert_includes prompts.last, ReviewRun::Prompt.primary_note(["#{OUT_REL}/agy"])
    assert_equal true, usage['degraded']
    refute File.exist?(codex_pause_file)
    assert_includes output, 'codex refused the content, discovery skipped'
    assert_equal 'refused', usage_log.first['status']
  end

  def test_all_refused_review_moves_to_next
    all_setup('primary' => 'codex')
    both_plan('review' => { 'write' => ['05-summary.md'], 'fail_text' => CYBER, 'fail_agent' => 'codex' })
    r = runner(clock: -> { NOW })
    prompts = capture_prompts(r)
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    assert ok, output
    assert_equal [%w[discovery-claude claude], %w[discovery-agy agy], %w[review codex], %w[review claude]], phase_agents
    assert_equal [%w[discovery-claude claude ok], %w[discovery-agy agy ok], %w[review codex refused],
                  %w[review claude ok]], usage_rows
    assert_includes prompts.last, ReviewRun::Prompt.primary_note(["#{OUT_REL}/agy"])
    assert_equal true, usage['degraded']
    refute File.exist?(codex_pause_file)
    assert_includes output, 'primary codex refused the content, review runs on claude'
  end

  def test_alternate_refused_switches_without_pause
    project_yaml('agent' => 'alternate', 'agents' => %w[claude codex])
    prev_usage('claude')
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'fail_text' => CYBER }))
    assert run_topic(clock: -> { NOW }), output
    assert_equal %w[codex claude claude claude], agents_of(calls)
    assert_equal [%w[a codex refused], %w[a claude ok], %w[b claude ok], %w[c claude ok]],
                 usage['phases'].map { |p| p.values_at('phase', 'agent', 'status') }
    refute File.exist?(codex_pause_file)
    assert_empty @slept
    assert_includes output, 'codex refused the content, switching to claude'
  end

  def test_codex_mode_refused_fails
    project_yaml('agent' => 'codex')
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'fail_text' => CYBER }))
    refute run_topic(clock: -> { NOW })
    assert_equal %w[codex], agents_of(calls)
    assert_includes output, 'FAILED: phase a: codex error (error): This content was flagged'
    refute File.exist?(codex_pause_file)
  end

  def test_all_out_of_credits_skips_codex_discovery
    all_setup
    both_plan('discovery-codex' => { 'write' => ['02-code-review.md'], 'limit_times' => 1, 'limit_text' => CREDITS })
    assert run_topic(clock: -> { NOW }), output
    assert_equal [%w[discovery-codex codex], %w[discovery-agy agy], %w[review claude]], phase_agents
    assert_equal [%w[discovery-codex codex limit], %w[discovery-codex codex skipped], %w[discovery-agy agy ok],
                  %w[review claude ok]], usage_rows
    assert_equal NOW + 86_400 + ReviewRun::Runner::LIMIT_GRACE, ReviewRun::Pause.for(@state, 'codex').until_time
    assert_empty @slept
  end

  def test_prompt_names_running_agent
    all_setup
    r = runner
    prompts = capture_prompts(r)
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    assert ok, output
    assert_equal ["Agent: codex", "Agent: agy", "Agent: claude"], prompts.map { |pr| pr[/^Agent: \S+/] }
  end

  def test_finish_commits_findings_json
    plan(default_plan.merge('c' => { 'write' => ['c.md'], 'files' => { outdir('findings.json') => "{}\n" } }))
    assert run_topic, output
    assert_equal '', dirty(File.join(OUT_REL, 'findings.json'))
    assert_includes git('show', '--name-only', '--format=%s', 'HEAD'), "#{OUT_REL}/findings.json"
  end

  def test_failed_phase_leaves_findings_json_uncommitted
    plan(default_plan.merge('b' => { 'files' => { outdir('findings.json') => "{}\n" }, 'exit' => 1 }))
    refute run_topic
    refute_equal '', dirty(File.join(OUT_REL, 'findings.json'))
  end

  # agy /usage answer: Gemini group only
  def agy_usage(five_hour: 0.9, weekly: 0.95, five_reset: nil, weekly_reset: nil)
    far = Time.utc(2030, 1, 1)
    b = ->(win, frac, reset) { { 'window' => win, 'remaining_fraction' => frac, 'reset_time' => (reset || far).utc.iso8601 } }
    data = { 'status' => 'SUCCESS', 'command' => { 'name' => 'usage', 'data' => { 'groups' => [
      { 'name' => 'Gemini Models', 'buckets' => [b.('weekly', weekly, weekly_reset), b.('5h', five_hour, five_reset)] }
    ] } } }
    path = File.join(@root, 'agy-usage.json')
    File.write(path, JSON.generate(data))
    ENV['FAKE_AGY_USAGE'] = path
  end

  def cleaned
    path = ENV['FAKE_AGY_CLEANED']
    path && File.exist?(path) ? File.readlines(path, chomp: true) : []
  end

  def test_agy_mode_runs_every_phase_on_agy
    project_yaml('agent' => 'agy')
    agy_usage
    assert run_topic, output
    assert_equal %w[agy] * 3, agents_of(calls)
    calls.each { |c| assert_equal %w[--model gemini-4-neon], c['argv'][c['argv'].index('--model'), 2] }
    u = usage
    assert_equal %w[agy] * 3, agents_of(u['phases'])
    assert_equal %w[gemini-4-neon] * 3, u['phases'].map { |p| p['model'] }
    assert_equal [nil] * 3, u['phases'].map { |p| p['cost_usd'] }
    assert_equal '1.5.99', u['agy_version']
    u['phases'].each do |p|
      assert_equal 'Gemini Models', p.dig('quota', 'group')
      assert_equal({ 'five_hour' => 0.9, 'weekly' => 0.95 }, p.dig('quota', 'before'))
      assert_equal({ 'five_hour' => 0.9, 'weekly' => 0.95 }, p.dig('quota', 'after'))
      assert_equal 5, p['reasoning_tokens']
      assert_equal 'xhigh', p['effort']
    end
    assert_includes output, 'agent agy (agy)'
    assert_equal %w[agy] * 3, agents_of(usage_log)
    assert_equal [5] * 3, usage_log.map { |l| l['reasoning_tokens'] }
  end

  def test_agy_quota_failure_does_not_fail_phase
    project_yaml('agent' => 'agy')
    assert run_topic, output
    usage['phases'].each { |p| refute p.key?('quota'), p['phase'] }
  end

  def test_agy_conversation_deleted_after_success
    project_yaml('agent' => 'agy')
    ENV['FAKE_AGY_CLEANED'] = File.join(@root, 'cleaned')
    assert run_topic, output
    assert_equal usage['phases'].map { |p| p['session_id'] }, cleaned
    reset_run
    FileUtils.rm_f(ENV['FAKE_AGY_CLEANED'])
    plan(default_plan.merge('b' => { 'fail_text' => 'boom' }))
    refute run_topic
    assert_equal ['fake-a-0'], cleaned
  end

  def test_agy_limit_reset_from_quota
    project_yaml('agent' => 'agy')
    agy_usage(five_hour: 0.0, five_reset: NOW + 3600)
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'limit_times' => 1 }))
    assert run_topic(clock: -> { NOW }), output
    assert_equal [3600 + ReviewRun::Runner::LIMIT_GRACE], @slept
    assert_equal [%w[a agy limit], %w[a agy ok], %w[b agy ok], %w[c agy ok]],
                 usage['phases'].map { |p| p.values_at('phase', 'agent', 'status') }
    refute File.exist?(File.join(@state, 'paused-agy'))
  end

  def test_agy_limit_without_exhausted_bucket_waits_min
    project_yaml('agent' => 'agy')
    agy_usage(five_hour: 0.5)
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'limit_times' => 1 }))
    assert run_topic(clock: -> { NOW }), output
    assert_equal [ReviewRun::Runner::LIMIT_MIN_WAIT], @slept
  end

  def test_agy_limit_without_quota_waits_fallback
    project_yaml('agent' => 'agy')
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'limit_times' => 1 }))
    assert run_topic(clock: -> { NOW }), output
    assert_equal [ReviewRun::Runner::LIMIT_FALLBACK_WAIT + ReviewRun::Runner::LIMIT_GRACE], @slept
  end

  def test_alternate_three_rotates_from_previous
    project_yaml('agent' => 'alternate')
    { 'codex' => 'agy', 'agy' => 'claude', 'claude' => 'codex' }.each do |prev, want|
      reset_run
      prev_usage(prev)
      assert run_topic, output
      assert_equal [want] * 3, agents_of(calls), "previous #{prev}"
    end
    assert_equal %w[claude codex agy], usage['agents']
  end

  def test_alternate_pool_subset
    project_yaml('agent' => 'alternate', 'agents' => %w[claude agy])
    prev_usage('claude')
    assert run_topic, output
    assert_equal %w[agy] * 3, agents_of(calls)
    reset_run
    prev_usage('agy')
    assert run_topic, output
    assert_equal %w[claude] * 3, agents_of(calls)
  end

  def test_alternate_limit_moves_to_next_unpaused
    project_yaml('agent' => 'alternate')
    prev_usage('agy')
    ReviewRun::Pause.for(@state, 'codex').set(NOW + 7200, by: 'other')
    plan(default_plan.merge('a' => { 'write' => ['a.md'], 'limit_times' => 1, 'limit_agent' => 'claude' }))
    assert run_topic(clock: -> { NOW }), output
    assert_equal %w[claude agy agy agy], agents_of(calls)
    assert_includes output, 'usage limit on claude, switching to agy'
    assert_empty @slept
  end

  def test_warns_on_gemini_key
    ENV['GEMINI_API_KEY'] = 'x'
    assert run_topic, output
    refute_includes output, 'GEMINI_API_KEY'
    reset_run
    project_yaml('agent' => 'agy')
    assert run_topic, output
    assert_includes output, 'WARNING: GEMINI_API_KEY is set; agy may bill the API key'
  end

  def test_cli_agent_flag_agy
    out, st = cli('--agent', 'agy', 'p', 't1')
    assert st.success?, out
    assert_equal %w[agy] * 3, agents_of(calls)
  end

  def format2_setup(agent: 'both', output: 'assessment.md')
    write_manifest([{ 'name' => 'review', 'prompt' => '01-review.md', 'output' => output, 'format' => 2 }],
                   route: 'findings')
    File.write(File.join(@ws, 'p', 'project.yaml'),
               YAML.dump('name' => 'p', 'review' => { 'phases' => 'p', 'route' => 'findings', 'agent' => agent },
                         'build' => { 'default_config' => 'c' }))
    FileUtils.mkdir_p(File.join(@ws, 'p', 'builds', 't1', 'c', 'install', 'bin'))
    prev = File.join(@ws, 'p', 'findings', 't1', 'v1')
    FileUtils.mkdir_p([File.join(prev, 'findings'), File.join(prev, 'tests')])
    ReviewRun::Finding.new({ 'id' => 'F001', 'kind' => 'code', 'title' => 'carried', 'state' => 'open',
                             'repro' => 'tests/F001.sh', 'history' => [{ 'v' => 1, 'repro' => 1, 'state' => 'open' }] },
                           "body\n").write(File.join(prev, 'findings', 'F001.md'))
    File.write(File.join(prev, 'tests', 'F001.sh'), "exit 1\n")
    File.write(File.join(prev, '05-summary.md'), "x\n")
    File.write(File.join(prev, 'metadata.json'), "{}\n")
    git('add', '-A', '--', 'p')
    git('commit', '-q', '-m', 'format2 setup')
    format2_plan
  end

  def format2_plan(steps = {})
    plan({ 'discovery-codex' => { 'write' => %w[findings/F002.md tests/F002.sh], 'commit' => false },
           'review' => { 'write' => ['assessment.md'] } }.merge(steps))
  end

  def run_with_prompts(**kw)
    r = runner(**kw)
    prompts = []
    r.define_singleton_method(:run_session) do |rv, phase, prompt, log, usage|
      prompts << prompt
      super(rv, phase, prompt, log, usage)
    end
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    [ok, prompts]
  end

  def carry_commits
    git('log', '--format=%s').lines.count { |l| l.strip == 'review(t1): carry findings (runner)' }
  end

  def test_format2_runs_carry_before_first_phase
    format2_setup
    rerun = "#{OUT_REL}/rerun.json"
    tracked = -> { git('ls-files', rerun).strip }
    r = runner
    seen = []
    r.define_singleton_method(:run_session) do |rv, phase, prompt, log, usage|
      seen << [phase.name, tracked.call]
      super(rv, phase, prompt, log, usage)
    end
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    assert ok, output
    assert_equal ['discovery-codex', rerun], seen.first
    assert_equal 1, carry_commits
    data = JSON.parse(File.read(outdir('rerun.json')))
    assert_equal 1, data['previous']
    assert_equal 1, data['findings']['F001']['repro']
    assert_equal "#{OUT_REL}/findings/F001.md\n", git('ls-files', "#{OUT_REL}/findings/F001.md")
    assert_includes output, 'carry F001: repro 1'
  end

  def test_format2_carry_without_default_config_records_no_build
    format2_setup(agent: 'claude')
    File.write(File.join(@ws, 'p', 'project.yaml'),
               YAML.dump('name' => 'p', 'review' => { 'phases' => 'p', 'route' => 'findings', 'agent' => 'claude' }))
    assert run_topic, output
    assert_equal 'no build', JSON.parse(File.read(outdir('rerun.json')))['findings']['F001']['note']
  end

  def test_format2_commits_uncommitted_carry_on_resume
    format2_setup
    FileUtils.mkdir_p(outdir)
    ReviewRun::Carry.new(workspace_dir: @ws, project: 'p', topic: 't1', version: 2, outdir: OUT_REL,
                         prev_dir: 'p/findings/t1/v1', pgbin: nil, master_pgbin: nil, out: StringIO.new).run
    carried = "#{OUT_REL}/findings/F001.md"
    format2_plan('discovery-codex' => { 'write' => %w[findings/F002.md], 'commit' => false,
                                        'files' => { File.join(@ws, carried) => 'edited' } })
    refute run_topic
    assert_equal 1, carry_commits
    assert_includes git('log', '--format=%s', '--', "#{OUT_REL}/rerun.json"), 'carry findings (runner)'
    assert_includes git('log', '--format=%s', '--', carried), 'carry findings (runner)'
    assert_includes output, "discovery modified or wrote outside findings: #{carried}"
  end

  def test_format2_carry_error_fails_review
    format2_setup
    FileUtils.mkdir_p(outdir('findings'))
    File.write(outdir('findings', 'F001.md'), "not a finding\n")
    refute run_topic
    assert_empty calls
    assert_includes output, 'FAILED: carry:'
  end

  def test_format2_single_agent_runs_carry
    format2_setup(agent: 'claude')
    ok, prompts = run_with_prompts
    assert ok, output
    assert_equal [%w[review claude]], phase_agents
    assert_equal 1, carry_commits
    assert_equal OUT_REL, calls[0]['outdir']
    refute_includes prompts[0], 'already ran a discovery pass'
  end

  def test_format2_resume_skips_carry
    format2_setup
    format2_plan('review' => { 'write' => ['assessment.md'], 'exit' => 1 })
    refute run_topic
    history = ReviewRun::Finding.parse(outdir('findings', 'F001.md')).header['history']
    assert_equal 2, history.size

    format2_plan
    assert run_topic, output
    refute_includes output, 'carry F001'
    assert_equal 1, carry_commits
    assert_equal history, ReviewRun::Finding.parse(outdir('findings', 'F001.md')).header['history']
    assert_includes output, 'skip discovery-codex: done earlier'
    assert_equal %w[discovery-codex review review], calls.map { |c| c['phase'] }
  end

  def test_format2_discovery_shares_outdir
    format2_setup
    ok, prompts = run_with_prompts
    assert ok, output
    assert_equal [%w[discovery-codex codex], %w[review claude]], phase_agents
    assert_equal [OUT_REL, OUT_REL], calls.map { |c| c['outdir'] }
    assert_includes prompts[0], "Output directory: #{OUT_REL}\n"
    assert_includes prompts[0], ReviewRun::Prompt::DISCOVERY_NOTE_V2
    refute_includes prompts[0], ReviewRun::Prompt::DISCOVERY_NOTE
    assert_includes prompts[1], ReviewRun::Prompt.primary_note_v2(['codex'])
    refute_includes prompts[1], ReviewRun::Prompt::DISCOVERY_NOTE_V2
    refute File.exist?(outdir('codex'))
  end

  def test_format2_replay_seeds_no_agent_dir
    format2_setup
    FileUtils.mkdir_p(outdir)
    File.write(outdir('discussion.txt'), "thread\n")
    ok, = run_with_prompts(replay: true)
    assert ok, output
    refute File.exist?(outdir('codex'))
    assert_equal "thread\n", File.read(outdir('discussion.txt'))
  end

  def test_format2_skipped_discovery_no_primary_note
    format2_setup
    ReviewRun::Pause.for(@state, 'codex').set(NOW + (3 * 86_400), by: 'other')
    ok, prompts = run_with_prompts(clock: -> { NOW })
    assert ok, output
    assert_equal [%w[review claude]], phase_agents
    refute_includes prompts[0], 'already ran a discovery pass'
  end

  def test_format2_guard_allows_new_findings
    format2_setup
    format2_plan('discovery-codex' => { 'write' => %w[findings/F002.md tests/F002.sh tests/F002/a.sql discussion.txt],
                                        'commit' => false })
    assert run_topic, output
    added = %W[#{OUT_REL}/discussion.txt #{OUT_REL}/findings/F002.md #{OUT_REL}/tests/F002.sh
               #{OUT_REL}/tests/F002/a.sql]
    commit = git('log', '--format=%H %s').lines.find { |l| l.include?('review(t1): codex discovery (runner)') }
    assert commit
    assert_equal added, git('show', '--name-only', '--format=', commit.split.first).lines.map(&:strip) & added
    assert_equal '', dirty('p/findings')
    assert_equal [%w[discovery-codex codex ok], %w[review claude ok]], usage_rows
  end

  def test_format2_guard_rejects_edit_of_existing
    format2_setup
    carried = "#{OUT_REL}/findings/F001.md"
    format2_plan('discovery-codex' => { 'write' => %w[findings/F002.md], 'commit' => false,
                                        'files' => { File.join(@ws, carried) => 'edited' } })
    refute run_topic
    assert_equal %w[discovery-codex], calls.map { |c| c['phase'] }
    assert_includes output, "discovery modified or wrote outside findings: #{carried}"
    assert_equal 'failed', usage_rows.first[2]
  end

  def test_format2_guard_rejects_committed_edit_of_existing
    format2_setup
    carried = "#{OUT_REL}/findings/F001.md"
    format2_plan('discovery-codex' => { 'write' => %w[findings/F002.md], 'commit' => false,
                                        'files' => { File.join(@ws, carried) => 'edited' }, 'commit_files' => true })
    refute run_topic
    assert_includes output, "discovery modified or wrote outside findings: #{carried}"
    assert_equal '', dirty(carried)
  end

  def test_format2_guard_rejects_tests_for_existing_finding
    format2_setup
    format2_plan('discovery-codex' => { 'write' => %w[findings/F002.md tests/F002.sh tests/F001/a.sql],
                                        'commit' => false })
    refute run_topic
    assert_includes output, "discovery modified or wrote outside findings: #{OUT_REL}/tests/F001/a.sql"
  end

  def test_format2_guard_rejects_script_for_existing_finding
    format2_setup
    format2_plan('discovery-codex' => { 'write' => %w[findings/F002.md tests/F002.sh tests/F001.sh],
                                        'commit' => false })
    git('rm', '-q', 'p/findings/t1/v1/tests/F001.sh')
    git('commit', '-q', '-m', 'drop script')
    refute run_topic
    assert_includes output, "discovery modified or wrote outside findings: #{OUT_REL}/tests/F001.sh"
  end

  def test_format2_resume_after_crashed_discovery_keeps_base
    format2_setup
    carried = "#{OUT_REL}/findings/F001.md"
    format2_plan('discovery-codex' => { 'write' => %w[findings/F002.md], 'commit' => false,
                                        'files' => { File.join(@ws, carried) => 'edited' }, 'commit_files' => true })
    r = runner
    r.define_singleton_method(:run_session) do |rv, phase, prompt, log, usage|
      super(rv, phase, prompt, log, usage)
      raise Interrupt
    end
    assert_raises(Interrupt) { capture_io { r.run_topic(project: 'p', topic: 't1') } }
    base = usage['discovery_base']
    assert_equal 'discovery-codex', usage['discovery_phase']
    assert_equal base, git('log', '-1', '--format=%H', '--grep', 'carry findings (runner)').strip
    assert_equal '', dirty(carried)

    format2_plan
    refute run_topic
    assert_equal %w[discovery-codex discovery-codex], calls.map { |c| c['phase'] }
    assert_includes output, "discovery modified or wrote outside findings: #{carried}"
    assert_equal base, usage['discovery_base']
  end

  def test_format2_guard_rejects_deleted_test_and_new_other_file
    format2_setup
    script = File.join(@ws, OUT_REL, 'tests', 'F001.sh')
    format2_plan('discovery-codex' => { 'write' => %w[findings/F002.md 02-checks.md], 'commit' => false })
    r = runner
    r.define_singleton_method(:run_session) do |rv, phase, prompt, log, usage|
      FileUtils.rm_f(script) if phase.name == 'discovery-codex'
      super(rv, phase, prompt, log, usage)
    end
    ok = nil
    capture_io { ok = r.run_topic(project: 'p', topic: 't1') }
    refute ok
    assert_includes output, "discovery modified or wrote outside findings: #{OUT_REL}/02-checks.md, " \
                            "#{OUT_REL}/tests/F001.sh"
  end

  def test_format2_finish_runs_findings_build
    format2_setup
    assert run_topic, output
    assert_equal 'review(t1): add usage', git('log', '-1', '--format=%s').strip
    assert_includes git('show', '--name-only', '--format=', 'HEAD').lines.map(&:strip), "#{OUT_REL}/05-summary.md"
    assert_equal "built\n", git('show', "HEAD:#{OUT_REL}/05-summary.md")
    assert_equal '', dirty('p/findings')
  end

  def test_format2_finish_commits_review_files
    format2_setup(agent: 'claude', output: '05-summary.md')
    files = %w[assessment.md 02-checks.md findings/F002.md tests/F002.sh tests/F002/a.sql]
    format2_plan('review' => { 'write' => files, 'commit' => false })
    assert run_topic, output
    assert_equal '', dirty('p/findings')
    last = git('show', '--name-only', '--format=', 'HEAD').lines.map(&:strip)
    files.each { |f| assert_includes last, "#{OUT_REL}/#{f}" }
  end

  def test_format2_route_phase_runs_findings_build_before_output_check
    format2_setup(agent: 'claude', output: '05-summary.md')
    format2_plan('review' => { 'write' => %w[findings/F002.md assessment.md] })
    assert run_topic, output
    assert_equal [%w[review claude ok]], usage_rows
    assert_equal "built\n", git('show', "HEAD:#{OUT_REL}/05-summary.md")
    assert_includes git('log', '--format=%s'), 'review(t1): review output (runner)'
    assert_equal '', dirty('p/findings')
  end

  def test_format2_route_phase_without_assessment_fails
    format2_setup(agent: 'claude', output: '05-summary.md')
    format2_plan('review' => { 'write' => %w[findings/F002.md] })
    refute run_topic
    assert_includes output, 'phase review: assessment.md missing'
    refute File.exist?(outdir('05-summary.md'))
    assert_equal 'failed', usage_rows.first[2]
  end

  def test_format2_route_phase_findings_build_failure_warns
    format2_setup(agent: 'claude', output: '05-summary.md')
    File.write(File.join(@base, 'bin', 'findings-build'), "#!/bin/sh\necho boom\nexit 1\n")
    refute run_topic
    assert_includes output, 'WARNING: findings-build failed (continuing)'
    assert_includes output, "output #{OUT_REL}/05-summary.md missing"
  end

  def test_format1_route_phase_skips_findings_build
    both_setup
    both_plan('review' => { 'write' => ['00-overview.md'] })
    refute run_topic
    assert_includes output, "output #{OUT_REL}/05-summary.md missing"
    refute File.exist?(outdir('05-summary.md'))
  end

  def test_format2_missing_findings_build_warns
    format2_setup(agent: 'claude')
    FileUtils.rm_f(File.join(@base, 'bin', 'findings-build'))
    assert run_topic, output
    assert_includes output, 'WARNING: findings-build:'
    refute File.exist?(outdir('05-summary.md'))
  end

  def test_format1_finish_skips_findings_build
    assert run_topic, output
    refute File.exist?(outdir('05-summary.md'))
    refute File.exist?(outdir('rerun.json'))
  end

  NOTE_V1 = 'Unchanged since v1 (rebase only); findings carried, reproducers rerun.'.freeze
  ASSESSMENT = "**Post:** nothing to post\n**Idea verdict:** ENDORSED\n**Design verdict:** SOUND\n" \
               "**Readiness:** ready\n\nLooks fine.\n".freeze

  def rgit(*args)
    out, st = Open3.capture2e('git', '-C', File.join(@ws, 'p', 'review', 't1'), *args)
    raise "git #{args.join(' ')}: #{out}" unless st.success?

    out.strip
  end

  def rcommit(file, body, msg)
    File.write(File.join(@ws, 'p', 'review', 't1', file), body)
    rgit('add', file)
    rgit('commit', '-q', '-m', msg)
    rgit('rev-parse', 'HEAD')
  end

  # v1 series on base1, v2 on base2: rebased, or with patch p2 changed
  def review_series(changed: false)
    rgit('init', '-q', '-b', 'main')
    rgit('config', 'user.email', 'test@example.com')
    rgit('config', 'user.name', 'test')
    rgit('config', 'commit.gpgsign', 'false')
    old_base = rcommit('base.txt', "one\n", 'base1')
    rcommit('p1.txt', "p1\n", 'patch p1')
    old_head = rcommit('p2.txt', "p2\n", 'patch p2')
    rgit('checkout', '-q', '-b', 'new', old_base)
    new_base = rcommit('base.txt', "one\ntwo\n", 'base2')
    rgit('cherry-pick', changed ? "#{old_base}..#{old_head}~1" : "#{old_base}..#{old_head}")
    rcommit('p2.txt', "p2\nmore\n", 'patch p2') if changed
    File.write(File.join(@ws, 'p', 'review', 't1', 'metadata.json'),
               JSON.generate('version' => 2, 'base_commit' => new_base, 'head_commit' => rgit('rev-parse', 'HEAD')))
    prev = File.join(@ws, 'p', 'findings', 't1', 'v1')
    FileUtils.mkdir_p(prev)
    File.write(File.join(prev, 'metadata.json'), JSON.generate('base_commit' => old_base, 'head_commit' => old_head))
    git('add', '-A', '--', 'p/findings')
    git('commit', '-q', '--allow-empty', '-m', 'prev series')
  end

  def triage_setup(changed: false, agent: 'both')
    format2_setup(agent: agent)
    prev = File.join(@ws, 'p', 'findings', 't1', 'v1')
    File.write(File.join(prev, 'assessment.md'), ASSESSMENT)
    File.write(File.join(prev, '02-checks.md'), "## What was checked\n\nall\n")
    review_series(changed: changed)
  end

  def triage_plan(steps = {})
    format2_plan({ 'commits' => { 'text' => '{"class": "minor", "reason": "small", "changed_files": ["p2.txt"]}' } }
                 .merge(steps))
  end

  def test_triage_identical_skips_agents
    triage_setup
    assert run_topic, output
    assert_empty calls
    assert_equal 'identical', JSON.parse(File.read(outdir('triage.json')))['class']
    assert_equal [['discovery-codex', 'codex', 'skipped', 'identical to v1'],
                  ['review', 'claude', 'skipped', 'identical to v1']], usage_rows('reason')
    assert_equal "**Post:** nothing to post\n**Idea verdict:** ENDORSED\n**Design verdict:** SOUND\n" \
                 "**Readiness:** ready\n\n#{NOTE_V1}\n\nLooks fine.\n", File.read(outdir('assessment.md'))
    assert_equal "## What was checked\n\nall\n", File.read(outdir('02-checks.md'))
    assert_equal "built\n", git('show', "HEAD:#{OUT_REL}/05-summary.md")
    %w[triage.json assessment.md 02-checks.md usage.json].each do |f|
      assert_equal "#{OUT_REL}/#{f}", git('ls-files', "#{OUT_REL}/#{f}").strip
    end
    assert_equal 1, carry_commits
    assert_equal '', dirty('p/findings')

    assert run_topic, output
    assert_empty calls
    assert_equal 2, usage['phases'].size
  end

  def test_triage_changed_runs_agents_and_logs_usage
    triage_setup(changed: true, agent: 'claude')
    triage_plan
    assert run_topic, output
    assert_equal %w[commits review], calls.map { |c| c['phase'] }
    argv = calls.first['argv']
    assert_equal 'haiku', argv[argv.index('--model') + 1]
    assert_equal '', argv[argv.index('--tools') + 1]
    refute_includes calls.last['argv'], '--tools'
    data = JSON.parse(File.read(outdir('triage.json')))
    assert_equal %w[minor haiku], data.values_at('class', 'model')
    assert_equal [%w[triage claude ok haiku], %w[review claude ok opus]], usage_rows('model')
    row = usage_log.first
    assert_equal %w[triage claude haiku ok], row.values_at('phase', 'agent', 'model', 'status')
    assert_equal "#{OUT_REL}/triage.json", git('ls-files', "#{OUT_REL}/triage.json").strip
    assert_includes git('log', '--format=%s', '--', "#{OUT_REL}/triage.json"), 'review(t1): triage (runner)'
  end

  def test_triage_disabled
    triage_setup(changed: true, agent: 'claude')
    triage_plan
    File.write(File.join(@ws, 'p', 'project.yaml'),
               YAML.dump('name' => 'p', 'review' => { 'phases' => 'p', 'route' => 'findings', 'agent' => 'claude',
                                                      'triage' => false }))
    git('commit', '-q', '-am', 'no triage')
    assert run_topic, output
    refute File.exist?(outdir('triage.json'))
    assert_equal %w[review], calls.map { |c| c['phase'] }
  end

  def test_triage_resume_no_second_call
    triage_setup(changed: true, agent: 'claude')
    triage_plan('review' => { 'write' => ['assessment.md'], 'exit' => 1 })
    refute run_topic
    triage_plan
    assert run_topic, output
    assert_equal %w[commits review review], calls.map { |c| c['phase'] }
    assert_equal 1, git('log', '--format=%s').lines.count { |l| l.strip == 'review(t1): triage (runner)' }
    assert_equal 1, usage['phases'].count { |p| p['phase'] == 'triage' }
  end

  def test_triage_fallback_runs_full_review
    triage_setup(changed: true, agent: 'claude')
    triage_plan('commits' => { 'text' => 'no json here' })
    assert run_topic, output
    assert_equal %w[commits review], calls.map { |c| c['phase'] }
    data = JSON.parse(File.read(outdir('triage.json')))
    assert_equal ['redesign', 'unparseable output'], data.values_at('class', 'fallback')
    assert_equal [%w[triage claude failed], %w[review claude ok]], usage_rows
    assert_equal 'failed', usage_log.first['status']
  end

  def test_triage_not_started_mid_review
    triage_setup
    FileUtils.mkdir_p(outdir)
    File.write(outdir('usage.json'), JSON.generate('phases' => [
                                                     { 'phase' => 'discovery-codex', 'agent' => 'codex', 'status' => 'ok' }
                                                   ]))
    assert run_topic, output
    refute File.exist?(outdir('triage.json'))
    assert_equal %w[review], calls.map { |c| c['phase'] }
  end

  def test_triage_row_ignored_by_alternate_resume
    project_yaml('agent' => 'alternate', 'agents' => %w[claude codex])
    prev_usage('claude')
    FileUtils.mkdir_p(outdir)
    File.write(outdir('usage.json'), JSON.generate('phases' => [
                                                     { 'phase' => 'triage', 'agent' => 'claude', 'status' => 'ok',
                                                       'model' => 'haiku', 'cost_usd' => 0.1, 'duration_ms' => 1 }
                                                   ]))
    assert run_topic, output
    assert_equal %w[codex] * 3, agents_of(calls)
  end

  def test_triage_error_after_call_logs_usage
    triage_setup(changed: true, agent: 'claude')
    triage_plan('commits' => { 'text' => '{"class": "minor", "reason": "r", "changed_files": []}',
                               'files' => { outdir('triage.json', 'x') => '' } })
    assert run_topic, output
    assert_equal %w[commits review], calls.map { |c| c['phase'] }
    assert_includes output, 'WARNING: triage: Errno::EISDIR'
    row = usage['phases'].first
    assert_equal %w[triage claude failed], row.values_at('phase', 'agent', 'status')
    assert_equal 0.5, row['cost_usd']
    assert_equal %w[triage failed], usage_log.first.values_at('phase', 'status')
  end

  def test_triage_identical_all_mode
    triage_setup
    File.write(File.join(@ws, 'p', 'project.yaml'),
               YAML.dump('name' => 'p', 'review' => { 'phases' => 'p', 'route' => 'findings', 'agent' => 'all' },
                         'build' => { 'default_config' => 'c' }))
    git('commit', '-q', '-am', 'all')
    assert run_topic, output
    assert_empty calls
    assert_equal [['discovery-codex', 'codex', 'skipped', 'identical to v1'],
                  ['discovery-agy', 'agy', 'skipped', 'identical to v1'],
                  ['review', 'claude', 'skipped', 'identical to v1']], usage_rows('reason')
    assert_equal "built\n", git('show', "HEAD:#{OUT_REL}/05-summary.md")
  end

  def test_format1_no_triage
    prev_usage(nil)
    FileUtils.mkdir_p(File.join(@ws, 'p', 'findings', 't1', 'v1', 'findings'))
    review_series
    assert run_topic, output
    refute File.exist?(outdir('triage.json'))
    assert_equal %w[a b c], calls.map { |c| c['phase'] }
  end

  def test_triage_identical_previous_keeps_rotation
    project_yaml('agent' => 'alternate', 'agents' => %w[claude codex])
    v0 = File.join(@ws, 'p', 'findings', 't1', 'v0')
    v1 = File.join(@ws, 'p', 'findings', 't1', 'v1')
    FileUtils.mkdir_p([v0, v1])
    [v0, v1].each { |d| File.write(File.join(d, '05-summary.md'), "x\n") }
    File.write(File.join(v0, 'usage.json'),
               JSON.generate('phases' => [{ 'phase' => 'review', 'agent' => 'codex', 'status' => 'ok' }]))
    File.write(File.join(v1, 'usage.json'),
               JSON.generate('phases' => [{ 'phase' => 'review', 'agent' => 'claude', 'status' => 'skipped' }]))
    File.write(File.join(v1, 'triage.json'), JSON.generate('class' => 'identical', 'previous' => 0))
    git('add', '-A', '--', 'p/findings')
    git('commit', '-q', '-m', 'prev')
    assert run_topic, output
    assert_equal %w[claude] * 3, agents_of(calls)
  end

  def test_triage_identical_carries_overview_and_design
    triage_setup
    prev = File.join(@ws, 'p', 'findings', 't1', 'v1')
    File.write(File.join(prev, '00-overview.md'), "# Overview\n\nv1\n")
    File.write(File.join(prev, '01-design-review.md'),
               "Carried from v0, triage minor: design review not rerun.\n# Design\n\nok\n")
    git('add', '-A', '--', 'p/findings')
    git('commit', '-q', '-m', 'prev docs')
    assert run_topic, output
    assert_empty calls
    assert_equal "# Overview\n\nv1\n", File.read(outdir('00-overview.md'))
    assert_equal "Carried from v1, triage identical: design review not rerun.\n# Design\n\nok\n",
                 File.read(outdir('01-design-review.md'))
    %w[00-overview.md 01-design-review.md].each do |f|
      assert_equal "#{OUT_REL}/#{f}", git('ls-files', "#{OUT_REL}/#{f}").strip
    end
    assert_equal '', dirty('p/findings')
  end

  def test_triage_identical_chained_one_note
    triage_setup
    prev = File.join(@ws, 'p', 'findings', 't1', 'v1')
    File.write(File.join(prev, 'assessment.md'),
               "**Post:** nothing to post\n**Idea verdict:** ENDORSED\n**Design verdict:** SOUND\n" \
               "**Readiness:** ready\n\nUnchanged since v0 (rebase only); findings carried, reproducers rerun.\n" \
               "\nLooks fine.\n")
    git('add', '-A', '--', 'p/findings')
    git('commit', '-q', '-m', 'chained')
    assert run_topic, output
    assert_equal "**Post:** nothing to post\n**Idea verdict:** ENDORSED\n**Design verdict:** SOUND\n" \
                 "**Readiness:** ready\n\n#{NOTE_V1}\n\nLooks fine.\n", File.read(outdir('assessment.md'))
  end

  def test_triage_identical_rerun_needing_agent_runs_review
    triage_setup(agent: 'claude')
    File.write(File.join(@ws, 'p', 'findings', 't1', 'v1', 'tests', 'F001.sh'), "exit 0\n")
    git('commit', '-q', '-am', 'repro gone')
    assert run_topic, output
    data = JSON.parse(File.read(outdir('triage.json')))
    assert_equal 'minor', data['class']
    assert_includes data['reason'], 'F001'
    assert_equal %w[review], calls.map { |c| c['phase'] }
  end

  def test_replay_skips_triage
    triage_setup(agent: 'claude')
    assert run_topic(replay: true), output
    refute File.exist?(outdir('triage.json'))
    assert_equal %w[review], calls.map { |c| c['phase'] }
  end

  def test_triage_disabled_removes_stale_triage
    triage_setup(changed: true, agent: 'claude')
    triage_plan
    FileUtils.mkdir_p(outdir)
    File.write(outdir('triage.json'), JSON.generate('class' => 'minor', 'previous' => 1))
    git('add', '--', "#{OUT_REL}/triage.json")
    project_yaml_triage_off
    assert_equal "#{OUT_REL}/triage.json", git('ls-files', "#{OUT_REL}/triage.json").strip
    assert run_topic, output
    refute File.exist?(outdir('triage.json'))
    assert_equal '', git('ls-files', "#{OUT_REL}/triage.json")
    assert_equal '', dirty('p/findings')
    assert_equal %w[review], calls.map { |c| c['phase'] }
  end

  def test_triage_disabled_removes_untracked_triage
    triage_setup(changed: true, agent: 'claude')
    triage_plan
    FileUtils.mkdir_p(outdir)
    File.write(outdir('triage.json'), JSON.generate('class' => 'minor', 'previous' => 1))
    project_yaml_triage_off
    assert run_topic, output
    refute File.exist?(outdir('triage.json'))
    assert_equal %w[review], calls.map { |c| c['phase'] }
  end

  def project_yaml_triage_off
    File.write(File.join(@ws, 'p', 'project.yaml'),
               YAML.dump('name' => 'p', 'review' => { 'phases' => 'p', 'route' => 'findings', 'agent' => 'claude',
                                                      'triage' => false }))
    git('commit', '-q', '-am', 'no triage')
  end

  def add_discovery_on(list, extra = {})
    path = File.join(@ws, 'p', 'project.yaml')
    project = YAML.safe_load_file(path)
    project['review'].merge!({ 'discovery_on' => list }.merge(extra))
    File.write(path, YAML.dump(project))
    git('commit', '-q', '-am', 'discovery_on')
  end

  def discovery_on_setup(list, extra = {})
    triage_setup(changed: true)
    add_discovery_on(list, extra)
  end

  def triage_class(cls)
    triage_plan('commits' => { 'text' => %({"class": "#{cls}", "reason": "r", "changed_files": []}) })
  end

  def test_discovery_on_small_change_runs_primary_alone
    discovery_on_setup(%w[major redesign])
    triage_class('minor')
    ok, prompts = run_with_prompts
    assert ok, output
    assert_equal %w[commits review], calls.map { |c| c['phase'] }
    refute_includes prompts.last, 'already ran a discovery pass'
    assert_equal [['triage', 'claude', 'ok', nil], ['discovery-codex', 'codex', 'skipped', 'triage minor'],
                  ['review', 'claude', 'ok', nil]], usage_rows('reason')
    refute usage.key?('degraded')
    assert_includes output, 'triage minor: discovery skipped'
    assert_equal '', dirty('p/findings')

    assert run_topic, output
    assert_equal 2, calls.size
    assert_equal 3, usage['phases'].size
  end

  def test_discovery_on_rerun_of_finished_review_leaves_usage_alone
    discovery_on_setup(%w[major redesign])
    triage_class('minor')
    assert run_topic, output
    u = usage
    u['claude_version'] = '1.0.0'
    File.write(outdir('usage.json'), JSON.pretty_generate(u) + "\n")
    git('commit', '-q', '-am', 'older claude wrote it')
    assert run_topic, output
    assert_equal '', dirty('p/findings')
    assert_equal '1.0.0', usage['claude_version']
  end

  def test_discovery_on_finished_review_gets_no_skip_rows
    triage_setup(changed: true, agent: 'claude')
    triage_class('minor')
    assert run_topic, output
    rows = usage_rows
    add_discovery_on(%w[major redesign], 'agent' => 'both')
    head = git('rev-parse', 'HEAD').strip
    assert run_topic, output
    assert_equal rows, usage_rows
    assert_equal head, git('rev-parse', 'HEAD').strip
  end

  def test_discovery_on_listed_class_runs_discovery
    discovery_on_setup(%w[major redesign])
    triage_class('major')
    assert run_topic, output
    assert_equal %w[commits discovery-codex review], calls.map { |c| c['phase'] }
  end

  def test_discovery_on_empty_list_skips_redesign
    discovery_on_setup([])
    triage_class('redesign')
    assert run_topic, output
    assert_equal %w[commits review], calls.map { |c| c['phase'] }
    assert_equal 'triage redesign', usage['phases'][1]['reason']
  end

  def test_discovery_on_fallback_runs_primary_alone
    discovery_on_setup(%w[major redesign])
    triage_plan('commits' => { 'text' => 'no json here' })
    assert run_topic, output
    assert_equal [%w[triage claude failed], %w[discovery-codex codex skipped], %w[review claude ok]], usage_rows
    assert_equal 'triage fallback', usage['phases'][1]['reason']
  end

  def test_discovery_on_no_triage_result_runs_primary_alone
    format2_setup
    add_discovery_on(%w[major redesign])
    assert run_topic, output
    assert_equal [['discovery-codex', 'codex', 'skipped', 'no triage'], ['review', 'claude', 'ok', nil]],
                 usage_rows('reason')
  end

  def test_discovery_on_first_version_runs_discovery
    discovery_on_setup(%w[major redesign])
    git('rm', '-rq', 'p/findings/t1/v1')
    git('commit', '-q', '-m', 'no previous version')
    assert run_topic, output
    assert_equal %w[discovery-codex review], calls.map { |c| c['phase'] }
  end

  def test_discovery_on_review_begun_with_discovery_keeps_it
    discovery_on_setup(%w[major redesign])
    FileUtils.mkdir_p(outdir)
    File.write(outdir('usage.json'), JSON.generate('phases' => [
                                                     { 'phase' => 'discovery-codex', 'agent' => 'codex', 'status' => 'ok' }
                                                   ]))
    ok, prompts = run_with_prompts
    assert ok, output
    assert_equal %w[review], calls.map { |c| c['phase'] }
    assert_includes prompts.last, ReviewRun::Prompt.primary_note_v2(['codex'])
    assert_equal [%w[discovery-codex codex ok], %w[review claude ok]], usage_rows
  end

  def test_discovery_on_pending_discovery_try_reruns_it
    format2_setup
    r = runner
    r.define_singleton_method(:run_session) do |rv, phase, prompt, log, usage|
      super(rv, phase, prompt, log, usage)
      raise Interrupt
    end
    assert_raises(Interrupt) { capture_io { r.run_topic(project: 'p', topic: 't1') } }
    assert usage['discovery_base']
    add_discovery_on(%w[major redesign])
    assert run_topic, output
    assert_equal %w[discovery-codex discovery-codex review], calls.map { |c| c['phase'] }
    refute usage.key?('discovery_base')
  end

  def test_discovery_on_primary_long_limited_runs_alone_on_next
    discovery_on_setup(%w[major redesign])
    triage_class('minor')
    ReviewRun::Pause.for(@state, 'claude').set(Time.now + (3 * 86_400), by: 'other')
    assert run_topic, output
    assert_equal [%w[review codex]], phase_agents
    assert_equal true, usage['degraded']
    assert_equal 'triage fallback', usage['phases'].find { |p| p['phase'] == 'discovery-codex' }['reason']
  end

  def test_discovery_on_inert_on_format1
    both_setup('discovery_on' => %w[major])
    prev_usage('claude')
    assert run_topic, output
    assert_equal [%w[discovery-codex codex], %w[review claude]], phase_agents
  end

  def test_discovery_on_inert_with_triage_off
    discovery_on_setup(%w[major redesign], 'triage' => false)
    assert run_topic, output
    assert_equal %w[discovery-codex review], calls.map { |c| c['phase'] }
  end

  def test_discovery_on_inert_in_replay
    discovery_on_setup(%w[major redesign])
    assert run_topic(replay: true), output
    assert_equal %w[discovery-codex review], calls.map { |c| c['phase'] }
  end
end
