# frozen_string_literal: true

require "json"
require "net/http"
require "uri"

module SerpApi
  class Client
    DEFAULT_BASE_URL = "https://serpapi.com"
    # SerpApi server-side timeout is 90s; keep client read timeout strictly higher
    # to avoid premature client aborts (serpapi-javascript #59 / #60).
    DEFAULT_READ_TIMEOUT = 100
    DEFAULT_OPEN_TIMEOUT = 15

    attr_reader :api_key, :base_url

    def initialize(api_key:, base_url: DEFAULT_BASE_URL, read_timeout: DEFAULT_READ_TIMEOUT, open_timeout: DEFAULT_OPEN_TIMEOUT)
      @api_key = api_key
      @base_url = base_url.chomp("/")
      @read_timeout = read_timeout
      @open_timeout = open_timeout
    end

    def account
      raise ClientError, "SERPAPI_API_KEY is required for live mode" if api_key.to_s.strip.empty?

      raw = get_json("/account.json", { api_key: api_key }, ambiguous_on_transport_error: false, allow_http_retries: true)
      AccountProjector.project(raw)
    end

    def submit_async(params, caller_row_id: nil)
      raise ClientError, "SERPAPI_API_KEY is required for live mode" if api_key.to_s.strip.empty?

      query = params.transform_keys(&:to_s).merge("async" => "true", "api_key" => api_key)
      # Paid submission: strictly disable Net::HTTP implicit retries (max_retries = 0)
      # so a mid-response socket drop NEVER silently bills a second search credit.
      payload = get_json("/search.json", query, ambiguous_on_transport_error: true, allow_http_retries: false)

      search_id = payload.dig("search_metadata", "id")
      if search_id.to_s.strip.empty?
        raise AmbiguousAcceptanceError, "SerpApi returned 200 OK without search_metadata.id (row=#{caller_row_id})"
      end

      payload
    end

    def fetch_archive(search_id)
      raise ClientError, "SERPAPI_API_KEY is required for live mode" if api_key.to_s.strip.empty?

      get_json("/searches/#{URI.encode_uri_component(search_id.to_s)}.json", { api_key: api_key }, ambiguous_on_transport_error: false, allow_http_retries: true)
    end

    private

    def get_json(path, query_params, ambiguous_on_transport_error:, allow_http_retries:)
      uri = URI.parse("#{base_url}#{path}")
      uri.query = URI.encode_www_form(query_params.compact)

      response = perform_http_get(uri, allow_http_retries: allow_http_retries)
      handle_response(response, ambiguous_on_transport_error: ambiguous_on_transport_error)
    rescue Net::ReadTimeout, EOFError, IOError, Errno::ECONNRESET, Errno::EPIPE, OpenSSL::SSL::SSLError => e
      if ambiguous_on_transport_error
        raise AmbiguousAcceptanceError, "Transport interrupted before search_id confirmed (#{e.class}: #{sanitize_message(e.message)})"
      end

      raise TransientServerError, "Transient transport error during read (#{e.class}: #{sanitize_message(e.message)})"
    rescue Net::OpenTimeout, Errno::ECONNREFUSED, SocketError => e
      raise TransientServerError, "Unable to connect to SerpApi (#{e.class}: #{sanitize_message(e.message)})"
    end

    def perform_http_get(uri, allow_http_retries: false)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = @open_timeout
      http.read_timeout = @read_timeout
      http.max_retries = allow_http_retries ? 1 : 0

      request = Net::HTTP::Get.new(uri.request_uri)
      request["Accept"] = "application/json"
      request["User-Agent"] = "SerpApi-Bulk-Search-Prototype/1.0"
      http.request(request)
    end

    def handle_response(response, ambiguous_on_transport_error:)
      code = response.code.to_i
      body = response.body.to_s

      case code
      when 200..299
        parse_json_body(body, ambiguous_on_transport_error: ambiguous_on_transport_error)
      when 429
        raise RateLimitError, "SerpApi rate limit exceeded (HTTP 429): #{extract_error_message(body)}"
      when 500..599
        if ambiguous_on_transport_error && !explicitly_rejected_before_acceptance?(response, body)
          raise AmbiguousAcceptanceError,
                "Uncertain upstream server error (HTTP #{code}) during paid async submission; acceptance unconfirmed: #{extract_error_message(body)}"
        end

        raise TransientServerError, "SerpApi server error (HTTP #{code}): #{extract_error_message(body)}"
      else
        raise ClientError, "SerpApi rejected request (HTTP #{code}): #{extract_error_message(body)}"
      end
    end

    # Only treat a 5xx on a paid submission as safely retryable when the upstream
    # explicitly proves the search was rejected before acceptance/billing.
    def explicitly_rejected_before_acceptance?(response, body)
      header_flag = response.respond_to?(:[]) ? response["X-SerpApi-Accepted"] : nil
      return true if header_flag.to_s.downcase == "false"

      parsed = JSON.parse(body)
      parsed.is_a?(Hash) && parsed["accepted"] == false
    rescue JSON::ParserError
      false
    end

    def parse_json_body(body, ambiguous_on_transport_error:)
      JSON.parse(body)
    rescue JSON::ParserError => e
      if ambiguous_on_transport_error
        raise AmbiguousAcceptanceError, "Truncated or invalid JSON response during async submission (#{e.message})"
      end

      raise TransientServerError, "Invalid JSON response from SerpApi (#{e.message})"
    end

    def extract_error_message(body)
      parsed = JSON.parse(body)
      sanitize_message(parsed["error"] || body.slice(0, 200))
    rescue JSON::ParserError
      sanitize_message(body.slice(0, 200))
    end

    def sanitize_message(msg)
      text = msg.to_s
      text = text.gsub(@api_key.to_s, "[REDACTED]") unless @api_key.to_s.empty?
      text.gsub(/api_key=[^&\s]+/i, "api_key=[REDACTED]")
    end
  end
end
