# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Row Credential Filtering and Webhook Total-Send Deadline", type: :request do
  let(:stub_resolver) { double("Resolv", getaddresses: ["93.184.216.34"]) }

  describe "1. Unified CSV and JSON row credential filtering + legacy row defensive scrubbing" do
    it "rejects api_key and other credential keys in JSON rows without echoing secret values and preserves legitimate search params" do
      dummy_secret = "sk_dummy_json_row_secret_98765"

      post "/api/v1/batches",
           params: {
             name: "JSON Credential Attempt",
             mode: "simulator",
             rows: [
               { row_id: "j1", engine: "google", q: "coffee", api_key: dummy_secret, hl: "en", gl: "us" }
             ]
           },
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("api_key")
      expect(response.body).not_to include(dummy_secret)
      expect(Batch.where(name: "JSON Credential Attempt")).to be_empty

      # Nested params hash with credential key MUST also be rejected without echoing value
      post "/api/v1/batches",
           params: {
             name: "JSON Nested Credential Attempt",
             mode: "simulator",
             rows: [
               { row_id: "j2", params: { engine: "google", q: "coffee", token: dummy_secret } }
             ]
           },
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).not_to include(dummy_secret)

      # Legitimate search parameters MUST still succeed cleanly
      post "/api/v1/batches",
           params: {
             name: "Legit JSON Params",
             mode: "simulator",
             rows: [
               { row_id: "j_ok", engine: "google", q: "coffee", location: "Austin, Texas", hl: "en", gl: "us", num: "10" }
             ]
           },
           as: :json

      expect(response).to have_http_status(:created)
      batch = Batch.find_by!(name: "Legit JSON Params")
      expect(batch.batch_rows.first.parsed_params).to include("hl" => "en", "gl" => "us", "num" => "10")
    end

    it "rejects api_key and credential columns in CSV rows without echoing secret values" do
      dummy_secret = "sk_dummy_csv_row_secret_54321"
      csv = <<~CSV
        row_id,engine,q,location,api_key
        c1,google,espresso,Austin,#{dummy_secret}
      CSV

      post "/api/v1/batches",
           params: { name: "CSV Credential Attempt", mode: "simulator", csv_content: csv },
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("api_key")
      expect(response.body).not_to include(dummy_secret)
      expect(Batch.where(name: "CSV Credential Attempt")).to be_empty
    end

    it "filters csv_content at the Rails logging boundary so rejected CSV credentials and raw CSV never hit logs, while valid CSVs still work" do
      dummy_secret = "sk_dummy_csv_log_secret_99999"
      bad_csv = <<~CSV
        row_id,engine,q,location,api_key
        c_log_1,google,espresso,Austin,#{dummy_secret}
      CSV

      log_io = StringIO.new
      capture_logger = ActiveSupport::Logger.new(log_io)
      capture_logger.level = Logger::INFO

      orig_rails_logger = Rails.logger
      orig_ac_logger = ActionController::Base.logger
      Rails.logger = capture_logger
      ActionController::Base.logger = capture_logger

      post "/api/v1/batches",
           params: { name: "CSV Log Leak Check", mode: "simulator", csv_content: bad_csv },
           as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).not_to include(dummy_secret)

      log_output = log_io.string
      expect(log_output).to include("Parameters:")
      expect(log_output).to include("[FILTERED]")
      expect(log_output).not_to include(dummy_secret)
      expect(log_output).not_to include("c_log_1,google,espresso")

      # Valid CSV still works cleanly
      valid_csv = "row_id,engine,q,location\nc_ok_1,google,latte,Austin\n"
      post "/api/v1/batches",
           params: { name: "CSV Valid Check", mode: "simulator", csv_content: valid_csv },
           as: :json
      expect(response).to have_http_status(:created)
      expect(Batch.find_by!(name: "CSV Valid Check").batch_rows.first.caller_row_id).to eq("c_ok_1")
    ensure
      Rails.logger = orig_rails_logger
      ActionController::Base.logger = orig_ac_logger
    end

    it "defensively strips secrets from a legacy stored row across row API responses, CSV, and JSONL exports" do
      legacy_secret = "sk_legacy_persisted_secret_11111"
      legacy_token = "tok_legacy_persisted_22222"

      batch = Batch.create!(
        name: "Legacy Row Secret Batch",
        mode: "simulator",
        owner_id: "local_operator",
        status: "completed",
        total_rows: 1
      )
      batch.batch_rows.create!(
        caller_row_id: "leg_secret_1",
        engine: "google",
        query: "plumber",
        location: "Austin",
        params_json: {
          "engine" => "google",
          "q" => "plumber",
          "hl" => "en",
          "api_key" => legacy_secret,
          "token" => legacy_token
        }.to_json,
        status: "succeeded",
        result_json: {
          "search_parameters" => { "engine" => "google", "q" => "plumber", "api_key" => legacy_secret },
          "organic_results" => [{ "position" => 1, "title" => "Austin Plumber", "link" => "https://example.com" }]
        }.to_json
      )

      # Row API response omits secrets while preserving legitimate params
      get "/api/v1/batches/#{batch.public_id}/rows"
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(legacy_secret)
      expect(response.body).not_to include(legacy_token)
      row_json = JSON.parse(response.body)["rows"].first
      expect(row_json["params"]).to include("engine" => "google", "q" => "plumber", "hl" => "en")
      expect(row_json["params"]).not_to have_key("api_key")
      expect(row_json["params"]).not_to have_key("token")

      # CSV export omits secrets
      get "/api/v1/batches/#{batch.public_id}/export?format=csv"
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(legacy_secret)
      expect(response.body).not_to include(legacy_token)

      # JSONL export omits secrets from both params and embedded search_parameters
      get "/api/v1/batches/#{batch.public_id}/export?format=jsonl"
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(legacy_secret)
      expect(response.body).not_to include(legacy_token)
      jsonl_row = JSON.parse(response.body.lines.first)
      expect(jsonl_row["params"]).to include("hl" => "en")
      expect(jsonl_row["params"]).not_to have_key("api_key")
      expect(jsonl_row.dig("result", "search_parameters")).not_to have_key("api_key")
    end
  end

  describe "2. Webhook total-send deadline strictly shorter than claim lease (no overlapping sends)" do
    it "aborts a slow sender before the claim lease expires so a competing worker never overlaps, then recovers cleanly" do
      sim = SerpApi::Simulator.new
      batch = Batches::Creator.new(client: sim, resolver: stub_resolver).call(
        name: "Slow Webhook Lease Gap Batch",
        rows: [{ caller_row_id: "sw1", engine: "google", q: "slow_wh" }],
        webhook_url: "https://hooks.example.com/slow",
        webhook_secret: "whsec_slow"
      ).batch
      Batches::Dispatcher.new(batch: batch, client: sim, max_poll_rounds: 2).run!

      mutex = Mutex.new
      active_senders = 0
      max_concurrent = 0
      started_queue = Queue.new

      slow_sender = lambda do |_url, _body, _headers|
        mutex.synchronize do
          active_senders += 1
          max_concurrent = [max_concurrent, active_senders].max
        end
        started_queue << :started
        begin
          # Simulate an outbound request slower than BOTH send_timeout and claim_lease
          sleep 0.6
          [200, nil]
        ensure
          mutex.synchronize { active_senders -= 1 }
        end
      end

      fast_sender = lambda do |_url, _body, _headers|
        mutex.synchronize do
          active_senders += 1
          max_concurrent = [max_concurrent, active_senders].max
        end
        begin
          [200, nil]
        ensure
          mutex.synchronize { active_senders -= 1 }
        end
      end

      # Lease is 0.45s; enforced send deadline is 0.15s (< 0.45s lease with safety margin!)
      wh_slow = Batches::WebhookDispatcher.new(
        http_sender: slow_sender,
        sleeper: ->(_s) {},
        backoff_base_seconds: 0.05,
        claim_lease_seconds: 0.45,
        send_timeout_seconds: 0.15,
        resolver: stub_resolver
      )
      wh_fast = Batches::WebhookDispatcher.new(
        http_sender: fast_sender,
        sleeper: ->(_s) {},
        backoff_base_seconds: 0.05,
        claim_lease_seconds: 0.45,
        send_timeout_seconds: 0.15,
        resolver: stub_resolver
      )

      delivery = wh_slow.enqueue_batch_completion!(batch.reload)
      original_id = delivery.id

      # Worker 1 runs only 1 attempt (max_run_attempts: 1) and times out at 0.15s BEFORE lease expires at 0.45s
      t1 = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          wh_slow.deliver_existing!(WebhookDelivery.find(original_id), max_run_attempts: 1)
        end
      end

      started_queue.pop
      # Competing Worker 2 polls repeatedly while Worker 1 is active -> MUST NEVER overlap!
      3.times do
        wh_fast.deliver_batch_completion!(batch.reload)
        sleep 0.03
      end

      t1.join

      # Zero overlapping sends proven!
      expect(max_concurrent).to eq(1)
      mid_state = WebhookDelivery.find(original_id)
      expect(mid_state.status).to eq("retrying")
      expect(mid_state.last_error).to include("SendDeadlineExceeded")
      expect(mid_state.attempts).to eq(1)

      # After due retry window passes, Worker 2 recovers and delivers using the EXACT same delivery ID!
      sleep 0.08
      recovered = wh_fast.deliver_batch_completion!(batch.reload)
      expect(recovered.id).to eq(original_id)
      expect(recovered.status).to eq("delivered")
      expect(recovered.attempts).to eq(2)
      expect(max_concurrent).to eq(1)
    end

    it "rechecks lease ownership and remaining budget immediately before sending across expiry, reclamation, and short remaining leases" do
      sim = SerpApi::Simulator.new
      batch = Batches::Creator.new(client: sim, resolver: stub_resolver).call(
        name: "Pre-Send Lease Recheck Batch",
        rows: [{ caller_row_id: "pr1", engine: "google", q: "recheck" }],
        webhook_url: "https://hooks.example.com/recheck",
        webhook_secret: "whsec_recheck"
      ).batch
      Batches::Dispatcher.new(batch: batch, client: sim, max_poll_rounds: 2).run!

      current_time = Time.utc(2026, 12, 4, 18, 0, 0)
      clock = -> { current_time }

      # Case A: Worker 1 pauses after claiming until its 30s lease expires -> 0 outbound calls!
      w1_calls = 0
      wh_expired = Batches::WebhookDispatcher.new(
        http_sender: ->(_u, _b, _h) { w1_calls += 1; [200, nil] },
        sleeper: ->(_s) {},
        claim_lease_seconds: 30,
        send_timeout_seconds: 15,
        clock: clock,
        resolver: stub_resolver,
        before_send: ->(_delivery) { current_time += 35 }
      )
      delivery = wh_expired.enqueue_batch_completion!(batch.reload)
      original_id = delivery.id
      wh_expired.deliver_existing!(delivery, max_run_attempts: 1)

      expect(w1_calls).to eq(0)
      expect(WebhookDelivery.find(original_id).status).to eq("sending")

      # Case B: Worker 2 reclaims the expired delivery and delivers while Worker 1 was paused ->
      # Worker 1 resumes after reclamation, makes 0 outbound calls, and preserves Worker 2's `delivered` state!
      w1_reclaim_calls = 0
      w2_calls = 0
      wh2 = Batches::WebhookDispatcher.new(
        http_sender: ->(_u, _b, _h) { w2_calls += 1; [200, nil] },
        sleeper: ->(_s) {},
        claim_lease_seconds: 30,
        send_timeout_seconds: 15,
        clock: clock,
        resolver: stub_resolver
      )

      # Reset delivery to pending so Worker 1 claims first, then pauses while Worker 2 takes over
      WebhookDelivery.find(original_id).update!(
        status: "pending",
        claim_worker_id: nil,
        claim_lease_expires_at: nil,
        delivered_at: nil,
        attempts: 0
      )

      wh1_reclaimed = Batches::WebhookDispatcher.new(
        http_sender: ->(_u, _b, _h) { w1_reclaim_calls += 1; [200, nil] },
        sleeper: ->(_s) {},
        claim_lease_seconds: 30,
        send_timeout_seconds: 15,
        clock: clock,
        resolver: stub_resolver,
        before_send: lambda do |_d|
          current_time += 35
          wh2.deliver_batch_completion!(batch.reload)
        end
      )
      wh1_reclaimed.deliver_existing!(WebhookDelivery.find(original_id), max_run_attempts: 1)

      expect(w1_reclaim_calls).to eq(0)
      expect(w2_calls).to eq(1)
      after_reclaim = WebhookDelivery.find(original_id)
      expect(after_reclaim.status).to eq("delivered")
      expect(after_reclaim.attempts).to eq(1)

      # Case C: Valid lease with only 9s remaining (5s margin -> 4s safe budget < 15s default send_timeout) ->
      # deadline uses actual remaining time (4.0s) and succeeds with the same delivery ID!
      WebhookDelivery.find(original_id).update!(
        status: "pending",
        claim_worker_id: nil,
        claim_lease_expires_at: nil,
        delivered_at: nil
      )

      observed_deadlines = []
      wh_short_budget = Batches::WebhookDispatcher.new(
        http_sender: lambda do |_u, _b, _h, _dest, deadline|
          observed_deadlines << deadline
          [200, nil]
        end,
        sleeper: ->(_s) {},
        claim_lease_seconds: 30,
        send_timeout_seconds: 15,
        clock: clock,
        resolver: stub_resolver,
        before_send: ->(_d) { current_time += 21 } # 9s remaining -> 9 - 5 = 4.0s budget
      )
      res = wh_short_budget.deliver_existing!(WebhookDelivery.find(original_id), max_run_attempts: 1)

      expect(observed_deadlines.size).to eq(1)
      expect(observed_deadlines.first).to be_within(0.01).of(4.0)
      expect(res.id).to eq(original_id)
      expect(res.status).to eq("delivered")
    end
  end
end
