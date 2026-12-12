# Each migration is one numbered file. List it in db/migrations.rb as well.
Spinoff.migration(1) do |schema|
  schema.create_table(:items) do |t|
    t.primary_key :id
    t.string :name, null: false
    t.integer :quantity, null: false, default: 0
  end
end
