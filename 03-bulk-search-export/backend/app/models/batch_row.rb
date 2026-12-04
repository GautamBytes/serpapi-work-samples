# frozen_string_literal: true

require "json"

class BatchRow < ApplicationRecord
  STATUSES = %w[
    pending
    dispatching
    submitted
    processing
    succeeded
    failed
    stuck_sla
    needs_review
  ].freeze

  TERMINAL_STATUSES = %w[succeeded failed stuck_sla needs_review].freeze
  POLLABLE_STATUSES = %w[submitted processing].freeze

  belongs_to :batch
  has_many :audit_events, dependent: :nullify

  validates :caller_row_id, presence: true, uniqueness: { scope: :batch_id }
  validates :engine, presence: true
  validates :params_json, presence: true
  validates :status, inclusion: { in: STATUSES }

  def parsed_params
    Security::ParamSanitizer.scrub(JSON.parse(params_json))
  rescue JSON::ParserError
    {}
  end

  def parsed_result
    return nil if result_json.blank?

    Security::ParamSanitizer.scrub(JSON.parse(result_json))
  rescue JSON::ParserError
    nil
  end

  def durable_search_id?
    serpapi_search_id.present?
  end

  def terminal?
    TERMINAL_STATUSES.include?(status)
  end

  def as_api_json(include_result: false)
    payload = {
      id: id,
      caller_row_id: caller_row_id,
      engine: engine,
      query: query,
      location: location,
      params: parsed_params,
      status: status,
      serpapi_search_id: serpapi_search_id,
      serpapi_inspect_url: serpapi_inspect_url,
      submission_attempts: submission_attempts,
      poll_attempts: poll_attempts,
      error_code: error_code,
      error_message: error_message,
      submitted_at: submitted_at&.iso8601,
      last_polled_at: last_polled_at&.iso8601,
      completed_at: completed_at&.iso8601,
      updated_at: updated_at&.iso8601
    }
    payload[:result] = parsed_result if include_result
    payload
  end
end
