# frozen_string_literal: true

require "json"
require "securerandom"

class Batch < ApplicationRecord
  STATUSES = %w[queued running completed completed_with_issues failed paused].freeze
  MODES = %w[simulator live].freeze

  has_many :batch_rows, dependent: :destroy
  has_many :webhook_deliveries, dependent: :destroy
  has_many :audit_events, dependent: :destroy

  before_validation :assign_public_id, on: :create

  validates :public_id, presence: true, uniqueness: true
  validates :name, presence: true
  validates :status, inclusion: { in: STATUSES }
  validates :mode, inclusion: { in: MODES }
  validates :sla_processing_seconds, numericality: { only_integer: true, greater_than: 0 }

  def preflight_account
    return nil if preflight_account_json.blank?

    SerpApi::AccountProjector.project(JSON.parse(preflight_account_json))
  rescue JSON::ParserError
    nil
  end

  def summary_counts
    grouped = batch_rows.group(:status).count
    counts = BatchRow::STATUSES.index_with { |st| grouped.fetch(st, 0) }
    counts["total_rows"] = total_rows
    counts["upstream_submissions"] = batch_rows.sum(:submission_attempts)
    counts["archive_polls"] = batch_rows.sum(:poll_attempts)
    counts["terminal_rows"] = BatchRow::TERMINAL_STATUSES.sum { |st| counts[st] }
    counts["attention_required"] = counts["needs_review"] + counts["stuck_sla"] + counts["failed"]
    counts
  end

  def refresh_status!
    counts = summary_counts
    in_flight = counts["pending"] + counts["dispatching"] + counts["submitted"] + counts["processing"]

    if in_flight.zero? && total_rows.positive?
      new_status = counts["attention_required"].zero? ? "completed" : "completed_with_issues"
      update!(status: new_status, completed_at: completed_at || Time.current)
    elsif started_at.present? && status == "queued"
      update!(status: "running")
    end

    status
  end

  def record_audit!(event_type, details = {}, row: nil)
    audit_events.create!(
      batch_row: row,
      event_type: event_type,
      details_json: details.to_json,
      created_at: Time.current
    )
  end

  def as_summary_json
    {
      id: public_id,
      name: name,
      status: status,
      mode: mode,
      idempotency_key: idempotency_key,
      webhook_url: webhook_url,
      sla_processing_seconds: sla_processing_seconds,
      credit_budget_limit: credit_budget_limit,
      preflight_account: preflight_account,
      counts: summary_counts,
      started_at: started_at&.iso8601,
      completed_at: completed_at&.iso8601,
      created_at: created_at&.iso8601,
      updated_at: updated_at&.iso8601
    }
  end

  private

  def assign_public_id
    self.public_id ||= "batch_#{SecureRandom.hex(6)}"
  end
end
