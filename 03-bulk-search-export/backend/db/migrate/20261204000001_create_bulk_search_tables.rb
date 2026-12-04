# frozen_string_literal: true

class CreateBulkSearchTables < ActiveRecord::Migration[8.1]
  def change
    create_table :batches do |t|
      t.string :public_id, null: false
      t.string :name, null: false
      t.string :status, null: false, default: "queued"
      t.string :mode, null: false, default: "simulator"
      t.string :idempotency_key
      t.string :webhook_url
      t.string :webhook_secret
      t.integer :sla_processing_seconds, null: false, default: 86_400
      t.integer :total_rows, null: false, default: 0
      t.integer :credit_budget_limit
      t.text :preflight_account_json
      t.datetime :started_at
      t.datetime :completed_at
      t.timestamps
    end

    add_index :batches, :public_id, unique: true
    add_index :batches, :idempotency_key, unique: true, where: "idempotency_key IS NOT NULL"
    add_index :batches, :status

    create_table :batch_rows do |t|
      t.references :batch, null: false, foreign_key: true
      t.string :caller_row_id, null: false
      t.string :engine, null: false, default: "google"
      t.string :query
      t.string :location
      t.text :params_json, null: false
      t.string :status, null: false, default: "pending"
      t.string :serpapi_search_id
      t.string :serpapi_inspect_url
      t.integer :submission_attempts, null: false, default: 0
      t.integer :poll_attempts, null: false, default: 0
      t.text :result_json
      t.string :error_code
      t.text :error_message
      t.datetime :submitted_at
      t.datetime :last_polled_at
      t.datetime :completed_at
      t.timestamps
    end

    add_index :batch_rows, %i[batch_id caller_row_id], unique: true
    add_index :batch_rows, %i[batch_id status id]
    add_index :batch_rows, %i[batch_id engine status id]
    add_index :batch_rows, :serpapi_search_id

    create_table :webhook_deliveries do |t|
      t.references :batch, null: false, foreign_key: true
      t.string :event_type, null: false
      t.string :target_url, null: false
      t.text :payload_json, null: false
      t.string :signature_header, null: false
      t.string :status, null: false, default: "pending"
      t.integer :attempts, null: false, default: 0
      t.integer :last_http_status
      t.text :last_error
      t.datetime :next_retry_at
      t.datetime :delivered_at
      t.timestamps
    end

    add_index :webhook_deliveries, %i[batch_id status]

    create_table :audit_events do |t|
      t.references :batch, null: false, foreign_key: true
      t.references :batch_row, foreign_key: true
      t.string :event_type, null: false
      t.text :details_json
      t.datetime :created_at, null: false
    end

    add_index :audit_events, %i[batch_id created_at]
  end
end
