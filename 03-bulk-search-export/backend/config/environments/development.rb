# frozen_string_literal: true

Rails.application.configure do
  config.enable_reloading = true
  config.eager_load = false
  config.consider_all_requests_local = true
  config.active_support.deprecation = :log
  config.active_record.migration_error = :page_load
  config.secret_key_base = ENV.fetch("SECRET_KEY_BASE", "dev-serpapi-bulk-search-secret-key-base-0123456789abcdef")
end
