// Unit tests for Wave 2A-Web: Solid 2 Web Flow `Focus | Work`, Work Ledger store & API actions,
// Proof-First WorkDetail action availability, 409 stale-revision auto-refresh,
// legacy `mission` layout migration, and MissionBoard / GoalStrip subtraction guardrails.

import { existsSync, readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { createEffect, createMemo, createRoot, createSignal, flush } from '@solidjs/signals';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { FlowSnapshot, FlowWorkItem, SessionSummary, WorkItem, WorkspaceSpec } from '../shared/types.ts';
import { closeFlow, flowStore, initialFlowState } from '../web/src/state/flow.ts';
import { pair } from '../web/src/state/key.ts';
import {
  defaultPermissionModeStore,
  getHydratedDefaultPermissionMode,
  hydrateDefaultPermissionMode,
  resetDefaultPermissionModeHydration,
  resolveConfiguredPermissionMode,
} from '../web/src/state/permissionPrefs.ts';
import {
  applyOptimisticWorkOverrides,
  archiveWorkItem,
  buildMilestonesProjection,
  buildNowProjection,
  calmWorkRowGlyphTone,
  calmWorkRowMicroVerb,
  collapseRunningWork,
  computeWorkSubItemProgress,
  createWorkItem,
  cycleWorkSelectedRepo,
  dismissWorkUndoToast,
  fetchWorkItems,
  findWorkItemById,
  flattenVisibleWorkIds,
  formatWorkLivePresence,
  getWorkDetailActions,
  groupWorkItems,
  initialWorkState,
  invalidateWorkHostContext,
  isNeedsYouWorkItem,
  isStuckWorkItem,
  launchGoalOnWorkItem,
  openWorkItemDetail,
  promoteSessionToWork,
  resolveLiveWorkItemsForView,
  resolvePrimaryWorkProofRef,
  resolveSelectedWorkId,
  resolveUnlandedWorktreeTargets,
  setWorkCaptureOpen,
  setWorkCompletedExpanded,
  setWorkShowDone,
  stepWorkItemId,
  toggleWorkCompletedMilestoneExpanded,
  toggleWorkProjectCollapsed,
  trailingWorkSignal,
  undoLastWorkMutation,
  updateWorkItem,
  workErrorFor,
  workStaleNoticeFor,
  workStore,
} from '../web/src/state/work.ts';
import {
  isLegacyMissionSlot,
  migrateLegacyMissionSlots,
  stripLegacyMissionSlots,
} from '../web/src/construct/layoutEngine.ts';

function makeWork(overrides: Partial<FlowWorkItem> & { id: string }): FlowWorkItem {
  return {
    spaceId: overrides.spaceId ?? 'main',
    kind: overrides.kind ?? 'task',
    projectName: overrides.projectName ?? 'Superspace',
    title: overrides.title ?? `Work ${overrides.id}`,
    status: overrides.status ?? 'pending',
    derivedState: overrides.derivedState ?? (overrides.status === 'done' ? 'done' : overrides.status ?? 'pending'),
    needsYouCount: overrides.needsYouCount ?? 0,
    working: overrides.working ?? false,
    proofs: overrides.proofs ?? [],
    dependsOn: overrides.dependsOn ?? [],
    revision: overrides.revision ?? 1,
    createdAt: overrides.createdAt ?? 1000,
    updatedAt: overrides.updatedAt ?? 2000,
    subItems: overrides.subItems ?? [],
    links: overrides.links ?? [],
    ...overrides,
  };
}

function makeRawWorkItem(overrides: Partial<WorkItem> & { id: string }): WorkItem {
  return {
    spaceId: 'main',
    title: `Work ${overrides.id}`,
    status: 'pending',
    dependsOn: [],
    revision: 1,
    createdAt: 1000,
    updatedAt: 2000,
    ...overrides,
  };
}

function makeFlowSnap(workItems: FlowWorkItem[] = []): FlowSnapshot {
  return {
    generatedAt: Date.now(),
    decisions: [],
    snoozed: [],
    streams: [],
    outcomes: [],
    workingCount: 0,
    needsYouCount: 0,
    openDecisionCount: 0,
    workItems,
    unlinkedActiveSessions: [],
    runningWorkCount: workItems.filter((w) => w.working).length,
  };
}

function installPairingKey(): string {
  const store = new Map<string, string>();
  vi.stubGlobal('localStorage', {
    getItem: (k: string) => store.get(k) ?? null,
    setItem: (k: string, v: string) => store.set(k, v),
    removeItem: (k: string) => store.delete(k),
    clear: () => store.clear(),
  });
  const fakeKey = 'c'.repeat(64);
  expect(pair(fakeKey)).toBe(true);
  return fakeKey;
}

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  closeFlow();
  flowStore.set(initialFlowState());
  workStore.set(initialWorkState());
  resetDefaultPermissionModeHydration();
  defaultPermissionModeStore.set('super');
});

describe('Work grouping & collapsed running background band', () => {
  it('separates quietly running work items into the collapsed running band while keeping needs-you items visible', () => {
    const needsYou = makeWork({
      id: 'w-needs',
      status: 'active',
      derivedState: 'needs_you',
      working: true,
      needsYouCount: 1,
    });
    const runningQuiet = makeWork({
      id: 'w-run',
      status: 'active',
      derivedState: 'working',
      working: true,
      needsYouCount: 0,
    });
    const reviewItem = makeWork({
      id: 'w-rev',
      status: 'review',
      derivedState: 'review',
      verified: true,
    });

    const collapsed = collapseRunningWork([needsYou, runningQuiet, reviewItem]);
    expect(collapsed.running.map((w) => w.id)).toEqual(['w-run']);
    expect(collapsed.runningCount).toBe(1);
    expect(collapsed.main.map((w) => w.id)).toEqual(['w-needs', 'w-rev']);
  });

  it('groups by status in priority order, hides done/canceled unless showDone=true, and groups by project alphabetically', () => {
    const items = [
      makeWork({ id: 'w-done', projectName: 'Alpha', status: 'done', derivedState: 'done' }),
      makeWork({ id: 'w-pending', projectName: 'Beta', status: 'pending', derivedState: 'pending' }),
      makeWork({ id: 'w-blocked', projectName: 'Alpha', status: 'blocked', derivedState: 'blocked' }),
      makeWork({ id: 'w-review', projectName: 'Beta', status: 'review', derivedState: 'review', verified: true }),
      makeWork({
        id: 'w-needs',
        projectName: 'Gamma',
        status: 'active',
        derivedState: 'needs_you',
        needsYouCount: 2,
      }),
      makeWork({ id: 'w-running', projectName: 'Alpha', status: 'active', derivedState: 'working', working: true }),
      makeWork({
        id: 'w-parent',
        projectName: 'Alpha',
        status: 'active',
        derivedState: 'active',
        subItems: [
          makeWork({ id: 'w-sub-open', parentId: 'w-parent', status: 'pending', derivedState: 'pending' }),
          makeWork({ id: 'w-sub-done', parentId: 'w-parent', status: 'done', derivedState: 'done' }),
        ],
      }),
    ];

    const byStatusOpen = groupWorkItems(items, { groupBy: 'status', showDone: false });
    expect(byStatusOpen.groups.map((g) => g.label)).toEqual([
      'Needs you',
      'Stuck',
      'Ready to review',
      'In progress',
      'Up next',
    ]);
    expect(byStatusOpen.groups.find((g) => g.key === 'status:stuck')?.tone).toBe('coral');
    expect(byStatusOpen.runningItems.map((w) => w.id)).toEqual(['w-running']);
    expect(byStatusOpen.runningCount).toBe(1);
    const parentInProgress = byStatusOpen.groups.find((g) => g.key === 'status:active')?.items[0];
    expect(parentInProgress?.subItems.map((s) => s.id)).toEqual(['w-sub-open']);

    const byStatusWithDone = groupWorkItems(items, { groupBy: 'status', showDone: true });
    expect(byStatusWithDone.groups.map((g) => g.label)).toContain('Done');
    const parentWithDone = byStatusWithDone.groups.find((g) => g.key === 'status:active')?.items[0];
    expect(parentWithDone?.subItems.map((s) => s.id)).toEqual(['w-sub-open', 'w-sub-done']);

    const byProject = groupWorkItems(items, { groupBy: 'project', showDone: false });
    expect(byProject.groups.map((g) => g.label)).toEqual(['Alpha', 'Beta', 'Gamma']);
    expect(byProject.groups.find((g) => g.label === 'Gamma')?.tone).toBe('amber');
    expect(byProject.groups.find((g) => g.label === 'Alpha')?.tone).toBe('coral');
    expect(byProject.groups.find((g) => g.label === 'Beta')?.tone).toBe('neutral');
  });

  it('steps J/K over stable workIds including nested sub-items and respects runningExpanded visibility', () => {
    const parent = makeWork({
      id: 'w-1',
      status: 'review',
      derivedState: 'review',
      subItems: [makeWork({ id: 'w-1-a', parentId: 'w-1', status: 'pending', derivedState: 'pending' })],
    });
    const running = makeWork({ id: 'w-run', status: 'active', derivedState: 'working', working: true });
    const grouped = groupWorkItems([parent, running], { groupBy: 'status', showDone: false });

    const collapsedIds = flattenVisibleWorkIds(grouped.groups, grouped.runningItems, false);
    expect(collapsedIds).toEqual(['w-1', 'w-1-a']);

    const expandedIds = flattenVisibleWorkIds(grouped.groups, grouped.runningItems, true);
    expect(expandedIds).toEqual(['w-1', 'w-1-a', 'w-run']);

    expect(stepWorkItemId(expandedIds, null, 1)).toBe('w-1');
    expect(stepWorkItemId(expandedIds, 'w-1', 1)).toBe('w-1-a');
    expect(stepWorkItemId(expandedIds, 'w-1-a', 1)).toBe('w-run');
    expect(stepWorkItemId(expandedIds, 'w-run', 1)).toBe('w-run');
    expect(stepWorkItemId(expandedIds, 'w-run', -1)).toBe('w-1-a');
    expect(stepWorkItemId(expandedIds, 'w-1', -1)).toBe('w-1');

    expect(resolveSelectedWorkId('w-1-a', expandedIds)).toBe('w-1-a');
    expect(resolveSelectedWorkId('w-gone', expandedIds)).toBe('w-1');
    expect(findWorkItemById([parent, running], 'w-1-a')?.id).toBe('w-1-a');
  });

  it('derives at most one quiet trailing monochrome/semantic signal per row', () => {
    const now = 10_000;
    expect(trailingWorkSignal(makeWork({ id: 'a', derivedState: 'needs_you', needsYouCount: 1 }), now)).toEqual({
      label: 'Waiting',
      tone: 'amber',
    });
    expect(trailingWorkSignal(makeWork({ id: 'b', goalStatus: 'verifying' }), now)).toEqual({
      label: 'Checking',
      tone: 'muted',
    });
    expect(trailingWorkSignal(makeWork({ id: 'c', verified: true }), now)).toEqual({
      label: 'Verified',
      tone: 'verified',
    });
    expect(
      trailingWorkSignal(
        makeWork({
          id: 'd',
          proofs: [
            { kind: 'uncommittedChanges', label: 'Changes', sessionId: 's1' },
            { kind: 'preview', label: 'localhost:3000', port: 3000 },
          ],
        }),
        now,
      ),
    ).toEqual({ label: '2 proofs', tone: 'muted' });
    expect(trailingWorkSignal(makeWork({ id: 'e', status: 'pending', derivedState: 'pending' }), now)).toBeNull();
  });
});

describe('WorkDetail proof resolution & action availability', () => {
  it('computes exact mutating action availability across review, worktree, blocked, exhausted, and done states', () => {
    const now = 50_000;

    // Ready worktree item with no open goal: can Land to Branch, Run as Goal, Mark Done, Snooze, Archive
    const readyWt = makeWork({
      id: 'w-wt',
      status: 'review',
      derivedState: 'review',
      hasUnlandedWorktree: true,
      sessionId: 'sess-wt',
      working: false,
      goalId: 'g-1',
      goalStatus: 'met',
      verified: true,
    });
    expect(getWorkDetailActions(readyWt, now)).toEqual({
      canLandToBranch: true,
      canRunAsGoal: true,
      canRunAsGoalInWorktree: true,
      canStartGoalOnThread: false,
      goalLaunchMode: 'worktree',
      canMarkDone: true,
      canReopen: false,
      canSnooze: true,
      canUnsnooze: false,
      canArchive: true,
      canResumeGoal: false,
      canContinueGoal5: false,
      canOpenThread: true,
      showBlockersSection: false,
    });

    // While actively working, Land to Branch is disabled and Run as Goal is suppressed while Goal is open
    const workingWt = makeWork({
      id: 'w-working',
      status: 'active',
      derivedState: 'working',
      hasUnlandedWorktree: true,
      sessionId: 'sess-w',
      working: true,
      goalId: 'g-2',
      goalStatus: 'active',
    });
    const workingActs = getWorkDetailActions(workingWt, now);
    expect(workingActs.canLandToBranch).toBe(false);
    expect(workingActs.canRunAsGoal).toBe(false);

    // Exhausted Goal work item surfaces Blockers section with Continue +5 + Open Thread (no Resume)
    const exhausted = makeWork({
      id: 'w-exh',
      status: 'blocked',
      derivedState: 'blocked',
      sessionId: 'sess-exh',
      goalId: 'g-exh',
      goalStatus: 'exhausted',
      snoozedUntil: now + 60_000,
    });
    const exhActs = getWorkDetailActions(exhausted, now);
    expect(exhActs.showBlockersSection).toBe(true);
    expect(exhActs.canContinueGoal5).toBe(true);
    expect(exhActs.canResumeGoal).toBe(false);
    expect(exhActs.canUnsnooze).toBe(true);
    expect(exhActs.canSnooze).toBe(false);

    // Done item offers Reopen + Archive, never Mark Done or Run as Goal
    const done = makeWork({ id: 'w-done', status: 'done', derivedState: 'done' });
    const doneActs = getWorkDetailActions(done, now);
    expect(doneActs.canReopen).toBe(true);
    expect(doneActs.canMarkDone).toBe(false);
    expect(doneActs.canRunAsGoal).toBe(false);
    expect(doneActs.canArchive).toBe(true);
  });

  it('resolves primary proof ref for Space Peek Proof from explicit proof, proofs array, or session diffs', () => {
    const withArtifact = makeWork({
      id: 'w-art',
      sessionId: 's1',
      proofs: [{ kind: 'artifact', label: 'Comparison', artifactId: 'art-1', artifactKind: 'visual' }],
    });
    expect(resolvePrimaryWorkProofRef(withArtifact)).toEqual({
      kind: 'artifact',
      label: 'Comparison',
      sessionId: 's1',
      artifactId: 'art-1',
      artifactKind: 'visual',
    });

    const withSessionOnly = makeWork({ id: 'w-sess', sessionId: 's2' });
    expect(resolvePrimaryWorkProofRef(withSessionOnly)).toEqual({
      kind: 'diffs',
      label: 'Changes',
      sessionId: 's2',
    });
  });
});

describe('Work API payloads (expectedRevision + operationId) & 409 stale-revision auto-refresh', () => {
  it('sends expectedRevision, operationId, and pairing key across create/update/promote/goal/archive endpoints', async () => {
    const fakeKey = installPairingKey();
    const calls: Array<{ url: string; method: string; body: unknown; keyHeader: string | null }> = [];

    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input);
        const method = init?.method ?? 'GET';
        const headers = new Headers(init?.headers);
        const body = init?.body ? JSON.parse(String(init.body)) : undefined;
        calls.push({ url, method, body, keyHeader: headers.get('x-superspace-key') });

        if (url === '/api/flow') {
          return new Response(JSON.stringify(makeFlowSnap()), {
            status: 200,
            headers: { 'Content-Type': 'application/json' },
          });
        }
        if (url.startsWith('/api/work?')) {
          return new Response(
            JSON.stringify({
              generatedAt: 3000,
              workItems: [makeWork({ id: 'w-done-1', status: 'done', derivedState: 'done' })],
              items: [makeWork({ id: 'w-done-1', status: 'done', derivedState: 'done' })],
              unlinkedActiveSessions: [],
              runningWorkCount: 0,
            }),
            { status: 200, headers: { 'Content-Type': 'application/json' } },
          );
        }
        if (url === '/api/work' && method === 'POST') {
          return new Response(JSON.stringify({ workItem: makeRawWorkItem({ id: 'w-new', title: body.title }), replayed: false }), {
            status: 200,
            headers: { 'Content-Type': 'application/json' },
          });
        }
        if (url.endsWith('/goal') && method === 'POST') {
          return new Response(
            JSON.stringify({
              workItem: makeRawWorkItem({ id: 'w-new', status: 'active', revision: 2 }),
              goal: { id: 'g-new', sessionId: 's-new' },
              sessionId: 's-new',
            }),
            { status: 200, headers: { 'Content-Type': 'application/json' } },
          );
        }
        return new Response(
          JSON.stringify({ workItem: makeRawWorkItem({ id: 'w-new', revision: 3 }), replayed: false }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }),
    );

    const fetched = await fetchWorkItems({ includeDone: true });
    expect(fetched.workItems).toHaveLength(1);
    expect(calls[0]?.url).toBe('/api/work?includeDone=1');

    await createWorkItem({
      title: 'Ship Wave 2A',
      spaceId: 'main',
      createWorktree: true,
      startGoal: { objective: 'Ship Wave 2A', createWorktree: true },
      operationId: 'op-create-1',
    });
    const createCall = calls.find((c) => c.url === '/api/work' && c.method === 'POST')!;
    expect(createCall.keyHeader).toBe(fakeKey);
    expect(createCall.body).toMatchObject({
      title: 'Ship Wave 2A',
      spaceId: 'main',
      createWorktree: true,
      operationId: 'op-create-1',
    });

    await updateWorkItem('w-new', {
      status: 'done',
      expectedRevision: 2,
      operationId: 'op-patch-1',
    });
    const patchCall = calls.find((c) => c.url === '/api/work/w-new' && c.method === 'PATCH')!;
    expect(patchCall.keyHeader).toBe(fakeKey);
    expect(patchCall.body).toEqual({
      status: 'done',
      expectedRevision: 2,
      operationId: 'op-patch-1',
    });

    await promoteSessionToWork('sess-unlinked-1', 'My thread', { operationId: 'op-promote-1' });
    const promoteCall = calls.find((c) => c.url === '/api/work/sess-unlinked-1/promote-session')!;
    expect(promoteCall.keyHeader).toBe(fakeKey);
    expect(promoteCall.body).toEqual({
      title: 'My thread',
      operationId: 'op-promote-1',
    });

    await launchGoalOnWorkItem('w-new', {
      objective: 'Verify tests',
      createWorktree: true,
      clientId: 'cid-goal-1',
    });
    const goalCall = calls.find((c) => c.url === '/api/work/w-new/goal')!;
    expect(goalCall.keyHeader).toBe(fakeKey);
    expect(goalCall.body).toEqual({
      objective: 'Verify tests',
      createWorktree: true,
      clientId: 'cid-goal-1',
    });

    openWorkItemDetail('w-new');
    await archiveWorkItem('w-new', 3, 'op-archive-1');
    const archiveCall = calls.find((c) => c.url === '/api/work/w-new/archive')!;
    expect(archiveCall.keyHeader).toBe(fakeKey);
    expect(archiveCall.body).toEqual({
      expectedRevision: 3,
      operationId: 'op-archive-1',
    });
    expect(workStore.get().openWorkId).toBeNull();
  });

  it('automatically refreshes /api/flow and /api/work on HTTP 409 stale revision', async () => {
    installPairingKey();
    const urls: string[] = [];

    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input);
        const method = init?.method ?? 'GET';
        urls.push(`${method} ${url}`);
        if (method === 'PATCH' && url === '/api/work/w-stale') {
          return new Response(JSON.stringify({ error: 'Work item revision conflict (expected 1, current 2)' }), {
            status: 409,
            headers: { 'Content-Type': 'application/json' },
          });
        }
        if (url === '/api/flow') {
          return new Response(
            JSON.stringify(makeFlowSnap([makeWork({ id: 'w-stale', revision: 2, status: 'review', derivedState: 'review' })])),
            { status: 200, headers: { 'Content-Type': 'application/json' } },
          );
        }
        return new Response(
          JSON.stringify({
            generatedAt: 5000,
            workItems: [makeWork({ id: 'w-stale', revision: 2, status: 'review', derivedState: 'review' })],
            items: [makeWork({ id: 'w-stale', revision: 2, status: 'review', derivedState: 'review' })],
            unlinkedActiveSessions: [],
            runningWorkCount: 0,
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }),
    );

    setWorkShowDone(true);
    await Promise.resolve();
    urls.length = 0;

    await expect(
      updateWorkItem('w-stale', { status: 'done', expectedRevision: 1, operationId: 'op-stale' }),
    ).rejects.toThrow(/revision conflict/i);

    expect(urls).toContain('GET /api/flow');
    expect(urls).toContain('GET /api/work?includeDone=1');
    expect(workStaleNoticeFor(workStore.get(), 'w-stale')).toMatch(/refreshed/i);
    expect(workStaleNoticeFor(workStore.get(), 'w-other')).toBeNull();
    expect(workStore.get().workItems?.[0]?.revision).toBe(2);
    expect(flowStore.get().snapshot?.workItems?.[0]?.revision).toBe(2);
  });
});

describe('Blind Codex Astra audit regressions (#1–#17)', () => {
  it('#1: Show done primitive fetch key triggers exactly once and NEVER loops when fetchWorkItems mutates workStore', async () => {
    let fetchCount = 0;
    vi.stubGlobal(
      'fetch',
      vi.fn(async () => {
        fetchCount += 1;
        return new Response(
          JSON.stringify({
            generatedAt: 9000,
            workItems: [makeWork({ id: 'w-done', status: 'done', derivedState: 'done' })],
            items: [makeWork({ id: 'w-done', status: 'done', derivedState: 'done' })],
            unlinkedActiveSessions: [],
            runningWorkCount: 0,
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }),
    );

    let dispose!: () => void;
    let unsub!: () => void;
    createRoot((d) => {
      dispose = d;
      const [box, setBox] = createSignal({ value: workStore.get() });
      unsub = workStore.subscribe(() => setBox({ value: workStore.get() }));
      const ui = () => box().value;
      const showDoneFetchKey = createMemo(() => (ui().showDone ? '1:9000' : ''));
      createEffect(
        () => showDoneFetchKey(),
        (key) => {
          if (!key) return;
          void fetchWorkItems({ includeDone: true });
        },
      );
    });

    flush();
    expect(fetchCount).toBe(0);

    setWorkShowDone(true);
    flush();
    // Allow fetch promise + store updates (`loading: true` -> `workItems` + `loading: false`) to settle.
    await new Promise((r) => setTimeout(r, 20));
    flush();
    await new Promise((r) => setTimeout(r, 20));
    flush();

    expect(fetchCount).toBe(1);
    expect(workStore.get().workItems?.[0]?.id).toBe('w-done');
    unsub();
    dispose();
  });

  it('#2 & #9: scopes errors per workId and surfaces real domain 409 error text instead of masking behind generic refresh notice', async () => {
    installPairingKey();
    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input);
        const method = init?.method ?? 'GET';
        if (method === 'POST' && url === '/api/work/w-a/goal') {
          return new Response(
            JSON.stringify({ error: 'This work item already has an open Goal. Stop it before starting a new one.' }),
            { status: 409, headers: { 'Content-Type': 'application/json' } },
          );
        }
        return new Response(JSON.stringify(makeFlowSnap()), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        });
      }),
    );

    await expect(launchGoalOnWorkItem('w-a', { createWorktree: true })).rejects.toThrow(/already has an open Goal/i);

    // Real 409 message surfaces strictly on item A, never on item B, and never masked as staleNotice!
    expect(workErrorFor(workStore.get(), 'w-a')).toContain('already has an open Goal');
    expect(workErrorFor(workStore.get(), 'w-b')).toBeNull();
    expect(workStaleNoticeFor(workStore.get(), 'w-a')).toBeNull();
  });

  it('#3: promotes open children of completed or archived parents to top-level visibility when showDone=false', () => {
    const completedParent = makeWork({
      id: 'w-parent-done',
      status: 'done',
      derivedState: 'done',
      subItems: [
        makeWork({ id: 'w-child-open', parentId: 'w-parent-done', status: 'active', derivedState: 'active' }),
        makeWork({ id: 'w-child-done', parentId: 'w-parent-done', status: 'done', derivedState: 'done' }),
      ],
    });
    const archivedParent = makeWork({
      id: 'w-parent-arch',
      status: 'active',
      derivedState: 'active',
      archivedAt: 1234,
      subItems: [
        makeWork({ id: 'w-child-blocked', parentId: 'w-parent-arch', status: 'blocked', derivedState: 'blocked' }),
      ],
    });

    const grouped = groupWorkItems([completedParent, archivedParent], {
      groupBy: 'status',
      showDone: false,
    });

    const allVisibleIds = grouped.groups.flatMap((g) => g.items.map((w) => w.id));
    expect(allVisibleIds).toEqual(['w-child-blocked', 'w-child-open']);
    expect(allVisibleIds).not.toContain('w-parent-done');
    expect(allVisibleIds).not.toContain('w-child-done');
    expect(allVisibleIds).not.toContain('w-parent-arch');
  });

  it('#4: forwards configured default permissionMode (e.g. plan) once host-hydrated on Quick Capture & WorkDetail Goal launches', async () => {
    installPairingKey();
    hydrateDefaultPermissionMode('plan');

    const sentBodies: Array<{ url: string; body: unknown }> = [];
    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input);
        const method = init?.method ?? 'GET';
        if (method === 'POST') {
          sentBodies.push({ url, body: init?.body ? JSON.parse(String(init.body)) : undefined });
        }
        if (url === '/api/flow') {
          return new Response(JSON.stringify(makeFlowSnap()), {
            status: 200,
            headers: { 'Content-Type': 'application/json' },
          });
        }
        if (url === '/api/work') {
          return new Response(JSON.stringify({ workItem: makeRawWorkItem({ id: 'w-plan' }) }), {
            status: 200,
            headers: { 'Content-Type': 'application/json' },
          });
        }
        return new Response(
          JSON.stringify({
            workItem: makeRawWorkItem({ id: 'w-plan' }),
            goal: { id: 'g-plan', sessionId: 's-plan' },
            sessionId: 's-plan',
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }),
    );

    await createWorkItem({
      title: 'Safe plan launch',
      createWorktree: true,
      startGoal: { objective: 'Safe plan launch', createWorktree: true },
      operationId: 'op-plan-1',
    });
    expect(sentBodies[0]).toEqual({
      url: '/api/work',
      body: {
        title: 'Safe plan launch',
        createWorktree: true,
        startGoal: {
          objective: 'Safe plan launch',
          createWorktree: true,
          permissionMode: 'plan',
        },
        operationId: 'op-plan-1',
      },
    });

    await launchGoalOnWorkItem('w-plan', { createWorktree: true, clientId: 'cid-plan-1' });
    expect(sentBodies[1]).toEqual({
      url: '/api/work/w-plan/goal',
      body: {
        createWorktree: true,
        permissionMode: 'plan',
        clientId: 'cid-plan-1',
      },
    });
  });

  it('#9 & #11: offers Start Goal (not worktree) on delegated items and targets actual unlanded worktree session(s)', () => {
    const promotedWork = makeWork({
      id: 'w-promoted',
      status: 'active',
      derivedState: 'active',
      sessionId: 'sess-promoted',
      delegateThread: 'sess-promoted',
    });
    const promotedActs = getWorkDetailActions(promotedWork);
    expect(promotedActs.canRunAsGoal).toBe(true);
    expect(promotedActs.canRunAsGoalInWorktree).toBe(false);
    expect(promotedActs.canStartGoalOnThread).toBe(true);
    expect(promotedActs.goalLaunchMode).toBe('existing_thread');

    // Primary session is in main checkout, while a worker session owns the unlanded builder worktree.
    const multiWtWork = makeWork({
      id: 'w-multi-wt',
      status: 'review',
      derivedState: 'review',
      hasUnlandedWorktree: true,
      sessionId: 'sess-root-main',
      delegateThread: 'sess-root-main',
      worktreePath: '/repo/.superspace/worktrees/wt-b',
      links: [
        { workId: 'w-multi-wt', kind: 'thread', target: 'sess-root-main', role: 'builder', createdBy: 'oskar', createdAt: 1 },
        { workId: 'w-multi-wt', kind: 'worktree', target: '/repo/.superspace/worktrees/wt-a', role: 'outcome', version: 'abc123', createdBy: 'oskar', createdAt: 1 },
        { workId: 'w-multi-wt', kind: 'worktree', target: '/repo/.superspace/worktrees/wt-b', role: 'builder', createdBy: 'oskar', createdAt: 2 },
        { workId: 'w-multi-wt', kind: 'worktree', target: '/repo/.superspace/worktrees/wt-c', role: 'builder', createdBy: 'oskar', createdAt: 3 },
      ],
    });

    const mkSess = (id: string, cwd: string, parent?: string, status: SessionSummary['status'] = 'idle'): SessionSummary => ({
      id,
      project: { key: '/repo', name: 'Repo', path: '/repo' },
      cwd,
      title: `Session ${id}`,
      lastActivity: 1000,
      size: 10,
      status,
      ...(parent ? { parent } : {}),
    });

    const sessions = new Map<string, SessionSummary>([
      ['sess-root-main', mkSess('sess-root-main', '/repo')],
      ['sess-wt-a', mkSess('sess-wt-a', '/repo/.superspace/worktrees/wt-a', 'sess-root-main')],
      ['sess-wt-b', mkSess('sess-wt-b', '/repo/.superspace/worktrees/wt-b', 'sess-root-main')],
      ['sess-wt-c', mkSess('sess-wt-c', '/repo/.superspace/worktrees/wt-c', 'sess-root-main')],
    ]);

    const targets = resolveUnlandedWorktreeTargets(multiWtWork, sessions);
    // Excludes landed wt-a and main checkout sess-root-main; returns the actual unlanded builder sessions!
    expect(targets.map((t) => t.sessionId)).toEqual(['sess-wt-b', 'sess-wt-c']);
    expect(getWorkDetailActions(multiWtWork, 5000, sessions).canLandToBranch).toBe(true);
  });

  it('#14: monotonic fetchWorkSeq discards out-of-order older GET /api/work responses', async () => {
    let resolveReq1!: (res: Response) => void;
    let resolveReq2!: (res: Response) => void;
    let reqIdx = 0;

    vi.stubGlobal(
      'fetch',
      vi.fn(() => {
        reqIdx += 1;
        if (reqIdx === 1) {
          return new Promise<Response>((resolve) => {
            resolveReq1 = resolve;
          });
        }
        return new Promise<Response>((resolve) => {
          resolveReq2 = resolve;
        });
      }),
    );

    const p1 = fetchWorkItems({ includeDone: true });
    const p2 = fetchWorkItems({ includeDone: true });

    // Newer request #2 resolves FIRST with revision 3
    resolveReq2(
      new Response(
        JSON.stringify({
          generatedAt: 3000,
          workItems: [makeWork({ id: 'w-seq', revision: 3, title: 'Rev 3' })],
          items: [makeWork({ id: 'w-seq', revision: 3, title: 'Rev 3' })],
          unlinkedActiveSessions: [],
          runningWorkCount: 0,
        }),
        { status: 200, headers: { 'Content-Type': 'application/json' } },
      ),
    );
    await p2;
    expect(workStore.get().workItems?.[0]?.revision).toBe(3);

    // Older request #1 resolves LATE with stale revision 2 -> MUST BE DISCARDED!
    resolveReq1(
      new Response(
        JSON.stringify({
          generatedAt: 2000,
          workItems: [makeWork({ id: 'w-seq', revision: 2, title: 'Stale Rev 2' })],
          items: [makeWork({ id: 'w-seq', revision: 2, title: 'Stale Rev 2' })],
          unlinkedActiveSessions: [],
          runningWorkCount: 0,
        }),
        { status: 200, headers: { 'Content-Type': 'application/json' } },
      ),
    );
    await p1;
    expect(workStore.get().workItems?.[0]?.revision).toBe(3);
    expect(workStore.get().workItems?.[0]?.title).toBe('Rev 3');
  });

  it('#5, #6, #7, #8, #10, #12, #13, #15, #16, #17: static guardrails across Construct, WorkSurface, WorkDetail, SummonBar, and CSS', () => {
    const constructTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/Construct.tsx', import.meta.url)), 'utf8');
    const workSurfaceTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/WorkSurface.tsx', import.meta.url)), 'utf8');
    const workDetailTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/WorkDetail.tsx', import.meta.url)), 'utf8');
    const summonBarTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/SummonBar.tsx', import.meta.url)), 'utf8');
    const flowCss = readFileSync(fileURLToPath(new URL('../web/src/construct/flowSurface.css', import.meta.url)), 'utf8');

    // #6: Read-safe local migration (no unsolicited background /api/workspace/mutate inside loadWorkspace)
    expect(constructTsx).not.toMatch(/migrated\.hadMissionSlot[\s\S]{0,300}\/api\/workspace\/mutate/);
    // #7: Construct Escape preserves Quick Capture input drafts when inInput is true
    expect(constructTsx).toMatch(/if\s*\(inInput\)[\s\S]{0,120}\.blur\(\)/);

    // #1: WorkSurface uses primitive memo key for Show done fetch
    expect(workSurfaceTsx).toContain('showDoneFetchKey');
    // #8: WorkSurface syncs focus on J/K, ignores e.repeat on H, verifies ids.includes(curId)
    expect(workSurfaceTsx).toContain('el?.focus({ preventScroll: true })');
    expect(workSurfaceTsx).toContain('if (e.repeat) return;');
    expect(workSurfaceTsx).toContain('!ids.includes(curId)');

    // #5: WorkDetail 650ms double-click latch on Continue +5
    expect(workDetailTsx).toContain('goalExtendCooldown');
    expect(workDetailTsx).toContain('goalActionInFlight');
    expect(workDetailTsx).toContain('650');
    // #9: WorkDetail offers Start Goal for delegated work items
    expect(workDetailTsx).toContain("'Start Goal'");
    // #10: WorkDetail clears stale preview & refetches on 409
    expect(workDetailTsx).toContain('err instanceof ApiError && err.status === 409');
    expect(workDetailTsx).toContain('setLandPreview(undefined)');
    // #12: WorkDetail omits truncated description/verification on Goal launch
    expect(workDetailTsx).not.toContain('verification: it.description');
    // #13: WorkDetail guards onBack() after archive on active item id
    expect(workDetailTsx).toMatch(/props\.item\.id === targetWorkId[\s\S]{0,60}props\.onBack\(\)/);

    // #15: SummonBar filters legacy mission artifacts and offers Flow · Work
    expect(summonBarTsx).toContain("art.kind === 'mission'");
    expect(summonBarTsx).toContain("openFlow('work')");

    // #16: Mobile 44px touch targets for checkbox & folder select + project tag truncation
    expect(flowCss).toMatch(/\.work-capture-check,[\s\S]{0,80}\.work-capture-folder,[\s\S]{0,120}min-height:\s*44px/);
    expect(flowCss).toMatch(/\.work-row-project\s*\{[^}]*max-width:\s*110px[^}]*text-overflow:\s*ellipsis/s);

    // #17: 1-dot calm color budget — right-side `.work-row-signal` stays neutral muted (NO colored right-side text!)
    expect(flowCss).not.toContain('.work-row-signal.is-amber');
    expect(flowCss).not.toContain('.work-row-signal.is-coral');
    expect(flowCss).not.toContain('.work-row-signal.is-verified');
    expect(flowCss).toContain('.work-glyph.is-tone-amber');
    expect(flowCss).toContain('.work-glyph.is-tone-coral');
    expect(flowCss).toContain('.work-glyph.is-tone-emerald_ring');
    expect(flowCss).toContain(":root[data-theme='light'] .work-altitude-needs");
    expect(flowCss).toContain(":root:not([data-theme='dark']) .work-altitude-needs");
    expect(flowCss).toContain('#9a4b00');
  });
});

describe('Pass-2 Blind Codex Astra P1 edge cases (#1–#5)', () => {
  const mkSess = (
    id: string,
    cwd: string,
    parent?: string,
    status: SessionSummary['status'] = 'idle',
  ): SessionSummary => ({
    id,
    project: { key: '/repo', name: 'Repo', path: '/repo' },
    cwd,
    title: `Session ${id}`,
    lastActivity: 1000,
    size: 10,
    status,
    ...(parent ? { parent } : {}),
  });

  it('Pass-2 #1: omits permissionMode before host hydration (never silently sends super) and hydrates host plan via /api/options', async () => {
    installPairingKey();
    resetDefaultPermissionModeHydration();
    // Even if local store has default 'super', unhydrated launches MUST NOT send permissionMode: 'super'!
    expect(defaultPermissionModeStore.get()).toBe('super');
    expect(getHydratedDefaultPermissionMode()).toBeUndefined();

    const sent: Array<{ url: string; body: Record<string, unknown> }> = [];
    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input);
        const method = init?.method ?? 'GET';
        if (url === '/api/options') {
          return new Response(
            JSON.stringify({
              folders: [],
              models: [],
              commands: [],
              profiles: [],
              defaultPermissionMode: 'plan',
            }),
            { status: 200, headers: { 'Content-Type': 'application/json' } },
          );
        }
        if (method === 'POST') {
          sent.push({ url, body: init?.body ? (JSON.parse(String(init.body)) as Record<string, unknown>) : {} });
        }
        if (url === '/api/flow') {
          return new Response(JSON.stringify(makeFlowSnap()), {
            status: 200,
            headers: { 'Content-Type': 'application/json' },
          });
        }
        if (url === '/api/work') {
          return new Response(JSON.stringify({ workItem: makeRawWorkItem({ id: 'w-unhyd' }) }), {
            status: 200,
            headers: { 'Content-Type': 'application/json' },
          });
        }
        return new Response(
          JSON.stringify({
            workItem: makeRawWorkItem({ id: 'w-unhyd' }),
            goal: { id: 'g-1', sessionId: 's-1' },
            sessionId: 's-1',
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }),
    );

    // 1. Before hydration: permissionMode MUST be omitted!
    await createWorkItem({
      title: 'Unhydrated quick capture',
      createWorktree: true,
      startGoal: { objective: 'Unhydrated quick capture', createWorktree: true },
      operationId: 'op-unhyd-1',
    });
    expect((sent[0]?.body.startGoal as Record<string, unknown>)?.permissionMode).toBeUndefined();

    await launchGoalOnWorkItem('w-unhyd', { createWorktree: true, clientId: 'cid-unhyd-1' });
    expect(sent[1]?.body.permissionMode).toBeUndefined();

    // 2. resolveConfiguredPermissionMode fetches /api/options and hydrates host 'plan'
    const resolved = await resolveConfiguredPermissionMode();
    expect(resolved).toBe('plan');
    expect(getHydratedDefaultPermissionMode()).toBe('plan');

    await launchGoalOnWorkItem('w-unhyd', { createWorktree: true, clientId: 'cid-hyd-2' });
    expect(sent[2]?.body.permissionMode).toBe('plan');
  });

  it('Pass-2 #2: WorkDetail omits sessionId when launching Start Goal on a delegated thread so host resolves active segment', () => {
    const workDetailTsx = readFileSync(
      fileURLToPath(new URL('../web/src/construct/WorkDetail.tsx', import.meta.url)),
      'utf8',
    );
    expect(workDetailTsx).toContain('...(!it.delegateThread && it.sessionId ? { sessionId: it.sessionId } : {})');
    expect(workDetailTsx).not.toContain('const existingSid = it.sessionId ?? it.delegateThread');
  });

  it('Pass-2 #3: resolveUnlandedWorktreeTargets excludes (and does not recurse through) sessions owned by unrelated work items', () => {
    const workA = makeWork({
      id: 'w-a',
      status: 'review',
      derivedState: 'review',
      hasUnlandedWorktree: true,
      sessionId: 'sess-root',
      delegateThread: 'sess-root',
      links: [
        { workId: 'w-a', kind: 'thread', target: 'sess-root', role: 'builder', createdBy: 'oskar', createdAt: 1 },
      ],
    });
    const workB = makeWork({
      id: 'w-b',
      status: 'active',
      derivedState: 'active',
      hasUnlandedWorktree: true,
      sessionId: 'sess-b-child',
      delegateThread: 'sess-b-child',
      worktreePath: '/repo/.superspace/worktrees/wt-b',
      links: [
        { workId: 'w-b', kind: 'thread', target: 'sess-b-child', role: 'builder', createdBy: 'oskar', createdAt: 2 },
        { workId: 'w-b', kind: 'worktree', target: '/repo/.superspace/worktrees/wt-b', role: 'builder', createdBy: 'oskar', createdAt: 2 },
      ],
    });

    const sessions = new Map<string, SessionSummary>([
      ['sess-root', mkSess('sess-root', '/repo')],
      // Direct child of sess-root, but explicitly owned by unrelated workB!
      ['sess-b-child', mkSess('sess-b-child', '/repo/.superspace/worktrees/wt-b', 'sess-root')],
      // Grandchild under sess-b-child (must NOT be reached by recursing through workB's session!)
      ['sess-b-grandchild', mkSess('sess-b-grandchild', '/repo/.superspace/worktrees/wt-b-sub', 'sess-b-child')],
    ]);

    const targetsA = resolveUnlandedWorktreeTargets(workA, sessions, [workA, workB]);
    expect(targetsA).toEqual([]);
    expect(getWorkDetailActions(workA, 5000, sessions, [workA, workB]).canLandToBranch).toBe(false);

    // Work B still resolves its own builder worktree + its own unowned grandchild cleanly
    const targetsB = resolveUnlandedWorktreeTargets(workB, sessions, [workA, workB]);
    expect(targetsB.map((t) => t.sessionId)).toEqual(['sess-b-child', 'sess-b-grandchild']);
  });

  it('Pass-2 #4: keeps a previously-landed builder worktree selectable when HEAD advances (hasUnlandedWorktree=true) and never falls back to main checkout', () => {
    const work = makeWork({
      id: 'w-reland',
      status: 'review',
      derivedState: 'review',
      hasUnlandedWorktree: true,
      sessionId: 'sess-main',
      delegateThread: 'sess-main',
      worktreePath: '/repo/.superspace/worktrees/wt-1',
      links: [
        { workId: 'w-reland', kind: 'thread', target: 'sess-main', role: 'builder', createdBy: 'oskar', createdAt: 1 },
        { workId: 'w-reland', kind: 'worktree', target: '/repo/.superspace/worktrees/wt-1', role: 'builder', createdBy: 'oskar', createdAt: 1 },
        // Historical landing receipt from an earlier commit (HEAD has since advanced!)
        { workId: 'w-reland', kind: 'worktree', target: '/repo/.superspace/worktrees/wt-1', role: 'outcome', version: 'deadbeef0001', createdBy: 'oskar', createdAt: 2 },
      ],
    });

    const sessions = new Map<string, SessionSummary>([
      ['sess-main', mkSess('sess-main', '/repo')],
      ['sess-wt-1', mkSess('sess-wt-1', '/repo/.superspace/worktrees/wt-1', 'sess-main')],
    ]);

    const targets = resolveUnlandedWorktreeTargets(work, sessions, [work]);
    expect(targets).toHaveLength(1);
    expect(targets[0]?.sessionId).toBe('sess-wt-1');
    expect(targets[0]?.worktreePath).toBe('/repo/.superspace/worktrees/wt-1');
    expect(targets[0]?.previouslyLanded).toBe(true);
    // Main checkout session must NEVER be returned as the landing target!
    expect(targets.some((t) => t.sessionId === 'sess-main')).toBe(false);
  });

  it('Pass-2 #5: WorkDetail binds landPreview to targetSessionId, posts only to bound target, and invalidates on status transition', () => {
    const workDetailTsx = readFileSync(
      fileURLToPath(new URL('../web/src/construct/WorkDetail.tsx', import.meta.url)),
      'utf8',
    );
    expect(workDetailTsx).toContain('interface BoundLandPreview');
    expect(workDetailTsx).toContain('const sid = bound.targetSessionId;');
    expect(workDetailTsx).toContain('landPreviewValidityKey');
    expect(workDetailTsx).toContain('if (!readyLandTargets().some((t) => t.sessionId === sid))');

    // Verify reactive invalidation logic with real @solidjs/signals when previewed worker A starts working
    let invalidations = 0;
    let dispose!: () => void;
    let setReadyIds!: (next: string[]) => void;
    let readBound!: () => { workId: string; targetSessionId: string } | undefined;
    createRoot((d) => {
      dispose = d;
      const [readyIds, _setReadyIds] = createSignal<string[]>(['sess-worker-a', 'sess-worker-b']);
      const [bound, setBound] = createSignal<{ workId: string; targetSessionId: string } | undefined>({
        workId: 'w-1',
        targetSessionId: 'sess-worker-a',
      });
      setReadyIds = _setReadyIds;
      readBound = bound;
      const validityKey = createMemo(() => {
        const b = bound();
        if (!b) return '';
        return readyIds().includes(b.targetSessionId) ? `ok:${b.targetSessionId}` : `invalid:${b.targetSessionId}`;
      });
      createEffect(
        () => validityKey(),
        (key) => {
          if (!key.startsWith('invalid:')) return;
          invalidations += 1;
          setBound(undefined);
        },
      );
    });

    flush();
    expect(invalidations).toBe(0);
    expect(readBound()?.targetSessionId).toBe('sess-worker-a');

    // Worker A transitions to 'working' -> drops out of readyIds while Worker B remains ready!
    setReadyIds(['sess-worker-b']);
    flush();

    expect(invalidations).toBe(1);
    expect(readBound()).toBeUndefined();
    dispose();
  });

  it('Pass-3 #1: resolveConfiguredPermissionMode always fetches fresh /api/options (never serves stale cached super after cross-device change to plan)', async () => {
    resetDefaultPermissionModeHydration();
    let hostMode: 'super' | 'plan' = 'super';
    let optionsCalls = 0;

    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL) => {
        expect(String(input)).toBe('/api/options');
        optionsCalls += 1;
        return new Response(JSON.stringify({ defaultPermissionMode: hostMode }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        });
      }),
    );

    expect(await resolveConfiguredPermissionMode()).toBe('super');
    expect(optionsCalls).toBe(1);

    // Another device updates host default to 'plan' -> next resolve MUST fetch fresh 'plan'!
    hostMode = 'plan';
    expect(await resolveConfiguredPermissionMode()).toBe('plan');
    expect(optionsCalls).toBe(2);
    expect(getHydratedDefaultPermissionMode()).toBe('plan');

    // If /api/options fails on a subsequent launch, returns undefined (never stale cached value).
    vi.stubGlobal('fetch', vi.fn(async () => new Response('{}', { status: 503 })));
    expect(await resolveConfiguredPermissionMode()).toBeUndefined();
  });

  it('Pass-3 #2: Quick Capture idempotency key excludes permissionMode so retries reuse the exact same operationId', () => {
    const flowSurfaceTsx = readFileSync(
      fileURLToPath(new URL('../web/src/construct/FlowSurface.tsx', import.meta.url)),
      'utf8',
    );
    const keyBlock = flowSurfaceTsx.match(/const payloadKey\s*=\s*\{[\s\S]*?\};/);
    expect(keyBlock).not.toBeNull();
    expect(keyBlock![0]).not.toContain('permissionMode');
    expect(keyBlock![0]).toContain('title');
    expect(keyBlock![0]).toContain('wantsGoal');
  });

  it('Pass-3 #3: resolveUnlandedWorktreeTargets never synthesizes a fallback target for a missing or archived primary session', () => {
    const work = makeWork({
      id: 'w-missing-sess',
      status: 'review',
      derivedState: 'review',
      hasUnlandedWorktree: true,
      sessionId: 'sess-gone',
      worktreePath: '/repo/.superspace/worktrees/wt-gone',
    });

    // Missing from sessions map -> MUST return [] (never reintroduce as ready target!)
    const emptySessions = new Map<string, SessionSummary>();
    expect(resolveUnlandedWorktreeTargets(work, emptySessions, [work])).toEqual([]);
    expect(getWorkDetailActions(work, 5000, emptySessions, [work]).canLandToBranch).toBe(false);

    // Archived primary session -> MUST return [] (never reintroduce as ready target!)
    const archivedSessions = new Map<string, SessionSummary>([
      ['sess-gone', { ...mkSess('sess-gone', '/repo/.superspace/worktrees/wt-gone'), archived: true }],
    ]);
    expect(resolveUnlandedWorktreeTargets(work, archivedSessions, [work])).toEqual([]);
    expect(getWorkDetailActions(work, 5000, archivedSessions, [work]).canLandToBranch).toBe(false);

    // Active non-archived worktree session -> valid target!
    const liveSessions = new Map<string, SessionSummary>([
      ['sess-gone', mkSess('sess-gone', '/repo/.superspace/worktrees/wt-gone')],
    ]);
    expect(resolveUnlandedWorktreeTargets(work, liveSessions, [work]).map((t) => t.sessionId)).toEqual(['sess-gone']);
    expect(getWorkDetailActions(work, 5000, liveSessions, [work]).canLandToBranch).toBe(true);
  });
});

describe('Legacy mission layout migration & MissionBoard / GoalStrip subtraction', () => {
  it('migrates saved WorkspaceSpecs with legacy mission slots cleanly to Flow Work mode without crashing', () => {
    const legacySpec: WorkspaceSpec = {
      spaceId: 'main',
      revision: 4,
      mode: 'split',
      environment: 'obsidian',
      showRail: true,
      slots: [
        { id: 'main', kind: 'thread', sessionId: 'sess-1' },
        { id: 'mission', kind: 'mission', title: 'Mission Board', pinned: true },
      ],
      updatedBy: 'human',
      updatedAt: 1000,
    };

    expect(isLegacyMissionSlot(legacySpec.slots[0]!)).toBe(false);
    expect(isLegacyMissionSlot(legacySpec.slots[1]!)).toBe(true);
    expect(isLegacyMissionSlot({ id: 'art-m', kind: 'artifact', artifactId: 'mission:main' })).toBe(true);

    const stripped = stripLegacyMissionSlots(legacySpec.slots);
    expect(stripped.hadMissionSlot).toBe(true);
    expect(stripped.slots).toEqual([{ id: 'main', kind: 'thread', sessionId: 'sess-1' }]);

    const migrated = migrateLegacyMissionSlots(legacySpec);
    expect(migrated.hadMissionSlot).toBe(true);
    expect(migrated.openFlowMode).toBe('work');
    expect(migrated.spec.slots).toEqual([{ id: 'main', kind: 'thread', sessionId: 'sess-1' }]);
    expect(migrated.spec.mode).toBe('focus');

    // Clean specs without mission slots remain untouched
    const cleanSpec: WorkspaceSpec = {
      ...legacySpec,
      mode: 'split',
      slots: [
        { id: 'main', kind: 'thread', sessionId: 'sess-1' },
        { id: 'changes', kind: 'changes', sessionId: 'sess-1' },
      ],
    };
    const untouched = migrateLegacyMissionSlots(cleanSpec);
    expect(untouched.hadMissionSlot).toBe(false);
    expect(untouched.openFlowMode).toBeUndefined();
    expect(untouched.spec).toBe(cleanSpec);
  });

  it('verifies MissionBoard is retired, GoalStrip removes fake mission_tasks substitution, and Work UI craft holds', () => {
    const missionBoardPath = fileURLToPath(new URL('../web/src/construct/MissionBoard.tsx', import.meta.url));
    const missionBoardCssPath = fileURLToPath(new URL('../web/src/construct/missionBoard.css', import.meta.url));
    expect(existsSync(missionBoardPath)).toBe(false);
    expect(existsSync(missionBoardCssPath)).toBe(false);

    const flowTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/FlowSurface.tsx', import.meta.url)), 'utf8');
    const workSurfaceTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/WorkSurface.tsx', import.meta.url)), 'utf8');
    const workDetailTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/WorkDetail.tsx', import.meta.url)), 'utf8');
    const goalStripTsx = readFileSync(fileURLToPath(new URL('../web/src/GoalStrip.tsx', import.meta.url)), 'utf8');
    const constructTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/Construct.tsx', import.meta.url)), 'utf8');

    // FlowSurface: Calm ADHD-first Tasks (`Now` · `Milestones`) — zero boxed pill track, zero persistent Brief header button
    expect(flowTsx).toContain("setFlowDisplayMode('work')");
    expect(flowTsx).toContain('<WorkSurface');
    expect(flowTsx).toMatch(/>\s*Now\s*</);
    expect(flowTsx).toMatch(/>\s*Milestones\s*</);
    expect(flowTsx).toContain('aria-label="Tasks"');
    expect(flowTsx).toContain('Nothing needs you right now');
    expect(flowTsx).toContain('running quietly');
    expect(flowTsx).toContain('While you were away');
    expect(flowTsx).toContain('New task…');
    expect(flowTsx).toContain('New milestone…');
    expect(flowTsx).toContain('Run as Goal');
    expect(flowTsx).toContain('Worktree');
    expect(flowTsx).not.toContain('Overview');
    expect(flowTsx).not.toContain('Display Options');
    expect(flowTsx).not.toMatch(/Stack\s*\|\s*Feed/);
    expect(flowTsx).not.toContain('flow-brief-btn');
    expect(flowTsx).not.toContain('class="flow-segmented"');

    // WorkSurface: Strategic Milestones view — zero [Status | Project] bar, zero Show done switch, zero trailing mutating buttons, zero <kbd>
    expect(workSurfaceTsx).toContain('Other tasks');
    expect(workSurfaceTsx).toContain('Completed ·');
    expect(workSurfaceTsx).toContain('Other active sessions');
    expect(workSurfaceTsx).toContain('Promote to Task');
    const stripComments = (src: string) => src.replace(/\/\*[\s\S]*?\*\//g, '').replace(/\/\/.*$/gm, '');
    const cleanWorkSurfaceTsx = stripComments(workSurfaceTsx);
    expect(cleanWorkSurfaceTsx).not.toContain('work-group-seg');
    expect(cleanWorkSurfaceTsx).not.toContain('work-done-toggle');
    expect(cleanWorkSurfaceTsx).not.toContain('Show done');
    expect(cleanWorkSurfaceTsx).not.toContain('<kbd');
    expect(cleanWorkSurfaceTsx).not.toContain('Archive');
    expect(cleanWorkSurfaceTsx).not.toContain('Mark Done');

    // WorkDetail: proof-first sections, explicit mutating actions with expectedRevision, never renders revision visibly
    expect(workDetailTsx).toContain('Proof');
    expect(workDetailTsx).toContain('Land to Branch');
    expect(workDetailTsx).toContain('Run as Goal in Worktree');
    expect(workDetailTsx).toContain('Mark Done');
    expect(workDetailTsx).toContain('Reopen');
    expect(workDetailTsx).toContain('Snooze');
    expect(workDetailTsx).toContain('Archive');
    expect(workDetailTsx).toContain('Execution history');
    expect(workDetailTsx).toContain('<details');
    expect(workDetailTsx).toContain('expectedRevision');
    expect(workDetailTsx).toContain('operationId');
    expect(workDetailTsx).not.toMatch(/\{props\.item\.revision\}/);
    expect(workDetailTsx).not.toContain('<kbd');

    // GoalStrip: legacy mission_tasks substitution removed, linked cleanly to g().workId
    expect(goalStripTsx).not.toContain('/api/missions');
    expect(goalStripTsx).not.toContain('activeMissionTodos');
    expect(goalStripTsx).not.toContain('MissionTask');
    expect(goalStripTsx).toContain('g().workId');
    expect(goalStripTsx).toContain('openWorkDetailInFlow');

    // Construct: migrates legacy mission slots and drops MissionBoard context
    expect(constructTsx).toContain('migrateLegacyMissionSlots');
    expect(constructTsx).not.toContain('MissionBoard');
    expect(constructTsx).not.toContain('loadMissions');
  });
});

describe('0ms optimistic Work mutations, rollback on 409/error, and 1-click Undo', () => {
  it('applyOptimisticWorkOverrides overlays status/snooze/archive without ever mutating server revisions', () => {
    const sub = makeWork({ id: 'w-sub', parentId: 'w-parent', status: 'active', derivedState: 'active', revision: 2 });
    const parent = makeWork({
      id: 'w-parent',
      status: 'active',
      derivedState: 'working',
      working: true,
      revision: 5,
      subItems: [sub],
    });
    const archivedTarget = makeWork({ id: 'w-arch', status: 'pending', derivedState: 'pending', revision: 3 });

    const futureSnooze = Date.now() + 900_000;
    const overlaid = applyOptimisticWorkOverrides([parent, archivedTarget], {
      'w-parent': { status: 'done', derivedState: 'done', baseRevision: 5, seq: 1 },
      'w-sub': { snoozedUntil: futureSnooze, baseRevision: 2, seq: 2 },
      'w-arch': { archived: true, baseRevision: 3, seq: 3 },
    });

    expect(overlaid).toHaveLength(1);
    expect(overlaid[0]!.id).toBe('w-parent');
    expect(overlaid[0]!.status).toBe('done');
    expect(overlaid[0]!.derivedState).toBe('done');
    expect(overlaid[0]!.working).toBe(false);
    // Server revision MUST stay untouched by optimistic overlays!
    expect(overlaid[0]!.revision).toBe(5);
    expect(overlaid[0]!.subItems[0]!.snoozedUntil).toBe(futureSnooze);
    expect(overlaid[0]!.subItems[0]!.revision).toBe(2);
  });

  it('applies 0ms optimistic Mark Done + Undo toast immediately, settles cleanly, and supports 1-click Undo', async () => {
    installPairingKey();
    const item = makeWork({ id: 'w-opt-1', status: 'active', derivedState: 'active', revision: 3 });

    let resolvePatch!: (res: Response) => void;
    const sentPatches: Array<{ url: string; body: Record<string, unknown> }> = [];
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input);
        const method = init?.method ?? 'GET';
        if (method === 'PATCH') {
          const body = JSON.parse(String(init?.body ?? '{}')) as Record<string, unknown>;
          sentPatches.push({ url, body });
          if (sentPatches.length === 1) {
            return new Promise<Response>((resolve) => {
              resolvePatch = resolve;
            });
          }
          return Promise.resolve(
            new Response(JSON.stringify({ workItem: makeRawWorkItem({ id: 'w-opt-1', status: 'active', revision: 5 }) }), {
              status: 200,
              headers: { 'Content-Type': 'application/json' },
            }),
          );
        }
        return Promise.resolve(
          new Response(JSON.stringify(makeFlowSnap([makeWork({ id: 'w-opt-1', status: 'done', derivedState: 'done', revision: 4 })])), {
            status: 200,
            headers: { 'Content-Type': 'application/json' },
          }),
        );
      }),
    );

    const forwardPromise = updateWorkItem(
      'w-opt-1',
      { status: 'done', expectedRevision: 3, operationId: 'op-done-1' },
      { item },
    );

    // 0ms BEFORE fetch resolves: optimistic override + Undo toast are already active!
    expect(workStore.get().optimisticOverrides['w-opt-1']?.status).toBe('done');
    expect(workStore.get().undoToast?.label).toBe('Marked done');
    expect(workStore.get().undoToast?.forwardInFlight).toBe(true);

    const immediateProjection = applyOptimisticWorkOverrides([item], workStore.get().optimisticOverrides);
    expect(immediateProjection[0]?.status).toBe('done');
    expect(immediateProjection[0]?.revision).toBe(3);

    resolvePatch(
      new Response(JSON.stringify({ workItem: makeRawWorkItem({ id: 'w-opt-1', status: 'done', revision: 4 }) }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      }),
    );
    await forwardPromise;

    // After settle: optimistic override cleared, toast settled with server revision 4
    expect(workStore.get().optimisticOverrides['w-opt-1']).toBeUndefined();
    expect(workStore.get().undoToast?.forwardInFlight).toBe(false);
    expect(workStore.get().undoToast?.settledRevision).toBe(4);

    // 1-click Undo sends PATCH with previous status and settled revision 4
    await undoLastWorkMutation();
    expect(workStore.get().undoToast).toBeNull();
    expect(sentPatches).toHaveLength(2);
    expect(sentPatches[1]?.body.status).toBe('active');
    expect(sentPatches[1]?.body.expectedRevision).toBe(4);
  });

  it('rolls back optimistic override and dismisses Undo toast on HTTP 409 and network error', async () => {
    installPairingKey();
    const item = makeWork({ id: 'w-409', status: 'active', derivedState: 'active', revision: 2 });

    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input);
        const method = init?.method ?? 'GET';
        if (method === 'PATCH') {
          return new Response(JSON.stringify({ error: 'Work item revision conflict (stale expectedRevision)' }), {
            status: 409,
            headers: { 'Content-Type': 'application/json' },
          });
        }
        if (url === '/api/flow') {
          return new Response(JSON.stringify(makeFlowSnap([makeWork({ id: 'w-409', status: 'active', revision: 5 })])), {
            status: 200,
            headers: { 'Content-Type': 'application/json' },
          });
        }
        return new Response(JSON.stringify({ ok: true }), { status: 200 });
      }),
    );

    await expect(
      updateWorkItem('w-409', { status: 'done', expectedRevision: 2, operationId: 'op-409' }, { item }),
    ).rejects.toThrow();

    expect(workStore.get().optimisticOverrides['w-409']).toBeUndefined();
    expect(workStore.get().undoToast).toBeNull();
    expect(workStaleNoticeFor(workStore.get(), 'w-409')).toContain('Updated in the background');

    // Network error on Archive also rolls back optimistic hidden state cleanly
    vi.stubGlobal(
      'fetch',
      vi.fn(async () => {
        throw new TypeError('Failed to fetch');
      }),
    );
    openWorkItemDetail('w-409');
    await expect(archiveWorkItem('w-409', 5, 'op-arch-net', { item })).rejects.toThrow();
    expect(workStore.get().optimisticOverrides['w-409']).toBeUndefined();
    expect(workStore.get().undoToast).toBeNull();
    expect(workErrorFor(workStore.get(), 'w-409')).toContain('Failed to fetch');
  });

  it('supports 0ms Archive + Undo (unarchive via archive: false) and clears overrides on host switch', async () => {
    installPairingKey();
    const item = makeWork({ id: 'w-arch-undo', status: 'active', derivedState: 'active', revision: 6 });
    const calls: Array<{ method: string; url: string; body: Record<string, unknown> }> = [];

    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input);
        const method = init?.method ?? 'GET';
        if (method === 'POST' || method === 'PATCH') {
          calls.push({ method, url, body: JSON.parse(String(init?.body ?? '{}')) as Record<string, unknown> });
        }
        if (url === '/api/flow') {
          return new Response(JSON.stringify(makeFlowSnap([])), {
            status: 200,
            headers: { 'Content-Type': 'application/json' },
          });
        }
        return new Response(
          JSON.stringify({ workItem: makeRawWorkItem({ id: 'w-arch-undo', revision: method === 'POST' ? 7 : 8 }) }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }),
    );

    openWorkItemDetail('w-arch-undo');
    const archivePromise = archiveWorkItem('w-arch-undo', 6, 'op-arch-1', { item });
    // Immediately closed detail & hidden at 0ms
    expect(workStore.get().openWorkId).toBeNull();
    expect(workStore.get().optimisticOverrides['w-arch-undo']?.archived).toBe(true);
    expect(workStore.get().undoToast?.label).toBe('Archived');

    await archivePromise;
    await undoLastWorkMutation();

    expect(calls[0]?.method).toBe('POST');
    expect(calls[0]?.url).toContain('/api/work/w-arch-undo/archive');
    expect(calls[1]?.method).toBe('PATCH');
    expect(calls[1]?.body.archive).toBe(false);
    expect(calls[1]?.body.expectedRevision).toBe(7);

    // Dismiss & host switch hygiene
    dismissWorkUndoToast();
    invalidateWorkHostContext();
    expect(workStore.get().optimisticOverrides).toEqual({});
    expect(workStore.get().undoToast).toBeNull();
  });

  it('Codex Astra #2 & #3: in-flight Undo clears all overrides on forward 409 AND holds busyByWorkId while queued Undo runs', async () => {
    installPairingKey();
    const item = makeWork({ id: 'w-inflight', status: 'active', derivedState: 'active', revision: 2 });

    // Part A (#2): Undo while forward PATCH is in-flight, then forward fails with 409 -> MUST clear ALL overrides & cancel queued Undo!
    let resolveForward409!: (r: Response) => void;
    let patchCount = 0;
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const method = init?.method ?? 'GET';
        if (method === 'PATCH') {
          patchCount += 1;
          return new Promise<Response>((resolve) => {
            resolveForward409 = resolve;
          });
        }
        return Promise.resolve(
          new Response(JSON.stringify(makeFlowSnap([item])), {
            status: 200,
            headers: { 'Content-Type': 'application/json' },
          }),
        );
      }),
    );

    const p409 = updateWorkItem('w-inflight', { status: 'done', expectedRevision: 2, operationId: 'op-f409' }, { item });
    // Trigger Undo while forward is still in-flight (creates a new optimistic override seq!)
    await undoLastWorkMutation();
    expect(workStore.get().optimisticOverrides['w-inflight']).toBeDefined();

    resolveForward409(
      new Response(JSON.stringify({ error: 'Work item revision conflict' }), {
        status: 409,
        headers: { 'Content-Type': 'application/json' },
      }),
    );
    await expect(p409).rejects.toThrow();
    expect(workStore.get().optimisticOverrides['w-inflight']).toBeUndefined();
    expect(workStore.get().undoToast).toBeNull();
    expect(patchCount).toBe(1);

    // Part B (#3): Queued Undo after forward succeeds MUST keep busyByWorkId[workId] === true until Undo settles!
    let resolveForwardOk!: (r: Response) => void;
    let resolveUndoOk!: (r: Response) => void;
    let callIdx = 0;
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const method = init?.method ?? 'GET';
        if (method === 'PATCH') {
          callIdx += 1;
          if (callIdx === 1) {
            return new Promise<Response>((resolve) => {
              resolveForwardOk = resolve;
            });
          }
          return new Promise<Response>((resolve) => {
            resolveUndoOk = resolve;
          });
        }
        return Promise.resolve(
          new Response(JSON.stringify(makeFlowSnap([item])), {
            status: 200,
            headers: { 'Content-Type': 'application/json' },
          }),
        );
      }),
    );

    const pForward = updateWorkItem('w-inflight', { status: 'done', expectedRevision: 2, operationId: 'op-fok' }, { item });
    await undoLastWorkMutation();
    resolveForwardOk(
      new Response(JSON.stringify({ workItem: makeRawWorkItem({ id: 'w-inflight', status: 'done', revision: 3 }) }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      }),
    );
    await pForward;

    // Forward settled & queued Undo is now in-flight -> busyByWorkId MUST STILL BE TRUE!
    expect(workStore.get().busyByWorkId['w-inflight']).toBe(true);

    resolveUndoOk(
      new Response(JSON.stringify({ workItem: makeRawWorkItem({ id: 'w-inflight', status: 'active', revision: 4 }) }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      }),
    );
    await new Promise((r) => setTimeout(r, 15));
    expect(workStore.get().busyByWorkId['w-inflight']).toBeUndefined();
  });

  it('Codex Astra #4, #5, #6, #7, #8: Archive preserves snooze, Reopen omits lossy Undo, Archive promotes children, H guards busy, unlisted unarchive errors visible', async () => {
    installPairingKey();

    // #7: Optimistic Archive promotes non-archived unfinished children to top-level visibility
    const openChild = makeWork({ id: 'w-sub-open', parentId: 'w-par', status: 'active', derivedState: 'active', revision: 1 });
    const parent = makeWork({ id: 'w-par', status: 'active', derivedState: 'active', revision: 2, subItems: [openChild] });
    const promoted = applyOptimisticWorkOverrides([parent], {
      'w-par': { archived: true, baseRevision: 2, seq: 1 },
    });
    expect(promoted.map((w) => w.id)).toEqual(['w-sub-open']);

    // #6: Reopening an item with shippedAt/shippedBy provenance applies optimistic state WITHOUT showing a lossy Undo toast
    const shippedItem = makeWork({
      id: 'w-shipped',
      status: 'done',
      derivedState: 'done',
      revision: 5,
      shippedAt: 1_760_000_000_000,
      shippedBy: 'human_land',
    });
    vi.stubGlobal(
      'fetch',
      vi.fn(async (_input: RequestInfo | URL, init?: RequestInit) => {
        if (init?.method === 'PATCH') {
          return new Response(JSON.stringify({ workItem: makeRawWorkItem({ id: 'w-shipped', status: 'active', revision: 6 }) }), {
            status: 200,
            headers: { 'Content-Type': 'application/json' },
          });
        }
        return new Response(JSON.stringify(makeFlowSnap([])), { status: 200, headers: { 'Content-Type': 'application/json' } });
      }),
    );
    await updateWorkItem('w-shipped', { status: 'active', expectedRevision: 5, operationId: 'op-reopen-shipped' }, { item: shippedItem });
    expect(workStore.get().undoToast).toBeNull();

    // #5: Archiving a snoozed item and undoing Archive restores BOTH `archive: false` AND `snooze.durationMs`
    const futureSnooze = Date.now() + 900_000;
    const snoozedItem = makeWork({ id: 'w-snoozed', status: 'active', derivedState: 'active', snoozedUntil: futureSnooze, revision: 4 });
    const patchBodies: Array<Record<string, unknown>> = [];
    vi.stubGlobal(
      'fetch',
      vi.fn(async (_input: RequestInfo | URL, init?: RequestInit) => {
        if (init?.method === 'PATCH') {
          patchBodies.push(JSON.parse(String(init.body ?? '{}')) as Record<string, unknown>);
          return new Response(JSON.stringify({ workItem: makeRawWorkItem({ id: 'w-snoozed', revision: 6 }) }), {
            status: 200,
            headers: { 'Content-Type': 'application/json' },
          });
        }
        if (init?.method === 'POST') {
          return new Response(JSON.stringify({ workItem: makeRawWorkItem({ id: 'w-snoozed', revision: 5 }) }), {
            status: 200,
            headers: { 'Content-Type': 'application/json' },
          });
        }
        return new Response(JSON.stringify(makeFlowSnap([])), { status: 200, headers: { 'Content-Type': 'application/json' } });
      }),
    );
    await archiveWorkItem('w-snoozed', 4, 'op-arch-sn', { item: snoozedItem });
    await undoLastWorkMutation();
    expect(patchBodies[0]?.archive).toBe(false);
    expect((patchBodies[0]?.snooze as { durationMs?: number })?.durationMs).toBeGreaterThan(60_000);

    // #4 & #8: Static guardrails in WorkSurface.tsx (H guards busyByWorkId, listError surfaces unlisted unarchive failures)
    const workSurfaceTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/WorkSurface.tsx', import.meta.url)), 'utf8');
    expect(workSurfaceTsx).toContain('workStore.get().busyByWorkId[curItem.id]');
    expect(workSurfaceTsx).toContain('!findWorkItemById(sourceWorkItems(), st.error.workId)');
  });
});

describe('PR #52: Work Altitude, Live Presence, Stuck Clarity & Completed Milestone Auto-Collapse', () => {
  it('separates Needs you (amber) from Stuck (coral), formats live agent presence cleanly, and keeps WorkDetail blockers aligned', () => {
    const now = 50_000;
    const needsHuman = makeWork({ id: 'w-nh', status: 'active', derivedState: 'active', goalStatus: 'needs_human' });
    const stuckCheck = makeWork({
      id: 'w-stuck',
      status: 'active',
      derivedState: 'active',
      stuck: true,
      stuckReason: 'Check failed',
      blockingDependencies: [{ id: 'w-dep', title: 'Ship core types', status: 'active' }],
    });
    const snoozedStuck = makeWork({
      id: 'w-snz',
      status: 'blocked',
      derivedState: 'blocked',
      snoozedUntil: now + 60_000,
    });

    expect(isNeedsYouWorkItem(needsHuman)).toBe(true);
    expect(isStuckWorkItem(needsHuman, now)).toBe(false);
    expect(trailingWorkSignal(needsHuman, now)).toEqual({ label: 'Waiting', tone: 'amber' });

    expect(isNeedsYouWorkItem(stuckCheck)).toBe(false);
    expect(isStuckWorkItem(stuckCheck, now)).toBe(true);
    expect(trailingWorkSignal(stuckCheck, now)).toEqual({ label: 'Check failed', tone: 'coral' });
    expect(getWorkDetailActions(stuckCheck, now).showBlockersSection).toBe(true);

    expect(isStuckWorkItem(snoozedStuck, now)).toBe(false);

    // Live presence formatting (zero hardcoded model roles; vanishes when working === false)
    expect(
      formatWorkLivePresence(
        makeWork({
          id: 'w-p1',
          working: true,
          activeBackends: ['codex'],
          ephemeralStep: 'Running Swift tests…',
        }),
      ),
    ).toBe('Codex · Running Swift tests…');

    expect(
      formatWorkLivePresence(
        makeWork({
          id: 'w-p2',
          working: true,
          activeBackends: ['claude'],
          activeWorkerCount: 3,
          ephemeralStep: 'Auditing PR…',
        }),
      ),
    ).toBe('Claude + 2 workers · Auditing PR…');

    expect(
      formatWorkLivePresence(
        makeWork({
          id: 'w-p3',
          working: false,
          activeBackends: ['codex'],
          ephemeralStep: 'Must vanish',
        }),
      ),
    ).toBeNull();
  });

  it('computes Project Altitude rollups, per-project collapse state, auto-collapsed completed milestones, and resets on host switch', () => {
    const now = 60_000;
    const items = [
      makeWork({
        id: 'w-milestone-done',
        projectName: 'Superspace',
        status: 'review',
        derivedState: 'review',
        subItems: [
          makeWork({ id: 'sub-1', parentId: 'w-milestone-done', projectName: 'Superspace', status: 'done', derivedState: 'done' }),
          makeWork({ id: 'sub-2', parentId: 'w-milestone-done', projectName: 'Superspace', status: 'done', derivedState: 'done' }),
        ],
      }),
      makeWork({
        id: 'w-active-run',
        projectName: 'Superspace',
        status: 'active',
        derivedState: 'working',
        working: true,
        activeBackends: ['claude', 'codex'],
        ephemeralStep: 'Building Metal shaders',
      }),
      makeWork({
        id: 'w-stuck-proj',
        projectName: 'Superspace',
        status: 'blocked',
        derivedState: 'blocked',
        stuck: true,
        stuckReason: 'Audit requested changes',
      }),
      makeWork({
        id: 'w-healthy',
        projectName: 'QuietApp',
        status: 'pending',
        derivedState: 'pending',
      }),
      makeWork({
        id: 'w-shipped',
        projectName: 'QuietApp',
        status: 'done',
        derivedState: 'done',
      }),
    ];

    const byProject = groupWorkItems(items, { groupBy: 'project', showDone: false, now });
    const ssAlt = byProject.groups.find((g) => g.label === 'Superspace')?.projectAltitude;
    expect(ssAlt).toEqual({
      projectName: 'Superspace',
      doneCount: 2,
      totalCount: 4, // 2 done subs + 1 running + 1 stuck
      activeBackends: ['claude', 'codex'],
      needsYouCount: 0,
      stuckCount: 1,
    });

    const quietAlt = byProject.groups.find((g) => g.label === 'QuietApp')?.projectAltitude;
    expect(quietAlt).toEqual({
      projectName: 'QuietApp',
      doneCount: 1,
      totalCount: 2,
      activeBackends: [],
      needsYouCount: 0,
      stuckCount: 0,
    });

    // Completed milestone sub-items (`2/2 ✓`) auto-collapse by default and expand on toggle
    const prog = computeWorkSubItemProgress(items[0]!);
    expect(prog?.allDone).toBe(true);
    expect(byProject.subItemProgressById['w-milestone-done']?.allDone).toBe(true);

    const collapsedMilestoneIds = flattenVisibleWorkIds(byProject.groups, byProject.runningItems, false, {
      collapsedProjects: workStore.get().collapsedProjects,
      expandedCompletedMilestones: workStore.get().expandedCompletedMilestones,
      subItemProgressById: byProject.subItemProgressById,
    });
    // Running items stay INSIDE their own project in Project view (never evicted to a separate bottom band)
    expect(byProject.runningItems).toEqual([]);
    expect(byProject.runningCount).toBe(0);
    expect(collapsedMilestoneIds).toEqual(['w-healthy', 'w-milestone-done', 'w-active-run', 'w-stuck-proj']);
    expect(collapsedMilestoneIds).not.toContain('sub-1');

    toggleWorkCompletedMilestoneExpanded('w-milestone-done');
    const expandedMilestoneIds = flattenVisibleWorkIds(byProject.groups, byProject.runningItems, false, {
      collapsedProjects: workStore.get().collapsedProjects,
      expandedCompletedMilestones: workStore.get().expandedCompletedMilestones,
      subItemProgressById: byProject.subItemProgressById,
    });
    expect(expandedMilestoneIds).toContain('sub-1');
    expect(expandedMilestoneIds).toContain('sub-2');

    // Collapsing a Project Altitude section skips all of its rows in J/K navigation and resets on host switch
    toggleWorkProjectCollapsed('Superspace');
    const afterProjCollapse = flattenVisibleWorkIds(byProject.groups, byProject.runningItems, false, {
      collapsedProjects: workStore.get().collapsedProjects,
      expandedCompletedMilestones: workStore.get().expandedCompletedMilestones,
      subItemProgressById: byProject.subItemProgressById,
    });
    expect(afterProjCollapse).toEqual(['w-healthy']);

    invalidateWorkHostContext();
    expect(workStore.get().collapsedProjects).toEqual({});
    expect(workStore.get().expandedCompletedMilestones).toEqual({});
  });

  it('keeps working parents with stuck/needs_you children in foreground, counts promoted children of canceled/archived parents in Project Altitude, and reconciles optimistic dependency transitions', () => {
    const now = 90_000;

    // P1 #3: Working parent with a stuck child MUST stay in foreground (never collapsed into Running in background)
    const workingParentWithStuckChild = makeWork({
      id: 'w-run-parent',
      projectName: 'Superspace',
      status: 'active',
      derivedState: 'working',
      working: true,
      subItems: [
        makeWork({
          id: 'w-stuck-child',
          parentId: 'w-run-parent',
          projectName: 'Superspace',
          status: 'blocked',
          derivedState: 'blocked',
          stuck: true,
          stuckReason: 'Check failed',
        }),
      ],
    });
    const quietRunning = makeWork({
      id: 'w-quiet-run',
      projectName: 'Superspace',
      status: 'active',
      derivedState: 'working',
      working: true,
    });

    const groupedStatus = groupWorkItems([workingParentWithStuckChild, quietRunning], {
      groupBy: 'status',
      showDone: false,
      now,
    });
    expect(groupedStatus.runningItems.map((i) => i.id)).toEqual(['w-quiet-run']);
    expect(groupedStatus.groups.flatMap((g) => g.items.map((i) => i.id))).toContain('w-run-parent');

    // P2 #6: Promoted open blocked child of a canceled/archived parent MUST be counted in Project Altitude
    const canceledParentWithBlockedChild = makeWork({
      id: 'w-canceled-parent',
      projectName: 'Alpha',
      status: 'canceled',
      derivedState: 'canceled',
      subItems: [
        makeWork({
          id: 'w-promoted-stuck',
          parentId: 'w-canceled-parent',
          projectName: 'Alpha',
          status: 'blocked',
          derivedState: 'blocked',
          stuck: true,
          stuckReason: 'Check failed',
        }),
      ],
    });
    const doneSibling = makeWork({
      id: 'w-alpha-done',
      projectName: 'Alpha',
      status: 'done',
      derivedState: 'done',
    });

    const groupedProj = groupWorkItems([canceledParentWithBlockedChild, doneSibling], {
      groupBy: 'project',
      showDone: false,
      now,
    });
    const alphaAlt = groupedProj.groups.find((g) => g.label === 'Alpha')?.projectAltitude;
    expect(alphaAlt).toEqual({
      projectName: 'Alpha',
      doneCount: 1,
      totalCount: 2,
      activeBackends: [],
      needsYouCount: 0,
      stuckCount: 1,
    });

    // P2 #7: Optimistic blocker done clears dependent's blockingDependencies & stuck;
    // optimistic archive of non-done blocker keeps it blocking with `archived: true`
    const blockerDone = makeWork({ id: 'w-b1', status: 'active', derivedState: 'active' });
    const blockerArch = makeWork({ id: 'w-b2', status: 'active', derivedState: 'active' });
    const depOnDone = makeWork({
      id: 'w-dep-done',
      status: 'pending',
      derivedState: 'pending',
      stuck: true,
      stuckReason: 'Blocked by dependency',
      blockingDependencies: [{ id: 'w-b1', title: 'Blocker 1', status: 'active' }],
    });
    const depOnArch = makeWork({
      id: 'w-dep-arch',
      status: 'pending',
      derivedState: 'pending',
      stuck: true,
      stuckReason: 'Blocked by dependency',
      blockingDependencies: [{ id: 'w-b2', title: 'Blocker 2', status: 'active' }],
    });

    const overlaid = applyOptimisticWorkOverrides([blockerDone, blockerArch, depOnDone, depOnArch], {
      'w-b1': { status: 'done', derivedState: 'done', baseRevision: 1, seq: 1 },
      'w-b2': { archived: true, baseRevision: 1, seq: 2 },
    });
    const nextDepDone = overlaid.find((w) => w.id === 'w-dep-done');
    expect(nextDepDone?.blockingDependencies).toBeUndefined();
    expect(nextDepDone?.stuck).toBeUndefined();
    expect(nextDepDone?.stuckReason).toBeUndefined();

    const nextDepArch = overlaid.find((w) => w.id === 'w-dep-arch');
    expect(nextDepArch?.stuck).toBe(true);
    expect(nextDepArch?.blockingDependencies).toEqual([
      { id: 'w-b2', title: 'Blocker 2', status: 'active', archived: true },
    ]);

    // P2 #4: Snoozed blocker stays calm/neutral (not stuck) and WorkDetail/WorkSurface check snooze first
    const snoozedBlocker = makeWork({
      id: 'w-snoozed-blk',
      status: 'blocked',
      derivedState: 'blocked',
      snoozedUntil: now + 60_000,
    });
    expect(isStuckWorkItem(snoozedBlocker, now)).toBe(false);
    expect(trailingWorkSignal(snoozedBlocker, now)).toEqual({ label: 'Snoozed', tone: 'muted' });
    const detailTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/WorkDetail.tsx', import.meta.url)), 'utf8');
    expect(detailTsx).toContain("if (item.snoozedUntil !== undefined && item.snoozedUntil > now) return 'Snoozed';");
    expect(detailTsx).toContain("? 'Snoozed'");
  });

  it('PR 1: groups strictly by canonical projectKey with disambiguated labels, rolls child exceptions into Status buckets, gates Goal eligibility on unmet dependencies, and sends expectedSnoozeVersion on Undo', async () => {
    const now = 100_000;

    // 1. Canonical projectKey disambiguation + running items stay inside each project in Project view
    const fooRunning = makeWork({
      id: 'w-foo-run',
      projectKey: '/Users/oskar/foo/app',
      projectName: 'app',
      status: 'active',
      derivedState: 'working',
      working: true,
    });
    const barPending = makeWork({
      id: 'w-bar-pend',
      projectKey: '/Users/oskar/bar/app',
      projectName: 'app',
      status: 'pending',
      derivedState: 'pending',
    });
    const byProj = groupWorkItems([fooRunning, barPending], { groupBy: 'project', showDone: false, now });
    expect(byProj.runningItems).toEqual([]);
    expect(byProj.groups.map((g) => g.label)).toEqual(['bar/app', 'foo/app']);
    expect(byProj.groups.map((g) => g.key)).toEqual([
      'project:/Users/oskar/bar/app',
      'project:/Users/oskar/foo/app',
    ]);
    expect(byProj.groups.find((g) => g.label === 'foo/app')?.items.map((w) => w.id)).toEqual(['w-foo-run']);

    // Per-project collapse uses canonical projectKey so /foo/app and /bar/app collapse independently
    toggleWorkProjectCollapsed('/Users/oskar/foo/app');
    const afterCollapseFoo = flattenVisibleWorkIds(byProj.groups, byProj.runningItems, false, {
      collapsedProjects: workStore.get().collapsedProjects,
    });
    expect(afterCollapseFoo).toEqual(['w-bar-pend']);
    invalidateWorkHostContext();

    // 2. Child stuck / needs_you under a pending parent rolls into Stuck / Needs you bucket in Status view
    const pendingParentWithStuckChild = makeWork({
      id: 'w-p-stuck-child',
      status: 'pending',
      derivedState: 'pending',
      subItems: [
        makeWork({
          id: 'w-c-stuck',
          parentId: 'w-p-stuck-child',
          status: 'blocked',
          derivedState: 'blocked',
          stuck: true,
          stuckReason: 'Check failed',
        }),
      ],
    });
    const pendingParentWithNeedsYouChild = makeWork({
      id: 'w-p-ny-child',
      status: 'pending',
      derivedState: 'pending',
      subItems: [
        makeWork({
          id: 'w-c-ny',
          parentId: 'w-p-ny-child',
          status: 'active',
          derivedState: 'needs_you',
          needsYouCount: 1,
        }),
      ],
    });
    const byStatus = groupWorkItems([pendingParentWithStuckChild, pendingParentWithNeedsYouChild], {
      groupBy: 'status',
      showDone: false,
      now,
    });
    expect(byStatus.groups.find((g) => g.key === 'status:needs_you')?.items.map((w) => w.id)).toEqual([
      'w-p-ny-child',
    ]);
    expect(byStatus.groups.find((g) => g.key === 'status:stuck')?.items.map((w) => w.id)).toEqual([
      'w-p-stuck-child',
    ]);

    // 3. Shared Goal-launch eligibility excludes items with unmet blockingDependencies
    const depBlocked = makeWork({
      id: 'w-dep-blocked',
      status: 'pending',
      derivedState: 'pending',
      stuck: true,
      blockingDependencies: [{ id: 'w-upstream', title: 'Upstream API', status: 'active' }],
    });
    const depBlockedActs = getWorkDetailActions(depBlocked, now);
    expect(depBlockedActs.canRunAsGoal).toBe(false);
    expect(depBlockedActs.canRunAsGoalInWorktree).toBe(false);
    expect(depBlockedActs.canStartGoalOnThread).toBe(false);
    expect(depBlockedActs.goalLaunchMode).toBeNull();

    const depBlockedPausedGoal = makeWork({
      id: 'w-dep-blocked-goal',
      status: 'blocked',
      derivedState: 'blocked',
      goalId: 'g-paused',
      goalStatus: 'paused',
      blockingDependencies: [{ id: 'w-upstream', title: 'Upstream API', status: 'active' }],
    });
    const depBlockedGoalActs = getWorkDetailActions(depBlockedPausedGoal, now);
    expect(depBlockedGoalActs.canResumeGoal).toBe(false);
    expect(depBlockedGoalActs.canContinueGoal5).toBe(false);

    // 4. Versioned Snooze Undo passes expectedSnoozeVersion returned by the forward snooze PATCH
    const sentBodies: Array<Record<string, unknown>> = [];
    const origFetch = globalThis.fetch;
    globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const urlStr = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url;
      if (urlStr.includes('/api/work/w-snz') && init?.method === 'PATCH') {
        const body = JSON.parse(String(init.body ?? '{}')) as Record<string, unknown>;
        sentBodies.push(body);
        if (body.snooze !== false) {
          return new Response(
            JSON.stringify({
              workItem: { id: 'w-snz', revision: 1, status: 'pending' },
              replayed: false,
              snoozeVersion: 7,
            }),
            { status: 200, headers: { 'Content-Type': 'application/json' } },
          );
        }
        return new Response(
          JSON.stringify({
            workItem: { id: 'w-snz', revision: 1, status: 'pending' },
            replayed: false,
            snoozeVersion: 8,
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        );
      }
      return new Response(JSON.stringify({ generatedAt: now, decisions: [], snoozed: [], streams: [], outcomes: [], workingCount: 0, needsYouCount: 0, openDecisionCount: 0, workItems: [] }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      });
    }) as typeof fetch;

    try {
      const target = makeWork({ id: 'w-snz', revision: 1, status: 'pending', derivedState: 'pending' });
      await updateWorkItem('w-snz', { snooze: { durationMs: 900_000 }, expectedRevision: 1 }, { item: target });
      expect(workStore.get().undoToast?.settledSnoozeVersion).toBe(7);

      await undoLastWorkMutation();
      expect(sentBodies).toHaveLength(2);
      expect(sentBodies[1]?.snooze).toBe(false);
      expect(sentBodies[1]?.expectedSnoozeVersion).toBe(7);
    } finally {
      globalThis.fetch = origFetch;
      invalidateWorkHostContext();
    }

    // Audit P2 #16: Snoozed needs_human child MUST NOT promote parent into `Needs you` in Status view!
    const parentWithSnoozedNeedsHumanChild = makeWork({
      id: 'w-parent-calm',
      status: 'pending',
      derivedState: 'pending',
      subItems: [
        makeWork({
          id: 'w-child-snoozed-nh',
          parentId: 'w-parent-calm',
          status: 'blocked',
          derivedState: 'needs_you',
          goalStatus: 'needs_human',
          snoozedUntil: now + 600_000,
        }),
      ],
    });
    const statusWithSnoozedChild = groupWorkItems([parentWithSnoozedNeedsHumanChild], {
      groupBy: 'status',
      showDone: false,
      now,
    });
    expect(statusWithSnoozedChild.groups.find((g) => g.key === 'status:needs_you')).toBeUndefined();
    expect(statusWithSnoozedChild.groups.find((g) => g.key === 'status:pending')?.items.map((w) => w.id)).toEqual([
      'w-parent-calm',
    ]);

    // Audit P2 #19a: Parent with cross-project child rolls child progress into parent's project (never 0/0 header)
    const crossProjParent = makeWork({
      id: 'w-cross-parent',
      projectKey: '/Users/oskar/alpha',
      projectName: 'alpha',
      status: 'active',
      derivedState: 'active',
      subItems: [
        makeWork({
          id: 'w-cross-child',
          parentId: 'w-cross-parent',
          projectKey: '/Users/oskar/beta',
          projectName: 'beta',
          status: 'done',
          derivedState: 'done',
        }),
      ],
    });
    const crossProjGrouped = groupWorkItems([crossProjParent], { groupBy: 'project', showDone: false, now });
    expect(crossProjGrouped.groups).toHaveLength(1);
    expect(crossProjGrouped.groups[0]?.projectAltitude?.totalCount).toBe(1);
    expect(crossProjGrouped.groups[0]?.projectAltitude?.doneCount).toBe(1);

    // Audit P2 #19b: >4-segment colliding projectKeys disambiguate cleanly in Web Project grouping
    const deepA = makeWork({
      id: 'w-deep-a',
      projectKey: '/Users/oskar/org-a/team/svc/pkg/app',
      projectName: 'app',
      status: 'pending',
      derivedState: 'pending',
    });
    const deepB = makeWork({
      id: 'w-deep-b',
      projectKey: '/Users/oskar/org-b/team/svc/pkg/app',
      projectName: 'app',
      status: 'pending',
      derivedState: 'pending',
    });
    const deepGrouped = groupWorkItems([deepA, deepB], { groupBy: 'project', showDone: false, now });
    expect(deepGrouped.groups.map((g) => g.label)).toEqual([
      'org-a/team/svc/pkg/app',
      'org-b/team/svc/pkg/app',
    ]);
  });
});

describe('ADHD-Calm Tasks Redesign (`Now` · `Milestones`) & 1-Dot Color Budget', () => {
  it('buildNowProjection excludes milestone containers & isDownstreamBlockedOnly tasks, stays flat <= 7, and splits into 2 monochrome sections > 7', () => {
    const now = 90_000_000;
    const ms = makeWork({
      id: 'ms-launch',
      kind: 'milestone',
      title: 'v0.1 Launch',
      status: 'active',
      derivedState: 'active',
      milestoneTotalCount: 4,
      milestoneDoneCount: 0,
      milestoneCompleted: false,
      subItems: [
        makeWork({
          id: 't-needs',
          parentId: 'ms-launch',
          milestoneId: 'ms-launch',
          milestoneTitle: 'v0.1 Launch',
          title: 'Approve migration',
          status: 'active',
          derivedState: 'needs_you',
          needsYouCount: 1,
        }),
        makeWork({
          id: 't-root-stuck',
          parentId: 'ms-launch',
          milestoneId: 'ms-launch',
          milestoneTitle: 'v0.1 Launch',
          title: 'Fix failing tests',
          status: 'active',
          derivedState: 'active',
          stuck: true,
          stuckReason: 'Check failed',
        }),
        makeWork({
          id: 't-downstream',
          parentId: 'ms-launch',
          milestoneId: 'ms-launch',
          milestoneTitle: 'v0.1 Launch',
          title: 'Wait on API deploy',
          status: 'pending',
          derivedState: 'pending',
          stuck: true,
          stuckReason: 'Blocked by dependency',
          isDownstreamBlockedOnly: true,
        }),
        makeWork({
          id: 't-running',
          parentId: 'ms-launch',
          milestoneId: 'ms-launch',
          milestoneTitle: 'v0.1 Launch',
          title: 'Build SwiftUI sheet',
          status: 'active',
          derivedState: 'working',
          working: true,
        }),
      ],
    });
    const readyTask = makeWork({
      id: 't-ready',
      title: 'Land auth PR',
      status: 'review',
      derivedState: 'review',
      verified: true,
      hasUnlandedWorktree: true,
    });

    const proj = buildNowProjection(makeFlowSnap([ms, readyTask]), [ms, readyTask], now);
    expect(proj.splitIntoSections).toBe(false);
    expect(proj.entries.map((e) => e.id)).toEqual(['work:t-needs', 'work:t-root-stuck', 'work:t-ready']);
    // Milestone container & downstream-blocked-only task never pollute Now!
    expect(proj.entries.find((e) => e.id.includes('ms-launch'))).toBeUndefined();
    expect(proj.entries.find((e) => e.id.includes('t-downstream'))).toBeUndefined();
    // Child task carries subtle milestone context
    expect(proj.entries[0]?.contextLabel).toBe('v0.1 Launch');
    expect(proj.entries[0]?.glyphTone).toBe('amber');
    expect(proj.entries[1]?.glyphTone).toBe('coral');
    expect(proj.entries[1]?.verb).toBe('Check failed');
    expect(proj.entries[2]?.glyphTone).toBe('emerald_ring');
    expect(proj.entries[2]?.verb).toBe('Ready to land');
    // Quiet running footer captures background concrete task
    expect(proj.runningCount).toBe(1);
    expect(proj.runningTasks.map((t) => t.id)).toEqual(['t-running']);

    // > 7 items splits cleanly into 2 monochrome sections (`Action needed` / `Ready to land`)
    const manyTasks = Array.from({ length: 8 }, (_, idx) =>
      makeWork({
        id: `t-many-${idx}`,
        title: `Task ${idx}`,
        status: idx < 5 ? 'blocked' : 'review',
        derivedState: idx < 5 ? 'blocked' : 'review',
        stuck: idx < 5 ? true : undefined,
        stuckReason: idx < 5 ? 'Check failed' : undefined,
      }),
    );
    const bigProj = buildNowProjection(makeFlowSnap(manyTasks), manyTasks, now);
    expect(bigProj.entries).toHaveLength(8);
    expect(bigProj.splitIntoSections).toBe(true);
    expect(bigProj.actionNeeded).toHaveLength(5);
    expect(bigProj.readyToLand).toHaveLength(3);
  });

  it('buildMilestonesProjection separates active milestones, auto-collapses completed & untouched upcoming milestones, keeps Other tasks & Completed disclosure, and exposes All repos filter only when > 1 repo', () => {
    const now = 91_000_000;
    const msActive = makeWork({
      id: 'ms-active',
      kind: 'milestone',
      title: 'v0.1 Launch',
      projectName: 'Multi-repo',
      status: 'active',
      milestoneTotalCount: 2,
      milestoneDoneCount: 1,
      milestoneCompleted: false,
      subItems: [
        makeWork({
          id: 't-a1',
          parentId: 'ms-active',
          projectKey: '/Users/oskar/backend',
          projectName: 'backend',
          title: 'Ship API',
          status: 'active',
          derivedState: 'working',
          working: true,
          activeBackends: ['codex'],
        }),
        makeWork({
          id: 't-a2',
          parentId: 'ms-active',
          projectKey: '/Users/oskar/ios',
          projectName: 'ios',
          title: 'Ship iOS sheet',
          status: 'done',
          derivedState: 'done',
        }),
      ],
    });
    const msCompleted = makeWork({
      id: 'ms-done',
      kind: 'milestone',
      title: 'Alpha Prep',
      status: 'active',
      milestoneTotalCount: 2,
      milestoneDoneCount: 2,
      milestoneCompleted: true,
      subItems: [],
    });
    const msUpcoming = makeWork({
      id: 'ms-upcoming',
      kind: 'milestone',
      title: 'v0.2 Polish',
      status: 'pending',
      milestoneTotalCount: 2,
      milestoneDoneCount: 0,
      milestoneCompleted: false,
      subItems: [
        makeWork({ id: 't-u1', parentId: 'ms-upcoming', projectKey: '/Users/oskar/ios', projectName: 'ios', status: 'pending' }),
        makeWork({ id: 't-u2', parentId: 'ms-upcoming', projectKey: '/Users/oskar/ios', projectName: 'ios', status: 'pending' }),
      ],
    });
    const looseOpen = makeWork({
      id: 't-loose-open',
      projectKey: '/Users/oskar/backend',
      projectName: 'backend',
      title: 'Fix README typo',
      status: 'pending',
    });
    const looseDone = makeWork({
      id: 't-loose-done',
      projectKey: '/Users/oskar/backend',
      projectName: 'backend',
      title: 'Clean old fixture',
      status: 'done',
      derivedState: 'done',
    });

    const all = [msActive, msCompleted, msUpcoming, looseOpen, looseDone];
    const proj = buildMilestonesProjection(all, { now });
    expect(proj.distinctRepos.map((r) => r.label)).toEqual(['backend', 'ios']);
    expect(proj.activeMilestones.map((m) => m.milestone.id)).toEqual(['ms-active']);
    expect(proj.activeMilestones[0]?.doneCount).toBe(1);
    expect(proj.activeMilestones[0]?.totalCount).toBe(2);
    expect(proj.activeMilestones[0]?.activeBackends).toEqual(['codex']);
    expect(proj.quietMilestones.map((m) => m.milestone.id)).toEqual(['ms-upcoming', 'ms-done']);
    expect(proj.quietMilestones[0]?.untouchedUpcoming).toBe(true);
    expect(proj.quietMilestones[1]?.completed).toBe(true);
    expect(proj.otherTasks.map((t) => t.id)).toEqual(['t-loose-open']);
    expect(proj.completedTasks.map((t) => t.id)).toEqual(['t-loose-done']);

    // Repo cycling & filtering matches multi-repo milestone by constituent child repo
    invalidateWorkHostContext();
    cycleWorkSelectedRepo(proj.distinctRepos);
    expect(workStore.get().selectedRepo).toBe('/Users/oskar/backend');
    const backendProj = buildMilestonesProjection(all, { selectedRepo: workStore.get().selectedRepo, now });
    expect(backendProj.activeMilestones.map((m) => m.milestone.id)).toEqual(['ms-active']);
    expect(backendProj.activeMilestones[0]?.openTasks.map((t) => t.id)).toEqual(['t-a1']);
    expect(backendProj.quietMilestones.map((m) => m.milestone.id)).toEqual([]); // ms-upcoming only has ios tasks

    // Store helpers for capture drawer & completed disclosure
    setWorkCaptureOpen(true);
    expect(workStore.get().captureOpen).toBe(true);
    setWorkCompletedExpanded(true);
    expect(workStore.get().completedExpanded).toBe(true);
    expect(workStore.get().showDone).toBe(true);

    // 1-dot calm micro-verbs and glyph tones
    expect(calmWorkRowMicroVerb(makeWork({ id: 'v1', needsYouCount: 1, derivedState: 'needs_you' }), now)).toBe('Approve');
    expect(calmWorkRowGlyphTone(makeWork({ id: 'v1', needsYouCount: 1, derivedState: 'needs_you' }), now)).toBe('amber');
    expect(calmWorkRowGlyphTone(makeWork({ id: 'v2', stuck: true, isDownstreamBlockedOnly: true }), now)).toBe('monochrome');
    expect(calmWorkRowGlyphTone(makeWork({ id: 'v3', verified: true, status: 'review', derivedState: 'review' }), now)).toBe('emerald_ring');
    invalidateWorkHostContext();
  });

  it('retires user-facing "Flow" labels in favor of "Tasks" across OrbitalStage, SummonBar, and WorkDetail', () => {
    const orbitalTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/OrbitalStage.tsx', import.meta.url)), 'utf8');
    const summonTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/SummonBar.tsx', import.meta.url)), 'utf8');
    const detailTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/WorkDetail.tsx', import.meta.url)), 'utf8');

    expect(orbitalTsx).toContain('Open Tasks');
    expect(orbitalTsx).toContain('>Tasks<');
    expect(orbitalTsx).not.toContain('Open Adaptive Flow');
    expect(orbitalTsx).not.toContain('>Flow<');
    expect(summonTsx).toContain('Tasks · Milestones');
    expect(summonTsx).not.toContain('Flow · Work');
    expect(detailTsx).toContain('<span>Tasks</span>');
  });

  it('audit regressions: P1 #1/#4/#5 and P2 #8/#9/#10/#11/#12/#14 across Now, Milestones, WorkDetail, Undo, and Light Opal contrast', () => {
    const now = 90_000_000;

    // P1 #1: Runtime decisions (`approval`, `question`, `plan`) linked to `done` or snoozed tasks MUST NEVER be dropped from `Now`!
    const doneTask = makeWork({
      id: 'w-done-linked',
      title: 'Finished task',
      status: 'done',
      derivedState: 'done',
      milestoneTitle: 'v0.1 Launch',
    });
    const snoozedTask = makeWork({
      id: 'w-snoozed-linked',
      title: 'Snoozed task',
      status: 'active',
      derivedState: 'working',
      snoozedUntil: now + 600_000,
    });
    const runtimeSnap: FlowSnapshot = {
      generatedAt: now,
      decisions: [
        {
          id: 'appr-on-done',
          kind: 'approval',
          sessionId: 's-1',
          sessionTitle: 'Worker 1',
          projectName: 'superspace',
          title: 'Approve rm command',
          summary: 'Needs approval',
          revision: '1',
          createdAt: now - 5_000,
          workId: 'w-done-linked',
        },
        {
          id: 'quest-on-snoozed',
          kind: 'question',
          sessionId: 's-2',
          sessionTitle: 'Worker 2',
          projectName: 'superspace',
          title: 'Clarify API shape',
          summary: 'Needs answer',
          revision: '1',
          createdAt: now - 4_000,
          workId: 'w-snoozed-linked',
        },
        {
          id: 'plan-on-done',
          kind: 'plan',
          sessionId: 's-3',
          sessionTitle: 'Worker 3',
          projectName: 'superspace',
          title: 'Review migration plan',
          summary: 'Needs plan review',
          revision: '1',
          createdAt: now - 3_000,
          workId: 'w-done-linked',
        },
      ],
      snoozed: [],
      outcomes: [],
      needsYouCount: 3,
      openDecisionCount: 3,
      workingCount: 0,
      streams: [],
      workItems: [doneTask, snoozedTask],
    };
    const nowFromLinked = buildNowProjection(runtimeSnap, [doneTask, snoozedTask], now);
    expect(nowFromLinked.entries.map((e) => e.id)).toEqual(['appr-on-done', 'quest-on-snoozed', 'plan-on-done']);
    expect(nowFromLinked.entries[0]?.contextLabel).toBe('v0.1 Launch');

    // P1 #4: Expanding then collapsing `Completed` resets `showDone: false`, and `Now` NEVER prefers stale cached items over fresh `flowSnapshot`!
    invalidateWorkHostContext();
    const staleCachedActive = makeWork({ id: 'w-live', title: 'Stale title', status: 'active', working: true });
    const cachedDone = makeWork({ id: 'w-old-done', title: 'Archived-era done', status: 'done', derivedState: 'done' });
    workStore.update((cur) => ({ ...cur, workItems: [staleCachedActive, cachedDone] }));
    setWorkCompletedExpanded(true);
    expect(workStore.get().completedExpanded).toBe(true);
    expect(workStore.get().showDone).toBe(true);
    setWorkCompletedExpanded(false);
    expect(workStore.get().completedExpanded).toBe(false);
    expect(workStore.get().showDone).toBe(false);
    // Pass-3 P2 #3: Collapsing `Completed` clears stale cached `workItems` so archived done items never flash on re-expand!
    expect(workStore.get().workItems).toBeNull();

    const freshLiveActive = makeWork({ id: 'w-live', title: 'Fresh snapshot title', status: 'review', derivedState: 'review' });
    const nowItems = resolveLiveWorkItemsForView([freshLiveActive], [staleCachedActive, cachedDone], { includeDone: false });
    expect(nowItems.map((i) => `${i.id}:${i.title}`)).toEqual(['w-live:Fresh snapshot title']);
    // Even while `Completed` IS expanded, live active items win over stale cached active items while retaining cached done items!
    const expandedItems = resolveLiveWorkItemsForView([freshLiveActive], [staleCachedActive, cachedDone], { includeDone: true });
    expect(expandedItems.map((i) => `${i.id}:${i.title}`)).toEqual([
      'w-live:Fresh snapshot title',
      'w-old-done:Archived-era done',
    ]);
    invalidateWorkHostContext();

    // P1 #5: `WorkDetail` hides/disables Goal launch controls on `kind === 'milestone'`
    const msDetail = makeWork({ id: 'ms-no-goal', kind: 'milestone', title: 'Q1 Launch', status: 'active' });
    const msActions = getWorkDetailActions(msDetail, now);
    expect(msActions.canRunAsGoal).toBe(false);
    expect(msActions.canRunAsGoalInWorktree).toBe(false);
    expect(msActions.canStartGoalOnThread).toBe(false);
    expect(msActions.goalLaunchMode).toBeNull();
    expect(msActions.canLandToBranch).toBe(false);

    // P2 #8: Actively `working` task with `hasUnlandedWorktree: true` MUST NOT claim "Ready to land" in Now or Milestones!
    const workingWithWorktree = makeWork({
      id: 'w-working-wt',
      title: 'Still implementing feature',
      status: 'active',
      derivedState: 'working',
      working: true,
      hasUnlandedWorktree: true,
    });
    expect(calmWorkRowMicroVerb(workingWithWorktree, now)).toBe('Running');
    const nowWorkingProj = buildNowProjection(null, [workingWithWorktree], now);
    expect(nowWorkingProj.entries).toHaveLength(0);
    expect(nowWorkingProj.runningTasks.map((t) => t.id)).toEqual(['w-working-wt']);

    // P2 #9: Canceling a milestone promotes its unfinished children into `Other tasks` so open work never vanishes!
    const canceledMs = makeWork({
      id: 'ms-canceled',
      kind: 'milestone',
      title: 'Canceled Milestone',
      status: 'canceled',
      subItems: [
        makeWork({ id: 't-promoted-1', parentId: 'ms-canceled', title: 'Still active child', status: 'active' }),
        makeWork({ id: 't-promoted-2', parentId: 'ms-canceled', title: 'Pending child', status: 'pending' }),
        makeWork({ id: 't-done-child', parentId: 'ms-canceled', title: 'Done child', status: 'done', derivedState: 'done' }),
      ],
    });
    const canceledProj = buildMilestonesProjection([canceledMs], { now });
    expect(canceledProj.activeMilestones).toHaveLength(0);
    expect(canceledProj.quietMilestones).toHaveLength(0);
    expect(canceledProj.otherTasks.map((t) => t.id)).toEqual(['t-promoted-1', 't-promoted-2']);
    expect(canceledProj.completedTasks.map((t) => t.id)).toEqual(['t-done-child']);

    // P2 #10: Selecting a repo matching a 2-repo milestone's own `projectKey` MUST NOT leak children from other repos!
    const twoRepoMs = makeWork({
      id: 'ms-two-repo',
      kind: 'milestone',
      title: 'Two-repo launch',
      projectKey: '/repos/alpha',
      projectName: 'alpha',
      status: 'active',
      milestoneTotalCount: 2,
      milestoneDoneCount: 0,
      subItems: [
        makeWork({ id: 't-alpha', parentId: 'ms-two-repo', projectKey: '/repos/alpha', projectName: 'alpha', status: 'active' }),
        makeWork({ id: 't-beta', parentId: 'ms-two-repo', projectKey: '/repos/beta', projectName: 'beta', status: 'active' }),
      ],
    });
    const alphaFiltered = buildMilestonesProjection([twoRepoMs], { selectedRepo: '/repos/alpha', now });
    expect(alphaFiltered.distinctRepos.map((r) => r.key)).toEqual(['/repos/alpha', '/repos/beta']);
    expect(alphaFiltered.activeMilestones).toHaveLength(1);
    expect(alphaFiltered.activeMilestones[0]?.openTasks.map((t) => t.id)).toEqual(['t-alpha']);
    expect(alphaFiltered.activeMilestones[0]?.totalCount).toBe(1);

    // P2 #11: When active repos drop to <= 1, a stale `selectedRepo` MUST be ignored so nothing is trapped!
    const singleRepoActive = makeWork({
      id: 't-only-alpha',
      projectKey: '/repos/alpha',
      projectName: 'alpha',
      status: 'active',
    });
    const untargetedLoose = makeWork({
      id: 't-no-repo',
      projectName: 'Workspace',
      status: 'pending',
    });
    const staleFilterProj = buildMilestonesProjection([singleRepoActive, untargetedLoose], {
      selectedRepo: '/repos/alpha',
      now,
    });
    expect(staleFilterProj.distinctRepos).toHaveLength(1);
    expect(staleFilterProj.otherTasks.map((t) => t.id)).toEqual(['t-only-alpha', 't-no-repo']);

    // P2 #12: Undo toast + ⌘Z shortcut live in FlowSurface (shared across Now & Milestones) with zero duplicate in WorkSurface
    const flowTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/FlowSurface.tsx', import.meta.url)), 'utf8');
    const workTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/WorkSurface.tsx', import.meta.url)), 'utf8');
    expect(flowTsx).toContain('work-undo-toast');
    expect(flowTsx).toContain('undoLastWorkMutation');
    expect(workTsx).not.toContain('work-undo-toast');
    expect(workTsx).not.toContain('undoLastWorkMutation');

    // P2 #14: Light Opal selected-row micro-verbs darken to `--text-2` (`#424245` -> 7.8:1 WCAG AA on `#e3e3e4`) in both light rules
    const flowCss = readFileSync(fileURLToPath(new URL('../web/src/construct/flowSurface.css', import.meta.url)), 'utf8');
    expect(flowCss).toContain(":root[data-theme='light'] .work-row.is-selected .work-row-signal");
    expect(flowCss).toContain(":root:not([data-theme='dark']) .work-row.is-selected .work-row-signal");
  });

  it('Pass-2 P2 #4/#5/#6/#7/#8 regressions: cache resurrection & dedup, ordinary parent repo filter, downstream review suppression, inherited parent approval dedup, and unlinked running footer parity', () => {
    const now = 95_000_000;

    // Pass-2 P2 #4: `resolveLiveWorkItemsForView` never resurrects an archived completed milestone or stale non-terminal children, and never duplicates IDs!
    const archivedCompletedMsInCache = makeWork({
      id: 'ms-archived-now',
      kind: 'milestone',
      title: 'Archived completed milestone',
      status: 'active',
      milestoneTotalCount: 1,
      milestoneDoneCount: 1,
      milestoneCompleted: true,
      subItems: [
        makeWork({ id: 't-stale-child', parentId: 'ms-archived-now', title: 'Stale cached child', status: 'done', derivedState: 'done' }),
      ],
    });
    const cachedDoneParentWithStaleActiveChild = makeWork({
      id: 't-done-parent',
      title: 'Done parent',
      status: 'done',
      derivedState: 'done',
      subItems: [
        makeWork({ id: 't-still-open', parentId: 't-done-parent', title: 'Stale active child', status: 'active' }),
        makeWork({ id: 't-promoted-live', parentId: 't-done-parent', title: 'Promoted to live', status: 'done', derivedState: 'done' }),
      ],
    });
    const livePromotedItem = makeWork({
      id: 't-promoted-live',
      title: 'Promoted to live (fresh)',
      status: 'active',
    });
    const mergedWithDone = resolveLiveWorkItemsForView(
      [livePromotedItem],
      [archivedCompletedMsInCache, cachedDoneParentWithStaleActiveChild],
      { includeDone: true },
    );
    expect(mergedWithDone.map((i) => i.id)).toEqual(['t-promoted-live', 't-done-parent']);
    const mergedDoneParent = mergedWithDone.find((i) => i.id === 't-done-parent')!;
    expect(mergedDoneParent.subItems).toEqual([]); // neither stale active child nor duplicate `t-promoted-live`!

    // Pass-2 P2 #5: Repo filter filters sub-children beneath ordinary task parents in `Other tasks`!
    const ordinaryParent = makeWork({
      id: 't-ord-parent',
      projectKey: '/repos/alpha',
      projectName: 'alpha',
      title: 'Ordinary Alpha parent',
      status: 'active',
      subItems: [
        makeWork({ id: 't-ord-sub-alpha', parentId: 't-ord-parent', projectKey: '/repos/alpha', projectName: 'alpha', status: 'active' }),
        makeWork({ id: 't-ord-sub-beta', parentId: 't-ord-parent', projectKey: '/repos/beta', projectName: 'beta', status: 'active' }),
      ],
    });
    const ordFiltered = buildMilestonesProjection([ordinaryParent], { selectedRepo: '/repos/alpha', now });
    expect(ordFiltered.otherTasks).toHaveLength(1);
    expect(ordFiltered.otherTasks[0]?.subItems.map((s) => s.id)).toEqual(['t-ord-sub-alpha']);

    // Pass-2 P2 #6: Downstream-blocked-only review/unlanded task MUST stay suppressed from `Now`!
    const downstreamReview = makeWork({
      id: 't-downstream-review',
      title: 'Review task whose dep reopened',
      status: 'review',
      derivedState: 'blocked',
      stuck: true,
      hasUnlandedWorktree: true,
      isDownstreamBlockedOnly: true,
    });
    const nowDownstreamReview = buildNowProjection(null, [downstreamReview], now);
    expect(nowDownstreamReview.entries).toHaveLength(0);

    // Pass-2 P2 #7: One child approval MUST NOT produce a duplicate `Approve` row for its parent via inherited attention!
    const childWithApproval = makeWork({
      id: 't-child-appr',
      parentId: 't-parent-inherited',
      title: 'Child needing approval',
      status: 'active',
      derivedState: 'needs_you',
      needsYouCount: 1,
    });
    const parentInherited = makeWork({
      id: 't-parent-inherited',
      title: 'Parent inheriting child attention',
      status: 'active',
      derivedState: 'needs_you',
      needsYouCount: 1,
      subItems: [childWithApproval],
    });
    const parentWithOwnGoalNeed = makeWork({
      id: 't-parent-own-need',
      title: 'Parent with own goal need',
      status: 'active',
      derivedState: 'needs_you',
      needsYouCount: 1,
      goalId: 'g-parent',
      goalStatus: 'needs_human',
      updatedAt: now - 1_000,
      subItems: [
        makeWork({
          id: 't-child-appr-2',
          parentId: 't-parent-own-need',
          title: 'Child 2 needing approval',
          status: 'active',
          derivedState: 'needs_you',
          needsYouCount: 1,
        }),
      ],
    });
    const apprSnap: FlowSnapshot = {
      generatedAt: now,
      decisions: [
        {
          id: 'fi-child-appr',
          kind: 'approval',
          sessionId: 's-child-1',
          sessionTitle: 'Child worker',
          projectName: 'superspace',
          title: 'Run deploy script',
          summary: 'Needs approval',
          revision: '1',
          createdAt: now - 2_000,
          workId: 't-child-appr',
        },
        {
          id: 'fi-child-appr-2',
          kind: 'approval',
          sessionId: 's-child-2',
          sessionTitle: 'Child worker 2',
          projectName: 'superspace',
          title: 'Run migration',
          summary: 'Needs approval',
          revision: '1',
          createdAt: now - 1_500,
          workId: 't-child-appr-2',
        },
      ],
      snoozed: [],
      outcomes: [],
      needsYouCount: 2,
      openDecisionCount: 2,
      workingCount: 0,
      streams: [],
      workItems: [parentInherited, parentWithOwnGoalNeed],
    };
    const nowDedup = buildNowProjection(apprSnap, [parentInherited, parentWithOwnGoalNeed], now);
    expect(nowDedup.entries.map((e) => e.id)).toEqual([
      'fi-child-appr',
      'fi-child-appr-2',
      'work:t-parent-own-need',
    ]);
    expect(nowDedup.entries.map((e) => e.id)).not.toContain('work:t-parent-inherited');

    // Pass-2 P2 #8: Unlinked working sessions appear inside `runningUnlinkedSessions` so `runningCount` ALWAYS equals expanded row count!
    const unlinkedRunningSnap: FlowSnapshot = {
      generatedAt: now,
      decisions: [],
      snoozed: [],
      outcomes: [],
      needsYouCount: 0,
      openDecisionCount: 0,
      workingCount: 2,
      streams: [],
      workItems: [],
      unlinkedActiveSessions: [
        {
          sessionId: 's-unlinked-1',
          title: 'Exploring logs',
          projectName: 'superspace',
          backend: 'claude',
          status: 'working',
          lastActivity: now - 1_000,
          summary: 'Scanning error traces',
        },
        {
          sessionId: 's-unlinked-2',
          title: 'Running benchmarks',
          projectName: 'backend',
          backend: 'codex',
          status: 'working',
          lastActivity: now - 500,
        },
        {
          sessionId: 's-unlinked-idle',
          title: 'Idle scratchpad',
          projectName: 'superspace',
          status: 'idle',
          lastActivity: now - 5_000,
        },
      ],
    };
    const nowUnlinked = buildNowProjection(unlinkedRunningSnap, [], now);
    expect(nowUnlinked.runningTasks).toHaveLength(0);
    expect(nowUnlinked.runningUnlinkedSessions.map((s) => s.sessionId)).toEqual(['s-unlinked-1', 's-unlinked-2']);
    expect(nowUnlinked.runningCount).toBe(
      nowUnlinked.runningTasks.length + nowUnlinked.runningUnlinkedSessions.length,
    );
    expect(nowUnlinked.runningCount).toBe(2);

    const flowTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/FlowSurface.tsx', import.meta.url)), 'utf8');
    expect(flowTsx).toContain('nowProjection().runningUnlinkedSessions');
    expect(flowTsx).toContain('const runningQuietCount = createMemo(() => nowProjection().runningCount);');
  });

  it('Pass-3 P2 #3/#4/#6 regressions: evicts archived done milestone from cache, filters subItemProgressById.rawSubItems by repo, and deduplicates parent Approve when canceled child session has live approval', async () => {
    const now = 98_000_000;

    // Pass-3 P2 #3: Archiving a `done` milestone evicts it from cached `workItems` immediately so re-expanding `Completed` never resurrects it!
    invalidateWorkHostContext();
    const doneMs = makeWork({
      id: 'ms-done-archive',
      kind: 'milestone',
      title: 'Finished Milestone',
      status: 'done',
      derivedState: 'done',
      revision: 2,
    });
    const otherDone = makeWork({ id: 't-other-done', title: 'Other Done', status: 'done', derivedState: 'done' });
    workStore.update((cur) => ({ ...cur, completedExpanded: true, showDone: true, workItems: [doneMs, otherDone] }));

    const fetchMock = vi.fn(async (input: RequestInfo | URL) => {
      const url = String(input);
      if (url.includes('/api/work/ms-done-archive/archive')) {
        return new Response(
          JSON.stringify({ workItem: { id: 'ms-done-archive', revision: 3, archivedAt: now } }),
          { status: 200, headers: { 'content-type': 'application/json' } },
        );
      }
      if (url.includes('/api/work')) {
        return new Response(JSON.stringify({ workItems: [otherDone] }), {
          status: 200,
          headers: { 'content-type': 'application/json' },
        });
      }
      return new Response(
        JSON.stringify({ generatedAt: now, decisions: [], snoozed: [], outcomes: [], streams: [], workingCount: 0, needsYouCount: 0, openDecisionCount: 0, workItems: [] }),
        { status: 200, headers: { 'content-type': 'application/json' } },
      );
    });
    vi.stubGlobal('fetch', fetchMock);
    try {
      await archiveWorkItem('ms-done-archive', 2, 'op-archive-done-ms', { item: doneMs, skipUndoToast: true });
      expect(workStore.get().workItems?.map((w) => w.id)).toEqual(['t-other-done']);
      setWorkCompletedExpanded(false);
      expect(workStore.get().workItems).toBeNull();
    } finally {
      vi.unstubAllGlobals();
      invalidateWorkHostContext();
    }

    // Pass-3 P2 #4: `subItemProgressById[id].rawSubItems` strictly honors active `selectedRepo`!
    const multiRepoParent = makeWork({
      id: 't-parent-multi',
      projectKey: '/repos/alpha',
      projectName: 'alpha',
      title: 'Parent with mixed completed children',
      status: 'active',
      subItems: [
        makeWork({ id: 'sub-alpha-done', parentId: 't-parent-multi', projectKey: '/repos/alpha', projectName: 'alpha', status: 'done', derivedState: 'done' }),
        makeWork({ id: 'sub-beta-done', parentId: 't-parent-multi', projectKey: '/repos/beta', projectName: 'beta', status: 'done', derivedState: 'done' }),
      ],
    });
    const betaActiveAnchor = makeWork({
      id: 't-beta-anchor',
      projectKey: '/repos/beta',
      projectName: 'beta',
      status: 'active',
    });
    const filteredProg = buildMilestonesProjection([multiRepoParent, betaActiveAnchor], {
      selectedRepo: '/repos/alpha',
      now,
    });
    const parentProgress = filteredProg.subItemProgressById['t-parent-multi'];
    expect(parentProgress?.rawSubItems.map((s) => s.id)).toEqual(['sub-alpha-done']);
    expect(parentProgress?.done).toBe(1);
    expect(parentProgress?.total).toBe(1);

    // Pass-3 P2 #6: Canceled child task (omitted from active subItems!) whose child session has a live pending approval
    // MUST NOT produce a duplicate parent `Approve` row in `Now`!
    const parentWithCanceledChildSession = makeWork({
      id: 't-parent-canceled-child',
      title: 'Parent task',
      status: 'active',
      derivedState: 'needs_you',
      needsYouCount: 1,
      delegateThread: 's-parent-main',
      sessionId: 's-parent-main',
      subItems: [], // canceled child omitted when includeDoneWork: false!
    });
    const canceledChildSnap: FlowSnapshot = {
      generatedAt: now,
      decisions: [
        {
          id: 'fi-canceled-child-appr',
          kind: 'approval',
          sessionId: 's-child-worker',
          sessionTitle: 'Canceled child worker',
          projectName: 'superspace',
          title: 'Child approval',
          summary: 'Needs approval',
          revision: '1',
          createdAt: now - 1_000,
          workId: 't-child-canceled',
        },
      ],
      snoozed: [],
      outcomes: [],
      needsYouCount: 1,
      openDecisionCount: 1,
      workingCount: 0,
      streams: [],
      workItems: [parentWithCanceledChildSession],
    };
    const sessionMap = new Map<string, SessionSummary>([
      [
        's-parent-main',
        {
          id: 's-parent-main',
          backend: 'claude',
          project: { key: '/repo', name: 'superspace', path: '/repo' },
          cwd: '/repo',
          title: 'Parent session',
          lastActivity: now - 2_000,
          size: 10,
          status: 'idle',
        },
      ],
      [
        's-child-worker',
        {
          id: 's-child-worker',
          parent: 's-parent-main',
          backend: 'codex',
          project: { key: '/repo', name: 'superspace', path: '/repo' },
          cwd: '/repo',
          title: 'Child session',
          lastActivity: now - 1_000,
          size: 10,
          status: 'waiting',
        },
      ],
    ]);
    const nowCanceledChild = buildNowProjection(
      canceledChildSnap,
      [parentWithCanceledChildSession],
      now,
      sessionMap,
    );
    expect(nowCanceledChild.entries.map((e) => e.id)).toEqual(['fi-canceled-child-appr']);
    expect(nowCanceledChild.entries.map((e) => e.id)).not.toContain('work:t-parent-canceled-child');

    // Pass-4 P2: Stale in-flight `fetchWorkItems({ includeDone: true })` resolving AFTER `setWorkCompletedExpanded(false)`
    // MUST NOT repopulate cleared `workStore.workItems`!
    invalidateWorkHostContext();
    setWorkCompletedExpanded(true);
    let resolveStaleFetch!: (res: Response) => void;
    const staleFetchMock = vi.fn(
      () =>
        new Promise<Response>((resolve) => {
          resolveStaleFetch = resolve;
        }),
    );
    vi.stubGlobal('fetch', staleFetchMock);
    try {
      const inFlight = fetchWorkItems({ includeDone: true });
      // User collapses `Completed` while `includeDone=1` request is still in-flight!
      setWorkCompletedExpanded(false);
      expect(workStore.get().workItems).toBeNull();
      // Now the stale pre-collapse response resolves -> MUST be discarded!
      resolveStaleFetch(
        new Response(JSON.stringify({ workItems: [doneMs] }), {
          status: 200,
          headers: { 'content-type': 'application/json' },
        }),
      );
      await inFlight;
      expect(workStore.get().workItems).toBeNull();
      expect(workStore.get().loading).toBe(false);

      // Pass-5 P2: Calling `setWorkCompletedExpanded(false)` when ALREADY false while a fetch is in-flight
      // MUST STILL clear `loading: false` (never leave `loading: true` stuck!).
      const inFlightWhileCollapsed = fetchWorkItems({ includeDone: true });
      expect(workStore.get().loading).toBe(true);
      setWorkCompletedExpanded(false);
      expect(workStore.get().loading).toBe(false);
      resolveStaleFetch(
        new Response(JSON.stringify({ workItems: [doneMs] }), {
          status: 200,
          headers: { 'content-type': 'application/json' },
        }),
      );
      await inFlightWhileCollapsed;
      expect(workStore.get().workItems).toBeNull();
      expect(workStore.get().loading).toBe(false);
    } finally {
      vi.unstubAllGlobals();
      invalidateWorkHostContext();
    }
  });
});
