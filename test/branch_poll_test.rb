require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'json'

require_relative '../lib/branch_poll'
load File.expand_path('../bin/review-poll', __dir__)

class BranchPollTest < Minitest::Test
  TOPIC = 'br-alice__feature-x'
  T0 = Time.at(1_800_000_000)

  def setup
    @dir = Dir.mktmpdir
    @findings = File.join(@dir, 'widget', 'findings')
    @state_file = File.join(@dir, 'state', 'branch-poll.state')
    @logs = []
    @enqueued = []
    @listed = []
    @queued = []
    @remote = { 'https://github.com/alice/widget.git' => { 'main' => 'm0', 'feature/x' => 'aaa' } }
    watch(TOPIC)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def proj(debounce: 30)
    { name: 'widget', source: 'acme/widget', findings_dir: @findings, debounce_minutes: debounce }
  end

  def watch(topic)
    FileUtils.mkdir_p(File.join(@findings, topic, 'v1'))
  end

  def reviewed(topic, head)
    dir = File.join(@dir, 'widget', 'review', topic)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, 'metadata.json'), JSON.generate('head_sha' => head))
  end

  def push(head, branch: 'feature/x', owner: 'alice')
    @remote["https://github.com/#{owner}/widget.git"][branch] = head
  end

  def poll
    BranchPoll.new(state_file: @state_file, queued: ->(_project) { @queued }, log: ->(m) { @logs << m },
                   ls_remote: ->(url) { @listed << url; @remote[url] })
  end

  # A new BranchPoll each cycle: the state must survive on disk.
  def cycle(minutes: 0, pr_heads: [], debounce: 30, ok: true)
    poll.run(proj(debounce: debounce), pr_heads,
             enqueue: ->(project, topic) { @enqueued << [project, topic]; ok }, now: T0 + minutes * 60)
  end

  def entry(topic = TOPIC)
    File.exist?(@state_file) ? JSON.parse(File.read(@state_file)).dig('widget', topic) : nil
  end

  def test_baselines_a_branch_never_seen
    cycle
    assert_empty @enqueued
    assert_equal({ 'head' => 'aaa' }, entry)
    assert_includes @logs.last, 'baseline aaa'
  end

  def test_enqueues_new_commits_after_quiet
    cycle
    push('bbb')
    cycle(minutes: 1)
    assert_empty @enqueued
    assert_equal 'aaa', entry['head']
    assert_equal 'bbb', entry.dig('pending', 'head')
    cycle(minutes: 30)
    assert_empty @enqueued, 'quiet since minute 1, not 0'
    cycle(minutes: 31)
    assert_equal [['widget', TOPIC]], @enqueued
    assert_equal({ 'head' => 'bbb' }, entry)
    cycle(minutes: 34)
    assert_equal 1, @enqueued.size
    assert_equal 1, @logs.grep(/waiting for quiet/).size
  end

  def test_newer_push_restarts_the_wait
    cycle
    push('bbb')
    cycle(minutes: 1)
    push('ccc')
    cycle(minutes: 20)
    cycle(minutes: 40)
    assert_empty @enqueued
    cycle(minutes: 50)
    assert_equal [['widget', TOPIC]], @enqueued
    assert_equal({ 'head' => 'ccc' }, entry)
  end

  def test_no_debounce_enqueues_at_once
    cycle(debounce: 0)
    push('bbb')
    cycle(debounce: 0)
    assert_equal [['widget', TOPIC]], @enqueued
  end

  def test_first_cycle_enqueues_when_the_last_review_was_of_another_head
    reviewed(TOPIC, 'old')
    cycle
    assert_empty @enqueued
    assert_equal({ 'pending' => { 'head' => 'aaa', 'since' => T0.to_i } }, entry)
    cycle(minutes: 30)
    assert_equal [['widget', TOPIC]], @enqueued
    assert_equal({ 'head' => 'aaa' }, entry)
  end

  def test_review_by_hand_meanwhile_is_not_repeated
    cycle
    push('bbb')
    cycle(minutes: 1)
    reviewed(TOPIC, 'bbb')
    cycle(minutes: 40)
    assert_empty @enqueued
    assert_equal({ 'head' => 'bbb' }, entry)
  end

  def test_branch_with_an_open_pr_is_left_to_the_pr
    cycle
    push('bbb')
    cycle(minutes: 1)
    cycle(minutes: 40, pr_heads: %w[zzz bbb])
    push('ccc')
    cycle(minutes: 80, pr_heads: %w[zzz ccc])
    cycle(minutes: 200, pr_heads: %w[zzz ccc])
    assert_empty @enqueued
    assert_equal({ 'head' => 'ccc', 'pr' => true }, entry)
    assert_equal 2, @logs.grep(/left to the PR review/).size

    # PR closed without a new commit: that head is not reviewed again
    cycle(minutes: 300)
    assert_empty @enqueued
    assert_equal({ 'head' => 'ccc' }, entry)
  end

  def test_already_queued_topic_is_recorded_not_enqueued
    cycle(debounce: 0)
    push('bbb')
    @queued = [TOPIC]
    cycle(debounce: 0)
    assert_empty @enqueued
    assert_equal({ 'head' => 'bbb' }, entry)
  end

  def test_failed_enqueue_is_retried
    cycle(debounce: 0)
    push('bbb')
    cycle(debounce: 0, ok: false)
    assert_equal 'aaa', entry['head']
    cycle(minutes: 3, debounce: 0)
    assert_equal 2, @enqueued.size
    assert_equal({ 'head' => 'bbb' }, entry)
  end

  def test_unreachable_fork_keeps_the_state
    cycle
    saved = @remote.delete('https://github.com/alice/widget.git')
    cycle(minutes: 3)
    assert_equal({ 'head' => 'aaa' }, entry)
    assert_includes @logs.last, 'could not list branches of alice/widget'
    @remote['https://github.com/alice/widget.git'] = saved
    push('bbb')
    cycle(minutes: 6, debounce: 0)
    assert_equal [['widget', TOPIC]], @enqueued
  end

  def test_deleted_branch_is_forgotten
    cycle
    @remote['https://github.com/alice/widget.git'].delete('feature/x')
    cycle(minutes: 3)
    assert_nil entry
    assert_includes @logs.last, 'branch is gone'
    cycle(minutes: 6)
    assert_equal 1, @logs.grep(/is gone/).size
  end

  def test_removing_the_findings_ends_the_watch
    cycle
    FileUtils.rm_rf(File.join(@findings, TOPIC))
    push('bbb')
    cycle(minutes: 60, debounce: 0)
    assert_empty @enqueued
    assert_nil entry
  end

  def test_watches_only_branch_topics_and_lists_each_fork_once
    @remote['https://github.com/bob/widget.git'] = { 'fix' => 'b1' }
    watch('br-alice__main')
    watch('br-bob__fix')
    watch('pr12')
    cycle
    assert_equal %w[https://github.com/alice/widget.git https://github.com/bob/widget.git], @listed
    state = JSON.parse(File.read(@state_file))['widget']
    assert_equal %w[br-alice__feature-x br-alice__main br-bob__fix], state.keys.sort
  end
end

class ReviewPollBranchesTest < Minitest::Test
  FakeBranchPoll = Struct.new(:calls, :crash) do
    def run(proj, pr_heads, enqueue:, now:)
      calls << [proj[:name], pr_heads]
      raise 'boom' if crash
    end
  end

  def with_poller
    Dir.mktmpdir do |dir|
      ENV['REVIEW_POLL_STATE'] = File.join(dir, '.review-poll.state')
      ENV['WORKSPACE_DIR'] = dir
      yield ReviewPoll.new(base_dir: dir), dir
    ensure
      ENV.delete('REVIEW_POLL_STATE')
      ENV.delete('WORKSPACE_DIR')
    end
  end

  def run_once(poller, projects)
    poller.run_once(projects: projects, fetch: ->(_s) { [{ number: 1, head: 'aaa', base: 'main' }] },
                    enqueue: ->(_p, _t) { true }, refresh: ->(_p, _b) {})
  end

  def project(branches)
    [{ name: 'psp', source: 'o/psp', prefix: 'pr', base_branch: 'main', master_dir: '/tmp/psp/master',
       branches: branches }]
  end

  def test_branch_step_gets_the_open_pr_heads
    with_poller do |poller, _|
      fake = FakeBranchPoll.new([], false)
      poller.instance_variable_set(:@branch_poll, fake)
      run_once(poller, project(true))
      assert_equal [['psp', ['aaa']]], fake.calls
    end
  end

  def test_branch_step_is_off_by_default
    with_poller do |poller, _|
      fake = FakeBranchPoll.new([], false)
      poller.instance_variable_set(:@branch_poll, fake)
      run_once(poller, project(false))
      assert_empty fake.calls
    end
  end

  def test_crash_in_branch_step_does_not_stop_the_pr_poll
    with_poller do |poller, _|
      poller.instance_variable_set(:@branch_poll, FakeBranchPoll.new([], true))
      out, = capture_io { run_once(poller, project(true)) }
      assert_includes out, 'branch step crashed'
      assert_equal({ 'pr1' => 'aaa' }, poller.state['psp'])
    end
  end

  def test_poll_branches_is_read_from_project_yaml
    with_poller do |poller, dir|
      FileUtils.mkdir_p(File.join(dir, 'w'))
      File.write(File.join(dir, 'w', 'project.yaml'),
                 "name: w\nsource: o/w\nbase_branch: main\npoll:\n  enabled: true\n  branches: true\n")
      FileUtils.mkdir_p(File.join(dir, 'v'))
      File.write(File.join(dir, 'v', 'project.yaml'),
                 "name: v\nsource: o/v\nbase_branch: main\npoll:\n  enabled: true\n")
      assert_equal({ 'v' => false, 'w' => true }, poller.enabled_projects.to_h { |p| [p[:name], p[:branches]] })
    end
  end
end
