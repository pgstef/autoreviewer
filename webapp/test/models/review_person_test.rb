require "test_helper"

class ReviewPersonTest < ActiveSupport::TestCase
  setup do
    @rv = ReviewVersion.create!(project: "alpha", topic: "t1", version: 1, path: "alpha/findings/t1/v1")
    @rv.review_people.create!(role: "author", name: "Álvaro Herrera", email: "alvherre@x.org",
                              name_key: ReviewPerson.key("Álvaro Herrera"), email_key: ReviewPerson.key("alvherre@x.org"))
  end

  test "key folds case and accents" do
    assert_equal "alvaro herrera", ReviewPerson.key("Álvaro HERRERA")
    assert_nil ReviewPerson.key(nil)
  end

  test "matching by name and email" do
    assert_equal 1, ReviewPerson.matching("alvaro").count
    assert_equal 1, ReviewPerson.matching("ALVHERRE@").count
    assert_equal 0, ReviewPerson.matching("zzz").count
  end

  test "matching escapes like wildcards and ignores blank" do
    assert_empty ReviewPerson.matching("%")
    assert_empty ReviewPerson.matching("_")
    assert_empty ReviewPerson.matching("  ")
    assert_empty ReviewPerson.matching(nil)
  end
end
