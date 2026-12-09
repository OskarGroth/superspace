// Pure deterministic color palette extractor for Sky Smoke shader.
// Extracts up to two representative gradient/accent RGB colors ([0..1]) directly from
// an immersed artifact's HTML/CSS content so the WebGL Smoke outer bloom & glass sheen
// harmonize with the actual artifact colors (matching Sky's wallpaper-sampled Smoke).

export type RGB = readonly [number, number, number];

export interface SkyPalette {
  a: RGB;
  b: RGB;
}

const DEFAULT_DARK_PALETTE: SkyPalette = {
  a: [0.32, 0.48, 0.88],
  b: [0.22, 0.66, 0.78],
};

const DEFAULT_LIGHT_PALETTE: SkyPalette = {
  a: [0.42, 0.62, 0.94],
  b: [0.34, 0.74, 0.86],
};

function clamp01(v: number): number {
  return v < 0 ? 0 : v > 1 ? 1 : v;
}

function rgbToHsl(r: number, g: number, b: number): [number, number, number] {
  const max = Math.max(r, g, b);
  const min = Math.min(r, g, b);
  const l = (max + min) / 2;
  if (max === min) return [0, 0, l];
  const d = max - min;
  const s = l > 0.5 ? d / (2 - max - min) : d / (max + min);
  let h = 0;
  if (max === r) h = ((g - b) / d + (g < b ? 6 : 0)) / 6;
  else if (max === g) h = ((b - r) / d + 2) / 6;
  else h = ((r - g) / d + 4) / 6;
  return [h, s, l];
}

function hslToRgb(h: number, s: number, l: number): RGB {
  if (s === 0) return [l, l, l];
  const q = l < 0.5 ? l * (1 + s) : l + s - l * s;
  const p = 2 * l - q;
  const hue2rgb = (t: number) => {
    let tt = t;
    if (tt < 0) tt += 1;
    if (tt > 1) tt -= 1;
    if (tt < 1 / 6) return p + (q - p) * 6 * tt;
    if (tt < 1 / 2) return q;
    if (tt < 2 / 3) return p + (q - p) * (2 / 3 - tt) * 6;
    return p;
  };
  return [clamp01(hue2rgb(h + 1 / 3)), clamp01(hue2rgb(h)), clamp01(hue2rgb(h - 1 / 3))];
}

function parseHexColor(hex: string): RGB | undefined {
  const clean = hex.replace(/^#/, '');
  if (clean.length === 3 || clean.length === 4) {
    const r = parseInt(clean[0]! + clean[0]!, 16) / 255;
    const g = parseInt(clean[1]! + clean[1]!, 16) / 255;
    const b = parseInt(clean[2]! + clean[2]!, 16) / 255;
    return [r, g, b];
  }
  if (clean.length === 6 || clean.length === 8) {
    const r = parseInt(clean.slice(0, 2), 16) / 255;
    const g = parseInt(clean.slice(2, 4), 16) / 255;
    const b = parseInt(clean.slice(4, 6), 16) / 255;
    return [r, g, b];
  }
  return undefined;
}

/**
 * Lifts a sampled background color into a luminous, smoke-ready tone:
 * preserves exact hue while avoiding near-black mud or blown-out gray.
 */
function tuneForSmoke(rgb: RGB, lightTheme: boolean): RGB {
  const [h, s, l] = rgbToHsl(rgb[0], rgb[1], rgb[2]);
  const boostedS = s < 0.08 ? s : clamp01(Math.max(s * 1.35, 0.42));
  const tunedL = lightTheme
    ? clamp01(Math.max(0.46, Math.min(0.74, l * 0.55 + 0.36)))
    : clamp01(Math.max(0.36, Math.min(0.64, l * 0.55 + 0.28)));
  return hslToRgb(h, boostedS, tunedL);
}

function colorDistance(a: RGB, b: RGB): number {
  const dr = a[0] - b[0];
  const dg = a[1] - b[1];
  const db = a[2] - b[2];
  return Math.sqrt(dr * dr + dg * dg + db * db);
}

/**
 * Extracts a two-stop luminous Smoke palette from an artifact's HTML/CSS text.
 * Prefers chromatic gradient/background stops over neutral grays/blacks/whites.
 */
export function extractArtifactSkyPalette(content: string | undefined, lightTheme: boolean): SkyPalette {
  const fallback = lightTheme ? DEFAULT_LIGHT_PALETTE : DEFAULT_DARK_PALETTE;
  if (!content || content.length < 4) return fallback;

  // Scan the first 16 KB (CSS styles / hero gradients live at the top of HTML artifacts).
  const slice = content.slice(0, 16_384);
  const candidates: Array<{ rgb: RGB; sat: number; score: number }> = [];

  const pushRgb = (rgb: RGB | undefined, boost = 1) => {
    if (!rgb) return;
    const [, s, l] = rgbToHsl(rgb[0], rgb[1], rgb[2]);
    // Skip near-pure black/white neutrals unless nothing chromatic exists.
    if (l < 0.04 || l > 0.96) return;
    if (s < 0.12) return;
    const score = s * (1 - Math.abs(l - 0.45)) * boost;
    candidates.push({ rgb, sat: s, score });
  };

  // Prioritize colors appearing inside gradient() declarations.
  const gradRe = /(?:linear|radial|conic)-gradient\(([^)]+)\)/gi;
  let gm: RegExpExecArray | null;
  while ((gm = gradRe.exec(slice)) !== null) {
    const inside = gm[1] ?? '';
    const hexes = inside.match(/#[0-9a-fA-F]{3,8}\b/g);
    if (hexes) {
      for (const h of hexes) pushRgb(parseHexColor(h), 2.2);
    }
    const rgbs = inside.matchAll(/rgba?\(\s*(\d{1,3})\s*[, ]\s*(\d{1,3})\s*[, ]\s*(\d{1,3})/gi);
    for (const m of rgbs) {
      pushRgb([Number(m[1]) / 255, Number(m[2]) / 255, Number(m[3]) / 255], 2.2);
    }
  }

  // Fallback to general CSS hex & rgb() colors in the document.
  if (candidates.length < 2) {
    const hexRe = /#[0-9a-fA-F]{3,8}\b/g;
    let hm: RegExpExecArray | null;
    let count = 0;
    while ((hm = hexRe.exec(slice)) !== null && count < 40) {
      count++;
      pushRgb(parseHexColor(hm[0]!), 1);
    }
    const rgbRe = /rgba?\(\s*(\d{1,3})\s*[, ]\s*(\d{1,3})\s*[, ]\s*(\d{1,3})/gi;
    let rm: RegExpExecArray | null;
    while ((rm = rgbRe.exec(slice)) !== null && count < 60) {
      count++;
      pushRgb([Number(rm[1]) / 255, Number(rm[2]) / 255, Number(rm[3]) / 255], 1);
    }
  }

  if (candidates.length === 0) return fallback;

  candidates.sort((x, y) => y.score - x.score);
  const first = candidates[0]!.rgb;

  // Pick a second distinct stop if available; otherwise shift hue gently for a rich gradient.
  let second: RGB | undefined;
  for (let i = 1; i < candidates.length; i++) {
    if (colorDistance(first, candidates[i]!.rgb) > 0.14) {
      second = candidates[i]!.rgb;
      break;
    }
  }
  if (!second) {
    const [h, s, l] = rgbToHsl(first[0], first[1], first[2]);
    second = hslToRgb((h + 0.08) % 1, s, clamp01(l + 0.08));
  }

  return {
    a: tuneForSmoke(first, lightTheme),
    b: tuneForSmoke(second, lightTheme),
  };
}
