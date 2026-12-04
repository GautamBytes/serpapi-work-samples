# frozen_string_literal: true

class AddWebhookDeliveryLeases < ActiveRecord::Migration[8.1]
  def change
    add_column :webhook_deliveries, :claim_worker_id, :string
    add_column :webhook_deliveries, :claim_lease_expires_at, :datetime
    add_index :webhook_deliveries, %i[batch_id status claim_lease_expires_at], name: "idx_webhook_deliveries_claim_lease"
  end
end
