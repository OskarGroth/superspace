// Unit tests for Track 10B native View Transitions spatial orchestrator & visionHud.css integrity.

import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  resolveLayoutTransitionKind,
  runSpatialTransition,
  type SpatialLayoutMode,
  type SpatialTransitionKind,
} from '../web/src/construct/viewTransitions.ts';

interface Deferred<T = void> {
  promise: Promise<T>;
  resolve: (value: T | PromiseLike<T>) => void;
  reject: (reason?: unknown) => void;
}

function createDeferred<T = void>(): Deferred<T> {
  let resolve!: (value: T | PromiseLike<T>) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

function flushMicrotasks(): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, 0));
}

const originalDocumentDescriptor = Object.getOwnPropertyDescriptor(globalThis, 'document');
const originalWindowDescriptor = Object.getOwnPropertyDescriptor(globalThis, 'window');
const originalMatchMediaDescriptor = Object.getOwnPropertyDescriptor(globalThis, 'matchMedia');

function restoreGlobal(
  key: 'document' | 'window' | 'matchMedia',
  descriptor: PropertyDescriptor | undefined,
) {
  if (descriptor) {
    Object.defineProperty(globalThis, key, descriptor);
  } else {
    Reflect.deleteProperty(globalThis, key);
  }
}

function setMockWindow(reducedMotion: boolean) {
  const matchMedia = vi.fn((query: string) => ({
    matches: query === '(prefers-reduced-motion: reduce)' ? reducedMotion : false,
    media: query,
  }));
  Object.defineProperty(globalThis, 'window', {
    configurable: true,
    writable: true,
    value: { matchMedia },
  });
  Object.defineProperty(globalThis, 'matchMedia', {
    configurable: true,
    writable: true,
    value: matchMedia,
  });
  return matchMedia;
}

function setMockDocument(startViewTransition?: unknown) {
  const dataset: Record<string, string | undefined> = {};
  const doc: Record<string, unknown> = {
    documentElement: { dataset },
  };
  if (startViewTransition !== undefined) {
    doc.startViewTransition = startViewTransition;
  }
  Object.defineProperty(globalThis, 'document', {
    configurable: true,
    writable: true,
    value: doc,
  });
  return { doc, dataset };
}

afterEach(() => {
  restoreGlobal('document', originalDocumentDescriptor);
  restoreGlobal('window', originalWindowDescriptor);
  restoreGlobal('matchMedia', originalMatchMediaDescriptor);
});

describe('resolveLayoutTransitionKind', () => {
  it('resolves all 9 (from, to) pairs across workbench, strip, and canvas', () => {
    const cases: ReadonlyArray<{
      from: SpatialLayoutMode;
      to: SpatialLayoutMode;
      expected: SpatialTransitionKind | null;
    }> = [
      { from: 'workbench', to: 'workbench', expected: null },
      { from: 'workbench', to: 'strip', expected: 'zoom-out' },
      { from: 'workbench', to: 'canvas', expected: 'zoom-out' },
      { from: 'strip', to: 'workbench', expected: 'zoom-in' },
      { from: 'strip', to: 'strip', expected: null },
      { from: 'strip', to: 'canvas', expected: 'zoom-out' },
      { from: 'canvas', to: 'workbench', expected: 'zoom-in' },
      { from: 'canvas', to: 'strip', expected: 'zoom-in' },
      { from: 'canvas', to: 'canvas', expected: null },
    ];

    expect(cases).toHaveLength(9);
    for (const c of cases) {
      expect(resolveLayoutTransitionKind(c.from, c.to)).toBe(c.expected);
    }
  });
});

describe('runSpatialTransition', () => {
  it('runs update synchronously when kind is null and never invokes startViewTransition', () => {
    setMockWindow(false);
    const startViewTransition = vi.fn();
    const { dataset } = setMockDocument(startViewTransition);

    let called = false;
    runSpatialTransition(null, () => {
      called = true;
    });

    expect(called).toBe(true);
    expect(startViewTransition).not.toHaveBeenCalled();
    expect(dataset.vtKind).toBeUndefined();
  });

  it('runs update synchronously and leaves vtKind unset when startViewTransition is unavailable', () => {
    setMockWindow(false);
    const { dataset } = setMockDocument(undefined);

    let executedSync = false;
    runSpatialTransition('zoom-out', () => {
      executedSync = true;
    });

    expect(executedSync).toBe(true);
    expect(dataset.vtKind).toBeUndefined();
  });

  it('runs update synchronously when document is undefined (SSR / Node)', () => {
    setMockWindow(false);
    Reflect.deleteProperty(globalThis, 'document');

    let executedSync = false;
    runSpatialTransition('space-right', () => {
      executedSync = true;
    });

    expect(executedSync).toBe(true);
  });

  it('sets dataset.vtKind, runs callback via startViewTransition, and clears vtKind after finished', async () => {
    setMockWindow(false);
    const ready = createDeferred<void>();
    const finished = createDeferred<void>();
    let observedVtKindInsideStart: string | undefined;
    let observedVtKindInsideUpdate: string | undefined;

    const startViewTransition = vi.fn((cb: () => void | Promise<void>) => {
      observedVtKindInsideStart = dataset.vtKind;
      void cb();
      return {
        ready: ready.promise,
        finished: finished.promise,
      };
    });
    const { dataset } = setMockDocument(startViewTransition);

    let updated = false;
    runSpatialTransition('zoom-out', () => {
      observedVtKindInsideUpdate = dataset.vtKind;
      updated = true;
    });

    expect(startViewTransition).toHaveBeenCalledTimes(1);
    expect(observedVtKindInsideStart).toBe('zoom-out');
    expect(observedVtKindInsideUpdate).toBe('zoom-out');
    expect(updated).toBe(true);
    expect(dataset.vtKind).toBe('zoom-out');

    ready.resolve();
    await flushMicrotasks();
    // Still active until .finished settles
    expect(dataset.vtKind).toBe('zoom-out');

    finished.resolve();
    await flushMicrotasks();
    expect(dataset.vtKind).toBeUndefined();
  });

  it('protects newer overlapping transitions via sequence guard and suppresses aborted rejections', async () => {
    setMockWindow(false);
    const ready1 = createDeferred<void>();
    const finished1 = createDeferred<void>();
    const ready2 = createDeferred<void>();
    const finished2 = createDeferred<void>();

    const transitions = [
      { ready: ready1.promise, finished: finished1.promise },
      { ready: ready2.promise, finished: finished2.promise },
    ];
    let callIdx = 0;
    const startViewTransition = vi.fn((cb: () => void | Promise<void>) => {
      void cb();
      return transitions[callIdx++];
    });
    const { dataset } = setMockDocument(startViewTransition);

    const log: string[] = [];
    runSpatialTransition('split-morph', () => {
      log.push('first');
    });
    expect(dataset.vtKind).toBe('split-morph');

    // Rapid second transition starts before first finishes
    runSpatialTransition('pane-swap', () => {
      log.push('second');
    });
    expect(dataset.vtKind).toBe('pane-swap');
    expect(log).toEqual(['first', 'second']);

    // Browser aborts the superseded first transition
    ready1.reject(new DOMException('Transition skipped', 'AbortError'));
    finished1.reject(new DOMException('Transition skipped', 'AbortError'));
    await flushMicrotasks();

    // Sequence guard MUST keep the active second transition's vtKind intact
    expect(dataset.vtKind).toBe('pane-swap');

    // Second transition completes -> vtKind is cleanly deleted
    ready2.resolve();
    finished2.resolve();
    await flushMicrotasks();
    expect(dataset.vtKind).toBeUndefined();
  });

  it('bypasses startViewTransition when prefers-reduced-motion: reduce is active', () => {
    const matchMedia = setMockWindow(true);
    const startViewTransition = vi.fn();
    const { dataset } = setMockDocument(startViewTransition);

    let executedSync = false;
    runSpatialTransition('zoom-in', () => {
      executedSync = true;
    });

    expect(matchMedia).toHaveBeenCalledWith('(prefers-reduced-motion: reduce)');
    expect(executedSync).toBe(true);
    expect(startViewTransition).not.toHaveBeenCalled();
    expect(dataset.vtKind).toBeUndefined();
  });

  it('falls back cleanly if startViewTransition throws synchronously', () => {
    setMockWindow(false);
    const startViewTransition = vi.fn(() => {
      throw new Error('View transition unavailable in hidden document');
    });
    const { dataset } = setMockDocument(startViewTransition);

    let executed = false;
    runSpatialTransition('space-left', () => {
      executed = true;
    });

    expect(startViewTransition).toHaveBeenCalledTimes(1);
    expect(executed).toBe(true);
    expect(dataset.vtKind).toBeUndefined();
  });
});

describe('visionHud.css integrity', () => {
  it('closes every block cleanly, never nests top-level rules, and defines required HUD primitives', () => {
    const cssPath = fileURLToPath(new URL('../web/src/construct/visionHud.css', import.meta.url));
    const raw = readFileSync(cssPath, 'utf8');

    expect(raw).toContain('@media (prefers-reduced-motion: reduce)');
    expect(raw).toContain(':root[data-theme=\'light\']');
    expect(raw).toContain("html[data-vt-kind='zoom-out']::view-transition-old(root)");
    expect(raw).toContain("html[data-vt-kind='zoom-in']::view-transition-new(root)");
    expect(raw).toContain('view-transition-name: vt-pane-primary');
    expect(raw).toContain('view-transition-name: vt-pane-secondary');
    expect(raw).toContain('.app-shell.hud-sheet-open');
    expect(raw).toContain('.app-shell.recessed');
    expect(raw).not.toContain('--glass-mx');
    expect(raw).not.toContain('hud-edge-orbit');

    const css = raw.replace(/\/\*[\s\S]*?\*\//g, '');
    let depth = 0;
    let atRule = 0;
    for (const line of css.split('\n')) {
      if (/^[^\s@}]/.test(line) && line.includes('{')) expect(depth - atRule, line).toBe(0);
      for (const ch of line) {
        if (ch === '{') {
          if (depth === 0 && line.trimStart().startsWith('@')) atRule = 1;
          depth++;
        } else if (ch === '}') {
          depth--;
          if (depth === 0) atRule = 0;
        }
      }
      expect(depth).toBeGreaterThanOrEqual(0);
    }
    expect(depth).toBe(0);
  });
});
