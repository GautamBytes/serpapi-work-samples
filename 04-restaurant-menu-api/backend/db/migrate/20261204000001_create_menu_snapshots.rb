# frozen_string_literal: true

class CreateMenuSnapshots < ActiveRecord::Migration[8.1]
  def change
    create_table :menu_snapshots do |t|
      t.string :google_place_id, null: false
      t.string :restaurant_name, null: false
      t.string :menu_status, null: false
      t.integer :version, null: false, default: 1
      t.text :canonical_json, null: false
      t.datetime :refreshed_at, null: false
      t.timestamps
    end

    add_index :menu_snapshots, :google_place_id, unique: true
  end
end
