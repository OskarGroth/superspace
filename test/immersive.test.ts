import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { beforeEach, describe, expect, it } from 'vitest';
import type { Entry, WorkspaceSlot } from '../shared/types.ts';
import { extractArtifactSkyPalette } from '../web/src/construct/skyPalette.ts';
import {
  enterImmersive,
  exitImmersive,
  extractLatestSkyTurn,
  handleImmersiveEscape,
  immersiveStore,
  isImmersibleSlot,
  pickImmersibleSlot,
  setImmersiveHud,
  setImmersiveQuiet,
  toggleImmersiveHud,
} from '../web/src/state/immersive.ts';

const THREAD_SLOT: WorkspaceSlot = { id: 'primary', kind: 'thread', sessionId: 's1' };
const ARTIFACT_SLOT: WorkspaceSlot = { id: 'art-1', kind: 'artifact', artifactId: 'a1', title: 'Architecture Visual' };
const PREVIEW_SLOT: WorkspaceSlot = { id: 'prev-1', kind: 'preview', artifactId: 'p1', title: 'Localhost :3000' };
const CHANGES_SLOT: WorkspaceSlot = { id: 'changes-1', kind: 'changes', sessionId: 's1' };

describe('immersive artifact mode state', () => {
  beforeEach(() => {
    exitImmersive();
  });

  it('allows immersing non-thread slots and rejects thread or undefined slots', () => {
    expect(isImmersibleSlot(undefined)).toBe(false);
    expect(isImmersibleSlot(THREAD_SLOT)).toBe(false);
    expect(isImmersibleSlot(ARTIFACT_SLOT)).toBe(true);
    expect(isImmersibleSlot(PREVIEW_SLOT)).toBe(true);
    expect(isImmersibleSlot(CHANGES_SLOT)).toBe(true);
    expect(isImmersibleSlot({ id: 'w1', kind: 'widget', widgetId: 'w1' })).toBe(true);
    expect(isImmersibleSlot({ id: 'm1', kind: 'mission' })).toBe(true);
    expect(isImmersibleSlot({ id: 't1', kind: 'terminal', sessionId: 's1' })).toBe(true);
  });

  it('picks artifact/preview/widget slots over utility slots for ⌘⇧F', () => {
    expect(pickImmersibleSlot([THREAD_SLOT])).toBeUndefined();
    expect(pickImmersibleSlot([THREAD_SLOT, CHANGES_SLOT])).toEqual(CHANGES_SLOT);
    expect(pickImmersibleSlot([THREAD_SLOT, CHANGES_SLOT, PREVIEW_SLOT])).toEqual(PREVIEW_SLOT);
    expect(pickImmersibleSlot([THREAD_SLOT, ARTIFACT_SLOT, CHANGES_SLOT])).toEqual(ARTIFACT_SLOT);
  });

  it('enters collapsed & awake, toggles Sky card cleanly, and auto-collapses when marked quiet', () => {
    enterImmersive(THREAD_SLOT);
    expect(immersiveStore.get().slot).toBeUndefined();

    enterImmersive(ARTIFACT_SLOT);
    expect(immersiveStore.get()).toEqual({
      slot: ARTIFACT_SLOT,
      hud: 'collapsed',
      quiet: false,
    });

    toggleImmersiveHud();
    expect(immersiveStore.get().hud).toBe('card');
    expect(immersiveStore.get().quiet).toBe(false);

    setImmersiveQuiet(true);
    expect(immersiveStore.get().hud).toBe('collapsed');
    expect(immersiveStore.get().quiet).toBe(true);

    setImmersiveHud('history');
    expect(immersiveStore.get().hud).toBe('history');
    expect(immersiveStore.get().quiet).toBe(false);
  });

  it('cascades Escape: full history -> Sky card -> collapsed prompt -> exit immersive', () => {
    expect(handleImmersiveEscape()).toBe(false);

    enterImmersive(PREVIEW_SLOT);
    setImmersiveHud('history');

    expect(handleImmersiveEscape()).toBe(true);
    expect(immersiveStore.get().hud).toBe('card');

    expect(handleImmersiveEscape()).toBe(true);
    expect(immersiveStore.get().hud).toBe('collapsed');
    expect(immersiveStore.get().slot).toEqual(PREVIEW_SLOT);

    expect(handleImmersiveEscape()).toBe(true);
    expect(immersiveStore.get().slot).toBeUndefined();

    expect(handleImmersiveEscape()).toBe(false);
  });

  it('extracts latest Sky turn prompt, compact tool pills, reply, and turn count cleanly', () => {
    const entries: Entry[] = [
      { id: 'u1', kind: 'user', text: 'First question', images: 0 },
      { id: 'a1', kind: 'assistant', text: 'First answer' },
      { id: 'u2', kind: 'user', text: 'find a good bar near there', images: 0 },
      { id: 't1', kind: 'tool-use', toolUseId: 'tu-1', name: 'Read', input: { file_path: '/Users/demo/bars.md' } },
      { id: 'r1', kind: 'tool-result', toolUseId: 'tu-1', isError: false, text: 'ok', images: 0, truncated: false },
      { id: 'a2', kind: 'assistant', text: 'Here are some great bars near Mijote.' },
    ];
    const summary = extractLatestSkyTurn(entries, null);
    expect(summary.turnCount).toBe(2);
    expect(summary.promptText).toBe('find a good bar near there');
    expect(summary.tools).toEqual([{ id: 'tu-1', label: 'Read · bars.md', done: true }]);
    expect(summary.replyText).toBe('Here are some great bars near Mijote.');
    expect(summary.streaming).toBe(false);
  });

  it('extracts vibrant two-stop Sky Smoke palettes from artifact CSS gradients and stays neutral on plain pages', () => {
    const html = `<style>body{background:linear-gradient(135deg,#6b21a8,#ec4899);color:#fff;}</style>`;
    const pal = extractArtifactSkyPalette(html, true);
    expect(pal.hasChromatic).toBe(true);
    expect(pal.surfaceTone).toBe('dark');
    const stops = [pal.a, pal.b];
    expect(stops.some(([r, g]) => r > 0.7 && r > g)).toBe(true);
    expect(stops.some(([, g, b]) => b > 0.65 && b > g)).toBe(true);

    const neutralLight = extractArtifactSkyPalette('# Plain Markdown Note', true, false);
    expect(neutralLight.hasChromatic).toBe(false);
    expect(neutralLight.surfaceTone).toBe('light');
    // Neutral fallback must never inject fake blue chroma.
    expect(Math.abs(neutralLight.a[2] - neutralLight.a[0])).toBeLessThan(0.1);
  });

  it('preserves CSS invariants (literal backdrop-filter, light theme, reduced motion, macOS inset, anti-spoof scrim)', () => {
    const css = readFileSync(resolve('web/src/construct/immersive.css'), 'utf8');
    const withoutComments = css.replace(/\/\*[\s\S]*?\*\//g, '');
    expect(withoutComments).not.toMatch(/backdrop-filter:\s*var\(/);
    expect(css).toContain('-webkit-backdrop-filter: blur(');
    expect(css).toContain(":root[data-theme='light']");
    expect(css).toContain('@media (prefers-reduced-motion: reduce)');
    expect(css).toContain(":root[data-desktop='macos'] .immersive-topbar");
    expect(css).toContain('.immersive-approval-scrim');
  });
});
