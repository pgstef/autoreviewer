require 'minitest/autorun'

require_relative '../../lib/review_run/people'

class PeopleTest < Minitest::Test
  def test_from_patches_header_and_trailers
    p1 = "From abc Mon Sep 17 00:00:00 2001\nFrom: =?UTF-8?q?=C3=81lvaro=20Herrera?= <alvherre@x.org>\n" \
         "Date: x\nSubject: [PATCH] y\n\nbody\n\nAuthor: Chao Li <lic@highgo.com>\nCo-authored-by: Tom Lane <tgl@sss.pgh.pa.us>\n" \
         "---\n src/a.c | 1 +\n+Author: Not Me <no@x>\n"
    p2 = "From def Mon Sep 17 00:00:00 2001\nFrom: Chao Li <LIC@highgo.com>\nSubject: z\n\nmsg\n---\n"
    assert_equal [{ 'name' => 'Álvaro Herrera', 'email' => 'alvherre@x.org' },
                  { 'name' => 'Chao Li', 'email' => 'lic@highgo.com' },
                  { 'name' => 'Tom Lane', 'email' => 'tgl@sss.pgh.pa.us' }], ReviewRun::People.from_patches([p1, p2])
  end

  def test_folded_from_header
    p = "From: =?UTF-8?q?Some=20Very=20Long?=\n =?UTF-8?q?=20Name?= <s@x>\nSubject: a\n\nm\n---\n"
    assert_equal 'Some Very Long Name', ReviewRun::People.from_patches([p]).first['name']
  end

  def test_hackorum_only
    h = "From: hackorum <git@hackorum.dev>\nSubject: Apply a.diff\n\n---\n"
    real = "From: A <a@x>\nSubject: s\n\n---\n"
    assert ReviewRun::People.hackorum_only?([h, h])
    refute ReviewRun::People.hackorum_only?([h, real])
    refute ReviewRun::People.hackorum_only?([])
    assert_equal [{ 'name' => 'A', 'email' => 'a@x' }], ReviewRun::People.from_patches([h, real])
  end

  def test_from_messages_until_and_noreply
    msgs = [{ 'created_at' => '2026-01-01T00:00:00Z', 'sender' => { 'name' => 'PG Bug reporting form', 'email' => 'noreply@postgresql.org' } },
            { 'created_at' => '2026-01-02T00:00:00Z', 'sender' => { 'name' => 'A', 'email' => 'a@x' } },
            { 'created_at' => '2026-01-03T00:00:00Z', 'sender' => { 'name' => 'A', 'email' => 'A@x' } },
            { 'created_at' => '2026-02-01T00:00:00Z', 'sender' => { 'name' => 'Late', 'email' => 'l@x' } }]
    assert_equal [{ 'name' => 'A', 'email' => 'a@x' }],
                 ReviewRun::People.from_messages(msgs, Time.utc(2026, 1, 31))
    assert_equal 2, ReviewRun::People.from_messages(msgs, nil).size
    assert_equal({ 'name' => 'A', 'email' => 'A@x' }, ReviewRun::People.poster(msgs, 3))
    assert_nil ReviewRun::People.poster(msgs, 9)
  end

  def test_from_commit_git_author_only_without_author_trailer
    assert_equal [{ 'name' => 'shihao zhong', 'email' => 's@x' }],
                 ReviewRun::People.from_commit('Tom Lane', 't@x', "Fix x\n\nAuthor: shihao zhong <s@x>\nReviewed-by: B <b@x>\n")
    assert_equal [{ 'name' => 'Nathan Bossart', 'email' => 'n@x' }, { 'name' => 'Tom Lane', 'email' => 't@x' }],
                 ReviewRun::People.from_commit('Nathan Bossart', 'n@x', "Fix\n\nCo-authored-by: Tom Lane <t@x>\n")
  end

  def test_from_pr_discussion
    text = "PR #1: T\nAuthor: alice\nURL: u\n\n===== ISSUE COMMENTS =====\n\n--- bob (2026-01-01T00:00:00Z) ---\n" \
           "--- a/src/x.c\n--- i/test/y\n\n--- codecov-commenter (2026-01-01) ---\n--- dep[bot] [COMMENTED] (x) ---\n" \
           "--- carol [APPROVED] (2026-01-02) ---\n--- dave on src/a.c:3 ---\n"
    authors, parts = ReviewRun::People.from_pr_discussion(text)
    assert_equal [{ 'name' => 'alice' }], authors
    assert_equal %w[alice bob carol dave], parts.map { |p| p['name'] }
  end

  def test_blank_emails_normalized
    msgs = [{ 'created_at' => '2026-01-01T00:00:00Z', 'sender' => { 'name' => 'A', 'email' => '' } },
            { 'created_at' => '2026-01-02T00:00:00Z', 'sender' => { 'name' => 'B', 'email' => ' ' } },
            { 'created_at' => '2026-01-03T00:00:00Z', 'sender' => { 'name' => 'C', 'email' => nil } },
            { 'created_at' => '2026-01-04T00:00:00Z', 'sender' => { 'name' => '', 'email' => '' } }]
    assert_equal [{ 'name' => 'A' }, { 'name' => 'B' }, { 'name' => 'C' }], ReviewRun::People.from_messages(msgs, nil)
    assert_equal [{ 'name' => 'Tom' }], ReviewRun::People.from_commit('Tom', '', "x\n")
  end

  def test_bad_created_at_skipped
    msgs = [{ 'created_at' => nil, 'sender' => { 'name' => 'A', 'email' => 'a@x' } },
            { 'created_at' => 'junk', 'sender' => { 'name' => 'B', 'email' => 'b@x' } },
            { 'created_at' => '2026-01-01T00:00:00Z', 'sender' => { 'name' => 'C', 'email' => 'c@x' } }]
    assert_equal %w[C], ReviewRun::People.from_messages(msgs, Time.utc(2026, 2, 1)).map { |p| p['name'] }
    assert_equal %w[A B C], ReviewRun::People.from_messages(msgs, nil).map { |p| p['name'] }
  end

  def test_poster_normalized
    msgs = [{ 'created_at' => '2026-01-01T00:00:00Z', 'sender' => { 'name' => 'P', 'email' => nil, 'x' => 1 } }]
    assert_equal({ 'name' => 'P' }, ReviewRun::People.poster(msgs, 1))
  end

  def test_bare_email_split_from_name
    pa = ->(x) { ReviewRun::People.parse_address(x) }
    assert_equal({ 'name' => 'Xuneng Zhou', 'email' => 'xunengzhou@gmail.com' }, pa.call('Xuneng Zhou xunengzhou@gmail.com'))
    assert_equal({ 'name' => 'Vignesh C', 'email' => 'vignesh21@gmail.com' }, pa.call('Vignesh C <vignesh21@gmail.com'))
    assert_equal({ 'name' => 'okbob', 'email' => 'okbob@github.com' }, pa.call('"okbob@github.com" <okbob@github.com>'))
    assert_equal({ 'name' => 'e', 'email' => 'e@x' }, pa.call('<e@x>'))
    assert_equal({ 'name' => 'e', 'email' => 'e@x' }, ReviewRun::People.normalize('name' => '', 'email' => 'e@x'))
    assert_equal({ 'name' => 'e', 'email' => 'e@x' }, ReviewRun::People.normalize('name' => 'e@x', 'email' => 'e@x'))
  end

  def test_decode_header_bad_charset
    assert_equal '=?utf-7?q?x?=', ReviewRun::People.decode_header('=?utf-7?q?x?=')
  end

  def test_app_logins_are_bots
    assert ReviewRun::People.bot?('app/dependabot')
    _, parts = ReviewRun::People.from_pr_discussion("PR #1: T\nAuthor: alice\n\n--- app/dependabot (x) ---\n")
    assert_equal %w[alice], parts.map { |p| p['name'] }
  end

  def test_authors_drop_noreply
    assert_equal [{ 'name' => 'A', 'email' => 'a@x' }],
                 ReviewRun::People.from_commit('A', 'a@x', "m\n\nCo-authored-by: Claude Opus <noreply@anthropic.com>\n")
    p = "From: A <a@x>\nSubject: s\n\nm\n\nCo-authored-by: Claude <NoReply@anthropic.com>\n---\n"
    assert_equal [{ 'name' => 'A', 'email' => 'a@x' }], ReviewRun::People.from_patches([p])
  end
end
