require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require 'fileutils'

load File.expand_path('../examples/workspace/bin/pg-build', __dir__)

class PgBuildTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir('pg-build-test')
    @pb = PgBuild.allocate
    @pb.instance_variable_set(:@build_dir, @dir)
    @pb.instance_variable_set(:@build_base, @dir)
    @pb.instance_variable_set(:@log_dir, @dir)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def step(cmd, **opts)
    result = nil
    capture_io { result = @pb.send(:run_step, 'test', cmd, opts) }
    result
  end

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  def test_step_results
    assert_equal :success, step(%w[true])
    assert_equal :failed, step(%w[false])
    assert_equal :success, step(%w[true], timeout: 5)
  end

  def test_wall_timeout_kills_process_group
    pidfile = File.join(@dir, 'child.pid')
    t0 = Time.now
    assert_equal :timeout, step(['sh', '-c', "sleep 300 & echo $! > #{pidfile}; wait"], timeout: 1)
    assert_operator Time.now - t0, :<, 20
    sleep 0.2
    refute alive?(File.read(pidfile).to_i), 'background child survived'
    assert_match(/exceeded 1s wall time/, File.read(File.join(@dir, 'test.log')))
  end

  def tap_run(script, timeout)
    @pb.instance_variable_set(:@test_timeout, timeout)
    env = @pb.send(:tap_timeout_env)
    FileUtils.mkdir_p(File.join(@dir, 't'))
    File.write(File.join(@dir, script), "END { print STDERR \"END ran\\n\" }\nsleep 30;\n")
    t0 = Time.now
    out, st = Open3.capture2e(env, 'perl', script, chdir: @dir)
    [out, st, Time.now - t0]
  end

  def test_tap_alarm_kills_test_script_and_runs_end
    out, st, took = tap_run('t/001_hang.pl', 1)
    refute st.success?
    assert_operator took, :<, 10
    assert_match(/pg-build: test exceeded 1s/, out)
    assert_match(/END ran/, out)
  end

  def test_tap_alarm_skips_non_test_scripts
    @pb.instance_variable_set(:@test_timeout, 1)
    env = @pb.send(:tap_timeout_env)
    out, st = Open3.capture2e(env, 'perl', '-e', 'sleep 2; print "done\n"', chdir: @dir)
    assert st.success?, out
    assert_equal "done\n", out
  end

  def test_tap_timeout_disabled
    @pb.instance_variable_set(:@test_timeout, nil)
    assert_empty @pb.send(:tap_timeout_env)
  end
end
