# RFC: Native SerpApi Restaurant Menu API (`#1771`)

**Target Roadmap Issue:** `serpapi/public-roadmap` `#1771` (`[Google Knowledge Graph API] Scrape menu items of a restaurant`, escalated to `status: prioritized` by Julien Khaleghy `@hartator` on May 18, 2026).  
**Adjacent Shipped SerpApi APIs:** `DoorDash Store API` (`#4566`), `Google Maps Order Providers API` (`#3305`), `Google Maps Reserve a Table` (`#1495`), `Yelp Place Full Menu`, and `Extract API`.

---

## 1. Answering `#1771`’s Open Design Question

On April 8, 2026, customer `@coopers` uploaded `google_single_menu_schema.json` and `google_multiple_menus_schema.json` and asked whether users should query by `google_place_id`. Maintainer `@hilmanski` responded:

> *"We're not really sure yet, as it needs further investigation by our engineer before deciding what's needed and what the final response looks like."*

This RFC and local prototype provide a concrete, testable architecture answering that question.

### Recommendation 1: Key the API by `place_id` (or `data_id` / `kgmid`), Returning One Unified Shape
* `@coopers`’s two attachments split top-level responses into `{ categories: [...] }` (single menu) vs. `{ menus: [{ name, categories }] }` (multiple menus).
* **Production recommendation:** Always return `menus: [...]` (with a single `Main Menu` entry when only one menu exists) PLUS a top-level `menu_status` enum (`single_menu`, `multiple_menus`, `highlights_only`, `no_data`), while optionally mirroring `categories` on `single_menu` (or exposing a strict `#1771` view) for backwards ergonomics. This prevents caller branching bugs when a restaurant adds a seasonal Lunch or Wine menu.
* **Why `place_id` should be primary:** Across multi-location chains, restaurant-name queries routinely match sibling branches with different menus and prices. Keying by `google_place_id` anchors reconciliation to a single physical location.

### Recommendation 2: Do NOT Ship a Flat `price` Field Without `price_context`, `variants_by_context`, and `provenance`
Google’s menu viewer and adjacent ordering providers frequently surface delivery-platform prices (DoorDash, Uber Eats) alongside first-party dine-in menus. Delivery prices routinely differ from dine-in prices because of platform commissions and channel pricing:
* Returning a single flat `price` without context causes false parser bug reports when two sources accurately report different channel prices (`dine_in` vs. `delivery_doordash`).
* Separating `prices_by_context` (`dine_in`, `delivery_doordash`, `pickup_doordash`, `unknown_doordash`), `variants_by_context` (e.g., `Glass / Quartino / Bottle` or `Small / Large`), and per-item/per-variant `provenance` (`source`, `source_url`, `observed_at`) keeps every published price truthful and auditable—and explicitly surfaces `unknown_doordash` whenever a provider channel cannot be proven.
* *Note on benchmark markup figures:* The local 28-case benchmark includes synthetic paired dine-in/delivery fixtures strictly to verify context separation and markup calculation logic—**not** as an empirical market study. Measuring real-world delivery markup distributions requires live SerpApi API validation across real venues.

### Recommendation 3: Four Mandatory Truthfulness Invariants
1. **Strict Physical-Location & Domain Identity Gate (`EntityMatcher`):** Require corroborating location evidence before merging same-brand stores; compare full street core names, directions, and suffixes (rejecting e.g. `100 North Lamar Blvd` vs. `100 South Lamar Blvd`, `100 Park Plaza` vs. `100 Park Ridge Blvd`, and `100 Oak Hill St` vs. `100 Oak Hill Ave` while matching equivalent abbreviations such as `Street`/`St`, `Avenue Extension`/`Ave Ext`, and `North`/`N`), reject conflicting phones without exact street match, reject GPS distances `> 250m`, and require domain verification. No third-party source may bypass `EntityMatcher`.
2. **Meal-Period, Channel & Variant Preservation:** Never collapse same-name dishes across `Lunch` vs. `Dinner`, preserve provider channels (`delivery_doordash`, `pickup_doordash`, explicit `unknown_doordash`) separately, preserve structured variants per `price_context` (`variants_by_context`), and preserve variants across cross-category dish consolidation.
3. **Deliberate Abstention on Same-Context Contradictions (Item & Variant Level):** When two verified sources disagree by `> $0.50` for the *same* `(menu, dish, price_context)`—including disagreement on a specific variant tier such as `Bottle: $84 vs $96`—emit `price: null`, `price_status: "abstained_conflict"`, `needs_review: true`, and return all `competing_claims`.
4. **Non-Destructive Partial Refresh (Item, Price-Context & Individual Variant Level):** If an upstream source fails, drops out of `source_coverage`, fails identity checks, or drops an entire menu/category—**even when the refresh returns the exact same total item count**—previously verified unseen items, missing delivery price contexts, AND individual missing variants within a still-present context transition to `freshness: "stale"` with provenance retained rather than being silently deleted, while refreshed variants stay `freshness: "fresh"` and verified price updates retain `previous_price` + new `provenance`.

---

## 2. Prototype Capabilities vs. Internal SerpApi Implementation

| Capability | Demonstrated Locally by This Prototype | Must Be Implemented Internally by SerpApi |
|---|---|---|
| **Layer A KG HTML Parsing** | Deterministic Ruby/Nokogiri DOM parser handling `single_menu`, `multiple_menus`, `highlights_only`, and `no_data` on saved HTML fixtures (`Parsers::GoogleKgMenuParser`) with `512 KB` payload cap. | Direct server-side scraping of Google’s expanded Knowledge Graph menu RPC (`vssid=menu-viewer-entrypoint`) over SerpApi’s residential proxy & `wreq-rb` TLS stack. |
| **Layer B Multi-Source Adapters (`place_id → menu`)** | Contract-tested against documented SerpApi JSON schemas via controlled local HTTP upstream (`google_maps` → `google_maps_order_providers(kgmid)` → `doordash_store(place_results.menu_sections[].menu_items, menus[].title)` → `yelp_place(full_menu=true, full_menu_results)` → domain-verified `extract`). | Live upstream resilience against Google/DoorDash/Yelp DOM/JSON drift and automated schema monitoring. |
| **Reconciliation & Truthfulness** | Structured street/direction/suffix `EntityMatcher`, per-channel pricing (`delivery_doordash`/`pickup_doordash`/`unknown_doordash`), item + variant conflict abstention, item + context + individual stale variant preservation on partial refreshes (`28/28` local fixture assertions + `25/25` RSpec). | Production tuning of thresholds (`250m` GPS radius, `$0.50` tolerance) across international addresses, non-USD currencies, and multi-language menus. |
| **Billing, Caching & Security** | Local SQLite mode-isolated snapshots (`fixture` vs. `live`), operator Bearer auth + rate guard on credit-consuming `mode=live` routes, query-string credential rejection (`400`), log parameter filtering, CORS restriction. | Unified **single-credit** billing across internal KG + fallback sources (instead of chaining 4–5 paid external calls) and managed MongoDB snapshot storage with configurable TTLs. |

---

## 3. What Still Requires Live SerpApi Validation
1. Actual live response variance on `google_maps_order_providers` (`provider_id`/`kgmid` availability across geographies), `doordash_store`, `yelp_place` (`full_menu=true`), and `extract` against real restaurants.
2. Live Google Knowledge Graph menu HTML DOM structure across desktop/mobile locales (the 4 KG HTML fixtures in this repo are synthetic structural fixtures modeled on `#1771`).
3. Real-world delivery-vs-dine-in price markup distributions across live restaurants.
