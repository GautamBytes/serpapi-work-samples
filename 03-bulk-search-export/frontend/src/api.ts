export interface AccountInfo {
  plan_name?: string;
  searches_per_month?: number;
  this_month_usage?: number;
  total_searches_left?: number;
  account_rate_limit_per_hour?: number;
  this_hour_searches?: number;
}

export interface BatchCounts {
  pending: number;
  dispatching: number;
  submitted: number;
  processing: number;
  succeeded: number;
  failed: number;
  stuck_sla: number;
  needs_review: number;
  total_rows: number;
  upstream_submissions: number;
  archive_polls: number;
  terminal_rows: number;
  attention_required: number;
}

export interface BatchSummary {
  id: string;
  name: string;
  status: string;
  mode: "simulator" | "live";
  idempotency_key: string | null;
  webhook_url: string | null;
  sla_processing_seconds: number;
  credit_budget_limit: number | null;
  preflight_account: AccountInfo | null;
  counts: BatchCounts;
  started_at: string | null;
  completed_at: string | null;
  created_at: string;
}

export interface BatchRowItem {
  id: number;
  caller_row_id: string;
  engine: string;
  query: string | null;
  location: string | null;
  status: string;
  serpapi_search_id: string | null;
  serpapi_inspect_url: string | null;
  submission_attempts: number;
  poll_attempts: number;
  error_code: string | null;
  error_message: string | null;
  submitted_at: string | null;
  completed_at: string | null;
}

export interface AuditEventItem {
  id: number;
  batch_id: string;
  caller_row_id: string | null;
  event_type: string;
  details: Record<string, unknown>;
  created_at: string;
}

export interface WebhookDeliveryItem {
  id: number;
  batch_id: string;
  event_type: string;
  target_url: string;
  signature_header: string;
  status: string;
  attempts: number;
  last_http_status: number | null;
  last_error: string | null;
  delivered_at: string | null;
  created_at: string;
}

let currentAppToken = "";

export function setAppAuthToken(token: string) {
  currentAppToken = token.trim();
}

function authHeaders(apiKey?: string, extra?: Record<string, string>): Record<string, string> {
  const headers: Record<string, string> = { ...(extra || {}) };
  if (currentAppToken) {
    headers["Authorization"] = `Bearer ${currentAppToken}`;
  }
  if (apiKey?.trim()) {
    headers["X-SerpApi-Key"] = apiKey.trim();
  }
  return headers;
}

async function apiFetch<T>(path: string, init: RequestInit = {}, apiKey?: string): Promise<T> {
  const headers = authHeaders(apiKey, {
    "Content-Type": "application/json",
    ...(init.headers as Record<string, string> | undefined),
  });
  const res = await fetch(path, { ...init, headers });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) {
    throw new Error(data.message || `Request failed (${res.status})`);
  }
  return data as T;
}

export function fetchAccount(mode: "simulator" | "live", apiKey?: string) {
  return apiFetch<{ mode: string; account: AccountInfo }>(`/api/v1/account?mode=${mode}`, {}, apiKey);
}

export function listBatches() {
  return apiFetch<{ batches: BatchSummary[] }>("/api/v1/batches");
}

export function createBatch(payload: Record<string, unknown>, apiKey?: string, idempotencyKey?: string) {
  const headers: Record<string, string> = {};
  if (idempotencyKey?.trim()) headers["Idempotency-Key"] = idempotencyKey.trim();
  return apiFetch<{ batch: BatchSummary; created: boolean }>(
    "/api/v1/batches",
    { method: "POST", body: JSON.stringify(payload), headers },
    apiKey
  );
}

export function runBatch(batchId: string, apiKey?: string) {
  return apiFetch<{ batch: BatchSummary; simulator_stats?: { total_submissions: number; total_archive_polls: number } }>(
    `/api/v1/batches/${batchId}/run`,
    { method: "POST" },
    apiKey
  );
}

export function simulateCrashRecovery(batchId: string, crashRowId?: string) {
  return apiFetch<{
    crashed_on_row: string;
    crash_triggered: boolean;
    upstream_submissions_for_crashed_row: number;
    batch: BatchSummary;
  }>(`/api/v1/batches/${batchId}/simulate_crash_recovery`, {
    method: "POST",
    body: JSON.stringify(crashRowId ? { crash_row_id: crashRowId } : {}),
  });
}

export function fetchBatchRows(
  batchId: string,
  params: { status?: string; engine?: string; q?: string; location?: string; cursor?: string | null; limit?: number }
) {
  const sp = new URLSearchParams();
  if (params.status) sp.set("status", params.status);
  if (params.engine) sp.set("engine", params.engine);
  if (params.q) sp.set("q", params.q);
  if (params.location) sp.set("location", params.location);
  if (params.cursor) sp.set("cursor", params.cursor);
  sp.set("limit", String(params.limit ?? 25));
  return apiFetch<{
    batch_id: string;
    total_matching: number;
    has_more: boolean;
    next_cursor: string | null;
    rows: BatchRowItem[];
  }>(`/api/v1/batches/${batchId}/rows?${sp.toString()}`);
}

export function resolveRow(
  batchId: string,
  callerRowId: string,
  resolutionAction: "attach_search_id" | "approve_resubmit" | "mark_failed",
  opts: { search_id?: string; reason?: string } = {}
) {
  return apiFetch<{ row: BatchRowItem; batch: BatchSummary }>(
    `/api/v1/batches/${batchId}/rows/${encodeURIComponent(callerRowId)}/resolve`,
    {
      method: "POST",
      body: JSON.stringify({ resolution_action: resolutionAction, ...opts }),
    }
  );
}

export function fetchAuditEvents(batchId: string) {
  return apiFetch<{ audit_events: AuditEventItem[] }>(`/api/v1/batches/${batchId}/audit_events`);
}

export function fetchWebhooks(batchId: string) {
  return apiFetch<{ webhook_deliveries: WebhookDeliveryItem[] }>(`/api/v1/batches/${batchId}/webhooks`);
}

export function replayWebhook(deliveryId: number) {
  return apiFetch<{ webhook_delivery: WebhookDeliveryItem }>(`/api/v1/webhooks/${deliveryId}/replay`, {
    method: "POST",
  });
}

export async function downloadExport(
  batchId: string,
  format: "csv" | "jsonl",
  filters: { status?: string; engine?: string; q?: string; location?: string },
  apiKey?: string
) {
  const sp = new URLSearchParams({ format });
  if (filters.status) sp.set("status", filters.status);
  if (filters.engine) sp.set("engine", filters.engine);
  if (filters.q) sp.set("q", filters.q);
  if (filters.location) sp.set("location", filters.location);

  const headers = authHeaders(apiKey);

  const res = await fetch(`/api/v1/batches/${batchId}/export?${sp.toString()}`, { headers });
  if (!res.ok) {
    const data = await res.json().catch(() => ({}));
    throw new Error(data.message || `Export failed (${res.status})`);
  }

  const blob = await res.blob();
  const objectUrl = URL.createObjectURL(blob);
  const anchor = document.createElement("a");
  anchor.href = objectUrl;
  anchor.download = `${batchId}.${format}`;
  document.body.appendChild(anchor);
  anchor.click();
  anchor.remove();
  URL.revokeObjectURL(objectUrl);
  return { sizeBytes: blob.size, filename: `${batchId}.${format}` };
}
