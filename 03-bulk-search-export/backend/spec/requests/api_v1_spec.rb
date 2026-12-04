# frozen_string_literal: true

require "rails_helper"

RSpec.describe "API v1 Bulk Search & Export", type: :request do
  it "creates a CSV batch, simulates crash recovery with 0 duplicate submissions, filters rows, resolves needs_review, and streams exports" do
    csv = <<~CSV
      row_id,engine,q,location
      cust_1,google,best pizza,Austin Texas
      cust_2,google_maps,coffee shop,Seattle Washington
      cust_3,google_shopping,mechanical keyboard,Denver Colorado
      cust_4,google,plumber,Chicago Illinois
    CSV

    post "/api/v1/batches",
         params: {
           name: "Agency CSV Batch",
           mode: "simulator",
           csv_content: csv,
           fault_profile: {
             pre_id_disconnect_rows: ["cust_4"]
           }
         },
         headers: { "Idempotency-Key" => "agency-csv-001" },
         as: :json

    expect(response).to have_http_status(:created)
    body = JSON.parse(response.body)
    batch_id = body.dig("batch", "id")
    expect(body["created"]).to be(true)

    # Duplicate POST with same Idempotency-Key returns existing batch without duplicating rows
    post "/api/v1/batches",
         params: { name: "Agency CSV Batch", mode: "simulator", csv_content: csv },
         headers: { "Idempotency-Key" => "agency-csv-001" },
         as: :json
    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)["created"]).to be(false)

    # Simulate crash immediately after persisting cust_2 search_id + automatic Archive recovery
    post "/api/v1/batches/#{batch_id}/simulate_crash_recovery",
         params: { crash_row_id: "cust_2" },
         as: :json
    expect(response).to have_http_status(:ok)
    crash_body = JSON.parse(response.body)
    expect(crash_body["crash_triggered"]).to be(true)
    expect(crash_body["upstream_submissions_for_crashed_row"]).to eq(1)
    expect(crash_body.dig("batch", "counts", "succeeded")).to eq(3)
    expect(crash_body.dig("batch", "counts", "needs_review")).to eq(1)

    # Filter rows by status=needs_review (#125)
    get "/api/v1/batches/#{batch_id}/rows", params: { status: "needs_review" }
    expect(response).to have_http_status(:ok)
    rows_body = JSON.parse(response.body)
    expect(rows_body["rows"].map { |r| r["caller_row_id"] }).to eq(["cust_4"])

    # Operator resolves cust_4 explicitly
    post "/api/v1/batches/#{batch_id}/rows/cust_4/resolve",
         params: { resolution_action: "mark_failed", reason: "Confirmed unbilled in dashboard" },
         as: :json
    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body).dig("row", "status")).to eq("failed")

    # Stream CSV export and verify all 4 caller_row_ids preserved
    get "/api/v1/batches/#{batch_id}/export", params: { format: "csv" }
    expect(response).to have_http_status(:ok)
    expect(response.headers["Content-Type"]).to include("text/csv")
    expect(response.body).to include("cust_1", "cust_2", "cust_3", "cust_4")

    # Audit events present
    get "/api/v1/batches/#{batch_id}/audit_events"
    expect(response).to have_http_status(:ok)
    event_types = JSON.parse(response.body)["audit_events"].map { |e| e["event_type"] }
    expect(event_types).to include("preflight_checked", "row_crash_recovered", "row_pre_id_disconnect_quarantined", "row_operator_resolved")
  end
end
