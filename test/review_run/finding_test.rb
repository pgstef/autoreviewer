require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'

require_relative '../../lib/review_run/finding'

class FindingTest < Minitest::Test
  FULL = <<~F
    ---
    id: F001
    kind: code
    title: Off by one
    severity: BUG
    post: POST
    state: open
    list: new
    posted_in: v2
    dismissed_by: nobody
    found_by:
    - claude
    - codex
    first_seen: 1
    location: src/a.c:10
    origin: new
    repro: tests/F001.sh
    verified: repro
    history:
    - v: 1
      state: open
    ---
    Body text here.

    More.
  F

  def test_parse_roundtrip
    Dir.mktmpdir do |d|
      a = File.join(d, 'a.md')
      b = File.join(d, 'b.md')
      File.write(a, FULL)
      f = ReviewRun::Finding.parse(a)
      assert_equal 'F001', f.id
      f.write(b)
      g = ReviewRun::Finding.parse(b)
      assert_equal f.header, g.header
      assert_equal f.body, g.body
      assert_equal %w[id kind title severity post state list posted_in dismissed_by found_by first_seen location origin repro verified history],
                   g.header.keys
    end
  end

  def test_write_puts_unknown_keys_last
    Dir.mktmpdir do |d|
      a = File.join(d, 'a.md')
      File.write(a, "---\nzzz: 1\ntitle: t\nid: F002\n---\nx\n")
      f = ReviewRun::Finding.parse(a)
      f.write(a)
      assert_equal %w[id title zzz], ReviewRun::Finding.parse(a).header.keys
    end
  end

  def test_parse_rejects_unknown_severity
    Dir.mktmpdir do |d|
      a = File.join(d, 'a.md')
      File.write(a, FULL.sub('severity: BUG', 'severity: MINOR'))
      assert_raises(ReviewRun::Finding::Error) { ReviewRun::Finding.parse(a) }
    end
  end

  def test_parse_rejects_missing_front_matter
    Dir.mktmpdir do |d|
      a = File.join(d, 'a.md')
      File.write(a, "just text\n")
      assert_raises(ReviewRun::Finding::Error) { ReviewRun::Finding.parse(a) }
    end
  end

  def test_parse_rejects_bad_yaml_and_missing_id
    Dir.mktmpdir do |d|
      a = File.join(d, 'a.md')
      File.write(a, "---\nid: [\n---\nx\n")
      assert_raises(ReviewRun::Finding::Error) { ReviewRun::Finding.parse(a) }
      File.write(a, "---\ntitle: t\n---\nx\n")
      assert_raises(ReviewRun::Finding::Error) { ReviewRun::Finding.parse(a) }
    end
  end

  def test_rejects_bad_id_and_first_seen
    ['id: 7', 'id: X1', "id: F1\nfirst_seen: v3", "id: F1\nfirst_seen: '3'"].each do |h|
      Dir.mktmpdir do |d|
        a = File.join(d, 'a.md')
        File.write(a, "---\n#{h}\ntitle: t\n---\nx\n")
        assert_raises(ReviewRun::Finding::Error, h) { ReviewRun::Finding.parse(a) }
      end
    end
    parse_text("---\nid: F12\ntitle: t\nfirst_seen: 3\n---\nx\n") { |f| assert_equal 3, f.header['first_seen'] }
  end

  def test_optional_keys_may_be_missing_or_null
    Dir.mktmpdir do |d|
      a = File.join(d, 'a.md')
      File.write(a, "---\nid: F003\ntitle: t\nseverity:\n---\nx\n")
      assert_equal 'F003', ReviewRun::Finding.parse(a).id
    end
  end

  def test_next_id
    Dir.mktmpdir do |d|
      assert_equal 'F001', ReviewRun::Finding.next_id(d)
      %w[v1/findings/F001.md v3/findings/F009.md v3/findings/F010.md].each do |p|
        FileUtils.mkdir_p(File.dirname(File.join(d, p)))
        File.write(File.join(d, p), '')
      end
      assert_equal 'F011', ReviewRun::Finding.next_id(d)
    end
  end

  def test_next_id_counts_test_scripts
    Dir.mktmpdir do |d|
      %w[v1/findings/F003.md v2/tests/F007.sh v2/tests/F009/a.sql v2/tests/notes.sh].each do |p|
        FileUtils.mkdir_p(File.dirname(File.join(d, p)))
        File.write(File.join(d, p), '')
      end
      assert_equal 'F008', ReviewRun::Finding.next_id(d)
    end
  end

  def test_format_id
    assert_equal 'F007', ReviewRun::Finding.format_id(7)
    assert_equal 'F1234', ReviewRun::Finding.format_id(1234)
  end

  def test_append_history_replaces_same_version
    Dir.mktmpdir do |d|
      a = File.join(d, 'a.md')
      File.write(a, FULL)
      f = ReviewRun::Finding.parse(a)
      f.append_history(v: 5, state: 'open')
      f.append_history(v: 5, state: 'fixed', repro: 'OK')
      v5 = f.header['history'].select { |h| h['v'] == 5 }
      assert_equal [{ 'v' => 5, 'state' => 'fixed', 'repro' => 'OK' }], v5
      assert_equal 2, f.header['history'].size
    end
  end

  def parse_text(text)
    Dir.mktmpdir do |d|
      a = File.join(d, 'a.md')
      File.write(a, text)
      yield ReviewRun::Finding.parse(a)
    end
  end

  def test_unquoted_dates_become_strings
    parse_text("---\nid: F001\ntitle: t\nseen: 2026-12-02\nhistory:\n- v: 1\n  at: 2026-12-02 10:00:00 +00:00\n  day: 2026-12-03\n---\nx\n") do |f|
      assert_equal '2026-12-02', f.header['seen']
      assert_equal '2026-12-03', f.header['history'][0]['day']
      assert_kind_of String, f.header['history'][0]['at']
    end
  end

  def test_closing_delimiter_must_be_whole_line
    parse_text("---\nid: F001\ntitle: t\nlocation: x\nnote: |\n  ----\n  ---foo\n---\nbody\n") do |f|
      assert_equal "----\n---foo\n", f.header['note']
      assert_equal "body\n", f.body
    end
  end

  def test_closing_delimiter_with_suffix_is_not_closing
    ['---foo', '----'].each do |l|
      Dir.mktmpdir do |d|
        a = File.join(d, 'a.md')
        File.write(a, "---\nid: F001\ntitle: t\n#{l}\nbody\n")
        assert_raises(ReviewRun::Finding::Error, l) { ReviewRun::Finding.parse(a) }
      end
    end
  end

  def test_crlf_file
    parse_text("---\r\nid: F001\r\ntitle: t\r\n---\r\nbody\r\n") do |f|
      assert_equal 'F001', f.id
      assert_equal "body\n", f.body
    end
  end

  def test_rejects_bad_history
    ['history: oops', "history:\n- a\n- b", 'history: {v: 1}'].each do |h|
      Dir.mktmpdir do |d|
        a = File.join(d, 'a.md')
        File.write(a, "---\nid: F001\ntitle: t\n#{h}\n---\nx\n")
        assert_raises(ReviewRun::Finding::Error, h) { ReviewRun::Finding.parse(a) }
      end
    end
  end
end
