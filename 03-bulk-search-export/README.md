# Bulk Search & Export Prototype

A local Rails 8 + SQLite (WAL) + React prototype for a native SerpApi batching and export workflow, built around roadmap issues `#66`, `#65`, `#685`, `#851`, `#125`, and `#4227`.

If you want the deeper internal architecture notes (MongoDB/S3 sketch and a proposed `client_request_id` billing idempotency key), see [DESIGN.md](./DESIGN.md).

## Key details

- **Zero silent double-billing:** `SerpApi::Client#submit_async` sets `Net::HTTP#max_retries = 0` so dropped sockets don't silently fire a second paid request. Once `serpapi_search_id` is saved, crash recovery only polls the free Search Archive API. Pre-ID disconnects, read timeouts (`100s > 90s` server timeout), and ambiguous `5xx` responses quarantine the row to `needs_review` instead of retrying blindly.
- **Safe under concurrent workers:** Row dispatch uses atomic conditional updates with a `120s` lease (`dispatch_worker_id` + `dispatch_lease_expires_at`), so a slow/expired worker can't overwrite newer state (any late `search_id` still gets logged for review). Archive polls are guarded so late `Processing` replies never overwrite finished rows.
- **Webhooks without overlap or SSRF:** Completion webhooks are persisted atomically with `completion_notified_at`, signed with HMAC-SHA256, and restricted to `https://` public hosts with fail-closed DNS and `Net::HTTP#ipaddr=` pinning. Workers recheck their lease right before sending and bound the full outbound operation strictly inside the lease window.
- **Lossless exports & credential hygiene:** Constant-memory streaming CSV and JSONL keep every `caller_row_id` (including failed, `needs_review`, and `stuck_sla` rows). CSV escapes spreadsheet formulas; Account API snapshots are trimmed to a 6-field quota allowlist; query-string credentials return `400`; credential fields in CSV/JSON rows are rejected (`422`) and `csv_content` is filtered from Rails logs.
- **Production packaging:** Single multi-stage `Dockerfile` serving the Rails API + built React SPA (`ActionController::API` fallback with `Cache-Control: no-cache` on HTML, `immutable` only on fingerprinted `/assets/*`, JSON `404` for unknown `/api/*`, and DB-checked `/health`).

## Tests & local stress run

- **RSpec (`44 examples, 0 failures`):** Covers unit/request specs, auth & owner isolation, SSRF/IP pinning, lease races, webhook deadline/recheck behavior, CSV log filtering, and real local `TCPServer` upstream recovery tests.
- **10,000-row simulator stress script** (`bundle exec ruby bin/stress_test`): Runs against the in-process simulator with injected TCP drops, stuck-`Processing` rows, 429/503s, and a mid-batch crash — finishes with `0` duplicate-billed rows.
- **Live SerpApi smoke check:** Verified a 2-row live batch (`google` + `google_maps`) against `https://serpapi.com` (`async=true` -> real `search_id`s -> free Search Archive poll -> CSV/JSONL export) with exactly `2` credits spent and zero credential leakage.

## Running it

```bash
# Backend tests
cd backend
bundle install
RAILS_ENV=test bundle exec rake db:migrate
bundle exec rspec
```

```bash
# Local dev (two terminals)
cd backend && bundle exec rake db:migrate && bundle exec puma -C config/puma.rb
cd frontend && npm install && npm run dev
# Open http://localhost:5173
```

```bash
# Production Docker container
docker build -t serpapi-bulk-search .
docker run -p 3001:3001 \
  -e SECRET_KEY_BASE="$(openssl rand -hex 64)" \
  -e BULK_API_TOKEN="your-operator-token" \
  serpapi-bulk-search
```
