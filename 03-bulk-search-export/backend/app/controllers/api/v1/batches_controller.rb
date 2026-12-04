# frozen_string_literal: true

module Api
  module V1
    class BatchesController < ApplicationController
      def index
        batches = Batch.where(owner_id: current_principal.owner_id).order(created_at: :desc).limit(50)
        render json: { batches: batches.map(&:as_summary_json) }
      end

      def show
        batch = find_batch!
        render json: { batch: batch.as_summary_json }
      end

      def create
        Security::AccessControl.authorize_operator!(current_principal, "create_batch")
        max_csv_bytes = ENV.fetch("MAX_CSV_BYTES", (10 * 1024 * 1024).to_s).to_i
        if params[:csv_content].to_s.bytesize > max_csv_bytes
          return render json: {
            error: "payload_too_large",
            message: "CSV payload exceeds maximum allowed size of #{max_csv_bytes} bytes."
          }, status: :content_too_large
        end

        mode = params[:mode].presence || "simulator"
        api_key = resolve_live_api_key!(mode: mode)
        fault_profile = params[:fault_profile]&.to_unsafe_h
        client = SerpApi::Runtime.client_for(mode: mode, api_key: api_key, fault_profile: fault_profile)

        result = Batches::Creator.new(client: client).call(
          name: params[:name],
          rows: params[:rows],
          csv_content: params[:csv_content],
          mode: mode,
          owner_id: current_principal.owner_id,
          idempotency_key: request.headers["Idempotency-Key"].presence || params[:idempotency_key],
          webhook_url: params[:webhook_url],
          webhook_secret: params[:webhook_secret],
          sla_processing_seconds: params[:sla_processing_seconds] || (mode == "simulator" ? 2 : 86_400),
          credit_budget_limit: params[:credit_budget_limit],
          allow_over_budget: ActiveModel::Type::Boolean.new.cast(params[:allow_over_budget])
        )

        # Register per-batch simulator fault profile when requested so interactive UI runs
        # can reproduce pre-ID disconnects, 429/503 retries, and #4227 stuck-Processing SLAs.
        if mode == "simulator" && result.created
          SerpApi::Runtime.client_for(
            mode: "simulator",
            batch_public_id: result.batch.public_id,
            fault_profile: fault_profile
          )
        end

        status = result.created ? :created : :ok
        render json: { batch: result.batch.as_summary_json, created: result.created }, status: status
      end

      def run
        Security::AccessControl.authorize_operator!(current_principal, "run_batch")
        batch = find_batch!
        api_key = resolve_live_api_key!(mode: batch.mode)
        client = SerpApi::Runtime.client_for(
          mode: batch.mode,
          api_key: api_key,
          batch_public_id: batch.public_id
        )

        # For simulator SLA demonstration, advance virtual clock past SLA on final poll rounds if needed.
        clock = build_clock(batch)
        dispatcher = Batches::Dispatcher.new(
          batch: batch,
          client: client,
          webhook_dispatcher: Batches::WebhookDispatcher.new,
          poll_interval_seconds: batch.mode == "live" ? ENV.fetch("LIVE_POLL_INTERVAL_SECONDS", "1.5").to_f : 0.0,
          max_poll_rounds: batch.mode == "live" ? ENV.fetch("LIVE_MAX_POLL_ROUNDS", "25").to_i : 4,
          clock: clock
        )

        if ActiveModel::Type::Boolean.new.cast(params[:async])
          if batch.batch_rows.where.not(status: BatchRow::TERMINAL_STATUSES).exists?
            batch.update!(status: "running", started_at: batch.started_at || Time.current)
          end
          Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do
              dispatcher.run!
            end
          rescue StandardError => e
            Rails.logger.error("[AsyncBatchRunner] batch=#{batch.public_id} failed: #{e.class}: #{e.message}")
          end
          return render json: { accepted: true, async: true, batch: batch.reload.as_summary_json }, status: :accepted
        end

        dispatcher.run!

        render json: {
          batch: batch.reload.as_summary_json,
          simulator_stats: client.respond_to?(:all_submission_counts) ? {
            total_submissions: client.total_submissions,
            total_archive_polls: client.total_archive_polls
          } : nil
        }
      end

      # Interactive endpoint for live dashboard demo: simulates a worker crash immediately
      # after persisting search_id on a row, then restarts a fresh Dispatcher to prove
      # lossless Archive API recovery with zero duplicate upstream submissions.
      def simulate_crash_recovery
        Security::AccessControl.authorize_operator!(current_principal, "simulate_crash_recovery")
        batch = find_batch!
        raise Batches::ValidationError, "Crash recovery simulation is only available in simulator mode" unless batch.mode == "simulator"

        target_row_id = params[:crash_row_id].presence || batch.batch_rows.where(status: "pending").order(:id).first&.caller_row_id
        raise Batches::ValidationError, "No pending row available to simulate crash" unless target_row_id

        client = SerpApi::Runtime.client_for(mode: "simulator", batch_public_id: batch.public_id)
        crashed = false

        begin
          Batches::Dispatcher.new(
            batch: batch,
            client: client,
            crash_after_persist_row_ids: [target_row_id],
            max_poll_rounds: 1
          ).run!
        rescue Batches::Dispatcher::SimulatedWorkerCrash
          crashed = true
        end

        # Fresh worker restarts and recovers the persisted search_id via free Archive API
        Batches::Dispatcher.new(
          batch: batch,
          client: client,
          webhook_dispatcher: Batches::WebhookDispatcher.new,
          max_poll_rounds: 4,
          clock: build_clock(batch)
        ).run!

        render json: {
          crashed_on_row: target_row_id,
          crash_triggered: crashed,
          upstream_submissions_for_crashed_row: client.submission_count_for(target_row_id),
          batch: batch.reload.as_summary_json
        }
      end

      def audit_events
        batch = find_batch!
        events = batch.audit_events.includes(:batch_row).order(created_at: :desc, id: :desc).limit(100)
        render json: { audit_events: events.map(&:as_api_json) }
      end

      private

      def find_batch!
        find_authorized_batch!(params[:public_id])
      end

      def build_clock(batch)
        return -> { Time.current } unless batch.mode == "simulator"

        calls = 0
        base_time = Time.current
        -> do
          calls += 1
          # Advance simulated clock smoothly so stuck_processing_rows cross batch.sla_processing_seconds
          # during polling without sleeping in wall-clock time.
          calls > (batch.total_rows * 2 + 2) ? base_time + batch.sla_processing_seconds + 5 : base_time
        end
      end
    end
  end
end
