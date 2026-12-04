# frozen_string_literal: true

threads ENV.fetch("RAILS_MAX_THREADS", 8), ENV.fetch("RAILS_MAX_THREADS", 8)
port ENV.fetch("PORT", 3002)
environment ENV.fetch("RAILS_ENV", "development")
