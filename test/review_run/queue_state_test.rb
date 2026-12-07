require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require_relative '../../lib/review_run/queue_state'

class QueueStateTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @q = File.join(@dir, 'queue')
    @p = File.join(@dir, 'queue.processed')
    File.write(@q, "a 1\nb 2\n\nc 3\nd 4\n")
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def qs
    ReviewRun::QueueState.new(@q, @p)
  end

  def test_missing_files
    File.delete(@q)
    s = qs
    assert_equal [], s.pending
    assert_equal 0, s.offset
    assert_equal 0, s.in_flight
  end

  def test_legacy_offset_head_in_flight
    File.write(@p, "1\n")
    s = qs
    assert_equal [[1, 'b 2'], [2, 'c 3'], [3, 'd 4']], s.pending
    assert_equal 1, s.in_flight
  end

  def test_out_of_order_finish
    qs.start(2)
    s = qs
    assert_equal 2, s.in_flight
    s.finish(2)
    assert_equal "0\ndone 2\ncurrent -\n", File.read(@p)
    s = qs
    assert_equal [[0, 'a 1'], [1, 'b 2'], [3, 'd 4']], s.pending
    assert_nil s.in_flight
  end

  def test_finish_head_advances_over_done
    s = qs
    s.finish(1)
    s.finish(2)
    s.finish(0)
    assert_equal 3, s.offset
    assert_equal "3\ncurrent -\n", File.read(@p)
    assert_equal [[3, 'd 4']], qs.pending
  end

  def test_stale_done_below_offset_dropped
    File.write(@p, "2\ndone 0 1 3\ncurrent 2\n")
    s = qs
    assert_equal [[2, 'c 3']], s.pending
    assert_equal 2, s.in_flight
    s.finish(2)
    assert_equal "4\ncurrent -\n", File.read(@p)
  end
end
