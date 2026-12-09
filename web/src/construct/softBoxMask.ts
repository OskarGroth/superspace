// Content-hugging Gaussian SoftBoxMask generator. Computes a smooth, edge-free alpha mask
// hugging ONLY actual drawn UI elements so empty space stays 100% crisp and unblurred.
//
// Implementation notes:
// - Uses a fast O(N) 3-pass separable box blur (equivalent to a true Gaussian kernel) on a compact
//   downsampled alpha grid (~1/5 CSS resolution), taking < 0.5 ms per update with zero browser
//   `ctx.filter` incompatibilities and zero hard corners or overlapping double-stack artifacts.

export interface MaskRect {
  x: number;
  y: number;
  w: number;
  h: number;
  /** Optional padding in CSS pixels around the measured element before Gaussian falloff. */
  padX?: number;
  padY?: number;
}

export interface SoftMaskBuffer {
  width: number;
  height: number;
  /** Normalized alpha values in [0, 1], length = width * height. */
  alpha: Float32Array;
}

const DEFAULT_PAD_X = 14;
const DEFAULT_PAD_Y = 10;
const DEFAULT_FALLOFF_PX = 26;
const MAX_MASK_DIM = 300;

/**
 * Clips a candidate element rect against an optional scroll/clip container rect.
 * Returns `undefined` if the clipped intersection is empty or tiny (< 4px).
 */
export function clipMaskRect(rect: MaskRect, clip?: MaskRect): MaskRect | undefined {
  let x1 = rect.x;
  let y1 = rect.y;
  let x2 = rect.x + rect.w;
  let y2 = rect.y + rect.h;

  if (clip) {
    x1 = Math.max(x1, clip.x);
    y1 = Math.max(y1, clip.y);
    x2 = Math.min(x2, clip.x + clip.w);
    y2 = Math.min(y2, clip.y + clip.h);
  }

  const w = x2 - x1;
  const h = y2 - y1;
  if (!Number.isFinite(w) || !Number.isFinite(h) || w < 4 || h < 4) return undefined;
  return {
    x: x1,
    y: y1,
    w,
    h,
    ...(rect.padX !== undefined ? { padX: rect.padX } : {}),
    ...(rect.padY !== undefined ? { padY: rect.padY } : {}),
  };
}

/**
 * Builds a stable quantized fingerprint for a viewport size + rect list so the mask bitmap is
 * only recomputed when content geometry actually changes (>= 2px).
 */
export function fingerprintMaskRects(
  viewWidth: number,
  viewHeight: number,
  rects: readonly MaskRect[],
): string {
  const vw = Math.round(viewWidth / 2);
  const vh = Math.round(viewHeight / 2);
  if (rects.length === 0) return `${vw}x${vh}:empty`;
  const parts: string[] = [];
  for (let i = 0; i < rects.length; i++) {
    const r = rects[i]!;
    parts.push(
      `${Math.round(r.x / 2)},${Math.round(r.y / 2)},` +
        `${Math.round(r.w / 2)},${Math.round(r.h / 2)},` +
        `${Math.round((r.padX ?? DEFAULT_PAD_X) / 2)},${Math.round((r.padY ?? DEFAULT_PAD_Y) / 2)}`,
    );
  }
  return `${vw}x${vh}:${parts.join(';')}`;
}

function boxBlurHorizontal(src: Float32Array, dst: Float32Array, w: number, h: number, radius: number): void {
  const span = radius * 2 + 1;
  const inv = 1 / span;
  for (let y = 0; y < h; y++) {
    const row = y * w;
    let sum = 0;
    for (let dx = -radius; dx <= radius; dx++) {
      const sx = dx < 0 ? 0 : dx >= w ? w - 1 : dx;
      sum += src[row + sx]!;
    }
    for (let x = 0; x < w; x++) {
      dst[row + x] = sum * inv;
      const outX = x - radius;
      const inX = x + radius + 1;
      sum -= src[row + (outX < 0 ? 0 : outX)]!;
      sum += src[row + (inX >= w ? w - 1 : inX)]!;
    }
  }
}

function boxBlurVertical(src: Float32Array, dst: Float32Array, w: number, h: number, radius: number): void {
  const span = radius * 2 + 1;
  const inv = 1 / span;
  for (let x = 0; x < w; x++) {
    let sum = 0;
    for (let dy = -radius; dy <= radius; dy++) {
      const sy = dy < 0 ? 0 : dy >= h ? h - 1 : dy;
      sum += src[sy * w + x]!;
    }
    for (let y = 0; y < h; y++) {
      dst[y * w + x] = sum * inv;
      const outY = y - radius;
      const inY = y + radius + 1;
      sum -= src[(outY < 0 ? 0 : outY) * w + x]!;
      sum += src[(inY >= h ? h - 1 : inY) * w + x]!;
    }
  }
}

/**
 * Pure separable 3-pass Gaussian SoftBoxMask computation over a compact downsampled alpha buffer.
 * Overlapping rects union cleanly (`1.0` ceiling, never double-stacked), and empty space stays `0`.
 */
export function computeSoftBoxMask(
  viewWidth: number,
  viewHeight: number,
  rects: readonly MaskRect[],
  falloffPx = DEFAULT_FALLOFF_PX,
): SoftMaskBuffer {
  if (!Number.isFinite(viewWidth) || !Number.isFinite(viewHeight) || viewWidth <= 0 || viewHeight <= 0) {
    return { width: 1, height: 1, alpha: new Float32Array(1) };
  }

  const scale = Math.min(0.22, MAX_MASK_DIM / Math.max(viewWidth, viewHeight));
  const width = Math.max(16, Math.round(viewWidth * scale));
  const height = Math.max(16, Math.round(viewHeight * scale));
  const sx = width / viewWidth;
  const sy = height / viewHeight;

  const bufA = new Float32Array(width * height);
  if (rects.length === 0) {
    return { width, height, alpha: bufA };
  }

  // Stamp padded content rects with union semantics (1.0 inside any content box, 0 outside).
  for (let i = 0; i < rects.length; i++) {
    const r = rects[i]!;
    const px = r.padX ?? DEFAULT_PAD_X;
    const py = r.padY ?? DEFAULT_PAD_Y;
    const x0 = Math.max(0, Math.floor((r.x - px) * sx));
    const y0 = Math.max(0, Math.floor((r.y - py) * sy));
    const x1 = Math.min(width, Math.ceil((r.x + r.w + px) * sx));
    const y1 = Math.min(height, Math.ceil((r.y + r.h + py) * sy));
    for (let y = y0; y < y1; y++) {
      const row = y * width;
      for (let x = x0; x < x1; x++) {
        bufA[row + x] = 1;
      }
    }
  }

  // 3-pass box blur approximates a true Gaussian with sigma ≈ sqrt(3 * (2r+1)^2 / 12) = r + 0.5.
  // Pick per-pass radius so 3 passes yield the target CSS falloff smoothness.
  const radius = Math.max(1, Math.min(18, Math.round((falloffPx * scale) / 1.45)));
  const bufB = new Float32Array(width * height);

  for (let pass = 0; pass < 3; pass++) {
    boxBlurHorizontal(bufA, bufB, width, height, radius);
    boxBlurVertical(bufB, bufA, width, height, radius);
  }

  // Gentle smooth-toe curve clears ultra-faint tail noise (< 0.015) cleanly to pure 0
  // while keeping content interiors rich and edge transitions silky smooth.
  for (let i = 0; i < bufA.length; i++) {
    const v = bufA[i]!;
    if (v <= 0.015) {
      bufA[i] = 0;
    } else if (v >= 0.96) {
      bufA[i] = 1;
    } else {
      const t = (v - 0.015) / (0.96 - 0.015);
      bufA[i] = t * t * (3 - 2 * t);
    }
  }

  return { width, height, alpha: bufA };
}

/**
 * Renders a `SoftMaskBuffer` into a reusable offscreen `<canvas>` and returns a PNG data URL
 * suitable for CSS `mask-image: url(...)`.
 */
export function renderSoftMaskDataUrl(
  mask: SoftMaskBuffer,
  canvas?: HTMLCanvasElement,
): string | undefined {
  if (typeof document === 'undefined') return undefined;
  const el = canvas ?? document.createElement('canvas');
  if (el.width !== mask.width) el.width = mask.width;
  if (el.height !== mask.height) el.height = mask.height;
  const ctx = el.getContext('2d');
  if (!ctx) return undefined;

  const img = ctx.createImageData(mask.width, mask.height);
  const data = img.data;
  const alpha = mask.alpha;
  for (let i = 0; i < alpha.length; i++) {
    const a = Math.round(Math.max(0, Math.min(1, alpha[i]!)) * 255);
    const o = i * 4;
    data[o] = 0;
    data[o + 1] = 0;
    data[o + 2] = 0;
    data[o + 3] = a;
  }
  ctx.putImageData(img, 0, 0);
  return el.toDataURL('image/png');
}

const CONTENT_SELECTORS: Array<{
  selector: string;
  clipSelector?: string;
  padX: number;
  padY: number;
}> = [
  // Left sidebar rail — hug header + actual rendered sections only (empty bottom stays crisp)
  { selector: '.orbital-rail-head', padX: 16, padY: 12 },
  { selector: '.orbital-rail-section', clipSelector: '.orbital-rail-scroll', padX: 18, padY: 14 },

  // Top bar pills & controls
  { selector: '.orbital-topbar-left > *, .orbital-topbar-right > *', padX: 12, padY: 8 },

  // Stage slot headers (eyebrow + Pin/Focus/Close) — including bounded viewport headers
  { selector: '.dstage-slot-head', padX: 14, padY: 10 },

  // Open Agent Thread — hug header, actual drawn message blocks, pending cards, alerts, and composer only
  { selector: '.dstage .conversation .conv-head', padX: 18, padY: 12 },
  {
    selector: '.dstage .conversation .row > *, .dstage .conversation .empty',
    clipSelector: '.rows, .stream',
    padX: 24,
    padY: 16,
  },
  {
    selector:
      '.dstage .conversation .composer, .dstage .conversation .pending, ' +
      '.dstage .conversation .pinned-tasks, .dstage .conversation .banner, ' +
      '.dstage .conversation .card-error, .dstage .conversation .to-bottom, ' +
      '.dstage .conversation .review-forward-bar, .dstage .child-blocker-card',
    padX: 22,
    padY: 14,
  },

  // Open Markdown notes / documents — hug bar and actual drawn typography blocks only
  { selector: '.dstage .surface-doc-bar', clipSelector: '.dstage-slot-body', padX: 18, padY: 10 },
  {
    selector:
      '.dstage .surface-doc-read .md > *, .dstage .surface-doc-read > p, ' +
      '.dstage .surface-doc-editor, .dstage .surface-doc-error',
    clipSelector: '.dstage-slot-body',
    padX: 22,
    padY: 14,
  },

  // Native Tier-1 living surfaces (SurfacePane)
  {
    selector: '.dstage .ss-surface-head, .dstage .ss-block',
    clipSelector: '.dstage-slot-body',
    padX: 20,
    padY: 14,
  },

  // Open Changes surface — hug real drawn strips and file blocks, clipped to its scroll container
  {
    selector:
      '.dstage .changes-head, .dstage .checkpoint-bar, .dstage .finish-strip, ' +
      '.dstage .commit-bar, .dstage .changes-toolbar, .dstage .changes-notice, ' +
      '.dstage .changes-empty-state, .dstage .changed-file, .dstage .changes .card-error',
    clipSelector: '.surface-diff-wrap, .dstage-slot-body',
    padX: 18,
    padY: 14,
  },

  // Open Mission Board, Decision cards & empty states
  {
    selector:
      '.dstage .mb-header, .dstage .mb-col, .dstage .mb-empty, ' +
      '.dstage .decision-card, .dstage .dstage-empty, .dstage .surface-empty',
    clipSelector: '.dstage-slot-body',
    padX: 18,
    padY: 14,
  },

  // Overflow parked chips bar (when visible)
  { selector: '.parked-bar', padX: 14, padY: 10 },

  // Focused Needs You triage queue (hug header + drawn items, keep open floor crisp)
  { selector: '.triage-head', padX: 16, padY: 10 },
  {
    selector: '.triage-context, .triage-card, .triage-empty, .triage-status-banner',
    clipSelector: '.triage-scroll',
    padX: 20,
    padY: 14,
  },

  // Immersive Mode borderless floating conversation — hug ONLY actual drawn text blocks,
  // shrink-wrapped user pills, header controls, pending cards, and composer so empty
  // horizontal/vertical space stays 100% sharp over the live background artifact.
  {
    selector:
      '.immersive-sheet .conversation .conv-head .conv-title, ' +
      '.immersive-sheet .conversation .conv-head > :not(.conv-heading)',
    padX: 14,
    padY: 8,
  },
  {
    selector:
      '.immersive-sheet .conversation .row .user-text, ' +
      '.immersive-sheet .conversation .row .assistant .md > *, ' +
      '.immersive-sheet .conversation .row .fold, ' +
      '.immersive-sheet .conversation .row .live-pulse-row, ' +
      '.immersive-sheet .conversation .row .child-worker-row, ' +
      '.immersive-sheet .conversation .empty',
    clipSelector: '.immersive-sheet .conv-viewport',
    padX: 18,
    padY: 10,
  },
  {
    selector:
      '.immersive-sheet .conversation .composer, .immersive-sheet .conversation .pending, ' +
      '.immersive-sheet .conversation .pinned-tasks, .immersive-sheet .conversation .banner, ' +
      '.immersive-sheet .conversation .card-error, .immersive-sheet .conversation .to-bottom, ' +
      '.immersive-sheet .conversation .review-forward-bar',
    padX: 18,
    padY: 12,
  },
];

/**
 * Measures all currently drawn open-canvas content blocks inside `root` (relative to `root`'s
 * bounding box), clipping scrollable items to their scroll container so empty space is never
 * blurred and bounded foreign viewports (`.is-viewport`) stay un-duplicated.
 */
export function collectContentBlurRects(root: HTMLElement): MaskRect[] {
  const rootBox = root.getBoundingClientRect();
  if (rootBox.width <= 0 || rootBox.height <= 0) return [];

  const toLocal = (b: DOMRect): MaskRect => ({
    x: b.left - rootBox.left,
    y: b.top - rootBox.top,
    w: b.width,
    h: b.height,
  });

  const clipCache = new Map<Element, MaskRect>();
  const getClip = (el: Element): MaskRect => {
    let cached = clipCache.get(el);
    if (!cached) {
      cached = toLocal(el.getBoundingClientRect());
      clipCache.set(el, cached);
    }
    return cached;
  };

  const results: MaskRect[] = [];
  for (const spec of CONTENT_SELECTORS) {
    const nodes = root.querySelectorAll(spec.selector);
    for (let i = 0; i < nodes.length; i++) {
      const node = nodes[i] as HTMLElement;
      // Skip elements inside bounded viewports (already framed) or hidden elements.
      if (node.closest('.is-viewport')) continue;
      if (typeof getComputedStyle === 'function' && getComputedStyle(node).visibility === 'hidden') continue;
      const box = node.getBoundingClientRect();
      if (box.width < 4 || box.height < 4) continue;

      let local: MaskRect = {
        x: box.left - rootBox.left,
        y: box.top - rootBox.top,
        w: box.width,
        h: box.height,
        padX: spec.padX,
        padY: spec.padY,
      };

      if (spec.clipSelector) {
        const clipEl = node.closest(spec.clipSelector);
        if (clipEl) {
          const clipped = clipMaskRect(local, getClip(clipEl));
          if (!clipped) continue;
          local = clipped;
        }
      }

      // Skip rects completely outside the root viewport
      if (
        local.x + local.w < -spec.padX ||
        local.y + local.h < -spec.padY ||
        local.x > rootBox.width + spec.padX ||
        local.y > rootBox.height + spec.padY
      ) {
        continue;
      }

      results.push(local);
    }
  }

  return results;
}
