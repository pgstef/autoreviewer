require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'json'
require 'stringio'
require 'digest'

require_relative '../../lib/review_run/agy_session'

class AgySessionTest < Minitest::Test
  FAKE = File.expand_path('../fixtures/review_run/fake-agy', __dir__)
  USAGE = File.expand_path('../fixtures/review_run/agy-usage.json', __dir__)
  ENV_KEYS = %w[FAKE_CLAUDE_PLAN FAKE_CLAUDE_CALLS REVIEW_DONE_FILE FAKE_AGY_USAGE FAKE_AGY_CLEANED REVIEW_BIN].freeze
  PROMPT = "Phase: a\nOutput directory: out\n\nDo a\n".freeze

  def setup
    @saved_env = ENV_KEYS.to_h { |k| [k, ENV[k]] }
    @dir = Dir.mktmpdir
    @calls_file = File.join(@dir, 'calls.jsonl')
    @log = File.join(@dir, 'logs', 'p-t1', '01-a.jsonl')
    ENV['FAKE_CLAUDE_CALLS'] = @calls_file
    ENV['REVIEW_DONE_FILE'] = File.join(@dir, 'done')
    ENV.delete('FAKE_AGY_USAGE')
    ENV.delete('FAKE_AGY_CLEANED')
    plan('a' => {})
    @out = StringIO.new
  end

  def teardown
    FileUtils.rm_rf(@dir)
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  def plan(h)
    path = File.join(@dir, 'plan.json')
    File.write(path, JSON.generate(h))
    ENV['FAKE_CLAUDE_PLAN'] = path
  end

  def session(bin = FAKE)
    ReviewRun::AgySession.new(agy_bin: bin, workspace_dir: @dir, out: @out)
  end

  def run_a(prompt: PROMPT, model: 'gemini-4-neon', effort: 'xhigh', effort_set: false)
    session.run(prompt, model: model, effort: effort, log: @log, effort_set: effort_set)
  end

  def calls
    File.readlines(@calls_file).map { |l| JSON.parse(l) }
  end

  def test_run_sends_ndjson_and_logs_raw
    plan('a' => { 'text' => 'all good', 'write' => ['a.md'], 'commit' => false })
    result, status, rate_limit = run_a
    assert status.success?
    assert_nil rate_limit
    refute result.is_error
    assert_equal "all good\n", result.text
    assert_equal 20, result.tokens['output']
    assert_equal 5, result.thinking
    c = calls.first
    assert_equal 'agy', c['agent']
    assert_equal ['--print=', '--input-format', 'stream-json', '--output-format', 'stream-json',
                  '--dangerously-skip-permissions', '--disable-slash-commands', '--model', 'gemini-4-neon',
                  '--effort', 'xhigh', '--log-file', @log.sub(/\.jsonl\z/, '.agy.log')], c['argv']
    assert_equal File.realpath(@dir), File.realpath(c['cwd'])
    assert_equal false, c['done_file_env']
    assert_equal({ 'REVIEW_RUN' => '1', 'CLAUDE_CODE_DISABLE_BACKGROUND_TASKS' => '1',
                   'AGY_CLI_DISABLE_AUTO_UPDATE' => '1' }, c['env'])
    assert(File.readlines(@log).any? { |l| l.include?('"event":"result"') })
    assert_includes @out.string, '== conversation fake-a-0'
    assert_includes @out.string, '-> run_command: write out/a.md'
    assert_includes @out.string, '== result: ok, 60 tokens'
    refute_includes @out.string, '"event"'
  end

  def test_extra_env_reaches_child
    s = ReviewRun::AgySession.new(agy_bin: FAKE, workspace_dir: @dir, out: @out, env: { 'REVIEW_BIN' => '/x/bin' })
    s.run(PROMPT, model: 'gemini-4-neon', effort: 'xhigh', log: @log)
    assert_equal '/x/bin', calls.first['env']['REVIEW_BIN']
    assert_equal '1', calls.first['env']['AGY_CLI_DISABLE_AUTO_UPDATE']
  end

  def test_big_unicode_prompt_via_stdin
    prompt = "Phase: a\nOutput directory: out\n\n#{'ő árvíztűrő ' * 20_000}\n"
    assert_operator prompt.bytesize, :>, 200_000
    result, status = run_a(prompt: prompt)
    assert status.success?, result&.text
    assert_equal Digest::SHA256.hexdigest(prompt), calls.first['prompt_sha']
  end

  def test_effort_suffix_model_skips_default_effort
    run_a(model: 'gemini-4-neon-high', effort: 'xhigh', effort_set: false)
    refute_includes calls.last['argv'], '--effort'
    run_a(model: 'gemini-4-neon-high', effort: 'xhigh', effort_set: true)
    assert_equal %w[--effort xhigh], calls.last['argv'].each_cons(2).find { |a, _| a == '--effort' }
    run_a(model: 'gemini-4-neon', effort: nil)
    refute_includes calls.last['argv'], '--effort'
  end

  def test_limit_result
    plan('a' => { 'limit_times' => 1 })
    result, status = run_a
    assert result.limit_hit?
    assert_equal 1, status.exitstatus
    assert_includes @out.string, '== result: ERROR: You have exhausted your quota'
  end

  def test_fail_text
    plan('a' => { 'fail_text' => 'boom' })
    result, status = run_a
    assert result.is_error
    refute result.limit_hit?
    assert_equal 'boom', result.text
    assert_equal 1, status.exitstatus
  end

  def test_no_result_event_is_nil
    bin = File.join(@dir, 'silent')
    File.write(bin, "#!/bin/sh\ncat > /dev/null\necho '{\"event\":\"init\",\"conversation_id\":\"x\"}'\nexit 3\n")
    File.chmod(0o755, bin)
    result, status = session(bin).run(PROMPT, model: 'm', effort: nil, log: @log)
    assert_nil result
    assert_equal 3, status.exitstatus
  end

  def test_missing_binary_raises
    assert_raises(SystemCallError) do
      session(File.join(@dir, 'nope')).run(PROMPT, model: 'm', effort: nil, log: @log)
    end
  end

  def test_version
    assert_equal '1.5.99', session.version
    assert_equal 'unknown', session(File.join(@dir, 'nope')).version
  end

  def test_quota_parses_usage
    ENV['FAKE_AGY_USAGE'] = USAGE
    q = session.quota('gemini-4-neon')
    assert_equal 'Gemini Models', q['group']
    assert_in_delta 0.9981, q['five_hour'], 0.0001
    assert_in_delta 0.9995, q['weekly'], 0.0001
    assert_equal Time.utc(2026, 11, 29, 14, 43, 32), q['resets']['five_hour']
    assert_equal Time.utc(2026, 12, 6, 9, 43, 32), q['resets']['weekly']
    q = session.quota('claude-opus-5-5')
    assert_equal 'Claude and GPT models', q['group']
    assert_equal 1.0, q['five_hour']
    assert_nil q['resets']['five_hour']
  end

  def test_quota_failure_is_nil
    assert_nil session.quota('gemini-4-neon')
    junk = File.join(@dir, 'junk.json')
    File.write(junk, 'not json')
    ENV['FAKE_AGY_USAGE'] = junk
    assert_nil session.quota('gemini-4-neon')
    File.write(junk, JSON.generate('status' => 'SUCCESS', 'command' => { 'data' => { 'groups' => [] } }))
    assert_nil session.quota('gemini-4-neon')
    assert_nil session(File.join(@dir, 'nope')).quota('gemini-4-neon')
  end

  def test_forget_calls_clean
    ENV['FAKE_AGY_CLEANED'] = File.join(@dir, 'cleaned')
    session.forget('abc')
    assert_equal ["abc\n"], File.readlines(ENV['FAKE_AGY_CLEANED'])
    session(File.join(@dir, 'nope')).forget('abc')
    session.forget(nil)
    assert_equal 1, File.readlines(ENV['FAKE_AGY_CLEANED']).size
  end
end
