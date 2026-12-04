# frozen_string_literal: true

require "csv"
require "json"

module Batches
  class Creator
    Result = Struct.new(:batch, :created, keyword_init: true)

    def initialize(client:, resolver: nil)
      @client = client
      @resolver = resolver
    end

    def call(
      name:,
      rows: nil,
      csv_content: nil,
      mode: "simulator",
      owner_id: "local_operator",
      idempotency_key: nil,
      webhook_url: nil,
      webhook_secret: nil,
      sla_processing_seconds: 86_400,
      credit_budget_limit: nil,
      allow_over_budget: false
    )
      if idempotency_key.present?
        existing = Batch.find_by(idempotency_key: idempotency_key)
        if existing
          raise Security::AccessControl::ForbiddenError, "Idempotency key belongs to another owner" if existing.owner_id != owner_id

          return Result.new(batch: existing, created: false)
        end
      end

      validated_webhook_url = if webhook_url.present?
                                resolver_arg = @resolver || WebhookUrlValidator.default_resolver || Resolv
                                WebhookUrlValidator.validate!(webhook_url, resolver: resolver_arg)
                              end

      normalized_rows = parse_input_rows(rows: rows, csv_content: csv_content)
      raise ValidationError, "Batch must contain at least one row" if normalized_rows.empty?

      max_rows = ENV.fetch("MAX_BATCH_ROWS", "25000").to_i
      if max_rows.positive? && normalized_rows.size > max_rows
        raise ValidationError, "Batch contains #{normalized_rows.size} rows, exceeding MAX_BATCH_ROWS limit of #{max_rows}"
      end

      validate_unique_caller_row_ids!(normalized_rows)

      account_snapshot = SerpApi::AccountProjector.project(@client.account)
      enforce_credit_preflight!(
        row_count: normalized_rows.size,
        account_snapshot: account_snapshot,
        credit_budget_limit: credit_budget_limit,
        allow_over_budget: allow_over_budget
      )

      batch = nil
      ActiveRecord::Base.transaction do
        batch = Batch.create!(
          name: name.to_s.strip.presence || "Untitled Batch",
          mode: mode,
          owner_id: owner_id,
          idempotency_key: idempotency_key.presence,
          webhook_url: validated_webhook_url,
          webhook_secret: webhook_secret.presence || (validated_webhook_url.present? ? "whsec_#{SecureRandom.hex(16)}" : nil),
          sla_processing_seconds: sla_processing_seconds.to_i.positive? ? sla_processing_seconds.to_i : 86_400,
          total_rows: normalized_rows.size,
          credit_budget_limit: credit_budget_limit&.to_i,
          preflight_account_json: account_snapshot.to_json
        )

        now = Time.current
        records = normalized_rows.map do |row|
          {
            batch_id: batch.id,
            caller_row_id: row[:caller_row_id],
            engine: row[:engine],
            query: row[:params]["q"],
            location: row[:params]["location"],
            params_json: row[:params].to_json,
            status: "pending",
            submission_attempts: 0,
            poll_attempts: 0,
            created_at: now,
            updated_at: now
          }
        end

        records.each_slice(1000) { |slice| BatchRow.insert_all!(slice) }

        batch.record_audit!(
          "preflight_checked",
          {
            total_rows: normalized_rows.size,
            total_searches_left: account_snapshot["total_searches_left"],
            account_rate_limit_per_hour: account_snapshot["account_rate_limit_per_hour"],
            credit_budget_limit: credit_budget_limit
          }
        )
      end

      Result.new(batch: batch, created: true)
    end

    private

    def parse_input_rows(rows:, csv_content:)
      return parse_csv(csv_content) if csv_content.present?
      return normalize_row_hashes(rows) if rows.is_a?(Array)

      raise ValidationError, "Provide either `rows` array or `csv_content`"
    end

    def parse_csv(csv_content)
      table = CSV.parse(csv_content.to_s, headers: true)
      raise ValidationError, "CSV must include header row" if table.headers.blank?

      table.each_with_index.filter_map do |csv_row, idx|
        hash = csv_row.to_h.transform_keys { |k| k.to_s.strip }.compact_blank
        next if hash.empty?

        caller_row_id = hash.delete("row_id") || hash.delete("caller_row_id") || "row_#{idx + 1}"
        Security::ParamSanitizer.reject_forbidden_keys!(hash, context_label: "Row #{caller_row_id}")
        engine = hash["engine"].presence || "google"
        params = hash.merge("engine" => engine)
        raise ValidationError, "Row #{caller_row_id} is missing required `q` parameter" if params["q"].blank?

        { caller_row_id: caller_row_id.to_s, engine: engine, params: params }
      end
    rescue CSV::MalformedCSVError => e
      raise ValidationError, "Malformed CSV: #{e.message}"
    end

    def normalize_row_hashes(rows)
      rows.each_with_index.map do |raw, idx|
        h = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw.to_h
        h = h.transform_keys(&:to_s)
        caller_row_id = (h["caller_row_id"] || h["row_id"] || "row_#{idx + 1}").to_s.strip
        Security::ParamSanitizer.reject_forbidden_keys!(h, context_label: "Row #{caller_row_id}")
        params = (h["params"].is_a?(Hash) ? h["params"].transform_keys(&:to_s) : h.except("caller_row_id", "row_id")).compact_blank
        engine = (params["engine"] || h["engine"] || "google").to_s.strip
        params["engine"] = engine

        raise ValidationError, "Row #{caller_row_id} is missing required `q` parameter" if params["q"].blank?

        { caller_row_id: caller_row_id, engine: engine, params: params }
      end
    end

    def validate_unique_caller_row_ids!(rows)
      seen = {}
      rows.each do |row|
        if seen[row[:caller_row_id]]
          raise ValidationError, "Duplicate caller_row_id detected: #{row[:caller_row_id]}"
        end

        seen[row[:caller_row_id]] = true
      end
    end

    def enforce_credit_preflight!(row_count:, account_snapshot:, credit_budget_limit:, allow_over_budget:)
      return if allow_over_budget

      remaining = account_snapshot["total_searches_left"]
      if remaining.is_a?(Numeric) && row_count > remaining
        raise InsufficientCreditsError,
              "Preflight rejected: batch requires #{row_count} searches, but Account API reports only #{remaining} remaining"
      end

      if credit_budget_limit.present? && row_count > credit_budget_limit.to_i
        raise InsufficientCreditsError,
              "Preflight rejected: batch requires #{row_count} searches, exceeding credit_budget_limit of #{credit_budget_limit}"
      end
    end
  end
end
