// Pure host-derived triage queue state & ordering engine (zero Solid dependencies).
//
// Invariants (locked by 3-model council):
// - Membership strictly matches `isGloballyActionable(s)` (identical to the left rail's `Needs you`).
// - Reviewable artifacts, mission stall alerts, and untrusted agent prose NEVER enter or reorder this queue.
// - Base ordering: Live requests (oldest `pendingSince` first) > Errors > Holds > Ended-only cleanup,
//   with deterministic `id` tie-breakers (never `lastActivity` shuffling).
// - While the queue is open, `frozenOrder` preserves relative positions and appends new arrivals at the end
//   so an active card never moves under Oskar's thumb.

import type { SessionSummary } from '../../../shared/types.ts';
import { isGloballyActionable } from './sessionTree.ts';
import { Store } from './store.ts';

export type TriageKind = 'live-request' | 'error' | 'hold' | 'ended-request';

export interface TriageEntry {
  session: SessionSummary;
  kind: TriageKind;
  tier: 1 | 2 | 3 | 4;
  /** Timestamp used for oldest-first ordering within a tier. */
  since: number;
}

export interface TriageUiState {
  open: boolean;
  /** Currently focused session id inside the triage deck. */
  activeSessionId?: string;
  /** Frozen session order captured while triage is open; new arrivals append without reordering. */
  frozenOrder: string[];
}

export function classifyTriageSession(
  s: SessionSummary,
): { kind: TriageKind; tier: 1 | 2 | 3 | 4; since: number } | undefined {
  if (!isGloballyActionable(s)) return undefined;
  if ((s.pendingCount ?? 0) > 0) {
    const liveCount = s.pendingLiveCount ?? s.pendingCount ?? 0;
    const since = s.pendingSince ?? s.lastActivity;
    if (liveCount > 0) return { kind: 'live-request', tier: 1, since };
    return { kind: 'ended-request', tier: 4, since };
  }
  if (s.attention === 'error' || Boolean(s.error)) {
    return { kind: 'error', tier: 2, since: s.lastActivity };
  }
  if (s.attention === 'hold' || Boolean(s.agentNote)) {
    return { kind: 'hold', tier: 3, since: s.lastActivity };
  }
  return { kind: 'live-request', tier: 1, since: s.pendingSince ?? s.lastActivity };
}

function compareBaseEntries(a: TriageEntry, b: TriageEntry): number {
  if (a.tier !== b.tier) return a.tier - b.tier;
  if (a.since !== b.since) return a.since - b.since;
  return a.session.id.localeCompare(b.session.id);
}

/**
 * Projects `sessions` into a deterministic triage queue.
 * When `frozenOrder` is provided (queue is open), existing actionable sessions keep their
 * relative positions and any newly actionable sessions append in priority order at the end.
 */
export function buildTriageEntries(
  sessions: readonly SessionSummary[],
  frozenOrder?: readonly string[],
): TriageEntry[] {
  const base: TriageEntry[] = [];
  for (const s of sessions) {
    const cls = classifyTriageSession(s);
    if (!cls) continue;
    base.push({ session: s, ...cls });
  }
  base.sort(compareBaseEntries);

  if (!frozenOrder || frozenOrder.length === 0) return base;

  const byId = new Map(base.map((e) => [e.session.id, e]));
  const ordered: TriageEntry[] = [];
  const seen = new Set<string>();
  for (const id of frozenOrder) {
    const entry = byId.get(id);
    if (entry && !seen.has(id)) {
      ordered.push(entry);
      seen.add(id);
    }
  }
  for (const entry of base) {
    if (!seen.has(entry.session.id)) {
      ordered.push(entry);
      seen.add(entry.session.id);
    }
  }
  return ordered;
}

/** Merges surviving frozen keys with newly arrived entries without moving existing items. */
export function mergeFrozenTriageOrder(
  prevOrder: readonly string[],
  entries: readonly TriageEntry[],
): string[] {
  const next = entries.map((e) => e.session.id);
  if (prevOrder.length === next.length && prevOrder.every((id, idx) => id === next[idx])) {
    return prevOrder as string[];
  }
  return next;
}

/** Returns the adjacent session id in the frozen triage queue, or undefined at the boundary. */
export function stepTriageSessionId(
  entries: readonly TriageEntry[],
  currentId: string | undefined,
  delta: 1 | -1,
): string | undefined {
  if (entries.length === 0) return undefined;
  const idx = currentId ? entries.findIndex((e) => e.session.id === currentId) : -1;
  if (idx < 0) return entries[0]?.session.id;
  const nextIdx = idx + delta;
  if (nextIdx < 0 || nextIdx >= entries.length) return undefined;
  return entries[nextIdx]?.session.id;
}

export const triageStore = new Store<TriageUiState>({
  open: false,
  frozenOrder: [],
});

export function openTriage(sessions?: readonly SessionSummary[], initialSessionId?: string): void {
  const entries = sessions ? buildTriageEntries(sessions) : [];
  const frozenOrder = entries.map((e) => e.session.id);
  const picked =
    initialSessionId && entries.some((e) => e.session.id === initialSessionId)
      ? initialSessionId
      : entries[0]?.session.id;
  triageStore.set({
    open: true,
    activeSessionId: picked,
    frozenOrder,
  });
}

export function closeTriage(): void {
  triageStore.update((cur) => (cur.open ? { open: false, activeSessionId: undefined, frozenOrder: [] } : cur));
}

export function setActiveTriageSession(sessionId: string | undefined): void {
  triageStore.update((cur) => (cur.activeSessionId === sessionId ? cur : { ...cur, activeSessionId: sessionId }));
}

export function syncTriageOrder(sessions: readonly SessionSummary[]): void {
  const cur = triageStore.get();
  if (!cur.open) return;
  const entries = buildTriageEntries(sessions, cur.frozenOrder);
  const nextOrder = mergeFrozenTriageOrder(cur.frozenOrder, entries);
  if (nextOrder !== cur.frozenOrder) {
    triageStore.update((state) => ({ ...state, frozenOrder: nextOrder }));
  }
}

/** Returns the active arming key ONLY when no anchored outcome banner is covering the request. */
export function visibleArmingKey(isAnchored: boolean, activeRequestKey: string): string {
  return isAnchored ? '' : activeRequestKey;
}

/** Formats ALL key/value entries of a pending request's input so triage never hides extra arguments. */
export function formatFullPendingInput(input: Record<string, unknown>): string {
  const entries = Object.entries(input).filter(([, v]) => v !== undefined);
  if (entries.length === 0) return '';
  if (entries.length === 1 && typeof entries[0]![1] === 'string') {
    return entries[0]![1] as string;
  }
  return entries
    .map(([k, v]) => {
      const formatted = typeof v === 'string' ? v : JSON.stringify(v, null, 2);
      return `${k}: ${formatted}`;
    })
    .join('\n');
}
