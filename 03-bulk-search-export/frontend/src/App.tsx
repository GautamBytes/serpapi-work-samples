import React, { useCallback, useEffect, useState, useRef } from "react";
import {
  AlertTriangle,
  Search,
  Layers,
  ArrowRight,
  Check,
  CheckCircle2,
  Clock,
  Copy,
  Download,
  Play,
  RefreshCw,
  ShieldAlert,
  Zap,
} from "lucide-react";
import {
  AccountInfo,
  AuditEventItem,
  BatchRowItem,
  BatchSummary,
  WebhookDeliveryItem,
  createBatch,
  downloadExport,
  fetchAccount,
  fetchAuditEvents,
  fetchBatchRows,
  fetchWebhooks,
  listBatches,
  replayWebhook,
  resolveRow,
  runBatch,
  setAppAuthToken,
  simulateCrashRecovery,
} from "./api";

const DEMO_CSV = `row_id,engine,q,location
seo_01,google,emergency plumber,Austin Texas
seo_02,google_maps,coffee roaster,Austin Texas
seo_03,google_shopping,espresso grinder,Austin Texas
seo_04,google,best tacos,Seattle Washington
seo_05,google_maps,ramen restaurant,Seattle Washington
seo_06,google_shopping,mechanical keyboard,Seattle Washington
seo_07,google,emergency plumber,Denver Colorado
seo_08,google_maps,coffee roaster,Denver Colorado
seo_09,google_shopping,running shoes,Denver Colorado
seo_10,google,best tacos,Chicago Illinois
seo_11,google_maps,ramen restaurant,Chicago Illinois
seo_12,google,emergency dentist,Chicago Illinois
seo_13,google_shopping,noise cancelling headphones,Austin Texas
seo_14,google,solar installer,Austin Texas
seo_15,google_maps,bakery,Seattle Washington
seo_16,google,pediatric dentist,Denver Colorado
seo_17,google_shopping,standing desk,Chicago Illinois
seo_18,google,roofing contractor,Austin Texas
seo_19,google,obscure local query,Chicago Illinois
seo_20,google_maps,pizza restaurant,Denver Colorado`;

const sampleFaults = {
  pre_id_disconnect_rows: ["seo_12"],
  stuck_processing_rows: ["seo_16"],
  rate_limit_once_rows: ["seo_03"],
  server_503_once_rows: ["seo_04"],
  hard_fail_rows: ["seo_19"],
};
const priority = (row: BatchRowItem) =>
  ["needs_review", "stuck_sla", "failed", "succeeded"].indexOf(row.status);
export default function App() {
  const [mode, setMode] = useState<"simulator" | "live">("simulator");
  const [appToken, setAppToken] = useState("");
  const [apiKey, setApiKey] = useState("");
  const [account, setAccount] = useState<AccountInfo | null>(null);
  const [batches, setBatches] = useState<BatchSummary[]>([]);
  const [selectedBatch, setSelectedBatch] = useState<BatchSummary | null>(null);

  const [batchName, setBatchName] = useState("Local SEO · Four cities");
  const [csvContent, setCsvContent] = useState(DEMO_CSV);
  const [idempotencyKey, setIdempotencyKey] = useState("");
  const [creditCap, setCreditCap] = useState("100");
  const [webhookUrl, setWebhookUrl] = useState("");
  const [injectFaults, setInjectFaults] = useState(true);

  const [rows, setRows] = useState<BatchRowItem[]>([]);
  const [totalMatching, setTotalMatching] = useState(0);
  const [nextCursor, setNextCursor] = useState<string | null>(null);
  const [hasMore, setHasMore] = useState(false);
  const [statusFilter, setStatusFilter] = useState("");
  const [engineFilter, setEngineFilter] = useState("");
  const [queryFilter, setQueryFilter] = useState("");
  const [locationFilter, setLocationFilter] = useState("");
  const [activeTab, setActiveTab] = useState<"rows" | "audit" | "webhooks">("rows");
  const [auditEvents, setAuditEvents] = useState<AuditEventItem[]>([]);
  const [webhooks, setWebhooks] = useState<WebhookDeliveryItem[]>([]);

  const [resolvingRow, setResolvingRow] = useState<BatchRowItem | null>(null);
  const [attachSearchId, setAttachSearchId] = useState("");
  const [resolveReason, setResolveReason] = useState("");

  const [busy, setBusy] = useState(false);
  const [copiedId, setCopiedId] = useState<string | null>(null);
  const [banner, setBanner] = useState<{ kind: "info" | "error"; text: string } | null>(null);

  const [recovery, setRecovery] = useState<Awaited<ReturnType<typeof simulateCrashRecovery>> | null>(null);
  const latestRows = useRef(0);
  const latestAudit = useRef(0);
  const latestList = useRef(0);
  const clearFilters = () => {
    setStatusFilter("");
    setEngineFilter("");
    setQueryFilter("");
    setLocationFilter("");
    setActiveTab("rows");
  };
  const filtered = Boolean(statusFilter || engineFilter || queryFilter || locationFilter);
  const copyText = useCallback((value: string) => {
    navigator.clipboard?.writeText(value).catch(() => {});
    setCopiedId(value);
    window.setTimeout(() => setCopiedId((curr) => (curr === value ? null : curr)), 1400);
  }, []);

  useEffect(() => {
    if (!resolvingRow) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") setResolvingRow(null);
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [resolvingRow]);

  const loadAccount = useCallback(async () => {
    try {
      const res = await fetchAccount(mode, mode === "live" ? apiKey : undefined);
      setAccount(res.account);
    } catch (e) {
      setAccount(null);
      if (mode === "live") {
        setBanner({ kind: "error", text: (e as Error).message });
      }
    }
  }, [mode, apiKey]);

  const loadBatches = useCallback(async () => {
    try {
      const n = ++latestList.current;
      const res = await listBatches();
      if (n !== latestList.current) return;
      setBatches(res.batches);
      const visible = res.batches.filter((b) => b.mode === mode);
      setSelectedBatch((current) => visible.find((b) => b.id === current?.id) || visible[0] || null);
    } catch (e) {
      setBanner({ kind: "error", text: (e as Error).message });
    }
  }, [mode]);

  const loadRows = useCallback(
    async (batchId: string, cursor: string | null = null, append = false) => {
      try {
        const n = ++latestRows.current;
        const res = await fetchBatchRows(batchId, {
          status: statusFilter,
          engine: engineFilter,
          q: queryFilter,
          location: locationFilter,
          cursor,
          limit: 20,
        });
        if (n !== latestRows.current) return;
        setRows((prev) => (append ? [...prev, ...res.rows] : res.rows));
        setTotalMatching(res.total_matching);
        setNextCursor(res.next_cursor);
        setHasMore(res.has_more);
      } catch (e) {
        setBanner({ kind: "error", text: (e as Error).message });
      }
    },
    [statusFilter, engineFilter, queryFilter, locationFilter],
  );

  const loadAudit = useCallback(async (batchId: string) => {
    try {
      const n = ++latestAudit.current;
      const [auditRes, whRes] = await Promise.all([fetchAuditEvents(batchId), fetchWebhooks(batchId)]);
      if (n !== latestAudit.current) return;
      setAuditEvents(auditRes.audit_events);
      setWebhooks(whRes.webhook_deliveries);
    } catch {
      // ignore
    }
  }, []);

  useEffect(() => {
    setAppAuthToken(appToken);
    setSelectedBatch(null);
    setBatches([]);
    setResolvingRow(null);
    setBanner(null);
    clearFilters();
    loadBatches();
  }, [appToken, loadBatches]);

  useEffect(() => {
    if (mode === "simulator") loadAccount();
  }, [mode, appToken, loadAccount]);

  useEffect(() => {
    if (selectedBatch) {
      loadRows(selectedBatch.id, null, false);
      loadAudit(selectedBatch.id);
    }
  }, [selectedBatch, loadRows, loadAudit]);

  async function handleCreateBatch(e: React.FormEvent) {
    e.preventDefault();
    setBusy(true);
    setBanner(null);
    try {
      clearFilters();
      const faultProfile = mode === "simulator" && injectFaults ? sampleFaults : undefined;

      const res = await createBatch(
        {
          name: batchName,
          mode,
          csv_content: csvContent,
          credit_budget_limit: creditCap ? Number(creditCap) : undefined,
          webhook_url: webhookUrl.trim() || undefined,
          fault_profile: faultProfile,
        },
        mode === "live" ? apiKey : undefined,
        idempotencyKey,
      );
      setSelectedBatch(res.batch);
      setBanner({
        kind: "info",
        text: res.created
          ? `Created ${res.batch.id} (${res.batch.counts.total_rows} rows) after Account API preflight check.`
          : `Idempotency hit: returned existing batch ${res.batch.id} without duplicating rows.`,
      });
      await loadBatches();
      await loadAccount();
    } catch (err) {
      setBanner({ kind: "error", text: (err as Error).message });
    } finally {
      setBusy(false);
    }
  }

  async function handleRunBatch() {
    if (!selectedBatch) return;
    setBusy(true);
    setBanner(null);
    try {
      const res = await runBatch(selectedBatch.id, selectedBatch.mode === "live" ? apiKey : undefined);
      setSelectedBatch(res.batch);
      setBanner({
        kind: "info",
        text: `Batch ${res.batch.id} reached status '${res.batch.status}' (${res.batch.counts.succeeded} succeeded, ${res.batch.counts.needs_review} needs_review, ${res.batch.counts.stuck_sla} stuck_sla).`,
      });
      await loadBatches();
      await loadRows(res.batch.id, null, false);
      await loadAudit(res.batch.id);
      await loadAccount();
    } catch (err) {
      setBanner({ kind: "error", text: (err as Error).message });
    } finally {
      setBusy(false);
    }
  }

  async function handleCrashDemo(sample: boolean) {
    if (mode !== "simulator") return;
    setBusy(true);
    setBanner(null);
    setRecovery(null);
    clearFilters();
    try {
      const batch = sample
        ? (
            await createBatch({
              name: "Local SEO · Four cities",
              mode: "simulator",
              csv_content: DEMO_CSV,
              credit_budget_limit: 20,
              fault_profile: sampleFaults,
            })
          ).batch
        : selectedBatch;
      if (!batch || batch.mode !== "simulator") return;
      setSelectedBatch(batch);
      const result = await simulateCrashRecovery(batch.id, sample ? "seo_07" : undefined);
      setSelectedBatch(result.batch);
      setRecovery(result);
      if (!result.crash_triggered)
        setBanner({
          kind: "info",
          text: "The worker finished without triggering the simulated interruption.",
        });
      await loadBatches();
      await loadAccount();
    } catch (err) {
      setBanner({ kind: "error", text: (err as Error).message });
    } finally {
      setBusy(false);
    }
  }

  async function handleResolve(action: "attach_search_id" | "approve_resubmit" | "mark_failed") {
    if (!selectedBatch || !resolvingRow) return;
    setBusy(true);
    setBanner(null);
    try {
      const res = await resolveRow(selectedBatch.id, resolvingRow.caller_row_id, action, {
        search_id: attachSearchId || undefined,
        reason: resolveReason || undefined,
      });
      setSelectedBatch(res.batch);
      setResolvingRow(null);
      setAttachSearchId("");
      setResolveReason("");
      setBanner({
        kind: "info",
        text: `Resolved ${res.row.caller_row_id} via '${action}' -> status '${res.row.status}'. Click Run / Poll to continue.`,
      });
      await loadRows(selectedBatch.id, null, false);
      await loadAudit(selectedBatch.id);
    } catch (err) {
      setBanner({ kind: "error", text: (err as Error).message });
    } finally {
      setBusy(false);
    }
  }

  async function handleDownloadExport(format: "csv" | "jsonl") {
    if (!selectedBatch) return;
    setBusy(true);
    setBanner(null);
    try {
      const res = await downloadExport(
        selectedBatch.id,
        format,
        {
          status: statusFilter,
          engine: engineFilter,
          q: queryFilter,
          location: locationFilter,
        },
        selectedBatch.mode === "live" ? apiKey : undefined,
      );
      setBanner({
        kind: "info",
        text: `Downloaded ${res.filename} (${res.sizeBytes.toLocaleString()} bytes)${format === "csv" ? " with formula-injection protection" : ""}.`,
      });
    } catch (err) {
      setBanner({ kind: "error", text: (err as Error).message });
    } finally {
      setBusy(false);
    }
  }

  return (
    <>
      <div className="topbar-wrap">
        <header className="topbar">
          <div className="brand">
            <div className="brand-mark">
              <Search strokeWidth={3} />
            </div>
            <div className="breadcrumb">
              <span className="crumb-muted">SerpApi</span>
              <span className="slash">/</span>
              <span className="crumb-current">Bulk Search</span>
              <span className="env-chip">Independent prototype</span>
            </div>
          </div>
          <div className="topbar-controls">
            <div className="mode-toggle" role="group" aria-label="Execution mode">
              <button
                className={mode === "simulator" ? "active" : ""}
                disabled={busy}
                onClick={() => {
                  setMode("simulator");
                  setAccount(null);
                }}
                type="button"
              >
                Simulator
              </button>
              <button
                className={mode === "live" ? "active" : ""}
                disabled={busy}
                onClick={() => {
                  setMode("live");
                  setAccount(null);
                }}
                type="button"
              >
                Live API
              </button>
            </div>
            <input
              type="password"
              className="api-key-input"
              placeholder="Access token (optional)"
              disabled={busy}
              aria-label="App Auth Token"
              value={appToken}
              onChange={(e) => setAppToken(e.target.value)}
            />
            {mode === "live" && (
              <input
                type="password"
                className="api-key-input"
                placeholder="SERPAPI_API_KEY"
                value={apiKey}
                onChange={(e) => setApiKey(e.target.value)}
              />
            )}
            {mode === "live" && (
              <button className="btn-outline" disabled={busy} onClick={loadAccount}>
                Check account
              </button>
            )}
            {account && (
              <div className="quota-pill">
                <span className="live-dot" />
                <span>
                  <strong>{account.total_searches_left?.toLocaleString()}</strong> credits ·{" "}
                  {account.account_rate_limit_per_hour?.toLocaleString()}/hr
                </span>
              </div>
            )}
          </div>
        </header>
      </div>

      <div className="app-shell">
        <div className="page-intro">
          <div>
            <h1>Bulk search &amp; export</h1>
            <p className="subtitle">
              {mode === "simulator"
                ? "Test a worker interruption across Google, Maps and Shopping. No live credits used."
                : "Live mode uses your account and can consume search credits."}
            </p>
          </div>
          {mode === "simulator" && (
            <button
              className="btn-primary demo"
              onClick={() => handleCrashDemo(true)}
              disabled={busy}
              data-testid="run-recovery"
            >
              <Play size={15} />
              Run recovery demo
            </button>
          )}
        </div>

        {banner && (
          <div className={`banner ${banner.kind}`}>
            <span>{banner.text}</span>
            <button
              type="button"
              className="banner-close"
              onClick={() => setBanner(null)}
              aria-label="Dismiss"
            >
              ×
            </button>
          </div>
        )}

        <main className="grid">
          <section className="card create-panel">
            <h2>
              <Layers size={17} />
              Search input
            </h2>
            <form onSubmit={handleCreateBatch}>
              <label>
                Batch name
                <input value={batchName} onChange={(e) => setBatchName(e.target.value)} required />
              </label>
              <details>
                <summary>Budget, request key &amp; webhook</summary>
                <div className="row-two">
                  <label>
                    Idempotency Key
                    <input
                      placeholder="e.g. agency-run-01"
                      value={idempotencyKey}
                      onChange={(e) => setIdempotencyKey(e.target.value)}
                    />
                  </label>
                  <label>
                    Credit Cap
                    <input
                      type="number"
                      min={1}
                      value={creditCap}
                      onChange={(e) => setCreditCap(e.target.value)}
                    />
                  </label>
                </div>
                <label>
                  Completion Webhook URL (HTTPS, HMAC-SHA256)
                  <input
                    placeholder="https://hooks.example.com/serpapi"
                    value={webhookUrl}
                    onChange={(e) => setWebhookUrl(e.target.value)}
                  />
                </label>
              </details>
              {mode === "simulator" && (
                <label className="checkbox">
                  <input
                    type="checkbox"
                    checked={injectFaults}
                    onChange={(e) => setInjectFaults(e.target.checked)}
                  />
                  <span>Simulate errors on sample rows</span>
                </label>
              )}
              <label>
                <span>Searches · CSV</span>
                <textarea
                  rows={6}
                  value={csvContent}
                  onChange={(e) => setCsvContent(e.target.value)}
                  spellCheck={false}
                />
              </label>
              <button className="btn-outline btn-full" type="submit" disabled={busy}>
                <Zap size={14} /> Create batch
              </button>
            </form>

            <div className="batch-list">
              <h3>Recent batches</h3>
              {!batches.some((b) => b.mode === mode) && (
                <p className="muted small">No batches yet. Create one above.</p>
              )}
              {batches
                .filter((b) => b.mode === mode)
                .map((b) => (
                  <button
                    key={b.id}
                    type="button"
                    className={`batch-item ${selectedBatch?.id === b.id ? "selected" : ""}`}
                    disabled={busy}
                    onClick={() => {
                      clearFilters();
                      setBanner(null);
                      setSelectedBatch(b);
                    }}
                  >
                    <div className="batch-item-top">
                      <strong>{b.name}</strong>
                      <span className={`pill status-${b.status}`}>{b.status}</span>
                    </div>
                    <div className="batch-item-meta">
                      <code>{b.id}</code> · {b.counts.succeeded}/{b.counts.total_rows} ok ·{" "}
                      {b.counts.upstream_submissions} submits
                    </div>
                  </button>
                ))}
            </div>
          </section>

          <section className="card inspector-panel">
            {!selectedBatch ? (
              <div className="empty-state">
                <span className="hint">SAMPLE WORKFLOW</span>
                <h2>What happens if the worker stops?</h2>
                <p>
                  Each submitted search gets a unique ID. A restarted worker can use that ID to retrieve the
                  result for free.
                </p>
                <div className="path">
                  <b>20 searches</b>
                  <ArrowRight />
                  <b>Worker stops</b>
                  <ArrowRight />
                  <b>Archive recovery</b>
                </div>
                <div className="table-wrap">
                  <table>
                    <thead>
                      <tr>
                        <th>Row</th>
                        <th>Search</th>
                        <th>Simulated event</th>
                      </tr>
                    </thead>
                    <tbody>
                      {[
                        ["seo_07", "Emergency plumber", "Crash after ID is saved"],
                        ["seo_12", "Emergency dentist", "Connection lost before ID"],
                        ["seo_16", "Pediatric dentist", "Processing timeout"],
                        ["seo_19", "Obscure local query", "Search failed"],
                      ].map(([id, q, event]) => (
                        <tr key={id}>
                          <td>
                            <code>{id}</code>
                          </td>
                          <td>{q}</td>
                          <td>{event}</td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              </div>
            ) : (
              <div key={selectedBatch.id} className="fade-panel">
                <div className="inspector-header">
                  <div>
                    <h2 style={{ marginBottom: 4 }}>{selectedBatch.name}</h2>
                    <div className="inspector-title-meta">
                      <code>{selectedBatch.id}</code>
                      <button
                        type="button"
                        className="copy-btn"
                        onClick={() => copyText(selectedBatch.id)}
                        title="Copy batch ID"
                      >
                        {copiedId === selectedBatch.id ? <Check size={12} /> : <Copy size={12} />}
                        {copiedId === selectedBatch.id ? "Copied" : "Copy"}
                      </button>
                      <span>·</span>
                      <span>
                        mode: <strong>{selectedBatch.mode}</strong>
                      </span>
                      <span>·</span>
                      <span className={`pill status-${selectedBatch.status}`}>{selectedBatch.status}</span>
                    </div>
                  </div>
                  <div className="actions">
                    <button className="btn-primary" onClick={handleRunBatch} disabled={busy} type="button">
                      {busy ? <RefreshCw size={14} className="spin" /> : <Play size={14} />} Run / Poll
                    </button>
                    {selectedBatch.mode === "simulator" && selectedBatch.counts.pending > 0 && (
                      <button
                        className="btn-warn"
                        onClick={() => handleCrashDemo(false)}
                        disabled={busy}
                        type="button"
                      >
                        <RefreshCw size={14} className={busy ? "spin" : ""} /> Simulate crash
                      </button>
                    )}
                    <button
                      className="btn-outline"
                      type="button"
                      disabled={busy}
                      onClick={() => handleDownloadExport("csv")}
                    >
                      <Download size={14} /> CSV
                    </button>
                    <button
                      className="btn-outline"
                      type="button"
                      disabled={busy}
                      onClick={() => handleDownloadExport("jsonl")}
                    >
                      <Download size={14} /> JSONL
                    </button>
                  </div>
                </div>

                {recovery?.batch.id === selectedBatch.id && recovery.crash_triggered && (
                  <div className="proof">
                    <div>
                      <b>Worker restarted · {recovery.crashed_on_row}</b>
                      <p>
                        Saved search ID → Archive lookup · {recovery.upstream_submissions_for_crashed_row}{" "}
                        submission{recovery.upstream_submissions_for_crashed_row === 1 ? "" : "s"} for this
                        row
                      </p>
                    </div>
                    <button
                      className="btn-xs"
                      onClick={() => {
                        clearFilters();
                        if (!filtered)
                          setQueryFilter(
                            recovery.crashed_on_row,
                          );
                      }}
                    >
                      {filtered ? "Clear filters" : "Show recovered row"}
                    </button>
                  </div>
                )}
                <div className="kpi-grid">
                  <div className="kpi ok">
                    <CheckCircle2 size={16} />
                    <div>
                      <div className="kpi-val">{selectedBatch.counts.succeeded}</div>
                      <div className="kpi-label">Succeeded</div>
                    </div>
                  </div>
                  <div className="kpi warn">
                    <ShieldAlert size={16} />
                    <div>
                      <div className="kpi-val">{selectedBatch.counts.needs_review}</div>
                      <div className="kpi-label">Needs Review</div>
                    </div>
                  </div>
                  <div className="kpi sla">
                    <Clock size={16} />
                    <div>
                      <div className="kpi-val">{selectedBatch.counts.stuck_sla}</div>
                      <div className="kpi-label">Overdue</div>
                    </div>
                  </div>
                  <div className="kpi err">
                    <AlertTriangle size={16} />
                    <div>
                      <div className="kpi-val">{selectedBatch.counts.failed}</div>
                      <div className="kpi-label">Failed</div>
                    </div>
                  </div>
                  <div className="kpi neutral">
                    <div>
                      <div className="kpi-val">{selectedBatch.counts.upstream_submissions}</div>
                      <div className="kpi-label">Submit attempts</div>
                    </div>
                  </div>
                  <div className="kpi neutral">
                    <div>
                      <div className="kpi-val">{selectedBatch.counts.archive_polls}</div>
                      <div className="kpi-label">Archive polls</div>
                    </div>
                  </div>
                </div>

                <div className="tabs" role="tablist">
                  <button
                    type="button"
                    role="tab"
                    aria-selected={activeTab === "rows"}
                    className={activeTab === "rows" ? "active" : ""}
                    onClick={() => setActiveTab("rows")}
                  >
                    Rows <span className="tab-count">{totalMatching}</span>
                  </button>
                  <button
                    type="button"
                    role="tab"
                    aria-selected={activeTab === "audit"}
                    className={activeTab === "audit" ? "active" : ""}
                    onClick={() => setActiveTab("audit")}
                  >
                    Audit Trail <span className="tab-count">{auditEvents.length}</span>
                  </button>
                  <button
                    type="button"
                    role="tab"
                    aria-selected={activeTab === "webhooks"}
                    className={activeTab === "webhooks" ? "active" : ""}
                    onClick={() => setActiveTab("webhooks")}
                  >
                    Webhooks <span className="tab-count">{webhooks.length}</span>
                  </button>
                </div>

                <div key={activeTab} className="fade-panel">
                  {activeTab === "rows" ? (
                    <>
                      <div className="filter-bar">
                        <select value={statusFilter} onChange={(e) => setStatusFilter(e.target.value)}>
                          <option value="">All Statuses</option>
                          <option value="succeeded">succeeded</option>
                          <option value="needs_review">needs_review</option>
                          <option value="stuck_sla">stuck_sla</option>
                          <option value="failed">failed</option>
                          <option value="pending">pending</option>
                          <option value="processing">processing</option>
                        </select>
                        <select value={engineFilter} onChange={(e) => setEngineFilter(e.target.value)}>
                          <option value="">All Engines</option>
                          <option value="google">google</option>
                          <option value="google_maps">google_maps</option>
                          <option value="google_shopping">google_shopping</option>
                        </select>
                        <input
                          placeholder="Query or row ID"
                          value={queryFilter}
                          onChange={(e) => setQueryFilter(e.target.value)}
                        />
                        <input
                          placeholder="Filter location"
                          value={locationFilter}
                          onChange={(e) => setLocationFilter(e.target.value)}
                        />
                      </div>

                      <div className="table-wrap">
                        <table>
                          <thead>
                            <tr>
                              <th>Row</th>
                              <th>Engine</th>
                              <th>Search</th>
                              <th>Status</th>
                              <th>Search ID</th>
                              <th>Sent / polls</th>
                              <th>Action</th>
                            </tr>
                          </thead>
                          <tbody>
                            {[...rows]
                              .sort((a, b) => priority(a) - priority(b))
                              .map((r) => (
                                <tr key={r.id}>
                                  <td>
                                    <code>{r.caller_row_id}</code>
                                  </td>
                                  <td>
                                    <code>{r.engine}</code>
                                  </td>
                                  <td>
                                    <div>{r.query}</div>
                                    <div className="muted small">{r.location}</div>
                                  </td>
                                  <td>
                                    <span className={`pill status-${r.status}`}>{r.status}</span>
                                    {r.error_code && <div className="err-code">{r.error_code}</div>}
                                  </td>
                                  <td>
                                    {r.serpapi_search_id ? (
                                      <a
                                        href={r.serpapi_inspect_url || "#"}
                                        target="_blank"
                                        rel="noreferrer"
                                        className="search-id-link"
                                        title={r.serpapi_search_id}
                                      >
                                        <code>{r.serpapi_search_id}</code>
                                      </a>
                                    ) : (
                                      <span className="muted">—</span>
                                    )}
                                  </td>
                                  <td className="tabular">
                                    {r.submission_attempts} / {r.poll_attempts}
                                  </td>
                                  <td>
                                    {["needs_review", "stuck_sla", "failed"].includes(r.status) ? (
                                      <button
                                        type="button"
                                        className="btn-xs"
                                        onClick={() => setResolvingRow(r)}
                                      >
                                        Resolve
                                      </button>
                                    ) : (
                                      <span className="muted">—</span>
                                    )}
                                  </td>
                                </tr>
                              ))}
                          </tbody>
                        </table>
                      </div>

                      {hasMore && nextCursor && (
                        <div className="pagination">
                          <button
                            type="button"
                            className="btn-outline"
                            onClick={() => loadRows(selectedBatch.id, nextCursor, true)}
                          >
                            Load Next Page (Keyset Cursor)
                          </button>
                        </div>
                      )}
                    </>
                  ) : activeTab === "audit" ? (
                    <div className="audit-list">
                      {auditEvents.map((ev) => (
                        <div key={ev.id} className="audit-row">
                          <div className="audit-head">
                            <code>{ev.event_type}</code>
                            {ev.caller_row_id && <span className="pill">{ev.caller_row_id}</span>}
                            <span className="muted small">{ev.created_at}</span>
                          </div>
                          <pre>{JSON.stringify(ev.details)}</pre>
                        </div>
                      ))}
                    </div>
                  ) : (
                    <div className="audit-list">
                      {webhooks.length === 0 && (
                        <p className="muted small">
                          No webhook deliveries yet. Set a Completion Webhook URL when creating a batch.
                        </p>
                      )}
                      {webhooks.map((wh) => (
                        <div key={wh.id} className="audit-row">
                          <div className="audit-head">
                            <code>{wh.event_type}</code>
                            <span
                              className={`pill status-${wh.status === "delivered" ? "succeeded" : "failed"}`}
                            >
                              {wh.status}
                            </span>
                            <span className="muted small tabular">
                              attempts: {wh.attempts} · HTTP {wh.last_http_status ?? "—"}
                            </span>
                            <button
                              type="button"
                              className="btn-xs"
                              disabled={busy}
                              onClick={async () => {
                                setBusy(true);
                                try {
                                  await replayWebhook(wh.id);
                                  if (selectedBatch) await loadAudit(selectedBatch.id);
                                } finally {
                                  setBusy(false);
                                }
                              }}
                            >
                              Replay
                            </button>
                          </div>
                          <div className="small muted">Target: {wh.target_url}</div>
                          <div className="small muted">
                            Signature: <code>{wh.signature_header}</code>
                          </div>
                          {wh.last_error && <div className="err-code">{wh.last_error}</div>}
                        </div>
                      ))}
                    </div>
                  )}
                </div>
              </div>
            )}
          </section>
        </main>

        {resolvingRow && (
          <div className="modal-backdrop" onClick={() => setResolvingRow(null)}>
            <div
              className="modal"
              role="dialog"
              aria-label="Resolve row"
              onClick={(e) => e.stopPropagation()}
            >
              <button
                type="button"
                className="banner-close"
                aria-label="Close review"
                onClick={() => setResolvingRow(null)}
              >
                ×
              </button>
              <h3>Review {resolvingRow.caller_row_id}</h3>
              <p className="muted small">
                Status: <strong>{resolvingRow.status}</strong> · Error: <code>{resolvingRow.error_code}</code>
              </p>
              <p className="small">{resolvingRow.error_message}</p>
              <label>
                Attach Existing SerpApi <code>search_id</code> (0 extra credits)
                <input
                  placeholder="Paste search_id from SerpApi Dashboard"
                  value={attachSearchId}
                  onChange={(e) => setAttachSearchId(e.target.value)}
                />
              </label>
              <label>
                Audit Note / Reason
                <input
                  placeholder="e.g. Verified unbilled in SerpApi Dashboard"
                  value={resolveReason}
                  onChange={(e) => setResolveReason(e.target.value)}
                />
              </label>
              <div className="modal-actions">
                <button
                  type="button"
                  className="btn-primary"
                  disabled={!attachSearchId.trim() || busy}
                  onClick={() => handleResolve("attach_search_id")}
                >
                  Attach ID &amp; Recover Free
                </button>
                <button
                  type="button"
                  className="btn-warn"
                  disabled={busy}
                  onClick={() => handleResolve("approve_resubmit")}
                >
                  Approve Resubmit (+1 credit)
                </button>
                <button
                  type="button"
                  className="btn-outline"
                  disabled={busy}
                  onClick={() => handleResolve("mark_failed")}
                >
                  Mark Failed
                </button>
              </div>
            </div>
          </div>
        )}
      </div>
    </>
  );
}
