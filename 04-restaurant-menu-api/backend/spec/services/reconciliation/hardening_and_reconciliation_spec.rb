# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Menu Reconciliation Hardening" do
  let(:place) do
    {
      "google_place_id" => "ChIJrepro001",
      "name" => "Osteria Test",
      "address" => "100 Main St, Austin, TX 78701",
      "phone" => "(512) 555-0100",
      "website" => "https://osteriatest.example.com/menu",
      "lat" => 30.2672,
      "lng" => -97.7431
    }
  end

  it "preserves prior verified items as stale on a partial refresh even when item count stays the same" do
    initial_payloads = [
      {
        "source" => "first_party_extract",
        "source_url" => "https://osteriatest.example.com/menu",
        "price_context" => "dine_in",
        "candidate_identity" => place.merge("official_domain_match" => true),
        "menus" => [
          {
            "name" => "Main Menu",
            "categories" => [
              {
                "name" => "Pasta",
                "items" => [
                  { "name" => "Cacio e Pepe", "price" => 24.0 },
                  { "name" => "Tagliatelle al Ragu", "price" => 27.0 }
                ]
              }
            ]
          }
        ]
      },
      {
        "source" => "doordash_store",
        "source_url" => "https://www.doordash.com/store/osteria-test-12345/",
        "price_context" => "delivery_doordash",
        "candidate_identity" => place,
        "menus" => [
          {
            "name" => "Main Menu",
            "categories" => [
              {
                "name" => "Pasta",
                "items" => [
                  { "name" => "Cacio e Pepe", "price" => 29.0 }
                ]
              }
            ]
          }
        ]
      }
    ]

    v1 = Reconciliation::MenuReconciler.new(place: place, source_payloads: initial_payloads).reconcile

    # Refresh omits doordash_store (source coverage shrank) AND drops Tagliatelle while adding Risotto ->
    # total item count in refresh payload is STILL 2 (same as v1!), with no explicit failed_sources error.
    refresh_payloads = [
      {
        "source" => "first_party_extract",
        "source_url" => "https://osteriatest.example.com/menu",
        "price_context" => "dine_in",
        "candidate_identity" => place.merge("official_domain_match" => true),
        "menus" => [
          {
            "name" => "Main Menu",
            "categories" => [
              {
                "name" => "Pasta",
                "items" => [
                  { "name" => "Cacio e Pepe", "price" => 25.0 },
                  { "name" => "Truffle Risotto", "price" => 31.0 }
                ]
              }
            ]
          }
        ]
      }
    ]

    v2 = Reconciliation::MenuReconciler.new(
      place: place,
      source_payloads: refresh_payloads,
      previous_snapshot: v1
    ).reconcile

    items = v2["menus"].flat_map { |m| m["categories"].flat_map { |c| c["items"] } }
    expect(v2.dig("refresh_metadata", "partial_refresh")).to be(true)
    expect(v2.dig("refresh_metadata", "stale_items_preserved")).to eq(1)
    expect(items.map { |i| i["name"] }).to match_array(["Cacio e Pepe", "Truffle Risotto", "Tagliatelle al Ragu"])
    stale_item = items.find { |i| i["name"] == "Tagliatelle al Ragu" }
    expect(stale_item["freshness"]).to eq("stale")
  end

  it "preserves variants per price_context and surfaces conflicting variant prices within the same context" do
    payloads = [
      {
        "source" => "first_party_extract",
        "source_url" => "https://osteriatest.example.com/menu",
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
                    "price_text" => "$22 / $84",
                    "variants" => [
                      { "label" => "Glass", "price" => 22.0, "price_text" => "$22" },
                      { "label" => "Bottle", "price" => 84.0, "price_text" => "$84" }
                    ]
                  }
                ]
              }
            ]
          }
        ]
      },
      {
        "source" => "yelp_full_menu",
        "source_url" => "https://www.yelp.com/menu/osteria-test",
        "price_context" => "dine_in",
        "candidate_identity" => place,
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
                    "price_text" => "$22 / $96",
                    "variants" => [
                      { "label" => "Glass", "price" => 22.0, "price_text" => "$22" },
                      { "label" => "Bottle", "price" => 96.0, "price_text" => "$96" }
                    ]
                  }
                ]
              }
            ]
          }
        ]
      },
      {
        "source" => "doordash_store",
        "source_url" => "https://www.doordash.com/store/osteria-test-12345/",
        "price_context" => "delivery_doordash",
        "candidate_identity" => place,
        "menus" => [
          {
            "name" => "Wine List",
            "categories" => [
              {
                "name" => "Reds",
                "items" => [
                  {
                    "name" => "Barolo",
                    "price" => 26.0,
                    "price_text" => "$26 / $102",
                    "variants" => [
                      { "label" => "Glass", "price" => 26.0, "price_text" => "$26" },
                      { "label" => "Bottle", "price" => 102.0, "price_text" => "$102" }
                    ]
                  }
                ]
              }
            ]
          }
        ]
      }
    ]

    result = Reconciliation::MenuReconciler.new(place: place, source_payloads: payloads).reconcile
    item = result["menus"].first["categories"].first["items"].first

    # Same-context Bottle variant conflict ($84 vs $96) MUST be surfaced and abstained!
    expect(result["conflicts"].size).to eq(1)
    expect(item["price_status"]).to eq("abstained_conflict")
    expect(item["needs_review"]).to be(true)
    # Delivery variants MUST remain preserved under variants_by_context["delivery_doordash"]!
    expect(item.dig("variants_by_context", "delivery_doordash")).to include(
      a_hash_including("label" => "Bottle", "price" => 102.0)
    )
  end

  it "never allows third-party sources to bypass EntityMatcher via skip_identity_check or missing location data" do
    payloads = [
      {
        "source" => "yelp_full_menu",
        "source_url" => "https://www.yelp.com/menu/spoofed",
        "skip_identity_check" => true,
        "candidate_identity" => { "name" => "Osteria Test" }, # missing address, phone, GPS
        "menus" => [
          { "name" => "Main Menu", "categories" => [{ "name" => "Mains", "items" => [{ "name" => "Spoofed Dish", "price" => 10.0 }] }] }
        ]
      }
    ]

    result = Reconciliation::MenuReconciler.new(place: place, source_payloads: payloads).reconcile
    expect(result["rejected_sources"].size).to eq(1)
    expect(result["menus"]).to be_empty
  end

  it "preserves prior verified delivery prices and variants as stale when delivery drops out even if item count stays the same" do
    v1_payloads = [
      {
        "source" => "first_party_extract",
        "source_url" => "https://osteriatest.example.com/menu",
        "price_context" => "dine_in",
        "candidate_identity" => place.merge("official_domain_match" => true),
        "menus" => [
          {
            "name" => "Main Menu",
            "categories" => [
              {
                "name" => "Pasta",
                "items" => [
                  {
                    "name" => "Cacio e Pepe",
                    "price" => 24.0,
                    "price_text" => "$24 / $34",
                    "variants" => [
                      { "label" => "Half", "price" => 24.0, "price_text" => "$24" },
                      { "label" => "Full", "price" => 34.0, "price_text" => "$34" }
                    ]
                  },
                  { "name" => "Tiramisu", "price" => 14.0 }
                ]
              }
            ]
          }
        ]
      },
      {
        "source" => "doordash_store",
        "source_url" => "https://www.doordash.com/store/osteria-test-12345/",
        "price_context" => "delivery_doordash",
        "candidate_identity" => place,
        "menus" => [
          {
            "name" => "Main Menu",
            "categories" => [
              {
                "name" => "Pasta",
                "items" => [
                  {
                    "name" => "Cacio e Pepe",
                    "price" => 29.0,
                    "price_text" => "$29 / $41",
                    "variants" => [
                      { "label" => "Half", "price" => 29.0, "price_text" => "$29" },
                      { "label" => "Full", "price" => 41.0, "price_text" => "$41" }
                    ]
                  }
                ]
              }
            ]
          }
        ]
      }
    ]

    v1 = Reconciliation::MenuReconciler.new(place: place, source_payloads: v1_payloads).reconcile

    # Delivery source drops out; first-party still returns the EXACT same 2 dishes!
    v2 = Reconciliation::MenuReconciler.new(
      place: place,
      source_payloads: [v1_payloads.first],
      previous_snapshot: v1
    ).reconcile

    items = v2["menus"].flat_map { |m| m["categories"].flat_map { |c| c["items"] } }
    expect(items.size).to eq(2)
    expect(v2.dig("refresh_metadata", "partial_refresh")).to be(true)

    cacio = items.find { |i| i["name"] == "Cacio e Pepe" }
    expect(cacio.dig("prices_by_context", "dine_in", "price")).to eq(24.0)
    expect(cacio.dig("prices_by_context", "delivery_doordash", "price")).to eq(29.0)
    expect(cacio.dig("prices_by_context", "delivery_doordash", "freshness")).to eq("stale")
    expect(cacio.dig("variants_by_context", "delivery_doordash")).to include(
      a_hash_including("label" => "Full", "price" => 41.0, "freshness" => "stale")
    )
  end

  it "rejects same-brand branches sharing the same street number on different streets" do
    same_num_oak_st = {
      "name" => "Osteria Test",
      "address" => "100 Oak St, Austin, TX 78701"
    }
    same_num_congress_ave = {
      "name" => "Osteria Test",
      "address" => "100 Congress Ave, Austin, TX 78701"
    }

    dec_oak = Reconciliation::EntityMatcher.match(place, same_num_oak_st)
    dec_congress = Reconciliation::EntityMatcher.match(place, same_num_congress_ave)

    expect(dec_oak.matched).to be(false)
    expect(dec_oak.reasons.join(" ")).to include("street_name_mismatch")
    expect(dec_congress.matched).to be(false)
    expect(dec_congress.reasons.join(" ")).to include("street_name_mismatch")
  end
end
