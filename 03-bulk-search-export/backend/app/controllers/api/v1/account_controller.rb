# frozen_string_literal: true

module Api
  module V1
    class AccountController < ApplicationController
      def show
        mode = params[:mode].presence || (caller_serpapi_key.present? ? "live" : "simulator")
        api_key = resolve_live_api_key!(mode: mode)
        client = SerpApi::Runtime.client_for(mode: mode, api_key: api_key)
        render json: { mode: mode, account: SerpApi::AccountProjector.project(client.account) }
      end
    end
  end
end
