# frozen_string_literal: true

require "json"

class AuditEvent < ApplicationRecord
  belongs_to :batch
  belongs_to :batch_row, optional: true

  validates :event_type, presence: true

  def parsed_details
    return {} if details_json.blank?

    JSON.parse(details_json)
  rescue JSON::ParserError
    {}
  end

  def as_api_json
    {
      id: id,
      batch_id: batch.public_id,
      caller_row_id: batch_row&.caller_row_id,
      event_type: event_type,
      details: parsed_details,
      created_at: created_at&.iso8601
    }
  end
end
