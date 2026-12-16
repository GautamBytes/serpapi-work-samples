# SerpApi Work Samples

[Watch the 2:11 demo](https://drive.google.com/file/d/1c9GkyLESaiaIfCZ8h5JZvTMm1_w-49Tr/view)

I put together four small projects around SerpApi's codebase and public roadmap before reaching out: two fixes for SerpApi's Ruby HTML parser challenges, plus two working Rails 8 + React prototypes based on open customer requests.

Everything runs locally with zero live API calls required (fixtures, controlled local HTTP stubs, and Docker configs included). All four test suites pass (**116 RSpec examples, 0 failures**), and both prototypes were also smoke-tested end-to-end against live `serpapi.com` using a free account.

---

## What's inside

### 1. [`01-google-weather-organic-conflict/`](./01-google-weather-organic-conflict) (21 specs)
Ruby / Nokogiri parser fix for Google Search pages where the Weather box and other rich SERP blocks bleed into `organic_results`.
- Extracts the weather `answer_box` cleanly.
- Filters out non-organic blocks (Weather, People Also Ask, Twitter/X, Top Stories) structurally instead of relying on English headings, handles nested wrappers without dropping valid cards or double-counting, and keeps `position` strictly sequential.

### 2. [`02-ai-overview-top-stories-parser/`](./02-ai-overview-top-stories-parser) (20 specs)
Ruby / Nokogiri parser for Google's AI Overview `text_blocks` and embedded `top_stories` carousel.
- Recovers full paragraphs cleanly (including continuation text without inline citation noise) and supports fallback containers when `.n6owBd` isn't present.
- Extracts article and video Top Stories cards, unwraps `/url` and `/goto` redirects, skips non-HTTP(S) links, and resolves deferred `_setImagesSrc` / `_setImageSrc` thumbnails while ignoring placeholder images.

### 3. [`03-bulk-search-export/`](./03-bulk-search-export) (44 specs)
A local Rails 8 + SQLite WAL + React prototype for native bulk search & export (roadmap `#66`, `#65`, `#685`, `#851`, `#125`, `#4227`).
- **No silent double-billing:** `Net::HTTP#max_retries = 0` on paid async submits; once `serpapi_search_id` is saved, crash recovery resumes only via the free Search Archive API. Ambiguous pre-ID failures (TCP EOF, timeouts, generic 5xx) go to `needs_review` instead of auto-retrying.
- **Concurrency & webhooks:** Atomic lease-fenced dispatch (`120s` lease), guarded archive polling so late `Processing` responses never overwrite finished rows, and HMAC-signed completion webhooks with IP-pinned HTTPS SSRF checks plus a pre-send lease recheck and total-send budget shorter than the claim lease.
- **Exports & hygiene:** Streaming CSV and JSONL preserving every `caller_row_id` (even failed/quarantined/stuck-SLA rows), spreadsheet formula escaping on CSV, allowlist-filtered Account API snapshots, and credential rejection + `csv_content` log filtering.
- Ships with a multi-stage `Dockerfile` (verified locally in `RAILS_ENV=production` with `/health`, SPA deep-link fallback, `no-cache` on HTML, and `immutable` on fingerprinted assets).

### 4. [`04-restaurant-menu-api/`](./04-restaurant-menu-api) (31 specs)
A dual-layer Rails 8 + Nokogiri + React prototype for roadmap `#1771` (structured restaurant menus from a `google_place_id`).
- **Layer A (KG HTML parser):** Parses Google Knowledge Graph menu HTML across `single_menu`, `multiple_menus` (Lunch/Dinner kept separate), `highlights_only`, and `no_data`, with a `512 KB` request cap.
- **Layer B (Multi-source reconciler):** Orchestrates `google_maps` -> `google_maps_order_providers` -> `doordash_store` -> `yelp_place` -> domain-verified `extract`, plus a first-party parser tested on Via Carota's real plain-text menu HTML (146 items/drinks).
- **Truthfulness over guessing:** Strict address/branch matching (`EntityMatcher`) so wrong-branch stores get rejected, separate price contexts (`dine_in`, `pickup_doordash`, `delivery_doordash`, `unknown_doordash`), per-target DoorDash error isolation (a 503 on delivery won't block pickup), and automatic stale-data preservation across consecutive outages while flagging conflicts (`abstained_conflict`) instead of guessing.
- Emits both the exact `#1771` schema and a fuller envelope with provenance/freshness, plus a 28-case local fixture benchmark (`28/28`, `0` wrong merges) and a verified production `Dockerfile`.

---

## Running tests locally

Requires Ruby 4.0+ and Node 22+ (for the two React UIs).

```bash
# 1 & 2. Ruby parser challenges
(cd 01-google-weather-organic-conflict && bundle install && bundle exec rspec)
(cd 02-ai-overview-top-stories-parser && bundle install && bundle exec rspec)

# 3. Bulk Search & Export
(cd 03-bulk-search-export/backend && bundle install && RAILS_ENV=test bundle exec rake db:migrate && bundle exec rspec)

# 4. Restaurant Menu API
(cd 04-restaurant-menu-api/backend && bundle install && RAILS_ENV=test bundle exec rake db:migrate && bundle exec rspec)
```

Each prototype folder also has its own short README with local dev and Docker commands.

## Visual replay of both parsers

With the first parser's bundle installed, build one local page from both archived inputs.

```sh
(cd 01-google-weather-organic-conflict && bundle exec ruby ../replay/build.rb ../parser-replay.html)
```

Open `parser-replay.html`. Each tab shows selected source fields alongside the parser output. The replay precomputes the results and omits binary thumbnails. The original HTML never runs in the browser. Use each parser’s `bin/parse` for the full record.

In Bulk Search, **Run recovery demo** runs a simulated interruption. **Show recovered row** filters by the original row ID. In Restaurant Menu, **Simulate outage** preserves previously seen data and **Price conflict** demonstrates competing sources. Both demos default to local data.
