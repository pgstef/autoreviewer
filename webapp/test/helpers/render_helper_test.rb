require "test_helper"

class RenderHelperTest < ActionView::TestCase
  include RenderHelper

  test "diff_html classifies file headers and deleted comment lines" do
    html = diff_html("--- a/foo.sql\n+++ b/foo.sql\n@@ -1,2 +1,1 @@\n--- old comment\n+new\n ctx\n")
    assert_includes html, %(<span class="diff-file">--- a/foo.sql\n</span>)
    assert_includes html, %(<span class="diff-file" id="d-file-1">+++ b/foo.sql\n</span>)
    assert_includes html, %(<span class="diff-del">--- old comment\n</span>)
    assert_includes html, %(<span class="diff-add">+new\n</span>)
    assert_includes diff_html("--- /dev/null\n"), %(<span class="diff-file">--- /dev/null\n</span>)
  end

  test "safe_url allows only http(s) with a host" do
    assert_equal "https://example.org/x", safe_url("https://example.org/x")
    assert_nil safe_url("javascript:alert(1)")
    assert_nil safe_url("http:foo")
    assert_nil safe_url("not a url")
    assert_nil safe_url(nil)
  end

  test "render_markdown emits heading anchor ids and toc" do
    html, toc = render_markdown("# One\n\n## Two: sub!\n\n#### Four\n")
    assert_includes html, %(id="one")
    assert_equal [{ level: 1, id: "one", text: "One" },
                  { level: 2, id: "two-sub", text: "Two: sub!" }], toc
  end

  test "render_markdown highlights known fence languages without inline styles" do
    html, = render_markdown("```sql\nSELECT 1;\n```\n")
    assert_includes html, %(class="highlight")
    assert_includes html, %(<span class="k">SELECT</span>)
    refute_includes html, "style="
  end

  test "render_markdown leaves unknown and bare fences plain" do
    html, = render_markdown("```zzz-no-such-lang\nproject('x')\n```\n\n```\nplain\n```\n")
    assert_includes html, %(<pre lang="zzz-no-such-lang"><code>project('x')\n</code></pre>)
    assert_includes html, "<pre><code>plain\n</code></pre>"
    refute_includes html, "style="
    refute_includes html, %(class="highlight")
  end

  test "code_html returns nil when language is unknown" do
    assert_nil code_html("x", "no-such-lang")
  end

  test "render_markdown keeps code html-escaped after highlighting" do
    html, = render_markdown("```c\nint a; // <script>alert(1)</script>\n```\n")
    refute_includes html, "<script>"
  end

  test "diff_html anchors file headers and diff_toc lists them" do
    text = "--- a/foo.sql\n+++ b/foo.sql\n@@ -1 +1 @@\n-a\n+b\n--- a/bar.c\n+++ b/bar.c\n"
    html = diff_html(text)
    assert_includes html, %(<span class="diff-file" id="d-file-1">+++ b/foo.sql\n</span>)
    assert_includes html, %(<span class="diff-file" id="d-file-2">+++ b/bar.c\n</span>)
    assert_equal [{ level: 1, id: "d-file-1", text: "foo.sql" },
                  { level: 1, id: "d-file-2", text: "bar.c" }],
                 diff_toc(text)
  end

  test "found by line renders agent badges" do
    html, = render_markdown("**Found by:** claude, codex\n\n### Finding: x (Found by: agy)\n")
    assert_includes html, %(<span class="agent agent-claude">claude</span>)
    assert_includes html, %(<span class="agent agent-codex">codex</span>)
    assert_includes html, %(<span class="agent agent-agy">agy</span>)
    assert_includes html, "Found by:"
  end

  test "found by unknown names left as text" do
    html, = render_markdown("**Found by:** second reviewer\n\nclaude wrote this\n\n`(Found by: codex)`\n")
    refute_includes html, %(class="agent)
    assert_includes html, "second reviewer"
    assert_includes html, "claude wrote this"
  end

  test "render_markdown links finding ids that have a page" do
    url = ->(id) { %w[F001 F003].include?(id) ? "/f/#{id}?a=1&b=2" : nil }
    md = "### 1. F001: Title\n\nSee F003, F002 and `F001`.\n\n`F001 x`\n\n```\nF001\n```\n"
    html, toc = render_markdown(md, finding_url: url)
    assert_includes html, %(<a href="/f/F001?a=1&amp;b=2">F001</a>: Title)
    assert_includes html, %(See <a href="/f/F003?a=1&amp;b=2">F003</a>, F002 and <a href="/f/F001?a=1&amp;b=2"><code>F001</code></a>.)
    assert_includes html, "<code>F001 x</code>"
    assert_includes html, "<pre><code>F001\n</code></pre>"
    assert_equal "1. F001: Title", toc.first[:text]
    plain, = render_markdown(md)
    refute_includes plain, "<a href=\"/f/"
  end
end
