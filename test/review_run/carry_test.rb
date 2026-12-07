require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'json'
require 'stringio'

require_relative '../../lib/review_run/finding'
require_relative '../../lib/review_run/carry'

class CarryTest < Minitest::Test
  def setup
    @ws = Dir.mktmpdir('carry')
    @prev_dir = 'postgres/findings/t1/v1'
    @outdir = 'postgres/findings/t1/v2'
    @prev = File.join(@ws, @prev_dir)
    @out = File.join(@ws, @outdir)
    @pgbin = File.join(@ws, 'pgbin')
    @master = File.join(@ws, 'master')
    FileUtils.mkdir_p([File.join(@prev, 'findings'), File.join(@prev, 'tests'), @out, @pgbin, @master])
    @log = StringIO.new
  end

  def teardown
    FileUtils.rm_rf(@ws)
  end

  def finding(id, **h)
    header = { 'id' => id, 'kind' => 'code', 'title' => "t #{id}", 'state' => 'open',
               'repro' => "tests/#{id}.sh", 'history' => [{ 'v' => 1, 'repro' => 1, 'state' => 'open' }] }
    header.merge!(h.transform_keys(&:to_s))
    header.delete_if { |_, v| v == :drop }
    ReviewRun::Finding.new(header, "body\n").write(File.join(@prev, 'findings', "#{id}.md"))
  end

  def script(id, body)
    File.write(File.join(@prev, 'tests', "#{id}.sh"), "#{body}\n")
  end

  def carry(**o)
    ReviewRun::Carry.new(workspace_dir: @ws, project: 'postgres', topic: 't1', version: 2,
                         outdir: @outdir, prev_dir: @prev_dir, pgbin: @pgbin,
                         master_pgbin: @master, timeout: 10, out: @log, **o)
  end

  def out_finding(id)
    ReviewRun::Finding.parse(File.join(@out, 'findings', "#{id}.md"))
  end

  def test_returns_nil_without_prev
    assert_nil carry(prev_dir: nil).run
    refute File.exist?(File.join(@out, 'rerun.json'))
  end

  def test_returns_nil_for_old_format_prev
    FileUtils.rm_rf(File.join(@prev, 'findings'))
    assert_nil carry.run
    refute File.exist?(File.join(@out, 'rerun.json'))
  end

  def test_copies_carried_not_withdrawn_or_closed
    %w[open regressed fixed dismissed withdrawn closed].each_with_index do |s, i|
      id = format('F%03d', i + 1)
      finding(id, state: s)
      script(id, 'exit 0')
    end
    FileUtils.mkdir_p(File.join(@prev, 'tests', 'F001'))
    File.write(File.join(@prev, 'tests', 'F001', 'a.sql'), 'select 1;')
    r = carry.run
    assert_equal %w[F001 F002 F003 F004], r['findings'].keys.sort
    assert_equal 1, r['previous']
    assert File.exist?(File.join(@out, 'tests', 'F001.sh'))
    assert File.exist?(File.join(@out, 'tests', 'F001', 'a.sql'))
    refute File.exist?(File.join(@out, 'findings', 'F005.md'))
    refute File.exist?(File.join(@out, 'findings', 'F006.md'))
    assert File.exist?(File.join(@out, 'rerun.json'))
  end

  def test_repro_exit_codes
    { 0 => 0, 1 => 1, 2 => 2, 7 => 2 }.each do |code, want|
      id = format('F%03d', code + 1)
      finding(id)
      script(id, "exit #{code}")
      assert_equal want, carry.run['findings'][id]['repro'], "exit #{code}"
      FileUtils.rm_rf(@out)
      FileUtils.mkdir_p(@out)
      FileUtils.rm_f(File.join(@prev, 'findings', "#{id}.md"))
    end
  end

  def test_repro_env
    finding('F001')
    seen = File.join(@ws, 'seen')
    script('F001', "echo \"$PGBIN $WORKDIR $PGPORT\" > #{seen}; test -d \"$WORKDIR\" && echo yes >> #{seen}; exit 0")
    carry(master_pgbin: nil).run
    line, existed = File.readlines(seen).map(&:chomp)
    pgbin, workdir, port = line.split
    assert_equal @pgbin, pgbin
    assert_equal 'yes', existed
    refute File.exist?(workdir)
    assert_match(/\A\d+\z/, port)
    assert_operator port.to_i, :>, 0
  end

  def test_timeout_kills_group
    finding('F001')
    pidf = File.join(@ws, 'pid')
    script('F001', "sleep 30 & echo $! > #{pidf}; wait")
    t = Time.now
    r = carry(timeout: 1).run
    assert_operator Time.now - t, :<, 10
    assert_equal 2, r['findings']['F001']['repro']
    pid = File.read(pidf).to_i
    gone = 20.times.any? do
      sleep 0.1
      begin
        Process.kill(0, pid)
        false
      rescue Errno::ESRCH
        true
      end
    end
    assert gone, 'child still alive'
  end

  def test_no_build
    finding('F001')
    marker = File.join(@ws, 'ran')
    script('F001', "touch #{marker}; exit 0")
    r = carry(pgbin: File.join(@ws, 'nope')).run
    assert_equal 2, r['findings']['F001']['repro']
    assert_equal 'no build', r['findings']['F001']['note']
    refute File.exist?(marker)
  end

  def test_master_fills_origin
    finding('F001')
    script('F001', 'if [ "$PGBIN" = ' + @master + ' ]; then exit 1; else exit 0; fi')
    r = carry.run
    assert_equal 1, r['findings']['F001']['master']
    assert_equal 'pre-existing', out_finding('F001').header['origin']
  end

  def test_master_new_and_origin_kept
    finding('F001')
    finding('F002', origin: 'new')
    script('F001', 'if [ "$PGBIN" = ' + @master + ' ]; then exit 0; else exit 1; fi')
    script('F002', 'exit 1')
    r = carry.run
    assert_equal 0, r['findings']['F001']['master']
    assert_equal 'new', out_finding('F001').header['origin']
    refute r['findings']['F002'].key?('master')
  end

  def test_regressed_note
    finding('F001', state: 'fixed')
    script('F001', 'exit 1')
    r = carry.run
    assert_equal 'regressed', r['findings']['F001']['note']
    assert_equal 'fixed', r['findings']['F001']['state']
  end

  def test_changed_flag
    finding('F001')
    finding('F002')
    finding('F003', history: [{ 'v' => 1, 'state' => 'open' }])
    script('F001', 'exit 0')
    script('F002', 'exit 1')
    script('F003', 'exit 1')
    r = carry.run['findings']
    assert_equal true, r['F001']['changed']
    assert_equal false, r['F002']['changed']
    refute r['F003'].key?('changed')
  end

  def test_history_entry
    finding('F001')
    script('F001', 'exit 0')
    carry.run
    h = out_finding('F001').header['history']
    assert_equal({ 'v' => 2, 'repro' => 0, 'state' => 'open' }, h.last)
  end

  def test_design_and_no_repro
    finding('F001', kind: 'design', repro: nil)
    finding('F002', repro: nil, verified: 'repro')
    r = carry.run['findings']
    assert_equal({ 'state' => 'open', 'kind' => 'design' }, r['F001'])
    assert_equal({ 'state' => 'open', 'repro' => nil }, r['F002'])
  end

  def git(*args)
    system('git', '-C', @repo, *args, out: File::NULL, err: File::NULL) or raise "git #{args}"
  end

  def commit_sha
    `git -C #{@repo} rev-parse HEAD`.chomp
  end

  def test_location_check
    @repo = File.join(@ws, 'postgres', 'review', 't1')
    FileUtils.mkdir_p(@repo)
    git('init', '-q')
    git('config', 'user.email', 'a@b')
    git('config', 'user.name', 'a')
    File.write(File.join(@repo, 'a.c'), (1..50).map { |i| "line #{i}\n" }.join)
    git('add', '.')
    git('commit', '-qm', 'one')
    c1 = commit_sha
    lines = File.readlines(File.join(@repo, 'a.c'))
    lines[19] = "changed\n"
    File.write(File.join(@repo, 'a.c'), lines.join)
    git('commit', '-qam', 'two')
    c2 = commit_sha
    File.write(File.join(@prev, 'metadata.json'), JSON.dump('head_commit' => c1))
    File.write(File.join(@repo, 'metadata.json'), JSON.dump('head_commit' => c2))

    finding('F001', location: 'a.c:5-10', verified: 'reading', repro: nil)
    finding('F002', location: 'a.c:18-22', verified: 'reading', repro: nil)
    finding('F003', location: 'a.c:20', verified: 'reading', repro: nil)
    finding('F004', location: 'nowhere', verified: 'reading', repro: nil)
    finding('F005', location: 'gone.c:1-2', verified: 'reading', repro: nil)
    r = carry.run['findings']
    assert_equal 'unchanged', r['F001']['location']
    assert_equal 'changed', r['F002']['location']
    assert_equal 'changed', r['F003']['location']
    assert_equal 'unknown', r['F004']['location']
    assert_equal 'unknown', r['F005']['location']
  end

  def test_location_unknown_commit
    finding('F001', location: 'a.c:5-10', verified: 'reading', repro: nil)
    File.write(File.join(@prev, 'metadata.json'), JSON.dump('head_commit' => 'deadbeef'))
    assert_equal 'unknown', carry.run['findings']['F001']['location']
  end

  def gone?(pid, tries: 30)
    tries.times do
      alive = begin
        Process.kill(0, pid)
        File.read("/proc/#{pid}/stat")[/\) (\S)/, 1] != 'Z'
      rescue SystemCallError
        false
      end
      return true unless alive

      sleep 0.1
    end
    false
  end

  def test_non_utf8_output
    finding('F001')
    script('F001', "printf 'bad \\xff caf\xc3\xa9\\n'; exit 2")
    _, err = capture_io { @r = carry.run }
    assert_equal '', err
    assert_equal 2, @r['findings']['F001']['repro']
    assert JSON.parse(File.read(File.join(@out, 'rerun.json')))
  end

  def test_background_process_cleaned_after_exit
    finding('F001')
    pidf = File.join(@ws, 'pid')
    script('F001', "sleep 300 & echo $! > #{pidf}; exit 0")
    assert_equal 0, carry.run['findings']['F001']['repro']
    assert gone?(File.read(pidf).to_i), 'sleep leaked'
  end

  def test_setsid_postmaster_killed
    finding('F001')
    pidf = File.join(@ws, 'pid')
    script('F001', "setsid perl -e '\$SIG{QUIT}=\"DEFAULT\"; exec \"sleep\", 300' & echo $! > #{pidf}; mkdir -p $WORKDIR/data; cp #{pidf} $WORKDIR/data/postmaster.pid; exit 1")
    assert_equal 1, carry.run['findings']['F001']['repro']
    assert gone?(File.read(pidf).to_i, tries: 30), 'postmaster leaked'
  end

  def test_pg_env_scrubbed
    finding('F001')
    seen = File.join(@ws, 'seen')
    script('F001', "echo \"[${PGHOST-unset}]\" > #{seen}; exit 0")
    old = ENV['PGHOST']
    ENV['PGHOST'] = 'leak'
    carry(master_pgbin: nil).run
    assert_equal "[unset]\n", File.read(seen)
  ensure
    old ? ENV['PGHOST'] = old : ENV.delete('PGHOST')
  end

  def test_bad_repro_path
    finding('F001', repro: '../../../../../../etc/hosts')
    marker = File.join(@ws, 'ran')
    script('F001', "touch #{marker}")
    r = carry.run['findings']['F001']
    assert_equal 2, r['repro']
    assert_equal 'bad repro path', r['note']
    refute File.exist?(marker)
  end

  def test_no_script
    finding('F001')
    r = carry.run['findings']['F001']
    assert_equal 2, r['repro']
    assert_equal 'no script', r['note']
  end

  def test_bad_header_copied_not_run
    finding('F001')
    script('F001', 'exit 1')
    marker = File.join(@ws, 'ran')
    File.write(File.join(@prev, 'findings', 'F002.md'), "---\nid: 7\ntitle: t\n---\nbody\n")
    script('F002', "touch #{marker}")
    FileUtils.mkdir_p(File.join(@prev, 'tests', 'F002'))
    File.write(File.join(@prev, 'tests', 'F002', 'a.sql'), 'select 1;')
    File.write(File.join(@prev, 'findings', 'F003.md'), "no front matter\n")
    r = carry.run['findings']
    assert_equal 1, r['F001']['repro']
    assert_equal({ 'note' => 'bad header: invalid id: 7' }, r['F002'])
    assert_equal({ 'note' => 'bad header: missing front matter' }, r['F003'])
    assert_equal "---\nid: 7\ntitle: t\n---\nbody\n", File.read(File.join(@out, 'findings', 'F002.md'))
    assert File.exist?(File.join(@out, 'tests', 'F002.sh'))
    assert File.exist?(File.join(@out, 'tests', 'F002', 'a.sql'))
    assert File.exist?(File.join(@out, 'findings', 'F003.md'))
    refute File.exist?(marker)
    assert_includes @log.string, 'carry F002: bad header: invalid id: 7'
  end

  def test_resume_no_double_history
    finding('F001')
    script('F001', 'exit 0')
    c = carry
    first = c.run
    assert c.done?
    raw = File.read(File.join(@out, 'rerun.json'))
    second = carry.run
    assert_equal first, second
    assert_equal raw, File.read(File.join(@out, 'rerun.json'))
    assert_equal 1, out_finding('F001').header['history'].count { |h| h['v'] == 2 }
  end

  def test_rerun_after_partial_does_not_double_history
    finding('F001')
    script('F001', 'exit 0')
    carry.run
    File.delete(File.join(@out, 'rerun.json'))
    carry.run
    assert_equal 1, out_finding('F001').header['history'].count { |h| h['v'] == 2 }
  end
end
