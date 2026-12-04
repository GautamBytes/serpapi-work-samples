# frozen_string_literal: true

module Reconciliation
  # Physical location identity gate preventing cross-branch false merges
  # across Google Maps, DoorDash Store, Yelp Full Menu, and First-Party URLs.
  class EntityMatcher
    MAX_DISTANCE_METERS = 250.0
    MIN_NAME_SIMILARITY = 0.45

    STREET_ABBREVIATIONS = {
      "street" => "st", "avenue" => "ave", "boulevard" => "blvd",
      "road" => "rd", "drive" => "dr", "lane" => "ln",
      "court" => "ct", "place" => "pl", "square" => "sq",
      "parkway" => "pkwy", "terrace" => "ter", "circle" => "cir",
      "highway" => "hwy", "plaza" => "plz", "extension" => "ext",
      "north" => "n", "south" => "s", "east" => "e", "west" => "w",
      "northeast" => "ne", "northwest" => "nw", "southeast" => "se", "southwest" => "sw"
    }.freeze

    DIRECTION_TOKENS = %w[n s e w ne nw se sw].freeze
    SUFFIX_TOKENS = %w[st ave blvd rd dr ln ct pl sq pkwy way ter cir hwy plz ext].freeze

    StreetParts = Struct.new(:number, :direction, :core_tokens, :suffix, keyword_init: true)
    Decision = Struct.new(:matched, :confidence, :reasons, :distance_meters, keyword_init: true)

    def self.match(canonical_place, candidate)
      reasons = []
      distance = compute_distance(canonical_place, candidate)

      # 1. Hard GPS distance gate (>250m = different physical branch)
      if distance && distance > MAX_DISTANCE_METERS
        reasons << "distance_exceeded_#{MAX_DISTANCE_METERS.to_i}m (#{distance.round(1)}m)"
        return Decision.new(matched: false, confidence: 0.0, reasons: reasons, distance_meters: distance.round(1))
      end

      # 2. Hard street-number, direction, core-name, and suffix gates when both addresses exist
      c_parts = parse_street_parts(canonical_place["address"])
      t_parts = parse_street_parts(candidate["address"])

      if c_parts.number && t_parts.number && c_parts.number != t_parts.number
        reasons << "branch_address_mismatch (expected #{canonical_place['address']}, got #{candidate['address']})"
        return Decision.new(matched: false, confidence: 0.05, reasons: reasons, distance_meters: distance&.round(1))
      end

      if c_parts.direction && t_parts.direction && c_parts.direction != t_parts.direction
        reasons << "street_direction_mismatch (expected #{c_parts.direction}, got #{t_parts.direction})"
        return Decision.new(matched: false, confidence: 0.05, reasons: reasons, distance_meters: distance&.round(1))
      end

      if c_parts.core_tokens.any? && t_parts.core_tokens.any? && c_parts.core_tokens != t_parts.core_tokens
        reasons << "street_name_mismatch (expected #{c_parts.core_tokens.join(' ')}, got #{t_parts.core_tokens.join(' ')})"
        return Decision.new(matched: false, confidence: 0.05, reasons: reasons, distance_meters: distance&.round(1))
      end

      if c_parts.suffix && t_parts.suffix && c_parts.suffix != t_parts.suffix
        reasons << "street_suffix_mismatch (expected #{c_parts.suffix}, got #{t_parts.suffix})"
        return Decision.new(matched: false, confidence: 0.05, reasons: reasons, distance_meters: distance&.round(1))
      end

      exact_street_match = streets_equivalent?(c_parts, t_parts)

      # 3. Hard phone mismatch gate when both have 10-digit phones and no exact full street match
      if both_have_phones?(canonical_place["phone"], candidate["phone"]) &&
         !phone_matches?(canonical_place["phone"], candidate["phone"]) &&
         !exact_street_match
        reasons << "phone_mismatch"
        return Decision.new(matched: false, confidence: 0.1, reasons: reasons, distance_meters: distance&.round(1))
      end

      # 4. Name similarity check (guards against co-located food-hall/mall tenants)
      name_sim = token_jaccard(canonical_place["name"], candidate["name"])
      if candidate["name"].present? && name_sim < MIN_NAME_SIMILARITY
        reasons << "name_mismatch (similarity=#{name_sim.round(2)})"
        return Decision.new(matched: false, confidence: name_sim.round(2), reasons: reasons, distance_meters: distance&.round(1))
      end

      score = 0.0
      corroborating_evidence = false

      if exact_street_match
        score += 0.65
        corroborating_evidence = true
        reasons << "street_number_exact_match"
        reasons << "street_name_match"
      elsif c_parts.number && t_parts.number && c_parts.number == t_parts.number
        # Street number alone (without full corroborated street name) is NOT sufficient
        score += 0.25
        reasons << "street_number_only_match"
      end

      if phone_matches?(canonical_place["phone"], candidate["phone"])
        score += 0.35
        corroborating_evidence = true
        reasons << "phone_exact_match"
      end

      if distance && distance <= MAX_DISTANCE_METERS
        score += 0.35
        corroborating_evidence = true
        reasons << "gps_within_#{MAX_DISTANCE_METERS.to_i}m (#{distance.round(1)}m)"
      end

      if candidate["official_domain_match"]
        score += 0.55
        corroborating_evidence = true
        reasons << "verified_first_party_domain"
      end

      score += (name_sim * 0.2)

      confidence = [score, 1.0].min.round(2)
      matched = corroborating_evidence && confidence >= 0.55
      reasons << "insufficient_identity_evidence" unless matched

      Decision.new(matched: matched, confidence: confidence, reasons: reasons, distance_meters: distance&.round(1))
    end

    def self.parse_street_parts(address)
      return StreetParts.new(number: nil, direction: nil, core_tokens: [], suffix: nil) if address.to_s.strip.empty?

      first_part = address.to_s.split(",").first.to_s.downcase.gsub(/[^a-z0-9\s]/, " ")
      tokens = first_part.split.map { |t| STREET_ABBREVIATIONS.fetch(t, t) }
      return StreetParts.new(number: nil, direction: nil, core_tokens: [], suffix: nil) if tokens.empty?

      number = nil
      if tokens.first.match?(/\A\d+[a-z]?\z/)
        number = tokens.shift
      end

      # Strip unit/suite trailing tokens if embedded in the first address segment (e.g. "Suite 200", "Apt 4B")
      if (unit_idx = tokens.index { |t| %w[ste suite apt unit fl floor bldg].include?(t) })
        tokens = tokens[0...unit_idx]
      end

      direction = nil
      if tokens.size > 1 && DIRECTION_TOKENS.include?(tokens.first)
        direction = tokens.shift
      elsif tokens.size > 1 && DIRECTION_TOKENS.include?(tokens.last)
        direction = tokens.pop
      end

      suffix_parts = []
      while tokens.size > 1 && SUFFIX_TOKENS.include?(tokens.last)
        suffix_parts.unshift(tokens.pop)
      end
      suffix = suffix_parts.empty? ? nil : suffix_parts.join(" ")

      StreetParts.new(
        number: number,
        direction: direction,
        core_tokens: tokens,
        suffix: suffix
      )
    end

    def self.streets_equivalent?(a, b)
      return false unless a.number && b.number && a.number == b.number
      return false if a.core_tokens.empty? || b.core_tokens.empty?
      return false unless a.core_tokens == b.core_tokens
      return false if a.direction && b.direction && a.direction != b.direction
      return false if a.suffix && b.suffix && a.suffix != b.suffix

      true
    end

    def self.both_have_phones?(a, b)
      a.to_s.gsub(/\D/, "").last(10).length == 10 && b.to_s.gsub(/\D/, "").last(10).length == 10
    end

    def self.phone_matches?(a, b)
      da = a.to_s.gsub(/\D/, "").last(10)
      db = b.to_s.gsub(/\D/, "").last(10)
      da.length == 10 && da == db
    end

    def self.token_jaccard(a, b)
      ta = normalize_name_tokens(a)
      tb = normalize_name_tokens(b)
      return 0.0 if ta.empty? || tb.empty?

      (ta & tb).size.to_f / (ta | tb).size
    end

    def self.normalize_name_tokens(name)
      stop = %w[the restaurant cafe bar bistro kitchen grill nyc]
      name.to_s.downcase.gsub(/[^a-z0-9\s]/, " ").split.reject { |t| stop.include?(t) && name.to_s.split.size > 1 }.uniq
    end

    def self.compute_distance(a, b)
      lat1 = a["lat"]&.to_f
      lng1 = a["lng"]&.to_f
      lat2 = b["lat"]&.to_f
      lng2 = b["lng"]&.to_f
      return nil unless lat1 && lng1 && lat2 && lng2 && lat1 != 0.0 && lat2 != 0.0

      rad = Math::PI / 180.0
      dlat = (lat2 - lat1) * rad
      dlng = (lng2 - lng1) * rad
      h = Math.sin(dlat / 2)**2 + Math.cos(lat1 * rad) * Math.cos(lat2 * rad) * Math.sin(dlng / 2)**2
      6_371_000.0 * 2.0 * Math.atan2(Math.sqrt(h), Math.sqrt(1.0 - h))
    end
  end
end
