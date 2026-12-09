import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import { clipMaskRect, computeSoftBoxMask, fingerprintMaskRects } from '../web/src/construct/softBoxMask.ts';

describe('softBoxMask — content-hugging Gaussian optical blur mask', () => {
  it('leaves empty space completely transparent (alpha === 0) while solidly covering drawn content', () => {
    // Simulate a chat with content near the top (y: 60..190) and a composer at the bottom (y: 780..850),
    // leaving 590px of completely empty chat space in the middle.
    const mask = computeSoftBoxMask(
      1440,
      900,
      [
        { x: 280, y: 60, w: 540, h: 130, padX: 20, padY: 14 },
        { x: 280, y: 780, w: 540, h: 70, padX: 20, padY: 14 },
      ],
      24,
    );

    const sample = (cssX: number, cssY: number): number => {
      const gx = Math.min(mask.width - 1, Math.max(0, Math.round((cssX / 1440) * mask.width)));
      const gy = Math.min(mask.height - 1, Math.max(0, Math.round((cssY / 900) * mask.height)));
      return mask.alpha[gy * mask.width + gx]!;
    };

    // Drawn top message center: solidly masked
    expect(sample(550, 125)).toBeGreaterThan(0.95);
    // Drawn bottom composer center: solidly masked
    expect(sample(550, 815)).toBeGreaterThan(0.9);
    // Empty middle of the chat (450px away from both): completely clear (zero blur!)
    expect(sample(550, 480)).toBe(0);
    // Empty right side of viewport: completely clear (zero blur!)
    expect(sample(1200, 480)).toBe(0);
  });

  it('produces a smooth monotonic Gaussian falloff with zero hard step or double-stack ceiling violation', () => {
    // Overlapping boxes union cleanly and never exceed 1.0
    const mask = computeSoftBoxMask(
      1000,
      600,
      [
        { x: 200, y: 200, w: 220, h: 160, padX: 16, padY: 12 },
        { x: 260, y: 220, w: 200, h: 140, padX: 16, padY: 12 },
      ],
      28,
    );

    for (let i = 0; i < mask.alpha.length; i++) {
      expect(mask.alpha[i]).toBeGreaterThanOrEqual(0);
      expect(mask.alpha[i]).toBeLessThanOrEqual(1);
    }

    // Sampling outward from box interior to far right decays monotonically to 0
    const row = Math.round((280 / 600) * mask.height);
    const startCol = Math.round((350 / 1000) * mask.width);
    const endCol = Math.round((640 / 1000) * mask.width);
    let prev = mask.alpha[row * mask.width + startCol]!;
    expect(prev).toBeGreaterThan(0.95);
    for (let x = startCol + 1; x <= endCol; x++) {
      const cur = mask.alpha[row * mask.width + x]!;
      expect(cur).toBeLessThanOrEqual(prev + 1e-6);
      prev = cur;
    }
    expect(prev).toBe(0);
  });

  it('clips scrolled rects cleanly to their container and returns empty mask for zero rects', () => {
    const empty = computeSoftBoxMask(1440, 900, []);
    expect(empty.alpha.every((v) => v === 0)).toBe(true);

    // Off-screen item above scroll viewport is dropped
    expect(
      clipMaskRect({ x: 100, y: -120, w: 400, h: 80 }, { x: 80, y: 40, w: 600, h: 500 }),
    ).toBeUndefined();

    // Partially visible item is clipped strictly to scroll bounds
    expect(
      clipMaskRect({ x: 100, y: 10, w: 400, h: 90, padX: 18 }, { x: 80, y: 40, w: 600, h: 500 }),
    ).toEqual({ x: 100, y: 40, w: 400, h: 60, padX: 18 });

    // Stable fingerprinting ignores sub-pixel jitter
    const fp1 = fingerprintMaskRects(1440, 900, [{ x: 100.1, y: 50.2, w: 300, h: 80 }]);
    const fp2 = fingerprintMaskRects(1440, 900, [{ x: 100.4, y: 50.3, w: 300, h: 80 }]);
    expect(fp1).toBe(fp2);
  });

  it('gives bounded semi-opaque viewports and glass panels their own literal backdrop-filter blur', () => {
    const root = join(import.meta.dirname, '..');
    const stageCss = readFileSync(join(root, 'web/src/construct/workspaceStage.css'), 'utf8');
    const hudCss = readFileSync(join(root, 'web/src/construct/orbitalHud.css'), 'utf8');

    const viewportRule = stageCss.match(/\.dstage-slot-body\.is-viewport\s*\{[^}]*\}/)?.[0] ?? '';
    expect(viewportRule).toContain('-webkit-backdrop-filter: blur(28px)');
    expect(viewportRule).toContain('backdrop-filter: blur(28px)');

    const reviewRule = hudCss.match(/\.review-forward-panel\s*\{[^}]*\}/)?.[0] ?? '';
    expect(reviewRule).toContain('-webkit-backdrop-filter: blur(24px)');
    expect(reviewRule).toContain('backdrop-filter: blur(24px)');
  });
});
