# frozen_string_literal: true

class HealthController < ActionController::API
  def show
    ActiveRecord::Base.connection.execute("SELECT 1")
    pending = ActiveRecord::Base.connection_pool.migration_context.needs_migration?

    if pending
      render json: { status: "degraded", database: "connected", migrations: "pending" }, status: :service_unavailable
    else
      render json: { status: "ok", database: "connected", migrations: "up_to_date" }, status: :ok
    end
  rescue StandardError => e
    render json: { status: "error", database: "unavailable", message: e.class.name }, status: :service_unavailable
  end
end
