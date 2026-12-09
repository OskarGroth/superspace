// Plain-TypeScript state manager for Construct Spaces, artifacts, placements, edges, and undo.
// Scopes pending mutations, debounced persistence, warm cache, and undo stacks strictly per Space
// so rapid Space switching never corrupts active state or drops in-flight edits.

import type { Artifact, ArtifactKind, EdgeRelation, Placement, Space, SpaceEdge, SpaceSnapshot } from '../../../shared/types.ts';
import { post } from '../api.ts';
import { Store } from '../state/store.ts';
import { UndoStack, type PlacementDelta } from './spatial.ts';

export type SpaceLayoutMode = 'workbench' | 'strip' | 'canvas';

export interface ConstructState {
  loaded: boolean;
  spaceId: string;
  spaces: Space[];
  artifacts: Artifact[];
  placements: Placement[];
  edges: SpaceEdge[];
  /** Warm snapshot cache keyed by spaceId (powers 0ms Space switches and Mission Control). */
  snapshots: Record<string, SpaceSnapshot>;
  error?: string;
}

const DEFAULT_SPACE = 'main';
const LAYOUT_PREFIX = 'superspace.spaceLayout.';

export function loadSpaceLayout(spaceId: string): SpaceLayoutMode {
  try {
    const raw = localStorage.getItem(`${LAYOUT_PREFIX}${spaceId}`);
    if (raw === 'workbench' || raw === 'strip' || raw === 'canvas') return raw;
  } catch {
    // Ignore storage failures.
  }
  return 'workbench';
}

export function saveSpaceLayout(spaceId: string, mode: SpaceLayoutMode): void {
  try {
    localStorage.setItem(`${LAYOUT_PREFIX}${spaceId}`, mode);
  } catch {
    // Ignore storage failures.
  }
}

export class ConstructController {
  readonly store = new Store<ConstructState>({
    loaded: false,
    spaceId: DEFAULT_SPACE,
    spaces: [],
    artifacts: [],
    placements: [],
    edges: [],
    snapshots: {},
  });
  private undoStacks = new Map<string, UndoStack>();
  private saveTimers = new Map<string, number>();
  private pendingSaves = new Map<string, { spaceId: string; placement: Placement }>();
  private inFlightSaves = new Map<string, Set<Promise<void>>>();
  private spaceMutationEpoch = new Map<string, number>();
  private loadSeqBySpace = new Map<string, number>();

  private cancelPendingSavesForSpace(spaceId: string): number {
    const nextEpoch = (this.spaceMutationEpoch.get(spaceId) ?? 0) + 1;
    this.spaceMutationEpoch.set(spaceId, nextEpoch);
    const prefix = `${spaceId}:`;
    for (const [key, timer] of this.saveTimers) {
      if (key.startsWith(prefix)) {
        window.clearTimeout(timer);
        this.saveTimers.delete(key);
      }
    }
    for (const key of this.pendingSaves.keys()) {
      if (key.startsWith(prefix)) this.pendingSaves.delete(key);
    }
    return nextEpoch;
  }

  private undoFor(spaceId: string): UndoStack {
    let stack = this.undoStacks.get(spaceId);
    if (!stack) {
      stack = new UndoStack(50);
      this.undoStacks.set(spaceId, stack);
    }
    return stack;
  }

  pushUndo(spaceId: string, deltas: PlacementDelta[]): void {
    if (deltas.length) this.undoFor(spaceId).push(deltas);
  }

  async load(spaceId = this.store.get().spaceId): Promise<void> {
    const seq = (this.loadSeqBySpace.get(spaceId) ?? 0) + 1;
    this.loadSeqBySpace.set(spaceId, seq);
    try {
      const res = await fetch(`/api/spaces?space=${encodeURIComponent(spaceId)}`);
      if (!res.ok) throw new Error(`Could not load space (${res.status})`);
      const snap = (await res.json()) as SpaceSnapshot;
      if (this.loadSeqBySpace.get(spaceId) !== seq) return;

      // Preserve any locally pending unsaved placement edits for this Space so a concurrent load never snaps them back.
      const mergedPlacements = snap.placements.map((p) => {
        const pending = this.pendingSaves.get(`${snap.space.id}:${p.id}`);
        return pending ? pending.placement : p;
      });
      const mergedSnap: SpaceSnapshot = { ...snap, placements: mergedPlacements };

      this.store.update((prev) => {
        const snapshots = { ...prev.snapshots, [snap.space.id]: mergedSnap };
        if (prev.spaceId !== snap.space.id) {
          return { ...prev, spaces: snap.spaces, snapshots };
        }
        return {
          loaded: true,
          spaceId: snap.space.id,
          spaces: snap.spaces,
          artifacts: mergedSnap.artifacts,
          placements: mergedSnap.placements,
          edges: mergedSnap.edges,
          snapshots,
        };
      });
    } catch (err) {
      if (this.loadSeqBySpace.get(spaceId) !== seq) return;
      if (this.store.get().spaceId === spaceId) {
        this.store.update((s) => ({ ...s, loaded: true, error: (err as Error).message }));
      }
    }
  }

  /** Refreshes snapshots for every Space in parallel (used by Mission Control). */
  async loadAllSpaces(): Promise<void> {
    const spaces = this.store.get().spaces;
    if (!spaces.length) {
      await this.load();
      return;
    }
    await Promise.all(spaces.map((sp) => this.load(sp.id)));
  }

  async switchSpace(spaceId: string): Promise<void> {
    const cur = this.store.get();
    if (spaceId === cur.spaceId && cur.loaded) return;
    const cached = cur.snapshots[spaceId];
    if (cached) {
      this.store.update((s) => ({
        ...s,
        loaded: true,
        spaceId,
        artifacts: cached.artifacts,
        placements: cached.placements,
        edges: cached.edges,
        error: undefined,
      }));
    } else {
      // Cold switch: clear previous Space's items immediately so stale data is never shown or mutated under the new Space.
      this.store.update((s) => ({
        ...s,
        loaded: false,
        spaceId,
        artifacts: [],
        placements: [],
        edges: [],
        error: undefined,
      }));
    }
    await this.load(spaceId);
  }

  async createSpace(name: string): Promise<Space> {
    const { space } = await post<{ space: Space }>('/api/spaces', { name });
    await this.switchSpace(space.id);
    return space;
  }

  /** Optimistically updates a placement in memory and persists it (scoped strictly to targetSpace). */
  patchPlacement(
    placementId: string,
    patch: Partial<Pick<Placement, 'x' | 'y' | 'w' | 'h' | 'z' | 'pinned' | 'collapsed'>>,
    immediate = false,
    spaceId = this.store.get().spaceId,
  ): void {
    let updatedPlacement: Placement | undefined;
    this.store.update((s) => {
      const updateList = (list: Placement[]) =>
        list.map((p) => {
          if (p.id !== placementId) return p;
          updatedPlacement = { ...p, ...patch, updatedAt: Date.now() };
          return updatedPlacement;
        });

      const cached = s.snapshots[spaceId];
      const nextCachedPlacements = cached ? updateList(cached.placements) : undefined;
      const nextActivePlacements = s.spaceId === spaceId ? updateList(s.placements) : s.placements;
      return {
        ...s,
        placements: nextActivePlacements,
        snapshots: cached && nextCachedPlacements ? { ...s.snapshots, [spaceId]: { ...cached, placements: nextCachedPlacements } } : s.snapshots,
      };
    });

    if (!updatedPlacement) return;
    const saveKey = `${spaceId}:${placementId}`;
    const epoch = this.spaceMutationEpoch.get(spaceId) ?? 0;
    this.pendingSaves.set(saveKey, { spaceId, placement: updatedPlacement });

    const prevTimer = this.saveTimers.get(saveKey);
    if (prevTimer !== undefined) window.clearTimeout(prevTimer);

    const persist = () => {
      this.saveTimers.delete(saveKey);
      if ((this.spaceMutationEpoch.get(spaceId) ?? 0) !== epoch) return;
      const entry = this.pendingSaves.get(saveKey);
      if (!entry) return;
      const cur = entry.placement;
      let bucket = this.inFlightSaves.get(entry.spaceId);
      if (!bucket) {
        bucket = new Set();
        this.inFlightSaves.set(entry.spaceId, bucket);
      }
      const req = post(`/api/spaces/${encodeURIComponent(entry.spaceId)}/placements/${encodeURIComponent(placementId)}`, {
        x: cur.x,
        y: cur.y,
        w: cur.w,
        h: cur.h,
        z: cur.z,
        pinned: !!cur.pinned,
        collapsed: !!cur.collapsed,
      })
        .then(() => {
          if (this.pendingSaves.get(saveKey)?.placement === cur) this.pendingSaves.delete(saveKey);
        })
        .catch((err: Error) => {
          if (this.pendingSaves.get(saveKey)?.placement === cur) this.pendingSaves.delete(saveKey);
          if (this.store.get().spaceId === entry.spaceId) {
            this.store.update((s) => ({ ...s, error: err.message }));
          }
        })
        .finally(() => {
          bucket?.delete(req);
        });
      bucket.add(req);
    };

    if (immediate) persist();
    else this.saveTimers.set(saveKey, window.setTimeout(persist, 180));
  }

  /** Reorders a pane left (-1) or right (+1) in the ordered strip by swapping x/y coordinates cleanly. */
  reorderPlacement(placementId: string, orderedIds: string[], delta: -1 | 1): void {
    const spaceId = this.store.get().spaceId;
    const idx = orderedIds.indexOf(placementId);
    const targetIdx = idx + delta;
    if (idx < 0 || targetIdx < 0 || targetIdx >= orderedIds.length) return;
    const otherId = orderedIds[targetIdx]!;
    const list = this.store.get().placements;
    const a = list.find((p) => p.id === placementId);
    const b = list.find((p) => p.id === otherId);
    if (!a || !b) return;
    const ax = a.x;
    const ay = a.y;
    const bx = b.x;
    const by = b.y;
    if (ax === bx && ay === by) {
      this.patchPlacement(a.id, { x: bx + delta * 480 }, true, spaceId);
    } else {
      this.patchPlacement(a.id, { x: bx, y: by }, true, spaceId);
      this.patchPlacement(b.id, { x: ax, y: ay }, true, spaceId);
    }
  }

  bringToFront(placementId: string): void {
    const s = this.store.get();
    const maxZ = s.placements.reduce((m, p) => Math.max(m, p.z), 0);
    const target = s.placements.find((p) => p.id === placementId);
    if (!target || target.z >= maxZ) return;
    this.patchPlacement(placementId, { z: maxZ + 1 }, true, s.spaceId);
  }

  async summonArtifact(opts: {
    kind: ArtifactKind;
    title: string;
    sessionId?: string;
    content?: string;
    interactive?: boolean;
    preview?: { port: number; path?: string };
    file?: { path: string };
    nearArtifactId?: string;
    relation?: EdgeRelation;
    x?: number;
    y?: number;
    w?: number;
    h?: number;
  }): Promise<{ artifact: Artifact; placement: Placement; edge?: SpaceEdge }> {
    const targetSpace = this.store.get().spaceId;
    const res = await post<{ artifact: Artifact; placement: Placement; edge?: SpaceEdge }>(
      `/api/spaces/${encodeURIComponent(targetSpace)}/artifacts`,
      opts,
    );
    this.store.update((s) => {
      const mergeSnap = (arts: Artifact[], pls: Placement[], eds: SpaceEdge[]) => ({
        artifacts: [...arts.filter((a) => a.id !== res.artifact.id), res.artifact],
        placements: [...pls.filter((p) => p.id !== res.placement.id), res.placement],
        edges: res.edge ? [...eds.filter((e) => e.id !== res.edge!.id), res.edge] : eds,
      });
      const cached = s.snapshots[targetSpace];
      const nextCached = cached ? { ...cached, ...mergeSnap(cached.artifacts, cached.placements, cached.edges) } : undefined;
      const activePatch = s.spaceId === targetSpace ? mergeSnap(s.artifacts, s.placements, s.edges) : {};
      return {
        ...s,
        ...activePatch,
        snapshots: nextCached ? { ...s.snapshots, [targetSpace]: nextCached } : s.snapshots,
      };
    });
    return res;
  }

  async updateArtifact(artifactId: string, patch: { title?: string; content?: string }): Promise<Artifact> {
    const targetSpace = this.store.get().spaceId;
    const { artifact } = await post<{ artifact: Artifact }>(
      `/api/spaces/${encodeURIComponent(targetSpace)}/artifacts/${encodeURIComponent(artifactId)}`,
      patch,
    );
    this.store.update((s) => {
      const nextSnapshots: Record<string, SpaceSnapshot> = {};
      for (const [sid, snap] of Object.entries(s.snapshots)) {
        nextSnapshots[sid] = {
          ...snap,
          artifacts: snap.artifacts.map((a) => (a.id === artifact.id ? artifact : a)),
        };
      }
      return {
        ...s,
        artifacts: s.artifacts.map((a) => (a.id === artifact.id ? artifact : a)),
        snapshots: nextSnapshots,
      };
    });
    return artifact;
  }

  /** Human-authenticated review action (Proceed / Request changes / Confirm decision) on a reviewable artifact. */
  async reviewArtifact(
    artifactId: string,
    body: {
      action: 'approve' | 'changes_requested' | 'decide';
      note?: string;
      optionId?: string;
      expectedRevision: number;
      clientId?: string;
    },
  ): Promise<{ artifact: Artifact; delivered?: boolean; deliveryError?: string }> {
    const res = await post<{ artifact: Artifact; delivered?: boolean; deliveryError?: string }>(
      `/api/artifacts/${encodeURIComponent(artifactId)}/review`,
      body,
    );
    if (res.artifact) {
      this.store.update((s) => {
        const nextSnapshots: Record<string, SpaceSnapshot> = {};
        for (const [sid, snap] of Object.entries(s.snapshots)) {
          nextSnapshots[sid] = {
            ...snap,
            artifacts: snap.artifacts.map((a) => (a.id === res.artifact.id ? res.artifact : a)),
          };
        }
        return {
          ...s,
          artifacts: s.artifacts.map((a) => (a.id === res.artifact.id ? res.artifact : a)),
          snapshots: nextSnapshots,
        };
      });
    }
    await this.load(this.store.get().spaceId);
    return res;
  }

  async removePlacement(placementId: string): Promise<void> {
    const s = this.store.get();
    const targetSpace = s.spaceId;
    const target = s.placements.find((p) => p.id === placementId);
    if (!target) return;

    const saveKey = `${targetSpace}:${placementId}`;
    const timer = this.saveTimers.get(saveKey);
    if (timer !== undefined) window.clearTimeout(timer);
    this.saveTimers.delete(saveKey);
    this.pendingSaves.delete(saveKey);

    this.store.update((cur) => {
      const filterSnap = (pls: Placement[], eds: SpaceEdge[]) => ({
        placements: pls.filter((p) => p.id !== placementId),
        edges: eds.filter((e) => e.fromId !== target.artifactId && e.toId !== target.artifactId),
      });
      const cached = cur.snapshots[targetSpace];
      const nextCached = cached ? { ...cached, ...filterSnap(cached.placements, cached.edges) } : undefined;
      const activePatch = cur.spaceId === targetSpace ? filterSnap(cur.placements, cur.edges) : {};
      return {
        ...cur,
        ...activePatch,
        snapshots: nextCached ? { ...cur.snapshots, [targetSpace]: nextCached } : cur.snapshots,
      };
    });
    await post(`/api/spaces/${encodeURIComponent(targetSpace)}/placements/${encodeURIComponent(placementId)}/remove`, {});
  }

  async tidy(includePinned = false): Promise<Placement[]> {
    const s = this.store.get();
    const targetSpace = s.spaceId;
    const beforeMap = new Map(s.placements.map((p) => [p.id, { x: p.x, y: p.y, w: p.w, h: p.h }]));
    // Cancel pending debounced placement saves and wait for any already-in-flight save to finish
    // before tidying so an older placement POST can never overwrite the tidied coordinates.
    this.cancelPendingSavesForSpace(targetSpace);
    const inFlight = this.inFlightSaves.get(targetSpace);
    if (inFlight && inFlight.size > 0) {
      await Promise.allSettled(inFlight);
    }
    const { placements } = await post<{ placements: Placement[] }>(
      `/api/spaces/${encodeURIComponent(targetSpace)}/tidy`,
      { includePinned },
    );
    const deltas: PlacementDelta[] = [];
    for (const p of placements) {
      const before = beforeMap.get(p.id);
      if (before && (before.x !== p.x || before.y !== p.y || before.w !== p.w || before.h !== p.h)) {
        deltas.push({ id: p.id, before, after: { x: p.x, y: p.y, w: p.w, h: p.h } });
      }
    }
    this.pushUndo(targetSpace, deltas);
    this.store.update((cur) => {
      const cached = cur.snapshots[targetSpace];
      return {
        ...cur,
        placements: cur.spaceId === targetSpace ? placements : cur.placements,
        snapshots: cached ? { ...cur.snapshots, [targetSpace]: { ...cached, placements } } : cur.snapshots,
      };
    });
    return placements;
  }

  undo(): void {
    const spaceId = this.store.get().spaceId;
    const batch = this.undoFor(spaceId).undo();
    if (!batch) return;
    for (const d of batch) this.patchPlacement(d.id, d.before, true, spaceId);
  }

  redo(): void {
    const spaceId = this.store.get().spaceId;
    const batch = this.undoFor(spaceId).redo();
    if (!batch) return;
    for (const d of batch) this.patchPlacement(d.id, d.after, true, spaceId);
  }
}

export const construct = new ConstructController();

export function reviewArtifact(
  artifactId: string,
  body: {
    action: 'approve' | 'changes_requested' | 'decide';
    note?: string;
    optionId?: string;
    expectedRevision: number;
    clientId?: string;
  },
): Promise<{ artifact: Artifact; delivered?: boolean; deliveryError?: string }> {
  return construct.reviewArtifact(artifactId, body);
}
