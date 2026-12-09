// Unit tests for Milestone 14B:
// - Quiet Obsidian Design Kit (`buildObsidianKitCss`)
// - Sandboxed document integration (`buildSandboxedDocument`, `buildInteractiveDocument`)
// - Tier-1 native `parseSurfacePayload` (loaded directly from `SurfacePane.tsx`)
// - `surfacePane.css` static open-canvas, light-theme, and reduced-motion guards

import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import { buildObsidianKitCss } from '../web/src/obsidianKit.ts';
import {
  buildInteractiveDocument,
  buildSandboxedDocument,
  INTERACTIVE_SANDBOX_CSP,
  SANDBOX_CSP,
} from '../web/src/sandbox.ts';
import type { parseSurfacePayload as ParseSurfacePayloadFn } from '../web/src/construct/SurfacePane.tsx';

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

function assertBalancedCss(rawCss: string): void {
  const css = rawCss.replace(/\/\*[\s\S]*?\*\//g, '');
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
}

const parseSurfacePayload = loadExportedHelper<typeof ParseSurfacePayloadFn>(
  '../web/src/construct/SurfacePane.tsx',
  'parseSurfacePayload',
);

const surfaceCssPath = fileURLToPath(new URL('../web/src/construct/surfacePane.css', import.meta.url));
const surfaceTsxPath = fileURLToPath(new URL('../web/src/construct/SurfacePane.tsx', import.meta.url));

describe('buildObsidianKitCss', () => {
  const coreTokens = [
    '--ss-bg',
    '--ss-surface',
    '--ss-surface-2',
    '--ss-hairline',
    '--ss-hairline-strong',
    '--ss-text',
    '--ss-text-2',
    '--ss-muted',
    '--ss-accent',
    '--ss-amber',
    '--ss-good',
    '--ss-bad',
    '--ss-sans',
    '--ss-mono',
  ];

  const coreClasses = [
    '.ss-stack',
    '.ss-row',
    '.ss-grid',
    '.ss-grid-2',
    '.ss-grid-3',
    '.ss-divider',
    '.ss-panel',
    '.ss-metric',
    '.ss-label',
    '.ss-value',
    '.ss-delta',
    '.ss-pill',
    '.ss-dot',
    '.ss-btn',
    '.ss-bar',
    '.ss-bar-fill',
    '.ss-table',
    '.ss-kv',
    '.ss-mono',
    '.ss-callout',
  ];

  it('emits all core tokens, precision classes, theme parity, and reduced-motion rules for dark & light', () => {
    const darkCss = buildObsidianKitCss('dark');
    const lightCss = buildObsidianKitCss('light');

    for (const css of [darkCss, lightCss]) {
      for (const token of coreTokens) {
        expect(css).toContain(token);
      }
      for (const cls of coreClasses) {
        expect(css).toContain(cls);
      }
      expect(css).toContain(':root[data-theme="dark"]');
      expect(css).toContain(':root[data-theme="light"]');
      expect(css).toContain('@media (prefers-reduced-motion: reduce)');
      expect(css).not.toMatch(/https?:\/\//i);
      expect(css).not.toMatch(/@import\b/i);
      expect(css).not.toMatch(/backdrop-filter\s*:\s*var\(/i);
      assertBalancedCss(css);
    }

    // Initial :root block matches requested scheme tokens.
    const darkRoot = darkCss.slice(0, darkCss.indexOf(':root[data-theme="dark"]'));
    const lightRoot = lightCss.slice(0, lightCss.indexOf(':root[data-theme="dark"]'));
    expect(darkRoot).toContain('--ss-bg: #0a0c10;');
    expect(darkRoot).toContain('--ss-accent: #7ea6ff;');
    expect(lightRoot).toContain('--ss-bg: #f8f9fb;');
    expect(lightRoot).toContain('--ss-accent: #0071e3;');
  });
});

describe('sandboxed document Obsidian Kit integration', () => {
  it('embeds Obsidian Kit in buildSandboxedDocument while keeping strict CSP first in <head>', () => {
    const doc = buildSandboxedDocument('<div class="ss-panel"><span class="ss-value">42ms</span></div>', {}, 'dark');

    const headIdx = doc.indexOf('<head>');
    const cspIdx = doc.indexOf(SANDBOX_CSP);
    const styleIdx = doc.indexOf('<style>');
    const bodyIdx = doc.indexOf('<body>');

    expect(headIdx).toBeGreaterThan(0);
    expect(cspIdx).toBeGreaterThan(headIdx);
    expect(cspIdx).toBeLessThan(styleIdx);
    expect(styleIdx).toBeLessThan(bodyIdx);

    expect(doc).toContain('--ss-bg: #0a0c10;');
    expect(doc).toContain('.ss-panel');
    expect(doc).toContain('.ss-metric');
    expect(doc).toContain('.sp-root');
    expect(doc).not.toContain('#1c1c1e');
  });

  it('embeds Obsidian Kit in buildInteractiveDocument while keeping strict interactive CSP first in <head>', () => {
    const doc = buildInteractiveDocument(
      '<div class="ss-stack"><button class="ss-btn is-primary">Run</button></div>',
      { '--accent': '#7ea6ff' },
      'light',
      'tok_obsidian_123456',
    );

    const headIdx = doc.indexOf('<head>');
    const cspIdx = doc.indexOf(INTERACTIVE_SANDBOX_CSP);
    const styleIdx = doc.indexOf('<style>');
    const scriptIdx = doc.indexOf('<script>');
    const rootIdx = doc.indexOf('<div id="sp-root"');

    expect(cspIdx).toBeGreaterThan(headIdx);
    expect(cspIdx).toBeLessThan(styleIdx);
    expect(styleIdx).toBeLessThan(scriptIdx);
    expect(scriptIdx).toBeLessThan(rootIdx);

    expect(doc).toContain('--ss-bg: #f8f9fb;');
    expect(doc).toContain('.ss-btn');
    expect(doc).toContain('.ss-callout');
    expect(doc).toContain('#sp-root');
    expect(doc).not.toContain('#1c1c1e');
  });
});

describe('parseSurfacePayload', () => {
  it('parses a complete valid payload covering all 6 block kinds', () => {
    const input = JSON.stringify({
      subtitle: 'Live benchmark readout across model runners',
      blocks: [
        {
          kind: 'metrics',
          title: 'Latency',
          items: [
            { label: 'P50', value: '42ms', delta: '-12%', tone: 'good' },
            { label: 'P99', value: '188ms', delta: '+4ms', tone: 'warn' },
          ],
        },
        {
          kind: 'compare',
          title: 'Model Matrix',
          columns: ['Claude', 'Codex', 'Gemini'],
          rows: [
            { label: 'First token', cells: ['310ms', '280ms', '195ms'], highlight: 2 },
            { label: 'Out-of-range highlight', cells: ['A', 'B', 'C'], highlight: 9 },
          ],
        },
        {
          kind: 'bars',
          title: 'Budget',
          items: [
            { label: 'Context window', value: 64, max: 100, display: '64%', tone: 'accent' },
            { label: 'Quota', value: 92, display: '92 / 100', tone: 'warn' },
          ],
        },
        {
          kind: 'steps',
          title: 'Pipeline',
          items: [
            { title: 'Scope lock', status: 'done', detail: 'Contract verified' },
            { title: 'Build in isolation', status: 'active' },
            { title: 'Browser proof', status: 'pending' },
            { title: 'Look gate', status: 'blocked', detail: 'Awaiting Oskar' },
          ],
        },
        {
          kind: 'kv',
          title: 'Environment',
          items: [
            { key: 'Branch', value: 'm14/track-b-obsidian-kit-surface', mono: true },
            { key: 'Port', value: '4317' },
          ],
        },
        {
          kind: 'callout',
          title: 'Note',
          body: 'All sandboxed artifacts run with zero network access.',
          tone: 'accent',
        },
      ],
    });

    const parsed = parseSurfacePayload(input);
    expect(parsed).toBeDefined();
    expect(parsed?.subtitle).toBe('Live benchmark readout across model runners');
    expect(parsed?.blocks).toHaveLength(6);

    const compare = parsed?.blocks[1];
    expect(compare?.kind).toBe('compare');
    if (compare?.kind === 'compare') {
      expect(compare.rows[0]?.highlight).toBe(2);
      expect(compare.rows[1]?.highlight).toBeUndefined();
    }

    const steps = parsed?.blocks[3];
    expect(steps?.kind).toBe('steps');
    if (steps?.kind === 'steps') {
      expect(steps.items.map((s) => s.status)).toEqual(['done', 'active', 'pending', 'blocked']);
    }

    const kv = parsed?.blocks[4];
    expect(kv?.kind).toBe('kv');
    if (kv?.kind === 'kv') {
      expect(kv.items[0]?.mono).toBe(true);
      expect(kv.items[1]?.mono).toBeUndefined();
    }
  });

  it('returns undefined for malformed JSON, empty blocks, and non-object inputs', () => {
    expect(parseSurfacePayload(undefined)).toBeUndefined();
    expect(parseSurfacePayload('')).toBeUndefined();
    expect(parseSurfacePayload('   ')).toBeUndefined();
    expect(parseSurfacePayload('{not valid json')).toBeUndefined();
    expect(parseSurfacePayload('null')).toBeUndefined();
    expect(parseSurfacePayload('[]')).toBeUndefined();
    expect(parseSurfacePayload('"hello"')).toBeUndefined();
    expect(parseSurfacePayload('42')).toBeUndefined();
    expect(parseSurfacePayload(JSON.stringify({}))).toBeUndefined();
    expect(parseSurfacePayload(JSON.stringify({ blocks: [] }))).toBeUndefined();
    expect(parseSurfacePayload(JSON.stringify({ blocks: [{ kind: 'unknown' }] }))).toBeUndefined();
    expect(
      parseSurfacePayload(
        JSON.stringify({
          blocks: [
            { kind: 'metrics', items: [{ label: '', value: '' }] },
            { kind: 'steps', items: [{ title: 'Bad', status: 'bogus' }] },
            { kind: 'callout', body: '   ' },
          ],
        }),
      ),
    ).toBeUndefined();
  });
});

describe('surfacePane.css & SurfacePane.tsx open-canvas guards', () => {
  const rawCss = readFileSync(surfaceCssPath, 'utf8');
  const css = rawCss.replace(/\/\*[\s\S]*?\*\//g, '');
  const tsx = readFileSync(surfaceTsxPath, 'utf8');

  it('keeps surfacePane.css frameless on obsidian with light-theme parity and reduced-motion safety', () => {
    assertBalancedCss(rawCss);
    expect(css).not.toMatch(/position\s*:\s*fixed\b/i);
    expect(css).not.toMatch(/backdrop-filter\s*:\s*var\(/i);
    expect(css).not.toMatch(/https?:\/\//i);
    expect(css).toContain(":root[data-theme='light']");
    expect(css).toContain('@media (prefers-color-scheme: light)');
    expect(css).toContain('@media (prefers-reduced-motion: reduce)');

    // Open-canvas invariant: .ss-surface-pane never draws an enclosing box card.
    const paneMatch = /\.ss-surface-pane\s*\{([^}]+)\}/.exec(css);
    expect(paneMatch).not.toBeNull();
    const paneDecl = paneMatch![1]!;
    expect(paneDecl).toMatch(/background\s*:\s*transparent/);
    expect(paneDecl).toMatch(/border\s*:\s*none/);
    expect(paneDecl).toMatch(/border-radius\s*:\s*0/);

    // Phone comparison reflow & breathing margins (zero right-edge clipping at 390px).
    expect(css).toMatch(/@media\s*\(max-width:\s*520px\)/);
    expect(css).toContain('padding: 14px 16px 28px;');
    expect(css).toContain('table-layout: fixed;');

    // Tier-2 Obsidian Kit uses transparent floor & hairline .ss-panel bands (zero boxed mini-dashboard cards, zero ALL-CAPS telemetry headers).
    const kitCss = buildObsidianKitCss('dark');
    expect(kitCss).toMatch(/html,\s*body\s*\{[^}]*background:\s*transparent;/);
    expect(kitCss).toMatch(/\.ss-panel,\s*\.card\s*\{[^}]*background:\s*transparent;[^}]*border:\s*none;[^}]*border-top:\s*0\.5px solid var\(--ss-hairline\);[^}]*border-radius:\s*0;/);
    expect(kitCss).not.toMatch(/text-transform\s*:\s*uppercase/i);
    expect(css).not.toMatch(/text-transform\s*:\s*uppercase/i);
  });

  it('omits fixed overlays and AI-slop attributes in SurfacePane.tsx', () => {
    expect(tsx).not.toContain('data-gaze');
    expect(tsx).not.toContain('data-glass-surface');
    expect(tsx).not.toMatch(/position:\s*['"]fixed['"]/);
  });
});
