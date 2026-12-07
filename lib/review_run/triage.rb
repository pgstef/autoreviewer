require 'json'
require 'open3'

module ReviewRun
  class Triage
    CLASSES = %w[identical cosmetic minor major redesign].freeze
    MODEL_CLASSES = %w[cosmetic minor major redesign].freeze
    MODEL = 'haiku'.freeze
    MAX_RANGE_DIFF = 204_800
    TRUNCATED = '[range-diff truncated]'.freeze

    INSTRUCTIONS = <<~TEXT.freeze
      You classify how much a PostgreSQL patch series changed between two versions.
      Classes:
      - cosmetic: only tests, docs, comments, whitespace, commit messages changed
      - minor: small code changes within the existing mechanism
      - major: substantial code changes, same design and mechanism
      - redesign: different mechanism, data structures or interfaces; on-disk, protocol or catalog change; patches split or merged into a different shape
      When unsure between two classes, pick the larger change.
      Answer with exactly one JSON object and nothing else:
      {"class": "cosmetic|minor|major|redesign", "reason": "one sentence", "changed_files": ["paths of files whose code changed"]}
    TEXT

    attr_reader :result

    def initialize(workspace_dir:, project:, topic:, version:, outdir:, prev_dir:,
                   session:, paused:, log:, out: $stdout)
      @ws = workspace_dir
      @project = project
      @topic = topic
      @version = version
      @outdir = outdir
      @prev_dir = prev_dir
      @session = session
      @paused = paused
      @log = log
      @out = out
      @result = nil
    end

    def done?
      File.exist?(triage_path)
    end

    def run
      return nil unless prev_version
      existing = read_existing
      return existing if existing

      old = old_pair
      new = pair_from(File.join(review_dir, 'metadata.json'))
      return nil unless old && new

      range_diff = git('range-diff', '--no-color', "#{old[:base]}..#{old[:head]}",
                       "#{new[:base]}..#{new[:head]}")
      return nil unless range_diff

      lines = range_diff.lines.filter_map { |l| l[/\A\s*\S+:\s+\S+\s+([=!<>])\s/, 1] }
      stats = { 'identical' => lines.count('='), 'changed' => lines.count('!'),
                'added' => lines.count('>'), 'removed' => lines.count('<') }
      data = if !lines.empty? && lines.all?('=')
               identical_data
             else
               model_data(old, new, range_diff)
             end
      data = {
        'class' => data[:class], 'reason' => data[:reason], 'changed_files' => data[:changed_files],
        'previous' => prev_version,
        'commits' => { 'old' => str_keys(old), 'new' => str_keys(new) },
        'range_diff' => stats, 'model' => data[:model], 'fallback' => data[:fallback]
      }
      File.write(triage_path, JSON.pretty_generate(data))
      @out.puts "triage: #{data['class']}#{" (fallback: #{data['fallback']})" if data['fallback']}"
      data
    end

    private

    def read_existing
      JSON.parse(File.read(triage_path)) if done?
    rescue JSON::ParserError
      nil
    end

    def outdir_abs = File.join(@ws, @outdir)
    def triage_path = File.join(outdir_abs, 'triage.json')
    def review_dir = File.join(@ws, @project, 'review', @topic)
    def prev_version = @prev_dir && File.basename(@prev_dir)[/\Av(\d+)\z/, 1]&.to_i
    def str_keys(pair) = { 'base' => pair[:base], 'head' => pair[:head] }

    def git(*args)
      o, st = Open3.capture2('git', '-C', review_dir, *args, err: File::NULL)
      st.success? ? o.scrub : nil
    rescue SystemCallError
      nil
    end

    def commit?(sha)
      sha.is_a?(String) && !sha.empty? && !git('cat-file', '-e', "#{sha}^{commit}").nil?
    end

    def pair_from(path)
      m = JSON.parse(File.read(path))
      pair = { base: m['base_commit'], head: m['head_commit'] }
      pair if commit?(pair[:base]) && commit?(pair[:head])
    rescue Errno::ENOENT, JSON::ParserError
      nil
    end

    def old_pair
      pair_from(File.join(@ws, @prev_dir, 'metadata.json')) || hackorum_pair
    end

    def hackorum_pair
      ref = "hackorum/#{@topic}_#{prev_version}"
      msg = git('log', '-1', '--format=%B', ref) or return nil
      base = msg[/^Hackorum-Base:\s*([0-9a-f]{7,40})\s*$/, 1]
      head = git('rev-parse', '--verify', '-q', "#{ref}^")&.strip
      pair = { base: base, head: head }
      pair if commit?(base) && commit?(head)
    end

    def identical_data
      unless Dir.exist?(File.join(@ws, @prev_dir, 'findings'))
        return { class: 'minor', reason: "patches identical but v#{prev_version} is old format (no findings to carry)",
                 changed_files: [] }
      end
      if (why = rerun_attention)
        return { class: 'minor', reason: "patches identical to v#{prev_version} but rerun needs review: #{why}",
                 changed_files: [] }
      end
      { class: 'identical', reason: "all commits identical to v#{prev_version}", changed_files: [] }
    end

    # carried findings whose reproducer rerun an agent has to look at, nil when none
    def rerun_attention
      findings = JSON.parse(File.read(File.join(outdir_abs, 'rerun.json')))['findings'] || {}
      hits = findings.filter_map do |id, r|
        why = rerun_flag(r)
        "#{id} #{why}" if why
      end
      hits.join(', ') unless hits.empty?
    rescue Errno::ENOENT
      nil
    rescue JSON::ParserError, NoMethodError, TypeError
      'rerun.json unreadable'
    end

    def rerun_flag(r)
      return 'unreadable entry' unless r.is_a?(Hash)
      return r['note'] if r['note'] && r['note'] != 'no build'
      return 'repro changed' if r['changed'] == true
      return "repro 0 (#{r['state']})" if r['repro'] == 0 && %w[open regressed].include?(r['state'])

      "repro 1 (#{r['state']})" if r['repro'] == 1 && r['state'] == 'fixed'
    end

    def fallback(reason)
      { class: 'redesign', reason: "triage fallback: #{reason}", changed_files: [], fallback: reason }
    end

    def model_data(old, new, range_diff)
      return fallback('claude paused') if @paused.call

      @result, = @session.run(prompt(old, new, range_diff), model: MODEL, effort: nil, log: @log, tools: '')
      return fallback('session error') if @result.nil? || @result.is_error
      return fallback('limit hit') if @result.limit_hit?

      parsed = parse(@result.text.to_s)
      return fallback('unparseable output') unless parsed
      return fallback("unknown class #{parsed['class'].inspect}") unless MODEL_CLASSES.include?(parsed['class'])

      files = Array(parsed['changed_files']).grep(String)
      { class: parsed['class'], reason: parsed['reason'].to_s, changed_files: files, model: MODEL }
    rescue SystemCallError => e
      fallback("session failed: #{e.message}")
    end

    def parse(text)
      from = text.index('{')
      to = text.rindex('}')
      return nil unless from && to && to > from

      h = JSON.parse(text[from..to])
      h if h.is_a?(Hash)
    rescue JSON::ParserError
      nil
    end

    def prompt(old, new, range_diff)
      rd = range_diff.byteslice(0, MAX_RANGE_DIFF).scrub
      rd = "#{rd.chomp}\n#{TRUNCATED}\n" if range_diff.bytesize > MAX_RANGE_DIFF
      <<~TEXT
        #{INSTRUCTIONS}
        Old series (v#{prev_version}) commits:
        #{git('log', '--format=%s', "#{old[:base]}..#{old[:head]}")}
        New series (v#{@version}) commits:
        #{git('log', '--format=%s', "#{new[:base]}..#{new[:head]}")}
        Old series diff stat:
        #{git('diff', '--stat', old[:base], old[:head])}
        New series diff stat:
        #{git('diff', '--stat', new[:base], new[:head])}
        range-diff:
        #{rd}
      TEXT
    end
  end
end
