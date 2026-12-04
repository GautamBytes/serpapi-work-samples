# frozen_string_literal: true

module SerpApi
  # Explicit allowlist projection for SerpApi Account API responses.
  # Strips credentials and PII (api_key, account_email, account_id, billing metadata)
  # before storing snapshots or returning quota details to clients.
  class AccountProjector
    ALLOWED_QUOTA_FIELDS = %w[
      plan_name
      searches_per_month
      this_month_usage
      total_searches_left
      account_rate_limit_per_hour
      this_hour_searches
    ].freeze

    def self.project(raw_account)
      return {} unless raw_account.is_a?(Hash)

      stringified = raw_account.transform_keys(&:to_s)
      ALLOWED_QUOTA_FIELDS.each_with_object({}) do |key, out|
        out[key] = stringified[key] if stringified.key?(key)
      end
    end
  end
end
