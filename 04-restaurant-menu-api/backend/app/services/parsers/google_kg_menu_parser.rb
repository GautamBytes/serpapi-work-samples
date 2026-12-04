# frozen_string_literal: true

require "nokogiri"

module Parsers
  # LAYER A: Deterministic Ruby/Nokogiri HTML parser for Google Knowledge Graph menu views.
  # Covers all 4 real-world states documented by @coopers in SerpApi roadmap #1771:
  #   1. `single_menu`     -> matches google_single_menu_schema.json (`categories`)
  #   2. `multiple_menus`  -> matches google_multiple_menus_schema.json (`menus`)
  #   3. `highlights_only` -> menu highlights present without full structured menu (signals Layer B fallback)
  #   4. `no_data`         -> no KG menu block present
  class GoogleKgMenuParser
    def initialize(html, google_place_id: nil)
      @document = Nokogiri::HTML(html.to_s)
      @google_place_id = google_place_id
    end

    def parse
      place_id = @google_place_id.presence || extract_place_id

      panels = @document.css('[role="tabpanel"][data-menu-name], [role="tabpanel"]:has([data-menu-item])')
      if panels.size > 1
        menus = panels.filter_map { |panel| parse_menu_panel(panel) }
        return build_multiple_menus_response(place_id, menus) unless menus.empty?
      end

      structured_sections = @document.css('[data-menu-viewer="structured"] .menu-section, [data-attrid="kc:/local:menu"] .menu-section')
      unless structured_sections.empty?
        categories = structured_sections.filter_map { |sec| parse_category(sec) }
        return build_single_menu_response(place_id, categories) unless categories.empty?
      end

      highlight_nodes = @document.css("[data-highlight-item], .menu-highlight-card")
      unless highlight_nodes.empty?
        highlights = highlight_nodes.filter_map { |node| parse_highlight(node) }
        return build_highlights_response(place_id, highlights) unless highlights.empty?
      end

      {
        "google_place_id" => place_id,
        "menu_status" => "no_data",
        "source" => "google_knowledge_graph",
        "menus" => [],
        "highlights" => []
      }
    end

    private

    def extract_place_id
      node = @document.at_css("[data-place-id]")
      node ? node["data-place-id"].to_s.strip : nil
    end

    def parse_menu_panel(panel)
      menu_name = panel["data-menu-name"].to_s.strip
      if menu_name.empty? && panel["id"].present?
        tab = @document.at_css(%([role="tab"][aria-controls="#{panel['id']}"]))
        menu_name = tab&.text.to_s.strip
      end
      menu_name = "Main Menu" if menu_name.empty?

      categories = panel.css(".menu-section").filter_map { |sec| parse_category(sec, menu_name: menu_name) }
      return nil if categories.empty?

      { "name" => menu_name, "categories" => categories }
    end

    def parse_category(section, menu_name: nil)
      name = section["data-menu-category"].to_s.strip
      name = section.at_css(".menu-category-title, h3, h4")&.text.to_s.strip if name.empty?
      name = "Menu" if name.empty?

      items = section.css("[data-menu-item], .menu-item-card").filter_map do |card|
        parse_item_card(card, section_hint: "#{menu_name} #{name}")
      end
      return nil if items.empty?

      { "name" => name, "items" => items }
    end

    def parse_item_card(card, section_hint: nil)
      name = normalize_whitespace(card.at_css(".menu-item-name, [data-item-name], h4, strong")&.text)
      return nil if name.empty?

      raw_price = normalize_whitespace(card.at_css(".menu-item-price, [data-item-price]")&.text)
      price_info = Reconciliation::PriceParser.extract(raw_price, section_hint: section_hint)
      description = normalize_whitespace(card.at_css(".menu-item-description, [data-item-description], p")&.text)

      item = { "name" => name }
      item["price"] = price_info.price unless price_info.price.nil?
      item["price_text"] = price_info.price_text if price_info.price_text.present?
      item["variants"] = price_info.variants unless price_info.variants.empty?
      item["description"] = description unless description.empty?
      item
    end

    def parse_highlight(node)
      title = normalize_whitespace(node.at_css(".highlight-title, h4, span:first-child")&.text)
      return nil if title.empty?

      meta = normalize_whitespace(node.at_css(".highlight-meta")&.text)
      { "name" => title, "meta" => (meta unless meta.empty?) }.compact
    end

    def build_single_menu_response(place_id, categories)
      {
        "google_place_id" => place_id,
        "menu_status" => "single_menu",
        "source" => "google_knowledge_graph",
        "categories" => categories,
        "menus" => [{ "name" => "Main Menu", "categories" => categories }]
      }
    end

    def build_multiple_menus_response(place_id, menus)
      {
        "google_place_id" => place_id,
        "menu_status" => "multiple_menus",
        "source" => "google_knowledge_graph",
        "menus" => menus
      }
    end

    def build_highlights_response(place_id, highlights)
      {
        "google_place_id" => place_id,
        "menu_status" => "highlights_only",
        "source" => "google_knowledge_graph",
        "highlights" => highlights,
        "menus" => []
      }
    end

    def normalize_whitespace(text)
      text.to_s.tr("\u00A0", " ").gsub(/\s+/, " ").strip
    end
  end
end
