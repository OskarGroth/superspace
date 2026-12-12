import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { Db } from '../server/db.ts';
import { Spaces } from '../server/spaces.ts';
import { detectVisualAppearance } from '../shared/types.ts';
import { buildVisualDocument, SANDBOX_CSP, INTERACTIVE_SANDBOX_CSP } from '../shared/visualSandbox.ts';

const dirs: string[] = [];
afterEach(() => {
  while (dirs.length) rmSync(dirs.pop()!, { recursive: true, force: true });
});

describe('Living Artifacts: shared appearance, @layer superspace-kit, and revision guard', () => {
  it('auto-detects system for fragments and custom for full documents (ignoring BOM/comments)', () => {
    expect(detectVisualAppearance('<div class="ss-panel">Hello</div>')).toBe('system');
    expect(detectVisualAppearance('<!doctype html><html><body>Hi</body></html>')).toBe('custom');
    expect(detectVisualAppearance('\uFEFF<!-- banner -->\n<HTML lang="en"><body>Hi</body></html>')).toBe('custom');
    expect(detectVisualAppearance('<!-- comment --><div>Fragment</div>')).toBe('system');
  });

  it('wraps system kit rules in @layer superspace-kit with zero !important inside the layer and enforces script-src none on static visuals', () => {
    const built = buildVisualDocument({
      rawHtml: '<style>body { color: #ff00aa; }</style><div class="ss-panel">Card</div><script>window.x=1</script>',
      interactive: false,
      scheme: 'dark',
      opaqueBackground: true,
    });
    expect(built.appearance).toBe('system');
    expect(built.interactive).toBe(false);
    expect(built.csp).toBe(SANDBOX_CSP);
    expect(built.csp).toContain("script-src 'none'");
    expect(built.html).toContain('@layer superspace-kit {');
    const layerStart = built.html.indexOf('@layer superspace-kit {');
    const reducedIdx = built.html.indexOf('@media (prefers-reduced-motion: reduce)');
    expect(layerStart).toBeGreaterThan(-1);
    expect(reducedIdx).toBeGreaterThan(layerStart);
    expect(built.html.slice(layerStart, reducedIdx)).not.toContain('!important');
    expect(built.html).not.toContain('window.x=1');
    expect(built.html).toContain('color: #ff00aa');
  });

  it('preserves authored document structure, classes, and styles on custom canvases without kit resets while still sanitizing', () => {
    const fullDoc = `<!doctype html>
<html lang="en" class="editorial">
<head>
  <meta http-equiv="refresh" content="0;url=https://evil.example">
  <style>body { background: #fffbf2; font-family: Georgia, serif; }</style>
</head>
<body class="warm-theme">
  <h1>Bakery</h1>
  <script>alert('xss')</script>
  <iframe src="https://evil.example"></iframe>
</body>
</html>`;
    const staticCustom = buildVisualDocument({
      rawHtml: fullDoc,
      interactive: false,
      scheme: 'dark',
      opaqueBackground: true,
    });
    expect(staticCustom.appearance).toBe('custom');
    expect(staticCustom.html).not.toContain('@layer superspace-kit');
    expect(staticCustom.html).not.toContain('sp-root');
    expect(staticCustom.html).not.toContain('color-scheme:');
    expect(staticCustom.html).toContain('lang="en"');
    expect(staticCustom.html).toContain('class="editorial"');
    expect(staticCustom.html).toContain('class="warm-theme"');
    expect(staticCustom.html).toContain('background: #fffbf2');
    expect(staticCustom.html).toContain('--ss-bg:');
    expect(staticCustom.html).not.toContain('evil.example');
    expect(staticCustom.html).not.toContain("alert('xss')");
    expect(staticCustom.html).not.toContain('<iframe');

    const interactiveCustom = buildVisualDocument({
      rawHtml: fullDoc,
      interactive: true,
      scheme: 'dark',
    });
    expect(interactiveCustom.csp).toBe(INTERACTIVE_SANDBOX_CSP);
    expect(interactiveCustom.html).toContain('const IS_CUSTOM = true;');
    expect(interactiveCustom.html).toContain("alert('xss')");
    expect(interactiveCustom.html).not.toContain('<iframe');
    expect(interactiveCustom.html).not.toContain('evil.example');
  });

  it('persists appearance through presentFromAgent, patchFromAgent, readArtifactById, and expectedRevision-guarded restore', () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-art-app-'));
    dirs.push(dir);
    const db = new Db(join(dir, 'superspace.db'));
    const spaces = new Spaces(db);

    const created = spaces.presentFromAgent('sess-1', 'k1', {
      kind: 'visual',
      title: 'Landing Mockup',
      content: '<!doctype html><html><body><h1>V1</h1></body></html>',
      interactive: false,
    });
    expect(spaces.readArtifactById(created.id).appearance).toBe('custom');

    // Patching preserves appearance unless explicitly overridden.
    const patched = spaces.patchFromAgent('sess-1', 'k2', {
      id: created.id,
      edits: [{ old: '<h1>V1</h1>', new: '<h1>V2</h1>' }],
    });
    expect(patched.revision).toBe(2);
    expect(spaces.readArtifactById(created.id).appearance).toBe('custom');
    const snapAfterPatch = spaces.snapshot('main', []).artifacts.find((a) => a.id === created.id);
    expect(snapAfterPatch?.previousRevision).toBe(1);

    // Override appearance to system in rev 3.
    const patchedSys = spaces.patchFromAgent('sess-1', 'k3', {
      id: created.id,
      edits: [{ old: '<h1>V2</h1>', new: '<h1>V3</h1>' }],
      appearance: 'system',
    });
    expect(patchedSys.revision).toBe(3);
    expect(spaces.readArtifactById(created.id).appearance).toBe('system');

    // Stale expectedRevision is rejected atomically with 409 Conflict.
    expect(() => spaces.restoreArtifactRevision('main', created.id, 1, 2)).toThrow(/moved to revision 3/);

    // Matching expectedRevision restores rev 1 including its original 'custom' appearance!
    const restored = spaces.restoreArtifactRevision('main', created.id, 1, 3);
    expect(restored.artifact.revision).toBe(4);
    expect(restored.artifact.content).toContain('<h1>V1</h1>');
    expect(restored.artifact.appearance).toBe('custom');

    db.close();
  });
});
