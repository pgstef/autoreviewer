module ReviewRun
  Context = Struct.new(:project, :topic, :version, :outdir, :prev_dir, :index, :total, :replay, :note, :agent,
                       keyword_init: true)

  module Prompt
    FRONTMATTER = /\A---[ \t]*\n.*?^---[ \t]*\n/m
    REPLAY_NOTE = 'Replay of a past review: if discussion.txt already exists in the output directory, ' \
                  'it is the discussion as of the original review; use it as it is and do not fetch or regenerate it.'

    DISCOVERY_NOTE = 'Discovery pass: run only the overview, design review and code review phases of the instructions below, ' \
                     'then stop. Do not validate findings, do not cross-reference the discussion, and do not write a summary ' \
                     'or findings.json. Do not read or write anything in the version directory outside the ' \
                     'output directory above; another reviewer works there independently.'

    DISCOVERY_NOTE_V2 = 'Discovery pass: other reviewers share the output directory with you. Before anything else read ' \
                        '`rerun.json` and every existing `findings/F*.md` in it. Run only the setup, scope and code review steps ' \
                        'of the instructions below, then stop. File only new findings: new `findings/F<n>.md` files and ' \
                        'their `tests/F<n>.sh` or `tests/F<n>/`. Never modify or delete existing files. Do not write the ' \
                        'overview, design review, checks, assessment or summary.'

    def self.primary_note_v2(agents)
      return nil if agents.empty?

      names = agents.map { |a| "`#{a}`" }.join(' and ')
      "#{names} already ran a discovery pass and filed findings in `findings/`. Their findings arrive verified; " \
        'look for issues they did not file. You may withdraw one of their findings only with a test or trace you ' \
        'executed. Fill `list` and `post` for all findings, theirs included.'
    end

    def self.primary_note(dirs)
      files = dirs.map { |d| "`#{d}/01-design-review.md` and `#{d}/02-code-review.md`" }.join('; ')
      under = dirs.map { |d| "`#{d}/`" }.join(' or ')
      names = dirs.map { |d| "`#{File.basename(d)}`" }.join(', ')
      "Other reviewers each ran an independent discovery pass and wrote #{files}. " \
        "Do not read anything under #{under} until your own code review is written. Then, before validation: add each " \
        'code finding from those passes that is not already in your code review as a candidate, and validate all ' \
        "candidates the same way. In each finding's `**Found by:**` line name the agent of each pass that reported it " \
        "(#{names}), and yours as well when your own code review has it too. Weigh their design concerns in your " \
        "summary. Do not modify files under #{under}."
    end

    def self.render(manifest:, phase:, ctx:)
      parts = []
      parts << body(File.join(manifest.dir, 'shared.md')) if phase.shared
      parts << body(manifest.prompt_path(phase))
      text = parts.join("\n")
      text = text.gsub('$ARGUMENTS') { ctx.topic }.gsub('$OUTDIR') { ctx.outdir }.gsub('$PROJECT') { ctx.project }
      "#{header(phase, ctx)}\n#{text}"
    end

    def self.render_command(path:, args:, agent: nil)
      text = body(path).gsub('$ARGUMENTS') { args }
      agent ? text.gsub('$AGENT') { agent } : text
    end

    def self.body(path)
      File.read(path).sub(FRONTMATTER, '')
    end

    def self.header(phase, ctx)
      h = <<~H
        # Automated review phase

        Project: #{ctx.project}
        Topic: #{ctx.topic}
        Version: #{ctx.version}
        Phase: #{phase.name} (#{ctx.index} of #{ctx.total})
        Output directory: #{ctx.outdir}
        Review worktree: #{ctx.project}/review/#{ctx.topic}
        Previous reviewed version: #{ctx.prev_dir || 'none'}

        #{ctx.total == 1 ? 'Run' : 'Run only this phase,'} without stopping for user input.
        Do not start background agents or background tasks; wait for every subagent to finish before you end.
        All paths are relative to the workspace root (the current directory).
      H
      h = h.sub(/^Phase: /) { "Agent: #{ctx.agent}\nPhase: " } if ctx.agent
      h = "#{h}#{REPLAY_NOTE}\n" if ctx.replay
      h = "#{h}\n#{ctx.note}\n" if ctx.note
      h
    end
  end
end
