# frozen_string_literal: true

require "json"
require "socket"
require "rails_helper"

RSpec.describe "Menu Channel, Branch Street Matching, and Individual Stale Variant Regressions", type: :request do
  let(:place) do
    {
      "google_place_id" => "ChIJchannelTest001",
      "name" => "Osteria Grove",
      "address" => "100 North Lamar Boulevard, Austin, TX 78701",
      "phone" => "(512) 555-0199",
      "website" => "https://osteriagrove.example.com",
      "lat" => 30.2672,
      "lng" => -97.7431
    }
  end

  describe "1. Branch street matching precision" do
    it "rejects same-brand branches sharing a street number and partial street token or differing in direction/suffix" do
      base_lamar = { "name" => "Sweetgreen", "address" => "100 North Lamar Blvd, Austin, TX 78701" }
      south_lamar = { "name" => "Sweetgreen", "address" => "100 South Lamar Blvd, Austin, TX 78701" }

      base_park = { "name" => "Sweetgreen", "address" => "100 Park Plaza, Austin, TX 78701" }
      park_ridge = { "name" => "Sweetgreen", "address" => "100 Park Ridge Blvd, Austin, TX 78701" }

      base_oak = { "name" => "Sweetgreen", "address" => "100 Oak Hill St, Austin, TX 78701" }
      oak_creek = { "name" => "Sweetgreen", "address" => "100 Oak Creek St, Austin, TX 78701" }
      oak_hill_ave = { "name" => "Sweetgreen", "address" => "100 Oak Hill Ave, Austin, TX 78701" }

      expect(Reconciliation::EntityMatcher.match(base_lamar, south_lamar).matched).to be(false)
      expect(Reconciliation::EntityMatcher.match(base_park, park_ridge).matched).to be(false)
      expect(Reconciliation::EntityMatcher.match(base_oak, oak_creek).matched).to be(false)
      expect(Reconciliation::EntityMatcher.match(base_oak, oak_hill_ave).matched).to be(false)
    end

    it "preserves legitimate matches with equivalent street abbreviations, directions, and suffixes" do
      a1 = { "name" => "Osteria Grove", "address" => "100 North Lamar Boulevard, Austin, TX 78701" }
      b1 = { "name" => "Osteria Grove", "address" => "100 N. Lamar Blvd., Austin, TX 78701" }

      a2 = { "name" => "Junior's Restaurant & Bakery", "address" => "386 Flatbush Avenue Extension, Brooklyn, NY 11201" }
      b2 = { "name" => "Junior's Restaurant & Bakery", "address" => "386 Flatbush Ave Ext, Brooklyn, NY 11201" }

      a3 = { "name" => "Via Carota", "address" => "51 Grove Street, New York, NY 10014" }
      b3 = { "name" => "Via Carota", "address" => "51 Grove St, New York, NY 10014" }

      expect(Reconciliation::EntityMatcher.match(a1, b1).matched).to be(true)
      expect(Reconciliation::EntityMatcher.match(a2, b2).matched).to be(true)
      expect(Reconciliation::EntityMatcher.match(a3, b3).matched).to be(true)
    end
  end

  describe "2. Individual stale variant preservation within the same price context" do
    it "preserves a missing variant as stale with its provenance while keeping refreshed variants current" do
      v1_time = Time.utc(2026, 12, 4, 12, 0, 0)
      v2_time = Time.utc(2026, 12, 4, 13, 0, 0)

      v1_payloads = [
        {
          "source" => "first_party_extract",
          "source_url" => "https://osteriagrove.example.com/wine",
          "price_context" => "dine_in",
          "candidate_identity" => place.merge("official_domain_match" => true),
          "menus" => [
            {
              "name" => "Wine List",
              "categories" => [
                {
                  "name" => "Reds",
                  "items" => [
                    {
                      "name" => "Barolo",
                      "price" => 22.0,
                      "price_text" => "$22 / $32 / $84",
                      "variants" => [
                        { "label" => "Glass", "price" => 22.0, "price_text" => "$22" },
                        { "label" => "Quartino", "price" => 32.0, "price_text" => "$32" },
                        { "label" => "Bottle", "price" => 84.0, "price_text" => "$84" }
                      ]
                    }
                  ]
                }
              ]
            }
          ]
        }
      ]

      v1 = Reconciliation::MenuReconciler.new(place: place, source_payloads: v1_payloads, refreshed_at: v1_time).reconcile

      # Partial refresh returns Glass ($23) and Bottle ($86), omitting Quartino!
      v2_payloads = [
        {
          "source" => "first_party_extract",
          "source_url" => "https://osteriagrove.example.com/wine",
          "price_context" => "dine_in",
          "candidate_identity" => place.merge("official_domain_match" => true),
          "menus" => [
            {
              "name" => "Wine List",
              "categories" => [
                {
                  "name" => "Reds",
                  "items" => [
                    {
                      "name" => "Barolo",
                      "price" => 23.0,
                      "price_text" => "$23 / $86",
                      "variants" => [
                        { "label" => "Glass", "price" => 23.0, "price_text" => "$23" },
                        { "label" => "Bottle", "price" => 86.0, "price_text" => "$86" }
                      ]
                    }
                  ]
                }
              ]
            }
          ]
        }
      ]

      v2 = Reconciliation::MenuReconciler.new(
        place: place,
        source_payloads: v2_payloads,
        previous_snapshot: v1,
        partial_refresh: true,
        refreshed_at: v2_time
      ).reconcile

      barolo = v2["menus"].first["categories"].first["items"].first
      dine_in_variants = barolo.dig("variants_by_context", "dine_in")

      glass = dine_in_variants.find { |v| v["label"] == "Glass" }
      bottle = dine_in_variants.find { |v| v["label"] == "Bottle" }
      quartino = dine_in_variants.find { |v| v["label"] == "Quartino" }

      expect(glass).to include("price" => 23.0, "freshness" => "fresh")
      expect(bottle).to include("price" => 86.0, "freshness" => "fresh")
      expect(quartino).to include("price" => 32.0, "freshness" => "stale")
      expect(quartino["provenance"]).to include("source" => "first_party_extract", "observed_at" => v1_time.iso8601)
      expect(barolo["variants"].map { |v| v["label"] }).to match_array(%w[Glass Bottle Quartino])
      expect(v2.dig("refresh_metadata", "stale_variants_preserved")).to eq(1)
    end
  end

  describe "3. DoorDash ordering channel preservation through place_id -> Order Providers -> DoorDash -> reconciled menu" do
    class ChannelUpstreamServer
      attr_reader :port, :fetched_store_ids

      def initialize(mode:)
        @mode = mode
        @mutex = Mutex.new
        @fetched_store_ids = []
        @server = TCPServer.new("127.0.0.1", 0)
        @port = @server.addr[1]
        @running = true
        @thread = Thread.new { serve_loop }
      end

      def search_url
        "http://127.0.0.1:#{@port}/search.json"
      end

      def stop
        @running = false
        @server.close unless @server.closed?
        @thread.join(2)
      rescue IOError
        nil
      end

      private

      def serve_loop
        while @running
          sock = begin
            @server.accept
          rescue IOError, Errno::EBADF
            break
          end
          Thread.new(sock) { |s| handle(s) }
        end
      end

      def handle(socket)
        req_line = socket.gets
        return unless req_line

        while (line = socket.gets)
          break if line == "\r\n" || line == "\n"
        end

        _m, target, _v = req_line.split(" ", 3)
        uri = URI.parse("http://127.0.0.1#{target}")
        params = uri.query ? URI.decode_www_form(uri.query).to_h : {}

        payload = case params["engine"]
                  when "google_maps"
                    {
                      "place_results" => {
                        "title" => "Junior's Restaurant & Bakery",
                        "provider_id" => "/g/11fj9g3q0r",
                        "address" => "386 Flatbush Ave Ext, Brooklyn, NY 11201",
                        "phone" => "(718) 852-5257",
                        "gps_coordinates" => { "latitude" => 40.6901, "longitude" => -73.9818 }
                      }
                    }
                  when "google_maps_order_providers"
                    case @mode
                    when :pickup_only
                      {
                        "pickup_providers" => [
                          { "name" => "DoorDash", "link" => "https://www.doordash.com/store/juniors-pickup-145566/" }
                        ],
                        "delivery_providers" => []
                      }
                    when :delivery_only
                      {
                        "pickup_providers" => [],
                        "delivery_providers" => [
                          { "name" => "DoorDash", "link" => "https://www.doordash.com/store/juniors-delivery-145565/" }
                        ]
                      }
                    when :both_channels, :delivery_503_pickup_ok
                      {
                        "pickup_providers" => [
                          { "name" => "DoorDash", "link" => "https://www.doordash.com/store/juniors-pickup-145566/" }
                        ],
                        "delivery_providers" => [
                          { "name" => "DoorDash", "link" => "https://www.doordash.com/store/juniors-delivery-145565/" }
                        ]
                      }
                    when :unknown_channel
                      {
                        "order_providers" => [
                          { "name" => "DoorDash", "link" => "https://www.doordash.com/store/juniors-unknown-145567/" }
                        ]
                      }
                    end
                  when "doordash_store"
                    @mutex.synchronize { @fetched_store_ids << params["store_id"] }
                    if @mode == :delivery_503_pickup_ok && params["store_id"] == "145565"
                      err_body = { "error" => "DoorDash delivery store unavailable for api_key=#{params['api_key']}" }.to_json
                      socket.write("HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nContent-Length: #{err_body.bytesize}\r\nConnection: close\r\n\r\n#{err_body}")
                      socket.flush
                      return
                    end

                    fixture_path = File.expand_path("../../../../fixtures/serpapi_doordash_store_documented.json", __dir__)
                    doc = JSON.parse(File.read(fixture_path))
                    if params["store_id"] == "145566"
                      # Pickup store has lower pickup price ($22.50 vs $26.50 delivery)
                      doc["place_results"]["menu_sections"][0]["menu_items"][0]["price"] = "$22.50"
                      doc["place_results"]["menu_sections"][0]["menu_items"][0]["extracted_price"] = 22.5
                    elsif params["store_id"] == "145567"
                      doc["place_results"]["menu_sections"][0]["menu_items"][0]["price"] = "$24.00"
                      doc["place_results"]["menu_sections"][0]["menu_items"][0]["extracted_price"] = 24.0
                    end
                    doc
                  else
                    { "organic_results" => [] }
                  end

        body = payload.to_json
        socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        socket.flush
      ensure
        socket.close unless socket.closed?
      end
    end

    around do |example|
      orig_base = ENV["SERPAPI_BASE_URL"]
      orig_tok = ENV["MENU_API_TOKEN"]
      ENV["MENU_API_TOKEN"] = "channel_op_tok"
      example.run
    ensure
      ENV["SERPAPI_BASE_URL"] = orig_base
      ENV["MENU_API_TOKEN"] = orig_tok
    end

    def fetch_live_for(mode)
      upstream = ChannelUpstreamServer.new(mode: mode)
      ENV["SERPAPI_BASE_URL"] = upstream.search_url
      get "/api/v1/menus/ChIJchannel_#{mode}?mode=live",
          headers: { "Authorization" => "Bearer channel_op_tok", "X-SerpApi-Key" => "dummy_channel_key" }
      expect(response).to have_http_status(:ok)
      JSON.parse(response.body)["canonical_menu"]
    ensure
      upstream&.stop
    end

    it "labels pickup-only DoorDash as pickup_doordash, delivery-only as delivery_doordash, keeps both separate, and labels untyped providers as unknown_doordash" do
      # 1. Pickup-only
      pickup_menu = fetch_live_for(:pickup_only)
      p_item = pickup_menu["menus"].first["categories"].first["items"].first
      expect(p_item["prices_by_context"].keys).to eq(["pickup_doordash"])
      expect(p_item.dig("prices_by_context", "pickup_doordash", "price")).to eq(22.5)
      expect(p_item["prices_by_context"]).not_to have_key("delivery_doordash")

      # 2. Delivery-only
      delivery_menu = fetch_live_for(:delivery_only)
      d_item = delivery_menu["menus"].first["categories"].first["items"].first
      expect(d_item["prices_by_context"].keys).to eq(["delivery_doordash"])
      expect(d_item.dig("prices_by_context", "delivery_doordash", "price")).to eq(26.5)

      # 3. Both channels -> BOTH verified prices preserved separately!
      both_menu = fetch_live_for(:both_channels)
      b_item = both_menu["menus"].first["categories"].first["items"].first
      expect(b_item["prices_by_context"].keys).to match_array(%w[delivery_doordash pickup_doordash])
      expect(b_item.dig("prices_by_context", "delivery_doordash", "price")).to eq(26.5)
      expect(b_item.dig("prices_by_context", "pickup_doordash", "price")).to eq(22.5)

      # 4. Unknown channel -> explicitly represented as unknown_doordash (NOT delivery_doordash!)
      unknown_menu = fetch_live_for(:unknown_channel)
      u_item = unknown_menu["menus"].first["categories"].first["items"].first
      expect(u_item["prices_by_context"].keys).to eq(["unknown_doordash"])
      expect(u_item.dig("prices_by_context", "unknown_doordash", "price")).to eq(24.0)
      expect(u_item["prices_by_context"]).not_to have_key("delivery_doordash")
    end

    it "isolates a 503 failure on the delivery DoorDash target so the subsequent pickup target still succeeds and prior delivery stays stale" do
      MenuSnapshot.delete_all
      place_id = "ChIJchannel_isolated_failure"

      # Step 1: Initial live fetch succeeds for BOTH delivery ($26.50) and pickup ($22.50)
      up_ok = ChannelUpstreamServer.new(mode: :both_channels)
      ENV["SERPAPI_BASE_URL"] = up_ok.search_url
      get "/api/v1/menus/#{place_id}?mode=live",
          headers: { "Authorization" => "Bearer channel_op_tok", "X-SerpApi-Key" => "dummy_secret_isolated_999" }
      expect(response).to have_http_status(:ok)
      up_ok.stop

      # Step 2: Delivery target (first) returns HTTP 503 while pickup target (second) succeeds!
      up_partial = ChannelUpstreamServer.new(mode: :delivery_503_pickup_ok)
      ENV["SERPAPI_BASE_URL"] = up_partial.search_url
      get "/api/v1/menus/#{place_id}?mode=live",
          headers: { "Authorization" => "Bearer channel_op_tok", "X-SerpApi-Key" => "dummy_secret_isolated_999" }
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("dummy_secret_isolated_999")

      canonical = JSON.parse(response.body)["canonical_menu"]

      # Both DoorDash targets were attempted (pickup was NOT skipped after delivery 503!)
      expect(up_partial.fetched_store_ids).to eq(%w[145565 145566])

      # Delivery failure reported separately with its channel and sanitized error
      expect(canonical["failed_sources"]).to include(
        a_hash_including(
          "source" => "doordash_store",
          "channel" => "delivery",
          "price_context" => "delivery_doordash",
          "error" => a_string_including("503")
        )
      )

      # Pickup returned fresh; prior verified delivery preserved as stale!
      pastrami = canonical["menus"].first["categories"].first["items"].first
      expect(pastrami.dig("prices_by_context", "pickup_doordash")).to include(
        "price" => 22.5,
        "freshness" => "fresh"
      )
      expect(pastrami.dig("prices_by_context", "delivery_doordash")).to include(
        "price" => 26.5,
        "freshness" => "stale"
      )
      expect(canonical.dig("refresh_metadata", "partial_refresh")).to be(true)
    ensure
      up_ok&.stop
      up_partial&.stop
    end
  end
end
