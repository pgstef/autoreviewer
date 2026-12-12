require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'json'
require 'time'
require 'open3'

load File.expand_path('../bin/findings-metadata', __dir__)

class FindingsMetadataTest < Minitest::Test
  NOW = Time.utc(2026, 7, 3, 12, 0, 0)

  def with_workspace
    Dir.mktmpdir do |dir|
      yield FindingsMetadata.new(base_dir: dir, now: NOW, http: ->(_) { nil }, pause: -> {}), dir
    end
  end

  def write_project(dir, name, yaml)
    pdir = File.join(dir, name)
    FileUtils.mkdir_p(pdir)
    File.write(File.join(pdir, 'project.yaml'), yaml)
    pdir
  end

  def write_json(path, data)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.pretty_generate(data))
  end

  def test_write_topic_from_normalized_metadata
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      write_json(File.join(pdir, 'review', 't1', 'metadata.json'),
                 'version' => 3, 'source_url' => 'https://example.org/thread')
      FileUtils.mkdir_p(File.join(pdir, 'findings', 't1', 'v3'))

      out = fm.write_topic(File.join(pdir, 'project.yaml'), 't1')
      data = JSON.parse(File.read(out))
      assert_equal 'postgres', data['project']
      assert_equal 3, data['version']
      assert_equal 'https://example.org/thread', data['source_url']
      assert_equal NOW.iso8601, data['reviewed_at']
    end
  end

  def test_write_topic_survives_bad_people_sources
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      write_json(File.join(pdir, 'review', 't7', 'metadata.json'), 'version' => 1, 'title' => 'Hello')
      File.write(File.join(pdir, 'review', 't7', 'messages.json'), '[]')
      vdir = File.join(pdir, 'findings', 't7', 'v1')
      write_json(File.join(vdir, 'metadata.json'), 'reviewed_at' => 'garbage')
      data = nil
      _, err = capture_io { data = JSON.parse(File.read(fm.write_topic(File.join(pdir, 'project.yaml'), 't7'))) }
      assert_equal 'Hello', data['title']
      assert_kind_of String, err
    end
  end

  def test_writes_head_and_base_commit
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      write_json(File.join(pdir, 'review', 't1', 'metadata.json'),
                 'version' => 1, 'head_commit' => 'aaa', 'base_commit' => 'bbb')
      FileUtils.mkdir_p(File.join(pdir, 'findings', 't1', 'v1'))

      data = JSON.parse(File.read(fm.write_topic(File.join(pdir, 'project.yaml'), 't1')))
      assert_equal 'aaa', data['head_commit']
      assert_equal 'bbb', data['base_commit']
    end
  end

  def test_keeps_commits_when_source_lacks_them
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      write_json(File.join(pdir, 'review', 't1', 'metadata.json'), 'version' => 1)
      vdir = File.join(pdir, 'findings', 't1', 'v1')
      write_json(File.join(vdir, 'metadata.json'), 'head_commit' => 'aaa', 'base_commit' => 'bbb')

      data = JSON.parse(File.read(fm.write_topic(File.join(pdir, 'project.yaml'), 't1')))
      assert_equal 'aaa', data['head_commit']
      assert_equal 'bbb', data['base_commit']
    end
  end

  def test_no_credits_for_findings_format
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      write_json(File.join(pdir, 'review', 't1', 'metadata.json'), 'version' => 1)
      vdir = File.join(pdir, 'findings', 't1', 'v1')
      FileUtils.mkdir_p(File.join(vdir, 'findings'))
      File.write(File.join(vdir, '03-review-validated.md'),
                 "## Confirmed\n\n### Finding 1: x\n**Severity:** BUG\n")
      write_json(File.join(vdir, 'findings.json'), 'keep' => 1)

      fm.write_topic(File.join(pdir, 'project.yaml'), 't1')
      assert_equal({ 'keep' => 1 }, JSON.parse(File.read(File.join(vdir, 'findings.json'))))
      assert_equal 0, fm.backfill_credits
      assert_equal 0, fm.backfill_counts
    end
  end

  def test_hackorum_fallback_fills_urls
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      write_json(File.join(pdir, 'review', 't2', 'metadata.json'), 'version' => 1)
      write_json(File.join(pdir, 'review', 't2', '.hackorum', 'metadata.json'),
                 'hackorum_url' => 'https://hackorum.dev/topics/2',
                 'upstream_url' => 'https://example.org/up')
      FileUtils.mkdir_p(File.join(pdir, 'findings', 't2', 'v1'))

      data = JSON.parse(File.read(fm.write_topic(File.join(pdir, 'project.yaml'), 't2')))
      assert_equal 'https://example.org/up', data['source_url']
      assert_equal 'https://hackorum.dev/topics/2', data['hackorum_url']
    end
  end

  def test_hackorum_url_from_normalized_metadata
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      write_json(File.join(pdir, 'review', 't5', 'metadata.json'),
                 'version' => 1, 'hackorum_url' => 'https://hackorum.dev/topics/5')
      FileUtils.mkdir_p(File.join(pdir, 'findings', 't5', 'v1'))

      data = JSON.parse(File.read(fm.write_topic(File.join(pdir, 'project.yaml'), 't5')))
      assert_equal 'https://hackorum.dev/topics/5', data['hackorum_url']
    end
  end

  def test_title_from_discussion_pr_line_beats_generic_overview
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'pg_tde', "name: pg_tde\nsource: percona/pg_tde\n")
      write_json(File.join(pdir, 'review', 'pr7', 'metadata.json'), 'version' => 2)
      vdir = File.join(pdir, 'findings', 'pr7', 'v2')
      FileUtils.mkdir_p(vdir)
      File.write(File.join(vdir, '00-overview.md'), "# PR Overview: pr7 v2\n\nbody\n")
      File.write(File.join(vdir, 'discussion.txt'), "PR #7: Fix WAL encryption\n\n...")

      data = JSON.parse(File.read(fm.write_topic(File.join(pdir, 'project.yaml'), 'pr7')))
      assert_equal 'Fix WAL encryption', data['title']
    end
  end

  def test_pr_url_derived_from_source
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'pg_tde', "name: pg_tde\nsource: percona/pg_tde\n")
      write_json(File.join(pdir, 'review', 'pr751', 'metadata.json'), 'version' => 1)
      FileUtils.mkdir_p(File.join(pdir, 'findings', 'pr751', 'v1'))

      data = JSON.parse(File.read(fm.write_topic(File.join(pdir, 'project.yaml'), 'pr751')))
      assert_equal 'https://github.com/percona/pg_tde/pull/751', data['source_url']
    end
  end

  def test_title_from_normalized_metadata_beats_heuristics
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      write_json(File.join(pdir, 'review', 't4', 'metadata.json'),
                 'version' => 2, 'title' => 'Add frobnication to WAL')
      vdir = File.join(pdir, 'findings', 't4', 'v2')
      FileUtils.mkdir_p(vdir)
      File.write(File.join(vdir, '00-overview.md'), "# Some other heading\n")

      data = JSON.parse(File.read(fm.write_topic(File.join(pdir, 'project.yaml'), 't4')))
      assert_equal 'Add frobnication to WAL', data['title']
    end
  end

  def test_backfill_titles_fetches_missing_and_caches
    pages = { 'https://hackorum.dev/topics/9' =>
                "<html><head><title>Fix the planner - Hackorum</title></head></html>" }
    calls = []
    http = lambda { |url| calls << url; pages[url] }
    Dir.mktmpdir do |dir|
      fm = FindingsMetadata.new(base_dir: dir, now: NOW, http: http)
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      %w[v1 v2].each do |v|
        write_json(File.join(pdir, 'findings', 't9', v, 'metadata.json'),
                   'project' => 'postgres', 'topic' => 't9', 'version' => v.delete('v').to_i,
                   'hackorum_url' => 'https://hackorum.dev/topics/9',
                   'reviewed_at' => '2026-01-01T00:00:00Z')
      end
      done = File.join(pdir, 'findings', 't8', 'v1', 'metadata.json')
      write_json(done, 'title' => 'Already there', 'source_url' => 'https://example.org/x')

      assert_equal 2, fm.backfill_titles
      %w[v1 v2].each do |v|
        data = JSON.parse(File.read(File.join(pdir, 'findings', 't9', v, 'metadata.json')))
        assert_equal 'Fix the planner', data['title']
        assert_equal '2026-01-01T00:00:00Z', data['reviewed_at']
      end
      assert_equal 1, calls.length
      assert_equal 'Already there', JSON.parse(File.read(done))['title']
    end
  end

  def test_clean_title_strips_postgresql_prefix_and_wrapping
    with_workspace do |fm, _dir|
      raw = "<title>PostgreSQL: [PATCH v1] Add ssl_alt_cert_file\n for dual RSA+ECDSA</title>"
      assert_equal '[PATCH v1] Add ssl_alt_cert_file for dual RSA+ECDSA',
                   fm.send(:title_from_html, raw)
    end
  end

  def test_clean_title_unescapes_double_encoded_entities
    with_workspace do |fm, _dir|
      raw = '<title>REPACK blocks on sessions&amp;#39; temp tables - Hackorum</title>'
      assert_equal "REPACK blocks on sessions' temp tables",
                   fm.send(:title_from_html, raw)
    end
  end

  def test_title_from_non_generic_overview_heading
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      write_json(File.join(pdir, 'review', 't3', 'metadata.json'), 'version' => 1)
      vdir = File.join(pdir, 'findings', 't3', 'v1')
      FileUtils.mkdir_p(vdir)
      File.write(File.join(vdir, '00-overview.md'), "# Fix qual pushdown\n\nbody\n")

      data = JSON.parse(File.read(fm.write_topic(File.join(pdir, 'project.yaml'), 't3')))
      assert_equal 'Fix qual pushdown', data['title']
    end
  end

  def test_reviewed_at_preserved_on_rerun
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      write_json(File.join(pdir, 'review', 't1', 'metadata.json'), 'version' => 1)
      vdir = File.join(pdir, 'findings', 't1', 'v1')
      FileUtils.mkdir_p(vdir)
      write_json(File.join(vdir, 'metadata.json'),
                 'project' => 'postgres', 'topic' => 't1', 'version' => 1,
                 'reviewed_at' => '2026-01-01T00:00:00Z')

      data = JSON.parse(File.read(fm.write_topic(File.join(pdir, 'project.yaml'), 't1')))
      assert_equal '2026-01-01T00:00:00Z', data['reviewed_at']
    end
  end

  def people_topic(dir, from)
    pdir = write_project(dir, 'postgres', "name: postgres\n")
    write_json(File.join(pdir, 'review', 't5', 'metadata.json'), 'version' => 2)
    msg = ->(id, n, e) { { 'id' => id, 'created_at' => '2026-07-01T10:00:00Z', 'sender' => { 'name' => n, 'email' => e } } }
    write_json(File.join(pdir, 'review', 't5', '.hackorum', 'messages.json'),
               'messages' => [msg.call(1, 'A', 'a@x'), msg.call(2, 'B', 'b@x')])
    patches = File.join(pdir, 'findings', 't5', 'v2', 'patches')
    FileUtils.mkdir_p(patches)
    File.write(File.join(patches, '0001-x.patch'),
               "From abc Mon Sep 17 00:00:00 2001\nFrom: #{from}\nSubject: [PATCH] x\n\nmsg\n---\n")
    pdir
  end

  def test_write_topic_people_from_hackorum
    with_workspace do |fm, dir|
      pdir = people_topic(dir, 'C <c@x>')
      data = JSON.parse(File.read(fm.write_topic(File.join(pdir, 'project.yaml'), 't5')))
      assert_equal [{ 'name' => 'C', 'email' => 'c@x' }], data['authors']
      assert_equal %w[A B], data['participants'].map { |p| p['name'] }
    end
  end

  def test_write_topic_hackorum_only_uses_poster
    with_workspace do |fm, dir|
      pdir = people_topic(dir, 'hackorum <git@hackorum.dev>')
      data = JSON.parse(File.read(fm.write_topic(File.join(pdir, 'project.yaml'), 't5')))
      assert_equal [{ 'name' => 'B', 'email' => 'b@x' }], data['authors']
    end
  end

  def test_rewrite_keeps_people
    with_workspace do |_, dir|
      fm = FindingsMetadata.new(base_dir: dir, now: NOW, http: ->(_) { nil }, pause: -> {})
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      write_json(File.join(pdir, 'review', 't5', 'metadata.json'), 'version' => 1)
      vdir = File.join(pdir, 'findings', 't5', 'v1')
      write_json(File.join(vdir, 'metadata.json'), 'authors' => [{ 'name' => 'Z' }])
      data = JSON.parse(File.read(fm.write_topic(File.join(pdir, 'project.yaml'), 't5')))
      assert_equal [{ 'name' => 'Z' }], data['authors']
    end
  end

  def test_people_for_pr_discussion
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'psp', "name: psp\nsource: o/r\n")
      vdir = File.join(pdir, 'findings', 'pr7', 'v1')
      FileUtils.mkdir_p(vdir)
      File.write(File.join(vdir, 'discussion.txt'), <<~TXT)
        PR #7: title
        Author: alice

        --- bob (2026-01-01) ---
        hi

        --- carol (2026-01-02) ---
        hi

        --- dave (2026-01-03) ---
        hi
      TXT
      people = fm.people_for(pdir, 'pr7', vdir, 1, NOW)
      assert_equal %w[alice], people['authors'].map { |p| p['name'] }
      assert_equal %w[alice bob carol dave], people['participants'].map { |p| p['name'] }
    end
  end

  def test_people_for_commit
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      repo = File.join(pdir, 'master')
      FileUtils.mkdir_p(repo)
      env = { 'GIT_AUTHOR_NAME' => 'Tom Lane', 'GIT_AUTHOR_EMAIL' => 't@x',
              'GIT_COMMITTER_NAME' => 'Tom Lane', 'GIT_COMMITTER_EMAIL' => 't@x' }
      system('git', '-C', repo, 'init', '-q', exception: true)
      system(env, 'git', '-C', repo, 'commit', '-q', '--allow-empty', '-m',
             "fix\n\nAuthor: shihao zhong <s@x>\n", exception: true)
      sha = `git -C #{repo} rev-parse HEAD`.strip
      vdir = File.join(pdir, 'findings', "c#{sha[0, 12]}", 'v1')
      write_json(File.join(vdir, 'metadata.json'),
                 'source_url' => "https://git.postgresql.org/cgit/postgresql.git/commit/?id=#{sha}")
      people = fm.people_for(pdir, "c#{sha[0, 12]}", vdir, 1, NOW)
      assert_equal [{ 'name' => 'shihao zhong', 'email' => 's@x' }], people['authors']
      assert_equal [], people['participants']
    end
  end

  def test_write_topic_skips_when_no_version
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      assert_nil fm.write_topic(File.join(pdir, 'project.yaml'), 'missing')
    end
  end

  def test_backfill_uses_git_commit_time_and_skips_existing
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      vdir = File.join(pdir, 'findings', 't9', 'v2')
      FileUtils.mkdir_p(vdir)
      File.write(File.join(vdir, '00-overview.md'), "# Patch Overview: t9 v2\n")
      done = File.join(pdir, 'findings', 't8', 'v1')
      FileUtils.mkdir_p(done)
      write_json(File.join(done, 'metadata.json'), 'reviewed_at' => 'KEEP')

      system('git', 'init', '-q', dir)
      system('git', '-C', dir, 'add', '.', exception: true)
      system('git', '-C', dir, '-c', 'user.email=t@t', '-c', 'user.name=t',
             'commit', '-qm', 'init', exception: true)

      fm.backfill
      data = JSON.parse(File.read(File.join(vdir, 'metadata.json')))
      assert_equal 't9', data['topic']
      assert_equal 2, data['version']
      refute_nil data['reviewed_at']
      assert_equal 'KEEP', JSON.parse(File.read(File.join(done, 'metadata.json')))['reviewed_at']
    end
  end

  VALIDATED_MD = <<~MD
    # Validated Findings: t1 v2

    ## Validation Summary
    - Confirmed: 2
    - Withdrawn: 3

    ## Confirmed Findings

    ### Finding: a
    **Severity:** BUG
    **Post-worthiness:** POST -- yes

    ### Finding: b
    **Severity:** RISKY.
    **Post-worthiness:** FYI -- meh

    ## Withdrawn Findings

    **Severity:** BUG

    ## Trivial Findings (validation skipped)

    ### Finding: c
    **Severity:** NITPICK
    **Post-worthiness:** FYI -- style

    ### Finding: d
    **Severity:** MINOR
  MD

  def test_counts_from_validated
    with_workspace do |fm, _|
      c = fm.counts_from_validated(VALIDATED_MD)
      assert_equal({ 'BUG' => 1, 'LIKELY_BUG' => 0, 'SUSPICIOUS' => 0, 'RISKY' => 1,
                     'NITPICK' => 1, 'TYPO' => 0 }, c['severity'])
      assert_equal 1, c['post']
      assert_equal 2, c['fyi']
      assert_equal 3, c['withdrawn']
    end
  end

  def test_backfill_counts_skips_existing
    with_workspace do |fm, dir|
      v1 = File.join(dir, 'postgres', 'findings', 't1', 'v1')
      v2 = File.join(dir, 'postgres', 'findings', 't1', 'v2')
      [v1, v2].each do |v|
        FileUtils.mkdir_p(v)
        File.write(File.join(v, '03-review-validated.md'), VALIDATED_MD)
      end
      File.write(File.join(v1, 'findings.json'), '{"keep":1}')

      assert_equal 1, fm.backfill_counts
      assert_equal({ 'keep' => 1 }, JSON.parse(File.read(File.join(v1, 'findings.json'))))
      assert_equal 1, JSON.parse(File.read(File.join(v2, 'findings.json')))['severity']['BUG']
    end
  end

  CREDIT_MD = <<~MD
    # Validated Findings: t1 v2

    ## Validation Summary
    - Withdrawn: 1

    ## Confirmed Findings

    ### Finding: lock leak
    **Severity:** BUG
    **Post-worthiness:** POST -- reproduced
    **Location:** `patch: a.c:1`
    **Found by:** claude, codex

    ### Finding: off by one
    **Severity:** LIKELY_BUG
    **Post-worthiness:** POST-MINOR -- cheap
    **Location:** `patch: a.c:9`
    **Found by:** agy

    ## Trivial Findings (validation skipped)

    ### Finding: typo
    **Severity:** TYPO
    **Post-worthiness:** FYI -- style
    **Found by:** codex

    ## Downgraded Findings

    ### Finding: slow path
    **Validated Severity:** NITPICK
    **Post-worthiness:** FYI -- fine
    **Found by:** claude

    ## Withdrawn Findings

    - **ghost race** (Found by: codex): the test passes on both builds
  MD

  OLD_MD = <<~MD
    ## Confirmed Findings

    ### Finding: shared one
    **Severity:** LIKELY_BUG
    **Post-worthiness:** POST -- yes
    **Also found by:** second reviewer (its finding 2)

    ### Finding: mine only
    **Severity:** SUSPICIOUS
    **Post-worthiness:** POST -- yes

    ## Downgraded Findings

    ### Finding: theirs only (Found by: second reviewer)
    **Severity:** NITPICK
    **Post-worthiness:** FYI -- meh

    ## Withdrawn Findings

    - **Parameterized scans** (Found by: second reviewer, BUG).
    - plain withdrawn: wrong
  MD

  def version_dir(dir, validated: nil, usage: nil, findings: nil)
    v = File.join(dir, 'postgres', 'findings', 't1', 'v2')
    FileUtils.mkdir_p(v)
    File.write(File.join(v, '03-review-validated.md'), validated) if validated
    write_json(File.join(v, 'usage.json'), usage) if usage
    write_json(File.join(v, 'findings.json'), findings) if findings
    v
  end

  def usage_of(*phases)
    { 'phases' => phases.map { |name, agent, status| { 'phase' => name, 'agent' => agent, 'status' => status || 'ok' } } }
  end

  def credits_json(v)
    JSON.parse(File.read(File.join(v, 'findings.json')))
  end

  def test_credits_explicit_lines
    with_workspace do |fm, dir|
      v = version_dir(dir, validated: CREDIT_MD,
                           usage: usage_of(%w[discovery-codex codex], %w[discovery-agy agy], %w[review claude]))
      assert fm.write_credits(v)
      d = credits_json(v)
      assert_equal [
        { 'title' => 'lock leak', 'section' => 'confirmed', 'severity' => 'BUG', 'post' => 'POST', 'found_by' => %w[claude codex] },
        { 'title' => 'off by one', 'section' => 'confirmed', 'severity' => 'LIKELY_BUG', 'post' => 'POST-MINOR', 'found_by' => %w[agy] },
        { 'title' => 'typo', 'section' => 'trivial', 'severity' => 'TYPO', 'post' => 'FYI', 'found_by' => %w[codex] },
        { 'title' => 'slow path', 'section' => 'downgraded', 'severity' => 'NITPICK', 'post' => 'FYI', 'found_by' => %w[claude] },
        { 'title' => 'ghost race', 'section' => 'withdrawn', 'severity' => nil, 'post' => nil, 'found_by' => %w[codex] }
      ], d['findings']
      assert_equal({ 'claude' => { 'reported' => 2, 'unique' => 1, 'post' => 1, 'withdrawn' => 0 },
                     'codex' => { 'reported' => 2, 'unique' => 1, 'post' => 1, 'withdrawn' => 1 },
                     'agy' => { 'reported' => 1, 'unique' => 1, 'post' => 1, 'withdrawn' => 0 } }, d['credits'])
    end
  end

  def test_credits_old_wording
    with_workspace do |fm, dir|
      v = version_dir(dir, validated: OLD_MD, usage: usage_of(%w[discovery codex], %w[review claude]))
      fm.write_credits(v)
      d = credits_json(v)
      assert_equal [%w[claude codex], %w[claude], %w[codex], %w[codex], %w[claude]], d['findings'].map { |f| f['found_by'] }
      assert_equal ['theirs only', 'Parameterized scans', 'plain withdrawn'], d['findings'].last(3).map { |f| f['title'] }
    end
  end

  def test_credits_review_agent_from_usage
    with_workspace do |fm, dir|
      v = version_dir(dir, validated: OLD_MD, usage: usage_of(%w[review agy]))
      fm.write_credits(v)
      assert_equal %w[agy], credits_json(v)['findings'][1]['found_by']
      FileUtils.rm_f(File.join(v, 'usage.json'))
      fm.write_credits(v)
      assert_equal %w[claude], credits_json(v)['findings'][1]['found_by']
      assert_equal %w[claude], credits_json(v)['credits'].keys
    end
  end

  def test_credits_skip_triage_row
    with_workspace do |fm, dir|
      v = version_dir(dir, validated: OLD_MD, usage: usage_of(%w[triage claude], %w[review agy]))
      fm.write_credits(v)
      d = credits_json(v)
      assert_equal %w[agy], d['credits'].keys
      assert_equal %w[agy], d['findings'][1]['found_by']
    end
  end

  def test_credits_participants_zero
    with_workspace do |fm, dir|
      md = "## Confirmed Findings\n\n### Finding: a\n**Severity:** BUG\n**Found by:** claude\n"
      v = version_dir(dir, validated: md, usage: usage_of(%w[discovery-codex codex], %w[discovery-agy agy skipped],
                                                          %w[review claude]))
      fm.write_credits(v)
      c = credits_json(v)['credits']
      assert_equal %w[claude codex], c.keys
      assert_equal({ 'reported' => 0, 'unique' => 0, 'post' => 0, 'withdrawn' => 0 }, c['codex'])
    end
  end

  def test_credits_agent_pass_names
    with_workspace do |fm, dir|
      md = "## Confirmed Findings\n\n### Finding: a (Found by: codex pass)\n**Severity:** BUG\n\n" \
           "### Finding: b\n**Severity:** BUG\n**Found by:** AGY, Claude\n"
      v = version_dir(dir, validated: md, usage: usage_of(%w[review claude]))
      fm.write_credits(v)
      assert_equal [%w[codex], %w[claude agy]], credits_json(v)['findings'].map { |f| f['found_by'] }
      assert_equal %w[a b], credits_json(v)['findings'].map { |f| f['title'] }
    end
  end

  def test_credits_withdrawn_none_item_skipped
    with_workspace do |fm, dir|
      v = version_dir(dir, validated: "## Withdrawn Findings\n\n- None.\n- none\n", usage: usage_of(%w[review claude]))
      fm.write_credits(v)
      assert_equal [], credits_json(v)['findings']
    end
  end

  def test_credits_plain_text_old_wording
    with_workspace do |fm, dir|
      md = "## Trivial Findings\n\n### Finding: a\n**Severity:** NITPICK\n\nFound by: second reviewer. The INFO is logged\n\n" \
           "### Finding: b\n**Severity:** NITPICK\n\nThe message changes. Found by both reviewers.\n"
      v = version_dir(dir, validated: md, usage: usage_of(%w[discovery codex], %w[review claude]))
      fm.write_credits(v)
      assert_equal [%w[codex], %w[claude codex]], credits_json(v)['findings'].map { |f| f['found_by'] }
    end
  end

  def credited(fm, dir, md, usage = usage_of(%w[discovery codex], %w[review claude]))
    v = version_dir(dir, validated: md, usage: usage)
    fm.write_credits(v)
    credits_json(v)['findings']
  end

  def test_credits_numbered_headings
    with_workspace do |fm, dir|
      md = "## Confirmed Findings\n\n### Finding 1: a\n**Severity:** BUG\n\n### Finding C1: b\n**Severity:** BUG\n\n" \
           "### Finding 2. c\n**Severity:** BUG\n\n### 3. d\n**Severity:** BUG\n"
      assert_equal %w[a b c d], credited(fm, dir, md).map { |f| f['title'] }
    end
  end

  def test_credits_other_heading_closes_finding
    with_workspace do |fm, dir|
      md = "## Confirmed Findings\n\n### Finding: a\n**Severity:** BUG\n\n### Notes\n**Found by:** codex\n" \
           "**Also found by:** second reviewer\n"
      assert_equal [%w[claude]], credited(fm, dir, md).map { |f| f['found_by'] }
    end
  end

  def test_credits_withdrawn_none_section_bullets_ignored
    with_workspace do |fm, dir|
      md = "## Withdrawn Findings\n\nNone.\n\nCandidates not filed:\n- candidate x\n- Dropped\n"
      assert_equal [], credited(fm, dir, md)
    end
  end

  def test_credits_withdrawn_block_bullets_not_findings
    with_workspace do |fm, dir|
      md = "## Withdrawn Findings\n\n### Finding: w\n**Severity:** BUG\n- evidence 1\n- evidence 2\n**Found by:** codex\n"
      f = credited(fm, dir, md)
      assert_equal [['w', %w[codex]]], f.map { |x| [x['title'], x['found_by']] }
    end
  end

  def test_credits_us_means_review_agent
    with_workspace do |fm, dir|
      md = "## Confirmed Findings\n\n### Finding: a\n**Severity:** BUG\n" \
           "**Found by:** us and, independently, the second reviewer\n\n### Finding: b\n**Severity:** BUG\n" \
           "**Found by:** our own review\n"
      assert_equal [%w[claude codex], %w[claude]], credited(fm, dir, md).map { |f| f['found_by'] }
    end
  end

  def test_credits_unique_only_with_several_agents
    with_workspace do |fm, dir|
      md = "## Confirmed Findings\n\n### Finding: a\n**Severity:** BUG\n**Post-worthiness:** POST -- x\n"
      v = version_dir(dir, validated: md, usage: usage_of(%w[review codex]))
      fm.write_credits(v)
      assert_equal({ 'reported' => 1, 'unique' => 0, 'post' => 1, 'withdrawn' => 0 }, credits_json(v)['credits']['codex'])
      v = version_dir(dir, validated: md, usage: usage_of(%w[discovery-codex codex], %w[review claude]))
      fm.write_credits(v)
      assert_equal 1, credits_json(v)['credits']['claude']['unique']
    end
  end

  def test_credits_garbage_validated
    with_workspace do |fm, dir|
      v = version_dir(dir, validated: "random\n### Finding: outside any section\n\x00junk",
                           usage: usage_of(%w[review claude]))
      assert fm.write_credits(v)
      d = credits_json(v)
      assert_equal [], d['findings']
      assert_equal({ 'claude' => { 'reported' => 0, 'unique' => 0, 'post' => 0, 'withdrawn' => 0 } }, d['credits'])
    end
  end

  def test_credits_merge_keeps_counts
    with_workspace do |fm, dir|
      v = version_dir(dir, validated: CREDIT_MD, usage: usage_of(%w[review claude]),
                           findings: { 'severity' => { 'BUG' => 9 }, 'post' => 7, 'extra' => [1], 'credits' => 'stale' })
      fm.write_credits(v)
      d = credits_json(v)
      assert_equal({ 'BUG' => 9 }, d['severity'])
      assert_equal 7, d['post']
      assert_equal [1], d['extra']
      assert_kind_of Hash, d['credits']
    end
  end

  def test_credits_missing_findings_json_gets_counts
    with_workspace do |fm, dir|
      v = version_dir(dir, validated: CREDIT_MD, usage: usage_of(%w[review claude]))
      fm.write_credits(v)
      assert_equal 1, credits_json(v)['severity']['BUG']
    end
  end

  def test_credits_skip_without_validated
    with_workspace do |fm, dir|
      v = version_dir(dir, usage: usage_of(%w[review claude]))
      refute fm.write_credits(v)
      refute File.exist?(File.join(v, 'findings.json'))
    end
  end

  def test_write_topic_writes_credits
    with_workspace do |fm, dir|
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      write_json(File.join(pdir, 'review', 't1', 'metadata.json'), 'version' => 2, 'topic' => 't1')
      v = version_dir(dir, validated: CREDIT_MD, usage: usage_of(%w[review claude]))
      fm.write_topic(File.join(pdir, 'project.yaml'), 't1')
      assert credits_json(v).key?('credits')
    end
  end

  def people_versions(dir)
    pdir = write_project(dir, 'postgres', "name: postgres\n")
    %w[1 2].zip(%w[2026-01-10T00:00:00Z 2026-01-20T00:00:00Z]).map do |v, at|
      vdir = File.join(pdir, 'findings', 't9', "v#{v}")
      write_json(File.join(vdir, 'metadata.json'), 'topic' => 't9', 'version' => v.to_i, 'reviewed_at' => at)
      FileUtils.mkdir_p(File.join(vdir, 'patches'))
      File.write(File.join(vdir, 'patches', '0001-x.patch'),
                 "From abc Mon Sep 17 00:00:00 2001\nFrom: P <p@x>\nSubject: [PATCH] x\n\nm\n---\n")
      File.join(vdir, 'metadata.json')
    end
  end

  def test_backfill_people_fetches_once_per_topic
    Dir.mktmpdir do |dir|
      calls = []
      msg = ->(id, n, at) { { 'id' => id, 'created_at' => at, 'sender' => { 'name' => n, 'email' => "#{n.downcase}@x" } } }
      body = JSON.generate('messages' => [msg.call(1, 'A', '2026-01-05T00:00:00Z'), msg.call(2, 'B', '2026-01-15T00:00:00Z')])
      http = ->(url) { calls << url; url == 'https://hackorum.dev/topics/9/messages' ? body : nil }
      v1, v2 = people_versions(dir)
      fm = FindingsMetadata.new(base_dir: dir, now: NOW, http: http, pause: -> {})
      out, = capture_io { assert_equal [v1, v2], fm.backfill_people }
      assert_includes out, "findings-metadata: wrote #{v1}"
      assert_includes out, 'backfill-people: wrote 2 metadata files'
      assert_equal %w[A], JSON.parse(File.read(v1))['participants'].map { |p| p['name'] }
      assert_equal %w[A B], JSON.parse(File.read(v2))['participants'].map { |p| p['name'] }
      assert_equal 1, calls.size
      capture_io { assert_equal [], fm.backfill_people }
    end
  end

  def test_backfill_people_pauses_only_before_fetch
    Dir.mktmpdir do |dir|
      people_versions(dir)
      pauses = 0
      fm = FindingsMetadata.new(base_dir: dir, now: NOW, http: ->(_) { '{"messages":[]}' }, pause: -> { pauses += 1 })
      capture_io { fm.backfill_people }
      assert_equal 1, pauses
    end
  end

  def test_backfill_people_fetch_failure_leaves_file
    Dir.mktmpdir do |dir|
      v1, v2 = people_versions(dir)
      before = [File.read(v1), File.read(v2)]
      fm = FindingsMetadata.new(base_dir: dir, now: NOW, http: ->(_) { nil }, pause: -> {})
      _, err = capture_io { assert_equal [], fm.backfill_people }
      assert_match(/t9/, err)
      assert_equal before, [File.read(v1), File.read(v2)]
    end
  end

  def test_backfill_people_skips_filled
    Dir.mktmpdir do |dir|
      v1, = people_versions(dir)
      data = JSON.parse(File.read(v1)).merge('authors' => [], 'participants' => [])
      File.write(v1, JSON.pretty_generate(data) + "\n")
      before = File.read(v1)
      calls = 0
      fm = FindingsMetadata.new(base_dir: dir, now: NOW, http: ->(_) { calls += 1; nil }, pause: -> {})
      capture_io { fm.backfill_people }
      assert_equal before, File.read(v1)
      assert_equal 1, calls, 'only v2 is unfilled; fetch fails'
      calls = 0
      File.delete(File.join(File.dirname(v1), '..', 'v2', 'metadata.json'))
      capture_io { assert_equal [], fm.backfill_people }
      assert_equal 0, calls
    end
  end

  def test_backfill_people_skips_bad_metadata_and_continues
    Dir.mktmpdir do |dir|
      v1, v2 = people_versions(dir)
      File.write(v1, '{"topic": ')
      File.write(v2, '[1]')
      pdir = File.join(dir, 'postgres')
      good = File.join(pdir, 'findings', 't9', 'v3', 'metadata.json')
      write_json(good, 'topic' => 't9', 'version' => 3)
      FileUtils.mkdir_p(File.join(File.dirname(good), 'patches'))
      File.write(File.join(File.dirname(good), 'patches', '0001-x.patch'),
                 "From abc Mon Sep 17 00:00:00 2001\nFrom: P <p@x>\nSubject: [PATCH] x\n\nm\n---\n")
      fm = FindingsMetadata.new(base_dir: dir, now: NOW, http: ->(_) { '{"messages":[]}' }, pause: -> {})
      _, err = capture_io { assert_equal [good], fm.backfill_people }
      assert_equal '{"topic": ', File.read(v1)
      assert_equal '[1]', File.read(v2)
      assert_match(/v1/, err)
      assert_match(/v2/, err)
    end
  end

  def merged_http(calls)
    msg = { 'id' => 1, 'created_at' => '2026-01-05T00:00:00Z', 'sender' => { 'name' => 'A', 'email' => 'a@x' } }
    lambda do |url|
      calls << url
      case url
      when 'https://hackorum.dev/topics/9/messages' then { 'location' => 'https://hackorum.dev/topics/44990' }
      when 'https://hackorum.dev/topics/44990/messages' then JSON.generate('messages' => [msg])
      end
    end
  end

  def test_backfill_people_follows_merged_topic
    Dir.mktmpdir do |dir|
      v1, v2 = people_versions(dir)
      calls = []
      pauses = 0
      fm = FindingsMetadata.new(base_dir: dir, now: NOW, http: merged_http(calls), pause: -> { pauses += 1 })
      capture_io { assert_equal [v1, v2], fm.backfill_people }
      assert_equal %w[A], JSON.parse(File.read(v2))['participants'].map { |p| p['name'] }
      assert_equal %w[https://hackorum.dev/topics/9/messages https://hackorum.dev/topics/44990/messages], calls
      assert_equal 2, pauses
      assert_equal [{ 'name' => 'P', 'email' => 'p@x' }], JSON.parse(File.read(v1))['authors']
    end
  end

  def test_merged_hackorum_only_has_no_authors
    Dir.mktmpdir do |dir|
      v1, = people_versions(dir)
      File.delete(*Dir.glob(File.join(File.dirname(v1), 'patches', '*')))
      File.write(File.join(File.dirname(v1), 'patches', '0001-x.patch'),
                 "From abc Mon Sep 17 00:00:00 2001\nFrom: hackorum <git@hackorum.dev>\nSubject: [PATCH] x\n\nm\n---\n")
      fm = FindingsMetadata.new(base_dir: dir, now: NOW, http: merged_http([]), pause: -> {})
      capture_io { fm.backfill_people(only: /\At9\z/) }
      assert_equal [], JSON.parse(File.read(v1))['authors']
      assert_equal %w[A], JSON.parse(File.read(v1))['participants'].map { |p| p['name'] }
    end
  end

  def test_commit_people_cli
    Dir.mktmpdir do |dir|
      pdir = write_project(dir, 'postgres', "name: postgres\n")
      repo = File.join(pdir, 'master')
      FileUtils.mkdir_p(repo)
      env = { 'GIT_AUTHOR_NAME' => 'Tom Lane', 'GIT_AUTHOR_EMAIL' => 't@x',
              'GIT_COMMITTER_NAME' => 'Tom Lane', 'GIT_COMMITTER_EMAIL' => 't@x' }
      system('git', '-C', repo, 'init', '-q', exception: true)
      system(env, 'git', '-C', repo, 'commit', '-q', '--allow-empty', '-m', 'fix', exception: true)
      sha = `git -C #{repo} rev-parse HEAD`.strip
      cm = File.join(pdir, 'findings', "c#{sha[0, 12]}", 'v1', 'metadata.json')
      write_json(cm, 'source_url' => "https://git.postgresql.org/cgit/postgresql.git/commit/?id=#{sha}")
      t1 = File.join(pdir, 'findings', 't1', 'v1', 'metadata.json')
      write_json(t1, 'topic' => 't1')
      before = File.read(t1)
      bin = File.expand_path('../bin/findings-metadata', __dir__)
      out, st = Open3.capture2e({ 'WORKSPACE_DIR' => dir }, bin, '--commit-people', '--project',
                                File.join(pdir, 'project.yaml'))
      assert st.success?, out
      assert_includes out, "findings-metadata: wrote #{cm}"
      refute_includes out, t1
      assert_equal before, File.read(t1)
      assert_equal [{ 'name' => 'Tom Lane', 'email' => 't@x' }], JSON.parse(File.read(cm))['authors']
    end
  end

  def test_backfill_credits_cli
    Dir.mktmpdir do |dir|
      fm = FindingsMetadata.new(base_dir: dir, now: NOW, http: ->(_) { nil })
      v = version_dir(dir, validated: CREDIT_MD, usage: usage_of(%w[review claude]))
      v1 = File.join(dir, 'postgres', 'findings', 't1', 'v1')
      FileUtils.mkdir_p(v1)
      File.write(File.join(v1, '03-review-validated.md'), OLD_MD)
      bin = File.expand_path('../bin/findings-metadata', __dir__)
      out, st = Open3.capture2e({ 'WORKSPACE_DIR' => dir }, bin, '--backfill-credits')
      assert st.success?, out
      assert_includes out, 'backfill-credits: wrote 2'
      first = [credits_json(v), credits_json(v1)]
      Open3.capture2e({ 'WORKSPACE_DIR' => dir }, bin, '--backfill-credits')
      assert_equal first, [credits_json(v), credits_json(v1)]
      assert fm
    end
  end
end

