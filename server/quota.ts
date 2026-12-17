// ToS-safe quota normalization and tracking.
//
// Strictly consumes official local protocol signals only:
// - Claude Code: passive `rate_limit_event` lines already emitted during sessions.
// - Codex: official `codex app-server` stdio JSON-RPC (`account/rateLimits/read` & `account/rateLimits/updated`).
// - Antigravity: official local CLI (`agy usage --json`), cached at >= 60s.
//
// Never reads credential files or macOS secrets, never makes direct provider HTTP calls,
// and never invokes experimental private usage endpoints.

import {
  BACKENDS,
  type BackendId,
  type ProviderQuota,
  type QuotaSnapshot,
  type QuotaStatus,
  type QuotaTone,
  type QuotaWindow,
  type UsagePace,
} from '../shared/types.ts';
import { normalizeProfile, quotaKey } from '../shared/profiles.ts';
import type { Db } from './db.ts';

export type { QuotaTone, UsagePace };

const WARNING_THRESHOLD = 20;
const EARLY_WINDOW_SUPPRESSION_FRACTION = 0.05;
const FIVE_HOUR_MINS = 5 * 60;
const SEVEN_DAY_MINS = 7 * 24 * 60;
export const DEFAULT_AGY_TTL_MS = 60_000;
/** `ok` / `warning` observations older than 60 minutes are flagged `stale: true` in snapshots. */
export const QUOTA_STALE_AFTER_MS = 60 * 60_000;
/** `limited` observations without a known `resetsAt` expire to unknown after 5 hours. */
export const LIMITED_NO_RESET_TTL_MS = 5 * 3600_000;
/** `ok` / `warning` observations without a future `resetsAt` expire to unknown after 6 hours. */
export const NO_RESET_MAX_AGE_MS = 6 * 3600_000;

export interface UsagePaceInput {
  usedPercent: number;
  resetsAt: number;
  windowDurationMins: number;
}

/** Severity tone derived from percentage used (`>= 95` red, `>= 85` orange, else green). */
export function usageTone(usedPercent: number): QuotaTone {
  if (!Number.isFinite(usedPercent)) return 'green';
  if (usedPercent >= 95) return 'red';
  if (usedPercent >= 85) return 'orange';
  return 'green';
}

/**
 * Computes linear usage-pace projection for a quota window.
 * - Returns `undefined` for invalid/expired `resetsAt` or non-positive durations.
 * - Suppresses noisy early-window projections when `elapsedFraction < 0.05` (returns `{ elapsedFraction }`).
 * - Projects `projectedPercent = usedPercent / elapsedFraction`.
 * - Computes `runsOutAt = windowStart + (nowMs - windowStart) * (100 / usedPercent)` when
 *   `projectedPercent >= 100 && usedPercent < 100`.
 */
export function computeUsagePace(input: UsagePaceInput, nowMs = Date.now()): UsagePace | undefined {
  const { usedPercent, resetsAt, windowDurationMins } = input;
  if (
    !Number.isFinite(usedPercent) ||
    usedPercent < 0 ||
    !Number.isFinite(resetsAt) ||
    resetsAt <= 0 ||
    !Number.isFinite(windowDurationMins) ||
    windowDurationMins <= 0 ||
    !Number.isFinite(nowMs)
  ) {
    return undefined;
  }

  const durationMs = windowDurationMins * 60_000;
  const windowStart = resetsAt - durationMs;
  if (resetsAt <= nowMs || nowMs < windowStart) return undefined;

  const elapsedMs = nowMs - windowStart;
  const elapsedFraction = elapsedMs / durationMs;
  if (elapsedFraction < EARLY_WINDOW_SUPPRESSION_FRACTION) {
    return { elapsedFraction };
  }

  const projectedPercent = usedPercent / elapsedFraction;
  if (usedPercent >= 100) {
    return {
      elapsedFraction,
      projectedPercent,
      paceLabel: 'Limit reached',
    };
  }
  if (projectedPercent >= 100) {
    const runsOutAt = Math.round(windowStart + elapsedMs * (100 / usedPercent));
    return {
      elapsedFraction,
      projectedPercent,
      runsOutAt,
      paceLabel: 'At this rate, hits limit before reset',
    };
  }
  return {
    elapsedFraction,
    projectedPercent,
    paceLabel: `On pace for ~${Math.round(projectedPercent)}% at reset`,
  };
}

function clampPercent(value: number): number {
  return Math.max(0, Math.min(100, Math.round(value)));
}

/**
 * Formats an unrounded remaining percentage for display without falsely rounding `0 < pct < 1`
 * down to `0` (which would look exhausted when capacity still exists).
 */
function displayRemainingPercent(rawRemaining: number): number {
  if (rawRemaining <= 0) return 0;
  if (rawRemaining < 1) return 1;
  return clampPercent(rawRemaining);
}

/** Normalizes epoch seconds, epoch milliseconds, or ISO timestamps to epoch ms (> 0). */
export function normalizeEpochMs(raw: unknown): number | undefined {
  if (typeof raw === 'number' && Number.isFinite(raw) && raw > 0) {
    return raw < 1e12 ? Math.round(raw * 1000) : Math.round(raw);
  }
  if (typeof raw === 'string' && raw.trim()) {
    const num = Number(raw);
    if (Number.isFinite(num) && num > 0) {
      return num < 1e12 ? Math.round(num * 1000) : Math.round(num);
    }
    const ms = Date.parse(raw);
    if (Number.isFinite(ms) && ms > 0) return ms;
  }
  return undefined;
}

function summarizeWindows(
  windows: QuotaWindow[],
  forceLimited = false,
): { status: QuotaStatus; remainingPercent?: number; resetsAt?: number } {
  let status: QuotaStatus = forceLimited ? 'limited' : 'unknown';
  if (!forceLimited) {
    if (windows.some((w) => w.status === 'limited')) status = 'limited';
    else if (windows.some((w) => w.status === 'warning')) status = 'warning';
    else if (windows.some((w) => w.status === 'ok')) status = 'ok';
  }

  let remainingPercent: number | undefined;
  for (const w of windows) {
    if (w.remainingPercent !== undefined) {
      remainingPercent = remainingPercent === undefined ? w.remainingPercent : Math.min(remainingPercent, w.remainingPercent);
    }
  }

  let resetsAt: number | undefined;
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

  if (status === 'limited') {
    // When multiple blocking windows are exhausted (e.g. 5h AND 7d), the account stays blocked
    // until the LATEST exhausted window resets, not the earliest one.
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
    status,
    ...(remainingPercent !== undefined ? { remainingPercent } : {}),
    ...(resetsAt !== undefined ? { resetsAt } : {}),
  };
}

function claudeWindowLabel(raw: unknown): string {
  if (typeof raw !== 'string' || !raw.trim()) return 'Usage';
  switch (raw) {
    case 'five_hour':
      return '5h';
    case 'seven_day':
      return '7d';
    case 'seven_day_opus':
      return '7d Opus';
    case 'seven_day_sonnet':
      return '7d Sonnet';
    case 'seven_day_haiku':
      return '7d Haiku';
    case 'overage':
      return 'Overage';
    default:
      return raw
        .replace(/_/g, ' ')
        .trim()
        .replace(/\b\w/g, (ch) => ch.toUpperCase());
  }
}

function claudeWindowDurationMins(raw: unknown): number | undefined {
  if (typeof raw !== 'string') return undefined;
  switch (raw) {
    case 'five_hour':
      return FIVE_HOUR_MINS;
    case 'seven_day':
    case 'seven_day_opus':
    case 'seven_day_sonnet':
    case 'seven_day_haiku':
      return SEVEN_DAY_MINS;
    default:
      return undefined;
  }
}

/**
 * Normalizes a passive Claude Code `rate_limit_event` (`rate_limit_info`) into a ProviderQuota.
 * Handles both `0..1` fractions and `1 < u <= 100` percentages defensively; missing utilization
 * leaves `remainingPercent` undefined (never `0`).
 */
export function parseClaudeRateLimit(info: unknown, now = Date.now(), profile?: string): ProviderQuota | undefined {
  if (!info || typeof info !== 'object') return undefined;
  const r = info as Record<string, unknown>;
  const rawStatus = typeof r.status === 'string' ? r.status : undefined;
  const utilRaw = typeof r.utilization === 'number' && Number.isFinite(r.utilization) ? r.utilization : undefined;
  const resetsAt = normalizeEpochMs(r.resetsAt ?? r.resets_at);

  const knownStatus = rawStatus === 'allowed' || rawStatus === 'allowed_warning' || rawStatus === 'rejected';
  if (!knownStatus && utilRaw === undefined && resetsAt === undefined) return undefined;

  let usedPct: number | undefined;
  let rawRemaining: number | undefined;
  let remainingPercent: number | undefined;
  if (utilRaw !== undefined) {
    usedPct = utilRaw <= 1 ? Math.max(0, utilRaw) * 100 : Math.max(0, utilRaw);
    rawRemaining = 100 - usedPct;
    remainingPercent = displayRemainingPercent(rawRemaining);
  }

  let status: QuotaStatus;
  if (rawStatus === 'rejected' || (rawRemaining !== undefined && rawRemaining <= 0)) status = 'limited';
  else if (rawStatus === 'allowed_warning' || (rawRemaining !== undefined && rawRemaining <= WARNING_THRESHOLD)) status = 'warning';
  else if (rawStatus === 'allowed' || rawRemaining !== undefined) status = 'ok';
  else status = 'unknown';

  const normProfile = normalizeProfile('claude', profile);
  const rawType = r.rateLimitType ?? r.rate_limit_type;
  const label = claudeWindowLabel(rawType);
  const durationMins = claudeWindowDurationMins(rawType);
  const tone = usedPct !== undefined ? usageTone(usedPct) : undefined;
  const pace =
    usedPct !== undefined && resetsAt !== undefined && durationMins !== undefined
      ? computeUsagePace({ usedPercent: usedPct, resetsAt, windowDurationMins: durationMins }, now)
      : undefined;
  const win: QuotaWindow = {
    label,
    ...(remainingPercent !== undefined ? { remainingPercent } : {}),
    ...(resetsAt !== undefined ? { resetsAt } : {}),
    ...(durationMins !== undefined ? { windowDurationMins: durationMins } : {}),
    updatedAt: now,
    ...(tone !== undefined ? { tone } : {}),
    ...(pace !== undefined ? { pace } : {}),
    status,
  };

  return {
    backend: 'claude',
    ...(normProfile ? { profile: normProfile } : {}),
    status,
    ...(remainingPercent !== undefined ? { remainingPercent } : {}),
    ...(resetsAt !== undefined ? { resetsAt } : {}),
    windows: [win],
    updatedAt: now,
    source: 'claude-stream',
  };
}

function codexWindowLabel(durationMins: unknown, fallback: string): string {
  if (typeof durationMins !== 'number' || !Number.isFinite(durationMins) || durationMins <= 0) return fallback;
  if (durationMins % 1440 === 0) return `${durationMins / 1440}d`;
  if (durationMins % 60 === 0) return `${durationMins / 60}h`;
  if (durationMins >= 60) return `${Math.round(durationMins / 60)}h`;
  return `${Math.round(durationMins)}m`;
}

function parseCodexWindow(raw: unknown, fallbackLabel: string, ordinaryBlocked: boolean, now: number): QuotaWindow | undefined {
  if (!raw || typeof raw !== 'object') return undefined;
  const w = raw as Record<string, unknown>;
  const usedRaw = w.usedPercent ?? w.used_percent;
  const usedPct = typeof usedRaw === 'number' && Number.isFinite(usedRaw) ? Math.max(0, usedRaw) : undefined;
  const rawRemaining = usedPct !== undefined ? 100 - usedPct : undefined;
  const remainingPercent = rawRemaining !== undefined ? displayRemainingPercent(rawRemaining) : undefined;
  const resetsAt = normalizeEpochMs(w.resetsAt ?? w.resets_at);
  const durationRaw = w.windowDurationMins ?? w.window_duration_mins;
  const durationMins = typeof durationRaw === 'number' && Number.isFinite(durationRaw) && durationRaw > 0 ? durationRaw : undefined;

  if (rawRemaining === undefined && resetsAt === undefined && !ordinaryBlocked) return undefined;

  let status: QuotaStatus;
  if (ordinaryBlocked || (rawRemaining !== undefined && rawRemaining <= 0)) status = 'limited';
  else if (rawRemaining !== undefined && rawRemaining <= WARNING_THRESHOLD) status = 'warning';
  else if (rawRemaining !== undefined) status = 'ok';
  else status = 'unknown';

  const tone = usedPct !== undefined ? usageTone(usedPct) : undefined;
  const pace =
    usedPct !== undefined && resetsAt !== undefined && durationMins !== undefined
      ? computeUsagePace({ usedPercent: usedPct, resetsAt, windowDurationMins: durationMins }, now)
      : undefined;

  return {
    label: codexWindowLabel(durationMins, fallbackLabel),
    ...(remainingPercent !== undefined ? { remainingPercent } : {}),
    ...(resetsAt !== undefined ? { resetsAt } : {}),
    ...(durationMins !== undefined ? { windowDurationMins: durationMins } : {}),
    ...(tone !== undefined ? { tone } : {}),
    ...(pace !== undefined ? { pace } : {}),
    status,
  };
}

/**
 * Normalizes Codex app-server v2 `account/rateLimits/read` responses or
 * `account/rateLimits/updated` notification payloads (either wrapped in `{ rateLimits }` or direct).
 */
export function parseCodexRateLimits(payload: unknown, now = Date.now(), profile?: string): ProviderQuota | undefined {
  if (!payload || typeof payload !== 'object') return undefined;
  const p = payload as Record<string, unknown>;

  let ordinaryUsageAllowed = p.ordinaryUsageAllowed ?? p.ordinary_usage_allowed;
  let snap: Record<string, unknown> = p;

  // Unwrap `{ rateLimits: ... }` (including nested `{ rateLimits: { rateLimits: ... } }` if wrapped by meta log).
  for (let i = 0; i < 2; i++) {
    const inner = snap.rateLimits ?? snap.rate_limits;
    if (inner && typeof inner === 'object') {
      snap = inner as Record<string, unknown>;
      if (ordinaryUsageAllowed === undefined) {
        ordinaryUsageAllowed = snap.ordinaryUsageAllowed ?? snap.ordinary_usage_allowed;
      }
    } else {
      break;
    }
  }

  const ordinaryBlocked = ordinaryUsageAllowed === false;
  const windows: QuotaWindow[] = [];
  const primary = parseCodexWindow(snap.primary, '5h', ordinaryBlocked, now);
  if (primary) windows.push(primary);
  const secondary = parseCodexWindow(snap.secondary, '7d', ordinaryBlocked, now);
  if (secondary) windows.push(secondary);

  if (!windows.length && !ordinaryBlocked) return undefined;

  const normProfile = normalizeProfile('codex', profile);
  const summary = summarizeWindows(windows, ordinaryBlocked);
  return {
    backend: 'codex',
    ...(normProfile ? { profile: normProfile } : {}),
    ...summary,
    windows,
    updatedAt: now,
    source: 'codex-rpc',
  };
}

function shortenAgyGroup(name: unknown): string {
  if (typeof name !== 'string' || !name.trim()) return '';
  return name
    .replace(/\s+models\b/i, '')
    .replace(/\s+and\s+/i, '/')
    .trim();
}

function shortenAgyWindow(bucket: Record<string, unknown>): string {
  const win = typeof bucket.window === 'string' ? bucket.window.trim().toLowerCase() : '';
  if (win === 'weekly' || win === '7d' || win === 'seven_day') return '7d';
  if (win === '5h' || win === 'five_hour') return '5h';
  if (win) return win;
  const id = typeof bucket.id === 'string' ? bucket.id.toLowerCase() : '';
  if (id.includes('weekly') || id.includes('7d')) return '7d';
  if (id.includes('5h')) return '5h';
  if (typeof bucket.name === 'string' && bucket.name.trim()) return bucket.name.trim();
  return 'Usage';
}

/**
 * Normalizes `agy usage --json` stdout (`command.data.groups[].buckets[]` or top-level `groups[]`).
 */
export function parseAgyUsageJson(stdout: string, now = Date.now()): ProviderQuota | undefined {
  if (typeof stdout !== 'string' || !stdout.trim()) return undefined;
  let parsed: unknown;
  try {
    parsed = JSON.parse(stdout);
  } catch {
    return undefined;
  }
  if (!parsed || typeof parsed !== 'object') return undefined;
  const root = parsed as Record<string, unknown>;
  const cmd = root.command && typeof root.command === 'object' ? (root.command as Record<string, unknown>) : undefined;
  const cmdData = cmd?.data && typeof cmd.data === 'object' ? (cmd.data as Record<string, unknown>) : undefined;
  const topData = root.data && typeof root.data === 'object' ? (root.data as Record<string, unknown>) : undefined;
  const groups = cmdData?.groups ?? topData?.groups ?? root.groups;
  if (!Array.isArray(groups)) return undefined;

  const windows: QuotaWindow[] = [];
  for (const rawGroup of groups) {
    if (!rawGroup || typeof rawGroup !== 'object') continue;
    const g = rawGroup as Record<string, unknown>;
    const groupLabel = shortenAgyGroup(g.name);
    const buckets = g.buckets;
    if (!Array.isArray(buckets)) continue;

    for (const rawBucket of buckets) {
      if (!rawBucket || typeof rawBucket !== 'object') continue;
      const b = rawBucket as Record<string, unknown>;
      const fracRaw = b.remaining_fraction ?? b.remainingFraction;
      let rawRemaining: number | undefined;
      let remainingPercent: number | undefined;
      if (typeof fracRaw === 'number' && Number.isFinite(fracRaw)) {
        rawRemaining = fracRaw <= 1 ? Math.max(0, fracRaw) * 100 : fracRaw;
        remainingPercent = displayRemainingPercent(rawRemaining);
      }
      const resetsAt = normalizeEpochMs(b.reset_time ?? b.resetTime);
      if (rawRemaining === undefined && resetsAt === undefined) continue;

      let status: QuotaStatus;
      if (rawRemaining !== undefined && rawRemaining <= 0) status = 'limited';
      else if (rawRemaining !== undefined && rawRemaining <= WARNING_THRESHOLD) status = 'warning';
      else if (rawRemaining !== undefined) status = 'ok';
      else status = 'unknown';

      const winShort = shortenAgyWindow(b);
      const label = groupLabel ? `${groupLabel} ${winShort}` : winShort;
      const usedPct = rawRemaining !== undefined ? Math.max(0, 100 - rawRemaining) : undefined;
      const durationMins = winShort === '5h' ? FIVE_HOUR_MINS : winShort === '7d' ? SEVEN_DAY_MINS : undefined;
      const tone = usedPct !== undefined ? usageTone(usedPct) : undefined;
      const pace =
        usedPct !== undefined && resetsAt !== undefined && durationMins !== undefined
          ? computeUsagePace({ usedPercent: usedPct, resetsAt, windowDurationMins: durationMins }, now)
          : undefined;
      windows.push({
        label,
        ...(remainingPercent !== undefined ? { remainingPercent } : {}),
        ...(resetsAt !== undefined ? { resetsAt } : {}),
        ...(durationMins !== undefined ? { windowDurationMins: durationMins } : {}),
        ...(tone !== undefined ? { tone } : {}),
        ...(pace !== undefined ? { pace } : {}),
        status,
      });
    }
  }

  if (!windows.length) return undefined;

  const summary = summarizeWindows(windows);
  return {
    backend: 'antigravity',
    ...summary,
    windows,
    updatedAt: now,
    source: 'agy-cli',
  };
}

function windowExpired(w: QuotaWindow, parentUpdatedAt: number, now: number): boolean {
  if (w.resetsAt !== undefined) return w.resetsAt <= now;
  const age = now - (w.updatedAt ?? parentUpdatedAt);
  if (w.status === 'limited') return age >= LIMITED_NO_RESET_TTL_MS;
  return age >= NO_RESET_MAX_AGE_MS;
}

/**
 * Drops windows whose `resetsAt` has already passed (`resetsAt <= now`) or whose unreset
 * observation has aged out, so stale warnings/limits clear to unknown rather than persisting forever.
 */
export function expireStaleQuota(q: ProviderQuota, now = Date.now()): ProviderQuota | undefined {
  const normProfile = normalizeProfile(q.backend, q.profile);
  const normalized: ProviderQuota =
    normProfile === q.profile ? q : { ...q, ...(normProfile ? { profile: normProfile } : { profile: undefined }) };
  if (normalized.profile === undefined) delete normalized.profile;

  if (!normalized.windows.length) {
    if (normalized.resetsAt !== undefined && normalized.resetsAt <= now) return undefined;
    const age = now - normalized.updatedAt;
    if (normalized.resetsAt === undefined) {
      if (normalized.status === 'limited' && age >= LIMITED_NO_RESET_TTL_MS) return undefined;
      if (normalized.status !== 'limited' && age >= NO_RESET_MAX_AGE_MS) return undefined;
    }
    return normalized;
  }

  const active = normalized.windows.filter((w) => !windowExpired(w, normalized.updatedAt, now));
  if (!active.length) return undefined;
  if (active.length === normalized.windows.length) return normalized;

  const summary = summarizeWindows(active);
  return {
    ...normalized,
    status: summary.status,
    remainingPercent: summary.remainingPercent,
    resetsAt: summary.resetsAt,
    windows: active,
  };
}

function inferWindowDurationMins(w: QuotaWindow): number | undefined {
  if (typeof w.windowDurationMins === 'number' && Number.isFinite(w.windowDurationMins) && w.windowDurationMins > 0) {
    return w.windowDurationMins;
  }
  const dayMatch = /\b(\d+)d\b/i.exec(w.label);
  if (dayMatch) return Number(dayMatch[1]) * 1440;
  const hourMatch = /\b(\d+)h\b/i.exec(w.label);
  if (hourMatch) return Number(hourMatch[1]) * 60;
  const minMatch = /\b(\d+)m\b/i.exec(w.label);
  if (minMatch) return Number(minMatch[1]);
  return undefined;
}

/**
 * Recomputes dynamic `pace` (and `tone`) against live `now` so loaded/persisted quota windows
 * never emit stale `runsOutAt` timestamps in the past.
 */
function refreshWindowPace(w: QuotaWindow, parentUpdatedAt: number, now: number, isStale: boolean): QuotaWindow {
  const obsAt = w.updatedAt ?? parentUpdatedAt;
  const usedPct = w.remainingPercent !== undefined ? Math.max(0, 100 - w.remainingPercent) : undefined;
  const tone = w.tone ?? (usedPct !== undefined ? usageTone(usedPct) : undefined);

  let pace: UsagePace | undefined;
  if (!isStale) {
    const durationMins = inferWindowDurationMins(w);
    const storedValidNow =
      w.pace !== undefined &&
      now <= obsAt &&
      (w.pace.runsOutAt === undefined || w.pace.runsOutAt > now);
    if (storedValidNow) {
      pace = w.pace;
    } else if (usedPct !== undefined && w.resetsAt !== undefined && durationMins !== undefined) {
      pace = computeUsagePace({ usedPercent: usedPct, resetsAt: w.resetsAt, windowDurationMins: durationMins }, now);
    } else if (w.pace && (w.pace.runsOutAt === undefined || w.pace.runsOutAt > now)) {
      pace = w.pace;
    }
  }

  const sameTone = tone === w.tone;
  const samePace = pace === w.pace || (pace === undefined && w.pace === undefined);
  if (sameTone && samePace) return w;

  const next: QuotaWindow = { ...w };
  if (tone !== undefined) next.tone = tone;
  else delete next.tone;
  if (pace !== undefined) next.pace = pace;
  else delete next.pace;
  return next;
}

/** Computes dynamic freshness (`stale?: true`) and live `pace` against `now` without mutating stored entries. */
export function withQuotaFreshness(q: ProviderQuota, now = Date.now()): ProviderQuota {
  const age = now - q.updatedAt;
  const isStale = (q.status === 'ok' || q.status === 'warning') && age >= QUOTA_STALE_AFTER_MS;
  let windowsChanged = false;
  const windows = q.windows.map((w) => {
    const next = refreshWindowPace(w, q.updatedAt, now, isStale);
    if (next !== w) windowsChanged = true;
    return next;
  });
  if (!isStale && !q.stale && !windowsChanged) return q;
  const copy: ProviderQuota = { ...q, ...(windowsChanged ? { windows } : {}) };
  if (isStale) copy.stale = true;
  else delete copy.stale;
  return copy;
}

/**
 * Merges a provider quota observation into an existing one for the same `(backend, profile)`,
 * preserving monotonic freshness so an older/stale session can never overwrite newer warnings.
 */
export function mergeProviderQuota(prev: ProviderQuota | undefined, next: ProviderQuota, now = Date.now()): ProviderQuota {
  const normNext = expireStaleQuota(next, now);
  if (!prev) return normNext ?? next;
  const prevProfile = normalizeProfile(prev.backend, prev.profile);
  const nextProfile = normalizeProfile(next.backend, next.profile);
  if (prev.backend !== next.backend || prevProfile !== nextProfile) {
    return normNext ?? next;
  }
  const activePrev = expireStaleQuota(prev, now);
  if (!activePrev) return normNext ?? next;
  if (!normNext) return activePrev;

  const incomingIsNewer = normNext.updatedAt >= activePrev.updatedAt;
  if (normNext.source !== 'claude-stream') {
    return incomingIsNewer ? normNext : activePrev;
  }

  const byLabel = new Map<string, { win: QuotaWindow; at: number }>();
  const addWindow = (win: QuotaWindow, parentAt: number) => {
    const at = win.updatedAt ?? parentAt;
    const prevEntry = byLabel.get(win.label);
    if (!prevEntry || at >= prevEntry.at) {
      byLabel.set(win.label, { win: { ...win, updatedAt: at }, at });
    }
  };
  for (const w of activePrev.windows) addWindow(w, activePrev.updatedAt);
  for (const w of normNext.windows) addWindow(w, normNext.updatedAt);
  const windows = [...byLabel.values()].map((e) => e.win);
  const summary = summarizeWindows(windows);
  const base = incomingIsNewer ? normNext : activePrev;

  return {
    ...base,
    updatedAt: Math.max(activePrev.updatedAt, normNext.updatedAt),
    status: summary.status,
    remainingPercent: summary.remainingPercent,
    resetsAt: summary.resetsAt,
    windows,
  };
}

const VALID_STATUSES = new Set<QuotaStatus>(['ok', 'warning', 'limited', 'unknown']);
const VALID_TONES = new Set<QuotaTone>(['green', 'orange', 'red']);
const VALID_SOURCES = new Set<ProviderQuota['source']>(['claude-stream', 'codex-rpc', 'agy-cli']);

function parseStoredPace(raw: unknown): UsagePace | undefined {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return undefined;
  const p = raw as Record<string, unknown>;
  if (typeof p.elapsedFraction !== 'number' || !Number.isFinite(p.elapsedFraction) || p.elapsedFraction < 0 || p.elapsedFraction > 1) {
    return undefined;
  }
  const projectedPercent =
    typeof p.projectedPercent === 'number' && Number.isFinite(p.projectedPercent) && p.projectedPercent >= 0
      ? p.projectedPercent
      : undefined;
  const runsOutAt =
    typeof p.runsOutAt === 'number' && Number.isFinite(p.runsOutAt) && p.runsOutAt > 0
      ? p.runsOutAt
      : undefined;
  const paceLabel = typeof p.paceLabel === 'string' && p.paceLabel.trim() ? p.paceLabel : undefined;
  return {
    elapsedFraction: p.elapsedFraction,
    ...(projectedPercent !== undefined ? { projectedPercent } : {}),
    ...(runsOutAt !== undefined ? { runsOutAt } : {}),
    ...(paceLabel !== undefined ? { paceLabel } : {}),
  };
}

function parseStoredWindow(raw: unknown): QuotaWindow | undefined {
  if (!raw || typeof raw !== 'object') return undefined;
  const w = raw as Record<string, unknown>;
  if (typeof w.label !== 'string' || !w.label.trim()) return undefined;
  if (typeof w.status !== 'string' || !VALID_STATUSES.has(w.status as QuotaStatus)) return undefined;
  const remainingPercent =
    w.remainingPercent === undefined
      ? undefined
      : typeof w.remainingPercent === 'number' && Number.isFinite(w.remainingPercent)
        ? clampPercent(w.remainingPercent)
        : null;
  if (remainingPercent === null) return undefined;
  const resetsAt =
    w.resetsAt === undefined
      ? undefined
      : typeof w.resetsAt === 'number' && Number.isFinite(w.resetsAt) && w.resetsAt > 0
        ? w.resetsAt
        : null;
  if (resetsAt === null) return undefined;
  const windowDurationMins =
    w.windowDurationMins === undefined
      ? undefined
      : typeof w.windowDurationMins === 'number' && Number.isFinite(w.windowDurationMins) && w.windowDurationMins > 0
        ? w.windowDurationMins
        : null;
  if (windowDurationMins === null) return undefined;
  const updatedAt =
    w.updatedAt === undefined
      ? undefined
      : typeof w.updatedAt === 'number' && Number.isFinite(w.updatedAt) && w.updatedAt > 0
        ? w.updatedAt
        : null;
  if (updatedAt === null) return undefined;
  const tone = typeof w.tone === 'string' && VALID_TONES.has(w.tone as QuotaTone) ? (w.tone as QuotaTone) : undefined;
  const pace = parseStoredPace(w.pace);
  return {
    label: w.label,
    ...(remainingPercent !== undefined ? { remainingPercent } : {}),
    ...(resetsAt !== undefined ? { resetsAt } : {}),
    ...(windowDurationMins !== undefined ? { windowDurationMins } : {}),
    ...(updatedAt !== undefined ? { updatedAt } : {}),
    ...(tone !== undefined ? { tone } : {}),
    ...(pace !== undefined ? { pace } : {}),
    status: w.status as QuotaStatus,
  };
}

function parseStoredQuota(raw: unknown, fallbackProfile: string): ProviderQuota | undefined {
  if (!raw || typeof raw !== 'object') return undefined;
  const p = raw as Record<string, unknown>;
  if (typeof p.backend !== 'string' || !BACKENDS.includes(p.backend as BackendId)) return undefined;
  if (typeof p.status !== 'string' || !VALID_STATUSES.has(p.status as QuotaStatus)) return undefined;
  if (typeof p.source !== 'string' || !VALID_SOURCES.has(p.source as ProviderQuota['source'])) return undefined;
  if (typeof p.updatedAt !== 'number' || !Number.isFinite(p.updatedAt) || p.updatedAt <= 0) return undefined;
  if (!Array.isArray(p.windows)) return undefined;
  const windows: QuotaWindow[] = [];
  for (const w of p.windows) {
    const parsed = parseStoredWindow(w);
    if (!parsed) return undefined;
    windows.push(parsed);
  }
  const remainingPercent =
    p.remainingPercent === undefined
      ? undefined
      : typeof p.remainingPercent === 'number' && Number.isFinite(p.remainingPercent)
        ? clampPercent(p.remainingPercent)
        : null;
  if (remainingPercent === null) return undefined;
  const resetsAt =
    p.resetsAt === undefined
      ? undefined
      : typeof p.resetsAt === 'number' && Number.isFinite(p.resetsAt) && p.resetsAt > 0
        ? p.resetsAt
        : null;
  if (resetsAt === null) return undefined;
  const backend = p.backend as BackendId;
  const normProfile = normalizeProfile(backend, typeof p.profile === 'string' ? p.profile : fallbackProfile);
  return {
    backend,
    ...(normProfile ? { profile: normProfile } : {}),
    status: p.status as QuotaStatus,
    ...(remainingPercent !== undefined ? { remainingPercent } : {}),
    ...(resetsAt !== undefined ? { resetsAt } : {}),
    windows,
    updatedAt: p.updatedAt,
    source: p.source as ProviderQuota['source'],
  };
}

export interface StoredQuotaEntry {
  backend: BackendId;
  profile?: string;
  quota?: ProviderQuota;
  watermark: number;
  windowWatermarks?: Record<string, number>;
}

export interface QuotaStore {
  load(): StoredQuotaEntry[];
  save(
    backend: BackendId,
    profile: string | undefined,
    quota: ProviderQuota | undefined,
    watermark: number,
    windowWatermarks?: Record<string, number>,
  ): void;
}

function parseWindowWatermarks(raw: unknown): Record<string, number> | undefined {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return undefined;
  const out: Record<string, number> = {};
  let count = 0;
  for (const [label, val] of Object.entries(raw as Record<string, unknown>)) {
    if (typeof label === 'string' && label.trim() && typeof val === 'number' && Number.isFinite(val) && val > 0) {
      out[label] = val;
      count++;
    }
  }
  return count > 0 ? out : undefined;
}

/** SQLite-backed store for `QuotaTracker` (strictly validates every window; never stores credentials). */
export function sqliteQuotaStore(db: Db): QuotaStore {
  return {
    load(): StoredQuotaEntry[] {
      const rows = db.sql
        .prepare('SELECT backend, profile, data, updated_at, watermark, window_watermarks FROM quota_observations')
        .all() as Array<{
        backend: string;
        profile: string;
        data: string | null;
        updated_at: number;
        watermark: number;
        window_watermarks: string | null;
      }>;
      const out: StoredQuotaEntry[] = [];
      for (const row of rows) {
        if (!BACKENDS.includes(row.backend as BackendId)) continue;
        const backend = row.backend as BackendId;
        const normProfile = normalizeProfile(backend, row.profile);
        const watermark = typeof row.watermark === 'number' && Number.isFinite(row.watermark) && row.watermark > 0 ? row.watermark : 0;
        let quota: ProviderQuota | undefined;
        if (typeof row.data === 'string' && row.data.trim()) {
          try {
            quota = parseStoredQuota(JSON.parse(row.data), row.profile);
          } catch {
            // Malformed JSON row: ignore quota safely while preserving any valid watermark.
          }
        }
        let windowWatermarks: Record<string, number> | undefined;
        if (typeof row.window_watermarks === 'string' && row.window_watermarks.trim()) {
          try {
            windowWatermarks = parseWindowWatermarks(JSON.parse(row.window_watermarks));
          } catch {
            // Ignore malformed window watermark JSON safely.
          }
        }
        if (quota || watermark > 0 || windowWatermarks) {
          out.push({
            backend,
            ...(normProfile ? { profile: normProfile } : {}),
            ...(quota ? { quota } : {}),
            watermark,
            ...(windowWatermarks ? { windowWatermarks } : {}),
          });
        }
      }
      return out;
    },
    save(
      backend: BackendId,
      profile: string | undefined,
      q: ProviderQuota | undefined,
      watermark: number,
      windowWatermarks?: Record<string, number>,
    ): void {
      const normProfile = normalizeProfile(backend, profile);
      let payload: string | null = null;
      let updatedAt = watermark;
      if (q) {
        const clean: ProviderQuota = { ...q };
        delete clean.stale;
        if (normProfile) clean.profile = normProfile;
        else delete clean.profile;
        payload = JSON.stringify(clean);
        updatedAt = Math.max(q.updatedAt, watermark);
      }
      const wmJson = windowWatermarks && Object.keys(windowWatermarks).length > 0 ? JSON.stringify(windowWatermarks) : null;
      db.sql
        .prepare(
          `INSERT INTO quota_observations (backend, profile, data, updated_at, watermark, window_watermarks)
           VALUES (?, ?, ?, ?, ?, ?)
           ON CONFLICT(backend, profile) DO UPDATE SET
             data = excluded.data,
             updated_at = excluded.updated_at,
             watermark = MAX(quota_observations.watermark, excluded.watermark),
             window_watermarks = excluded.window_watermarks`,
        )
        .run(backend, normProfile ?? '', payload, updatedAt, watermark, wmJson);
    },
  };
}

function quotaChanged(a: ProviderQuota | undefined, b: ProviderQuota): boolean {
  if (!a) return true;
  if (a.updatedAt !== b.updatedAt || a.status !== b.status || a.remainingPercent !== b.remainingPercent || a.resetsAt !== b.resetsAt) {
    return true;
  }
  if (a.windows.length !== b.windows.length) return true;
  return JSON.stringify(a.windows) !== JSON.stringify(b.windows);
}

export interface QuotaTrackerOptions {
  agyTtlMs?: number;
  now?: () => number;
  store?: QuotaStore;
}

/**
 * Host-side quota tracker aggregating latest observed quotas across Claude (per profile),
 * Codex, and 60s-cached Antigravity CLI readings, with optional SQLite persistence and
 * monotonic watermarks that survive expiry and re-login invalidation.
 */
/** Filters out pre-watermark observations AND individual pre-watermark / per-label-cutoff windows. */
function filterQuotaByWatermark(
  q: ProviderQuota,
  watermark: number,
  labelWatermarks?: ReadonlyMap<string, number>,
): ProviderQuota | undefined {
  if (watermark > 0 && q.updatedAt <= watermark) return undefined;
  const hasLabelWm = Boolean(labelWatermarks && labelWatermarks.size > 0);
  if (watermark <= 0 && !hasLabelWm) return q;
  if (!q.windows.length) return q;
  const kept = q.windows.filter((w) => {
    const cutoff = Math.max(watermark, labelWatermarks?.get(w.label) ?? 0);
    return (w.updatedAt ?? q.updatedAt) > cutoff;
  });
  if (!kept.length) return undefined;
  if (kept.length === q.windows.length) return q;
  const summary = summarizeWindows(kept);
  return {
    ...q,
    status: summary.status,
    remainingPercent: summary.remainingPercent,
    resetsAt: summary.resetsAt,
    windows: kept,
  };
}

export class QuotaTracker {
  private entries = new Map<string, ProviderQuota>();
  private watermarks = new Map<string, number>();
  private windowWatermarks = new Map<string, Map<string, number>>();
  private agyTtlMs: number;
  private nowFn: () => number;
  private store?: QuotaStore;
  private agyLastFetch = 0;
  private agyInFlight?: Promise<ProviderQuota | undefined>;

  constructor(options: QuotaTrackerOptions = {}) {
    this.agyTtlMs = options.agyTtlMs ?? DEFAULT_AGY_TTL_MS;
    this.nowFn = options.now ?? (() => Date.now());
    this.store = options.store;
    if (this.store) {
      const now = this.nowFn();
      for (const saved of this.store.load()) {
        const k = this.key(saved.backend, saved.profile);
        const prevWm = this.watermarks.get(k) ?? 0;
        const wm = Math.max(prevWm, saved.watermark);
        if (wm > 0) this.watermarks.set(k, wm);
        if (saved.windowWatermarks) {
          this.mergeWindowWatermarks(k, saved.windowWatermarks, wm);
        }
        if (!saved.quota) continue;
        const filtered = filterQuotaByWatermark(saved.quota, wm, this.windowWatermarks.get(k));
        if (!filtered) {
          this.store.save(saved.backend, saved.profile, undefined, wm, this.serializeWindowWatermarks(k));
          continue;
        }
        const fresh = expireStaleQuota(filtered, now);
        if (!fresh) {
          const nextWm = Math.max(wm, filtered.updatedAt);
          this.watermarks.set(k, nextWm);
          this.pruneWindowWatermarks(k, nextWm);
          this.store.save(saved.backend, saved.profile, undefined, nextWm, this.serializeWindowWatermarks(k));
          continue;
        }
        if (fresh !== filtered) {
          this.recordExpiredWindowDiff(k, filtered, fresh, wm);
          this.store.save(saved.backend, saved.profile, fresh, wm, this.serializeWindowWatermarks(k));
        }
        const merged = mergeProviderQuota(this.entries.get(k), fresh, now);
        this.entries.set(k, merged);
      }
    }
  }

  private key(backend: BackendId, profile?: string): string {
    return quotaKey(backend, profile);
  }

  private serializeWindowWatermarks(k: string): Record<string, number> | undefined {
    const m = this.windowWatermarks.get(k);
    if (!m || m.size === 0) return undefined;
    const out: Record<string, number> = {};
    for (const [label, ts] of m) out[label] = ts;
    return out;
  }

  private mergeWindowWatermarks(k: string, incoming: Record<string, number>, profileWm: number): boolean {
    let changed = false;
    let map = this.windowWatermarks.get(k);
    for (const [label, ts] of Object.entries(incoming)) {
      if (ts <= profileWm) continue;
      if (!map) {
        map = new Map();
        this.windowWatermarks.set(k, map);
      }
      const prev = map.get(label) ?? 0;
      if (ts > prev) {
        map.set(label, ts);
        changed = true;
      }
    }
    return changed;
  }

  private pruneWindowWatermarks(k: string, profileWm: number): void {
    const map = this.windowWatermarks.get(k);
    if (!map) return;
    for (const [label, ts] of map) {
      if (ts <= profileWm) map.delete(label);
    }
    if (map.size === 0) this.windowWatermarks.delete(k);
  }

  private recordExpiredWindowDiff(k: string, before: ProviderQuota, after: ProviderQuota, profileWm: number): boolean {
    const surviving = new Set(after.windows.map((w) => w.label));
    const dropped: Record<string, number> = {};
    for (const w of before.windows) {
      if (!surviving.has(w.label)) {
        const ts = w.updatedAt ?? before.updatedAt;
        dropped[w.label] = Math.max(dropped[w.label] ?? 0, ts);
      }
    }
    return this.mergeWindowWatermarks(k, dropped, profileWm);
  }

  private recordWatermark(backend: BackendId, profile: string | undefined, at: number, clearVisible: boolean): void {
    const k = this.key(backend, profile);
    const prev = this.watermarks.get(k) ?? 0;
    const next = Math.max(prev, at);
    if (next > 0) {
      this.watermarks.set(k, next);
      this.pruneWindowWatermarks(k, next);
    }
    if (clearVisible) this.entries.delete(k);
    if (clearVisible || next > prev) {
      this.store?.save(backend, profile, clearVisible ? undefined : this.entries.get(k), next, this.serializeWindowWatermarks(k));
    }
  }

  observe(quota: ProviderQuota | undefined): void {
    if (!quota) return;
    const now = this.nowFn();
    const k = this.key(quota.backend, quota.profile);
    // Expire any existing entry (or partial windows) first and persist its cutoff watermark so
    // an older incoming replay can never resurrect expired state before get()/snapshot() runs.
    const curExisting = this.entries.get(k);
    if (curExisting) {
      const freshExisting = expireStaleQuota(curExisting, now);
      if (!freshExisting) {
        this.recordWatermark(curExisting.backend, curExisting.profile, curExisting.updatedAt, true);
      } else if (freshExisting !== curExisting) {
        const wm0 = this.watermarks.get(k) ?? 0;
        this.recordExpiredWindowDiff(k, curExisting, freshExisting, wm0);
        this.entries.set(k, freshExisting);
        this.store?.save(freshExisting.backend, freshExisting.profile, freshExisting, wm0, this.serializeWindowWatermarks(k));
      }
    }

    const wm = this.watermarks.get(k) ?? 0;
    // Reject any observation (or retained individual window) at or before its persisted watermark.
    const filtered = filterQuotaByWatermark(quota, wm, this.windowWatermarks.get(k));
    if (!filtered) return;

    const fresh = expireStaleQuota(filtered, now);
    if (!fresh) {
      const existing = this.entries.get(k);
      if (!existing) {
        // Advance watermark so older superseded observations can never resurrect on an empty profile.
        this.recordWatermark(filtered.backend, filtered.profile, filtered.updatedAt, false);
        return;
      }
      if (filtered.windows.length > 0 && existing.windows.length > 0) {
        // Only drop existing windows whose label was explicitly superseded by a newer expired
        // incoming window; preserve unrelated active windows (e.g. an active 7d limit when a
        // newer already-expired 5h observation arrives) AND persist per-label cutoffs so older
        // replays of the superseded window can never resurrect (even across restarts).
        const expiredByLabel: Record<string, number> = {};
        for (const fw of filtered.windows) {
          const ts = fw.updatedAt ?? filtered.updatedAt;
          expiredByLabel[fw.label] = Math.max(expiredByLabel[fw.label] ?? 0, ts);
        }
        const kept = existing.windows.filter((ew) => {
          const expTs = expiredByLabel[ew.label];
          if (expTs === undefined) return true;
          return (ew.updatedAt ?? existing.updatedAt) > expTs;
        });
        if (kept.length > 0) {
          const wmChanged = this.mergeWindowWatermarks(k, expiredByLabel, wm);
          if (kept.length !== existing.windows.length) {
            const summary = summarizeWindows(kept);
            const nextExisting: ProviderQuota = {
              backend: existing.backend,
              ...(existing.profile ? { profile: existing.profile } : {}),
              status: summary.status,
              ...(summary.remainingPercent !== undefined ? { remainingPercent: summary.remainingPercent } : {}),
              ...(summary.resetsAt !== undefined ? { resetsAt: summary.resetsAt } : {}),
              windows: kept,
              updatedAt: existing.updatedAt,
              source: existing.source,
            };
            this.entries.set(k, nextExisting);
            this.store?.save(nextExisting.backend, nextExisting.profile, nextExisting, wm, this.serializeWindowWatermarks(k));
          } else if (wmChanged) {
            this.store?.save(existing.backend, existing.profile, existing, wm, this.serializeWindowWatermarks(k));
          }
          return;
        }
        this.recordWatermark(filtered.backend, filtered.profile, filtered.updatedAt, true);
        return;
      }
      if (existing.windows.length === 0 && filtered.windows.length === 0 && existing.updatedAt <= filtered.updatedAt) {
        this.recordWatermark(filtered.backend, filtered.profile, filtered.updatedAt, true);
      }
      return;
    }
    const existing = this.entries.get(k);
    const wmChanged = fresh !== filtered ? this.recordExpiredWindowDiff(k, filtered, fresh, wm) : false;
    const baseExisting = existing ? filterQuotaByWatermark(existing, wm, this.windowWatermarks.get(k)) : undefined;
    const merged = mergeProviderQuota(baseExisting, fresh, now);
    this.entries.set(k, merged);
    if (quotaChanged(existing, merged) || wmChanged) {
      this.store?.save(merged.backend, merged.profile, merged, wm, this.serializeWindowWatermarks(k));
    }
  }

  /**
   * Clears cached & persisted quota observations for a `(backend, profile)` (e.g. after re-login)
   * and advances a persisted invalidation watermark so live runner logs cannot re-inject old limits.
   */
  invalidate(backend: BackendId, profile?: string, at = this.nowFn()): void {
    const k = this.key(backend, profile);
    const existing = this.entries.get(k);
    const cutoff = Math.max(at, existing?.updatedAt ?? 0);
    this.recordWatermark(backend, profile, cutoff, true);
  }

  get(backend: BackendId, profile?: string, now = this.nowFn()): ProviderQuota | undefined {
    const k = this.key(backend, profile);
    const cur = this.entries.get(k);
    if (!cur) return undefined;
    const fresh = expireStaleQuota(cur, now);
    if (!fresh) {
      this.recordWatermark(cur.backend, cur.profile, cur.updatedAt, true);
      return undefined;
    }
    if (fresh !== cur) {
      const wm = this.watermarks.get(k) ?? 0;
      this.recordExpiredWindowDiff(k, cur, fresh, wm);
      this.entries.set(k, fresh);
      this.store?.save(fresh.backend, fresh.profile, fresh, wm, this.serializeWindowWatermarks(k));
    }
    return withQuotaFreshness(fresh, now);
  }

  /**
   * Refreshes Antigravity quota via the provided official CLI reader, honoring the 60s TTL cache
   * and coalescing concurrent calls. Never tight-loop polls.
   */
  async refreshAgy(readFn: () => Promise<ProviderQuota | undefined>, force = false): Promise<ProviderQuota | undefined> {
    const now = this.nowFn();
    if (!force && this.agyLastFetch > 0 && now - this.agyLastFetch < this.agyTtlMs) {
      return this.get('antigravity', undefined, now);
    }
    if (this.agyInFlight) return this.agyInFlight;

    const run = (async () => {
      try {
        const res = await readFn();
        this.agyLastFetch = this.nowFn();
        if (res) this.observe(res);
        else this.get('antigravity'); // Evict if stale.
        return this.get('antigravity');
      } catch {
        this.agyLastFetch = this.nowFn();
        return this.get('antigravity');
      } finally {
        this.agyInFlight = undefined;
      }
    })();

    this.agyInFlight = run;
    return run;
  }

  snapshot(now = this.nowFn()): QuotaSnapshot {
    const providers: ProviderQuota[] = [];
    for (const [k, q] of [...this.entries.entries()]) {
      const fresh = expireStaleQuota(q, now);
      if (!fresh) {
        this.recordWatermark(q.backend, q.profile, q.updatedAt, true);
        continue;
      }
      if (fresh !== q) {
        const wm = this.watermarks.get(k) ?? 0;
        this.recordExpiredWindowDiff(k, q, fresh, wm);
        this.entries.set(k, fresh);
        this.store?.save(fresh.backend, fresh.profile, fresh, wm, this.serializeWindowWatermarks(k));
      }
      providers.push(withQuotaFreshness(fresh, now));
    }

    providers.sort((a, b) => {
      const bo = BACKENDS.indexOf(a.backend) - BACKENDS.indexOf(b.backend);
      if (bo !== 0) return bo;
      return (a.profile ?? '').localeCompare(b.profile ?? '');
    });

    const watermarks: Record<string, number> = {};
    for (const [k, wm] of this.watermarks.entries()) {
      if (wm > 0) watermarks[k] = wm;
    }

    return {
      providers,
      updatedAt: now,
      ...(Object.keys(watermarks).length > 0 ? { watermarks } : {}),
    };
  }
}
