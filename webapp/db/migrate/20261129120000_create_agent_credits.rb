class CreateAgentCredits < ActiveRecord::Migration[8.1]
  def up
    create_table :agent_credits do |t|
      t.references :review_version, null: false, foreign_key: true, index: false
      t.string :agent, null: false
      t.integer :reported, null: false, default: 0
      t.integer :unique_count, null: false, default: 0
      t.integer :post_count, null: false, default: 0
      t.integer :withdrawn_count, null: false, default: 0
    end
    add_index :agent_credits, %i[review_version_id agent], unique: true
    # force full reindex to fill the new table
    execute "DELETE FROM index_states WHERE key = 'head'"
  end

  def down
    drop_table :agent_credits
  end
end
