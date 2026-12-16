// Unit tests for Wave 2A-Web: Solid 2 Web Flow `Focus | Work`, Work Ledger store & API actions,
// Proof-First WorkDetail action availability, 409 stale-revision auto-refresh,
// legacy `mission` layout migration, and MissionBoard / GoalStrip subtraction guardrails.

import { existsSync, readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { FlowSnapshot, FlowWorkItem, WorkItem, WorkspaceSpec } from '../shared/types.ts';
import { closeFlow, flowStore, initialFlowState } from '../web/src/state/flow.ts';
import { pair } from '../web/src/state/key.ts';
import {
  archiveWorkItem,
  collapseRunningWork,
  createWorkItem,
  fetchWorkItems,
  findWorkItemById,
  flattenVisibleWorkIds,
  getWorkDetailActions,
  groupWorkItems,
  initialWorkState,
  launchGoalOnWorkItem,
  openWorkItemDetail,
  promoteSessionToWork,
  resolvePrimaryWorkProofRef,
  resolveSelectedWorkId,
  setWorkShowDone,
  stepWorkItemId,
  trailingWorkSignal,
  updateWorkItem,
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
      'Ready for review',
      'Blocked',
      'In progress',
      'Pending',
    ]);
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
    expect(byProject.groups.find((g) => g.label === 'Alpha')?.tone).toBe('neutral');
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
    expect(workStore.get().staleNotice).toMatch(/refreshed/i);
    expect(workStore.get().workItems?.[0]?.revision).toBe(2);
    expect(flowStore.get().snapshot?.workItems?.[0]?.revision).toBe(2);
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

    // FlowSurface: Focus | Work (zero Overview, zero Stack | Feed, zero Display Options popover)
    expect(flowTsx).toContain("setFlowDisplayMode('work')");
    expect(flowTsx).toContain('<WorkSurface');
    expect(flowTsx).not.toContain('Overview');
    expect(flowTsx).not.toContain('Display Options');
    expect(flowTsx).not.toMatch(/Stack\s*\|\s*Feed/);

    // WorkSurface: calm rows with zero trailing mutating buttons, zero <kbd>, full keyboard grammar
    expect(workSurfaceTsx).toContain('Status');
    expect(workSurfaceTsx).toContain('Project');
    expect(workSurfaceTsx).toContain('Show done');
    expect(workSurfaceTsx).toContain('Add work…');
    expect(workSurfaceTsx).toContain('Run as Goal in worktree');
    expect(workSurfaceTsx).toContain('Running in background');
    expect(workSurfaceTsx).toContain('Other active sessions');
    expect(workSurfaceTsx).toContain('Promote to Work');
    expect(workSurfaceTsx).not.toContain('<kbd');
    expect(workSurfaceTsx).not.toContain('Archive');
    expect(workSurfaceTsx).not.toContain('Mark Done');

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
