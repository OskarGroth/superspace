// Persisted per-Space malleable Workbench split state, pure layout transitions, and workspace recipes.
// Safe in headless / test environments where localStorage is unavailable or throws.

export type SplitMode = 'single' | 'horizontal' | 'vertical';

export interface WorkbenchSplitState {
  mode: SplitMode;
  /** Primary pane fraction, clamped strictly to [0.25, 0.75] (default 0.54). */
  ratio: number;
  /** Placement ID currently pinned into the secondary split pane. */
  secondaryId?: string;
}

export type WorkspaceRecipeId = 'focus' | 'build_preview' | 'command_center';

export interface WorkspaceRecipe {
  id: WorkspaceRecipeId;
  label: string;
  description: string;
  splitMode: SplitMode;
  splitRatio: number;
  ensureKinds: Array<'preview' | 'terminal' | 'mission' | 'widget'>;
}

export const MIN_SPLIT_RATIO = 0.25;
export const MAX_SPLIT_RATIO = 0.75;
export const DEFAULT_SPLIT_RATIO = 0.54;

const SPLIT_STORAGE_PREFIX = 'superspace.wb.split.';

export const WORKSPACE_RECIPES: readonly WorkspaceRecipe[] = [
  {
    id: 'focus',
    label: 'Focus',
    description: '1 full-stage pane',
    splitMode: 'single',
    splitRatio: DEFAULT_SPLIT_RATIO,
    ensureKinds: [],
  },
  {
    id: 'build_preview',
    label: 'Build & Preview',
    description: 'Thread + Live Preview side-by-side',
    splitMode: 'horizontal',
    splitRatio: 0.52,
    ensureKinds: ['preview'],
  },
  {
    id: 'command_center',
    label: 'Command Center',
    description: 'Thread + Mission Board side-by-side',
    splitMode: 'horizontal',
    splitRatio: 0.58,
    ensureKinds: ['mission'],
  },
];

export function clampSplitRatio(ratio: number): number {
  if (typeof ratio !== 'number' || Number.isNaN(ratio)) return DEFAULT_SPLIT_RATIO;
  if (ratio < MIN_SPLIT_RATIO) return MIN_SPLIT_RATIO;
  if (ratio > MAX_SPLIT_RATIO) return MAX_SPLIT_RATIO;
  return ratio;
}

function isSplitMode(value: unknown): value is SplitMode {
  return value === 'single' || value === 'horizontal' || value === 'vertical';
}

function getStorage(): Storage | undefined {
  try {
    const store = (globalThis as { localStorage?: Storage }).localStorage;
    if (store && typeof store.getItem === 'function' && typeof store.setItem === 'function') {
      return store;
    }
  } catch {
    // Ignore storage access errors in restricted environments.
  }
  return undefined;
}

function defaultSplitState(): WorkbenchSplitState {
  return {
    mode: 'single',
    ratio: DEFAULT_SPLIT_RATIO,
  };
}

function sanitizeSplitState(raw: unknown): WorkbenchSplitState {
  if (!raw || typeof raw !== 'object') return defaultSplitState();
  const obj = raw as Record<string, unknown>;
  const mode: SplitMode = isSplitMode(obj.mode) ? obj.mode : 'single';
  const ratio = clampSplitRatio(typeof obj.ratio === 'number' ? obj.ratio : DEFAULT_SPLIT_RATIO);
  if (mode !== 'single' && typeof obj.secondaryId === 'string' && obj.secondaryId.length > 0) {
    return { mode, ratio, secondaryId: obj.secondaryId };
  }
  return { mode, ratio };
}

export function loadSplitState(spaceId: string): WorkbenchSplitState {
  const storage = getStorage();
  if (!storage) return defaultSplitState();
  try {
    const raw = storage.getItem(`${SPLIT_STORAGE_PREFIX}${spaceId}`);
    if (!raw) return defaultSplitState();
    return sanitizeSplitState(JSON.parse(raw));
  } catch {
    return defaultSplitState();
  }
}

export function saveSplitState(spaceId: string, state: WorkbenchSplitState): void {
  const storage = getStorage();
  if (!storage) return;
  try {
    const normalized = sanitizeSplitState(state);
    storage.setItem(`${SPLIT_STORAGE_PREFIX}${spaceId}`, JSON.stringify(normalized));
  } catch {
    // Ignore storage write errors (quota exceeded, private mode, etc.).
  }
}

export function openInSplit(
  state: WorkbenchSplitState,
  primaryId: string | undefined,
  targetId: string,
  preferredMode?: 'horizontal' | 'vertical',
): WorkbenchSplitState {
  const ratio = clampSplitRatio(state.ratio);
  if (!targetId || (primaryId !== undefined && targetId === primaryId)) {
    if (state.mode !== 'single' && state.secondaryId && state.secondaryId !== primaryId) {
      return { mode: state.mode, ratio, secondaryId: state.secondaryId };
    }
    return { mode: state.mode, ratio };
  }
  const nextMode: SplitMode = preferredMode ?? (state.mode === 'single' ? 'horizontal' : state.mode);
  return {
    mode: nextMode,
    ratio,
    secondaryId: targetId,
  };
}

export function swapSplitPanes(
  primaryId: string | undefined,
  state: WorkbenchSplitState,
): { nextPrimaryId: string | undefined; nextState: WorkbenchSplitState } {
  const ratio = clampSplitRatio(state.ratio);
  if (state.mode === 'single' || !primaryId || !state.secondaryId || primaryId === state.secondaryId) {
    return {
      nextPrimaryId: primaryId,
      nextState:
        state.mode !== 'single' && state.secondaryId
          ? { mode: state.mode, ratio, secondaryId: state.secondaryId }
          : { mode: state.mode, ratio },
    };
  }
  return {
    nextPrimaryId: state.secondaryId,
    nextState: {
      mode: state.mode,
      ratio,
      secondaryId: primaryId,
    },
  };
}

export function closeSplit(state: WorkbenchSplitState): WorkbenchSplitState {
  return {
    mode: 'single',
    ratio: clampSplitRatio(state.ratio),
  };
}

export function reconcileSplitState(
  state: WorkbenchSplitState,
  validPlacementIds: ReadonlySet<string>,
  primaryId?: string,
): WorkbenchSplitState {
  const ratio = clampSplitRatio(state.ratio);
  if (state.mode === 'single') {
    return { mode: 'single', ratio };
  }
  if (state.secondaryId && state.secondaryId !== primaryId && validPlacementIds.has(state.secondaryId)) {
    return { mode: state.mode, ratio, secondaryId: state.secondaryId };
  }
  for (const id of validPlacementIds) {
    if (id !== primaryId) {
      return { mode: state.mode, ratio, secondaryId: id };
    }
  }
  return { mode: 'single', ratio };
}
