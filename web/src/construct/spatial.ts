// Spatial culling, semantic zoom (LOD with hysteresis), live-island budgets, and undo history
// for the Construct substrate. Pure TypeScript so tests run directly in Node without a browser.

import type { Placement } from '../../../shared/types.ts';
import type { Camera } from './camera.ts';

export type ZoomTier = 'constellation' | 'chip' | 'preview' | 'live';

/** Hard cap on simultaneously mounted live interactive islands (chat/diff/iframe) to keep memory flat. */
export const MAX_LIVE_ISLANDS = 8;

/**
 * Semantic zoom tier with hysteresis so crossing a threshold never flickers back and forth.
 */
export function computeLod(zoom: number, prev: ZoomTier): ZoomTier {
  if (prev === 'constellation') {
    if (zoom > 0.32) return computeLod(zoom, 'chip');
    return 'constellation';
  }
  if (prev === 'chip') {
    if (zoom < 0.27) return 'constellation';
    if (zoom > 0.58) return computeLod(zoom, 'preview');
    return 'chip';
  }
  if (prev === 'preview') {
    if (zoom < 0.52) return computeLod(zoom, 'chip');
    if (zoom > 0.82) return 'live';
    return 'preview';
  }
  // prev === 'live'
  if (zoom < 0.76) return computeLod(zoom, 'preview');
  return 'live';
}

export interface CulledResult {
  /** Placements intersecting the viewport (plus overscan), sorted by z-index. */
  visible: Placement[];
  /** Placement IDs allowed to mount full live interactive islands (bounded by MAX_LIVE_ISLANDS). */
  liveIds: Set<string>;
}

/**
 * Culls placements outside the current camera viewport (plus overscan) and assigns live-island
 * slots to the focused/entered card plus the closest cards to the viewport center.
 */
export function cullPlacements(
  placements: readonly Placement[],
  cam: Camera,
  vw: number,
  vh: number,
  tier: ZoomTier,
  priorityIds: ReadonlySet<string> = new Set(),
  overscanPx = 220,
): CulledResult {
  if (tier === 'constellation' || vw <= 0 || vh <= 0) {
    return { visible: [], liveIds: new Set() };
  }
  const minX = (-overscanPx - cam.x) / cam.zoom;
  const minY = (-overscanPx - cam.y) / cam.zoom;
  const maxX = (vw + overscanPx - cam.x) / cam.zoom;
  const maxY = (vh + overscanPx - cam.y) / cam.zoom;

  const visible = placements
    .filter((p) => p.x + p.w >= minX && p.x <= maxX && p.y + p.h >= minY && p.y <= maxY)
    .sort((a, b) => a.z - b.z);

  const liveIds = new Set<string>();
  if (tier === 'live') {
    const cx = (vw / 2 - cam.x) / cam.zoom;
    const cy = (vh / 2 - cam.y) / cam.zoom;
    const ranked = [...visible].sort((a, b) => {
      const aPri = priorityIds.has(a.id) ? 0 : 1;
      const bPri = priorityIds.has(b.id) ? 0 : 1;
      if (aPri !== bPri) return aPri - bPri;
      const ad = Math.hypot(a.x + a.w / 2 - cx, a.y + a.h / 2 - cy);
      const bd = Math.hypot(b.x + b.w / 2 - cx, b.y + b.h / 2 - cy);
      return ad - bd;
    });
    for (const p of ranked.slice(0, MAX_LIVE_ISLANDS)) liveIds.add(p.id);
  }
  return { visible, liveIds };
}

export interface PlacementDelta {
  id: string;
  before: { x: number; y: number; w: number; h: number };
  after: { x: number; y: number; w: number; h: number };
}

/** Bounded undo/redo stack for spatial edits (drag, resize, tidy). */
export class UndoStack {
  private past: PlacementDelta[][] = [];
  private future: PlacementDelta[][] = [];
  private max: number;

  constructor(max = 50) {
    this.max = max;
  }

  push(batch: PlacementDelta[]): void {
    if (!batch.length) return;
    this.past.push(batch);
    if (this.past.length > this.max) this.past.shift();
    this.future = [];
  }

  undo(): PlacementDelta[] | undefined {
    const batch = this.past.pop();
    if (!batch) return undefined;
    this.future.push(batch);
    return batch;
  }

  redo(): PlacementDelta[] | undefined {
    const batch = this.future.pop();
    if (!batch) return undefined;
    this.past.push(batch);
    return batch;
  }

  clear(): void {
    this.past = [];
    this.future = [];
  }
}
