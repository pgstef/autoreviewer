class AddEstCostToReviewVersions < ActiveRecord::Migration[8.1]
  def up
    add_column :review_versions, :est_cost_usd, :float
    # force full reindex to fill the new column
    execute "DELETE FROM index_states WHERE key = 'head'"
  end

  def down
    remove_column :review_versions, :est_cost_usd
  end
end
