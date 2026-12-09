// Plain TypeScript store for host-owned Goal Contracts & cross-model Council launches.
// Hydrated via GET /api/sessions/:id/goal and kept live over the shared /api/events SSE stream.

import type { CouncilLaunchResult, CreateGoalRequest, GoalRecord } from '../../../shared/types.ts';
import { post, sessionPath } from '../api.ts';
import { Store } from './store.ts';

export interface GoalsState {
  bySession: Record<string, GoalRecord | null>;
}

export const goalsStore = new Store<GoalsState>({ bySession: {} });

// Per-session monotonic epoch incremented on every SSE event, mutation, or fetch start.
// Prevents a slow earlier GET (including `{ goal: null }`) from erasing a newer SSE/mutation update.
const sessionEpoch = new Map<string, number>();
const nextEpoch = (sid: string): number => {
  const n = (sessionEpoch.get(sid) ?? 0) + 1;
  sessionEpoch.set(sid, n);
  return n;
};

/** Applies a live SSE or HTTP `goal` update with monotonic revision + epoch ordering. */
export function applyGoalEvent(
  ev: { sessionId?: string; goal?: GoalRecord | null },
  opts?: { fetchEpoch?: number },
): void {
  if (!ev?.sessionId) return;
  const sid = ev.sessionId;
  const next = ev.goal ?? null;
  if (opts?.fetchEpoch !== undefined) {
    // Discard stale HTTP hydration responses if any newer SSE event, mutation, or fetch started since.
    if ((sessionEpoch.get(sid) ?? 0) > opts.fetchEpoch) return;
  } else {
    nextEpoch(sid);
  }
  goalsStore.update((cur) => {
    const existing = cur.bySession[sid];
    if (existing && next && existing.id === next.id && next.revision < existing.revision) {
      return cur;
    }
    if (existing && next && next.createdAt < existing.createdAt) {
      return cur;
    }
    if (existing && !next && opts?.fetchEpoch !== undefined && (sessionEpoch.get(sid) ?? 0) > opts.fetchEpoch) {
      return cur;
    }
    return {
      bySession: { ...cur.bySession, [sid]: next },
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
  applyGoalEvent({ sessionId, goal }, { fetchEpoch: epoch });
  return goalsStore.get().bySession[sessionId] ?? null;
}

/** Creates and starts a new bounded Goal Contract on `sessionId` (human-only). */
export async function startSessionGoal(sessionId: string, req: CreateGoalRequest): Promise<GoalRecord> {
  const clientId = req.clientId ?? crypto.randomUUID();
  const data = await post<{ goal: GoalRecord }>(sessionPath(sessionId, 'goal'), { ...req, clientId });
  applyGoalEvent({ sessionId, goal: data.goal });
  return data.goal;
}

export async function pauseSessionGoal(goal: GoalRecord): Promise<GoalRecord> {
  const data = await post<{ goal: GoalRecord }>(`/api/goals/${encodeURIComponent(goal.id)}/pause`, {
    revision: goal.revision,
  });
  applyGoalEvent({ sessionId: goal.sessionId, goal: data.goal });
  return data.goal;
}

export async function resumeSessionGoal(goal: GoalRecord): Promise<GoalRecord> {
  const data = await post<{ goal: GoalRecord }>(`/api/goals/${encodeURIComponent(goal.id)}/resume`, {
    revision: goal.revision,
  });
  applyGoalEvent({ sessionId: goal.sessionId, goal: data.goal });
  return data.goal;
}

export async function stopSessionGoal(goal: GoalRecord): Promise<GoalRecord> {
  const data = await post<{ goal: GoalRecord }>(`/api/goals/${encodeURIComponent(goal.id)}/stop`, {
    revision: goal.revision,
  });
  applyGoalEvent({ sessionId: goal.sessionId, goal: data.goal });
  return data.goal;
}

/** Launches a parallel blind read-only council across the other ready model families. */
export async function launchSessionCouncil(sessionId: string, clientId?: string): Promise<CouncilLaunchResult> {
  return post<CouncilLaunchResult>(sessionPath(sessionId, 'council'), {
    clientId: clientId ?? crypto.randomUUID(),
  });
}
