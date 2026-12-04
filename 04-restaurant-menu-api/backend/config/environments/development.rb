# frozen_string_literal: true

Rails.application.configure do
  config.enable_reloading = true
  config.eager_load = false
  config.consider_all_requests_local = true
  config.secret_key_base = ENV.fetch("SECRET_KEY_BASE", "dev-serpapi-menu-api-secret-key-0123456789abcdef")
end
