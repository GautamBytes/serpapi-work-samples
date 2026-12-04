# frozen_string_literal: true

require "csv"
require "json"

module Exports
  # Constant-memory streaming export enumerator over ActiveRecord keyset batches.
  # Yields CSV or NDJSON/JSONL chunks directly into Rack response bodies without
  # buffering 10,000+ SERP payloads in Ruby heap memory.
  class Streamer
    CHUNK_SIZE = 250

    def initialize(scope:, format: "csv")
      @scope = scope
      @format = format.to_s.downcase
    end

    def content_type
      @format == "jsonl" ? "application/x-ndjson; charset=utf-8" : "text/csv; charset=utf-8"
    end

    def file_extension
      @format == "jsonl" ? "jsonl" : "csv"
    end

    def each_chunk
      return enum_for(:each_chunk) unless block_given?

      if @format == "jsonl"
        stream_jsonl { |chunk| yield chunk }
      else
        stream_csv { |chunk| yield chunk }
      end
    end

    private

    def stream_csv
      yield CSV.generate_line(SerpFlattener::CSV_HEADERS)

      @scope.find_in_batches(batch_size: CHUNK_SIZE) do |rows|
        buffer = +""
        rows.each do |row|
          SerpFlattener.flatten_row(row).each do |line|
            buffer << CSV.generate_line(line)
          end
        end
        yield buffer unless buffer.empty?
      end
    end

    def stream_jsonl
      @scope.find_in_batches(batch_size: CHUNK_SIZE) do |rows|
        buffer = +""
        rows.each do |row|
          buffer << row.as_api_json(include_result: true).to_json << "\n"
        end
        yield buffer unless buffer.empty?
      end
    end
  end
end
