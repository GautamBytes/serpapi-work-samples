# frozen_string_literal: true

module Security
  # Enforces one unified credential-hygiene policy across CSV and JSON batch row inputs
  # and defensively scrubs legacy stored row params/results before API or export output.
  class ParamSanitizer
    FORBIDDEN_KEYS = %w[
      api_key
      serpapi_api_key
      token
      access_token
      auth_token
      authorization
      secret
      webhook_secret
      password
    ].freeze

    def self.forbidden_key?(key)
      FORBIDDEN_KEYS.include?(key.to_s.strip.downcase)
    end

    # Raises Batches::ValidationError if any forbidden credential key appears anywhere
    # in `obj`, without ever echoing the secret value in the error message.
    def self.reject_forbidden_keys!(obj, context_label:)
      case obj
      when Hash
        obj.each do |k, v|
          if forbidden_key?(k)
            raise Batches::ValidationError,
                  "#{context_label} contains forbidden credential parameter '#{k}'. Pass credentials only via authorized request headers."
          end

          reject_forbidden_keys!(v, context_label: context_label)
        end
      when Array
        obj.each { |item| reject_forbidden_keys!(item, context_label: context_label) }
      end
    end

    # Recursively removes forbidden credential keys from stored hashes/arrays while
    # preserving all legitimate search parameters and SERP result fields.
    def self.scrub(obj)
      case obj
      when Hash
        obj.each_with_object({}) do |(k, v), cleaned|
          next if forbidden_key?(k)

          cleaned[k] = scrub(v)
        end
      when Array
        obj.map { |item| scrub(item) }
      else
        obj
      end
    end
  end
end
