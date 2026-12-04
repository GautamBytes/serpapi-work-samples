# frozen_string_literal: true

require "nokogiri"

module Parsers
  # Deterministic parser for official first-party restaurant menu HTML and
  # SerpApi Extract API Markdown responses (including Via Carota's live /text menu).
  class FirstPartyMenuParser
    SKIP_PARAGRAPH_PATTERNS = [
      /notice of accessibility/i,
      /compatible with screen readers/i,
      /availability may vary/i,
      /\bcopyright\b/i,
      /walk-ins welcome/i,
      /a presto/i
    ].freeze

    def self.parse_html(html, source_url: nil)
      doc = Nokogiri::HTML(html.to_s)
      doc.css("script, style, nav, header, footer").remove

      root = select_primary_menu_container(doc)
      menus = []
      current_menu_name = "Main Menu"
      current_category = nil
      categories_by_menu = Hash.new { |h, k| h[k] = [] }

      root.css("h2, h3, h4, p, li").each do |el|
        next if el.name == "li" && el.at_css("p")

        text = normalize_whitespace(el.text)
        next if text.empty?

        if %w[h2 h3 h4].include?(el.name)
          if el.name == "h2" && wine_or_drinks_menu_heading?(text)
            current_menu_name = titleize_heading(text)
            current_category = nil
          elsif el.name == "h2"
            current_menu_name = "Main Menu" unless current_menu_name == "Main Menu" && categories_by_menu["Main Menu"].any?
            current_category = { "name" => titleize_heading(text), "items" => [] }
            categories_by_menu[current_menu_name] << current_category
          else
            current_category = { "name" => titleize_heading(text), "items" => [] }
            categories_by_menu[current_menu_name] << current_category
          end
        else
          next if skip_boilerplate?(text)
          next unless current_category

          # Handle inline sub-headings inside <p> (e.g., "BIRRA ALLA SPINA", "BIRRA ITALIANA")
          if inline_subheading?(text)
            current_category = { "name" => titleize_heading(text), "items" => [] }
            categories_by_menu[current_menu_name] << current_category
            next
          end

          # Handle split pipe items (e.g., "Filtered Sparkling Water $5.00 | Filtered Still Water Complimentary")
          segments = text.include?(" | ") ? text.split(" | ") : [text]
          segments.each do |segment|
            if attach_as_description?(current_category["items"].last, segment)
              current_category["items"].last["description"] = segment.strip
              next
            end

            item = parse_line_item(segment, section_hint: "#{current_menu_name} #{current_category['name']}")
            current_category["items"] << item if item
          end
        end
      end

      categories_by_menu.each do |menu_name, cats|
        non_empty = cats.reject { |c| c["items"].empty? }
        menus << { "name" => menu_name, "categories" => non_empty } unless non_empty.empty?
      end

      {
        "source" => "first_party_extract",
        "source_url" => source_url,
        "price_context" => "dine_in",
        "menus" => menus
      }
    end

    def self.parse_markdown(markdown, source_url: nil)
      menus = []
      current_menu = "Main Menu"
      current_category = nil
      categories_by_menu = Hash.new { |h, k| h[k] = [] }

      markdown.to_s.each_line do |raw_line|
        line = normalize_whitespace(raw_line)
        next if line.empty?

        if (m = line.match(/^(#+)\s+(.+)$/))
          level = m[1].length
          heading = m[2].strip
          next if heading.match?(/plain[- ]text menu/i)

          if level <= 2 && wine_or_drinks_menu_heading?(heading)
            current_menu = titleize_heading(heading)
            current_category = { "name" => current_menu, "items" => [] }
            categories_by_menu[current_menu] << current_category
          else
            current_category = { "name" => titleize_heading(heading), "items" => [] }
            categories_by_menu[current_menu] << current_category
          end
        else
          cleaned = line.sub(/^[-*•]\s+/, "")
          next if skip_boilerplate?(cleaned) || !current_category

          item = parse_line_item(cleaned, section_hint: "#{current_menu} #{current_category['name']}")
          current_category["items"] << item if item
        end
      end

      categories_by_menu.each do |menu_name, cats|
        non_empty = cats.reject { |c| c["items"].empty? }
        menus << { "name" => menu_name, "categories" => non_empty } unless non_empty.empty?
      end

      {
        "source" => "first_party_extract",
        "source_url" => source_url,
        "price_context" => "dine_in",
        "menus" => menus
      }
    end

    def self.select_primary_menu_container(doc)
      blocks = doc.css(".sqs-block-html, main, article")
      return doc if blocks.empty?

      blocks.max_by { |blk| blk.css("p, li").size } || doc
    end

    def self.parse_line_item(line, section_hint:)
      price_info = Reconciliation::PriceParser.extract(line, section_hint: section_hint)
      body = price_info.stripped_text
      return nil if body.empty?

      name, description = split_name_and_description(body)
      return nil if name.empty?

      item = { "name" => name }
      item["price"] = price_info.price unless price_info.price.nil?
      item["price_text"] = price_info.price_text if price_info.price_text.present?
      item["variants"] = price_info.variants unless price_info.variants.empty?
      item["description"] = description if description.present?
      item
    end

    def self.split_name_and_description(body)
      # Pattern 1: "dish name. ingredient description" (Via Carota food format)
      if (m = body.match(/\A([^.]{2,65})\.\s+(.+)\z/))
        return [m[1].strip, m[2].sub(/\.\z/, "").strip]
      end

      # Pattern 2: "Wine Name • Region" or "Wine Name – Region"
      if (m = body.match(/\A([^•–—]{3,90})\s+[•–—]\s+(.+)\z/))
        return [m[1].strip, m[2].strip]
      end

      # Pattern 3: "Dish Name - description"
      if (m = body.match(/\A([^-]{2,65})\s+-\s+(.+)\z/))
        return [m[1].strip, m[2].strip]
      end

      # Pattern 4: "ALL CAPS DRINK NAME Description" (e.g. "SBAGLIATO Campari, vermouth")
      if (m = body.match(/\A([A-Z0-9'’ ]{3,35}?)\s+([A-Z][a-z].+)\z/))
        return [m[1].strip, m[2].strip]
      end

      [body.sub(/\.\z/, "").strip, nil]
    end

    def self.attach_as_description?(prev_item, segment)
      return false unless prev_item && prev_item["price"] && prev_item["description"].nil?
      return false if segment.match?(Reconciliation::PriceParser::DOLLAR_REGEX) || segment.match?(/\bcomplimentary\b/i)

      cleaned = segment.strip
      # All-caps short tokens (e.g. "BICICLETTA", "CONTESSA") are standalone unpriced items, not descriptions.
      return false if cleaned == cleaned.upcase && cleaned.length <= 35

      true
    end

    def self.inline_subheading?(text)
      !text.match?(Reconciliation::PriceParser::DOLLAR_REGEX) &&
        text.length <= 32 &&
        text.match?(/\A(BIRRA\s+ALLA\s+SPINA|BIRRA\s+ITALIANA)\z/i)
    end

    def self.wine_or_drinks_menu_heading?(text)
      text.match?(/\A(lista\s+del\s+vini|wine\s+list|drinks|beverages|cocktails)\z/i)
    end

    def self.skip_boilerplate?(text)
      SKIP_PARAGRAPH_PATTERNS.any? { |pat| text.match?(pat) }
    end

    def self.titleize_heading(text)
      cleaned = text.strip
      return "Specials" if cleaned.casecmp("specials").zero?
      return "Pasta" if cleaned.casecmp("pasta").zero?

      minor = %w[del dei della delle di e al alla in of and &]
      cleaned.split.each_with_index.map do |w, idx|
        down = w.downcase
        idx.positive? && minor.include?(down) ? down : w.capitalize
      end.join(" ")
    end

    def self.normalize_whitespace(text)
      text.to_s.tr("\u00A0", " ").gsub(/\s+/, " ").strip
    end
  end
end
