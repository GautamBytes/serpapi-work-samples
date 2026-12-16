import React, { useCallback, useEffect, useMemo, useState, useRef } from "react";
import {
  AlertTriangle,
  BarChart3,
  Check,
  CheckCircle2,
  Code2,
  Copy,
  RefreshCw,
  Search,
  ShieldAlert,
  ShieldCheck,
  Utensils,
} from "lucide-react";
import {
  BenchmarkReport,
  CanonicalMenuResponse,
  PlaceListItem,
  fetchBenchmark,
  fetchMenu,
  listPlaces,
  parseKgHtml,
  triggerPartialRefresh,
} from "./api";

const SAMPLE_KG_HTML = `<div data-attrid="kc:/local:menu" data-place-id="ChIJmultiMenuExample001">
  <div class="menu-viewer-root" data-menu-viewer="structured">
    <div role="tabpanel" data-menu-name="Lunch">
      <div class="menu-section">
        <h3 class="menu-category-title">Mains</h3>
        <div class="menu-item-card" data-menu-item>
          <div class="menu-item-name">Dry-Aged Burger</div>
          <div class="menu-item-price">$19.50</div>
          <div class="menu-item-description">Single patty, aged cheddar, fries (Lunch portion)</div>
        </div>
      </div>
    </div>
    <div role="tabpanel" data-menu-name="Dinner">
      <div class="menu-section">
        <h3 class="menu-category-title">Mains</h3>
        <div class="menu-item-card" data-menu-item>
          <div class="menu-item-name">Dry-Aged Burger</div>
          <div class="menu-item-price">$26.00</div>
          <div class="menu-item-description">Double patty, bone marrow butter, aged cheddar</div>
        </div>
      </div>
    </div>
  </div>
</div>`;

const defaultPlace = "ChIJ56aP6JVZwokR5z7-kL9w9vE";
const examples = [
  ["Dine-in vs delivery", defaultPlace],
  ["Price conflict", "ChIJconf001"],
  ["Lunch vs dinner", "ChIJmultiMenuExample001"],
];
const readable = (value: string) =>
  (
    ({
      dine_in: "dine-in",
      first_party_extract: "Restaurant",
      yelp_full_menu: "Yelp",
      delivery_doordash: "DoorDash delivery",
      pickup_doordash: "DoorDash pickup",
      flagship_real_html: "Saved menu",
      multi_menu_kg_html: "Lunch & dinner",
      highlights_fallback: "Highlights",
      no_menu_data: "Missing menu",
      cross_branch_disambiguation: "Branch check",
      same_context_conflict_abstention: "Price conflict",
      delivery_markup_separation: "Delivery pricing",
      variants_and_multi_menu: "Variants",
      partial_refresh_replay: "Partial refresh",
    }) as Record<string, string>
  )[value] ?? value.replaceAll("_", " ");
const price = (amount: number) => "$" + amount.toFixed(2);

function MenuDecision({ menu }: { menu: CanonicalMenuResponse["canonical_menu"] }) {
  const refresh = menu.refresh_metadata;
  const conflict = menu.conflicts[0];
  const items = menu.menus.flatMap((m) => m.categories.flatMap((c) => c.items));
  const pairs = items.filter(
    (i) => i.prices_by_context.dine_in?.price != null && i.prices_by_context.delivery_doordash?.price != null,
  );
  const dish = pairs.find((i) => i.name.toLowerCase() === "tonnarelli") ?? pairs[0];
  const changed = refresh.price_changes[0];
  const rejected = menu.rejected_sources[0];
  if (refresh.partial_refresh)
    return (
      <div className="decision outage">
        <div>
          <small>Partial refresh</small>
          <h3>{refresh.stale_items_preserved} dishes kept</h3>
          <p>Missing dishes keep their last known prices and a stale label.</p>
        </div>
        {changed && (
          <div>
            <small>{changed.item_name}</small>
            <strong>
              <s>{price(changed.previous_price)}</s> → {price(changed.new_price)}
            </strong>
          </div>
        )}
        <div>
          <small>Source failures</small>
          <strong>{menu.failed_sources.length}</strong>
        </div>
      </div>
    );
  if (conflict)
    return (
      <div className="decision conflict">
        <div>
          <small>Price withheld</small>
          <h3>{conflict.item_name}</h3>
          <p>
            Prices disagree for {readable(conflict.price_context)}. The API leaves the disputed price out.
          </p>
        </div>
        {conflict.competing_claims.slice(0, 2).map((c, i) => (
          <div key={i}>
            <small>{readable(c.source)}</small>
            <strong>{price(c.price)}</strong>
          </div>
        ))}
      </div>
    );
  if (!dish) return null;
  return (
    <div className="decision">
      <div>
        <small>Same dish · different channels</small>
        <h3>{dish.name}</h3>
        <p>
          {rejected
            ? "Excluded a different branch at " + (rejected.candidate_address ?? "another address")
            : "Prices are stored separately for each order channel."}
        </p>
      </div>
      <div>
        <small>Dine-in</small>
        <strong>{price(dish.prices_by_context.dine_in.price!)}</strong>
      </div>
      <div>
        <small>DoorDash delivery</small>
        <strong>{price(dish.prices_by_context.delivery_doordash.price!)}</strong>
      </div>
    </div>
  );
}

export default function App() {
  const [navTab, setNavTab] = useState<"playground" | "benchmark" | "kg_parser">("playground");
  const [places, setPlaces] = useState<PlaceListItem[]>([]);
  const [placeSearch, setPlaceSearch] = useState("");
  const [dishSearch, setDishSearch] = useState("");
  const [selectedPlaceId, setSelectedPlaceId] = useState(defaultPlace);
  const request = useRef(0);
  const [benchmarkError, setBenchmarkError] = useState(false);
  const [livePlaceId, setLivePlaceId] = useState("");
  const [operatorToken, setOperatorToken] = useState("");
  const [apiKey, setApiKey] = useState("");

  const [menuData, setMenuData] = useState<CanonicalMenuResponse | null>(null);
  const [viewMode, setViewMode] = useState<"rich" | "schema_1771">("rich");
  const [activeMenuIdx, setActiveMenuIdx] = useState(0);
  const [benchmark, setBenchmark] = useState<BenchmarkReport | null>(null);

  const [kgInput, setKgInput] = useState(SAMPLE_KG_HTML);
  const [kgOutput, setKgOutput] = useState<Record<string, unknown> | null>(null);

  const [busy, setBusy] = useState(false);
  const [copiedKey, setCopiedKey] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);

  const copyText = useCallback(async (key: string, value: string) => {
    try {
      await navigator.clipboard.writeText(value);
    } catch {
      setError("Clipboard unavailable. Select the text to copy it manually.");
      return;
    }
    setCopiedKey(key);
    window.setTimeout(() => setCopiedKey((curr) => (curr === key ? null : curr)), 1400);
  }, []);

  const loadSelectedMenu = useCallback(
    async (
      placeId: string,
      mode: "fixture" | "live" | "refresh" = "fixture",
      key?: string,
      token?: string,
    ) => {
      const current = ++request.current;
      setBusy(true);
      setError(null);
      try {
        const res = await (mode === "refresh"
          ? triggerPartialRefresh(placeId)
          : fetchMenu(placeId, mode, key, token));
        if (current !== request.current) return;
        setMenuData(res);
        setSelectedPlaceId(mode === "live" ? "" : placeId);
        setActiveMenuIdx(0);
        setViewMode("rich");
        setDishSearch("");
      } catch (e) {
        if (current === request.current) setError((e as Error).message);
      } finally {
        if (current === request.current) setBusy(false);
      }
    },
    [],
  );

  useEffect(() => {
    listPlaces()
      .then((r) => setPlaces(r.places))
      .catch((e) => setError((e as Error).message));
    fetchBenchmark()
      .then(setBenchmark)
      .catch(() => setBenchmarkError(true));
    loadSelectedMenu(defaultPlace);
  }, [loadSelectedMenu]);

  async function handleParseKg() {
    setBusy(true);
    setError(null);
    try {
      const res = await parseKgHtml(kgInput);
      setKgOutput(res.parsed);
    } catch (e) {
      setError((e as Error).message);
    } finally {
      setBusy(false);
    }
  }

  const filteredPlaces = useMemo(() => {
    const q = placeSearch.trim().toLowerCase();
    if (!q) return places;
    return places.filter(
      (p) =>
        p.name.toLowerCase().includes(q) ||
        p.category.toLowerCase().includes(q) ||
        p.google_place_id.toLowerCase().includes(q),
    );
  }, [places, placeSearch]);

  const canonical = menuData?.canonical_menu;
  const activeMenu = canonical?.menus[activeMenuIdx];

  const filteredCategories = useMemo(() => {
    if (!activeMenu) return [];
    const q = dishSearch.trim().toLowerCase();
    if (!q) return activeMenu.categories;
    return activeMenu.categories
      .map((cat) => ({
        ...cat,
        items: cat.items.filter(
          (it) =>
            it.name.toLowerCase().includes(q) ||
            (it.description && it.description.toLowerCase().includes(q)) ||
            cat.name.toLowerCase().includes(q),
        ),
      }))
      .filter((cat) => cat.items.length > 0);
  }, [activeMenu, dishSearch]);

  return (
    <>
      <div className="topbar-wrap">
        <header className="topbar">
          <div className="brand">
            <div className="logo">
              <Utensils size={15} />
            </div>
            <div className="breadcrumb">
              <span className="crumb-muted">SerpApi</span>
              <span className="slash">/</span>
              <span className="crumb-current">Restaurant Menu API</span>
              <span className="env-chip">#1771</span>
            </div>
          </div>
          <nav className="nav-pills" aria-label="Primary sections">
            <button
              type="button"
              className={navTab === "playground" ? "active" : ""}
              onClick={() => setNavTab("playground")}
            >
              <Utensils size={13} /> Menu explorer
            </button>
            <button
              type="button"
              className={navTab === "benchmark" ? "active" : ""}
              onClick={() => setNavTab("benchmark")}
            >
              <BarChart3 size={13} /> Benchmark
            </button>
            <button
              type="button"
              className={navTab === "kg_parser" ? "active" : ""}
              onClick={() => setNavTab("kg_parser")}
            >
              <Code2 size={13} /> HTML parser
            </button>
          </nav>
        </header>
      </div>

      <div className="shell">
        <div className="page-intro">
          <h1>Restaurant Menu API</h1>
          <p className="subtitle">
            Compare prices by branch and ordering channel. Inspect the evidence behind each result.
          </p>
        </div>

        {error && (
          <div className="error-banner">
            <span>{error}</span>
            <button type="button" onClick={() => setError(null)} aria-label="Dismiss error">
              ×
            </button>
          </div>
        )}

        <div key={navTab} className="fade-panel">
          {navTab === "playground" && (
            <main className="layout">
              <aside className="card sidebar">
                <h2>Sample cases</h2>
                <div className="choices">
                  {examples.map(([name, id]) => (
                    <button
                      key={id}
                      disabled={busy}
                      aria-pressed={selectedPlaceId === id}
                      onClick={() => loadSelectedMenu(id)}
                    >
                      {name}
                    </button>
                  ))}
                </div>
                <details className="live">
                  <summary>Live lookup</summary>
                  <div className="live-box">
                    <input
                      placeholder="Google place_id (e.g. ChIJr7FOf5...)"
                      value={livePlaceId}
                      onChange={(e) => setLivePlaceId(e.target.value)}
                    />
                    <input
                      type="password"
                      placeholder="MENU_API_TOKEN (when configured)"
                      aria-label="Menu Operator Token"
                      value={operatorToken}
                      onChange={(e) => setOperatorToken(e.target.value)}
                    />
                    <input
                      type="password"
                      placeholder="X-SerpApi-Key"
                      aria-label="SerpApi Key"
                      value={apiKey}
                      onChange={(e) => setApiKey(e.target.value)}
                    />
                    <button
                      type="button"
                      className="btn-primary"
                      disabled={busy || !livePlaceId.trim() || (!apiKey.trim() && !operatorToken.trim())}
                      onClick={() => loadSelectedMenu(livePlaceId.trim(), "live", apiKey, operatorToken)}
                    >
                      {busy ? <RefreshCw size={13} className="spin" /> : null}
                      Query Live SerpApi
                    </button>
                  </div>
                </details>
                <h3>Restaurants ({filteredPlaces.length})</h3>
                <div className="search-wrap">
                  <Search size={13} />
                  <input
                    placeholder="Filter restaurants or categories..."
                    value={placeSearch}
                    onChange={(e) => setPlaceSearch(e.target.value)}
                  />
                </div>
                <div className="place-list">
                  {filteredPlaces.map((p) => (
                    <button
                      key={p.google_place_id}
                      type="button"
                      className={`place-btn ${selectedPlaceId === p.google_place_id ? "selected" : ""}`}
                      disabled={busy}
                      onClick={() => loadSelectedMenu(p.google_place_id)}
                    >
                      <div className="place-name">{p.name}</div>
                      <div className="place-meta">
                        <span className="tag">{readable(p.category)}</span>
                        <span className="tag">
                          {p.fixture_origin === "real_downloaded_html_with_synthetic_overlays"
                            ? "real HTML + overlays"
                            : "synthetic"}
                        </span>
                      </div>
                    </button>
                  ))}
                </div>
              </aside>

              <section className="card main-panel">
                {!canonical ? (
                  <div className="empty-box">Loading menu...</div>
                ) : (
                  <div key={canonical.google_place_id} className="fade-panel">
                    <div className="panel-head">
                      <div>
                        <h2 style={{ marginBottom: 4 }}>{canonical.place.name}</h2>
                        <div className="place-subline muted small">
                          <code>{canonical.google_place_id}</code>
                          <button
                            type="button"
                            className="btn-ghost"
                            onClick={() => copyText("place_id", canonical.google_place_id)}
                          >
                            {copiedKey === "place_id" ? <Check size={11} /> : <Copy size={11} />}
                            {copiedKey === "place_id" ? "Copied" : "Copy"}
                          </button>
                          {canonical.place.address && <span>· {canonical.place.address}</span>}
                        </div>
                      </div>
                      <div className="head-actions">
                        <div className="seg" role="group" aria-label="View mode">
                          <button
                            type="button"
                            className={viewMode === "rich" ? "active" : ""}
                            onClick={() => setViewMode("rich")}
                          >
                            Menu
                          </button>
                          <button
                            type="button"
                            className={viewMode === "schema_1771" ? "active" : ""}
                            onClick={() => setViewMode("schema_1771")}
                          >
                            #1771 JSON
                          </button>
                        </div>
                        {selectedPlaceId && (
                          <button
                            type="button"
                            className="btn-warn"
                            disabled={busy}
                            onClick={() =>
                              loadSelectedMenu(
                                selectedPlaceId,
                                canonical.refresh_metadata.partial_refresh ? "fixture" : "refresh",
                              )
                            }
                          >
                            <RefreshCw size={14} className={busy ? "spin" : ""} />{" "}
                            {canonical.refresh_metadata.partial_refresh
                              ? "Restore sources"
                              : "Simulate outage"}
                          </button>
                        )}
                      </div>
                    </div>
                    <div className="fixture-note">
                      {selectedPlaceId
                        ? selectedPlaceId === defaultPlace
                          ? "Local sample · Saved menu HTML with simulated third-party prices"
                          : "Local sample · Synthetic restaurant data"
                        : "Live lookup"}
                    </div>
                    {viewMode === "rich" && <MenuDecision menu={canonical} />}
                    <details className="audit">
                      <summary>
                        Sources {canonical.source_coverage.length} · Rejected branches {canonical.rejected_sources.length} · Price conflicts {canonical.conflicts.length}
                      </summary>
                      <div className="kpi-row">
                        <div className="kpi">
                          <div className="kpi-v status-val" title={canonical.menu_status}>
                            {canonical.menu_status}
                          </div>
                          <div className="kpi-l">Menu Status</div>
                        </div>
                        <div className="kpi ok">
                          <div className="kpi-v">{canonical.source_coverage.length}</div>
                          <div className="kpi-l">Source records</div>
                        </div>
                        <div className="kpi warn">
                          <div className="kpi-v">{canonical.rejected_sources.length}</div>
                          <div className="kpi-l">Rejected branches</div>
                        </div>
                        <div className="kpi err">
                          <div className="kpi-v">{canonical.conflicts.length}</div>
                          <div className="kpi-l">Prices withheld</div>
                        </div>
                        <div className="kpi accent">
                          <div className="kpi-v">
                            {canonical.delivery_markup_summary.avg_markup_pct != null
                              ? `+${canonical.delivery_markup_summary.avg_markup_pct}%`
                              : "—"}
                          </div>
                          <div className="kpi-l">Avg DoorDash Markup</div>
                        </div>
                        <div className="kpi stale">
                          <div className="kpi-v">{canonical.refresh_metadata.stale_items_preserved}</div>
                          <div className="kpi-l">Stale dishes</div>
                        </div>
                      </div>

                      {canonical.refresh_metadata.partial_refresh && (
                        <div className="notice stale-notice">
                          <AlertTriangle size={15} />
                          <span>
                            <strong>Partial refresh detected</strong> (
                            {canonical.failed_sources.map((f) => `${f.source}: ${f.error}`).join(", ")}).
                            Preserved <strong>{canonical.refresh_metadata.stale_items_preserved}</strong>{" "}
                            unseen dishes as <code>freshness: "stale"</code> (0 deleted) and tracked{" "}
                            <strong>{canonical.refresh_metadata.price_changes.length}</strong> verified price
                            change(s).
                          </span>
                        </div>
                      )}

                      {canonical.rejected_sources.length > 0 && (
                        <div className="notice reject-notice">
                          <ShieldCheck size={15} />
                          <span>
                            <strong>
                              Identity Gate rejected {canonical.rejected_sources.length} wrong-branch
                              source(s):
                            </strong>{" "}
                            {canonical.rejected_sources
                              .map((r) => `${r.source} (${r.candidate_address}) — ${r.reasons.join(", ")}`)
                              .join(" | ")}
                          </span>
                        </div>
                      )}

                      {canonical.conflicts.length > 0 && (
                        <div className="notice conflict-notice">
                          <ShieldAlert size={15} />
                          <span>
                            <strong>
                              Deliberately abstained on {canonical.conflicts.length} same-context price
                              conflict(s):
                            </strong>{" "}
                            {canonical.conflicts
                              .map(
                                (c) =>
                                  `${c.item_name} (${c.price_context}: ${c.competing_claims
                                    .map((x) => `$${x.price} ${x.source}`)
                                    .join(" vs ")})`,
                              )
                              .join(" | ")}
                          </span>
                        </div>
                      )}

                      <div className="source-strip">
                        {canonical.source_coverage.map((s, idx) => (
                          <span key={idx} className="source-pill">
                            <CheckCircle2 size={12} /> {readable(s.source)} · {readable(s.price_context)} ·{" "}
                            {s.freshness ?? "fresh"} ({s.identity_confidence})
                          </span>
                        ))}
                      </div>
                    </details>
                    <div key={viewMode} className="fade-panel">
                      {viewMode === "schema_1771" ? (
                        <div className="json-wrap">
                          <button
                            type="button"
                            className="btn-ghost json-copy"
                            onClick={() =>
                              copyText(
                                "schema_1771",
                                JSON.stringify(menuData.schema_1771_compatible, null, 2),
                              )
                            }
                          >
                            {copiedKey === "schema_1771" ? <Check size={12} /> : <Copy size={12} />}
                            {copiedKey === "schema_1771" ? "Copied JSON" : "Copy JSON"}
                          </button>
                          <pre className="json-view">
                            {JSON.stringify(menuData.schema_1771_compatible, null, 2)}
                          </pre>
                        </div>
                      ) : canonical.menus.length === 0 ? (
                        <div className="empty-box">
                          No structured menu items published (
                          <code>menu_status: {canonical.menu_status}</code>).
                          {canonical.highlights.length > 0 && (
                            <div style={{ marginTop: 8 }}>
                              Highlights discovered: {canonical.highlights.map((h) => h.name).join(", ")}
                            </div>
                          )}
                        </div>
                      ) : (
                        <>
                          <div className="menu-bar">
                            <div className="menu-tabs" role="tablist">
                              {canonical.menus.map((m, idx) => (
                                <button
                                  key={m.name}
                                  type="button"
                                  role="tab"
                                  aria-selected={activeMenuIdx === idx}
                                  className={activeMenuIdx === idx ? "active" : ""}
                                  onClick={() => setActiveMenuIdx(idx)}
                                >
                                  {m.name} ({m.categories.reduce((acc, c) => acc + c.items.length, 0)})
                                </button>
                              ))}
                            </div>
                            <div className="search-wrap dish-filter">
                              <Search size={13} />
                              <input
                                placeholder="Filter dishes..."
                                value={dishSearch}
                                onChange={(e) => setDishSearch(e.target.value)}
                              />
                            </div>
                          </div>

                          <div
                            key={`${activeMenuIdx}-${dishSearch ? "filtered" : "all"}`}
                            className="fade-panel"
                          >
                            {filteredCategories.length === 0 ? (
                              <div className="empty-box">No dishes match "{dishSearch}".</div>
                            ) : (
                              filteredCategories.map((cat) => (
                                <div key={cat.name} className="cat-block">
                                  <h4>
                                    {cat.name} <span className="muted small">({cat.items.length})</span>
                                  </h4>
                                  <div className="items-grid">
                                    {cat.items.map((item) => (
                                      <div
                                        key={item.name}
                                        className={`item-card ${item.freshness} ${item.needs_review ? "conflict" : ""}`}
                                      >
                                        <div className="item-top">
                                          <strong>{item.name}</strong>
                                          <div className="badges">
                                            {item.freshness === "stale" && (
                                              <span className="badge stale">STALE</span>
                                            )}
                                            {item.previous_price != null && (
                                              <span className="badge changed">
                                                was ${item.previous_price}
                                              </span>
                                            )}
                                            {item.needs_review && (
                                              <span className="badge conflict">Price withheld</span>
                                            )}
                                            {item.delivery_markup_pct != null && (
                                              <span className="badge markup">
                                                DoorDash +{item.delivery_markup_pct}%
                                              </span>
                                            )}
                                          </div>
                                        </div>
                                        {item.description && <p className="desc">{item.description}</p>}
                                        <div className="prices-row">
                                          {Object.entries(item.prices_by_context).map(([ctx, claim]) => (
                                            <span
                                              key={readable(ctx)}
                                              className={`price-chip ${claim.status} ${
                                                claim.freshness === "stale" ? "stale" : ""
                                              }`}
                                            >
                                              <strong>
                                                {readable(ctx)}
                                                {claim.freshness === "stale" ? " (stale)" : ""}:
                                              </strong>{" "}
                                              {claim.status === "abstained_conflict"
                                                ? `CONFLICT (${claim.competing_claims
                                                    ?.map((c) => `$${c.price} ${c.source}`)
                                                    .join(" vs ")})`
                                                : claim.price_text ||
                                                  (claim.price != null ? `$${claim.price}` : "Unpriced")}
                                            </span>
                                          ))}
                                          {Object.keys(item.prices_by_context).length === 0 && (
                                            <span className="price-chip unpriced">Unpriced</span>
                                          )}
                                        </div>
                                        {item.variants && item.variants.length > 0 && (
                                          <div className="variants-row">
                                            {item.variants.map((v) => (
                                              <span
                                                key={v.label}
                                                className={`variant-chip ${v.freshness === "stale" ? "stale" : ""}`}
                                              >
                                                {v.label}
                                                {v.freshness === "stale" ? " (stale)" : ""}:{" "}
                                                {v.price_text || `$${v.price}`}
                                              </span>
                                            ))}
                                          </div>
                                        )}
                                        <div className="prov-line">
                                          Sources: {item.provenance.map((p) => p.source).join(", ")}
                                        </div>
                                      </div>
                                    ))}
                                  </div>
                                </div>
                              ))
                            )}
                          </div>
                        </>
                      )}
                    </div>
                  </div>
                )}
              </section>
            </main>
          )}

          {navTab === "benchmark" && !benchmark && (
            <div className="card">
              {benchmarkError
                ? "Could not load the local benchmark. Reload to retry."
                : "Checking sample restaurants…"}
            </div>
          )}
          {navTab === "benchmark" && benchmark && (
            <section className="card">
              <h2>Local fixture benchmark</h2>
              <p className="muted small" style={{ marginBottom: "1rem" }}>
                {benchmark.summary.data_provenance_note}
              </p>
              <div className="kpi-row">
                <div className="kpi ok">
                  <div className="kpi-v">
                    {benchmark.summary.cases_passed}/{benchmark.summary.restaurants_evaluated}
                  </div>
                  <div className="kpi-l">Pass Rate ({benchmark.summary.pass_rate_pct}%)</div>
                </div>
                <div className="kpi ok">
                  <div className="kpi-v">{benchmark.summary.wrong_merges}</div>
                  <div className="kpi-l">Wrong Merges</div>
                </div>
                <div className="kpi ok">
                  <div className="kpi-v">{benchmark.summary.wrong_prices}</div>
                  <div className="kpi-l">Price Mismatches</div>
                </div>
                <div className="kpi warn">
                  <div className="kpi-v">
                    {benchmark.summary.actual_cross_branch_rejections}/
                    {benchmark.summary.expected_cross_branch_rejections}
                  </div>
                  <div className="kpi-l">
                    Cross-Branch Rejected ({benchmark.summary.cross_branch_rejection_rate_pct}%)
                  </div>
                </div>
                <div className="kpi err">
                  <div className="kpi-v">
                    {benchmark.summary.actual_abstentions}/{benchmark.summary.expected_abstentions}
                  </div>
                  <div className="kpi-l">Prices withheld ({benchmark.summary.abstention_rate_pct}%)</div>
                </div>
                <div className="kpi accent">
                  <div className="kpi-v">
                    {benchmark.summary.real_html_backed_cases} real /{" "}
                    {benchmark.summary.synthetic_fixture_cases} synth
                  </div>
                  <div className="kpi-l">Fixture Provenance</div>
                </div>
              </div>

              <div className="table-wrap">
                <table>
                  <thead>
                    <tr>
                      <th>Restaurant</th>
                      <th>Category</th>
                      <th>Fixture Origin</th>
                      <th>Status</th>
                      <th>Items</th>
                      <th>Rejected Branches</th>
                      <th>Abstentions</th>
                      <th>Synthetic Markup Delta</th>
                      <th>Stale dishes</th>
                      <th>Result</th>
                    </tr>
                  </thead>
                  <tbody>
                    {benchmark.cases.map((c) => (
                      <tr
                        key={c.id}
                        className="clickable"
                        onClick={() => {
                          loadSelectedMenu(c.google_place_id);
                          window.scrollTo(0, 0);
                          setNavTab("playground");
                        }}
                      >
                        <td>
                          <strong>{c.restaurant}</strong>
                        </td>
                        <td>
                          <code>{c.category}</code>
                        </td>
                        <td>
                          <code title={c.fixture_origin}>
                            {c.fixture_origin === "real_downloaded_html_with_synthetic_overlays"
                              ? "real HTML + synth"
                              : "synthetic"}
                          </code>
                        </td>
                        <td>
                          <code>{c.menu_status}</code>
                        </td>
                        <td className="tabular">{c.item_count}</td>
                        <td className="tabular">{c.rejected_sources}</td>
                        <td className="tabular">{c.conflicts_abstained}</td>
                        <td className="tabular">
                          {c.synthetic_delivery_markup_pct != null
                            ? `+${c.synthetic_delivery_markup_pct}%`
                            : "—"}
                        </td>
                        <td className="tabular">{c.stale_preserved}</td>
                        <td>
                          <span className={c.passed ? "badge ok" : "badge conflict"}>
                            {c.passed ? "PASS" : "FAIL"}
                          </span>
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </section>
          )}

          {navTab === "kg_parser" && (
            <section className="card kg-grid">
              <div>
                <h2>Google Knowledge Graph HTML</h2>
                <p className="muted small">
                  Parses raw Google Knowledge Graph menu HTML across all 4 states from #1771 (
                  <code>single_menu</code>, <code>multiple_menus</code>, <code>highlights_only</code>,{" "}
                  <code>no_data</code>).
                </p>
                <textarea
                  rows={18}
                  value={kgInput}
                  aria-label="Restaurant HTML"
                  disabled={busy}
                  onChange={(e) => {
                    setKgInput(e.target.value);
                    setKgOutput(null);
                  }}
                  spellCheck={false}
                />
                <button type="button" className="btn-primary" disabled={busy} onClick={handleParseKg}>
                  {busy ? <RefreshCw size={13} className="spin" /> : <Code2 size={13} />}
                  Parse HTML
                </button>
              </div>
              <div>
                <h2>Parsed JSON Output</h2>
                <div className="json-wrap">
                  {kgOutput && (
                    <button
                      type="button"
                      className="btn-ghost json-copy"
                      onClick={() => copyText("kg_json", JSON.stringify(kgOutput, null, 2))}
                    >
                      {copiedKey === "kg_json" ? <Check size={12} /> : <Copy size={12} />}
                      {copiedKey === "kg_json" ? "Copied" : "Copy"}
                    </button>
                  )}
                  <pre className="json-view">
                    {kgOutput ? JSON.stringify(kgOutput, null, 2) : "Click 'Parse HTML' to inspect output."}
                  </pre>
                </div>
              </div>
            </section>
          )}
        </div>
      </div>
    </>
  );
}
