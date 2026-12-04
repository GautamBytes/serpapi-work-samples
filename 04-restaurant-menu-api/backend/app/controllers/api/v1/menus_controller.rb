# frozen_string_literal: true

module Api
  module V1
    class MenusController < ApplicationController
      MAX_HTML_BYTES = 512 * 1024 # 512 KB bound for Nokogiri HTML parsing

      def index
        places = Evaluation::Corpus.all_cases.map do |tc|
          {
            id: tc[:id],
            google_place_id: tc[:place]["google_place_id"],
            name: tc[:place]["name"],
            address: tc[:place]["address"],
            category: tc[:category],
            fixture_origin: tc[:fixture_origin],
            supports_partial_refresh_demo: tc[:partial_refresh_payloads].present? || tc[:id] == "via_carota_nyc"
          }
        end
        render json: { places: places }
      end

      def show
        place_id = params[:place_id]
        mode = params[:mode].presence || (request_serpapi_header_key.present? && Evaluation::Corpus.find_by_place_id(place_id).nil? ? "live" : "fixture")

        if mode == "live"
          return unless authorize_live_request!

          fetched = SerpApi::MenuSourcesClient.new(api_key: @resolved_live_api_key).fetch_all_for_place_id(place_id)
          previous = MenuSnapshot.find_by(google_place_id: place_id, mode: "live")&.canonical_payload
          reconciled = Reconciliation::MenuReconciler.new(
            place: fetched[:place],
            source_payloads: fetched[:source_payloads],
            failed_sources: fetched[:failed_sources],
            previous_snapshot: previous
          ).reconcile
          persist_snapshot!(reconciled, mode: "live")
        else
          tc = Evaluation::Corpus.find_by_place_id(place_id)
          return render json: { error: "not_found", message: "Unknown fixture place_id #{place_id}" }, status: :not_found unless tc

          reconciled = Reconciliation::MenuReconciler.new(
            place: tc[:place],
            source_payloads: tc[:source_payloads]
          ).reconcile
          persist_snapshot!(reconciled, mode: "fixture")
        end

        render json: Reconciliation::SchemaFormatter.format(reconciled)
      end

      # Demonstrates non-destructive partial refresh against the fixture snapshot only
      # (strictly isolated from live-mode snapshots).
      def refresh
        place_id = params[:place_id]
        tc = Evaluation::Corpus.find_by_place_id(place_id)
        return render json: { error: "not_found", message: "Unknown place_id #{place_id}" }, status: :not_found unless tc

        snapshot = MenuSnapshot.find_by(google_place_id: place_id, mode: "fixture")
        previous = snapshot&.canonical_payload || Reconciliation::MenuReconciler.new(
          place: tc[:place],
          source_payloads: tc[:source_payloads]
        ).reconcile

        if tc[:partial_refresh_payloads]
          partial_payloads = tc[:partial_refresh_payloads]
          failed_sources = tc[:partial_refresh_failed_sources]
        else
          first_menu = Array(previous["menus"]).first
          first_cat = first_menu && Array(first_menu["categories"]).first
          first_item = first_cat && Array(first_cat["items"]).first
          updated_price = first_item && first_item["price"] ? (first_item["price"].to_f + 1.0) : nil

          partial_payloads = [
            {
              "source" => "first_party_extract",
              "source_url" => tc[:place]["website"] || "https://example.com/menu",
              "price_context" => "dine_in",
              "candidate_identity" => tc[:place].merge("official_domain_match" => true),
              "menus" => first_cat && first_item ? [
                {
                  "name" => first_menu["name"],
                  "categories" => [
                    {
                      "name" => first_cat["name"],
                      "items" => [
                        {
                          "name" => first_item["name"],
                          "price" => updated_price,
                          "description" => first_item["description"]
                        }.compact
                      ]
                    }
                  ]
                }
              ] : []
            }
          ]
          failed_sources = [{ "source" => "doordash_store", "error" => "Simulated HTTP 503 timeout during refresh" }]
        end

        reconciled = Reconciliation::MenuReconciler.new(
          place: tc[:place],
          source_payloads: partial_payloads,
          failed_sources: failed_sources,
          previous_snapshot: previous,
          partial_refresh: true
        ).reconcile

        persist_snapshot!(reconciled, mode: "fixture")
        render json: Reconciliation::SchemaFormatter.format(reconciled)
      end

      # Interactive Layer A endpoint: parses raw Google Knowledge Graph menu HTML directly.
      def parse_kg_html
        html = params[:html].to_s
        return render json: { error: "validation_error", message: "html parameter is required" }, status: :unprocessable_entity if html.strip.empty?

        if html.bytesize > MAX_HTML_BYTES
          return render json: {
            error: "payload_too_large",
            message: "HTML payload exceeds maximum allowed size of #{MAX_HTML_BYTES} bytes."
          }, status: :content_too_large
        end

        parsed = Parsers::GoogleKgMenuParser.new(html, google_place_id: params[:google_place_id]).parse
        render json: { parsed: parsed }
      end

      private

      def persist_snapshot!(reconciled, mode:)
        place_id = reconciled["google_place_id"]
        return if place_id.blank?

        snap = MenuSnapshot.find_or_initialize_by(google_place_id: place_id, mode: mode)
        snap.restaurant_name = reconciled.dig("place", "name") || "Unknown"
        snap.menu_status = reconciled["menu_status"]
        snap.version = snap.persisted? ? snap.version + 1 : 1
        snap.canonical_json = reconciled.to_json
        snap.refreshed_at = Time.current
        snap.save!
      end
    end
  end
end
