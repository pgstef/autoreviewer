require 'json'
require 'fileutils'
require 'tmpdir'
require 'socket'
require 'open3'
require_relative 'finding'

module ReviewRun
  class Carry
    def initialize(workspace_dir:, project:, topic:, version:, outdir:, prev_dir:,
                   pgbin:, master_pgbin:, timeout: 300, out: $stdout)
      @ws = workspace_dir
      @project = project
      @topic = topic
      @version = version
      @outdir = outdir
      @prev_dir = prev_dir
      @pgbin = pgbin
      @master_pgbin = master_pgbin
      @timeout = timeout
      @out = out
    end

    def done?
      File.exist?(rerun_path)
    end

    def run
      return nil unless prev_dir_abs && Dir.exist?(File.join(prev_dir_abs, 'findings'))
      return JSON.parse(File.read(rerun_path)) if done?

      FileUtils.mkdir_p(File.join(outdir_abs, 'findings'))
      results = {}
      carried_ids.each { |id, error| results[id] = error ? carry_unparsed(id, error) : carry_one(id) }
      data = { 'previous' => prev_version, 'findings' => results }
      File.write(rerun_path, JSON.pretty_generate(data))
      data
    end

    private

    def outdir_abs = File.join(@ws, @outdir)
    def prev_dir_abs = @prev_dir && File.join(@ws, @prev_dir)
    def rerun_path = File.join(outdir_abs, 'rerun.json')
    def review_dir = File.join(@ws, @project, 'review', @topic)
    def prev_version = File.basename(@prev_dir)[/\Av(\d+)\z/, 1]&.to_i

    # [id, nil] for a carried finding, [id, error] for one whose header does not parse
    def carried_ids
      Dir.glob(File.join(prev_dir_abs, 'findings', 'F*.md')).sort.filter_map do |p|
        id = File.basename(p, '.md')
        f = Finding.parse(p)
        [id, nil] if Finding::CARRIED.include?(f.header['state'])
      rescue StandardError => e
        [id, e.message.delete_prefix("#{p}: ").lines.first.to_s.chomp]
      end
    end

    # copied so the review can repair it, never run
    def carry_unparsed(id, error)
      copy_finding(id)
      note = "bad header: #{error}"
      @out.puts "carry #{id}: #{note}"
      { 'note' => note }
    end

    def copy_unless_present(rel)
      src = File.join(prev_dir_abs, rel)
      dst = File.join(outdir_abs, rel)
      return if !File.exist?(src) || File.exist?(dst)

      FileUtils.mkdir_p(File.dirname(dst))
      FileUtils.cp_r(src, dst)
    end

    def copy_finding(id)
      copy_unless_present("findings/#{id}.md")
      copy_unless_present("tests/#{id}.sh")
      copy_unless_present("tests/#{id}")
    end

    def carry_one(id)
      copy_finding(id)
      path = File.join(outdir_abs, 'findings', "#{id}.md")
      finding = Finding.parse(path)
      h = finding.header
      res = { 'state' => h['state'] }
      history_repro = nil

      if h['kind'] == 'design'
        res['kind'] = 'design'
      elsif h['repro']
        script = File.expand_path(File.join(outdir_abs, h['repro']))
        if script != File.join(outdir_abs, 'tests', "#{id}.sh")
          code = 2
          res['note'] = 'bad repro path'
        elsif !File.exist?(script)
          code = 2
          res['note'] = 'no script'
        else
          code, tail = run_repro(script, @pgbin)
        end
        res['repro'] = code
        history_repro = code
        if code == 2
          res['note'] = 'no build' if res['note'].nil? && !Dir.exist?(@pgbin.to_s)
          res['output_tail'] = tail if tail
        end
        if h['origin'].nil? && !res['note'] && Dir.exist?(@pgbin.to_s) && @master_pgbin && Dir.exist?(@master_pgbin)
          m, = run_repro(script, @master_pgbin)
          res['master'] = m
          h['origin'] = 'pre-existing' if m == 1
          h['origin'] = 'new' if m == 0
        end
        res['note'] = 'regressed' if h['state'] == 'fixed' && code == 1
        prior = (h['history'] || []).reverse.find { |e| e['v'] != @version }
        pr = prior && prior['repro']
        res['changed'] = (pr != code) if pr.is_a?(Integer)
      else
        res['repro'] = nil
      end

      if h['verified'] == 'reading' && h['kind'] != 'design'
        res['location'] = location_state(h['location'])
      end

      finding.append_history(v: @version, repro: history_repro, state: h['state'])
      finding.write(path)
      @out.puts log_line(id, res)
      res
    end

    def log_line(id, res)
      s = "carry #{id}: "
      s += res.key?('repro') && !res['repro'].nil? ? "repro #{res['repro']}" : 'no repro'
      s += " (master #{res['master']})" if res.key?('master')
      s += " location #{res['location']}" if res['location']
      s
    end

    def run_repro(script, pgbin)
      return [2, nil] unless pgbin && Dir.exist?(pgbin)

      workdir = Dir.mktmpdir('repro')
      log = "#{workdir}.log"
      env = ENV.keys.grep(/\APG/).to_h { |k| [k, nil] }
      env.merge!('PGBIN' => pgbin, 'WORKDIR' => workdir, 'PGPORT' => free_port.to_s)
      pid = Process.spawn(env, 'bash', script, chdir: outdir_abs, pgroup: true,
                                               %i[out err] => log)
      status = wait_with_deadline(pid)
      code = status && status.exitstatus
      code = 2 unless [0, 1].include?(code)
      tail = code == 2 ? File.read(log, encoding: 'UTF-8').scrub.lines.last(20).join.chomp : nil
      [code, tail]
    ensure
      stop_postmasters(workdir) if workdir
      FileUtils.rm_rf(workdir) if workdir
      FileUtils.rm_f(log) if log
    end

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def group_gone?(pid)
      Process.kill(0, -pid)
      false
    rescue Errno::ESRCH
      true
    end

    def wait_with_deadline(pid)
      deadline = now + @timeout
      status = nil
      loop do
        _, status = Process.wait2(pid, Process::WNOHANG)
        break if status || now >= deadline

        sleep 0.05
      end
      timed_out = status.nil?
      kill_group(pid, 'TERM')
      if timed_out
        grace = now + 5
        while now < grace
          _, status = Process.wait2(pid, Process::WNOHANG)
          break if status

          sleep 0.05
        end
      end
      grace = now + 1
      sleep 0.05 until group_gone?(pid) || now >= grace
      kill_group(pid, 'KILL')
      begin
        Process.wait(pid)
      rescue Errno::ECHILD
        nil
      end
      timed_out ? nil : status
    end

    def stop_postmasters(workdir)
      pids = Dir.glob(File.join(workdir, '**', 'postmaster.pid')).filter_map do |f|
        File.open(f, &:gets).to_i
      rescue SystemCallError
        nil
      end.select(&:positive?)
      pids.each { |p| signal(p, 'QUIT') }
      deadline = now + 5
      sleep 0.05 while pids.any? { |p| alive?(p) } && now < deadline
      pids.each { |p| signal(p, 'KILL') }
    end

    def signal(pid, sig)
      Process.kill(sig, pid)
    rescue SystemCallError
      nil
    end

    def alive?(pid)
      Process.kill(0, pid)
      File.read("/proc/#{pid}/stat")[/\) (\S)/, 1] != 'Z'
    rescue SystemCallError
      false
    end

    def kill_group(pid, sig)
      Process.kill(sig, -pid)
    rescue Errno::ESRCH, Errno::EPERM
      nil
    end

    def free_port
      s = TCPServer.new('127.0.0.1', 0)
      s.addr[1]
    ensure
      s&.close
    end

    def head_commit(dir)
      JSON.parse(File.read(File.join(dir, 'metadata.json')))['head_commit']
    rescue Errno::ENOENT, JSON::ParserError
      nil
    end

    def location_state(location)
      m = /\A(.+):(\d+)(?:-(\d+))?\z/.match(location.to_s.strip) or return 'unknown'
      file = m[1]
      lo = m[2].to_i
      hi = (m[3] || m[2]).to_i
      lo, hi = hi, lo if hi < lo
      old = head_commit(prev_dir_abs)
      new = head_commit(review_dir)
      return 'unknown' unless old && new && Dir.exist?(review_dir)

      _, st = Open3.capture2e('git', '-C', review_dir, 'cat-file', '-e', "#{new}:#{file}")
      return 'unknown' unless st.success?

      diff, st = Open3.capture2('git', '-C', review_dir, 'diff', '--unified=0', old, new, '--', file,
                                err: File::NULL)
      return 'unknown' unless st.success?

      touched = diff.scan(/^@@ -(\d+)(?:,(\d+))? \+/).any? do |a, b|
        a = a.to_i
        b = b ? b.to_i : 1
        first, last = b.zero? ? [a, a + 1] : [a, a + b - 1]
        first <= hi && last >= lo
      end
      touched ? 'changed' : 'unchanged'
    end
  end
end
