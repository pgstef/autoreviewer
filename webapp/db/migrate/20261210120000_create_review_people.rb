class CreateReviewPeople < ActiveRecord::Migration[8.1]
  def up
    create_table :review_people do |t|
      t.references :review_version, null: false, foreign_key: true, index: true
      t.string :role, null: false
      t.string :name, null: false
      t.string :email
      t.string :name_key, null: false
      t.string :email_key
    end
    # force full reindex to fill the new table
    execute "DELETE FROM index_states WHERE key = 'head'"
  end

  def down
    drop_table :review_people
  end
end
