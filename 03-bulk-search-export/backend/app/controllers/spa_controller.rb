# frozen_string_literal: true

class SpaController < ActionController::API
  def index
    index_path = Rails.public_path.join("index.html")
    if File.exist?(index_path)
      response.headers["Cache-Control"] = "no-cache"
      response.headers["X-Content-Type-Options"] = "nosniff"
      response.headers["Referrer-Policy"] = "no-referrer"
      render body: File.binread(index_path), content_type: "text/html; charset=utf-8"
    else
      render json: { error: "not_found", message: "Frontend static bundle not built; run Vite dev server or Docker production build." },
             status: :not_found
    end
  end

  def api_not_found
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["Referrer-Policy"] = "no-referrer"
    response.headers["Cache-Control"] = "no-store"
    render json: { error: "not_found", message: "API endpoint not found." }, status: :not_found
  end
end
