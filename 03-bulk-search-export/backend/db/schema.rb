# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_12_04_000003) do
  create_table "audit_events", force: :cascade do |t|
    t.integer "batch_id", null: false
    t.integer "batch_row_id"
    t.string "event_type", null: false
    t.text "details_json"
    t.datetime "created_at", null: false
    t.index ["batch_id", "created_at"], name: "index_audit_events_on_batch_id_and_created_at"
    t.index ["batch_id"], name: "index_audit_events_on_batch_id"
    t.index ["batch_row_id"], name: "index_audit_events_on_batch_row_id"
  end

  create_table "batch_rows", force: :cascade do |t|
    t.integer "batch_id", null: false
    t.string "caller_row_id", null: false
    t.string "engine", default: "google", null: false
    t.string "query"
    t.string "location"
    t.text "params_json", null: false
    t.string "status", default: "pending", null: false
    t.string "serpapi_search_id"
    t.string "serpapi_inspect_url"
    t.integer "submission_attempts", default: 0, null: false
    t.integer "poll_attempts", default: 0, null: false
    t.text "result_json"
    t.string "error_code"
    t.text "error_message"
    t.datetime "submitted_at"
    t.datetime "last_polled_at"
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "dispatch_worker_id"
    t.datetime "dispatch_lease_expires_at"
    t.index ["batch_id", "caller_row_id"], name: "index_batch_rows_on_batch_id_and_caller_row_id", unique: true
    t.index ["batch_id", "engine", "status", "id"], name: "index_batch_rows_on_batch_id_and_engine_and_status_and_id"
    t.index ["batch_id", "status", "dispatch_lease_expires_at"], name: "idx_batch_rows_dispatch_lease"
    t.index ["batch_id", "status", "id"], name: "index_batch_rows_on_batch_id_and_status_and_id"
    t.index ["batch_id"], name: "index_batch_rows_on_batch_id"
    t.index ["serpapi_search_id"], name: "index_batch_rows_on_serpapi_search_id"
  end

  create_table "batches", force: :cascade do |t|
    t.string "public_id", null: false
    t.string "name", null: false
    t.string "status", default: "queued", null: false
    t.string "mode", default: "simulator", null: false
    t.string "idempotency_key"
    t.string "webhook_url"
    t.string "webhook_secret"
    t.integer "sla_processing_seconds", default: 86400, null: false
    t.integer "total_rows", default: 0, null: false
    t.integer "credit_budget_limit"
    t.text "preflight_account_json"
    t.datetime "started_at"
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "owner_id", default: "local_operator", null: false
    t.datetime "completion_notified_at"
    t.index ["idempotency_key"], name: "index_batches_on_idempotency_key", unique: true, where: "idempotency_key IS NOT NULL"
    t.index ["owner_id"], name: "index_batches_on_owner_id"
    t.index ["public_id"], name: "index_batches_on_public_id", unique: true
    t.index ["status"], name: "index_batches_on_status"
  end

  create_table "webhook_deliveries", force: :cascade do |t|
    t.integer "batch_id", null: false
    t.string "event_type", null: false
    t.string "target_url", null: false
    t.text "payload_json", null: false
    t.string "signature_header", null: false
    t.string "status", default: "pending", null: false
    t.integer "attempts", default: 0, null: false
    t.integer "last_http_status"
    t.text "last_error"
    t.datetime "next_retry_at"
    t.datetime "delivered_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "claim_worker_id"
    t.datetime "claim_lease_expires_at"
    t.index ["batch_id", "status", "claim_lease_expires_at"], name: "idx_webhook_deliveries_claim_lease"
    t.index ["batch_id", "status"], name: "index_webhook_deliveries_on_batch_id_and_status"
    t.index ["batch_id"], name: "index_webhook_deliveries_on_batch_id"
  end

  add_foreign_key "audit_events", "batch_rows"
  add_foreign_key "audit_events", "batches"
  add_foreign_key "batch_rows", "batches"
  add_foreign_key "webhook_deliveries", "batches"
end
