// Pure deterministic color palette & background-tone extractor for Sky Smoke shader.
// Extracts up to two representative gradient/accent RGB colors ([0..1]) directly from
// an immersed artifact's HTML/CSS content so the WebGL Smoke outer bloom & glass sheen
// harmonize with the actual artifact colors — and falls back to strictly neutral mist
// (zero fake blue tint!) on plain monochrome/white surfaces.

export type RGB = readonly [number, number, number];

export interface SkyPalette {
  a: RGB;
  b: RGB;
  /** True only when the artifact itself has genuine chromatic colors (never fake blue on white/gray pages). */
  hasChromatic: boolean;
  /** Perceived lightness of the underlying artifact background so the borderless bar picks crisp contrast. */
  surfaceTone: 'dark' | 'light';
}

const NEUTRAL_DARK_PALETTE: SkyPalette = {
  a: [0.36, 0.38, 0.43],
  b: [0.32, 0.34, 0.39],
  hasChromatic: false,
  surfaceTone: 'dark',
};

const NEUTRAL_LIGHT_PALETTE: SkyPalette = {
  a: [0.58, 0.6, 0.64],
  b: [0.54, 0.56, 0.6],
  hasChromatic: false,
  surfaceTone: 'light',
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

function perceivedLuminance(rgb: RGB): number {
  return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
}

function tuneForSmoke(rgb: RGB, lightTheme: boolean): RGB {
  const [h, s, l] = rgbToHsl(rgb[0], rgb[1], rgb[2]);
  const boostedS = s < 0.08 ? s : clamp01(Math.max(s * 1.25, 0.36));
  const tunedL = lightTheme
    ? clamp01(Math.max(0.46, Math.min(0.72, l * 0.52 + 0.34)))
    : clamp01(Math.max(0.34, Math.min(0.6, l * 0.52 + 0.26)));
  return hslToRgb(h, boostedS, tunedL);
}

function colorDistance(a: RGB, b: RGB): number {
  const dr = a[0] - b[0];
  const dg = a[1] - b[1];
  const db = a[2] - b[2];
  return Math.sqrt(dr * dr + dg * dg + db * db);
}

/**
 * Extracts a two-stop Smoke palette + perceived background tone from an artifact's HTML/CSS.
 * Only pulls colors from actual HTML/CSS artifacts (never arbitrary Markdown prose) and returns
 * a neutral mist palette when no chromatic background is present.
 */
export function extractArtifactSkyPalette(
  content: string | undefined,
  lightTheme: boolean,
  isStyledArtifact = true,
): SkyPalette {
  const fallback = lightTheme ? NEUTRAL_LIGHT_PALETTE : NEUTRAL_DARK_PALETTE;
  if (!isStyledArtifact || !content || content.length < 4) return fallback;

  const slice = content.slice(0, 16_384);
  const candidates: Array<{ rgb: RGB; lum: number; score: number }> = [];
  const bgLums: number[] = [];

  const pushRgb = (rgb: RGB | undefined, boost = 1, isBg = false) => {
    if (!rgb) return;
    const lum = perceivedLuminance(rgb);
    if (isBg) bgLums.push(lum);
    const [, s, l] = rgbToHsl(rgb[0], rgb[1], rgb[2]);
    if (l < 0.04 || l > 0.96) return;
    if (s < 0.14) return;
    const score = s * (1 - Math.abs(l - 0.45)) * boost;
    candidates.push({ rgb, lum, score });
  };

  // Prioritize colors appearing inside gradient() declarations.
  const gradRe = /(?:linear|radial|conic)-gradient\(([^)]+)\)/gi;
  let gm: RegExpExecArray | null;
  while ((gm = gradRe.exec(slice)) !== null) {
    const inside = gm[1] ?? '';
    const hexes = inside.match(/#[0-9a-fA-F]{3,8}\b/g);
    if (hexes) {
      for (const h of hexes) pushRgb(parseHexColor(h), 2.4, true);
    }
    const rgbs = inside.matchAll(/rgba?\(\s*(\d{1,3})\s*[, ]\s*(\d{1,3})\s*[, ]\s*(\d{1,3})/gi);
    for (const m of rgbs) {
      pushRgb([Number(m[1]) / 255, Number(m[2]) / 255, Number(m[3]) / 255], 2.4, true);
    }
  }

  // Also sample explicit `background:` / `background-color:` declarations for tone detection.
  const bgRe = /background(?:-color)?\s*:\s*([^;}{]+)/gi;
  let bm: RegExpExecArray | null;
  while ((bm = bgRe.exec(slice)) !== null) {
    const val = bm[1] ?? '';
    const hexes = val.match(/#[0-9a-fA-F]{3,8}\b/g);
    if (hexes) {
      for (const h of hexes) pushRgb(parseHexColor(h), 1.6, true);
    }
    const rgbs = val.matchAll(/rgba?\(\s*(\d{1,3})\s*[, ]\s*(\d{1,3})\s*[, ]\s*(\d{1,3})/gi);
    for (const m of rgbs) {
      pushRgb([Number(m[1]) / 255, Number(m[2]) / 255, Number(m[3]) / 255], 1.6, true);
    }
  }

  const avgBgLum = bgLums.length > 0 ? bgLums.reduce((s, v) => s + v, 0) / bgLums.length : undefined;
  const surfaceTone: 'dark' | 'light' =
    avgBgLum !== undefined ? (avgBgLum < 0.45 ? 'dark' : 'light') : lightTheme ? 'light' : 'dark';

  if (candidates.length === 0) {
    return surfaceTone === 'dark' ? NEUTRAL_DARK_PALETTE : NEUTRAL_LIGHT_PALETTE;
  }

  candidates.sort((x, y) => y.score - x.score);
  const first = candidates[0]!.rgb;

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
    hasChromatic: true,
    surfaceTone,
  };
}
