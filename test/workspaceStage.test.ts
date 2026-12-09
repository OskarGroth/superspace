// Unit tests for Milestone 12B DeclarativeStage layout resolution and workspaceStage.css guards.
// Loads the real exported `resolveStageLayout` directly from DeclarativeStage.tsx via Node's
// built-in stripTypeScriptTypes (zero duplicated logic, full static type verification).

import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import type { WorkspaceMode } from '../shared/types.ts';
import type {
  clampMasterRatio as ClampMasterRatioFn,
  isBoundedViewportKind as IsBoundedViewportKindFn,
  ResolvedStageLayout,
  resolveStageLayout as ResolveStageLayoutFn,
  slotTransitionName as SlotTransitionNameFn,
} from '../web/src/construct/DeclarativeStage.tsx';

function loadExportedHelper<T>(relativePath: string, exportName: string): T {
  const absPath = fileURLToPath(new URL(relativePath, import.meta.url));
  const src = readFileSync(absPath, 'utf8');
  const marker = `export function ${exportName}(`;
  const start = src.indexOf(marker);
  if (start < 0) {
    throw new Error(`Expected "${marker}" in ${relativePath}`);
  }

  let parenDepth = 0;
  let bodyStart = -1;
  for (let i = start + marker.length - 1; i < src.length; i++) {
    const ch = src[i];
    if (ch === '(') parenDepth++;
    else if (ch === ')') parenDepth--;
    else if (ch === '{' && parenDepth === 0) {
      bodyStart = i;
      break;
    }
  }
  if (bodyStart < 0) {
    throw new Error(`Could not find function body for ${exportName} in ${relativePath}`);
  }

  let braceDepth = 0;
  let end = -1;
  for (let i = bodyStart; i < src.length; i++) {
    const ch = src[i];
    if (ch === '{') braceDepth++;
    else if (ch === '}') {
      braceDepth--;
      if (braceDepth === 0) {
        end = i + 1;
        break;
      }
    }
  }
  if (end < 0) {
    throw new Error(`Unclosed function body for ${exportName} in ${relativePath}`);
  }

  const fnDeclTs = src.slice(start, end).replace(/^export\s+/, '');
  const fnDeclJs = stripTypeScriptTypes(fnDeclTs);
  const evaluate = new Function(`${fnDeclJs}\nreturn ${exportName};`) as () => unknown;
  const fn = evaluate();
  if (typeof fn !== 'function') {
    throw new Error(`Failed to evaluate exported function ${exportName} from ${relativePath}`);
  }
  return fn as T;
}

const resolveStageLayout = loadExportedHelper<typeof ResolveStageLayoutFn>(
  '../web/src/construct/DeclarativeStage.tsx',
  'resolveStageLayout',
);
const clampMasterRatio = loadExportedHelper<typeof ClampMasterRatioFn>(
  '../web/src/construct/DeclarativeStage.tsx',
  'clampMasterRatio',
);
const isBoundedViewportKind = loadExportedHelper<typeof IsBoundedViewportKindFn>(
  '../web/src/construct/DeclarativeStage.tsx',
  'isBoundedViewportKind',
);
const slotTransitionName = loadExportedHelper<typeof SlotTransitionNameFn>(
  '../web/src/construct/DeclarativeStage.tsx',
  'slotTransitionName',
);

const cssPath = fileURLToPath(new URL('../web/src/construct/workspaceStage.css', import.meta.url));
const stageSrcPath = fileURLToPath(new URL('../web/src/construct/DeclarativeStage.tsx', import.meta.url));
const parkedSrcPath = fileURLToPath(new URL('../web/src/construct/ParkedSlotsBar.tsx', import.meta.url));

describe('resolveStageLayout', () => {
  const matrix: Array<[WorkspaceMode, number, ResolvedStageLayout]> = [
    // focus mode always resolves to focus
    ['focus', 0, 'focus'],
    ['focus', 1, 'focus'],
    ['focus', 2, 'focus'],
    ['focus', 3, 'focus'],
    ['focus', 4, 'focus'],

    // split mode falls back safely for 0/1 slots and scales cleanly for 3/4 slots
    ['split', 0, 'focus'],
    ['split', 1, 'focus'],
    ['split', 2, 'split'],
    ['split', 3, 'grid-3'],
    ['split', 4, 'grid-4'],

    // grid mode adapts cleanly across 0..4 slots
    ['grid', 0, 'focus'],
    ['grid', 1, 'focus'],
    ['grid', 2, 'grid-2'],
    ['grid', 3, 'grid-3'],
    ['grid', 4, 'grid-4'],

    // takeover mode always resolves to takeover
    ['takeover', 0, 'takeover'],
    ['takeover', 1, 'takeover'],
    ['takeover', 2, 'takeover'],
    ['takeover', 3, 'takeover'],
    ['takeover', 4, 'takeover'],
  ];

  it.each(matrix)('resolves mode=%s with slotCount=%i to %s', (mode, slotCount, expected) => {
    expect(resolveStageLayout(mode, slotCount)).toBe(expected);
  });

  it('clamps out-of-range and non-finite slot counts safely', () => {
    expect(resolveStageLayout('split', -2)).toBe('focus');
    expect(resolveStageLayout('grid', Number.NaN)).toBe('focus');
    expect(resolveStageLayout('grid', Number.POSITIVE_INFINITY)).toBe('focus');
    expect(resolveStageLayout('grid', 9)).toBe('grid-4');
    expect(resolveStageLayout('split', 7)).toBe('grid-4');
    expect(resolveStageLayout('grid', 3.9)).toBe('grid-3');
  });
});

describe('workspaceStage.css static guards', () => {
  const rawCss = readFileSync(cssPath, 'utf8');
  const css = rawCss.replace(/\/\*[\s\S]*?\*\//g, '');

  it('never uses backdrop-filter: var(...) (Vite 8 LightningCSS drops it)', () => {
    expect(css).not.toMatch(/backdrop-filter\s*:\s*var\(/i);
    expect(css).toMatch(/-webkit-backdrop-filter\s*:\s*blur\(/i);
    expect(css).toMatch(/backdrop-filter\s*:\s*blur\(/i);
  });

  it('keeps everything on one non-overlapping plane with zero position: fixed overlays', () => {
    expect(css).not.toMatch(/position\s*:\s*fixed\b/i);
  });

  it('closes every block it opens and never nests a top-level rule', () => {
    let depth = 0;
    let atRule = 0;
    for (const line of css.split('\n')) {
      if (/^[^\s@}]/.test(line) && line.includes('{')) {
        expect(depth - atRule, line).toBe(0);
      }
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

  it('defines all resolved stage layout classes, light-theme parity, and reduced-motion safety', () => {
    for (const cls of [
      '.dstage-focus',
      '.dstage-split',
      '.dstage-grid-2',
      '.dstage-grid-3',
      '.dstage-grid-4',
      '.dstage-takeover',
    ]) {
      expect(css).toContain(cls);
    }
    expect(css).toContain(":root[data-theme='light']");
    expect(css).toContain('@media (prefers-color-scheme: light)');
    expect(css).toContain('@media (prefers-reduced-motion: reduce)');
  });

  it('defines Milestone 13B divider, pin/promote controls, parked bar, master-ratio tracks & crisp popover', () => {
    for (const selector of [
      '.dstage-divider',
      '.dstage-slot-pin',
      '.dstage-slot-pin.is-pinned',
      '.dstage-slot-action',
      '.dstage-resize-shield',
      '.parked-bar',
      '.parked-chip',
      '.has-divider',
      '--master-ratio',
      'rgb(24 26 34 / 0.92)',
    ]) {
      expect(css).toContain(selector);
    }

    // Reduced-motion block covers the new interactive stage controls and parked chips.
    const reducedBlock = css.slice(css.indexOf('@media (prefers-reduced-motion: reduce)'));
    for (const cls of [
      '.dstage-slot-pin',
      '.dstage-slot-action',
      '.dstage-divider-track',
      '.dstage-divider-grip',
      '.parked-chip',
    ]) {
      expect(reducedBlock).toContain(cls);
    }
  });

  it('defines Milestone 15B intent confirmation pill, chromeless WidgetPane, light-theme parity, and reduced-motion coverage', () => {
    for (const selector of [
      '.intent-confirm-bar',
      '.intent-confirm-text',
      '.intent-confirm-action',
      '.intent-confirm-detail',
      '.intent-confirm-actions',
      '.intent-confirm-send',
      '.intent-confirm-dismiss',
      '.intent-confirm-sent',
      '.dstage-slot-body.is-viewport .widget-pane',
      '.dstage-slot-body.is-viewport .widget-pane.is-running .widget-bar',
      '.dstage-slot-body.is-viewport .widget-pane.is-running .widget-bar-left',
    ]) {
      expect(css).toContain(selector);
    }

    // Explicit light-theme parity
    expect(css).toContain(":root[data-theme='light'] .intent-confirm-bar");
    expect(css).toContain(":root[data-theme='light'] .intent-confirm-send");
    expect(css).toContain(":root[data-theme='light'] .dstage-slot-body.is-viewport .widget-pane.is-running .widget-bar");

    // System prefers-color-scheme light-theme parity
    const mediaLightIdx = css.indexOf('@media (prefers-color-scheme: light)');
    const mediaLightBlock = css.slice(mediaLightIdx, css.indexOf('@media (prefers-reduced-motion: reduce)'));
    expect(mediaLightBlock).toContain(".intent-confirm-bar");
    expect(mediaLightBlock).toContain(".intent-confirm-send");
    expect(mediaLightBlock).toContain(".widget-pane.is-running .widget-bar");

    // Reduced-motion coverage
    const reducedBlock = css.slice(css.indexOf('@media (prefers-reduced-motion: reduce)'));
    for (const cls of [
      '.intent-confirm-bar',
      '.intent-confirm-send',
      '.intent-confirm-dismiss',
      '.widget-bar',
    ]) {
      expect(reducedBlock).toContain(cls);
    }
  });
});

describe('clampMasterRatio', () => {
  it('clamps master/stack ratio into [0.34..0.72] and falls back safely on non-finite inputs', () => {
    expect(clampMasterRatio(0.56)).toBe(0.56);
    expect(clampMasterRatio(0.1)).toBe(0.34);
    expect(clampMasterRatio(-0.5)).toBe(0.34);
    expect(clampMasterRatio(0.95)).toBe(0.72);
    expect(clampMasterRatio(Number.NaN)).toBe(0.56);
    expect(clampMasterRatio(Number.POSITIVE_INFINITY)).toBe(0.56);
    expect(clampMasterRatio(Number.NEGATIVE_INFINITY)).toBe(0.56);
  });
});

describe('Milestone 12B / 13B component design ethos hygiene', () => {
  it('omits AI-slop gaze / glass-surface attributes and fixed overlays in TSX sources', () => {
    for (const file of [stageSrcPath, parkedSrcPath]) {
      const src = readFileSync(file, 'utf8');
      expect(src).not.toContain('data-gaze');
      expect(src).not.toContain('data-glass-surface');
      expect(src).not.toMatch(/position:\s*['"]fixed['"]/);
    }
  });

  it('keeps layout slots open & frameless while framing only bounded viewports (terminal, preview, widget)', () => {
    // 1. Bounded viewports earn a crisp inner frame; open surfaces never do.
    expect(isBoundedViewportKind('terminal')).toBe(true);
    expect(isBoundedViewportKind('preview')).toBe(true);
    expect(isBoundedViewportKind('widget')).toBe(true);
    expect(isBoundedViewportKind('thread')).toBe(false);
    expect(isBoundedViewportKind('artifact')).toBe(false);
    expect(isBoundedViewportKind('mission')).toBe(false);
    expect(isBoundedViewportKind('changes')).toBe(false);

    // 2. Primary Master chat never gets a duplicate wrapper header or kind tag pill.
    const stageSrc = readFileSync(stageSrcPath, 'utf8');
    expect(stageSrc).toContain("slot().kind === 'thread' && index() === 0");
    expect(stageSrc).not.toContain('dstage-slot-tag');
    expect(stageSrc).toContain("'is-viewport': isBoundedViewportKind(slot().kind)");

    // 3. No CSS rule targeting .dstage-slot (outside .dstage-slot-body.is-viewport) may wrap slots in a boxed card.
    const rawCss = readFileSync(cssPath, 'utf8').replace(/\/\*[\s\S]*?\*\//g, '');
    const ruleRe = /([^{}@]+)\{([^{}]+)\}/g;
    for (const match of rawCss.matchAll(ruleRe)) {
      const selector = match[1].trim();
      const body = match[2];
      if (!/\.dstage-slot(?:-\d)?(?:\s|,|:|$)/.test(selector)) continue;
      if (/\.dstage-slot-(?!\d)/.test(selector)) continue;
      // Parse declarations cleanly: only transparent background, zero radius, and zero enclosing box border allowed.
      for (const decl of body.split(';')) {
        const colon = decl.indexOf(':');
        if (colon < 0) continue;
        const prop = decl.slice(0, colon).trim().toLowerCase();
        const val = decl.slice(colon + 1).trim().toLowerCase();
        if (prop === 'border-radius') {
          expect(val, `selector "${selector}" must not round .dstage-slot into a card`).toBe('0');
        }
        if (prop === 'border') {
          expect(val, `selector "${selector}" must not add an enclosing box border to .dstage-slot`).toBe('none');
        }
        if (prop === 'background' || prop === 'background-color') {
          expect(val, `selector "${selector}" must not tint .dstage-slot into a card`).toBe('transparent');
        }
      }
    }

    // 4. Bounded viewport inner frame exists in workspaceStage.css.
    expect(rawCss).toContain('.dstage-slot-body.is-viewport');

    // 5. Shared-element View Transitions Level 2 slot morphing & stability across synthetic vs persisted slot ids.
    const tSynthetic = slotTransitionName({ id: 'primary', kind: 'thread', sessionId: 'sess_42' }, 0);
    const tPersisted = slotTransitionName({ id: 'main', kind: 'thread', sessionId: 'sess_42' }, 0);
    expect(tSynthetic).toBe(tPersisted);
    expect(tSynthetic).toMatch(/^[a-z][a-z0-9_-]*$/);

    const seen = new Set<string>();
    const n1 = slotTransitionName({ id: 'a', kind: 'changes' }, 0, seen);
    const n2 = slotTransitionName({ id: 'b', kind: 'changes' }, 1, seen);
    expect(n1).not.toBe(n2);
    expect(rawCss).toContain('view-transition-class: dstage-morph');
    expect(rawCss).toContain('dstage-materialize');
    expect(rawCss).toContain('dstage-dissolve');
  });
});
