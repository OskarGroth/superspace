// Plain-TypeScript Scheduled Routines store & calm presentation formatters.
// Zero Solid dependencies — components read via `fromStore(routinesStore)` and derive with `createMemo`.

import type {
  CreateRoutineRequest,
  ParseRoutineScheduleResult,
  RoutineRecord,
  RoutineRunRecord,
  RoutineRunStatus,
  UpdateRoutineRequest,
} from '../../../shared/types.ts';
import {
  ApiError,
  fetchRoutineRunsApi,
  fetchRoutinesApi,
  parseRoutineScheduleApi,
  patchRoutineApi,
  postArchiveRoutineApi,
  postRoutineApi,
  postRunRoutineApi,
} from '../api.ts';
import { Store } from './store.ts';

export interface RoutinePreset {
  label: string;
  scheduleText: string;
}

export const ROUTINE_QUICK_PRESETS: readonly RoutinePreset[] = [
  { label: 'Weekdays 9:00', scheduleText: 'every weekday at 9' },
  { label: 'Nightly 2:00', scheduleText: 'every night at 2am' },
  { label: 'Every 4h', scheduleText: 'every 4 hours' },
];

export type RoutineIndicatorTone = 'emerald' | 'amber' | 'rose' | 'neutral' | 'working';

export interface RoutineStatusPresentation {
  label: string;
  tone: RoutineIndicatorTone;
  isDraft: boolean;
}

export interface RoutinesState {
  routines: RoutineRecord[];
  recentRuns: Record<string, RoutineRunRecord[]>;
  expandedRuns: Record<string, RoutineRunRecord[]>;
  /** Stable map of expanded routine history drawers keyed by `routine.id` (survives SSE refreshes). */
  expandedIds: Record<string, boolean>;
  /** Last Space filter used for `/api/routines` so 409 conflict & SSE refreshes preserve Space scoping. */
  lastSpaceId?: string;
  loaded: boolean;
  loading: boolean;
  error: string | null;
  composerOpen: boolean;
  editingId: string | null;
  busyIds: Record<string, boolean>;
}

export function initialRoutinesState(): RoutinesState {
  return {
    routines: [],
    recentRuns: {},
    expandedRuns: {},
    expandedIds: {},
    loaded: false,
    loading: false,
    error: null,
    composerOpen: false,
    editingId: null,
    busyIds: {},
  };
}

export const routinesStore = new Store<RoutinesState>(initialRoutinesState());

let refreshSeq = 0;
const runsFetchSeq = new Map<string, number>();

function bumpRunsFetchSeq(routineId: string): number {
  const next = (runsFetchSeq.get(routineId) ?? 0) + 1;
  runsFetchSeq.set(routineId, next);
  return next;
}

function setBusy(id: string, busy: boolean): void {
  routinesStore.update((s) => {
    const next = { ...s.busyIds };
    if (busy) next[id] = true;
    else delete next[id];
    return { ...s, busyIds: next };
  });
}

function upsertRoutineInList(list: RoutineRecord[], updated: RoutineRecord): RoutineRecord[] {
  if (updated.archivedAt != null) {
    return list.filter((r) => r.id !== updated.id);
  }
  const idx = list.findIndex((r) => r.id === updated.id);
  const next = idx >= 0 ? list.map((r, i) => (i === idx ? updated : r)) : [updated, ...list];
  return next.sort((a, b) => Number(b.enabled) - Number(a.enabled) || b.updatedAt - a.updatedAt);
}

/** Merges fresher `recentRuns` entries into an existing expanded run list without losing older history. */
export function mergeFreshRunsIntoExpanded(
  existing: RoutineRunRecord[] | undefined,
  freshRecent: RoutineRunRecord[] | undefined,
): RoutineRunRecord[] | undefined {
  if (!existing) return undefined;
  if (!freshRecent || freshRecent.length === 0) return existing;
  const byId = new Map<string, RoutineRunRecord>();
  for (const run of existing) byId.set(run.id, run);
  for (const run of freshRecent) byId.set(run.id, run);
  return [...byId.values()].sort((a, b) => b.startedAt - a.startedAt).slice(0, 20);
}

/** Fetches all active routines and their recent runs (`GET /api/routines`), preserving Space filter and merging fresh runs into expanded history. */
export async function refreshRoutines(opts?: { includeArchived?: boolean; space?: string }): Promise<void> {
  const seq = ++refreshSeq;
  const effectiveSpace = opts?.space !== undefined ? opts.space : routinesStore.get().lastSpaceId;
  routinesStore.update((s) => ({
    ...s,
    ...(opts?.space !== undefined ? { lastSpaceId: opts.space } : {}),
    loading: true,
    error: null,
  }));
  try {
    const data = await fetchRoutinesApi({
      ...(opts?.includeArchived ? { includeArchived: true } : {}),
      ...(effectiveSpace ? { space: effectiveSpace } : {}),
    });
    if (seq !== refreshSeq) return;
    const expandedToRefresh: string[] = [];
    routinesStore.update((s) => {
      const nextExpandedRuns: Record<string, RoutineRunRecord[]> = {};
      for (const r of data.routines) {
        bumpRunsFetchSeq(r.id);
        const merged = mergeFreshRunsIntoExpanded(s.expandedRuns[r.id], data.recentRuns[r.id]);
        if (merged) nextExpandedRuns[r.id] = merged;
        if (s.expandedIds[r.id]) expandedToRefresh.push(r.id);
      }
      return {
        ...s,
        routines: data.routines,
        recentRuns: data.recentRuns,
        expandedRuns: nextExpandedRuns,
        loaded: true,
        loading: false,
        error: null,
      };
    });
    // Also refresh full 20-item history for any currently expanded routine rows so nothing stays stale.
    for (const rid of expandedToRefresh) {
      void loadRoutineRuns(rid, 20).catch(() => {});
    }
  } catch (err) {
    if (seq !== refreshSeq) return;
    routinesStore.update((s) => ({
      ...s,
      loading: false,
      error: err instanceof Error ? err.message : 'Could not load routines.',
    }));
  }
}

/** Parses natural-language or cron schedule text via the host (`POST /api/routines/parse-schedule`). */
export async function parseRoutineSchedulePreview(text: string): Promise<ParseRoutineScheduleResult> {
  return parseRoutineScheduleApi(text);
}

/** Creates a new Routine (`POST /api/routines`) and updates local store immediately. */
export async function createRoutine(req: CreateRoutineRequest): Promise<RoutineRecord> {
  const { routine } = await postRoutineApi(req);
  routinesStore.update((s) => ({
    ...s,
    routines: upsertRoutineInList(s.routines, routine),
    recentRuns: { ...s.recentRuns, [routine.id]: s.recentRuns[routine.id] ?? [] },
    composerOpen: false,
    error: null,
  }));
  return routine;
}

/** Updates a Routine (`PATCH /api/routines/:id`), refreshing cleanly with preserved Space filter on 409 revision conflict. */
export async function updateRoutine(id: string, patch: UpdateRoutineRequest): Promise<RoutineRecord> {
  setBusy(id, true);
  try {
    const { routine } = await patchRoutineApi(id, patch);
    routinesStore.update((s) => ({
      ...s,
      routines: upsertRoutineInList(s.routines, routine),
      editingId: s.editingId === id ? null : s.editingId,
      error: null,
    }));
    return routine;
  } catch (err) {
    if (err instanceof ApiError && err.status === 409) {
      void refreshRoutines({ space: routinesStore.get().lastSpaceId });
    }
    throw err;
  } finally {
    setBusy(id, false);
  }
}

/** Toggles enabled/paused state for a routine using its latest revision. */
export async function toggleRoutineEnabled(routine: RoutineRecord): Promise<RoutineRecord> {
  return updateRoutine(routine.id, {
    enabled: !routine.enabled,
    expectedRevision: routine.revision,
  });
}

/** Triggers an immediate manual run (`POST /api/routines/:id/run`). */
export async function runRoutineNow(
  id: string,
  opts?: { ignoreQuotaPace?: boolean },
): Promise<{ routine: RoutineRecord; run: RoutineRunRecord }> {
  setBusy(id, true);
  try {
    const res = await postRunRoutineApi(id, opts);
    bumpRunsFetchSeq(id);
    routinesStore.update((s) => {
      const prevRecent = s.recentRuns[id] ?? [];
      const nextRecent = [res.run, ...prevRecent.filter((r) => r.id !== res.run.id)].slice(0, 5);
      const prevExpanded = s.expandedRuns[id];
      return {
        ...s,
        routines: upsertRoutineInList(s.routines, res.routine),
        recentRuns: { ...s.recentRuns, [id]: nextRecent },
        ...(prevExpanded
          ? {
              expandedRuns: {
                ...s.expandedRuns,
                [id]: [res.run, ...prevExpanded.filter((r) => r.id !== res.run.id)].slice(0, 20),
              },
            }
          : {}),
        error: null,
      };
    });
    return res;
  } finally {
    setBusy(id, false);
  }
}

/** Archives a Routine cleanly without deleting history (`POST /api/routines/:id/archive`). */
export async function archiveRoutine(routine: RoutineRecord): Promise<RoutineRecord> {
  setBusy(routine.id, true);
  try {
    const { routine: archived } = await postArchiveRoutineApi(routine.id, {
      expectedRevision: routine.revision,
    });
    bumpRunsFetchSeq(archived.id);
    routinesStore.update((s) => {
      const nextExpandedIds = { ...s.expandedIds };
      delete nextExpandedIds[archived.id];
      const nextExpandedRuns = { ...s.expandedRuns };
      delete nextExpandedRuns[archived.id];
      return {
        ...s,
        routines: s.routines.filter((r) => r.id !== archived.id),
        expandedIds: nextExpandedIds,
        expandedRuns: nextExpandedRuns,
        editingId: s.editingId === archived.id ? null : s.editingId,
        error: null,
      };
    });
    return archived;
  } catch (err) {
    if (err instanceof ApiError && err.status === 409) {
      void refreshRoutines({ space: routinesStore.get().lastSpaceId });
    }
    throw err;
  } finally {
    setBusy(routine.id, false);
  }
}

/** Loads up to 20 historical runs for an expanded Routine (`GET /api/routines/:id/runs`), discarding out-of-order stale responses. */
export async function loadRoutineRuns(routineId: string, limit = 20): Promise<RoutineRunRecord[]> {
  const seq = bumpRunsFetchSeq(routineId);
  const { runs } = await fetchRoutineRunsApi(routineId, limit);
  if (runsFetchSeq.get(routineId) !== seq) {
    return routinesStore.get().expandedRuns[routineId] ?? runs;
  }
  routinesStore.update((s) => ({
    ...s,
    expandedRuns: { ...s.expandedRuns, [routineId]: runs },
    recentRuns: { ...s.recentRuns, [routineId]: runs.slice(0, 5) },
  }));
  return runs;
}

export function setRoutineExpanded(routineId: string, expanded: boolean): void {
  routinesStore.update((s) => {
    const next = { ...s.expandedIds };
    if (expanded) next[routineId] = true;
    else delete next[routineId];
    return { ...s, expandedIds: next };
  });
}

export function setRoutineComposerOpen(open: boolean): void {
  routinesStore.update((s) => ({
    ...s,
    composerOpen: open,
    ...(open ? { editingId: null } : {}),
  }));
}

export function toggleRoutineComposerOpen(): void {
  const cur = routinesStore.get().composerOpen;
  setRoutineComposerOpen(!cur);
}

export function setEditingRoutineId(id: string | null): void {
  routinesStore.update((s) => ({
    ...s,
    editingId: id,
    ...(id !== null ? { composerOpen: false } : {}),
  }));
}

// ---- Calm Formatting Helpers ------------------------------------------------------------

export function formatRunStatusLabel(status: RoutineRunStatus): string {
  switch (status) {
    case 'running':
      return 'Running…';
    case 'completed_quiet':
      return 'Quiet';
    case 'surfaced':
      return 'Surfaced';
    case 'needs_human':
      return 'Needs you';
    case 'failed':
      return 'Failed';
    case 'deferred_quota':
      return 'Deferred · quota tight';
    case 'skipped_overlap':
      return 'Skipped · busy';
    case 'cancelled':
      return 'Cancelled';
  }
}

export function runStatusTone(status: RoutineRunStatus): RoutineIndicatorTone {
  switch (status) {
    case 'running':
      return 'working';
    case 'completed_quiet':
    case 'surfaced':
      return 'emerald';
    case 'needs_human':
    case 'deferred_quota':
      return 'amber';
    case 'failed':
      return 'rose';
    case 'skipped_overlap':
    case 'cancelled':
      return 'neutral';
  }
}

/** Derives concise calm status copy and semantic dot tone for a Routine row. */
export function describeRoutineStatus(routine: RoutineRecord): RoutineStatusPresentation {
  const isDraft = Boolean(routine.draftedBy && !routine.enabled);
  if (routine.lastRunStatus === 'running') {
    return { label: 'Running…', tone: 'working', isDraft };
  }
  if (isDraft) {
    return { label: 'Draft · Enable', tone: 'amber', isDraft: true };
  }
  if (routine.lastRunStatus) {
    return {
      label: formatRunStatusLabel(routine.lastRunStatus),
      tone: runStatusTone(routine.lastRunStatus),
      isDraft: false,
    };
  }
  return {
    label: routine.enabled ? 'Scheduled' : 'Paused',
    tone: 'neutral',
    isDraft: false,
  };
}

/** Formats an upcoming `nextRunAt` epoch ms relative to `now` into calm concise copy. */
export function formatNextRunTime(nextRunAt: number | undefined, now: number): string {
  if (!nextRunAt || !Number.isFinite(nextRunAt)) return 'Paused';
  const diffMs = nextRunAt - now;
  if (diffMs <= 60_000) return 'Next <1m';
  const diffMins = Math.round(diffMs / 60_000);
  if (diffMins < 60) return `Next in ${diffMins}m`;
  const target = new Date(nextRunAt);
  const current = new Date(now);
  const hm = `${String(target.getHours()).padStart(2, '0')}:${String(target.getMinutes()).padStart(2, '0')}`;
  const sameDay =
    target.getFullYear() === current.getFullYear() &&
    target.getMonth() === current.getMonth() &&
    target.getDate() === current.getDate();
  if (sameDay) return `Today ${hm}`;
  const tomorrow = new Date(current.getFullYear(), current.getMonth(), current.getDate() + 1);
  const isTomorrow =
    target.getFullYear() === tomorrow.getFullYear() &&
    target.getMonth() === tomorrow.getMonth() &&
    target.getDate() === tomorrow.getDate();
  if (isTomorrow) return `Tomorrow ${hm}`;
  const weekday = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'][target.getDay()] ?? '';
  return `${weekday} ${hm}`;
}

export function basenameOfPath(path: string): string {
  const trimmed = path.replace(/\/+$/, '');
  const idx = trimmed.lastIndexOf('/');
  return idx >= 0 ? trimmed.slice(idx + 1) || trimmed : trimmed;
}
