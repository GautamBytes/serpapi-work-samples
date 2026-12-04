# frozen_string_literal: true

require "securerandom"

module SerpApi
  # Deterministic fault-injecting SerpApi simulator supporting Account API,
  # async Search submission, and free Search Archive polling while recording
  # exact upstream credit-consuming submission counts per caller_row_id.
  class Simulator
    attr_reader :total_submissions, :total_archive_polls

    def initialize(
      total_searches_left: 50_000,
      account_rate_limit_per_hour: 10_000,
      pre_id_disconnect_rows: [],
      stuck_processing_rows: [],
      rate_limit_once_rows: [],
      server_503_once_rows: [],
      hard_fail_rows: [],
      polls_before_ready: 1
    )
      @mutex = Mutex.new
      @total_searches_left = total_searches_left
      @account_rate_limit_per_hour = account_rate_limit_per_hour
      @pre_id_disconnect_rows = pre_id_disconnect_rows.map(&:to_s).to_h { |id| [id, true] }
      @stuck_processing_rows = stuck_processing_rows.map(&:to_s).to_h { |id| [id, true] }
      @rate_limit_once_rows = rate_limit_once_rows.map(&:to_s).to_h { |id| [id, true] }
      @server_503_once_rows = server_503_once_rows.map(&:to_s).to_h { |id| [id, true] }
      @hard_fail_rows = hard_fail_rows.map(&:to_s).to_h { |id| [id, true] }
      @polls_before_ready = polls_before_ready

      @transient_faults_triggered = {}
      @submit_counts = Hash.new(0)
      @searches = {}
      @total_submissions = 0
      @total_archive_polls = 0
    end

    def account
      @mutex.synchronize do
        {
          "account_id" => "sim_acct_serpapi_demo",
          "plan_name" => "Big Data Simulator Plan",
          "searches_per_month" => 50_000,
          "this_month_usage" => @total_submissions,
          "total_searches_left" => [@total_searches_left - @total_submissions, 0].max,
          "account_rate_limit_per_hour" => @account_rate_limit_per_hour,
          "this_hour_searches" => @total_submissions
        }
      end
    end

    def submit_async(params, caller_row_id: nil)
      row_key = caller_row_id.to_s
      normalized = params.transform_keys(&:to_s)

      @mutex.synchronize do
        if @rate_limit_once_rows[row_key] && !@transient_faults_triggered["429:#{row_key}"]
          @transient_faults_triggered["429:#{row_key}"] = true
          raise SerpApi::RateLimitError, "Simulated HTTP 429 hourly throughput limit for #{row_key}"
        end

        if @server_503_once_rows[row_key] && !@transient_faults_triggered["503:#{row_key}"]
          @transient_faults_triggered["503:#{row_key}"] = true
          raise SerpApi::TransientServerError, "Simulated HTTP 503 intermittent error (#4643) for #{row_key}"
        end

        # From this point onward, SerpApi has accepted and billed the credit.
        @total_submissions += 1
        @submit_counts[row_key] += 1

        search_id = "sim_#{SecureRandom.hex(8)}"
        @searches[search_id] = {
          id: search_id,
          caller_row_id: row_key,
          params: normalized,
          polls: 0,
          stuck: @stuck_processing_rows[row_key] || false,
          hard_fail: @hard_fail_rows[row_key] || false
        }

        if @pre_id_disconnect_rows[row_key]
          raise SerpApi::AmbiguousAcceptanceError,
                "Simulated TCP reset / read timeout after upstream acceptance before search_id returned (serpapi-javascript #62)"
        end

        {
          "search_metadata" => {
            "id" => search_id,
            "status" => "Queued",
            "json_endpoint" => "https://serpapi.com/searches/#{search_id}.json"
          }
        }
      end
    end

    def fetch_archive(search_id)
      @mutex.synchronize do
        @total_archive_polls += 1
        record = @searches[search_id]
        raise SerpApi::ClientError, "Search ID #{search_id} not found in simulator archive" unless record

        record[:polls] += 1

        if record[:stuck]
          return {
            "search_metadata" => {
              "id" => search_id,
              "status" => "Processing"
            }
          }
        end

        if record[:polls] < @polls_before_ready
          return {
            "search_metadata" => {
              "id" => search_id,
              "status" => "Processing"
            }
          }
        end

        if record[:hard_fail]
          return {
            "search_metadata" => {
              "id" => search_id,
              "status" => "Error"
            },
            "error" => "Google hasn't returned any results for this query."
          }
        end

        build_success_payload(record)
      end
    end

    def submission_count_for(caller_row_id)
      @mutex.synchronize { @submit_counts[caller_row_id.to_s] }
    end

    def all_submission_counts
      @mutex.synchronize { @submit_counts.dup }
    end

    def search_ids_for(caller_row_id)
      @mutex.synchronize do
        @searches.values.select { |rec| rec[:caller_row_id] == caller_row_id.to_s }.map { |rec| rec[:id] }
      end
    end

    private

    def build_success_payload(record)
      engine = record[:params]["engine"] || "google"
      query = record[:params]["q"] || "unknown"
      location = record[:params]["location"] || "United States"

      base = {
        "search_metadata" => {
          "id" => record[:id],
          "status" => "Success",
          "total_time_taken" => 1.42
        },
        "search_parameters" => record[:params]
      }

      case engine
      when "google_maps"
        base.merge(
          "local_results" => [
            {
              "position" => 1,
              "title" => "#{query.split.map(&:capitalize).join(' ')} Flagship",
              "website" => "https://maps-example.com/#{record[:caller_row_id]}/1",
              "rating" => 4.7,
              "reviews" => 412,
              "price" => "$$",
              "address" => "100 Main St, #{location}",
              "type" => "Local Business"
            },
            {
              "position" => 2,
              "title" => "#{query.split.map(&:capitalize).join(' ')} Downtown",
              "website" => "https://maps-example.com/#{record[:caller_row_id]}/2",
              "rating" => 4.4,
              "reviews" => 189,
              "price" => "$",
              "address" => "250 Congress Ave, #{location}",
              "type" => "Local Business"
            }
          ]
        )
      when "google_shopping"
        base.merge(
          "shopping_results" => [
            {
              "position" => 1,
              "title" => "#{query} Pro Edition",
              "link" => "https://shop-example.com/#{record[:caller_row_id]}/1",
              "source" => "Retail Direct",
              "price" => "$149.99",
              "rating" => 4.8,
              "reviews" => 920
            },
            {
              "position" => 2,
              "title" => "#{query} Standard",
              "link" => "https://shop-example.com/#{record[:caller_row_id]}/2",
              "source" => "MarketHub",
              "price" => "$119.00",
              "rating" => 4.3,
              "reviews" => 315
            }
          ]
        )
      else
        base.merge(
          "organic_results" => [
            {
              "position" => 1,
              "title" => "Top Guide: #{query} in #{location}",
              "link" => "https://example.com/#{record[:caller_row_id]}/1",
              "source" => "Example Authority",
              "snippet" => "Comprehensive local guide for #{query} across #{location}."
            },
            {
              "position" => 2,
              "title" => "Comparing #{query} options (#{location})",
              "link" => "https://reviews.example.com/#{record[:caller_row_id]}/2",
              "source" => "Local Reviews",
              "snippet" => "Independent comparison and rankings for #{query} in #{location}."
            }
          ]
        )
      end
    end
  end
end
