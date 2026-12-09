// Calm, Apple-quiet host-owned Mission Board for parallel tasks, cohorts, and watchdog alerts.

import { createMemo, createSignal, For, Show } from 'solid-js';
import type {
  MissionAlert,
  MissionAlertKind,
  MissionCohort,
  MissionSnapshot,
  MissionTask,
  MissionTaskStatus,
  SessionSummary,
} from '../../../shared/types.ts';
import { StatusDot } from '../StatusDot.tsx';
import { BellIcon, LayersIcon, ListIcon, PlusIcon, XIcon } from './icons.tsx';
import './missionBoard.css';

export interface MissionBoardProps {
  snapshot: MissionSnapshot;
  sessions: SessionSummary[];
  spaceId: string;
  onCreateTask: (input: { title: string; description?: string; ownerSession?: string }) => Promise<void>;
  onUpdateTask: (id: string, patch: { status?: MissionTaskStatus; outcomeNote?: string }) => Promise<void>;
  onDeleteTask: (id: string) => Promise<void>;
  onDismissAlert: (id: string) => Promise<void>;
  onOpenSession?: (sessionId: string) => void;
  onClose?: () => void;
}

type TaskFilter = 'active' | 'done' | 'all';

const EDITABLE_STATUSES: readonly MissionTaskStatus[] = ['pending', 'in_progress', 'blocked', 'done', 'failed'];

const STATUS_LABELS: Record<MissionTaskStatus, string> = {
  pending: 'Pending',
  in_progress: 'In progress',
  blocked: 'Blocked',
  done: 'Done',
  failed: 'Failed',
  canceled: 'Canceled',
};

const ALERT_LABELS: Record<MissionAlertKind, string> = {
  task_stalled: 'Stalled',
  child_waiting: 'Child waiting',
  mail_blocked: 'Mail blocked',
  tool_loop: 'Tool loop',
};

const ACTIVE_STATUSES = new Set<MissionTaskStatus>(['pending', 'in_progress', 'blocked', 'failed']);
const DONE_STATUSES = new Set<MissionTaskStatus>(['done', 'canceled']);

function AlertKindIcon(props: { kind: MissionAlertKind }) {
  return (
    <Show
      when={props.kind === 'tool_loop'}
      fallback={
        <Show when={props.kind === 'task_stalled'} fallback={<BellIcon size={13} />}>
          <ListIcon size={13} />
        </Show>
      }
    >
      <LayersIcon size={13} />
    </Show>
  );
}

function shortId(id: string): string {
  return id.length > 10 ? id.slice(0, 10) : id;
}

export function MissionBoard(props: MissionBoardProps) {
  const [filter, setFilter] = createSignal<TaskFilter>('active');
  const [composerOpen, setComposerOpen] = createSignal(false);
  const [title, setTitle] = createSignal('');
  const [description, setDescription] = createSignal('');
  const [ownerSession, setOwnerSession] = createSignal('');
  const [submitting, setSubmitting] = createSignal(false);
  const [busyIds, setBusyIds] = createSignal<ReadonlySet<string>>(new Set());
  const [errorMsg, setErrorMsg] = createSignal<string | null>(null);

  const spaceTasks = createMemo<MissionTask[]>(() => {
    const targetSpace = props.spaceId;
    if (!targetSpace) return props.snapshot.tasks;
    return props.snapshot.tasks.filter((t) => t.spaceId === targetSpace);
  });

  const taskById = createMemo(() => new Map(props.snapshot.tasks.map((t) => [t.id, t])));
  const sessionById = createMemo(() => new Map(props.sessions.map((s) => [s.id, s])));
  const cohortById = createMemo(() => new Map(props.snapshot.cohorts.map((c) => [c.cohortId, c])));

  const visibleAlerts = createMemo<MissionAlert[]>(() => props.snapshot.alerts.filter((a) => !a.dismissed));

  const activeCohorts = createMemo<MissionCohort[]>(() =>
    props.snapshot.cohorts.filter((c) => c.settledAt === undefined && c.members.some((m) => !m.settled)),
  );

  const activeCohortSummary = createMemo(() => {
    const list = activeCohorts();
    if (list.length === 0) return null;
    if (list.length === 1) {
      const c = list[0]!;
      const settled = c.members.filter((m) => m.settled).length;
      return `1 cohort · ${settled}/${c.members.length} settled`;
    }
    const settled = list.reduce((sum, c) => sum + c.members.filter((m) => m.settled).length, 0);
    const total = list.reduce((sum, c) => sum + c.members.length, 0);
    return `${list.length} cohorts · ${settled}/${total} settled`;
  });

  const doneCount = createMemo(() => spaceTasks().filter((t) => t.status === 'done').length);
  const activeCount = createMemo(() => spaceTasks().filter((t) => ACTIVE_STATUSES.has(t.status)).length);
  const completedCount = createMemo(() => spaceTasks().filter((t) => DONE_STATUSES.has(t.status)).length);

  const filteredTasks = createMemo<MissionTask[]>(() => {
    const mode = filter();
    const list = spaceTasks();
    if (mode === 'active') return list.filter((t) => ACTIVE_STATUSES.has(t.status));
    if (mode === 'done') return list.filter((t) => DONE_STATUSES.has(t.status));
    return list;
  });

  const markBusy = (id: string, busy: boolean) => {
    setBusyIds((prev) => {
      const next = new Set(prev);
      if (busy) next.add(id);
      else next.delete(id);
      return next;
    });
  };

  const resetComposer = () => {
    setTitle('');
    setDescription('');
    setOwnerSession('');
    setComposerOpen(false);
    setErrorMsg(null);
  };

  const submitCreate = async () => {
    const trimmedTitle = title().trim();
    if (!trimmedTitle || submitting()) return;
    setSubmitting(true);
    setErrorMsg(null);
    try {
      const trimmedDesc = description().trim();
      const owner = ownerSession().trim();
      await props.onCreateTask({
        title: trimmedTitle,
        ...(trimmedDesc ? { description: trimmedDesc } : {}),
        ...(owner ? { ownerSession: owner } : {}),
      });
      resetComposer();
    } catch (err) {
      setErrorMsg(err instanceof Error ? err.message : 'Could not create task.');
    } finally {
      setSubmitting(false);
    }
  };

  const handleStatusChange = async (taskId: string, nextStatus: MissionTaskStatus) => {
    if (busyIds().has(taskId)) return;
    markBusy(taskId, true);
    setErrorMsg(null);
    try {
      await props.onUpdateTask(taskId, { status: nextStatus });
    } catch (err) {
      setErrorMsg(err instanceof Error ? err.message : 'Could not update task.');
    } finally {
      markBusy(taskId, false);
    }
  };

  const handleDelete = async (taskId: string) => {
    if (busyIds().has(taskId)) return;
    markBusy(taskId, true);
    setErrorMsg(null);
    try {
      await props.onDeleteTask(taskId);
    } catch (err) {
      setErrorMsg(err instanceof Error ? err.message : 'Could not delete task.');
    } finally {
      markBusy(taskId, false);
    }
  };

  const handleDismissAlert = async (alertId: string) => {
    if (busyIds().has(alertId)) return;
    markBusy(alertId, true);
    setErrorMsg(null);
    try {
      await props.onDismissAlert(alertId);
    } catch (err) {
      setErrorMsg(err instanceof Error ? err.message : 'Could not dismiss alert.');
    } finally {
      markBusy(alertId, false);
    }
  };

  return (
    <section class="mb-root" aria-label="Mission Board">
      <header class="mb-header">
        <div class="mb-header-left">
          <span class="mb-title">Mission Board</span>
          <span class="mb-progress" title="Completed tasks in this Space">
            {doneCount()}/{spaceTasks().length} done
          </span>
          <Show when={activeCohortSummary()}>
            {(label) => (
              <span class="mb-cohort-chip">
                <LayersIcon size={12} />
                <span>{label()}</span>
              </span>
            )}
          </Show>
        </div>

        <div class="mb-header-actions">
          <button
            type="button"
            class={['mb-new-btn', { active: composerOpen() }]}
            onClick={() => {
              if (composerOpen()) resetComposer();
              else setComposerOpen(true);
            }}
          >
            <PlusIcon size={13} />
            <span>New task</span>
          </button>
          <Show when={props.onClose}>
            <button
              type="button"
              class="mb-icon-btn"
              title="Close Mission Board"
              aria-label="Close Mission Board"
              onClick={() => props.onClose?.()}
            >
              <XIcon size={14} />
            </button>
          </Show>
        </div>
      </header>

      <Show when={visibleAlerts().length > 0}>
        <div class="mb-alerts" role="status" aria-label="Mission alerts">
          <For each={visibleAlerts()}>
            {(alert) => {
              const isBusy = createMemo(() => busyIds().has(alert.id));
              return (
                <div class={['mb-alert', `mb-alert-${alert.kind}`]}>
                  <div class="mb-alert-main">
                    <span class={['mb-alert-badge', `mb-alert-badge-${alert.kind}`]}>
                      <AlertKindIcon kind={alert.kind} />
                      <span>{ALERT_LABELS[alert.kind]}</span>
                    </span>
                    <div class="mb-alert-copy">
                      <div class="mb-alert-title">
                        <span>{alert.title}</span>
                        <Show when={alert.alertCount > 1}>
                          <span class="mb-alert-count">×{alert.alertCount}</span>
                        </Show>
                      </div>
                      <div class="mb-alert-detail">{alert.detail}</div>
                    </div>
                  </div>
                  <div class="mb-alert-actions">
                    <Show when={alert.sessionId && props.onOpenSession}>
                      <button
                        type="button"
                        class="mb-alert-btn"
                        onClick={() => {
                          if (alert.sessionId) props.onOpenSession?.(alert.sessionId);
                        }}
                      >
                        Jump to session
                      </button>
                    </Show>
                    <button
                      type="button"
                      class="mb-alert-dismiss"
                      title="Dismiss alert"
                      disabled={isBusy()}
                      onClick={() => void handleDismissAlert(alert.id)}
                    >
                      Dismiss
                    </button>
                  </div>
                </div>
              );
            }}
          </For>
        </div>
      </Show>

      <Show when={composerOpen()}>
        <form
          class="mb-composer"
          onSubmit={(e) => {
            e.preventDefault();
            void submitCreate();
          }}
        >
          <input
            type="text"
            class="mb-input"
            name="mission-task-title"
            placeholder="Task title…"
            maxlength={160}
            value={title()}
            disabled={submitting()}
            onInput={(e) => setTitle(e.currentTarget.value)}
            onKeyDown={(e) => {
              if (e.key === 'Escape') {
                e.stopPropagation();
                resetComposer();
              }
            }}
            ref={(el) => requestAnimationFrame(() => el.focus())}
          />
          <textarea
            class="mb-textarea"
            name="mission-task-description"
            placeholder="Optional details or acceptance criteria…"
            rows={2}
            maxlength={2000}
            value={description()}
            disabled={submitting()}
            onInput={(e) => setDescription(e.currentTarget.value)}
            onKeyDown={(e) => {
              if (e.key === 'Escape') {
                e.stopPropagation();
                resetComposer();
              }
            }}
          />
          <div class="mb-composer-foot">
            <select
              class="mb-select"
              aria-label="Owner session"
              value={ownerSession()}
              disabled={submitting()}
              onChange={(e) => setOwnerSession(e.currentTarget.value)}
            >
              <option value="">Unassigned</option>
              <For each={props.sessions}>
                {(session) => <option value={session.id}>{session.title}</option>}
              </For>
            </select>
            <div class="mb-composer-btns">
              <button type="button" class="mb-ghost-btn" disabled={submitting()} onClick={resetComposer}>
                Cancel
              </button>
              <button type="submit" class="mb-primary-btn" disabled={!title().trim() || submitting()}>
                {submitting() ? 'Adding…' : 'Add task'}
              </button>
            </div>
          </div>
        </form>
      </Show>

      <Show when={errorMsg()}>
        {(msg) => (
          <div class="mb-error" role="alert">
            <span>{msg()}</span>
            <button type="button" class="mb-icon-btn" aria-label="Dismiss error" onClick={() => setErrorMsg(null)}>
              <XIcon size={12} />
            </button>
          </div>
        )}
      </Show>

      <Show when={spaceTasks().length > 0}>
        <div class="mb-toolbar" role="tablist" aria-label="Filter mission tasks">
          <button
            type="button"
            role="tab"
            aria-selected={filter() === 'active' ? 'true' : 'false'}
            class={['mb-filter-tab', { active: filter() === 'active' }]}
            onClick={() => setFilter('active')}
          >
            Active <span class="mb-filter-num">{activeCount()}</span>
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={filter() === 'done' ? 'true' : 'false'}
            class={['mb-filter-tab', { active: filter() === 'done' }]}
            onClick={() => setFilter('done')}
          >
            Done <span class="mb-filter-num">{completedCount()}</span>
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={filter() === 'all' ? 'true' : 'false'}
            class={['mb-filter-tab', { active: filter() === 'all' }]}
            onClick={() => setFilter('all')}
          >
            All <span class="mb-filter-num">{spaceTasks().length}</span>
          </button>
        </div>
      </Show>

      <div class="mb-list">
        <Show
          when={spaceTasks().length > 0}
          fallback={
            <div class="mb-empty">
              <div class="mb-empty-icon">
                <ListIcon size={18} />
              </div>
              <div class="mb-empty-title">No mission tasks yet</div>
              <p class="mb-empty-copy">
                Track parallel agent work, dependencies, and cohort handoffs here. Agents can add tasks automatically,
                or create one above.
              </p>
            </div>
          }
        >
          <Show
            when={filteredTasks().length > 0}
            fallback={
              <div class="mb-empty compact">
                <span class="muted">
                  {filter() === 'active' ? 'No active tasks — all caught up.' : 'No completed tasks yet.'}
                </span>
              </div>
            }
          >
            <For each={filteredTasks()}>
              {(task) => {
                const isBusy = createMemo(() => busyIds().has(task.id));
                const unmetCount = createMemo(() => {
                  const map = taskById();
                  let unmet = 0;
                  for (const depId of task.dependsOn) {
                    const dep = map.get(depId);
                    if (!dep || dep.status !== 'done') unmet += 1;
                  }
                  return unmet;
                });
                const owner = createMemo(() => (task.ownerSession ? sessionById().get(task.ownerSession) : undefined));
                const cohort = createMemo(() => (task.cohortId ? cohortById().get(task.cohortId) : undefined));
                const cohortLabel = createMemo(() => {
                  const c = cohort();
                  if (!c) return task.cohortId ? `cohort ${shortId(task.cohortId)}` : null;
                  const settled = c.members.filter((m) => m.settled).length;
                  return `cohort · ${settled}/${c.members.length}`;
                });
                const statusOptions = createMemo<readonly MissionTaskStatus[]>(() =>
                  task.status === 'canceled' ? [...EDITABLE_STATUSES, 'canceled'] : EDITABLE_STATUSES,
                );

                return (
                  <article
                    class={[
                      'mb-task',
                      {
                        done: task.status === 'done' || task.status === 'canceled',
                        blocked: task.status === 'blocked' || unmetCount() > 0,
                        failed: task.status === 'failed',
                      },
                    ]}
                  >
                    <div class="mb-task-top">
                      <select
                        class={['mb-status-pill', `mb-status-${task.status}`]}
                        aria-label={`Status for ${task.title}`}
                        value={task.status}
                        disabled={isBusy()}
                        onChange={(e) => void handleStatusChange(task.id, e.currentTarget.value as MissionTaskStatus)}
                      >
                        <For each={statusOptions()}>
                          {(st) => <option value={st}>{STATUS_LABELS[st]}</option>}
                        </For>
                      </select>

                      <div class="mb-task-body">
                        <div class="mb-task-title">{task.title}</div>
                        <Show when={task.description}>
                          {(desc) => <p class="mb-task-desc">{desc()}</p>}
                        </Show>
                        <Show when={task.outcomeNote}>
                          {(note) => <p class="mb-task-outcome">{note()}</p>}
                        </Show>

                        <Show when={task.dependsOn.length > 0 || task.cohortId || task.ownerSession}>
                          <div class="mb-task-meta">
                            <Show when={task.dependsOn.length > 0}>
                              <span
                                class={['mb-meta-pill', { unmet: unmetCount() > 0 }]}
                                title={
                                  unmetCount() > 0
                                    ? `${unmetCount()} of ${task.dependsOn.length} dependencies not yet done`
                                    : 'All dependencies completed'
                                }
                              >
                                {unmetCount() > 0
                                  ? `Blocked by ${unmetCount()}`
                                  : `${task.dependsOn.length} ${task.dependsOn.length === 1 ? 'dep' : 'deps'} met`}
                              </span>
                            </Show>

                            <Show when={cohortLabel()}>
                              {(label) => (
                                <span class="mb-meta-pill cohort">
                                  <LayersIcon size={11} />
                                  <span>{label()}</span>
                                </span>
                              )}
                            </Show>

                            <Show when={task.ownerSession}>
                              {(ownerId) => (
                                <Show
                                  when={props.onOpenSession}
                                  fallback={
                                    <span class="mb-owner-pill">
                                      <Show when={owner()}>
                                        {(s) => <StatusDot status={s().status} />}
                                      </Show>
                                      <span>{owner()?.title ?? shortId(ownerId())}</span>
                                    </span>
                                  }
                                >
                                  <button
                                    type="button"
                                    class="mb-owner-pill interactive"
                                    title={`Open session ${owner()?.title ?? ownerId()}`}
                                    onClick={() => props.onOpenSession?.(ownerId())}
                                  >
                                    <Show when={owner()}>
                                      {(s) => <StatusDot status={s().status} />}
                                    </Show>
                                    <span>{owner()?.title ?? shortId(ownerId())}</span>
                                  </button>
                                </Show>
                              )}
                            </Show>
                          </div>
                        </Show>
                      </div>

                      <button
                        type="button"
                        class="mb-delete-btn"
                        title="Delete task"
                        aria-label={`Delete task ${task.title}`}
                        disabled={isBusy()}
                        onClick={() => void handleDelete(task.id)}
                      >
                        <XIcon size={13} />
                      </button>
                    </div>
                  </article>
                );
              }}
            </For>
          </Show>
        </Show>
      </div>
    </section>
  );
}
