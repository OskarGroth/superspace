// Plain-TypeScript Work Ledger state store, pure grouping/selection helpers, and API actions.
// Zero Solid dependencies — components read through `fromStore(workStore)` and derive with `createMemo`.
//
// Invariants:
// - Selection & keyboard stepping track stable `FlowWorkItem.id` (NEVER list index).
// - Every mutating API call attaches a stable `operationId` (or `clientId` for Goal launches) and `expectedRevision`.
// - Every Goal launch forwards the user's configured `permissionMode` (never escalating above user defaults).
// - Errors and stale notices are strictly scoped by `workId` so delayed failures never bleed across items.
// - Monotonic `fetchWorkSeq` discards out-of-order `GET /api/work` responses so stale snapshots never overwrite newer state.
// - HTTP 409 conflicts auto-refresh `/api/flow` and `/api/work`; revision conflicts show a calm refresh notice
//   while domain 409s surface the real host error message.
// - Open sub-items under completed/hidden parents are promoted to top-level visibility (matching host `server/flow.ts`).
// - Running background work items collapse cleanly by default (`collapseRunningWork`).

import type {
  BackendId,
  FlowItem,
  FlowProofRef,
  FlowSnapshot,
  FlowUnlinkedSession,
  FlowWorkItem,
  FlowWorkProof,
  SessionSummary,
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
import { getHydratedDefaultPermissionMode } from './permissionPrefs.ts';
import { Store } from './store.ts';

export type WorkGroupBy = 'status' | 'project';

export type WorkStatusBucketKey = 'needs_you' | 'stuck' | 'review' | 'active' | 'pending' | 'done';

export interface WorkProjectAltitude {
  projectKey?: string;
  projectName: string;
  doneCount: number;
  totalCount: number;
  activeBackends: BackendId[];
  needsYouCount: number;
  stuckCount: number;
}

export interface WorkSubItemProgress {
  done: number;
  total: number;
  allDone: boolean;
  rawSubItems: FlowWorkItem[];
}

export interface WorkGroup {
  key: string;
  label: string;
  tone: 'amber' | 'coral' | 'neutral';
  items: FlowWorkItem[];
  projectAltitude?: WorkProjectAltitude;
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
  subItemProgressById: Record<string, WorkSubItemProgress>;
}

export interface WorkTrailingSignal {
  label: string;
  tone: 'amber' | 'coral' | 'verified' | 'muted';
}

export type NowEntryKind = 'flow_item' | 'work_item';
export type NowPriorityTier = 'needs_you' | 'stuck' | 'ready';
export type CalmGlyphTone = 'amber' | 'coral' | 'emerald_ring' | 'monochrome';

export interface NowEntry {
  id: string;
  entryKind: NowEntryKind;
  tier: NowPriorityTier;
  title: string;
  /** Quiet muted milestone context (when child task belongs to a milestone) or repo name. */
  contextLabel?: string;
  /** Neutral muted right-side micro-verb (1-dot color budget: never loud orange/red/green). */
  verb: string;
  /** Strictly 6px left glyph tone (only element carrying semantic color). */
  glyphTone: CalmGlyphTone;
  flowItem?: FlowItem;
  workItem?: FlowWorkItem;
  createdAt: number;
}

export interface NowProjection {
  /** Flat priority-ordered list: Needs you → Root Stuck → Ready to land. */
  entries: NowEntry[];
  /** True ONLY when `entries.length > 7` (splits into 2 monochrome headers: Action needed / Ready to land). */
  splitIntoSections: boolean;
  actionNeeded: NowEntry[];
  readyToLand: NowEntry[];
  /** Quietly running concrete tasks for collapsed monochrome footer (`N running quietly ▸`). */
  runningTasks: FlowWorkItem[];
  /** Unlinked active working sessions shown alongside `runningTasks` so `runningCount` ALWAYS equals expanded row count. */
  runningUnlinkedSessions: FlowUnlinkedSession[];
  runningCount: number;
}

export interface MilestoneRepoOption {
  key: string;
  label: string;
}

export interface MilestoneGroupView {
  milestone: FlowWorkItem;
  doneCount: number;
  totalCount: number;
  completed: boolean;
  untouchedUpcoming: boolean;
  /** True when auto-collapsed by default (completed OR untouched upcoming-only). */
  autoCollapsed: boolean;
  activeBackends: BackendId[];
  openTasks: FlowWorkItem[];
  allTasks: FlowWorkItem[];
}

export interface MilestonesProjection {
  /** Distinct active repos across non-archived, non-canceled items (`All repos ▾` shown ONLY when `length > 1`). */
  distinctRepos: MilestoneRepoOption[];
  activeMilestones: MilestoneGroupView[];
  quietMilestones: MilestoneGroupView[];
  otherTasks: FlowWorkItem[];
  completedTasks: FlowWorkItem[];
  completedCount: number;
  subItemProgressById: Record<string, WorkSubItemProgress>;
}

export interface UnlandedWorktreeTarget {
  sessionId: string;
  worktreePath: string;
  label: string;
  working: boolean;
  /** True when this worktree has an earlier landing receipt (kept selectable when HEAD advances past it). */
  previouslyLanded?: boolean;
}

export type WorkGoalLaunchMode = 'worktree' | 'existing_thread' | null;

export interface WorkDetailActions {
  canLandToBranch: boolean;
  /** True when either a worktree Goal launch or an existing-thread Goal launch is available. */
  canRunAsGoal: boolean;
  /** True ONLY when the work item is unclaimed (no active delegate) and eligible for a fresh worktree Goal. */
  canRunAsGoalInWorktree: boolean;
  /** True when the work item already has a delegate/session and can start a Goal directly on that thread. */
  canStartGoalOnThread: boolean;
  goalLaunchMode: WorkGoalLaunchMode;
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

export interface WorkScopedMessage {
  /** Target work item id, or `null` for list-level errors/notices. */
  workId: string | null;
  message: string;
}

export interface OptimisticWorkOverride {
  status?: FlowWorkItem['status'];
  derivedState?: FlowWorkItem['derivedState'];
  /** Epoch ms when optimistically snoozed, `0` when optimistically unsnoozed, `undefined` when unchanged. */
  snoozedUntil?: number;
  archived?: boolean;
  baseRevision: number;
  seq: number;
}

export type WorkUndoKind =
  | {
      type: 'status';
      previousStatus: FlowWorkItem['status'];
      previousDerivedState: FlowWorkItem['derivedState'];
    }
  | {
      type: 'snooze';
      previousSnoozedUntil: number | undefined;
    }
  | {
      type: 'archive';
      previousSnoozedUntil: number | undefined;
    };

export interface WorkUndoToast {
  id: number;
  workId: string;
  label: string;
  kind: WorkUndoKind;
  baseRevision: number;
  settledRevision?: number;
  settledSnoozeVersion?: number;
  forwardInFlight: boolean;
  expiresAt: number;
}

export const WORK_UNDO_TOAST_DURATION_MS = 5000;

export interface WorkState {
  groupBy: WorkGroupBy;
  showDone: boolean;
  /** Quiet bottom disclosure inside Milestones (`Completed · N ▸`), fetches `/api/work?includeDone=1` on demand. */
  completedExpanded: boolean;
  /** Selected repo filter in Milestones (`null` = All repos); shown only when > 1 distinct repo has active items. */
  selectedRepo: string | null;
  /** Inline Quick Capture drawer visibility (hidden by default; opened via `+` or pressing `C`). */
  captureOpen: boolean;
  /** Collapsed by default so background agents stay calm and out of the way. */
  runningExpanded: boolean;
  /** Collapsed by default for unlinked casual sessions footer. */
  unlinkedExpanded: boolean;
  /** Per-project collapse state in Project altitude grouping (reset on host switch). */
  collapsedProjects: Record<string, boolean>;
  /** Per-milestone collapse state for active milestones (reset on host switch). */
  collapsedMilestones: Record<string, boolean>;
  /** Per-parent expanded state for auto-collapsed completed/upcoming milestones (reset on host switch). */
  expandedCompletedMilestones: Record<string, boolean>;
  /** Stable `FlowWorkItem.id` focused by J/K keyboard cursor (never list index). */
  selectedWorkId: string | null;
  /** Stable `FlowWorkItem.id` currently open in `WorkDetail`, or `null` for list view. */
  openWorkId: string | null;
  /** Latest explicit `GET /api/work` response (used when `showDone` / `completedExpanded` is toggled or explicitly fetched). */
  workItems: FlowWorkItem[] | null;
  unlinkedActiveSessions: FlowUnlinkedSession[] | null;
  runningWorkCount: number | null;
  loading: boolean;
  busyByWorkId: Record<string, boolean>;
  /** 0ms optimistic display overrides keyed by `workId` (never mutates server `revision`s). */
  optimisticOverrides: Record<string, OptimisticWorkOverride>;
  /** Quiet floating Undo toast for reversible Work mutations (~5s auto-dismiss). */
  undoToast: WorkUndoToast | null;
  error: WorkScopedMessage | null;
  staleNotice: WorkScopedMessage | null;
}

export function initialWorkState(): WorkState {
  return {
    groupBy: 'status',
    showDone: false,
    completedExpanded: false,
    selectedRepo: null,
    captureOpen: false,
    runningExpanded: false,
    unlinkedExpanded: false,
    collapsedProjects: {},
    collapsedMilestones: {},
    expandedCompletedMilestones: {},
    selectedWorkId: null,
    openWorkId: null,
    workItems: null,
    unlinkedActiveSessions: null,
    runningWorkCount: null,
    loading: false,
    busyByWorkId: {},
    optimisticOverrides: {},
    undoToast: null,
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

/** Returns the scoped error message for `workId` (or list-level `null`), preventing cross-item bleed. */
export function workErrorFor(state: WorkState, workId: string | null): string | null {
  if (!state.error) return null;
  return state.error.workId === workId ? state.error.message : null;
}

/** Returns the scoped stale-revision notice for `workId` (or list-level `null`), preventing cross-item bleed. */
export function workStaleNoticeFor(state: WorkState, workId: string | null): string | null {
  if (!state.staleNotice) return null;
  return state.staleNotice.workId === workId ? state.staleNotice.message : null;
}

/**
 * Layers 0ms optimistic display overrides onto a `FlowWorkItem[]` tree without ever mutating
 * server-owned `revision`s. Optimistically archived items are hidden immediately while promoting
 * their non-archived sub-items to top-level visibility (matching `server/flow.ts`); status and
 * snooze overlays apply recursively across top-level items and nested 1-level `subItems`.
 */
export function applyOptimisticWorkOverrides(
  items: readonly FlowWorkItem[],
  overrides: Readonly<Record<string, OptimisticWorkOverride>>,
): FlowWorkItem[] {
  const keys = Object.keys(overrides);
  if (keys.length === 0) return items as FlowWorkItem[];

  const optimisticallyDoneIds = new Set<string>();
  const optimisticallyArchivedIds = new Set<string>();
  for (const [id, ov] of Object.entries(overrides)) {
    if (ov.status === 'done') {
      optimisticallyDoneIds.add(id);
    } else if (ov.archived) {
      optimisticallyArchivedIds.add(id);
    }
  }

  const mapItems = (list: readonly FlowWorkItem[]): FlowWorkItem[] => {
    const out: FlowWorkItem[] = [];
    for (const item of list) {
      const ov = overrides[item.id];
      const mappedSubs = item.subItems.length > 0 ? mapItems(item.subItems) : item.subItems;

      if (ov?.archived) {
        // Promote non-archived children to top-level visibility (matching `server/flow.ts` & terminal parent promotion).
        for (const sub of mappedSubs) {
          out.push(sub);
        }
        continue;
      }

      const subChanged =
        mappedSubs.length !== item.subItems.length ||
        mappedSubs.some((sub, idx) => sub !== item.subItems[idx]);

      const nextStatus = ov?.status ?? item.status;
      const nextDerived = ov?.derivedState ?? item.derivedState;
      const becameTerminal = nextStatus === 'done' || nextStatus === 'canceled';

      // Reconcile `blockingDependencies` against optimistic blocker transitions:
      // - Optimistically `done` blockers are satisfied and removed immediately.
      // - Optimistically archived non-done blockers remain blocking (matching `server/work.ts`)
      //   but are labeled `archived: true` so UI renders them as non-clickable.
      let nextDeps = item.blockingDependencies;
      let depsChanged = false;
      if (!becameTerminal && item.blockingDependencies && item.blockingDependencies.length > 0) {
        const updatedDeps: typeof item.blockingDependencies = [];
        for (const dep of item.blockingDependencies) {
          if (optimisticallyDoneIds.has(dep.id)) {
            depsChanged = true;
            continue;
          }
          const depOv = overrides[dep.id];
          const nextDepStatus = depOv?.status ?? dep.status;
          const nextDepArchived = optimisticallyArchivedIds.has(dep.id) ? true : dep.archived;
          if (nextDepStatus !== dep.status || nextDepArchived !== dep.archived) {
            depsChanged = true;
            updatedDeps.push({
              ...dep,
              status: nextDepStatus,
              ...(nextDepArchived ? { archived: true } : {}),
            });
          } else {
            updatedDeps.push(dep);
          }
        }
        if (depsChanged) {
          nextDeps = updatedDeps.length > 0 ? updatedDeps : undefined;
        }
      }

      if (!ov && !subChanged && !depsChanged) {
        out.push(item);
        continue;
      }

      const nextWorking = becameTerminal ? false : item.working;
      const nextSnoozedUntil =
        ov?.snoozedUntil !== undefined
          ? ov.snoozedUntil > 0
            ? ov.snoozedUntil
            : undefined
          : item.snoozedUntil;
      const clearStuck = becameTerminal || (ov?.snoozedUntil !== undefined && ov.snoozedUntil > 0);

      let nextStuck = item.stuck;
      let nextStuckReason = item.stuckReason;
      if (clearStuck) {
        nextStuck = undefined;
        nextStuckReason = undefined;
      } else if (depsChanged) {
        const hasDeps = (nextDeps?.length ?? 0) > 0;
        const hasOtherStuckCause =
          nextStatus === 'blocked' ||
          nextDerived === 'blocked' ||
          item.stale === true ||
          item.goalStatus === 'exhausted' ||
          item.goalCheckPassed === false ||
          item.goalAuditVerdict === 'changes_required';
        const stillStuck = hasDeps || hasOtherStuckCause;
        if (!stillStuck) {
          nextStuck = undefined;
          nextStuckReason = undefined;
        } else {
          nextStuck = true;
          if (item.goalCheckPassed === false) {
            nextStuckReason = 'Check failed';
          } else if (item.goalAuditVerdict === 'changes_required') {
            nextStuckReason = 'Audit requested changes';
          } else if (item.goalStatus === 'exhausted') {
            nextStuckReason = 'Turn budget exhausted';
          } else if (hasDeps) {
            nextStuckReason = 'Blocked by dependency';
          } else if (item.stale === true) {
            nextStuckReason = 'Session stalled';
          } else if (item.blockedNote?.trim()) {
            nextStuckReason = item.blockedNote.trim().slice(0, 72);
          } else if (item.stuckReason === 'Blocked by dependency') {
            nextStuckReason = undefined;
          }
        }
      }

      // Reconcile derived milestone counts when children change optimistically so auto-collapse reacts at 0ms.
      let nextMilestoneTotal = item.milestoneTotalCount;
      let nextMilestoneDone = item.milestoneDoneCount;
      let nextMilestoneCompleted = item.milestoneCompleted;
      if (subChanged && (item.kind === 'milestone' || item.milestoneTotalCount !== undefined)) {
        const validSubs = mappedSubs.filter((s) => s.archivedAt == null && s.status !== 'canceled');
        if (validSubs.length > 0 || item.kind === 'milestone') {
          const prevVisibleValid = item.subItems.filter((s) => s.archivedAt == null && s.status !== 'canceled');
          const hiddenDoneDelta = Math.max(0, (item.milestoneTotalCount ?? prevVisibleValid.length) - prevVisibleValid.length);
          const visibleDone = validSubs.filter((s) => s.status === 'done').length;
          nextMilestoneTotal = validSubs.length + hiddenDoneDelta;
          nextMilestoneDone = visibleDone + hiddenDoneDelta;
          nextMilestoneCompleted = nextMilestoneTotal >= 1 && nextMilestoneDone === nextMilestoneTotal;
        }
      }

      out.push({
        ...item,
        status: nextStatus,
        derivedState: nextDerived,
        working: nextWorking,
        ...(becameTerminal
          ? {
              ephemeralStep: undefined,
              activeBackends: undefined,
              activeWorkerCount: undefined,
              blockingDependencies: undefined,
            }
          : depsChanged
            ? { blockingDependencies: nextDeps }
            : {}),
        stuck: nextStuck,
        stuckReason: nextStuckReason,
        ...(nextMilestoneTotal !== undefined ? { milestoneTotalCount: nextMilestoneTotal } : {}),
        ...(nextMilestoneDone !== undefined ? { milestoneDoneCount: nextMilestoneDone } : {}),
        ...(nextMilestoneCompleted !== undefined ? { milestoneCompleted: nextMilestoneCompleted } : {}),
        snoozedUntil: nextSnoozedUntil,
        subItems: subChanged ? mappedSubs : item.subItems,
      });
    }
    return out;
  };

  return mapItems(items);
}

// ---- Pure Grouping, Filtering, Selection & Action Helpers ------------------------------

function isTerminalWorkStatus(item: FlowWorkItem): boolean {
  return item.status === 'done' || item.status === 'canceled';
}

/** Human bottleneck state (amber): runtime pending approval/plan/question or Goal waiting on human. */
export function isNeedsYouWorkItem(item: FlowWorkItem): boolean {
  if (isTerminalWorkStatus(item) || item.archivedAt != null) return false;
  return item.needsYouCount > 0 || item.derivedState === 'needs_you' || item.goalStatus === 'needs_human';
}

/** Agent-hit-a-wall state (muted coral): strictly distinct from human `needs_you` and snoozed/terminal items. */
export function isStuckWorkItem(item: FlowWorkItem, now = Date.now()): boolean {
  if (isTerminalWorkStatus(item) || item.archivedAt != null) return false;
  if (item.snoozedUntil !== undefined && item.snoozedUntil > now) return false;
  if (isNeedsYouWorkItem(item)) return false;
  if (item.stuck !== undefined) return item.stuck;
  return (
    item.derivedState === 'blocked' ||
    item.status === 'blocked' ||
    item.stale === true ||
    item.goalStatus === 'exhausted' ||
    item.goalCheckPassed === false ||
    item.goalAuditVerdict === 'changes_required' ||
    (item.blockingDependencies?.length ?? 0) > 0
  );
}

/** Human-readable display label for any host-reported backend id (zero hardcoded model roles). */
export function formatBackendDisplayName(backend: string): string {
  const clean = backend.trim();
  if (!clean) return 'Agent';
  switch (clean.toLowerCase()) {
    case 'claude':
      return 'Claude';
    case 'codex':
      return 'Codex';
    case 'antigravity':
      return 'Antigravity';
    default:
      return clean.charAt(0).toUpperCase() + clean.slice(1);
  }
}

/**
 * Formats quiet read-only live agent presence for an actively working row:
 * e.g. `"Codex · Running Swift tests…"` or `"Claude + 2 workers · Auditing PR…"`.
 * Returns `null` when `working === false` so ephemeral chatter vanishes cleanly.
 */
export function formatWorkLivePresence(item: FlowWorkItem): string | null {
  if (!item.working || isTerminalWorkStatus(item)) return null;
  const backends: string[] =
    item.activeBackends && item.activeBackends.length > 0
      ? item.activeBackends
      : item.backend
        ? [item.backend]
        : [];
  const workerCount = item.activeWorkerCount ?? 0;

  let who = '';
  if (backends.length === 1) {
    const label = formatBackendDisplayName(backends[0]!);
    if (workerCount > 1) {
      const extra = workerCount - 1;
      who = `${label} + ${extra} ${extra === 1 ? 'worker' : 'workers'}`;
    } else {
      who = label;
    }
  } else if (backends.length > 1) {
    const joined = backends.map(formatBackendDisplayName).join(', ');
    who = workerCount > backends.length ? `${joined} (${workerCount})` : joined;
  } else if (workerCount > 1) {
    who = `${workerCount} workers`;
  }

  const step = item.ephemeralStep?.trim() || '';
  if (who && step) return `${who} · ${step}`;
  if (who) return who;
  if (step) return step;
  return null;
}

/** Computes completion rollup across non-archived, non-canceled sub-items of a parent work item. */
export function computeWorkSubItemProgress(item: FlowWorkItem): WorkSubItemProgress | null {
  const validSubs = item.subItems.filter((sub) => sub.archivedAt == null && sub.status !== 'canceled');
  if (validSubs.length === 0) return null;
  const done = validSubs.filter((sub) => sub.status === 'done').length;
  return {
    done,
    total: validSubs.length,
    allDone: validSubs.length > 0 && done === validSubs.length,
    rawSubItems: validSubs,
  };
}

/**
 * Filters a Work Ledger tree for visibility (`showDone` hides `done`/`canceled` and always hides archived).
 * When a parent is hidden (e.g. completed or archived) but still has visible open sub-items,
 * promotes those open sub-items to top-level visibility (preserving `parentId`, matching `server/flow.ts`).
 */
function filterWorkTree(items: readonly FlowWorkItem[], showDone: boolean): FlowWorkItem[] {
  const out: FlowWorkItem[] = [];
  for (const item of items) {
    const visibleSubs = item.subItems.filter(
      (sub) => sub.archivedAt == null && (showDone || !isTerminalWorkStatus(sub)),
    );
    const parentHidden = item.archivedAt != null || (!showDone && isTerminalWorkStatus(item));
    if (parentHidden) {
      for (const sub of visibleSubs) {
        out.push(sub);
      }
      continue;
    }
    out.push(visibleSubs.length === item.subItems.length ? item : { ...item, subItems: visibleSubs });
  }
  return out;
}

function isWorkSnoozed(item: Pick<FlowWorkItem, 'snoozedUntil'>, now: number): boolean {
  return item.snoozedUntil !== undefined && item.snoozedUntil > now;
}

/** True when a work item is quietly running in the background (working, zero runtime needs-you, not stuck, non-terminal, and no visible unsnoozed child needs attention). */
export function isBackgroundRunningWork(item: FlowWorkItem, now = Date.now()): boolean {
  if (isTerminalWorkStatus(item) || item.archivedAt != null) return false;
  if ((!isWorkSnoozed(item, now) && isNeedsYouWorkItem(item)) || isStuckWorkItem(item, now)) return false;
  if (
    item.subItems.some(
      (sub) =>
        sub.archivedAt == null &&
        !isWorkSnoozed(sub, now) &&
        (isNeedsYouWorkItem(sub) || isStuckWorkItem(sub, now)),
    )
  ) {
    return false;
  }
  return item.derivedState === 'working';
}

/**
 * Separates quietly running background work items into a dedicated collapsible band so the
 * main Work list stays calm and focused on decisions, stuck blockers, reviews, and queued work.
 */
export function collapseRunningWork(items: readonly FlowWorkItem[], now = Date.now()): CollapsedRunningWork {
  const main: FlowWorkItem[] = [];
  const running: FlowWorkItem[] = [];
  for (const item of items) {
    if (isBackgroundRunningWork(item, now)) {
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
  tone: 'amber' | 'coral' | 'neutral';
}> = [
  { key: 'needs_you', label: 'Needs you', tone: 'amber' },
  { key: 'stuck', label: 'Stuck', tone: 'coral' },
  { key: 'review', label: 'Ready to review', tone: 'neutral' },
  { key: 'active', label: 'In progress', tone: 'neutral' },
  { key: 'pending', label: 'Up next', tone: 'neutral' },
  { key: 'done', label: 'Done', tone: 'neutral' },
];

function bucketForWorkItem(item: FlowWorkItem, now: number): WorkStatusBucketKey {
  if (isTerminalWorkStatus(item)) return 'done';
  const activeSubs = item.subItems.filter(
    (sub) => sub.archivedAt == null && !isTerminalWorkStatus(sub) && !isWorkSnoozed(sub, now),
  );
  if ((!isWorkSnoozed(item, now) && isNeedsYouWorkItem(item)) || activeSubs.some((sub) => isNeedsYouWorkItem(sub))) {
    return 'needs_you';
  }
  if (isStuckWorkItem(item, now) || activeSubs.some((sub) => isStuckWorkItem(sub, now))) return 'stuck';
  if (
    item.derivedState === 'review' ||
    item.status === 'review' ||
    item.hasUnlandedWorktree === true ||
    (item.verified === true && !item.working)
  ) {
    return 'review';
  }
  if (item.derivedState === 'working' || item.derivedState === 'active' || item.status === 'active') {
    return 'active';
  }
  return 'pending';
}

function canonicalProjectGroupKey(
  projectKey: string | undefined,
  projectName: string | undefined,
): string {
  const cleanKey = projectKey?.trim();
  if (cleanKey) return cleanKey;
  return projectName?.trim() || 'Workspace';
}

function disambiguateProjectPath(projectKey: string, depth: number): string {
  const parts = projectKey.replace(/\/+$/, '').split('/').filter(Boolean);
  if (parts.length === 0) return projectKey;
  return parts.slice(-Math.min(depth, parts.length)).join('/');
}

function buildDisambiguatedProjectLabels(items: readonly FlowWorkItem[]): Map<string, string> {
  const entries = new Map<string, { projectKey?: string; rawName: string }>();
  const register = (w: FlowWorkItem, fallbackKey?: string, fallbackName?: string) => {
    const pk = w.projectKey?.trim() || fallbackKey?.trim() || undefined;
    const rawName = w.projectName?.trim() || fallbackName?.trim() || 'Workspace';
    const key = canonicalProjectGroupKey(pk, rawName);
    if (!entries.has(key)) {
      entries.set(key, { projectKey: pk, rawName });
    }
  };
  for (const item of items) {
    register(item);
    for (const sub of item.subItems) {
      register(sub, item.projectKey, item.projectName);
    }
  }

  const byLowerName = new Map<string, string[]>();
  for (const [key, info] of entries.entries()) {
    const lower = info.rawName.toLowerCase();
    const list = byLowerName.get(lower) ?? [];
    list.push(key);
    byLowerName.set(lower, list);
  }

  const labels = new Map<string, string>();
  for (const groupKeys of byLowerName.values()) {
    if (groupKeys.length < 2) {
      const k = groupKeys[0]!;
      labels.set(k, entries.get(k)!.rawName);
      continue;
    }
    const maxDepth = Math.max(
      2,
      ...groupKeys.map((k) => {
        const pk = entries.get(k)?.projectKey;
        return pk ? pk.replace(/\/+$/, '').split('/').filter(Boolean).length : 2;
      }),
    );
    let depth = 2;
    let resolvedUnique = false;
    while (depth <= maxDepth) {
      const seen = new Set<string>();
      let unique = true;
      for (const k of groupKeys) {
        const info = entries.get(k)!;
        const candidate = info.projectKey ? disambiguateProjectPath(info.projectKey, depth) : info.rawName;
        const lower = candidate.toLowerCase();
        if (seen.has(lower)) {
          unique = false;
          break;
        }
        seen.add(lower);
      }
      if (unique) {
        resolvedUnique = true;
        break;
      }
      depth += 1;
    }
    for (const k of groupKeys) {
      const info = entries.get(k)!;
      labels.set(
        k,
        info.projectKey
          ? resolvedUnique
            ? disambiguateProjectPath(info.projectKey, depth)
            : info.projectKey
          : info.rawName,
      );
    }
  }
  return labels;
}

function buildProjectAltitudeMap(
  items: readonly FlowWorkItem[],
  now: number,
  labelsByGroupKey: ReadonlyMap<string, string>,
): Map<string, WorkProjectAltitude> {
  const map = new Map<
    string,
    {
      projectKey?: string;
      projectName: string;
      doneCount: number;
      totalCount: number;
      backends: BackendId[];
      backendSet: Set<BackendId>;
      needsYouCount: number;
      stuckCount: number;
      countedLeafIds: Set<string>;
      countedExceptionIds: Set<string>;
    }
  >();

  const ensure = (rawKey: string | undefined, rawName: string | undefined) => {
    const cleanKey = rawKey?.trim() || undefined;
    const groupKey = canonicalProjectGroupKey(cleanKey, rawName);
    const displayName = labelsByGroupKey.get(groupKey) ?? rawName?.trim() ?? 'Workspace';
    let entry = map.get(groupKey);
    if (!entry) {
      entry = {
        ...(cleanKey ? { projectKey: cleanKey } : {}),
        projectName: displayName,
        doneCount: 0,
        totalCount: 0,
        backends: [],
        backendSet: new Set<BackendId>(),
        needsYouCount: 0,
        stuckCount: 0,
        countedLeafIds: new Set<string>(),
        countedExceptionIds: new Set<string>(),
      };
      map.set(groupKey, entry);
    }
    return entry;
  };

  const recordPresenceAndExceptions = (entry: ReturnType<typeof ensure>, w: FlowWorkItem) => {
    if (w.archivedAt != null || w.status === 'canceled') return;
    if (w.working && !isTerminalWorkStatus(w)) {
      const list = w.activeBackends && w.activeBackends.length > 0 ? w.activeBackends : w.backend ? [w.backend] : [];
      for (const b of list) {
        if (!entry.backendSet.has(b)) {
          entry.backendSet.add(b);
          entry.backends.push(b);
        }
      }
    }
    if (!entry.countedExceptionIds.has(w.id)) {
      entry.countedExceptionIds.add(w.id);
      if (!isWorkSnoozed(w, now) && isNeedsYouWorkItem(w)) {
        entry.needsYouCount += 1;
      } else if (isStuckWorkItem(w, now)) {
        entry.stuckCount += 1;
      }
    }
  };

  for (const item of items) {
    const validSubs = item.subItems.filter((sub) => sub.archivedAt == null && sub.status !== 'canceled');
    if (item.archivedAt != null || item.status === 'canceled') {
      // Canceled or archived parents hide themselves while promoting still-open children into
      // top-level project visibility — include those promoted children in project rollups!
      for (const sub of validSubs) {
        const subEntry = ensure(sub.projectKey || item.projectKey, sub.projectName || item.projectName);
        recordPresenceAndExceptions(subEntry, sub);
        if (!subEntry.countedLeafIds.has(sub.id)) {
          subEntry.countedLeafIds.add(sub.id);
          subEntry.totalCount += 1;
          if (sub.status === 'done') subEntry.doneCount += 1;
        }
      }
      continue;
    }
    const entry = ensure(item.projectKey, item.projectName);
    recordPresenceAndExceptions(entry, item);

    if (validSubs.length > 0) {
      for (const sub of validSubs) {
        recordPresenceAndExceptions(entry, sub);
        if (!entry.countedLeafIds.has(sub.id)) {
          entry.countedLeafIds.add(sub.id);
          entry.totalCount += 1;
          if (sub.status === 'done') entry.doneCount += 1;
        }
      }
    } else if (!entry.countedLeafIds.has(item.id)) {
      entry.countedLeafIds.add(item.id);
      entry.totalCount += 1;
      if (item.status === 'done') entry.doneCount += 1;
    }
  }

  const out = new Map<string, WorkProjectAltitude>();
  for (const [groupKey, entry] of map.entries()) {
    out.set(groupKey, {
      ...(entry.projectKey ? { projectKey: entry.projectKey } : {}),
      projectName: entry.projectName,
      doneCount: entry.doneCount,
      totalCount: entry.totalCount,
      activeBackends: entry.backends,
      needsYouCount: entry.needsYouCount,
      stuckCount: entry.stuckCount,
    });
  }
  return out;
}

/**
 * Groups `FlowWorkItem[]` by `status` or `project`, optionally collapsing quietly running items
 * into `runningItems` (in `Status` view) and hiding terminal (`done`/`canceled`) items unless `showDone` is true
 * (while promoting any still-open sub-items of completed parents to top-level visibility).
 * In `Project` view, each project keeps all of its active & running items inside its own project group,
 * grouped strictly by canonical `projectKey` with disambiguated display labels when basenames collide.
 */
export function groupWorkItems(
  items: readonly FlowWorkItem[],
  opts: { groupBy: WorkGroupBy; showDone: boolean; collapseRunning?: boolean; now?: number },
): GroupedWorkResult {
  const now = opts.now ?? Date.now();
  const subItemProgressById: Record<string, WorkSubItemProgress> = {};
  for (const item of items) {
    if (item.archivedAt != null) continue;
    const prog = computeWorkSubItemProgress(item);
    if (prog) subItemProgressById[item.id] = prog;
  }

  const filtered = filterWorkTree(items, opts.showDone);

  if (opts.groupBy === 'project') {
    const labelsByGroupKey = buildDisambiguatedProjectLabels(items);
    const altitudeByProject = buildProjectAltitudeMap(items, now, labelsByGroupKey);
    const byProject = new Map<string, FlowWorkItem[]>();
    for (const item of filtered) {
      const groupKey = canonicalProjectGroupKey(item.projectKey, item.projectName);
      const list = byProject.get(groupKey) ?? [];
      list.push(item);
      byProject.set(groupKey, list);
    }
    const sortedKeys = Array.from(byProject.keys()).sort((a, b) => {
      const la = labelsByGroupKey.get(a) ?? a;
      const lb = labelsByGroupKey.get(b) ?? b;
      const cmp = la.localeCompare(lb);
      return cmp !== 0 ? cmp : a.localeCompare(b);
    });
    const groups: WorkGroup[] = sortedKeys.map((groupKey) => {
      const list = byProject.get(groupKey)!;
      const firstKey = list.find((w) => w.projectKey?.trim())?.projectKey?.trim();
      const label = labelsByGroupKey.get(groupKey) ?? list[0]?.projectName?.trim() ?? 'Workspace';
      const altitude = altitudeByProject.get(groupKey) ?? {
        ...(firstKey ? { projectKey: firstKey } : {}),
        projectName: label,
        doneCount: 0,
        totalCount: list.length,
        activeBackends: [],
        needsYouCount: 0,
        stuckCount: 0,
      };
      const tone: WorkGroup['tone'] =
        altitude.needsYouCount > 0 ? 'amber' : altitude.stuckCount > 0 ? 'coral' : 'neutral';
      return {
        key: `project:${groupKey}`,
        label: altitude.projectName,
        tone,
        items: list,
        projectAltitude: altitude,
      };
    });
    return { groups, runningItems: [], runningCount: 0, subItemProgressById };
  }

  const { main, running, runningCount } =
    opts.collapseRunning === false
      ? { main: filtered, running: [] as FlowWorkItem[], runningCount: 0 }
      : collapseRunningWork(filtered, now);

  const buckets = new Map<WorkStatusBucketKey, FlowWorkItem[]>();
  for (const item of main) {
    const key = bucketForWorkItem(item, now);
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

  return { groups, runningItems: running, runningCount, subItemProgressById };
}

/** Flattens visible top-level and 1-level nested sub-items into an ordered stable-ID list for J/K navigation. */
export function flattenVisibleWorkIds(
  groups: readonly WorkGroup[],
  runningItems: readonly FlowWorkItem[],
  runningExpanded: boolean,
  opts?: {
    collapsedProjects?: Readonly<Record<string, boolean>>;
    expandedCompletedMilestones?: Readonly<Record<string, boolean>>;
    subItemProgressById?: Readonly<Record<string, WorkSubItemProgress>>;
  },
): string[] {
  const ids: string[] = [];
  const collapsedProjects = opts?.collapsedProjects;
  const expandedMilestones = opts?.expandedCompletedMilestones;
  const progressById = opts?.subItemProgressById;

  const pushWithSubs = (item: FlowWorkItem) => {
    ids.push(item.id);
    const prog = progressById?.[item.id];
    const autoCollapsed = Boolean(prog?.allDone && !expandedMilestones?.[item.id]);
    if (autoCollapsed) return;
    const subsToWalk = prog?.allDone && expandedMilestones?.[item.id] ? prog.rawSubItems : item.subItems;
    for (const sub of subsToWalk) {
      ids.push(sub.id);
    }
  };
  for (const group of groups) {
    if (group.projectAltitude) {
      const collapseKey = group.projectAltitude.projectKey ?? group.projectAltitude.projectName;
      if (collapsedProjects?.[collapseKey] || collapsedProjects?.[group.projectAltitude.projectName]) {
        continue;
      }
    }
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

/** Returns a crisp neutral right-side micro-verb for a task row (1-dot color budget: text stays muted). */
export function calmWorkRowMicroVerb(item: FlowWorkItem, now = Date.now()): string | null {
  if (isNeedsYouWorkItem(item)) return 'Approve';
  if (item.snoozedUntil !== undefined && item.snoozedUntil > now) return 'Snoozed';
  if (isStuckWorkItem(item, now)) {
    return item.stuckReason || 'Stuck';
  }
  if (item.goalStatus === 'verifying') return 'Checking';
  if (item.derivedState === 'working' || item.working) return 'Running';
  if (item.hasUnlandedWorktree) return 'Ready to land';
  if (item.derivedState === 'review' || item.status === 'review') {
    return item.verified ? 'Ready to land' : 'Review';
  }
  if (item.verified === true) return 'Ready to land';
  if (item.status === 'done') return 'Done';
  if (item.status === 'canceled') return 'Canceled';
  return null;
}

/** Resolves the single 6px left glyph tone for a task row (ONLY element carrying semantic color). */
export function calmWorkRowGlyphTone(item: FlowWorkItem, now = Date.now()): CalmGlyphTone {
  if (isNeedsYouWorkItem(item)) return 'amber';
  if (item.snoozedUntil !== undefined && item.snoozedUntil > now) return 'monochrome';
  if (isStuckWorkItem(item, now) && item.isDownstreamBlockedOnly !== true) return 'coral';
  if (item.verified === true && !isTerminalWorkStatus(item)) return 'emerald_ring';
  if (item.status === 'done') return 'emerald_ring';
  return 'monochrome';
}

function nowVerbForFlowItem(item: FlowItem): string {
  switch (item.kind) {
    case 'approval':
      return 'Approve';
    case 'plan':
      return 'Review plan';
    case 'question':
      return 'Answer';
    case 'decision':
      return 'Decide';
    case 'hold':
      return 'Needs input';
    case 'goal':
      if (item.goalStatus === 'met') return item.goalVerified ? 'Ready to land' : 'Review';
      if (item.goalStatus === 'exhausted') return 'Turn budget';
      if (item.goalStatus === 'paused') return 'Paused';
      return 'Needs input';
    case 'outcome':
      return 'Review';
  }
}

/**
 * Projects superspace `Now` (tactical, human-actionable only):
 * - Runtime decisions/approvals/plans/questions/holds + root `Stuck` tasks (excluding `isDownstreamBlockedOnly`)
 *   + `Ready to review`/`Ready to land` tasks.
 * - NEVER surfaces `kind === 'milestone'` containers directly — only concrete child tasks carrying muted `milestoneTitle`.
 * - Zero section headers when `<= 7` items; splits into ONLY 2 monochrome headers (`Action needed` / `Ready to land`) when `> 7`.
 * - Quietly running concrete tasks collect cleanly into `runningTasks` for the collapsed monochrome footer (`N running quietly ▸`).
 */
export function buildNowProjection(
  snapshot: FlowSnapshot | null,
  workItems: readonly FlowWorkItem[],
  now = Date.now(),
  sessions?: ReadonlyMap<string, SessionSummary>,
): NowProjection {
  const flatTasks: FlowWorkItem[] = [];
  const allWorkById = new Map<string, FlowWorkItem>();
  const collectTasks = (list: readonly FlowWorkItem[]) => {
    for (const item of list) {
      allWorkById.set(item.id, item);
      if (item.archivedAt != null) continue;
      if (item.kind !== 'milestone') {
        flatTasks.push(item);
      }
      if (item.subItems.length > 0) {
        collectTasks(item.subItems);
      }
    }
  };
  collectTasks(workItems);

  const taskById = new Map<string, FlowWorkItem>();
  for (const t of flatTasks) taskById.set(t.id, t);

  const entries: NowEntry[] = [];
  const representedWorkIds = new Set<string>();
  const representedNeedsYouCountByWorkId = new Map<string, number>();
  const surfacedNeedsYouDecisions: FlowItem[] = [];
  const decisions = snapshot?.decisions ?? [];

  // 1. Runtime approvals / plans / questions / holds / decisions / goals from `snapshot.decisions`
  for (const fi of decisions) {
    if (fi.snoozedUntil !== undefined && fi.snoozedUntil > now) continue;
    const linkedTask = fi.workId ? taskById.get(fi.workId) : undefined;
    // Runtime decisions requiring human input (`approval`, `plan`, `question`, `hold`, `decision`) MUST
    // ALWAYS surface in `Now` — never drop them because a linked work item is `done`, `canceled`, or snoozed!
    const isRuntimeOrDecision =
      fi.kind === 'approval' ||
      fi.kind === 'plan' ||
      fi.kind === 'question' ||
      fi.kind === 'hold' ||
      fi.kind === 'decision';
    if (!isRuntimeOrDecision) {
      if (linkedTask && (isTerminalWorkStatus(linkedTask) || isWorkSnoozed(linkedTask, now))) continue;
      if (fi.kind === 'goal' && linkedTask) continue;
    }
    const isMetGoal = fi.kind === 'goal' && fi.goalStatus === 'met';
    const tier: NowPriorityTier = isMetGoal ? 'ready' : 'needs_you';
    const glyphTone: CalmGlyphTone = isMetGoal
      ? fi.goalVerified
        ? 'emerald_ring'
        : 'monochrome'
      : fi.kind === 'decision'
        ? 'monochrome'
        : 'amber';
    if (tier === 'needs_you') {
      surfacedNeedsYouDecisions.push(fi);
    }
    if (fi.workId) {
      representedWorkIds.add(fi.workId);
      if (tier === 'needs_you') {
        representedNeedsYouCountByWorkId.set(
          fi.workId,
          (representedNeedsYouCountByWorkId.get(fi.workId) ?? 0) + 1,
        );
      }
    }
    entries.push({
      id: fi.id,
      entryKind: 'flow_item',
      tier,
      title: fi.title || fi.sessionTitle,
      contextLabel: linkedTask?.milestoneTitle || fi.projectName || undefined,
      verb: nowVerbForFlowItem(fi),
      glyphTone,
      flowItem: fi,
      ...(linkedTask ? { workItem: linkedTask } : {}),
      createdAt: fi.createdAt,
    });
  }

  // Helper: checks whether `sessionId` is a strict descendant (or same session) of `ancestorSessionId`
  // via `sessions` parent links, so live approvals on canceled/excluded child tasks still deduct cleanly
  // from their parent's inherited `needsYouCount`.
  const isSessionUnderAncestor = (sessionId: string | undefined, ancestorIds: ReadonlySet<string>): boolean => {
    if (!sessionId || ancestorIds.size === 0) return false;
    if (ancestorIds.has(sessionId)) return true;
    if (!sessions) return false;
    const visited = new Set<string>();
    let cur: string | undefined = sessionId;
    while (cur && !visited.has(cur)) {
      visited.add(cur);
      const parentSid: string | undefined = sessions.get(cur)?.parent;
      if (!parentSid) return false;
      if (ancestorIds.has(parentSid)) return true;
      cur = parentSid;
    }
    return false;
  };

  // 2. Concrete tasks needing human input (not already represented by a FlowItem above)
  for (const task of flatTasks) {
    if (isTerminalWorkStatus(task) || isWorkSnoozed(task, now)) continue;
    if (representedWorkIds.has(task.id)) continue;
    if (isNeedsYouWorkItem(task)) {
      // Avoid emitting a duplicate `Approve` row for a parent whose `needs_you` state is solely
      // inherited from a child task (including canceled/terminal children) or descendant child session
      // whose live approval/decision is already surfaced in `Now`.
      if (task.goalStatus !== 'needs_human') {
        const parentSessionIds = new Set<string>();
        if (task.delegateThread) parentSessionIds.add(task.delegateThread);
        if (task.sessionId) parentSessionIds.add(task.sessionId);

        const deductedDecisionIds = new Set<string>();
        let childNeedsYouCount = 0;
        let hasChildNeedingHuman = false;

        // 2a. Count all surfaced decisions + active needs-you state across child subItems (including canceled/done children!)
        for (const sub of task.subItems) {
          let fromDecisions = 0;
          for (const fi of surfacedNeedsYouDecisions) {
            if (fi.workId === sub.id && !deductedDecisionIds.has(fi.id)) {
              deductedDecisionIds.add(fi.id);
              fromDecisions += 1;
            }
          }
          const fromChildState =
            sub.archivedAt == null && !isTerminalWorkStatus(sub) && !isWorkSnoozed(sub, now) && isNeedsYouWorkItem(sub)
              ? Math.max(1, sub.needsYouCount)
              : 0;
          const effectiveChild = Math.max(fromDecisions, fromChildState);
          if (effectiveChild > 0) {
            hasChildNeedingHuman = true;
            childNeedsYouCount += effectiveChild;
          }
        }

        // 2b. Also deduct surfaced live decisions whose workId is a child of `task` (even if canceled and absent from `subItems`)
        // OR whose `sessionId` is a descendant of `task`'s delegate/primary session!
        for (const fi of surfacedNeedsYouDecisions) {
          if (deductedDecisionIds.has(fi.id)) continue;
          const workBelongsToChild = Boolean(fi.workId && allWorkById.get(fi.workId)?.parentId === task.id);
          const sessionUnderParent = isSessionUnderAncestor(fi.sessionId, parentSessionIds);
          if (workBelongsToChild || sessionUnderParent) {
            deductedDecisionIds.add(fi.id);
            hasChildNeedingHuman = true;
            childNeedsYouCount += 1;
          }
        }

        if (hasChildNeedingHuman && task.needsYouCount <= childNeedsYouCount) {
          continue;
        }
      }
      representedWorkIds.add(task.id);
      entries.push({
        id: `work:${task.id}`,
        entryKind: 'work_item',
        tier: 'needs_you',
        title: task.title,
        contextLabel: task.milestoneTitle || (task.projectName && task.projectName !== 'Workspace' ? task.projectName : undefined),
        verb: 'Approve',
        glyphTone: 'amber',
        workItem: task,
        createdAt: task.updatedAt,
      });
    }
  }

  // 3. Root Stuck concrete tasks (strictly excluding `isDownstreamBlockedOnly === true`!)
  for (const task of flatTasks) {
    if (isTerminalWorkStatus(task) || isWorkSnoozed(task, now)) continue;
    if (representedWorkIds.has(task.id)) continue;
    if (task.isDownstreamBlockedOnly === true) continue;
    if (isStuckWorkItem(task, now)) {
      representedWorkIds.add(task.id);
      entries.push({
        id: `work:${task.id}`,
        entryKind: 'work_item',
        tier: 'stuck',
        title: task.title,
        contextLabel: task.milestoneTitle || (task.projectName && task.projectName !== 'Workspace' ? task.projectName : undefined),
        verb: task.stuckReason || 'Stuck',
        glyphTone: 'coral',
        workItem: task,
        createdAt: task.updatedAt,
      });
    }
  }

  // 4. Ready to review / Ready to land concrete tasks
  for (const task of flatTasks) {
    if (isTerminalWorkStatus(task) || isWorkSnoozed(task, now)) continue;
    if (representedWorkIds.has(task.id)) continue;
    // Downstream-blocked-only tasks (e.g., review tasks whose dependencies reopened) stay suppressed from `Now`.
    if (task.isDownstreamBlockedOnly === true) continue;
    // Actively working tasks are NEVER ready to land (landing is disabled while running); they belong in `runningTasks`.
    if (task.working || task.derivedState === 'working') continue;
    const isReady =
      task.derivedState === 'review' ||
      task.status === 'review' ||
      task.hasUnlandedWorktree === true ||
      task.verified === true;
    if (isReady) {
      representedWorkIds.add(task.id);
      entries.push({
        id: `work:${task.id}`,
        entryKind: 'work_item',
        tier: 'ready',
        title: task.title,
        contextLabel: task.milestoneTitle || (task.projectName && task.projectName !== 'Workspace' ? task.projectName : undefined),
        verb: task.hasUnlandedWorktree || task.verified ? 'Ready to land' : 'Review',
        glyphTone: task.verified ? 'emerald_ring' : 'monochrome',
        workItem: task,
        createdAt: task.updatedAt,
      });
    }
  }

  const tierRank = (tier: NowPriorityTier): number => (tier === 'needs_you' ? 0 : tier === 'stuck' ? 1 : 2);
  entries.sort((a, b) => {
    const ta = tierRank(a.tier);
    const tb = tierRank(b.tier);
    if (ta !== tb) return ta - tb;
    if (a.tier === 'needs_you') {
      return a.createdAt !== b.createdAt ? a.createdAt - b.createdAt : a.id.localeCompare(b.id);
    }
    return b.createdAt !== a.createdAt ? b.createdAt - a.createdAt : a.id.localeCompare(b.id);
  });

  // Quietly running concrete tasks + unlinked working sessions for collapsed monochrome footer (`N running quietly ▸`)
  const runningTasks = flatTasks.filter(
    (task) =>
      !isTerminalWorkStatus(task) &&
      !representedWorkIds.has(task.id) &&
      (task.working || task.derivedState === 'working'),
  );

  const coveredSessionIds = new Set<string>();
  for (const t of runningTasks) {
    if (t.sessionId) coveredSessionIds.add(t.sessionId);
    if (t.delegateThread) coveredSessionIds.add(t.delegateThread);
  }
  for (const e of entries) {
    if (e.flowItem?.sessionId) coveredSessionIds.add(e.flowItem.sessionId);
    if (e.workItem?.sessionId) coveredSessionIds.add(e.workItem.sessionId);
    if (e.workItem?.delegateThread) coveredSessionIds.add(e.workItem.delegateThread);
  }
  const runningUnlinkedSessions = (snapshot?.unlinkedActiveSessions ?? []).filter(
    (s) => s.status === 'working' && !coveredSessionIds.has(s.sessionId),
  );

  const actionNeeded = entries.filter((e) => e.tier === 'needs_you' || e.tier === 'stuck');
  const readyToLand = entries.filter((e) => e.tier === 'ready');

  return {
    entries,
    splitIntoSections: entries.length > 7,
    actionNeeded,
    readyToLand,
    runningTasks,
    runningUnlinkedSessions,
    runningCount: runningTasks.length + runningUnlinkedSessions.length,
  };
}

/**
 * Projects Superspace `Milestones` (strategic big picture):
 * - Active milestones at top level with `done/total` progress, active backends, and open tasks nested beneath.
 * - Completed (`milestoneCompleted`) and untouched upcoming-only milestones auto-collapsed to 1 quiet whisper line.
 * - Loose non-milestone open tasks in `Other tasks`.
 * - Completed loose tasks in `completedTasks` for the quiet bottom disclosure `Completed · N ▸`.
 * - Distinct active repos computed for `All repos ▾` (rendered ONLY when > 1 distinct repo has active items).
 */
export function buildMilestonesProjection(
  items: readonly FlowWorkItem[],
  opts: { selectedRepo?: string | null; now?: number } = {},
): MilestonesProjection {
  const now = opts.now ?? Date.now();
  const labelsByGroupKey = buildDisambiguatedProjectLabels(items);

  // Distinct active repos across all non-archived, non-canceled items + children.
  const activeRepoMap = new Map<string, string>();
  const registerActiveRepo = (w: FlowWorkItem) => {
    if (w.archivedAt != null || w.status === 'canceled') return;
    // Skip synthetic multi-repo / untargeted milestones when counting distinct concrete repos.
    if (w.kind === 'milestone' && !w.projectKey?.trim()) return;
    if (!w.projectKey?.trim() && (!w.projectName?.trim() || w.projectName === 'Workspace' || w.projectName === 'Multi-repo')) {
      return;
    }
    const key = canonicalProjectGroupKey(w.projectKey, w.projectName);
    const label = labelsByGroupKey.get(key) ?? w.projectName.trim() ?? 'Workspace';
    if (!activeRepoMap.has(key)) {
      activeRepoMap.set(key, label);
    }
  };
  for (const item of items) {
    if (item.archivedAt == null && item.status !== 'canceled' && !isTerminalWorkStatus(item)) {
      registerActiveRepo(item);
    }
    // Walk children even if a parent milestone was canceled or archived so promoted unfinished children
    // still contribute their repos accurately.
    if (item.kind === 'milestone' || (item.archivedAt == null && item.status !== 'canceled')) {
      for (const sub of item.subItems) {
        if (sub.archivedAt == null && sub.status !== 'canceled' && !isTerminalWorkStatus(sub)) {
          registerActiveRepo(sub);
        }
      }
    }
  }
  const distinctRepos: MilestoneRepoOption[] = Array.from(activeRepoMap.entries())
    .map(([key, label]) => ({ key, label }))
    .sort((a, b) => a.label.localeCompare(b.label) || a.key.localeCompare(b.key));

  // Ignore any stale `selectedRepo` when <= 1 distinct active repo remains (the `All repos ▾` control hides
  // at <= 1 repo, so keeping a filter active would trap or hide work with no UI to clear it).
  const activeFilter =
    distinctRepos.length > 1 &&
    opts.selectedRepo &&
    distinctRepos.some((r) => r.key === opts.selectedRepo)
      ? opts.selectedRepo
      : null;

  const itemMatchesRepo = (w: FlowWorkItem): boolean => {
    if (!activeFilter) return true;
    const key = canonicalProjectGroupKey(w.projectKey, w.projectName);
    return key === activeFilter;
  };

  const childMatchesParentRepo = (sub: FlowWorkItem, parent: FlowWorkItem): boolean => {
    if (!activeFilter) return true;
    const subHasOwnRepo = Boolean(
      sub.projectKey?.trim() ||
        (sub.projectName?.trim() && sub.projectName !== 'Workspace' && sub.projectName !== 'Multi-repo'),
    );
    if (!subHasOwnRepo) return itemMatchesRepo(parent);
    return itemMatchesRepo(sub);
  };

  // Compute sub-item progress AFTER `activeFilter` so `rawSubItems` / `done` / `total` strictly honor `selectedRepo`.
  const subItemProgressById: Record<string, WorkSubItemProgress> = {};
  for (const item of items) {
    if (item.archivedAt != null) continue;
    const filteredForProgress = activeFilter
      ? { ...item, subItems: item.subItems.filter((sub) => childMatchesParentRepo(sub, item)) }
      : item;
    const prog = computeWorkSubItemProgress(filteredForProgress);
    if (prog) subItemProgressById[item.id] = prog;
  }

  const activeMilestones: MilestoneGroupView[] = [];
  const quietMilestones: MilestoneGroupView[] = [];
  const otherTasks: FlowWorkItem[] = [];
  const completedTasks: FlowWorkItem[] = [];

  for (const item of items) {
    if (item.kind === 'milestone') {
      // Canceled or archived milestones disappear as containers, but any non-archived, non-canceled
      // children are promoted cleanly into `Other tasks` / `Completed` so open work never vanishes!
      if (item.archivedAt != null || item.status === 'canceled') {
        for (const sub of item.subItems) {
          if (sub.archivedAt != null || sub.status === 'canceled') continue;
          if (!itemMatchesRepo(sub)) continue;
          if (isTerminalWorkStatus(sub)) {
            completedTasks.push(sub);
          } else {
            otherTasks.push(sub);
          }
        }
        continue;
      }
      const validSubs = item.subItems.filter((s) => s.archivedAt == null && s.status !== 'canceled');
      const filteredSubs = activeFilter ? validSubs.filter((sub) => childMatchesParentRepo(sub, item)) : validSubs;
      if (activeFilter && !itemMatchesRepo(item) && filteredSubs.length === 0) {
        continue;
      }

      const openTasks = filteredSubs.filter((s) => !isTerminalWorkStatus(s));
      const totalCount =
        !activeFilter && item.milestoneTotalCount !== undefined
          ? item.milestoneTotalCount
          : filteredSubs.length;
      const doneCount =
        !activeFilter && item.milestoneDoneCount !== undefined
          ? item.milestoneDoneCount
          : filteredSubs.filter((s) => s.status === 'done').length;
      const completed =
        !activeFilter && item.milestoneCompleted !== undefined
          ? item.milestoneCompleted
          : totalCount >= 1 && doneCount === totalCount;

      const hasStartedOrHotTask = openTasks.some(
        (t) =>
          t.status === 'active' ||
          t.status === 'review' ||
          t.status === 'blocked' ||
          t.working ||
          isNeedsYouWorkItem(t) ||
          isStuckWorkItem(t, now) ||
          t.hasUnlandedWorktree === true,
      );
      const untouchedUpcoming = !completed && doneCount === 0 && !hasStartedOrHotTask;
      const autoCollapsed = completed || untouchedUpcoming;

      const backendSet = new Set<BackendId>();
      const activeBackends: BackendId[] = [];
      for (const t of openTasks) {
        if (!t.working) continue;
        const list = t.activeBackends && t.activeBackends.length > 0 ? t.activeBackends : t.backend ? [t.backend] : [];
        for (const b of list) {
          if (!backendSet.has(b)) {
            backendSet.add(b);
            activeBackends.push(b);
          }
        }
      }

      const view: MilestoneGroupView = {
        milestone: item,
        doneCount,
        totalCount,
        completed,
        untouchedUpcoming,
        autoCollapsed,
        activeBackends,
        openTasks,
        allTasks: filteredSubs,
      };
      if (autoCollapsed) {
        quietMilestones.push(view);
      } else {
        activeMilestones.push(view);
      }
      continue;
    }

    // Loose non-milestone task
    if (item.archivedAt != null) continue;
    if (!itemMatchesRepo(item)) {
      // Check if any open child matches filter
      if (activeFilter) {
        for (const sub of item.subItems) {
          if (sub.archivedAt != null) continue;
          if (!itemMatchesRepo(sub)) continue;
          if (isTerminalWorkStatus(sub)) completedTasks.push(sub);
          else otherTasks.push(sub);
        }
      }
      continue;
    }

    if (isTerminalWorkStatus(item)) {
      completedTasks.push(item);
      // Promote any still-open sub-items under a terminal loose parent so open work is never hidden.
      for (const sub of item.subItems) {
        if (sub.archivedAt == null && !isTerminalWorkStatus(sub) && itemMatchesRepo(sub)) {
          otherTasks.push(sub);
        }
      }
    } else {
      const visibleSubs = item.subItems.filter(
        (sub) => sub.archivedAt == null && !isTerminalWorkStatus(sub) && childMatchesParentRepo(sub, item),
      );
      otherTasks.push(visibleSubs.length === item.subItems.length ? item : { ...item, subItems: visibleSubs });
    }
  }

  // Sort quiet milestones: untouched upcoming before completed (calm reading order).
  quietMilestones.sort((a, b) => {
    if (a.completed !== b.completed) return a.completed ? 1 : -1;
    return b.milestone.updatedAt - a.milestone.updatedAt || a.milestone.id.localeCompare(b.milestone.id);
  });

  return {
    distinctRepos,
    activeMilestones,
    quietMilestones,
    otherTasks,
    completedTasks,
    completedCount: completedTasks.length,
    subItemProgressById,
  };
}

/**
 * Returns at most ONE quiet trailing signal for a Work row.
 * Warm amber is reserved strictly for human `needs_you`; muted coral strictly for agent `stuck`.
 */
export function trailingWorkSignal(item: FlowWorkItem, now = Date.now()): WorkTrailingSignal | null {
  if (isNeedsYouWorkItem(item)) {
    return { label: 'Waiting', tone: 'amber' };
  }
  if (isStuckWorkItem(item, now)) {
    return { label: item.stuckReason || 'Stuck', tone: 'coral' };
  }
  if (item.goalStatus === 'verifying') {
    return { label: 'Checking', tone: 'muted' };
  }
  if (item.verified === true) {
    return { label: 'Verified', tone: 'verified' };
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
  if (item.derivedState === 'working' || item.working) {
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

function normalizePath(raw: string): string {
  return raw.replace(/\/+$/, '');
}

function pathMatchesWorktree(cwd: string, wtPath: string): boolean {
  const normCwd = normalizePath(cwd);
  const normWt = normalizePath(wtPath);
  if (!normCwd || !normWt) return false;
  return normCwd === normWt || normCwd.startsWith(`${normWt}/`);
}

function worktreeShortLabel(wtPath: string, fallbackTitle?: string): string {
  const clean = normalizePath(wtPath);
  const tail = clean.split('/').pop();
  if (fallbackTitle && tail) return `${fallbackTitle} (${tail})`;
  return fallbackTitle || tail || wtPath;
}

const WORKTREE_PATH_MARKER = '/.superspace/worktrees/';

function isMainCheckoutSession(s: SessionSummary): boolean {
  if (!s.project?.path || !s.cwd) return false;
  return normalizePath(s.cwd) === normalizePath(s.project.path);
}

/**
 * Resolves the actual session(s) owning unlanded builder worktree(s) for `Land to Branch`:
 * - Excludes (and NEVER recurses through) descendant sessions owned by unrelated work items.
 * - Never permanently excludes a builder worktree just because it has an earlier `outcome`
 *   landing receipt (its HEAD may have advanced past that receipt — matching `server/flow.ts`).
 * - Prioritizes never-landed builder worktrees ahead of previously-landed builder worktrees.
 * - Never falls back to a main-checkout session when linked worktrees exist or `cwd === project.path`.
 */
export function resolveUnlandedWorktreeTargets(
  item: FlowWorkItem,
  sessions?: ReadonlyMap<string, SessionSummary>,
  allWorkItems?: readonly FlowWorkItem[],
): UnlandedWorktreeTarget[] {
  if (!item.hasUnlandedWorktree) return [];

  // Build explicit session ownership map across all known work items so downward traversal
  // never spills into an unrelated work item's sessions (mirrors `server/flow.ts`).
  const explicitOwnersBySession = new Map<string, Set<string>>();
  const workParentById = new Map<string, string | undefined>();
  const registerWorkOwnership = (w: FlowWorkItem) => {
    workParentById.set(w.id, w.parentId);
    if (w.archivedAt != null) return;
    const mark = (sid: string | undefined) => {
      if (!sid) return;
      let set = explicitOwnersBySession.get(sid);
      if (!set) {
        set = new Set<string>();
        explicitOwnersBySession.set(sid, set);
      }
      set.add(w.id);
    };
    mark(w.delegateThread);
    mark(w.sessionId);
    for (const l of w.links) {
      if (l.kind === 'thread' && l.target) mark(l.target);
    }
    for (const sub of w.subItems) {
      registerWorkOwnership(sub);
    }
  };
  if (allWorkItems) {
    for (const w of allWorkItems) registerWorkOwnership(w);
  }
  registerWorkOwnership(item);

  const isOwnedByOtherWork = (sid: string): boolean => {
    const owners = explicitOwnersBySession.get(sid);
    if (!owners || owners.size === 0) return false;
    for (const ownerId of owners) {
      if (ownerId === item.id || workParentById.get(ownerId) === item.id) {
        return false;
      }
    }
    return true;
  };

  const outcomeReceiptRoots = new Set<string>();
  const builderWorktrees: string[] = [];
  const linkedSessionIds = new Set<string>();

  if (item.sessionId) linkedSessionIds.add(item.sessionId);
  if (item.delegateThread) linkedSessionIds.add(item.delegateThread);
  for (const link of item.links) {
    if (link.kind === 'thread' && link.target) linkedSessionIds.add(link.target);
    if (link.kind === 'worktree' && link.target) {
      const norm = normalizePath(link.target);
      if (link.role === 'outcome' && link.version) {
        outcomeReceiptRoots.add(norm);
      } else if (link.role !== 'outcome' && !builderWorktrees.includes(norm)) {
        builderWorktrees.push(norm);
      }
    }
  }
  if (item.worktreePath) {
    const norm = normalizePath(item.worktreePath);
    if (!builderWorktrees.includes(norm)) {
      builderWorktrees.push(norm);
    }
  }

  // Include direct descendant worker sessions ONLY when they are NOT explicitly owned by another
  // unrelated work item (never recurse through sessions owned by another work item!).
  if (sessions) {
    const childrenByParent = new Map<string, SessionSummary[]>();
    for (const s of sessions.values()) {
      if (s.archived || !s.parent) continue;
      const list = childrenByParent.get(s.parent) ?? [];
      list.push(s);
      childrenByParent.set(s.parent, list);
    }
    const queue = Array.from(linkedSessionIds);
    while (queue.length > 0) {
      const cur = queue.shift()!;
      for (const child of childrenByParent.get(cur) ?? []) {
        if (linkedSessionIds.has(child.id)) continue;
        if (isOwnedByOtherWork(child.id)) continue;
        linkedSessionIds.add(child.id);
        queue.push(child.id);
      }
    }
  }

  const candidateSessions: SessionSummary[] = [];
  if (sessions) {
    for (const sid of linkedSessionIds) {
      const s = sessions.get(sid);
      if (s && !s.archived) candidateSessions.push(s);
    }
  }

  const freshTargets: UnlandedWorktreeTarget[] = [];
  const previouslyLandedTargets: UnlandedWorktreeTarget[] = [];
  const seenSessions = new Set<string>();
  const pushTarget = (t: UnlandedWorktreeTarget) => {
    if (!t.sessionId || seenSessions.has(t.sessionId)) return;
    seenSessions.add(t.sessionId);
    if (t.previouslyLanded) previouslyLandedTargets.push(t);
    else freshTargets.push(t);
  };

  // 1. Match each builder worktree link to its actual session by `cwd`.
  //    Keep builder worktrees that also have an earlier outcome receipt (HEAD may have advanced),
  //    ordered strictly behind never-landed builder worktrees.
  for (const wt of builderWorktrees) {
    const match = candidateSessions.find((s) => pathMatchesWorktree(s.cwd, wt));
    if (match) {
      const hasPriorReceipt = outcomeReceiptRoots.has(wt);
      pushTarget({
        sessionId: match.id,
        worktreePath: wt,
        label: worktreeShortLabel(wt, match.title),
        working: match.status === 'working',
        ...(hasPriorReceipt ? { previouslyLanded: true } : {}),
      });
    }
  }

  // 2. Also detect any linked session running in a `.superspace/worktrees/` (or non-main linked)
  //    checkout not already matched above, while skipping sessions owned by unrelated work items.
  for (const s of candidateSessions) {
    if (seenSessions.has(s.id)) continue;
    if (isOwnedByOtherWork(s.id)) continue;
    const normCwd = normalizePath(s.cwd);
    const isManagedWt = normCwd.includes(WORKTREE_PATH_MARKER);
    const matchesKnownOutcome = Array.from(outcomeReceiptRoots).some((lr) => pathMatchesWorktree(normCwd, lr));
    if (!isManagedWt && !matchesKnownOutcome) continue;
    pushTarget({
      sessionId: s.id,
      worktreePath: normCwd,
      label: worktreeShortLabel(normCwd, s.title),
      working: s.status === 'working',
      ...(matchesKnownOutcome ? { previouslyLanded: true } : {}),
    });
  }

  // Prefer never-landed builder worktrees; include previously-landed builder worktrees when they
  // have an explicit builder link OR when no fresh worktrees exist (so advanced-HEAD worktrees are
  // never permanently locked out!).
  const combined: UnlandedWorktreeTarget[] = [...freshTargets];
  for (const t of previouslyLandedTargets) {
    const isExplicitBuilder = builderWorktrees.some((wt) => pathMatchesWorktree(t.worktreePath, wt));
    if (freshTargets.length === 0 || isExplicitBuilder) {
      combined.push(t);
    }
  }

  // 3. Fallback when `sessions` wasn't supplied, or when the primary session exists, is NOT archived,
  //    and is not confirmed to be in the main checkout (`cwd === project.path`).
  //    NEVER synthesize a target for a missing or archived session when `sessions` is provided!
  if (combined.length === 0 && item.sessionId) {
    if (sessions !== undefined) {
      const primary = sessions.get(item.sessionId);
      if (primary && !primary.archived) {
        const primaryIsConfirmedMainCheckout = Boolean(
          isMainCheckoutSession(primary) &&
            !builderWorktrees.some((wt) => pathMatchesWorktree(primary.cwd, wt)),
        );
        const primaryIsExplicitlyNonWorktree = Boolean(
          primaryIsConfirmedMainCheckout ||
            (builderWorktrees.length > 0 &&
              !builderWorktrees.some((wt) => pathMatchesWorktree(primary.cwd, wt)) &&
              !normalizePath(primary.cwd).includes(WORKTREE_PATH_MARKER)),
        );
        if (!primaryIsExplicitlyNonWorktree) {
          const wtPath = builderWorktrees[0] ?? item.worktreePath ?? primary.cwd;
          combined.push({
            sessionId: item.sessionId,
            worktreePath: wtPath,
            label: worktreeShortLabel(wtPath, primary.title),
            working: primary.status === 'working',
          });
        }
      }
    } else {
      const wtPath = builderWorktrees[0] ?? item.worktreePath ?? '';
      combined.push({
        sessionId: item.sessionId,
        worktreePath: wtPath,
        label: worktreeShortLabel(wtPath),
        working: item.working,
      });
    }
  }

  return combined;
}

/**
 * Resolves live work items for `Now` or `Milestones` without ever letting stale cached
 * `/api/work?includeDone=1` active items override fresh live `flowSnapshot.workItems`.
 * - When `includeDone` is `false` (always for `Now`, and whenever `Completed` is collapsed):
 *   returns live `snapshotWorkItems` directly (falling back to `cachedWorkItems` only before first snapshot).
 * - When `includeDone` is `true` (`Completed` expanded in `Milestones`):
 *   uses live `snapshotWorkItems` as authoritative for all active items and overlays cached done-only
 *   top-level items and done-only milestone/parent sub-items on top.
 */
export function resolveLiveWorkItemsForView(
  snapshotWorkItems: readonly FlowWorkItem[] | undefined,
  cachedWorkItems: readonly FlowWorkItem[] | null | undefined,
  opts: { includeDone: boolean },
): FlowWorkItem[] {
  if (!opts.includeDone) {
    if (snapshotWorkItems) return [...snapshotWorkItems];
    return cachedWorkItems ? [...cachedWorkItems] : [];
  }
  if (!snapshotWorkItems) {
    return cachedWorkItems ? [...cachedWorkItems] : [];
  }
  if (!cachedWorkItems || cachedWorkItems.length === 0) {
    return [...snapshotWorkItems];
  }

  const cachedById = new Map<string, FlowWorkItem>();
  for (const c of cachedWorkItems) cachedById.set(c.id, c);

  // Track EVERY ID (both top-level AND nested subItems) already present in live `snapshotWorkItems`
  // so cached items/sub-items can NEVER produce duplicate IDs or resurrect stale non-terminal items.
  const seenIds = new Set<string>();
  const registerLiveIds = (list: readonly FlowWorkItem[]) => {
    for (const item of list) {
      seenIds.add(item.id);
      if (item.subItems.length > 0) registerLiveIds(item.subItems);
    }
  };
  registerLiveIds(snapshotWorkItems);

  const merged: FlowWorkItem[] = snapshotWorkItems.map((liveItem) => {
    const cachedMatch = cachedById.get(liveItem.id);
    if (!cachedMatch || cachedMatch.subItems.length === 0) return liveItem;
    const extraDoneSubs: FlowWorkItem[] = [];
    for (const s of cachedMatch.subItems) {
      if (seenIds.has(s.id) || s.archivedAt != null || !isTerminalWorkStatus(s)) continue;
      seenIds.add(s.id);
      extraDoneSubs.push(s);
    }
    if (extraDoneSubs.length === 0) return liveItem;
    return {
      ...liveItem,
      subItems: [...liveItem.subItems, ...extraDoneSubs],
    };
  });

  // Only draw truly terminal (`done` / `canceled`) non-archived items not already in `snapshotWorkItems`,
  // stripping any stale non-terminal or duplicate cached children (never resurrect archived milestones!).
  for (const c of cachedWorkItems) {
    if (seenIds.has(c.id)) continue;
    if (c.archivedAt != null) continue;
    if (!isTerminalWorkStatus(c)) continue;
    seenIds.add(c.id);
    const safeSubItems: FlowWorkItem[] = [];
    for (const sub of c.subItems) {
      if (seenIds.has(sub.id) || sub.archivedAt != null || !isTerminalWorkStatus(sub)) continue;
      seenIds.add(sub.id);
      safeSubItems.push(sub);
    }
    merged.push(safeSubItems.length === c.subItems.length ? c : { ...c, subItems: safeSubItems });
  }
  return merged;
}

/** Computes explicit action availability for `WorkDetail` (mutations live strictly in WorkDetail, never on list rows). */
export function getWorkDetailActions(
  item: FlowWorkItem,
  now = Date.now(),
  sessions?: ReadonlyMap<string, SessionSummary>,
  allWorkItems?: readonly FlowWorkItem[],
): WorkDetailActions {
  const archived = item.archivedAt != null;
  const terminal = isTerminalWorkStatus(item);
  const isMilestone = item.kind === 'milestone';
  const isSnoozed = item.snoozedUntil !== undefined && item.snoozedUntil > now;
  const hasOpenGoal = Boolean(
    item.goalId && item.goalStatus !== 'met' && item.goalStatus !== 'stopped',
  );

  // Server `reserveForLaunch` rejects fresh worktree launches with 409 when the item already has
  // an active delegate thread (e.g. promoted sessions), and the ledger rejects ANY Goal launch or
  // resume while unfinished `blockingDependencies` remain or when `kind === 'milestone'`.
  const hasUnmetDeps = (item.blockingDependencies?.length ?? 0) > 0;
  const hasActiveDelegate = Boolean(
    item.delegateThread &&
      (item.status === 'active' || item.status === 'review' || item.status === 'blocked'),
  );
  const existingThreadId = item.sessionId ?? item.delegateThread;
  const canStartGoalOnThread = Boolean(
    !isMilestone && !archived && !terminal && !hasOpenGoal && !hasUnmetDeps && hasActiveDelegate && existingThreadId,
  );
  const canRunAsGoalInWorktree = Boolean(
    !isMilestone && !archived && !terminal && !hasOpenGoal && !hasUnmetDeps && !hasActiveDelegate,
  );
  const goalLaunchMode: WorkGoalLaunchMode = canRunAsGoalInWorktree
    ? 'worktree'
    : canStartGoalOnThread
      ? 'existing_thread'
      : null;

  const landTargets = resolveUnlandedWorktreeTargets(item, sessions, allWorkItems);
  const hasReadyLandTarget =
    sessions !== undefined
      ? landTargets.some((t) => !t.working)
      : Boolean(item.hasUnlandedWorktree && item.sessionId && !item.working);

  return {
    canLandToBranch: Boolean(!isMilestone && !archived && item.status !== 'canceled' && hasReadyLandTarget),
    canRunAsGoal: canRunAsGoalInWorktree || canStartGoalOnThread,
    canRunAsGoalInWorktree,
    canStartGoalOnThread,
    goalLaunchMode,
    canMarkDone: Boolean(!archived && !terminal),
    canReopen: Boolean(!archived && terminal),
    canSnooze: Boolean(!archived && !terminal && !isSnoozed),
    canUnsnooze: Boolean(!archived && isSnoozed),
    canArchive: !archived,
    canResumeGoal: Boolean(
      !isMilestone &&
        !archived &&
        !hasUnmetDeps &&
        item.goalId &&
        (item.goalStatus === 'paused' || item.goalStatus === 'needs_human'),
    ),
    canContinueGoal5: Boolean(
      !isMilestone &&
        !archived &&
        !hasUnmetDeps &&
        item.goalId &&
        (item.goalStatus === 'exhausted' || item.goalStatus === 'paused' || item.goalStatus === 'needs_human'),
    ),
    canOpenThread: Boolean(item.sessionId),
    showBlockersSection: Boolean(
      isNeedsYouWorkItem(item) ||
        isStuckWorkItem(item, now) ||
        item.derivedState === 'blocked' ||
        Boolean(item.blockedNote) ||
        (item.blockingDependencies?.length ?? 0) > 0 ||
        item.goalStatus === 'needs_human' ||
        item.goalStatus === 'paused' ||
        item.goalStatus === 'exhausted',
    ),
  };
}

// ---- Live Work Store & API Actions -----------------------------------------------------

export const workStore = new Store<WorkState>(initialWorkState());

let workHostGeneration = 0;
let fetchWorkSeq = 0;
let optimisticOverrideSeq = 0;
let workUndoToastSeq = 0;
let busyTokenSeq = 0;
const busyTokenByWorkId = new Map<string, number>();
const pendingWorkUndosByToastId = new Map<number, WorkUndoToast>();

export function invalidateWorkHostContext(): void {
  workHostGeneration += 1;
  fetchWorkSeq += 1;
  busyTokenByWorkId.clear();
  pendingWorkUndosByToastId.clear();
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
}

export function toggleWorkShowDone(): void {
  setWorkShowDone(!workStore.get().showDone);
}

export function setWorkCompletedExpanded(completedExpanded: boolean): void {
  if (!completedExpanded) {
    // Invalidate any in-flight `includeDone=1` fetch started before collapse so it can NEVER repopulate cleared cache.
    fetchWorkSeq += 1;
  }
  workStore.update((cur) => {
    // Clearing cached `workItems` on collapse ensures stale `includeDone=1` entries (e.g. a `done`
    // milestone archived while collapsed or on another device) can NEVER reappear before refetch.
    const nextWorkItems = completedExpanded ? cur.workItems : null;
    const nextLoading = completedExpanded ? cur.loading : false;
    if (
      cur.completedExpanded === completedExpanded &&
      cur.showDone === completedExpanded &&
      cur.workItems === nextWorkItems &&
      cur.loading === nextLoading
    ) {
      return cur;
    }
    return {
      ...cur,
      completedExpanded,
      showDone: completedExpanded,
      workItems: nextWorkItems,
      loading: nextLoading,
    };
  });
}

export function toggleWorkCompletedExpanded(): void {
  setWorkCompletedExpanded(!workStore.get().completedExpanded);
}

export function setWorkSelectedRepo(repoKey: string | null): void {
  workStore.update((cur) => (cur.selectedRepo === repoKey ? cur : { ...cur, selectedRepo: repoKey }));
}

export function cycleWorkSelectedRepo(repos: readonly MilestoneRepoOption[]): void {
  if (repos.length <= 1) {
    setWorkSelectedRepo(null);
    return;
  }
  const cur = workStore.get().selectedRepo;
  if (!cur) {
    setWorkSelectedRepo(repos[0]!.key);
    return;
  }
  const idx = repos.findIndex((r) => r.key === cur);
  if (idx < 0 || idx === repos.length - 1) {
    setWorkSelectedRepo(null);
  } else {
    setWorkSelectedRepo(repos[idx + 1]!.key);
  }
}

export function setWorkCaptureOpen(captureOpen: boolean): void {
  workStore.update((cur) => (cur.captureOpen === captureOpen ? cur : { ...cur, captureOpen }));
}

export function toggleWorkCaptureOpen(): void {
  setWorkCaptureOpen(!workStore.get().captureOpen);
}

export function toggleActiveMilestoneCollapsed(workId: string): void {
  if (!workId) return;
  workStore.update((cur) => {
    const next = { ...cur.collapsedMilestones };
    if (next[workId]) delete next[workId];
    else next[workId] = true;
    return { ...cur, collapsedMilestones: next };
  });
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

export function toggleWorkProjectCollapsed(projectName: string): void {
  const key = projectName.trim() || 'Workspace';
  workStore.update((cur) => {
    const next = { ...cur.collapsedProjects };
    if (next[key]) delete next[key];
    else next[key] = true;
    return { ...cur, collapsedProjects: next };
  });
}

export function toggleWorkCompletedMilestoneExpanded(workId: string): void {
  if (!workId) return;
  workStore.update((cur) => {
    const next = { ...cur.expandedCompletedMilestones };
    if (next[workId]) delete next[workId];
    else next[workId] = true;
    return { ...cur, expandedCompletedMilestones: next };
  });
}

export function selectWorkItem(workId: string | null): void {
  workStore.update((cur) => (cur.selectedWorkId === workId ? cur : { ...cur, selectedWorkId: workId }));
}

export function openWorkItemDetail(workId: string): void {
  workStore.update((cur) => ({
    ...cur,
    selectedWorkId: workId,
    openWorkId: workId,
    error: cur.error && cur.error.workId !== workId ? cur.error : null,
    staleNotice: cur.staleNotice && cur.staleNotice.workId !== workId ? cur.staleNotice : null,
  }));
}

export function closeWorkItemDetail(): void {
  workStore.update((cur) =>
    cur.openWorkId === null
      ? cur
      : {
          ...cur,
          openWorkId: null,
          error: cur.error?.workId === cur.openWorkId ? null : cur.error,
          staleNotice: cur.staleNotice?.workId === cur.openWorkId ? null : cur.staleNotice,
        },
  );
}

/** Opens Adaptive Flow directly on `WorkDetail` for a given `workId` (e.g., from `GoalStrip`). */
export function openWorkDetailInFlow(workId: string): void {
  openWorkItemDetail(workId);
  openFlow('work');
}

export function dismissWorkNotice(workId?: string | null): void {
  workStore.update((cur) => {
    const clearErr = workId === undefined || cur.error?.workId === workId;
    const clearStale = workId === undefined || cur.staleNotice?.workId === workId;
    if ((!cur.error || !clearErr) && (!cur.staleNotice || !clearStale)) return cur;
    return {
      ...cur,
      error: clearErr ? null : cur.error,
      staleNotice: clearStale ? null : cur.staleNotice,
    };
  });
}

function clearMessagesForWork(workId: string | null): void {
  workStore.update((cur) => {
    const nextError = cur.error?.workId === workId ? null : cur.error;
    const nextStale = cur.staleNotice?.workId === workId ? null : cur.staleNotice;
    if (nextError === cur.error && nextStale === cur.staleNotice) return cur;
    return { ...cur, error: nextError, staleNotice: nextStale };
  });
}

function acquireWorkBusy(workId: string): number {
  const token = ++busyTokenSeq;
  busyTokenByWorkId.set(workId, token);
  workStore.update((cur) => {
    if (cur.busyByWorkId[workId]) return cur;
    return { ...cur, busyByWorkId: { ...cur.busyByWorkId, [workId]: true } };
  });
  return token;
}

function releaseWorkBusy(workId: string, token: number): void {
  if (busyTokenByWorkId.get(workId) !== token) return;
  busyTokenByWorkId.delete(workId);
  workStore.update((cur) => {
    if (!cur.busyByWorkId[workId]) return cur;
    const next = { ...cur.busyByWorkId };
    delete next[workId];
    return { ...cur, busyByWorkId: next };
  });
}

function setOptimisticOverride(
  workId: string,
  baseRevision: number,
  mutate: (ov: OptimisticWorkOverride) => OptimisticWorkOverride,
): number {
  const seq = ++optimisticOverrideSeq;
  workStore.update((cur) => {
    const prev = cur.optimisticOverrides[workId] ?? { baseRevision, seq };
    const nextOv = mutate({ ...prev, baseRevision, seq });
    return {
      ...cur,
      optimisticOverrides: { ...cur.optimisticOverrides, [workId]: nextOv },
    };
  });
  return seq;
}

function clearOptimisticOverride(workId: string, seq?: number): void {
  workStore.update((cur) => {
    const existing = cur.optimisticOverrides[workId];
    if (!existing) return cur;
    if (seq !== undefined && existing.seq !== seq) return cur;
    const next = { ...cur.optimisticOverrides };
    delete next[workId];
    return { ...cur, optimisticOverrides: next };
  });
}

function showWorkUndoToast(toast: Omit<WorkUndoToast, 'id' | 'expiresAt'>): number {
  const id = ++workUndoToastSeq;
  workStore.update((cur) => ({
    ...cur,
    undoToast: {
      ...toast,
      id,
      expiresAt: Date.now() + WORK_UNDO_TOAST_DURATION_MS,
    },
  }));
  return id;
}

export function dismissWorkUndoToast(toastId?: number): void {
  workStore.update((cur) => {
    if (!cur.undoToast) return cur;
    if (toastId !== undefined && cur.undoToast.id !== toastId) return cur;
    return { ...cur, undoToast: null };
  });
}

function rollbackOptimisticMutation(workId: string, toastId: number | null): void {
  // Unconditionally clear ALL optimistic overrides for `workId` and cancel any queued Undo
  // targeting this toast or workId so a failed forward call can never leave a stale Undo override stuck!
  clearOptimisticOverride(workId);
  if (toastId !== null) {
    pendingWorkUndosByToastId.delete(toastId);
  }
  for (const [tid, pending] of pendingWorkUndosByToastId.entries()) {
    if (pending.workId === workId) {
      pendingWorkUndosByToastId.delete(tid);
    }
  }
  const activeToast = workStore.get().undoToast;
  if (activeToast && (activeToast.id === toastId || activeToast.workId === workId)) {
    dismissWorkUndoToast(activeToast.id);
  }
}

async function refreshWorkAndFlow(gen: number): Promise<void> {
  if (gen !== workHostGeneration) return;
  const tasks: Promise<unknown>[] = [refreshFlow()];
  if (workStore.get().showDone || workStore.get().workItems !== null) {
    tasks.push(fetchWorkItems({ includeDone: workStore.get().showDone }).catch(() => null));
  }
  await Promise.all(tasks);
}

function isRevisionConflictMessage(message: string): boolean {
  return /\b(?:revision|stale)\b/i.test(message);
}

async function handleWorkMutationError(err: unknown, gen: number, workId: string | null): Promise<never> {
  const isConflict = err instanceof ApiError && err.status === 409;
  const message = err instanceof Error && err.message.trim() ? err.message.trim() : 'Work update failed';
  if (isConflict && gen === workHostGeneration) {
    const isRevConflict = isRevisionConflictMessage(message);
    await refreshWorkAndFlow(gen);
    if (gen === workHostGeneration) {
      if (isRevConflict) {
        workStore.update((cur) => ({
          ...cur,
          staleNotice: {
            workId,
            message: 'Updated in the background — refreshed to the latest state.',
          },
          error: cur.error?.workId === workId ? null : cur.error,
        }));
      } else {
        // Surface real domain 409 error text (e.g. already has open Goal, delegate conflict, archived)
        // instead of masking it behind a generic stale-revision notice.
        workStore.update((cur) => ({
          ...cur,
          error: { workId, message },
          staleNotice: cur.staleNotice?.workId === workId ? null : cur.staleNotice,
        }));
      }
    }
  } else if (gen === workHostGeneration) {
    workStore.update((cur) => ({ ...cur, error: { workId, message } }));
  }
  throw err;
}

/** Fetches projected Work Ledger items (`GET /api/work`) with monotonic sequence guarding against out-of-order responses. */
export async function fetchWorkItems(opts: FetchWorkItemsOptions = {}): Promise<WorkListResponse> {
  const gen = workHostGeneration;
  const seq = ++fetchWorkSeq;
  workStore.update((cur) => ({
    ...cur,
    loading: true,
    error: cur.error?.workId === null ? null : cur.error,
  }));
  try {
    const data = await fetchWorkItemsApi(opts);
    if (gen === workHostGeneration && seq === fetchWorkSeq) {
      workStore.update((cur) => ({
        ...cur,
        workItems: data.workItems ?? data.items ?? [],
        unlinkedActiveSessions: data.unlinkedActiveSessions ?? [],
        runningWorkCount: data.runningWorkCount ?? 0,
        loading: false,
        error: cur.error?.workId === null ? null : cur.error,
      }));
    }
    return data;
  } catch (err) {
    if (gen === workHostGeneration && seq === fetchWorkSeq) {
      const message = err instanceof Error ? err.message : 'Could not load work items';
      workStore.update((cur) => ({ ...cur, loading: false, error: { workId: null, message } }));
    }
    throw err;
  }
}

/** Creates a Work Ledger item (`POST /api/work`) with a stable `operationId` and hydrated `permissionMode` (never unhydrated `'super'`). */
export async function createWorkItem(req: CreateWorkItemRequest): Promise<CreateWorkItemResponse> {
  const gen = workHostGeneration;
  const operationId = req.operationId ?? makeWorkOperationId('work-create');
  const hydratedMode = getHydratedDefaultPermissionMode();
  const normalizedStartGoal =
    req.startGoal === true
      ? hydratedMode !== undefined
        ? { permissionMode: hydratedMode }
        : true
      : req.startGoal && typeof req.startGoal === 'object'
        ? {
            ...req.startGoal,
            ...(req.startGoal.permissionMode !== undefined
              ? { permissionMode: req.startGoal.permissionMode }
              : hydratedMode !== undefined
                ? { permissionMode: hydratedMode }
                : {}),
          }
        : undefined;

  clearMessagesForWork(null);
  try {
    const res = await postWorkItem({
      ...req,
      ...(normalizedStartGoal !== undefined ? { startGoal: normalizedStartGoal } : {}),
      operationId,
    });
    if (gen === workHostGeneration && res.workItem?.id) {
      workStore.update((cur) => ({ ...cur, selectedWorkId: res.workItem.id }));
    }
    await refreshWorkAndFlow(gen);
    return res;
  } catch (err) {
    return handleWorkMutationError(err, gen, null);
  }
}

export interface WorkMutationOptimisticOptions {
  /** Pre-mutation item snapshot used to build an exact 1-click Undo payload. */
  item?: FlowWorkItem;
  /** Optional custom toast label (defaults to `"Marked done"`, `"Reopened"`, `"Snoozed"`, `"Unsnoozed"`, `"Archived"`). */
  label?: string;
  /** Suppresses the Undo toast (used internally when executing an Undo reverse mutation). */
  skipUndoToast?: boolean;
}

function defaultStatusToastLabel(status: FlowWorkItem['status']): string {
  if (status === 'done') return 'Marked done';
  if (status === 'canceled') return 'Canceled';
  return 'Reopened';
}

function defaultSnoozeDurationMs(snooze: UpdateWorkItemPatch['snooze']): number {
  if (snooze && typeof snooze === 'object' && typeof snooze.durationMs === 'number' && snooze.durationMs > 0) {
    return snooze.durationMs;
  }
  return 15 * 60 * 1000;
}

function hasLossyReopenProvenance(item?: FlowWorkItem): boolean {
  if (!item) return false;
  return item.shippedAt !== undefined || Boolean(item.shippedBy?.trim());
}

async function dispatchReverseUndoPatch(
  toast: WorkUndoToast,
  expectedRevision: number,
  gen: number,
  expectedSnoozeVersion?: number,
): Promise<void> {
  if (gen !== workHostGeneration) return;
  const { workId, kind } = toast;
  const opId = makeWorkOperationId('work-undo');
  if (kind.type === 'status') {
    await updateWorkItem(
      workId,
      { status: kind.previousStatus, expectedRevision, operationId: opId },
      { skipUndoToast: true },
    );
    return;
  }
  if (kind.type === 'snooze') {
    const now = Date.now();
    const remainingMs =
      kind.previousSnoozedUntil !== undefined && kind.previousSnoozedUntil > now
        ? Math.max(60_000, Math.round(kind.previousSnoozedUntil - now))
        : null;
    await updateWorkItem(
      workId,
      {
        snooze: remainingMs !== null ? { durationMs: remainingMs } : false,
        expectedRevision,
        ...(expectedSnoozeVersion !== undefined ? { expectedSnoozeVersion } : {}),
        operationId: opId,
      },
      { skipUndoToast: true },
    );
    return;
  }
  const now = Date.now();
  const restoredSnoozeMs =
    kind.previousSnoozedUntil !== undefined && kind.previousSnoozedUntil > now
      ? Math.max(60_000, Math.round(kind.previousSnoozedUntil - now))
      : null;
  await updateWorkItem(
    workId,
    {
      archive: false,
      ...(restoredSnoozeMs !== null ? { snooze: { durationMs: restoredSnoozeMs } } : {}),
      expectedRevision,
      operationId: opId,
    },
    { skipUndoToast: true },
  );
}

/** Reverses the most recent optimistic Work mutation (0ms visual revert + server PATCH). */
export async function undoLastWorkMutation(): Promise<void> {
  const toast = workStore.get().undoToast;
  if (!toast) return;
  const gen = workHostGeneration;
  dismissWorkUndoToast(toast.id);
  clearMessagesForWork(toast.workId);

  // Immediately revert the optimistic overlay at 0ms.
  if (toast.kind.type === 'status') {
    const prevStatus = toast.kind.previousStatus;
    const prevDerived = toast.kind.previousDerivedState;
    setOptimisticOverride(toast.workId, toast.settledRevision ?? toast.baseRevision, (ov) => ({
      ...ov,
      status: prevStatus,
      derivedState: prevDerived,
    }));
  } else if (toast.kind.type === 'snooze') {
    const prevSnooze = toast.kind.previousSnoozedUntil ?? 0;
    setOptimisticOverride(toast.workId, toast.settledRevision ?? toast.baseRevision, (ov) => ({
      ...ov,
      snoozedUntil: prevSnooze,
    }));
  } else {
    const prevSnooze = toast.kind.previousSnoozedUntil;
    if (prevSnooze !== undefined && prevSnooze > Date.now()) {
      setOptimisticOverride(toast.workId, toast.settledRevision ?? toast.baseRevision, (ov) => ({
        ...ov,
        archived: false,
        snoozedUntil: prevSnooze,
      }));
    } else {
      clearOptimisticOverride(toast.workId);
    }
  }

  if (toast.forwardInFlight) {
    // Queue server reverse mutation to run as soon as the forward call settles with the real revision.
    pendingWorkUndosByToastId.set(toast.id, toast);
    return;
  }

  const expectedRevision = toast.settledRevision ?? toast.baseRevision + 1;
  await dispatchReverseUndoPatch(toast, expectedRevision, gen, toast.settledSnoozeVersion);
}

/** Updates a Work Ledger item (`PATCH /api/work/:id`) with 0ms optimistic overlay, `expectedRevision`, & Undo toast; auto-rolls back on 409/error. */
export async function updateWorkItem(
  workId: string,
  patch: UpdateWorkItemPatch,
  opts?: WorkMutationOptimisticOptions,
): Promise<WorkItemMutationResponse> {
  const gen = workHostGeneration;
  const operationId = patch.operationId ?? makeWorkOperationId('work-patch');
  const baseRevision = patch.expectedRevision ?? opts?.item?.revision ?? 0;

  let overrideSeq: number | null = null;
  let toastId: number | null = null;

  if (patch.status !== undefined) {
    const nextStatus = patch.status;
    overrideSeq = setOptimisticOverride(workId, baseRevision, (ov) => ({
      ...ov,
      status: nextStatus,
      derivedState: nextStatus,
    }));
    const isLossyReopen =
      nextStatus !== 'done' && nextStatus !== 'canceled' && hasLossyReopenProvenance(opts?.item);
    if (!opts?.skipUndoToast && !isLossyReopen) {
      const prevStatus = opts?.item?.status ?? (nextStatus === 'done' ? 'active' : 'done');
      const prevDerived = opts?.item?.derivedState ?? prevStatus;
      toastId = showWorkUndoToast({
        workId,
        label: opts?.label ?? defaultStatusToastLabel(nextStatus),
        kind: { type: 'status', previousStatus: prevStatus, previousDerivedState: prevDerived },
        baseRevision,
        forwardInFlight: true,
      });
    }
  } else if (patch.archive !== undefined) {
    const restoredSnooze =
      patch.snooze !== undefined && patch.snooze !== false && patch.snooze !== null
        ? Date.now() + defaultSnoozeDurationMs(patch.snooze)
        : undefined;
    overrideSeq = setOptimisticOverride(workId, baseRevision, (ov) => ({
      ...ov,
      archived: patch.archive === true,
      ...(restoredSnooze !== undefined ? { snoozedUntil: restoredSnooze } : {}),
    }));
  } else if (patch.snooze !== undefined) {
    const isUnsnooze = patch.snooze === false || patch.snooze === null;
    const snoozeUntil = isUnsnooze ? 0 : Date.now() + defaultSnoozeDurationMs(patch.snooze);
    overrideSeq = setOptimisticOverride(workId, baseRevision, (ov) => ({
      ...ov,
      snoozedUntil: snoozeUntil,
    }));
    if (!opts?.skipUndoToast) {
      toastId = showWorkUndoToast({
        workId,
        label: opts?.label ?? (isUnsnooze ? 'Unsnoozed' : 'Snoozed'),
        kind: { type: 'snooze', previousSnoozedUntil: opts?.item?.snoozedUntil },
        baseRevision,
        forwardInFlight: true,
      });
    }
  }

  const busyToken = acquireWorkBusy(workId);
  clearMessagesForWork(workId);
  try {
    const res = await patchWorkItem(workId, { ...patch, operationId });
    await refreshWorkAndFlow(gen);
    if (gen === workHostGeneration) {
      const settledRev = res.workItem?.revision ?? (patch.status !== undefined ? baseRevision + 1 : baseRevision);
      const settledSnoozeVer = res.snoozeVersion;
      const queuedUndo = toastId !== null ? pendingWorkUndosByToastId.get(toastId) : undefined;
      if (queuedUndo && toastId !== null) {
        pendingWorkUndosByToastId.delete(toastId);
        // Start reverse PATCH synchronously BEFORE `finally` runs so the reverse call acquires its own
        // busy token and `releaseWorkBusy(workId, busyToken)` never clears busy while Undo is in flight!
        void dispatchReverseUndoPatch(queuedUndo, settledRev, gen, settledSnoozeVer).catch(() => {});
        return res;
      }
      if (overrideSeq !== null) {
        clearOptimisticOverride(workId, overrideSeq);
      }
      if (toastId !== null) {
        workStore.update((cur) => {
          if (!cur.undoToast || cur.undoToast.id !== toastId) return cur;
          return {
            ...cur,
            undoToast: {
              ...cur.undoToast,
              settledRevision: settledRev,
              ...(settledSnoozeVer !== undefined ? { settledSnoozeVersion: settledSnoozeVer } : {}),
              forwardInFlight: false,
            },
          };
        });
      }
    }
    return res;
  } catch (err) {
    if (gen === workHostGeneration) {
      rollbackOptimisticMutation(workId, toastId);
    }
    return handleWorkMutationError(err, gen, workId);
  } finally {
    if (gen === workHostGeneration) releaseWorkBusy(workId, busyToken);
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
  const busyToken = acquireWorkBusy(sessionId);
  clearMessagesForWork(null);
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
    return handleWorkMutationError(err, gen, null);
  } finally {
    if (gen === workHostGeneration) releaseWorkBusy(sessionId, busyToken);
  }
}

/** Launches a Goal on a Work Ledger item (`POST /api/work/:id/goal`), forwarding `permissionMode` only when explicit or host-hydrated. */
export async function launchGoalOnWorkItem(
  workId: string,
  req: LaunchWorkGoalRequest = {},
): Promise<LaunchWorkGoalResponse> {
  const gen = workHostGeneration;
  const clientId = req.clientId ?? makeWorkOperationId('work-goal');
  const effectivePermissionMode = req.permissionMode ?? getHydratedDefaultPermissionMode();
  const busyToken = acquireWorkBusy(workId);
  clearMessagesForWork(workId);
  try {
    const res = await postWorkItemGoal(workId, {
      ...req,
      ...(effectivePermissionMode !== undefined ? { permissionMode: effectivePermissionMode } : {}),
      clientId,
    });
    await refreshWorkAndFlow(gen);
    return res;
  } catch (err) {
    return handleWorkMutationError(err, gen, workId);
  } finally {
    if (gen === workHostGeneration) releaseWorkBusy(workId, busyToken);
  }
}

/** Archives a Work Ledger item (`POST /api/work/:id/archive`) with 0ms optimistic hide, Undo toast, `expectedRevision`, & stable `operationId`; rolls back on 409/error. */
export async function archiveWorkItem(
  workId: string,
  expectedRevision?: number,
  operationId?: string,
  opts?: WorkMutationOptimisticOptions,
): Promise<WorkItemMutationResponse> {
  const gen = workHostGeneration;
  const opId = operationId ?? makeWorkOperationId('work-archive');
  const baseRevision = expectedRevision ?? opts?.item?.revision ?? 0;

  const overrideSeq = setOptimisticOverride(workId, baseRevision, (ov) => ({
    ...ov,
    archived: true,
  }));
  const toastId = opts?.skipUndoToast
    ? null
    : showWorkUndoToast({
        workId,
        label: opts?.label ?? 'Archived',
        kind: { type: 'archive', previousSnoozedUntil: opts?.item?.snoozedUntil },
        baseRevision,
        forwardInFlight: true,
      });

  workStore.update((cur) => (cur.openWorkId === workId ? { ...cur, openWorkId: null } : cur));
  const busyToken = acquireWorkBusy(workId);
  clearMessagesForWork(workId);
  try {
    const res = await postArchiveWorkItem(workId, {
      ...(expectedRevision !== undefined ? { expectedRevision } : {}),
      operationId: opId,
    });
    // Invalidate any pre-archive in-flight `fetchWorkItems` AND immediately evict the archived item from
    // any cached `workItems` snapshot so a stale response can NEVER resurrect an archived task/milestone.
    if (gen === workHostGeneration) {
      fetchWorkSeq += 1;
      workStore.update((cur) => {
        if (!cur.workItems) return cur;
        const nextItems = cur.workItems
          .filter((item) => item.id !== workId)
          .map((item) =>
            item.subItems.some((sub) => sub.id === workId)
              ? { ...item, subItems: item.subItems.filter((sub) => sub.id !== workId) }
              : item,
          );
        return { ...cur, workItems: nextItems };
      });
    }
    await refreshWorkAndFlow(gen);
    if (gen === workHostGeneration) {
      const settledRev = res.workItem?.revision ?? baseRevision + 1;
      const queuedUndo = toastId !== null ? pendingWorkUndosByToastId.get(toastId) : undefined;
      if (queuedUndo && toastId !== null) {
        pendingWorkUndosByToastId.delete(toastId);
        // Start unarchive synchronously BEFORE `finally` so busy token stays held while Undo runs!
        void dispatchReverseUndoPatch(queuedUndo, settledRev, gen).catch(() => {});
        return res;
      }
      clearOptimisticOverride(workId, overrideSeq);
      if (toastId !== null) {
        workStore.update((cur) => {
          if (!cur.undoToast || cur.undoToast.id !== toastId) return cur;
          return {
            ...cur,
            undoToast: { ...cur.undoToast, settledRevision: settledRev, forwardInFlight: false },
          };
        });
      }
    }
    return res;
  } catch (err) {
    if (gen === workHostGeneration) {
      rollbackOptimisticMutation(workId, toastId);
    }
    return handleWorkMutationError(err, gen, workId);
  } finally {
    if (gen === workHostGeneration) releaseWorkBusy(workId, busyToken);
  }
}
