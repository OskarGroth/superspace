// Calm Linear-Clarity Work View inside Adaptive Flow (`Focus | Work`).
// Solid 2 component backed by plain-TS `workStore` + host-derived `FlowSnapshot`.
//
// Invariants:
// - Never destructures props; never writes reactive state in memos, effect compute fns, or body.
// - Inline controls strictly limited to `Status | Project` grouping + quiet `Show done` + 1-line Quick Capture.
//   (Zero `Stack | Feed` toggle, zero Display Options popover, zero trailing mutating row buttons.)
// - Rows are calm, borderless, monochrome (`min-height: 44px`), showing status glyph, crisp title,
//   muted project tag (only when grouped by Status), and at most ONE quiet trailing signal.
// - Quietly running items collapse into "Running in background (N)" by default.
// - Unlinked active sessions collapse into "Other active sessions (N)" with 1-click Promote to Work + Open.
// - Full keyboard grammar: J/K over stable visible workIds with focus sync, Space Peek Proof,
//   Enter open WorkDetail, H snooze (repeat-guarded), Esc unwind (preserves Quick Capture draft).

import { createEffect, createMemo, createSignal, For, onSettled, Show } from 'solid-js';
import type {
  FlowProofRef,
  FlowSnapshot,
  FlowUnlinkedSession,
  FlowWorkItem,
  SessionSummary,
} from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { requestIds } from '../api.ts';
import { ago, plainTitle } from '../format.ts';
import { DEFAULT_FLOW_SNOOZE_MS } from '../state/flow.ts';
import { resolveConfiguredPermissionMode } from '../state/permissionPrefs.ts';
import {
  applyOptimisticWorkOverrides,
  closeWorkItemDetail,
  createWorkItem,
  dismissWorkNotice,
  dismissWorkUndoToast,
  fetchWorkItems,
  findWorkItemById,
  flattenVisibleWorkIds,
  formatBackendDisplayName,
  formatWorkLivePresence,
  groupWorkItems,
  isNeedsYouWorkItem,
  isStuckWorkItem,
  makeWorkOperationId,
  openWorkItemDetail,
  promoteSessionToWork,
  resolvePrimaryWorkProofRef,
  selectWorkItem,
  setWorkGroupBy,
  stepWorkItemId,
  toggleWorkCompletedMilestoneExpanded,
  toggleWorkProjectCollapsed,
  toggleWorkRunningExpanded,
  toggleWorkShowDone,
  toggleWorkUnlinkedExpanded,
  trailingWorkSignal,
  undoLastWorkMutation,
  updateWorkItem,
  workErrorFor,
  workStaleNoticeFor,
  workStore,
  type WorkSubItemProgress,
} from '../state/work.ts';
import { ChevronRightIcon, PlusIcon } from './icons.tsx';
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
  const signal = createMemo(() => trailingWorkSignal(props.item, props.now));
  const glyphState = createMemo(() => {
    if (isNeedsYouWorkItem(props.item)) return 'needs_you';
    if (props.item.snoozedUntil !== undefined && props.item.snoozedUntil > props.now) return 'snoozed';
    if (isStuckWorkItem(props.item, props.now)) return 'stuck';
    return props.item.derivedState;
  });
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
          class={['work-glyph', `is-${glyphState()}`]}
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
            <Show when={props.showProjectTag && Boolean(props.item.projectName)}>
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
              title={sig().label}
            >
              {sig().label}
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

interface WorkItemTreeProps {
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

function WorkItemTree(props: WorkItemTreeProps) {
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

  const [captureTitle, setCaptureTitle] = createSignal('');
  const [runAsGoalInWorktree, setRunAsGoalInWorktree] = createSignal(false);
  const [selectedFolder, setSelectedFolder] = createSignal('');
  const [captureBusy, setCaptureBusy] = createSignal(false);
  const [captureError, setCaptureError] = createSignal<string | null>(null);

  let captureInputEl: HTMLInputElement | undefined;
  let captureIdFor = requestIds();
  const rowEls = new Map<string, HTMLButtonElement>();

  // Warm host-configured default permission mode on mount so Quick Capture Goal launches never
  // fall back to an unhydrated client default.
  onSettled(() => {
    if (props.connected) {
      void resolveConfiguredPermissionMode();
    }
  });

  // Primitive string key prevents store `loading`/`workItems` updates from ever re-triggering fetches!
  const showDoneFetchKey = createMemo(() =>
    ui().showDone && props.connected ? `1:${props.snapshot?.generatedAt ?? 0}` : '',
  );
  createEffect(
    () => showDoneFetchKey(),
    (key) => {
      if (!key) return;
      void fetchWorkItems({ includeDone: true }).catch(() => {});
    },
  );

  // Known project folders derived from sessions for 1-step "Run as Goal in worktree".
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
    const picked = selectedFolder().trim();
    if (picked) return picked;
    return projectFolders()[0]?.path;
  });

  const rawWorkItems = createMemo<FlowWorkItem[]>(() => {
    const st = ui();
    if (st.showDone && st.workItems) return st.workItems;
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

  const grouped = createMemo(() =>
    groupWorkItems(sourceWorkItems(), {
      groupBy: ui().groupBy,
      showDone: ui().showDone,
      collapseRunning: true,
      now: props.now,
    }),
  );

  const visibleWorkIds = createMemo(() =>
    flattenVisibleWorkIds(grouped().groups, grouped().runningItems, ui().runningExpanded, {
      collapsedProjects: ui().collapsedProjects,
      expandedCompletedMilestones: ui().expandedCompletedMilestones,
      subItemProgressById: grouped().subItemProgressById,
    }),
  );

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

  const handleQuickCaptureSubmit = async (e: SubmitEvent) => {
    e.preventDefault();
    const title = captureTitle().trim();
    if (!title || captureBusy() || !props.connected) return;
    setCaptureBusy(true);
    setCaptureError(null);
    const wantsGoal = runAsGoalInWorktree();
    const cwd = effectiveCaptureCwd();
    // Key idempotency strictly on user intent (NEVER on transient permissionMode hydration) so
    // retries after a dropped POST response always reuse the exact same operationId!
    const payloadKey = {
      spaceId: props.spaceId,
      title,
      wantsGoal,
      cwd: cwd ?? null,
    };
    const operationId = captureIdFor(payloadKey);
    const permissionMode = wantsGoal ? await resolveConfiguredPermissionMode() : undefined;
    try {
      await createWorkItem({
        title,
        spaceId: props.spaceId,
        ...(cwd ? { cwd } : {}),
        ...(wantsGoal
          ? {
              createWorktree: true,
              startGoal: {
                objective: title,
                createWorktree: true,
                ...(permissionMode !== undefined ? { permissionMode } : {}),
                ...(cwd ? { cwd } : {}),
              },
            }
          : {}),
        operationId,
      });
      setCaptureTitle('');
      setRunAsGoalInWorktree(false);
      captureIdFor = requestIds();
    } catch (err) {
      setCaptureError(err instanceof Error ? err.message : 'Could not add work item.');
    } finally {
      setCaptureBusy(false);
    }
  };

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

  // Full keyboard grammar for Flow › Work:
  // J/K over stable visible workIds (with DOM focus sync), Space Peek Proof, Enter open WorkDetail,
  // H snooze (repeat-guarded), Esc unwind.
  onSettled(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      const target = e.target as HTMLElement | null;
      const inEditable = Boolean(target?.closest('input, textarea, select, [contenteditable]'));

      // ⌘Z / Ctrl+Z triggers 1-click Undo for the active Work toast when not editing text.
      if ((e.metaKey || e.ctrlKey) && !e.shiftKey && !e.altKey && e.key.toLowerCase() === 'z') {
        if (!inEditable && props.connected && workStore.get().undoToast) {
          e.preventDefault();
          void undoLastWorkMutation().catch(() => {});
        }
        return;
      }

      if (e.metaKey || e.ctrlKey || e.altKey) return;

      if (e.key === 'Escape') {
        if (inEditable && target === captureInputEl) {
          e.preventDefault();
          e.stopPropagation();
          captureInputEl?.blur();
          return;
        }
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
      // Guard against dispatching Space/Enter/H onto a hidden, filtered, or collapsed work item.
      if (!curId || !ids.includes(curId)) return;
      const curItem = findWorkItemById(sourceWorkItems(), curId);
      if (!curItem) return;

      if (e.key === 'Enter') {
        if (target?.tagName === 'BUTTON') {
          const focusedWorkId = target.getAttribute('data-work-id');
          // If focus is already on the selected row button, let native click open it once;
          // if focus is on another control (e.g. Show done toggle), let that control handle Enter.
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

  return (
    <div class="work-surface" role="tabpanel" aria-label="Work ledger">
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
                    <span>← Work</span>
                  </button>
                </div>
                <div class="flow-zero">
                  <h2 class="flow-zero-title">Work item unavailable</h2>
                  <p class="flow-zero-sub">This item was archived or is no longer visible.</p>
                  <div class="flow-zero-actions">
                    <button
                      type="button"
                      class="flow-quiet-btn"
                      onClick={() => closeWorkItemDetail()}
                    >
                      Back to Work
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
        {/* Clean Inline Controls: Status | Project + quiet Show done (NO Display Options popover, NO Stack|Feed) */}
        <div class="work-controls">
          <div class="flow-segmented work-group-seg" role="group" aria-label="Group work by">
            <button
              type="button"
              class={['flow-seg-btn', { 'is-active': ui().groupBy === 'status' }]}
              aria-pressed={ui().groupBy === 'status' ? 'true' : 'false'}
              onClick={() => setWorkGroupBy('status')}
            >
              Status
            </button>
            <button
              type="button"
              class={['flow-seg-btn', { 'is-active': ui().groupBy === 'project' }]}
              aria-pressed={ui().groupBy === 'project' ? 'true' : 'false'}
              onClick={() => setWorkGroupBy('project')}
            >
              Project
            </button>
          </div>

          <button
            type="button"
            class={['work-done-toggle', { 'is-active': ui().showDone }]}
            aria-pressed={ui().showDone ? 'true' : 'false'}
            onClick={() => toggleWorkShowDone()}
          >
            Show done
          </button>
        </div>

        {/* 1-Line Quick Capture (+ Add work… with optional "Run as Goal in worktree") */}
        <form class="work-capture" onSubmit={(e) => void handleQuickCaptureSubmit(e)}>
          <div class="work-capture-line">
            <span class="work-capture-plus" aria-hidden="true">
              <PlusIcon size={15} />
            </span>
            <input
              ref={(el) => (captureInputEl = el)}
              type="text"
              class="work-capture-input"
              name="quick-work-title"
              placeholder="Add work…"
              aria-label="Add work"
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
                  e.currentTarget.blur();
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
                  : runAsGoalInWorktree()
                    ? 'Run'
                    : 'Add'}
              </button>
            </Show>
          </div>

          <div class="work-capture-options">
            <label class="work-capture-check">
              <input
                type="checkbox"
                checked={runAsGoalInWorktree()}
                disabled={captureBusy()}
                onChange={(e) => setRunAsGoalInWorktree(e.currentTarget.checked)}
              />
              <span>Run as Goal in worktree</span>
            </label>

            <Show when={runAsGoalInWorktree() && projectFolders().length > 1}>
              <select
                class="work-capture-folder"
                aria-label="Project folder"
                value={effectiveCaptureCwd() ?? ''}
                disabled={captureBusy()}
                onChange={(e) => setSelectedFolder(e.currentTarget.value)}
              >
                <For each={projectFolders()}>
                  {(folder) => <option value={folder.path}>{folder.name}</option>}
                </For>
              </select>
            </Show>
          </div>
        </form>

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

        {/* Primary Grouped Work List */}
        <Show
          when={grouped().groups.length > 0 || grouped().runningCount > 0}
          fallback={
            <div class="flow-zero">
              <h2 class="flow-zero-title">All clear</h2>
              <p class="flow-zero-sub">
                {ui().showDone
                  ? 'No work items yet. Capture one above or promote an active session below.'
                  : 'No open work items right now.'}
              </p>
            </div>
          }
        >
          <div class="work-groups">
            <For each={grouped().groups} keyed={(g) => g.key}>
              {(group) => {
                const altitude = createMemo(() => group().projectAltitude);
                const isProjectCollapsed = createMemo(() => {
                  const alt = altitude();
                  if (!alt) return false;
                  const key = alt.projectKey ?? alt.projectName;
                  return Boolean(ui().collapsedProjects[key] || ui().collapsedProjects[alt.projectName]);
                });
                const activeBackendsLabel = createMemo(() => {
                  const alt = altitude();
                  if (!alt || alt.activeBackends.length === 0) return '';
                  return alt.activeBackends.map(formatBackendDisplayName).join(' · ');
                });
                return (
                  <section class="work-group" aria-label={group().label}>
                    <Show
                      when={altitude()}
                      fallback={
                        <div class="work-group-head">
                          <span
                            class={[
                              group().tone === 'amber'
                                ? 'flow-runtime-dot'
                                : group().tone === 'coral'
                                  ? 'flow-stuck-dot'
                                  : 'flow-monochrome-dot',
                            ]}
                            aria-hidden="true"
                          />
                          <h2 class="work-group-title">{group().label}</h2>
                          <span class="work-group-count">{group().items.length}</span>
                        </div>
                      }
                    >
                      {(alt) => (
                        <button
                          type="button"
                          class={['work-altitude-head', { 'is-collapsed': isProjectCollapsed() }]}
                          aria-expanded={isProjectCollapsed() ? 'false' : 'true'}
                          onClick={() => toggleWorkProjectCollapsed(alt().projectKey ?? alt().projectName)}
                        >
                          <span class="work-altitude-left">
                            <span
                              class={['work-altitude-chevron', { 'is-open': !isProjectCollapsed() }]}
                              aria-hidden="true"
                            >
                              <ChevronRightIcon size={13} />
                            </span>
                            <span class="work-altitude-name">{alt().projectName}</span>
                            <Show when={alt().totalCount > 0}>
                              <span class="work-altitude-rollup">
                                {alt().doneCount}/{alt().totalCount}
                              </span>
                            </Show>
                          </span>
                          <span class="work-altitude-right">
                            <Show when={activeBackendsLabel().length > 0}>
                              <span class="work-altitude-backends">{activeBackendsLabel()}</span>
                            </Show>
                            <Show when={alt().needsYouCount > 0}>
                              <span class="work-altitude-needs">
                                {alt().needsYouCount} needs you
                              </span>
                            </Show>
                            <Show when={alt().stuckCount > 0}>
                              <span class="work-altitude-stuck">
                                {alt().stuckCount} stuck
                              </span>
                            </Show>
                          </span>
                        </button>
                      )}
                    </Show>
                    <Show when={!isProjectCollapsed()}>
                      <div class="work-group-list">
                        <For each={group().items} keyed={(w) => w.id}>
                          {(item) => (
                            <WorkItemTree
                              item={item()}
                              selectedWorkId={ui().selectedWorkId}
                              showProjectTag={ui().groupBy === 'status'}
                              subProgress={grouped().subItemProgressById[item().id]}
                              milestoneExpanded={Boolean(ui().expandedCompletedMilestones[item().id])}
                              now={props.now}
                              onSelect={(wid) => openWorkItemDetail(wid)}
                              onToggleCompletedMilestone={(wid) => toggleWorkCompletedMilestoneExpanded(wid)}
                              onRegisterEl={registerRowEl}
                            />
                          )}
                        </For>
                      </div>
                    </Show>
                  </section>
                );
              }}
            </For>
          </div>
        </Show>

        {/* Collapsed "Running in background (N)" Expandable Band */}
        <Show when={grouped().runningCount > 0}>
          <section class="work-band" aria-label="Running in background">
            <button
              type="button"
              class={['work-band-toggle', { 'is-open': ui().runningExpanded }]}
              aria-expanded={ui().runningExpanded ? 'true' : 'false'}
              onClick={() => toggleWorkRunningExpanded()}
            >
              <span class="work-band-left">
                <span class="flow-working-dot" aria-hidden="true" />
                <span class="work-band-label">
                  Running in background ({grouped().runningCount})
                </span>
              </span>
              <span class={['work-band-chevron', { 'is-open': ui().runningExpanded }]} aria-hidden="true">
                <ChevronRightIcon size={14} />
              </span>
            </button>

            <Show when={ui().runningExpanded}>
              <div class="work-group-list work-band-list">
                <For each={grouped().runningItems} keyed={(w) => w.id}>
                  {(item) => (
                    <WorkItemTree
                      item={item()}
                      selectedWorkId={ui().selectedWorkId}
                      showProjectTag={ui().groupBy === 'status'}
                      subProgress={grouped().subItemProgressById[item().id]}
                      milestoneExpanded={Boolean(ui().expandedCompletedMilestones[item().id])}
                      now={props.now}
                      onSelect={(wid) => openWorkItemDetail(wid)}
                      onToggleCompletedMilestone={(wid) => toggleWorkCompletedMilestoneExpanded(wid)}
                      onRegisterEl={registerRowEl}
                    />
                  )}
                </For>
              </div>
            </Show>
          </section>
        </Show>

        {/* Collapsed "Other active sessions (N)" Expandable Footer */}
        <Show when={unlinkedSessions().length > 0}>
          <section class="work-band" aria-label="Other active sessions">
            <button
              type="button"
              class={['work-band-toggle', { 'is-open': ui().unlinkedExpanded }]}
              aria-expanded={ui().unlinkedExpanded ? 'true' : 'false'}
              onClick={() => toggleWorkUnlinkedExpanded()}
            >
              <span class="work-band-left">
                <span class="flow-monochrome-dot" aria-hidden="true" />
                <span class="work-band-label">
                  Other active sessions ({unlinkedSessions().length})
                </span>
              </span>
              <span class={['work-band-chevron', { 'is-open': ui().unlinkedExpanded }]} aria-hidden="true">
                <ChevronRightIcon size={14} />
              </span>
            </button>

            <Show when={ui().unlinkedExpanded}>
              <div class="work-group-list work-band-list">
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
                            {promoting() ? 'Promoting…' : 'Promote to Work'}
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
