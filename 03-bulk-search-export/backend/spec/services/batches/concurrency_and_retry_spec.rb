# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Concurrency Safety, No Implicit HTTP Retries, and Webhook Backoff" do
  it "disables Net::HTTP implicit retries (max_retries = 0) on paid submit_async calls" do
    client = SerpApi::Client.new(api_key: "dummy_key", base_url: "https://serpapi.com")
    fake_http = instance_double(Net::HTTP)
    allow(Net::HTTP).to receive(:new).and_return(fake_http)
    allow(fake_http).to receive(:use_ssl=)
    allow(fake_http).to receive(:open_timeout=)
    allow(fake_http).to receive(:read_timeout=)
    expect(fake_http).to receive(:max_retries=).with(0)
    allow(fake_http).to receive(:request).and_return(
      double("Net::HTTPResponse", code: "200", body: '{"search_metadata":{"id":"paid_123"}}')
    )

    res = client.submit_async({ engine: "google", q: "test" }, caller_row_id: "r1")
    expect(res.dig("search_metadata", "id")).to eq("paid_123")
  end

  it "never hijacks or quarantines actively dispatching rows with unexpired leases and sends at most 1 completion webhook under concurrent runs" do
    sim = SerpApi::Simulator.new(total_searches_left: 500)
    stub_resolver = double("Resolv", getaddresses: ["93.184.216.34"])
    batch = Batches::Creator.new(client: sim, resolver: stub_resolver).call(
      name: "Concurrency batch",
      rows: [
        { caller_row_id: "c1", engine: "google", q: "one" },
        { caller_row_id: "c2", engine: "google", q: "two" },
        { caller_row_id: "c3", engine: "google", q: "three" }
      ],
      webhook_url: "https://hooks.example.com/done",
      webhook_secret: "whsec_concurrent"
    ).batch

    now = Time.current
    # Simulate Worker A actively mid-flight on c1 with a valid lease (expires in +120s)
    row_c1 = batch.batch_rows.find_by!(caller_row_id: "c1")
    row_c1.update!(
      status: "dispatching",
      dispatch_worker_id: "worker_active_a",
      dispatch_lease_expires_at: now + 120,
      submission_attempts: 1
    )

    delivered_calls = []
    webhook_dispatcher = Batches::WebhookDispatcher.new(
      http_sender: lambda do |url, body, headers|
        delivered_calls << { url: url, body: body, headers: headers }
        [200, nil]
      end,
      resolver: stub_resolver
    )

    # Worker B runs while Worker A still holds valid lease on c1
    Batches::Dispatcher.new(
      batch: batch.reload,
      client: sim,
      webhook_dispatcher: webhook_dispatcher,
      max_poll_rounds: 2,
      clock: -> { now }
    ).run!

    # Active c1 MUST NOT be quarantined or hijacked by Worker B; c2 & c3 succeeded cleanly
    expect(row_c1.reload.status).to eq("dispatching")
    expect(row_c1.dispatch_worker_id).to eq("worker_active_a")
    expect(batch.batch_rows.find_by!(caller_row_id: "c2").status).to eq("succeeded")
    expect(batch.batch_rows.find_by!(caller_row_id: "c3").status).to eq("succeeded")
    expect(delivered_calls.size).to eq(0)

    # Now advance time past c1's lease (+130s) and invoke TWO runs -> c1 quarantined once, completion webhook fires EXACTLY ONCE
    later = now + 130
    2.times do
      Batches::Dispatcher.new(
        batch: batch.reload,
        client: sim,
        webhook_dispatcher: webhook_dispatcher,
        max_poll_rounds: 2,
        clock: -> { later }
      ).run!
    end

    expect(row_c1.reload.status).to eq("needs_review")
    expect(row_c1.error_code).to eq("worker_crash_before_id_persisted")
    expect(batch.reload.status).to eq("completed_with_issues")
    expect(batch.webhook_deliveries.count).to eq(1)
    expect(delivered_calls.size).to eq(1)
  end

  it "enforces exact exponential backoff retry timing on webhook delivery before dead-lettering and replaying" do
    sim = SerpApi::Simulator.new
    stub_resolver = double("Resolv", getaddresses: ["93.184.216.34"])
    batch = Batches::Creator.new(client: sim, resolver: stub_resolver).call(
      name: "Retry Timing Batch",
      rows: [{ caller_row_id: "w1", engine: "google", q: "timing" }],
      webhook_url: "https://hooks.example.com/timing",
      webhook_secret: "whsec_timing"
    ).batch
    Batches::Dispatcher.new(batch: batch, client: sim, max_poll_rounds: 2).run!

    recorded_sleeps = []
    dispatcher = Batches::WebhookDispatcher.new(
      http_sender: ->(_u, _b, _h) { [503, "upstream busy"] },
      sleeper: ->(sec) { recorded_sleeps << sec },
      backoff_base_seconds: 2,
      resolver: stub_resolver
    )

    delivery = dispatcher.deliver_batch_completion!(batch.reload)
    expect(delivery.status).to eq("dead_letter")
    expect(delivery.attempts).to eq(3)
    expect(recorded_sleeps).to eq([2, 4])

    ok_dispatcher = Batches::WebhookDispatcher.new(
      http_sender: ->(_u, _b, _h) { [202, nil] },
      sleeper: ->(_sec) {},
      resolver: stub_resolver
    )
    replayed = ok_dispatcher.replay!(delivery)
    expect(replayed.status).to eq("delivered")
    expect(replayed.last_http_status).to eq(202)
  end
end
