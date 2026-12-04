# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Task 2 Production Readiness", type: :request do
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
    get "/api/v1/places"
    expect(response).to have_http_status(:ok)
    expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
    expect(response.headers["Referrer-Policy"]).to eq("no-referrer")
    expect(response.headers["Cache-Control"]).to include("no-store")
  end

  it "enforces Rails.cache-backed rate limiting (429) on credit-consuming mode=live routes" do
    orig_tok = ENV["MENU_API_TOKEN"]
    orig_limit = ENV["LIVE_RATE_LIMIT_PER_MINUTE"]
    ENV["MENU_API_TOKEN"] = "rate_limit_op_tok"
    ENV["LIVE_RATE_LIMIT_PER_MINUTE"] = "2"
    Rails.cache.clear

    fake_client = instance_double(SerpApi::MenuSourcesClient)
    allow(SerpApi::MenuSourcesClient).to receive(:new).and_return(fake_client)
    allow(fake_client).to receive(:fetch_all_for_place_id).and_return(
      place: { "google_place_id" => "ChIJrate001", "name" => "Rate Test" },
      source_payloads: [],
      failed_sources: []
    )

    headers = { "Authorization" => "Bearer rate_limit_op_tok", "X-SerpApi-Key" => "dummy_key" }
    2.times do
      get "/api/v1/menus/ChIJrate001?mode=live", headers: headers
      expect(response).to have_http_status(:ok)
    end

    # 3rd call within the same minute window MUST return 429 Too Many Requests
    get "/api/v1/menus/ChIJrate001?mode=live", headers: headers
    expect(response).to have_http_status(:too_many_requests)
    expect(JSON.parse(response.body)["error"]).to eq("rate_limited")
  ensure
    ENV["MENU_API_TOKEN"] = orig_tok
    ENV["LIVE_RATE_LIMIT_PER_MINUTE"] = orig_limit
    Rails.cache.clear
  end

  describe "SPA static entry point, deep-link fallback, caching, and API routing" do
    let(:public_dir) { Rails.public_path }
    let(:index_path) { public_dir.join("index.html") }
    let(:assets_dir) { public_dir.join("assets") }
    let(:asset_path) { assets_dir.join("index-AbC12345.js") }
    let(:spa_html) do
      '<!doctype html><html lang="en"><head><script type="module" src="/assets/index-AbC12345.js"></script></head><body><div id="root"></div></body></html>'
    end

    around do |example|
      prior_index = File.exist?(index_path) ? File.binread(index_path) : nil
      prior_asset = File.exist?(asset_path) ? File.binread(asset_path) : nil
      assets_existed = Dir.exist?(assets_dir)

      FileUtils.mkdir_p(assets_dir)
      File.binwrite(index_path, spa_html)
      File.binwrite(asset_path, "console.log('menu-spa-bundle');")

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
      expect(response.body).to include("/assets/index-AbC12345.js")
      expect(response.headers["Cache-Control"]).to eq("no-cache")
      expect(response.headers["Cache-Control"]).not_to include("immutable")

      # Direct frontend deep link served by SpaController#index fallback
      get "/places/ChIJ56aP6JVZwokR5z7-kL9w9vE/compare"
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("text/html")
      expect(response.body).to include('<div id="root"></div>')
      expect(response.body).to include("/assets/index-AbC12345.js")
      expect(response.headers["Cache-Control"]).to eq("no-cache")
      expect(response.headers["Cache-Control"]).not_to include("immutable")
      expect(response.headers["ETag"]).to be_present

      # Conditional revalidation returns 304 Not Modified on matching ETag
      get "/places/ChIJ56aP6JVZwokR5z7-kL9w9vE/compare", headers: { "If-None-Match" => response.headers["ETag"] }
      expect(response).to have_http_status(:not_modified)

      # Fingerprinted asset gets immutable long-term caching
      get "/assets/index-AbC12345.js"
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("menu-spa-bundle")
      expect(response.headers["Cache-Control"]).to eq("public, max-age=31536000, immutable")
    end

    it "keeps /health and /api handlers working and returns JSON 404 (never SPA HTML) for unknown API routes" do
      get "/health"
      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)).to include("status" => "ok", "database" => "connected")

      get "/api/v1/places"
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
