# frozen_string_literal: true

module Exports
  # Flattens heterogeneous SerpApi engine payloads (google, google_maps, google_shopping, etc.)
  # into a uniform analyst-ready tabular schema while GUARANTEEING lossless retention of
  # failed, stuck_sla, needs_review, pending, and zero-result rows with their caller_row_id.
  class SerpFlattener
    FORMULA_TRIGGER_REGEX = /\A[\s]*[=+\-@\t\r]/

    CSV_HEADERS = %w[
      caller_row_id
      row_status
      engine
      query
      location
      serpapi_search_id
      serpapi_inspect_url
      submission_attempts
      poll_attempts
      error_code
      error_message
      item_type
      item_position
      item_title
      item_link
      item_source
      item_price
      item_rating
      item_reviews
      item_address
      item_snippet
    ].freeze

    def self.sanitize_csv_cell(value)
      return value unless value.is_a?(String)
      return value if value.empty?

      value.match?(FORMULA_TRIGGER_REGEX) ? "'#{value}" : value
    end

    def self.sanitize_csv_row(row_values)
      row_values.map { |cell| sanitize_csv_cell(cell) }
    end

    def self.flatten_row(batch_row)
      base = [
        batch_row.caller_row_id,
        batch_row.status,
        batch_row.engine,
        batch_row.query,
        batch_row.location,
        batch_row.serpapi_search_id,
        batch_row.serpapi_inspect_url,
        batch_row.submission_attempts,
        batch_row.poll_attempts,
        batch_row.error_code,
        batch_row.error_message
      ]

      result = batch_row.parsed_result
      unless batch_row.status == "succeeded" && result.is_a?(Hash)
        return [sanitize_csv_row(base + Array.new(10))]
      end

      items = extract_items(batch_row.engine, result)
      return [sanitize_csv_row(base + ["empty_result", nil, nil, nil, nil, nil, nil, nil, nil, nil])] if items.empty?

      items.map { |item| sanitize_csv_row(base + item) }
    end

    def self.extract_items(engine, result)
      case engine
      when "google_maps"
        Array(result["local_results"]).each_with_index.map do |item, idx|
          [
            "local_result",
            item["position"] || (idx + 1),
            item["title"],
            item["website"] || item["link"],
            item["type"],
            item["price"],
            item["rating"],
            item["reviews"],
            item["address"],
            item["description"]
          ]
        end
      when "google_shopping"
        Array(result["shopping_results"]).each_with_index.map do |item, idx|
          [
            "shopping_result",
            item["position"] || (idx + 1),
            item["title"],
            item["link"] || item["product_link"],
            item["source"],
            item["price"] || item["extracted_price"],
            item["rating"],
            item["reviews"],
            nil,
            item["snippet"] || item["delivery"]
          ]
        end
      else
        extract_generic_items(result)
      end
    end

    def self.extract_generic_items(result)
      if result["organic_results"].is_a?(Array) && !result["organic_results"].empty?
        return result["organic_results"].each_with_index.map do |item, idx|
          [
            "organic_result",
            item["position"] || (idx + 1),
            item["title"],
            item["link"],
            item["source"] || item["displayed_link"],
            nil,
            nil,
            nil,
            nil,
            item["snippet"]
          ]
        end
      end

      if result["local_results"].is_a?(Array) && !result["local_results"].empty?
        return extract_items("google_maps", result)
      end

      if result["shopping_results"].is_a?(Array) && !result["shopping_results"].empty?
        return extract_items("google_shopping", result)
      end

      []
    end
  end
end
