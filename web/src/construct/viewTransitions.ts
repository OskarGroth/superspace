// Native Browser View Transitions API spatial choreography for Superspace visionOS HUD.
// Orchestrates Z-depth layout zooms, Space horizontal glides, and shared-element split/swap morphs
// with zero dropped state updates, safe overlapping-transition guards, and reduced-motion respect.

export type SpatialTransitionKind =
  | 'zoom-out' // Workbench -> Panes -> Canvas (camera pulls back in Z-depth)
  | 'zoom-in' // Canvas -> Panes -> Workbench (camera glides forward into focus)
  | 'space-left' // Spatial horizontal glide left between Spaces
  | 'space-right' // Spatial horizontal glide right between Spaces
  | 'split-morph' // Floating glass panes smoothly split/close/resize via shared elements
  | 'pane-swap'; // Floating glass panes physically glide and trade places

export type SpatialLayoutMode = 'workbench' | 'strip' | 'canvas';

interface ViewTransitionLike {
  ready?: Promise<unknown>;
  finished?: Promise<unknown>;
  updateCallbackDone?: Promise<unknown>;
}

type DocumentWithViewTransition = Document & {
  startViewTransition?: (updateCallback: () => void | Promise<void>) => ViewTransitionLike;
};

const LAYOUT_DEPTH_RANK: Record<SpatialLayoutMode, number> = {
  workbench: 0,
  strip: 1,
  canvas: 2,
};

let transitionSeq = 0;

function prefersReducedMotion(): boolean {
  const matchMediaFn =
    typeof window !== 'undefined' && typeof window.matchMedia === 'function'
      ? window.matchMedia.bind(window)
      : typeof globalThis.matchMedia === 'function'
        ? globalThis.matchMedia.bind(globalThis)
        : undefined;
  return matchMediaFn ? Boolean(matchMediaFn('(prefers-reduced-motion: reduce)').matches) : false;
}

/**
 * Resolves the Z-depth camera transition direction between workspace projections:
 * `workbench` (0) -> `strip` (1) -> `canvas` (2) pulls back (`zoom-out`);
 * the reverse glides forward into focus (`zoom-in`); identical modes return `null`.
 */
export function resolveLayoutTransitionKind(
  from: SpatialLayoutMode,
  to: SpatialLayoutMode,
): SpatialTransitionKind | null {
  const fromRank = LAYOUT_DEPTH_RANK[from];
  const toRank = LAYOUT_DEPTH_RANK[to];
  if (fromRank === toRank) return null;
  return toRank > fromRank ? 'zoom-out' : 'zoom-in';
}

/**
 * Runs a DOM/state mutation inside a native View Transition tagged with `data-vt-kind`.
 * Falls back synchronously to `update()` whenever View Transitions are unavailable,
 * `kind` is `null`, or `prefers-reduced-motion: reduce` is enabled.
 */
export function runSpatialTransition(
  kind: SpatialTransitionKind | null,
  update: () => void | Promise<void>,
): void {
  if (!kind || prefersReducedMotion() || typeof document === 'undefined') {
    void update();
    return;
  }

  const doc = document as DocumentWithViewTransition;
  if (typeof doc.startViewTransition !== 'function') {
    void update();
    return;
  }

  const root = doc.documentElement;
  if (!root) {
    void update();
    return;
  }

  const seq = ++transitionSeq;
  root.dataset.vtKind = kind;

  let updateInvoked = false;
  let transition: ViewTransitionLike | undefined;

  try {
    transition = doc.startViewTransition(async () => {
      updateInvoked = true;
      await update();
    });
  } catch {
    if (seq === transitionSeq) {
      delete root.dataset.vtKind;
    }
    if (!updateInvoked) {
      void update();
    }
    return;
  }

  if (transition?.ready && typeof transition.ready.catch === 'function') {
    void transition.ready.catch(() => {});
  }
  if (transition?.updateCallbackDone && typeof transition.updateCallbackDone.catch === 'function') {
    void transition.updateCallbackDone.catch(() => {});
  }

  if (transition?.finished && typeof transition.finished.finally === 'function') {
    void transition.finished
      .catch(() => {})
      .finally(() => {
        if (seq === transitionSeq) {
          delete root.dataset.vtKind;
        }
      });
  } else if (seq === transitionSeq) {
    delete root.dataset.vtKind;
  }
}
