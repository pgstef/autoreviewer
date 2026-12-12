require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'json'
require 'yaml'
require 'open3'

require_relative '../../lib/review_run/findings_build'

class FindingsBuildTest < Minitest::Test
  BIN = File.expand_path('../../bin/findings-build', __dir__)

  def setup
    @root = Dir.mktmpdir('fb')
    @topic_dir = File.join(@root, 'findings', 't1')
    @vdir = File.join(@topic_dir, 'v2')
    FileUtils.mkdir_p(File.join(@vdir, 'findings'))
    build_fixture
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def finding(id, body: "## Post\n\nPost text #{id}.\n", **h)
    header = { 'id' => id, 'kind' => 'code', 'title' => "Title #{id}", 'severity' => 'BUG', 'post' => 'POST',
               'state' => 'open', 'list' => 'new', 'found_by' => ['claude'], 'first_seen' => 2,
               'location' => 'a.c:1', 'origin' => 'new', 'repro' => nil, 'verified' => 'reading',
               'history' => [{ 'v' => 2, 'repro' => nil, 'state' => h[:state] || 'open' }] }
    header.merge!(h.transform_keys(&:to_s))
    File.write(File.join(@vdir, 'findings', "#{id}.md"), "#{YAML.dump(header)}---\n#{body}")
  end

  def build_fixture
    finding('F001', first_seen: 1, verified: 'repro', repro: 'tests/F001.sh',
                    history: [{ 'v' => 1, 'repro' => 1, 'state' => 'open' }, { 'v' => 2, 'repro' => 1, 'state' => 'open' }])
    finding('F002', severity: 'RISKY', post: 'POST-MINOR', found_by: %w[claude codex], body: "Intro paragraph.\n\nMore.\n")
    finding('F003', kind: 'design', severity: 'SUSPICIOUS', found_by: ['codex'])
    finding('F004', severity: 'NITPICK', post: 'FYI', found_by: ['codex'], location: 'b.c:9')
    finding('F005', state: 'withdrawn')
    finding('F006', state: 'dismissed', found_by: ['codex'], dismissed_by: 'tom 2026-11-01')
    finding('F007', state: 'fixed', first_seen: 1, verified: 'repro', repro: 'tests/F007.sh',
                    history: [{ 'v' => 1, 'repro' => 1, 'state' => 'open' }, { 'v' => 2, 'repro' => 0, 'state' => 'fixed' }])
    write_assessment(idea: 'ENDORSED -- wanted')
    File.write(File.join(@vdir, '02-checks.md'),
               "# Checks\n\n## Audits\n\nstuff\n\n## What was checked\n\nChecked: build.\nNot checked: windows.\n\n## Other\n\nx\n")
    write_usage(%w[claude codex])
  end

  def write_assessment(idea:, post: 'whatever')
    File.write(File.join(@vdir, 'assessment.md'), <<~MD)
      **Post:** #{post}
      **Idea verdict:** #{idea}
      **Design verdict:** CHECKED_NO_OBJECTION -- ok
      **Readiness:** needs work: F001

      Patch does a thing. Blocked on F001.
    MD
  end

  def write_usage(agents)
    File.write(File.join(@vdir, 'usage.json'),
               JSON.generate('phases' => agents.map { |a| { 'phase' => 'review', 'agent' => a, 'status' => 'ok' } }))
  end

  def build
    fb = ReviewRun::FindingsBuild.new(vdir: @vdir, topic_dir: @topic_dir)
    warnings = fb.run
    [warnings, JSON.parse(File.read(File.join(@vdir, 'findings.json'), encoding: 'UTF-8')),
     File.read(File.join(@vdir, '05-summary.md'), encoding: 'UTF-8')]
  end

  def test_counts_and_sections
    warnings, data, = build
    assert_empty warnings
    assert_equal 2, data['format']
    assert_equal({ 'BUG' => 1, 'LIKELY_BUG' => 0, 'SUSPICIOUS' => 1, 'RISKY' => 1, 'NITPICK' => 1, 'TYPO' => 0 },
                 data['severity'])
    assert_equal 3, data['post']
    assert_equal 1, data['fyi']
    assert_equal 1, data['withdrawn']
    sections = data['findings'].to_h { |f| [f['id'], f['section']] }
    assert_equal({ 'F001' => 'confirmed', 'F002' => 'trivial', 'F003' => 'trivial', 'F004' => 'trivial',
                   'F005' => 'withdrawn', 'F006' => 'dismissed', 'F007' => 'fixed' }, sections)
    f1 = data['findings'].first
    assert_equal %w[id title kind severity post state list verified repro found_by history section].sort, f1.keys.sort
  end

  def test_postable_order
    _, _, md = build
    assert_equal %w[Title\ F001 Title\ F002 Title\ F003], md.scan(/^### \d\. F\d+: (Title F\d+)/).flatten
    assert_includes md, '### 1. F001: Title F001 (new, reproduced, since v1) (Found by: claude)'
    assert_includes md, '### 2. F002: Title F002 (new, from the hunk) (Found by: claude, codex)'
    assert_includes md, '### 3. F003: Title F003 (new, design question) (Found by: codex)'
    assert_includes md, 'Post text F001.'
    assert_includes md, 'Intro paragraph.'
    refute_includes md, 'More.'
  end

  def test_design_first_when_idea_unsettled
    write_assessment(idea: 'UNSETTLED -- unclear')
    _, _, md = build
    assert_equal %w[Title\ F003 Title\ F001 Title\ F002], md.scan(/^### \d\. F\d+: (Title F\d+)/).flatten
  end

  def test_post_line_generated
    _, _, md = build
    assert_match(/\A# Review Summary: t1 v2\n\n\*\*Important:\*\* 3 findings\n\*\*Idea verdict:\*\* ENDORSED -- wanted\n/, md)
    assert_includes md, "**Readiness:** needs work: F001\n"
    assert_includes md, "## Assessment\n\nPatch does a thing."
  end

  def test_agent_post_line_kept_for_moot_and_optional
    write_assessment(idea: 'ENDORSED', post: 'moot (committed)')
    _, _, md = build
    assert_includes md, '**Important:** moot (committed)'
    write_assessment(idea: 'ENDORSED', post: 'optional +1 (clean)')
    File.delete(*Dir.glob(File.join(@vdir, 'findings', 'F00[1-3].md')))
    _, _, md = build
    assert_includes md, '**Important:** optional +1 (clean)'
  end

  def test_short_form_when_nothing_to_post
    File.delete(*Dir.glob(File.join(@vdir, 'findings', 'F00[1-3].md')))
    _, _, md = build
    assert_includes md, '**Important:** none'
    assert_includes md, "## What was checked\n\nChecked: build."
    assert_includes md, '## Other findings'
    assert_includes md, 'Title F004'
    %w[Findings Important Assessment Dismissed Withdrawn History Statistics].each { |s| refute_includes md, "## #{s}" }
    refute_includes md, 'stuff'
  end

  def test_full_form_sections
    _, _, md = build
    ['## Findings', '## Important findings', '## What was checked', '## Other findings', '## Dismissed', '## Withdrawn Findings',
     '## Test Cases Written', '## History', '## Statistics'].each { |s| assert_includes md, s }
    assert_includes md, 'tests/F001.sh'
    assert_includes md, 'tom 2026-11-01'
    assert_includes md, '- F004: NITPICK Title F004 (b.c:9)'
    assert_includes md, '- F006: Title F006 (tom 2026-11-01)'
    assert_includes md, '- F005: Title F005'
    assert_match(/\A[\x00-\x7F]*\z/, md)
  end

  def test_history_table
    _, _, md = build
    assert_includes md, '| Finding | v1 | v2 |'
    assert_match(/\| F001 .*\| open\/1 \| open\/1 \|/, md)
    assert_match(/\| F007 .*\| open\/1 \| fixed\/0 \|/, md)
    assert_match(/\| F002 .*\| - \| open\/- \|/, md)
  end

  def test_findings_table
    _, _, md = build
    assert_match(/\A# Review Summary.*\n## Findings\n.*## Assessment/m, md)
    assert_includes md, '| 1 | F001 | BUG | [Title F001](#f001) | reproduced | v1 |'
    assert_includes md, '| 3 | F003 | SUSPICIOUS | [Title F003](#f003) | design question | v2 |'
    assert_includes md, '| - | F004 | NITPICK | [Title F004](findings/F004.md) | from the hunk | v2 |'
    refute_match(/\| F00[5-7] \|.*\]\(/, md)
  end

  def test_findings_table_escapes_title
    finding('F002', title: 'a|b [x]', post: 'POST-MINOR', state: 'regressed')
    _, _, md = build
    assert_includes md, '| 2 | F002 | BUG | [a\\|b \\[x\\]](#f002) | from the hunk | regressed, v2 |'
  end

  def test_history_needs_two_versions
    only('F002')
    _, _, md = build
    refute_includes md, '## History'
  end

  def test_credits_unique_only_multi_agent
    _, data, = build
    assert_equal({ 'claude' => { 'reported' => 2, 'unique' => 1, 'post' => 2, 'withdrawn' => 1 },
                   'codex' => { 'reported' => 3, 'unique' => 2, 'post' => 2, 'withdrawn' => 0 } }, data['credits'])
    write_usage(%w[claude])
    File.delete(*Dir.glob(File.join(@vdir, 'findings', 'F00[2-4].md')), File.join(@vdir, 'findings', 'F006.md'))
    _, data, = build
    assert_equal({ 'claude' => { 'reported' => 1, 'unique' => 0, 'post' => 1, 'withdrawn' => 1 } }, data['credits'])
  end

  def test_malformed_file_skipped
    File.write(File.join(@vdir, 'findings', 'F008.md'), "no front matter\n")
    warnings, data, = build
    assert_equal 1, warnings.size
    assert_match(/F008\.md/, warnings.first)
    assert_equal 7, data['findings'].size
    assert_equal 3, data['post']
  end

  def test_bad_id_or_first_seen_skipped
    File.write(File.join(@vdir, 'findings', 'F008.md'), "---\nid: 7\ntitle: t\n---\nx\n")
    File.write(File.join(@vdir, 'findings', 'F009.md'), "---\nid: F009\ntitle: t\nfirst_seen: v3\n---\nx\n")
    FileUtils.mkdir_p(File.join(@topic_dir, 'v1', 'findings'))
    File.write(File.join(@topic_dir, 'v1', 'findings', 'F008.md'), "---\nid: 7\ntitle: t\n---\nx\n")
    warnings, data, md = build
    assert_equal 2, warnings.size
    assert_match(/F008\.md: skipped: .*id/, warnings[0])
    assert_match(/F009\.md: skipped: .*first_seen/, warnings[1])
    assert_equal 7, data['findings'].size
    assert_includes md, '## History'
  end

  def test_missing_assessment
    File.delete(File.join(@vdir, 'assessment.md'))
    warnings, _, md = build
    assert_equal 1, warnings.size
    assert_includes md, '**Important:** 3 findings'
    assert_includes md, '**Idea verdict:** unknown'
    assert_includes md, '**Readiness:** unknown'
  end

  def test_cli_uses_current_version
    proj = Dir.mktmpdir('fbproj')
    write_assessment(idea: "ENDORSED -- caf\u00e9")
    finding('F009', dismissed_by: "J\u00f3zsef 2026-11-01", state: 'dismissed')
    FileUtils.mkdir_p(File.join(proj, 'review', 't1'))
    File.write(File.join(proj, 'project.yaml'), "name: p\n")
    File.write(File.join(proj, 'review', 't1', 'metadata.json'), '{"version": 2}')
    FileUtils.cp_r(File.join(@root, 'findings'), proj)
    FileUtils.rm_rf(File.join(proj, 'findings', 't1', 'v2', 'findings.json'))
    File.write(File.join(proj, 'findings', 't1', 'v2', 'findings', 'F008.md'), 'broken')
    out, err, st = Open3.capture3({ 'LANG' => 'C', 'LC_ALL' => 'C' }, BIN, '--project', File.join(proj, 'project.yaml'), 't1')
    assert st.success?, err
    assert_match(/F008\.md/, err)
    assert File.exist?(File.join(proj, 'findings', 't1', 'v2', 'findings.json'))
    assert File.exist?(File.join(proj, 'findings', 't1', 'v2', '05-summary.md'))
    _, _, st = Open3.capture3(BIN, '--project', File.join(proj, 'project.yaml'), 'nope')
    refute st.success?
    _, _, st = Open3.capture3(BIN)
    refute st.success?
    assert_match(/wrote/, out)
  ensure
    FileUtils.rm_rf(proj)
  end

  def only(*ids)
    keep = ids.map { |i| File.join(@vdir, 'findings', "#{i}.md") }
    (Dir.glob(File.join(@vdir, 'findings', '*.md')) - keep).each { |f| File.delete(f) }
  end

  def titles(md) = md.scan(/^### \d+\. F\d+: (Title F\d+)/).flatten

  def test_design_first_on_poc_or_wip_and_anchored_verdict
    write_assessment(idea: 'ENDORSED -- but PoC only')
    assert_equal ['Title F003'], titles(build[2]).first(1)
    write_assessment(idea: 'REJECTED -- was ENDORSED by others')
    assert_equal ['Title F003'], titles(build[2]).first(1)
    write_assessment(idea: 'PLAUSIBLE -- fine')
    assert_equal ['Title F001'], titles(build[2]).first(1)
  end

  def test_history_includes_findings_of_older_versions
    old = File.join(@topic_dir, 'v1', 'findings')
    FileUtils.mkdir_p(old)
    h = { 'id' => 'F020', 'title' => 'Gone', 'state' => 'closed', 'history' => [{ 'v' => 1, 'state' => 'open', 'repro' => 1 }] }
    File.write(File.join(old, 'F020.md'), "#{YAML.dump(h)}---\nx\n")
    _, data, md = build
    assert_match(/\| F020 \| open\/1 \| - \|/, md)
    assert_equal 7, data['findings'].size
    assert_equal 3, data['post']
  end

  def test_history_ignores_later_versions
    later = File.join(@topic_dir, 'v3', 'findings')
    FileUtils.mkdir_p(later)
    h = { 'id' => 'F030', 'title' => 'Later', 'state' => 'open', 'history' => [{ 'v' => 3, 'state' => 'open', 'repro' => 1 }] }
    File.write(File.join(later, 'F030.md'), "#{YAML.dump(h)}---\nx\n")
    _, _, md = build
    refute_includes md, 'F030'
    assert_includes md, '| Finding | v1 | v2 |'
  end

  def test_non_ascii_with_ascii_default_external
    write_assessment(idea: "ENDORSED -- caf\u00e9")
    finding('F009', state: 'dismissed', dismissed_by: "J\u00f3zsef 2026-11-01")
    old = Encoding.default_external
    verbose = $VERBOSE
    $VERBOSE = nil
    Encoding.default_external = Encoding::US_ASCII
    begin
      warnings, _, md = build
      assert_empty warnings
    ensure
      Encoding.default_external = old
      $VERBOSE = verbose
    end
    assert_includes md, "caf\u00e9"
    assert_includes md, "J\u00f3zsef"
  end

  def test_missing_header_fields_warn_and_default
    File.write(File.join(@vdir, 'findings', 'F010.md'),
               "---\nid: F010\ntitle: Bare\npost: POST\n---\nPost me.\n")
    File.write(File.join(@vdir, 'findings', 'F011.md'), "---\nid: F011\ntitle: NoPost\n---\nx\n")
    warnings, data, md = build
    assert_includes warnings, 'F010: missing state, using open'
    assert_includes warnings, 'F010: missing first_seen, using 2'
    assert_includes warnings, 'F011: missing post, using FYI'
    assert_includes md, '### 3. F010: Bare (new, from the hunk)'
    assert_includes md, 'Post me.'
    f = data['findings'].find { |x| x['id'] == 'F011' }
    assert_equal %w[open FYI code], f.values_at('state', 'post', 'kind')
  end

  def test_carried_reading_before_new_repro_and_posted_not_carried
    only
    finding('F010', first_seen: 2, verified: 'repro', repro: 'tests/F010.sh')
    finding('F011', first_seen: 1, verified: 'reading')
    finding('F012', first_seen: 1, verified: 'reading', list: 'posted')
    _, _, md = build
    assert_equal ['Title F011', 'Title F010', 'Title F012'], titles(md)
    assert_includes md, '### 1. F011: Title F011 (new, from the hunk, since v1)'
    assert_includes md, '### 3. F012: Title F012 (new, from the hunk) '
  end

  def test_numeric_id_order_singular_and_blank_post
    only
    finding('F999', body: "## Post\n\n\n## Other\nz\n")
    finding('F1000', body: "# Heading\n\nFallback para.\n")
    _, _, md = build
    assert_equal ['Title F999', 'Title F1000'], titles(md)
    assert_includes md, '**Important:** 2 findings'
    assert_includes md, 'Fallback para.'
    refute_includes md, '# Heading'
    only('F999')
    assert_includes build[2], "**Important:** 1 finding\n"
  end

  def test_warnings_for_assessment_and_optional
    File.write(File.join(@vdir, 'assessment.md'), "**Post:** optional +1 (clean)\n**Readiness:** r\n\ntext\n")
    warnings, _, md = build
    assert(warnings.any? { |w| w.include?('fewer than 3') })
    assert(warnings.any? { |w| w.include?('optional +1') })
    assert_includes md, '**Important:** optional +1 (clean)'
  end

  def test_participants_skip_triage_row
    File.write(File.join(@vdir, 'usage.json'), JSON.generate('phases' => [
                                                               { 'phase' => 'triage', 'agent' => 'claude', 'status' => 'ok' },
                                                               { 'phase' => 'review', 'agent' => 'codex', 'status' => 'ok' }
                                                             ]))
    only('F003')
    _, data, = build
    assert_equal ['codex'], data['credits'].keys
  end

  def test_participants_default_to_claude
    File.write(File.join(@vdir, 'usage.json'), JSON.generate('phases' => [{ 'phase' => 'r', 'status' => 'ok' }]))
    only('F001')
    _, data, = build
    assert_equal ['claude'], data['credits'].keys
  end
end
