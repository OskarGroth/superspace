import assert from 'node:assert/strict';
import { afterEach, describe, it } from 'vitest';
import {
  clampSplitRatio,
  closeSplit,
  DEFAULT_SPLIT_RATIO,
  loadSplitState,
  MAX_SPLIT_RATIO,
  MIN_SPLIT_RATIO,
  openInSplit,
  reconcileSplitState,
  saveSplitState,
  swapSplitPanes,
  WORKSPACE_RECIPES,
  type WorkbenchSplitState,
} from '../web/src/construct/splitLayout.ts';

function createMemoryStorage(): Storage {
  const map = new Map<string, string>();
  return {
    get length() {
      return map.size;
    },
    clear() {
      map.clear();
    },
    getItem(key: string) {
      return map.has(key) ? map.get(key)! : null;
    },
    key(index: number) {
      return [...map.keys()][index] ?? null;
    },
    removeItem(key: string) {
      map.delete(key);
    },
    setItem(key: string, value: string) {
      map.set(key, String(value));
    },
  };
}

const originalDescriptor = Object.getOwnPropertyDescriptor(globalThis, 'localStorage');

function restoreLocalStorage() {
  if (originalDescriptor) {
    Object.defineProperty(globalThis, 'localStorage', originalDescriptor);
  } else {
    delete (globalThis as { localStorage?: Storage }).localStorage;
  }
}

afterEach(() => {
  restoreLocalStorage();
});

describe('splitLayout constants & clampSplitRatio', () => {
  it('exports exact ratio bounds and default', () => {
    assert.equal(MIN_SPLIT_RATIO, 0.25);
    assert.equal(MAX_SPLIT_RATIO, 0.75);
    assert.equal(DEFAULT_SPLIT_RATIO, 0.54);
  });

  it('clamps below min, above max, infinities, and falls back on NaN', () => {
    assert.equal(clampSplitRatio(0.5), 0.5);
    assert.equal(clampSplitRatio(0.25), 0.25);
    assert.equal(clampSplitRatio(0.75), 0.75);
    assert.equal(clampSplitRatio(0.54), 0.54);

    assert.equal(clampSplitRatio(0.2499), MIN_SPLIT_RATIO);
    assert.equal(clampSplitRatio(0), MIN_SPLIT_RATIO);
    assert.equal(clampSplitRatio(-10), MIN_SPLIT_RATIO);
    assert.equal(clampSplitRatio(-Infinity), MIN_SPLIT_RATIO);

    assert.equal(clampSplitRatio(0.7501), MAX_SPLIT_RATIO);
    assert.equal(clampSplitRatio(1), MAX_SPLIT_RATIO);
    assert.equal(clampSplitRatio(42), MAX_SPLIT_RATIO);
    assert.equal(clampSplitRatio(Infinity), MAX_SPLIT_RATIO);

    assert.equal(clampSplitRatio(Number.NaN), DEFAULT_SPLIT_RATIO);
  });
});

describe('openInSplit', () => {
  it('opens a different target in horizontal split by default from single mode', () => {
    const start: WorkbenchSplitState = { mode: 'single', ratio: DEFAULT_SPLIT_RATIO };
    const next = openInSplit(start, 'p-main', 'p-preview');
    assert.deepEqual(next, {
      mode: 'horizontal',
      ratio: DEFAULT_SPLIT_RATIO,
      secondaryId: 'p-preview',
    });
    // Pure: original state is untouched.
    assert.deepEqual(start, { mode: 'single', ratio: DEFAULT_SPLIT_RATIO });
  });

  it('respects preferredMode when opening from single or switching orientation', () => {
    const fromSingle = openInSplit({ mode: 'single', ratio: 0.6 }, 'p-1', 'p-2', 'vertical');
    assert.deepEqual(fromSingle, { mode: 'vertical', ratio: 0.6, secondaryId: 'p-2' });

    const keepVertical = openInSplit(fromSingle, 'p-1', 'p-3');
    assert.deepEqual(keepVertical, { mode: 'vertical', ratio: 0.6, secondaryId: 'p-3' });

    const switchHorizontal = openInSplit(keepVertical, 'p-1', 'p-4', 'horizontal');
    assert.deepEqual(switchHorizontal, { mode: 'horizontal', ratio: 0.6, secondaryId: 'p-4' });
  });

  it('refuses to duplicate primaryId into secondary and keeps mode unchanged', () => {
    const single: WorkbenchSplitState = { mode: 'single', ratio: 0.54 };
    const afterSingle = openInSplit(single, 'p-1', 'p-1');
    assert.deepEqual(afterSingle, { mode: 'single', ratio: 0.54 });
    assert.equal(afterSingle.secondaryId, undefined);

    const activeSplit: WorkbenchSplitState = { mode: 'horizontal', ratio: 0.62, secondaryId: 'p-2' };
    const afterActive = openInSplit(activeSplit, 'p-1', 'p-1', 'vertical');
    assert.deepEqual(afterActive, { mode: 'horizontal', ratio: 0.62, secondaryId: 'p-2' });
  });

  it('opens cleanly when primaryId is undefined and clamps ratio', () => {
    const next = openInSplit({ mode: 'single', ratio: 0.99 }, undefined, 'p-2');
    assert.deepEqual(next, { mode: 'horizontal', ratio: MAX_SPLIT_RATIO, secondaryId: 'p-2' });
  });
});

describe('swapSplitPanes', () => {
  it('swaps primary and secondary placement IDs when both exist in an active split', () => {
    const state: WorkbenchSplitState = { mode: 'horizontal', ratio: 0.58, secondaryId: 'p-mission' };
    const result = swapSplitPanes('p-thread', state);
    assert.equal(result.nextPrimaryId, 'p-mission');
    assert.deepEqual(result.nextState, {
      mode: 'horizontal',
      ratio: 0.58,
      secondaryId: 'p-thread',
    });
  });

  it('preserves vertical orientation on swap', () => {
    const state: WorkbenchSplitState = { mode: 'vertical', ratio: 0.45, secondaryId: 'p-term' };
    const result = swapSplitPanes('p-thread', state);
    assert.equal(result.nextPrimaryId, 'p-term');
    assert.deepEqual(result.nextState, {
      mode: 'vertical',
      ratio: 0.45,
      secondaryId: 'p-thread',
    });
  });

  it('is a safe no-op when primary or secondary is missing, identical, or mode is single', () => {
    const noPrimary = swapSplitPanes(undefined, { mode: 'horizontal', ratio: 0.54, secondaryId: 'p-2' });
    assert.equal(noPrimary.nextPrimaryId, undefined);
    assert.deepEqual(noPrimary.nextState, { mode: 'horizontal', ratio: 0.54, secondaryId: 'p-2' });

    const noSecondary = swapSplitPanes('p-1', { mode: 'horizontal', ratio: 0.54 });
    assert.equal(noSecondary.nextPrimaryId, 'p-1');
    assert.deepEqual(noSecondary.nextState, { mode: 'horizontal', ratio: 0.54 });

    const single = swapSplitPanes('p-1', { mode: 'single', ratio: 0.54, secondaryId: 'p-2' });
    assert.equal(single.nextPrimaryId, 'p-1');
    assert.deepEqual(single.nextState, { mode: 'single', ratio: 0.54 });

    const same = swapSplitPanes('p-1', { mode: 'horizontal', ratio: 0.54, secondaryId: 'p-1' });
    assert.equal(same.nextPrimaryId, 'p-1');
    assert.deepEqual(same.nextState, { mode: 'horizontal', ratio: 0.54, secondaryId: 'p-1' });
  });
});

describe('closeSplit', () => {
  it('switches to single mode, clears secondaryId, and preserves clamped ratio', () => {
    const closed = closeSplit({ mode: 'vertical', ratio: 0.63, secondaryId: 'p-2' });
    assert.deepEqual(closed, { mode: 'single', ratio: 0.63 });
    assert.equal('secondaryId' in closed, false);

    const clamped = closeSplit({ mode: 'horizontal', ratio: 0.1, secondaryId: 'p-2' });
    assert.deepEqual(clamped, { mode: 'single', ratio: MIN_SPLIT_RATIO });
  });
});

describe('reconcileSplitState', () => {
  it('keeps an intact secondary placement when valid and distinct from primary', () => {
    const state: WorkbenchSplitState = { mode: 'horizontal', ratio: 0.52, secondaryId: 'p-2' };
    const reconciled = reconcileSplitState(state, new Set(['p-1', 'p-2', 'p-3']), 'p-1');
    assert.deepEqual(reconciled, { mode: 'horizontal', ratio: 0.52, secondaryId: 'p-2' });
  });

  it('falls back to another available placement when secondary was deleted', () => {
    const state: WorkbenchSplitState = { mode: 'horizontal', ratio: 0.6, secondaryId: 'p-deleted' };
    const reconciled = reconcileSplitState(state, new Set(['p-1', 'p-3']), 'p-1');
    assert.deepEqual(reconciled, { mode: 'horizontal', ratio: 0.6, secondaryId: 'p-3' });
  });

  it('falls back to another placement when secondary now equals primaryId', () => {
    const state: WorkbenchSplitState = { mode: 'vertical', ratio: 0.55, secondaryId: 'p-2' };
    const reconciled = reconcileSplitState(state, new Set(['p-1', 'p-2']), 'p-2');
    assert.deepEqual(reconciled, { mode: 'vertical', ratio: 0.55, secondaryId: 'p-1' });
  });

  it('collapses cleanly to single mode when no alternative placement exists', () => {
    const onlyPrimary = reconcileSplitState(
      { mode: 'horizontal', ratio: 0.58, secondaryId: 'p-deleted' },
      new Set(['p-1']),
      'p-1',
    );
    assert.deepEqual(onlyPrimary, { mode: 'single', ratio: 0.58 });
    assert.equal(onlyPrimary.secondaryId, undefined);

    const emptySpace = reconcileSplitState(
      { mode: 'vertical', ratio: 0.42, secondaryId: 'p-2' },
      new Set(),
      'p-1',
    );
    assert.deepEqual(emptySpace, { mode: 'single', ratio: 0.42 });
  });

  it('leaves single mode as single and clears any stray secondaryId', () => {
    const res = reconcileSplitState(
      { mode: 'single', ratio: 0.54, secondaryId: 'p-2' },
      new Set(['p-1', 'p-2']),
      'p-1',
    );
    assert.deepEqual(res, { mode: 'single', ratio: 0.54 });
  });
});

describe('WORKSPACE_RECIPES invariants', () => {
  it('defines Focus, Build & Preview, and Command Center with valid ratios and kinds', () => {
    const ids = WORKSPACE_RECIPES.map((r) => r.id);
    assert.deepEqual(ids, ['focus', 'build_preview', 'command_center']);
    assert.equal(new Set(ids).size, WORKSPACE_RECIPES.length);

    for (const recipe of WORKSPACE_RECIPES) {
      assert.ok(recipe.label.trim().length > 0);
      assert.ok(recipe.description.trim().length > 0);
      assert.ok(
        recipe.splitRatio >= MIN_SPLIT_RATIO && recipe.splitRatio <= MAX_SPLIT_RATIO,
        `recipe ${recipe.id} ratio ${recipe.splitRatio} out of bounds`,
      );
    }

    const focus = WORKSPACE_RECIPES.find((r) => r.id === 'focus')!;
    assert.equal(focus.splitMode, 'single');
    assert.deepEqual(focus.ensureKinds, []);

    const buildPreview = WORKSPACE_RECIPES.find((r) => r.id === 'build_preview')!;
    assert.equal(buildPreview.splitMode, 'horizontal');
    assert.equal(buildPreview.splitRatio, 0.52);
    assert.deepEqual(buildPreview.ensureKinds, ['preview']);

    const commandCenter = WORKSPACE_RECIPES.find((r) => r.id === 'command_center')!;
    assert.equal(commandCenter.splitMode, 'horizontal');
    assert.equal(commandCenter.splitRatio, 0.58);
    assert.deepEqual(commandCenter.ensureKinds, ['mission']);
  });
});

describe('loadSplitState & saveSplitState persistence resilience', () => {
  it('works safely when localStorage is unavailable', () => {
    Object.defineProperty(globalThis, 'localStorage', {
      value: undefined,
      configurable: true,
      writable: true,
    });
    assert.deepEqual(loadSplitState('main'), { mode: 'single', ratio: DEFAULT_SPLIT_RATIO });
    assert.doesNotThrow(() => saveSplitState('main', { mode: 'horizontal', ratio: 0.6, secondaryId: 'p-2' }));
    assert.deepEqual(loadSplitState('main'), { mode: 'single', ratio: DEFAULT_SPLIT_RATIO });
  });

  it('persists and isolates split state per spaceId under superspace.wb.split.* prefix', () => {
    const storage = createMemoryStorage();
    Object.defineProperty(globalThis, 'localStorage', {
      value: storage,
      configurable: true,
      writable: true,
    });

    saveSplitState('main', { mode: 'horizontal', ratio: 0.52, secondaryId: 'p-preview' });
    saveSplitState('ops', { mode: 'vertical', ratio: 0.68, secondaryId: 'p-mission' });

    assert.ok(storage.getItem('superspace.wb.split.main') !== null);
    assert.ok(storage.getItem('superspace.wb.split.ops') !== null);

    assert.deepEqual(loadSplitState('main'), {
      mode: 'horizontal',
      ratio: 0.52,
      secondaryId: 'p-preview',
    });
    assert.deepEqual(loadSplitState('ops'), {
      mode: 'vertical',
      ratio: 0.68,
      secondaryId: 'p-mission',
    });
    assert.deepEqual(loadSplitState('unseen'), { mode: 'single', ratio: DEFAULT_SPLIT_RATIO });
  });

  it('clamps out-of-range ratios and recovers from malformed or throwing storage', () => {
    const storage = createMemoryStorage();
    Object.defineProperty(globalThis, 'localStorage', {
      value: storage,
      configurable: true,
      writable: true,
    });

    saveSplitState('clamped', { mode: 'horizontal', ratio: 0.95, secondaryId: 'p-2' });
    assert.deepEqual(loadSplitState('clamped'), {
      mode: 'horizontal',
      ratio: MAX_SPLIT_RATIO,
      secondaryId: 'p-2',
    });

    storage.setItem('superspace.wb.split.corrupt', '{not valid json');
    assert.deepEqual(loadSplitState('corrupt'), { mode: 'single', ratio: DEFAULT_SPLIT_RATIO });

    storage.setItem(
      'superspace.wb.split.badfields',
      JSON.stringify({ mode: 'diagonal', ratio: 'oops', secondaryId: 123 }),
    );
    assert.deepEqual(loadSplitState('badfields'), { mode: 'single', ratio: DEFAULT_SPLIT_RATIO });

    storage.setItem(
      'superspace.wb.split.outofrange',
      JSON.stringify({ mode: 'vertical', ratio: 0.05, secondaryId: 'p-9' }),
    );
    assert.deepEqual(loadSplitState('outofrange'), {
      mode: 'vertical',
      ratio: MIN_SPLIT_RATIO,
      secondaryId: 'p-9',
    });

    // Throwing storage getter / methods never crash.
    Object.defineProperty(globalThis, 'localStorage', {
      get() {
        throw new Error('SecurityError');
      },
      configurable: true,
    });
    assert.deepEqual(loadSplitState('main'), { mode: 'single', ratio: DEFAULT_SPLIT_RATIO });
    assert.doesNotThrow(() => saveSplitState('main', { mode: 'single', ratio: 0.5 }));
  });
});
