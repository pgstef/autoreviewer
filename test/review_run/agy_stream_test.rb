require 'minitest/autorun'
require 'json'
require 'tmpdir'
require 'fileutils'

require_relative '../../lib/review_run/agy_stream'

class AgyStreamTest < Minitest::Test
  SUB_ID = '60888acd-da6f-4b65-9089-df1d6edec82b'.freeze

  def fixture(name)
    File.expand_path("../fixtures/review_run/#{name}", __dir__)
  end

  # brain: dir standing in for ~/.gemini/antigravity-cli/brain; nil leaves the transcript missing
  def events(name, brain: nil)
    File.readlines(fixture(name)).map { |l| JSON.parse(l.gsub('__BRAIN__', brain || '/nonexistent')) }
  end

  def with_brain
    Dir.mktmpdir do |d|
      logs = File.join(d, SUB_ID, '.system_generated', 'logs')
      FileUtils.mkdir_p(logs)
      FileUtils.cp(fixture('agy-subagent-transcript.jsonl'), File.join(logs, 'transcript.jsonl'))
      yield d
    end
  end

  def result(evs)
    ReviewRun::AgyResult.new(evs, model: 'gemini-4-neon', duration_ms: 5)
  end

  def error_result(text)
    result([{ 'event' => 'result', 'result' => { 'conversation_id' => 'c', 'status' => 'ERROR', 'error' => text,
                                                 'usage' => {} } }])
  end

  def test_result_tokens_from_sample
    r = result(events('agy-sample.jsonl'))
    refute r.is_error
    assert_equal 'success', r.subtype
    assert_equal '48175976-e33d-47fb-8c60-59517b7319f9', r.session_id
    assert_equal({ 'input' => 17_561, 'output' => 1163, 'cache_read' => 25_440, 'cache_write' => 0 }, r.tokens)
    assert_equal 706, r.thinking
    assert_nil r.cost_usd
    assert_equal 4, r.num_turns
    assert_equal 5, r.duration_ms
    assert_includes r.text, 'contains `beta`'
    assert_equal({ 'gemini-4-neon' => r.tokens.merge('cost_usd' => nil) }, r.models)
    refute r.limit_hit?
  end

  def test_subagent_tokens_added_from_transcript
    with_brain do |brain|
      r = result(events('agy-sample.jsonl', brain: brain))
      assert_equal({ 'input' => 17_561 + 8265, 'output' => 1163 + 371, 'cache_read' => 25_440 + 3392,
                     'cache_write' => 0 }, r.tokens)
      assert_equal 1, r.subagents
    end
  end

  def test_error_result
    r = result(events('agy-error.jsonl'))
    assert r.is_error
    assert_equal 'error', r.subtype
    assert_includes r.text, 'cannot unmarshal string'
    refute r.limit_hit?
    assert_equal 0, r.tokens['input']
  end

  def test_capacity_and_rate_texts_are_limits
    ['MODEL_CAPACITY_EXHAUSTED: no capacity for gemini-4-neon', 'You have exhausted your capacity on this model.',
     'Rate limit exceeded, try later', 'rate-limited by the server', 'Your quota will reset in 3h 59m'].each do |t|
      assert error_result(t).limit_hit?, t
    end
    refute result([{ 'event' => 'result', 'result' => { 'status' => 'SUCCESS', 'response' => 'quota talk' } }]).limit_hit?
  end

  def test_limit_texts
    ['You have exhausted your quota on this model.', 'RESOURCE_EXHAUSTED: quota', '429 Too Many Requests',
     'Quota exceeded for gemini-4-neon'].each { |t| assert error_result(t).limit_hit?, t }
    ['The model produced an invalid tool call.', 'context window exceeded'].each do |t|
      refute error_result(t).limit_hit?, t
    end
  end

  def test_limit_reset_from_quota_after
    now = Time.utc(2026, 11, 29, 10)
    r = error_result('You have exhausted your quota on this model.')
    assert_equal now + 3600, r.limit_reset(now)
    r.quota_after = { 'group' => 'Gemini Models', 'five_hour' => 0.0, 'weekly' => 0.0,
                      'resets' => { 'five_hour' => now + 600, 'weekly' => now + 86_400 } }
    assert_equal now + 86_400, r.limit_reset(now)
    r.quota_after = { 'group' => 'Gemini Models', 'five_hour' => 0.0, 'weekly' => 0.4,
                      'resets' => { 'five_hour' => now + 600, 'weekly' => now + 86_400 } }
    assert_equal now + 600, r.limit_reset(now)
    r.quota_after = { 'group' => 'Gemini Models', 'five_hour' => 0.2, 'weekly' => 0.4, 'resets' => {} }
    assert_equal now, r.limit_reset(now)
  end

  def test_extra_fields
    r = result(events('agy-sample.jsonl'))
    assert_equal({ 'reasoning_tokens' => 706 }, r.extra)
    r.quota_before = { 'group' => 'Gemini Models', 'five_hour' => 0.9, 'weekly' => 0.95, 'resets' => {} }
    r.quota_after = { 'group' => 'Gemini Models', 'five_hour' => 0.8, 'weekly' => 0.94, 'resets' => {} }
    assert_equal({ 'group' => 'Gemini Models', 'before' => { 'five_hour' => 0.9, 'weekly' => 0.95 },
                   'after' => { 'five_hour' => 0.8, 'weekly' => 0.94 } }, r.extra['quota'])
  end

  def test_format_events
    f = ReviewRun::AgyStream.new
    out = events('agy-sample.jsonl').filter_map { |e| f.format(e) }
    assert_equal '== conversation 48175976-e33d-47fb-8c60-59517b7319f9', out.first
    assert_includes out, '-> read_file: /ws/a.txt'
    assert_includes out, '-> run_command: ls'
    assert_includes out, '-> subagent: File Reader'
    texts = out.grep(/contains `beta`/)
    assert_equal 1, texts.size
    assert_equal '== result: ok, 18724 tokens', out.last
    refute(out.any? { |l| l.strip.empty? })
  end

  def test_format_error_result
    f = ReviewRun::AgyStream.new
    out = events('agy-error.jsonl').filter_map { |e| f.format(e) }
    assert_match(/\A== result: ERROR: failed to decode stream input/, out.last)
  end

  def test_safety_block_is_refusal
    ['The response was blocked by content safety filters.', 'PROHIBITED_CONTENT'].each do |t|
      assert error_result(t).refused?, t
      refute error_result(t).limit_hit?, t
    end
    refute error_result('You have exhausted your quota on this model.').refused?
    refute result(events('agy-sample.jsonl')).refused?
  end
end

