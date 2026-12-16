// Calm ADHD-First `Milestones` View inside Tasks (`Now` · `Milestones`).
// Solid 2 component backed by plain-TS `workStore` + host-derived `FlowSnapshot`.
//
// Invariants:
// - Never destructures props; never writes reactive state in memos, effect compute fns, or body.
// - Strict 1-Dot Semantic Color Budget: 100% borderless open-canvas rows, 100% monochrome headers,
//   neutral muted right-side micro-verbs, ONLY the 6px left glyph carries semantic color.
// - Zero `[Status | Project]` bar, zero `Show done` switch, zero trailing mutating row buttons, zero `<kbd>`.
// - Active milestones at top level with `done/total` + active backends + open tasks nested beneath.
// - Completed (`milestoneCompleted`) & untouched upcoming-only milestones auto-collapse to 1 quiet whisper line.
// - Loose non-milestone open tasks sit in `Other tasks`; finished loose tasks live inside `Completed · N ▸`
//   (fetching `/api/work?includeDone=1` on demand only when expanded).
// - Full keyboard grammar: J/K over stable visible workIds with focus sync, Space Peek Proof,
//   Enter open WorkDetail, H snooze (repeat-guarded), C reveal Quick Capture, Esc unwind, ⌘Z Undo.

import { createEffect, createMemo, For, onSettled, Show } from 'solid-js';
import type {
  FlowProofRef,
  FlowSnapshot,
  FlowUnlinkedSession,
  FlowWorkItem,
  SessionSummary,
} from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { ago, plainTitle } from '../format.ts';
import { DEFAULT_FLOW_SNOOZE_MS } from '../state/flow.ts';
import {
  applyOptimisticWorkOverrides,
  buildMilestonesProjection,
  calmWorkRowGlyphTone,
  calmWorkRowMicroVerb,
  closeWorkItemDetail,
  dismissWorkNotice,
  dismissWorkUndoToast,
  fetchWorkItems,
  findWorkItemById,
  formatBackendDisplayName,
  formatWorkLivePresence,
  makeWorkOperationId,
  openWorkItemDetail,
  promoteSessionToWork,
  resolvePrimaryWorkProofRef,
  selectWorkItem,
  setWorkCaptureOpen,
  stepWorkItemId,
  toggleActiveMilestoneCollapsed,
  toggleWorkCompletedExpanded,
  toggleWorkCompletedMilestoneExpanded,
  toggleWorkUnlinkedExpanded,
  undoLastWorkMutation,
  updateWorkItem,
  workErrorFor,
  workStaleNoticeFor,
  workStore,
  type MilestoneGroupView,
  type WorkSubItemProgress,
} from '../state/work.ts';
import { ChevronRightIcon } from './icons.tsx';
import { WorkDetail } from './WorkDetail.tsx';

export interface WorkSurfaceProps {
  snapshot: FlowSnapshot | null;
  sessions: Map<string, SessionSummary>;
  spaceId: string;
  now: number;
  connected: boolean;
  onOpenThread: (sessionId: string) => void;
  onPeekProof: (proof: FlowProofRef) => void;
  onOpenArtifact: (artifactId: string) => void;
}

interface WorkRowProps {
  item: FlowWorkItem;
  nested: boolean;
  selected: boolean;
  showProjectTag: boolean;
  subProgress?: WorkSubItemProgress;
  now: number;
  onSelect: (workId: string) => void;
  onRegisterEl: (workId: string, el: HTMLButtonElement | undefined) => void;
}

function WorkRow(props: WorkRowProps) {
  const microVerb = createMemo(() => calmWorkRowMicroVerb(props.item, props.now));
  const glyphTone = createMemo(() => calmWorkRowGlyphTone(props.item, props.now));
  const presence = createMemo(() => formatWorkLivePresence(props.item));
  const progressLabel = createMemo(() => {
    const p = props.subProgress;
    if (!p) return null;
    return p.allDone ? `${p.done}/${p.total} ✓` : `${p.done}/${p.total}`;
  });
  const firstBlockingDep = createMemo(() => props.item.blockingDependencies?.[0]);
  const extraBlockingCount = createMemo(() => Math.max(0, (props.item.blockingDependencies?.length ?? 0) - 1));

  let registeredId = '';
  let btnEl: HTMLButtonElement | undefined;

  onSettled(() => () => {
    if (registeredId && btnEl) {
      props.onRegisterEl(registeredId, undefined);
    }
    btnEl = undefined;
  });

  return (
    <div class={['work-row-wrap', { 'is-sub': props.nested }]}>
      <button
        ref={(el) => {
          btnEl = el;
          registeredId = props.item.id;
          props.onRegisterEl(registeredId, el);
        }}
        type="button"
        class={[
          'work-row',
          {
            'is-sub': props.nested,
            'is-selected': props.selected,
            'is-done': props.item.status === 'done' || props.item.status === 'canceled',
          },
        ]}
        data-work-id={props.item.id}
        aria-current={props.selected ? 'true' : undefined}
        onClick={() => props.onSelect(props.item.id)}
      >
        <span
          class={[
            'work-glyph',
            `is-tone-${glyphTone()}`,
            {
              'is-working': props.item.working && glyphTone() === 'monochrome',
              'is-done': props.item.status === 'done',
              'is-canceled': props.item.status === 'canceled',
            },
          ]}
          aria-hidden="true"
        />
        <span class="work-row-body">
          <span class="work-row-main">
            <span class="work-row-title" title={props.item.title}>
              {props.item.title}
            </span>
            <Show when={progressLabel()}>
              {(lbl) => <span class="work-row-rollup">{lbl()}</span>}
            </Show>
            <Show when={props.showProjectTag && Boolean(props.item.projectName) && props.item.projectName !== 'Workspace'}>
              <span class="work-row-project" title={props.item.projectName}>
                {props.item.projectName}
              </span>
            </Show>
          </span>
          <Show when={presence()}>
            {(p) => (
              <span class="work-row-presence" title={p()}>
                {p()}
              </span>
            )}
          </Show>
        </span>
        <Show when={microVerb()}>
          {(verb) => (
            <span class="work-row-signal" title={verb()}>
              {verb()}
            </span>
          )}
        </Show>
      </button>
      <Show when={firstBlockingDep()}>
        {(dep) => (
          <Show
            when={!dep().archived}
            fallback={
              <div class={['work-dep-whisper', 'is-archived', { 'is-sub': props.nested }]}>
                <span class="work-dep-whisper-text">
                  ↳ Waiting on: {dep().title} (archived)
                  {extraBlockingCount() > 0 ? ` +${extraBlockingCount()} more` : ''}
                </span>
              </div>
            }
          >
            <button
              type="button"
              class={['work-dep-whisper', { 'is-sub': props.nested }]}
              onClick={() => props.onSelect(dep().id)}
            >
              <span class="work-dep-whisper-text">
                ↳ Waiting on: {dep().title}
                {extraBlockingCount() > 0 ? ` +${extraBlockingCount()} more` : ''}
              </span>
            </button>
          </Show>
        )}
      </Show>
    </div>
  );
}

interface ActiveMilestoneSectionProps {
  view: MilestoneGroupView;
  collapsed: boolean;
  selectedWorkId: string | null;
  now: number;
  onToggleCollapse: (milestoneId: string) => void;
  onSelect: (workId: string) => void;
  onRegisterEl: (workId: string, el: HTMLButtonElement | undefined) => void;
}

function ActiveMilestoneSection(props: ActiveMilestoneSectionProps) {
  const activeBackendsLabel = createMemo(() => {
    const list = props.view.activeBackends;
    if (list.length === 0) return '';
    return list.map(formatBackendDisplayName).join(' · ');
  });
  const isMultiRepo = createMemo(() => !props.view.milestone.projectKey || props.view.milestone.projectName === 'Multi-repo');

  return (
    <section class="work-group" aria-label={props.view.milestone.title}>
      <div class="work-milestone-head">
        <button
          type="button"
          class="work-milestone-toggle"
          aria-expanded={props.collapsed ? 'false' : 'true'}
          aria-label={`Toggle ${props.view.milestone.title}`}
          onClick={() => props.onToggleCollapse(props.view.milestone.id)}
        >
          <span
            class={['work-altitude-chevron', { 'is-open': !props.collapsed }]}
            aria-hidden="true"
          >
            <ChevronRightIcon size={13} />
          </span>
        </button>
        <button
          type="button"
          class="work-milestone-title-btn"
          data-work-id={props.view.milestone.id}
          onClick={() => props.onSelect(props.view.milestone.id)}
        >
          <span class="work-altitude-name" title={props.view.milestone.title}>
            {props.view.milestone.title}
          </span>
          <span class="work-altitude-rollup">
            {props.view.doneCount}/{props.view.totalCount}
          </span>
        </button>
        <Show when={activeBackendsLabel().length > 0}>
          <span class="work-altitude-backends">{activeBackendsLabel()}</span>
        </Show>
      </div>

      <Show when={!props.collapsed}>
        <div class="work-group-list">
          <For each={props.view.openTasks} keyed={(t) => t.id}>
            {(task) => (
              <WorkRow
                item={task()}
                nested
                selected={props.selectedWorkId === task().id}
                showProjectTag={isMultiRepo()}
                now={props.now}
                onSelect={props.onSelect}
                onRegisterEl={props.onRegisterEl}
              />
            )}
          </For>
        </div>
      </Show>
    </section>
  );
}

interface QuietMilestoneWhisperProps {
  view: MilestoneGroupView;
  expanded: boolean;
  selectedWorkId: string | null;
  now: number;
  onToggleExpand: (milestoneId: string) => void;
  onSelect: (workId: string) => void;
  onRegisterEl: (workId: string, el: HTMLButtonElement | undefined) => void;
}

function QuietMilestoneWhisper(props: QuietMilestoneWhisperProps) {
  const summarySuffix = createMemo(() => {
    const v = props.view;
    if (v.completed) return `${v.doneCount}/${v.totalCount} ✓`;
    if (v.totalCount === 0) return '0 tasks';
    return `${v.totalCount} ${v.totalCount === 1 ? 'task' : 'tasks'}`;
  });
  const isMultiRepo = createMemo(() => !props.view.milestone.projectKey || props.view.milestone.projectName === 'Multi-repo');

  return (
    <div class="work-quiet-milestone">
      <div class="work-quiet-milestone-row">
        <button
          type="button"
          class="work-milestone-whisper"
          aria-expanded={props.expanded ? 'true' : 'false'}
          onClick={() => props.onToggleExpand(props.view.milestone.id)}
        >
          <span
            class={['work-milestone-chevron', { 'is-open': props.expanded }]}
            aria-hidden="true"
          >
            <ChevronRightIcon size={12} />
          </span>
          <span class="work-quiet-milestone-title" title={props.view.milestone.title}>
            {props.view.milestone.title}
          </span>
          <span class="work-quiet-milestone-meta">· {summarySuffix()}</span>
        </button>
        <button
          type="button"
          class="work-quiet-milestone-open"
          aria-label={`Open ${props.view.milestone.title}`}
          onClick={() => props.onSelect(props.view.milestone.id)}
        >
          Details
        </button>
      </div>

      <Show when={props.expanded && props.view.allTasks.length > 0}>
        <div class="work-group-list">
          <For each={props.view.allTasks} keyed={(t) => t.id}>
            {(task) => (
              <WorkRow
                item={task()}
                nested
                selected={props.selectedWorkId === task().id}
                showProjectTag={isMultiRepo()}
                now={props.now}
                onSelect={props.onSelect}
                onRegisterEl={props.onRegisterEl}
              />
            )}
          </For>
        </div>
      </Show>
    </div>
  );
}

interface LooseTaskTreeProps {
  item: FlowWorkItem;
  selectedWorkId: string | null;
  showProjectTag: boolean;
  subProgress?: WorkSubItemProgress;
  milestoneExpanded: boolean;
  now: number;
  onSelect: (workId: string) => void;
  onToggleCompletedMilestone: (workId: string) => void;
  onRegisterEl: (workId: string, el: HTMLButtonElement | undefined) => void;
}

function LooseTaskTree(props: LooseTaskTreeProps) {
  const autoCollapsedCompleted = createMemo(() => Boolean(props.subProgress?.allDone));
  const visibleSubs = createMemo<FlowWorkItem[]>(() => {
    const p = props.subProgress;
    if (p?.allDone) {
      return props.milestoneExpanded ? p.rawSubItems : [];
    }
    return props.item.subItems;
  });

  return (
    <>
      <WorkRow
        item={props.item}
        nested={false}
        selected={props.selectedWorkId === props.item.id}
        showProjectTag={props.showProjectTag}
        subProgress={props.subProgress}
        now={props.now}
        onSelect={props.onSelect}
        onRegisterEl={props.onRegisterEl}
      />
      <Show when={autoCollapsedCompleted()}>
        <button
          type="button"
          class="work-milestone-whisper"
          aria-expanded={props.milestoneExpanded ? 'true' : 'false'}
          onClick={() => props.onToggleCompletedMilestone(props.item.id)}
        >
          <span
            class={['work-milestone-chevron', { 'is-open': props.milestoneExpanded }]}
            aria-hidden="true"
          >
            <ChevronRightIcon size={12} />
          </span>
          <span>
            {props.subProgress?.done}/{props.subProgress?.total} done
          </span>
        </button>
      </Show>
      <For each={visibleSubs()} keyed={(sub) => sub.id}>
        {(sub) => (
          <WorkRow
            item={sub()}
            nested
            selected={props.selectedWorkId === sub().id}
            showProjectTag={props.showProjectTag}
            now={props.now}
            onSelect={props.onSelect}
            onRegisterEl={props.onRegisterEl}
          />
        )}
      </For>
    </>
  );
}

export function WorkSurface(props: WorkSurfaceProps) {
  const ui = fromStore(workStore);
  const rowEls = new Map<string, HTMLButtonElement>();

  // Primitive string key prevents store `loading`/`workItems` updates from ever re-triggering fetches!
  // Fetches `/api/work?includeDone=1` on demand ONLY when the `Completed · N ▸` disclosure is expanded.
  const showDoneFetchKey = createMemo(() =>
    (ui().completedExpanded || ui().showDone) && props.connected ? `1:${props.snapshot?.generatedAt ?? 0}` : '',
  );
  createEffect(
    () => showDoneFetchKey(),
    (key) => {
      if (!key) return;
      void fetchWorkItems({ includeDone: true }).catch(() => {});
    },
  );

  const rawWorkItems = createMemo<FlowWorkItem[]>(() => {
    const st = ui();
    if ((st.completedExpanded || st.showDone) && st.workItems) return st.workItems;
    return props.snapshot?.workItems ?? st.workItems ?? [];
  });

  const sourceWorkItems = createMemo<FlowWorkItem[]>(() =>
    applyOptimisticWorkOverrides(rawWorkItems(), ui().optimisticOverrides),
  );

  // Auto-dismiss floating Undo toast after ~5s (timer cleanly disposed on toast change or unmount).
  createEffect(
    () => {
      const toast = ui().undoToast;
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

  const unlinkedSessions = createMemo<FlowUnlinkedSession[]>(() => {
    return props.snapshot?.unlinkedActiveSessions ?? ui().unlinkedActiveSessions ?? [];
  });

  const projection = createMemo(() =>
    buildMilestonesProjection(sourceWorkItems(), {
      selectedRepo: ui().selectedRepo,
      now: props.now,
    }),
  );

  const showRepoTagsOnLooseTasks = createMemo(
    () => !ui().selectedRepo && projection().distinctRepos.length > 1,
  );

  const visibleWorkIds = createMemo<string[]>(() => {
    const proj = projection();
    const st = ui();
    const ids: string[] = [];
    for (const m of proj.activeMilestones) {
      if (st.collapsedMilestones[m.milestone.id]) continue;
      for (const task of m.openTasks) ids.push(task.id);
    }
    for (const m of proj.quietMilestones) {
      if (!st.expandedCompletedMilestones[m.milestone.id]) continue;
      for (const task of m.allTasks) ids.push(task.id);
    }
    for (const task of proj.otherTasks) {
      ids.push(task.id);
      const prog = proj.subItemProgressById[task.id];
      const autoCollapsed = Boolean(prog?.allDone && !st.expandedCompletedMilestones[task.id]);
      if (!autoCollapsed) {
        const subs = prog?.allDone && st.expandedCompletedMilestones[task.id] ? prog.rawSubItems : task.subItems;
        for (const sub of subs) ids.push(sub.id);
      }
    }
    if (st.completedExpanded) {
      for (const doneTask of proj.completedTasks) ids.push(doneTask.id);
    }
    return ids;
  });

  const activeDetailItem = createMemo<FlowWorkItem | undefined>(() => {
    const openId = ui().openWorkId;
    if (!openId) return undefined;
    return findWorkItemById(sourceWorkItems(), openId);
  });

  // List-view errors/notices surface list-level (`null`), selected/visible item errors,
  // or failures targeting an unlisted item (e.g. failed unarchive after detail closed) so errors are never silent.
  const listError = createMemo<string | null>(() => {
    const st = ui();
    const listLevel = workErrorFor(st, null);
    if (listLevel) return listLevel;
    const sel = st.selectedWorkId;
    if (sel && visibleWorkIds().includes(sel)) {
      const selErr = workErrorFor(st, sel);
      if (selErr) return selErr;
    }
    if (st.error?.workId) {
      if (visibleWorkIds().includes(st.error.workId) || !findWorkItemById(sourceWorkItems(), st.error.workId)) {
        return st.error.message;
      }
    }
    return null;
  });

  const listStaleNotice = createMemo<string | null>(() => {
    const st = ui();
    const listLevel = workStaleNoticeFor(st, null);
    if (listLevel) return listLevel;
    const sel = st.selectedWorkId;
    if (sel && visibleWorkIds().includes(sel)) {
      const selNotice = workStaleNoticeFor(st, sel);
      if (selNotice) return selNotice;
    }
    if (st.staleNotice?.workId && !findWorkItemById(sourceWorkItems(), st.staleNotice.workId)) {
      return st.staleNotice.message;
    }
    return null;
  });

  const handlePromoteSession = async (session: FlowUnlinkedSession) => {
    if (!props.connected || ui().busyByWorkId[session.sessionId]) return;
    try {
      await promoteSessionToWork(session.sessionId, plainTitle(session.title), {
        spaceId: props.spaceId,
        operationId: makeWorkOperationId('work-promote'),
      });
    } catch {
      // Handled via scoped workStore error / staleNotice.
    }
  };

  // Full keyboard grammar for Milestones:
  // J/K over stable visible workIds (with DOM focus sync), Space Peek Proof, Enter open WorkDetail,
  // H snooze (repeat-guarded), C reveal Quick Capture, Esc unwind, ⌘Z Undo.
  onSettled(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      const target = e.target as HTMLElement | null;
      const inEditable = Boolean(target?.closest('input, textarea, select, [contenteditable]'));

      if ((e.metaKey || e.ctrlKey) && !e.shiftKey && !e.altKey && e.key.toLowerCase() === 'z') {
        if (!inEditable && props.connected && workStore.get().undoToast) {
          e.preventDefault();
          void undoLastWorkMutation().catch(() => {});
        }
        return;
      }

      if (e.metaKey || e.ctrlKey || e.altKey) return;

      if (e.key === 'Escape') {
        if (workStore.get().openWorkId !== null) {
          e.preventDefault();
          e.stopPropagation();
          closeWorkItemDetail();
          return;
        }
        return;
      }

      if (inEditable) return;
      if (workStore.get().openWorkId !== null) return;

      const key = e.key.toLowerCase();
      if (key === 'c') {
        e.preventDefault();
        setWorkCaptureOpen(true);
        return;
      }

      const ids = visibleWorkIds();
      if (ids.length === 0) return;

      if (key === 'j' || key === 'k') {
        e.preventDefault();
        const delta = key === 'j' ? 1 : -1;
        const nextId = stepWorkItemId(ids, workStore.get().selectedWorkId, delta);
        if (nextId) {
          selectWorkItem(nextId);
          const el = rowEls.get(nextId);
          el?.scrollIntoView({ block: 'nearest' });
          el?.focus({ preventScroll: true });
        }
        return;
      }

      const curId = workStore.get().selectedWorkId;
      if (!curId || !ids.includes(curId)) return;
      const curItem = findWorkItemById(sourceWorkItems(), curId);
      if (!curItem) return;

      if (e.key === 'Enter') {
        if (target?.tagName === 'BUTTON') {
          const focusedWorkId = target.getAttribute('data-work-id');
          if (focusedWorkId === curId || !focusedWorkId) return;
        }
        e.preventDefault();
        openWorkItemDetail(curItem.id);
        return;
      }

      if (e.key === ' ') {
        const proofRef = resolvePrimaryWorkProofRef(curItem);
        if (proofRef) {
          e.preventDefault();
          props.onPeekProof(proofRef);
        }
        return;
      }

      if (key === 'h') {
        if (e.repeat) return;
        if (
          !props.connected ||
          workStore.get().busyByWorkId[curItem.id] ||
          curItem.status === 'done' ||
          curItem.status === 'canceled'
        ) {
          return;
        }
        e.preventDefault();
        const isCurrentlySnoozed = curItem.snoozedUntil !== undefined && curItem.snoozedUntil > props.now;
        void updateWorkItem(
          curItem.id,
          {
            snooze: isCurrentlySnoozed ? false : { durationMs: DEFAULT_FLOW_SNOOZE_MS },
            expectedRevision: curItem.revision,
            operationId: makeWorkOperationId('work-snooze-key'),
          },
          { item: curItem },
        ).catch(() => {});
      }
    };

    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  });

  const registerRowEl = (workId: string, el: HTMLButtonElement | undefined) => {
    if (el) rowEls.set(workId, el);
    else rowEls.delete(workId);
  };

  const hasAnyVisibleContent = createMemo(() => {
    const p = projection();
    return (
      p.activeMilestones.length > 0 ||
      p.quietMilestones.length > 0 ||
      p.otherTasks.length > 0 ||
      p.completedCount > 0
    );
  });

  const hasMilestonesAbove = createMemo(
    () => projection().activeMilestones.length > 0 || projection().quietMilestones.length > 0,
  );

  return (
    <div class="work-surface" role="tabpanel" aria-label="Milestones">
      <Show
        when={ui().openWorkId === null}
        fallback={
          <Show
            when={activeDetailItem()}
            fallback={
              <div class="work-detail">
                <div class="work-detail-nav">
                  <button
                    type="button"
                    class="work-back-btn"
                    onClick={() => closeWorkItemDetail()}
                  >
                    <span>← Tasks</span>
                  </button>
                </div>
                <div class="flow-zero">
                  <h2 class="flow-zero-title">Task unavailable</h2>
                  <p class="flow-zero-sub">This item was archived or is no longer visible.</p>
                  <div class="flow-zero-actions">
                    <button
                      type="button"
                      class="flow-quiet-btn"
                      onClick={() => closeWorkItemDetail()}
                    >
                      Back to Tasks
                    </button>
                  </div>
                </div>
              </div>
            }
          >
            {(detailItem) => (
              <WorkDetail
                item={detailItem()}
                allWorkItems={sourceWorkItems()}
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
        }
      >
        <Show when={listStaleNotice()}>
          {(notice) => (
            <div class="flow-banner" role="status">
              <span>{notice()}</span>
              <button type="button" class="flow-quiet-btn" onClick={() => dismissWorkNotice()}>
                Dismiss
              </button>
            </div>
          )}
        </Show>

        <Show when={listError()}>
          {(err) => (
            <div class="flow-banner is-error" role="alert">
              <span>{err()}</span>
              <button type="button" class="flow-quiet-btn" onClick={() => dismissWorkNotice()}>
                Dismiss
              </button>
            </div>
          )}
        </Show>

        <Show
          when={hasAnyVisibleContent()}
          fallback={
            <div class="flow-zero">
              <h2 class="flow-zero-title">All clear</h2>
              <p class="flow-zero-sub">No active milestones or open tasks right now.</p>
              <div class="flow-zero-actions">
                <button
                  type="button"
                  class="flow-quiet-btn"
                  onClick={() => setWorkCaptureOpen(true)}
                >
                  New task or milestone
                </button>
              </div>
            </div>
          }
        >
          <div class="work-groups">
            {/* 1. Active Milestones at top level (progress + active backends + open tasks nested beneath) */}
            <For each={projection().activeMilestones} keyed={(m) => m.milestone.id}>
              {(m) => (
                <ActiveMilestoneSection
                  view={m()}
                  collapsed={Boolean(ui().collapsedMilestones[m().milestone.id])}
                  selectedWorkId={ui().selectedWorkId}
                  now={props.now}
                  onToggleCollapse={(id) => toggleActiveMilestoneCollapsed(id)}
                  onSelect={(wid) => openWorkItemDetail(wid)}
                  onRegisterEl={registerRowEl}
                />
              )}
            </For>

            {/* 2. Auto-collapsed Quiet Milestones (completed or untouched upcoming-only -> 1 whisper line) */}
            <Show when={projection().quietMilestones.length > 0}>
              <section class="work-quiet-milestones" aria-label="Collapsed milestones">
                <For each={projection().quietMilestones} keyed={(m) => m.milestone.id}>
                  {(m) => (
                    <QuietMilestoneWhisper
                      view={m()}
                      expanded={Boolean(ui().expandedCompletedMilestones[m().milestone.id])}
                      selectedWorkId={ui().selectedWorkId}
                      now={props.now}
                      onToggleExpand={(id) => toggleWorkCompletedMilestoneExpanded(id)}
                      onSelect={(wid) => openWorkItemDetail(wid)}
                      onRegisterEl={registerRowEl}
                    />
                  )}
                </For>
              </section>
            </Show>

            {/* 3. Loose non-milestone open tasks (`Other tasks`) */}
            <Show when={projection().otherTasks.length > 0}>
              <section class="work-group" aria-label="Other tasks">
                <Show when={hasMilestonesAbove()}>
                  <div class="work-group-head">
                    <h2 class="work-group-title">Other tasks</h2>
                    <span class="work-group-count">{projection().otherTasks.length}</span>
                  </div>
                </Show>
                <div class="work-group-list">
                  <For each={projection().otherTasks} keyed={(w) => w.id}>
                    {(item) => (
                      <LooseTaskTree
                        item={item()}
                        selectedWorkId={ui().selectedWorkId}
                        showProjectTag={showRepoTagsOnLooseTasks()}
                        subProgress={projection().subItemProgressById[item().id]}
                        milestoneExpanded={Boolean(ui().expandedCompletedMilestones[item().id])}
                        now={props.now}
                        onSelect={(wid) => openWorkItemDetail(wid)}
                        onToggleCompletedMilestone={(wid) => toggleWorkCompletedMilestoneExpanded(wid)}
                        onRegisterEl={registerRowEl}
                      />
                    )}
                  </For>
                </div>
              </section>
            </Show>
          </div>
        </Show>

        {/* 4. Quiet bottom disclosure row: `Completed · N ▸` (fetches `/api/work?includeDone=1` on demand) */}
        <section class="work-band work-completed-band" aria-label="Completed tasks">
          <button
            type="button"
            class={['work-disclosure-row', { 'is-open': ui().completedExpanded }]}
            aria-expanded={ui().completedExpanded ? 'true' : 'false'}
            onClick={() => toggleWorkCompletedExpanded()}
          >
            <span class={['work-milestone-chevron', { 'is-open': ui().completedExpanded }]} aria-hidden="true">
              <ChevronRightIcon size={12} />
            </span>
            <span class="work-disclosure-label">
              {projection().completedCount > 0
                ? `Completed · ${projection().completedCount}`
                : 'Completed'}
            </span>
          </button>

          <Show when={ui().completedExpanded}>
            <Show
              when={projection().completedTasks.length > 0}
              fallback={
                <p class="work-disclosure-empty">
                  {ui().loading ? 'Loading completed tasks…' : 'No completed tasks yet.'}
                </p>
              }
            >
              <div class="work-group-list">
                <For each={projection().completedTasks} keyed={(w) => w.id}>
                  {(item) => (
                    <WorkRow
                      item={item()}
                      nested={false}
                      selected={ui().selectedWorkId === item().id}
                      showProjectTag={showRepoTagsOnLooseTasks()}
                      now={props.now}
                      onSelect={(wid) => openWorkItemDetail(wid)}
                      onRegisterEl={registerRowEl}
                    />
                  )}
                </For>
              </div>
            </Show>
          </Show>
        </section>

        {/* 5. Collapsed `Other active sessions (N) ▸` footer */}
        <Show when={unlinkedSessions().length > 0}>
          <section class="work-band" aria-label="Other active sessions">
            <button
              type="button"
              class={['work-disclosure-row', { 'is-open': ui().unlinkedExpanded }]}
              aria-expanded={ui().unlinkedExpanded ? 'true' : 'false'}
              onClick={() => toggleWorkUnlinkedExpanded()}
            >
              <span class={['work-milestone-chevron', { 'is-open': ui().unlinkedExpanded }]} aria-hidden="true">
                <ChevronRightIcon size={12} />
              </span>
              <span class="work-disclosure-label">
                Other active sessions · {unlinkedSessions().length}
              </span>
            </button>

            <Show when={ui().unlinkedExpanded}>
              <div class="work-group-list">
                <For each={unlinkedSessions()} keyed={(s) => s.sessionId}>
                  {(session) => {
                    const promoting = createMemo(() => Boolean(ui().busyByWorkId[session().sessionId]));
                    return (
                      <div class="work-unlinked-row">
                        <div class="work-unlinked-main">
                          <span class="work-row-title" title={plainTitle(session().title)}>
                            {plainTitle(session().title)}
                          </span>
                          <span class="work-unlinked-meta">
                            {session().projectName} · {ago(session().lastActivity, props.now)}
                          </span>
                        </div>
                        <div class="work-unlinked-actions">
                          <button
                            type="button"
                            class="flow-quiet-btn"
                            disabled={promoting() || !props.connected}
                            onClick={() => void handlePromoteSession(session())}
                          >
                            {promoting() ? 'Promoting…' : 'Promote to Task'}
                          </button>
                          <button
                            type="button"
                            class="flow-quiet-btn"
                            onClick={() => props.onOpenThread(session().sessionId)}
                          >
                            Open
                          </button>
                        </div>
                      </div>
                    );
                  }}
                </For>
              </div>
            </Show>
          </section>
        </Show>
      </Show>

      {/* Whisper-quiet floating Undo toast for 0ms optimistic Work mutations */}
      <Show when={ui().undoToast}>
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
    </div>
  );
}
