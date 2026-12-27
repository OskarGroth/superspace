// Calm ADHD-First `Tasks` Surface (`Now` · `Milestones`).
// Solid 2 component backed by plain-TS `flowStore` + `workStore` (zero Solid inside `web/src/state/`).
//
// Invariants:
// - Never destructures props; never writes reactive state in memos, effect compute fns, or body.
// - Inline single-plane stage view (zero `position: fixed` overlays, zero WorkspaceSpec/Undo pollution).
// - ONE calm header line: borderless `Now` / `Milestones` typographic tabs (1.5px active underline, zero pill box),
//   right-side `+` (plus borderless `All repos ▾` ONLY on Milestones when > 1 distinct active repo).
// - Zero persistent `Brief` header button (ephemeral dismissible 1-line whisper atop `Now` only).
// - Quick Capture hidden by default; revealed via `+` or pressing `C` when not typing; closes on submit or `Esc`.
// - Strict 1-Dot Semantic Color Budget: borderless open-canvas rows, monochrome headers, neutral muted right-side
//   micro-verbs; ONLY the 6px left glyph carries semantic color.
// - Runtime approvals preserve 450ms arming delay, `defaultToNo`, `expectedRevision`, `ended`,
//   and NEVER allow swipe-to-approve (swipe left is strictly non-destructive snooze only!).

import { createEffect, createMemo, createSignal, For, onSettled, Show } from 'solid-js';
import type {
  Artifact,
  FlowDigestHighlight,
  FlowItem,
  FlowProofRef,
  FlowWorkBriefItem,
  FlowWorkItem,
  LiveState,
  PendingRequest,
  SessionSummary,
  WorkKind,
} from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { requestIds, sessionPath } from '../api.ts';
import { ago, backendLabel, plainTitle } from '../format.ts';
import { PendingCard, type AnswerOutcome } from '../Live.tsx';
import {
  classifyGoalFlowItem,
  clearDecisionDraft,
  decisionDraftKey,
  DEFAULT_FLOW_SNOOZE_MS,
  dismissWithdrawnBanner,
  flowStore,
  formatWorkBriefStatus,
  getCatchUpWorkBriefItems,
  isConfirmedWithdrawnArtifact,
  isRuntimeNeedsYouItem,
  nextFlowItem,
  prevFlowItem,
  refreshFlow,
  selectFlowItem,
  setDecisionDraft,
  setDecisionNote,
  setFlowDisplayMode,
  snoozeFlow,
  speakCatchUpBrief,
  stepFlowItemId,
  stopWebVoicePulse,
  syncFlowWithdrawnArtifacts,
  toggleShowSnoozed,
  unsnoozeFlow,
} from '../state/flow.ts';
import { resumeGoalById, stopGoalById, updateGoal } from '../state/goals.ts';
import { resolveConfiguredPermissionMode } from '../state/permissionPrefs.ts';
import {
  applyOptimisticWorkOverrides,
  buildMilestonesProjection,
  buildNowProjection,
  closeWorkItemDetail,
  createWorkItem,
  cycleWorkSelectedRepo,
  dismissWorkUndoToast,
  findWorkItemById,
  formatWorkLivePresence,
  openWorkDetailInFlow,
  openWorkItemDetail,
  resolveLiveWorkItemsForView,
  setWorkCaptureOpen,
  setWorkSelectedRepo,
  toggleWorkCaptureOpen,
  toggleWorkRunningExpanded,
  undoLastWorkMutation,
  workStore,
  type NowEntry,
} from '../state/work.ts';
import { parseDecisionPayload, type ReviewSubmitBody, type ReviewSubmitResult } from './DecisionPane.tsx';
import { ChevronLeftIcon, ChevronRightIcon, PlusIcon, XIcon } from './icons.tsx';
import { reviewArtifact as submitArtifactReview } from './store.ts';
import { WorkDetail } from './WorkDetail.tsx';
import { WorkSurface } from './WorkSurface.tsx';
import { RoutinesSurface } from './RoutinesSurface.tsx';
import {
  routinesStore,
  setEditingRoutineId,
  setRoutineComposerOpen,
  toggleRoutineComposerOpen,
} from '../state/routines.ts';
import './flowSurface.css';

const ARMING_DELAY_MS = 450;
const SWIPE_SNOOZE_THRESHOLD_PX = -96;

interface FetchedRuntimeLive {
  sessionId: string;
  requestId: string;
  revision: string;
  snapshotSeq: number;
  resumeSeq: number;
  pendingVersion: string;
  live: LiveState | null;
  error?: string;
}

interface AnchoredApprovalOutcome {
  itemId: string;
  sessionId: string;
  sessionTitle: string;
  outcome: AnswerOutcome;
  label: string;
}

interface PendingDecisionRetry {
  artifactId: string;
  body: ReviewSubmitBody;
  message: string;
}

export interface FlowSurfaceProps {
  sessions: Map<string, SessionSummary>;
  artifacts: Map<string, Artifact>;
  spaceId?: string;
  now: number;
  connected: boolean;
  snapshotSeq: number;
  onOpenThread: (sessionId: string) => void;
  onPeekProof: (proof: FlowProofRef) => void;
  onOpenArtifact: (artifactId: string) => void;
  onClose: () => void;
}

function makeDecisionClientId(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return `flow-dec-${crypto.randomUUID()}`;
  }
  return `flow-dec-${Date.now()}-${Math.random().toString(36).slice(2, 10)}`;
}

function runtimeKindLabel(kind: FlowItem['kind']): string {
  if (kind === 'plan') return 'Plan';
  if (kind === 'question') return 'Question';
  if (kind === 'goal') return 'Goal';
  if (kind === 'hold') return 'Needs attention';
  return 'Approval';
}

function formatSnoozeRemaining(until: number | undefined, now: number): string {
  if (!until) return 'Snoozed';
  const remMin = Math.max(1, Math.ceil((until - now) / 60_000));
  if (remMin < 60) return `Snoozed · ${remMin}m left`;
  const hrs = Math.round(remMin / 60);
  return `Snoozed · ${hrs}h left`;
}

interface NowRowProps {
  entry: NowEntry;
  onOpen: (entry: NowEntry) => void;
}

function NowRow(props: NowRowProps) {
  return (
    <div class="work-row-wrap">
      <button
        type="button"
        class="work-row"
        data-now-id={props.entry.id}
        onClick={() => props.onOpen(props.entry)}
      >
        <span
          class={['work-glyph', `is-tone-${props.entry.glyphTone}`]}
          aria-hidden="true"
        />
        <span class="work-row-body">
          <span class="work-row-main">
            <span class="work-row-title" title={props.entry.title}>
              {props.entry.title}
            </span>
            <Show when={props.entry.contextLabel}>
              {(ctx) => (
                <span class="work-row-project" title={ctx()}>
                  {ctx()}
                </span>
              )}
            </Show>
          </span>
        </span>
        <span class="work-row-signal" title={props.entry.verb}>
          {props.entry.verb}
        </span>
      </button>
    </div>
  );
}

export function FlowSurface(props: FlowSurfaceProps) {
  const ui = fromStore(flowStore);
  const workUi = fromStore(workStore);
  const routinesUi = fromStore(routinesStore);

  // Explicit triage drill-in inside `Now` (null = calm `Now` list; non-null = focused approval/decision/goal card).
  const [openTriageItemId, setOpenTriageItemId] = createSignal<string | null>(null);

  const [resumeSeq, setResumeSeq] = createSignal(0);
  const [fetchedLive, setFetchedLive] = createSignal<FetchedRuntimeLive | undefined>(undefined);
  const [loadingLive, setLoadingLive] = createSignal(false);
  const [armed, setArmed] = createSignal(false);
  const [anchoredOutcome, setAnchoredOutcome] = createSignal<AnchoredApprovalOutcome | undefined>(undefined);

  const [decBusy, setDecBusy] = createSignal(false);
  const [decError, setDecError] = createSignal<string | undefined>(undefined);
  const [decRetry, setDecRetry] = createSignal<PendingDecisionRetry | undefined>(undefined);

  const [goalBusy, setGoalBusy] = createSignal(false);
  const [goalExtendCooldown, setGoalExtendCooldown] = createSignal(false);
  const [goalError, setGoalError] = createSignal<{ goalId: string; message: string } | null>(null);
  let goalActionInFlight = false;
  let goalExtendLatchTimer: ReturnType<typeof setTimeout> | undefined;

  // Ephemeral away-recap Brief whisper state (atop `Now` only; zero persistent header button).
  const [briefExpanded, setBriefExpanded] = createSignal(false);
  const [dismissedBriefSig, setDismissedBriefSig] = createSignal<string | null>(null);
  const [briefSpeaking, setBriefSpeaking] = createSignal(false);
  const [briefSpeechNote, setBriefSpeechNote] = createSignal<string | undefined>(undefined);

  // On-demand Quick Capture drawer state (hidden by default; toggled via `+` or pressing `C`).
  const [captureKind, setCaptureKind] = createSignal<WorkKind>('task');
  const [captureTitle, setCaptureTitle] = createSignal('');
  const [captureRunAsGoal, setCaptureRunAsGoal] = createSignal(false);
  const [captureWorktree, setCaptureWorktree] = createSignal(true);
  const [captureFolder, setCaptureFolder] = createSignal('');
  const [captureBusy, setCaptureBusy] = createSignal(false);
  const [captureError, setCaptureError] = createSignal<string | null>(null);
  let captureInputEl: HTMLInputElement | undefined;
  let captureIdFor = requestIds();

  // Non-destructive swipe-to-snooze gesture state (horizontal drag left ONLY, never approves).
  const [swipeX, setSwipeX] = createSignal(0);
  const [swiping, setSwiping] = createSignal(false);
  let swipeStartX = 0;
  let swipeStartY = 0;
  let swipeTracking = false;
  let swipeLockedHorizontal = false;
  let liveFetchSeq = 0;
  let briefSpeechSeq = 0;
  let titleEl: HTMLDivElement | undefined;

  // Immediate refresh on mount + visibilitychange wake re-sync + global `C` / `Esc` Quick Capture shortcuts.
  onSettled(() => {
    void refreshFlow(props.artifacts);
    if (props.connected) {
      void resolveConfiguredPermissionMode();
    }
    const onVis = () => {
      if (document.visibilityState === 'visible') {
        setResumeSeq((n) => n + 1);
        void refreshFlow(props.artifacts);
      }
    };
    const onKeyDown = (e: KeyboardEvent) => {
      const target = e.target as HTMLElement | null;
      const inEditable = Boolean(target?.closest('input, textarea, select, [contenteditable]'));

      // Shared ⌘Z / Ctrl+Z Undo for optimistic Work mutations across BOTH `Now` (including WorkDetail) and `Milestones`.
      if ((e.metaKey || e.ctrlKey) && !e.shiftKey && !e.altKey && e.key.toLowerCase() === 'z') {
        if (!inEditable && props.connected && workStore.get().undoToast) {
          e.preventDefault();
          void undoLastWorkMutation().catch(() => {});
        }
        return;
      }

      if (e.metaKey || e.ctrlKey || e.altKey) return;

      if (e.key === 'Escape') {
        if (flowStore.get().displayMode === 'routines') {
          if (routinesStore.get().composerOpen || routinesStore.get().editingId !== null) {
            e.preventDefault();
            e.stopPropagation();
            setRoutineComposerOpen(false);
            setEditingRoutineId(null);
            return;
          }
        }
        if (workStore.get().captureOpen) {
          e.preventDefault();
          e.stopPropagation();
          setWorkCaptureOpen(false);
          setCaptureError(null);
          return;
        }
        if (openTriageItemId() !== null) {
          e.preventDefault();
          e.stopPropagation();
          setOpenTriageItemId(null);
          setAnchoredOutcome(undefined);
          return;
        }
        if (flowStore.get().displayMode === 'focus' && workStore.get().openWorkId !== null) {
          e.preventDefault();
          e.stopPropagation();
          closeWorkItemDetail();
          return;
        }
        return;
      }

      if (inEditable) return;
      if (e.key.toLowerCase() === 'c' && !workStore.get().openWorkId && openTriageItemId() === null) {
        e.preventDefault();
        if (flowStore.get().displayMode === 'routines') {
          setRoutineComposerOpen(true);
        } else {
          setWorkCaptureOpen(true);
        }
      }
    };

    document.addEventListener('visibilitychange', onVis);
    window.addEventListener('keydown', onKeyDown);
    return () => {
      document.removeEventListener('visibilitychange', onVis);
      window.removeEventListener('keydown', onKeyDown);
      briefSpeechSeq++;
      stopWebVoicePulse();
      if (goalExtendLatchTimer !== undefined) {
        clearTimeout(goalExtendLatchTimer);
        goalExtendLatchTimer = undefined;
      }
    };
  });

  // Focus capture input smoothly when Quick Capture opens.
  createEffect(
    () => workUi().captureOpen,
    (isOpen) => {
      if (!isOpen) return;
      queueMicrotask(() => {
        captureInputEl?.focus();
      });
    },
  );

  const snapshot = createMemo(() => ui().snapshot);
  const displayMode = createMemo(() => ui().displayMode);
  const decisions = createMemo(() => snapshot()?.decisions ?? []);
  const snoozed = createMemo(() => snapshot()?.snoozed ?? []);
  const digest = createMemo(() => snapshot()?.digest);
  const digestHighlights = createMemo<FlowDigestHighlight[]>(() => (digest()?.highlights ?? []).slice(0, 3));
  const workBriefItems = createMemo<FlowWorkBriefItem[]>(() => getCatchUpWorkBriefItems(snapshot()));
  const hasBriefContent = createMemo(() => workBriefItems().length > 0 || digestHighlights().length > 0);

  const briefSignature = createMemo(() => {
    const items = workBriefItems();
    if (items.length > 0) return items.map((i) => `${i.workId}:${i.derivedState}`).join('|');
    const hls = digestHighlights();
    if (hls.length > 0) return hls.map((h) => `${h.id}:${h.kind}`).join('|');
    return '';
  });

  const showBriefWhisper = createMemo(
    () =>
      displayMode() === 'focus' &&
      hasBriefContent() &&
      openTriageItemId() === null &&
      workUi().openWorkId === null &&
      briefSignature().length > 0 &&
      dismissedBriefSig() !== briefSignature(),
  );

  const briefWhisperLine = createMemo(() => {
    const items = workBriefItems();
    if (items.length > 0) {
      const top = items[0]!;
      const extra = items.length - 1;
      const summary = `${top.label} · ${formatWorkBriefStatus(top)}`;
      return extra > 0 ? `${summary} (+${extra} more)` : summary;
    }
    const hl = digestHighlights()[0];
    if (hl) return `${plainTitle(hl.title)} · ${hl.summary || 'Update'}`;
    return 'Activity while you were away';
  });

  // Shared work items (with 0ms optimistic overlays applied):
  // - `Now` ALWAYS reads fresh live `snapshot().workItems` (never stale cached `includeDone` snapshots).
  // - `Milestones` overlays live `snapshot().workItems` ahead of cached done items only while `Completed` is expanded.
  const nowRawWorkItems = createMemo<FlowWorkItem[]>(() =>
    resolveLiveWorkItemsForView(snapshot()?.workItems, workUi().workItems, { includeDone: false }),
  );

  const nowSourceWorkItems = createMemo<FlowWorkItem[]>(() =>
    applyOptimisticWorkOverrides(nowRawWorkItems(), workUi().optimisticOverrides),
  );

  const milestonesRawWorkItems = createMemo<FlowWorkItem[]>(() =>
    resolveLiveWorkItemsForView(snapshot()?.workItems, workUi().workItems, {
      includeDone: workUi().completedExpanded,
    }),
  );

  const sourceWorkItems = createMemo<FlowWorkItem[]>(() =>
    applyOptimisticWorkOverrides(milestonesRawWorkItems(), workUi().optimisticOverrides),
  );

  const nowProjection = createMemo(() =>
    buildNowProjection(snapshot(), nowSourceWorkItems(), props.now, props.sessions),
  );

  const milestonesProjection = createMemo(() =>
    buildMilestonesProjection(sourceWorkItems(), {
      selectedRepo: workUi().selectedRepo,
      now: props.now,
    }),
  );

  // Auto-clear any stale `selectedRepo` whenever active repos drop to <= 1 (and `All repos ▾` hides).
  createEffect(
    () => milestonesProjection().distinctRepos.length <= 1 && workUi().selectedRepo !== null,
    (shouldClear) => {
      if (shouldClear) setWorkSelectedRepo(null);
    },
  );

  // Auto-dismiss floating Undo toast after ~5s across BOTH `Now` and `Milestones` (cleanly disposed on change/unmount).
  createEffect(
    () => {
      const toast = workUi().undoToast;
      return toast ? `${toast.id}:${toast.expiresAt}` : '';
    },
    (key) => {
      if (!key) return;
      const toast = workStore.get().undoToast;
      if (!toast) return;
      const delay = Math.max(0, toast.expiresAt - Date.now());
      const timer = setTimeout(() => {
        dismissWorkUndoToast(toast.id);
      }, delay);
      return () => clearTimeout(timer);
    },
  );

  const activeRepoFilterLabel = createMemo(() => {
    const sel = workUi().selectedRepo;
    if (!sel) return 'All repos';
    const match = milestonesProjection().distinctRepos.find((r) => r.key === sel);
    return match ? match.label : 'All repos';
  });

  const activeDetailItemInNow = createMemo<FlowWorkItem | undefined>(() => {
    if (displayMode() !== 'focus') return undefined;
    const openId = workUi().openWorkId;
    if (!openId) return undefined;
    return findWorkItemById(nowSourceWorkItems(), openId);
  });

  // Known project folders derived from sessions for Quick Capture repo selector.
  const projectFolders = createMemo<Array<{ name: string; path: string }>>(() => {
    const seen = new Map<string, { name: string; path: string; lastActivity: number }>();
    for (const s of props.sessions.values()) {
      if (s.archived) continue;
      const pPath = s.project?.path || s.cwd;
      if (!pPath) continue;
      const cur = seen.get(pPath);
      if (!cur || s.lastActivity > cur.lastActivity) {
        seen.set(pPath, { name: s.project?.name || pPath, path: pPath, lastActivity: s.lastActivity });
      }
    }
    return Array.from(seen.values())
      .sort((a, b) => b.lastActivity - a.lastActivity)
      .map(({ name, path }) => ({ name, path }));
  });

  const effectiveCaptureCwd = createMemo<string | undefined>(() => {
    const picked = captureFolder().trim();
    if (captureKind() === 'milestone') {
      return picked || undefined;
    }
    if (picked) return picked;
    return projectFolders()[0]?.path;
  });

  // Focused triage FlowItem when user drilled into a runtime approval/plan/question/decision/goal from `Now`.
  const selectedItem = createMemo<FlowItem | undefined>(() => {
    const wanted = openTriageItemId();
    if (!wanted) return undefined;
    const list = decisions();
    const hit = list.find((i) => i.id === wanted);
    if (hit) return hit;
    const storeSel = ui().selectedItemId;
    if (storeSel) {
      const storeHit = list.find((i) => i.id === storeSel);
      if (storeHit) return storeHit;
    }
    return undefined;
  });

  const selectedIndex = createMemo(() => {
    const cur = selectedItem();
    if (!cur) return -1;
    return decisions().findIndex((i) => i.id === cur.id);
  });

  const prevId = createMemo(() => stepFlowItemId(decisions(), selectedItem()?.id ?? null, -1));
  const nextId = createMemo(() => stepFlowItemId(decisions(), selectedItem()?.id ?? null, 1));

  // If the drilled-in triage item resolved/vanished (and no anchored outcome), unwind cleanly to the `Now` list.
  createEffect(
    () => ({
      openId: openTriageItemId(),
      resolved: selectedItem()?.id ?? null,
      hasAnchored: Boolean(anchoredOutcome()),
    }),
    (state) => {
      if (state.openId && !state.resolved && !state.hasAnchored) {
        setOpenTriageItemId(null);
      }
    },
  );

  // Reconcile late-arriving artifact withdrawals when Flow removed an item before its artifact update arrived.
  createEffect(
    () => props.artifacts,
    (arts) => {
      syncFlowWithdrawnArtifacts(arts);
    },
  );

  // Clear local decision/goal submission errors when focused item or revision changes.
  createEffect(
    () => {
      const cur = selectedItem();
      return cur ? `${cur.id}::${cur.revision}` : '';
    },
    () => {
      setDecError(undefined);
      setGoalError(null);
      setSwipeX(0);
      setSwiping(false);
    },
  );

  // Fetch fresh `/api/sessions/:id/live` strictly for host-owned runtime request items when open in triage view.
  createEffect(
    () => {
      const cur = selectedItem();
      const inFocus = displayMode() === 'focus' && openTriageItemId() !== null;
      const needsLive = Boolean(
        inFocus &&
          cur &&
          (cur.kind === 'approval' || cur.kind === 'plan' || cur.kind === 'question') &&
          cur.sessionId &&
          cur.requestId,
      );
      const pendingVersion = cur?.sessionId ? (props.sessions.get(cur.sessionId)?.pendingVersion ?? '') : '';
      return {
        sessionId: needsLive ? cur!.sessionId : '',
        requestId: needsLive ? (cur!.requestId ?? '') : '',
        revision: needsLive ? cur!.revision : '',
        snapshotSeq: props.snapshotSeq,
        resumeSeq: resumeSeq(),
        pendingVersion,
        connected: props.connected,
      };
    },
    (params) => {
      const curSeq = ++liveFetchSeq;
      if (!params.sessionId || !params.requestId) {
        setFetchedLive(undefined);
        setLoadingLive(false);
        return;
      }
      if (!params.connected) {
        setLoadingLive(false);
        return;
      }
      setLoadingLive(true);
      const ac = new AbortController();
      fetch(sessionPath(params.sessionId, 'live'), { signal: ac.signal, cache: 'no-store' })
        .then((r) => (r.ok ? (r.json() as Promise<LiveState | null>) : Promise.reject(new Error(`HTTP ${r.status}`))))
        .then(
          (live) => {
            if (curSeq !== liveFetchSeq) return;
            setFetchedLive({
              sessionId: params.sessionId,
              requestId: params.requestId,
              revision: params.revision,
              snapshotSeq: params.snapshotSeq,
              resumeSeq: params.resumeSeq,
              pendingVersion: params.pendingVersion,
              live,
            });
            setLoadingLive(false);
          },
          (err) => {
            if (curSeq !== liveFetchSeq || (err as Error)?.name === 'AbortError') return;
            setFetchedLive({
              sessionId: params.sessionId,
              requestId: params.requestId,
              revision: params.revision,
              snapshotSeq: params.snapshotSeq,
              resumeSeq: params.resumeSeq,
              pendingVersion: params.pendingVersion,
              live: null,
              error: (err as Error)?.message || 'Could not load request details',
            });
            setLoadingLive(false);
          },
        );
      return () => ac.abort();
    },
  );

  // Strict identity, visibility, wake-resume, and revision matching: NEVER arm or show stale controls.
  const matchedPendingRequest = createMemo<PendingRequest | undefined>(() => {
    if (displayMode() !== 'focus' || openTriageItemId() === null) return undefined;
    const cur = selectedItem();
    const f = fetchedLive();
    if (!cur || !f || !props.connected) return undefined;
    if (f.sessionId !== cur.sessionId || f.requestId !== cur.requestId || f.revision !== cur.revision) {
      return undefined;
    }
    const curPendingVersion = props.sessions.get(cur.sessionId)?.pendingVersion ?? '';
    if (
      f.snapshotSeq !== props.snapshotSeq ||
      f.resumeSeq !== resumeSeq() ||
      f.pendingVersion !== curPendingVersion
    ) {
      return undefined;
    }
    const req = f.live?.pending?.find((p) => p.requestId === cur.requestId);
    if (!req) return undefined;
    const reqRev = req.revision ?? String(req.since);
    if (reqRev !== cur.revision) return undefined;
    return req;
  });

  const activePendingKey = createMemo(() => {
    if (displayMode() !== 'focus' || openTriageItemId() === null || anchoredOutcome()) return '';
    const cur = selectedItem();
    const f = fetchedLive();
    const req = matchedPendingRequest();
    if (!cur || !f || !req) return '';
    return `${cur.sessionId}::${req.requestId}::${req.revision ?? ''}::${f.snapshotSeq}::${f.resumeSeq}::${f.pendingVersion}`;
  });

  // Preserve 450ms post-mount arming guard for runtime approvals so clicks can never misfire.
  createEffect(
    () => activePendingKey(),
    (key) => {
      if (!key) {
        setArmed(false);
        return;
      }
      setArmed(false);
      const timer = window.setTimeout(() => setArmed(true), ARMING_DELAY_MS);
      queueMicrotask(() => {
        const req = matchedPendingRequest();
        if (req && !req.defaultToNo) titleEl?.focus();
      });
      return () => window.clearTimeout(timer);
    },
  );

  const keyedPendingItem = createMemo(() => {
    const cur = selectedItem();
    const req = matchedPendingRequest();
    if (!cur || !req || anchoredOutcome()) return [];
    const sess = props.sessions.get(cur.sessionId);
    return [
      {
        key: `${cur.sessionId}::${req.requestId}::${req.revision ?? ''}`,
        item: cur,
        request: req,
        cwd: sess?.cwd,
      },
    ];
  });

  // Structured Decision artifact & payload strictly bound to the focused Flow item's revision.
  const rawFocusedDecisionArtifact = createMemo<Artifact | undefined>(() => {
    const cur = selectedItem();
    if (!cur || cur.kind !== 'decision' || !cur.artifactId) return undefined;
    return props.artifacts.get(cur.artifactId);
  });

  const focusedDecisionRevisionMismatch = createMemo(() => {
    const cur = selectedItem();
    const art = rawFocusedDecisionArtifact();
    if (!cur || cur.kind !== 'decision' || !art) return false;
    return String(art.revision) !== String(cur.revision);
  });

  createEffect(
    () => {
      const cur = selectedItem();
      const art = rawFocusedDecisionArtifact();
      if (!cur || !art || !focusedDecisionRevisionMismatch()) return '';
      return `${cur.id}::${cur.revision}::${art.revision}`;
    },
    (mismatchKey) => {
      if (mismatchKey) void refreshFlow(props.artifacts);
    },
  );

  const focusedDecisionArtifact = createMemo<Artifact | undefined>(() => {
    const art = rawFocusedDecisionArtifact();
    if (!art || focusedDecisionRevisionMismatch()) return undefined;
    return art;
  });

  const focusedDecisionPayload = createMemo(() => {
    const art = focusedDecisionArtifact();
    return parseDecisionPayload(art?.content);
  });

  const focusedDecisionKey = createMemo(() => {
    const art = focusedDecisionArtifact();
    const p = focusedDecisionPayload();
    if (!art || !p) return '';
    return `${art.id}#${art.revision}`;
  });

  const focusedDecisionWithdrawn = createMemo(() => isConfirmedWithdrawnArtifact(rawFocusedDecisionArtifact()));

  const focusedDecisionSelectedOption = createMemo<string | undefined>(() => {
    const art = focusedDecisionArtifact();
    const p = focusedDecisionPayload();
    if (!art || !p) return undefined;
    const key = decisionDraftKey(art.id, art.revision);
    const drafted = ui().decisionDrafts[key];
    if (drafted && p.options.some((o) => o.id === drafted)) return drafted;
    return p.selectedOptionId ?? p.options.find((o) => o.recommended)?.id ?? p.options[0]?.id;
  });

  const focusedDecisionNote = createMemo<string>(() => {
    const art = focusedDecisionArtifact();
    if (!art) return '';
    return ui().decisionNotes[decisionDraftKey(art.id, art.revision)] ?? '';
  });

  const activeDecisionRetry = createMemo<PendingDecisionRetry | undefined>(() => {
    const art = focusedDecisionArtifact();
    if (!art || focusedDecisionWithdrawn()) return undefined;
    const local = decRetry();
    if (local && local.artifactId === art.id && local.body.expectedRevision === art.revision) {
      return local;
    }
    const p = focusedDecisionPayload();
    if (!art.reviewPendingDelivery || !art.reviewClientId || !p?.selectedOptionId) return undefined;
    return {
      artifactId: art.id,
      body: {
        action: 'decide',
        optionId: p.selectedOptionId,
        ...(art.reviewNote ? { note: art.reviewNote } : {}),
        expectedRevision: art.revision,
        clientId: art.reviewClientId,
      },
      message: 'Decision saved, but the session has not received it yet.',
    };
  });

  const submitDecisionBody = async (
    target: { id: string; revision: number; sessionId?: string },
    body: ReviewSubmitBody,
  ) => {
    if (decBusy() || !props.connected) return;
    setDecBusy(true);
    setDecError(undefined);
    try {
      const res = (await submitArtifactReview(target.id, body)) as ReviewSubmitResult | undefined;
      if (target.sessionId && res && res.delivered === false) {
        setDecRetry({
          artifactId: target.id,
          body,
          message: `Decision saved, but could not notify the session: ${res.deliveryError ?? 'session unavailable'}`,
        });
      } else {
        setDecRetry((prev) => (prev && prev.artifactId === target.id ? undefined : prev));
        clearDecisionDraft(target.id, target.revision);
      }
      await refreshFlow(props.artifacts);
    } catch (err) {
      setDecError((err as Error).message || 'Could not save decision');
    } finally {
      setDecBusy(false);
    }
  };

  const handleConfirmDecision = async () => {
    if (!props.connected || decBusy() || focusedDecisionWithdrawn() || focusedDecisionRevisionMismatch()) return;
    const cur = selectedItem();
    const art = focusedDecisionArtifact();
    const optionId = focusedDecisionSelectedOption();
    if (!cur || !art || !optionId) return;
    if (String(art.revision) !== String(cur.revision)) {
      setDecError('Decision updated — reviewing the latest revision.');
      void refreshFlow(props.artifacts);
      return;
    }
    const note = focusedDecisionNote().trim();
    await submitDecisionBody(art, {
      action: 'decide',
      optionId,
      ...(note ? { note } : {}),
      expectedRevision: art.revision,
      clientId: makeDecisionClientId(),
    });
  };

  const runGoalCardAction = async (
    item: FlowItem,
    fn: () => Promise<unknown>,
    opts?: { extendLatch?: boolean },
  ) => {
    const targetGoalId = item.goalId;
    if (!props.connected || goalActionInFlight || goalBusy() || !targetGoalId) return;
    if (opts?.extendLatch && goalExtendCooldown()) return;
    goalActionInFlight = true;
    setGoalBusy(true);
    setGoalError((cur) => (cur?.goalId === targetGoalId ? null : cur));
    let succeeded = false;
    try {
      await fn();
      succeeded = true;
      await refreshFlow(props.artifacts);
    } catch (err) {
      setGoalError({
        goalId: targetGoalId,
        message: (err as Error).message || 'Could not update Goal',
      });
    } finally {
      goalActionInFlight = false;
      setGoalBusy(false);
      if (opts?.extendLatch && succeeded) {
        setGoalExtendCooldown(true);
        if (goalExtendLatchTimer !== undefined) clearTimeout(goalExtendLatchTimer);
        goalExtendLatchTimer = setTimeout(() => {
          goalExtendLatchTimer = undefined;
          setGoalExtendCooldown(false);
        }, 650);
      }
    }
  };

  // 1-Tap Catch-Up Brief read aloud inside the expanded away-recap whisper.
  const handleReadCatchUpBrief = async () => {
    if (briefSpeaking()) {
      briefSpeechSeq++;
      stopWebVoicePulse();
      setBriefSpeaking(false);
      setBriefSpeechNote(undefined);
      return;
    }
    const snap = snapshot();
    if (!snap) return;
    const seq = ++briefSpeechSeq;
    setBriefSpeechNote(undefined);
    setBriefSpeaking(true);
    try {
      const outcome = await speakCatchUpBrief(snap.digest?.spokenBrief, snap);
      if (seq === briefSpeechSeq && outcome === 'unavailable') {
        setBriefSpeechNote('Local voice unavailable on this device.');
      }
    } finally {
      if (seq === briefSpeechSeq) setBriefSpeaking(false);
    }
  };

  const dismissBriefWhisper = () => {
    setBriefExpanded(false);
    setBriefSpeechNote(undefined);
    setDismissedBriefSig(briefSignature());
    if (briefSpeaking()) {
      briefSpeechSeq++;
      stopWebVoicePulse();
      setBriefSpeaking(false);
    }
  };

  // Quick Capture submission (supports Task or Milestone + repo selector + optional Run as Goal + Worktree).
  const handleQuickCaptureSubmit = async (e: SubmitEvent) => {
    e.preventDefault();
    const title = captureTitle().trim();
    if (!title || captureBusy() || !props.connected) return;
    setCaptureBusy(true);
    setCaptureError(null);
    const kind = captureKind();
    const wantsGoal = kind === 'task' && captureRunAsGoal();
    const wantsWorktree = wantsGoal && captureWorktree();
    const cwd = effectiveCaptureCwd();
    const spaceId = props.spaceId ?? 'main';
    const payloadKey = {
      spaceId,
      kind,
      title,
      wantsGoal,
      wantsWorktree,
      cwd: cwd ?? null,
    };
    const operationId = captureIdFor(payloadKey);
    const permissionMode = wantsGoal ? await resolveConfiguredPermissionMode() : undefined;
    try {
      await createWorkItem({
        title,
        kind,
        spaceId,
        ...(cwd ? { cwd } : {}),
        ...(wantsGoal
          ? {
              ...(wantsWorktree ? { createWorktree: true } : {}),
              startGoal: {
                objective: title,
                ...(wantsWorktree ? { createWorktree: true } : {}),
                ...(permissionMode !== undefined ? { permissionMode } : {}),
                ...(cwd ? { cwd } : {}),
              },
            }
          : {}),
        operationId,
      });
      setCaptureTitle('');
      setCaptureRunAsGoal(false);
      setCaptureWorktree(true);
      setWorkCaptureOpen(false);
      captureIdFor = requestIds();
    } catch (err) {
      setCaptureError(err instanceof Error ? err.message : 'Could not add task.');
    } finally {
      setCaptureBusy(false);
    }
  };

  const handleOpenNowEntry = (entry: NowEntry) => {
    if (entry.entryKind === 'flow_item' && entry.flowItem) {
      selectFlowItem(entry.flowItem.id);
      setOpenTriageItemId(entry.flowItem.id);
      setAnchoredOutcome(undefined);
      return;
    }
    if (entry.workItem) {
      openWorkItemDetail(entry.workItem.id);
    }
  };

  // Non-destructive swipe-to-snooze pointer handlers (left swipe ONLY -> snooze 15m).
  const handleCardPointerDown = (e: PointerEvent) => {
    const target = e.target as HTMLElement | null;
    if (target?.closest('button, input, textarea, select, a, pre')) return;
    swipeTracking = true;
    swipeLockedHorizontal = false;
    swipeStartX = e.clientX;
    swipeStartY = e.clientY;
  };

  const handleCardPointerMove = (e: PointerEvent) => {
    if (!swipeTracking) return;
    const dx = e.clientX - swipeStartX;
    const dy = e.clientY - swipeStartY;
    if (!swipeLockedHorizontal) {
      if (Math.abs(dy) > 14 && Math.abs(dy) > Math.abs(dx)) {
        swipeTracking = false;
        setSwiping(false);
        setSwipeX(0);
        return;
      }
      if (dx < -14 && Math.abs(dx) > Math.abs(dy)) {
        swipeLockedHorizontal = true;
        setSwiping(true);
      } else {
        return;
      }
    }
    const clamped = Math.max(-140, Math.min(0, dx));
    setSwipeX(clamped);
  };

  const finishCardSwipe = () => {
    if (!swipeTracking) return;
    swipeTracking = false;
    const offset = swipeX();
    const cur = selectedItem();
    setSwiping(false);
    setSwipeX(0);
    if (swipeLockedHorizontal && offset <= SWIPE_SNOOZE_THRESHOLD_PX && cur) {
      void snoozeFlow(cur, DEFAULT_FLOW_SNOOZE_MS, props.artifacts);
    }
    swipeLockedHorizontal = false;
  };

  const renderSnoozedList = () => (
    <div class="flow-snoozed-list" aria-label="Snoozed items">
      <For each={snoozed()}>
        {(item) => (
          <div class="flow-snoozed-row">
            <div class="flow-snoozed-info">
              <span class="flow-snoozed-title">{item.title || plainTitle(item.sessionTitle)}</span>
              <span class="flow-snoozed-meta">
                {item.projectName} · {formatSnoozeRemaining(item.snoozedUntil, props.now)}
              </span>
            </div>
            <button
              type="button"
              class="flow-quiet-btn"
              onClick={() => void unsnoozeFlow(item.id, props.artifacts)}
            >
              Restore
            </button>
          </div>
        )}
      </For>
    </div>
  );

  // Exact count of rendered rows inside the expanded `N running quietly` list (linked running tasks + unlinked working sessions).
  const runningQuietCount = createMemo(() => nowProjection().runningCount);

  return (
    <section class="flow-surface" aria-label="Tasks">
      {/* ONE calm header line: pure borderless `Now` · `Milestones` typography left; minimal actions right */}
      <header class="tasks-head">
        <div class="tasks-tabs" role="tablist" aria-label="Tasks view">
          <button
            type="button"
            role="tab"
            aria-selected={displayMode() === 'focus' ? 'true' : 'false'}
            class={['tasks-tab-btn', { 'is-active': displayMode() === 'focus' }]}
            onClick={() => {
              setOpenTriageItemId(null);
              closeWorkItemDetail();
              setFlowDisplayMode('focus');
            }}
          >
            Now
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={displayMode() === 'work' ? 'true' : 'false'}
            class={['tasks-tab-btn', { 'is-active': displayMode() === 'work' }]}
            onClick={() => {
              setOpenTriageItemId(null);
              setFlowDisplayMode('work');
            }}
          >
            Milestones
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={displayMode() === 'routines' ? 'true' : 'false'}
            class={['tasks-tab-btn', { 'is-active': displayMode() === 'routines' }]}
            onClick={() => {
              setOpenTriageItemId(null);
              closeWorkItemDetail();
              setWorkCaptureOpen(false);
              setFlowDisplayMode('routines');
            }}
          >
            Routines
          </button>
        </div>

        <div class="tasks-head-right">
          <Show when={displayMode() === 'work' && milestonesProjection().distinctRepos.length > 1}>
            <button
              type="button"
              class={['tasks-repo-cycle', { 'is-filtered': workUi().selectedRepo !== null }]}
              aria-label="Filter by repository"
              onClick={() => cycleWorkSelectedRepo(milestonesProjection().distinctRepos)}
            >
              <span>{activeRepoFilterLabel()}</span>
              <span class="tasks-repo-caret" aria-hidden="true">▾</span>
            </button>
          </Show>
          <button
            type="button"
            class={[
              'tasks-icon-btn',
              {
                'is-active':
                  displayMode() === 'routines' ? routinesUi().composerOpen : workUi().captureOpen,
              },
            ]}
            aria-label={displayMode() === 'routines' ? 'New routine' : 'New task or milestone'}
            aria-expanded={
              (displayMode() === 'routines' ? routinesUi().composerOpen : workUi().captureOpen)
                ? 'true'
                : 'false'
            }
            onClick={() => {
              if (displayMode() === 'routines') {
                toggleRoutineComposerOpen();
              } else {
                toggleWorkCaptureOpen();
              }
            }}
          >
            <PlusIcon size={16} />
          </button>
          <button
            type="button"
            class="tasks-icon-btn"
            aria-label="Close Tasks"
            onClick={() => props.onClose()}
          >
            <XIcon size={16} />
          </button>
        </div>
      </header>

      <div class="flow-scroll">
        <div class="flow-column">
          <Show when={!props.connected}>
            <div class="flow-banner" role="status">
              <span>Reconnecting to Superspace… Actions pause until state is fresh.</span>
            </div>
          </Show>

          {/* Inline Quick Capture (hidden by default; revealed via `+` or pressing `C`, closes on submit or `Esc`) */}
          <Show when={displayMode() !== 'routines' && workUi().captureOpen}>
            <form class="work-capture" onSubmit={(e) => void handleQuickCaptureSubmit(e)}>
              <div class="work-capture-line">
                <span class="work-capture-plus" aria-hidden="true">
                  <PlusIcon size={15} />
                </span>
                <input
                  ref={(el) => (captureInputEl = el)}
                  type="text"
                  class="work-capture-input"
                  name="quick-task-title"
                  placeholder={captureKind() === 'milestone' ? 'New milestone…' : 'New task…'}
                  aria-label={captureKind() === 'milestone' ? 'New milestone' : 'New task'}
                  maxlength={160}
                  value={captureTitle()}
                  disabled={captureBusy() || !props.connected}
                  onInput={(e) => {
                    setCaptureTitle(e.currentTarget.value);
                    if (captureError()) setCaptureError(null);
                  }}
                  onKeyDown={(e) => {
                    if (e.key === 'Escape') {
                      e.preventDefault();
                      e.stopPropagation();
                      setWorkCaptureOpen(false);
                      setCaptureError(null);
                    }
                  }}
                />
                <Show when={captureTitle().trim().length > 0}>
                  <button
                    type="submit"
                    class="work-capture-submit"
                    disabled={captureBusy() || !props.connected}
                  >
                    {captureBusy()
                      ? 'Adding…'
                      : captureKind() === 'task' && captureRunAsGoal()
                        ? 'Run'
                        : 'Add'}
                  </button>
                </Show>
              </div>

              <div class="work-capture-options">
                <div class="work-capture-kind" role="group" aria-label="Item kind">
                  <button
                    type="button"
                    class={['work-kind-btn', { 'is-active': captureKind() === 'task' }]}
                    aria-pressed={captureKind() === 'task' ? 'true' : 'false'}
                    onClick={() => setCaptureKind('task')}
                  >
                    Task
                  </button>
                  <button
                    type="button"
                    class={['work-kind-btn', { 'is-active': captureKind() === 'milestone' }]}
                    aria-pressed={captureKind() === 'milestone' ? 'true' : 'false'}
                    onClick={() => {
                      setCaptureKind('milestone');
                      setCaptureRunAsGoal(false);
                    }}
                  >
                    Milestone
                  </button>
                </div>

                <Show when={projectFolders().length > 0}>
                  <select
                    class="work-capture-folder"
                    aria-label="Repository"
                    value={captureKind() === 'milestone' ? captureFolder() : (effectiveCaptureCwd() ?? '')}
                    disabled={captureBusy()}
                    onChange={(e) => setCaptureFolder(e.currentTarget.value)}
                  >
                    <Show when={captureKind() === 'milestone'}>
                      <option value="">All repos</option>
                    </Show>
                    <For each={projectFolders()}>
                      {(folder) => <option value={folder.path}>{folder.name}</option>}
                    </For>
                  </select>
                </Show>

                <Show when={captureKind() === 'task'}>
                  <label class="work-capture-check">
                    <input
                      type="checkbox"
                      checked={captureRunAsGoal()}
                      disabled={captureBusy()}
                      onChange={(e) => setCaptureRunAsGoal(e.currentTarget.checked)}
                    />
                    <span>Run as Goal</span>
                  </label>

                  <Show when={captureRunAsGoal()}>
                    <label class="work-capture-check">
                      <input
                        type="checkbox"
                        checked={captureWorktree()}
                        disabled={captureBusy()}
                        onChange={(e) => setCaptureWorktree(e.currentTarget.checked)}
                      />
                      <span>Worktree</span>
                    </label>
                  </Show>
                </Show>
              </div>

              <Show when={captureError()}>
                {(err) => (
                  <div class="flow-banner is-error" role="alert">
                    <span>{err()}</span>
                    <button type="button" class="flow-quiet-btn" onClick={() => setCaptureError(null)}>
                      Dismiss
                    </button>
                  </div>
                )}
              </Show>
            </form>
          </Show>

          {/* Ephemeral, dismissible 1-line away-recap whisper atop `Now` ONLY (zero persistent header Brief button) */}
          <Show when={showBriefWhisper()}>
            <div class="tasks-brief-whisper-wrap">
              <div class="tasks-brief-whisper">
                <button
                  type="button"
                  class="tasks-brief-whisper-btn"
                  aria-expanded={briefExpanded() ? 'true' : 'false'}
                  onClick={() => setBriefExpanded((v) => !v)}
                >
                  <span class="tasks-brief-whisper-prefix">While you were away</span>
                  <span class="tasks-brief-whisper-sep" aria-hidden="true">·</span>
                  <span class="tasks-brief-whisper-copy">{briefWhisperLine()}</span>
                </button>
                <button
                  type="button"
                  class="tasks-brief-whisper-dismiss"
                  aria-label="Dismiss recap"
                  onClick={() => dismissBriefWhisper()}
                >
                  ×
                </button>
              </div>

              <Show when={briefExpanded()}>
                <section class="flow-brief-card" aria-label="Since you were away">
                  <div class="flow-brief-head">
                    <h2 class="flow-brief-title">Since you were away</h2>
                    <div class="flow-brief-head-actions">
                      <button
                        type="button"
                        class={['flow-quiet-btn', { 'is-speaking': briefSpeaking() }]}
                        aria-pressed={briefSpeaking() ? 'true' : 'false'}
                        onClick={() => void handleReadCatchUpBrief()}
                      >
                        {briefSpeaking() ? 'Stop' : 'Read aloud'}
                      </button>
                      <button
                        type="button"
                        class="flow-quiet-btn"
                        onClick={() => dismissBriefWhisper()}
                      >
                        Dismiss
                      </button>
                    </div>
                  </div>
                  <div class="flow-brief-list">
                    <Show
                      when={workBriefItems().length > 0}
                      fallback={
                        <For each={digestHighlights()}>
                          {(hl) => (
                            <button
                              type="button"
                              class="flow-brief-row"
                              disabled={!hl.workId && !hl.sessionId}
                              onClick={() => {
                                if (hl.workId) {
                                  dismissBriefWhisper();
                                  openWorkDetailInFlow(hl.workId);
                                } else if (hl.sessionId) {
                                  dismissBriefWhisper();
                                  props.onOpenThread(hl.sessionId);
                                }
                              }}
                            >
                              <span
                                class={[
                                  'flow-brief-dot',
                                  {
                                    'is-needs-you': hl.kind === 'needs_you',
                                    'is-decision': hl.kind === 'decision',
                                    'is-ready': hl.kind === 'ready',
                                    'is-working': hl.kind === 'working',
                                  },
                                ]}
                                aria-hidden="true"
                              />
                              <span class="flow-brief-row-body">
                                <span class="flow-brief-row-top">
                                  <span class="flow-brief-row-title">{plainTitle(hl.title)}</span>
                                  <Show when={hl.projectName}>
                                    <span class="flow-stream-meta">{hl.projectName}</span>
                                  </Show>
                                </span>
                                <Show when={hl.summary}>
                                  <span class="flow-brief-row-summary">{hl.summary}</span>
                                </Show>
                              </span>
                            </button>
                          )}
                        </For>
                      }
                    >
                      <For each={workBriefItems()}>
                        {(item) => (
                          <button
                            type="button"
                            class="flow-brief-row"
                            onClick={() => {
                              dismissBriefWhisper();
                              openWorkDetailInFlow(item.workId);
                            }}
                          >
                            <span
                              class={[
                                'flow-brief-dot',
                                {
                                  'is-needs-you': item.derivedState === 'needs_you',
                                  'is-working': item.derivedState === 'working',
                                  'is-decision':
                                    item.derivedState !== 'working' &&
                                    (item.derivedState === 'blocked' || item.status === 'blocked'),
                                  'is-ready':
                                    item.derivedState !== 'working' &&
                                    (item.derivedState === 'review' || item.status === 'review') &&
                                    item.verified === true,
                                },
                              ]}
                              aria-hidden="true"
                            />
                            <span class="flow-brief-row-body">
                              <span class="flow-brief-row-top">
                                <span class="flow-brief-ordinal">{item.ordinal}.</span>
                                <span class="flow-brief-row-title">{item.label}</span>
                                <Show when={item.projectName}>
                                  <span class="flow-stream-meta">{item.projectName}</span>
                                </Show>
                              </span>
                              <span class="flow-brief-row-summary">{formatWorkBriefStatus(item)}</span>
                            </span>
                          </button>
                        )}
                      </For>
                    </Show>
                  </div>
                  <Show when={briefSpeechNote()}>
                    {(note) => (
                      <p class="flow-brief-note" role="status">
                        {note()}
                      </p>
                    )}
                  </Show>
                </section>
              </Show>
            </div>
          </Show>

          <Show when={ui().withdrawnBanner}>
            {(banner) => (
              <div class="flow-banner" role="status">
                <div class="flow-banner-body">
                  <span class="flow-banner-title">Resolved by worker</span>
                  <span class="flow-banner-text">{banner().title}</span>
                </div>
                <button type="button" class="flow-quiet-btn" onClick={() => dismissWithdrawnBanner()}>
                  Dismiss
                </button>
              </div>
            )}
          </Show>

          <Show when={ui().error}>
            {(errMsg) => (
              <div class="flow-banner is-error" role="alert">
                <span>{errMsg()}</span>
                <button
                  type="button"
                  class="flow-quiet-btn"
                  onClick={() => void refreshFlow(props.artifacts)}
                >
                  Retry
                </button>
              </div>
            )}
          </Show>

          <Show when={activeDecisionRetry()}>
            {(retry) => (
              <div class="flow-banner is-error" role="status">
                <span>{retry().message}</span>
                <button
                  type="button"
                  class="flow-quiet-btn"
                  disabled={decBusy()}
                  onClick={() => {
                    const r = retry();
                    const art = props.artifacts.get(r.artifactId);
                    void submitDecisionBody(
                      art ?? { id: r.artifactId, revision: r.body.expectedRevision, sessionId: selectedItem()?.sessionId },
                      r.body,
                    );
                  }}
                >
                  Retry notify
                </button>
              </div>
            )}
          </Show>

          <Show
            when={displayMode() === 'focus'}
            fallback={
              <Show
                when={displayMode() === 'routines'}
                fallback={
                  <WorkSurface
                    snapshot={snapshot()}
                    sessions={props.sessions}
                    spaceId={props.spaceId ?? 'main'}
                    now={props.now}
                    connected={props.connected}
                    onOpenThread={props.onOpenThread}
                    onPeekProof={props.onPeekProof}
                    onOpenArtifact={props.onOpenArtifact}
                  />
                }
              >
                <RoutinesSurface
                  sessions={props.sessions}
                  spaceId={props.spaceId ?? 'main'}
                  now={props.now}
                  connected={props.connected}
                  onOpenThread={props.onOpenThread}
                />
              </Show>
            }
          >
            {/* ---- `Now` View (Tactical — Human-Actionable Only) ---- */}
            <div role="tabpanel" aria-label="Now">
              <Show
                when={activeDetailItemInNow()}
                fallback={
                  <Show
                    when={openTriageItemId() !== null || Boolean(anchoredOutcome())}
                    fallback={
                      <Show
                        when={!ui().loading || snapshot() !== null}
                        fallback={
                          <div class="flow-zero" role="status">
                            <p class="flow-zero-sub">Loading tasks…</p>
                          </div>
                        }
                      >
                        <Show
                          when={nowProjection().entries.length > 0}
                          fallback={
                            <div class="flow-zero">
                              <h2 class="flow-zero-title">All clear</h2>
                              <p class="flow-zero-sub">Nothing needs you right now</p>
                              <Show when={snoozed().length > 0}>
                                <div class="flow-zero-actions">
                                  <button
                                    type="button"
                                    class="flow-quiet-btn"
                                    onClick={() => toggleShowSnoozed()}
                                  >
                                    {ui().showSnoozed
                                      ? 'Hide snoozed'
                                      : `Show ${snoozed().length} snoozed`}
                                  </button>
                                </div>
                              </Show>
                              <Show when={ui().showSnoozed && snoozed().length > 0}>
                                {renderSnoozedList()}
                              </Show>
                            </div>
                          }
                        >
                          {/* Zero section headers when <= 7 items; ONLY 2 monochrome headers (`Action needed` / `Ready to land`) when > 7 */}
                          <Show
                            when={nowProjection().splitIntoSections}
                            fallback={
                              <div class="work-group-list">
                                <For each={nowProjection().entries} keyed={(e) => e.id}>
                                  {(entry) => (
                                    <NowRow entry={entry()} onOpen={handleOpenNowEntry} />
                                  )}
                                </For>
                              </div>
                            }
                          >
                            <div class="work-groups">
                              <Show when={nowProjection().actionNeeded.length > 0}>
                                <section class="work-group" aria-label="Action needed">
                                  <div class="work-group-head">
                                    <h2 class="work-group-title">Action needed</h2>
                                    <span class="work-group-count">{nowProjection().actionNeeded.length}</span>
                                  </div>
                                  <div class="work-group-list">
                                    <For each={nowProjection().actionNeeded} keyed={(e) => e.id}>
                                      {(entry) => (
                                        <NowRow entry={entry()} onOpen={handleOpenNowEntry} />
                                      )}
                                    </For>
                                  </div>
                                </section>
                              </Show>

                              <Show when={nowProjection().readyToLand.length > 0}>
                                <section class="work-group" aria-label="Ready to land">
                                  <div class="work-group-head">
                                    <h2 class="work-group-title">Ready to land</h2>
                                    <span class="work-group-count">{nowProjection().readyToLand.length}</span>
                                  </div>
                                  <div class="work-group-list">
                                    <For each={nowProjection().readyToLand} keyed={(e) => e.id}>
                                      {(entry) => (
                                        <NowRow entry={entry()} onOpen={handleOpenNowEntry} />
                                      )}
                                    </For>
                                  </div>
                                </section>
                              </Show>
                            </div>
                          </Show>

                          <Show when={snoozed().length > 0}>
                            <div class="flow-snoozed-footer">
                              <button
                                type="button"
                                class="work-disclosure-row"
                                aria-expanded={ui().showSnoozed ? 'true' : 'false'}
                                onClick={() => toggleShowSnoozed()}
                              >
                                <span
                                  class={['work-milestone-chevron', { 'is-open': ui().showSnoozed }]}
                                  aria-hidden="true"
                                >
                                  <ChevronRightIcon size={12} />
                                </span>
                                <span class="work-disclosure-label">
                                  Snoozed · {snoozed().length}
                                </span>
                              </button>
                              <Show when={ui().showSnoozed}>{renderSnoozedList()}</Show>
                            </div>
                          </Show>
                        </Show>

                        {/* Collapsed monochrome footer at bottom of `Now`: `N running quietly ▸` */}
                        <Show when={runningQuietCount() > 0}>
                          <section class="work-band tasks-running-footer" aria-label="Running quietly">
                            <button
                              type="button"
                              class={['work-disclosure-row', { 'is-open': workUi().runningExpanded }]}
                              aria-expanded={workUi().runningExpanded ? 'true' : 'false'}
                              onClick={() => toggleWorkRunningExpanded()}
                            >
                              <span
                                class={['work-milestone-chevron', { 'is-open': workUi().runningExpanded }]}
                                aria-hidden="true"
                              >
                                <ChevronRightIcon size={12} />
                              </span>
                              <span class="work-disclosure-label">
                                {runningQuietCount()} running quietly
                              </span>
                            </button>

                            <Show when={workUi().runningExpanded}>
                              <div class="work-group-list">
                                <For each={nowProjection().runningTasks} keyed={(t) => t.id}>
                                  {(task) => {
                                    const presence = createMemo(() => formatWorkLivePresence(task()));
                                    return (
                                      <div class="work-row-wrap">
                                        <button
                                          type="button"
                                          class="work-row"
                                          onClick={() => openWorkItemDetail(task().id)}
                                        >
                                          <span class="work-glyph is-tone-monochrome is-working" aria-hidden="true" />
                                          <span class="work-row-body">
                                            <span class="work-row-main">
                                              <span class="work-row-title" title={task().title}>
                                                {task().title}
                                              </span>
                                              <Show when={task().milestoneTitle}>
                                                {(m) => <span class="work-row-project">{m()}</span>}
                                              </Show>
                                            </span>
                                            <Show when={presence()}>
                                              {(p) => <span class="work-row-presence">{p()}</span>}
                                            </Show>
                                          </span>
                                          <span class="work-row-signal">Running</span>
                                        </button>
                                      </div>
                                    );
                                  }}
                                </For>
                                <For each={nowProjection().runningUnlinkedSessions} keyed={(s) => s.sessionId}>
                                  {(session) => {
                                    const presence = createMemo(() => {
                                      const parts: string[] = [];
                                      if (session().backend) parts.push(backendLabel(session().backend!));
                                      if (session().summary) parts.push(session().summary!);
                                      return parts.join(' · ');
                                    });
                                    return (
                                      <div class="work-row-wrap">
                                        <button
                                          type="button"
                                          class="work-row"
                                          onClick={() => props.onOpenThread(session().sessionId)}
                                        >
                                          <span class="work-glyph is-tone-monochrome is-working" aria-hidden="true" />
                                          <span class="work-row-body">
                                            <span class="work-row-main">
                                              <span class="work-row-title" title={plainTitle(session().title)}>
                                                {plainTitle(session().title)}
                                              </span>
                                              <Show when={session().projectName && session().projectName !== 'Workspace'}>
                                                <span class="work-row-project">{session().projectName}</span>
                                              </Show>
                                            </span>
                                            <Show when={presence()}>
                                              {(p) => <span class="work-row-presence">{p()}</span>}
                                            </Show>
                                          </span>
                                          <span class="work-row-signal">Running</span>
                                        </button>
                                      </div>
                                    );
                                  }}
                                </For>
                              </div>
                            </Show>
                          </section>
                        </Show>
                      </Show>
                    }
                  >
                    {/* ---- Drilled-in Runtime Approval / Decision / Goal Card (450ms arming + safety invariants) ---- */}
                    <div class="work-detail-nav">
                      <button
                        type="button"
                        class="work-back-btn"
                        onClick={() => {
                          setOpenTriageItemId(null);
                          setAnchoredOutcome(undefined);
                        }}
                      >
                        <ChevronLeftIcon size={15} />
                        <span>Now</span>
                      </button>
                    </div>

                    <Show
                      when={anchoredOutcome()}
                      fallback={
                        <Show when={selectedItem()}>
                          {(item) => {
                            const isRuntime = createMemo(() => isRuntimeNeedsYouItem(item()));
                            const isDecision = createMemo(() => item().kind === 'decision');
                            const isGoal = createMemo(() => item().kind === 'goal');
                            const goalPres = createMemo(() => (isGoal() ? classifyGoalFlowItem(item()) : undefined));
                            const isPendingKind = createMemo(
                              () =>
                                item().kind === 'approval' ||
                                item().kind === 'plan' ||
                                item().kind === 'question',
                            );
                            const hasGoalEvidence = createMemo(() => {
                              const cur = item();
                              return Boolean(
                                cur.goalCheckCommand ||
                                  cur.goalCheckPassed !== undefined ||
                                  cur.goalCheckOutput ||
                                  cur.goalAuditVerdict,
                              );
                            });
                            return (
                              <>
                                <Show when={decisions().length > 1}>
                                  <div class="flow-focus-bar">
                                    <span class="flow-counter">
                                      {selectedIndex() >= 0
                                        ? `${selectedIndex() + 1} of ${decisions().length}`
                                        : `${decisions().length} waiting`}
                                    </span>
                                    <div class="flow-pager">
                                      <button
                                        type="button"
                                        class="flow-pager-btn"
                                        aria-label="Previous item"
                                        disabled={!prevId()}
                                        onClick={() => {
                                          prevFlowItem();
                                          setOpenTriageItemId(flowStore.get().selectedItemId);
                                        }}
                                      >
                                        <ChevronLeftIcon size={16} />
                                      </button>
                                      <button
                                        type="button"
                                        class="flow-pager-btn"
                                        aria-label="Next item"
                                        disabled={!nextId()}
                                        onClick={() => {
                                          nextFlowItem();
                                          setOpenTriageItemId(flowStore.get().selectedItemId);
                                        }}
                                      >
                                        <ChevronRightIcon size={16} />
                                      </button>
                                    </div>
                                  </div>
                                </Show>

                                <div class="flow-card-shell">
                                  <Show when={swipeX() < -12}>
                                    <div class="flow-swipe-hint" aria-hidden="true">
                                      {swipeX() <= SWIPE_SNOOZE_THRESHOLD_PX ? 'Release to snooze 15m' : 'Snooze 15m'}
                                    </div>
                                  </Show>

                                  <article
                                    class={['flow-card', { 'is-swiping': swiping() }]}
                                    style={swipeX() !== 0 ? { transform: `translate3d(${swipeX()}px, 0, 0)` } : undefined}
                                    onPointerDown={handleCardPointerDown}
                                    onPointerMove={handleCardPointerMove}
                                    onPointerUp={finishCardSwipe}
                                    onPointerCancel={finishCardSwipe}
                                  >
                                    <div class="flow-card-meta">
                                      <Show
                                        when={isGoal()}
                                        fallback={
                                          <Show
                                            when={isRuntime()}
                                            fallback={<span class="flow-monochrome-dot" aria-hidden="true" />}
                                          >
                                            <span class="flow-runtime-dot" aria-hidden="true" />
                                          </Show>
                                        }
                                      >
                                        <span
                                          class={[
                                            goalPres()?.indicatorTone === 'emerald'
                                              ? 'flow-emerald-dot'
                                              : goalPres()?.indicatorTone === 'amber'
                                                ? 'flow-runtime-dot'
                                                : 'flow-monochrome-dot',
                                          ]}
                                          aria-hidden="true"
                                        />
                                      </Show>
                                      <span
                                        class={[
                                          'flow-pill',
                                          {
                                            'is-verified': goalPres()?.variant === 'verified',
                                            'is-warn':
                                              goalPres()?.variant === 'blocked' || goalPres()?.variant === 'exhausted',
                                          },
                                        ]}
                                      >
                                        {isGoal()
                                          ? goalPres()?.badgeLabel ?? 'Goal'
                                          : isDecision()
                                            ? 'Decision'
                                            : runtimeKindLabel(item().kind)}
                                      </span>
                                      <Show when={isGoal() && item().goalProgress}>
                                        {(prog) => <span class="flow-pill is-muted">{prog()}</span>}
                                      </Show>
                                      <Show when={item().projectName}>
                                        <span>{item().projectName}</span>
                                      </Show>
                                      <Show when={item().backend}>
                                        {(b) => (
                                          <>
                                            <span class="flow-meta-sep" aria-hidden="true">·</span>
                                            <span>{backendLabel(b())}</span>
                                          </>
                                        )}
                                      </Show>
                                      <span class="flow-meta-sep" aria-hidden="true">·</span>
                                      <span>{ago(item().createdAt, props.now)}</span>
                                    </div>

                                    <Show
                                      when={isGoal()}
                                      fallback={
                                        <Show
                                          when={isDecision()}
                                          fallback={
                                            <>
                                              <h2 class="flow-card-title">{item().title || plainTitle(item().sessionTitle)}</h2>
                                              <div class="flow-card-session">{plainTitle(item().sessionTitle)}</div>
                                              <Show
                                                when={isPendingKind()}
                                                fallback={
                                                  <>
                                                    <p class="flow-card-summary">{item().summary}</p>
                                                    <div class="flow-dec-actions">
                                                      <button
                                                        type="button"
                                                        class="flow-primary-btn"
                                                        onClick={() => props.onOpenThread(item().sessionId)}
                                                      >
                                                        Open thread
                                                      </button>
                                                    </div>
                                                  </>
                                                }
                                              >
                                                <Show
                                                  when={keyedPendingItem().length > 0}
                                                  fallback={
                                                    <>
                                                      <Show when={item().summary}>
                                                        <p class="flow-card-summary">{item().summary}</p>
                                                      </Show>
                                                      <div class="flow-banner" role="status">
                                                        <span>
                                                          {loadingLive() || !props.connected
                                                            ? 'Loading fresh request details…'
                                                            : fetchedLive()?.error || 'Open thread to inspect and respond.'}
                                                        </span>
                                                        <button
                                                          type="button"
                                                          class="flow-quiet-btn"
                                                          onClick={() => props.onOpenThread(item().sessionId)}
                                                        >
                                                          Open thread
                                                        </button>
                                                      </div>
                                                    </>
                                                  }
                                                >
                                                  <div class="flow-runtime-body">
                                                    <For each={keyedPendingItem()} keyed={(entry) => entry.key}>
                                                      {(entry) => (
                                                        <PendingCard
                                                          sessionId={entry().item.sessionId}
                                                          request={entry().request}
                                                          mode="triage"
                                                          cwd={entry().cwd}
                                                          armed={armed() && props.connected}
                                                          titleRef={(el) => (titleEl = el)}
                                                          onOutcome={(outcome, label) => {
                                                            setAnchoredOutcome({
                                                              itemId: entry().item.id,
                                                              sessionId: entry().item.sessionId,
                                                              sessionTitle: plainTitle(entry().item.sessionTitle),
                                                              outcome,
                                                              label,
                                                            });
                                                            void refreshFlow(props.artifacts);
                                                          }}
                                                        />
                                                      )}
                                                    </For>
                                                  </div>
                                                </Show>
                                              </Show>
                                            </>
                                          }
                                        >
                                          <Show
                                            when={focusedDecisionKey()}
                                            keyed
                                            fallback={
                                              <>
                                                <h2 class="flow-card-title">{item().title}</h2>
                                                <Show when={focusedDecisionRevisionMismatch()}>
                                                  <div class="flow-banner" role="status">
                                                    <span>Syncing latest decision revision…</span>
                                                    <button
                                                      type="button"
                                                      class="flow-quiet-btn"
                                                      onClick={() => void refreshFlow(props.artifacts)}
                                                    >
                                                      Refresh
                                                    </button>
                                                  </div>
                                                </Show>
                                                <Show when={item().summary}>
                                                  <p class="flow-card-summary">{item().summary}</p>
                                                </Show>
                                                <Show when={item().sessionId}>
                                                  <div class="flow-dec-actions">
                                                    <button
                                                      type="button"
                                                      class="flow-primary-btn"
                                                      onClick={() => props.onOpenThread(item().sessionId)}
                                                    >
                                                      Open thread
                                                    </button>
                                                  </div>
                                                </Show>
                                              </>
                                            }
                                          >
                                            {(_revKey) => (
                                              <Show when={focusedDecisionPayload()}>
                                                {(payload) => (
                                                  <>
                                                    <h2 class="flow-card-title">{payload().question}</h2>
                                                    <Show when={payload().reason}>
                                                      {(reason) => <p class="flow-card-summary">{reason()}</p>}
                                                    </Show>

                                                    <Show when={payload().artifactId}>
                                                      {(compId) => (
                                                        <div class="flow-dec-actions">
                                                          <button
                                                            type="button"
                                                            class="flow-quiet-btn"
                                                            onClick={() => props.onOpenArtifact(compId())}
                                                          >
                                                            Peek comparison
                                                          </button>
                                                        </div>
                                                      )}
                                                    </Show>

                                                    <Show
                                                      when={!focusedDecisionWithdrawn()}
                                                      fallback={
                                                        <div class="flow-dec-withdrawn" role="status">
                                                          <span class="flow-dec-withdrawn-title">Resolved by worker</span>
                                                          <Show when={payload().withdrawnReason}>
                                                            {(reason) => (
                                                              <p class="flow-dec-withdrawn-reason">{reason()}</p>
                                                            )}
                                                          </Show>
                                                        </div>
                                                      }
                                                    >
                                                      <div
                                                        class="flow-dec-options"
                                                        role="radiogroup"
                                                        aria-label={payload().question}
                                                      >
                                                        <For each={payload().options}>
                                                          {(opt) => {
                                                            const isSelected = createMemo(
                                                              () => focusedDecisionSelectedOption() === opt.id,
                                                            );
                                                            return (
                                                              <button
                                                                type="button"
                                                                role="radio"
                                                                aria-checked={isSelected() ? 'true' : 'false'}
                                                                class={['flow-dec-option', { 'is-selected': isSelected() }]}
                                                                disabled={decBusy()}
                                                                onClick={() => {
                                                                  const art = focusedDecisionArtifact();
                                                                  if (art) setDecisionDraft(art.id, art.revision, opt.id);
                                                                }}
                                                              >
                                                                <span class="flow-dec-radio" aria-hidden="true">
                                                                  <Show when={isSelected()}>
                                                                    <span class="flow-dec-radio-dot" />
                                                                  </Show>
                                                                </span>
                                                                <span class="flow-dec-opt-body">
                                                                  <span class="flow-dec-opt-top">
                                                                    <span class="flow-dec-opt-label">{opt.label}</span>
                                                                    <Show when={opt.recommended}>
                                                                      <span class="flow-dec-rec">Recommended</span>
                                                                    </Show>
                                                                  </span>
                                                                  <Show when={opt.description}>
                                                                    {(desc) => (
                                                                      <span class="flow-dec-opt-desc">{desc()}</span>
                                                                    )}
                                                                  </Show>
                                                                </span>
                                                              </button>
                                                            );
                                                          }}
                                                        </For>
                                                      </div>

                                                      <input
                                                        type="text"
                                                        class="flow-dec-note"
                                                        placeholder="Optional note for the agent…"
                                                        value={focusedDecisionNote()}
                                                        disabled={decBusy()}
                                                        onInput={(e) => {
                                                          const art = focusedDecisionArtifact();
                                                          if (art) setDecisionNote(art.id, art.revision, e.currentTarget.value);
                                                        }}
                                                        onKeyDown={(e) => {
                                                          if (e.key === 'Enter' && !e.isComposing && props.connected) {
                                                            e.preventDefault();
                                                            void handleConfirmDecision();
                                                          }
                                                        }}
                                                      />

                                                      <div class="flow-dec-actions">
                                                        <button
                                                          type="button"
                                                          class="flow-primary-btn"
                                                          disabled={
                                                            decBusy() ||
                                                            !focusedDecisionSelectedOption() ||
                                                            !props.connected ||
                                                            focusedDecisionRevisionMismatch()
                                                          }
                                                          onClick={() => void handleConfirmDecision()}
                                                        >
                                                          {decBusy() ? 'Saving…' : 'Confirm choice'}
                                                        </button>
                                                      </div>

                                                      <Show when={decError()}>
                                                        {(msg) => (
                                                          <div class="flow-banner is-error" role="alert">
                                                            <span>{msg()}</span>
                                                          </div>
                                                        )}
                                                      </Show>
                                                    </Show>
                                                  </>
                                                )}
                                              </Show>
                                            )}
                                          </Show>
                                        </Show>
                                      }
                                    >
                                      <div class="flow-goal-body">
                                        <h2 class="flow-card-title">{item().title || plainTitle(item().sessionTitle)}</h2>
                                        <div class="flow-card-session">{plainTitle(item().sessionTitle)}</div>

                                        <Show when={item().summary}>
                                          <p class="flow-card-summary">{item().summary}</p>
                                        </Show>

                                        <Show when={hasGoalEvidence()}>
                                          <div class="flow-goal-evidence">
                                            <Show
                                              when={
                                                item().goalCheckCommand ||
                                                item().goalCheckPassed !== undefined ||
                                                item().goalCheckOutput
                                              }
                                            >
                                              <div class="flow-goal-evidence-row">
                                                <span
                                                  class={[
                                                    'flow-goal-badge',
                                                    {
                                                      'is-passed': item().goalCheckPassed === true,
                                                      'is-failed': item().goalCheckPassed === false,
                                                    },
                                                  ]}
                                                >
                                                  {item().goalCheckPassed === true
                                                    ? 'Check passed'
                                                    : item().goalCheckPassed === false
                                                      ? 'Check failed'
                                                      : 'Check'}
                                                </span>
                                                <Show when={item().goalCheckCommand}>
                                                  {(cmd) => <code class="flow-goal-cmd">{cmd()}</code>}
                                                </Show>
                                              </div>
                                              <Show when={item().goalCheckOutput}>
                                                {(out) => <pre class="flow-goal-output">{out()}</pre>}
                                              </Show>
                                            </Show>

                                            <Show when={item().goalAuditVerdict}>
                                              {(verdict) => (
                                                <div class="flow-goal-evidence-row">
                                                  <span
                                                    class={[
                                                      'flow-goal-badge',
                                                      {
                                                        'is-passed': verdict() === 'approved',
                                                        'is-warn': verdict() === 'changes_required',
                                                      },
                                                    ]}
                                                  >
                                                    {verdict() === 'approved' ? 'Approved' : 'Changes requested'}
                                                  </span>
                                                  <Show when={item().goalAuditBackend}>
                                                    {(audBackend) => (
                                                      <span class="flow-goal-audit-by">
                                                        Blind review · {backendLabel(audBackend())}
                                                      </span>
                                                    )}
                                                  </Show>
                                                </div>
                                              )}
                                            </Show>
                                          </div>
                                        </Show>

                                        <div class="flow-goal-actions">
                                          <For each={goalPres()?.actions ?? []}>
                                            {(act) => (
                                              <Show
                                                when={act === 'open_diff'}
                                                fallback={
                                                  <Show
                                                    when={act === 'resume'}
                                                    fallback={
                                                      <Show
                                                        when={act === 'continue_5'}
                                                        fallback={
                                                          <Show
                                                            when={act === 'stop'}
                                                            fallback={
                                                              <button
                                                                type="button"
                                                                class="flow-goal-btn"
                                                                disabled={!item().sessionId}
                                                                onClick={() => props.onOpenThread(item().sessionId)}
                                                              >
                                                                Open Thread
                                                              </button>
                                                            }
                                                          >
                                                            <button
                                                              type="button"
                                                              class="flow-goal-btn is-danger"
                                                              disabled={goalBusy() || !props.connected || !item().goalId}
                                                              onClick={() => {
                                                                const cur = item();
                                                                void runGoalCardAction(cur, () =>
                                                                  stopGoalById(cur.goalId!, cur.goalRevision),
                                                                );
                                                              }}
                                                            >
                                                              Stop
                                                            </button>
                                                          </Show>
                                                        }
                                                      >
                                                        <button
                                                          type="button"
                                                          class={[
                                                            goalPres()?.variant === 'exhausted'
                                                              ? 'flow-primary-btn'
                                                              : 'flow-goal-btn',
                                                          ]}
                                                          disabled={
                                                            goalBusy() ||
                                                            goalExtendCooldown() ||
                                                            !props.connected ||
                                                            !item().goalId
                                                          }
                                                          onClick={() => {
                                                            const cur = item();
                                                            void runGoalCardAction(
                                                              cur,
                                                              () =>
                                                                updateGoal(cur.goalId!, {
                                                                  addTurns: 5,
                                                                  ...(cur.goalRevision !== undefined
                                                                    ? { expectedRevision: cur.goalRevision }
                                                                    : {}),
                                                                }),
                                                              { extendLatch: true },
                                                            );
                                                          }}
                                                        >
                                                          {goalBusy()
                                                            ? 'Updating…'
                                                            : goalPres()?.variant === 'exhausted'
                                                              ? 'Continue +5'
                                                              : '+5 turns'}
                                                        </button>
                                                      </Show>
                                                    }
                                                  >
                                                    <button
                                                      type="button"
                                                      class="flow-primary-btn"
                                                      disabled={goalBusy() || !props.connected || !item().goalId}
                                                      onClick={() => {
                                                        const cur = item();
                                                        void runGoalCardAction(cur, () =>
                                                          resumeGoalById(cur.goalId!, cur.goalRevision),
                                                        );
                                                      }}
                                                    >
                                                      {goalBusy() ? 'Resuming…' : 'Resume'}
                                                    </button>
                                                  </Show>
                                                }
                                              >
                                                <button
                                                  type="button"
                                                  class="flow-primary-btn"
                                                  disabled={!item().sessionId}
                                                  onClick={() =>
                                                    props.onPeekProof({
                                                      kind: 'diffs',
                                                      label: 'Changes',
                                                      sessionId: item().sessionId,
                                                    })
                                                  }
                                                >
                                                  Open Diff
                                                </button>
                                              </Show>
                                            )}
                                          </For>
                                        </div>

                                        <Show when={goalError() && goalError()!.goalId === item().goalId}>
                                          <div class="flow-banner is-error" role="alert">
                                            <span>{goalError()!.message}</span>
                                          </div>
                                        </Show>
                                      </div>
                                    </Show>

                                    <div class="flow-card-footer">
                                      <Show
                                        when={
                                          item().proof &&
                                          !(
                                            isGoal() &&
                                            item().proof!.kind === 'diffs' &&
                                            goalPres()?.actions.includes('open_diff')
                                          )
                                        }
                                      >
                                        <button
                                          type="button"
                                          class="flow-footer-btn"
                                          onClick={() => props.onPeekProof(item().proof!)}
                                        >
                                          Peek {item().proof!.label}
                                        </button>
                                      </Show>
                                      <Show when={item().sessionId && !isGoal()}>
                                        <button
                                          type="button"
                                          class="flow-footer-btn"
                                          onClick={() => props.onOpenThread(item().sessionId)}
                                        >
                                          Open thread
                                        </button>
                                      </Show>
                                      <button
                                        type="button"
                                        class="flow-footer-btn"
                                        disabled={!props.connected}
                                        onClick={() => {
                                          void snoozeFlow(item(), DEFAULT_FLOW_SNOOZE_MS, props.artifacts);
                                          setOpenTriageItemId(null);
                                        }}
                                      >
                                        Snooze 15m
                                      </button>
                                    </div>
                                  </article>
                                </div>
                              </>
                            );
                          }}
                        </Show>
                      }
                    >
                      {(anchored) => (
                        <article class="flow-card" role="status">
                          <div class="flow-card-meta">
                            <span class="flow-monochrome-dot" aria-hidden="true" />
                            <span>{anchored().sessionTitle}</span>
                          </div>
                          <h2 class="flow-card-title">{anchored().label}</h2>
                          <div class="flow-dec-actions">
                            <button
                              type="button"
                              class="flow-primary-btn"
                              onClick={() => {
                                setAnchoredOutcome(undefined);
                                setOpenTriageItemId(null);
                              }}
                            >
                              Back to Now
                            </button>
                            <button
                              type="button"
                              class="flow-quiet-btn"
                              onClick={() => props.onOpenThread(anchored().sessionId)}
                            >
                              Open thread
                            </button>
                          </div>
                        </article>
                      )}
                    </Show>
                  </Show>
                }
              >
                {(detailItem) => (
                  <WorkDetail
                    item={detailItem()}
                    allWorkItems={nowSourceWorkItems()}
                    sessions={props.sessions}
                    now={props.now}
                    connected={props.connected}
                    onBack={() => closeWorkItemDetail()}
                    onSelectWork={(wid) => openWorkItemDetail(wid)}
                    onOpenThread={props.onOpenThread}
                    onPeekProof={props.onPeekProof}
                    onOpenArtifact={props.onOpenArtifact}
                  />
                )}
              </Show>
            </div>
          </Show>
        </div>
      </div>

      {/* Shared whisper-quiet floating Undo toast for 0ms optimistic Work mutations across `Now` & `Milestones` */}
      <Show when={workUi().undoToast}>
        {(toast) => (
          <div class="work-undo-toast" role="status" aria-live="polite">
            <span class="work-undo-toast-label">{toast().label}</span>
            <button
              type="button"
              class="work-undo-toast-btn"
              disabled={!props.connected}
              onClick={() => void undoLastWorkMutation().catch(() => {})}
            >
              Undo
            </button>
            <button
              type="button"
              class="work-undo-toast-dismiss"
              aria-label="Dismiss notification"
              onClick={() => dismissWorkUndoToast(toast().id)}
            >
              ×
            </button>
          </div>
        )}
      </Show>
    </section>
  );
}
