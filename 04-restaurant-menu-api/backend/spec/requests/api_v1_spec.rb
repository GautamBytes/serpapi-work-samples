# frozen_string_literal: true

require "rails_helper"

RSpec.describe "API v1 Native Restaurant Menu API", type: :request do
  it "serves Via Carota canonical + #1771 schema, preserves stale items on partial refresh, parses raw KG HTML, and serves the 28-restaurant benchmark" do
    get "/api/v1/places"
    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)["places"].size).to eq(28)

    # Fetch Via Carota
    get "/api/v1/menus/ChIJ56aP6JVZwokR5z7-kL9w9vE"
    expect(response).to have_http_status(:ok)
    body = JSON.parse(response.body)
    expect(body.dig("canonical_menu", "rejected_sources").size).to eq(1)
    expect(body.dig("canonical_menu", "delivery_markup_summary", "paired_items")).to eq(4)
    expect(MenuSnapshot.find_by(google_place_id: "ChIJ56aP6JVZwokR5z7-kL9w9vE")).to be_present

    # Trigger partial refresh outage -> unseen items preserved as stale, first item price change tracked with provenance
    post "/api/v1/menus/ChIJ56aP6JVZwokR5z7-kL9w9vE/refresh"
    expect(response).to have_http_status(:ok)
    refreshed = JSON.parse(response.body)["canonical_menu"]
    expect(refreshed.dig("refresh_metadata", "partial_refresh")).to be(true)
    expect(refreshed.dig("refresh_metadata", "stale_items_preserved")).to be > 100
    expect(refreshed.dig("refresh_metadata", "price_changes").size).to eq(1)

    # Interactive Layer A KG HTML parser endpoint
    kg_html = File.read(File.expand_path("../../../fixtures/kg_menus/02_multiple_menus.html", __dir__))
    post "/api/v1/menus/parse_kg_html", params: { html: kg_html }, as: :json
    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body).dig("parsed", "menu_status")).to eq("multiple_menus")

    # 28-restaurant benchmark endpoint
    get "/api/v1/benchmark"
    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body).dig("summary", "cases_passed")).to eq(28)
  end
end
