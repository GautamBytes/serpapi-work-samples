# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Bulk Search Race Conditions and Timing Regressions" do
  let(:stub_resolver) { double("Resolv", getaddresses: ["93.184.216.34"]) }

  it "prevents two workers from concurrently sending the same completion WebhookDelivery and recovers after sender lease expiry" do
    sim = SerpApi::Simulator.new
    batch = Batches::Creator.new(client: sim, resolver: stub_resolver).call(
      name: "Webhook Race Batch",
      rows: [{ caller_row_id: "wr1", engine: "google", q: "webhook_race" }],
      webhook_url: "https://hooks.example.com/race",
      webhook_secret: "whsec_race"
    ).batch
    Batches::Dispatcher.new(batch: batch, client: sim, max_poll_rounds: 2).run!

    current_time = Time.current
    clock = -> { current_time }
    sent_count = 0
    mutex = Mutex.new
    entered_sender = Queue.new
    release_sender = Queue.new

    # Worker 1 blocks inside HTTP send while holding the delivery claim
    sender_1 = lambda do |_url, _body, _headers|
      mutex.synchronize { sent_count += 1 }
      entered_sender << :in_flight
      release_sender.pop
      [200, nil]
    end
    sender_2 = lambda do |_url, _body, _headers|
      mutex.synchronize { sent_count += 1 }
      [200, nil]
    end

    wh1 = Batches::WebhookDispatcher.new(http_sender: sender_1, sleeper: ->(_s) {}, clock: clock, resolver: stub_resolver)
    wh2 = Batches::WebhookDispatcher.new(http_sender: sender_2, sleeper: ->(_s) {}, clock: clock, resolver: stub_resolver)

    delivery = wh1.enqueue_batch_completion!(batch.reload)
    expect(delivery).to be_present
    original_id = delivery.id

    t1 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        wh1.deliver_existing!(WebhookDelivery.find(original_id))
      end
    end

    # Wait until Worker 1 is actively mid-flight
    entered_sender.pop

    # Worker 2 competes for the EXACT same delivery while Worker 1 holds a valid lease -> MUST NOT send!
    wh2.deliver_batch_completion!(batch.reload)
    expect(mutex.synchronize { sent_count }).to eq(1)

    release_sender << :go
    t1.join

    expect(mutex.synchronize { sent_count }).to eq(1)
    expect(batch.webhook_deliveries.count).to eq(1)
    expect(WebhookDelivery.find(original_id).status).to eq("delivered")

    # Now simulate a crashed sender stuck in `sending` with an EXPIRED lease -> recovery worker picks it up with same ID
    stuck = WebhookDelivery.find(original_id)
    stuck.update!(
      status: "sending",
      claim_worker_id: "dead_worker_xyz",
      claim_lease_expires_at: current_time - 5,
      delivered_at: nil
    )

    recovered_calls = 0
    wh3 = Batches::WebhookDispatcher.new(
      http_sender: ->(_u, _b, _h) { recovered_calls += 1; [200, nil] },
      sleeper: ->(_s) {},
      clock: clock,
      resolver: stub_resolver
    )
    recovered = wh3.deliver_batch_completion!(batch.reload)
    expect(recovered.id).to eq(original_id)
    expect(recovered.status).to eq("delivered")
    expect(recovered_calls).to eq(1)
  end

  it "recovers due retrying webhook deliveries, respects persisted next_retry_at, and uses real sleep by default" do
    # Verify default sleeper is NOT a no-op lambda (matches docs)
    default_wh = Batches::WebhookDispatcher.new(resolver: stub_resolver)
    default_sleeper = default_wh.instance_variable_get(:@sleeper)
    expect(default_sleeper).to eq(Kernel.method(:sleep))

    sim = SerpApi::Simulator.new
    batch = Batches::Creator.new(client: sim, resolver: stub_resolver).call(
      name: "Retry Recovery Batch",
      rows: [{ caller_row_id: "rr1", engine: "google", q: "retry_rec" }],
      webhook_url: "https://hooks.example.com/retry",
      webhook_secret: "whsec_retry"
    ).batch
    Batches::Dispatcher.new(batch: batch, client: sim, max_poll_rounds: 2).run!

    current_time = Time.current
    clock = -> { current_time }

    # Seed a delivery that failed attempt 1 and crashed while in `retrying` scheduled for +10s
    batch.update!(completion_notified_at: current_time)
    delivery = batch.webhook_deliveries.create!(
      event_type: "batch.completed",
      target_url: batch.webhook_url,
      payload_json: '{"event":"batch.completed"}',
      signature_header: "sha256=test",
      status: "retrying",
      attempts: 1,
      last_http_status: 503,
      last_error: "HTTP 503",
      next_retry_at: current_time + 10
    )

    calls = 0
    wh = Batches::WebhookDispatcher.new(
      http_sender: ->(_u, _b, _h) { calls += 1; [200, nil] },
      sleeper: ->(sec) { current_time += sec },
      clock: clock,
      resolver: stub_resolver
    )

    # Before next_retry_at (+5s): MUST respect schedule and NOT send early!
    current_time += 5
    wh.deliver_batch_completion!(batch.reload)
    expect(calls).to eq(0)
    expect(delivery.reload.status).to eq("retrying")

    # At/after next_retry_at (+10s): MUST recover and deliver, preserving the exact same delivery ID!
    current_time += 6
    recovered = wh.deliver_batch_completion!(batch.reload)
    expect(calls).to eq(1)
    expect(recovered.id).to eq(delivery.id)
    expect(delivery.reload.status).to eq("delivered")
    expect(delivery.attempts).to eq(2)
  end

  it "never lets a late Processing archive response overwrite an already-succeeded row or corrupt poll timestamps" do
    sim = SerpApi::Simulator.new
    batch = Batches::Creator.new(client: sim).call(
      name: "Archive Race Batch",
      rows: [{ caller_row_id: "ar1", engine: "google", q: "archive_race" }]
    ).batch
    row = batch.batch_rows.find_by!(caller_row_id: "ar1")
    row.update!(
      status: "submitted",
      serpapi_search_id: "search_race_123",
      submission_attempts: 1,
      submitted_at: Time.current
    )

    # Worker 1 starts polling and gets a slow `Processing` response while Worker 2 completes the row as `Success`
    raced_client = double("Client")
    allow(raced_client).to receive(:fetch_archive).with("search_race_123") do
      # Meanwhile Worker 2 already wrote `succeeded`!
      BatchRow.where(id: row.id).update_all(
        status: "succeeded",
        poll_attempts: 1,
        last_polled_at: Time.current,
        completed_at: Time.current,
        result_json: '{"search_metadata":{"status":"Success"},"organic_results":[{"position":1,"title":"Final"}]}'
      )
      # Worker 1's stale `Processing` response now arrives
      { "search_metadata" => { "id" => "search_race_123", "status" => "Processing" } }
    end

    Batches::Dispatcher.new(batch: batch, client: raced_client, max_poll_rounds: 1).run!

    row.reload
    expect(row.status).to eq("succeeded")
    expect(row.poll_attempts).to eq(1)
    expect(row.completed_at).to be_present
    expect(row.parsed_result.dig("organic_results", 0, "title")).to eq("Final")
  end

  it "rejects a late submission response arriving after dispatch lease expiry even before recovery runs, preserving the late search_id for review" do
    sim = SerpApi::Simulator.new
    batch = Batches::Creator.new(client: sim).call(
      name: "Lease Expiry Before Recovery Batch",
      rows: [{ caller_row_id: "le1", engine: "google", q: "slow_before_recovery" }]
    ).batch
    row = batch.batch_rows.find_by!(caller_row_id: "le1")

    current_time = Time.current
    clock = -> { current_time }

    # Client simulates HTTP call taking 150s (longer than 120s dispatch lease) BEFORE any recovery worker runs
    slow_client = double("Client")
    allow(slow_client).to receive(:submit_async) do
      current_time += 150
      { "search_metadata" => { "id" => "late_unclaimed_id_777", "status" => "Queued" } }
    end
    allow(slow_client).to receive(:fetch_archive)

    Batches::Dispatcher.new(
      batch: batch,
      client: slow_client,
      dispatch_lease_seconds: 120,
      max_poll_rounds: 1,
      clock: clock
    ).run!

    # Row state MUST NOT have been overwritten to `submitted` after lease expiry!
    row.reload
    expect(row.status).to eq("dispatching")
    expect(row.serpapi_search_id).to be_nil

    # Late search_id MUST be preserved in audit evidence for operator review!
    late_event = batch.audit_events.find_by(batch_row: row, event_type: "row_late_response_ignored")
    expect(late_event).to be_present
    expect(late_event.parsed_details["serpapi_search_id"]).to eq("late_unclaimed_id_777")

    # Next recovery worker quarantines the expired row to needs_review without silently resubmitting!
    expect(slow_client).not_to receive(:submit_async)
    Batches::Dispatcher.new(
      batch: batch.reload,
      client: slow_client,
      max_poll_rounds: 1,
      clock: clock
    ).run!

    expect(row.reload.status).to eq("needs_review")
    expect(row.submission_attempts).to eq(1)
  end
end
