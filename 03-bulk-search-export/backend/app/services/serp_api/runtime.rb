# frozen_string_literal: true

module SerpApi
  # Manages live vs. simulator clients and per-batch simulator state so the
  # interactive Dashboard can demonstrate crash recovery, pre-ID disconnects,
  # and #4227 stuck-Processing SLAs cleanly alongside live SerpApi runs.
  class Runtime
    class << self
      def client_for(mode:, api_key: nil, batch_public_id: nil, fault_profile: nil)
        if mode.to_s == "live"
          resolved_key = api_key.presence || ENV["SERPAPI_API_KEY"]
          base_url = ENV["SERPAPI_BASE_URL"].presence || SerpApi::Client::DEFAULT_BASE_URL
          return SerpApi::Client.new(api_key: resolved_key, base_url: base_url)
        end

        if batch_public_id.present?
          simulator_registry[batch_public_id] ||= build_simulator(fault_profile)
        else
          default_simulator
        end
      end

      def reset_simulators!
        @simulator_registry = {}
        @default_simulator = nil
      end

      private

      def simulator_registry
        @simulator_registry ||= {}
      end

      def default_simulator
        @default_simulator ||= SerpApi::Simulator.new
      end

      def build_simulator(fault_profile)
        opts = (fault_profile || {}).transform_keys(&:to_sym)
        SerpApi::Simulator.new(
          total_searches_left: (opts[:total_searches_left] || 50_000).to_i,
          account_rate_limit_per_hour: (opts[:account_rate_limit_per_hour] || 10_000).to_i,
          pre_id_disconnect_rows: Array(opts[:pre_id_disconnect_rows]),
          stuck_processing_rows: Array(opts[:stuck_processing_rows]),
          rate_limit_once_rows: Array(opts[:rate_limit_once_rows]),
          server_503_once_rows: Array(opts[:server_503_once_rows]),
          hard_fail_rows: Array(opts[:hard_fail_rows]),
          polls_before_ready: (opts[:polls_before_ready] || 1).to_i
        )
      end
    end
  end
end
