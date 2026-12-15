// Plain TypeScript API & state helpers for Embodied Desktop remote supervision on web/iPhone.
// Keeps fetch logic out of Solid 2 components per AGENTS.md.

import type { DesktopConnectedClientInfo, DesktopGrantRecord, PendingRequest } from '../../../shared/types.ts';
import { ApiError, post } from '../api.ts';
import { key, unpaired } from './key.ts';

export interface DesktopSupervisionStatus {
  connected: boolean;
  clients: DesktopConnectedClientInfo[];
  grants: DesktopGrantRecord[];
}

export interface DesktopEmergencyStopResult {
  ok: true;
  revoked: number;
  notifiedClients?: number;
  clearedCrops?: number;
}

const DESKTOP_TOOL_RE = /(?:^|__)desktop_(?:targets|observe|act|point|grant|escalat|settings|pointer)/i;

/** Returns true when a pending approval request relates to Embodied Desktop control. */
export function isDesktopApprovalRequest(req: PendingRequest | undefined): boolean {
  if (!req) return false;
  return DESKTOP_TOOL_RE.test(req.toolName ?? '');
}

/** Fetches active desktop execution status & grants for a session (`GET /api/desktop/status`). */
export async function fetchDesktopStatus(
  sessionId: string,
  signal?: AbortSignal,
): Promise<DesktopSupervisionStatus | null> {
  const k = key();
  if (!k) return null;
  const query = sessionId ? `?sessionId=${encodeURIComponent(sessionId)}` : '';
  const res = await fetch(`/api/desktop/status${query}`, {
    cache: 'no-store',
    headers: { 'x-superspace-key': k },
    ...(signal ? { signal } : {}),
  });
  if (res.status === 401) {
    unpaired.set(true);
    return null;
  }
  if (!res.ok) return null;
  return (await res.json()) as DesktopSupervisionStatus;
}

/**
 * Fetches an ephemeral cropped approval target preview (`GET /api/desktop/approvals/:requestId/crop`).
 * Returns `null` quietly when absent or expired (404).
 */
export async function fetchApprovalCropBlob(
  requestId: string,
  signal?: AbortSignal,
): Promise<Blob | null> {
  const k = key();
  const cleanId = requestId.trim();
  if (!k || !cleanId) return null;
  const res = await fetch(`/api/desktop/approvals/${encodeURIComponent(cleanId)}/crop`, {
    cache: 'no-store',
    headers: { 'x-superspace-key': k },
    ...(signal ? { signal } : {}),
  });
  if (res.status === 401) {
    unpaired.set(true);
    return null;
  }
  if (res.status === 404 || !res.ok) return null;
  const blob = await res.blob();
  return blob.size > 0 ? blob : null;
}

/**
 * Fetches a single manual opt-in `"Peek Live"` frame snapshot (`GET /api/desktop/peek/:grantId`).
 * Never auto-called — invoked strictly on explicit user tap.
 */
export async function fetchDesktopPeekBlob(
  grantId: string,
  signal?: AbortSignal,
): Promise<{ blob: Blob; frameId?: string }> {
  const k = key();
  const cleanId = grantId.trim();
  if (!k) throw new ApiError('Pair this device with Superspace first.', 401);
  if (!cleanId) throw new ApiError('No active desktop grant to peek.', 400);
  const res = await fetch(`/api/desktop/peek/${encodeURIComponent(cleanId)}`, {
    cache: 'no-store',
    headers: { 'x-superspace-key': k },
    ...(signal ? { signal } : {}),
  });
  if (res.status === 401) {
    unpaired.set(true);
    throw new ApiError('This browser isn’t paired with Superspace yet.', 401);
  }
  if (!res.ok) {
    const data = (await res.json().catch(() => ({}))) as { error?: string };
    throw new ApiError(data.error ?? `Peek unavailable (${res.status})`, res.status);
  }
  const blob = await res.blob();
  const frameId = res.headers.get('x-desktop-frame-id') ?? undefined;
  return { blob, frameId };
}

/** Triggers the 1-tap global desktop emergency stop (`POST /api/desktop/emergency-stop`). */
export function triggerDesktopEmergencyStop(): Promise<DesktopEmergencyStopResult> {
  return post<DesktopEmergencyStopResult>('/api/desktop/emergency-stop', {});
}

export function formatPostureLabel(posture: DesktopGrantRecord['posture']): string {
  switch (posture) {
    case 'guide':
      return 'Guide';
    case 'app':
      return 'App';
    case 'desktop':
      return 'Desktop';
  }
}

export function formatGrantRemaining(expiresAt: number, now = Date.now()): string {
  const diffMs = Math.max(0, expiresAt - now);
  const mins = Math.ceil(diffMs / 60_000);
  if (mins <= 1) return '<1m';
  return `${mins}m`;
}
