require 'json'
require_relative 'finding'
require_relative 'credits'

module ReviewRun
  class FindingsBuild
    HEADER_KEYS = ['Post', 'Idea verdict', 'Design verdict', 'Readiness'].freeze
    HEADER_RE = /\A\*\*(#{HEADER_KEYS.join('|')}):\*\*\s*(.*)\z/
    JSON_KEYS = %w[id title kind severity post state list verified repro found_by history].freeze
    LIVE = %w[open regressed].freeze
    DEFAULTS = { 'state' => 'open', 'kind' => 'code', 'post' => 'FYI' }.freeze
    NOT_CREDITED = %w[fixed dismissed closed].freeze
    TERMINAL_SECTIONS = { 'withdrawn' => 'withdrawn', 'fixed' => 'fixed', 'dismissed' => 'dismissed',
                          'closed' => 'closed' }.freeze

    def initialize(vdir:, topic_dir:)
      @vdir = vdir
      @topic = File.basename(topic_dir)
      @version = File.basename(vdir)[/\Av(\d+)\z/, 1].to_i
      @warnings = []
    end

    def run
      @warnings = []
      @findings = load_findings
      @history_findings = history_findings
      @header, @assessment = read_assessment
      write_text('findings.json', "#{JSON.pretty_generate(findings_json)}\n")
      write_text('05-summary.md', summary)
      @warnings
    end

    private

    Entry = Struct.new(:header, :body, :section) do
      def [](key) = header[key]
      def live? = LIVE.include?(header['state'])
      def postable? = live? && %w[POST POST-MINOR].include?(header['post'])
      def found_by = Array(header['found_by'])
    end

    def load_findings
      finding_paths(@vdir).filter_map do |path|
        f = Finding.parse(path)
        apply_defaults(f.header)
        Entry.new(f.header, f.body, section_of(f.header))
      rescue StandardError => e
        @warnings << "#{path}: skipped: #{e.message}"
        nil
      end
    end

    def finding_paths(dir)
      Dir.glob(File.join(dir, 'findings', 'F*.md')).sort_by { |p| [File.basename(p)[/\d+/].to_i, p] }
    end

    def apply_defaults(h)
      DEFAULTS.each do |k, v|
        next unless h[k].nil?

        @warnings << "#{h['id']}: missing #{k}, using #{v}"
        h[k] = v
      end
      return unless h['first_seen'].nil?

      @warnings << "#{h['id']}: missing first_seen, using #{@version}"
      h['first_seen'] = @version
    end

    def history_findings
      latest = {}
      Dir.glob(File.join(File.dirname(@vdir), 'v*')).each do |dir|
        v = File.basename(dir)[/\Av(\d+)\z/, 1]&.to_i
        next unless v && v <= @version

        finding_paths(dir).each do |path|
          f = Finding.parse(path)
          latest[f.id] = [v, f.header] if latest[f.id].nil? || latest[f.id][0] <= v
        rescue StandardError
          next
        end
      end
      latest.values.map(&:last).sort_by { |h| [h['id'][/\d+/].to_i, h['id']] }
    end

    def section_of(h)
      TERMINAL_SECTIONS[h['state']] || (h['verified'] == 'reading' ? 'trivial' : 'confirmed')
    end

    def findings_json
      live = @findings.select(&:live?)
      severity = Finding::SEVERITIES.to_h { |s| [s, live.count { |f| f['severity'] == s }] }
      { 'format' => 2, 'severity' => severity,
        'post' => live.count(&:postable?), 'fyi' => live.count { |f| f['post'] == 'FYI' },
        'withdrawn' => @findings.count { |f| f.section == 'withdrawn' },
        'findings' => @findings.map { |f| finding_json(f) },
        'credits' => Credits.credits(credited.map { |f| credit_input(f) }, participants) }
    end

    def finding_json(f)
      h = JSON_KEYS.to_h { |k| [k, f[k]] }
      h['found_by'] = f.found_by
      h['history'] ||= []
      h.merge('section' => f.section)
    end

    def credited
      @findings.reject { |f| NOT_CREDITED.include?(f.section) }
    end

    def credit_input(f)
      { 'found_by' => f.found_by, 'post' => f['post'], 'section' => f.section }
    end

    def participants
      phases = JSON.parse(read_text(File.join(@vdir, 'usage.json')))['phases']
      ok = Array(phases).select { |p| p.is_a?(Hash) && p['status'] == 'ok' && p['phase'] != 'triage' }
      ok.map { |p| Credits::AGENTS.include?(p['agent']) ? p['agent'] : 'claude' }
    rescue SystemCallError, JSON::ParserError
      []
    end

    def read_text(path) = File.read(path, encoding: 'UTF-8').scrub

    def write_text(name, text) = File.write(File.join(@vdir, name), text, encoding: 'UTF-8')

    def read_assessment
      path = File.join(@vdir, 'assessment.md')
      unless File.file?(path)
        @warnings << "#{path}: missing"
        return [{}, '']
      end
      lines = read_text(path).lines.map(&:chomp)
      lines.shift while lines.first&.strip&.empty?
      header = {}
      while header.size < 4 && (m = lines.first&.match(HEADER_RE))
        header[m[1]] = m[2]
        lines.shift
        lines.shift while header.size < 4 && lines.first&.strip&.empty?
      end
      if (HEADER_KEYS - ['Post']).count { |k| header.key?(k) } < 3
        @warnings << "#{path}: fewer than 3 of Idea verdict/Design verdict/Readiness recognised"
      end
      [header, lines.join("\n").strip]
    end

    def points
      @points ||= begin
        @findings.select(&:postable?).sort_by { |f| [rank(f, design_first?), f['id'][/\d+/].to_i, f['id']] }
      end
    end

    def design_first?
      idea = @header.fetch('Idea verdict', '').sub(/\A[\s*_]+/, '')
      !idea.match?(/\A(ENDORSED|PLAUSIBLE)\b/) || idea.match?(/\b(PoC|WIP)\b/i)
    end

    def carried_unposted?(f)
      f['first_seen'].to_i < @version && f['list'] != 'posted'
    end

    def rank(f, design_first)
      return 0 if design_first && f['kind'] == 'design'

      base = if carried_unposted?(f) then 1
             elsif f['kind'] == 'design' then 4
             elsif f['verified'] == 'repro' then 2
             else 3
             end
      design_first ? base + 1 : base
    end

    def post_line
      agent = @header['Post'].to_s
      if agent.match?(/\A(moot\b|optional \+1)/)
        warn_optional_with_points if agent.start_with?('optional')
        return agent
      end

      return 'none' if points.empty?

      "#{points.size} #{points.size == 1 ? 'finding' : 'findings'}"
    end

    def warn_optional_with_points
      return if points.empty? || @warned_optional

      @warned_optional = true
      @warnings << "Post is 'optional +1' but #{points.size} important findings exist"
    end

    def short_form?
      points.empty? || post_line.start_with?('moot')
    end

    def summary
      out = ["# Review Summary: #{@topic} v#{@version}", '']
      out << "**Important:** #{post_line}"
      %w[Idea\ verdict Design\ verdict Readiness].each { |k| out << "**#{k}:** #{@header[k] || 'unknown'}" }
      out << ''
      sections = short_form? ? [checked_section, fyi_section] : full_sections
      "#{(out + sections.compact.flat_map { |s| [*s, ''] }).join("\n").rstrip}\n"
    end

    def full_sections
      [findings_table, assessment_section, points_section, checked_section, fyi_section, dismissed_section, withdrawn_section,
       tests_section, history_section, stats_section]
    end

    def assessment_section
      @assessment.empty? ? nil : ['## Assessment', '', @assessment]
    end

    def points_section
      body = points.each_with_index.flat_map do |f, i|
        ['', "### #{i + 1}. #{point_heading(f)}", '', post_text(f)]
      end
      ['## Important findings', *body]
    end

    def evidence(f)
      if f['kind'] == 'design' then 'design question'
      elsif f['verified'] == 'repro' then 'reproduced'
      else 'from the hunk'
      end
    end

    def point_heading(f)
      parts = [f['origin'] || 'new', evidence(f)]
      parts << "since v#{f['first_seen']}" if carried_unposted?(f)
      by = f.found_by.empty? ? '' : " (Found by: #{f.found_by.join(', ')})"
      "#{f['id']}: #{f['title']} (#{parts.join(', ')})#{by}"
    end

    def findings_table
      others = @findings.select { |f| f.live? && f['post'] == 'FYI' }
      return nil if points.empty? && others.empty?

      rows = points.each_with_index.map { |f, i| table_row((i + 1).to_s, f, "##{f['id'].downcase}") } +
             others.map { |f| table_row('-', f, "findings/#{f['id']}.md") }
      ['## Findings', '', '| # | ID | Severity | Finding | Evidence | Since |', '|---|----|----------|---------|----------|-------|',
       *rows]
    end

    def table_row(num, f, href)
      title = f['title'].to_s.gsub(/([\[\]\\|])/) { "\\#{Regexp.last_match(1)}" }
      since = f['state'] == 'regressed' ? "regressed, v#{f['first_seen']}" : "v#{f['first_seen']}"
      "| #{num} | #{f['id']} | #{f['severity'] || '-'} | [#{title}](#{href}) | #{evidence(f)} | #{since} |"
    end

    def post_text(f)
      text = section(f.body, 'Post')
      return text unless text.nil? || text.empty?

      f.body.lines.reject { |l| l.start_with?('#') }.join.strip.split(/\n\s*\n/).first.to_s.strip
    end

    def section(text, heading)
      lines = []
      inside = false
      text.each_line do |line|
        if line.match?(/\A##\s+#{Regexp.escape(heading)}\s*\z/)
          inside = true
        elsif inside && line.match?(/\A##\s/)
          break
        elsif inside
          lines << line
        end
      end
      inside ? lines.join.strip : nil
    end

    def checked_section
      path = File.join(@vdir, '02-checks.md')
      text = File.file?(path) ? section(read_text(path), 'What was checked') : nil
      ['## What was checked', '', text.nil? || text.empty? ? 'not recorded' : text]
    end

    def fyi_section
      items = @findings.select { |f| f.live? && f['post'] == 'FYI' }
      bullet_section('Other findings', items) { |f| fyi_line(f) }
    end

    def fyi_line(f)
      line = "#{f['id']}: #{[f['severity'], f['title']].compact.join(' ')}"
      f['location'] ? "#{line} (#{f['location']})" : line
    end

    def dismissed_section
      bullet_section('Dismissed', @findings.select { |f| f['state'] == 'dismissed' }) do |f|
        "#{f['id']}: #{f['title']} (#{f['dismissed_by'] || 'by the list'})"
      end
    end

    def withdrawn_section
      bullet_section('Withdrawn Findings', @findings.select { |f| f['state'] == 'withdrawn' }) do |f|
        "#{f['id']}: #{f['title']}"
      end
    end

    def bullet_section(title, items)
      return nil if items.empty?

      ["## #{title}", '', *items.map { |f| "- #{yield f}" }]
    end

    def tests_section
      items = @findings.select { |f| f['repro'] }
      return nil if items.empty?

      ['## Test Cases Written', '', '| File | Finding | Title |', '|------|---------|-------|',
       *items.map { |f| "| `#{f['repro']}` | #{f['id']} | #{f['title']} |" }]
    end

    def history_section
      versions = @history_findings.flat_map { |f| history_of(f).keys }.uniq.sort
      return nil if versions.size < 2

      rows = @history_findings.map do |f|
        h = history_of(f)
        ([f['id']] + versions.map { |v| h[v] ? cell(h[v]) : '-' }).join(' | ')
      end
      ['## History', '', "| Finding | #{versions.map { |v| "v#{v}" }.join(' | ')} |",
       "|---------|#{'----|' * versions.size}", *rows.map { |r| "| #{r} |" }]
    end

    def history_of(f)
      Array(f['history']).each_with_object({}) { |e, h| h[e['v'].to_i] = e if e.is_a?(Hash) && e['v'] }
    end

    def cell(entry)
      "#{entry['state'] || '-'}/#{entry['repro'].nil? ? '-' : entry['repro']}"
    end

    def stats_section
      live = @findings.select(&:live?)
      count = ->(state) { @findings.count { |f| f['state'] == state } }
      ['## Statistics', '',
       "- Total findings: #{@findings.size}",
       "- Open: #{live.size}",
       "- Important: #{live.count { |f| f['post'] == 'POST' }}",
       "- Important, minor: #{live.count { |f| f['post'] == 'POST-MINOR' }}",
       "- Other: #{live.count { |f| f['post'] == 'FYI' }}",
       "- Important, carried from earlier versions: #{points.count { |f| carried_unposted?(f) }}",
       "- With reproducer: #{@findings.count { |f| f['repro'] }}",
       "- Fixed: #{count.('fixed')}",
       "- Dismissed: #{count.('dismissed')}",
       "- Withdrawn: #{count.('withdrawn')}"]
    end
  end
end
