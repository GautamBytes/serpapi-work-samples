# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Security, Account Projection, Access Control, and Webhook SSRF", type: :request do
  describe "Account API allowlist projection" do
    it "strips api_key, account_email, account_id, and arbitrary fields before returning or storing" do
      raw = {
        "api_key" => "sk_secret_do_not_leak",
        "account_email" => "ceo@company.com",
        "account_id" => "acct_99999",
        "extra_internal_flag" => true,
        "plan_name" => "Big Data Plan",
        "searches_per_month" => 30_000,
        "this_month_usage" => 1_200,
        "total_searches_left" => 28_800,
        "account_rate_limit_per_hour" => 6_000,
        "this_hour_searches" => 45
      }

      projected = SerpApi::AccountProjector.project(raw)
      expect(projected.keys).to match_array(SerpApi::AccountProjector::ALLOWED_QUOTA_FIELDS)
      expect(projected).not_to have_key("api_key")
      expect(projected).not_to have_key("account_email")
      expect(projected).not_to have_key("account_id")
      expect(projected).not_to have_key("extra_internal_flag")

      get "/api/v1/account"
      expect(response).to have_http_status(:ok)
      acct = JSON.parse(response.body)["account"]
      expect(acct).not_to have_key("account_id")
      expect(acct).not_to have_key("api_key")
      expect(acct["total_searches_left"]).to eq(50_000)
    end
  end

  describe "Query-string credential rejection" do
    it "rejects api_key and token query parameters with 400 Bad Request" do
      get "/api/v1/account?api_key=leaked_in_url"
      expect(response).to have_http_status(:bad_request)
      expect(JSON.parse(response.body)["error"]).to eq("invalid_credential_transport")

      get "/api/v1/batches?token=leaked_token"
      expect(response).to have_http_status(:bad_request)
    end
  end

  describe "Access controls for batches, exports, operator actions, and webhook replays" do
    around do |example|
      orig_ids = ENV["BULK_AUTH_IDENTITIES"]
      orig_op = ENV["BULK_API_TOKEN"]
      orig_view = ENV["BULK_VIEWER_TOKEN"]
      ENV.delete("BULK_API_TOKEN")
      ENV.delete("BULK_VIEWER_TOKEN")
      ENV["BULK_AUTH_IDENTITIES"] = "op_a_tok:tenant_a:operator,op_b_tok:tenant_b:operator,view_a_tok:tenant_a:viewer"
      example.run
    ensure
      ENV["BULK_AUTH_IDENTITIES"] = orig_ids
      ENV["BULK_API_TOKEN"] = orig_op
      ENV["BULK_VIEWER_TOKEN"] = orig_view
    end

    it "enforces bearer token auth, cross-owner isolation, and operator-only mutation permissions" do
      # Unauthenticated -> 401
      get "/api/v1/batches"
      expect(response).to have_http_status(:unauthorized)

      # Owner A (operator, bound strictly to token op_a_tok) creates a batch
      op_a_headers = { "Authorization" => "Bearer op_a_tok" }
      post "/api/v1/batches",
           params: {
             name: "Tenant A Batch",
             mode: "simulator",
             rows: [{ row_id: "a1", engine: "google", q: "serpapi" }],
             fault_profile: { pre_id_disconnect_rows: ["a1"] }
           },
           headers: op_a_headers,
           as: :json
      expect(response).to have_http_status(:created)
      batch_id = JSON.parse(response.body).dig("batch", "id")

      # Run as Owner A -> row a1 quarantined in needs_review
      post "/api/v1/batches/#{batch_id}/run", headers: op_a_headers, as: :json
      expect(response).to have_http_status(:ok)

      # Create a webhook delivery record on Tenant A's batch to test replay access control
      batch_record = Batch.find_by!(public_id: batch_id)
      delivery = batch_record.webhook_deliveries.create!(
        event_type: "batch.completed_with_issues",
        target_url: "https://hooks.example.com/serpapi",
        payload_json: "{}",
        signature_header: "sha256=abc",
        status: "dead_letter"
      )

      # Owner B (bound strictly to token op_b_tok, even if spoofing X-Owner-Id: tenant_a) -> 403
      op_b_headers = { "Authorization" => "Bearer op_b_tok", "X-Owner-Id" => "tenant_a" }
      get "/api/v1/batches/#{batch_id}", headers: op_b_headers
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/batches/#{batch_id}/export?format=csv", headers: op_b_headers
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/batches/#{batch_id}/rows/a1/resolve",
           params: { resolution_action: "mark_failed" },
           headers: op_b_headers,
           as: :json
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/webhooks/#{delivery.id}/replay", headers: op_b_headers, as: :json
      expect(response).to have_http_status(:forbidden)

      # Viewer for Tenant A can read batch/export, but gets 403 on operator mutations (even with X-Operator-Role: operator)
      viewer_a_headers = { "Authorization" => "Bearer view_a_tok", "X-Operator-Role" => "operator" }
      get "/api/v1/batches/#{batch_id}", headers: viewer_a_headers
      expect(response).to have_http_status(:ok)

      get "/api/v1/batches/#{batch_id}/export?format=csv", headers: viewer_a_headers
      expect(response).to have_http_status(:ok)

      post "/api/v1/batches/#{batch_id}/rows/a1/resolve",
           params: { resolution_action: "mark_failed" },
           headers: viewer_a_headers,
           as: :json
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/webhooks/#{delivery.id}/replay", headers: viewer_a_headers, as: :json
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "Webhook destination SSRF policy" do
    let(:public_resolver) { double("Resolv", getaddresses: ["93.184.216.34"]) }
    let(:private_resolver) { double("Resolv", getaddresses: ["192.168.1.50"]) }

    it "rejects non-HTTPS schemes, userinfo, localhost, cloud metadata, private IPs, and private DNS resolutions" do
      blocked = [
        "http://hooks.example.com/cb",
        "file:///etc/passwd",
        "https://user:pass@hooks.example.com/cb",
        "https://localhost/hook",
        "https://127.0.0.1/hook",
        "https://169.254.169.254/latest/meta-data/",
        "https://10.0.0.5/internal",
        "https://172.16.0.1/internal",
        "https://192.168.1.1/internal",
        "https://[::1]/hook",
        "https://[::ffff:127.0.0.1]/hook",
        "https://service.internal/hook"
      ]

      blocked.each do |url|
        expect { Batches::WebhookUrlValidator.validate!(url, resolver: public_resolver) }
          .to raise_error(Batches::ValidationError), "Expected #{url} to be rejected"
      end

      expect { Batches::WebhookUrlValidator.validate!("https://rebind.example.com/hook", resolver: private_resolver) }
        .to raise_error(Batches::ValidationError, /restricted IP range/)

      expect(Batches::WebhookUrlValidator.validate!("https://hooks.example.com/cb", resolver: public_resolver))
        .to eq("https://hooks.example.com/cb")
    end
  end
end
