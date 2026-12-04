# frozen_string_literal: true

require "net/http"
require "resolv"
require "rails_helper"

RSpec.describe "Task 1 Hardening Regressions", type: :request do
  describe "1. Trusted identity binding and live-mode server-key protection" do
    it "ignores caller-supplied X-Owner-Id and X-Operator-Role headers in both authenticated and local modes" do
      orig_ids = ENV["BULK_AUTH_IDENTITIES"]
      ENV["BULK_AUTH_IDENTITIES"] = "tok_a:tenant_a:operator,tok_b:tenant_b:operator,tok_va:tenant_a:viewer"

      # Tenant A creates batch even if trying to spoof X-Owner-Id: tenant_b
      post "/api/v1/batches",
           params: { name: "A Batch", mode: "simulator", rows: [{ row_id: "r1", engine: "google", q: "alpha" }] },
           headers: { "Authorization" => "Bearer tok_a", "X-Owner-Id" => "tenant_b" },
           as: :json
      expect(response).to have_http_status(:created)
      batch_id = JSON.parse(response.body).dig("batch", "id")
      expect(Batch.find_by!(public_id: batch_id).owner_id).to eq("tenant_a")

      # Tenant B cannot access Tenant A's batch even by spoofing X-Owner-Id: tenant_a
      get "/api/v1/batches/#{batch_id}",
          headers: { "Authorization" => "Bearer tok_b", "X-Owner-Id" => "tenant_a" }
      expect(response).to have_http_status(:forbidden)

      # Tenant A viewer cannot escalate role via X-Operator-Role: operator
      post "/api/v1/batches/#{batch_id}/run",
           headers: { "Authorization" => "Bearer tok_va", "X-Operator-Role" => "operator" },
           as: :json
      expect(response).to have_http_status(:forbidden)
    ensure
      ENV["BULK_AUTH_IDENTITIES"] = orig_ids
    end

    it "requires authentication whenever live mode would spend a server-side SERPAPI_API_KEY" do
      orig_key = ENV["SERPAPI_API_KEY"]
      orig_op = ENV["BULK_API_TOKEN"]
      orig_ids = ENV["BULK_AUTH_IDENTITIES"]
      ENV["SERPAPI_API_KEY"] = "server_paid_key_secret"
      ENV.delete("BULK_API_TOKEN")
      ENV.delete("BULK_AUTH_IDENTITIES")

      # Token-free local simulator still works cleanly
      get "/api/v1/account"
      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)["mode"]).to eq("simulator")

      # Unauthenticated live mode MUST be rejected so anonymous callers cannot burn server credits
      get "/api/v1/account?mode=live"
      expect(response).to have_http_status(:unauthorized)

      post "/api/v1/batches",
           params: { name: "Unauthorized Live", mode: "live", rows: [{ row_id: "l1", engine: "google", q: "test" }] },
           as: :json
      expect(response).to have_http_status(:unauthorized)
    ensure
      ENV["SERPAPI_API_KEY"] = orig_key
      ENV["BULK_API_TOKEN"] = orig_op
      ENV["BULK_AUTH_IDENTITIES"] = orig_ids
    end
  end

  describe "2. Fail-closed webhook validation, IP-pinned TLS, and atomic completion persistence" do
    it "fails closed when DNS returns empty or raises ResolvError" do
      empty_resolver = double("Resolv", getaddresses: [])
      failing_resolver = double("Resolv")
      allow(failing_resolver).to receive(:getaddresses).and_raise(Resolv::ResolvError, "NXDOMAIN")

      expect { Batches::WebhookUrlValidator.validate!("https://unresolvable.example.com/hook", resolver: empty_resolver) }
        .to raise_error(Batches::ValidationError)
      expect { Batches::WebhookUrlValidator.validate!("https://nxdomain.example.com/hook", resolver: failing_resolver) }
        .to raise_error(Batches::ValidationError)
    end

    it "pins Net::HTTP ipaddr to the exact validated IP with OpenSSL::SSL::VERIFY_PEER" do
      stub_resolver = double("Resolv", getaddresses: ["93.184.216.34"])
      sim = SerpApi::Simulator.new
      batch = Batches::Creator.new(client: sim, resolver: stub_resolver).call(
        name: "Pinned TLS Batch",
        rows: [{ caller_row_id: "p1", engine: "google", q: "tls" }],
        webhook_url: "https://hooks.example.com/pinned",
        webhook_secret: "whsec_pin"
      ).batch
      Batches::Dispatcher.new(batch: batch, client: sim, max_poll_rounds: 2).run!

      fake_http = instance_double(Net::HTTP)
      expect(Net::HTTP).to receive(:new).with("hooks.example.com", 443).and_return(fake_http)
      expect(fake_http).to receive(:ipaddr=).with("93.184.216.34")
      expect(fake_http).to receive(:use_ssl=).with(true)
      expect(fake_http).to receive(:verify_mode=).with(OpenSSL::SSL::VERIFY_PEER)
      allow(fake_http).to receive(:open_timeout=)
      allow(fake_http).to receive(:read_timeout=)
      allow(fake_http).to receive(:started?).and_return(false)
      expect(fake_http).to receive(:max_retries=).with(0)
      allow(fake_http).to receive(:request).and_return(double("Net::HTTPResponse", code: "200", body: "ok"))

      delivery = Batches::WebhookDispatcher.new(resolver: stub_resolver).deliver_batch_completion!(batch.reload)
      expect(delivery.status).to eq("delivered")
    end

    it "persists completion_notified_at and the WebhookDelivery atomically so a crash before send is never lost" do
      stub_resolver = double("Resolv", getaddresses: ["93.184.216.34"])
      sim = SerpApi::Simulator.new
      batch = Batches::Creator.new(client: sim, resolver: stub_resolver).call(
        name: "Atomic Webhook Batch",
        rows: [{ caller_row_id: "aw1", engine: "google", q: "atomic" }],
        webhook_url: "https://hooks.example.com/atomic",
        webhook_secret: "whsec_atomic"
      ).batch

      # Crash right after enqueue before HTTP send completes
      crashing_wh = Batches::WebhookDispatcher.new(
        http_sender: ->(_u, _b, _h) { raise RuntimeError, "simulated worker crash before HTTP send" },
        resolver: stub_resolver
      )
      allow(crashing_wh).to receive(:deliver_existing!).and_raise(RuntimeError, "crash before send")

      expect do
        Batches::Dispatcher.new(
          batch: batch,
          client: sim,
          webhook_dispatcher: crashing_wh,
          max_poll_rounds: 2
        ).run!
      end.to raise_error(RuntimeError, "crash before send")

      # Delivery row MUST already be persisted in DB in pending status alongside completion_notified_at!
      expect(batch.reload.completion_notified_at).to be_present
      expect(batch.webhook_deliveries.where(status: "pending").count).to eq(1)

      # Next worker run recovers and delivers the pending delivery EXACTLY ONCE (no duplicate row!)
      delivered = []
      ok_wh = Batches::WebhookDispatcher.new(
        http_sender: ->(u, b, h) { delivered << [u, b, h]; [200, nil] },
        resolver: stub_resolver
      )
      Batches::Dispatcher.new(
        batch: batch.reload,
        client: sim,
        webhook_dispatcher: ok_wh,
        max_poll_rounds: 2
      ).run!

      expect(delivered.size).to eq(1)
      expect(batch.webhook_deliveries.count).to eq(1)
      expect(batch.webhook_deliveries.first.status).to eq("delivered")
    end
  end

  describe "3. Conservative paid 5xx handling, actual attempt counts, and lease-fenced writes" do
    it "treats generic upstream 500/502/503 on paid submit_async as AmbiguousAcceptanceError" do
      client = SerpApi::Client.new(api_key: "dummy_key")
      [500, 502, 503, 504].each do |status_code|
        resp = double("Net::HTTPResponse", code: status_code.to_s, body: '{"error":"upstream error"}')
        allow(resp).to receive(:[]).and_return(nil)
        allow(client).to receive(:perform_http_get).and_return(resp)
        expect { client.submit_async({ engine: "google", q: "test" }) }
          .to raise_error(SerpApi::AmbiguousAcceptanceError), "Expected HTTP #{status_code} to be treated as AmbiguousAcceptanceError"
      end
    end

    it "keeps actual submission_attempts count instead of decrementing on 429 retries" do
      sim = SerpApi::Simulator.new(rate_limit_once_rows: ["r_429"])
      batch = Batches::Creator.new(client: sim).call(
        name: "Attempt Count Batch",
        rows: [{ caller_row_id: "r_429", engine: "google", q: "retry_count" }]
      ).batch

      Batches::Dispatcher.new(batch: batch, client: sim, max_poll_rounds: 2).run!
      row = batch.batch_rows.find_by!(caller_row_id: "r_429")
      expect(row.status).to eq("succeeded")
      expect(row.submission_attempts).to eq(2)
      expect(sim.submission_count_for("r_429")).to eq(1)
    end

    it "prevents a late response from an expired worker from overwriting quarantine or operator resolution" do
      sim = SerpApi::Simulator.new
      batch = Batches::Creator.new(client: sim).call(
        name: "Late Worker Fence Batch",
        rows: [{ caller_row_id: "late_1", engine: "google", q: "slow_late" }]
      ).batch
      row = batch.batch_rows.find_by!(caller_row_id: "late_1")

      # Custom client: while Worker A's HTTP call is in flight, simulate lease expiry + operator marking row failed!
      fenced_client = double("Client")
      allow(fenced_client).to receive(:submit_async) do
        # Simulate another worker quarantining the expired lease and an operator marking it failed
        row.reload.update!(
          status: "failed",
          dispatch_worker_id: nil,
          dispatch_lease_expires_at: nil,
          error_code: "operator_marked_failed",
          error_message: "Resolved by operator while worker A stalled"
        )
        # Worker A's late HTTP response finally arrives with a search_id
        { "search_metadata" => { "id" => "late_orphan_search_999", "status" => "Queued" } }
      end
      allow(fenced_client).to receive(:fetch_archive)

      Batches::Dispatcher.new(batch: batch, client: fenced_client, max_poll_rounds: 1).run!

      row.reload
      expect(row.status).to eq("failed")
      expect(row.error_code).to eq("operator_marked_failed")
      expect(row.serpapi_search_id).to be_nil
      expect(batch.audit_events.where(batch_row: row, event_type: "row_late_response_ignored")).to exist
    end
  end

  describe "4. Old stored account snapshots omit secrets in API responses and exports" do
    it "strips legacy secrets stored in preflight_account_json on API reads and exports" do
      batch = Batch.create!(
        name: "Legacy Snapshot Batch",
        mode: "simulator",
        owner_id: "local_operator",
        status: "completed",
        total_rows: 1,
        preflight_account_json: {
          "api_key" => "legacy_secret_key_999",
          "account_email" => "legacy-owner@company.com",
          "account_id" => "legacy_acct_777",
          "total_searches_left" => 4200
        }.to_json
      )
      batch.batch_rows.create!(
        caller_row_id: "leg_1",
        engine: "google",
        query: "legacy test",
        params_json: { "engine" => "google", "q" => "legacy test" }.to_json,
        status: "succeeded",
        result_json: { "organic_results" => [{ "position" => 1, "title" => "Safe", "link" => "https://example.com" }] }.to_json
      )

      get "/api/v1/batches/#{batch.public_id}"
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("legacy_secret_key_999")
      expect(response.body).not_to include("legacy-owner@company.com")
      expect(response.body).not_to include("legacy_acct_777")

      get "/api/v1/batches/#{batch.public_id}/export?format=csv"
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("legacy_secret_key_999")
    end
  end
end
