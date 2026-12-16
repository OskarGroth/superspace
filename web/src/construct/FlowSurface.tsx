// Adaptive Flow Surface (Focus Mode + Overview Mode + 1-Tap Ari Voice Pulse).
// Solid 2 component backed by plain-TS `flowStore` (zero Solid inside `web/src/state/flow.ts`).
//
// Invariants:
// - Never destructures props; never writes reactive state in memos, effect compute fns, or body.
// - Inline single-plane stage view (zero `position: fixed` overlays, zero WorkspaceSpec/Undo pollution).
// - Selection uses stable `FlowItem.id` (never index).
// - Runtime approvals preserve 450ms arming delay, `defaultToNo`, `expectedRevision`, `ended`,
//   and NEVER allow swipe-to-approve (swipe left is strictly non-destructive snooze only!).
// - Warm amber is strictly semantic for host-owned runtime needs-you ONLY (never structured decisions).

import { createEffect, createMemo, createSignal, For, onSettled, Show } from 'solid-js';
import type {
  Artifact,
  FlowDigestHighlight,
  FlowItem,
  FlowProofRef,
  FlowStream,
  LiveState,
  PendingRequest,
  SessionSummary,
} from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { sessionPath } from '../api.ts';
import { ago, backendLabel, plainTitle } from '../format.ts';
import { PendingCard, type AnswerOutcome } from '../Live.tsx';
import {
  classifyGoalFlowItem,
  clearDecisionDraft,
  composeWebVoicePulse,
  decisionDraftKey,
  DEFAULT_FLOW_SNOOZE_MS,
  dismissWithdrawnBanner,
  filterOutcomesByProject,
  filterStreamsByProject,
  flowStore,
  groupOverviewStreams,
  isConfirmedWithdrawnArtifact,
  isRuntimeNeedsYouItem,
  launchBlindAudit,
  launchCouncil,
  nextFlowItem,
  prevFlowItem,
  refreshFlow,
  setDecisionDraft,
  setDecisionNote,
  setFlowDisplayMode,
  setFlowProjectFilter,
  snoozeFlow,
  speakCatchUpBrief,
  speakWebVoicePulse,
  stepFlowItemId,
  stopWebVoicePulse,
  syncFlowWithdrawnArtifacts,
  toggleShowSnoozed,
  unsnoozeFlow,
} from '../state/flow.ts';
import { resumeGoalById, stopGoalById, updateGoal } from '../state/goals.ts';
import { parseDecisionPayload, type ReviewSubmitBody, type ReviewSubmitResult } from './DecisionPane.tsx';
import { ChevronLeftIcon, ChevronRightIcon, XIcon } from './icons.tsx';
import { reviewArtifact as submitArtifactReview } from './store.ts';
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

function formatWorkerCount(stream: FlowStream): string | undefined {
  if (stream.workerCount <= 0) return undefined;
  const base = `${stream.workerCount} ${stream.workerCount === 1 ? 'worker' : 'workers'}`;
  if (stream.activeWorkers > 0) {
    return `${stream.activeWorkers} active · ${base}`;
  }
  return base;
}

export function FlowSurface(props: FlowSurfaceProps) {
  const ui = fromStore(flowStore);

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

  const [pulseSpeaking, setPulseSpeaking] = createSignal(false);
  const [pulseCaption, setPulseCaption] = createSignal<string | undefined>(undefined);
  const [briefOpen, setBriefOpen] = createSignal(false);
  const [briefSpeaking, setBriefSpeaking] = createSignal(false);
  const [briefSpeechNote, setBriefSpeechNote] = createSignal<string | undefined>(undefined);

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

  // Immediate refresh on mount + visibilitychange wake re-sync (iPhone lock screen wake).
  onSettled(() => {
    void refreshFlow(props.artifacts);
    const onVis = () => {
      if (document.visibilityState === 'visible') {
        setResumeSeq((n) => n + 1);
        void refreshFlow(props.artifacts);
      }
    };
    document.addEventListener('visibilitychange', onVis);
    return () => {
      document.removeEventListener('visibilitychange', onVis);
      briefSpeechSeq++;
      stopWebVoicePulse();
      if (goalExtendLatchTimer !== undefined) {
        clearTimeout(goalExtendLatchTimer);
        goalExtendLatchTimer = undefined;
      }
    };
  });

  const snapshot = createMemo(() => ui().snapshot);
  const displayMode = createMemo(() => ui().displayMode);
  const decisions = createMemo(() => snapshot()?.decisions ?? []);
  const snoozed = createMemo(() => snapshot()?.snoozed ?? []);
  const workingCount = createMemo(() => snapshot()?.workingCount ?? 0);
  const digest = createMemo(() => snapshot()?.digest);
  const digestHighlights = createMemo<FlowDigestHighlight[]>(() => (digest()?.highlights ?? []).slice(0, 3));
  const distinctProjects = createMemo<string[]>(() => digest()?.distinctProjects ?? []);
  const activeProject = createMemo<string | null>(() => ui().selectedProject);

  const selectedItem = createMemo<FlowItem | undefined>(() => {
    const list = decisions();
    if (list.length === 0) return undefined;
    const wanted = ui().selectedItemId;
    if (wanted) {
      const hit = list.find((i) => i.id === wanted);
      if (hit) return hit;
    }
    return list[0];
  });

  const selectedIndex = createMemo(() => {
    const cur = selectedItem();
    if (!cur) return -1;
    return decisions().findIndex((i) => i.id === cur.id);
  });

  const prevId = createMemo(() => stepFlowItemId(decisions(), selectedItem()?.id ?? null, -1));
  const nextId = createMemo(() => stepFlowItemId(decisions(), selectedItem()?.id ?? null, 1));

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

  // Fetch fresh `/api/sessions/:id/live` strictly for host-owned runtime request items when visible in Focus mode.
  createEffect(
    () => {
      const cur = selectedItem();
      const inFocus = displayMode() === 'focus';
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
    if (displayMode() !== 'focus') return undefined;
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
    if (displayMode() !== 'focus' || anchoredOutcome()) return '';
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

  // Keyed single-element list forces clean remount of PendingCard on request/revision swap.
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

  // Trigger Flow resync if the artifact store moved ahead of the Flow snapshot revision.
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

  // 1-Tap Ari Voice Pulse (strictly read-only summary, never triggers approvals).
  const handleVoicePulse = async () => {
    if (pulseSpeaking()) {
      stopWebVoicePulse();
      setPulseSpeaking(false);
      return;
    }
    briefSpeechSeq++;
    setBriefSpeaking(false);
    setBriefSpeechNote(undefined);
    const snap = snapshot() ?? (await refreshFlow(props.artifacts));
    if (!snap) return;
    const brief = composeWebVoicePulse(snap);
    setPulseCaption(brief);
    setPulseSpeaking(true);
    try {
      await speakWebVoicePulse(brief);
    } finally {
      setPulseSpeaking(false);
    }
  };

  // 1-Tap Catch-Up Brief read aloud (strictly local-only sanitized speech, never triggers approvals).
  const handleReadCatchUpBrief = async () => {
    if (briefSpeaking()) {
      briefSpeechSeq++;
      stopWebVoicePulse();
      setBriefSpeaking(false);
      setBriefSpeechNote(undefined);
      return;
    }
    const snap = snapshot();
    if (!snap?.digest) return;
    const seq = ++briefSpeechSeq;
    setPulseSpeaking(false);
    setBriefSpeechNote(undefined);
    setBriefSpeaking(true);
    try {
      const outcome = await speakCatchUpBrief(snap.digest.spokenBrief, snap);
      if (seq === briefSpeechSeq && outcome === 'unavailable') {
        setBriefSpeechNote('Local voice unavailable on this device.');
      }
    } finally {
      if (seq === briefSpeechSeq) setBriefSpeaking(false);
    }
  };

  const closeBriefCard = () => {
    setBriefOpen(false);
    setBriefSpeechNote(undefined);
    if (briefSpeaking()) {
      briefSpeechSeq++;
      stopWebVoicePulse();
      setBriefSpeaking(false);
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
    // Strictly clamp to left-only drag (never swipe-right to approve).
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

  const filteredStreams = createMemo(() => filterStreamsByProject(snapshot()?.streams ?? [], activeProject()));
  const filteredOutcomes = createMemo(() => filterOutcomesByProject(snapshot()?.outcomes ?? [], activeProject()));
  const overviewGroups = createMemo(() => groupOverviewStreams(filteredStreams()));

  const renderStreamRow = (stream: FlowStream) => {
    const workers = createMemo(() => formatWorkerCount(stream));
    const detail = createMemo(() => stream.ephemeralStep || stream.summary || stream.goalProgress || '');
    const auditState = createMemo(() => ui().blindAuditBySession[stream.sessionId]);
    const councilState = createMemo(() => ui().councilBySession[stream.sessionId]);
    return (
      <div class="flow-stream-row">
        <div class="flow-stream-main">
          <div class="flow-stream-top">
            <span class="flow-stream-title" title={plainTitle(stream.title)}>
              {plainTitle(stream.title)}
            </span>
            <span class="flow-stream-meta">{stream.projectName}</span>
            <Show when={workers()}>
              {(w) => (
                <>
                  <span class="flow-meta-sep" aria-hidden="true">·</span>
                  <span class="flow-stream-meta">{w()}</span>
                </>
              )}
            </Show>
            <Show when={stream.openDecisionCount > 0}>
              <span class="flow-pill is-muted">
                {stream.openDecisionCount === 1 ? '1 decision' : `${stream.openDecisionCount} decisions`}
              </span>
            </Show>
          </div>
          <Show when={detail()}>
            {(d) => <p class="flow-stream-summary">{d()}</p>}
          </Show>
          <Show when={auditState()?.status === 'error'}>
            <p class="flow-stream-whisper is-error" role="status">
              {auditState()?.message}
            </p>
          </Show>
          <Show when={councilState()?.status === 'error'}>
            <p class="flow-stream-whisper is-error" role="status">
              {councilState()?.message}
            </p>
          </Show>
        </div>
        <div class="flow-stream-actions">
          <Show when={stream.proof}>
            {(proof) => (
              <button
                type="button"
                class="flow-quiet-btn"
                onClick={() => props.onPeekProof(proof())}
              >
                Peek
              </button>
            )}
          </Show>
          <Show when={stream.canBlindAudit === true}>
            <button
              type="button"
              class={['flow-quiet-btn', { 'is-muted': auditState()?.status === 'started' }]}
              disabled={
                !props.connected ||
                auditState()?.status === 'pending' ||
                auditState()?.status === 'started'
              }
              onClick={() => void launchBlindAudit(stream.sessionId, stream.backend, props.artifacts)}
            >
              {auditState()?.status === 'pending'
                ? 'Auditing…'
                : auditState()?.status === 'started'
                  ? 'Audit started'
                  : 'Blind audit'}
            </button>
            <button
              type="button"
              class={['flow-quiet-btn', { 'is-muted': councilState()?.status === 'started' }]}
              disabled={
                !props.connected ||
                councilState()?.status === 'pending' ||
                councilState()?.status === 'started'
              }
              onClick={() => void launchCouncil(stream.sessionId, props.artifacts)}
            >
              {councilState()?.status === 'pending'
                ? 'Launching…'
                : councilState()?.status === 'started'
                  ? councilState()?.message ?? 'Council started'
                  : 'Council'}
            </button>
          </Show>
          <button
            type="button"
            class="flow-quiet-btn"
            onClick={() => props.onOpenThread(stream.sessionId)}
          >
            Open
          </button>
        </div>
      </div>
    );
  };

  const renderOutcomeRow = (item: FlowItem) => (
    <div class="flow-stream-row">
      <div class="flow-stream-main">
        <div class="flow-stream-top">
          <span class="flow-stream-title" title={plainTitle(item.title || item.sessionTitle)}>
            {plainTitle(item.title || item.sessionTitle)}
          </span>
          <span class="flow-stream-meta">{item.projectName}</span>
          <span class="flow-meta-sep" aria-hidden="true">·</span>
          <span class="flow-stream-meta">{ago(item.createdAt, props.now)}</span>
        </div>
        <Show when={item.summary}>
          <p class="flow-stream-summary">{item.summary}</p>
        </Show>
      </div>
      <div class="flow-stream-actions">
        <Show when={item.proof}>
          {(proof) => (
            <button
              type="button"
              class="flow-quiet-btn"
              onClick={() => props.onPeekProof(proof())}
            >
              Peek
            </button>
          )}
        </Show>
        <Show when={item.sessionId}>
          <button
            type="button"
            class="flow-quiet-btn"
            onClick={() => props.onOpenThread(item.sessionId)}
          >
            Open
          </button>
        </Show>
      </div>
    </div>
  );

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

  return (
    <section class="flow-surface" aria-label="Adaptive Flow">
      <header class="flow-head">
        <div class="flow-head-left">
          <h1 class="flow-title">Flow</h1>
        </div>

        <div class="flow-segmented" role="tablist" aria-label="Flow view mode">
          <button
            type="button"
            role="tab"
            aria-selected={displayMode() === 'focus' ? 'true' : 'false'}
            class={['flow-seg-btn', { 'is-active': displayMode() === 'focus' }]}
            onClick={() => setFlowDisplayMode('focus')}
          >
            Focus
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={displayMode() === 'overview' ? 'true' : 'false'}
            class={['flow-seg-btn', { 'is-active': displayMode() === 'overview' }]}
            onClick={() => setFlowDisplayMode('overview')}
          >
            Overview
          </button>
        </div>

        <div class="flow-head-right">
          <Show when={digestHighlights().length > 0}>
            <button
              type="button"
              class={['flow-brief-btn', { 'is-active': briefOpen() }]}
              aria-expanded={briefOpen() ? 'true' : 'false'}
              onClick={() => {
                if (briefOpen()) closeBriefCard();
                else setBriefOpen(true);
              }}
            >
              Brief
            </button>
          </Show>
          <button
            type="button"
            class={['flow-pulse-btn', { 'is-speaking': pulseSpeaking() }]}
            aria-pressed={pulseSpeaking() ? 'true' : 'false'}
            aria-label={pulseSpeaking() ? 'Stop voice pulse' : 'Play Ari voice pulse summary'}
            onClick={() => void handleVoicePulse()}
          >
            <span class="flow-pulse-dot" aria-hidden="true" />
            <span>{pulseSpeaking() ? 'Stop' : 'Pulse'}</span>
          </button>
          <button
            type="button"
            class="flow-close-btn"
            aria-label="Close Flow"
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

          <Show when={briefOpen() && digestHighlights().length > 0}>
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
                    onClick={() => closeBriefCard()}
                  >
                    Dismiss
                  </button>
                </div>
              </div>
              <div class="flow-brief-list">
                <For each={digestHighlights()}>
                  {(hl) => (
                    <button
                      type="button"
                      class="flow-brief-row"
                      disabled={!hl.sessionId}
                      onClick={() => {
                        if (hl.sessionId) {
                          closeBriefCard();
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

          <Show when={pulseCaption()}>
            {(caption) => (
              <div class="flow-banner" role="status">
                <div class="flow-banner-body">
                  <span class="flow-banner-title">Voice pulse</span>
                  <span class="flow-banner-text">{caption()}</span>
                </div>
                <button
                  type="button"
                  class="flow-quiet-btn"
                  onClick={() => {
                    stopWebVoicePulse();
                    setPulseSpeaking(false);
                    setPulseCaption(undefined);
                  }}
                >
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
              /* ---- Overview Mode (Linear-Grade Calm Lanes) ---- */
              <div class="flow-lanes" role="tabpanel" aria-label="Workstreams overview">
                <Show when={distinctProjects().length > 1}>
                  <div class="flow-project-bar" role="group" aria-label="Filter by project">
                    <button
                      type="button"
                      class={['flow-project-chip', { 'is-active': activeProject() === null }]}
                      aria-pressed={activeProject() === null ? 'true' : 'false'}
                      onClick={() => setFlowProjectFilter(null)}
                    >
                      All
                    </button>
                    <For each={distinctProjects()}>
                      {(project) => (
                        <button
                          type="button"
                          class={['flow-project-chip', { 'is-active': activeProject() === project }]}
                          aria-pressed={activeProject() === project ? 'true' : 'false'}
                          onClick={() => setFlowProjectFilter(project)}
                        >
                          {project}
                        </button>
                      )}
                    </For>
                  </div>
                </Show>

                <Show when={overviewGroups().needsYou.length > 0}>
                  <div class="flow-lane">
                    <div class="flow-lane-head">
                      <span class="flow-runtime-dot" aria-hidden="true" />
                      <h2 class="flow-lane-title">Needs you</h2>
                      <span class="flow-lane-count">{overviewGroups().needsYou.length}</span>
                    </div>
                    <div class="flow-lane-list">
                      <For each={overviewGroups().needsYou}>{(s) => renderStreamRow(s)}</For>
                    </div>
                  </div>
                </Show>

                <Show when={overviewGroups().working.length > 0}>
                  <div class="flow-lane">
                    <div class="flow-lane-head">
                      <span class="flow-working-dot" aria-hidden="true" />
                      <h2 class="flow-lane-title">Working</h2>
                      <span class="flow-lane-count">{overviewGroups().working.length}</span>
                    </div>
                    <div class="flow-lane-list">
                      <For each={overviewGroups().working}>{(s) => renderStreamRow(s)}</For>
                    </div>
                  </div>
                </Show>

                <Show when={overviewGroups().ready.length > 0}>
                  <div class="flow-lane">
                    <div class="flow-lane-head">
                      <span class="flow-monochrome-dot" aria-hidden="true" />
                      <h2 class="flow-lane-title">Ready to review</h2>
                      <span class="flow-lane-count">{overviewGroups().ready.length}</span>
                    </div>
                    <div class="flow-lane-list">
                      <For each={overviewGroups().ready}>{(s) => renderStreamRow(s)}</For>
                    </div>
                  </div>
                </Show>

                <Show when={filteredOutcomes().length > 0}>
                  <div class="flow-lane">
                    <div class="flow-lane-head">
                      <span class="flow-monochrome-dot" aria-hidden="true" />
                      <h2 class="flow-lane-title">Recent outcomes</h2>
                      <span class="flow-lane-count">{filteredOutcomes().length}</span>
                    </div>
                    <div class="flow-lane-list">
                      <For each={filteredOutcomes()}>{(o) => renderOutcomeRow(o)}</For>
                    </div>
                  </div>
                </Show>

                <Show
                  when={
                    overviewGroups().needsYou.length === 0 &&
                    overviewGroups().working.length === 0 &&
                    overviewGroups().ready.length === 0 &&
                    filteredOutcomes().length === 0
                  }
                >
                  <div class="flow-zero">
                    <h2 class="flow-zero-title">All clear</h2>
                    <p class="flow-zero-sub">No active workstreams right now.</p>
                  </div>
                  <Show when={overviewGroups().idle.length > 0}>
                    <div class="flow-lane">
                      <div class="flow-lane-head">
                        <h2 class="flow-lane-title">Recent</h2>
                        <span class="flow-lane-count">{overviewGroups().idle.length}</span>
                      </div>
                      <div class="flow-lane-list">
                        <For each={overviewGroups().idle}>{(s) => renderStreamRow(s)}</For>
                      </div>
                    </div>
                  </Show>
                </Show>

                <Show when={snoozed().length > 0}>
                  <div class="flow-lane">
                    <div class="flow-lane-head">
                      <button type="button" class="flow-quiet-btn" onClick={() => toggleShowSnoozed()}>
                        {ui().showSnoozed
                          ? 'Hide snoozed'
                          : `Show ${snoozed().length} snoozed`}
                      </button>
                    </div>
                    <Show when={ui().showSnoozed}>{renderSnoozedList()}</Show>
                  </div>
                </Show>
              </div>
            }
          >
            {/* ---- Focus Mode (Thumb-Zone Single-Focus) ---- */}
            <div role="tabpanel" aria-label="Focused item">
              <Show
                when={anchoredOutcome()}
                fallback={
                  <Show
                    when={selectedItem()}
                    fallback={
                      <Show
                        when={!ui().loading}
                        fallback={
                          <div class="flow-zero" role="status">
                            <p class="flow-zero-sub">Loading flow…</p>
                          </div>
                        }
                      >
                        <div class="flow-zero">
                          <h2 class="flow-zero-title">
                            {workingCount() > 0
                              ? `All clear — ${workingCount()} ${workingCount() === 1 ? 'agent' : 'agents'} working quietly`
                              : 'All clear'}
                          </h2>
                          <p class="flow-zero-sub">
                            {workingCount() > 0
                              ? 'Nothing needs your input right now.'
                              : 'Nothing waiting for your review right now.'}
                          </p>
                          <div class="flow-zero-actions">
                            <Show when={snoozed().length > 0}>
                              <button
                                type="button"
                                class="flow-quiet-btn"
                                onClick={() => toggleShowSnoozed()}
                              >
                                {ui().showSnoozed
                                  ? 'Hide snoozed'
                                  : `Show ${snoozed().length} snoozed`}
                              </button>
                            </Show>
                            <button
                              type="button"
                              class="flow-quiet-btn"
                              onClick={() => setFlowDisplayMode('overview')}
                            >
                              View streams
                            </button>
                          </div>
                          <Show when={ui().showSnoozed && snoozed().length > 0}>
                            {renderSnoozedList()}
                          </Show>
                        </div>
                      </Show>
                    }
                  >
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
                                  onClick={() => prevFlowItem()}
                                >
                                  <ChevronLeftIcon size={16} />
                                </button>
                                <button
                                  type="button"
                                  class="flow-pager-btn"
                                  aria-label="Next item"
                                  disabled={!nextId()}
                                  onClick={() => nextFlowItem()}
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
                                      /* Host-owned runtime approval / plan / question / hold */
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
                                    {/* Agent-authored structured Decision (strictly monochrome, revision-keyed) */}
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
                                {/* Host-owned Goal Verdict Card (strictly separated from runtime approval buttons) */}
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

                                  <Show
                                    when={
                                      goalError() && goalError()!.goalId === item().goalId
                                        ? goalError()!.message
                                        : undefined
                                    }
                                  >
                                    {(msg) => (
                                      <div class="flow-banner is-error" role="alert">
                                        <span>{msg()}</span>
                                      </div>
                                    )}
                                  </Show>
                                </div>
                              </Show>
                            </article>
                          </div>
                        </>
                      );
                    }}
                  </Show>
                }
              >
                {(done) => (
                  <div class="flow-card" role="status">
                    <h2 class="flow-card-title">
                      {done().outcome === 'checking'
                        ? 'Checking outcome…'
                        : done().outcome === 'resolved-elsewhere'
                          ? 'Resolved elsewhere'
                          : done().label}
                    </h2>
                    <p class="flow-card-summary">
                      {done().outcome === 'checking'
                        ? `Response sent to ${done().sessionTitle} — waiting for confirmation.`
                        : done().outcome === 'resolved-elsewhere'
                          ? `${done().sessionTitle} was already answered or closed.`
                          : `${done().sessionTitle} can continue now.`}
                    </p>
                    <div class="flow-dec-actions">
                      <button
                        type="button"
                        class="flow-primary-btn"
                        onClick={() => {
                          setAnchoredOutcome(undefined);
                          void refreshFlow(props.artifacts);
                        }}
                      >
                        {decisions().length > 0 ? 'Continue' : 'Done'}
                      </button>
                      <button
                        type="button"
                        class="flow-quiet-btn"
                        onClick={() => props.onOpenThread(done().sessionId)}
                      >
                        Open thread
                      </button>
                    </div>
                  </div>
                )}
              </Show>
            </div>
          </Show>
        </div>
      </div>

      {/* Calm Thumb-Zone Footer in Focus Mode */}
      <Show when={displayMode() === 'focus' && !anchoredOutcome() ? selectedItem() : undefined}>
        {(item) => {
          const cardHasExplicitDiff = createMemo(
            () => item().kind === 'goal' && classifyGoalFlowItem(item()).actions.includes('open_diff'),
          );
          return (
            <footer class="flow-footer">
              <div class="flow-footer-inner">
                <Show
                  when={
                    item().proof && !(cardHasExplicitDiff() && item().proof?.kind === 'diffs')
                      ? item().proof
                      : undefined
                  }
                >
                  {(proof) => (
                    <button
                      type="button"
                      class="flow-footer-btn"
                      onClick={() => props.onPeekProof(proof())}
                    >
                      Peek proof
                    </button>
                  )}
                </Show>
                <button
                  type="button"
                  class="flow-footer-btn"
                  onClick={() => void snoozeFlow(item(), DEFAULT_FLOW_SNOOZE_MS, props.artifacts)}
                >
                  Snooze 15m
                </button>
                <Show when={item().sessionId && item().kind !== 'goal'}>
                  <button
                    type="button"
                    class="flow-footer-btn"
                    onClick={() => props.onOpenThread(item().sessionId)}
                  >
                    Open thread
                  </button>
                </Show>
              </div>
            </footer>
          );
        }}
      </Show>
    </section>
  );
}
