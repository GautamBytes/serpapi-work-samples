# frozen_string_literal: true

class ApplicationController < ActionController::API
  before_action :reject_query_string_credentials!
  before_action :authenticate_caller!
  after_action :set_api_security_headers

  rescue_from Security::AccessControl::UnauthorizedError do |e|
    render json: { error: "unauthorized", message: e.message }, status: :unauthorized
  end

  rescue_from Security::AccessControl::ForbiddenError do |e|
    render json: { error: "forbidden", message: e.message }, status: :forbidden
  end

  rescue_from ActiveRecord::RecordNotFound do |e|
    render json: { error: "not_found", message: e.message }, status: :not_found
  end

  rescue_from Batches::InsufficientCreditsError do |e|
    render json: { error: "insufficient_credits", message: e.message }, status: :payment_required
  end

  rescue_from Batches::ValidationError do |e|
    render json: { error: "validation_error", message: e.message }, status: :unprocessable_entity
  end

  rescue_from SerpApi::Error do |e|
    render json: { error: "serpapi_error", message: e.message }, status: :bad_gateway
  end

  private

  attr_reader :current_principal

  def set_api_security_headers
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["Referrer-Policy"] = "no-referrer"
    response.headers["Cache-Control"] ||= "no-store"
  end

  def reject_query_string_credentials!
    if request.query_parameters.key?("api_key") || request.query_parameters.key?("token")
      render json: {
        error: "invalid_credential_transport",
        message: "Credentials must not be passed in URL query strings; send X-SerpApi-Key or Authorization header."
      }, status: :bad_request
    end
  end

  def authenticate_caller!
    @current_principal = Security::AccessControl.authenticate!(request)
  end

  def caller_serpapi_key
    request.headers["X-SerpApi-Key"].presence
  end

  def resolve_live_api_key!(mode:)
    return nil unless mode == "live"

    Security::AccessControl.authorize_live_server_key!(
      current_principal,
      caller_supplied_key: caller_serpapi_key
    )
    caller_serpapi_key || ENV["SERPAPI_API_KEY"].presence
  end

  def find_authorized_batch!(public_id)
    batch = Batch.find_by!(public_id: public_id)
    Security::AccessControl.authorize_batch_access!(current_principal, batch)
    batch
  end
end
