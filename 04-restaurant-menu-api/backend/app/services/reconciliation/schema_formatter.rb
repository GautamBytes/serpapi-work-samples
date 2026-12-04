# frozen_string_literal: true

module Reconciliation
  # Emits BOTH:
  # 1. Exact @coopers #1771 customer-requested schema (`google_single_menu_schema.json`
  #    or `google_multiple_menus_schema.json`) so existing customer expectations work drop-in.
  # 2. The full SerpApi production envelope (`canonical_menu`) carrying `price_context`,
  #    `variants`, `provenance`, `freshness`, `conflicts`, and `rejected_sources`.
  class SchemaFormatter
    def self.format(reconciled)
      {
        "schema_1771_compatible" => build_1771_strict(reconciled),
        "canonical_menu" => reconciled
      }
    end

    def self.build_1771_strict(reconciled)
      place_id = reconciled["google_place_id"]
      menus = Array(reconciled["menus"])

      if menus.size <= 1
        categories = menus.first ? format_categories(menus.first["categories"]) : []
        {
          "google_place_id" => place_id,
          "categories" => categories
        }
      else
        {
          "google_place_id" => place_id,
          "menus" => menus.map do |m|
            {
              "name" => m["name"],
              "categories" => format_categories(m["categories"])
            }
          end
        }
      end
    end

    def self.format_categories(categories)
      Array(categories).map do |cat|
        {
          "name" => cat["name"],
          "items" => Array(cat["items"]).map do |item|
            entry = { "name" => item["name"] }
            entry["price"] = item["price"] unless item["price"].nil?
            entry["price_text"] = item["price_text"] if item["price_text"].present?
            entry["description"] = item["description"] if item["description"].present?
            entry
          end
        }
      end
    end
  end
end
