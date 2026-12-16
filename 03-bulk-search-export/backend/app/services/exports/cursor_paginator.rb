# frozen_string_literal: true

require "base64"
require "json"

module Exports
  # Mixmax-style opaque keyset cursor pagination (#65) paired with
  # parameter filtering (#125: status, engine, q, location, date range).
  class CursorPaginator
    DEFAULT_LIMIT = 50
    MAX_LIMIT = 500

    Page = Struct.new(:items, :next_cursor, :has_more, :total_matching, keyword_init: true)

    def self.encode_cursor(last_id)
      Base64.urlsafe_encode64({ after_id: last_id }.to_json, padding: false)
    end

    def self.decode_cursor(cursor)
      return nil if cursor.blank?

      parsed = JSON.parse(Base64.urlsafe_decode64(cursor.to_s))
      id = parsed["after_id"].to_i
      id.positive? ? id : nil
    rescue ArgumentError, JSON::ParserError
      raise Batches::ValidationError, "Invalid pagination cursor"
    end

    def initialize(scope:, filters: {})
      @scope = scope
      @filters = filters.transform_keys(&:to_s)
    end

    def filtered_scope
      rel = @scope
      rel = rel.where(status: @filters["status"].split(",")) if @filters["status"].present?
      rel = rel.where(engine: @filters["engine"].split(",")) if @filters["engine"].present?
      if @filters["q"].present?
        pattern = "%#{ActiveRecord::Base.sanitize_sql_like(@filters['q'].downcase, "!")}%"
        rel = rel.where("LOWER(query) LIKE ? ESCAPE '!' OR LOWER(caller_row_id) LIKE ? ESCAPE '!'", pattern, pattern)
      end
      if @filters["location"].present?
        pattern = "%#{ActiveRecord::Base.sanitize_sql_like(@filters['location'].downcase, "!")}%"
        rel = rel.where("LOWER(location) LIKE ? ESCAPE '!'", pattern)
      end
      if @filters["created_after"].present?
        rel = rel.where("created_at >= ?", Time.iso8601(@filters["created_after"]))
      end
      if @filters["created_before"].present?
        rel = rel.where("created_at <= ?", Time.iso8601(@filters["created_before"]))
      end
      rel
    rescue ArgumentError => e
      raise Batches::ValidationError, "Invalid date filter: #{e.message}"
    end

    def paginate(cursor: nil, limit: DEFAULT_LIMIT)
      page_size = limit.to_i
      page_size = DEFAULT_LIMIT if page_size <= 0
      page_size = MAX_LIMIT if page_size > MAX_LIMIT

      base = filtered_scope
      total_matching = base.count

      after_id = self.class.decode_cursor(cursor)
      window = base.order(:id)
      window = window.where("id > ?", after_id) if after_id

      rows = window.limit(page_size + 1).to_a
      has_more = rows.size > page_size
      items = has_more ? rows.first(page_size) : rows
      next_cursor = has_more ? self.class.encode_cursor(items.last.id) : nil

      Page.new(
        items: items,
        next_cursor: next_cursor,
        has_more: has_more,
        total_matching: total_matching
      )
    end
  end
end
