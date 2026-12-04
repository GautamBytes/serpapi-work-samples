# frozen_string_literal: true

module Reconciliation
  # Deterministic currency & multi-price variant parser.
  # Handles real-world menu quirks verified in Via Carota & DoorDash/Yelp menus:
  # - Standard: "$12.99", "$23", "$23.00"
  # - Bare numeric JSON values (when allow_bare_numeric: true): "12.99", 12.99
  # - Typographic whitespace: "$ 270"
  # - Multi-price variants: "$19 $68" (Glass/Bottle), "$19 $29 $76" (Glass/Quartino/Bottle)
  # - Non-numeric price tokens: "Complimentary", "Market Price", "MP"
  class PriceParser
    DOLLAR_REGEX = /\$\s*(\d+(?:\.\d{1,2})?)/
    BARE_NUMERIC_REGEX = /\A(\d+(?:\.\d{1,2})?)\z/

    Result = Struct.new(:price, :price_text, :variants, :stripped_text, keyword_init: true)

    def self.extract(raw_text, section_hint: nil, allow_bare_numeric: false)
      text = raw_text.to_s.tr("\u00A0", " ").strip
      return Result.new(price: nil, price_text: nil, variants: [], stripped_text: "") if text.empty?

      if text.match?(/\bcomplimentary\b/i) && !text.match?(DOLLAR_REGEX)
        stripped = text.gsub(/\bcomplimentary\b/i, "").gsub(/\s+/, " ").strip
        return Result.new(price: 0.0, price_text: "Complimentary", variants: [], stripped_text: stripped)
      end

      if text.match?(/\b(market\s+price|m\.?p\.?)\b/i) && !text.match?(DOLLAR_REGEX)
        stripped = text.gsub(/\b(market\s+price|m\.?p\.?)\b/i, "").gsub(/\s+/, " ").strip
        return Result.new(price: nil, price_text: "Market Price", variants: [], stripped_text: stripped)
      end

      matches = text.scan(DOLLAR_REGEX).flatten.map(&:to_f)
      if matches.empty?
        if allow_bare_numeric && (m = text.match(BARE_NUMERIC_REGEX))
          amount = m[1].to_f
          return Result.new(price: amount, price_text: format_usd(amount), variants: [], stripped_text: "")
        end
        return Result.new(price: nil, price_text: nil, variants: [], stripped_text: text)
      end

      stripped = text.gsub(DOLLAR_REGEX, "").gsub(/[–—•|]+\s*$/, "").gsub(/\s+/, " ").strip

      if matches.size == 1
        amount = matches.first
        return Result.new(
          price: amount,
          price_text: format_usd(amount),
          variants: [],
          stripped_text: stripped
        )
      end

      labels = infer_variant_labels(matches.size, section_hint)
      variants = matches.each_with_index.map do |amount, idx|
        {
          "label" => labels[idx],
          "price" => amount,
          "price_text" => format_usd(amount)
        }
      end

      Result.new(
        price: matches.first,
        price_text: matches.map { |m| format_usd(m) }.join(" / "),
        variants: variants,
        stripped_text: stripped
      )
    end

    def self.format_usd(amount)
      return nil if amount.nil?

      rounded = amount.round(2)
      (rounded % 1).zero? ? "$#{rounded.to_i}" : format("$%.2f", rounded)
    end

    def self.infer_variant_labels(count, section_hint)
      hint = section_hint.to_s.downcase
      wine_like = hint.match?(/vin|wine|spumant|bianc|ross|drink|bar/)
      if wine_like && count == 2
        %w[Glass Bottle]
      elsif wine_like && count == 3
        %w[Glass Quartino Bottle]
      else
        Array.new(count) { |i| "Option #{i + 1}" }
      end
    end
  end
end
