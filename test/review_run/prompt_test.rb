require 'minitest/autorun'
require 'tmpdir'

require_relative '../../lib/review_run/manifest'
require_relative '../../lib/review_run/prompt'

class PromptTest < Minitest::Test
  def with_setup(shared_body: "shared $PROJECT\n", phase_body: "body $ARGUMENTS $OUTDIR $PROJECT\n", shared: false)
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, 'shared.md'), shared_body)
      File.write(File.join(dir, '01-a.md'), phase_body)
      File.write(File.join(dir, 'phases.yaml'), <<~Y)
        routes:
          full:
            - name: design
              prompt: 01-a.md
              shared: #{shared}
      Y
      m = ReviewRun::Manifest.load(File.join(dir, 'phases.yaml'))
      yield m, m.route('full').first
    end
  end

  def ctx(**over)
    ReviewRun::Context.new(**{ project: 'postgres', topic: 't1', version: 'v3',
                               outdir: 'postgres/findings/t1/v3', prev_dir: nil,
                               index: 2, total: 7 }.merge(over))
  end

  def test_header_fields
    with_setup do |m, ph|
      out = ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx)
      assert out.start_with?("# Automated review phase\n\nProject: postgres\n")
      assert_includes out, "Phase: design (2 of 7)\n"
      assert_includes out, "Output directory: postgres/findings/t1/v3\n"
      assert_includes out, "Review worktree: postgres/review/t1\n"
      assert_includes out, "Previous reviewed version: none\n"
      assert_includes out, "All paths are relative to the workspace root (the current directory).\n"
    end
  end

  def test_run_line_depends_on_phase_count
    with_setup do |m, ph|
      out = ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx)
      assert_includes out, "\nRun only this phase, without stopping for user input.\n"
      single = ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx(index: 1, total: 1))
      assert_includes single, "\nRun without stopping for user input.\n"
      refute_includes single, 'only this phase'
    end
  end

  def test_header_replay_note
    with_setup do |m, ph|
      out = ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx(replay: true))
      assert_includes out, "(the current directory).\n#{ReviewRun::Prompt::REPLAY_NOTE}\n\nbody t1"
    end
  end

  def test_header_no_replay_note_by_default
    with_setup do |m, ph|
      refute_includes ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx), 'Replay of a past review'
    end
  end

  def test_note_nil_leaves_header_unchanged
    with_setup do |m, ph|
      a = ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx)
      b = ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx(note: nil))
      assert_equal a, b
      assert_includes a, "(the current directory).\n\nbody t1"
    end
  end

  def test_note_after_header_lines
    with_setup do |m, ph|
      out = ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx(note: ReviewRun::Prompt::DISCOVERY_NOTE))
      assert_includes out, "(the current directory).\n\n#{ReviewRun::Prompt::DISCOVERY_NOTE}\n\nbody t1"
      assert_equal 1, out.scan(ReviewRun::Prompt::DISCOVERY_NOTE).size
    end
  end

  def test_note_after_replay_note
    with_setup do |m, ph|
      out = ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx(replay: true, note: 'N'))
      assert_includes out, "#{ReviewRun::Prompt::REPLAY_NOTE}\n\nN\n\nbody t1"
    end
  end

  def test_outdir_subdirectory
    with_setup do |m, ph|
      out = ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx(outdir: 'p/findings/t1/v2/codex'))
      assert_includes out, "Output directory: p/findings/t1/v2/codex\n"
      assert_includes out, "body t1 p/findings/t1/v2/codex postgres\n"
    end
  end

  def test_primary_note
    note = ReviewRun::Prompt.primary_note(['p/findings/t1/v2/codex'])
    assert_includes note, 'independent discovery pass'
    assert_includes note, '`p/findings/t1/v2/codex/01-design-review.md` and `p/findings/t1/v2/codex/02-code-review.md`'
    assert_includes note, 'Do not read anything under `p/findings/t1/v2/codex/` until'
    assert_includes note, 'Do not modify files under `p/findings/t1/v2/codex/`.'
    assert_includes note, '**Found by:**'
    assert_includes note, '`codex`'
  end

  def test_primary_note_found_by_lists_both
    note = ReviewRun::Prompt.primary_note(['p/findings/t1/v2/codex'])
    assert_includes note, 'name the agent of each pass'
    assert_includes note, 'yours as well'
  end

  def test_primary_note_v2_names_agents
    note = ReviewRun::Prompt.primary_note_v2(%w[codex agy])
    assert_includes note, '`codex` and `agy`'
    assert_includes note, '`findings/`'
    assert_includes note, 'withdraw'
    assert_includes note, '`list`'
    assert note.ascii_only?
    assert_nil ReviewRun::Prompt.primary_note_v2([])
  end

  def test_discovery_note_v2
    note = ReviewRun::Prompt::DISCOVERY_NOTE_V2
    assert_includes note, '`rerun.json`'
    assert_includes note, '`findings/F*.md`'
    assert note.ascii_only?
  end

  def test_header_has_agent
    with_setup do |m, ph|
      out = ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx(agent: 'codex'))
      assert_includes out, "Version: v3\nAgent: codex\n"
      refute_includes ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx), 'Agent:'
    end
  end

  def test_primary_note_lists_dirs
    note = ReviewRun::Prompt.primary_note(%w[p/findings/t1/v2/codex p/findings/t1/v2/agy])
    %w[codex agy].each do |a|
      assert_includes note, "`p/findings/t1/v2/#{a}/01-design-review.md` and `p/findings/t1/v2/#{a}/02-code-review.md`"
      assert_includes note, "`#{a}`"
    end
    assert_includes note, 'Do not read anything under `p/findings/t1/v2/codex/` or `p/findings/t1/v2/agy/` until'
    assert_includes note, 'Do not modify files under `p/findings/t1/v2/codex/` or `p/findings/t1/v2/agy/`.'
  end

  def test_prev_dir_shown
    with_setup do |m, ph|
      out = ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx(prev_dir: 'postgres/findings/t1/v2'))
      assert_includes out, "Previous reviewed version: postgres/findings/t1/v2\n"
    end
  end

  def test_substitutes_arguments_outdir_project
    with_setup do |m, ph|
      out = ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx)
      assert_includes out, "body t1 postgres/findings/t1/v3 postgres\n"
    end
  end

  def test_shared_inlined_only_when_flagged
    with_setup(shared: true) do |m, ph|
      out = ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx)
      assert_includes out, "shared postgres\n"
      assert_operator out.index('shared postgres'), :<, out.index('body t1')
    end
    with_setup(shared: false) do |m, ph|
      refute_includes ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx), 'shared postgres'
    end
  end

  def test_frontmatter_stripped
    with_setup(phase_body: "---\ndescription: x\n---\nreal body\n") do |m, ph|
      out = ReviewRun::Prompt.render(manifest: m, phase: ph, ctx: ctx)
      assert_includes out, 'real body'
      refute_includes out, 'description: x'
    end
  end

  def test_render_command_has_no_header
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'c.md')
      File.write(path, "---\nmodel: x\n---\nreview $ARGUMENTS\n")
      out = ReviewRun::Prompt.render_command(path: path, args: 'abc123')
      assert_equal "review abc123\n", out
    end
  end

  def test_render_command_agent
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'c.md')
      File.write(path, "review $ARGUMENTS as $AGENT\n")
      assert_equal "review a..b as agy\n", ReviewRun::Prompt.render_command(path: path, args: 'a..b', agent: 'agy')
      assert_equal "review a..b as $AGENT\n", ReviewRun::Prompt.render_command(path: path, args: 'a..b')
    end
  end
end
