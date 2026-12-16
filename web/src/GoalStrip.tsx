// Calm, open-canvas hairline strip pinned above the composer:
// 1. Active / verifying / paused / blocked / exhausted / met Goal Contract bar with live check receipt,
//    audit verdict summary, fluid blind reviewer switcher, Continue +5, Pause / Resume / Stop / Run Council.
// 2. Reusable Goal creation form (`GoalCreateForm`) with optional human-authored check command and fluid
//    blind reviewer selector (Off | Auto | Claude | Codex | Antigravity — zero hardcoded model roles).
// 3. Live cross-model Council summary row when blind auditors exist for this thread.
// 4. Unified Steps list (separate sources of truth: host mission_tasks if created for this thread,
//    otherwise the backend's unified `session.checklist` across Claude, Codex, and Antigravity).

import { createEffect, createMemo, createSignal, For, onSettled, Show } from 'solid-js';
import type {
  BackendId,
  BackendOption,
  GoalRecord,
  GoalVerifyChoice,
  LiveState,
  MissionTask,
  QuotaSnapshot,
  SessionSummary,
} from '../../shared/types.ts';
import { fromStore } from './adapter.ts';
import { Collapsible, TaskList, type Todo } from './Entries.tsx';
import { backendLabel } from './format.ts';
import {
  BLIND_REVIEWER_OPTIONS,
  canEditGoalContract,
  canExtendGoalTurns,
  fetchSessionGoal,
  formatGoalAuditSummary,
  formatGoalCheckReceipt,
  goalsStore,
  latestGoalAudit,
  launchSessionCouncil,
  parseBlindReviewerChoice,
  pauseSessionGoal,
  resumeSessionGoal,
  stopSessionGoal,
  updateGoal,
} from './state/goals.ts';
import { quotaFor } from './state/quota.ts';
import { select } from './state/route.ts';
import { missionUpdates, sessions as sessionsState } from './state/sessions.ts';

function statusBadgeText(goal: GoalRecord): string {
  switch (goal.status) {
    case 'active':
      return 'Active';
    case 'verifying': {
      const resolved = goal.resolvedVerifyBackend ?? (goal.verifyBackend && goal.verifyBackend !== 'auto' ? goal.verifyBackend : undefined);
      if (goal.checkCommand && !goal.lastCheck) return 'Checking';
      if (resolved) return `Auditing · ${backendLabel(resolved)}`;
      return goal.verifyBackend === 'auto' ? 'Auditing · Auto' : 'Auditing';
    }
    case 'paused':
      return 'Paused';
    case 'needs_human':
      return 'Needs you';
    case 'met':
      return goal.lastCheck?.passed || goal.audits.some((a) => a.status === 'approved') ? 'Goal met · verified' : 'Goal met';
    case 'exhausted':
      return 'Budget reached';
    case 'stopped':
      return 'Stopped';
  }
}

export interface GoalCreateFormProps {
  builderBackend: BackendId;
  objective: string;
  verification: string;
  checkCommand: string;
  maxTurns: number;
  verifyChoice: '' | GoalVerifyChoice;
  availableBackends: BackendOption[];
  quotaSnapshot?: QuotaSnapshot | null;
  now: number;
  busy: boolean;
  objectiveRef?: (el: HTMLTextAreaElement) => void;
  onObjective: (value: string) => void;
  onVerification: (value: string) => void;
  onCheckCommand: (value: string) => void;
  onMaxTurns: (turns: number) => void;
  onVerifyChoice: (choice: '' | GoalVerifyChoice) => void;
  onSubmit: () => void;
  onCancel: () => void;
}

/**
 * Human-authored Goal Contract creation form: objective, optional verification criteria,
 * optional host shell check command (blank = none), turn budget, and fluid blind reviewer
 * selector (`Off | Auto | Claude | Codex | Antigravity`, zero hardcoded model roles).
 */
export function GoalCreateForm(props: GoalCreateFormProps) {
  const backendInfo = (id: BackendId): BackendOption | undefined =>
    props.availableBackends.find((b) => b.id === id);

  const hasOtherReadyBackend = createMemo(() => {
    if (props.availableBackends.length === 0) return true;
    return props.availableBackends.some((b) => b.id !== props.builderBackend && b.ready);
  });

  const optionLabel = (value: '' | GoalVerifyChoice, baseLabel: string): string => {
    if (value === '') return baseLabel;
    if (value === 'auto') {
      return hasOtherReadyBackend() ? 'Auto' : 'Auto (no other ready)';
    }
    if (value === props.builderBackend) return `${baseLabel} (current)`;
    const info = backendInfo(value);
    if (info && !info.ready) return `${baseLabel} (not ready)`;
    const q = quotaFor(props.quotaSnapshot, value, undefined, props.now);
    const pct = q?.remainingPercent !== undefined ? ` (${Math.round(q.remainingPercent)}% left)` : '';
    return `${baseLabel}${pct}`;
  };

  const optionDisabled = (value: '' | GoalVerifyChoice): boolean => {
    if (value === '') return false;
    if (value === 'auto') return !hasOtherReadyBackend();
    if (value === props.builderBackend) return true;
    const info = backendInfo(value);
    return Boolean(info && !info.ready);
  };

  return (
    <div class="goal-sheet" role="region" aria-label="Start Goal">
      <div class="goal-sheet-head">
        <span class="goal-sheet-title">New Goal</span>
        <button type="button" class="link" onClick={() => props.onCancel()}>
          Cancel
        </button>
      </div>
      <textarea
        ref={(el) => props.objectiveRef?.(el)}
        id="goal-objective"
        name="goalObjective"
        class="goal-sheet-input"
        rows={2}
        placeholder="Desired end state (what should be built or verified?)"
        value={props.objective}
        onInput={(e) => props.onObjective(e.currentTarget.value)}
      />
      <input
        id="goal-verification"
        name="goalVerification"
        class="goal-sheet-field"
        type="text"
        placeholder="Verification criteria (optional — e.g. typecheck, lint, tests pass)"
        value={props.verification}
        onInput={(e) => props.onVerification(e.currentTarget.value)}
      />
      <input
        id="goal-check-command"
        name="goalCheckCommand"
        class="goal-sheet-field goal-sheet-mono"
        type="text"
        spellcheck="false"
        autocomplete="off"
        placeholder="Check command (optional — e.g. npm test)"
        value={props.checkCommand}
        onInput={(e) => props.onCheckCommand(e.currentTarget.value)}
      />
      <div class="goal-sheet-row">
        <label class="goal-sheet-budget">
          <span class="muted">Budget</span>
          <select
            id="goal-max-turns"
            name="goalMaxTurns"
            class="setting"
            value={String(props.maxTurns)}
            onChange={(e) => props.onMaxTurns(Number(e.currentTarget.value))}
          >
            <option value="5">5 turns</option>
            <option value="10">10 turns</option>
            <option value="20">20 turns</option>
          </select>
        </label>
        <label
          class="goal-sheet-reviewer"
          title="Fluid blind cross-model reviewer. Off protects quota; Auto picks a healthy contrasting family."
        >
          <span class="muted">Blind reviewer</span>
          <select
            id="goal-verify-backend"
            name="goalVerifyBackend"
            class="setting"
            aria-label="Blind reviewer"
            value={props.verifyChoice}
            onChange={(e) => {
              const parsed = parseBlindReviewerChoice(e.currentTarget.value);
              props.onVerifyChoice(parsed ?? '');
            }}
          >
            <For each={BLIND_REVIEWER_OPTIONS}>
              {(opt) => (
                <option value={opt.value} disabled={optionDisabled(opt.value)}>
                  {optionLabel(opt.value, opt.label)}
                </option>
              )}
            </For>
          </select>
        </label>
        <button
          type="button"
          class="btn primary small goal-sheet-start"
          disabled={!props.objective.trim() || props.busy}
          onClick={() => props.onSubmit()}
        >
          {props.busy ? 'Starting…' : 'Start Goal'}
        </button>
      </div>
    </div>
  );
}

export function GoalStrip(props: { session: SessionSummary; live?: LiveState; onOpenSession?: (id: string) => void }) {
  const goals = fromStore(goalsStore);
  const feed = fromStore(sessionsState);
  const missionTick = fromStore(missionUpdates);

  const [busy, setBusy] = createSignal(false);
  const [extendCooldown, setExtendCooldown] = createSignal(false);
  const [error, setError] = createSignal<string>();
  const [threadTasks, setThreadTasks] = createSignal<MissionTask[]>([]);
  const [checkEditOpen, setCheckEditOpen] = createSignal(false);
  const [checkDraft, setCheckDraft] = createSignal('');
  let actionInFlight = false;
  let extendLatchTimer: ReturnType<typeof setTimeout> | undefined;

  onSettled(() => () => {
    if (extendLatchTimer !== undefined) {
      clearTimeout(extendLatchTimer);
      extendLatchTimer = undefined;
    }
  });

  const goal = createMemo<GoalRecord | undefined>(() => goals().bySession[props.session.id] ?? undefined);
  const builderBackend = createMemo<BackendId>(() => props.session.backend ?? 'claude');

  // Reset inline check command editor when switching sessions or active Goals.
  createEffect(
    () => `${props.session.id}:${goal()?.id ?? ''}`,
    () => {
      setCheckEditOpen(false);
      setCheckDraft('');
    },
  );

  // Hydrate latest Goal on session switch AND on every SSE reconnect (`snapshotSeq`).
  createEffect(
    () => `${props.session.id}:${feed().snapshotSeq}`,
    () => {
      const sid = props.session.id;
      setError(undefined);
      if (props.session.reviewOf) return;
      void fetchSessionGoal(sid).catch(() => {});
    },
  );

  // Hydrate thread-owned/created durable mission_tasks on session switch or mission SSE tick.
  createEffect(
    () => `${props.session.id}:${missionTick().seq}`,
    () => {
      const sid = props.session.id;
      if (props.session.reviewOf) {
        setThreadTasks([]);
        return;
      }
      const ac = new AbortController();
      void fetch('/api/missions', { cache: 'no-store', signal: ac.signal })
        .then((r) => (r.ok ? (r.json() as Promise<{ tasks?: MissionTask[] }>) : undefined))
        .then((snap) => {
          if (ac.signal.aborted || !snap?.tasks) return;
          const mine = snap.tasks.filter((t) => t.creatorSession === sid || t.ownerSession === sid);
          setThreadTasks(mine);
        })
        .catch(() => {});
      return () => ac.abort();
    },
  );

  // Blind auditors / council members targeting this thread.
  const auditors = createMemo(() => {
    const list = feed().sessions ?? [];
    return list.filter((s) => s.reviewOf === props.session.id && !s.archived);
  });

  // Source priority (never merge two lists):
  // 1. Durable host mission_tasks for this thread (when any are unfinished).
  // 2. Otherwise backend's unified SessionSummary.checklist (Claude, Codex, or Antigravity).
  const activeMissionTodos = createMemo<Todo[]>(() => {
    const list = threadTasks();
    if (!list.length || !list.some((t) => t.status !== 'done' && t.status !== 'canceled')) return [];
    return list.map((t) => ({
      content: t.title,
      status: t.status === 'done' || t.status === 'canceled' ? 'completed' : t.status === 'in_progress' ? 'in_progress' : 'pending',
    }));
  });

  const backendTodos = createMemo<Todo[]>(() => {
    const list = props.session.checklist ?? [];
    if (!list.length) return [];
    const hasIncomplete = list.some((c) => c.state !== 'done');
    // Keep a completed checklist calmly visible (collapsed) during the turn that finished it,
    // and hide it once a subsequent turn marks it stale.
    if (!hasIncomplete && props.session.checklistMeta?.stale === true) return [];
    return list.map((c) => ({
      content: c.text,
      status: c.state === 'done' ? 'completed' : c.state === 'doing' ? 'in_progress' : 'pending',
    }));
  });

  const usingMissionTasks = createMemo(() => activeMissionTodos().length > 0);
  const todos = createMemo(() => (usingMissionTasks() ? activeMissionTodos() : backendTodos()));
  const stepsStale = createMemo(() => !usingMissionTasks() && props.session.checklistMeta?.stale === true);
  const doingCount = createMemo(() => todos().filter((t) => t.status === 'in_progress').length);
  const doneCount = createMemo(() => todos().filter((t) => t.status === 'completed').length);
  const hasIncompleteSteps = createMemo(() => todos().some((t) => t.status !== 'completed'));
  const activeStepSummary = createMemo(() => {
    const active = todos().filter((t) => t.status === 'in_progress');
    if (active.length === 0) {
      const next = todos().find((t) => t.status === 'pending')?.content;
      return next ?? (todos().length ? 'All done' : '');
    }
    if (active.length === 1) return active[0].content;
    return `${active[0].content} (+${active.length - 1} in parallel)`;
  });

  const runAction = async (fn: () => Promise<unknown>, opts?: { extendLatch?: boolean }) => {
    if (actionInFlight || busy()) return false;
    if (opts?.extendLatch && extendCooldown()) return false;
    actionInFlight = true;
    setBusy(true);
    setError(undefined);
    let succeeded = false;
    try {
      await fn();
      succeeded = true;
      return true;
    } catch (err) {
      setError((err as Error).message || 'Action failed');
      return false;
    } finally {
      actionInFlight = false;
      setBusy(false);
      if (opts?.extendLatch && succeeded) {
        setExtendCooldown(true);
        if (extendLatchTimer !== undefined) clearTimeout(extendLatchTimer);
        extendLatchTimer = setTimeout(() => {
          extendLatchTimer = undefined;
          setExtendCooldown(false);
        }, 650);
      }
    }
  };

  const openCheckEditor = (currentCmd?: string) => {
    setCheckDraft(currentCmd ?? '');
    setCheckEditOpen(true);
  };

  const closeCheckEditor = () => {
    setCheckEditOpen(false);
    setCheckDraft('');
  };

  const saveCheckCommand = async (g: GoalRecord, nextValue: string | null) => {
    const trimmed = typeof nextValue === 'string' ? nextValue.trim() : '';
    const ok = await runAction(() =>
      updateGoal(g.id, {
        checkCommand: trimmed || null,
        expectedRevision: g.revision,
      }),
    );
    if (ok) closeCheckEditor();
  };

  const openSession = (id: string) => {
    if (props.onOpenSession) props.onOpenSession(id);
    else select(id);
  };

  const showGoal = createMemo(() => {
    const g = goal();
    if (!g) return false;
    // Hide old stopped goals after they are no longer relevant unless recently updated (< 15 min) or non-stopped.
    if (g.status === 'stopped') return Date.now() - g.updatedAt < 15 * 60_000;
    return true;
  });

  const checkReceipt = createMemo(() => {
    const c = goal()?.lastCheck;
    return c ? formatGoalCheckReceipt(c) : undefined;
  });

  const auditSummary = createMemo(() => {
    const g = goal();
    if (!g) return undefined;
    const latest = latestGoalAudit(g);
    return latest ? formatGoalAuditSummary(latest) : undefined;
  });

  const councilReadyCount = createMemo(() => auditors().filter((a) => a.status === 'idle' || a.status === 'not-running').length);
  const busyCouncil = createMemo(
    () =>
      busy() ||
      props.live?.phase === 'working' ||
      props.live?.phase === 'starting' ||
      (props.live?.pending.length ?? 0) > 0,
  );

  return (
    <Show when={showGoal() || auditors().length > 0 || todos().length > 0}>
      <div class="pinned-tasks goal-strip">
        {/* 1. Host-owned Goal Contract hairline row */}
        <Show when={showGoal() ? goal() : undefined}>
          {(g) => (
            <div class={['goal-bar', `goal-${g().status}`]}>
              <div class="goal-bar-main">
                <span class={['goal-pill', `goal-${g().status}`]}>{statusBadgeText(g())}</span>
                <span class="goal-objective" title={g().objective}>
                  {g().objective}
                </span>
                <span class="goal-budget muted">
                  {g().turnsUsed}/{g().maxTurns}
                </span>
              </div>
              <div class="goal-bar-actions">
                <Show when={canEditGoalContract(g().status)}>
                  <label class="goal-reviewer-control" title="Swap blind cross-model reviewer live">
                    <span class="goal-reviewer-label muted">Reviewer</span>
                    <select
                      class="goal-reviewer-select"
                      aria-label="Blind reviewer"
                      disabled={busy()}
                      value={g().verifyBackend ?? ''}
                      onChange={(e) => {
                        const next = parseBlindReviewerChoice(e.currentTarget.value);
                        const cur = g();
                        void runAction(() =>
                          updateGoal(cur.id, {
                            verifyBackend: next,
                            expectedRevision: cur.revision,
                          }),
                        );
                      }}
                    >
                      <For each={BLIND_REVIEWER_OPTIONS}>
                        {(opt) => {
                          const isSelf = () => opt.value !== '' && opt.value !== 'auto' && opt.value === builderBackend();
                          const label = () => {
                            if (opt.value === 'auto' && g().verifyBackend === 'auto' && g().resolvedVerifyBackend) {
                              return `Auto · ${backendLabel(g().resolvedVerifyBackend)}`;
                            }
                            return isSelf() ? `${opt.label} (current)` : opt.label;
                          };
                          return (
                            <option value={opt.value} disabled={isSelf()}>
                              {label()}
                            </option>
                          );
                        }}
                      </For>
                    </select>
                  </label>
                </Show>
                <Show when={g().activeAuditSessionId}>
                  {(aid) => (
                    <button type="button" class="goal-btn" onClick={() => openSession(aid())}>
                      View audit ›
                    </button>
                  )}
                </Show>
                <Show when={g().status === 'active' || g().status === 'verifying'}>
                  <button type="button" class="goal-btn" disabled={busy()} onClick={() => void runAction(() => pauseSessionGoal(g()))}>
                    Pause
                  </button>
                </Show>
                <Show when={g().status === 'paused' || g().status === 'needs_human'}>
                  <button type="button" class="goal-btn primary" disabled={busy()} onClick={() => void runAction(() => resumeSessionGoal(g()))}>
                    Resume
                  </button>
                </Show>
                <Show when={canExtendGoalTurns(g().status)}>
                  <button
                    type="button"
                    class={['goal-btn', { primary: g().status === 'exhausted' }]}
                    disabled={busy() || extendCooldown()}
                    title={
                      g().status === 'exhausted'
                        ? 'Grant 5 more turns and resume this Goal'
                        : 'Extend this Goal turn budget by 5 turns'
                    }
                    onClick={() =>
                      void runAction(
                        () => updateGoal(g().id, { addTurns: 5, expectedRevision: g().revision }),
                        { extendLatch: true },
                      )
                    }
                  >
                    {g().status === 'exhausted' ? 'Continue +5' : '+5 turns'}
                  </button>
                </Show>
                <Show
                  when={
                    g().status === 'active' ||
                    g().status === 'verifying' ||
                    g().status === 'paused' ||
                    g().status === 'needs_human'
                  }
                >
                  <button type="button" class="goal-btn danger" disabled={busy()} onClick={() => void runAction(() => stopSessionGoal(g()))}>
                    Stop
                  </button>
                </Show>
                <Show when={canEditGoalContract(g().status)}>
                  <button
                    type="button"
                    class="goal-btn"
                    disabled={busy()}
                    onClick={() => (checkEditOpen() ? closeCheckEditor() : openCheckEditor(g().checkCommand))}
                  >
                    {checkEditOpen() ? 'Close check' : g().checkCommand ? 'Edit check' : 'Add check'}
                  </button>
                </Show>
                <Show when={g().status === 'met'}>
                  <button
                    type="button"
                    class="goal-btn"
                    disabled={busyCouncil()}
                    title="Launch a parallel blind read-only council across the other model families"
                    onClick={() => void runAction(() => launchSessionCouncil(props.session.id))}
                  >
                    Run Council
                  </button>
                </Show>
              </div>
              <Show when={checkEditOpen() && canEditGoalContract(g().status)}>
                <div class="goal-check-editor">
                  <input
                    type="text"
                    class="goal-sheet-field goal-sheet-mono goal-check-editor-input"
                    aria-label="Goal check command"
                    spellcheck="false"
                    autocomplete="off"
                    placeholder="Check command (e.g. npm test — blank to clear)"
                    value={checkDraft()}
                    disabled={busy()}
                    onInput={(e) => setCheckDraft(e.currentTarget.value)}
                    onKeyDown={(e) => {
                      if (e.key === 'Enter' && !e.isComposing) {
                        e.preventDefault();
                        void saveCheckCommand(g(), checkDraft());
                      } else if (e.key === 'Escape') {
                        e.preventDefault();
                        closeCheckEditor();
                      }
                    }}
                  />
                  <div class="goal-check-editor-actions">
                    <button
                      type="button"
                      class="goal-btn primary"
                      disabled={busy()}
                      onClick={() => void saveCheckCommand(g(), checkDraft())}
                    >
                      Save
                    </button>
                    <Show when={Boolean(g().checkCommand || checkDraft().trim())}>
                      <button
                        type="button"
                        class="goal-btn danger"
                        disabled={busy()}
                        onClick={() => void saveCheckCommand(g(), null)}
                      >
                        Clear
                      </button>
                    </Show>
                    <button type="button" class="goal-btn" disabled={busy()} onClick={() => closeCheckEditor()}>
                      Cancel
                    </button>
                  </div>
                </div>
              </Show>
              <Show when={checkReceipt() || g().checkCommand || auditSummary()}>
                <div class="goal-receipts">
                  <Show
                    when={checkReceipt()}
                    fallback={
                      <Show when={g().checkCommand}>
                        {(cmd) => (
                          <div class="goal-receipt-row">
                            <span class="goal-receipt-pill">Check pending</span>
                            <code class="goal-receipt-cmd">{cmd()}</code>
                          </div>
                        )}
                      </Show>
                    }
                  >
                    {(rec) => (
                      <div class="goal-receipt-row">
                        <span class={['goal-receipt-pill', `tone-${rec().tone}`]}>{rec().label}</span>
                        <code class="goal-receipt-cmd" title={rec().command}>
                          {rec().command}
                        </code>
                        <Show when={rec().tone === 'failed' && rec().outputTail}>
                          {(tail) => (
                            <span class="goal-receipt-excerpt" title={tail()}>
                              {tail()}
                            </span>
                          )}
                        </Show>
                      </div>
                    )}
                  </Show>
                  <Show when={auditSummary()}>
                    {(aud) => (
                      <div class="goal-receipt-row">
                        <span class={['goal-receipt-pill', `tone-${aud().tone}`]}>{aud().label}</span>
                        <Show when={aud().excerpt}>
                          {(ex) => (
                            <span class="goal-receipt-excerpt" title={ex()}>
                              {ex()}
                            </span>
                          )}
                        </Show>
                        <Show when={aud().auditorSessionId !== g().activeAuditSessionId}>
                          <button type="button" class="link goal-receipt-link" onClick={() => openSession(aud().auditorSessionId)}>
                            View ›
                          </button>
                        </Show>
                      </div>
                    )}
                  </Show>
                </div>
              </Show>
              <Show when={g().pauseReason}>
                <div class="goal-reason">{g().pauseReason}</div>
              </Show>
              <Show when={g().status === 'met' && g().summary}>
                <div class="goal-summary">{g().summary}</div>
              </Show>
            </div>
          )}
        </Show>

        {/* 2. Blind Council / Auditor summary row */}
        <Show when={auditors().length > 0}>
          <div class="council-bar">
            <span class="council-label">
              {auditors().length > 1 ? 'Council' : 'Audit'} · {councilReadyCount()}/{auditors().length} replied
            </span>
            <div class="council-pills">
              <For each={auditors()}>
                {(a) => (
                  <button
                    type="button"
                    class={['council-chip', { working: a.status === 'working', waiting: a.status === 'waiting' }]}
                    onClick={() => openSession(a.id)}
                  >
                    <span>{backendLabel(a.backend)}</span>
                    <span class="muted">
                      {a.status === 'working' ? 'running…' : a.status === 'waiting' ? 'needs you' : 'ready ›'}
                    </span>
                  </button>
                )}
              </For>
            </div>
          </div>
        </Show>

        {/* 3. Unified Steps hairline collapsible (Mission tasks OR backend checklist) */}
        <Show when={todos().length > 0}>
          <Collapsible
            id={`tasks:${props.session.id}`}
            class="tasks-pin"
            open={hasIncompleteSteps()}
            label={
              <>
                <span class="tool-name">{usingMissionTasks() ? 'Goal steps' : 'Steps'}</span>
                <span class="tool-summary">{activeStepSummary()}</span>
              </>
            }
            detail={
              <span class="muted">
                {doneCount()}/{todos().length}
                <Show when={!hasIncompleteSteps()}> done</Show>
                <Show when={doingCount() > 1}> · {doingCount()} active</Show>
                <Show when={stepsStale()}> · earlier turn</Show>
              </span>
            }
          >
            <TaskList todos={todos()} />
          </Collapsible>
        </Show>

        <Show when={error()}>
          <div class="card-error">{error()}</div>
        </Show>
      </div>
    </Show>
  );
}
