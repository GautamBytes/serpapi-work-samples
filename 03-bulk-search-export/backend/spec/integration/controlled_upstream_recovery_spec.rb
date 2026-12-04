# frozen_string_literal: true

require "csv"
require "json"
require "socket"
require "rails_helper"

# End-to-end proof through the REAL Rails HTTP application entry point against a
# controlled local TCP/HTTP upstream server (zero live SerpApi calls).
# Verifies:
# - Actual upstream HTTP request counts (proving Net::HTTP max_retries=0 sends 1 request on TCP reset)
# - Real HTTP Account API quota allowlist projection (no api_key/email leakage)
# - Persisted search_id crash recovery via free Search Archive API
# - Ambiguous disconnect quarantine to needs_review
# - Concurrent /run calls without hijacking active rows or duplicating completion events
# - Complete caller_row_id coverage in CSV (formula-safe) & JSONL exports
RSpec.describe "Controlled Upstream End-to-End Recovery", type: :request do
  class ControlledUpstreamServer
    attr_reader :port, :request_counts

    def initialize
      @mutex = Mutex.new
      @request_counts = Hash.new(0)
      @searches = {}
      @server = TCPServer.new("127.0.0.1", 0)
      @port = @server.addr[1]
      @running = true
      @thread = Thread.new { serve_loop }
    end

    def base_url
      "http://127.0.0.1:#{@port}"
    end

    def stop
      @running = false
      @server.close unless @server.closed?
      @thread.join(2)
    rescue IOError
      nil
    end

    private

    def serve_loop
      while @running
        client = begin
          @server.accept
        rescue IOError, Errno::EBADF
          break
        end
        Thread.new(client) { |sock| handle_client(sock) }
      end
    end

    def handle_client(socket)
      request_line = socket.gets
      return unless request_line

      # Drain headers
      while (line = socket.gets)
        break if line == "\r\n" || line == "\n"
      end

      _method, target, _ver = request_line.split(" ", 3)
      uri = URI.parse("http://127.0.0.1#{target}")
      params = uri.query ? URI.decode_www_form(uri.query).to_h : {}

      case uri.path
      when "/account.json"
        record_request("account")
        write_json(socket, 200, {
          "api_key" => "leaked_upstream_key",
          "account_email" => "private@example.com",
          "plan_name" => "Controlled Local Upstream",
          "searches_per_month" => 10_000,
          "this_month_usage" => 10,
          "total_searches_left" => 9_990,
          "account_rate_limit_per_hour" => 5_000,
          "this_hour_searches" => 10
        })
      when "/search.json"
        q = params["q"].to_s
        record_request("search:#{q}")

        if q.start_with?("slow_")
          sleep 0.25
        end

        if q == "ambiguous_500"
          write_json(socket, 500, { "error" => "Internal server error" })
          return
        end

        if q == "drop_mid_flight"
          # Write partial status line and abruptly reset TCP connection before search_id is sent!
          socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 200\r\n\r\n{\"search_meta")
          socket.flush
          socket.close
          return
        end

        search_id = "ctrl_#{q.gsub(/[^a-z0-9]/i, '_')}"
        @mutex.synchronize do
          @searches[search_id] = { q: q, engine: params["engine"] || "google", stuck: (q == "stuck_forever") }
        end
        write_json(socket, 200, {
          "search_metadata" => { "id" => search_id, "status" => "Queued" }
        })
      when %r{\A/searches/([^/]+)\.json\z}
        search_id = Regexp.last_match(1)
        record_request("archive:#{search_id}")
        rec = @mutex.synchronize { @searches[search_id] }

        if rec.nil?
          write_json(socket, 404, { "error" => "Not found" })
        elsif rec[:stuck]
          write_json(socket, 200, { "search_metadata" => { "id" => search_id, "status" => "Processing" } })
        else
          write_json(socket, 200, {
            "search_metadata" => { "id" => search_id, "status" => "Success" },
            "organic_results" => [
              {
                "position" => 1,
                "title" => rec[:q] == "formula_row" ? '=HYPERLINK("https://evil.example","bad")' : "Result for #{rec[:q]}",
                "link" => "https://example.com/#{rec[:q]}",
                "source" => "Controlled Source",
                "snippet" => "Live-like controlled upstream snippet."
              }
            ]
          })
        end
      else
        write_json(socket, 404, { "error" => "Unknown path" })
      end
    ensure
      socket.close unless socket.closed?
    end

    def record_request(key)
      @mutex.synchronize { @request_counts[key] += 1 }
    end

    def write_json(socket, status, payload)
      body = payload.to_json
      socket.write("HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      socket.flush
    end
  end

  it "proves recovery, zero implicit retry on TCP drop, concurrent run safety, and lossless CSV/JSONL exports via real HTTP" do
    upstream = ControlledUpstreamServer.new
    orig_base = ENV["SERPAPI_BASE_URL"]
    orig_interval = ENV["LIVE_POLL_INTERVAL_SECONDS"]
    orig_rounds = ENV["LIVE_MAX_POLL_ROUNDS"]

    ENV["SERPAPI_BASE_URL"] = upstream.base_url
    ENV["LIVE_POLL_INTERVAL_SECONDS"] = "0"
    ENV["LIVE_MAX_POLL_ROUNDS"] = "2"

    headers = { "X-SerpApi-Key" => "dummy_local_key" }

    # 1. Account endpoint projects allowlist only (no api_key/email)
    get "/api/v1/account?mode=live", headers: headers
    expect(response).to have_http_status(:ok)
    acct = JSON.parse(response.body)["account"]
    expect(acct["total_searches_left"]).to eq(9_990)
    expect(acct).not_to have_key("api_key")
    expect(acct).not_to have_key("account_email")

    # 2. Create live-mode batch pointed at controlled local upstream
    post "/api/v1/batches",
         params: {
           name: "Controlled Upstream Batch",
           mode: "live",
           sla_processing_seconds: 1,
           rows: [
             { row_id: "r_ok", engine: "google", q: "ok_query", location: "Austin" },
             { row_id: "r_formula", engine: "google", q: "formula_row", location: "Austin" },
             { row_id: "r_drop", engine: "google", q: "drop_mid_flight", location: "Austin" },
             { row_id: "r_500", engine: "google", q: "ambiguous_500", location: "Austin" },
             { row_id: "r_stuck", engine: "google", q: "stuck_forever", location: "Austin" }
           ]
         },
         headers: headers,
         as: :json
    expect(response).to have_http_status(:created)
    batch_id = JSON.parse(response.body).dig("batch", "id")

    # 3. Pre-seed r_ok as already having persisted its search_id before a simulated restart
    batch = Batch.find_by!(public_id: batch_id)
    r_ok = batch.batch_rows.find_by!(caller_row_id: "r_ok")
    # Submit r_ok once to upstream so Archive has it, persist search_id, then restart via HTTP /run
    first_res = SerpApi::Client.new(api_key: "dummy_local_key", base_url: upstream.base_url).submit_async(
      { engine: "google", q: "ok_query" },
      caller_row_id: "r_ok"
    )
    r_ok.update!(
      status: "submitted",
      serpapi_search_id: first_res.dig("search_metadata", "id"),
      submission_attempts: 1,
      submitted_at: Time.current
    )

    # 4. Run through the REAL Rails POST /api/v1/batches/:id/run endpoint
    post "/api/v1/batches/#{batch_id}/run", headers: headers, as: :json
    expect(response).to have_http_status(:ok)

    # Sleep 1.1s and run again to let r_stuck cross sla_processing_seconds=1
    sleep 1.1
    post "/api/v1/batches/#{batch_id}/run", headers: headers, as: :json
    expect(response).to have_http_status(:ok)

    final_batch = JSON.parse(response.body)["batch"]
    expect(final_batch["status"]).to eq("completed_with_issues")
    expect(final_batch.dig("counts", "succeeded")).to eq(2)
    expect(final_batch.dig("counts", "needs_review")).to eq(2)
    expect(final_batch.dig("counts", "stuck_sla")).to eq(1)

    # 5. CRITICAL PROOF: Check ACTUAL HTTP request counts observed by controlled upstream server!
    # r_ok resumed via Archive API (search count == 1, NOT 2!)
    expect(upstream.request_counts["search:ok_query"]).to eq(1)
    # r_drop hit mid-flight TCP close; Net::HTTP max_retries=0 sent EXACTLY 1 HTTP request (NOT 2!)
    expect(upstream.request_counts["search:drop_mid_flight"]).to eq(1)
    # r_500 hit generic HTTP 500 -> conservative quarantine with EXACTLY 1 HTTP request (NOT retried!)
    expect(upstream.request_counts["search:ambiguous_500"]).to eq(1)
    expect(upstream.request_counts["search:formula_row"]).to eq(1)
    expect(upstream.request_counts["search:stuck_forever"]).to eq(1)

    # 6. Partial export preserves ALL 5 caller_row_ids in both CSV (formula-safe) and JSONL
    get "/api/v1/batches/#{batch_id}/export?format=csv", headers: headers
    expect(response).to have_http_status(:ok)
    csv_rows = CSV.parse(response.body, headers: true)
    expect(csv_rows.map { |r| r["caller_row_id"] }.uniq).to match_array(%w[r_ok r_formula r_drop r_500 r_stuck])
    formula_csv = csv_rows.find { |r| r["caller_row_id"] == "r_formula" }
    expect(formula_csv["item_title"]).to eq(%('=HYPERLINK("https://evil.example","bad")))

    get "/api/v1/batches/#{batch_id}/export?format=jsonl", headers: headers
    expect(response).to have_http_status(:ok)
    jsonl_ids = response.body.lines.map { |l| JSON.parse(l)["caller_row_id"] }
    expect(jsonl_ids).to match_array(%w[r_ok r_formula r_drop r_500 r_stuck])
  ensure
    upstream&.stop
    ENV["SERPAPI_BASE_URL"] = orig_base
    ENV["LIVE_POLL_INTERVAL_SECONDS"] = orig_interval
    ENV["LIVE_MAX_POLL_ROUNDS"] = orig_rounds
  end

  it "prevents concurrent runners from double-submitting slow rows or duplicating completion webhooks against real local HTTP" do
    upstream = ControlledUpstreamServer.new
    stub_resolver = double("Resolv", getaddresses: ["93.184.216.34"])
    client = SerpApi::Client.new(api_key: "dummy_local_key", base_url: upstream.base_url)

    batch = Batches::Creator.new(client: client, resolver: stub_resolver).call(
      name: "Concurrent Real HTTP Batch",
      mode: "live",
      rows: [
        { caller_row_id: "s1", engine: "google", q: "slow_alpha" },
        { caller_row_id: "s2", engine: "google", q: "slow_beta" },
        { caller_row_id: "s3", engine: "google", q: "slow_gamma" }
      ],
      webhook_url: "https://hooks.example.com/concurrent",
      webhook_secret: "whsec_concurrent_http"
    ).batch

    webhook_calls = []
    webhook_mutex = Mutex.new
    wh_dispatcher = Batches::WebhookDispatcher.new(
      http_sender: lambda do |url, body, headers|
        webhook_mutex.synchronize { webhook_calls << { url: url, body: body, headers: headers } }
        [200, nil]
      end,
      resolver: stub_resolver
    )

    threads = 2.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Batches::Dispatcher.new(
            batch: Batch.find(batch.id),
            client: SerpApi::Client.new(api_key: "dummy_local_key", base_url: upstream.base_url),
            webhook_dispatcher: wh_dispatcher,
            max_poll_rounds: 3
          ).run!
        end
      end
    end
    threads.each(&:join)

    # Every slow query submitted EXACTLY ONCE across two concurrent workers, 0 hijacks, 1 webhook!
    expect(upstream.request_counts["search:slow_alpha"]).to eq(1)
    expect(upstream.request_counts["search:slow_beta"]).to eq(1)
    expect(upstream.request_counts["search:slow_gamma"]).to eq(1)
    expect(batch.reload.status).to eq("completed")
    expect(batch.batch_rows.where(status: "succeeded").count).to eq(3)
    expect(batch.batch_rows.where("submission_attempts > 1").count).to eq(0)
    expect(webhook_calls.size).to eq(1)
    expect(batch.webhook_deliveries.count).to eq(1)
  ensure
    upstream&.stop
  end
end
