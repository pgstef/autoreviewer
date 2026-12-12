require "test_helper"

class BrowseTest < ActionDispatch::IntegrationTest
  setup do
    OmniAuth.config.test_mode = true
    AccessPolicy.config = { "auth" => { "allowed_domains" => ["percona.com"], "allowed_emails" => [] } }
    @reviews_dir = ReviewsFixture.create
    @old_root = ENV["REVIEWS_ROOT"]
    ENV["REVIEWS_ROOT"] = @reviews_dir
    IndexState.delete_all
    Indexer.new(root: ReviewsRoot.new(path: @reviews_dir)).run(full: true)
    OmniAuth.config.mock_auth[:google_oauth2] = OmniAuth::AuthHash.new(
      provider: "google_oauth2", uid: "1", info: { email: "dev@percona.com" }
    )
    post "/auth/google_oauth2"
    follow_redirect!
  end

  teardown do
    OmniAuth.config.test_mode = false
    OmniAuth.config.mock_auth[:google_oauth2] = nil
    AccessPolicy.config = nil
    ENV["REVIEWS_ROOT"] = @old_root
    FileUtils.remove_entry(@reviews_dir)
  end

  test "home table newest first with filter" do
    get "/"
    assert_response :success
    topics = css_select("table.reviews tbody tr td:nth-child(2) a").map(&:text)
    assert_equal %w[pr5 t1], topics,
                 "latest only by default: one row per topic, pr5 (2026-06-15) above t1 v2 (2026-06-01)"
    get "/?project=alpha"
    assert_select "td", text: /t1/
    assert_select "td", { text: /pr5/, count: 0 }
  end

  test "review header links authors to author search" do
    get "/p/alpha/t/t1/v/2/f/00-overview.md"
    assert_response :success
    assert_select ".topic-head .authors a[href=?]", search_path(q: "Álvaro Herrera", in: "author"), text: "Álvaro Herrera"
    assert_no_match(/alvherre@x\.org/, response.body)
    get "/p/alpha/t/t1/v/1/f/00-overview.md"
    assert_response :success
    assert_no_match(/Authors:/, response.body)
  end

  test "versions=all shows every version and marks toggle active" do
    get "/?versions=all"
    topics = css_select("table.reviews tbody tr td:nth-child(2) a").map(&:text)
    assert_equal %w[pr5 t1 t1], topics
    assert_select "nav.filters a.active", text: "all versions"
    get "/"
    assert_select "nav.filters a.active", text: "latest"
  end

  test "project page latest only by default with toggle" do
    get "/p/alpha"
    assert_select "table.reviews tbody tr", count: 1
    assert_select "tbody td a", text: "v2"
    get "/p/alpha?versions=all"
    assert_select "table.reviews tbody tr", count: 2
  end

  test "home renders with no indexed reviews" do
    Document.delete_all
    AgentCredit.delete_all
    ReviewPerson.delete_all
    ReviewVersion.delete_all
    get "/"
    assert_response :success
    assert_select "table.reviews tbody tr", count: 0
  end

  test "project page renders and topic redirects to default file" do
    get "/p/alpha"
    assert_response :success
    get "/p/alpha/t/t1"
    assert_redirected_to "/p/alpha/t/t1/v/2/f/00-overview.md"
    get "/p/alpha/t/nope"
    assert_response :not_found
  end

  test "version redirects to its default file" do
    get "/p/alpha/t/t1/v/2"
    assert_redirected_to "/p/alpha/t/t1/v/2/f/00-overview.md"
    get "/p/alpha/t/t1/v/1"
    assert_redirected_to "/p/alpha/t/t1/v/1/f/00-overview.md"
  end

  test "file rendering by kind" do
    get "/p/alpha/t/t1/v/2/f/00-overview.md"
    assert_response :success
    assert_select "article.markdown h1"
    get "/p/alpha/t/t1/v/2/f/patches/fix.patch"
    assert_select "pre.diff span.diff-add"
    get "/p/beta/t/pr5/v/1/f/discussion.txt"
    assert_select "pre.plain"
    get "/p/alpha/t/t1/v/2/f/tests/blob.bin"
    assert_equal "application/octet-stream", response.media_type
  end

  test "standalone code files are highlighted by extension" do
    dir = File.join(@reviews_dir, "alpha/findings/t1/v2/tests")
    File.write(File.join(dir, "query.sql"), "SELECT 1;\n")
    File.write(File.join(dir, "big.sql"), "SELECT 1;\n" * 60_000)

    get "/p/alpha/t/t1/v/2/f/tests/query.sql"
    assert_response :success
    assert_select "pre.highlight code span.k", text: "SELECT"
    assert_select "pre.plain", count: 0

    get "/p/alpha/t/t1/v/2/f/tests/big.sql"
    assert_response :success
    assert_select "pre.plain"

    get "/p/beta/t/pr5/v/1/f/discussion.txt"
    assert_select "pre.plain"
  end

  test "traversal and unknowns 404" do
    get "/p/alpha/t/t1/v/2/f/..%2F..%2Ft1%2Fv1%2F00-overview.md"
    assert_response :not_found
    get "/p/alpha/t/t1/v/99"
    assert_response :not_found
    get "/p/_template"
    assert_response :not_found
  end

  test "internal files are not served" do
    File.write(File.join(@reviews_dir, "alpha/findings/t1/v2/metadata.json"), '{"participants":[{"email":"a@x"}]}')
    get "/p/alpha/t/t1/v/2/f/metadata.json"
    assert_response :not_found
    get "/p/alpha/t/t1/v/2/f/metadata.json?raw=1"
    assert_response :not_found
  end

  test "requires login" do
    delete "/logout"
    get "/p/alpha/t/t1/v/2"
    assert_response :unauthorized
  end

  test "javascript urls in metadata are not linked" do
    File.write(File.join(@reviews_dir, "alpha/findings/t1/v2/metadata.json"), <<~JSON)
      { "title": "Fix qual pushdown", "source_url": "javascript:alert(1)",
        "hackorum_url": "javascript:alert(2)", "reviewed_at": "2026-06-01T10:00:00Z" }
    JSON
    Indexer.new(root: ReviewsRoot.new(path: @reviews_dir)).run(full: true)

    ["/", "/p/alpha", "/p/alpha/t/t1/v/2/f/00-overview.md"].each do |path|
      get path
      assert_response :success
      assert_select "a[href^=javascript]", count: 0
    end
    get "/p/beta/t/pr5"
    follow_redirect!
    assert_select "a[href=?]", "https://github.com/acme/beta/pull/5"
  end

  test "viewer sidebar shows toc files and versions" do
    get "/p/alpha/t/t1/v/2/f/00-overview.md"
    assert_response :success
    assert_select ".side details.toc a[href^='#']", text: "Patch Overview: t1 v2"
    assert_select ".side details.files a.active", text: /00-overview\.md/
    assert_select ".side details.files a", text: /fix\.patch/
    assert_select ".side details.files a", { text: /metadata\.json/, count: 0 }
    assert_select ".side details.versions a.active", text: /v2/
    assert_select ".side details.versions a[href=?]", "/p/alpha/t/t1/v/1"
    assert_select ".crumbs a", text: "raw"
  end

  test "viewer tabs for docs and dirs, finding anchors out of toc" do
    v2 = File.join(@reviews_dir, "alpha/findings/t1/v2")
    File.write(File.join(v2, "05-summary.md"), <<~MD)
      # Review Summary: t1 v2

      **Important:** 1 finding
      **Design verdict:** MECHANISM_DOUBT -- hmm

      ## Findings

      | # | ID | Finding |
      |---|----|---------|
      | 1 | F001 | [Leak](#f001) |

      ## Important findings

      ### 1. F001: Leak (new, reproduced)

      text
    MD
    File.write(File.join(v2, "01-design-review.md"), "# Design\n")
    File.write(File.join(v2, "assessment.md"), "x\n")
    FileUtils.mkdir_p(File.join(v2, "findings"))
    File.write(File.join(v2, "findings/F001.md"), "---\nid: F001\n---\nx\n")

    get "/p/alpha/t/t1/v/2/f/05-summary.md"
    assert_response :success
    labels = css_select("nav.tabs a").map { |a| a.children.first.text.strip }
    assert_equal ["Summary", "Overview", "Design review", "Code review", "Findings", "Tests", "Patches", "Codex"], labels
    assert_select "nav.tabs a.active", text: "Summary"
    assert_select "nav.tabs a", text: /Design review/ do
      assert_select "span.verdict.verdict-bad", text: "mechanism doubt"
    end
    assert_select "nav.tabs a[href=?]", "/p/alpha/t/t1/v/2/f/findings/F001.md" do
      assert_select "span.count", text: "1"
    end
    assert_select "article.markdown h3 a.anchor#f001"
    assert_select "article.markdown td a[href='#f001']", text: "Leak"
    assert_select ".side details.toc a[href='#f001']", count: 0
    assert_select ".side details.toc a[href='#important-findings']"
    assert_select ".side details.files details.subdir:not([open])", minimum: 3

    get "/p/alpha/t/t1/v/2/f/findings/F001.md"
    assert_select "nav.tabs a.active", text: /Findings/
    assert_select ".side details.files details.subdir[open]", count: 1
    assert_select ".side details.files details.subdir[open] a.active", text: /F001\.md/

    get "/p/alpha/t/t1/v/1/f/00-overview.md"
    assert_select "nav.tabs", count: 0
  end

  test "layout has theme toggle and app js" do
    get "/"
    assert_select "button#theme-toggle"
    assert_select "script[src*='app']"
  end

  test "pagination limits table and clamps page" do
    create_bulk(30)
    get "/"
    assert_select "table.reviews tbody tr", count: 25
    assert_select "nav.pager a.active", text: "1"
    get "/?page=2"
    assert_select "table.reviews tbody tr", count: 7
    get "/?page=999"
    assert_select "table.reviews tbody tr", count: 7
    assert_select "nav.pager a.active", text: "2"
    get "/?page=abc"
    assert_select "table.reviews tbody tr", count: 25
    get "/?page[]=1"
    assert_response :success
    assert_select "table.reviews tbody tr", count: 25
    get "/?action=destroy&host=evil.com&page=1"
    assert_response :success
    assert_select "nav.pager a[href*='evil.com']", count: 0
  end

  test "pager preserves filters and hides on single page" do
    get "/"
    assert_select "nav.pager", count: 0
    create_bulk(30)
    get "/?project=bulk&page=2"
    assert_select "table.reviews tbody tr", count: 5
    assert_select "nav.pager a[href*='project=bulk']"
    get "/?versions=all&page=2"
    assert_select "nav.pager a[href*='versions=all']"
  end

  test "project page pager recalls path and preserves versions" do
    create_bulk(30, project: "alpha")
    get "/p/alpha?page=2"
    assert_select "table.reviews tbody tr", count: 6
    assert_select "nav.pager a[href^='/p/alpha?']"
    get "/p/alpha?versions=all&page=2"
    assert_select "nav.pager a[href*='versions=all']"
  end

  test "findings column badges row highlight and severity filter" do
    get "/"
    t1 = css_select("table.reviews tbody tr").find { |tr| tr.text.include?("t1") }
    assert_includes t1["class"], "row-bug"
    assert_includes t1.text, "1 BUG"
    assert_includes t1.text, "2 SUSP"
    refute_includes t1.text, "to post"
    refute_includes t1.text, "LIKELY"
    pr5 = css_select("table.reviews tbody tr").find { |tr| tr.text.include?("pr5") }
    assert_nil pr5["class"]

    get "/?min=bug"
    topics = css_select("table.reviews tbody tr td:nth-child(2) a").map(&:text)
    assert_equal %w[t1], topics
    assert_select "nav.filters.severity a.active", text: "bug"
    assert_select "nav.filters a[href*='min=bug']", text: "alpha"
    assert_select "nav.filters.versions a[href*='min=bug']", text: "all versions"

    get "/?min=likely_bug&versions=all"
    topics = css_select("table.reviews tbody tr td:nth-child(2) a").map(&:text)
    assert_equal %w[t1], topics, "t1 v1 has no counts"
    get "/?min=bogus"
    assert_select "table.reviews tbody tr", count: 2
  end

  test "usage block shows pool, agy quota and skipped passes" do
    File.write(File.join(@reviews_dir, "alpha/findings/t1/v2/usage.json"), JSON.generate(
      "route" => "single", "agent_mode" => "all", "agents" => %w[claude codex agy], "degraded" => true,
      "phases" => [
        { "phase" => "discovery-codex", "agent" => "codex", "model" => "gpt-6.2-astra", "status" => "ok" },
        { "phase" => "discovery-agy", "agent" => "agy", "model" => "gemini-4-neon", "status" => "ok",
          "quota" => { "group" => "Gemini Models", "before" => { "five_hour" => 1.0, "weekly" => 0.995 },
                       "after" => { "five_hour" => 0.93, "weekly" => 0.9912 } } },
        { "phase" => "discovery-agy", "agent" => "agy", "status" => "skipped", "reason" => "triage minor" },
        { "phase" => "discovery-codex", "agent" => "codex", "status" => "skipped",
          "reason" => "refused: can't <review> this, it was flagged for possible risk" },
        { "phase" => "review", "agent" => "claude", "model" => "opus", "cost_usd" => 1.0, "status" => "ok" }
      ]
    ))
    get "/p/alpha/t/t1/v/2/f/00-overview.md"
    assert_select ".side details.usage", text: /agents all \(claude, codex, agy\)/
    assert_select ".side details.usage li.phase", text: /discovery-agy agy gemini-4-neon - ok 5h 100->93%/
    assert_select ".side details.usage li", text: "degraded: discovery-agy, discovery-codex skipped"
    assert_select ".side details.usage li.phase", text: /discovery-agy agy - - skipped \(triage minor\)/
    assert_select ".side details.usage li.phase", text: /skipped \(refused: can't <review> this, it was \.\.\.\)/
  end

  test "usage block shows effort, token split and API estimate" do
    File.write(File.join(@reviews_dir, "alpha/findings/t1/v2/usage.json"), JSON.generate(
      "route" => "findings",
      "phases" => [
        { "phase" => "review", "agent" => "codex", "model" => "gpt-6.2-astra", "effort" => "xhigh", "cost_usd" => nil,
          "status" => "ok", "reasoning_tokens" => 6869,
          "tokens" => { "input" => 125_000, "cache_read" => 7_846_912, "cache_write" => 0, "output" => 35_169 } },
        { "phase" => "review", "agent" => "agy", "model" => "gemini-4-neon", "status" => "ok", "thinking_tokens" => 1500,
          "tokens" => { "input" => 1_000_000, "cache_read" => 0, "cache_write" => 0, "output" => 0 } },
        { "phase" => "triage", "agent" => "claude", "model" => "haiku", "cost_usd" => 0.01, "status" => "ok" }
      ],
      "total" => { "cost_usd" => 0.01,
                   "tokens" => { "input" => 1_125_000, "cache_read" => 7_846_912, "cache_write" => 0, "output" => 35_169 } }
    ))
    get "/p/alpha/t/t1/v/2/f/00-overview.md"
    assert_select ".side details.usage li.phase", text: /review codex gpt-6.2-astra xhigh ~\$5\.55 ok/
    assert_select ".side details.usage li.phase span.tokens", text: "in 125k · cache read 7.85M · out 35.2k (reasoning 6.9k)"
    assert_select ".side details.usage li.phase", text: /review agy gemini-4-neon ~\$3\.00 ok/
    assert_select ".side details.usage li.phase", text: /triage claude haiku \$0\.01 ok/
    assert_select ".side details.usage li.tokens", text: /out 35\.2k \(reasoning 8\.4k\)/
    assert_select ".side details.usage li.est", text: "API estimate ~$8.56"
  end

  test "HIDE_COST drops money from usage block" do
    File.write(File.join(@reviews_dir, "alpha/findings/t1/v2/usage.json"), JSON.generate(
      "phases" => [{ "phase" => "triage", "agent" => "claude", "model" => "haiku", "cost_usd" => 0.01, "status" => "ok",
                     "tokens" => { "input" => 1000, "cache_read" => 0, "cache_write" => 0, "output" => 10 } }],
      "total" => { "cost_usd" => 0.01, "tokens" => { "input" => 1000, "cache_read" => 0, "cache_write" => 0, "output" => 10 } }
    ))
    ENV["HIDE_COST"] = "1"
    get "/p/alpha/t/t1/v/2/f/00-overview.md"
    assert_select ".side details.usage li.phase", text: /\Atriage claude haiku ok/
    assert_select ".side details.usage li.tokens"
    assert_select ".side details.usage", text: /\$/, count: 0
    assert_select "header.topbar a.nav[href='/costs']", count: 0
  ensure
    ENV.delete("HIDE_COST")
  end

  test "found by tally and finding list in sidebar" do
    get "/p/alpha/t/t1/v/2/f/00-overview.md"
    assert_select ".side details.credits li", text: "found by: claude 1 · codex 2 · agy 0"
    assert_select ".side details.credits li", text: "unique: codex 1"
    assert_select ".side details.credits li.finding", count: 3
    assert_select ".side details.credits li.finding.withdrawn span.agent-codex"
    assert_select ".side details.credits li.finding", text: /claude\s*codex\s*Lock leak in pushdown/
  end

  test "usage block without credits" do
    get "/p/alpha/t/t1/v/1/f/00-overview.md"
    assert_response :success
    assert_select ".side details.credits", count: 0
  end

  test "markdown links finding ids to their pages" do
    v2 = File.join(@reviews_dir, "alpha/findings/t1/v2")
    FileUtils.mkdir_p(File.join(v2, "findings"))
    File.write(File.join(v2, "findings/F001.md"), "---\nid: F001\n---\n\nbody\n")
    File.write(File.join(v2, "05-summary.md"), "# Summary\n\n### 1. F001: Thing\n\nAlso F002.\n")
    get "/p/alpha/t/t1/v/2/f/05-summary.md"
    assert_response :success
    assert_select "article.markdown h3 a[href=?]", "/p/alpha/t/t1/v/2/f/findings/F001.md", text: "F001"
    assert_select "article.markdown a", text: "F002", count: 0
  end

  test "findings json hidden from files" do
    get "/p/alpha/t/t1/v/2/f/00-overview.md"
    assert_select ".side details.files a", { text: /findings\.json/, count: 0 }
  end

  test "no cost in index tables, usage section on the version page" do
    ["/?versions=all", "/p/alpha"].each do |path|
      get path
      assert_response :success
      assert_select "table.reviews th", { text: "Cost", count: 0 }, path
      refute_includes css_select("table.reviews tbody").text, "$", path
    end

    get "/p/alpha/t/t1/v/2/f/00-overview.md"
    assert_select ".side details.usage"
    assert_select ".side details.usage li.phase", count: 2
    assert_select ".side details.usage li.tokens", text: "1,010 tokens: in 110 · cache read 300 · cache write 400 · out 200"
    assert_select ".side details.usage li.est", count: 0
    assert_select ".side details.usage li.phase span.tokens", text: "in 100 · cache read 300 · cache write 400 · out 200"
    assert_select ".side details.usage", text: /single/
    assert_select ".side details.usage", text: /\$1\.23/
    assert_select ".side details.usage", text: /review opus \$1\.00 ok/
    assert_select ".side details.usage", text: /validate codex - \$0\.23 failed/
    assert_select ".side details.usage li", text: "degraded"
    assert_select ".side details.usage", text: /agents both/
    assert_select ".side details.files summary.dir", text: /codex\//
    assert_select ".side details.files a", text: /02-code-review\.md/, minimum: 2
    get "/"
    t1 = css_select("table.reviews tbody tr").find { |tr| tr.text.include?("t1") }
    assert_includes t1.text, "1 BUG"
    assert_includes t1.text, "2 SUSP"
    get "/p/alpha/t/t1/v/2/f/00-overview.md"
    assert_select ".side details.files a", { text: /usage\.json/, count: 0 }

    get "/p/alpha/t/t1/v/1/f/00-overview.md"
    assert_select ".side details.usage", count: 0
  end

  test "non-string agent in usage still renders" do
    ReviewsFixture.commit_change(@reviews_dir, "alpha/findings/t1/v1/usage.json", '{"route":"single","phases":[{"phase":"review","agent":{"x":1},"model":"opus","cost_usd":1,"status":"ok"},{"phase":"v","agent":7,"status":"ok"}]}')
    Indexer.new(root: ReviewsRoot.new(path: @reviews_dir)).run
    get "/p/alpha/t/t1/v/1/f/00-overview.md"
    assert_response :success
    assert_select ".side details.usage li.phase", count: 2
    assert_select ".side details.usage", text: /review opus \$1\.00 ok/
  end

test "dotted project and topic names route" do
  ReviewsFixture.commit_change(@reviews_dir, "beta/findings/release-2.4.0/v1/00-summary.md", "# Release 2.4.0\n")
  ReviewsFixture.commit_change(@reviews_dir, "gamma.next/project.yaml", "name: gamma.next\n")
  Indexer.new(root: ReviewsRoot.new(path: @reviews_dir)).run

  get "/"
  assert_select "td a[href=?]", "/p/beta/t/release-2.4.0"
  get "/p/beta/t/release-2.4.0"
  assert_redirected_to "/p/beta/t/release-2.4.0/v/1/f/00-summary.md"
  follow_redirect!
  assert_response :success
  assert_select "article.markdown h1", text: "Release 2.4.0"
  get "/p/beta/t/release-2.4.0/v/1"
  assert_redirected_to "/p/beta/t/release-2.4.0/v/1/f/00-summary.md"
  get "/p/gamma.next"
  assert_response :success
end

  test "commit reviews browse as their own project" do
    ReviewsFixture.commit_change(@reviews_dir, "alpha/project.yaml", "name: alpha\ncommit_review:\n  command: alpha:x\n")
    ReviewsFixture.commit_change(@reviews_dir, "alpha/findings/c0123abcdef/v1/00-commit-review.md", "# Commit c0123\n")
    Indexer.new(root: ReviewsRoot.new(path: @reviews_dir)).run

    get "/"
    assert_select "nav.filters a", text: "alpha-commits"
    assert_select "td a[href=?]", "/p/alpha-commits/t/c0123abcdef"
    get "/p/alpha"
    assert_select "td", { text: /c0123abcdef/, count: 0 }
    get "/p/alpha-commits"
    assert_response :success
    assert_select "td", text: /c0123abcdef/
    assert_select "td", { text: /\At1\z/, count: 0 }
    get "/p/alpha-commits/t/c0123abcdef"
    assert_redirected_to "/p/alpha-commits/t/c0123abcdef/v/1/f/00-commit-review.md"
    follow_redirect!
    assert_response :success
    get "/p/alpha/t/c0123abcdef"
    assert_response :not_found
  end

  private

  def create_bulk(n, project: "bulk")
    n.times do |i|
      ReviewVersion.create!(project: project, topic: format("topic%02d", i), version: 1,
                            path: "#{project}/findings/topic#{i}/v1",
                            reviewed_at: Time.utc(2026, 1, 1) + i.hours)
    end
  end
end
