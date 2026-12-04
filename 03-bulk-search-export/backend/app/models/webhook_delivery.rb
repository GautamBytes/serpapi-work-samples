# frozen_string_literal: true

require "json"

class WebhookDelivery < ApplicationRecord
  STATUSES = %w[pending sending retrying delivered dead_letter].freeze
  RECOVERABLE_STATUSES = %w[pending retrying sending].freeze

  belongs_to :batch

  validates :event_type, :target_url, :payload_json, :signature_header, presence: true
  validates :status, inclusion: { in: STATUSES }

  def parsed_payload
    JSON.parse(payload_json)
  rescue JSON::ParserError
    {}
  end

  def as_api_json
    {
      id: id,
      batch_id: batch.public_id,
      event_type: event_type,
      target_url: target_url,
      signature_header: signature_header,
      status: status,
      attempts: attempts,
      last_http_status: last_http_status,
      last_error: last_error,
      next_retry_at: next_retry_at&.iso8601,
      delivered_at: delivered_at&.iso8601,
      created_at: created_at&.iso8601
    }
  end
end
