require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'open3'

class EnqueueTest < Minitest::Test
  BIN = File.expand_path('../bin/enqueue', __dir__)

  def setup
    @dir = Dir.mktmpdir
    @ws = File.join(@dir, 'ws')
    @state = File.join(@dir, 'state')
    FileUtils.mkdir_p(File.join(@ws, 'p'))
    File.write(File.join(@ws, 'p', 'project.yaml'), "name: p\n")
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def enqueue(*args)
    env = { 'WORKSPACE_DIR' => @ws, 'STATE_DIR' => @state, 'DEFAULT_PROJECT' => nil, 'REVIEW_QUEUE_FILE' => nil }
    Open3.capture2e(env, BIN, *args)
  end

  def queue_lines
    File.exist?(File.join(@state, 'queue')) ? File.read(File.join(@state, 'queue')).lines.map(&:chomp) : []
  end

  def test_force_marks_lines
    _out, st = enqueue('--force', 'p', '123', 't5')
    assert st.success?
    assert_equal ['p t123 force', 'p t5 force'], queue_lines
  end

  def test_without_force_unchanged
    _out, st = enqueue('p', 't5')
    assert st.success?
    assert_equal ['p t5'], queue_lines
  end

  def test_force_rejected_for_commits
    out, st = enqueue('--force', 'p', 'commits', 'a1b2c3d..e4f5a6b')
    refute st.success?
    assert_match(/--force applies to topics/, out)
    assert_empty queue_lines
  end

  def test_force_alone_is_usage_error
    out, st = enqueue('--force')
    refute st.success?
    assert_match(/Usage: enqueue/, out)
  end
end
