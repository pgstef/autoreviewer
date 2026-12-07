require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'json'
require 'open3'

require_relative '../lib/branch_topic'

class BranchTopicTest < Minitest::Test
  def test_from_spec
    assert_equal 'br-alice__fix-leak', BranchTopic.from_spec('alice:fix-leak')
    assert_equal 'br-alice__feature-x_1.2', BranchTopic.from_spec('alice:feature/x_1.2')
    assert_equal 'br-dAdA-bird__a', BranchTopic.from_spec('dAdA-bird:a')
  end

  def test_from_spec_rejects_invalid
    ['alice', ':x', 'alice:', 'a:b:c', 'alice:-x', 'alice:/x', 'alice:x/', 'alice:a..b', 'alice:a b',
     'al__ice:x', '-alice:x'].each do |spec|
      assert_nil BranchTopic.from_spec(spec), spec
    end
  end

  def test_parse_round_trip
    assert_equal %w[alice fix-leak], BranchTopic.parse('br-alice__fix-leak')
    # the owner ends at the first separator, whatever the branch holds
    assert_equal %w[alice a__b], BranchTopic.parse(BranchTopic.from_spec('alice:a__b'))
    assert_equal %w[corp_alice x], BranchTopic.parse('br-corp_alice__x')
  end

  def test_parse_rejects_other_topics
    %w[pr123 t49610 br-alice br-alice__ br-__x alice__x].each { |t| assert_nil BranchTopic.parse(t), t }
  end

  def test_candidates
    assert_equal ['feature/x'], BranchTopic.candidates('feature-x', %w[main feature/x feature/xy])
    assert_equal %w[feature/x feature-x], BranchTopic.candidates('feature-x', %w[feature/x feature-x])
  end
end

# Runs the hooks against local repositories: every https://github.com/ URL is
# rewritten to a directory of bare repos.
class GithubBranchHookTest < Minitest::Test
  BIN = File.expand_path('../bin', __dir__)

  def setup
    @tmp = Dir.mktmpdir
    @hub = File.join(@tmp, 'hub')
    @env = {
      'GIT_CONFIG_COUNT' => '1',
      'GIT_CONFIG_KEY_0' => "url.#{@hub}/.insteadOf",
      'GIT_CONFIG_VALUE_0' => 'https://github.com/',
      'GIT_CONFIG_GLOBAL' => File::NULL,
      'GIT_CONFIG_SYSTEM' => File::NULL,
      'GIT_AUTHOR_NAME' => 'Alice', 'GIT_AUTHOR_EMAIL' => 'alice@example.com',
      'GIT_COMMITTER_NAME' => 'Alice', 'GIT_COMMITTER_EMAIL' => 'alice@example.com'
    }
    @project_dir = File.join(@tmp, 'ws', 'widget')
    FileUtils.mkdir_p(@project_dir)
    @yaml = File.join(@project_dir, 'project.yaml')
    File.write(@yaml, "name: widget\nsource: acme/widget\nbase_branch: main\ntopic_prefix: pr\n")

    # acme/widget: upstream with one commit on main; alice/widget: its fork.
    work = File.join(@tmp, 'work')
    sh('git', 'init', '-q', '-b', 'main', work)
    commit(work, 'README', 'base', 'Initial commit')
    sh('git', 'clone', '-q', '--bare', work, File.join(@hub, 'acme', 'widget.git'))
    @work = work
    @fork = File.join(@hub, 'alice', 'widget.git')
    sh('git', 'clone', '-q', '--bare', work, @fork)
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def sh(*cmd, dir: nil)
    out, status = Open3.capture2e(@env, *cmd, **(dir ? { chdir: dir } : {}))
    assert status.success?, "#{cmd.join(' ')} failed:\n#{out}"
    out
  end

  def commit(dir, file, content, message)
    File.write(File.join(dir, file), content)
    sh('git', 'add', '-A', dir: dir)
    sh('git', 'commit', '-q', '-m', message, dir: dir)
  end

  # Commits on a new branch of the work repo and pushes it to the fork.
  def push_branch(name, commits)
    sh('git', 'checkout', '-q', '-B', name, 'main', dir: @work)
    commits.each_with_index { |msg, i| commit(@work, "f#{i}", msg, msg) }
    sh('git', 'push', '-q', '--force', @fork, name, dir: @work)
    sh('git', 'rev-parse', 'HEAD', dir: @work).strip
  end

  def ingest(topic, hook: 'github-pr')
    Open3.capture2e(@env, File.join(BIN, hook), '--project', @yaml, topic)
  end

  def test_ingests_fork_branch_through_github_pr
    head = push_branch('feature/x', ["Add x\n\nBecause y.", 'Fix x'])
    out, status = ingest('br-alice__feature-x')
    assert status.success?, out

    review = File.join(@project_dir, 'review', 'br-alice__feature-x')
    assert_equal head, sh('git', 'rev-parse', 'HEAD', dir: review).strip
    # what the review prompts run
    assert_equal "f0\nf1\n", sh('git', 'diff', '--name-only', 'main...HEAD', dir: review)

    meta = JSON.parse(File.read(File.join(review, 'metadata.json')))
    assert_equal(
      { 'project' => 'widget', 'topic' => 'br-alice__feature-x', 'version' => 1, 'title' => 'alice:feature/x',
        'source_url' => 'https://github.com/acme/widget/compare/main...alice:feature/x',
        'base_branch' => 'main', 'branch_owner' => 'alice', 'branch' => 'feature/x', 'head_sha' => head },
      meta
    )

    disc = File.read(File.join(review, 'discussion.txt'))
    assert_match(/\ABranch alice:feature\/x: /, disc)
    assert_includes disc, 'COMMITS (2, oldest first)'
    assert_includes disc, 'Because y.'
    assert_operator disc.index('Add x'), :<, disc.index('Fix x')
    refute_includes disc, 'Initial commit'
  end

  def test_reingest_moves_worktree_and_bumps_version
    push_branch('one', ['First'])
    out, status = ingest('br-alice__one', hook: 'github-branch')
    assert status.success?, out
    FileUtils.mkdir_p(File.join(@project_dir, 'findings', 'br-alice__one', 'v1'))

    head = push_branch('one', %w[First Second])
    out, status = ingest('br-alice__one', hook: 'github-branch')
    assert status.success?, out

    review = File.join(@project_dir, 'review', 'br-alice__one')
    assert_equal head, sh('git', 'rev-parse', 'HEAD', dir: review).strip
    meta = JSON.parse(File.read(File.join(review, 'metadata.json')))
    assert_equal 2, meta['version']
    assert_equal head, meta['head_sha']
  end

  def test_single_commit_title_is_its_subject
    push_branch('one', ["Teach the widget to spin\n\nDetails."])
    out, status = ingest('br-alice__one')
    assert status.success?, out
    meta = JSON.parse(File.read(File.join(@project_dir, 'review', 'br-alice__one', 'metadata.json')))
    assert_equal 'Teach the widget to spin', meta['title']
  end

  def test_fails_on_missing_branch
    out, status = ingest('br-alice__nope')
    refute status.success?
    assert_includes out, 'has no branch matching "nope"'
  end

  def test_fails_on_ambiguous_branch
    push_branch('feature/x', ['A'])
    push_branch('feature-x', ['B'])
    out, status = ingest('br-alice__feature-x')
    refute status.success?
    assert_includes out, 'ambiguous'
  end

  def test_fails_on_missing_fork
    out, status = ingest('br-bob__x')
    refute status.success?
    assert_includes out, 'could not list branches'
  end

  def test_fails_when_branch_has_nothing_to_review
    push_branch('same', [])
    out, status = ingest('br-alice__same')
    refute status.success?
    assert_includes out, 'nothing to review'
  end
end

class EnqueueBranchTest < Minitest::Test
  ENQUEUE = File.expand_path('../bin/enqueue', __dir__)

  def setup
    @tmp = Dir.mktmpdir
    @ws = File.join(@tmp, 'ws')
    FileUtils.mkdir_p(File.join(@ws, 'widget'))
    File.write(File.join(@ws, 'widget', 'project.yaml'), "name: widget\nsource: acme/widget\ntopic_prefix: pr\n")
    FileUtils.mkdir_p(File.join(@ws, 'mail'))
    File.write(File.join(@ws, 'mail', 'project.yaml'), "name: mail\n")
    @queue = File.join(@tmp, 'state', 'queue')
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def enqueue(*args)
    env = { 'WORKSPACE_DIR' => @ws, 'STATE_DIR' => File.join(@tmp, 'state'), 'REVIEW_QUEUE_FILE' => '',
            'DEFAULT_PROJECT' => '' }
    Open3.capture2e(env, ENQUEUE, *args)
  end

  def queued
    File.exist?(@queue) ? File.readlines(@queue, chomp: true) : []
  end

  def test_branch_spec_and_branch_topic
    out, status = enqueue('widget', 'alice:feature/x', 'br-bob__fix', '12')
    assert status.success?, out
    assert_equal ['widget br-alice__feature-x', 'widget br-bob__fix', 'widget pr12'], queued
  end

  def test_rejects_invalid_spec
    out, status = enqueue('widget', 'alice:a..b')
    refute status.success?
    assert_includes out, 'not a valid topic'
    assert_empty queued
  end

  def test_rejects_branch_for_project_without_source
    out, status = enqueue('mail', 'alice:x')
    refute status.success?
    assert_includes out, "has no 'source'"
    _, status = enqueue('mail', 'br-alice__x')
    refute status.success?
    assert_empty queued
  end
end
