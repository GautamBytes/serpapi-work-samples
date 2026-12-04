# Multi-stage production Dockerfile serving Rails 8 API + built React SPA in one container
FROM node:22-slim AS frontend-builder
WORKDIR /app/frontend
COPY frontend/package*.json ./
RUN npm ci
COPY frontend/ ./
RUN npm run build

FROM ruby:4.0-slim AS production
WORKDIR /app/backend

RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y build-essential libsqlite3-dev libyaml-dev libxml2-dev libxslt1-dev curl && \
    rm -rf /var/lib/apt/lists/*

ENV RAILS_ENV=production \
    RAILS_SERVE_STATIC_FILES=true \
    RAILS_LOG_LEVEL=info \
    PORT=3002 \
    BUNDLE_WITHOUT="development:test"

COPY backend/Gemfile backend/Gemfile.lock ./
RUN bundle install --jobs 4 --retry 3

COPY fixtures/ /app/fixtures/
COPY schemas/ /app/schemas/
COPY backend/ ./
COPY --from=frontend-builder /app/frontend/dist ./public

RUN chmod +x bin/docker-entrypoint && \
    mkdir -p storage tmp log && \
    useradd --create-home --shell /bin/bash app && \
    chown -R app:app /app

USER app
EXPOSE 3002

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD curl -fsS http://127.0.0.1:${PORT}/health || exit 1

ENTRYPOINT ["./bin/docker-entrypoint"]
CMD ["bundle", "exec", "puma", "-C", "config/puma.rb"]
