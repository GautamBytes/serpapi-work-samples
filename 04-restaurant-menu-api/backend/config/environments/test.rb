# frozen_string_literal: true

Rails.application.configure do
  config.enable_reloading = false
  config.eager_load = false
  config.consider_all_requests_local = true
  config.action_dispatch.show_exceptions = :rescuable
  config.secret_key_base = "test-serpapi-menu-api-secret-key-0123456789abcdef"
  config.log_level = :warn
end
