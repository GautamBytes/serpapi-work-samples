# frozen_string_literal: true

Rails.application.configure do
  config.enable_reloading = false
  config.eager_load = true
  config.consider_all_requests_local = false

  # Fail fast in production if SECRET_KEY_BASE is missing — never fall back to a committed secret.
  config.secret_key_base = ENV.fetch("SECRET_KEY_BASE")

  config.log_level = ENV.fetch("RAILS_LOG_LEVEL", "info")
  config.log_tags = [:request_id]
  logger = ActiveSupport::Logger.new($stdout)
  logger.formatter = ::Logger::Formatter.new
  config.logger = ActiveSupport::TaggedLogging.new(logger)

  config.assume_ssl = ENV["ASSUME_SSL"] == "true"
  config.force_ssl = ENV["FORCE_SSL"] == "true"

  config.public_file_server.enabled = ENV.fetch("RAILS_SERVE_STATIC_FILES", "true") == "true"
  config.public_file_server.headers = {
    "Cache-Control" => "no-cache"
  }
end
