# frozen_string_literal: true

class ApplicationController < ActionController::API
  LIVE_RATE_MUTEX = Mutex.new

  before_action :reject_query_credentials!
  after_action :set_api_security_headers

  rescue_from SerpApi::MenuSourcesClient::Error do |e|
    render json: { error: "serpapi_error", message: e.message }, status: :bad_gateway
  end

  private

  def set_api_security_headers
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["Referrer-Policy"] = "no-referrer"
    response.headers["Cache-Control"] ||= "no-store"
  end

  def reject_query_credentials!
    if request.query_parameters.key?("api_key") || request.query_parameters.key?("token")
      render json: {
        error: "credentials_in_query_forbidden",
        message: "Pass credentials via X-SerpApi-Key / Authorization headers, never in URL query parameters."
      }, status: :bad_request
    end
  end

  def request_serpapi_header_key
    request.headers["X-SerpApi-Key"].presence
  end

  def presented_api_token
    auth = request.headers["Authorization"].to_s
    return auth.delete_prefix("Bearer ").strip if auth.start_with?("Bearer ")

    request.headers["X-Api-Token"].presence
  end

  def valid_operator_token?
    expected = ENV["MENU_API_TOKEN"].to_s
    token = presented_api_token.to_s
    return false if expected.empty? || token.empty?
    return false unless token.bytesize == expected.bytesize

    ActiveSupport::SecurityUtils.secure_compare(token, expected)
  end

  # Protects credit-consuming `mode=live` routes:
  # - If MENU_API_TOKEN is configured, every live call MUST present a valid Bearer/X-Api-Token.
  # - Even if MENU_API_TOKEN is unset, anonymous callers are NEVER allowed to spend the
  #   server's ENV["SERPAPI_API_KEY"]; they must supply their own X-SerpApi-Key header.
  # - Enforces a Rails.cache-backed per-minute rate limit (LIVE_RATE_LIMIT_PER_MINUTE, default 20),
  #   so swapping to :redis_cache_store scales cleanly across multiple workers.
  def authorize_live_request!
    if ENV["MENU_API_TOKEN"].present?
      unless valid_operator_token?
        render json: { error: "unauthorized", message: "Valid Bearer or X-Api-Token required for credit-consuming live routes." },
               status: :unauthorized
        return false
      end
      @resolved_live_api_key = request_serpapi_header_key || ENV["SERPAPI_API_KEY"].presence
    else
      if request_serpapi_header_key.blank?
        render json: {
          error: "unauthorized",
          message: "Live mode requires X-SerpApi-Key header (or configure MENU_API_TOKEN for operator access)."
        }, status: :unauthorized
        return false
      end
      @resolved_live_api_key = request_serpapi_header_key
    end

    if @resolved_live_api_key.blank?
      render json: { error: "missing_api_key", message: "SERPAPI_API_KEY is required for live mode." },
             status: :unprocessable_content
      return false
    end

    enforce_live_rate_limit!
  end

  def enforce_live_rate_limit!
    limit = ENV.fetch("LIVE_RATE_LIMIT_PER_MINUTE", "20").to_i
    return true if limit <= 0

    bucket_key = "menu_api:live_rate:#{Time.current.to_i / 60}"
    current_count = LIVE_RATE_MUTEX.synchronize do
      count = Rails.cache.read(bucket_key).to_i + 1
      Rails.cache.write(bucket_key, count, expires_in: 65.seconds)
      count
    end

    if current_count > limit
      render json: { error: "rate_limited", message: "Live menu rate limit exceeded (#{limit}/min)." },
             status: :too_many_requests
      return false
    end

    true
  end
end
