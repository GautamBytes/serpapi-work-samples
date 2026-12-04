# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Menu API Security, Input Bounds, and Snapshot Isolation", type: :request do
  it "rejects query-string api_key and token parameters with 400 Bad Request" do
    get "/api/v1/menus/ChIJ56aP6JVZwokR5z7-kL9w9vE?api_key=leaked_secret"
    expect(response).to have_http_status(:bad_request)
    expect(JSON.parse(response.body)["error"]).to eq("credentials_in_query_forbidden")

    get "/api/v1/menus/ChIJ56aP6JVZwokR5z7-kL9w9vE?token=leaked_tok"
    expect(response).to have_http_status(:bad_request)
  end

  it "protects credit-consuming mode=live routes from unauthenticated callers" do
    orig_key = ENV["SERPAPI_API_KEY"]
    orig_tok = ENV["MENU_API_TOKEN"]
    ENV["SERPAPI_API_KEY"] = "server_paid_key"
    ENV["MENU_API_TOKEN"] = "menu_operator_secret"

    # Anonymous call to live route MUST be rejected (cannot burn server credits)
    get "/api/v1/menus/ChIJ56aP6JVZwokR5z7-kL9w9vE?mode=live"
    expect(response).to have_http_status(:unauthorized)

    # Wrong bearer token MUST be rejected
    get "/api/v1/menus/ChIJ56aP6JVZwokR5z7-kL9w9vE?mode=live",
        headers: { "Authorization" => "Bearer wrong_token" }
    expect(response).to have_http_status(:unauthorized)
  ensure
    ENV["SERPAPI_API_KEY"] = orig_key
    ENV["MENU_API_TOKEN"] = orig_tok
  end

  it "rejects oversized HTML payloads on parse_kg_html with 413 Payload Too Large" do
    oversized = "<div>#{'A' * (600 * 1024)}</div>"
    post "/api/v1/menus/parse_kg_html", params: { html: oversized }, as: :json
    expect(response.status).to eq(413)
    expect(JSON.parse(response.body)["error"]).to eq("payload_too_large")
  end

  it "isolates fixture snapshots from live-mode snapshots for the same google_place_id" do
    place_id = "ChIJ56aP6JVZwokR5z7-kL9w9vE"
    MenuSnapshot.delete_all

    # Seed a live-mode snapshot
    MenuSnapshot.create!(
      google_place_id: place_id,
      mode: "live",
      restaurant_name: "Via Carota Live",
      menu_status: "single_menu",
      version: 1,
      canonical_json: { "google_place_id" => place_id, "menus" => [{ "name" => "Live Dinner", "categories" => [] }] }.to_json,
      refreshed_at: Time.current
    )

    # Fetching fixture mode MUST NOT overwrite the live-mode snapshot
    get "/api/v1/menus/#{place_id}?mode=fixture"
    expect(response).to have_http_status(:ok)

    live_snap = MenuSnapshot.find_by!(google_place_id: place_id, mode: "live")
    fixture_snap = MenuSnapshot.find_by!(google_place_id: place_id, mode: "fixture")
    expect(live_snap.restaurant_name).to eq("Via Carota Live")
    expect(fixture_snap.restaurant_name).to eq("Via Carota")
    expect(MenuSnapshot.where(google_place_id: place_id).count).to eq(2)
  end
end
