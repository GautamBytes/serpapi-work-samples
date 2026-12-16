export interface PlaceListItem {
  id: string;
  google_place_id: string;
  name: string;
  address: string;
  category: string;
  fixture_origin: string;
  supports_partial_refresh_demo: boolean;
}

export interface PriceContextClaim {
  price: number | null;
  price_text: string | null;
  status: "verified" | "abstained_conflict";
  freshness?: "fresh" | "stale";
  stale_reason?: string;
  source?: string;
  source_url?: string;
  competing_claims?: Array<{ price: number; price_text?: string; source: string; source_url?: string }>;
}

export interface CanonicalItem {
  name: string;
  price?: number | null;
  price_text?: string | null;
  previous_price?: number;
  description?: string;
  variants?: Array<{ label: string; price: number; price_text?: string; freshness?: "fresh" | "stale" }>;
  price_status: "verified" | "abstained_conflict" | "unpriced";
  needs_review: boolean;
  prices_by_context: Record<string, PriceContextClaim>;
  delivery_markup_pct?: number | null;
  freshness: "fresh" | "stale";
  stale_reason?: string;
  provenance: Array<{ source: string; source_url?: string; price_context: string; observed_at: string }>;
}

export interface CanonicalMenuResponse {
  schema_1771_compatible: Record<string, unknown>;
  canonical_menu: {
    google_place_id: string;
    place: { name: string; address?: string; phone?: string; website?: string };
    menu_status: string;
    menus: Array<{
      name: string;
      categories: Array<{ name: string; items: CanonicalItem[] }>;
    }>;
    highlights: Array<{ name: string; meta?: string }>;
    conflicts: Array<{
      menu: string;
      category: string;
      item_name: string;
      price_context: string;
      spread_usd: number;
      competing_claims: Array<{ price: number; source: string; source_url?: string }>;
    }>;
    rejected_sources: Array<{
      source: string;
      candidate_name?: string;
      candidate_address?: string;
      distance_meters?: number;
      reasons: string[];
    }>;
    failed_sources: Array<{ source: string; error: string }>;
    source_coverage: Array<{
      source: string;
      source_url?: string;
      price_context: string;
      freshness?: "fresh" | "stale";
      identity_confidence: number;
      identity_reasons: string[];
    }>;
    delivery_markup_summary: {
      paired_items: number;
      avg_markup_pct: number | null;
      max_markup_pct: number | null;
    };
    refresh_metadata: {
      refreshed_at: string;
      partial_refresh: boolean;
      stale_items_preserved: number;
      price_changes: Array<{ item_name: string; previous_price: number; new_price: number }>;
    };
  };
}

export interface BenchmarkReport {
  summary: {
    restaurants_evaluated: number;
    real_html_backed_cases: number;
    synthetic_fixture_cases: number;
    cases_passed: number;
    pass_rate_pct: number;
    wrong_merges: number;
    wrong_prices: number;
    expected_cross_branch_rejections: number;
    actual_cross_branch_rejections: number;
    cross_branch_rejection_rate_pct: number;
    expected_abstentions: number;
    actual_abstentions: number;
    abstention_rate_pct: number;
    partial_refresh_cases: number;
    partial_refresh_preserved_ok: number;
    partial_refresh_pass_rate_pct: number;
    verified_price_changes_tracked: number;
    synthetic_markup_pairs_measured: number;
    synthetic_fixture_markup_avg_pct: number | null;
    synthetic_fixture_markup_min_pct: number | null;
    synthetic_fixture_markup_max_pct: number | null;
    data_provenance_note: string;
  };
  cases: Array<{
    id: string;
    google_place_id: string;
    restaurant: string;
    category: string;
    fixture_origin: string;
    passed: boolean;
    menu_status: string;
    item_count: number;
    rejected_sources: number;
    conflicts_abstained: number;
    synthetic_delivery_markup_pct: number | null;
    stale_preserved: number;
  }>;
}

async function fetchJson<T>(
  url: string,
  init: RequestInit = {},
  apiKey?: string,
  operatorToken?: string,
): Promise<T> {
  const headers: Record<string, string> = {
    "Content-Type": "application/json",
    ...(init.headers as Record<string, string> | undefined),
  };
  if (apiKey?.trim()) headers["X-SerpApi-Key"] = apiKey.trim();
  if (operatorToken?.trim()) headers["Authorization"] = `Bearer ${operatorToken.trim()}`;
  const res = await fetch(url, { ...init, headers });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.message || `HTTP ${res.status}`);
  return data as T;
}

export function listPlaces() {
  return fetchJson<{ places: PlaceListItem[] }>("/api/v1/places");
}

export function fetchMenu(
  placeId: string,
  mode: "fixture" | "live" = "fixture",
  apiKey?: string,
  operatorToken?: string,
) {
  return fetchJson<CanonicalMenuResponse>(
    `/api/v1/menus/${encodeURIComponent(placeId)}?mode=${mode}`,
    {},
    apiKey,
    operatorToken,
  );
}

export function triggerPartialRefresh(placeId: string) {
  return fetchJson<CanonicalMenuResponse>(`/api/v1/menus/${encodeURIComponent(placeId)}/refresh`, {
    method: "POST",
  });
}

export function fetchBenchmark() {
  return fetchJson<BenchmarkReport>("/api/v1/benchmark");
}

export function parseKgHtml(html: string) {
  return fetchJson<{ parsed: Record<string, unknown> }>("/api/v1/menus/parse_kg_html", {
    method: "POST",
    body: JSON.stringify({ html }),
  });
}
