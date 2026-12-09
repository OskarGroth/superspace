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
