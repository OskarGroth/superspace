// Camera & coordinate math for the Construct spatial substrate.
// Screen point (sx, sy) = (wx * zoom + x, wy * zoom + y).

export interface Camera {
  x: number;
  y: number;
  zoom: number;
}

export interface WorldRect {
  x: number;
  y: number;
  w: number;
  h: number;
}

export const MIN_ZOOM = 0.16;
export const MAX_ZOOM = 2.0;

export function clampZoom(z: number): number {
  return Math.min(MAX_ZOOM, Math.max(MIN_ZOOM, z));
}

export function screenToWorld(cam: Camera, sx: number, sy: number): { x: number; y: number } {
  return { x: (sx - cam.x) / cam.zoom, y: (sy - cam.y) / cam.zoom };
}

export function worldToScreen(cam: Camera, wx: number, wy: number): { x: number; y: number } {
  return { x: wx * cam.zoom + cam.x, y: wy * cam.zoom + cam.y };
}

/** Zooms smoothly around a fixed screen-space focal point (cursor / trackpad pinch origin). */
export function zoomAround(cam: Camera, sx: number, sy: number, nextZoom: number): Camera {
  const z = clampZoom(nextZoom);
  const wx = (sx - cam.x) / cam.zoom;
  const wy = (sy - cam.y) / cam.zoom;
  return {
    x: sx - wx * z,
    y: sy - wy * z,
    zoom: z,
  };
}

/** Computes a camera framing all given world rectangles comfortably inside `(vw, vh)`. */
export function fitRects(rects: WorldRect[], vw: number, vh: number, padding = 96, maxZoom = 1.0): Camera {
  if (!rects.length || vw <= 0 || vh <= 0) {
    return { x: Math.round(vw * 0.18), y: Math.round(vh * 0.14), zoom: 1 };
  }
  let minX = Infinity;
  let minY = Infinity;
  let maxX = -Infinity;
  let maxY = -Infinity;
  for (const r of rects) {
    if (r.x < minX) minX = r.x;
    if (r.y < minY) minY = r.y;
    if (r.x + r.w > maxX) maxX = r.x + r.w;
    if (r.y + r.h > maxY) maxY = r.y + r.h;
  }
  const bw = Math.max(1, maxX - minX);
  const bh = Math.max(1, maxY - minY);
  const availW = Math.max(120, vw - padding * 2);
  const availH = Math.max(120, vh - padding * 2);
  const zoom = clampZoom(Math.min(maxZoom, availW / bw, availH / bh));
  const cx = minX + bw / 2;
  const cy = minY + bh / 2;
  return {
    x: vw / 2 - cx * zoom,
    y: vh / 2 - cy * zoom,
    zoom,
  };
}

/** Smoothly animates camera from current position to `target`; returns a cancel function. */
export function animateCamera(
  get: () => Camera,
  set: (c: Camera) => void,
  target: Camera,
  durationMs = 260,
): () => void {
  const start = get();
  const t0 = performance.now();
  let raf = 0;
  let cancelled = false;
  const step = (now: number) => {
    if (cancelled) return;
    const raw = Math.min(1, (now - t0) / durationMs);
    // Smooth cubic ease-out (Apple-quiet spring deceleration).
    const p = 1 - Math.pow(1 - raw, 3);
    set({
      x: start.x + (target.x - start.x) * p,
      y: start.y + (target.y - start.y) * p,
      zoom: start.zoom + (target.zoom - start.zoom) * p,
    });
    if (raw < 1) raf = requestAnimationFrame(step);
  };
  raf = requestAnimationFrame(step);
  return () => {
    cancelled = true;
    cancelAnimationFrame(raf);
  };
}

const CAM_PREFIX = 'superspace.cam.';

export function loadCamera(spaceId: string): Camera | undefined {
  try {
    const raw = localStorage.getItem(CAM_PREFIX + spaceId);
    if (!raw) return undefined;
    const parsed = JSON.parse(raw);
    if (
      typeof parsed?.x === 'number' &&
      Number.isFinite(parsed.x) &&
      typeof parsed?.y === 'number' &&
      Number.isFinite(parsed.y) &&
      typeof parsed?.zoom === 'number' &&
      Number.isFinite(parsed.zoom)
    ) {
      return { x: parsed.x, y: parsed.y, zoom: clampZoom(parsed.zoom) };
    }
  } catch {
    // Ignore storage errors.
  }
  return undefined;
}

export function saveCamera(spaceId: string, cam: Camera): void {
  try {
    localStorage.setItem(CAM_PREFIX + spaceId, JSON.stringify({ x: Math.round(cam.x), y: Math.round(cam.y), zoom: Number(cam.zoom.toFixed(4)) }));
  } catch {
    // Ignore storage errors.
  }
}
