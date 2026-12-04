# frozen_string_literal: true

require "json"

class MenuSnapshot < ApplicationRecord
  MODES = %w[fixture live].freeze

  validates :google_place_id, presence: true, uniqueness: { scope: :mode }
  validates :mode, presence: true, inclusion: { in: MODES }
  validates :restaurant_name, :menu_status, :canonical_json, :refreshed_at, presence: true

  def canonical_payload
    JSON.parse(canonical_json)
  rescue JSON::ParserError
    {}
  end
end
