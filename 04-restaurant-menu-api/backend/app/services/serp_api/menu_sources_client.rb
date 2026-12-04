# frozen_string_literal: true

require "json"
require "net/http"
require "uri"

module SerpApi
  # Multi-source orchestrator for `place_id -> menu` aligned with documented SerpApi APIs:
  #   1. google_maps (type=place, place_id=...)
  #   2. google_maps_order_providers (kgmid=..., returns delivery_providers & pickup_providers)
  #   3. doordash_store (store_id=..., returns place_results & menu_sections)
  #   4. yelp + yelp_place (place_id=..., full_menu=true -> returns full_menu_results.sections[].items[].title)
  #   5. extract (url=...) -> official restaurant menu page (domain-verified) -> FirstPartyMenuParser
  class MenuSourcesClient
    DEFAULT_BASE_URL = "https://serpapi.com/search.json"

    class Error < StandardError; end

    def initialize(api_key:, base_url: nil)
      @api_key = api_key.to_s
      @base_url = (base_url.presence || ENV["SERPAPI_BASE_URL"].presence || DEFAULT_BASE_URL).to_s
    end

    def fetch_all_for_place_id(place_id)
      raise Error, "SERPAPI_API_KEY is required for live mode" if @api_key.strip.empty?

      maps_res = get_serpapi(engine: "google_maps", type: "place", place_id: place_id)
      place_raw = maps_res["place_results"] || {}
      place = {
        "google_place_id" => place_id,
        "data_id" => place_raw["data_id"],
        "kgmid" => extract_kgmid(place_raw),
        "name" => place_raw["title"] || "Unknown Place",
        "address" => place_raw["address"],
        "phone" => place_raw["phone"],
        "website" => place_raw["website"],
        "menu_link" => place_raw.dig("menu", "link") || place_raw["website"],
        "lat" => place_raw.dig("gps_coordinates", "latitude"),
        "lng" => place_raw.dig("gps_coordinates", "longitude")
      }

      source_payloads = []
      failed_sources = []

      # 1. Google Maps Order Providers -> DoorDash Store API
      fetch_doordash_via_order_providers(place, source_payloads, failed_sources)

      # 2. First-party official menu page via Extract API (strictly domain-verified)
      fetch_first_party_extract(place, source_payloads, failed_sources)

      # 3. Yelp Full Menu (`full_menu=true` -> `full_menu_results`)
      fetch_yelp_full_menu(place, source_payloads, failed_sources)

      {
        place: place,
        source_payloads: source_payloads,
        failed_sources: failed_sources
      }
    end

    private

    def extract_kgmid(place_raw)
      return place_raw["provider_id"] if place_raw["provider_id"].present?
      return place_raw["kgmid"] if place_raw["kgmid"].present?

      link = place_raw["serpapi_google_maps_order_providers_link"].to_s
      if link.present?
        uri = URI.parse(link)
        q = uri.query ? URI.decode_www_form(uri.query).to_h : {}
        return q["kgmid"] if q["kgmid"].present?
      end
      nil
    rescue URI::InvalidURIError, ArgumentError
      nil
    end

    def fetch_doordash_via_order_providers(place, source_payloads, failed_sources)
      provider_params = if place["kgmid"].present?
                          { engine: "google_maps_order_providers", kgmid: place["kgmid"] }
                        elsif place["data_id"].present?
                          { engine: "google_maps_order_providers", data_id: place["data_id"] }
                        end
      return unless provider_params

      providers_res = get_serpapi(provider_params)
      targets = discover_doordash_targets(providers_res)
      return if targets.empty?

      targets.each do |target|
        fetch_single_doordash_target(target, source_payloads, failed_sources)
      end
    rescue Error, StandardError => e
      failed_sources << {
        "source" => "doordash_store",
        "stage" => "order_providers_discovery",
        "error" => sanitize_error(e.message)
      }
    end

    def fetch_single_doordash_target(target, source_payloads, failed_sources)
      dd_params = { engine: "doordash_store", store_id: target[:store_id] }
      dd_params[:menu_id] = target[:menu_id] if target[:menu_id].present?

      dd_res = get_serpapi(dd_params)
      menus = parse_doordash_menus(dd_res)
      return if menus.empty?

      # Documented DoorDash Store API places store metadata under `place_results`
      # (with fallback to `store` / `store_info`). NEVER fabricate identity from `place`.
      store_info = dd_res["place_results"] || dd_res["store"] || dd_res["store_info"] || {}
      source_payloads << {
        "source" => "doordash_store",
        "source_url" => target[:link],
        "channel" => target[:channel],
        "price_context" => target[:price_context],
        "candidate_identity" => {
          "name" => store_info["title"] || store_info["name"],
          "address" => store_info["address"],
          "phone" => store_info["phone_number"] || store_info["phone"],
          "lat" => store_info.dig("gps_coordinates", "latitude"),
          "lng" => store_info.dig("gps_coordinates", "longitude")
        }.compact,
        "menus" => menus
      }
    rescue Error, JSON::ParserError, URI::InvalidURIError, TypeError, NoMethodError => e
      failed_sources << {
        "source" => "doordash_store",
        "channel" => target[:channel],
        "price_context" => target[:price_context],
        "store_id" => target[:store_id],
        "error" => sanitize_error(e.message)
      }.compact
    end

    def discover_doordash_targets(providers_res)
      typed_entries = []

      Array(providers_res["delivery_providers"]).each do |p|
        entry = build_doordash_target(p, channel: "delivery")
        typed_entries << entry if entry
      end

      Array(providers_res["pickup_providers"]).each do |p|
        entry = build_doordash_target(p, channel: "pickup")
        typed_entries << entry if entry
      end

      if typed_entries.empty?
        (Array(providers_res["order_providers"]) + Array(providers_res["providers"])).each do |p|
          explicit = p.is_a?(Hash) ? (p["channel"] || p["type"]).to_s.downcase.strip : ""
          channel = %w[delivery pickup].include?(explicit) ? explicit : "unknown"
          entry = build_doordash_target(p, channel: channel)
          typed_entries << entry if entry
        end
      end

      # Group by (store_id, menu_id):
      # - If a single (store_id, menu_id) appears under ONLY delivery -> `delivery_doordash`
      # - If a single (store_id, menu_id) appears under ONLY pickup -> `pickup_doordash`
      # - If distinct (store_id, menu_id) targets exist for delivery & pickup -> keep BOTH separate!
      # - If the exact same (store_id, menu_id) appears in both channels without distinguishing
      #   channel-specific pricing, explicitly mark `unknown_doordash` rather than guessing.
      typed_entries.group_by { |e| [e[:store_id], e[:menu_id]] }.map do |_key, group|
        channels = group.map { |e| e[:channel] }.uniq
        chosen = group.first
        resolved_channel = channels.size == 1 ? channels.first : "unknown"
        price_context = case resolved_channel
                        when "delivery" then "delivery_doordash"
                        when "pickup" then "pickup_doordash"
                        else "unknown_doordash"
                        end
        chosen.merge(channel: resolved_channel, price_context: price_context)
      end
    end

    def build_doordash_target(provider, channel:)
      return nil unless provider.is_a?(Hash)

      link = provider["link"].to_s
      return nil unless link.include?("doordash.com")

      store_id = extract_doordash_store_id(link)
      return nil unless store_id

      menu_id = extract_menu_id(link)
      { store_id: store_id, menu_id: menu_id, link: link, channel: channel }
    end

    def extract_menu_id(link)
      uri = URI.parse(link)
      return nil unless uri.query

      URI.decode_www_form(uri.query).to_h["menu_id"].presence
    rescue URI::InvalidURIError, ArgumentError
      nil
    end

    def extract_doordash_store_id(link)
      return nil if link.to_s.strip.empty?

      if (m = link.match(%r{doordash\.com/store/[^/?#]*-(\d+)}i))
        m[1]
      elsif (m = link.match(/[?&]store_id=(\d+)/i))
        m[1]
      elsif (m = link.match(%r{/store/(\d+)}i))
        m[1]
      end
    end

    def fetch_first_party_extract(place, source_payloads, failed_sources)
      menu_url = place["menu_link"].presence || place["website"].presence
      return unless menu_url

      extract_res = get_serpapi(engine: "extract", url: menu_url)
      markdown = extract_res["markdown"] || extract_res.dig("content", "markdown")
      return if markdown.to_s.strip.empty?

      parsed = Parsers::FirstPartyMenuParser.parse_markdown(markdown, source_url: menu_url)
      return if parsed["menus"].empty?

      domain_verified = same_official_domain?(menu_url, place["website"])
      source_payloads << parsed.merge(
        "candidate_identity" => {
          "name" => place["name"],
          "address" => domain_verified ? place["address"] : nil,
          "phone" => domain_verified ? place["phone"] : nil,
          "official_domain_match" => domain_verified
        }.compact
      )
    rescue StandardError => e
      failed_sources << { "source" => "first_party_extract", "error" => sanitize_error(e.message) }
    end

    def fetch_yelp_full_menu(place, source_payloads, failed_sources)
      return unless place["name"].present? && place["address"].present?

      search_res = get_serpapi(engine: "yelp", find_desc: place["name"], find_loc: place["address"])
      top_biz = Array(search_res["organic_results"]).first
      yelp_place_id = top_biz && (Array(top_biz["place_ids"]).first || top_biz["place_id"])
      return unless yelp_place_id

      yelp_res = get_serpapi(engine: "yelp_place", place_id: yelp_place_id, full_menu: "true")
      menus = parse_yelp_menus(yelp_res)
      return if menus.empty?

      place_results = yelp_res["place_results"] || {}
      # Documented `yelp_place&full_menu=true` may omit `place_results`; fall back to
      # real metadata from the matching Yelp search result (`top_biz`), never from `place`.
      candidate_name = place_results["name"] || place_results["title"] || top_biz["title"]
      candidate_address = place_results["address"] || top_biz["address"]
      candidate_phone = place_results["phone"] || top_biz["phone"]
      candidate_lat = place_results.dig("gps_coordinates", "latitude") || top_biz.dig("gps_coordinates", "latitude")
      candidate_lng = place_results.dig("gps_coordinates", "longitude") || top_biz.dig("gps_coordinates", "longitude")

      source_payloads << {
        "source" => "yelp_full_menu",
        "source_url" => place_results["link"] || top_biz["link"] || yelp_res.dig("full_menu_results", "menus", 0, "link"),
        "price_context" => "dine_in",
        "candidate_identity" => {
          "name" => candidate_name,
          "address" => candidate_address,
          "phone" => candidate_phone,
          "lat" => candidate_lat,
          "lng" => candidate_lng
        }.compact,
        "menus" => menus
      }
    rescue StandardError => e
      failed_sources << { "source" => "yelp_full_menu", "error" => sanitize_error(e.message) }
    end

    def parse_doordash_menus(dd_res)
      place_results = dd_res["place_results"].is_a?(Hash) ? dd_res["place_results"] : {}
      raw_sections = Array(place_results["menu_sections"]) +
                     Array(dd_res["menu_sections"]) +
                     Array(dd_res["menu_categories"]) +
                     Array(dd_res["categories"]) +
                     Array(dd_res["menu"])

      menus_meta = Array(place_results["menus"]) + Array(dd_res["menus"])
      primary_menu = menus_meta.find { |m| m.is_a?(Hash) && (m["active"] || m["is_default"]) } || menus_meta.first
      menu_name = (primary_menu.is_a?(Hash) && (primary_menu["title"] || primary_menu["name"])).to_s.strip.presence || "Main Menu"

      categories = raw_sections.filter_map do |cat|
        next unless cat.is_a?(Hash)

        raw_items = cat.key?("menu_items") ? Array(cat["menu_items"]) : Array(cat["items"])
        items = raw_items.filter_map do |it|
          next unless it.is_a?(Hash)

          item_name = (it["title"] || it["name"]).to_s.strip
          next if item_name.empty?

          price_val, price_text, variants = extract_item_price(it, section_hint: cat["title"] || cat["name"])
          {
            "name" => item_name,
            "price" => price_val,
            "price_text" => price_text,
            "variants" => (variants unless variants.empty?),
            "description" => it["description"]
          }.compact
        end
        next if items.empty?

        { "name" => cat["title"] || cat["name"] || "Menu", "items" => items }
      end
      categories.empty? ? [] : [{ "name" => menu_name, "categories" => categories }]
    end

    def parse_yelp_menus(yelp_res)
      full_menu_obj = yelp_res["full_menu_results"] || yelp_res["full_menu"] || {}
      raw_sections = Array(full_menu_obj["sections"]) + Array(yelp_res["menu"])
      if raw_sections.empty? && Array(full_menu_obj["popular_items"]).any?
        raw_sections = [{ "title" => "Popular Items", "items" => full_menu_obj["popular_items"] }]
      end

      categories = raw_sections.filter_map do |sec|
        items = Array(sec["items"]).filter_map do |it|
          # Documented Yelp Place full_menu_results items use `title` (with fallback to `name`)
          item_name = (it["title"] || it["name"]).to_s.strip
          next if item_name.empty?

          price_val, price_text, variants = extract_item_price(it, section_hint: sec["title"] || sec["name"])
          {
            "name" => item_name,
            "price" => price_val,
            "price_text" => price_text,
            "variants" => (variants unless variants.empty?),
            "description" => it["description"]
          }.compact
        end
        next if items.empty?

        { "name" => sec["title"] || sec["name"] || "Menu", "items" => items }
      end
      categories.empty? ? [] : [{ "name" => "Main Menu", "categories" => categories }]
    end

    def extract_item_price(it, section_hint: nil)
      raw_price = it["price"]
      extracted = it["extracted_price"]
      explicit_variants = normalize_explicit_variants(it["variants"] || it["options"])

      if extracted.is_a?(Numeric)
        p_val = extracted.to_f
        p_txt = raw_price.is_a?(String) && raw_price.strip.present? ? raw_price.strip : Reconciliation::PriceParser.format_usd(p_val)
        return [p_val, p_txt, explicit_variants]
      end

      if raw_price.is_a?(Numeric)
        p_val = raw_price.to_f
        return [p_val, Reconciliation::PriceParser.format_usd(p_val), explicit_variants]
      end

      parsed = Reconciliation::PriceParser.extract(raw_price.to_s, section_hint: section_hint, allow_bare_numeric: true)
      variants = explicit_variants.any? ? explicit_variants : parsed.variants
      [parsed.price, parsed.price_text || raw_price.to_s.strip.presence, variants]
    end

    def normalize_explicit_variants(raw_variants)
      Array(raw_variants).filter_map do |v|
        next unless v.is_a?(Hash)

        label = (v["label"] || v["name"] || v["title"]).to_s.strip
        next if label.empty?

        price_val = if v["price"].is_a?(Numeric)
                      v["price"].to_f
                    elsif v["extracted_price"].is_a?(Numeric)
                      v["extracted_price"].to_f
                    else
                      Reconciliation::PriceParser.extract(v["price"].to_s, allow_bare_numeric: true).price
                    end
        {
          "label" => label,
          "price" => price_val,
          "price_text" => v["price_text"].presence || Reconciliation::PriceParser.format_usd(price_val)
        }.compact
      end
    end

    def same_official_domain?(candidate_url, website_url)
      return false if candidate_url.to_s.strip.empty? || website_url.to_s.strip.empty?

      c_host = URI.parse(candidate_url.to_s.strip).host.to_s.downcase.sub(/\Awww\./, "")
      w_host = URI.parse(website_url.to_s.strip).host.to_s.downcase.sub(/\Awww\./, "")
      return false if c_host.empty? || w_host.empty?

      c_host == w_host || c_host.end_with?(".#{w_host}")
    rescue URI::InvalidURIError
      false
    end

    def sanitize_error(msg)
      text = msg.to_s
      text = text.gsub(@api_key, "[REDACTED]") unless @api_key.empty?
      text.gsub(/api_key=[^&\s]+/i, "api_key=[REDACTED]")
    end

    def get_serpapi(params)
      uri = URI.parse(@base_url)
      uri.query = URI.encode_www_form(params.merge(api_key: @api_key).compact)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = (uri.scheme == "https")
      http.open_timeout = 10
      http.read_timeout = 30
      http.max_retries = 0
      res = http.request(Net::HTTP::Get.new(uri.request_uri))
      raise Error, "SerpApi HTTP #{res.code}" unless res.code.to_i.between?(200, 299)

      JSON.parse(res.body)
    rescue JSON::ParserError
      raise Error, "SerpApi returned malformed JSON"
    rescue StandardError => e
      raise e if e.is_a?(Error)

      raise Error, sanitize_error("#{e.class}: #{e.message}")
    end
  end
end
