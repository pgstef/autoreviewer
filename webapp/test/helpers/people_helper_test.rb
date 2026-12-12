require "test_helper"

class PeopleHelperTest < ActionView::TestCase
  test "author names hide emails" do
    meta = { "authors" => [{ "name" => "a@x.org" }, { "name" => "Bob" }, { "name" => "Bob" }, { "name" => "" }] }
    assert_equal %w[a Bob], author_names(meta)
  end

  test "search label and placeholder follow mode" do
    assert_equal "Search authors", search_label("author")
    assert_equal "Search participants…", search_placeholder("participant")
    assert_equal "Search review titles", search_label(nil)
    assert_equal "Search titles…", search_placeholder("text")
  end
end
