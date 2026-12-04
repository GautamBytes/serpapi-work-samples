# frozen_string_literal: true

class HardenBulkConcurrencyAndSecurity < ActiveRecord::Migration[8.1]
  def change
    add_column :batches, :owner_id, :string, null: false, default: "local_operator"
    add_column :batches, :completion_notified_at, :datetime
    add_index :batches, :owner_id

    add_column :batch_rows, :dispatch_worker_id, :string
    add_column :batch_rows, :dispatch_lease_expires_at, :datetime
    add_index :batch_rows, %i[batch_id status dispatch_lease_expires_at], name: "idx_batch_rows_dispatch_lease"
  end
end
