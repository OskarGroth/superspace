// Plain-TypeScript Work Ledger state store, pure grouping/selection helpers, and API actions.
// Zero Solid dependencies — components read through `fromStore(workStore)` and derive with `createMemo`.
//
// Invariants:
// - Selection & keyboard stepping track stable `FlowWorkItem.id` (NEVER list index).
// - Every mutating API call attaches a stable `operationId` (or `clientId` for Goal launches) and `expectedRevision`.
// - HTTP 409 stale-revision responses automatically refresh `/api/flow` and `/api/work` so UI never drifts from host truth.
// - Running background work items collapse cleanly by default (`collapseRunningWork`).

import type {
  FlowProofRef,
  FlowUnlinkedSession,
  FlowWorkDerivedState,
  FlowWorkItem,
  FlowWorkProof,
} from '../../../shared/types.ts';
import {
  ApiError,
  fetchWorkItemsApi,
  patchWorkItem,
  postArchiveWorkItem,
  postPromoteSessionToWork,
  postWorkItem,
  postWorkItemGoal,
  type CreateWorkItemRequest,
  type CreateWorkItemResponse,
  type FetchWorkItemsOptions,
  type LaunchWorkGoalRequest,
  type LaunchWorkGoalResponse,
  type PromoteSessionRequest,
  type UpdateWorkItemPatch,
  type WorkItemMutationResponse,
  type WorkListResponse,
} from '../api.ts';
import { openFlow, refreshFlow } from './flow.ts';
import { pairingGeneration, unpaired } from './key.ts';
import { Store } from './store.ts';

export type WorkGroupBy = 'status' | 'project';

export type WorkStatusBucketKey = 'needs_you' | 'review' | 'blocked' | 'active' | 'pending' | 'done';

export interface WorkGroup {
  key: string;
  label: string;
  tone: 'amber' | 'neutral';
  items: FlowWorkItem[];
}

export interface CollapsedRunningWork {
  main: FlowWorkItem[];
  running: FlowWorkItem[];
  runningCount: number;
}

export interface GroupedWorkResult {
  groups: WorkGroup[];
  runningItems: FlowWorkItem[];
  runningCount: number;
}

export interface WorkTrailingSignal {
  label: string;
  tone: 'amber' | 'verified' | 'muted';
}

export interface WorkDetailActions {
  canLandToBranch: boolean;
  canRunAsGoal: boolean;
  canMarkDone: boolean;
  canReopen: boolean;
  canSnooze: boolean;
  canUnsnooze: boolean;
  canArchive: boolean;
  canResumeGoal: boolean;
  canContinueGoal5: boolean;
  canOpenThread: boolean;
  showBlockersSection: boolean;
}

export interface WorkState {
  groupBy: WorkGroupBy;
  showDone: boolean;
  /** Collapsed by default so background agents stay calm and out of the way. */
  runningExpanded: boolean;
  /** Collapsed by default for unlinked casual sessions footer. */
  unlinkedExpanded: boolean;
  /** Stable `FlowWorkItem.id` focused by J/K keyboard cursor (never list index). */
  selectedWorkId: string | null;
  /** Stable `FlowWorkItem.id` currently open in `WorkDetail`, or `null` for list view. */
  openWorkId: string | null;
  /** Latest explicit `GET /api/work` response (used when `showDone` is toggled or explicitly fetched). */
  workItems: FlowWorkItem[] | null;
  unlinkedActiveSessions: FlowUnlinkedSession[] | null;
  runningWorkCount: number | null;
  loading: boolean;
  busyByWorkId: Record<string, boolean>;
  error: string | null;
  staleNotice: string | null;
}

export function initialWorkState(): WorkState {
  return {
    groupBy: 'status',
    showDone: false,
    runningExpanded: false,
    unlinkedExpanded: false,
    selectedWorkId: null,
    openWorkId: null,
    workItems: null,
    unlinkedActiveSessions: null,
    runningWorkCount: null,
    loading: false,
    busyByWorkId: {},
    error: null,
    staleNotice: null,
  };
}

export function makeWorkOperationId(prefix = 'work-op'): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return `${prefix}-${crypto.randomUUID()}`;
  }
  return `${prefix}-${Date.now()}-${Math.random().toString(36).slice(2, 10)}`;
}

// ---- Pure Grouping, Filtering, Selection & Action Helpers ------------------------------

function isTerminalWorkStatus(item: FlowWorkItem): boolean {
  return item.status === 'done' || item.status === 'canceled';
}

function filterWorkTree(items: readonly FlowWorkItem[], showDone: boolean): FlowWorkItem[] {
  const out: FlowWorkItem[] = [];
  for (const item of items) {
    if (item.archivedAt != null) continue;
    if (!showDone && isTerminalWorkStatus(item)) continue;
    const subItems = item.subItems.filter(
      (sub) => sub.archivedAt == null && (showDone || !isTerminalWorkStatus(sub)),
    );
    out.push(subItems.length === item.subItems.length ? item : { ...item, subItems });
  }
  return out;
}

/** True when a work item is quietly running in the background (working, zero runtime needs-you, non-terminal). */
export function isBackgroundRunningWork(item: FlowWorkItem): boolean {
  if (isTerminalWorkStatus(item) || item.archivedAt != null) return false;
  if (item.needsYouCount > 0 || item.derivedState === 'needs_you') return false;
  return item.derivedState === 'working';
}

/**
 * Separates quietly running background work items into a dedicated collapsible band so the
 * main Work list stays calm and focused on decisions, reviews, blockers, and queued work.
 */
export function collapseRunningWork(items: readonly FlowWorkItem[]): CollapsedRunningWork {
  const main: FlowWorkItem[] = [];
  const running: FlowWorkItem[] = [];
  for (const item of items) {
    if (isBackgroundRunningWork(item)) {
      running.push(item);
    } else {
      main.push(item);
    }
  }
  return {
    main,
    running,
    runningCount: running.length,
  };
}

const STATUS_GROUP_META: ReadonlyArray<{
  key: WorkStatusBucketKey;
  label: string;
  tone: 'amber' | 'neutral';
}> = [
  { key: 'needs_you', label: 'Needs you', tone: 'amber' },
  { key: 'review', label: 'Ready for review', tone: 'neutral' },
  { key: 'blocked', label: 'Blocked', tone: 'amber' },
  { key: 'active', label: 'In progress', tone: 'neutral' },
  { key: 'pending', label: 'Pending', tone: 'neutral' },
  { key: 'done', label: 'Done', tone: 'neutral' },
];

function bucketForDerivedState(state: FlowWorkDerivedState): WorkStatusBucketKey {
  switch (state) {
    case 'needs_you':
      return 'needs_you';
    case 'review':
      return 'review';
    case 'blocked':
      return 'blocked';
    case 'working':
    case 'active':
      return 'active';
    case 'pending':
      return 'pending';
    case 'done':
    case 'canceled':
      return 'done';
  }
}

/**
 * Groups `FlowWorkItem[]` by `status` or `project`, optionally collapsing quietly running items
 * into `runningItems` and hiding terminal (`done`/`canceled`) items unless `showDone` is true.
 */
export function groupWorkItems(
  items: readonly FlowWorkItem[],
  opts: { groupBy: WorkGroupBy; showDone: boolean; collapseRunning?: boolean },
): GroupedWorkResult {
  const filtered = filterWorkTree(items, opts.showDone);
  const { main, running, runningCount } =
    opts.collapseRunning === false
      ? { main: filtered, running: [] as FlowWorkItem[], runningCount: 0 }
      : collapseRunningWork(filtered);

  if (opts.groupBy === 'project') {
    const byProject = new Map<string, FlowWorkItem[]>();
    for (const item of main) {
      const name = item.projectName?.trim() || 'Workspace';
      const list = byProject.get(name) ?? [];
      list.push(item);
      byProject.set(name, list);
    }
    const sortedNames = Array.from(byProject.keys()).sort((a, b) => a.localeCompare(b));
    const groups: WorkGroup[] = sortedNames.map((name) => {
      const list = byProject.get(name)!;
      const hasAttention = list.some((i) => i.derivedState === 'needs_you' || i.needsYouCount > 0);
      return {
        key: `project:${name}`,
        label: name,
        tone: hasAttention ? 'amber' : 'neutral',
        items: list,
      };
    });
    return { groups, runningItems: running, runningCount };
  }

  const buckets = new Map<WorkStatusBucketKey, FlowWorkItem[]>();
  for (const item of main) {
    const key = bucketForDerivedState(item.derivedState);
    const list = buckets.get(key) ?? [];
    list.push(item);
    buckets.set(key, list);
  }

  const groups: WorkGroup[] = [];
  for (const meta of STATUS_GROUP_META) {
    const list = buckets.get(meta.key);
    if (!list || list.length === 0) continue;
    groups.push({
      key: `status:${meta.key}`,
      label: meta.label,
      tone: meta.tone,
      items: list,
    });
  }

  return { groups, runningItems: running, runningCount };
}

/** Flattens visible top-level and 1-level nested sub-items into an ordered stable-ID list for J/K navigation. */
export function flattenVisibleWorkIds(
  groups: readonly WorkGroup[],
  runningItems: readonly FlowWorkItem[],
  runningExpanded: boolean,
): string[] {
  const ids: string[] = [];
  const pushWithSubs = (item: FlowWorkItem) => {
    ids.push(item.id);
    for (const sub of item.subItems) {
      ids.push(sub.id);
    }
  };
  for (const group of groups) {
    for (const item of group.items) {
      pushWithSubs(item);
    }
  }
  if (runningExpanded) {
    for (const item of runningItems) {
      pushWithSubs(item);
    }
  }
  return ids;
}

/** Pure stable-ID stepping for J (`+1`) / K (`-1`) navigation across visible work items. */
export function stepWorkItemId(
  visibleIds: readonly string[],
  currentId: string | null,
  delta: 1 | -1,
): string | null {
  if (visibleIds.length === 0) return null;
  if (!currentId) {
    return delta === 1 ? visibleIds[0]! : visibleIds[visibleIds.length - 1]!;
  }
  const idx = visibleIds.indexOf(currentId);
  if (idx < 0) {
    return delta === 1 ? visibleIds[0]! : visibleIds[visibleIds.length - 1]!;
  }
  const nextIdx = idx + delta;
  if (nextIdx < 0) return visibleIds[0]!;
  if (nextIdx >= visibleIds.length) return visibleIds[visibleIds.length - 1]!;
  return visibleIds[nextIdx]!;
}

/** Resolves stable keyboard cursor after list changes without jumping arbitrarily. */
export function resolveSelectedWorkId(
  prevSelectedId: string | null,
  visibleIds: readonly string[],
): string | null {
  if (visibleIds.length === 0) return null;
  if (prevSelectedId && visibleIds.includes(prevSelectedId)) return prevSelectedId;
  return visibleIds[0]!;
}

/** Finds a `FlowWorkItem` by stable id across top-level items and nested 1-level `subItems`. */
export function findWorkItemById(
  items: readonly FlowWorkItem[],
  workId: string | null,
): FlowWorkItem | undefined {
  if (!workId) return undefined;
  for (const item of items) {
    if (item.id === workId) return item;
    for (const sub of item.subItems) {
      if (sub.id === workId) return sub;
    }
  }
  return undefined;
}

/**
 * Returns at most ONE quiet trailing signal for a Work row.
 * Warm amber is reserved strictly for host-owned waiting / blocked states.
 */
export function trailingWorkSignal(item: FlowWorkItem, now = Date.now()): WorkTrailingSignal | null {
  if (item.needsYouCount > 0 || item.derivedState === 'needs_you') {
    return { label: 'Waiting', tone: 'amber' };
  }
  if (item.goalStatus === 'verifying') {
    return { label: 'Checking', tone: 'muted' };
  }
  if (item.verified === true) {
    return { label: 'Verified', tone: 'verified' };
  }
  if (item.derivedState === 'blocked') {
    return { label: 'Blocked', tone: 'amber' };
  }
  if (item.snoozedUntil !== undefined && item.snoozedUntil > now) {
    return { label: 'Snoozed', tone: 'muted' };
  }
  if (item.proofs.length > 0) {
    return {
      label: item.proofs.length === 1 ? '1 proof' : `${item.proofs.length} proofs`,
      tone: 'muted',
    };
  }
  if (item.derivedState === 'working') {
    return { label: 'Running', tone: 'muted' };
  }
  if (item.stale) {
    return { label: 'Stale', tone: 'muted' };
  }
  if (item.status === 'done') {
    return { label: 'Done', tone: 'muted' };
  }
  if (item.status === 'canceled') {
    return { label: 'Canceled', tone: 'muted' };
  }
  return null;
}

/** Converts a typed `FlowWorkProof` into a `FlowProofRef` for peek/open actions when inspectable. */
export function workProofToFlowProofRef(proof: FlowWorkProof, fallbackSessionId?: string): FlowProofRef | undefined {
  const sid = proof.sessionId ?? fallbackSessionId ?? '';
  if (proof.kind === 'uncommittedChanges' || proof.kind === 'commits') {
    if (!sid && !proof.artifactId) return undefined;
    return {
      kind: 'diffs',
      label: proof.label,
      sessionId: sid,
      ...(proof.artifactId ? { artifactId: proof.artifactId } : {}),
      ...(proof.artifactKind ? { artifactKind: proof.artifactKind } : {}),
    };
  }
  if (proof.kind === 'preview') {
    if (!proof.artifactId && !sid) return undefined;
    return {
      kind: 'preview',
      label: proof.label,
      sessionId: sid,
      ...(proof.artifactId ? { artifactId: proof.artifactId } : {}),
      ...(proof.artifactKind ? { artifactKind: proof.artifactKind } : {}),
      ...(proof.port !== undefined ? { port: proof.port } : {}),
    };
  }
  if (proof.kind === 'artifact' && proof.artifactId) {
    return {
      kind: 'artifact',
      label: proof.label,
      sessionId: sid,
      artifactId: proof.artifactId,
      ...(proof.artifactKind ? { artifactKind: proof.artifactKind } : {}),
    };
  }
  return undefined;
}

/** Resolves the primary inspectable proof for `Space` Peek Proof on a work item. */
export function resolvePrimaryWorkProofRef(item: FlowWorkItem): FlowProofRef | undefined {
  if (item.proof) return item.proof;
  for (const p of item.proofs) {
    const ref = workProofToFlowProofRef(p, item.sessionId);
    if (ref) return ref;
  }
  if (item.sessionId) {
    return { kind: 'diffs', label: 'Changes', sessionId: item.sessionId };
  }
  return undefined;
}

/** Computes explicit action availability for `WorkDetail` (mutations live strictly in WorkDetail, never on list rows). */
export function getWorkDetailActions(item: FlowWorkItem, now = Date.now()): WorkDetailActions {
  const archived = item.archivedAt != null;
  const terminal = isTerminalWorkStatus(item);
  const isSnoozed = item.snoozedUntil !== undefined && item.snoozedUntil > now;
  const hasOpenGoal = Boolean(
    item.goalId && item.goalStatus !== 'met' && item.goalStatus !== 'stopped',
  );

  return {
    canLandToBranch: Boolean(
      !archived &&
        item.status !== 'canceled' &&
        item.hasUnlandedWorktree &&
        item.sessionId &&
        !item.working,
    ),
    canRunAsGoal: Boolean(!archived && !terminal && !hasOpenGoal),
    canMarkDone: Boolean(!archived && !terminal),
    canReopen: Boolean(!archived && terminal),
    canSnooze: Boolean(!archived && !terminal && !isSnoozed),
    canUnsnooze: Boolean(!archived && isSnoozed),
    canArchive: !archived,
    canResumeGoal: Boolean(
      !archived &&
        item.goalId &&
        (item.goalStatus === 'paused' || item.goalStatus === 'needs_human'),
    ),
    canContinueGoal5: Boolean(
      !archived &&
        item.goalId &&
        (item.goalStatus === 'exhausted' || item.goalStatus === 'paused' || item.goalStatus === 'needs_human'),
    ),
    canOpenThread: Boolean(item.sessionId),
    showBlockersSection: Boolean(
      item.needsYouCount > 0 ||
        item.derivedState === 'blocked' ||
        Boolean(item.blockedNote) ||
        item.goalStatus === 'needs_human' ||
        item.goalStatus === 'paused' ||
        item.goalStatus === 'exhausted',
    ),
  };
}

// ---- Live Work Store & API Actions -----------------------------------------------------

export const workStore = new Store<WorkState>(initialWorkState());

let workHostGeneration = 0;

export function invalidateWorkHostContext(): void {
  workHostGeneration += 1;
  workStore.set(initialWorkState());
}

pairingGeneration.subscribe(() => {
  invalidateWorkHostContext();
});

unpaired.subscribe(() => {
  if (unpaired.get()) {
    invalidateWorkHostContext();
  }
});

export function setWorkGroupBy(groupBy: WorkGroupBy): void {
  workStore.update((cur) => (cur.groupBy === groupBy ? cur : { ...cur, groupBy }));
}

export function setWorkShowDone(showDone: boolean): void {
  workStore.update((cur) => (cur.showDone === showDone ? cur : { ...cur, showDone }));
  if (showDone) {
    void fetchWorkItems({ includeDone: true }).catch(() => {});
  }
}

export function toggleWorkShowDone(): void {
  setWorkShowDone(!workStore.get().showDone);
}

export function setWorkRunningExpanded(runningExpanded: boolean): void {
  workStore.update((cur) => (cur.runningExpanded === runningExpanded ? cur : { ...cur, runningExpanded }));
}

export function toggleWorkRunningExpanded(): void {
  setWorkRunningExpanded(!workStore.get().runningExpanded);
}

export function setWorkUnlinkedExpanded(unlinkedExpanded: boolean): void {
  workStore.update((cur) => (cur.unlinkedExpanded === unlinkedExpanded ? cur : { ...cur, unlinkedExpanded }));
}

export function toggleWorkUnlinkedExpanded(): void {
  setWorkUnlinkedExpanded(!workStore.get().unlinkedExpanded);
}

export function selectWorkItem(workId: string | null): void {
  workStore.update((cur) => (cur.selectedWorkId === workId ? cur : { ...cur, selectedWorkId: workId }));
}

export function openWorkItemDetail(workId: string): void {
  workStore.update((cur) => ({
    ...cur,
    selectedWorkId: workId,
    openWorkId: workId,
    error: null,
    staleNotice: null,
  }));
}

export function closeWorkItemDetail(): void {
  workStore.update((cur) => (cur.openWorkId === null ? cur : { ...cur, openWorkId: null, error: null, staleNotice: null }));
}

/** Opens Adaptive Flow directly on `WorkDetail` for a given `workId` (e.g., from `GoalStrip`). */
export function openWorkDetailInFlow(workId: string): void {
  openWorkItemDetail(workId);
  openFlow('work');
}

export function dismissWorkNotice(): void {
  workStore.update((cur) => (cur.error || cur.staleNotice ? { ...cur, error: null, staleNotice: null } : cur));
}

function setWorkBusy(workId: string, busy: boolean): void {
  workStore.update((cur) => {
    const next = { ...cur.busyByWorkId };
    if (busy) next[workId] = true;
    else delete next[workId];
    return { ...cur, busyByWorkId: next };
  });
}

async function refreshWorkAndFlow(gen: number): Promise<void> {
  if (gen !== workHostGeneration) return;
  const tasks: Promise<unknown>[] = [refreshFlow()];
  if (workStore.get().showDone || workStore.get().workItems !== null) {
    tasks.push(fetchWorkItems({ includeDone: workStore.get().showDone }).catch(() => null));
  }
  await Promise.all(tasks);
}

async function handleWorkMutationError(err: unknown, gen: number): Promise<never> {
  const isConflict = err instanceof ApiError && err.status === 409;
  const message = err instanceof Error ? err.message : 'Work update failed';
  if (isConflict && gen === workHostGeneration) {
    workStore.update((cur) => ({
      ...cur,
      staleNotice: 'Updated in the background — refreshed to the latest state.',
      error: null,
    }));
    await refreshWorkAndFlow(gen);
  } else if (gen === workHostGeneration) {
    workStore.update((cur) => ({ ...cur, error: message }));
  }
  throw err;
}

/** Fetches projected Work Ledger items (`GET /api/work`) and hydrates `workStore`. */
export async function fetchWorkItems(opts: FetchWorkItemsOptions = {}): Promise<WorkListResponse> {
  const gen = workHostGeneration;
  workStore.update((cur) => ({ ...cur, loading: true, error: null }));
  try {
    const data = await fetchWorkItemsApi(opts);
    if (gen === workHostGeneration) {
      workStore.update((cur) => ({
        ...cur,
        workItems: data.workItems ?? data.items ?? [],
        unlinkedActiveSessions: data.unlinkedActiveSessions ?? [],
        runningWorkCount: data.runningWorkCount ?? 0,
        loading: false,
        error: null,
      }));
    }
    return data;
  } catch (err) {
    if (gen === workHostGeneration) {
      const message = err instanceof Error ? err.message : 'Could not load work items';
      workStore.update((cur) => ({ ...cur, loading: false, error: message }));
    }
    throw err;
  }
}

/** Creates a Work Ledger item (`POST /api/work`) with a stable `operationId`, then syncs Flow & Work. */
export async function createWorkItem(req: CreateWorkItemRequest): Promise<CreateWorkItemResponse> {
  const gen = workHostGeneration;
  const operationId = req.operationId ?? makeWorkOperationId('work-create');
  workStore.update((cur) => ({ ...cur, error: null, staleNotice: null }));
  try {
    const res = await postWorkItem({ ...req, operationId });
    if (gen === workHostGeneration && res.workItem?.id) {
      workStore.update((cur) => ({ ...cur, selectedWorkId: res.workItem.id }));
    }
    await refreshWorkAndFlow(gen);
    return res;
  } catch (err) {
    return handleWorkMutationError(err, gen);
  }
}

/** Updates a Work Ledger item (`PATCH /api/work/:id`) with `expectedRevision` & stable `operationId`; auto-refreshes on 409. */
export async function updateWorkItem(
  workId: string,
  patch: UpdateWorkItemPatch,
): Promise<WorkItemMutationResponse> {
  const gen = workHostGeneration;
  const operationId = patch.operationId ?? makeWorkOperationId('work-patch');
  setWorkBusy(workId, true);
  workStore.update((cur) => ({ ...cur, error: null, staleNotice: null }));
  try {
    const res = await patchWorkItem(workId, { ...patch, operationId });
    await refreshWorkAndFlow(gen);
    return res;
  } catch (err) {
    return handleWorkMutationError(err, gen);
  } finally {
    if (gen === workHostGeneration) setWorkBusy(workId, false);
  }
}

/** Promotes an unlinked active session into a Work Ledger item (`POST /api/work/:id/promote-session`). */
export async function promoteSessionToWork(
  sessionId: string,
  title?: string,
  opts: Omit<PromoteSessionRequest, 'title'> = {},
): Promise<WorkItemMutationResponse> {
  const gen = workHostGeneration;
  const operationId = opts.operationId ?? makeWorkOperationId('work-promote');
  setWorkBusy(sessionId, true);
  workStore.update((cur) => ({ ...cur, error: null, staleNotice: null }));
  try {
    const res = await postPromoteSessionToWork(sessionId, {
      ...opts,
      ...(title !== undefined && title.trim() ? { title: title.trim() } : {}),
      operationId,
    });
    if (gen === workHostGeneration && res.workItem?.id) {
      workStore.update((cur) => ({ ...cur, selectedWorkId: res.workItem.id }));
    }
    await refreshWorkAndFlow(gen);
    return res;
  } catch (err) {
    return handleWorkMutationError(err, gen);
  } finally {
    if (gen === workHostGeneration) setWorkBusy(sessionId, false);
  }
}

/** Launches a Goal on a Work Ledger item (`POST /api/work/:id/goal`), optionally in an isolated worktree. */
export async function launchGoalOnWorkItem(
  workId: string,
  req: LaunchWorkGoalRequest = {},
): Promise<LaunchWorkGoalResponse> {
  const gen = workHostGeneration;
  const clientId = req.clientId ?? makeWorkOperationId('work-goal');
  setWorkBusy(workId, true);
  workStore.update((cur) => ({ ...cur, error: null, staleNotice: null }));
  try {
    const res = await postWorkItemGoal(workId, { ...req, clientId });
    await refreshWorkAndFlow(gen);
    return res;
  } catch (err) {
    return handleWorkMutationError(err, gen);
  } finally {
    if (gen === workHostGeneration) setWorkBusy(workId, false);
  }
}

/** Archives a Work Ledger item (`POST /api/work/:id/archive`) with `expectedRevision` & stable `operationId`; auto-refreshes on 409. */
export async function archiveWorkItem(
  workId: string,
  expectedRevision?: number,
  operationId?: string,
): Promise<WorkItemMutationResponse> {
  const gen = workHostGeneration;
  const opId = operationId ?? makeWorkOperationId('work-archive');
  setWorkBusy(workId, true);
  workStore.update((cur) => ({ ...cur, error: null, staleNotice: null }));
  try {
    const res = await postArchiveWorkItem(workId, {
      ...(expectedRevision !== undefined ? { expectedRevision } : {}),
      operationId: opId,
    });
    if (gen === workHostGeneration) {
      workStore.update((cur) => (cur.openWorkId === workId ? { ...cur, openWorkId: null } : cur));
    }
    await refreshWorkAndFlow(gen);
    return res;
  } catch (err) {
    return handleWorkMutationError(err, gen);
  } finally {
    if (gen === workHostGeneration) setWorkBusy(workId, false);
  }
}
