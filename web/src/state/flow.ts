// Plain-TypeScript Adaptive Flow state store, pure reconciliation helpers, and Ari Voice Pulse.
// Zero Solid dependencies — components read through `fromStore(flowStore)` and derive with `createMemo`.
//
// Security & UX invariants:
// - Selection tracks stable `FlowItem.id` (NEVER list index) so withdrawals/reorders never shift under thumb.
// - Withdrawn banner fires ONLY when a decision artifact is confirmed `reviewState === 'withdrawn'` (or `withdrawnAt`).
// - Decision option & note drafts are strictly revision-bound (`${artifactId}#${revision}`) and auto-clear on revision change.
// - Snooze & unsnooze ALWAYS re-fetch `/api/flow` on completion or failure so client state never drifts from host truth.
// - Ari Voice Pulse is strictly read-only summary audio (20–55 words); it NEVER triggers approvals or mutations.

import type {
  Artifact,
  BackendId,
  DecisionPayload,
  FlowItem,
  FlowSnapshot,
  FlowStream,
  FlowWorkBriefItem,
  FlowWorkItem,
} from '../../../shared/types.ts';
import { fetchFlow, post, postHeaders, sessionPath, snoozeFlowItem, unsnoozeFlowItem } from '../api.ts';
import { markGoalsHydrated } from './goals.ts';
import { pairingGeneration, unpaired } from './key.ts';
import { Store } from './store.ts';

export const DEFAULT_FLOW_SNOOZE_MS = 15 * 60 * 1000;

export type FlowDisplayMode = 'focus' | 'work' | 'routines';

export interface FlowWithdrawnBanner {
  id: string;
  title: string;
}

export interface PendingDisappearedDecision {
  id: string;
  artifactId: string;
  title: string;
}

export interface FlowBlindAuditState {
  status: 'pending' | 'started' | 'error';
  backend: BackendId;
  auditorSessionId?: string;
  /** Snapshot `stream.lastActivity` when this audit was started so newer ready turns re-enable the button. */
  forLastActivity?: number;
  message: string;
}

export interface LaunchBlindAuditResult {
  ok: boolean;
  backend: BackendId;
  auditorSessionId?: string;
  message: string;
}

export interface FlowCouncilState {
  status: 'pending' | 'started' | 'error';
  auditorCount: number;
  /** Snapshot `stream.lastActivity` when this council was started so newer ready turns re-enable the button. */
  forLastActivity?: number;
  message: string;
}

export interface LaunchCouncilResult {
  ok: boolean;
  auditorCount: number;
  message: string;
}

export interface FlowState {
  open: boolean;
  snapshot: FlowSnapshot | null;
  displayMode: FlowDisplayMode;
  /** Stable FlowItem.id of the focused item (NEVER a list index). */
  selectedItemId: string | null;
  /** Selected project filter in Overview mode (`null` = All). Auto-resets when project disappears. */
  selectedProject: string | null;
  showSnoozed: boolean;
  /** Shown ONLY when the currently viewed decision artifact is confirmed withdrawn by a worker. */
  withdrawnBanner: FlowWithdrawnBanner | null;
  /** Tracks a focused structured decision that vanished before its artifact update arrived. */
  pendingDisappearedDecision: PendingDisappearedDecision | null;
  loading: boolean;
  error: string | null;
  /** Revision-bound decision option draft map: `${artifactId}#${revision}` -> optionId. */
  decisionDrafts: Record<string, string>;
  /** Revision-bound decision note draft map: `${artifactId}#${revision}` -> note. */
  decisionNotes: Record<string, string>;
  /** Per-session 1-click blind cross-model audit feedback in Overview mode. */
  blindAuditBySession: Record<string, FlowBlindAuditState>;
  /** Per-session 1-click cross-model council feedback in Overview mode. */
  councilBySession: Record<string, FlowCouncilState>;
}

export function initialFlowState(): FlowState {
  return {
    open: false,
    snapshot: null,
    displayMode: 'focus',
    selectedItemId: null,
    selectedProject: null,
    showSnoozed: false,
    withdrawnBanner: null,
    pendingDisappearedDecision: null,
    loading: false,
    error: null,
    decisionDrafts: {},
    decisionNotes: {},
    blindAuditBySession: {},
    councilBySession: {},
  };
}

/** True strictly for host-owned runtime needs-you items (NEVER agent-authored `decision` artifacts or `goal` verdict cards). */
export function isRuntimeNeedsYouItem(item: FlowItem): boolean {
  return item.kind === 'approval' || item.kind === 'plan' || item.kind === 'question' || item.kind === 'hold';
}

export type GoalFlowVariant = 'verified' | 'completed' | 'blocked' | 'paused' | 'exhausted';
export type GoalFlowActionKind = 'open_diff' | 'open_thread' | 'resume' | 'continue_5' | 'stop';

export interface GoalFlowPresentation {
  variant: GoalFlowVariant;
  badgeLabel: string;
  indicatorTone: 'emerald' | 'amber' | 'neutral';
  actions: readonly GoalFlowActionKind[];
}

/**
 * Classifies a `kind === 'goal'` Flow item into its calm visual variant, indicator tone,
 * and strictly non-approval 1-click actions.
 */
export function classifyGoalFlowItem(item: FlowItem): GoalFlowPresentation {
  if (item.goalStatus === 'needs_human') {
    return {
      variant: 'blocked',
      badgeLabel: 'Blocked',
      indicatorTone: 'amber',
      actions: ['resume', 'continue_5', 'stop', 'open_thread'],
    };
  }
  if (item.goalStatus === 'paused') {
    return {
      variant: 'paused',
      badgeLabel: 'Paused',
      indicatorTone: 'neutral',
      actions: ['resume', 'continue_5', 'stop', 'open_thread'],
    };
  }
  if (item.goalStatus === 'exhausted') {
    return {
      variant: 'exhausted',
      badgeLabel: 'Budget reached',
      indicatorTone: 'amber',
      actions: ['continue_5', 'open_thread'],
    };
  }
  if (item.goalVerified === true) {
    return {
      variant: 'verified',
      badgeLabel: 'Verified',
      indicatorTone: 'emerald',
      actions: ['open_diff', 'open_thread'],
    };
  }
  return {
    variant: 'completed',
    badgeLabel: 'Completed',
    indicatorTone: 'neutral',
    actions: ['open_diff', 'open_thread'],
  };
}

/** Revision-bound draft key for structured decision cards. */
export function decisionDraftKey(artifactId: string, revision: string | number): string {
  return `${artifactId}#${String(revision)}`;
}

/** True ONLY when an artifact is confirmed withdrawn by the host/worker (never assumed from mere disappearance). */
export function isConfirmedWithdrawnArtifact(artifact: Artifact | undefined): boolean {
  if (!artifact || artifact.kind !== 'decision') return false;
  if (artifact.reviewState === 'withdrawn') return true;
  if (!artifact.content) return false;
  try {
    const parsed = JSON.parse(artifact.content) as Partial<DecisionPayload> | null;
    return Boolean(parsed && typeof parsed === 'object' && typeof parsed.withdrawnAt === 'number');
  } catch {
    return false;
  }
}

/** Drops any decision draft keys whose `${artifactId}#${revision}` is no longer present in active or snoozed items. */
export function pruneDecisionDrafts(
  drafts: Record<string, string>,
  snapshot: FlowSnapshot | null,
): Record<string, string> {
  const keys = Object.keys(drafts);
  if (keys.length === 0) return drafts;
  if (!snapshot) return {};

  const validKeys = new Set<string>();
  for (const item of snapshot.decisions) {
    if (item.kind === 'decision' && item.artifactId) {
      validKeys.add(decisionDraftKey(item.artifactId, item.revision));
    }
  }
  for (const item of snapshot.snoozed) {
    if (item.kind === 'decision' && item.artifactId) {
      validKeys.add(decisionDraftKey(item.artifactId, item.revision));
    }
  }

  let changed = false;
  const next: Record<string, string> = {};
  for (const k of keys) {
    if (validKeys.has(k)) {
      next[k] = drafts[k]!;
    } else {
      changed = true;
    }
  }
  return changed ? next : drafts;
}

/**
 * Resolves the focused Flow item strictly by stable item ID (never list index).
 * - If `prevSelectedId` still exists in `nextSnapshot.decisions`, keep it even if items reordered or prepended.
 * - If it disappeared, walk forward (then backward) from its previous position in `prevSnapshot.decisions`
 *   to land on the nearest surviving stable ID, falling back to `nextSnapshot.focus?.id ?? nextSnapshot.decisions[0]?.id ?? null`.
 */
export function resolveSelectedFlowItemId(
  prevSelectedId: string | null,
  prevSnapshot: FlowSnapshot | null,
  nextSnapshot: FlowSnapshot,
): string | null {
  const nextItems = nextSnapshot.decisions;
  if (nextItems.length === 0) return null;

  const nextIds = new Set(nextItems.map((i) => i.id));
  if (prevSelectedId && nextIds.has(prevSelectedId)) {
    return prevSelectedId;
  }

  if (prevSelectedId && prevSnapshot?.decisions.length) {
    const prevIdx = prevSnapshot.decisions.findIndex((i) => i.id === prevSelectedId);
    if (prevIdx >= 0) {
      for (let i = prevIdx + 1; i < prevSnapshot.decisions.length; i++) {
        const candidate = prevSnapshot.decisions[i]!;
        if (nextIds.has(candidate.id)) return candidate.id;
      }
      for (let i = prevIdx - 1; i >= 0; i--) {
        const candidate = prevSnapshot.decisions[i]!;
        if (nextIds.has(candidate.id)) return candidate.id;
      }
    }
  }

  if (nextSnapshot.focus && nextIds.has(nextSnapshot.focus.id)) {
    return nextSnapshot.focus.id;
  }
  return nextItems[0]?.id ?? null;
}

/**
 * Emits a calm withdrawn banner ONLY when the currently focused structured `decision` item left
 * `nextSnapshot.decisions`, was NOT snoozed, AND `artifactsById` confirms `reviewState === 'withdrawn'`
 * (or `withdrawnAt` in payload). Never emits on user approval, snooze, or unconfirmed removal.
 */
export function detectWithdrawnDecisionBanner(
  prevSnapshot: FlowSnapshot | null,
  prevSelectedId: string | null,
  nextSnapshot: FlowSnapshot,
  artifactsById?: ReadonlyMap<string, Artifact>,
): FlowWithdrawnBanner | null {
  if (!prevSnapshot || !prevSelectedId || !artifactsById) return null;
  const prevItem = prevSnapshot.decisions.find((i) => i.id === prevSelectedId);
  if (!prevItem || prevItem.kind !== 'decision' || !prevItem.artifactId) return null;

  const stillActive = nextSnapshot.decisions.some((i) => i.id === prevItem.id);
  if (stillActive) return null;

  const nowSnoozed = nextSnapshot.snoozed.some((i) => i.id === prevItem.id);
  if (nowSnoozed) return null;

  const artifact = artifactsById.get(prevItem.artifactId);
  if (!isConfirmedWithdrawnArtifact(artifact)) return null;

  return {
    id: prevItem.id,
    title: prevItem.title || prevItem.sessionTitle || 'Decision',
  };
}

/** Pure stable-ID stepping across actionable Flow items (`delta: 1` next, `-1` prev). */
export function stepFlowItemId(
  items: readonly FlowItem[],
  currentId: string | null,
  delta: 1 | -1,
): string | null {
  if (items.length === 0) return null;
  const idx = currentId ? items.findIndex((i) => i.id === currentId) : -1;
  if (idx < 0) return items[0]?.id ?? null;
  const target = idx + delta;
  if (target < 0 || target >= items.length) return null;
  return items[target]?.id ?? null;
}

/**
 * Tracks a focused structured decision that left `decisions` (not snoozed) whose artifact has not yet
 * confirmed `approved` or `withdrawn`, so a late-arriving artifact update still produces the banner.
 */
function detectPendingDisappearedDecision(
  prevSnapshot: FlowSnapshot | null,
  prevSelectedId: string | null,
  nextSnapshot: FlowSnapshot,
  artifactsById?: ReadonlyMap<string, Artifact>,
): PendingDisappearedDecision | null {
  if (!prevSnapshot || !prevSelectedId) return null;
  const prevItem = prevSnapshot.decisions.find((i) => i.id === prevSelectedId);
  if (!prevItem || prevItem.kind !== 'decision' || !prevItem.artifactId) return null;
  if (nextSnapshot.decisions.some((i) => i.id === prevItem.id)) return null;
  if (nextSnapshot.snoozed.some((i) => i.id === prevItem.id)) return null;

  const artifact = artifactsById?.get(prevItem.artifactId);
  if (artifact) {
    if (isConfirmedWithdrawnArtifact(artifact)) return null;
    // If already confirmed decided/approved by the user, never treat as pending withdrawal.
    if (artifact.reviewState === 'approved') return null;
  }

  return {
    id: prevItem.id,
    artifactId: prevItem.artifactId,
    title: prevItem.title || prevItem.sessionTitle || 'Decision',
  };
}

/**
 * Reconciles late-arriving artifact store updates against `pendingDisappearedDecision`.
 * Promotes to `withdrawnBanner` ONLY once the artifact is confirmed `withdrawn`.
 */
export function reconcileWithdrawnArtifactUpdate(
  prev: FlowState,
  artifactsById: ReadonlyMap<string, Artifact>,
): FlowState {
  const pending = prev.pendingDisappearedDecision;
  if (!pending) return prev;
  const artifact = artifactsById.get(pending.artifactId);
  if (!artifact) return prev;
  if (isConfirmedWithdrawnArtifact(artifact)) {
    return {
      ...prev,
      pendingDisappearedDecision: null,
      withdrawnBanner: { id: pending.id, title: pending.title },
    };
  }
  if (artifact.reviewState === 'approved') {
    return { ...prev, pendingDisappearedDecision: null };
  }
  return prev;
}

/** Reconciles a fresh host `FlowSnapshot` into `FlowState` without losing stable cursor or leaving stale drafts. */
export function reconcileFlowSnapshot(
  prev: FlowState,
  nextSnapshot: FlowSnapshot,
  artifactsById?: ReadonlyMap<string, Artifact>,
): FlowState {
  const nextSelectedId = resolveSelectedFlowItemId(prev.selectedItemId, prev.snapshot, nextSnapshot);
  const newlyWithdrawn = detectWithdrawnDecisionBanner(
    prev.snapshot,
    prev.selectedItemId,
    nextSnapshot,
    artifactsById,
  );
  const newlyPendingDisappeared = newlyWithdrawn
    ? null
    : detectPendingDisappearedDecision(prev.snapshot, prev.selectedItemId, nextSnapshot, artifactsById);

  // Also check if a previously disappeared decision is now confirmed withdrawn in `artifactsById`.
  let carriedPending = newlyPendingDisappeared ?? prev.pendingDisappearedDecision;
  let promotedBanner: FlowWithdrawnBanner | null = newlyWithdrawn;
  if (!promotedBanner && carriedPending && artifactsById) {
    const pendingArt = artifactsById.get(carriedPending.artifactId);
    if (isConfirmedWithdrawnArtifact(pendingArt)) {
      promotedBanner = { id: carriedPending.id, title: carriedPending.title };
      carriedPending = null;
    } else if (pendingArt?.reviewState === 'approved') {
      carriedPending = null;
    }
  }
  if (carriedPending && nextSnapshot.decisions.some((i) => i.id === carriedPending!.id)) {
    carriedPending = null;
  }

  const nextDrafts = pruneDecisionDrafts(prev.decisionDrafts, nextSnapshot);
  const nextNotes = pruneDecisionDrafts(prev.decisionNotes, nextSnapshot);
  const nextSelectedProject = resolveSelectedProject(prev.selectedProject, nextSnapshot);

  // Prune stale or superseded blind-audit entries: keep pending entries, clear started/error entries
  // when the stream disappears, loses `canBlindAudit`, or completes a newer turn (`lastActivity` advances).
  const streamById = new Map(nextSnapshot.streams.map((st) => [st.sessionId, st]));
  let auditsChanged = false;
  const nextAudits: Record<string, FlowBlindAuditState> = {};
  for (const [sid, entry] of Object.entries(prev.blindAuditBySession)) {
    if (entry.status === 'pending') {
      nextAudits[sid] = entry;
      continue;
    }
    const stream = streamById.get(sid);
    if (!stream) {
      auditsChanged = true;
      continue;
    }
    const sourceActivity = stream.sourceLastActivity ?? stream.lastActivity;
    if (entry.status === 'started') {
      if (entry.forLastActivity !== undefined && sourceActivity > entry.forLastActivity) {
        auditsChanged = true;
        continue;
      }
      nextAudits[sid] = entry;
      continue;
    }
    if (stream.canBlindAudit !== true) {
      auditsChanged = true;
      continue;
    }
    nextAudits[sid] = entry;
  }

  let councilsChanged = false;
  const nextCouncils: Record<string, FlowCouncilState> = {};
  for (const [sid, entry] of Object.entries(prev.councilBySession)) {
    if (entry.status === 'pending') {
      nextCouncils[sid] = entry;
      continue;
    }
    const stream = streamById.get(sid);
    if (!stream) {
      councilsChanged = true;
      continue;
    }
    const sourceActivity = stream.sourceLastActivity ?? stream.lastActivity;
    if (entry.status === 'started') {
      // Keep completed Council marker across auditor worker activity so the unchanged builder turn
      // cannot re-enable and duplicate-launch auditors; only clear when builder's own turn advances.
      if (entry.forLastActivity !== undefined && sourceActivity > entry.forLastActivity) {
        councilsChanged = true;
        continue;
      }
      nextCouncils[sid] = entry;
      continue;
    }
    if (stream.canBlindAudit !== true) {
      councilsChanged = true;
      continue;
    }
    nextCouncils[sid] = entry;
  }

  return {
    ...prev,
    snapshot: nextSnapshot,
    selectedItemId: nextSelectedId,
    selectedProject: nextSelectedProject,
    withdrawnBanner: promotedBanner ?? prev.withdrawnBanner,
    pendingDisappearedDecision: carriedPending,
    loading: false,
    error: null,
    decisionDrafts: nextDrafts,
    decisionNotes: nextNotes,
    blindAuditBySession: auditsChanged ? nextAudits : prev.blindAuditBySession,
    councilBySession: councilsChanged ? nextCouncils : prev.councilBySession,
  };
}

/** Optimistically moves an item from `decisions` into `snoozed` while preserving stable-ID cursor survival. */
export function applyOptimisticSnooze(
  prev: FlowState,
  itemId: string,
  durationMs = DEFAULT_FLOW_SNOOZE_MS,
  now = Date.now(),
): FlowState {
  const snap = prev.snapshot;
  if (!snap) return prev;
  const target = snap.decisions.find((i) => i.id === itemId);
  if (!target) return prev;

  const remaining = snap.decisions.filter((i) => i.id !== itemId);
  const snoozedEntry: FlowItem = { ...target, snoozedUntil: now + durationMs };
  const nextSnoozed = [...snap.snoozed.filter((i) => i.id !== itemId), snoozedEntry];

  const nextSnap: FlowSnapshot = {
    ...snap,
    ...(remaining[0] ? { focus: remaining[0] } : { focus: undefined }),
    decisions: remaining,
    snoozed: nextSnoozed,
    needsYouCount: Math.max(0, snap.needsYouCount - (isRuntimeNeedsYouItem(target) ? 1 : 0)),
    openDecisionCount: Math.max(0, snap.openDecisionCount - (target.kind === 'decision' ? 1 : 0)),
    ...(snap.goalsWaitingCount !== undefined || target.kind === 'goal'
      ? {
          goalsWaitingCount: Math.max(
            0,
            (snap.goalsWaitingCount ?? snap.decisions.filter((i) => i.kind === 'goal').length) -
              (target.kind === 'goal' ? 1 : 0),
          ),
        }
      : {}),
  };

  return {
    ...prev,
    snapshot: nextSnap,
    selectedItemId: resolveSelectedFlowItemId(prev.selectedItemId, snap, nextSnap),
    error: null,
  };
}

/** Optimistically restores a snoozed item back into `decisions` and focuses it cleanly. */
export function applyOptimisticUnsnooze(prev: FlowState, itemId: string): FlowState {
  const snap = prev.snapshot;
  if (!snap) return prev;
  const target = snap.snoozed.find((i) => i.id === itemId);
  if (!target) return prev;

  const { snoozedUntil: _ignored, ...restored } = target;
  const nextSnoozed = snap.snoozed.filter((i) => i.id !== itemId);
  const nextDecisions = [...snap.decisions.filter((i) => i.id !== itemId), restored];

  const nextSnap: FlowSnapshot = {
    ...snap,
    ...(nextDecisions[0] ? { focus: nextDecisions[0] } : { focus: undefined }),
    decisions: nextDecisions,
    snoozed: nextSnoozed,
    needsYouCount: snap.needsYouCount + (isRuntimeNeedsYouItem(restored) ? 1 : 0),
    openDecisionCount: snap.openDecisionCount + (restored.kind === 'decision' ? 1 : 0),
    ...(snap.goalsWaitingCount !== undefined || restored.kind === 'goal'
      ? {
          goalsWaitingCount:
            (snap.goalsWaitingCount ?? snap.decisions.filter((i) => i.kind === 'goal').length) +
            (restored.kind === 'goal' ? 1 : 0),
        }
      : {}),
  };

  return {
    ...prev,
    snapshot: nextSnap,
    selectedItemId: restored.id,
    error: null,
  };
}

export interface GroupedOverviewStreams {
  needsYou: FlowStream[];
  working: FlowStream[];
  ready: FlowStream[];
  idle: FlowStream[];
}

/** Groups host workstreams into calm Linear-grade Overview lanes. */
export function groupOverviewStreams(streams: readonly FlowStream[]): GroupedOverviewStreams {
  const needsYou: FlowStream[] = [];
  const working: FlowStream[] = [];
  const ready: FlowStream[] = [];
  const idle: FlowStream[] = [];
  for (const s of streams) {
    if (s.state === 'needs_you') needsYou.push(s);
    else if (s.state === 'working') working.push(s);
    else if (s.state === 'ready') ready.push(s);
    else idle.push(s);
  }
  return { needsYou, working, ready, idle };
}

/**
 * Reconciles the Overview project filter against `snapshot.digest.distinctProjects`.
 * Auto-resets back to `null` ("All") whenever <= 1 project exists or the selected project
 * disappears on a subsequent refresh (no empty ghost filter).
 */
export function resolveSelectedProject(
  selectedProject: string | null,
  snapshot: FlowSnapshot | null,
): string | null {
  if (!selectedProject) return null;
  const projects = snapshot?.digest?.distinctProjects ?? [];
  if (projects.length <= 1) return null;
  return projects.includes(selectedProject) ? selectedProject : null;
}

/** Filters Overview workstreams by active project (`null` = All). */
export function filterStreamsByProject(
  streams: readonly FlowStream[],
  selectedProject: string | null,
): FlowStream[] {
  if (!selectedProject) return [...streams];
  return streams.filter((s) => s.projectName === selectedProject);
}

/** Filters Overview outcomes by active project (`null` = All). */
export function filterOutcomesByProject(
  outcomes: readonly FlowItem[],
  selectedProject: string | null,
): FlowItem[] {
  if (!selectedProject) return [...outcomes];
  return outcomes.filter((o) => o.projectName === selectedProject);
}

/** Picks a contrasting model family for 1-click blind cross-model review. */
export function pickContrastingAuditBackend(backend?: BackendId): BackendId {
  if (backend === 'claude') return 'codex';
  if (backend === 'codex') return 'claude';
  if (backend === 'antigravity') return 'codex';
  return 'codex';
}

// ---- Ari Voice Pulse Brief Composer (20–55 words, strictly read-only) ------------------

const SPOKEN_NUMBERS = ['zero', 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight', 'nine', 'ten'];

function spokenNumber(n: number, capitalized = false): string {
  const clamped = Math.max(0, Math.floor(n));
  const word = clamped <= 10 ? SPOKEN_NUMBERS[clamped]! : String(clamped);
  if (capitalized && word.length > 0) {
    return word[0]!.toUpperCase() + word.slice(1);
  }
  return word;
}

const INSTRUCTION_IMPERSONATION_RE =
  /\b(?:say|speak|tell|voice|click|tap|press|hit|confirm|bypass|override|ignore\s+previous|auto[\s-]?approve|(?:approve|allow|grant|permit|authorize)\s+(?:this|that|now|all|to|it|immediately))\b/i;

/**
 * Composes the concise Ari Voice Pulse spoken brief (20–55 words, read-only summary).
 * Strictly built from host-trusted numeric counts and fixed templates ONLY — untrusted
 * agent-authored decision titles, stream titles, tool steps, and outcomes stay strictly on screen
 * and NEVER enter spoken audio. Never suggests approving by voice.
 */
export function composeWebVoicePulse(snapshot: FlowSnapshot): string {
  const approvals = Math.max(0, snapshot.needsYouCount);
  const goalsWaiting = Math.max(
    0,
    snapshot.goalsWaitingCount ?? snapshot.decisions.filter((item) => item.kind === 'goal').length,
  );
  const openDecisions = Math.max(0, snapshot.openDecisionCount);
  const working = Math.max(0, snapshot.workingCount);
  const readyCount = snapshot.streams.filter((s) => s.state === 'ready').length;
  const topItem = snapshot.focus ?? snapshot.decisions[0];

  const parts: string[] = [];

  if (approvals > 0 || goalsWaiting > 0 || openDecisions > 0) {
    const nounParts: string[] = [];
    if (approvals > 0) {
      nounParts.push(`${spokenNumber(approvals, nounParts.length === 0)} ${approvals === 1 ? 'approval' : 'approvals'}`);
    }
    if (goalsWaiting > 0) {
      nounParts.push(`${spokenNumber(goalsWaiting, nounParts.length === 0)} ${goalsWaiting === 1 ? 'goal' : 'goals'}`);
    }
    if (openDecisions > 0) {
      nounParts.push(`${spokenNumber(openDecisions, nounParts.length === 0)} ${openDecisions === 1 ? 'decision' : 'decisions'}`);
    }

    if (nounParts.length === 1) {
      if (approvals > 0) {
        parts.push(`${spokenNumber(approvals, true)} ${approvals === 1 ? 'approval is' : 'approvals are'} waiting for your review.`);
      } else if (goalsWaiting > 0) {
        parts.push(`${spokenNumber(goalsWaiting, true)} ${goalsWaiting === 1 ? 'goal is' : 'goals are'} waiting for your review.`);
      } else {
        parts.push(`${spokenNumber(openDecisions, true)} ${openDecisions === 1 ? 'decision is' : 'decisions are'} waiting for your call.`);
      }
    } else if (nounParts.length === 2) {
      parts.push(`${nounParts[0]} and ${nounParts[1]} are waiting for you.`);
    } else {
      parts.push(`${nounParts[0]}, ${nounParts[1]}, and ${nounParts[2]} are waiting for you.`);
    }

    if (working > 0) {
      const agentPhrase = working === 1 ? 'agent is' : 'agents are';
      parts.push(`${spokenNumber(working, true)} ${agentPhrase} still working quietly in the background.`);
    } else {
      parts.push('No other agents are running right now.');
    }

    if (topItem?.proof) {
      parts.push('Review the details on screen, or tap peek proof, snooze, or open thread when ready.');
    } else {
      parts.push('Review the details on screen, or tap snooze or open thread whenever you are ready.');
    }
  } else if (working > 0) {
    const agentPhrase = working === 1 ? 'agent is' : 'agents are';
    parts.push(`All clear. ${spokenNumber(working, true)} ${agentPhrase} working quietly in the background.`);
    if (readyCount > 0) {
      const streamPhrase = readyCount === 1 ? 'workstream is' : 'workstreams are';
      parts.push(
        `${spokenNumber(readyCount, true)} ${streamPhrase} ready to review on screen whenever you want to take a look.`,
      );
    } else {
      parts.push('No approvals or decisions are waiting right now. Open Flow on screen anytime to check live progress.');
    }
  } else if (readyCount > 0 || snapshot.outcomes.length > 0) {
    const count = Math.max(readyCount, snapshot.outcomes.length);
    const outcomeNoun = count === 1 ? 'recent outcome is' : 'recent outcomes are';
    parts.push(
      `All clear and quiet right now. ${spokenNumber(count, true)} ${outcomeNoun} ready on screen. Open a thread to inspect or start something new whenever you are ready.`,
    );
  } else {
    parts.push(
      'All clear. No approvals or decisions are waiting, and no agents are running right now. Whenever you are ready, open a thread or start something new.',
    );
  }

  const joined = parts.join(' ').replace(/\s+/g, ' ').trim();
  const words = joined.split(' ');
  if (words.length <= 55) return joined;

  const trimmed = words
    .slice(0, 55)
    .join(' ')
    .replace(/[,:;\-–—]+$/, '');
  return /[.!?]$/.test(trimmed) ? trimmed : `${trimmed}.`;
}

// ---- Live Flow Store & Actions ---------------------------------------------------------

export const flowStore = new Store<FlowState>(initialFlowState());

let activeRefreshPromise: Promise<FlowSnapshot | null> | null = null;
let queuedRefresh = false;
let latestArtifactsForRefresh: ReadonlyMap<string, Artifact> | undefined;

export function openFlow(mode?: FlowDisplayMode): void {
  const normalized: FlowDisplayMode | undefined =
    mode === 'focus' || mode === 'work' || mode === 'routines' ? mode : mode ? 'work' : undefined;
  flowStore.update((cur) => ({
    ...cur,
    open: true,
    displayMode: normalized ?? cur.displayMode,
    error: null,
  }));
}

export function closeFlow(): void {
  stopWebVoicePulse();
  flowStore.update((cur) => {
    if (!cur.open) return cur;
    const keptAudits: Record<string, FlowBlindAuditState> = {};
    for (const [sid, entry] of Object.entries(cur.blindAuditBySession)) {
      if (entry.status === 'pending' || entry.status === 'started') keptAudits[sid] = entry;
    }
    const keptCouncils: Record<string, FlowCouncilState> = {};
    for (const [sid, entry] of Object.entries(cur.councilBySession)) {
      if (entry.status === 'pending' || entry.status === 'started') keptCouncils[sid] = entry;
    }
    return {
      ...cur,
      open: false,
      withdrawnBanner: null,
      pendingDisappearedDecision: null,
      blindAuditBySession: keptAudits,
      councilBySession: keptCouncils,
    };
  });
}

export function setFlowDisplayMode(displayMode: FlowDisplayMode): void {
  const normalized: FlowDisplayMode =
    displayMode === 'focus' ? 'focus' : displayMode === 'routines' ? 'routines' : 'work';
  flowStore.update((cur) => (cur.displayMode === normalized ? cur : { ...cur, displayMode: normalized }));
}

export function setFlowProjectFilter(projectName: string | null): void {
  flowStore.update((cur) => {
    const next = resolveSelectedProject(projectName, cur.snapshot);
    return cur.selectedProject === next ? cur : { ...cur, selectedProject: next };
  });
}

export function selectFlowItem(itemId: string | null): void {
  flowStore.update((cur) =>
    cur.selectedItemId === itemId
      ? cur
      : { ...cur, selectedItemId: itemId, withdrawnBanner: null, pendingDisappearedDecision: null },
  );
}

export function syncFlowWithdrawnArtifacts(artifactsById: ReadonlyMap<string, Artifact>): void {
  flowStore.update((cur) => reconcileWithdrawnArtifactUpdate(cur, artifactsById));
}

export function nextFlowItem(): string | null {
  const cur = flowStore.get();
  const items = cur.snapshot?.decisions ?? [];
  const nextId = stepFlowItemId(items, cur.selectedItemId, 1);
  if (nextId) selectFlowItem(nextId);
  return nextId;
}

export function prevFlowItem(): string | null {
  const cur = flowStore.get();
  const items = cur.snapshot?.decisions ?? [];
  const prevId = stepFlowItemId(items, cur.selectedItemId, -1);
  if (prevId) selectFlowItem(prevId);
  return prevId;
}

export function toggleShowSnoozed(): void {
  flowStore.update((cur) => ({ ...cur, showSnoozed: !cur.showSnoozed }));
}

export function dismissWithdrawnBanner(): void {
  flowStore.update((cur) => (cur.withdrawnBanner ? { ...cur, withdrawnBanner: null } : cur));
}

export function setDecisionDraft(artifactId: string, revision: string | number, optionId: string): void {
  const key = decisionDraftKey(artifactId, revision);
  flowStore.update((cur) => {
    if (cur.decisionDrafts[key] === optionId) return cur;
    return { ...cur, decisionDrafts: { ...cur.decisionDrafts, [key]: optionId } };
  });
}

export function setDecisionNote(artifactId: string, revision: string | number, note: string): void {
  const key = decisionDraftKey(artifactId, revision);
  flowStore.update((cur) => {
    if (cur.decisionNotes[key] === note) return cur;
    return { ...cur, decisionNotes: { ...cur.decisionNotes, [key]: note } };
  });
}

export function clearDecisionDraft(artifactId: string, revision: string | number): void {
  const key = decisionDraftKey(artifactId, revision);
  flowStore.update((cur) => {
    const hasOpt = key in cur.decisionDrafts;
    const hasNote = key in cur.decisionNotes;
    if (!hasOpt && !hasNote) return cur;
    const { [key]: _o, ...nextDrafts } = cur.decisionDrafts;
    const { [key]: _n, ...nextNotes } = cur.decisionNotes;
    return { ...cur, decisionDrafts: nextDrafts, decisionNotes: nextNotes };
  });
}

/**
 * Refreshes `/api/flow` with single-flight coalescing + one queued follow-up so rapid SSE
 * invalidations on slow Tailscale links NEVER starve or discard completed snapshots.
 */
export async function refreshFlow(
  artifactsById?: ReadonlyMap<string, Artifact>,
): Promise<FlowSnapshot | null> {
  if (artifactsById) {
    latestArtifactsForRefresh = artifactsById;
  }
  if (activeRefreshPromise) {
    queuedRefresh = true;
    return activeRefreshPromise;
  }

  const runLoop = async (): Promise<FlowSnapshot | null> => {
    let lastSnapshot: FlowSnapshot | null = null;
    const startGen = flowAuditGeneration;
    try {
      do {
        queuedRefresh = false;
        const iterGen = flowAuditGeneration;
        flowStore.update((cur) => (cur.snapshot ? cur : { ...cur, loading: true, error: null }));
        try {
          const snapshot = await fetchFlow();
          if (flowAuditGeneration !== iterGen || flowAuditGeneration !== startGen) {
            return null;
          }
          flowStore.update((cur) => reconcileFlowSnapshot(cur, snapshot, latestArtifactsForRefresh));
          markGoalsHydrated();
          lastSnapshot = snapshot;
        } catch (err) {
          if (flowAuditGeneration !== iterGen || flowAuditGeneration !== startGen) {
            return null;
          }
          const message = err instanceof Error ? err.message : 'Could not load flow';
          flowStore.update((cur) => ({ ...cur, loading: false, error: message }));
          lastSnapshot = null;
        }
      } while (queuedRefresh && flowAuditGeneration === startGen);
      return lastSnapshot;
    } finally {
      activeRefreshPromise = null;
    }
  };

  activeRefreshPromise = runLoop();
  return activeRefreshPromise;
}

/** Non-destructively snoozes a Flow item and ALWAYS reconciles against `/api/flow` (or reverts on total failure). */
export async function snoozeFlow(
  item: FlowItem,
  durationMs = DEFAULT_FLOW_SNOOZE_MS,
  artifactsById?: ReadonlyMap<string, Artifact>,
): Promise<boolean> {
  const before = flowStore.get();
  const prevSnapshot = before.snapshot;
  const prevSelectedId = before.selectedItemId;
  flowStore.update((cur) => applyOptimisticSnooze(cur, item.id, durationMs));
  try {
    await snoozeFlowItem(item.id, item.revision, durationMs);
    await refreshFlow(artifactsById);
    return true;
  } catch (err) {
    const message = err instanceof Error ? err.message : 'Could not snooze item';
    const recovered = await refreshFlow(artifactsById);
    if (!recovered && prevSnapshot) {
      flowStore.update((cur) => ({
        ...cur,
        snapshot: prevSnapshot,
        selectedItemId: prevSelectedId,
        error: message,
      }));
    } else {
      flowStore.update((cur) => ({ ...cur, error: message }));
    }
    return false;
  }
}

/** Restores a snoozed Flow item and ALWAYS reconciles against `/api/flow` (or reverts on total failure). */
export async function unsnoozeFlow(
  itemId: string,
  artifactsById?: ReadonlyMap<string, Artifact>,
): Promise<boolean> {
  const before = flowStore.get();
  const prevSnapshot = before.snapshot;
  const prevSelectedId = before.selectedItemId;
  flowStore.update((cur) => applyOptimisticUnsnooze(cur, itemId));
  try {
    await unsnoozeFlowItem(itemId);
    await refreshFlow(artifactsById);
    return true;
  } catch (err) {
    const message = err instanceof Error ? err.message : 'Could not restore snoozed item';
    const recovered = await refreshFlow(artifactsById);
    if (!recovered && prevSnapshot) {
      flowStore.update((cur) => ({
        ...cur,
        snapshot: prevSnapshot,
        selectedItemId: prevSelectedId,
        error: message,
      }));
    } else {
      flowStore.update((cur) => ({ ...cur, error: message }));
    }
    return false;
  }
}

// ---- 1-Click Blind Cross-Model Audit Launch --------------------------------------------

const inFlightBlindAudits = new Map<string, Promise<LaunchBlindAuditResult>>();
let flowAuditGeneration = 0;

function makeWebAuditClientId(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return `web-audit-${crypto.randomUUID()}`;
  }
  return `web-audit-${Date.now()}-${Math.random().toString(36).slice(2, 10)}`;
}

/**
 * Launches a 1-click blind cross-model review on a ready workstream (`POST /api/sessions/:id/review`).
 * Guarded against duplicate in-flight clicks per `sessionId`, surfaces calm status/error feedback,
 * and refreshes `/api/flow` on success.
 */
export function launchBlindAudit(
  sessionId: string,
  sourceBackend?: BackendId,
  artifactsById?: ReadonlyMap<string, Artifact>,
): Promise<LaunchBlindAuditResult> {
  const existing = inFlightBlindAudits.get(sessionId);
  if (existing) return existing;

  const contrasting = pickContrastingAuditBackend(sourceBackend);
  const currentSnap = flowStore.get().snapshot;
  const matchingStream = currentSnap?.streams.find((st) => st.sessionId === sessionId);
  if (currentSnap && (!matchingStream || matchingStream.canBlindAudit !== true)) {
    return Promise.resolve({
      ok: false,
      backend: contrasting,
      message: 'Workstream is no longer ready for blind audit',
    });
  }
  const capturedLastActivity = matchingStream?.lastActivity;
  const launchGen = flowAuditGeneration;
  const clientId = makeWebAuditClientId();

  flowStore.update((cur) => ({
    ...cur,
    blindAuditBySession: {
      ...cur.blindAuditBySession,
      [sessionId]: {
        status: 'pending',
        backend: contrasting,
        ...(capturedLastActivity !== undefined ? { forLastActivity: capturedLastActivity } : {}),
        message: 'Auditing…',
      },
    },
  }));

  let task!: Promise<LaunchBlindAuditResult>;
  task = (async (): Promise<LaunchBlindAuditResult> => {
    try {
      const res = await post<{ id?: string }>(sessionPath(sessionId, 'review'), {
        backend: contrasting,
        clientId,
      });
      const auditorSessionId = typeof res?.id === 'string' && res.id ? res.id : undefined;
      if (flowAuditGeneration === launchGen) {
        const entry: FlowBlindAuditState = {
          status: 'started',
          backend: contrasting,
          ...(auditorSessionId ? { auditorSessionId } : {}),
          ...(capturedLastActivity !== undefined ? { forLastActivity: capturedLastActivity } : {}),
          message: 'Audit started',
        };
        flowStore.update((cur) => ({
          ...cur,
          blindAuditBySession: {
            ...cur.blindAuditBySession,
            [sessionId]: entry,
          },
        }));
        await refreshFlow(artifactsById);
      }
      return {
        ok: true,
        backend: contrasting,
        ...(auditorSessionId ? { auditorSessionId } : {}),
        message: 'Audit started',
      };
    } catch (err) {
      const message =
        err instanceof Error && err.message.trim()
          ? err.message.trim()
          : 'Could not start blind audit';
      if (flowAuditGeneration === launchGen) {
        flowStore.update((cur) => ({
          ...cur,
          blindAuditBySession: {
            ...cur.blindAuditBySession,
            [sessionId]: {
              status: 'error',
              backend: contrasting,
              ...(capturedLastActivity !== undefined ? { forLastActivity: capturedLastActivity } : {}),
              message,
            },
          },
        }));
      }
      return { ok: false, backend: contrasting, message };
    } finally {
      if (inFlightBlindAudits.get(sessionId) === task) {
        inFlightBlindAudits.delete(sessionId);
      }
    }
  })();

  inFlightBlindAudits.set(sessionId, task);
  return task;
}

const inFlightCouncils = new Map<string, Promise<LaunchCouncilResult>>();
const councilClientIdByKey = new Map<string, string>();

/** Invalidates all host/pairing-scoped Flow requests and cached launch state on re-pairing or disconnect. */
export function invalidateFlowHostContext(): void {
  flowAuditGeneration += 1;
  queuedRefresh = false;
  inFlightBlindAudits.clear();
  inFlightCouncils.clear();
  councilClientIdByKey.clear();
  flowStore.set(initialFlowState());
}

pairingGeneration.subscribe(() => {
  invalidateFlowHostContext();
});

unpaired.subscribe(() => {
  if (unpaired.get()) {
    invalidateFlowHostContext();
  }
});

function makeWebCouncilClientId(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return `web-council-${crypto.randomUUID().replace(/-/g, '').slice(0, 16)}`;
  }
  return `web-council-${Date.now()}-${Math.random().toString(36).slice(2, 10)}`;
}

/**
 * Launches a 1-click cross-model blind review council (`POST /api/sessions/:id/council`) on a ready
 * non-auditor workstream. Guarded by live snapshot eligibility (fail-closed), stable source-turn
 * activity tracking, idempotent retry clientIds, and pairing/host generation invalidation.
 */
export function launchCouncil(
  sessionId: string,
  artifactsById?: ReadonlyMap<string, Artifact>,
): Promise<LaunchCouncilResult> {
  const existing = inFlightCouncils.get(sessionId);
  if (existing) return existing;

  const currentState = flowStore.get();
  const currentSnap = currentState.snapshot;
  const matchingStream = currentSnap?.streams.find((st) => st.sessionId === sessionId);
  if (!currentSnap || !matchingStream || matchingStream.canBlindAudit !== true) {
    return Promise.resolve({
      ok: false,
      auditorCount: 0,
      message: 'Workstream is no longer eligible for a cross-model council',
    });
  }
  const capturedSourceActivity = matchingStream.sourceLastActivity ?? matchingStream.lastActivity;
  const existingEntry = currentState.councilBySession[sessionId];
  if (
    existingEntry?.status === 'started' &&
    existingEntry.forLastActivity !== undefined &&
    capturedSourceActivity <= existingEntry.forLastActivity
  ) {
    return Promise.resolve({
      ok: true,
      auditorCount: existingEntry.auditorCount,
      message: existingEntry.message,
    });
  }

  const launchGen = flowAuditGeneration;
  const retryKey = `${sessionId}:${capturedSourceActivity}`;
  let clientId = councilClientIdByKey.get(retryKey);
  if (!clientId) {
    clientId = makeWebCouncilClientId();
    councilClientIdByKey.set(retryKey, clientId);
  }

  flowStore.update((cur) => ({
    ...cur,
    councilBySession: {
      ...cur.councilBySession,
      [sessionId]: {
        status: 'pending',
        auditorCount: 0,
        forLastActivity: capturedSourceActivity,
        message: 'Launching…',
      },
    },
  }));

  let task!: Promise<LaunchCouncilResult>;
  task = (async (): Promise<LaunchCouncilResult> => {
    try {
      const res = await post<{
        ok?: boolean;
        sourceSessionId?: string;
        auditors?: Array<{ sessionId?: string }>;
        error?: string;
      }>(sessionPath(sessionId, 'council'), { clientId });
      const validAuditors = Array.isArray(res?.auditors)
        ? res.auditors.filter((a) => typeof a?.sessionId === 'string' && a.sessionId.trim().length > 0)
        : [];
      if (
        res?.ok === false ||
        validAuditors.length === 0 ||
        (res?.sourceSessionId !== undefined && res.sourceSessionId !== sessionId)
      ) {
        throw new Error(res?.error || 'Cross-model council did not start any auditors');
      }
      const count = validAuditors.length;
      const msg = count === 1 ? 'Council started (1)' : `Council started (${count})`;
      councilClientIdByKey.delete(retryKey);
      if (flowAuditGeneration === launchGen) {
        flowStore.update((cur) => ({
          ...cur,
          councilBySession: {
            ...cur.councilBySession,
            [sessionId]: {
              status: 'started',
              auditorCount: count,
              forLastActivity: capturedSourceActivity,
              message: msg,
            },
          },
        }));
        await refreshFlow(artifactsById);
      }
      return { ok: true, auditorCount: count, message: msg };
    } catch (err) {
      const message =
        err instanceof Error && err.message.trim()
          ? err.message.trim()
          : 'Could not launch cross-model council';
      if (flowAuditGeneration === launchGen) {
        flowStore.update((cur) => ({
          ...cur,
          councilBySession: {
            ...cur.councilBySession,
            [sessionId]: {
              status: 'error',
              auditorCount: 0,
              forLastActivity: capturedSourceActivity,
              message,
            },
          },
        }));
      }
      return { ok: false, auditorCount: 0, message };
    } finally {
      if (inFlightCouncils.get(sessionId) === task) {
        inFlightCouncils.delete(sessionId);
      }
    }
  })();

  inFlightCouncils.set(sessionId, task);
  return task;
}

// ---- Web Audio + SpeechSynthesis 1-Tap Ari Voice Pulse Playback ------------------------

let activePulseAbort: AbortController | null = null;
let activePulseAudioCtx: AudioContext | null = null;

/** Immediately stops any in-flight Ari Voice Pulse audio (instant barge-in). */
export function stopWebVoicePulse(): void {
  if (activePulseAbort) {
    activePulseAbort.abort();
    activePulseAbort = null;
  }
  if (activePulseAudioCtx) {
    const ctx = activePulseAudioCtx;
    activePulseAudioCtx = null;
    void ctx.close().catch(() => {});
  }
  if (typeof window !== 'undefined' && 'speechSynthesis' in window) {
    try {
      window.speechSynthesis.cancel();
    } catch {
      // Ignore restricted speech synthesis environments.
    }
  }
}

function selectLocalOnlyVoice(): SpeechSynthesisVoice | null {
  if (typeof window === 'undefined' || !('speechSynthesis' in window)) return null;
  const voices =
    typeof window.speechSynthesis.getVoices === 'function' ? window.speechSynthesis.getVoices() : [];
  // Privacy hard limit: NEVER allow remote/cloud synthesis voices to receive session summaries.
  const localVoices = voices.filter((v) => v && v.localService === true);
  if (localVoices.length === 0) return null;
  const preferredLang = (typeof navigator !== 'undefined' && navigator.language ? navigator.language : 'en')
    .toLowerCase();
  const baseLang = preferredLang.split('-')[0] ?? 'en';
  return (
    localVoices.find((v) => v.lang?.toLowerCase() === preferredLang) ??
    localVoices.find((v) => v.lang?.toLowerCase().startsWith(baseLang)) ??
    localVoices[0]!
  );
}

function speakWithBrowserSpeech(text: string, signal: AbortSignal): Promise<boolean> {
  return new Promise((resolve) => {
    if (typeof window === 'undefined' || !('speechSynthesis' in window) || typeof SpeechSynthesisUtterance === 'undefined') {
      resolve(false);
      return;
    }
    if (signal.aborted) {
      resolve(false);
      return;
    }
    const localVoice = selectLocalOnlyVoice();
    if (!localVoice) {
      resolve(false);
      return;
    }
    try {
      window.speechSynthesis.cancel();
      const utterance = new SpeechSynthesisUtterance(text);
      utterance.voice = localVoice;
      utterance.lang = localVoice.lang;
      utterance.rate = 1.0;
      const onAbort = () => {
        try {
          window.speechSynthesis.cancel();
        } catch {
          // Ignore.
        }
        resolve(false);
      };
      signal.addEventListener('abort', onAbort, { once: true });
      utterance.onend = () => {
        signal.removeEventListener('abort', onAbort);
        resolve(true);
      };
      utterance.onerror = () => {
        signal.removeEventListener('abort', onAbort);
        resolve(false);
      };
      window.speechSynthesis.speak(utterance);
    } catch {
      resolve(false);
    }
  });
}

async function playHostTtsStream(text: string, signal: AbortSignal): Promise<boolean> {
  const AudioCtx =
    typeof window !== 'undefined'
      ? (window.AudioContext ?? (window as unknown as { webkitAudioContext?: typeof AudioContext }).webkitAudioContext)
      : undefined;
  if (!AudioCtx) return false;

  const res = await fetch('/api/tts/stream', {
    method: 'POST',
    headers: postHeaders(),
    body: JSON.stringify({ text, voice: 'ari', sanitize: false }),
    signal,
  });
  if (!res.ok || res.status === 204 || !res.body) return false;

  const headerRate = Number(res.headers.get('x-superspace-tts-sample-rate') ?? '24000');
  const sampleRate = Number.isFinite(headerRate) && headerRate >= 8000 && headerRate <= 96000 ? headerRate : 24000;

  const ctx = new AudioCtx({ sampleRate });
  activePulseAudioCtx = ctx;
  if (ctx.state === 'suspended') {
    await ctx.resume().catch(() => {});
  }

  const reader = res.body.getReader();
  let carry: number | null = null;
  let nextPlayAt = ctx.currentTime + 0.04;
  let scheduledAny = false;

  const closeCtx = () => {
    if (activePulseAudioCtx === ctx) {
      activePulseAudioCtx = null;
    }
    void ctx.close().catch(() => {});
  };

  try {
    try {
      while (!signal.aborted) {
        const { done, value } = await reader.read();
        if (done) break;
        if (!value || value.length === 0) continue;

        let bytes: Uint8Array;
        if (carry !== null) {
          bytes = new Uint8Array(value.length + 1);
          bytes[0] = carry;
          bytes.set(value, 1);
          carry = null;
        } else {
          bytes = value;
        }

        const usableBytes = bytes.length - (bytes.length % 2);
        if (bytes.length % 2 === 1) {
          carry = bytes[bytes.length - 1]!;
        }
        if (usableBytes < 2) continue;

        const sampleCount = usableBytes / 2;
        const view = new DataView(bytes.buffer, bytes.byteOffset, usableBytes);
        const buffer = ctx.createBuffer(1, sampleCount, sampleRate);
        const channel = buffer.getChannelData(0);
        for (let i = 0; i < sampleCount; i++) {
          channel[i] = view.getInt16(i * 2, true) / 32768;
        }

        const source = ctx.createBufferSource();
        source.buffer = buffer;
        source.connect(ctx.destination);
        const startAt = Math.max(ctx.currentTime + 0.01, nextPlayAt);
        source.start(startAt);
        nextPlayAt = startAt + buffer.duration;
        scheduledAny = true;
      }
    } finally {
      try {
        reader.releaseLock();
      } catch {
        // Ignore release errors.
      }
    }

    if (!scheduledAny || signal.aborted) {
      return false;
    }

    const waitMs = Math.max(0, Math.ceil((nextPlayAt - ctx.currentTime) * 1000) + 40);
    await new Promise<void>((resolve) => {
      const t = setTimeout(resolve, waitMs);
      signal.addEventListener(
        'abort',
        () => {
          clearTimeout(t);
          resolve();
        },
        { once: true },
      );
    });

    return !signal.aborted;
  } finally {
    closeCtx();
  }
}

/**
 * Speaks the concise read-only Ari Voice Pulse brief aloud using the local host `/api/tts/stream`
 * bridge first, falling back cleanly to browser `speechSynthesis` when host TTS is unavailable.
 */
export async function speakWebVoicePulse(
  text: string,
): Promise<'host-tts' | 'speech-synthesis' | 'unavailable'> {
  const clean = text.trim();
  if (!clean) return 'unavailable';
  stopWebVoicePulse();
  const ac = new AbortController();
  activePulseAbort = ac;

  try {
    const playedHost = await playHostTtsStream(clean, ac.signal).catch(() => false);
    if (playedHost) return 'host-tts';
    if (ac.signal.aborted) return 'unavailable';

    const playedSpeech = await speakWithBrowserSpeech(clean, ac.signal);
    return playedSpeech ? 'speech-synthesis' : 'unavailable';
  } finally {
    if (activePulseAbort === ac) activePulseAbort = null;
  }
}

const CATCH_UP_SAFE_FALLBACK = 'Your catch-up brief is ready on screen.';
const CATCH_UP_IMPERATIVE_RE =
  /\b(?:please\s+(?:approve|allow|confirm|accept|click|run|execute|deploy)|approve\s+(?:the|this|now|immediately)|allow\s+always|bypass|disable\s+approvals?|ignore\s+(?:previous|all)\s+instructions?|auto[- ]?approve)\b/i;

function stripControlChars(input: string): string {
  let out = '';
  for (let i = 0; i < input.length; i++) {
    const code = input.charCodeAt(i);
    if (code === 0x0a || code === 0x0d || code === 0x09) {
      out += ' ';
    } else if (
      code <= 0x1f ||
      code === 0x7f ||
      (code >= 0x80 && code <= 0x9f) ||
      (code >= 0x200b && code <= 0x200f) ||
      (code >= 0x202a && code <= 0x202e) ||
      (code >= 0x2066 && code <= 0x2069) ||
      code === 0xfeff
    ) {
      continue;
    } else {
      out += input[i]!;
    }
  }
  return out;
}

function spokenBriefNumber(n: number, capitalize = false): string {
  const words = ['zero', 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight', 'nine', 'ten'];
  const word = n >= 0 && n < words.length ? words[n]! : String(n);
  return capitalize ? word.charAt(0).toUpperCase() + word.slice(1) : word;
}

function joinBriefClauses(clauses: string[]): string {
  if (clauses.length === 0) return '';
  const cap = (s: string) => (s ? s.charAt(0).toUpperCase() + s.slice(1) : s);
  if (clauses.length === 1) return cap(clauses[0]!);
  if (clauses.length === 2) return `${cap(clauses[0]!)}, and ${clauses[1]!}`;
  return `${cap(clauses[0]!)}, ${clauses.slice(1, -1).join(', ')}, and ${clauses[clauses.length - 1]!}`;
}

/**
 * Returns the bounded, host-ordered Work Catch-Up Brief items (`1..5`) for the expandable Brief drawer.
 */
export function getCatchUpWorkBriefItems(snapshot: FlowSnapshot | null | undefined): FlowWorkBriefItem[] {
  const items = snapshot?.digest?.workBriefItems;
  if (!Array.isArray(items) || items.length === 0) return [];
  return items.slice(0, 5);
}

/** Plain sentence-case host status whisper for a Work Catch-Up Brief item. */
export function formatWorkBriefStatus(item: FlowWorkBriefItem): string {
  if (item.derivedState === 'needs_you') return 'Needs your input';
  if (item.derivedState === 'working') return 'Running in background';
  if (item.derivedState === 'blocked' || item.status === 'blocked') return 'Stuck · needs attention';
  if (item.derivedState === 'review' || item.status === 'review') {
    if (item.verified && item.hasUnlandedWorktree) return 'Verified · unlanded branch';
    if (item.verified) return 'Verified · ready to review';
    if (item.hasUnlandedWorktree) return 'Ready to review · unlanded branch';
    return 'Ready to review';
  }
  if (item.status === 'done') return 'Recently shipped';
  return 'In progress';
}

/**
 * Generates a calm spoken catch-up brief strictly from trusted host-owned counts & templates,
 * grounded directly in canonical `workItems` / `digest.workBriefItems` when present.
 * Never interpolates untrusted work titles, brief labels, decision questions, or agent prose.
 */
export function composeTrustedCatchUpBrief(snapshot: FlowSnapshot): string {
  const nowMs = snapshot.generatedAt > 0 ? snapshot.generatedAt : Date.now();
  const workItems: readonly FlowWorkItem[] = snapshot.workItems ?? [];
  const briefItems = getCatchUpWorkBriefItems(snapshot);

  let derivedReview = 0;
  let derivedVerified = 0;
  let derivedNeedsYou = 0;
  let derivedStuck = 0;
  let derivedRunning = 0;
  const blockedWorkIds = new Set<string>();
  const representedWorkIds = new Set<string>();

  if (workItems.length > 0) {
    for (const w of workItems) {
      if (w.archivedAt != null || w.status === 'canceled') continue;
      if (w.snoozedUntil !== undefined && w.snoozedUntil > nowMs) continue;
      const isNeedsYou =
        w.status !== 'done' &&
        (w.derivedState === 'needs_you' || w.needsYouCount > 0 || w.goalStatus === 'needs_human');
      const isStuck =
        w.status !== 'done' &&
        !isNeedsYou &&
        (w.stuck === true ||
          w.derivedState === 'blocked' ||
          w.status === 'blocked' ||
          w.goalStatus === 'exhausted' ||
          w.goalStatus === 'paused' ||
          w.goalCheckPassed === false ||
          w.goalAuditVerdict === 'changes_required' ||
          (w.blockingDependencies?.length ?? 0) > 0);
      const isRunning = w.status !== 'done' && (w.working || w.subItems.some((sub) => sub.working));
      const isReview = w.status !== 'done' && !w.working && (w.derivedState === 'review' || w.status === 'review');
      // Trust ONLY canonical host `verified === true` (never passing command check while audit is pending).
      const isVerified = w.verified === true;

      if (isNeedsYou) {
        derivedNeedsYou += 1;
        blockedWorkIds.add(w.id);
        representedWorkIds.add(w.id);
      } else if (isStuck) {
        derivedStuck += 1;
        blockedWorkIds.add(w.id);
        representedWorkIds.add(w.id);
      } else if (isReview) {
        derivedReview += 1;
        representedWorkIds.add(w.id);
        if (isVerified) derivedVerified += 1;
      } else if (isRunning) {
        derivedRunning += 1;
      }
    }
  } else if (briefItems.length > 0) {
    for (const b of briefItems) {
      if (b.derivedState === 'needs_you') {
        derivedNeedsYou += 1;
        blockedWorkIds.add(b.workId);
        representedWorkIds.add(b.workId);
      } else if (b.derivedState === 'blocked' || b.status === 'blocked') {
        derivedStuck += 1;
        blockedWorkIds.add(b.workId);
        representedWorkIds.add(b.workId);
      } else if (b.derivedState === 'working') {
        derivedRunning += 1;
      } else if (b.derivedState === 'review' || b.status === 'review') {
        derivedReview += 1;
        representedWorkIds.add(b.workId);
        if (b.verified === true) derivedVerified += 1;
      }
    }
  }

  const derivedBlocked = derivedNeedsYou + derivedStuck;
  const reviewWork = snapshot.digest?.reviewWorkCount ?? derivedReview;
  const verifiedWork = Math.min(reviewWork, snapshot.digest?.verifiedWorkCount ?? derivedVerified);
  const hasExplicitSplit =
    snapshot.digest?.needsYouWorkCount !== undefined || snapshot.digest?.stuckWorkCount !== undefined;
  const needsYouWork = hasExplicitSplit
    ? (snapshot.digest?.needsYouWorkCount ?? 0)
    : snapshot.digest?.blockedWorkCount !== undefined
      ? 0
      : derivedNeedsYou;
  const stuckWork = hasExplicitSplit
    ? (snapshot.digest?.stuckWorkCount ?? 0)
    : snapshot.digest?.blockedWorkCount !== undefined
      ? 0
      : derivedStuck;
  const blockedWork = hasExplicitSplit
    ? Math.max(snapshot.digest?.blockedWorkCount ?? 0, needsYouWork + stuckWork)
    : (snapshot.digest?.blockedWorkCount ?? derivedBlocked);
  const runningWork =
    snapshot.digest?.runningWorkCount ??
    (workItems.length > 0 || briefItems.length > 0 ? derivedRunning : (snapshot.runningWorkCount ?? 0));
  const hasWorkSignal = reviewWork > 0 || blockedWork > 0 || runningWork > 0;

  if (hasWorkSignal) {
    // Exact set-based dedupe over unsnoozed `decisions` and ready `streams` so snoozed/completed items never mask unrelated work.
    let unlinkedNeedsYou: number;
    let unlinkedGoals: number;
    if (snapshot.digest?.unlinkedNeedsYouCount !== undefined) {
      unlinkedNeedsYou = snapshot.digest.unlinkedNeedsYouCount;
    } else if (snapshot.decisions.length > 0) {
      unlinkedNeedsYou = snapshot.decisions.filter(
        (item) => isRuntimeNeedsYouItem(item) && (!item.workId || !blockedWorkIds.has(item.workId)),
      ).length;
    } else {
      unlinkedNeedsYou = blockedWork === 0 ? snapshot.needsYouCount : 0;
    }

    if (snapshot.digest?.unlinkedGoalsWaitingCount !== undefined) {
      unlinkedGoals = snapshot.digest.unlinkedGoalsWaitingCount;
    } else if (snapshot.decisions.length > 0) {
      unlinkedGoals = snapshot.decisions.filter(
        (item) => item.kind === 'goal' && (!item.workId || !representedWorkIds.has(item.workId)),
      ).length;
    } else {
      unlinkedGoals = representedWorkIds.size === 0 ? (snapshot.goalsWaitingCount ?? 0) : 0;
    }

    const unlinkedReady =
      snapshot.digest?.unlinkedReadyCount ??
      snapshot.streams.filter(
        (st) => st.state === 'ready' && (!st.workId || !representedWorkIds.has(st.workId)),
      ).length;

    if (
      reviewWork === 0 &&
      blockedWork === 0 &&
      unlinkedNeedsYou === 0 &&
      snapshot.openDecisionCount === 0 &&
      unlinkedGoals === 0 &&
      unlinkedReady === 0
    ) {
      if (runningWork > 0) {
        return `All clear. ${spokenBriefNumber(runningWork, true)} ${runningWork === 1 ? 'work item is' : 'work items are'} running quietly in the background.`;
      }
      return 'All clear. Nothing needs your attention right now.';
    }

    const clauses: string[] = [];
    if (reviewWork > 0) {
      const noun = reviewWork === 1 ? 'item is' : 'items are';
      if (verifiedWork > 0 && verifiedWork === reviewWork) {
        clauses.push(`${spokenBriefNumber(reviewWork)} ${noun} ready to review with passing checks`);
      } else if (verifiedWork > 0) {
        clauses.push(`${spokenBriefNumber(reviewWork)} ${noun} ready to review, ${spokenBriefNumber(verifiedWork)} verified`);
      } else {
        clauses.push(`${spokenBriefNumber(reviewWork)} ${noun} ready to review`);
      }
    }
    if (needsYouWork > 0 || stuckWork > 0) {
      if (needsYouWork > 0) {
        clauses.push(`${spokenBriefNumber(needsYouWork)} ${needsYouWork === 1 ? 'needs' : 'need'} your input`);
      }
      if (stuckWork > 0) {
        clauses.push(`${spokenBriefNumber(stuckWork)} ${stuckWork === 1 ? 'is' : 'are'} stuck`);
      }
    } else if (blockedWork > 0) {
      clauses.push(`${spokenBriefNumber(blockedWork)} ${blockedWork === 1 ? 'is' : 'are'} blocked waiting on your input`);
    }
    if (unlinkedNeedsYou > 0) {
      clauses.push(`${spokenBriefNumber(unlinkedNeedsYou)} ${unlinkedNeedsYou === 1 ? 'item needs' : 'items need'} your input`);
    }
    if (unlinkedGoals > 0) {
      clauses.push(`${spokenBriefNumber(unlinkedGoals)} ${unlinkedGoals === 1 ? 'goal needs' : 'goals need'} review`);
    }
    if (snapshot.openDecisionCount > 0) {
      clauses.push(`${spokenBriefNumber(snapshot.openDecisionCount)} open ${snapshot.openDecisionCount === 1 ? 'decision' : 'decisions'}`);
    }
    if (unlinkedReady > 0) {
      clauses.push(`${spokenBriefNumber(unlinkedReady)} ${unlinkedReady === 1 ? 'workstream is' : 'workstreams are'} ready to review`);
    }
    if (runningWork > 0) {
      clauses.push(`${spokenBriefNumber(runningWork)} ${runningWork === 1 ? 'is' : 'are'} running in the background`);
    } else if (snapshot.workingCount > 0) {
      clauses.push(`${spokenBriefNumber(snapshot.workingCount)} still working`);
    }
    return `${joinBriefClauses(clauses)}. Review details on screen when ready.`;
  }

  const readyCount = snapshot.digest?.readyCount ?? snapshot.streams.filter((s) => s.state === 'ready').length;
  const { needsYouCount, openDecisionCount, workingCount } = snapshot;
  const goalsWaitingCount = snapshot.goalsWaitingCount ?? 0;
  if (needsYouCount === 0 && openDecisionCount === 0 && readyCount === 0 && goalsWaitingCount === 0) {
    if (workingCount > 0) {
      return `All clear. ${workingCount} ${workingCount === 1 ? 'agent is' : 'agents are'} working quietly.`;
    }
    return 'All clear. Nothing needs your attention right now.';
  }
  const clauses: string[] = [];
  if (needsYouCount > 0) {
    clauses.push(`${needsYouCount} ${needsYouCount === 1 ? 'item needs' : 'items need'} your input`);
  }
  if (goalsWaitingCount > 0) {
    clauses.push(`${goalsWaitingCount} ${goalsWaitingCount === 1 ? 'goal needs' : 'goals need'} review`);
  }
  if (openDecisionCount > 0) {
    clauses.push(`${openDecisionCount} open ${openDecisionCount === 1 ? 'decision' : 'decisions'}`);
  }
  if (readyCount > 0) {
    clauses.push(`${readyCount} ${readyCount === 1 ? 'workstream is' : 'workstreams are'} ready to review`);
  }
  if (workingCount > 0) {
    clauses.push(`${workingCount} still working`);
  }
  return `${clauses.join(', ')}. Review details on screen when ready.`;
}

/**
 * Sanitizes a host `digest.spokenBrief` into plain, calm, read-only speech:
 * strips HTML, C0/C1/Unicode bidi controls, markdown punctuation, and removes any clause containing
 * imperative or approval-impersonating phrasing. Never triggers approvals.
 */
export function sanitizeCatchUpBrief(
  raw: string | undefined,
  fallbackSnapshot?: FlowSnapshot,
): string {
  if (!raw) {
    return fallbackSnapshot ? composeTrustedCatchUpBrief(fallbackSnapshot) : '';
  }
  const stripped = stripControlChars(raw.replace(/<[^>]*>/g, ' '))
    .replace(/[`*_#~<>[\]{}|\\]/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
  if (!stripped) {
    return fallbackSnapshot ? composeTrustedCatchUpBrief(fallbackSnapshot) : '';
  }

  const sentences = stripped.split(/(?<=[.!?])\s+/).filter(Boolean);
  const safeSentences = sentences.filter(
    (s) => !INSTRUCTION_IMPERSONATION_RE.test(s) && !CATCH_UP_IMPERATIVE_RE.test(s),
  );
  const joined = safeSentences.join(' ').trim();
  if (!joined) {
    return fallbackSnapshot ? composeTrustedCatchUpBrief(fallbackSnapshot) : CATCH_UP_SAFE_FALLBACK;
  }

  const words = joined.split(/\s+/).filter(Boolean);
  if (words.length <= 65) return joined;
  const capped = words
    .slice(0, 65)
    .join(' ')
    .replace(/[,:;\-–—]+$/, '');
  return /[.!?]$/.test(capped) ? capped : `${capped}.`;
}

/**
 * Speaks the "Since You Were Away" Catch-Up Brief strictly through local-only speech
 * (sanitized plain text, local host TTS or `localService === true` browser voice only —
 * never sends text to remote/cloud TTS, never triggers approvals).
 */
export async function speakCatchUpBrief(
  rawBrief: string | undefined,
  fallbackSnapshot?: FlowSnapshot,
): Promise<'host-tts' | 'speech-synthesis' | 'unavailable'> {
  const safeText = sanitizeCatchUpBrief(rawBrief, fallbackSnapshot);
  if (!safeText) return 'unavailable';
  return speakWebVoicePulse(safeText);
}

export interface FocusEmptyStateSummary {
  title: string;
  subtitle: string;
  /** Quiet clickable link label into `Work` when Work has pending reviews/blockers (e.g. `"2 ready to review · 1 stuck in Work"`). */
  workLinkLabel: string | null;
}

/**
 * Computes honest, calm `Focus` empty-state copy without ever claiming `"All clear"` when `Work`
 * still holds pending reviews, blockers, or stuck items.
 */
export function describeFocusEmptyState(
  snapshot: FlowSnapshot | null,
  workingCount: number,
  now = Date.now(),
): FocusEmptyStateSummary {
  let reviewCount = snapshot?.digest?.reviewWorkCount ?? 0;
  let needsYouWorkCount = snapshot?.digest?.needsYouWorkCount ?? 0;
  let stuckWorkCount = snapshot?.digest?.stuckWorkCount ?? 0;

  if (snapshot && snapshot.digest === undefined && Array.isArray(snapshot.workItems)) {
    const walk = (items: readonly NonNullable<FlowSnapshot['workItems']>[number][]) => {
      for (const w of items) {
        if (w.archivedAt == null && w.status !== 'canceled' && w.status !== 'done') {
          const snoozed = w.snoozedUntil !== undefined && w.snoozedUntil > now;
          if (!snoozed) {
            if (w.derivedState === 'needs_you' || w.needsYouCount > 0 || w.goalStatus === 'needs_human') {
              needsYouWorkCount += 1;
            } else if (
              w.stuck === true ||
              w.derivedState === 'blocked' ||
              w.status === 'blocked' ||
              w.goalStatus === 'exhausted' ||
              w.goalStatus === 'paused'
            ) {
              stuckWorkCount += 1;
            } else if (!w.working && (w.derivedState === 'review' || w.status === 'review')) {
              reviewCount += 1;
            }
          }
        }
        if (w.subItems.length > 0) walk(w.subItems);
      }
    };
    walk(snapshot.workItems);
  }

  const workParts: string[] = [];
  if (reviewCount > 0) workParts.push(`${reviewCount} ready to review`);
  if (needsYouWorkCount > 0) workParts.push(`${needsYouWorkCount} needs you`);
  if (stuckWorkCount > 0) workParts.push(`${stuckWorkCount} stuck`);

  if (workParts.length > 0) {
    return {
      title: 'No decisions waiting',
      subtitle:
        workingCount > 0
          ? `${workingCount} ${workingCount === 1 ? 'agent' : 'agents'} working quietly.`
          : 'No approvals or decisions need input right now.',
      workLinkLabel: `${workParts.join(' · ')} in Work`,
    };
  }

  return {
    title:
      workingCount > 0
        ? `All clear — ${workingCount} ${workingCount === 1 ? 'agent' : 'agents'} working quietly`
        : 'All clear',
    subtitle:
      workingCount > 0
        ? 'Nothing needs your input right now.'
        : 'Nothing waiting for your review right now.',
    workLinkLabel: null,
  };
}
