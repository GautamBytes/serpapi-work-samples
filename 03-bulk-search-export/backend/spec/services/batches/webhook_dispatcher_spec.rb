# frozen_string_literal: true

require "rails_helper"

RSpec.describe Batches::WebhookDispatcher do
  it "signs completion payloads with HMAC-SHA256, retries transient failures, dead-letters persistent failures, and replays cleanly" do
    sim = SerpApi::Simulator.new
    stub_resolver = double("Resolv", getaddresses: ["93.184.216.34"])
    batch = Batches::Creator.new(client: sim, resolver: stub_resolver).call(
      name: "Webhook batch",
      rows: [{ caller_row_id: "r1", engine: "google", q: "serpapi" }],
      webhook_url: "https://hooks.example.com/serpapi",
      webhook_secret: "whsec_test_secret"
    ).batch
    Batches::Dispatcher.new(batch: batch, client: sim, max_poll_rounds: 2).run!

    captured = []
    failing_sender = lambda do |url, body, headers|
      captured << { url: url, body: body, headers: headers }
      [500, "downstream unavailable"]
    end

    delivery = described_class.new(http_sender: failing_sender, sleeper: ->(_s) {}, resolver: stub_resolver).deliver_batch_completion!(batch.reload)
    expect(delivery.status).to eq("dead_letter")
    expect(delivery.attempts).to eq(3)

    expected_sig = described_class.sign(captured.first[:body], "whsec_test_secret")
    expect(captured.first[:headers]["X-SerpApi-Signature"]).to eq(expected_sig)
    expect(captured.first[:headers]["X-SerpApi-Event"]).to eq("batch.completed")

    # Replay succeeds once receiver recovers
    ok_sender = ->(_url, _body, _headers) { [200, nil] }
    replayed = described_class.new(http_sender: ok_sender, sleeper: ->(_s) {}, resolver: stub_resolver).replay!(delivery)
    expect(replayed.status).to eq("delivered")
    expect(replayed.last_http_status).to eq(200)
  end
end
