# frozen_string_literal: true

require_relative "boot"
require_relative "../lib/static_asset_cache_headers"

require "rails"
require "active_model/railtie"
require "active_record/railtie"
require "action_controller/railtie"

Bundler.require(*Rails.groups)

module SerpapiBulkSearch
  class Application < Rails::Application
    config.load_defaults 8.1
    config.api_only = true

    config.autoload_paths << Rails.root.join("app/services")
    config.eager_load_paths << Rails.root.join("app/services")

    config.time_zone = "UTC"
    config.filter_parameters += %i[
      api_key
      serpapi_api_key
      token
      access_token
      auth_token
      secret
      webhook_secret
      password
      authorization
      x_serpapi_key
      x_api_token
      csv_content
    ]

    allowed_origins = ENV.fetch("CORS_ORIGINS", "http://127.0.0.1:5173,http://localhost:5173").split(",").map(&:strip)
    config.middleware.insert_before 0, Rack::Cors do
      allow do
        origins(*allowed_origins)
        resource "*",
                 headers: :any,
                 methods: %i[get post put patch delete options head],
                 expose: %w[Content-Disposition X-Export-Format X-Total-Rows]
      end
    end
    config.middleware.insert_after Rack::Cors, StaticAssetCacheHeaders
  end
end
