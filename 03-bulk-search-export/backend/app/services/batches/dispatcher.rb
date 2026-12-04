# frozen_string_literal: true

require "json"

module Batches
  # Credit-safe durable async worker:
  # 1. Recovers expired `dispatching` rows (no durable search_id) into `needs_review`
  #    while preserving active rows with valid leases, and resumes `submitted`/`processing`
  #    rows strictly via free Search Archive API.
  # 2. Atomically claims `pending` rows (`status='pending' AND serpapi_search_id IS NULL`)
  #    with a worker-scoped lease (`dispatch_worker_id` + `dispatch_lease_expires_at`) and
  #    increments `submission_attempts` BEFORE sending the HTTP request (never decremented).
  # 3. Fences EVERY post-HTTP dispatch write on `(id, status='dispatching', dispatch_worker_id=@worker_id, dispatch_lease_expires_at > now)`
  #    so a late response after lease expiry or recovery can NEVER overwrite the current state,
  #    while recording the late `serpapi_search_id` in audit_events for operator review.
  # 4. Guards EVERY Archive poll transition on `(id, status IN POLLABLE_STATUSES, serpapi_search_id=expected)`
  #    with atomic SQL `poll_attempts = poll_attempts + 1` so late `Processing` responses
  #    never move a terminal row backwards or corrupt timestamps/counters.
  # 5. Quarantines ambiguous pre-ID disconnects, timeouts, and uncertain 5xx into `needs_review`.
  # 6. Escalates rows stuck in `Processing` past `sla_processing_seconds` (#4227) into `stuck_sla`.
  # 7. Atomically persists completion_notified_at + pending WebhookDelivery in one transaction
  #    and claims deliveries atomically before sending.
  class Dispatcher
    DEFAULT_MAX_TRANSIENT_RETRIES = 3
    DEFAULT_DISPATCH_LEASE_SECONDS = 120

    def initialize(
      batch:,
      client:,
      webhook_dispatcher: nil,
      poll_interval_seconds: 0.0,
      max_poll_rounds: 20,
      max_transient_retries: DEFAULT_MAX_TRANSIENT_RETRIES,
      dispatch_lease_seconds: DEFAULT_DISPATCH_LEASE_SECONDS,
      crash_after_persist_row_ids: [],
      clock: -> { Time.current }
    )
      @batch = batch
      @client = client
      @webhook_dispatcher = webhook_dispatcher
      @poll_interval_seconds = poll_interval_seconds
      @max_poll_rounds = max_poll_rounds
      @max_transient_retries = max_transient_retries
      @dispatch_lease_seconds = dispatch_lease_seconds
      @crash_after_persist_row_ids = crash_after_persist_row_ids.map(&:to_s).to_h { |id| [id, true] }
      @clock = clock
      @worker_id = "worker_#{SecureRandom.hex(6)}"
      @transient_retry_counts = Hash.new(0)
    end

    class SimulatedWorkerCrash < StandardError; end

    def run!
      if @batch.batch_rows.where.not(status: BatchRow::TERMINAL_STATUSES).exists?
        @batch.update!(status: "running", started_at: @batch.started_at || @clock.call)
      end

      recover_interrupted_rows!
      dispatch_pending_rows!
      poll_in_flight_rows!

      final_status = @batch.refresh_status!
      if %w[completed completed_with_issues].include?(final_status) && @batch.webhook_url.present? && @webhook_dispatcher
        delivery = @webhook_dispatcher.enqueue_batch_completion!(@batch)
        @webhook_dispatcher.deliver_existing!(delivery) if delivery
      end

      @batch.reload
    end

    def recover_interrupted_rows!
      now = @clock.call

      expired_dispatching = @batch.batch_rows
                                  .where(status: "dispatching", serpapi_search_id: nil)
                                  .where("dispatch_lease_expires_at IS NULL OR dispatch_lease_expires_at <= ?", now)

      expired_dispatching.find_each do |row|
        claimed = BatchRow.where(id: row.id, status: "dispatching", serpapi_search_id: nil)
                          .where("dispatch_lease_expires_at IS NULL OR dispatch_lease_expires_at <= ?", now)
                          .update_all(
                            status: "needs_review",
                            dispatch_worker_id: nil,
                            dispatch_lease_expires_at: nil,
                            error_code: "worker_crash_before_id_persisted",
                            error_message: "Worker lease expired while submitting async request before a SerpApi search_id was stored; manual review required to avoid duplicate billing.",
                            updated_at: now
                          )
        next if claimed.zero?

        @batch.record_audit!(
          "row_crash_quarantined",
          { reason: "dispatching_lease_expired_without_search_id", submission_attempts: row.submission_attempts },
          row: row
        )
      end

      @batch.batch_rows.where(status: BatchRow::POLLABLE_STATUSES).where.not(serpapi_search_id: nil).find_each do |row|
        @batch.record_audit!(
          "row_crash_recovered",
          { serpapi_search_id: row.serpapi_search_id, resumed_via: "search_archive_api", credits_spent_on_resume: 0 },
          row: row
        )
      end
    end

    private

    def dispatch_pending_rows!
      loop do
        pending_ids = @batch.batch_rows.where(status: "pending", serpapi_search_id: nil).order(:id).limit(500).pluck(:id)
        break if pending_ids.empty?

        pending_ids.each do |row_id|
          row = BatchRow.find(row_id)
          dispatch_single_row!(row)
        end
      end
    end

    def dispatch_single_row!(row)
      now = @clock.call
      claimed = BatchRow.where(id: row.id, status: "pending", serpapi_search_id: nil).update_all(
        status: "dispatching",
        dispatch_worker_id: @worker_id,
        dispatch_lease_expires_at: now + @dispatch_lease_seconds,
        submission_attempts: row.submission_attempts + 1,
        updated_at: now
      )
      return if claimed.zero?

      row.reload
      response = @client.submit_async(row.parsed_params, caller_row_id: row.caller_row_id)
      search_id = response.dig("search_metadata", "id")

      submitted_at = @clock.call
      updated = fenced_update_row!(
        row,
        {
          status: "submitted",
          dispatch_worker_id: nil,
          dispatch_lease_expires_at: nil,
          serpapi_search_id: search_id,
          serpapi_inspect_url: "https://serpapi.com/searches/#{search_id}/inspect",
          submitted_at: submitted_at,
          error_code: nil,
          error_message: nil,
          updated_at: submitted_at
        },
        now: submitted_at
      )

      unless updated
        record_late_response_ignored!(
          row,
          outcome: "submitted",
          reason: "dispatch_lease_expired_or_reassigned",
          serpapi_search_id: search_id,
          serpapi_inspect_url: "https://serpapi.com/searches/#{search_id}/inspect"
        )
        return
      end

      @batch.record_audit!(
        "row_search_id_persisted",
        { serpapi_search_id: search_id, submission_attempts: row.submission_attempts },
        row: row
      )

      if @crash_after_persist_row_ids[row.caller_row_id]
        raise SimulatedWorkerCrash, "Simulated crash immediately after persisting search_id=#{search_id} for #{row.caller_row_id}"
      end
    rescue SerpApi::AmbiguousAcceptanceError => e
      now_err = @clock.call
      updated = fenced_update_row!(
        row,
        {
          status: "needs_review",
          dispatch_worker_id: nil,
          dispatch_lease_expires_at: nil,
          error_code: "ambiguous_submission_timeout",
          error_message: e.message,
          updated_at: now_err
        },
        now: now_err
      )
      if updated
        @batch.record_audit!(
          "row_pre_id_disconnect_quarantined",
          { error: e.message, submission_attempts: row.submission_attempts },
          row: row
        )
      else
        record_late_response_ignored!(row, outcome: "ambiguous_error", reason: "dispatch_lease_expired_or_reassigned", error: e.message)
      end
    rescue SerpApi::RateLimitError, SerpApi::TransientServerError => e
      handle_transient_submission_error!(row, e)
    rescue SerpApi::ClientError => e
      now_err = @clock.call
      updated = fenced_update_row!(
        row,
        {
          status: "failed",
          dispatch_worker_id: nil,
          dispatch_lease_expires_at: nil,
          error_code: "serpapi_client_error",
          error_message: e.message,
          completed_at: now_err,
          updated_at: now_err
        },
        now: now_err
      )
      if updated
        @batch.record_audit!("row_failed", { error: e.message }, row: row)
      else
        record_late_response_ignored!(row, outcome: "client_error", reason: "dispatch_lease_expired_or_reassigned", error: e.message)
      end
    end

    # Lease-fenced conditional update: succeeds ONLY if this worker still owns
    # an UNEXPIRED `dispatching` lease on the row.
    def fenced_update_row!(row, attrs, now: @clock.call)
      BatchRow.where(id: row.id, status: "dispatching", dispatch_worker_id: @worker_id)
              .where("dispatch_lease_expires_at > ?", now)
              .update_all(attrs) == 1
    end

    def record_late_response_ignored!(row, details)
      @batch.record_audit!(
        "row_late_response_ignored",
        details.merge(worker_id: @worker_id, current_status: row.reload.status),
        row: row
      )
    end

    def handle_transient_submission_error!(row, error)
      @transient_retry_counts[row.id] += 1
      now = @clock.call

      if @transient_retry_counts[row.id] <= @max_transient_retries
        updated = fenced_update_row!(
          row,
          {
            status: "pending",
            dispatch_worker_id: nil,
            dispatch_lease_expires_at: nil,
            error_code: error.is_a?(SerpApi::RateLimitError) ? "rate_limited_retrying" : "server_5xx_retrying",
            error_message: error.message,
            updated_at: now
          },
          now: now
        )
        if updated
          sleep(@poll_interval_seconds) if @poll_interval_seconds.positive?
        else
          record_late_response_ignored!(row, outcome: "transient_retry_dropped", reason: "dispatch_lease_expired_or_reassigned", error: error.message)
        end
      else
        updated = fenced_update_row!(
          row,
          {
            status: "failed",
            dispatch_worker_id: nil,
            dispatch_lease_expires_at: nil,
            error_code: "transient_retries_exhausted",
            error_message: error.message,
            completed_at: now,
            updated_at: now
          },
          now: now
        )
        if updated
          @batch.record_audit!("row_failed", { error: error.message, retries: @transient_retry_counts[row.id] }, row: row)
        else
          record_late_response_ignored!(row, outcome: "transient_exhausted_dropped", reason: "dispatch_lease_expired_or_reassigned", error: error.message)
        end
      end
    end

    def poll_in_flight_rows!
      @max_poll_rounds.times do
        pollable = @batch.batch_rows.where(status: BatchRow::POLLABLE_STATUSES).where.not(serpapi_search_id: nil).order(:id).to_a
        break if pollable.empty?

        pollable.each { |row| poll_single_row!(row) }
        sleep(@poll_interval_seconds) if @poll_interval_seconds.positive?
      end
    end

    def poll_single_row!(row)
      expected_search_id = row.serpapi_search_id
      return if expected_search_id.blank?

      now = @clock.call
      payload = @client.fetch_archive(expected_search_id)
      remote_status = payload.dig("search_metadata", "status").to_s

      case remote_status
      when "Success"
        guarded_poll_update!(
          row,
          expected_search_id: expected_search_id,
          sql: [
            "status = ?, poll_attempts = poll_attempts + 1, last_polled_at = ?, completed_at = ?, result_json = ?, error_code = NULL, error_message = NULL, updated_at = ?",
            "succeeded", now, now, payload.to_json, now
          ]
        )
      when "Error"
        err_msg = payload["error"] || "Search completed with Error status"
        updated = guarded_poll_update!(
          row,
          expected_search_id: expected_search_id,
          sql: [
            "status = ?, poll_attempts = poll_attempts + 1, last_polled_at = ?, completed_at = ?, result_json = ?, error_code = ?, error_message = ?, updated_at = ?",
            "failed", now, now, payload.to_json, "serpapi_search_error", err_msg, now
          ]
        )
        @batch.record_audit!("row_failed", { serpapi_search_id: expected_search_id, error: err_msg }, row: row) if updated
      else
        elapsed = row.submitted_at ? (now - row.submitted_at) : 0
        if elapsed >= @batch.sla_processing_seconds
          sla_msg = "Search #{expected_search_id} remained in '#{remote_status}' for #{elapsed.round(1)}s (SLA: #{@batch.sla_processing_seconds}s). See serpapi/public-roadmap #4227."
          updated = guarded_poll_update!(
            row,
            expected_search_id: expected_search_id,
            sql: [
              "status = ?, poll_attempts = poll_attempts + 1, last_polled_at = ?, completed_at = ?, error_code = ?, error_message = ?, updated_at = ?",
              "stuck_sla", now, now, "stuck_in_processing_sla", sla_msg, now
            ]
          )
          if updated
            @batch.record_audit!(
              "row_stuck_sla_escalated",
              {
                serpapi_search_id: expected_search_id,
                serpapi_inspect_url: row.serpapi_inspect_url,
                elapsed_seconds: elapsed.round(1),
                sla_seconds: @batch.sla_processing_seconds
              },
              row: row
            )
          end
        else
          guarded_poll_update!(
            row,
            expected_search_id: expected_search_id,
            sql: [
              "status = ?, poll_attempts = poll_attempts + 1, last_polled_at = ?, updated_at = ?",
              "processing", now, now
            ]
          )
        end
      end
    rescue SerpApi::TransientServerError, SerpApi::RateLimitError => e
      guarded_poll_update!(
        row,
        expected_search_id: expected_search_id,
        sql: [
          "poll_attempts = poll_attempts + 1, last_polled_at = ?, error_message = ?, updated_at = ?",
          now, e.message, now
        ]
      )
    rescue SerpApi::ClientError => e
      guarded_poll_update!(
        row,
        expected_search_id: expected_search_id,
        sql: [
          "status = ?, poll_attempts = poll_attempts + 1, last_polled_at = ?, completed_at = ?, error_code = ?, error_message = ?, updated_at = ?",
          "failed", now, now, "archive_fetch_error", e.message, now
        ]
      )
    end

    # Conditional state transition guard: only mutates rows still in POLLABLE_STATUSES
    # with the exact matching `serpapi_search_id`, preventing late/out-of-order archive
    # responses from overwriting terminal states or corrupting poll_attempts/timestamps.
    def guarded_poll_update!(row, expected_search_id:, sql:)
      BatchRow.where(id: row.id, status: BatchRow::POLLABLE_STATUSES, serpapi_search_id: expected_search_id)
              .update_all(sql) == 1
    end
  end
end
