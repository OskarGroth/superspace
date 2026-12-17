// Pure quota-aware target ranking shared across ContinueElsewhere, ThreadSwitchPopover, and NewSession.
// Zero Solid imports so every rule is deterministically unit-testable.

import {
  BACKENDS,
  type BackendId,
  type BackendOption,
  type ProfileOption,
  type ProviderQuota,
  type ProviderSegment,
  type QuotaSnapshot,
} from '../../../shared/types.ts';
import { MAIN_PROFILE, normalizeProfile, quotaKey } from '../../../shared/profiles.ts';
import { formatQuotaAge, formatResetIn, quotaFor, quotaProviderName } from './quota.ts';

/**
 * Target readiness tiers (lower is better):
 * 0: ready & fresh `ok`
 * 1: ready & `unknown` or `stale`
 * 2: ready & fresh `warning`
 * 3: ready & unexpired `limited`
 * 4: not signed in / unready
 */
export type CarryTier = 0 | 1 | 2 | 3 | 4;

export interface RankedCarryTarget {
  key: string;
  backend: BackendId;
  /** Canonical normalized profile (`undefined` for main / non-Claude). */
  profile?: string;
  /** UI profile name (`'main'` for default Claude profile). */
  profileName: string;
  label: string;
  ready: boolean;
  reason?: string;
  tier: CarryTier;
  reusesSegment: boolean;
  quota?: ProviderQuota;
  /** Quiet tertiary headroom string (`"82% left"`, `"Limited"`, or `""` when unknown). */
  headroomText: string;
  /** Relative reset string (`"resets in 1h 20m"`), if known. */
  resetText: string;
  /** Tooltip detail showing observation age / window summary. */
  detailTitle?: string;
  stale: boolean;
}

export interface RankCarryTargetsInput {
  backends: readonly BackendOption[];
  profiles: readonly ProfileOption[];
  codexProfiles?: readonly ProfileOption[];
  snapshot: QuotaSnapshot | null | undefined;
  segments?: readonly ProviderSegment[];
  excludeBackend?: BackendId;
  excludeProfile?: string | null;
  now?: number;
}

/** True for backends that support isolated named profiles in Superspace UI (`claude` and `codex`; never `antigravity`). */
export function supportsNamedProfiles(backend: BackendId): boolean {
  return backend === 'claude' || backend === 'codex';
}

/**
 * Resolves the preferred signed-in profile for launching a handoff or second-opinion on `backend`:
 * prefers `main` (`undefined`) when signed in, otherwise returns the first signed-in named profile
 * (e.g. `'work'`) so secondary-only Claude or Codex setups never target a logged-out `main` profile.
 */
export function preferredReadyProfile(
  backend: BackendId,
  claudeProfiles: readonly ProfileOption[],
  codexProfiles: readonly ProfileOption[] = [],
): string | undefined {
  if (!supportsNamedProfiles(backend)) return undefined;
  const list = backend === 'codex' ? codexProfiles : claudeProfiles;
  if (!list.length) return undefined;
  if (list.some((p) => p.name === MAIN_PROFILE && p.ready)) return undefined;
  const readyNamed = list.find((p) => p.ready && p.name !== MAIN_PROFILE);
  return readyNamed?.name;
}

function tierOf(ready: boolean, q: ProviderQuota | undefined): CarryTier {
  if (!ready) return 4;
  if (!q || q.status === 'unknown') return 1;
  if (q.status === 'limited') return 3;
  if (q.stale) return 1;
  if (q.status === 'warning') return 2;
  return 0;
}

function headroomLabel(q: ProviderQuota | undefined): string {
  if (!q || q.status === 'unknown') return '';
  if (q.status === 'limited') return 'Limited';
  if (q.remainingPercent !== undefined) return `${q.remainingPercent}% left`;
  if (q.status === 'warning') return 'Low';
  return '';
}

function detailTooltip(label: string, q: ProviderQuota | undefined, resetText: string, now: number): string | undefined {
  if (!q) return undefined;
  const parts = [label];
  if (q.status === 'limited') parts.push('usage limit reached');
  else if (q.remainingPercent !== undefined) parts.push(`${q.remainingPercent}% left`);
  if (resetText) parts.push(resetText);
  if (q.stale) {
    const age = formatQuotaAge(q.updatedAt, now);
    if (age) parts.push(`observed ${age}`);
  }
  return parts.join(' · ');
}

function labelForTarget(backend: BackendId, profileName: string, multipleProfiles: boolean): string {
  if (backend === 'claude' || backend === 'codex') {
    const base = backend === 'claude' ? 'Claude' : 'Codex';
    if (profileName !== MAIN_PROFILE) return `${base} · ${profileName}`;
    return multipleProfiles ? `${base} · Default` : base;
  }
  return quotaProviderName(backend);
}

/**
 * Produces a deterministically ranked list of concrete `(backend, profile)` targets
 * ordered by readiness tier, segment continuity (delta reuse), headroom, reset timing, and BACKENDS order.
 */
export function rankCarryTargets(input: RankCarryTargetsInput): RankedCarryTarget[] {
  const now = input.now ?? Date.now();
  const excludeNorm = input.excludeBackend ? normalizeProfile(input.excludeBackend, input.excludeProfile) : undefined;
  const claudeProfiles: readonly ProfileOption[] =
    input.profiles.length > 0
      ? input.profiles
      : (() => {
          const cb = input.backends.find((b) => b.id === 'claude');
          return cb ? [{ name: MAIN_PROFILE, ready: cb.ready, reason: cb.reason, login: cb.login }] : [];
        })();
  const codexProfiles: readonly ProfileOption[] =
    input.codexProfiles && input.codexProfiles.length > 0
      ? input.codexProfiles
      : (() => {
          const xb = input.backends.find((b) => b.id === 'codex');
          return xb ? [{ name: MAIN_PROFILE, ready: xb.ready, reason: xb.reason, login: xb.login }] : [];
        })();
  const multipleClaude = claudeProfiles.length > 1;
  const multipleCodex = codexProfiles.length > 1;

  const hasSegment = (backend: BackendId, profile: string | undefined): boolean => {
    if (!input.segments?.length) return false;
    return input.segments.some(
      (s) => s.backend === backend && normalizeProfile(s.backend, s.profile) === profile,
    );
  };

  const candidates: RankedCarryTarget[] = [];

  const pushProfileTargets = (
    backend: 'claude' | 'codex',
    list: readonly ProfileOption[],
    multiple: boolean,
  ) => {
    for (const p of list) {
      const norm = normalizeProfile(backend, p.name);
      if (input.excludeBackend === backend && norm === excludeNorm) continue;
      const q = quotaFor(input.snapshot, backend, norm, now);
      const tier = tierOf(p.ready, q);
      const label = labelForTarget(backend, p.name, multiple);
      const resetText = formatResetIn(q?.resetsAt, now);
      candidates.push({
        key: quotaKey(backend, norm),
        backend,
        ...(norm ? { profile: norm } : {}),
        profileName: p.name,
        label,
        ready: p.ready,
        ...(p.reason ? { reason: p.reason } : {}),
        tier,
        reusesSegment: hasSegment(backend, norm),
        ...(q ? { quota: q } : {}),
        headroomText: headroomLabel(q),
        resetText,
        detailTitle: detailTooltip(label, q, resetText, now),
        stale: Boolean(q?.stale),
      });
    }
  };

  // Concrete Claude & Codex profile targets
  pushProfileTargets('claude', claudeProfiles, multipleClaude);
  pushProfileTargets('codex', codexProfiles, multipleCodex);

  // Single-profile backends (Antigravity)
  for (const b of input.backends) {
    if (b.id === 'claude' || b.id === 'codex') continue;
    if (input.excludeBackend === b.id) continue;
    const q = quotaFor(input.snapshot, b.id, undefined, now);
    const tier = tierOf(b.ready, q);
    const label = labelForTarget(b.id, MAIN_PROFILE, false);
    const resetText = formatResetIn(q?.resetsAt, now);
    candidates.push({
      key: quotaKey(b.id, undefined),
      backend: b.id,
      profileName: MAIN_PROFILE,
      label,
      ready: b.ready,
      ...(b.reason ? { reason: b.reason } : {}),
      tier,
      reusesSegment: hasSegment(b.id, undefined),
      ...(q ? { quota: q } : {}),
      headroomText: headroomLabel(q),
      resetText,
      detailTitle: detailTooltip(label, q, resetText, now),
      stale: Boolean(q?.stale),
    });
  }

  candidates.sort((a, b) => {
    if (a.tier !== b.tier) return a.tier - b.tier;
    if (a.reusesSegment !== b.reusesSegment) return a.reusesSegment ? -1 : 1;
    // Higher headroom first for ok / warning tiers
    if (a.tier === 0 || a.tier === 2) {
      const pa = a.quota?.remainingPercent ?? -1;
      const pb = b.quota?.remainingPercent ?? -1;
      if (pa !== pb) return pb - pa;
    }
    // Earliest reset first for limited targets
    if (a.tier === 3) {
      const ra = a.quota?.resetsAt ?? Number.POSITIVE_INFINITY;
      const rb = b.quota?.resetsAt ?? Number.POSITIVE_INFINITY;
      if (ra !== rb) return ra - rb;
    }
    const bo = BACKENDS.indexOf(a.backend) - BACKENDS.indexOf(b.backend);
    if (bo !== 0) return bo;
    if (a.profileName === MAIN_PROFILE && b.profileName !== MAIN_PROFILE) return -1;
    if (b.profileName === MAIN_PROFILE && a.profileName !== MAIN_PROFILE) return 1;
    return a.profileName.localeCompare(b.profileName);
  });

  return candidates;
}

export type CarryReason = 'limit' | 'host-limited' | 'warning';

export interface ContinueSelection {
  /** Top eligible targets to surface (primary button + at most one secondary link). */
  eligible: RankedCarryTarget[];
  /** True when ready alternatives exist, but every one of them is currently limited. */
  allLimited: boolean;
  /** Earliest-resetting limited target when `allLimited` is true. */
  earliestReset?: RankedCarryTarget;
}

/**
 * Selects safe, non-ping-ponging carry-over targets for the inline composer banner.
 * - On `limit` / `host-limited`: only tiers 0–1 (ready ok, or ready unknown/stale).
 * - On `warning`: tier 0, tier 1, or tier 2 with strictly higher headroom than the source.
 */
export function selectContinueCandidates(
  ranked: readonly RankedCarryTarget[],
  sourceQuota: ProviderQuota | undefined,
  reason: CarryReason,
): ContinueSelection {
  const ready = ranked.filter((t) => t.ready);
  const srcPct = sourceQuota?.remainingPercent;

  const eligible = ready.filter((t) => {
    if (t.tier === 0 || t.tier === 1) return true;
    if (reason === 'warning' && t.tier === 2) {
      if (srcPct !== undefined && t.quota?.remainingPercent !== undefined) {
        return t.quota.remainingPercent > srcPct;
      }
      return false;
    }
    return false;
  });

  if (eligible.length > 0) {
    return { eligible, allLimited: false };
  }

  if (ready.length > 0 && ready.every((t) => t.tier === 3)) {
    let earliestReset: RankedCarryTarget | undefined;
    for (const t of ready) {
      if (t.quota?.resetsAt === undefined) continue;
      if (!earliestReset || t.quota.resetsAt < (earliestReset.quota?.resetsAt ?? Infinity)) {
        earliestReset = t;
      }
    }
    return {
      eligible: [],
      allLimited: true,
      earliestReset: earliestReset ?? ready.find((t) => t.resetText) ?? ready[0],
    };
  }

  return { eligible: [], allLimited: false };
}
