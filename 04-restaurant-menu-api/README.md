# Restaurant Menu API Prototype (`#1771`)

A local Rails 8 + Nokogiri + React prototype for SerpApi roadmap issue [`#1771` — Scrape menu items of a restaurant](https://github.com/serpapi/public-roadmap/issues/1771).

For the schema tradeoff notes (including `@coopers`'s original `#1771` schemas under [schemas/](./schemas/)), see [SCHEMA_RFC.md](./SCHEMA_RFC.md).

## How it works

1. **Layer A — Google KG menu HTML parser (`Parsers::GoogleKgMenuParser`)**
   Handles the four Knowledge Graph states (`single_menu`, `multiple_menus` without merging same-name Lunch/Dinner items, `highlights_only`, and `no_data`), with a `512 KB` payload cap (`413`) on `POST /api/v1/menus/parse_kg_html`.
2. **Layer B — Multi-source `place_id -> menu` reconciler (`SerpApi::MenuSourcesClient` + `Reconciliation::MenuReconciler`)**
   - Chains `google_maps` -> `google_maps_order_providers` -> `doordash_store` -> `yelp`/`yelp_place` (`full_menu=true`) -> domain-verified `extract`.
   - Includes a first-party HTML/Markdown menu parser tested against Via Carota's real plain-text menu (`fixtures/via_carota_text.html`, 146 dishes/drinks including multi-tier wine prices).
   - **Identity & channel discipline:** `EntityMatcher` checks full street core names, directions, and suffixes so nearby same-brand branches get rejected instead of silently merged. Ordering channels stay separate (`dine_in`, `pickup_doordash`, `delivery_doordash`, `unknown_doordash`).
   - **Outage & conflict handling:** DoorDash fetch/parse errors are isolated per target — if delivery returns HTTP `503`, pickup still runs and comes back fresh. Missing items, channels, or individual variants survive consecutive outages as `stale` with their original provenance until fresh data returns, and conflicting same-context prices surface as `abstained_conflict`.
   - **Security & isolation:** Credit-spending `mode=live` routes require `MENU_API_TOKEN` or a caller-supplied `X-SerpApi-Key` plus per-minute rate limiting (`429`); query-string keys are rejected (`400`); fixture and live snapshots are isolated by `(google_place_id, mode)`.
   - **Production packaging:** Single multi-stage `Dockerfile` serving Rails + built React SPA (`no-cache` on `/` and deep links, `immutable` only on fingerprinted `/assets/*`, JSON `404` on unknown `/api/*`, DB-checked `/health`).

## Tests & local fixture benchmark

- **RSpec (`31 examples, 0 failures`):** Covers KG parsing, real Via Carota HTML parsing, controlled local HTTP contract tests for the full `place_id -> menu` chain (including delivery `503` + pickup `200`), consecutive-outage stale preservation, branch matching, auth/rate-limiting, and SPA routing/caching.
- **28-case fixture benchmark** (`bundle exec ruby bin/run_benchmark`): `1` real-HTML-backed case (Via Carota) + `27` synthetic test cases — `28/28` passing, `0` cross-branch merges, `0` price mismatches.
- **Live SerpApi smoke check:** Verified live `place_id -> menu` on Via Carota NYC (`ChIJr7FOf5NZwokRu3CDYtzVmuQ`) across `google_maps` -> `google_maps_order_providers` -> `doordash_store` -> `yelp`/`yelp_place` (`full_menu=true`) -> `extract`; both DoorDash and Yelp passed `EntityMatcher` at `1.0` confidence (reconciling `61` items across `2` menus, `32` priced from DoorDash as `unknown_doordash` since the same store ID appeared under both pickup and delivery, while isolating a live `HTTP 503` on `extract`).

## Running it

```bash
# Backend tests + benchmark
cd backend
bundle install
RAILS_ENV=test bundle exec rake db:migrate
bundle exec rspec
bundle exec ruby bin/run_benchmark
```

```bash
# Local dev (two terminals)
cd backend && bundle exec rake db:migrate && bundle exec puma -C config/puma.rb
cd frontend && npm install && npm run dev
# Open http://localhost:5174
```

```bash
# Production Docker container
docker build -t serpapi-restaurant-menu .
docker run -p 3002:3002 \
  -e SECRET_KEY_BASE="$(openssl rand -hex 64)" \
  -e MENU_API_TOKEN="your-operator-token" \
  serpapi-restaurant-menu
```
