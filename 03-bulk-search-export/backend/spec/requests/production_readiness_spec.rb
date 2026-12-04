# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Task 1 Production Readiness", type: :request do
  it "serves DB-verified /health returning 200 when healthy and 503 when DB is unavailable" do
    get "/health"
    expect(response).to have_http_status(:ok)
    body = JSON.parse(response.body)
    expect(body).to include("status" => "ok", "database" => "connected")

    allow(ActiveRecord::Base.connection).to receive(:execute).and_raise(ActiveRecord::StatementInvalid, "db locked")
    get "/health"
    expect(response).to have_http_status(:service_unavailable)
    expect(JSON.parse(response.body)["status"]).to eq("error")
  end

  it "sets defensive security headers on API responses" do
    get "/api/v1/account"
    expect(response).to have_http_status(:ok)
    expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
    expect(response.headers["Referrer-Policy"]).to eq("no-referrer")
    expect(response.headers["Cache-Control"]).to include("no-store")
  end

  it "enforces MAX_CSV_BYTES (413) and MAX_BATCH_ROWS (422) payload limits" do
    orig_bytes = ENV["MAX_CSV_BYTES"]
    orig_rows = ENV["MAX_BATCH_ROWS"]
    ENV["MAX_CSV_BYTES"] = "128"
    ENV["MAX_BATCH_ROWS"] = "2"

    oversized_csv = "row_id,engine,q\n" + ("r1,google,#{'a' * 150}\n")
    post "/api/v1/batches", params: { name: "Too Big CSV", mode: "simulator", csv_content: oversized_csv }, as: :json
    expect(response).to have_http_status(:content_too_large)

    post "/api/v1/batches",
         params: {
           name: "Too Many Rows",
           mode: "simulator",
           rows: [
             { row_id: "r1", engine: "google", q: "one" },
             { row_id: "r2", engine: "google", q: "two" },
             { row_id: "r3", engine: "google", q: "three" }
           ]
         },
         as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(JSON.parse(response.body)["message"]).to include("MAX_BATCH_ROWS")
  ensure
    ENV["MAX_CSV_BYTES"] = orig_bytes
    ENV["MAX_BATCH_ROWS"] = orig_rows
  end

  it "supports PUBLIC_SIMULATOR_DEMO=true for hosted simulator demos while still locking live mode behind auth" do
    orig_demo = ENV["PUBLIC_SIMULATOR_DEMO"]
    orig_tok = ENV["BULK_API_TOKEN"]
    ENV["PUBLIC_SIMULATOR_DEMO"] = "true"
    ENV["BULK_API_TOKEN"] = "prod_secret_tok"

    # Unauthenticated simulator works in public demo mode
    get "/api/v1/account?mode=simulator"
    expect(response).to have_http_status(:ok)

    # Unauthenticated live mode is STILL blocked even if caller supplies a key
    get "/api/v1/account?mode=live", headers: { "X-SerpApi-Key" => "some_key" }
    expect(response).to have_http_status(:unauthorized)
  ensure
    ENV["PUBLIC_SIMULATOR_DEMO"] = orig_demo
    ENV["BULK_API_TOKEN"] = orig_tok
  end

  it "supports async=true batch execution returning 202 Accepted and completing in the background" do
    post "/api/v1/batches",
         params: {
           name: "Async Run Batch",
           mode: "simulator",
           rows: [{ row_id: "a1", engine: "google", q: "async test" }]
         },
         as: :json
    expect(response).to have_http_status(:created)
    batch_id = JSON.parse(response.body).dig("batch", "id")

    post "/api/v1/batches/#{batch_id}/run?async=true", as: :json
    expect(response).to have_http_status(:accepted)
    body = JSON.parse(response.body)
    expect(body["accepted"]).to be(true)
    expect(body["async"]).to be(true)

    # Wait briefly for background thread to finish cleanly
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
    batch = Batch.find_by!(public_id: batch_id)
    while batch.reload.status != "completed" && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      sleep 0.05
    end
    expect(batch.reload.status).to eq("completed")
    expect(batch.batch_rows.first.status).to eq("succeeded")
  end

  describe "SPA static entry point, deep-link fallback, caching, and API routing" do
    let(:public_dir) { Rails.public_path }
    let(:index_path) { public_dir.join("index.html") }
    let(:assets_dir) { public_dir.join("assets") }
    let(:asset_path) { assets_dir.join("index-XyZ98765.js") }
    let(:spa_html) do
      '<!doctype html><html lang="en"><head><script type="module" src="/assets/index-XyZ98765.js"></script></head><body><div id="root"></div></body></html>'
    end

    around do |example|
      prior_index = File.exist?(index_path) ? File.binread(index_path) : nil
      prior_asset = File.exist?(asset_path) ? File.binread(asset_path) : nil
      assets_existed = Dir.exist?(assets_dir)

      FileUtils.mkdir_p(assets_dir)
      File.binwrite(index_path, spa_html)
      File.binwrite(asset_path, "console.log('bulk-spa-bundle');")

      example.run
    ensure
      if prior_index
        File.binwrite(index_path, prior_index)
      else
        FileUtils.rm_f(index_path)
      end

      if prior_asset
        File.binwrite(asset_path, prior_asset)
      else
        FileUtils.rm_f(asset_path)
      end

      FileUtils.rmdir(assets_dir) if !assets_existed && Dir.exist?(assets_dir) && Dir.empty?(assets_dir)
    end

    it "serves actual SPA HTML with revalidation headers on static / and controller deep-link fallbacks, and immutable caching only on fingerprinted assets" do
      # Static "/" served by ActionDispatch::Static
      get "/"
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("text/html")
      expect(response.body).to include('<div id="root"></div>')
      expect(response.body).to include("/assets/index-XyZ98765.js")
      expect(response.headers["Cache-Control"]).to eq("no-cache")
      expect(response.headers["Cache-Control"]).not_to include("immutable")

      # Direct frontend deep link served by SpaController#index fallback
      get "/batches/batch_deep_link_123/exports"
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("text/html")
      expect(response.body).to include('<div id="root"></div>')
      expect(response.body).to include("/assets/index-XyZ98765.js")
      expect(response.headers["Cache-Control"]).to eq("no-cache")
      expect(response.headers["Cache-Control"]).not_to include("immutable")
      expect(response.headers["ETag"]).to be_present

      # Conditional revalidation returns 304 Not Modified on matching ETag
      get "/batches/batch_deep_link_123/exports", headers: { "If-None-Match" => response.headers["ETag"] }
      expect(response).to have_http_status(:not_modified)

      # Fingerprinted asset gets immutable long-term caching
      get "/assets/index-XyZ98765.js"
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("bulk-spa-bundle")
      expect(response.headers["Cache-Control"]).to eq("public, max-age=31536000, immutable")
    end

    it "keeps /health and /api handlers working and returns JSON 404 (never SPA HTML) for unknown API routes" do
      get "/health"
      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)).to include("status" => "ok", "database" => "connected")

      get "/api/v1/account"
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("application/json")

      get "/api/v1/does_not_exist"
      expect(response).to have_http_status(:not_found)
      expect(response.media_type).to eq("application/json")
      expect(response.body).not_to include('<div id="root">')
      expect(JSON.parse(response.body)["error"]).to eq("not_found")

      get "/api"
      expect(response).to have_http_status(:not_found)
      expect(response.media_type).to eq("application/json")
      expect(response.body).not_to include('<div id="root">')

      get "/assets/missing-999999.js"
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include('<div id="root">')
    end
  end
end
