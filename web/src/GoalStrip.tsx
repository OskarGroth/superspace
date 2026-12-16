// Calm, open-canvas hairline strip pinned above the composer:
// 1. Active / verifying / paused / met Goal Contract bar with Pause / Resume / Stop / Run Council.
// 2. Live cross-model Council summary row when blind auditors exist for this thread.
// 3. Unified Steps list (separate sources of truth: host mission_tasks if created for this thread,
//    otherwise the backend's unified `session.checklist` across Claude, Codex, and Antigravity).

import { createEffect, createMemo, createSignal, For, Show } from 'solid-js';
import type { GoalRecord, LiveState, MissionTask, SessionSummary } from '../../shared/types.ts';
import { fromStore } from './adapter.ts';
import { Collapsible, TaskList, type Todo } from './Entries.tsx';
import { backendLabel } from './format.ts';
import { fetchSessionGoal, goalsStore, launchSessionCouncil, pauseSessionGoal, resumeSessionGoal, stopSessionGoal } from './state/goals.ts';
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

export function GoalStrip(props: { session: SessionSummary; live?: LiveState; onOpenSession?: (id: string) => void }) {
  const goals = fromStore(goalsStore);
  const feed = fromStore(sessionsState);
  const missionTick = fromStore(missionUpdates);

  const [busy, setBusy] = createSignal(false);
  const [error, setError] = createSignal<string>();
  const [threadTasks, setThreadTasks] = createSignal<MissionTask[]>([]);

  const goal = createMemo<GoalRecord | undefined>(() => goals().bySession[props.session.id] ?? undefined);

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

  const runAction = async (fn: () => Promise<unknown>) => {
    if (busy()) return;
    setBusy(true);
    setError(undefined);
    try {
      await fn();
    } catch (err) {
      setError((err as Error).message || 'Action failed');
    } finally {
      setBusy(false);
    }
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
                <Show when={g().status === 'active' || g().status === 'verifying' || g().status === 'paused' || g().status === 'needs_human'}>
                  <button type="button" class="goal-btn danger" disabled={busy()} onClick={() => void runAction(() => stopSessionGoal(g()))}>
                    Stop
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
