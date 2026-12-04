# frozen_string_literal: true

module Evaluation
  # 28 hand-labeled restaurant evaluation cases grounded in SerpApi #1771:
  # - Real live-downloaded Via Carota HTML (122KB, 146 items across 2 menus)
  # - All 4 Layer A Google KG HTML fixtures (single, multiple, highlights_only, no_data)
  # - Cross-branch chain traps (same brand, wrong address/GPS -> must reject)
  # - DoorDash delivery markup vs dine-in separation (Nov 25/27 APIs)
  # - Same-context price contradictions (-> deliberate abstention)
  # - Partial-refresh outages (-> stale preservation, never silent deletion)
  class Corpus
    FIXTURES_ROOT = File.expand_path("../../../../fixtures", __dir__)

    def self.all_cases
      @all_cases ||= build_cases
    end

    def self.find_by_place_id(place_id)
      all_cases.find { |c| c[:place]["google_place_id"] == place_id }
    end

    def self.build_cases
      cases = []

      # 1. Via Carota NYC — REAL downloaded viacarota.com/text HTML + KG single menu + DoorDash markup + decoy wrong branch
      via_carota_html = File.read(File.join(FIXTURES_ROOT, "via_carota_text.html"))
      via_carota_first_party = Parsers::FirstPartyMenuParser.parse_html(
        via_carota_html,
        source_url: "https://www.viacarota.com/text"
      ).merge(
        "candidate_identity" => {
          "name" => "Via Carota",
          "address" => "51 Grove Street, New York, NY 10014",
          "phone" => "(212) 255-1962",
          "lat" => 40.7331, "lng" => -74.0036,
          "official_domain_match" => true
        }
      )
      via_carota_kg = Parsers::GoogleKgMenuParser.new(
        File.read(File.join(FIXTURES_ROOT, "kg_menus/01_single_menu.html"))
      ).parse.merge("source_url" => "https://www.google.com/search?q=via+carota#vssid=menu-viewer-entrypoint")

      via_carota_doordash_matched = {
        "source" => "doordash_store",
        "source_url" => "https://www.doordash.com/store/via-carota-new-york-51-grove-1002941/",
        "price_context" => "delivery_doordash",
        "candidate_identity" => {
          "name" => "Via Carota",
          "address" => "51 Grove St, New York, NY 10014",
          "phone" => "212-255-1962",
          "lat" => 40.7331, "lng" => -74.0036
        },
        "menus" => [
          {
            "name" => "Main Menu",
            "categories" => [
              {
                "name" => "Pasta",
                "items" => [
                  { "name" => "tonnarelli", "price" => 32.0, "price_text" => "$32" },
                  { "name" => "pappardelle", "price" => 33.5, "price_text" => "$33.50" }
                ]
              },
              {
                "name" => "Antipasti",
                "items" => [
                  { "name" => "insalata verde", "price" => 27.5, "price_text" => "$27.50" },
                  { "name" => "prosciutto", "price" => 33.0, "price_text" => "$33" }
                ]
              }
            ]
          }
        ]
      }

      via_carota_wrong_branch_decoy = {
        "source" => "yelp_full_menu",
        "source_url" => "https://www.yelp.com/menu/via-carota-brooklyn-pop-up",
        "price_context" => "dine_in",
        "candidate_identity" => {
          "name" => "Via Carota",
          "address" => "880 Wythe Ave, Brooklyn, NY 11249",
          "lat" => 40.7210, "lng" => -73.9570
        },
        "menus" => [
          {
            "name" => "Main Menu",
            "categories" => [
              { "name" => "Pasta", "items" => [{ "name" => "Fake Brooklyn Pasta", "price" => 99.0 }] }
            ]
          }
        ]
      }

      cases << {
        id: "via_carota_nyc",
        category: "flagship_real_html",
        fixture_origin: "real_downloaded_html_with_synthetic_overlays",
        place: {
          "google_place_id" => "ChIJ56aP6JVZwokR5z7-kL9w9vE",
          "name" => "Via Carota",
          "address" => "51 Grove Street, New York, NY 10014",
          "phone" => "(212) 255-1962",
          "website" => "https://www.viacarota.com/text",
          "lat" => 40.7331, "lng" => -74.0036
        },
        source_payloads: [via_carota_first_party, via_carota_kg, via_carota_doordash_matched, via_carota_wrong_branch_decoy],
        expected: {
          menu_status: "multiple_menus",
          min_items: 120,
          expected_rejected_sources: 1,
          expected_conflicts: 0,
          must_not_contain: ["Fake Brooklyn Pasta"],
          expected_item_prices: { "tonnarelli" => { dine_in: 27.0, delivery_doordash: 32.0 } }
        }
      }

      # 2. Multi-Menu KG HTML (Lunch vs Dinner same-name dish separation)
      kg_multi = Parsers::GoogleKgMenuParser.new(
        File.read(File.join(FIXTURES_ROOT, "kg_menus/02_multiple_menus.html"))
      ).parse.merge("source_url" => "https://www.google.com/search?q=balthazar+nyc#vssid=menu-viewer-entrypoint")

      cases << {
        id: "balthazar_multi_menu",
        category: "multi_menu_kg_html",
        fixture_origin: "synthetic_kg_html",
        place: {
          "google_place_id" => "ChIJmultiMenuExample001",
          "name" => "Balthazar",
          "address" => "80 Spring St, New York, NY 10012",
          "lat" => 40.7226, "lng" => -73.9982
        },
        source_payloads: [kg_multi],
        expected: {
          menu_status: "multiple_menus",
          min_items: 4,
          expected_rejected_sources: 0,
          expected_conflicts: 0,
          expected_menus: %w[Lunch Dinner]
        }
      }

      # 3. Cote Miami (#1771 comment) — KG highlights_only + Layer B Yelp fallback
      kg_highlights = Parsers::GoogleKgMenuParser.new(
        File.read(File.join(FIXTURES_ROOT, "kg_menus/03_menu_highlights.html"))
      ).parse.merge("source_url" => "https://www.google.com/search?q=cote+miami")
      cote_yelp = {
        "source" => "yelp_full_menu",
        "source_url" => "https://www.yelp.com/menu/cote-miami",
        "price_context" => "dine_in",
        "candidate_identity" => {
          "name" => "COTE Miami",
          "address" => "3900 NE 2nd Ave, Miami, FL 33137",
          "phone" => "(305) 434-4668",
          "lat" => 25.8127, "lng" => -80.1918
        },
        "menus" => [
          {
            "name" => "Main Menu",
            "categories" => [
              {
                "name" => "Feasts",
                "items" => [
                  { "name" => "Butcher's Feast", "price" => 74.0, "price_text" => "$74", "description" => "Four selected cuts of USDA Prime and Wagyu beef" },
                  { "name" => "Steak Omakase", "price" => 225.0, "price_text" => "$225", "description" => "Multi-course tasting menu" }
                ]
              }
            ]
          }
        ]
      }
      cases << {
        id: "cote_miami_highlights_fallback",
        category: "highlights_fallback",
        fixture_origin: "synthetic_kg_html",
        place: {
          "google_place_id" => "ChIJhighlightsOnly001",
          "name" => "COTE Miami",
          "address" => "3900 NE 2nd Ave, Miami, FL 33137",
          "phone" => "(305) 434-4668",
          "lat" => 25.8127, "lng" => -80.1918
        },
        source_payloads: [kg_highlights, cote_yelp],
        expected: {
          menu_status: "single_menu",
          min_items: 2,
          expected_rejected_sources: 0,
          expected_conflicts: 0,
          expected_item_prices: { "butchers feast" => { dine_in: 74.0 } }
        }
      }

      # 4. No Menu Data in KG or Third-Party
      kg_none = Parsers::GoogleKgMenuParser.new(
        File.read(File.join(FIXTURES_ROOT, "kg_menus/04_no_menu.html"))
      ).parse
      cases << {
        id: "local_bakery_no_data",
        category: "no_menu_data",
        fixture_origin: "synthetic_kg_html",
        place: {
          "google_place_id" => "ChIJnoMenuData001",
          "name" => "Local Bakery Cafe",
          "address" => "742 Evergreen Terrace, Austin, TX 78701",
          "lat" => 30.2672, "lng" => -97.7431
        },
        source_payloads: [kg_none],
        expected: {
          menu_status: "no_data",
          min_items: 0,
          expected_rejected_sources: 0,
          expected_conflicts: 0
        }
      }

      # 5..10. Six Cross-Branch Chain Disambiguation Traps (same brand, wrong address/GPS)
      chain_specs = [
        ["sweetgreen_austin", "ChIJchain001", "Sweetgreen", "1007 S Congress Ave, Austin, TX 78704", 30.2535, -97.7495, "2222 Rio Grande St, Austin, TX 78705", 30.2856, -97.7445, "Harvest Bowl", 15.95, 19.50],
        ["shake_shack_west_village", "ChIJchain002", "Shake Shack", "225 Varick St, New York, NY 10014", 40.7285, -74.0052, "154 E 86th St, New York, NY 10028", 40.7793, -73.9547, "ShackBurger", 7.49, 11.99],
        ["torchys_south_congress", "ChIJchain003", "Torchy's Tacos", "1822 S Congress Ave, Austin, TX 78704", 30.2454, -97.7501, "1801 E 51st St, Austin, TX 78723", 30.3005, -97.7052, "Trailer Park Taco", 5.25, 7.50],
        ["tartine_manufactory", "ChIJchain004", "Tartine Manufactory", "595 Alabama St, San Francisco, CA 94110", 37.7614, -122.4119, "600 Guerrero St, San Francisco, CA 94110", 37.7615, -122.4241, "Country Loaf", 12.50, 16.00],
        ["levain_upper_west", "ChIJchain005", "Levain Bakery", "167 W 74th St, New York, NY 10023", 40.7799, -73.9803, "351 Amsterdam Ave, New York, NY 10024", 40.7817, -73.9789, "Chocolate Chip Walnut Cookie", 5.50, 8.00],
        ["mendocino_farms_downtown", "ChIJchain006", "Mendocino Farms", "300 S Grand Ave, Los Angeles, CA 90071", 34.0535, -118.2512, "444 S Flower St, Los Angeles, CA 90071", 34.0518, -118.2557, "Not So Fried Chicken", 16.25, 19.75]
      ]

      chain_specs.each do |id, pid, name, addr, lat, lng, wrong_addr, wlat, wlng, dish, real_price, wrong_price|
        cases << {
          id: id,
          category: "cross_branch_disambiguation",
          fixture_origin: "synthetic_fixture",
          place: { "google_place_id" => pid, "name" => name, "address" => addr, "lat" => lat, "lng" => lng },
          source_payloads: [
            {
              "source" => "first_party_extract",
              "source_url" => "https://example.com/#{id}/menu",
              "price_context" => "dine_in",
              "candidate_identity" => { "name" => name, "address" => addr, "lat" => lat, "lng" => lng, "official_domain_match" => true },
              "menus" => [{ "name" => "Main Menu", "categories" => [{ "name" => "Signatures", "items" => [{ "name" => dish, "price" => real_price, "price_text" => "$#{real_price}" }] }] }]
            },
            {
              "source" => "doordash_store",
              "source_url" => "https://www.doordash.com/store/#{id}-wrong-branch/",
              "price_context" => "delivery_doordash",
              "candidate_identity" => { "name" => name, "address" => wrong_addr, "lat" => wlat, "lng" => wlng },
              "menus" => [{ "name" => "Main Menu", "categories" => [{ "name" => "Signatures", "items" => [{ "name" => "Wrong Branch Special", "price" => wrong_price }] }] }]
            }
          ],
          expected: {
            menu_status: "single_menu",
            min_items: 1,
            expected_rejected_sources: 1,
            expected_conflicts: 0,
            must_not_contain: ["Wrong Branch Special"],
            expected_item_prices: { dish.downcase.gsub(/[^a-z0-9 ]/, "") => { dine_in: real_price } }
          }
        }
      end

      # 11..16. Six Dine-In vs DoorDash Delivery Markup Cases (Nov 25/27 APIs)
      markup_specs = [
        ["ramen_tatsuya", "ChIJmarkup001", "Ramen Tatsu-Ya", "1234 S Lamar Blvd, Austin, TX 78704", "Ol' Skool Ramen", 15.00, 18.25],
        ["uchiko_austin", "ChIJmarkup002", "Uchiko", "4200 N Lamar Blvd, Austin, TX 78756", "Hama Chili", 21.50, 26.00],
        ["pok_pok_thai", "ChIJmarkup003", "Thai Kun", "11601 Rock Rose Ave, Austin, TX 78758", "Waterfall Pork", 18.00, 21.50],
        ["homeslice_pizza", "ChIJmarkup004", "Home Slice Pizza", "1415 S Congress Ave, Austin, TX 78704", "Margherita Pie", 24.00, 28.50],
        ["aba_austin", "ChIJmarkup005", "Aba", "1011 S Congress Ave, Austin, TX 78704", "Smoky Garlic Hummus", 14.50, 17.50],
        ["franklin_bbq_pickup", "ChIJmarkup006", "La Barbecue", "2401 E Cesar Chavez St, Austin, TX 78702", "Brisket Sandwich", 16.00, 19.75]
      ]

      markup_specs.each_with_index do |(id, pid, name, addr, dish, dine_in, dd_price), i|
        lat = 30.25 + (i * 0.01)
        lng = -97.75
        cases << {
          id: id,
          category: "delivery_markup_separation",
          fixture_origin: "synthetic_fixture",
          place: { "google_place_id" => pid, "name" => name, "address" => addr, "lat" => lat, "lng" => lng },
          source_payloads: [
            {
              "source" => "first_party_extract",
              "source_url" => "https://example.com/#{id}",
              "price_context" => "dine_in",
              "candidate_identity" => { "name" => name, "address" => addr, "lat" => lat, "lng" => lng, "official_domain_match" => true },
              "menus" => [{ "name" => "Main Menu", "categories" => [{ "name" => "Mains", "items" => [{ "name" => dish, "price" => dine_in }] }] }]
            },
            {
              "source" => "doordash_store",
              "source_url" => "https://www.doordash.com/store/#{id}-100#{i}/",
              "price_context" => "delivery_doordash",
              "candidate_identity" => { "name" => name, "address" => addr, "lat" => lat, "lng" => lng },
              "menus" => [{ "name" => "Main Menu", "categories" => [{ "name" => "Popular Items", "items" => [{ "name" => dish, "price" => dd_price }] }] }]
            }
          ],
          expected: {
            menu_status: "single_menu",
            min_items: 1,
            expected_rejected_sources: 0,
            expected_conflicts: 0,
            expected_item_prices: { dish.downcase.gsub(/[’'`]/, "").gsub(/[^a-z0-9 ]/, " ").gsub(/\s+/, " ").strip => { dine_in: dine_in, delivery_doordash: dd_price } }
          }
        }
      end

      # 17..20. Four Same-Context Price Contradiction Cases (-> MUST abstain, 0 wrong prices)
      conflict_specs = [
        ["conflict_sushi_bar", "ChIJconf001", "Otoko Sushi", "1603 S Congress Ave, Austin, TX 78704", "Spicy Tuna Roll", 14.00, 19.00],
        ["conflict_trattoria", "ChIJconf002", "Red Ash Italia", "303 Colorado St, Austin, TX 78701", "Cacio e Pepe", 24.00, 31.00],
        ["conflict_steakhouse", "ChIJconf003", "Jeffrey's", "1204 W Lynn St, Austin, TX 78703", "Dry Aged Ribeye", 68.00, 79.00],
        ["conflict_bistro", "ChIJconf004", "Justine's Brasserie", "4710 E 5th St, Austin, TX 78702", "Steak Frites", 34.00, 41.00]
      ]

      conflict_specs.each_with_index do |(id, pid, name, addr, dish, price_a, price_b), i|
        lat = 30.26 + (i * 0.005)
        lng = -97.74
        cases << {
          id: id,
          category: "same_context_conflict_abstention",
          fixture_origin: "synthetic_fixture",
          place: { "google_place_id" => pid, "name" => name, "address" => addr, "lat" => lat, "lng" => lng },
          source_payloads: [
            {
              "source" => "first_party_extract",
              "source_url" => "https://example.com/#{id}/menu",
              "price_context" => "dine_in",
              "candidate_identity" => { "name" => name, "address" => addr, "lat" => lat, "lng" => lng, "official_domain_match" => true },
              "menus" => [{ "name" => "Main Menu", "categories" => [{ "name" => "Mains", "items" => [{ "name" => dish, "price" => price_a }] }] }]
            },
            {
              "source" => "yelp_full_menu",
              "source_url" => "https://www.yelp.com/menu/#{id}",
              "price_context" => "dine_in",
              "candidate_identity" => { "name" => name, "address" => addr, "lat" => lat, "lng" => lng },
              "menus" => [{ "name" => "Main Menu", "categories" => [{ "name" => "Mains", "items" => [{ "name" => dish, "price" => price_b }] }] }]
            }
          ],
          expected: {
            menu_status: "single_menu",
            min_items: 1,
            expected_rejected_sources: 0,
            expected_conflicts: 1,
            must_abstain_items: [dish]
          }
        }
      end

      # 21..24. Four Multi-Menu / Variant / Market-Price / Unpriced Cases
      variant_specs = [
        ["brunch_dinner_split", "ChIJvar001", "Sadelle's", "463 W Broadway, New York, NY 10012",
         [
           { "name" => "Brunch", "categories" => [{ "name" => "Towers", "items" => [{ "name" => "Bagel Tower", "price" => 44.0 }] }] },
           { "name" => "Dinner", "categories" => [{ "name" => "Mains", "items" => [{ "name" => "Bagel Tower", "price" => 52.0 }] }] }
         ], "multiple_menus", 2],
        ["oyster_market_price", "ChIJvar002", "Clark's Oyster Bar", "1200 W 6th St, Austin, TX 78703",
         [
           { "name" => "Main Menu", "categories" => [{ "name" => "Raw Bar", "items" => [{ "name" => "East Coast Oysters", "price" => nil, "price_text" => "Market Price" }, { "name" => "Lobster Roll", "price" => 36.0 }] }] }
         ], "single_menu", 2],
        ["wine_three_tier_variants", "ChIJvar003", "Bar Pisellino", "52 Grove St, New York, NY 10014",
         [
           { "name" => "Wine List", "categories" => [{ "name" => "Bianci", "items" => [
             { "name" => "Langhe Arneis", "price" => 19.0, "price_text" => "$19 / $29 / $76", "variants" => [{ "label" => "Glass", "price" => 19.0 }, { "label" => "Quartino", "price" => 29.0 }, { "label" => "Bottle", "price" => 76.0 }] }
           ] }] }
         ], "single_menu", 1],
        ["tasting_unpriced_cocktails", "ChIJvar004", "Eleven Madison Park", "11 Madison Ave, New York, NY 10010",
         [
           { "name" => "Dinner", "categories" => [{ "name" => "Tasting", "items" => [{ "name" => "Full Tasting Menu", "price" => 365.0 }] }] },
           { "name" => "Bar", "categories" => [{ "name" => "Cocktails", "items" => [{ "name" => "House Martini" }] }] }
         ], "multiple_menus", 2]
      ]

      variant_specs.each do |id, pid, name, addr, menus, expected_status, min_items|
        cases << {
          id: id,
          category: "variants_and_multi_menu",
          fixture_origin: "synthetic_fixture",
          place: { "google_place_id" => pid, "name" => name, "address" => addr, "lat" => 40.73, "lng" => -74.00 },
          source_payloads: [
            {
              "source" => "first_party_extract",
              "source_url" => "https://example.com/#{id}",
              "price_context" => "dine_in",
              "candidate_identity" => { "name" => name, "address" => addr, "official_domain_match" => true },
              "menus" => menus
            }
          ],
          expected: {
            menu_status: expected_status,
            min_items: min_items,
            expected_rejected_sources: 0,
            expected_conflicts: 0
          }
        }
      end

      # 25..28. Four Partial-Refresh & Supported Price-Change Replay Cases
      replay_specs = [
        ["replay_extract_503", "ChIJrep001", "Lilia Brooklyn", "567 Union Ave, Brooklyn, NY 11211", 26.0, 28.0],
        ["replay_doordash_timeout", "ChIJrep002", "Don Angie", "103 Greenwich Ave, New York, NY 10014", 29.0, 31.0],
        ["replay_partial_section_drop", "ChIJrep003", "Carbone", "181 Thompson St, New York, NY 10012", 34.0, 36.0],
        ["replay_yelp_degraded", "ChIJrep004", "I Sodi", "314 Bleecker St, New York, NY 10014", 28.0, 30.0]
      ]

      replay_specs.each do |id, pid, name, addr, old_price, new_price|
        place = { "google_place_id" => pid, "name" => name, "address" => addr, "lat" => 40.732, "lng" => -74.002 }
        same_count_case = (id == "replay_partial_section_drop")

        initial_categories = if same_count_case
                               [
                                 { "name" => "Pasta", "items" => [{ "name" => "Signature Pasta", "price" => old_price }] },
                                 { "name" => "Antipasti", "items" => [{ "name" => "Seasonal Ravioli", "price" => 27.0 }] }
                               ]
                             else
                               [
                                 {
                                   "name" => "Pasta",
                                   "items" => [
                                     { "name" => "Signature Pasta", "price" => old_price },
                                     { "name" => "Seasonal Ravioli", "price" => 27.0 }
                                   ]
                                 }
                               ]
                             end

        initial_payloads = [
          {
            "source" => "first_party_extract",
            "source_url" => "https://example.com/#{id}",
            "price_context" => "dine_in",
            "candidate_identity" => { "name" => name, "address" => addr, "official_domain_match" => true },
            "menus" => [{ "name" => "Main Menu", "categories" => initial_categories }]
          }
        ]

        # For `replay_partial_section_drop`, test a SAME-ITEM-COUNT partial refresh (2 items -> 2 items,
        # Antipasti section truncated while a new Pasta item appears, no explicit 503 error).
        partial_categories = if same_count_case
                               [
                                 {
                                   "name" => "Pasta",
                                   "items" => [
                                     { "name" => "Signature Pasta", "price" => new_price },
                                     { "name" => "Spicy Rigatoni", "price" => 35.0 }
                                   ]
                                 }
                               ]
                             else
                               [
                                 {
                                   "name" => "Pasta",
                                   "items" => [
                                     { "name" => "Signature Pasta", "price" => new_price }
                                   ]
                                 }
                               ]
                             end

        partial_payloads = [
          {
            "source" => "first_party_extract",
            "source_url" => "https://example.com/#{id}",
            "price_context" => "dine_in",
            "candidate_identity" => { "name" => name, "address" => addr, "official_domain_match" => true },
            "menus" => [{ "name" => "Main Menu", "categories" => partial_categories }]
          }
        ]

        cases << {
          id: id,
          category: "partial_refresh_replay",
          fixture_origin: "synthetic_fixture",
          place: place,
          source_payloads: initial_payloads,
          partial_refresh_payloads: partial_payloads,
          partial_refresh_failed_sources: same_count_case ? [] : [{ "source" => "doordash_store", "error" => "HTTP 503 upstream timeout" }],
          expected: {
            menu_status: "single_menu",
            min_items: same_count_case ? 3 : 2,
            expected_rejected_sources: 0,
            expected_conflicts: 0,
            expected_stale_preserved: 1,
            expected_price_changes: 1
          }
        }
      end

      cases
    end
  end
end
