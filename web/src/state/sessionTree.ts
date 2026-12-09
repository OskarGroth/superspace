// Pure navigation projection for Collapsed Workers & Session Grouping.
//
// Invariants (locked by 3-model council):
// - Immutable `SessionSummary.parent` and `SessionSummary.reviewOf` are the sole grouping links;
//   `handoffFrom` (continuation) is never nested.
// - Max visible nesting depth is 1: grandchildren and deeper descendants flatten under their
//   highest visible ancestor in the active Space, with cycle-safe bounded traversal.
// - Every actionable session (`needsOskar`) renders directly as a top-level row in `waiting`
//   (globally across `allSessions`, including unplaced sessions and archived sessions that still
//   hold live pending approvals) — never hidden behind collapse, never duplicated inside a group.
// - Parent/child relationships are resolved BEFORE partitioning `waiting`, so a waiting root
//   carries its non-waiting descendants with it rather than orphaning them.
// - Project sections key on `project.key` (never bare `project.name`) so colliding basenames
//   from distinct repos are never conflated.

import type { Artifact, Placement, SessionSummary } from '../../../shared/types.ts';
import { plainTitle } from '../format.ts';

export interface OrbitalItem {
  placement: Placement;
  artifact: Artifact;
  session?: SessionSummary;
}

/**
 * Sorts workspace items for the sidebar:
 * 1. Needs-you (`waiting`) threads first
 * 2. Active / working threads
 * 3. Remaining threads by recency (`lastActivity` / `updatedAt`)
 * 4. Non-thread artifacts (presented visuals, docs, previews) by `updatedAt`
 */
export function sortOrbitalItems(items: readonly OrbitalItem[]): OrbitalItem[] {
  const rank = (item: OrbitalItem): number => {
    if (item.artifact.kind !== 'thread') return 3;
    const status = item.session?.status;
    if (status === 'waiting') return 0;
    if (status === 'working') return 1;
    return 2;
  };
  const recency = (item: OrbitalItem): number =>
    item.artifact.kind === 'thread'
      ? (item.session?.lastActivity ?? item.artifact.updatedAt)
      : item.artifact.updatedAt;
  return [...items].sort((a, b) => {
    const tierDiff = rank(a) - rank(b);
    if (tierDiff !== 0) return tierDiff;
    const timeDiff = recency(b) - recency(a);
    if (timeDiff !== 0) return timeDiff;
    return a.placement.id.localeCompare(b.placement.id);
  });
}

export interface RailChildNode {
  item: OrbitalItem;
  /** Immediate parent title when flattened from depth > 1 (e.g., a grandchild). */
  viaParentTitle?: string;
  /** True when the child's repo differs from its visible root's repo. */
  crossProject?: boolean;
  /** True when this child is a read-only cross-model second-opinion review of its parent. */
  isReview?: boolean;
}

export interface RailRootNode {
  /** Space-placed item when present in the active Space; undefined for global-only waiting rows. */
  item?: OrbitalItem;
  /** Session summary (always defined for thread roots and global-only waiting rows). */
  session?: SessionSummary;
  /** Stable key for Solid `<For>` and collapse storage (sessionId for threads, placementId otherwise). */
  key: string;
  /** Non-waiting descendants flattened to depth 1 under this root, newest first. */
  children: RailChildNode[];
  /** Count of non-waiting descendants currently working (rolled-up activity hint only). */
  workingChildCount: number;
  /** Parent title hint shown for waiting children or promoted orphans whose parent exists. */
  parentTitle?: string;
  /** True when this is a global-only actionable row not placed in the active Space. */
  outsideSpace?: boolean;
  /** True when an archived session still holds a live pending approval. */
  archivedPending?: boolean;
}

export interface RailProjectGroup {
  /** Stable repo identity (`project.key`), avoiding basename collisions. */
  projectKey: string;
  /** Human-readable section heading (disambiguated only when two repos share a basename). */
  label: string;
  nodes: RailRootNode[];
}

export interface RailTree {
  /** All globally actionable sessions (`needsOskar`), top-level and never collapsed away. */
  waiting: RailRootNode[];
  /** Non-waiting roots grouped by `project.key`. */
  byProject: RailProjectGroup[];
  /** Maps any descendant sessionId to its visible root's key (for reveal-on-navigation). */
  childToRootKey: Map<string, string>;
  /** All root keys that currently have >= 1 collapsed child. */
  expandableRootKeys: Set<string>;
  /** All live non-archived session IDs (used to prune expansion storage without wiping roots whose only child temporarily entered Needs you). */
  liveSessionIds: Set<string>;
}

/** True when a session holds at least one live pending approval/question request. */
export function hasPendingApproval(s: SessionSummary | undefined): boolean {
  return Boolean(s && (s.pendingCount ?? 0) > 0);
}

/**
 * Single shared predicate for whether a session currently needs Oskar's attention.
 * Used identically by the left rail and `ChildBlockers` so the two surfaces never disagree.
 */
export function needsOskar(s: SessionSummary | undefined): boolean {
  if (!s) return false;
  return (
    s.status === 'waiting' ||
    (s.pendingCount ?? 0) > 0 ||
    (s.attention !== undefined && s.attention !== 'none')
  );
}

/**
 * True when a session must surface globally in `Needs you`:
 * non-archived actionable sessions, PLUS archived sessions that still hold a live pending request
 * (archiving does not stop a runner, so pending requests must remain discoverable).
 */
export function isGloballyActionable(s: SessionSummary | undefined): boolean {
  if (!s) return false;
  if (s.archived) return hasPendingApproval(s);
  return needsOskar(s);
}

/** Returns the immutable grouping parent for rail navigation (`parent` or `reviewOf`, never `handoffFrom`). */
export function lineageParent(s: SessionSummary | undefined): string | undefined {
  return s?.parent ?? s?.reviewOf;
}

/**
 * Walks `lineageParent(session)` upward with a visited set and hard iteration bound so self-links,
 * cycles, and deep chains always terminate. Returns the highest ancestor present in
 * `visibleIds` (excluding `sessionId` itself), or `undefined` if none exists.
 */
export function findVisibleRootId(
  sessionId: string,
  sessionById: ReadonlyMap<string, SessionSummary>,
  visibleIds: ReadonlySet<string>,
): string | undefined {
  const visited = new Set<string>([sessionId]);
  const maxSteps = Math.max(1, sessionById.size + 1);
  let cur = lineageParent(sessionById.get(sessionId));
  let highestVisible: string | undefined;

  for (let step = 0; step < maxSteps && cur; step++) {
    // If a cycle is detected anywhere along the chain, refuse to nest under the cycle
    // so mutual-parent nodes can never hide each other from the top-level list.
    if (visited.has(cur)) return undefined;
    visited.add(cur);
    const parentSession = sessionById.get(cur);
    if (!parentSession) break;
    if (visibleIds.has(cur)) {
      highestVisible = cur;
    }
    cur = lineageParent(parentSession);
  }

  return highestVisible;
}

function sessionActivity(node: { item?: OrbitalItem; session?: SessionSummary }): number {
  return node.session?.lastActivity ?? node.item?.artifact.updatedAt ?? 0;
}

function shortParentContext(
  session: SessionSummary | undefined,
  sessionById: ReadonlyMap<string, SessionSummary>,
): string | undefined {
  const pid = lineageParent(session);
  if (!pid || pid === session?.id) return undefined;
  const parent = sessionById.get(pid);
  if (!parent) return undefined;
  const title = plainTitle(parent.title);
  return title || undefined;
}

function disambiguateProjectLabel(key: string, name: string, duplicateNames: ReadonlySet<string>): string {
  if (!duplicateNames.has(name)) return name;
  const parts = key.split('/').filter(Boolean);
  if (parts.length >= 2) {
    return `${parts[parts.length - 2]}/${parts[parts.length - 1]}`;
  }
  return key || name;
}

/**
 * Projects Space-placed thread items + the complete post-delta `allSessions` map into
 * a cycle-safe, depth-1 rail tree with global actionable attention guarantees.
 */
export function buildRailTree(
  threadItems: readonly OrbitalItem[],
  allSessions: ReadonlyMap<string, SessionSummary>,
): RailTree {
  // Index visible thread items in the active Space by sessionId.
  const placedBySessionId = new Map<string, OrbitalItem>();
  const orphanArtifactThreads: OrbitalItem[] = [];
  for (const item of threadItems) {
    const sid = item.session?.id ?? item.artifact.sessionId;
    if (sid) {
      if (!placedBySessionId.has(sid)) placedBySessionId.set(sid, item);
    } else {
      orphanArtifactThreads.push(item);
    }
  }

  // Visible non-archived session IDs in this Space that can act as a rail root.
  const visibleRootCandidates = new Set<string>();
  for (const [sid, item] of placedBySessionId) {
    const s = item.session ?? allSessions.get(sid);
    if (s && s.archived) continue;
    visibleRootCandidates.add(sid);
  }

  // Step 1: Resolve lineage BEFORE partitioning `Needs you`, so a waiting root keeps its
  // non-waiting descendants attached rather than orphaning them.
  const childrenByRootId = new Map<string, RailChildNode[]>();
  const childToRootKey = new Map<string, string>();
  const attachedChildIds = new Set<string>();

  for (const [sid, item] of placedBySessionId) {
    const s = item.session ?? allSessions.get(sid);
    if (!s || s.archived) continue;
    // Actionable children NEVER fold under a parent — they surface directly in `Needs you`.
    if (isGloballyActionable(s)) continue;

    const rootId = findVisibleRootId(sid, allSessions, visibleRootCandidates);
    if (!rootId) continue;

    const rootSession = placedBySessionId.get(rootId)?.session ?? allSessions.get(rootId);
    const directParent = lineageParent(s);
    const viaParentTitle =
      directParent && directParent !== rootId ? shortParentContext(s, allSessions) : undefined;
    const crossProject = Boolean(
      rootSession && s.project.key && rootSession.project.key && s.project.key !== rootSession.project.key,
    );
    const isReview = Boolean(s.reviewOf);

    const list = childrenByRootId.get(rootId) ?? [];
    list.push({
      item,
      ...(viaParentTitle ? { viaParentTitle } : {}),
      ...(crossProject ? { crossProject: true } : {}),
      ...(isReview ? { isReview: true } : {}),
    });
    childrenByRootId.set(rootId, list);
    childToRootKey.set(sid, rootId);
    attachedChildIds.add(sid);
  }

  // Sort each root's children newest-first and count working descendants.
  const workingCountByRoot = new Map<string, number>();
  for (const [rootId, kids] of childrenByRootId) {
    kids.sort((a, b) => sessionActivity({ item: b.item, session: b.item.session }) - sessionActivity({ item: a.item, session: a.item.session }));
    let working = 0;
    for (const k of kids) {
      if (k.item.session?.status === 'working') working++;
    }
    workingCountByRoot.set(rootId, working);
  }

  const waiting: RailRootNode[] = [];
  const waitingSeenIds = new Set<string>();
  const expandableRootKeys = new Set<string>();

  const makePlacedNode = (sid: string, item: OrbitalItem, session?: SessionSummary): RailRootNode => {
    const kids = childrenByRootId.get(sid) ?? [];
    if (kids.length > 0) expandableRootKeys.add(sid);
    const parentTitle = shortParentContext(session, allSessions);
    return {
      item,
      session,
      key: sid,
      children: kids,
      workingChildCount: workingCountByRoot.get(sid) ?? 0,
      ...(parentTitle ? { parentTitle } : {}),
      ...(session?.archived && hasPendingApproval(session) ? { archivedPending: true } : {}),
    };
  };

  // Step 2: Populate global `Needs you` from the complete session map (independent of Space
  // placement, collapse, or archive when a live pending request exists).
  for (const s of allSessions.values()) {
    if (!isGloballyActionable(s)) continue;
    waitingSeenIds.add(s.id);
    const placed = placedBySessionId.get(s.id);
    if (placed) {
      waiting.push(makePlacedNode(s.id, placed, s));
    } else {
      const parentTitle = shortParentContext(s, allSessions);
      waiting.push({
        session: s,
        key: s.id,
        children: [],
        workingChildCount: 0,
        outsideSpace: true,
        ...(parentTitle ? { parentTitle } : {}),
        ...(s.archived && hasPendingApproval(s) ? { archivedPending: true } : {}),
      });
    }
  }
  waiting.sort((a, b) => sessionActivity(b) - sessionActivity(a));

  // Step 3: Populate non-waiting roots in the active Space, grouped by `project.key`.
  const projectMap = new Map<string, { name: string; nodes: RailRootNode[] }>();
  for (const [sid, item] of placedBySessionId) {
    if (waitingSeenIds.has(sid) || attachedChildIds.has(sid)) continue;
    const s = item.session ?? allSessions.get(sid);
    if (s?.archived) continue;
    const projectKey = s?.project.key || '__threads__';
    const projectName = s?.project.name || 'Threads';
    const entry = projectMap.get(projectKey) ?? { name: projectName, nodes: [] };
    entry.nodes.push(makePlacedNode(sid, item, s));
    projectMap.set(projectKey, entry);
  }

  for (const item of orphanArtifactThreads) {
    const entry = projectMap.get('__threads__') ?? { name: 'Threads', nodes: [] };
    entry.nodes.push({
      item,
      session: item.session,
      key: item.placement.id,
      children: [],
      workingChildCount: 0,
    });
    projectMap.set('__threads__', entry);
  }

  // Disambiguate section labels only when two distinct `project.key` values share a basename.
  const nameCounts = new Map<string, number>();
  for (const entry of projectMap.values()) {
    nameCounts.set(entry.name, (nameCounts.get(entry.name) ?? 0) + 1);
  }
  const duplicateNames = new Set<string>();
  for (const [name, count] of nameCounts) {
    if (count > 1) duplicateNames.add(name);
  }

  const byProject: RailProjectGroup[] = [];
  for (const [projectKey, entry] of projectMap) {
    entry.nodes.sort((a, b) => sessionActivity(b) - sessionActivity(a));
    byProject.push({
      projectKey,
      label: disambiguateProjectLabel(projectKey, entry.name, duplicateNames),
      nodes: entry.nodes,
    });
  }

  const liveSessionIds = new Set<string>();
  for (const s of allSessions.values()) {
    if (!s.archived) liveSessionIds.add(s.id);
  }

  return {
    waiting,
    byProject,
    childToRootKey,
    expandableRootKeys,
    liveSessionIds,
  };
}

/**
 * Returns all blocked descendant sessions (children, grandchildren, etc.) of `parentId`
 * using cycle-safe bounded traversal. Includes archived descendants that still hold live
 * pending approvals, and excludes any session already open on the stage (`excludeIds`).
 */
export function collectBlockedDescendants(
  parentId: string,
  sessions: readonly SessionSummary[],
  excludeIds?: ReadonlySet<string>,
): SessionSummary[] {
  if (!parentId || sessions.length === 0) return [];
  const byParent = new Map<string, SessionSummary[]>();
  for (const s of sessions) {
    const pid = lineageParent(s);
    if (!pid || pid === s.id) continue;
    const list = byParent.get(pid) ?? [];
    list.push(s);
    byParent.set(pid, list);
  }

  const visited = new Set<string>([parentId]);
  const queue: string[] = [parentId];
  const blocked: SessionSummary[] = [];

  for (let head = 0; head < queue.length && visited.size <= sessions.length + 1; head++) {
    const cur = queue[head]!;
    const kids = byParent.get(cur);
    if (!kids) continue;
    for (const child of kids) {
      if (visited.has(child.id)) continue;
      visited.add(child.id);
      // If this intermediate descendant is already open on the stage, it owns its own ChildBlockers
      // subtree — stop traversing through it so grandchildren never duplicate across two panes.
      if (excludeIds?.has(child.id)) continue;
      queue.push(child.id);
      if (isGloballyActionable(child)) {
        blocked.push(child);
      }
    }
  }

  blocked.sort((a, b) => b.lastActivity - a.lastActivity);
  return blocked;
}
