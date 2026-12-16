// Plain TypeScript store for host-owned Goal Contracts & cross-model Council launches.
// Hydrated via GET /api/sessions/:id/goal and kept live over the shared /api/events SSE stream.

import {
  BACKENDS,
  type BackendId,
  type CouncilLaunchResult,
  type CreateGoalRequest,
  type GoalAuditRecord,
  type GoalCheckRecord,
  type GoalRecord,
  type GoalStatus,
  type GoalVerifyChoice,
  type UpdateGoalRequest,
} from '../../../shared/types.ts';
import { patch, post, sessionPath } from '../api.ts';
import { backendLabel } from '../format.ts';
import { goalAlertFingerprint } from './notify.ts';
import { Store } from './store.ts';

export type GoalVerifyBackend = GoalVerifyChoice;

export interface BlindReviewerOption {
  value: '' | GoalVerifyBackend;
  label: string;
}

/** Fluid blind reviewer options — zero hardcoded model roles. */
export const BLIND_REVIEWER_OPTIONS: readonly BlindReviewerOption[] = [
  { value: '', label: 'Off' },
  { value: 'auto', label: 'Auto' },
  ...BACKENDS.map((id) => ({ value: id, label: backendLabel(id) })),
];

/** Maps a `<select>` value (`'' | 'auto' | BackendId`) to the API `verifyBackend` patch value (`null | GoalVerifyBackend`). */
export function parseBlindReviewerChoice(raw: string): GoalVerifyBackend | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;
  if (trimmed === 'auto') return 'auto';
  if ((BACKENDS as readonly string[]).includes(trimmed)) return trimmed as BackendId;
  return null;
}

/** True when a Goal's contract (blind reviewer / check command) can still be updated live. */
export function canEditGoalContract(status: GoalStatus): boolean {
  return status !== 'met' && status !== 'stopped';
}

/** True when a Goal supports the calm `+5 turns` (`Continue +5`) budget extension action. */
export function canExtendGoalTurns(status: GoalStatus): boolean {
  return status === 'exhausted' || status === 'needs_human' || status === 'paused';
}

export interface GoalCheckReceiptSummary {
  tone: 'passed' | 'failed';
  label: string;
  command: string;
  outputTail?: string;
}

/** Formats a host-executed `GoalCheckRecord` receipt into calm, factual UI copy. */
export function formatGoalCheckReceipt(check: GoalCheckRecord): GoalCheckReceiptSummary {
  const sec = (Math.max(0, check.durationMs) / 1000).toFixed(1);
  const statusText = check.passed ? 'Check passed' : check.timedOut ? 'Check timed out' : 'Check failed';
  const parts = [statusText];
  if (check.exitCode !== null && check.exitCode !== undefined && !check.timedOut) {
    parts.push(`exit ${check.exitCode}`);
  }
  parts.push(`${sec}s`);
  const tail = check.outputTail.trim();
  return {
    tone: check.passed ? 'passed' : 'failed',
    label: parts.join(' · '),
    command: check.command,
    ...(tail ? { outputTail: tail } : {}),
  };
}

/** Returns the most relevant latest audit for a Goal (preferring non-superseded active/settled rounds). */
export function latestGoalAudit(goal: GoalRecord): GoalAuditRecord | undefined {
  if (!goal.audits || goal.audits.length === 0) return undefined;
  for (let i = goal.audits.length - 1; i >= 0; i--) {
    const a = goal.audits[i]!;
    if (a.status !== 'superseded') return a;
  }
  return undefined;
}

export interface GoalAuditSummary {
  tone: 'approved' | 'changes_required' | 'running' | 'failed';
  label: string;
  excerpt?: string;
  auditorSessionId: string;
}

/** Formats the latest `GoalAuditRecord` into calm status + excerpt copy. */
export function formatGoalAuditSummary(audit: GoalAuditRecord): GoalAuditSummary {
  const who = backendLabel(audit.backend);
  const label =
    audit.status === 'approved'
      ? `Approved · ${who}`
      : audit.status === 'changes_required'
        ? `Changes requested · ${who}`
        : audit.status === 'running'
          ? `Auditing · ${who}`
          : `Audit failed · ${who}`;
  const tone: GoalAuditSummary['tone'] =
    audit.status === 'approved'
      ? 'approved'
      : audit.status === 'changes_required'
        ? 'changes_required'
        : audit.status === 'running'
          ? 'running'
          : 'failed';
  const excerpt = audit.verdictExcerpt?.trim();
  return {
    tone,
    label,
    ...(excerpt ? { excerpt } : {}),
    auditorSessionId: audit.auditorSessionId,
  };
}

export interface GoalsState {
  bySession: Record<string, GoalRecord | null>;
  /** True once at least one initial Goal/Flow hydration has completed (gates `goalWatcher` baseline). */
  hydrated: boolean;
  /** Fingerprints of Goals loaded via passive HTTP hydration so historical Goals never trigger false alerts. */
  hydratedFingerprints: Record<string, string>;
}

export function initialGoalsState(): GoalsState {
  return { bySession: {}, hydrated: false, hydratedFingerprints: {} };
}

export const goalsStore = new Store<GoalsState>(initialGoalsState());

// Per-session monotonic epoch incremented on every SSE event, mutation, or fetch start.
// Prevents a slow earlier GET (including `{ goal: null }`) from erasing a newer SSE/mutation update.
const sessionEpoch = new Map<string, number>();
const nextEpoch = (sid: string): number => {
  const n = (sessionEpoch.get(sid) ?? 0) + 1;
  sessionEpoch.set(sid, n);
  return n;
};

/** Marks Goal state as hydrated after initial host Flow/Goal load without firing historical alerts. */
export function markGoalsHydrated(): void {
  goalsStore.update((cur) => (cur.hydrated ? cur : { ...cur, hydrated: true }));
}

/** Applies a live SSE or HTTP `goal` update with monotonic revision + epoch ordering. */
export function applyGoalEvent(
  ev: { sessionId?: string; goal?: GoalRecord | null },
  opts?: { fetchEpoch?: number; source?: 'hydrate' | 'sse' | 'mutation' },
): void {
  if (!ev?.sessionId) return;
  const sid = ev.sessionId;
  const next = ev.goal ?? null;
  const isHydrate = opts?.source === 'hydrate' || opts?.fetchEpoch !== undefined;
  if (opts?.fetchEpoch !== undefined) {
    // Discard stale HTTP hydration responses if any newer SSE event, mutation, or fetch started since.
    if ((sessionEpoch.get(sid) ?? 0) > opts.fetchEpoch) return;
  } else {
    nextEpoch(sid);
  }
  goalsStore.update((cur) => {
    const existing = cur.bySession[sid];
    if (existing && next && existing.id === next.id && next.revision < existing.revision) {
      return isHydrate && !cur.hydrated ? { ...cur, hydrated: true } : cur;
    }
    if (existing && next && next.createdAt < existing.createdAt) {
      return isHydrate && !cur.hydrated ? { ...cur, hydrated: true } : cur;
    }
    if (existing && !next && opts?.fetchEpoch !== undefined && (sessionEpoch.get(sid) ?? 0) > opts.fetchEpoch) {
      return cur;
    }
    const nextFingerprints = { ...cur.hydratedFingerprints };
    if (next) {
      if (isHydrate) {
        nextFingerprints[next.id] = goalAlertFingerprint(next);
      } else {
        delete nextFingerprints[next.id];
      }
    }
    return {
      bySession: { ...cur.bySession, [sid]: next },
      hydrated: cur.hydrated || isHydrate,
      hydratedFingerprints: nextFingerprints,
    };
  });
}

/** Fetches the latest Goal for a session and caches it in `goalsStore` without regressing newer SSE state. */
export async function fetchSessionGoal(sessionId: string): Promise<GoalRecord | null> {
  const epoch = nextEpoch(sessionId);
  const res = await fetch(sessionPath(sessionId, 'goal'), { cache: 'no-store' });
  if (!res.ok) return null;
  const data = (await res.json()) as { goal?: GoalRecord | null };
  const goal = data.goal ?? null;
  applyGoalEvent({ sessionId, goal }, { fetchEpoch: epoch, source: 'hydrate' });
  return goalsStore.get().bySession[sessionId] ?? null;
}

/** Creates and starts a new bounded Goal Contract on `sessionId` (human-only). */
export async function startSessionGoal(sessionId: string, req: CreateGoalRequest): Promise<GoalRecord> {
  const clientId = req.clientId ?? crypto.randomUUID();
  const data = await post<{ goal: GoalRecord }>(sessionPath(sessionId, 'goal'), { ...req, clientId });
  applyGoalEvent({ sessionId, goal: data.goal }, { source: 'mutation' });
  return data.goal;
}

/** Patches a Goal live via `PATCH /api/goals/:id` (blind reviewer swap, check command update, or `+addTurns`). */
export async function updateGoal(goalId: string, req: UpdateGoalRequest): Promise<GoalRecord> {
  const data = await patch<{ goal: GoalRecord }>(`/api/goals/${encodeURIComponent(goalId)}`, req);
  applyGoalEvent({ sessionId: data.goal.sessionId, goal: data.goal }, { source: 'mutation' });
  return data.goal;
}

export async function pauseSessionGoal(goal: GoalRecord): Promise<GoalRecord> {
  const data = await post<{ goal: GoalRecord }>(`/api/goals/${encodeURIComponent(goal.id)}/pause`, {
    revision: goal.revision,
  });
  applyGoalEvent({ sessionId: goal.sessionId, goal: data.goal }, { source: 'mutation' });
  return data.goal;
}

export async function resumeGoalById(goalId: string, revision?: number): Promise<GoalRecord> {
  const data = await post<{ goal: GoalRecord }>(
    `/api/goals/${encodeURIComponent(goalId)}/resume`,
    revision !== undefined ? { revision } : {},
  );
  applyGoalEvent({ sessionId: data.goal.sessionId, goal: data.goal }, { source: 'mutation' });
  return data.goal;
}

export async function resumeSessionGoal(goal: GoalRecord): Promise<GoalRecord> {
  return resumeGoalById(goal.id, goal.revision);
}

export async function stopGoalById(goalId: string, revision?: number): Promise<GoalRecord> {
  const data = await post<{ goal: GoalRecord }>(
    `/api/goals/${encodeURIComponent(goalId)}/stop`,
    revision !== undefined ? { revision } : {},
  );
  applyGoalEvent({ sessionId: data.goal.sessionId, goal: data.goal }, { source: 'mutation' });
  return data.goal;
}

export async function stopSessionGoal(goal: GoalRecord): Promise<GoalRecord> {
  return stopGoalById(goal.id, goal.revision);
}

/** Launches a parallel blind read-only council across the other ready model families. */
export async function launchSessionCouncil(sessionId: string, clientId?: string): Promise<CouncilLaunchResult> {
  return post<CouncilLaunchResult>(sessionPath(sessionId, 'council'), {
    clientId: clientId ?? crypto.randomUUID(),
  });
}
