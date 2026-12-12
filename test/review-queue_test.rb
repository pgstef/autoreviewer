require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'

load File.expand_path('../bin/review-queue', __dir__)

class ReviewQueuePauseTest < Minitest::Test
  ENV_KEYS = %w[STATE_DIR WORKSPACE_DIR REVIEW_QUEUE_FILE REVIEW_QUEUE_PROCESSED].freeze

  def setup
    @saved_env = ENV_KEYS.to_h { |k| [k, ENV[k]] }
    ENV_KEYS.each { |k| ENV.delete(k) }
    @dir = Dir.mktmpdir
    @state = File.join(@dir, 'state')
    @ws = File.join(@dir, 'ws')
    ENV['STATE_DIR'] = @state
    ENV['WORKSPACE_DIR'] = @ws
    @claude = ReviewRun::Pause.for(@state, 'claude')
    @codex = ReviewRun::Pause.for(@state, 'codex')
    @queue = ReviewQueue.new
    @now = Time.at(1_800_000_000)
    @short = @now + 600
    @long = @now + 13 * 3600
  end

  def teardown
    FileUtils.rm_rf(@dir)
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  def project(name, review)
    FileUtils.mkdir_p(File.join(@ws, name))
    File.write(File.join(@ws, name, 'project.yaml'), "review:\n#{review}")
  end

  def held(line, at = @now)
    out, = capture_io { @result = @queue.held?(line, at) }
    [@result, out]
  end

  def hold_line(line, agent, t)
    /\A\[\d\d:\d\d:\d\d\] holding #{Regexp.escape(line)}: #{agent} paused until #{Regexp.escape(t.strftime('%Y-%m-%d %H:%M:%S'))} \(usage limit\)\n\z/
  end

  def test_not_held_without_pause
    project('p', "  command: rev\n")
    res, out = held('p t1')
    refute res
    assert_empty out
  end

  def test_claude_project_held_by_claude_pause_only
    project('p', "  command: rev\n")
    @codex.set(@short, by: 'x')
    refute held('p t1').first
    @claude.set(@short, by: 'x')
    res, out = held('p t1')
    assert res
    assert_match hold_line('p t1', 'claude', @short), out
  end

  def test_codex_project_held_by_codex_pause_only
    project('p', "  agent: codex\n")
    @claude.set(@short, by: 'x')
    refute held('p t1').first
    @codex.set(@short, by: 'x')
    res, out = held('p t1')
    assert res
    assert_match hold_line('p t1', 'codex', @short), out
  end

  def test_alternate_held_only_when_both_paused
    project('p', "  agent: alternate\n  agents: [claude, codex]\n")
    @claude.set(@short, by: 'x')
    refute held('p t1').first
    @codex.set(@long, by: 'x')
    assert held('p t1').first
  end

  def test_both_held_by_short_not_by_single_long
    project('p', "  agent: both\n  route: single\n")
    @codex.set(@long, by: 'x')
    refute held('p t1').first
    @codex.set(@short, by: 'x')
    assert held('p t1').first
  end

  def test_both_held_by_two_long
    project('p', "  agent: both\n  route: single\n")
    @claude.set(@long, by: 'x')
    @codex.set(@long, by: 'x')
    assert held('p t1').first
  end

  def test_commit_batch_held_by_project_agent
    project('p', "  agent: codex\n")
    @claude.set(@short, by: 'x')
    refute held('p commits a..b').first
    @codex.set(@short, by: 'x')
    assert held('p commits a..b').first
  end

  def commit_project(agents)
    project('p', "  route: findings\n  agent: all\n  primary: agy\n  max_paused: 1\n" \
                 "commit_review:\n  command: p:rc\n  agents: #{agents}\n")
  end

  def test_commit_agents_held_by_short_not_by_long
    commit_project('[claude, agy]')
    @codex.set(@short, by: 'x')
    refute held('p commits a..b').first
    @claude.set(@long, by: 'x')
    refute held('p commits a..b').first
    @claude.set(@now + 3600, by: 'x')
    assert held('p commits a..b').first
    @claude.clear
    ReviewRun::Pause.for(@state, 'agy').set(@long, by: 'x')
    refute held('p commits a..b').first
    @claude.set(@long, by: 'x')
    assert held('p commits a..b').first
  end

  def test_commit_batch_all_held_only_when_pool_paused
    project('p', "  route: single\n  agent: all\n")
    @claude.set(@long, by: 'x')
    @codex.set(@short, by: 'x')
    refute held('p commits a..b').first
    ReviewRun::Pause.for(@state, 'agy').set(@short, by: 'x')
    assert held('p commits a..b').first
  end

  def test_commit_batch_both_ignores_agy_pause
    project('p', "  route: single\n  agent: both\n")
    @claude.set(@short, by: 'x')
    ReviewRun::Pause.for(@state, 'agy').set(@short, by: 'x')
    refute held('p commits a..b').first
    @codex.set(@short, by: 'x')
    assert held('p commits a..b').first
  end

  def test_prints_once_per_pause
    project('p', "  command: rev\n")
    @claude.set(@short, by: 'x')
    out, = capture_io do
      assert @queue.held?('p t1', @now)
      assert @queue.held?('p t1', @now + 30)
    end
    assert_match hold_line('p t1', 'claude', @short), out

    @claude.set(@now + 1200, by: 'y')
    out, = capture_io { assert @queue.held?('p t1', @now + 90) }
    assert_match hold_line('p t1', 'claude', @now + 1200), out
  end

  def test_expired_pause_removed_and_reprinted_for_next
    project('p', "  command: rev\n")
    @claude.set(@short, by: 'x')
    capture_io { assert @queue.held?('p t1', @now) }
    out, = capture_io { refute @queue.held?('p t1', @short) }
    assert_empty out
    refute File.exist?(@claude.path)

    @claude.set(@short, by: 'x')
    out, = capture_io { assert @queue.held?('p t1', @now + 10) }
    assert_match hold_line('p t1', 'claude', @short), out
  end

  def test_corrupt_pause_file_ignored
    project('p', "  command: rev\n")
    FileUtils.mkdir_p(@state)
    File.write(@claude.path, '{')
    res, out = held('p t1')
    refute res
    assert_empty out
    refute File.exist?(@claude.path)
  end

  def test_unknown_project_not_held
    @claude.set(@short, by: 'x')
    res, out = held('nope t1')
    refute res
    assert_empty out
  end

  def test_all_project_held_by_agy_short
    project('p', "  route: single\n  agent: all\n")
    agy = ReviewRun::Pause.for(@state, 'agy')
    agy.set(@long, by: 'x')
    refute held('p t1').first
    agy.set(@short, by: 'x')
    res, out = held('p t1')
    assert res
    assert_match hold_line('p t1', 'agy', @short), out
  end

  def test_all_max_paused_not_held_by_one_short
    project('p', "  route: single\n  agent: all\n  max_paused: 1\n")
    short = @now + 3600
    @codex.set(short, by: 'x')
    refute held('p t1').first
    @claude.set(short, by: 'x')
    res, out = held('p t1')
    assert res
    assert_match hold_line('p t1', 'claude', short), out
    @claude.set(@long, by: 'x')
    assert held('p t1').first
    @codex.set(@long, by: 'x')
    refute held('p t1').first
  end

  def test_all_max_paused_held_by_brief_pause
    project('p', "  route: single\n  agent: all\n  max_paused: 1\n")
    @codex.set(@now + 600, by: 'x')
    res, out = held('p t1')
    assert res
    assert_match hold_line('p t1', 'codex', @now + 600), out
  end

  def test_all_subset_ignores_agy_pause
    project('p', "  route: single\n  agent: all\n  agents: [claude, codex]\n")
    ReviewRun::Pause.for(@state, 'agy').set(@short, by: 'x')
    refute held('p t1').first
  end

  def test_bad_config_not_held
    project('p', "  agent: bogus\n")
    @claude.set(@short, by: 'x')
    @codex.set(@short, by: 'x')
    refute held('p t1').first
  end

  def write_queue(*lines, processed: nil)
    FileUtils.mkdir_p(@state)
    File.write(File.join(@state, 'queue'), lines.map { |l| "#{l}\n" }.join)
    File.write(File.join(@state, 'queue.processed'), processed) if processed
  end

  def next_topic(at = @now)
    res = nil
    out, = capture_io { res = @queue.next_topic(at) }
    [res, out]
  end

  def test_next_topic_skips_held_project
    project('c', "  command: rev\n")
    project('alt', "  agent: alternate\n")
    write_queue('c t1', 'alt t2', 'alt t3')
    @claude.set(@short, by: 'x')
    res, out = next_topic
    assert_equal [1, 'alt t2', true], res
    assert_match hold_line('c t1', 'claude', @short), out
  end

  def test_next_topic_held_head_first_once_unpaused
    project('c', "  command: rev\n")
    project('alt', "  agent: alternate\n")
    write_queue('c t1', 'alt t2', 'alt t3', processed: "0\ndone 1\ncurrent -\n")
    @claude.set(@short, by: 'x')
    assert_equal [2, 'alt t3', true], next_topic.first
    assert_equal [0, 'c t1', false], next_topic(@short).first
  end

  def test_next_topic_all_held_prints_each_once
    project('c', "  command: rev\n")
    write_queue('c t1', 'c t2')
    @claude.set(@short, by: 'x')
    res, out = next_topic
    assert_equal [nil, nil, true], res
    assert_match(/holding c t1: claude.*\n.*holding c t2: claude/, out)
    res, out = next_topic(@now + 30)
    assert_equal [nil, nil, true], res
    assert_empty out
  end

  def test_next_topic_empty
    assert_equal [nil, nil, false], next_topic.first
  end
end

class ReviewQueuePreflightTest < Minitest::Test
  ENV_KEYS = %w[STATE_DIR WORKSPACE_DIR CODEX_HOME OPENAI_API_KEY CODEX_API_KEY PATH AGY_BIN HOME].freeze

  def setup
    @saved_env = ENV_KEYS.to_h { |k| [k, ENV[k]] }
    ENV_KEYS.each { |k| ENV.delete(k) unless k == 'PATH' }
    @dir = Dir.mktmpdir
    @ws = File.join(@dir, 'ws')
    ENV['STATE_DIR'] = File.join(@dir, 'state')
    ENV['WORKSPACE_DIR'] = @ws
    ENV['CODEX_HOME'] = File.join(@dir, 'codex-home')
    ENV['AGY_BIN'] = File.join(@dir, 'no-agy')
    ENV['HOME'] = File.join(@dir, 'home')
    FileUtils.mkdir_p(File.join(@ws, '.git'))
    @queue = ReviewQueue.new
  end

  def teardown
    FileUtils.rm_rf(@dir)
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  def project(name, yaml)
    FileUtils.mkdir_p(File.join(@ws, name))
    File.write(File.join(@ws, name, 'project.yaml'), yaml)
  end

  def run_preflight
    out, = capture_io { @result = @queue.send(:preflight) }
    out
  end

  def test_codex_project_without_auth_fails
    project('p', "review:\n  agent: codex\n")
    out = run_preflight
    refute @result
    assert_includes out, "FAIL codex authenticated: codex CLI missing or not logged in - run 'task codex-login'"
  end

  def with_fake_codex
    bin = File.join(@dir, 'bin')
    FileUtils.mkdir_p(bin)
    File.write(File.join(bin, 'codex'), "#!/bin/sh\nexit 0\n")
    File.chmod(0o755, File.join(bin, 'codex'))
    ENV['PATH'] = "#{bin}:#{ENV['PATH']}"
  end

  def test_codex_auth_file_passes
    project('p', "review:\n  agent: codex\n")
    with_fake_codex
    FileUtils.mkdir_p(ENV['CODEX_HOME'])
    File.write(File.join(ENV['CODEX_HOME'], 'auth.json'), '{}')
    assert_match(/^OK   codex authenticated$/, run_preflight)
  end

  %w[OPENAI_API_KEY CODEX_API_KEY].each do |key|
    define_method("test_codex_#{key.downcase}_passes") do
      project('p', "review:\n  agent: codex\n")
      with_fake_codex
      ENV[key] = 'k'
      assert_match(/^OK   codex authenticated$/, run_preflight)
    end
  end

  def test_codex_installed_without_auth_fails
    project('p', "review:\n  agent: codex\n")
    with_fake_codex
    assert_match(/^FAIL codex authenticated: /, run_preflight)
  end

  def test_all_claude_has_no_codex_check
    project('p', "review:\n  command: rev\n")
    project('_template', "review:\n  agent: codex\n")
    refute_includes run_preflight, 'codex authenticated'
  end

  def test_invalid_agent_has_no_codex_check
    project('p', "review:\n  agent: gemini\n")
    refute_includes run_preflight, 'codex authenticated'
    %w[codex both alternate].each do |mode|
      project('p', "review:\n  agent: #{mode}\n")
      assert_includes run_preflight, 'codex authenticated', mode
    end
  end

  def fake_agy(code)
    path = File.join(@dir, 'fake-agy')
    File.write(path, "#!/bin/sh\necho \"$@\" >> #{File.join(@dir, 'agy-args')}\nexit #{code}\n")
    File.chmod(0o755, path)
    ENV['AGY_BIN'] = path
  end

  def test_preflight_checks_agy_only_when_used
    project('p', "review:\n  agent: codex\n")
    refute_includes run_preflight, 'agy authenticated'
    project('p', "review:\n  route: single\n  agent: all\n")
    fake_agy(0)
    assert_match(/^OK   agy authenticated$/, run_preflight)
    assert_equal "--print=/usage\n", File.read(File.join(@dir, 'agy-args'))
    fake_agy(1)
    out = run_preflight
    refute @result
    assert_includes out, "FAIL agy authenticated: agy CLI missing or not logged in - run 'task agy-login'"
    project('p', "review:\n  route: single\n  agent: all\n  agents: [claude, codex]\n")
    refute_includes run_preflight, 'agy authenticated'
  end

  def agy_token
    ENV['HOME'] = File.join(@dir, 'home')
    dir = File.join(ENV['HOME'], '.gemini', 'antigravity-cli')
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, 'antigravity-oauth-token'), 'x')
  end

  def test_missing_agy_fails
    project('p', "review:\n  agent: agy\n")
    assert_match(/^FAIL agy authenticated: /, run_preflight)
    agy_token
    assert_match(/^FAIL agy authenticated: /, run_preflight)
  end

  def test_agy_token_file_passes_when_usage_fails
    project('p', "review:\n  agent: agy\n")
    fake_agy(1)
    agy_token
    assert_match(/^OK   agy authenticated$/, run_preflight)
    refute File.exist?(File.join(@dir, 'agy-args'))
  end
end

class ReviewQueueLaunchTest < Minitest::Test
  ENV_KEYS = %w[STATE_DIR WORKSPACE_DIR REVIEW_QUEUE_FILE REVIEW_QUEUE_PROCESSED].freeze

  def setup
    @saved_env = ENV_KEYS.to_h { |k| [k, ENV[k]] }
    ENV_KEYS.each { |k| ENV.delete(k) }
    @dir = Dir.mktmpdir
    @ws = File.join(@dir, 'my ws')
    @state = File.join(@dir, 'state')
    ENV['STATE_DIR'] = @state
    ENV['WORKSPACE_DIR'] = @ws
    @queue = ReviewQueue.new
    @base = File.expand_path('..', __dir__)
    @calls = []
    @watchers = []
    calls = @calls
    watchers = @watchers
    @queue.define_singleton_method(:tmux_new_window) { |*a| calls << a; "@#{calls.size + 6}" }
    @queue.define_singleton_method(:spawn_watcher) { |*a| watchers << a }
  end

  def teardown
    FileUtils.rm_rf(@dir)
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  def project(yaml)
    FileUtils.mkdir_p(File.join(@ws, 'p'))
    File.write(File.join(@ws, 'p', 'project.yaml'), yaml)
  end

  def test_runner_cmd_topic
    sig = File.join(@state, 'signals', 'a b.done')
    cmd = @queue.send(:runner_cmd, 'p', 't1', sig)
    assert_equal "cd #{Shellwords.escape(@ws)} && #{Shellwords.escape(File.join(@base, 'bin', 'review-run'))} " \
                 "--done-file #{Shellwords.escape(sig)} p t1", cmd
    refute_includes cmd, 'REVIEW_DONE_FILE'
    refute_match(/ claude /, cmd)
  end

  def test_runner_cmd_commits
    cmd = @queue.send(:runner_cmd, 'p', 'abc..def', '/s/x.done', commits: true)
    assert_match(%r{review-run --done-file /s/x\.done --commits p abc\.\.def\z}, cmd)
  end

  def test_launch_uses_runner_with_phases
    project("review:\n  command: rev\n  phases: [a]\n")
    out, = capture_io { @queue.send(:launch_review, 'p', 'rev', 't1') }
    cmd = @calls.first.last
    assert_includes cmd, 'bin/review-run --done-file'
    refute_match(/ claude /, cmd)
    refute_match(/WARNING/, out)
  end

  def test_fallback_without_phases
    project("review:\n  command: rev\n")
    out, = capture_io { @queue.send(:launch_review, 'p', 'rev', 't1') }
    sig, name, id = @watchers.first
    assert_equal ['p-t1', '@7'], [name, id]
    assert_equal "cd #{Shellwords.escape(@ws)} && REVIEW_DONE_FILE=#{Shellwords.escape(sig)} " \
                 'claude --model opus --dangerously-skip-permissions --disallowedTools AskUserQuestion ' \
                 "-n p-t1 -- #{Shellwords.escape('/rev t1')}",
                 @calls.first.last
    assert_equal 'p-t1', @calls.first.first
    assert_match(/WARNING.*review\.phases/, out)
  end

  def test_commits_always_runner
    project("review:\n  command: rev\n")
    capture_io { @queue.send(:launch_review, 'p', 'x', 'a..b', window_name: 'p-commits-a-b', commits: true) }
    assert_includes @calls.first.last, '--commits p a..b'
  end

  def test_relaunch_same_topic_gets_own_signal_and_window_id
    project("review:\n  command: rev\n  phases: [a]\n")
    capture_io { 2.times { @queue.send(:launch_review, 'p', 'rev', 't1') } }
    assert_equal %w[p-t1 p-t1], @calls.map(&:first)
    (s1, n1, id1), (s2, n2, id2) = @watchers
    assert_equal %w[p-t1 p-t1], [n1, n2]
    assert_equal %w[@7 @8], [id1, id2]
    refute_equal s1, s2
    [s1, s2].each do |s|
      assert_equal File.join(@state, 'signals'), File.dirname(s)
      assert_match(/\Ap-t1-\d+-\d+-\d+\.done\z/, File.basename(s))
    end
    assert_includes @calls[0].last, "--done-file #{Shellwords.escape(s1)} "
    assert_includes @calls[1].last, "--done-file #{Shellwords.escape(s2)} "
  end

  def test_no_watcher_when_window_fails
    project("review:\n  command: rev\n  phases: [a]\n")
    @queue.define_singleton_method(:tmux_new_window) { |*| nil }
    out, = capture_io { @queue.send(:launch_review, 'p', 'rev', 't1') }
    assert_empty @watchers
    assert_match(/WARNING: could not open tmux window 'p-t1'/, out)
  end

  def fake_bin(dir)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, 'tmux'), "#!/bin/sh\necho \"$*\" >> \"$FAKE_TMUX_LOG\"\necho '@42'\n")
    File.write(File.join(dir, 'sleep'), "#!/bin/sh\nexit 0\n")
    %w[tmux sleep].each { |f| File.chmod(0o755, File.join(dir, f)) }
    dir
  end

  def with_fake_tmux
    bin = fake_bin(File.join(@dir, 'bin'))
    log = File.join(@dir, 'tmux.log')
    saved = ENV.to_h.slice('PATH', 'FAKE_TMUX_LOG')
    ENV['PATH'] = "#{bin}:#{ENV['PATH']}"
    ENV['FAKE_TMUX_LOG'] = log
    yield log
  ensure
    saved.each { |k, v| ENV[k] = v }
    ENV.delete('FAKE_TMUX_LOG') unless saved.key?('FAKE_TMUX_LOG')
  end

  def test_tmux_new_window_returns_id
    q = ReviewQueue.new
    with_fake_tmux do |log|
      assert_equal '@42', q.send(:tmux_new_window, 'p-t1', 'echo hi')
      assert_equal "new-window -P -F \#{window_id} -n p-t1 -d echo hi\n", File.read(log)
    end
  end

  def test_watcher_kills_window_by_id
    q = ReviewQueue.new
    sig = File.join(@state, 'signals', 'p-t1-1-2-3.done')
    script = q.send(:watcher_script, sig, 'p-t1', '@42')
    assert_includes script, 'tmux kill-window -t @42'
    refute_includes script, 'reviews:'
    refute_includes script, 'kill-window -t p-t1'
    FileUtils.mkdir_p(File.dirname(sig))
    FileUtils.touch(sig)
    with_fake_tmux do |log|
      _out, st = Open3.capture2e('bash', '-c', script)
      assert st.success?
      assert_equal "kill-window -t @42\n", File.read(log)
    end
    refute File.exist?(sig)
  end
end

class ReviewQueueSizeCapTest < Minitest::Test
  ENV_KEYS = %w[STATE_DIR WORKSPACE_DIR REVIEW_QUEUE_FILE REVIEW_QUEUE_PROCESSED].freeze

  def setup
    @saved_env = ENV_KEYS.to_h { |k| [k, ENV[k]] }
    ENV_KEYS.each { |k| ENV.delete(k) }
    @dir = Dir.mktmpdir
    @ws = File.join(@dir, 'ws')
    ENV['STATE_DIR'] = File.join(@dir, 'state')
    ENV['WORKSPACE_DIR'] = @ws
    @pdir = File.join(@ws, 'p')
    @review = File.join(@pdir, 'review', 't1')
    FileUtils.mkdir_p(@pdir)
    %w[ingest build].each do |h|
      File.write(File.join(@pdir, h), "#!/bin/sh\n")
      File.chmod(0o755, File.join(@pdir, h))
    end
    @queue = ReviewQueue.new
  end

  def teardown
    FileUtils.rm_rf(@dir)
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  def project(limit = nil)
    extra = limit.nil? ? '' : "  max_changed_lines: #{limit}\n"
    File.write(File.join(@pdir, 'project.yaml'),
               "ingestion:\n  hook: ingest\nbuild:\n  hook: build\n  default_config: c\n" \
               "review:\n  command: rev\n#{extra}")
  end

  def git(*args)
    out, st = Open3.capture2e('git', '-C', @review, *args)
    raise out unless st.success?
    out.strip
  end

  def git_review(lines:, base_commit: true, base_branch: nil)
    FileUtils.mkdir_p(@review)
    git('init', '-q', '-b', 'master')
    git('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '--allow-empty', '-m', 'base')
    base = git('rev-parse', 'HEAD')
    git('checkout', '-q', '-b', 'topic')
    if lines.positive?
      File.write(File.join(@review, 'f.c'), "x\n" * lines)
      git('add', 'f.c')
      git('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '-m', 'change')
    end
    meta = { 'topic' => 't1' }
    meta['base_commit'] = base if base_commit
    meta['base_branch'] = base_branch if base_branch
    File.write(File.join(@review, 'metadata.json'), JSON.generate(meta))
  end

  def stub_pipeline
    calls = { hooks: [], launched: 0 }
    @queue.define_singleton_method(:run_hook) { |cmd, cwd:| calls[:hooks] << File.basename(cmd.first); true }
    @queue.define_singleton_method(:launch_review) { |*| calls[:launched] += 1 }
    @queue.define_singleton_method(:prepare_findings_dir) { |*| nil }
    @queue.define_singleton_method(:prune_old) { nil }
    @queue.define_singleton_method(:notify_failure) { |*| nil }
    calls
  end

  def test_changed_lines_from_base_commit
    git_review(lines: 120)
    assert_equal 120, @queue.send(:changed_lines, @review, nil)
  end

  def test_changed_lines_merge_base_fallback
    git_review(lines: 120, base_commit: false, base_branch: 'master')
    assert_equal 120, @queue.send(:changed_lines, @review, nil)
  end

  def test_changed_lines_project_base_branch_fallback
    git_review(lines: 120, base_commit: false)
    assert_equal 120, @queue.send(:changed_lines, @review, 'master')
  end

  def test_changed_lines_nil_without_base
    git_review(lines: 120, base_commit: false)
    assert_nil @queue.send(:changed_lines, @review, nil)
  end

  def test_changed_lines_nil_without_worktree
    assert_nil @queue.send(:changed_lines, @review, 'master')
  end

  def test_changed_lines_zero_diff
    git_review(lines: 0)
    assert_equal 0, @queue.send(:changed_lines, @review, nil)
  end

  def test_size_limit
    assert_equal 5000, @queue.send(:size_limit, {})
    assert_equal 5000, @queue.send(:size_limit, { 'review' => {} })
    assert_equal 0, @queue.send(:size_limit, { 'review' => { 'max_changed_lines' => 0 } })
    assert_equal 300, @queue.send(:size_limit, { 'review' => { 'max_changed_lines' => '300' } })
  end

  def test_size_limit_bad_values_use_default
    out, = capture_io do
      %w[abc 5k -1].each { |v| assert_equal 5000, @queue.send(:size_limit, { 'review' => { 'max_changed_lines' => v } }) }
      assert_equal 5000, @queue.send(:size_limit, { 'review' => { 'max_changed_lines' => -5 } })
      assert_equal 5000, @queue.send(:size_limit, { 'review' => { 'max_changed_lines' => true } })
    end
    assert_match(/WARNING: bad review.max_changed_lines/, out)
    assert_equal 10, @queue.send(:size_limit, { 'review' => { 'max_changed_lines' => '010' } })
  end

  def test_process_topic_bad_limit_not_dropped
    project('abc')
    git_review(lines: 120)
    calls = stub_pipeline
    capture_io { @queue.send(:process_topic, 'p t1') }
    assert_equal 1, calls[:launched]
  end

  def test_changed_lines_prefers_origin_branch
    git_review(lines: 0, base_commit: false)
    old = git('rev-parse', 'HEAD')
    git('checkout', '-q', 'master')
    File.write(File.join(@review, 'up.c'), "u\n" * 50)
    git('add', 'up.c')
    git('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '-m', 'upstream')
    git('update-ref', 'refs/remotes/origin/master', 'HEAD')
    git('checkout', '-q', '-B', 'topic')
    git('branch', '-f', 'master', old)
    File.write(File.join(@review, 'f.c'), "x\n" * 120)
    git('add', 'f.c')
    git('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '-m', 'change')
    assert_equal 120, @queue.send(:changed_lines, @review, 'master')
  end

  def test_changed_lines_non_hash_metadata
    git_review(lines: 120)
    File.write(File.join(@review, 'metadata.json'), '[]')
    assert_equal 120, @queue.send(:changed_lines, @review, 'master')
    File.write(File.join(@review, 'metadata.json'), 'null')
    assert_equal 120, @queue.send(:changed_lines, @review, 'master')
  end

  def test_forced
    assert @queue.send(:forced?, 'p t1 force')
    refute @queue.send(:forced?, 'p t1')
  end

  def test_force_line_parses_as_topic
    assert_equal ['p', :topic, 't1'], @queue.send(:parse_entry, 'p t1 force')
  end

  def test_process_topic_skips_over_limit
    project(100)
    git_review(lines: 120)
    calls = stub_pipeline
    out, = capture_io { @queue.send(:process_topic, 'p t1') }
    assert_equal ['ingest'], calls[:hooks]
    assert_equal 0, calls[:launched]
    assert_match(/skipped p t1: 120 changed lines > limit 100/, out)
  end

  def test_process_topic_under_limit_runs
    project(200)
    git_review(lines: 120)
    calls = stub_pipeline
    capture_io { @queue.send(:process_topic, 'p t1') }
    assert_equal %w[ingest build], calls[:hooks]
    assert_equal 1, calls[:launched]
  end

  def test_process_topic_limit_zero_disables
    project(0)
    git_review(lines: 120)
    calls = stub_pipeline
    capture_io { @queue.send(:process_topic, 'p t1') }
    assert_equal 1, calls[:launched]
  end

  def test_process_topic_force_ignores_limit
    project(100)
    git_review(lines: 120)
    calls = stub_pipeline
    capture_io { @queue.send(:process_topic, 'p t1 force') }
    assert_equal %w[ingest build], calls[:hooks]
    assert_equal 1, calls[:launched]
  end

  def test_process_topic_unsized_not_skipped
    project(100)
    git_review(lines: 120, base_commit: false)
    calls = stub_pipeline
    out, = capture_io { @queue.send(:process_topic, 'p t1') }
    assert_equal 1, calls[:launched]
    assert_match(/WARNING: could not size t1, not skipping/, out)
  end
end
