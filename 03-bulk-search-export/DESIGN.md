# RFC: Native SerpApi Bulk Search, Stored IDs & Streaming Export

**Targets:** `serpapi/public-roadmap` `#66` (Bulk Search API), `#65` (Bulk Export API), `#685` (Return Stored `search_id`s), `#851` (Dashboard Export for Past Searches), `#125` (Filter Searches with Parameters), and `#4227` (Async Google searches stuck in `Processing` > 24h).

---

## 1. Problem Statement

Paying and enterprise SerpApi customers routinely run 10,000–1,000,000+ searches across engines (`google`, `google_maps`, `google_shopping`). Today, those customers must write bespoke `async=true` polling scripts against `Search Archive API`. Five real failure modes appear repeatedly across the public roadmap and official SDKs:

1. **Silent double-billing on ambiguous timeouts (`serpapi-javascript` `#59`, `#60`, `#62`):** When a client read timeout (historically 60s vs. SerpApi’s 90s server timeout) or mid-stream TCP reset fires during `GET /search.json?async=true`, the client cannot know whether SerpApi accepted and billed the search. Auto-retrying silently burns a second credit.
2. **Lost `search_id`s on worker crashes (`#685`):** If an agency script crashes before saving returned `search_id`s, there is no public `GET /searches` endpoint to rediscover them retroactively.
3. **Hung batches from stuck async searches (`#4227`):** High-volume customers have reported async Google searches remaining in `Processing` for >24h with no terminal error, blocking naive batch pollers forever.
4. **No unified export or parameter filtering (`#65`, `#851`, `#125`):** Customers want filtered CSV/JSONL archives by engine, status, query, location, and date range—retaining their own `caller_row_id` even when individual rows fail.
5. **Heterogeneous engine flattening:** Real agencies mix `google` (`organic_results`), `google_maps` (`local_results`), and `google_shopping` (`shopping_results`) in the same project, which breaks single-engine CSV flatteners.

---

## 2. What This Independent Prototype Proves Today

Using only documented public SerpApi endpoints (`Account API`, `Search API` with `async=true`, `Search Archive API`) inside a **Ruby on Rails 8 + SQLite WAL + React** app:

* **Strict 8-state row machine:** `pending → dispatching → submitted → processing → succeeded | failed | stuck_sla | needs_review`.
* **Atomic pre-submit claim:** Rows transition `pending → dispatching` and increment `submission_attempts` *before* the HTTP call is sent.
* **Crash recovery with zero duplicate billing:**
  * Crash *after* `search_id` persisted → restarts resume strictly via free `Search Archive API` (`upstream_submit_count == 1`).
  * Crash or socket reset *before* `search_id` persisted → quarantined into `needs_review` (never auto-retried); operator can attach a verified `search_id` (0 extra credits), explicitly approve resubmission, or mark failed—all logged to `audit_events`.
* **Stuck-Processing SLA escalation (`#4227`):** Rows staying in `Queued`/`Processing` beyond `sla_processing_seconds` transition to `stuck_sla` with their `serpapi_search_id` and `https://serpapi.com/searches/<id>/inspect` link preserved.
* **Constant-memory streaming exports (`#65` + `#851`):** `Exports::Streamer` streams flattened multi-engine CSV and NDJSON/JSONL via keyset `find_in_batches`, guaranteeing 100% retention of `caller_row_id`s even for failed/unresolved rows.
* **Mixmax-style opaque keyset cursors (`#65`) + parameter filters (`#125`):** `GET /api/v1/batches/:id/rows` uses Base64 `after_id` cursors (`WHERE id > ? ORDER BY id ASC LIMIT n+1`) instead of `OFFSET`.
* **HMAC-SHA256 webhooks:** Signed with `X-SerpApi-Signature: sha256=...`, retried up to 3 attempts, dead-lettered on persistent failure, and replayable.

---

## 3. Production Architecture Inside SerpApi (What Requires Internal Systems)

To ship this natively inside SerpApi’s Rails + MongoDB + AWS stack, four internal primitives complete the design:

### 3.1 The Single Most Important Internal Primitive: `client_request_id` on `async=true`
Today, any external client MUST quarantine pre-ID disconnects into `needs_review` because `/search.json?async=true` is not idempotent. Adding an optional `client_request_id` (scoped to `(account_id, client_request_id)` with a 24h unique TTL index in MongoDB/Redis) eliminates that ambiguity completely:
* On retry with the same `client_request_id`, SerpApi’s ingress returns the **existing** `search_metadata.id` without enqueuing or billing a second search.
* This turns client-side `NEEDS_REVIEW` quarantines into true **exactly-once** submission.

### 3.2 MongoDB Production Collections & Indexes (Mapping from Prototype SQLite Tables)

```javascript
// 1. batches
{
  _id: ObjectId,
  public_id: "batch_...",         // unique index
  account_id: ObjectId,           // compound index: { account_id: 1, created_at: -1 }
  idempotency_key: String,        // partial unique index: { account_id: 1, idempotency_key: 1 }
  status: "running",
  pricing_tier: "bulk_scheduled", // supports lower-cost 1..24h scheduled SLA (#66)
  export_s3_key: String,
  export_expires_at: ISODate      // configurable 30–60 day TTL (#65)
}

// 2. batch_rows (sharded by account_id or batch_id for 1M+ batches)
{
  _id: ObjectId,
  batch_id: ObjectId,
  caller_row_id: String,          // unique index: { batch_id: 1, caller_row_id: 1 }
  search_id: ObjectId,            // FK to SerpApi's existing searches collection
  engine: "google",
  query: String,
  location: String,
  status: "succeeded",
  // Compound keyset index for #125 filtering + #65 cursor pagination:
  // { batch_id: 1, status: 1, engine: 1, _id: 1 }
}
```

### 3.3 Native Server-Side Bulk Scheduling (`#66`) & S3 Archive Generation (`#65`)
* **1M+ scheduled ingestion:** Stream uploaded NDJSON/CSV manifests directly to S3, ingest via chunked background workers pacing against per-engine proxy pool capacity (allowing SerpApi to offer lower bulk pricing for 1–24h turnaround as requested on `#66`).
* **Account-wide history export (`#685`, `#851`):** Re-enable `/searches.json` using the same opaque keyset cursor (`_id > after_id`) over the `searches` collection indexed by `{ account_id: 1, engine: 1, created_at: -1, _id: -1 }`, and stream matching archives directly to S3 multipart uploads with pre-signed download links (30–60 day TTL).
* **Stuck-job watchdog (`#4227`):** Internal Sidekiq/queue reaper transitioning `Processing` searches older than internal SLA (e.g., 10 min for standard async, 24h for bulk scheduled) to a deterministic terminal `Error` with automatic credit refund instead of leaving searches in `Processing` indefinitely.
