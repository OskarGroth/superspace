import { describe, expect, it } from 'vitest';
import type { Artifact, Placement, SessionSummary } from '../shared/types.ts';
import type { OrbitalItem } from '../web/src/state/sessionTree.ts';
import {
  loadExpandedRoots,
  railGroupsStorageKey,
  saveExpandedRoots,
} from '../web/src/state/railGroups.ts';
import {
  buildRailTree,
  collectBlockedDescendants,
  findVisibleRootId,
  needsOskar,
} from '../web/src/state/sessionTree.ts';

function makeSession(overrides: Partial<SessionSummary> & { id: string }): SessionSummary {
  return {
    project: overrides.project ?? { key: '/Users/demo/acme', name: 'acme', path: '/Users/demo/acme' },
    cwd: overrides.cwd ?? '/Users/demo/acme',
    title: overrides.title ?? `Session ${overrides.id}`,
    lastActivity: overrides.lastActivity ?? 1000,
    size: overrides.size ?? 10,
    status: overrides.status ?? 'idle',
    ...overrides,
  };
}

function makeItem(session: SessionSummary): OrbitalItem {
  const artifact: Artifact = {
    id: `thread:${session.id}`,
    kind: 'thread',
    title: session.title,
    sessionId: session.id,
    revision: 1,
    createdAt: 1,
    updatedAt: session.lastActivity,
  };
  const placement: Placement = {
    id: `pl-${session.id}`,
    spaceId: 'main',
    artifactId: artifact.id,
    x: 0,
    y: 0,
    w: 400,
    h: 500,
    z: 1,
    updatedAt: session.lastActivity,
  };
  return { placement, artifact, session };
}

function toMap(list: SessionSummary[]): Map<string, SessionSummary> {
  return new Map(list.map((s) => [s.id, s]));
}

describe('sessionTree projection', () => {
  it('promotes a waiting child directly to top-level Needs you without duplicating it under its parent', () => {
    const root = makeSession({ id: 'root', title: 'Lead', status: 'idle', lastActivity: 300 });
    const worker = makeSession({ id: 'w1', parent: 'root', title: 'Worker', status: 'working', lastActivity: 250 });
    const waitingChild = makeSession({
      id: 'w2',
      parent: 'root',
      title: 'Approval child',
      status: 'waiting',
      pendingCount: 1,
      attention: 'approval',
      lastActivity: 400,
    });
    const all = [root, worker, waitingChild];
    const tree = buildRailTree(all.map(makeItem), toMap(all));

    expect(tree.waiting.map((n) => n.key)).toEqual(['w2']);
    expect(tree.waiting[0]!.parentTitle).toBe('Lead');

    const rootNode = tree.byProject[0]!.nodes.find((n) => n.key === 'root');
    expect(rootNode).toBeDefined();
    expect(rootNode!.children.map((c) => c.item.session?.id)).toEqual(['w1']);
    expect(rootNode!.workingChildCount).toBe(1);
    expect(tree.childToRootKey.get('w1')).toBe('root');
    expect(tree.childToRootKey.has('w2')).toBe(false);
    // Root stays in liveSessionIds even if its only child temporarily enters Needs you.
    const onlyWaitingTree = buildRailTree([root, waitingChild].map(makeItem), toMap([root, waitingChild]));
    expect(onlyWaitingTree.expandableRootKeys.has('root')).toBe(false);
    expect(onlyWaitingTree.liveSessionIds.has('root')).toBe(true);
  });

  it('keeps non-waiting children attached when a waiting root moves into Needs you', () => {
    const root = makeSession({ id: 'root', status: 'waiting', pendingCount: 1, lastActivity: 500 });
    const childIdle = makeSession({ id: 'c1', parent: 'root', status: 'idle', lastActivity: 300 });
    const childWait = makeSession({ id: 'c2', parent: 'root', status: 'waiting', pendingCount: 1, lastActivity: 600 });
    const all = [root, childIdle, childWait];
    const tree = buildRailTree(all.map(makeItem), toMap(all));

    expect(tree.waiting.map((n) => n.key)).toEqual(['c2', 'root']);
    const waitingRoot = tree.waiting.find((n) => n.key === 'root')!;
    expect(waitingRoot.children.map((c) => c.item.session?.id)).toEqual(['c1']);
    expect(tree.byProject).toEqual([]);
  });

  it('flattens grandchildren to depth 1 and terminates safely on cycles and self-links', () => {
    const root = makeSession({ id: 'root', title: 'Root', lastActivity: 100 });
    const child = makeSession({ id: 'c1', parent: 'root', title: 'Child', lastActivity: 200 });
    const grand = makeSession({ id: 'g1', parent: 'c1', title: 'Grandchild', lastActivity: 300 });
    const cycA = makeSession({ id: 'cycA', parent: 'cycB', title: 'Cycle A', lastActivity: 50 });
    const cycB = makeSession({ id: 'cycB', parent: 'cycA', title: 'Cycle B', lastActivity: 40 });
    const self = makeSession({ id: 'self', parent: 'self', title: 'Self', lastActivity: 30 });
    const all = [root, child, grand, cycA, cycB, self];
    const map = toMap(all);

    expect(findVisibleRootId('self', map, new Set(['self']))).toBeUndefined();
    const tree = buildRailTree(all.map(makeItem), map);

    const rootNode = tree.byProject[0]!.nodes.find((n) => n.key === 'root')!;
    expect(rootNode.children.map((c) => c.item.session?.id)).toEqual(['g1', 'c1']);
    expect(rootNode.children[0]!.viaParentTitle).toBe('Child');

    // Self-linked and cyclic sessions all stay independently reachable at top-level (never lost).
    const topKeys = tree.byProject[0]!.nodes.map((n) => n.key);
    expect(topKeys).toContain('self');
    expect(topKeys).toContain('cycA');
    expect(topKeys).toContain('cycB');
  });

  it('promotes children whose parent is archived, missing, or unplaced; never nests by handoffFrom', () => {
    const archivedParent = makeSession({ id: 'arch', archived: true, lastActivity: 500 });
    const orphanOfArchived = makeSession({ id: 'c-arch', parent: 'arch', lastActivity: 400 });
    const orphanMissing = makeSession({ id: 'c-miss', parent: 'deleted-id', lastActivity: 350 });
    const source = makeSession({ id: 'src', lastActivity: 300 });
    const handedOff = makeSession({ id: 'ho', handoffFrom: 'src', lastActivity: 450 });
    const all = [archivedParent, orphanOfArchived, orphanMissing, source, handedOff];

    // Only non-archived items are placed in the Space.
    const placed = [orphanOfArchived, orphanMissing, source, handedOff].map(makeItem);
    const tree = buildRailTree(placed, toMap(all));

    const topIds = tree.byProject[0]!.nodes.map((n) => n.key);
    expect(topIds).toContain('c-arch');
    expect(topIds).toContain('c-miss');
    expect(topIds).toContain('src');
    expect(topIds).toContain('ho');
    expect(tree.byProject[0]!.nodes.find((n) => n.key === 'src')!.children).toEqual([]);
  });

  it('surfaces global actionable sessions even when unplaced or archived with live pending approval', () => {
    const activePlaced = makeSession({ id: 'p1', status: 'idle', lastActivity: 100 });
    const unplacedWaiting = makeSession({
      id: 'other-space',
      status: 'waiting',
      pendingCount: 1,
      attention: 'approval',
      lastActivity: 500,
    });
    const archivedPending = makeSession({
      id: 'arch-pending',
      archived: true,
      status: 'waiting',
      pendingCount: 1,
      attention: 'approval',
      lastActivity: 600,
    });
    const archivedQuiet = makeSession({
      id: 'arch-quiet',
      archived: true,
      status: 'idle',
      lastActivity: 700,
    });
    const all = [activePlaced, unplacedWaiting, archivedPending, archivedQuiet];
    const tree = buildRailTree([makeItem(activePlaced)], toMap(all));

    expect(tree.waiting.map((n) => n.key)).toEqual(['arch-pending', 'other-space']);
    expect(tree.waiting[0]!.archivedPending).toBe(true);
    expect(tree.waiting[0]!.outsideSpace).toBe(true);
    expect(tree.waiting[1]!.outsideSpace).toBe(true);
  });

  it('groups roots by project.key (disambiguating duplicate basenames) and keeps cross-project child under root', () => {
    const repoA = { key: '/work/client-a/web', name: 'web', path: '/work/client-a/web' };
    const repoB = { key: '/work/client-b/web', name: 'web', path: '/work/client-b/web' };
    const rootA = makeSession({ id: 'a', project: repoA, lastActivity: 300 });
    const crossChild = makeSession({ id: 'a-child', parent: 'a', project: repoB, lastActivity: 250 });
    const rootB = makeSession({ id: 'b', project: repoB, lastActivity: 200 });
    const all = [rootA, crossChild, rootB];
    const tree = buildRailTree(all.map(makeItem), toMap(all));

    expect(tree.byProject.map((g) => g.projectKey)).toEqual([repoA.key, repoB.key]);
    expect(tree.byProject.map((g) => g.label)).toEqual(['client-a/web', 'client-b/web']);
    const groupA = tree.byProject.find((g) => g.projectKey === repoA.key)!;
    expect(groupA.nodes[0]!.children[0]!.item.session?.id).toBe('a-child');
    expect(groupA.nodes[0]!.children[0]!.crossProject).toBe(true);
  });

  it('collectBlockedDescendants finds waiting grandchildren, honors stage exclusion, and includes archived pending', () => {
    const root = makeSession({ id: 'root' });
    const child = makeSession({ id: 'c1', parent: 'root', status: 'working' });
    const grand = makeSession({ id: 'g1', parent: 'c1', status: 'waiting', pendingCount: 1, lastActivity: 500 });
    const openChild = makeSession({ id: 'c2', parent: 'root', status: 'waiting', pendingCount: 1, lastActivity: 600 });
    const archivedPending = makeSession({
      id: 'c3',
      parent: 'root',
      archived: true,
      status: 'waiting',
      pendingCount: 1,
      lastActivity: 400,
    });
    const all = [root, child, grand, openChild, archivedPending];

    const found = collectBlockedDescendants('root', all, new Set(['c2']));
    expect(found.map((s) => s.id)).toEqual(['g1', 'c3']);
    // When intermediate child c1 is also open on stage, c1 owns grandchild g1 so root does not duplicate it.
    const rootWithOpenChild = collectBlockedDescendants('root', all, new Set(['c1', 'c2']));
    expect(rootWithOpenChild.map((s) => s.id)).toEqual(['c3']);
    const childOwnBlockers = collectBlockedDescendants('c1', all, new Set(['root', 'c2']));
    expect(childOwnBlockers.map((s) => s.id)).toEqual(['g1']);
    expect(needsOskar(grand)).toBe(true);
    expect(needsOskar(child)).toBe(false);
  });

  it('persists expanded root keys per host and space in storage', () => {
    const bag = new Map<string, string>();
    const storage = {
      getItem: (k: string) => bag.get(k) ?? null,
      setItem: (k: string, v: string) => {
        bag.set(k, v);
      },
      removeItem: (k: string) => {
        bag.delete(k);
      },
    } as unknown as Storage;

    expect(railGroupsStorageKey('main', 'studio.ts.net')).toBe('superspace.railExpanded:studio.ts.net:main');
    saveExpandedRoots('main', ['root-1', 'root-2'], storage, 'studio.ts.net');
    expect(loadExpandedRoots('main', storage, 'studio.ts.net')).toEqual(['root-1', 'root-2']);
    expect(loadExpandedRoots('other', storage, 'studio.ts.net')).toEqual([]);
    saveExpandedRoots('main', [], storage, 'studio.ts.net');
    expect(bag.has('superspace.railExpanded:studio.ts.net:main')).toBe(false);
  });
});
