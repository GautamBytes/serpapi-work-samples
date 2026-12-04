# frozen_string_literal: true

class AddModeToMenuSnapshots < ActiveRecord::Migration[8.1]
  def change
    add_column :menu_snapshots, :mode, :string, null: false, default: "fixture"
    remove_index :menu_snapshots, :google_place_id
    add_index :menu_snapshots, %i[google_place_id mode], unique: true
  end
end
