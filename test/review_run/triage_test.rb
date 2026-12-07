require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'json'
require 'stringio'
require 'open3'

require_relative '../../lib/review_run/triage'

class TriageTest < Minitest::Test
  FakeResult = Struct.new(:text, :is_error, :limit_hit?)

  class FakeSession
    attr_reader :calls

    def initialize(text: nil, is_error: false, limit: false, raises: false)
      @res = FakeResult.new(text, is_error, limit)
      @raises = raises
      @calls = []
    end

    def run(prompt, model:, effort:, log:, tools: nil)
      @calls << { prompt: prompt, model: model, effort: effort, log: log, tools: tools }
      raise Errno::ENOENT, 'claude' if @raises

      [@res, nil, nil]
    end
  end

  def setup
    @ws = Dir.mktmpdir('triage')
    @prev_dir = 'postgres/findings/t1/v1'
    @outdir = 'postgres/findings/t1/v2'
    @repo = File.join(@ws, 'postgres', 'review', 't1')
    FileUtils.mkdir_p([@repo, File.join(@ws, @prev_dir, 'findings'), File.join(@ws, @outdir)])
    git('init', '-q', '-b', 'main')
    git('config', 'user.name', 't')
    git('config', 'user.email', 't@example.com')
    @old_base = commit('base.txt', "one\n", 'base1')
    @old_head = series(%w[p1 p2], content: { 'p2' => "#{(1..30).map { |i| "line #{i}" }.join("\n")}\n" })
    @out = StringIO.new
  end

  def teardown
    FileUtils.rm_rf(@ws)
  end

  def git(*args)
    o, st = Open3.capture2e('git', '-C', @repo, *args)
    raise "git #{args.join(' ')}: #{o}" unless st.success?

    o.strip
  end

  def commit(file, content, msg)
    File.write(File.join(@repo, file), content)
    git('add', file)
    git('commit', '-q', '-m', msg)
    git('rev-parse', 'HEAD')
  end

  def series(names, content: nil)
    names.each { |n| commit("#{n}.txt", content&.fetch(n, nil) || "#{n}\n", "patch #{n}") }
    git('rev-parse', 'HEAD')
  end

  def new_base_from_old
    git('checkout', '-q', '-b', 'new', @old_base)
    @new_base = commit('base.txt', "one\ntwo\n", 'base2')
  end

  def meta(dir, base, head)
    File.write(File.join(@ws, dir, 'metadata.json'),
               JSON.generate('base_commit' => base, 'head_commit' => head))
  end

  def rebased_series
    new_base_from_old
    git('cherry-pick', "#{@old_base}..#{@old_head}")
    git('rev-parse', 'HEAD')
  end

  def triage(session, paused: -> { false }, version: 2, prev_dir: @prev_dir)
    @log = File.join(@ws, 'triage.log')
    ReviewRun::Triage.new(workspace_dir: @ws, project: 'postgres', topic: 't1', version: version,
                          outdir: @outdir, prev_dir: prev_dir, session: session, paused: paused,
                          log: @log, out: @out)
  end

  def setup_pairs(new_head)
    meta(@prev_dir, @old_base, @old_head)
    meta(File.join('postgres', 'review', 't1'), @new_base, new_head)
  end

  def changed_series
    new_base_from_old
    git('cherry-pick', @old_base + '..' + @old_head + '~1')
    commit('p2.txt', "#{(1..30).map { |i| "line #{i}" }.join("\n")}\nmore\n", 'patch p2')
    git('rev-parse', 'HEAD')
  end

  def triage_json
    JSON.parse(File.read(File.join(@ws, @outdir, 'triage.json')))
  end

  def test_identical_no_model_call
    head = rebased_series
    setup_pairs(head)
    s = FakeSession.new
    t = triage(s)
    data = t.run
    assert_equal 'identical', data['class']
    assert_empty s.calls
    assert_equal 2, data['range_diff']['identical']
    assert_equal 0, data['range_diff']['changed']
    assert_nil data['model']
    assert_nil t.result
    assert_equal 1, data['previous']
    assert_equal({ 'base' => @old_base, 'head' => @old_head }, data['commits']['old'])
    assert_equal data, triage_json
    assert t.done?
  end

  def test_changed_calls_haiku
    head = changed_series
    setup_pairs(head)
    s = FakeSession.new(text: '{"class":"minor","reason":"small","changed_files":["p2.txt"]}')
    t = triage(s)
    data = t.run
    assert_equal 'minor', data['class']
    assert_equal ['p2.txt'], data['changed_files']
    assert_equal 'haiku', data['model']
    assert_nil data['fallback']
    assert_equal 1, data['range_diff']['changed']
    assert_equal 1, data['range_diff']['identical']
    assert_equal 1, s.calls.size
    c = s.calls.first
    assert_equal 'haiku', c[:model]
    assert_nil c[:effort]
    assert_equal '', c[:tools]
    assert_equal @log, c[:log]
    assert_includes c[:prompt], 'patch p2'
    assert_includes c[:prompt], '1:  '
    assert_includes c[:prompt], 'p2.txt'
    assert t.result
  end

  def test_json_inside_prose
    setup_pairs(changed_series)
    text = "Here you go:\n```json\n{\"class\": \"cosmetic\", \"reason\": \"docs {x}\", \"changed_files\": []}\n```\nDone."
    data = triage(FakeSession.new(text: text)).run
    assert_equal 'cosmetic', data['class']
    assert_nil data['fallback']
  end

  def test_fallbacks
    setup_pairs(changed_series)
    cases = {
      'paused' => [FakeSession.new, ->{ true }],
      'error' => [FakeSession.new(text: 'x', is_error: true), -> { false }],
      'limit' => [FakeSession.new(text: 'x', limit: true), -> { false }],
      'garbage' => [FakeSession.new(text: 'no json here'), -> { false }],
      'huge' => [FakeSession.new(text: '{"class":"huge","reason":"r","changed_files":[]}'), -> { false }],
      'raises' => [FakeSession.new(raises: true), -> { false }]
    }
    cases.each do |name, (s, paused)|
      FileUtils.rm_f(File.join(@ws, @outdir, 'triage.json'))
      data = triage(s, paused: paused).run
      assert_equal 'redesign', data['class'], name
      refute_nil data['fallback'], name
      assert_nil data['model'], name
      assert_empty s.calls, name if name == 'paused'
    end
  end

  def rerun(findings)
    File.write(File.join(@ws, @outdir, 'rerun.json'), JSON.generate('previous' => 1, 'findings' => findings))
  end

  def test_rerun_needing_agent_demotes_identical
    setup_pairs(rebased_series)
    {
      'note' => { 'state' => 'open', 'repro' => 2, 'note' => 'no script' },
      'changed' => { 'state' => 'open', 'repro' => 1, 'changed' => true },
      'open gone' => { 'state' => 'open', 'repro' => 0 },
      'regressed gone' => { 'state' => 'regressed', 'repro' => 0 },
      'fixed back' => { 'state' => 'fixed', 'repro' => 1, 'note' => 'regressed' },
      'fixed back no note' => { 'state' => 'fixed', 'repro' => 1 }
    }.each do |name, res|
      FileUtils.rm_f(File.join(@ws, @outdir, 'triage.json'))
      rerun('F001' => { 'state' => 'open', 'repro' => 1, 'changed' => false }, 'F002' => res)
      s = FakeSession.new
      data = triage(s).run
      assert_equal 'minor', data['class'], name
      assert_match(/rerun/, data['reason'], name)
      assert_includes data['reason'], 'F002', name
      refute_includes data['reason'], 'F001', name
      assert_empty s.calls, name
    end
  end

  def test_clean_rerun_stays_identical
    setup_pairs(rebased_series)
    rerun('F001' => { 'state' => 'open', 'repro' => 1, 'changed' => false },
          'F002' => { 'state' => 'fixed', 'repro' => 0, 'changed' => false },
          'F003' => { 'state' => 'open', 'repro' => 2, 'note' => 'no build' },
          'F004' => { 'state' => 'open', 'kind' => 'design' },
          'F005' => { 'state' => 'open', 'repro' => nil, 'location' => 'unchanged' })
    data = triage(FakeSession.new).run
    assert_equal 'identical', data['class']
  end

  def test_old_format_previous_identical_becomes_minor
    setup_pairs(rebased_series)
    FileUtils.rm_rf(File.join(@ws, @prev_dir, 'findings'))
    s = FakeSession.new
    data = triage(s).run
    assert_equal 'minor', data['class']
    assert_match(/old.format/i, data['reason'])
    assert_empty s.calls
  end

  def test_hackorum_ref_fallback
    head = rebased_series
    meta(@prev_dir, nil, nil)
    meta(File.join('postgres', 'review', 't1'), @new_base, head)
    git('checkout', '-q', 'main')
    git('checkout', '-q', '-b', 'ci')
    commit('ci.yml', "ci\n", "CI\n\nHackorum-Base: #{@old_base}")
    git('update-ref', 'refs/heads/hackorum/t1_1', 'HEAD')
    git('checkout', '-q', 'new')
    data = triage(FakeSession.new).run
    assert_equal 'identical', data['class']
    assert_equal @old_head, data['commits']['old']['head']
    assert_equal @old_base, data['commits']['old']['base']
  end

  def test_no_pair_returns_nil
    meta(File.join('postgres', 'review', 't1'), @old_base, @old_head)
    File.write(File.join(@ws, @prev_dir, 'metadata.json'), '{}')
    t = triage(FakeSession.new)
    assert_nil t.run
    refute File.exist?(File.join(@ws, @outdir, 'triage.json'))
    meta(@prev_dir, 'deadbeef' * 5, 'cafebabe' * 5)
    assert_nil triage(FakeSession.new).run
  end

  def test_new_pair_from_review_metadata_not_outdir
    head = changed_series
    setup_pairs(head)
    meta(@outdir, @old_base, @old_head)
    s = FakeSession.new(text: '{"class":"minor","reason":"r","changed_files":[]}')
    data = triage(s).run
    refute_equal 'identical', data['class']
    assert_equal head, data['commits']['new']['head']
    assert_equal 1, s.calls.size
  end

  def test_corrupt_triage_json_retriaged
    setup_pairs(changed_series)
    File.write(File.join(@ws, @outdir, 'triage.json'), '{"class": "ma')
    s = FakeSession.new(text: '{"class":"minor","reason":"r","changed_files":[]}')
    data = triage(s).run
    assert_equal 'minor', data['class']
    assert_equal 1, s.calls.size
  end

  def test_no_previous_returns_nil
    assert_nil triage(FakeSession.new, prev_dir: nil).run
  end

  def test_resume_reads_existing
    File.write(File.join(@ws, @outdir, 'triage.json'), JSON.generate('class' => 'major'))
    s = FakeSession.new
    t = triage(s)
    assert t.done?
    assert_equal({ 'class' => 'major' }, t.run)
    assert_empty s.calls
  end

  def test_truncates_input
    base = commit('big.txt', "x\n", 'bigbase')
    shared = (1..40_000).map { |i| "shared #{i} #{'s' * 20}" }.join("\n") << "\n"
    File.write(File.join(@repo, 'shared.txt'), shared)
    git('add', 'shared.txt')
    big = (1..40_000).map { |i| "line #{i} #{'y' * 20}" }.join("\n") << "\n"
    h1 = commit('big.txt', big, 'big old')
    git('checkout', '-q', '-b', 'nb', base)
    File.write(File.join(@repo, 'shared.txt'), shared)
    git('add', 'shared.txt')
    big2 = (1..40_000).map { |i| "line #{i} #{'z' * 20}" }.join("\n") << "\n"
    h2 = commit('big.txt', big2, 'big old')
    meta(@prev_dir, base, h1)
    meta(File.join('postgres', 'review', 't1'), base, h2)
    s = FakeSession.new(text: '{"class":"major","reason":"r","changed_files":[]}')
    triage(s).run
    prompt = s.calls.first[:prompt]
    assert_includes prompt, '[range-diff truncated]'
    assert_operator prompt.bytesize, :<, 204_800 + 20_000
    rd = prompt[/range-diff:\n(.*)\n\[range-diff truncated\]/m, 1]
    assert rd
    assert_operator rd.bytesize, :<=, 204_800
  end
end
