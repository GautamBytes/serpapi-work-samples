# frozen_string_literal: true

module Batches
  class OperatorActions
    ALLOWED_ACTIONS = %w[attach_search_id approve_resubmit mark_failed].freeze

    def initialize(batch:, row:)
      @batch = batch
      @row = row
    end

    def resolve!(action:, search_id: nil, reason: nil)
      action = action.to_s
      unless ALLOWED_ACTIONS.include?(action)
        raise ValidationError, "Unsupported operator action: #{action}. Allowed: #{ALLOWED_ACTIONS.join(', ')}"
      end

      unless %w[needs_review stuck_sla failed].include?(@row.status)
        raise ValidationError, "Row #{@row.caller_row_id} is in status '#{@row.status}' and does not require resolution"
      end

      case action
      when "attach_search_id"
        raise ValidationError, "search_id is required for attach_search_id" if search_id.to_s.strip.empty?

        cleaned_id = search_id.to_s.strip
        @row.update!(
          status: "submitted",
          serpapi_search_id: cleaned_id,
          serpapi_inspect_url: "https://serpapi.com/searches/#{cleaned_id}/inspect",
          submitted_at: @row.submitted_at || Time.current,
          error_code: nil,
          error_message: nil
        )
      when "approve_resubmit"
        @row.update!(
          status: "pending",
          serpapi_search_id: nil,
          serpapi_inspect_url: nil,
          error_code: nil,
          error_message: nil,
          completed_at: nil
        )
      when "mark_failed"
        @row.update!(
          status: "failed",
          error_code: "operator_marked_failed",
          error_message: reason.presence || "Closed by operator without resubmission",
          completed_at: Time.current
        )
      end

      @batch.record_audit!(
        "row_operator_resolved",
        { action: action, search_id: search_id, reason: reason, new_status: @row.status },
        row: @row
      )
      @batch.refresh_status!
      @row.reload
    end
  end
end
