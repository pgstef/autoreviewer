class SplitCommitReviews < ActiveRecord::Migration[8.1]
  def up
    # force full reindex: commit topics move to <project>-commits
    execute "DELETE FROM index_states WHERE key = 'head'"
  end

  def down; end
end
