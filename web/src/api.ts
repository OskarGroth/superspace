import type { FlowSnapshot, FlowSnoozeEntry, WorkspaceSearchResult } from '../../shared/types.ts';
import { key, unpaired } from './state/key.ts';

/** Headers every change carries: JSON, and this browser's key. */
export const postHeaders = () => ({ 'content-type': 'application/json', 'x-superspace-key': key() });

export class ApiError extends Error {
  readonly status: number;
  constructor(message: string, status: number) {
    super(message);
    this.name = 'ApiError';
    this.status = status;
  }
}

/** POSTs JSON to the host; throws ApiError with HTTP status on failure. */
export async function post<T = { ok: true }>(path: string, body: unknown = {}): Promise<T> {
  const res = await fetch(path, { method: 'POST', headers: postHeaders(), body: JSON.stringify(body) });
  if (res.status === 401) unpaired.set(true);
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new ApiError(data?.error ?? `Request failed (${res.status})`, res.status);
  return data as T;
}

/** DELETEs a resource on the host with pairing-key auth; throws ApiError on failure. */
export async function del<T = { ok: true }>(path: string): Promise<T> {
  const res = await fetch(path, { method: 'DELETE', headers: postHeaders() });
  if (res.status === 401) unpaired.set(true);
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new ApiError(data?.error ?? `Request failed (${res.status})`, res.status);
  return data as T;
}

/** Fetches the disposable host-derived Adaptive Flow snapshot (`GET /api/flow`). */
export async function fetchFlow(signal?: AbortSignal): Promise<FlowSnapshot> {
  const res = await fetch('/api/flow', { cache: 'no-store', ...(signal ? { signal } : {}) });
  if (res.status === 401) unpaired.set(true);
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new ApiError(data?.error ?? `Could not load flow (${res.status})`, res.status);
  return data as FlowSnapshot;
}

/** Snoozes an actionable Flow item non-destructively (`POST /api/flow/snooze` with pairing key). */
export async function snoozeFlowItem(
  itemId: string,
  revision: string,
  durationMs?: number,
): Promise<{ ok: true; snooze: FlowSnoozeEntry }> {
  return post<{ ok: true; snooze: FlowSnoozeEntry }>('/api/flow/snooze', {
    itemId,
    revision,
    ...(durationMs !== undefined ? { durationMs } : {}),
  });
}

/** Restores a snoozed Flow item immediately (`DELETE /api/flow/snooze/:itemId` with pairing key). */
export async function unsnoozeFlowItem(itemId: string): Promise<{ ok: true }> {
  return del<{ ok: true }>(`/api/flow/snooze/${encodeURIComponent(itemId)}`);
}

/** Searches workspace text files for a session (`GET /api/sessions/:id/search?q=...`, read-only).
 * Intentionally avoids global auth side effects so stale 401 responses cannot invalidate a newer pairing;
 * callers check request/pairing generations before acting on `ApiError(401)`. */
export async function searchWorkspaceCodeApi(
  sessionId: string,
  query: string,
  opts?: { limit?: number; signal?: AbortSignal },
): Promise<WorkspaceSearchResult> {
  const limit = Math.max(1, Math.min(50, Math.floor(opts?.limit ?? 30)));
  const safeQuery = Array.from(
    query.replace(/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/g, '\uFFFD'),
  )
    .slice(0, 120)
    .join('');
  const url = `${sessionPath(sessionId, 'search')}?q=${encodeURIComponent(safeQuery)}&limit=${limit}`;
  const res = await fetch(url, { cache: 'no-store', ...(opts?.signal ? { signal: opts.signal } : {}) });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new ApiError(data?.error ?? `Could not search workspace (${res.status})`, res.status);
  return {
    query: typeof data?.query === 'string' ? data.query : safeQuery,
    matches: Array.isArray(data?.matches) ? data.matches : [],
    truncated: Boolean(data?.truncated),
  };
}

export const sessionPath = (id: string, action: string) => `/api/sessions/${encodeURIComponent(id)}/${action}`;

/**
 * A client id per request content: asking again for the same thing (after a dropped reply,
 * a second tap, or after trying something else meanwhile) reuses it, so the host does it
 * once; anything different gets its own.
 */
export function requestIds(): (body: unknown) => string {
  const ids = new Map<string, string>();
  return (body) => {
    const key = JSON.stringify(body);
    let id = ids.get(key);
    if (!id) ids.set(key, (id = crypto.randomUUID()));
    return id;
  };
}
