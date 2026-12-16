// Proof-First Work Detail surface inside Flow › Work.
// Solid 2 component backed by plain-TS `workStore` + `flowStore`.
//
// Invariants:
// - Never destructures props; never writes reactive state in memos, effect compute fns, or body.
// - Never renders `revision` visibly — always enforces `expectedRevision` + stable `operationId` silently.
// - All mutating actions (`Land to Branch`, `Run as Goal in Worktree` / `Start Goal`, `Mark Done`/`Reopen`,
//   `Snooze`, `Archive`) live strictly here, never on Work list rows.
// - Every async completion guards against active `props.item.id` changes so item A never affects item B.
// - Goal launches forward configured `permissionMode` and omit truncated display description so the host
//   uses the full persisted work item description.
// - `Continue +5` enforces synchronous in-flight guard + 650ms post-settle double-click latch.
// - Landing targets actual unlanded builder worktree session(s), clears stale previews on HTTP 409,
//   and auto-refetches a fresh preview before allowing confirmation.

import { createEffect, createMemo, createSignal, For, onSettled, Show } from 'solid-js';
import type {
  FinishPreview,
  FinishResult,
  FlowProofRef,
  FlowWorkItem,
  FlowWorkProof,
  SessionSummary,
} from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { ApiError, post, sessionPath } from '../api.ts';
import { ago, backendLabel, plainTitle } from '../format.ts';
import { DEFAULT_FLOW_SNOOZE_MS, refreshFlow } from '../state/flow.ts';
import { resumeGoalById, updateGoal } from '../state/goals.ts';
import { resolveConfiguredPermissionMode } from '../state/permissionPrefs.ts';
import {
  archiveWorkItem,
  dismissWorkNotice,
  formatWorkLivePresence,
  getWorkDetailActions,
  isNeedsYouWorkItem,
  isStuckWorkItem,
  launchGoalOnWorkItem,
  makeWorkOperationId,
  resolveUnlandedWorktreeTargets,
  trailingWorkSignal,
  updateWorkItem,
  workErrorFor,
  workProofToFlowProofRef,
  workStaleNoticeFor,
  workStore,
} from '../state/work.ts';
import { ChevronLeftIcon, FileTextIcon, GitDiffIcon, GlobeIcon, LayersIcon } from './icons.tsx';

export interface WorkDetailProps {
  item: FlowWorkItem;
  allWorkItems?: readonly FlowWorkItem[];
  sessions: Map<string, SessionSummary>;
  now: number;
  connected: boolean;
  onBack: () => void;
  onSelectWork: (workId: string) => void;
  onOpenThread: (sessionId: string) => void;
  onPeekProof: (proof: FlowProofRef) => void;
  onOpenArtifact: (artifactId: string) => void;
}

interface BoundLandPreview {
  workId: string;
  targetSessionId: string;
  preview: FinishPreview;
}

function statusPillLabel(item: FlowWorkItem, now: number): string {
  if (isNeedsYouWorkItem(item)) return 'Needs you';
  if (item.snoozedUntil !== undefined && item.snoozedUntil > now) return 'Snoozed';
  if (isStuckWorkItem(item, now)) return 'Stuck';
  switch (item.derivedState) {
    case 'needs_you':
      return 'Needs you';
    case 'working':
      return 'Running';
    case 'review':
      return 'Ready to review';
    case 'blocked':
      return 'Stuck';
    case 'active':
      return 'In progress';
    case 'pending':
      return 'Up next';
    case 'done':
      return 'Done';
    case 'canceled':
      return 'Canceled';
  }
}

function proofKindLabel(kind: FlowWorkProof['kind']): string {
  switch (kind) {
    case 'uncommittedChanges':
      return 'Uncommitted changes';
    case 'commits':
      return 'Commits';
    case 'pullRequest':
      return 'Pull request';
    case 'preview':
      return 'Live preview';
    case 'artifact':
      return 'Artifact';
  }
}

function isSafeHttpUrl(raw?: string): boolean {
  if (!raw) return false;
  try {
    const u = new URL(raw);
    return u.protocol === 'https:' || u.protocol === 'http:';
  } catch {
    return false;
  }
}

function formatSnoozeHint(until: number | undefined, now: number): string {
  if (!until) return 'Snoozed';
  const remMin = Math.max(1, Math.ceil((until - now) / 60_000));
  if (remMin < 60) return `Snoozed · ${remMin}m left`;
  const hrs = Math.round(remMin / 60);
  return `Snoozed · ${hrs}h left`;
}

export function WorkDetail(props: WorkDetailProps) {
  const ui = fromStore(workStore);

  const [landPanelOpen, setLandPanelOpen] = createSignal(false);
  const [landTargetSessionId, setLandTargetSessionId] = createSignal<string>('');
  const [landLoading, setLandLoading] = createSignal(false);
  const [landBusy, setLandBusy] = createSignal(false);
  const [landPreview, setLandPreview] = createSignal<BoundLandPreview | undefined>(undefined);
  const [landError, setLandError] = createSignal<string | undefined>(undefined);
  const [landSuccess, setLandSuccess] = createSignal<string | undefined>(undefined);

  const [goalActionBusy, setGoalActionBusy] = createSignal(false);
  const [goalLaunchPending, setGoalLaunchPending] = createSignal(false);
  const [goalExtendCooldown, setGoalExtendCooldown] = createSignal(false);
  const [goalActionError, setGoalActionError] = createSignal<string | undefined>(undefined);

  let goalActionInFlight = false;
  let goalLaunchInFlight = false;
  let goalExtendLatchTimer: ReturnType<typeof setTimeout> | undefined;
  let landFetchSeq = 0;
  let landAc: AbortController | undefined;
  let disposed = false;

  onSettled(() => () => {
    disposed = true;
    landAc?.abort();
    if (goalExtendLatchTimer !== undefined) {
      clearTimeout(goalExtendLatchTimer);
      goalExtendLatchTimer = undefined;
    }
  });

  // Reset transient landing/action state when switching work items.
  createEffect(
    () => props.item.id,
    () => {
      landFetchSeq += 1;
      landAc?.abort();
      goalActionInFlight = false;
      goalLaunchInFlight = false;
      if (goalExtendLatchTimer !== undefined) {
        clearTimeout(goalExtendLatchTimer);
        goalExtendLatchTimer = undefined;
      }
      setLandPanelOpen(false);
      setLandTargetSessionId('');
      setLandLoading(false);
      setLandBusy(false);
      setLandPreview(undefined);
      setLandError(undefined);
      setLandSuccess(undefined);
      setGoalActionBusy(false);
      setGoalLaunchPending(false);
      setGoalExtendCooldown(false);
      setGoalActionError(undefined);
    },
  );

  const unlandedTargets = createMemo(() =>
    resolveUnlandedWorktreeTargets(props.item, props.sessions, props.allWorkItems),
  );
  const readyLandTargets = createMemo(() => unlandedTargets().filter((t) => !t.working));
  const effectiveLandSessionId = createMemo<string | undefined>(() => {
    const ready = readyLandTargets();
    if (ready.length === 0) return undefined;
    const picked = landTargetSessionId();
    if (picked && ready.some((t) => t.sessionId === picked)) return picked;
    return ready[0]?.sessionId;
  });

  // Invalidate any bound landing preview immediately if its target session disappears or becomes busy,
  // preventing a live session-status transition from silently retargeting Confirm onto another worker!
  const landPreviewValidityKey = createMemo(() => {
    const bound = landPreview();
    if (!bound) return '';
    const stillValid =
      bound.workId === props.item.id &&
      readyLandTargets().some((t) => t.sessionId === bound.targetSessionId);
    return stillValid
      ? `ok:${bound.workId}:${bound.targetSessionId}`
      : `invalid:${bound.workId}:${bound.targetSessionId}`;
  });
  createEffect(
    () => landPreviewValidityKey(),
    (key) => {
      if (!key.startsWith('invalid:')) return;
      landFetchSeq += 1;
      landAc?.abort();
      setLandPreview(undefined);
      setLandError('Worktree session status changed — select a ready worktree to refresh before landing.');
    },
  );

  const actions = createMemo(() =>
    getWorkDetailActions(props.item, props.now, props.sessions, props.allWorkItems),
  );
  const isBusy = createMemo(
    () => Boolean(ui().busyByWorkId[props.item.id]) || landBusy() || goalActionBusy() || goalLaunchPending(),
  );
  const isSnoozed = createMemo(() => props.item.snoozedUntil !== undefined && props.item.snoozedUntil > props.now);
  const itemIsNeedsYou = createMemo(() => isNeedsYouWorkItem(props.item));
  const itemIsStuck = createMemo(() => isStuckWorkItem(props.item, props.now));
  const livePresence = createMemo(() => formatWorkLivePresence(props.item));
  const blockingDeps = createMemo(() => props.item.blockingDependencies ?? []);

  // Strictly scoped error & stale notice for THIS work item only (never bleeds from item A to item B).
  const scopedError = createMemo(() => workErrorFor(ui(), props.item.id));
  const scopedStaleNotice = createMemo(() => workStaleNoticeFor(ui(), props.item.id));

  const hasGoalEvidence = createMemo(() => {
    const it = props.item;
    return Boolean(
      it.goalCheckCommand ||
        it.goalCheckPassed !== undefined ||
        it.goalCheckOutput ||
        it.goalAuditVerdict,
    );
  });

  const linkedThreads = createMemo<Array<{ sessionId: string; title: string; role?: string }>>(() => {
    const it = props.item;
    const seen = new Set<string>();
    const list: Array<{ sessionId: string; title: string; role?: string }> = [];
    const push = (sid: string | undefined, role?: string) => {
      if (!sid || seen.has(sid)) return;
      seen.add(sid);
      const sess = props.sessions.get(sid);
      list.push({
        sessionId: sid,
        title: sess ? plainTitle(sess.title) : sid,
        ...(role ? { role } : {}),
      });
    };
    push(it.sessionId, 'primary');
    push(it.delegateThread, 'delegate');
    for (const link of it.links) {
      if (link.kind === 'thread') push(link.target, link.role);
    }
    return list;
  });

  const fetchLandPreviewForSession = async (targetWorkId: string, sid: string, keepError?: string) => {
    if (!sid || !props.connected) return;
    const seq = ++landFetchSeq;
    landAc?.abort();
    const ac = new AbortController();
    landAc = ac;
    setLandLoading(true);
    setLandPreview(undefined);
    if (keepError === undefined) setLandError(undefined);
    try {
      const res = await fetch(`/api/sessions/${encodeURIComponent(sid)}/finish/preview`, {
        cache: 'no-store',
        signal: ac.signal,
      });
      if (disposed || seq !== landFetchSeq || props.item.id !== targetWorkId) return;
      if (!res.ok) {
        const body = await res.json().catch(() => ({}));
        setLandError(body?.error ?? `Could not check branch status (${res.status})`);
        return;
      }
      const preview = (await res.json()) as FinishPreview;
      if (disposed || seq !== landFetchSeq || props.item.id !== targetWorkId) return;
      setLandPreview({ workId: targetWorkId, targetSessionId: sid, preview });
    } catch (err) {
      if (disposed || seq !== landFetchSeq || props.item.id !== targetWorkId || (err as Error)?.name === 'AbortError') {
        return;
      }
      setLandError(err instanceof Error ? err.message : 'Could not inspect worktree branch.');
    } finally {
      if (!disposed && seq === landFetchSeq && props.item.id === targetWorkId) {
        setLandLoading(false);
      }
    }
  };

  const openLandConfirmation = async () => {
    const targetWorkId = props.item.id;
    const sid = effectiveLandSessionId();
    if (!sid || !props.connected) return;
    if (landPanelOpen()) {
      setLandPanelOpen(false);
      setLandError(undefined);
      return;
    }
    setLandTargetSessionId(sid);
    setLandPanelOpen(true);
    setLandSuccess(undefined);
    await fetchLandPreviewForSession(targetWorkId, sid);
  };

  const handleSelectLandTarget = (nextSid: string) => {
    const targetWorkId = props.item.id;
    setLandTargetSessionId(nextSid);
    setLandPreview(undefined);
    setLandError(undefined);
    void fetchLandPreviewForSession(targetWorkId, nextSid);
  };

  const confirmLandBranch = async () => {
    const targetWorkId = props.item.id;
    const bound = landPreview();
    if (!bound || bound.workId !== targetWorkId) return;
    // ALWAYS post to the exact `targetSessionId` that produced this preview — never a reactive fallback!
    const sid = bound.targetSessionId;
    if (!readyLandTargets().some((t) => t.sessionId === sid)) {
      setLandPreview(undefined);
      setLandError('Worktree session is no longer ready — refresh before landing.');
      return;
    }
    const pv = bound.preview;
    if (
      !sid ||
      !pv ||
      !pv.canFastForward ||
      !pv.baseBranch ||
      !pv.baseOid ||
      !pv.sourceOid ||
      !pv.mainRoot ||
      landBusy() ||
      !props.connected
    ) {
      return;
    }
    setLandBusy(true);
    setLandError(undefined);
    try {
      const result = await post<FinishResult>(sessionPath(sid, 'finish'), {
        expectedBaseBranch: pv.baseBranch,
        expectedBaseOid: pv.baseOid,
        expectedSourceOid: pv.sourceOid,
        confirmTarget: pv.mainRoot,
      });
      if (disposed || props.item.id !== targetWorkId) return;
      const countLabel = `${result.commitsLanded} ${result.commitsLanded === 1 ? 'commit' : 'commits'}`;
      setLandSuccess(`Landed ${countLabel} onto ${result.baseBranch} (${result.landedOid.slice(0, 7)}).`);
      setLandPanelOpen(false);
      setLandPreview(undefined);
      await refreshFlow();
    } catch (err) {
      if (disposed || props.item.id !== targetWorkId) return;
      const errMsg = err instanceof Error ? err.message : 'Could not land branch.';
      const isConflict = err instanceof ApiError && err.status === 409;
      if (isConflict) {
        // Clear stale OID preview immediately and auto-refetch fresh branch state before allowing confirm again.
        setLandPreview(undefined);
        setLandError(`${errMsg} — refreshed branch state below.`);
        void fetchLandPreviewForSession(targetWorkId, sid, `${errMsg} — refreshed branch state below.`);
      } else {
        setLandError(errMsg);
      }
    } finally {
      if (!disposed && props.item.id === targetWorkId) setLandBusy(false);
    }
  };

  const handleLaunchGoal = async () => {
    if (isBusy() || goalLaunchInFlight || !props.connected) return;
    const targetWorkId = props.item.id;
    const it = props.item;
    const mode = actions().goalLaunchMode;
    if (!mode) return;
    goalLaunchInFlight = true;
    setGoalLaunchPending(true);
    try {
      const permissionMode = await resolveConfiguredPermissionMode();
      if (disposed || props.item.id !== targetWorkId) return;
      // Omit `objective` and `verification` so the host uses the full persisted `work_items.title`
      // and `work_items.description` (never overwriting them with truncated 400-char display copies!).
      if (mode === 'existing_thread') {
        // Omit `sessionId` when `delegateThread` is set so the host resolves the live active
        // backend segment (`threadSwitch.getState(existing.delegateThread)?.activeSessionId`).
        await launchGoalOnWorkItem(it.id, {
          createWorktree: false,
          ...(!it.delegateThread && it.sessionId ? { sessionId: it.sessionId } : {}),
          ...(permissionMode !== undefined ? { permissionMode } : {}),
          clientId: makeWorkOperationId('work-goal'),
        });
      } else {
        await launchGoalOnWorkItem(it.id, {
          createWorktree: true,
          ...(it.projectKey ? { cwd: it.projectKey } : {}),
          ...(permissionMode !== undefined ? { permissionMode } : {}),
          clientId: makeWorkOperationId('work-goal'),
        });
      }
    } catch {
      // Handled via scoped workStore error / staleNotice.
    } finally {
      goalLaunchInFlight = false;
      if (!disposed && props.item.id === targetWorkId) setGoalLaunchPending(false);
    }
  };

  const handleToggleDone = async () => {
    if (isBusy() || !props.connected) return;
    const it = props.item;
    const nextStatus = actions().canMarkDone ? 'done' : 'active';
    try {
      await updateWorkItem(
        it.id,
        {
          status: nextStatus,
          expectedRevision: it.revision,
          operationId: makeWorkOperationId('work-status'),
        },
        { item: it },
      );
    } catch {
      // Handled via scoped workStore error / staleNotice.
    }
  };

  const handleToggleSnooze = async () => {
    if (isBusy() || !props.connected) return;
    const it = props.item;
    try {
      await updateWorkItem(
        it.id,
        {
          snooze: actions().canUnsnooze ? false : { durationMs: DEFAULT_FLOW_SNOOZE_MS },
          expectedRevision: it.revision,
          operationId: makeWorkOperationId('work-snooze'),
        },
        { item: it },
      );
    } catch {
      // Handled via scoped workStore error / staleNotice.
    }
  };

  const handleArchive = async () => {
    if (isBusy() || !props.connected) return;
    const it = props.item;
    const targetWorkId = it.id;
    try {
      await archiveWorkItem(targetWorkId, it.revision, makeWorkOperationId('work-archive'), { item: it });
      if (!disposed && props.item.id === targetWorkId) {
        props.onBack();
      }
    } catch {
      // Handled via scoped workStore error / staleNotice.
    }
  };

  const runGoalDetailAction = async (
    fn: () => Promise<unknown>,
    fallbackErr: string,
    opts?: { extendLatch?: boolean },
  ) => {
    const targetWorkId = props.item.id;
    if (!props.connected || goalActionInFlight || goalActionBusy()) return;
    if (opts?.extendLatch && goalExtendCooldown()) return;
    goalActionInFlight = true;
    setGoalActionBusy(true);
    setGoalActionError(undefined);
    let succeeded = false;
    try {
      await fn();
      succeeded = true;
      await refreshFlow();
    } catch (err) {
      if (!disposed && props.item.id === targetWorkId) {
        setGoalActionError(err instanceof Error ? err.message : fallbackErr);
      }
    } finally {
      goalActionInFlight = false;
      if (!disposed && props.item.id === targetWorkId) {
        setGoalActionBusy(false);
        if (opts?.extendLatch && succeeded) {
          setGoalExtendCooldown(true);
          if (goalExtendLatchTimer !== undefined) clearTimeout(goalExtendLatchTimer);
          goalExtendLatchTimer = setTimeout(() => {
            goalExtendLatchTimer = undefined;
            if (!disposed && props.item.id === targetWorkId) {
              setGoalExtendCooldown(false);
            }
          }, 650);
        }
      }
    }
  };

  const handleResumeGoal = async () => {
    const gid = props.item.goalId;
    if (!gid) return;
    const rev = props.item.goalRevision;
    await runGoalDetailAction(() => resumeGoalById(gid, rev), 'Could not resume Goal');
  };

  const handleContinueGoal5 = async () => {
    const gid = props.item.goalId;
    if (!gid) return;
    const rev = props.item.goalRevision;
    await runGoalDetailAction(
      () =>
        updateGoal(gid, {
          addTurns: 5,
          ...(rev !== undefined ? { expectedRevision: rev } : {}),
        }),
      'Could not extend Goal turns',
      { extendLatch: true },
    );
  };

  const handleInspectProof = (proof: FlowWorkProof) => {
    if (proof.kind === 'artifact' && proof.artifactId) {
      props.onOpenArtifact(proof.artifactId);
      return;
    }
    const ref = workProofToFlowProofRef(proof, props.item.sessionId);
    if (ref) props.onPeekProof(ref);
  };

  return (
    <div class="work-detail" aria-label={`Work item: ${props.item.title}`}>
      {/* Header: <- Tasks back link, title, status badge, project/milestone context */}
      <div class="work-detail-nav">
        <button
          type="button"
          class="work-back-btn"
          onClick={() => props.onBack()}
        >
          <ChevronLeftIcon size={15} />
          <span>Tasks</span>
        </button>
      </div>

      <Show when={scopedStaleNotice()}>
        {(notice) => (
          <div class="flow-banner" role="status">
            <span>{notice()}</span>
            <button
              type="button"
              class="flow-quiet-btn"
              onClick={() => dismissWorkNotice(props.item.id)}
            >
              Dismiss
            </button>
          </div>
        )}
      </Show>

      <Show when={scopedError()}>
        {(errMsg) => (
          <div class="flow-banner is-error" role="alert">
            <span>{errMsg()}</span>
            <button
              type="button"
              class="flow-quiet-btn"
              onClick={() => dismissWorkNotice(props.item.id)}
            >
              Dismiss
            </button>
          </div>
        )}
      </Show>

      <Show when={landSuccess()}>
        {(msg) => (
          <div class="flow-banner" role="status">
            <span>{msg()}</span>
            <button type="button" class="flow-quiet-btn" onClick={() => setLandSuccess(undefined)}>
              Dismiss
            </button>
          </div>
        )}
      </Show>

      <header class="work-detail-header">
        <div class="work-detail-meta">
          <span
            class={[
              itemIsNeedsYou()
                ? 'flow-runtime-dot'
                : isSnoozed()
                  ? 'flow-monochrome-dot'
                  : itemIsStuck()
                    ? 'flow-stuck-dot'
                    : props.item.verified
                      ? 'flow-emerald-dot'
                      : props.item.derivedState === 'working'
                        ? 'flow-working-dot'
                        : 'flow-monochrome-dot',
            ]}
            aria-hidden="true"
          />
          <span
            class={[
              'flow-pill',
              {
                'is-verified':
                  props.item.verified === true && !itemIsNeedsYou() && !itemIsStuck() && !isSnoozed(),
                'is-warn': itemIsNeedsYou(),
                'is-stuck': itemIsStuck(),
              },
            ]}
          >
            {statusPillLabel(props.item, props.now)}
          </span>
          <Show when={props.item.verified}>
            <span class="flow-pill is-verified">Verified</span>
          </Show>
          <span class="work-detail-project">{props.item.projectName}</span>
          <Show when={props.item.milestoneTitle}>
            {(mTitle) => (
              <>
                <span class="flow-meta-sep" aria-hidden="true">·</span>
                <span class="work-detail-project">{mTitle()}</span>
              </>
            )}
          </Show>
          <Show when={isSnoozed()}>
            <span class="flow-meta-sep" aria-hidden="true">·</span>
            <span class="work-detail-project">{formatSnoozeHint(props.item.snoozedUntil, props.now)}</span>
          </Show>
        </div>

        <h2 class="work-detail-title">{props.item.title}</h2>

        <Show when={livePresence()}>
          {(p) => <p class="work-detail-presence">{p()}</p>}
        </Show>

        <Show when={props.item.description}>
          {(desc) => <p class="work-detail-desc">{desc()}</p>}
        </Show>

        <Show when={props.item.outcomeNote}>
          {(note) => <p class="work-detail-outcome">{note()}</p>}
        </Show>
      </header>

      {/* Section 1: Proof (Proof-First) + Explicit Mutating Actions */}
      <section class="work-detail-section" aria-label="Proof">
        <div class="work-section-head">
          <h3 class="work-section-title">Proof</h3>
          <Show when={props.item.proofs.length > 0}>
            <span class="work-section-count">{props.item.proofs.length}</span>
          </Show>
        </div>

        <Show when={hasGoalEvidence()}>
          <div class="flow-goal-evidence">
            <Show
              when={
                props.item.goalCheckCommand ||
                props.item.goalCheckPassed !== undefined ||
                props.item.goalCheckOutput
              }
            >
              <div class="flow-goal-evidence-row">
                <span
                  class={[
                    'flow-goal-badge',
                    {
                      'is-passed': props.item.goalCheckPassed === true,
                      'is-failed': props.item.goalCheckPassed === false,
                    },
                  ]}
                >
                  {props.item.goalCheckPassed === true
                    ? 'Check passed'
                    : props.item.goalCheckPassed === false
                      ? 'Check failed'
                      : 'Check'}
                </span>
                <Show when={props.item.goalCheckCommand}>
                  {(cmd) => <code class="flow-goal-cmd">{cmd()}</code>}
                </Show>
              </div>
              <Show when={props.item.goalCheckOutput}>
                {(out) => <pre class="flow-goal-output">{out()}</pre>}
              </Show>
            </Show>

            <Show when={props.item.goalAuditVerdict}>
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
                  <Show when={props.item.goalAuditBackend}>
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

        <Show
          when={props.item.proofs.length > 0}
          fallback={
            <Show when={!hasGoalEvidence()}>
              <p class="work-empty-hint">No proofs captured yet.</p>
            </Show>
          }
        >
          <div class="work-proof-list">
            <For each={props.item.proofs}>
              {(proof) => {
                const ref = createMemo(() => workProofToFlowProofRef(proof, props.item.sessionId));
                const isExternalUrl = createMemo(() => proof.kind === 'pullRequest' && isSafeHttpUrl(proof.target));
                return (
                  <div class="work-proof-row">
                    <div class="work-proof-main">
                      <span class="work-proof-glyph" aria-hidden="true">
                        <Show
                          when={proof.kind === 'uncommittedChanges' || proof.kind === 'commits'}
                          fallback={
                            <Show
                              when={proof.kind === 'preview' || proof.kind === 'pullRequest'}
                              fallback={<FileTextIcon size={14} />}
                            >
                              <GlobeIcon size={14} />
                            </Show>
                          }
                        >
                          <GitDiffIcon size={14} />
                        </Show>
                      </span>
                      <div class="work-proof-copy">
                        <span class="work-proof-label">{proof.label}</span>
                        <span class="work-proof-sub">
                          {proofKindLabel(proof.kind)}
                          <Show when={proof.version}>
                            {(ver) => ` · ${ver().slice(0, 10)}`}
                          </Show>
                        </span>
                      </div>
                    </div>

                    <div class="work-proof-action">
                      <Show when={isExternalUrl()}>
                        <a
                          href={proof.target}
                          target="_blank"
                          rel="noopener noreferrer"
                          class="flow-quiet-btn"
                        >
                          Open PR
                        </a>
                      </Show>
                      <Show when={!isExternalUrl() && ref()}>
                        <button
                          type="button"
                          class="flow-quiet-btn"
                          onClick={() => handleInspectProof(proof)}
                        >
                          {proof.kind === 'uncommittedChanges' || proof.kind === 'commits'
                            ? 'Inspect diff'
                            : proof.kind === 'preview'
                              ? 'Open preview'
                              : 'Inspect'}
                        </button>
                      </Show>
                    </div>
                  </div>
                );
              }}
            </For>
          </div>
        </Show>

        {/* Explicit Mutating Actions (strictly inside WorkDetail) */}
        <div class="work-detail-actions">
          <Show when={actions().canLandToBranch}>
            <button
              type="button"
              class="flow-primary-btn"
              disabled={isBusy() || !props.connected}
              onClick={() => void openLandConfirmation()}
            >
              {landLoading() ? 'Checking branch…' : 'Land to Branch'}
            </button>
          </Show>

          <Show when={actions().canRunAsGoal}>
            <button
              type="button"
              class={[actions().canLandToBranch ? 'flow-quiet-btn' : 'flow-primary-btn']}
              disabled={isBusy() || !props.connected}
              onClick={() => void handleLaunchGoal()}
            >
              {ui().busyByWorkId[props.item.id]
                ? 'Working…'
                : actions().canRunAsGoalInWorktree
                  ? 'Run as Goal in Worktree'
                  : 'Start Goal'}
            </button>
          </Show>

          <Show when={actions().canMarkDone}>
            <button
              type="button"
              class="flow-quiet-btn"
              disabled={isBusy() || !props.connected}
              onClick={() => void handleToggleDone()}
            >
              Mark Done
            </button>
          </Show>

          <Show when={actions().canReopen}>
            <button
              type="button"
              class="flow-quiet-btn"
              disabled={isBusy() || !props.connected}
              onClick={() => void handleToggleDone()}
            >
              Reopen
            </button>
          </Show>

          <Show when={actions().canSnooze || actions().canUnsnooze}>
            <button
              type="button"
              class="flow-quiet-btn"
              disabled={isBusy() || !props.connected}
              onClick={() => void handleToggleSnooze()}
            >
              {actions().canUnsnooze ? 'Unsnooze' : 'Snooze'}
            </button>
          </Show>

          <Show when={actions().canArchive}>
            <button
              type="button"
              class="flow-quiet-btn is-muted"
              disabled={isBusy() || !props.connected}
              onClick={() => void handleArchive()}
            >
              Archive
            </button>
          </Show>
        </div>

        {/* Inline Explicit Landing Confirmation Bar (never auto-lands without confirmation) */}
        <Show when={landPanelOpen()}>
          <div class="work-land-panel" role="region" aria-label="Confirm landing worktree branch">
            <Show when={readyLandTargets().length > 1}>
              <label class="work-land-target">
                <span class="work-history-label">Worktree</span>
                <select
                  class="work-capture-folder"
                  aria-label="Worktree branch to land"
                  value={effectiveLandSessionId() ?? ''}
                  disabled={landBusy() || landLoading()}
                  onChange={(e) => handleSelectLandTarget(e.currentTarget.value)}
                >
                  <For each={readyLandTargets()}>
                    {(t) => <option value={t.sessionId}>{t.label}</option>}
                  </For>
                </select>
              </label>
            </Show>

            <Show when={landLoading()}>
              <p class="work-empty-hint">Checking fast-forward status…</p>
            </Show>

            <Show when={landError()}>
              {(msg) => <p class="flow-stream-whisper is-error">{msg()}</p>}
            </Show>

            <Show when={landPreview()}>
              {(bound) => (
                <Show
                  when={bound().preview.canFastForward}
                  fallback={
                    <div class="work-land-copy">
                      <p class="work-detail-desc">
                        {bound().preview.reason ||
                          bound().preview.busyCheckout ||
                          'This worktree cannot fast-forward cleanly right now.'}
                      </p>
                      <div class="work-detail-actions">
                        <button
                          type="button"
                          class="flow-quiet-btn"
                          onClick={() =>
                            props.onPeekProof({
                              kind: 'diffs',
                              label: 'Changes',
                              sessionId: bound().targetSessionId,
                            })
                          }
                        >
                          Open Changes
                        </button>
                        <button
                          type="button"
                          class="flow-quiet-btn is-muted"
                          onClick={() => setLandPanelOpen(false)}
                        >
                          Cancel
                        </button>
                      </div>
                    </div>
                  }
                >
                  <div class="work-land-copy">
                    <p class="work-detail-desc">
                      Fast-forward <strong>{bound().preview.ahead}</strong>{' '}
                      {bound().preview.ahead === 1 ? 'commit' : 'commits'} from{' '}
                      <code>{bound().preview.sourceBranch}</code> onto{' '}
                      <code>{bound().preview.baseBranch}</code> in{' '}
                      <code>{bound().preview.mainRoot}</code>. Local only (never pushes).
                    </p>
                    <div class="work-detail-actions">
                      <button
                        type="button"
                        class="flow-primary-btn"
                        disabled={landBusy() || landLoading() || !props.connected}
                        onClick={() => void confirmLandBranch()}
                      >
                        {landBusy() ? 'Landing…' : 'Confirm land'}
                      </button>
                      <button
                        type="button"
                        class="flow-quiet-btn is-muted"
                        disabled={landBusy()}
                        onClick={() => setLandPanelOpen(false)}
                      >
                        Cancel
                      </button>
                    </div>
                  </div>
                </Show>
              )}
            </Show>
          </div>
        </Show>
      </section>

      {/* Section 2: Blockers / Decisions / Stuck */}
      <Show when={actions().showBlockersSection}>
        <section
          class="work-detail-section"
          aria-label={
            itemIsNeedsYou()
              ? 'Blockers and decisions'
              : itemIsStuck()
                ? 'Stuck details'
                : isSnoozed()
                  ? 'Snoozed details'
                  : 'Blockers and decisions'
          }
        >
          <div class="work-section-head">
            <span
              class={[
                itemIsNeedsYou()
                  ? 'flow-runtime-dot'
                  : itemIsStuck()
                    ? 'flow-stuck-dot'
                    : 'flow-monochrome-dot',
              ]}
              aria-hidden="true"
            />
            <h3 class="work-section-title">
              {itemIsNeedsYou()
                ? 'Blockers & decisions'
                : itemIsStuck()
                  ? 'Stuck'
                  : isSnoozed()
                    ? 'Snoozed'
                    : 'Blockers & decisions'}
            </h3>
          </div>

          <div class="work-blocker-card">
            <Show when={props.item.needsYouCount > 0}>
              <p class="work-blocker-line">
                {props.item.needsYouCount === 1
                  ? '1 runtime request is waiting for your response.'
                  : `${props.item.needsYouCount} runtime requests are waiting for your response.`}
              </p>
            </Show>

            <Show when={itemIsStuck() && props.item.stuckReason && props.item.stuckReason !== props.item.blockedNote}>
              <p class="work-blocker-line is-stuck-reason">{props.item.stuckReason}</p>
            </Show>

            <Show when={props.item.blockedNote}>
              {(note) => <p class="work-blocker-line">{note()}</p>}
            </Show>

            <Show
              when={
                !props.item.blockedNote &&
                !props.item.stuckReason &&
                props.item.needsYouCount === 0 &&
                (props.item.goalStatus === 'exhausted' || props.item.goalStatus === 'paused')
              }
            >
              <p class="work-blocker-line">
                {props.item.goalStatus === 'exhausted'
                  ? 'Goal reached its turn budget. Grant 5 more turns or inspect the thread.'
                  : 'Goal is paused and waiting to resume.'}
              </p>
            </Show>

            <Show when={blockingDeps().length > 0}>
              <div class="work-waiting-on">
                <span class="work-waiting-on-label">Waiting on</span>
                <div class="work-waiting-on-links">
                  <For each={blockingDeps()} keyed={(dep) => dep.id}>
                    {(dep) => (
                      <Show
                        when={!dep().archived}
                        fallback={
                          <span class="work-waiting-on-link is-archived">
                            ↳ {dep().title} (archived)
                          </span>
                        }
                      >
                        <button
                          type="button"
                          class="work-waiting-on-link"
                          onClick={() => props.onSelectWork(dep().id)}
                        >
                          ↳ {dep().title}
                        </button>
                      </Show>
                    )}
                  </For>
                </div>
              </div>
            </Show>

            <Show when={goalActionError()}>
              {(msg) => <p class="flow-stream-whisper is-error">{msg()}</p>}
            </Show>

            <div class="work-detail-actions">
              <Show when={actions().canOpenThread}>
                <button
                  type="button"
                  class="flow-primary-btn"
                  onClick={() => {
                    if (props.item.sessionId) props.onOpenThread(props.item.sessionId);
                  }}
                >
                  Open Thread
                </button>
              </Show>

              <Show when={actions().canResumeGoal}>
                <button
                  type="button"
                  class="flow-quiet-btn"
                  disabled={goalActionBusy() || !props.connected}
                  onClick={() => void handleResumeGoal()}
                >
                  {goalActionBusy() ? 'Resuming…' : 'Resume'}
                </button>
              </Show>

              <Show when={actions().canContinueGoal5}>
                <button
                  type="button"
                  class="flow-quiet-btn"
                  disabled={goalActionBusy() || goalExtendCooldown() || !props.connected}
                  onClick={() => void handleContinueGoal5()}
                >
                  {goalActionBusy() ? 'Updating…' : 'Continue +5'}
                </button>
              </Show>
            </div>
          </div>
        </section>
      </Show>

      {/* Section 3: Sub-items */}
      <Show when={props.item.subItems.length > 0}>
        <section class="work-detail-section" aria-label="Sub-items">
          <div class="work-section-head">
            <h3 class="work-section-title">Sub-items</h3>
            <span class="work-section-count">{props.item.subItems.length}</span>
          </div>
          <div class="work-group-list">
            <For each={props.item.subItems} keyed={(sub) => sub.id}>
              {(sub) => {
                const signal = createMemo(() => trailingWorkSignal(sub(), props.now));
                const subGlyph = createMemo(() => {
                  if (isNeedsYouWorkItem(sub())) return 'needs_you';
                  if (isStuckWorkItem(sub(), props.now)) return 'stuck';
                  return sub().derivedState;
                });
                return (
                  <button
                    type="button"
                    class="work-row"
                    onClick={() => props.onSelectWork(sub().id)}
                  >
                    <span
                      class={['work-glyph', `is-${subGlyph()}`]}
                      aria-hidden="true"
                    />
                    <span class="work-row-title">{sub().title}</span>
                    <Show when={signal()}>
                      {(sig) => (
                        <span
                          class={[
                            'work-row-signal',
                            {
                              'is-amber': sig().tone === 'amber',
                              'is-coral': sig().tone === 'coral',
                              'is-verified': sig().tone === 'verified',
                            },
                          ]}
                        >
                          {sig().label}
                        </span>
                      )}
                    </Show>
                  </button>
                );
              }}
            </For>
          </div>
        </section>
      </Show>

      {/* Section 4: Execution History (collapsed by default) */}
      <section class="work-detail-section" aria-label="Execution history">
        <details class="work-history-details">
          <summary class="work-history-summary">
            <LayersIcon size={13} />
            <span>Execution history</span>
          </summary>

          <div class="work-history-body">
            <Show when={props.item.goalProgress || props.item.goalStatus}>
              <div class="work-history-row">
                <span class="work-history-label">Goal</span>
                <span class="work-history-value">
                  {props.item.goalProgress || props.item.goalStatus}
                  <Show when={props.item.backend}>
                    {(b) => ` · ${backendLabel(b())}`}
                  </Show>
                </span>
              </div>
            </Show>

            <Show when={props.item.worktreePath}>
              {(wt) => (
                <div class="work-history-row">
                  <span class="work-history-label">Worktree</span>
                  <code class="work-history-code">{wt()}</code>
                </div>
              )}
            </Show>

            <Show when={linkedThreads().length > 0}>
              <div class="work-history-row is-stack">
                <span class="work-history-label">Linked threads</span>
                <div class="work-history-threads">
                  <For each={linkedThreads()}>
                    {(t) => (
                      <button
                        type="button"
                        class="flow-quiet-btn"
                        onClick={() => props.onOpenThread(t.sessionId)}
                      >
                        {t.title}
                      </button>
                    )}
                  </For>
                </div>
              </div>
            </Show>

            <div class="work-history-row">
              <span class="work-history-label">Updated</span>
              <span class="work-history-value">{ago(props.item.updatedAt, props.now)}</span>
            </div>

            <Show when={props.item.shippedAt}>
              {(ts) => (
                <div class="work-history-row">
                  <span class="work-history-label">Completed</span>
                  <span class="work-history-value">
                    {ago(ts(), props.now)}
                    <Show when={props.item.shippedBy}>
                      {(who) => ` · ${who()}`}
                    </Show>
                  </span>
                </div>
              )}
            </Show>
          </div>
        </details>
      </section>
    </div>
  );
}
