# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Per-Channel Automatic Partial Refresh Detection" do
  let(:place) do
    {
      "google_place_id" => "ChIJperChannelRefresh001",
      "name" => "Junior's Restaurant & Bakery",
      "address" => "386 Flatbush Ave Ext, Brooklyn, NY 11201",
      "phone" => "(718) 852-5257",
      "lat" => 40.6901,
      "lng" => -73.9818
    }
  end

  def build_channel_payload(context:, url:, regular_price:, large_price:)
    {
      "source" => "doordash_store",
      "source_url" => url,
      "price_context" => context,
      "candidate_identity" => place,
      "menus" => [
        {
          "name" => "Dinner Menu",
          "categories" => [
            {
              "name" => "Entrees",
              "items" => [
                {
                  "name" => "Pastrami on Rye",
                  "price" => regular_price,
                  "price_text" => "$#{format('%.2f', regular_price)} / $#{format('%.2f', large_price)}",
                  "variants" => [
                    { "label" => "Regular", "price" => regular_price, "price_text" => "$#{format('%.2f', regular_price)}" },
                    { "label" => "Large", "price" => large_price, "price_text" => "$#{format('%.2f', large_price)}" }
                  ]
                }
              ]
            }
          ]
        }
      ]
    }
  end

  it "preserves stale pickup prices, variants, and provenance across repeated outages and marks fresh again when pickup returns" do
    t1 = Time.utc(2026, 12, 4, 15, 0, 0)
    t2 = Time.utc(2026, 12, 4, 16, 0, 0)
    t3 = Time.utc(2026, 12, 4, 17, 0, 0)
    t4 = Time.utc(2026, 12, 4, 18, 0, 0)

    delivery_url = "https://www.doordash.com/store/juniors-delivery-145565/"
    pickup_url = "https://www.doordash.com/store/juniors-pickup-145566/"

    # Snapshot 1: Pickup ($22.50 / $33.00) and delivery ($26.50 / $39.00) both return
    v1 = Reconciliation::MenuReconciler.new(
      place: place,
      source_payloads: [
        build_channel_payload(context: "delivery_doordash", url: delivery_url, regular_price: 26.50, large_price: 39.00),
        build_channel_payload(context: "pickup_doordash", url: pickup_url, regular_price: 22.50, large_price: 33.00)
      ],
      refreshed_at: t1
    ).reconcile

    # Snapshot 2 (Outage #1): Pickup disappears, delivery updates to $27.00 / $40.00 (same dish count = 1, automatic detector)
    v2 = Reconciliation::MenuReconciler.new(
      place: place,
      source_payloads: [
        build_channel_payload(context: "delivery_doordash", url: delivery_url, regular_price: 27.00, large_price: 40.00)
      ],
      previous_snapshot: v1,
      refreshed_at: t2
    ).reconcile

    expect(v2.dig("refresh_metadata", "partial_refresh")).to be(true)
    item_v2 = v2["menus"].first["categories"].first["items"].first
    expect(item_v2.dig("prices_by_context", "delivery_doordash")).to include("price" => 27.0, "freshness" => "fresh", "observed_at" => t2.iso8601)
    expect(item_v2.dig("prices_by_context", "pickup_doordash")).to include("price" => 22.5, "freshness" => "stale", "source_url" => pickup_url, "observed_at" => t1.iso8601)
    expect(item_v2.dig("variants_by_context", "pickup_doordash")).to include(
      a_hash_including("label" => "Large", "price" => 33.0, "freshness" => "stale")
    )

    # Snapshot 3 (Consecutive Outage #2): Pickup is STILL missing, delivery updates again to $28.00 / $41.00 (automatic detector)
    v3 = Reconciliation::MenuReconciler.new(
      place: place,
      source_payloads: [
        build_channel_payload(context: "delivery_doordash", url: delivery_url, regular_price: 28.00, large_price: 41.00)
      ],
      previous_snapshot: v2,
      refreshed_at: t3
    ).reconcile

    expect(v3.dig("refresh_metadata", "partial_refresh")).to be(true)
    item_v3 = v3["menus"].first["categories"].first["items"].first
    expect(item_v3.dig("prices_by_context", "delivery_doordash")).to include("price" => 28.0, "freshness" => "fresh", "observed_at" => t3.iso8601)
    expect(item_v3.dig("variants_by_context", "delivery_doordash")).to include(
      a_hash_including("label" => "Large", "price" => 41.0, "freshness" => "fresh")
    )
    expect(item_v3.dig("prices_by_context", "pickup_doordash")).to include(
      "price" => 22.5,
      "freshness" => "stale",
      "source" => "doordash_store",
      "source_url" => pickup_url,
      "observed_at" => t1.iso8601
    )
    expect(item_v3.dig("variants_by_context", "pickup_doordash")).to include(
      a_hash_including(
        "label" => "Large",
        "price" => 33.0,
        "freshness" => "stale",
        "provenance" => a_hash_including("source" => "doordash_store", "source_url" => pickup_url, "observed_at" => t1.iso8601)
      )
    )

    # Snapshot 4 (Recovery): Pickup returns with new verified price $23.50 / $34.50 -> replaces stale values and becomes fresh!
    v4 = Reconciliation::MenuReconciler.new(
      place: place,
      source_payloads: [
        build_channel_payload(context: "delivery_doordash", url: delivery_url, regular_price: 28.00, large_price: 41.00),
        build_channel_payload(context: "pickup_doordash", url: pickup_url, regular_price: 23.50, large_price: 34.50)
      ],
      previous_snapshot: v3,
      refreshed_at: t4
    ).reconcile

    expect(v4.dig("refresh_metadata", "partial_refresh")).to be(false)
    item_v4 = v4["menus"].first["categories"].first["items"].first
    expect(item_v4.dig("prices_by_context", "delivery_doordash")).to include("price" => 28.0, "freshness" => "fresh", "observed_at" => t4.iso8601)
    expect(item_v4.dig("prices_by_context", "pickup_doordash")).to include("price" => 23.5, "freshness" => "fresh", "observed_at" => t4.iso8601)
    expect(item_v4.dig("variants_by_context", "pickup_doordash")).to include(
      a_hash_including("label" => "Large", "price" => 34.5, "freshness" => "fresh")
    )
  end
end
