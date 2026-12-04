# frozen_string_literal: true

class StaticAssetCacheHeaders
  IMMUTABLE_CACHE_CONTROL = "public, max-age=31536000, immutable"
  HTML_REVALIDATE_CACHE_CONTROL = "no-cache"
  FINGERPRINTED_ASSET_PATH = %r{\A/assets/[^/]+-[A-Za-z0-9_-]{6,}\.[A-Za-z0-9]+\z}

  def initialize(app)
    @app = app
  end

  def call(env)
    status, headers, body = @app.call(env)
    path = env["PATH_INFO"].to_s

    if status == 200 || status == 304
      if FINGERPRINTED_ASSET_PATH.match?(path)
        set_cache_control(headers, IMMUTABLE_CACHE_CONTROL)
      elsif path == "/" || path == "/index.html"
        set_cache_control(headers, HTML_REVALIDATE_CACHE_CONTROL)
      end
    end

    [status, headers, body]
  end

  private

  def set_cache_control(headers, value)
    headers.delete("Cache-Control")
    headers["cache-control"] = value
  end
end
