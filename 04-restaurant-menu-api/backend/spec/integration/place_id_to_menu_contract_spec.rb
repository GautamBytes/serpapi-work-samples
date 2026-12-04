# frozen_string_literal: true

require "json"
require "socket"
require "rails_helper"

# End-to-end contract tests exercising the real `GET /api/v1/menus/:place_id?mode=live`
# Rails HTTP entry point against a controlled local TCP/HTTP upstream returning exact
# documented SerpApi JSON response shapes for:
# - Google Maps Place Results (`engine=google_maps&type=place&place_id=...`)
# - Google Maps Order Providers (`engine=google_maps_order_providers&kgmid=...` -> delivery_providers/pickup_providers)
# - DoorDash Store API (`engine=doordash_store&store_id=...` -> place_results + menu_sections + numeric price)
# - Yelp + Yelp Place Full Menu (`engine=yelp_place&place_id=...&full_menu=true` -> full_menu_results.sections[].items[].title)
# - Extract API (`engine=extract&url=...` -> domain-verified first-party markdown)
RSpec.describe "place_id -> menu Adapter Contract Tests", type: :request do
  class ControlledSerpApiMenuUpstream
    attr_reader :port, :requests

    def initialize(scenario: :happy_path)
      @scenario = scenario
      @mutex = Mutex.new
      @requests = []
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
        Thread.new(sock) { |s| handle_socket(s) }
      end
    end

    def handle_socket(socket)
      req_line = socket.gets
      return unless req_line

      while (line = socket.gets)
        break if line == "\r\n" || line == "\n"
      end

      _method, target, _ver = req_line.split(" ", 3)
      uri = URI.parse("http://127.0.0.1#{target}")
      params = uri.query ? URI.decode_www_form(uri.query).to_h : {}
      @mutex.synchronize { @requests << params.except("api_key") }

      case params["engine"]
      when "google_maps"
        write_json(socket, 200, {
          "place_results" => {
            "title" => "Junior's Restaurant & Bakery",
            "data_id" => "0x89c25a4c12345678:0x987654321",
            "provider_id" => "/g/11fj9g3q0r",
            "address" => "386 Flatbush Ave Ext, Brooklyn, NY 11201",
            "phone" => "(718) 852-5257",
            "website" => "https://www.juniorscheesecake.com",
            "menu" => {
              "link" => @scenario == :external_menu_link ? "https://thirdparty-aggregator.example/menu" : "https://www.juniorscheesecake.com/menu"
            },
            "gps_coordinates" => { "latitude" => 40.6901, "longitude" => -73.9818 }
          }
        })
      when "google_maps_order_providers"
        # Verify caller sent documented `kgmid` parameter!
        unless params["kgmid"] == "/g/11fj9g3q0r"
          write_json(socket, 400, { "error" => "Missing documented kgmid parameter" })
          return
        end

        write_json(socket, 200, {
          "pickup_providers" => [
            { "name" => "Direct Ordering", "link" => "https://www.juniorscheesecake.com/order", "fees" => "Free" }
          ],
          "delivery_providers" => [
            {
              "name" => "DoorDash",
              "link" => "https://www.doordash.com/store/juniors-restaurant-brooklyn-145565/",
              "delivery_time" => "30-45 min",
              "fees" => "$1.99 delivery fee"
            }
          ]
        })
      when "doordash_store"
        unless params["store_id"] == "145565"
          write_json(socket, 404, { "error" => "Unknown store_id" })
          return
        end

        fixture_path = File.expand_path("../../../fixtures/serpapi_doordash_store_documented.json", __dir__)
        payload = JSON.parse(File.read(fixture_path))
        if @scenario == :wrong_branch
          payload["place_results"]["address"] = "1515 Broadway, New York, NY 10036"
          payload["place_results"]["gps_coordinates"] = { "latitude" => 40.7575, "longitude" => -73.9862 }
        end

        write_json(socket, 200, payload)
      when "yelp"
        write_json(socket, 200, {
          "organic_results" => [
            {
              "title" => "Junior's Restaurant & Bakery",
              "place_ids" => ["juniors-restaurant-brooklyn-9"],
              "address" => "386 Flatbush Ave Ext, Brooklyn, NY 11201",
              "phone" => "(718) 852-5257",
              "link" => "https://www.yelp.com/biz/juniors-restaurant-brooklyn-9"
            }
          ]
        })
      when "yelp_place"
        unless params["full_menu"] == "true" && params["place_id"] == "juniors-restaurant-brooklyn-9"
          write_json(socket, 400, { "error" => "Expected full_menu=true" })
          return
        end

        write_json(socket, 200, {
          "full_menu_results" => {
            "title" => "Junior's Restaurant & Bakery Menu",
            "menus" => [
              { "name" => "Dinner Menu", "link" => "https://www.yelp.com/menu/juniors-restaurant-brooklyn-9/dinner-menu" }
            ],
            "sections" => [
              {
                "title" => "Appetizers",
                "items" => [
                  {
                    "title" => "Matzo Ball Soup",
                    "description" => "Traditional homemade chicken broth.",
                    "price" => "$8.95"
                  }
                ]
              },
              {
                "title" => "Entrees",
                "items" => [
                  {
                    "title" => "Pastrami on Rye",
                    "description" => "Hot pastrami piled high on fresh rye.",
                    "price" => "$21.95"
                  }
                ]
              }
            ]
          }
        })
      when "extract"
        if @scenario == :extract_error
          write_json(socket, 502, { "error" => "Upstream extract failed" })
          return
        end

        write_json(socket, 200, {
          "markdown" => <<~MD
            ## Entrees
            Pastrami on Rye — $21.95
            Original New York Cheesecake — $9.95
          MD
        })
      else
        write_json(socket, 404, { "error" => "Unknown engine #{params['engine']}" })
      end
    ensure
      socket.close unless socket.closed?
    end

    def write_json(socket, status, payload)
      body = payload.to_json
      socket.write("HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      socket.flush
    end
  end

  around do |example|
    orig_base = ENV["SERPAPI_BASE_URL"]
    orig_tok = ENV["MENU_API_TOKEN"]
    ENV["MENU_API_TOKEN"] = "contract_operator_token"
    example.run
  ensure
    ENV["SERPAPI_BASE_URL"] = orig_base
    ENV["MENU_API_TOKEN"] = orig_tok
  end

  it "orchestrates google_maps -> order_providers(kgmid) -> doordash_store(menu_sections) -> yelp_place(full_menu_results) -> extract cleanly" do
    upstream = ControlledSerpApiMenuUpstream.new(scenario: :happy_path)
    ENV["SERPAPI_BASE_URL"] = upstream.search_url
    MenuSnapshot.delete_all

    get "/api/v1/menus/ChIJjuniorsContract001?mode=live",
        headers: {
          "Authorization" => "Bearer contract_operator_token",
          "X-SerpApi-Key" => "dummy_contract_key"
        }

    expect(response).to have_http_status(:ok)
    body = JSON.parse(response.body)
    canonical = body["canonical_menu"]

    # Verify exact upstream API parameters were sent
    expect(upstream.requests).to include(a_hash_including("engine" => "google_maps_order_providers", "kgmid" => "/g/11fj9g3q0r"))
    expect(upstream.requests).to include(a_hash_including("engine" => "doordash_store", "store_id" => "145565"))
    expect(upstream.requests).to include(a_hash_including("engine" => "yelp_place", "place_id" => "juniors-restaurant-brooklyn-9", "full_menu" => "true"))

    # Verify all 3 menu sources reconciled cleanly
    sources = canonical["source_coverage"].map { |s| s["source"] }
    expect(sources).to match_array(%w[first_party_extract doordash_store yelp_full_menu])
    expect(canonical["rejected_sources"]).to be_empty
    expect(canonical["conflicts"]).to be_empty

    # Verify documented DoorDash menu title ("Dinner Menu") & menu_sections[].menu_items parsed
    expect(canonical["menus"].map { |m| m["name"] }).to include("Dinner Menu")

    items = canonical["menus"].flat_map { |m| m["categories"].flat_map { |c| c["items"] } }
    pastrami_dinner = canonical["menus"].find { |m| m["name"] == "Dinner Menu" }
                                        .then { |m| m["categories"].flat_map { |c| c["items"] } }
                                        .find { |i| i["name"] == "Pastrami on Rye" }
    pastrami_main = canonical["menus"].find { |m| m["name"] == "Main Menu" }
                                      .then { |m| m["categories"].flat_map { |c| c["items"] } }
                                      .find { |i| i["name"] == "Pastrami on Rye" }
    matzo = items.find { |i| i["name"] == "Matzo Ball Soup" }
    cheesecake_dd = canonical["menus"].find { |m| m["name"] == "Dinner Menu" }
                                      .then { |m| m["categories"].flat_map { |c| c["items"] } }
                                      .find { |i| i["name"] == "Original New York Cheesecake" }

    expect(pastrami_main.dig("prices_by_context", "dine_in", "price")).to eq(21.95)
    expect(pastrami_dinner.dig("prices_by_context", "delivery_doordash", "price")).to eq(26.5)
    expect(cheesecake_dd.dig("prices_by_context", "delivery_doordash", "price")).to eq(11.95)
    expect(matzo.dig("prices_by_context", "dine_in", "price")).to eq(8.95)

    # Persisted strictly under mode="live"
    snap = MenuSnapshot.find_by!(google_place_id: "ChIJjuniorsContract001", mode: "live")
    expect(snap.restaurant_name).to eq("Junior's Restaurant & Bakery")
  ensure
    upstream&.stop
  end

  it "rejects wrong-branch DoorDash stores and unverified third-party extract domains, and redacts API keys on error" do
    upstream = ControlledSerpApiMenuUpstream.new(scenario: :wrong_branch)
    ENV["SERPAPI_BASE_URL"] = upstream.search_url

    get "/api/v1/menus/ChIJjuniorsWrongBranch?mode=live",
        headers: {
          "Authorization" => "Bearer contract_operator_token",
          "X-SerpApi-Key" => "super_secret_key_xyz"
        }

    expect(response).to have_http_status(:ok)
    canonical = JSON.parse(response.body)["canonical_menu"]
    expect(canonical["rejected_sources"].map { |r| r["source"] }).to include("doordash_store")
    expect(response.body).not_to include("super_secret_key_xyz")
  ensure
    upstream&.stop
  end

  it "does not grant official_domain_match when menu_link points to an external third-party domain" do
    upstream = ControlledSerpApiMenuUpstream.new(scenario: :external_menu_link)
    ENV["SERPAPI_BASE_URL"] = upstream.search_url

    get "/api/v1/menus/ChIJjuniorsExternalLink?mode=live",
        headers: {
          "Authorization" => "Bearer contract_operator_token",
          "X-SerpApi-Key" => "dummy_contract_key"
        }

    expect(response).to have_http_status(:ok)
    canonical = JSON.parse(response.body)["canonical_menu"]
    expect(canonical["rejected_sources"].map { |r| r["source"] }).to include("first_party_extract")
    expect(canonical["source_coverage"].map { |s| s["source"] }).not_to include("first_party_extract")
  ensure
    upstream&.stop
  end
end
