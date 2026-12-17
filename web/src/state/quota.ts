// Host quota telemetry state (GET /api/quota), with visibility-aware 60s refresh.
// Plain TypeScript module; Solid components read it via fromStore(quota).

import type { BackendId, ProviderQuota, QuotaSnapshot, QuotaStatus, QuotaTone, QuotaWindow } from '../../../shared/types.ts';
import { normalizeProfile, quotaKey } from '../../../shared/profiles.ts';
import { Store } from './store.ts';

export const QUOTA_POLL_MS = 60_000;
const CLOCK_TICK_MS = 30_000;
const STALE_AFTER_MS = 60 * 60_000;
const LIMITED_NO_RESET_TTL_MS = 5 * 3600_000;
const NO_RESET_MAX_AGE_MS = 6 * 3600_000;

export interface QuotaState {
  snapshot: QuotaSnapshot | null;
  loading: boolean;
  /** Timestamp of the last completed successful `/api/quota` fetch (0 if never succeeded). */
  lastFetchedAt: number;
  /** Timestamp of the last fetch attempt (including failures). */
  lastAttemptAt: number;
  /** True when the most recent fetch attempt failed (snapshot may be stale/offline). */
  offline: boolean;
}

export const quota = new Store<QuotaState>({
  snapshot: null,
  loading: false,
  lastFetchedAt: 0,
  lastAttemptAt: 0,
  offline: false,
});

/** Visibility-aware reactive clock (ticks every 30s while visible) so reset countdowns and expirations stay live. */
export const quotaClock = new Store<number>(Date.now());

let inflight: Promise<void> | undefined;
let followers = 0;
let timer: ReturnType<typeof setInterval> | undefined;
let clockTimer: ReturnType<typeof setInterval> | undefined;
let listeningVisibility = false;

function isValidSnapshot(raw: unknown): raw is QuotaSnapshot {
  if (!raw || typeof raw !== 'object') return false;
  const r = raw as Record<string, unknown>;
  return Array.isArray(r.providers) && typeof r.updatedAt === 'number';
}

/** Fetches the latest quota snapshot from the host (coalesces concurrent requests). */
export function refreshQuota(): Promise<void> {
  if (inflight) return inflight;
  quota.update((s) => ({ ...s, loading: true }));
  inflight = fetch('/api/quota', { cache: 'no-store' })
    .then(async (res) => {
      const now = Date.now();
      quotaClock.set(now);
      if (!res.ok) {
        quota.update((s) => ({ ...s, loading: false, lastAttemptAt: now, offline: true }));
        return;
      }
      const data: unknown = await res.json().catch(() => null);
      if (isValidSnapshot(data)) {
        quota.set({ snapshot: data, loading: false, lastFetchedAt: now, lastAttemptAt: now, offline: false });
      } else {
        quota.update((s) => ({ ...s, loading: false, lastAttemptAt: now, offline: true }));
      }
    })
    .catch(() => {
      const now = Date.now();
      quota.update((s) => ({ ...s, loading: false, lastAttemptAt: now, offline: true }));
    })
    .finally(() => {
      inflight = undefined;
    });
  return inflight;
}

function stopTimer(): void {
  if (timer !== undefined) {
    clearInterval(timer);
    timer = undefined;
  }
  if (clockTimer !== undefined) {
    clearInterval(clockTimer);
    clockTimer = undefined;
  }
}

function startTimer(): void {
  stopTimer();
  if (followers <= 0) return;
  if (typeof document !== 'undefined' && document.visibilityState === 'hidden') return;
  timer = setInterval(() => {
    if (typeof document !== 'undefined' && document.visibilityState === 'hidden') {
      stopTimer();
      return;
    }
    void refreshQuota();
  }, QUOTA_POLL_MS);
  clockTimer = setInterval(() => {
    if (typeof document !== 'undefined' && document.visibilityState === 'hidden') {
      stopTimer();
      return;
    }
    quotaClock.set(Date.now());
  }, CLOCK_TICK_MS);
}

function onVisibilityChange(): void {
  if (followers <= 0) return;
  if (document.visibilityState === 'hidden') {
    stopTimer();
    return;
  }
  const now = Date.now();
  quotaClock.set(now);
  const st = quota.get();
  const stale = now - st.lastAttemptAt >= QUOTA_POLL_MS || st.offline;
  if (stale) void refreshQuota();
  startTimer();
}

/**
 * Begins visibility-aware 60s polling of `GET /api/quota` + 30s countdown clock.
 * Ref-counted across mounted consumers; returns an unsubscribe function.
 */
export function followQuota(): () => void {
  followers++;
  if (followers === 1) {
    if (typeof document !== 'undefined' && !listeningVisibility) {
      document.addEventListener('visibilitychange', onVisibilityChange);
      listeningVisibility = true;
    }
    if (typeof document === 'undefined' || document.visibilityState !== 'hidden') {
      const now = Date.now();
      quotaClock.set(now);
      if (now - quota.get().lastAttemptAt >= QUOTA_POLL_MS || quota.get().lastAttemptAt === 0) {
        void refreshQuota();
      }
      startTimer();
    }
  }
  let stopped = false;
  return () => {
    if (stopped) return;
    stopped = true;
    followers = Math.max(0, followers - 1);
    if (followers === 0) {
      stopTimer();
      if (typeof document !== 'undefined' && listeningVisibility) {
        document.removeEventListener('visibilitychange', onVisibilityChange);
        listeningVisibility = false;
      }
    }
  };
}

/** Human-friendly relative reset string (e.g. "resets in 2h 15m", "resets in 3d"), or "" if past/unknown. */
export function formatResetIn(resetsAt: number | undefined, now = Date.now()): string {
  if (resetsAt === undefined || !Number.isFinite(resetsAt)) return '';
  const diffMs = resetsAt - now;
  if (diffMs <= 0) return '';
  const totalMins = Math.max(1, Math.round(diffMs / 60_000));
  if (totalMins < 60) return `resets in ${totalMins}m`;
  const hours = Math.floor(totalMins / 60);
  const mins = totalMins % 60;
  if (hours < 24) return mins > 0 ? `resets in ${hours}h ${mins}m` : `resets in ${hours}h`;
  const days = Math.floor(hours / 24);
  const remHours = hours % 24;
  return remHours > 0 && days < 7 ? `resets in ${days}d ${remHours}h` : `resets in ${days}d`;
}

const STATUS_SEVERITY: Record<QuotaStatus, number> = {
  limited: 3,
  warning: 2,
  ok: 1,
  unknown: 0,
};

/** Human-friendly age label for stale observations (e.g. "2h ago"), or "" if fresh. */
export function formatQuotaAge(updatedAt: number | undefined, now = Date.now()): string {
  if (updatedAt === undefined || !Number.isFinite(updatedAt)) return '';
  const diffMs = now - updatedAt;
  if (diffMs < 60_000) return 'just now';
  const mins = Math.round(diffMs / 60_000);
  if (mins < 60) return `${mins}m ago`;
  const hours = Math.round(mins / 60);
  if (hours < 24) return `${hours}h ago`;
  return `${Math.round(hours / 24)}d ago`;
}

/** Canonical lookup for a `(backend, profile)` entry in a QuotaSnapshot (normalizing `'main'` to `undefined`). */
export function quotaFor(
  snapshot: QuotaSnapshot | null | undefined,
  backend: BackendId,
  profileName?: string | null,
  now = Date.now(),
): ProviderQuota | undefined {
  if (!snapshot?.providers.length) return undefined;
  const want = normalizeProfile(backend, profileName);
  const raw = snapshot.providers.find(
    (p) => p.backend === backend && normalizeProfile(p.backend, p.profile) === want,
  );
  return pruneExpiredQuota(raw, now);
}

/** Returns the most urgent warning/limited provider in a snapshot, or undefined when all are healthy/unknown. */
export function mostUrgentQuota(snapshot: QuotaSnapshot | null, now = Date.now()): ProviderQuota | undefined {
  if (!snapshot?.providers.length) return undefined;
  let best: ProviderQuota | undefined;
  for (const raw of snapshot.providers) {
    const p = pruneExpiredQuota(raw, now);
    if (!p || (p.status !== 'warning' && p.status !== 'limited')) continue;
    if (!best) {
      best = p;
      continue;
    }
    const sevDiff = STATUS_SEVERITY[p.status] - STATUS_SEVERITY[best.status];
    if (sevDiff > 0) {
      best = p;
    } else if (sevDiff === 0) {
      const a = p.remainingPercent ?? 101;
      const b = best.remainingPercent ?? 101;
      if (a < b) best = p;
    }
  }
  return best;
}

/** Display name for a quota provider row (calm, concise, never exposes currency). */
export function quotaProviderName(backend: BackendId, profile?: string): string {
  const base = backend === 'claude' ? 'Claude' : backend === 'codex' ? 'Codex' : 'Antigravity';
  const norm = normalizeProfile(backend, profile);
  if ((backend === 'claude' || backend === 'codex') && norm) return `${base} · ${norm}`;
  return base;
}

export interface PrimaryQuotaPace {
  windowLabel: string;
  /** Clamped [0..100] elapsed window percentage for positioning the quiet pace tick. */
  elapsedPercent: number;
  paceLabel?: string;
  tone?: QuotaTone;
  runsOutAt?: number;
}

const TONE_RANK: Record<QuotaTone, number> = {
  red: 3,
  orange: 2,
  green: 1,
};

/**
 * Selects the primary active window's `UsagePace` for rendering the quiet pace tick
 * (`elapsedFraction * 100%`) and concise `paceLabel` tooltip/caption on Web quota meters.
 */
export function primaryQuotaPace(q: ProviderQuota | undefined): PrimaryQuotaPace | undefined {
  if (!q || q.stale || !q.windows.length) return undefined;
  let best: QuotaWindow | undefined;
  let bestScore = -1;
  for (const w of q.windows) {
    const frac = w.pace?.elapsedFraction;
    if (typeof frac !== 'number' || !Number.isFinite(frac) || frac < 0 || frac > 1) continue;
    const toneScore = w.tone ? TONE_RANK[w.tone] : 0;
    const matchesMin = q.remainingPercent !== undefined && w.remainingPercent === q.remainingPercent ? 2 : 0;
    const hasLabel = w.pace?.paceLabel ? 1 : 0;
    const score = toneScore * 10 + matchesMin * 2 + hasLabel;
    if (
      !best ||
      score > bestScore ||
      (score === bestScore && (w.remainingPercent ?? 101) < (best.remainingPercent ?? 101))
    ) {
      best = w;
      bestScore = score;
    }
  }
  if (!best?.pace) return undefined;
  const elapsedPercent = Math.max(0, Math.min(100, Math.round(best.pace.elapsedFraction * 1000) / 10));
  return {
    windowLabel: best.label,
    elapsedPercent,
    ...(best.pace.paceLabel ? { paceLabel: best.pace.paceLabel } : {}),
    ...(best.tone ? { tone: best.tone } : {}),
    ...(best.pace.runsOutAt !== undefined ? { runsOutAt: best.pace.runsOutAt } : {}),
  };
}

function clientWindowExpired(w: QuotaWindow, parentUpdatedAt: number, now: number): boolean {
  if (w.resetsAt !== undefined) return w.resetsAt <= now;
  const age = now - (w.updatedAt ?? parentUpdatedAt);
  if (w.status === 'limited') return age >= LIMITED_NO_RESET_TTL_MS;
  return age >= NO_RESET_MAX_AGE_MS;
}

function applyClientFreshness(q: ProviderQuota, now: number): ProviderQuota {
  const isStale = (q.status === 'ok' || q.status === 'warning') && now - q.updatedAt >= STALE_AFTER_MS;
  if (isStale) return q.stale ? q : { ...q, stale: true };
  if (!q.stale) return q;
  const copy = { ...q };
  delete copy.stale;
  return copy;
}

function pruneExpiredQuota(q: ProviderQuota | undefined, now: number): ProviderQuota | undefined {
  if (!q) return undefined;
  const active = q.windows.filter((w) => !clientWindowExpired(w, q.updatedAt, now));
  if (!active.length) {
    if (q.resetsAt !== undefined && q.resetsAt <= now) return undefined;
    if (q.windows.length > 0) return undefined;
    const age = now - q.updatedAt;
    if (q.resetsAt === undefined) {
      if (q.status === 'limited' && age >= LIMITED_NO_RESET_TTL_MS) return undefined;
      if (q.status !== 'limited' && age >= NO_RESET_MAX_AGE_MS) return undefined;
    }
    return applyClientFreshness(q, now);
  }
  return applyClientFreshness(summarizeClientQuota(q, active, q.updatedAt), now);
}

function summarizeClientQuota(base: ProviderQuota, windows: QuotaWindow[], updatedAt: number): ProviderQuota {
  let status: QuotaStatus = 'unknown';
  let remainingPercent: number | undefined;
  for (const w of windows) {
    if (STATUS_SEVERITY[w.status] > STATUS_SEVERITY[status]) status = w.status;
    if (w.remainingPercent !== undefined && (remainingPercent === undefined || w.remainingPercent < remainingPercent)) {
      remainingPercent = w.remainingPercent;
    }
  }
  const pickEarliestReset = (list: QuotaWindow[]): number | undefined => {
    let best: number | undefined;
    for (const w of list) {
      if (w.resetsAt !== undefined) best = best === undefined ? w.resetsAt : Math.min(best, w.resetsAt);
    }
    return best;
  };
  const pickLatestReset = (list: QuotaWindow[]): number | undefined => {
    let best: number | undefined;
    for (const w of list) {
      if (w.resetsAt !== undefined) best = best === undefined ? w.resetsAt : Math.max(best, w.resetsAt);
    }
    return best;
  };
  let resetsAt: number | undefined;
  if (status === 'limited') {
    const limitedWins = windows.filter((w) => w.status === 'limited');
    resetsAt = pickLatestReset(limitedWins.length ? limitedWins : windows);
  } else if (remainingPercent !== undefined) {
    resetsAt = pickEarliestReset(windows.filter((w) => w.remainingPercent === remainingPercent));
  }
  if (resetsAt === undefined && status !== 'unknown') {
    resetsAt = pickEarliestReset(windows.filter((w) => w.status === status));
  }
  if (resetsAt === undefined) {
    resetsAt = pickEarliestReset(windows);
  }
  return {
    ...base,
    status,
    ...(remainingPercent !== undefined ? { remainingPercent } : { remainingPercent: undefined }),
    ...(resetsAt !== undefined ? { resetsAt } : { resetsAt: undefined }),
    windows,
    updatedAt,
  };
}

/** Monotonic invalidation/expiry watermark for `(backend, profile)` from the host snapshot. */
export function quotaWatermark(
  snapshot: QuotaSnapshot | null | undefined,
  backend: BackendId,
  profileName?: string | null,
): number {
  const wm = snapshot?.watermarks?.[quotaKey(backend, profileName)];
  return typeof wm === 'number' && Number.isFinite(wm) && wm > 0 ? wm : 0;
}

function filterClientByWatermark(q: ProviderQuota | undefined, watermark: number): ProviderQuota | undefined {
  if (!q || watermark <= 0) return q;
  if (q.updatedAt <= watermark) return undefined;
  if (!q.windows.length) return q;
  const kept = q.windows.filter((w) => (w.updatedAt ?? q.updatedAt) > watermark);
  if (!kept.length) return undefined;
  if (kept.length === q.windows.length) return q;
  return summarizeClientQuota(q, kept, q.updatedAt);
}

/**
 * Selects or per-window merges the freshest active quota between a session's direct `live.quota`
 * and the host-wide provider snapshot so an older session window can never mask a fresher warning
 * or resurrect an observation/window superseded by a host expiry/invalidation watermark.
 */
export function selectEffectiveQuota(
  direct: ProviderQuota | undefined,
  hostMatch: ProviderQuota | undefined,
  now = Date.now(),
  watermark = 0,
): ProviderQuota | undefined {
  const a = pruneExpiredQuota(filterClientByWatermark(direct, watermark), now);
  const b = pruneExpiredQuota(filterClientByWatermark(hostMatch, watermark), now);
  if (!a) return b;
  if (!b) return a;
  if (a.source === 'claude-stream' && b.source === 'claude-stream') {
    const byLabel = new Map<string, { win: QuotaWindow; at: number }>();
    const add = (win: QuotaWindow, parentAt: number) => {
      const at = win.updatedAt ?? parentAt;
      if (at <= watermark) return;
      const cur = byLabel.get(win.label);
      if (!cur || at >= cur.at) byLabel.set(win.label, { win: { ...win, updatedAt: at }, at });
    };
    for (const w of a.windows) add(w, a.updatedAt);
    for (const w of b.windows) add(w, b.updatedAt);
    const windows = [...byLabel.values()].map((e) => e.win);
    if (!windows.length) return undefined;
    const newer = b.updatedAt >= a.updatedAt ? b : a;
    return applyClientFreshness(summarizeClientQuota(newer, windows, Math.max(a.updatedAt, b.updatedAt)), now);
  }
  return b.updatedAt >= a.updatedAt ? b : a;
}
