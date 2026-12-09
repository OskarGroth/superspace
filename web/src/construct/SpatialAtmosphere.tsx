// visionOS Living Spatial Atmosphere Backdrop (WebGL2 + Canvas2D fallback).
// Renders a dreamlike, Apple-quiet volumetric silk-aurora behind floating frosted glass windows.
// Runs at 0.5x CSS resolution (DPR capped at 1.5) for ultra-low GPU overhead, smoothly lerps
// mood palettes, Space parallax, depth zoom, recessed dimming, and subtle pointer drift, and
// honors prefers-reduced-motion + document visibility cleanly.

import { createEffect, onSettled, untrack } from 'solid-js';
import type { WorkspaceEnvironment } from '../../../shared/types.ts';
import type { BackgroundStyle } from '../theme.ts';

export type AtmosphereMood = 'calm' | 'claude' | 'codex' | 'antigravity' | 'needs-you';
export type AtmosphereDepth = 'workbench' | 'strip' | 'canvas';
export type RgbTuple = [number, number, number];

export interface AtmospherePalette {
  bg: RgbTuple;
  primary: RgbTuple;
  secondary: RgbTuple;
  accent: RgbTuple;
  speed: number;
}

export interface SpatialAtmosphereProps {
  mood: AtmosphereMood;
  depth: AtmosphereDepth;
  spaceIndex: number;
  environment?: WorkspaceEnvironment;
  backgroundStyle?: BackgroundStyle;
  theme?: 'dark' | 'light';
  recessed?: boolean;
}

const STYLE_INDEX: Record<BackgroundStyle, number> = {
  contours: 0,
  depth: 1,
  quiet: 2,
  solid: 2,
};

/**
 * Pure helper resolving the Apple-quiet visionOS palette for each workspace mood and theme.
 * All RGB channels are normalized floats in [0, 1]. Returns fresh tuple copies.
 */
export function resolveAtmospherePalette(
  mood: AtmosphereMood,
  theme: 'dark' | 'light',
): AtmospherePalette {
  const darkPalettes: Record<AtmosphereMood, AtmospherePalette> = {
    // Deep velvet obsidian-slate zenith + sculpted indigo-silver silk + cool glacier horizon
    calm: {
      bg: [0.028, 0.036, 0.058],
      primary: [0.088, 0.132, 0.228],
      secondary: [0.128, 0.118, 0.205],
      accent: [0.195, 0.245, 0.345],
      speed: 0.16,
    },
    // Quiet dusk twilight with warm plum-sandstone horizon breath
    claude: {
      bg: [0.034, 0.032, 0.054],
      primary: [0.118, 0.102, 0.188],
      secondary: [0.195, 0.122, 0.145],
      accent: [0.335, 0.215, 0.195],
      speed: 0.18,
    },
    // Arctic fjord twilight with deep glacier slate-teal silk
    codex: {
      bg: [0.024, 0.042, 0.06],
      primary: [0.068, 0.148, 0.212],
      secondary: [0.095, 0.205, 0.248],
      accent: [0.185, 0.335, 0.385],
      speed: 0.18,
    },
    // Deep indigo twilight with subtle prism violet-periwinkle folds
    antigravity: {
      bg: [0.03, 0.032, 0.064],
      primary: [0.108, 0.108, 0.238],
      secondary: [0.162, 0.138, 0.288],
      accent: [0.275, 0.268, 0.425],
      speed: 0.18,
    },
    // Restrained warm amber-dusk horizon breath when a decision awaits (always dark-mode safe)
    'needs-you': {
      bg: [0.038, 0.034, 0.05],
      primary: [0.138, 0.108, 0.125],
      secondary: [0.235, 0.152, 0.125],
      accent: [0.375, 0.258, 0.185],
      speed: 0.2,
    },
  };

  const lightPalettes: Record<AtmosphereMood, AtmospherePalette> = {
    // Luminous Nordic alpine daylight: airy porcelain-sky zenith + glacial periwinkle silk + crisp mist horizon
    calm: {
      bg: [0.858, 0.896, 0.952],
      primary: [0.618, 0.728, 0.882],
      secondary: [0.742, 0.808, 0.918],
      accent: [0.958, 0.974, 0.996],
      speed: 0.22,
    },
    // Daylight rose-apricot mist over alpine sky
    claude: {
      bg: [0.892, 0.878, 0.922],
      primary: [0.785, 0.678, 0.768],
      secondary: [0.905, 0.768, 0.735],
      accent: [0.988, 0.942, 0.895],
      speed: 0.25,
    },
    // Fjord glacier daylight with crisp sea-glass teal & aqua atmospheric mist
    codex: {
      bg: [0.838, 0.908, 0.938],
      primary: [0.558, 0.768, 0.835],
      secondary: [0.682, 0.845, 0.882],
      accent: [0.945, 0.988, 0.992],
      speed: 0.26,
    },
    // Ethereal prism lavender & alpine periwinkle sky
    antigravity: {
      bg: [0.865, 0.875, 0.952],
      primary: [0.672, 0.692, 0.895],
      secondary: [0.768, 0.778, 0.928],
      accent: [0.972, 0.962, 0.996],
      speed: 0.25,
    },
    // Soft sunlit golden-hour whisper
    'needs-you': {
      bg: [0.905, 0.892, 0.885],
      primary: [0.848, 0.748, 0.665],
      secondary: [0.918, 0.822, 0.738],
      accent: [0.992, 0.958, 0.905],
      speed: 0.27,
    },
  };

  const table = theme === 'light' ? lightPalettes : darkPalettes;
  const selected = table[mood] ?? table.calm;
  return {
    bg: [selected.bg[0], selected.bg[1], selected.bg[2]],
    primary: [selected.primary[0], selected.primary[1], selected.primary[2]],
    secondary: [selected.secondary[0], selected.secondary[1], selected.secondary[2]],
    accent: [selected.accent[0], selected.accent[1], selected.accent[2]],
    speed: selected.speed,
  };
}

function blendRgb(a: RgbTuple, b: RgbTuple, amount: number): RgbTuple {
  return [
    Math.min(1, Math.max(0, a[0] + (b[0] - a[0]) * amount)),
    Math.min(1, Math.max(0, a[1] + (b[1] - a[1]) * amount)),
    Math.min(1, Math.max(0, a[2] + (b[2] - a[2]) * amount)),
  ];
}

function resolveEnvironmentPalette(
  mood: AtmosphereMood,
  theme: 'dark' | 'light',
  env: WorkspaceEnvironment,
): AtmospherePalette {
  const base = resolveAtmospherePalette(mood, theme);
  // Oskar's chosen Stage Environment always anchors the sky (~82%), while agent mood adds a subtle atmospheric breath (~18%).
  const mixAmt = mood === 'calm' ? 0.94 : 0.82;

  if (theme === 'light') {
    const lightEnvPresets: Record<WorkspaceEnvironment, Omit<AtmospherePalette, 'speed'>> = {
      obsidian: {
        bg: [0.852, 0.894, 0.952],
        primary: [0.595, 0.718, 0.878],
        secondary: [0.732, 0.802, 0.918],
        accent: [0.958, 0.975, 0.996],
      },
      twilight: {
        bg: [0.876, 0.872, 0.942],
        primary: [0.742, 0.652, 0.818],
        secondary: [0.892, 0.742, 0.748],
        accent: [0.988, 0.928, 0.878],
      },
      midnight: {
        bg: [0.825, 0.904, 0.938],
        primary: [0.535, 0.762, 0.842],
        secondary: [0.652, 0.835, 0.892],
        accent: [0.948, 0.988, 0.994],
      },
      dawn: {
        bg: [0.925, 0.888, 0.866],
        primary: [0.862, 0.715, 0.652],
        secondary: [0.832, 0.742, 0.845],
        accent: [0.996, 0.958, 0.892],
      },
    };
    const preset = lightEnvPresets[env] ?? lightEnvPresets.obsidian;
    return {
      bg: blendRgb(base.bg, preset.bg, mixAmt),
      primary: blendRgb(base.primary, preset.primary, mixAmt),
      secondary: blendRgb(base.secondary, preset.secondary, mixAmt),
      accent: blendRgb(base.accent, preset.accent, mixAmt),
      speed: base.speed,
    };
  }

  const darkEnvPresets: Record<WorkspaceEnvironment, Omit<AtmospherePalette, 'speed'>> = {
    // Deep architectural obsidian-slate sky with sculpted cool silver-indigo aurora (zero peach)
    obsidian: {
      bg: [0.024, 0.031, 0.052],
      primary: [0.082, 0.128, 0.225],
      secondary: [0.118, 0.118, 0.205],
      accent: [0.188, 0.242, 0.348],
    },
    // Mountain-twilight visionOS dusk: alpine indigo zenith, rose-plum silk, warm sandstone horizon
    twilight: {
      bg: [0.038, 0.04, 0.068],
      primary: [0.128, 0.145, 0.258],
      secondary: [0.238, 0.148, 0.205],
      accent: [0.415, 0.268, 0.235],
    },
    // Arctic fjord midnight: abyssal navy zenith, deep glacier-teal & aquamarine northern lights
    midnight: {
      bg: [0.02, 0.038, 0.062],
      primary: [0.062, 0.168, 0.248],
      secondary: [0.088, 0.235, 0.285],
      accent: [0.175, 0.395, 0.455],
    },
    // Velvety pre-dawn violet-umber sky breaking into restrained warm ember-amber horizon
    dawn: {
      bg: [0.044, 0.034, 0.054],
      primary: [0.175, 0.118, 0.172],
      secondary: [0.288, 0.168, 0.145],
      accent: [0.465, 0.305, 0.215],
    },
  };
  const preset = darkEnvPresets[env] ?? darkEnvPresets.obsidian;
  return {
    bg: blendRgb(base.bg, preset.bg, mixAmt),
    primary: blendRgb(base.primary, preset.primary, mixAmt),
    secondary: blendRgb(base.secondary, preset.secondary, mixAmt),
    accent: blendRgb(base.accent, preset.accent, mixAmt),
    speed: base.speed,
  };
}

const DEPTH_ZOOM: Record<AtmosphereDepth, number> = {
  workbench: 0.84, // Intimate close aurora with broad silk folds
  strip: 1.08, // Sweeping wide horizon across Spaces
  canvas: 1.38, // Pulled-back spatial field
};

const VERTEX_SHADER_SRC = `#version 300 es
precision highp float;
void main() {
  vec2 pos = vec2(
    float((gl_VertexID & 1) << 2) - 1.0,
    float((gl_VertexID & 2) << 1) - 1.0
  );
  gl_Position = vec4(pos, 0.0, 1.0);
}
`;

const FRAGMENT_SHADER_SRC = `#version 300 es
precision highp float;

uniform vec2 u_resolution;
uniform float u_time;
uniform vec3 u_bg;
uniform vec3 u_primary;
uniform vec3 u_secondary;
uniform vec3 u_accent;
uniform float u_spaceOffset;
uniform float u_zoom;
uniform vec2 u_pointer;
uniform float u_recessed;
uniform float u_lightMode;
uniform float u_pulse;
uniform vec3 u_styleWeights;

out vec4 fragColor;

float hash21(vec2 p) {
  p = fract(p * vec2(234.34, 435.345));
  p += dot(p, p + 34.23);
  return fract(p.x * p.y);
}

vec2 hash22(vec2 p) {
  vec3 p3 = fract(vec3(p.xyx) * vec3(0.1031, 0.1030, 0.0973));
  p3 += dot(p3, p3.yzx + 33.33);
  return fract((p3.xx + p3.yz) * p3.zy);
}

// Single-cell procedural 3D optical bokeh plane with bounded jitter so discs never clip at cell edges.
// Supports both delicate dust specks (ringStrength = 0) and real f/1.4 camera lens bokeh (ringStrength > 0).
vec2 bokehPlane(
  vec2 p,
  float scale,
  float t,
  vec2 drift,
  float density,
  float minR,
  float maxR,
  float softness,
  float ringStrength
) {
  vec2 sp = p * scale + drift * t;
  vec2 cell = floor(sp);
  vec2 f = fract(sp);
  float rnd = hash21(cell + scale * 13.7);
  if (rnd < density) return vec2(0.0);

  vec2 jitter = hash22(cell + vec2(scale * 3.1, 19.4));
  // Keep center strictly inside [0.24..0.76] so maxR <= 0.22 never clips a cell edge
  vec2 center = 0.25 + 0.50 * jitter + 0.03 * vec2(
    sin(t * 0.42 + jitter.x * 6.2831),
    cos(t * 0.36 + jitter.y * 6.2831)
  );
  float d = length(f - center);
  float r = mix(minR, maxR, fract(rnd * 17.31));
  float twinkle = 0.68 + 0.32 * sin(t * 1.05 + rnd * 29.0);
  // Crisp optical bokeh disc + subtle f/1.4 aperture rim + delicate airy bloom
  float disc = smoothstep(r, r * softness, d);
  float rimDelta = (d - r * 0.84) / max(r * 0.19, 0.001);
  float rim = exp(-(rimDelta * rimDelta)) * ringStrength * smoothstep(r * 1.18, r * 0.88, d);
  float halo = exp(-(d * d) / max(r * r * 1.05, 0.0001)) * 0.42;
  float intensity = (disc * 0.62 + rim + halo * 0.46) * twinkle * smoothstep(density, 1.0, rnd);
  float warmMask = step(0.45, fract(rnd * 43.17));
  return vec2(intensity * (1.0 - warmMask), intensity * warmMask);
}

float valueNoise(vec2 p) {
  vec2 i = floor(p);
  vec2 f = fract(p);
  vec2 u = f * f * (3.0 - 2.0 * f);
  float a = hash21(i);
  float b = hash21(i + vec2(1.0, 0.0));
  float c = hash21(i + vec2(0.0, 1.0));
  float d = hash21(i + vec2(1.0, 1.0));
  return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

const mat2 FBM_ROT = mat2(0.80, -0.60, 0.60, 0.80);

float fbm(vec2 p) {
  float v = 0.0;
  float amp = 0.50;
  for (int i = 0; i < 4; i++) {
    v += amp * valueNoise(p);
    p = FBM_ROT * p * 2.08 + vec2(17.1, 31.7);
    amp *= 0.48;
  }
  return v;
}

// Continuous 3D heightfield for sculpted architectural folds & topographic contours.
float terrainHeight(vec2 p, float t) {
  vec2 w = vec2(
    fbm(p * 0.95 + vec2(t * 0.08, -t * 0.05)),
    fbm(p * 0.95 + vec2(-t * 0.06 + 3.7, t * 0.07 + 1.4))
  );
  vec2 q = p + (w - 0.5) * 0.72;
  float ridge1 = sin(q.x * 2.25 + q.y * 1.45 + t * 0.24) * 0.36;
  float ridge2 = cos(q.x * 1.35 - q.y * 2.15 - t * 0.19) * 0.28;
  float swell = fbm(q * 1.65 + vec2(-t * 0.05, t * 0.04)) * 0.52;
  return ridge1 + ridge2 + swell;
}

void main() {
  vec2 frag = gl_FragCoord.xy;
  vec2 uv = frag / max(u_resolution, vec2(1.0));
  float aspect = u_resolution.x / max(u_resolution.y, 1.0);

  // Centered, aspect-aware spatial coordinate with depth zoom, Space parallax & subtle gaze drift
  vec2 p = (uv - 0.5) * vec2(aspect, 1.0) * u_zoom;
  p.x += u_spaceOffset * 0.22;
  p += u_pointer * 0.032;

  float t = u_time;

  // Perspective-foreshortened 3D plane coordinate for genuine foreground-to-horizon depth
  float persp = mix(1.55, 0.78, smoothstep(0.0, 1.0, uv.y));
  vec2 p3d = vec2(p.x * persp, (uv.y - 0.35) * persp * 1.35) + vec2(u_spaceOffset * 0.14, 0.0);

  // Compute analytic surface normal via finite differences for true 3D directional lighting & specular rims
  float eps = 0.008;
  float hC = terrainHeight(p3d, t);
  float hX = terrainHeight(p3d + vec2(eps, 0.0), t);
  float hY = terrainHeight(p3d + vec2(0.0, eps), t);
  vec3 normal = normalize(vec3((hC - hX) / eps * 0.58, (hC - hY) / eps * 0.58, 1.0));

  // Dual cinematic 3D lights: cool zenith key + warm grazing rim light
  vec3 keyDir = normalize(vec3(-0.48 + u_pointer.x * 0.22, 0.56 + u_pointer.y * 0.15, 0.68));
  vec3 rimDir = normalize(vec3(0.62 - u_pointer.x * 0.18, -0.44, 0.42));
  vec3 viewDir = normalize(vec3(-p.x * 0.22, -p.y * 0.22, 1.0));

  float diffKey = max(dot(normal, keyDir), 0.0);
  float diffRim = max(dot(normal, rimDir), 0.0);
  vec3 halfKey = normalize(keyDir + viewDir);
  vec3 halfRim = normalize(rimDir + viewDir);
  float specKey = pow(max(dot(normal, halfKey), 0.0), 22.0);
  float specRim = pow(max(dot(normal, halfRim), 0.0), 34.0);
  float fresnel = pow(1.0 - max(dot(normal, viewDir), 0.0), 2.8);

  // Razor-sharp anti-aliased 3D topographic elevation contours (fwidth keeps 1px crispness everywhere!)
  // Outside localized blur veils these read as crisp architectural relief; inside blur veils they melt smoothly.
  float contourFreq = 11.5;
  float contourVal = hC * contourFreq;
  float contourDist = abs(fract(contourVal - 0.5) - 0.5) / max(fwidth(contourVal), 0.001);
  float fineContour = 1.0 - smoothstep(0.35, 1.45, contourDist);

  // Secondary major elevation ridges (every 4th contour is slightly brighter with a crisp sculptural highlight)
  float majorVal = hC * (contourFreq * 0.25);
  float majorDist = abs(fract(majorVal - 0.5) - 0.5) / max(fwidth(majorVal), 0.001);
  float majorContour = 1.0 - smoothstep(0.45, 1.85, majorDist);

  // Subtle 3D architectural perspective ribbon caustics sweeping diagonally across the folds
  float ribbonCoord = p3d.y * 3.8 + hC * 3.2 + sin(p3d.x * 1.6 + t * 0.22) * 0.65;
  float ribbonLine = abs(fract(ribbonCoord - 0.5) - 0.5) / max(fwidth(ribbonCoord), 0.001);
  float glassRibbon = (1.0 - smoothstep(0.6, 2.6, ribbonLine)) * (0.35 + 0.65 * fresnel);

  // Crisp 3-plane Z-depth micro-starlight & bokeh specks (far sharp points + mid soft orbs)
  vec2 pFar = p + u_pointer * 0.024 + vec2(u_spaceOffset * 0.08, 0.0);
  vec2 pMid = p + u_pointer * 0.072 + vec2(u_spaceOffset * 0.20, 0.0);
  vec2 bokehFar = bokehPlane(pFar, 8.2, t, vec2(0.015, -0.045), 0.56, 0.018, 0.042, 0.42, 0.0);
  vec2 bokehMid = bokehPlane(pMid, 3.9, t, vec2(0.026, -0.075), 0.62, 0.045, 0.095, 0.28, 0.18);

  // Horizon & zenith atmospheric depth gradients
  vec2 horizonCenter = vec2(u_pointer.x * 0.08, -0.36 + u_pointer.y * 0.04);
  float horizonDist = length((uv - 0.5 - horizonCenter) * vec2(aspect * 0.62, 1.08));
  float breath = 1.0 + u_pulse * (0.12 * sin(t * 1.6) + 0.10);
  float horizonGlow = exp(-horizonDist * horizonDist * 2.3) * breath;
  float horizonBand = smoothstep(0.76, 0.0, uv.y);

  // Direct crossfade weights: x = contours (3D sculpted relief), y = depth (3D shafts & bokeh), z = quiet (silk aurora)
  float wContours = u_styleWeights.x;
  float wDepth    = u_styleWeights.y;
  float wQuiet    = u_styleWeights.z;

  // Soft silk-aurora (exclusive to Quiet style so Depth stays unmistakably shafts & bokeh)
  vec2 warpA = vec2(
    fbm(p * 1.18 + vec2(t * 0.12, -t * 0.07)),
    fbm(p * 1.18 + vec2(-t * 0.09 + 4.3, t * 0.10 + 1.9))
  );
  vec2 qSilk = p + (warpA - 0.5) * 0.62;
  float wave1 = sin(qSilk.x * 1.9 + t * 0.34 + qSilk.y * 0.95) * 0.25 + cos(qSilk.x * 0.95 - t * 0.22) * 0.13;
  float silk1 = exp(-pow(abs(qSilk.y - wave1 + 0.05), 2.0) * 4.4) * (0.58 + 0.42 * warpA.x);
  vec2 rSilk = qSilk * 1.2 + vec2(-t * 0.08, t * 0.05);
  float wave2 = cos(rSilk.x * 2.2 - t * 0.38 + sin(rSilk.x * 0.8 + t * 0.18) * 0.6) * 0.21;
  float silk2 = exp(-pow(abs(qSilk.y + 0.11 - wave2), 2.0) * 5.6) * (0.52 + 0.48 * warpA.y);
  float silk3 = exp(-pow(abs(qSilk.y - (sin(qSilk.x * 2.65 + t * 0.46 + warpA.x * 2.1) * 0.16 - 0.17)), 2.0) * 9.5) * smoothstep(0.24, 0.88, warpA.y);

  // Dedicated 3D perspective volumetric light shafts (fanning down from upper-left zenith source)
  vec2 shaftSrc = vec2(0.16 + u_pointer.x * 0.07 - u_spaceOffset * 0.04, 1.34 + u_pointer.y * 0.04);
  vec2 toFrag = (uv - shaftSrc) * vec2(aspect, 1.0);
  float rayLen = length(toFrag);
  float rayAngle = atan(toFrag.x, -toFrag.y);
  float fanArg = (rayAngle - 0.24) * 1.55;
  float fanMask = exp(-(fanArg * fanArg));
  float depthAtten = exp(-rayLen * 0.58) * smoothstep(-0.08, 0.82, uv.y + 0.18);
  // Crisp fluted cathedral shafts (broad primary beams + fine crisp sub-rays + slow drifting haze)
  float rayBroad = pow(max(0.0, 0.5 + 0.5 * sin(rayAngle * 9.5 + t * 0.18 + u_spaceOffset * 0.45)), 2.2);
  float rayFine = pow(max(0.0, 0.5 + 0.5 * sin(rayAngle * 22.0 - t * 0.24 + fbm(vec2(rayAngle * 3.0, t * 0.05)) * 2.2)), 3.0);
  float rayMist = 0.62 + 0.38 * fbm(vec2(rayAngle * 4.2 + t * 0.04, rayLen * 1.4 - t * 0.08));
  float shaftPrimary = (rayBroad * 0.68 + rayFine * 0.52) * fanMask * depthAtten * rayMist;
  // Secondary counter-shaft grazing from upper-right for true architectural 3D volume
  vec2 shaftSrc2 = vec2(0.88 - u_pointer.x * 0.05, 1.28);
  vec2 toFrag2 = (uv - shaftSrc2) * vec2(aspect, 1.0);
  float rayAngle2 = atan(toFrag2.x, -toFrag2.y);
  float fanArg2 = (rayAngle2 + 0.34) * 1.9;
  float shaftSecondary = pow(max(0.0, 0.5 + 0.5 * sin(rayAngle2 * 13.0 - t * 0.15)), 2.8)
    * exp(-(fanArg2 * fanArg2))
    * exp(-length(toFrag2) * 0.72)
    * smoothstep(0.0, 0.9, uv.y + 0.15);

  // Dedicated 4-plane Z-depth optical f/1.4 bokeh planes for Depth style (clearly distinct & crisp!)
  vec2 pDepthMid = p + u_pointer * 0.085 + vec2(u_spaceOffset * 0.24, 0.0);
  vec2 pDepthNear = p + u_pointer * 0.145 + vec2(u_spaceOffset * 0.38, 0.0);
  vec2 pDepthHero = p + u_pointer * 0.21 + vec2(u_spaceOffset * 0.52, 0.0);
  vec2 depthBokehMid  = bokehPlane(pDepthMid,  4.4, t, vec2(0.022, -0.062), 0.44, 0.055, 0.115, 0.58, 0.42);
  vec2 depthBokehNear = bokehPlane(pDepthNear, 2.35, t, vec2(0.036, -0.095), 0.52, 0.095, 0.175, 0.42, 0.48);
  vec2 depthBokehHero = bokehPlane(pDepthHero, 1.25, t, vec2(0.048, -0.120), 0.62, 0.140, 0.215, 0.22, 0.34);
  // Bokeh orbs catch extra specular luminosity as they drift through the volumetric light shafts
  float shaftBoost = 1.0 + (shaftPrimary * 0.85 + shaftSecondary * 0.45);

  float zenithDist = length((uv - vec2(0.28 - u_pointer.x * 0.05, 0.92)) * vec2(aspect * 0.55, 1.12));
  float zenithGlow = exp(-zenithDist * zenithDist * 2.1);

  // Dark mode composition
  vec3 darkContours = mix(u_bg * 0.68, u_bg * 1.25, horizonBand * 0.58);
  darkContours += u_primary * (0.30 + diffKey * 0.72 + fresnel * 0.34);
  darkContours += u_secondary * (diffRim * 0.62 + horizonGlow * 0.28 + smoothstep(-0.25, 0.55, hC) * 0.24);
  darkContours += u_accent * (specKey * 0.52 + specRim * 0.68 + horizonGlow * (0.20 + 0.08 * u_pulse));
  vec3 darkContourCol = mix(u_primary * 1.9 + vec3(0.18, 0.22, 0.30), u_accent * 1.65 + vec3(0.24, 0.22, 0.26), 0.52);
  darkContours += darkContourCol * (fineContour * 0.22 + majorContour * 0.28 + glassRibbon * 0.24);

  // Dedicated Dark Depth composition: clean deep void + luminous 3D cathedral shafts + bright f/1.4 bokeh
  vec3 darkDepth = mix(u_bg * 0.58, u_bg * 1.08, smoothstep(0.0, 1.0, uv.y) * 0.45 + horizonBand * 0.25);
  vec3 darkShaftCool = mix(u_primary * 2.2 + vec3(0.14, 0.19, 0.28), vec3(0.76, 0.86, 0.98), 0.34);
  vec3 darkShaftWarm = mix(u_accent * 1.9 + vec3(0.18, 0.15, 0.14), vec3(0.96, 0.86, 0.74), 0.32);
  darkDepth += u_primary * (zenithGlow * 0.34);
  darkDepth += darkShaftCool * (shaftPrimary * 0.54);
  darkDepth += darkShaftWarm * (shaftSecondary * 0.34 + horizonGlow * (0.14 + 0.06 * u_pulse));
  vec3 darkCoolOrb = mix(u_primary * 2.3 + vec3(0.24, 0.30, 0.42), vec3(0.84, 0.92, 1.0), 0.52);
  vec3 darkWarmOrb = mix(u_accent * 2.0 + vec3(0.28, 0.22, 0.16), vec3(1.0, 0.88, 0.74), 0.50);
  darkDepth += darkCoolOrb * ((bokehFar.x * 0.46 + depthBokehMid.x * 0.48 + depthBokehNear.x * 0.38 + depthBokehHero.x * 0.26) * shaftBoost);
  darkDepth += darkWarmOrb * ((bokehFar.y * 0.46 + depthBokehMid.y * 0.46 + depthBokehNear.y * 0.38 + depthBokehHero.y * 0.24) * shaftBoost);

  // Dedicated Dark Quiet composition: pure soft silk aurora (no shafts, no bokeh)
  vec3 darkQuiet = mix(u_bg * 0.74, u_bg * 1.18, horizonBand * 0.52);
  darkQuiet += u_primary * (silk1 * 0.62 + zenithGlow * 0.22);
  darkQuiet += u_secondary * (silk2 * 0.54 + horizonGlow * 0.26);
  darkQuiet += u_accent * (silk3 * 0.32 + horizonGlow * (0.20 + 0.08 * u_pulse));

  // Add subtle dust specks to Contours only (Depth already renders its full 4-plane bokeh)
  darkContours += darkCoolOrb * (bokehFar.x * 0.38 + bokehMid.x * 0.20);
  darkContours += darkWarmOrb * (bokehFar.y * 0.38 + bokehMid.y * 0.20);

  vec3 darkCol = darkContours * wContours + darkDepth * wDepth + darkQuiet * wQuiet;

  float vignette = 1.0 - smoothstep(0.54, 1.48, length((uv - 0.5) * vec2(aspect * 0.68, 1.0)));
  darkCol = mix(u_bg * 0.54, darkCol, 0.78 + 0.22 * vignette);

  // Light mode composition
  vec3 lightShadow = mix(u_primary, u_secondary, 0.42);
  vec3 lightHighlight = mix(u_accent, vec3(1.0, 0.995, 0.99), 0.55);
  vec3 lightContours = mix(u_bg, lightShadow, clamp((1.0 - diffKey) * 0.62 + smoothstep(0.45, -0.35, hC) * 0.26, 0.0, 0.72));
  lightContours = mix(lightContours, u_secondary, clamp(diffRim * 0.38 + fresnel * 0.24, 0.0, 0.52));
  lightContours = mix(lightContours, lightHighlight, clamp(specKey * 0.58 + specRim * 0.52 + horizonGlow * 0.42 + horizonBand * 0.16, 0.0, 0.82));
  vec3 lightContourDark = mix(u_primary * 0.68, vec3(0.32, 0.38, 0.48), 0.38);
  lightContours = mix(lightContours, lightContourDark, clamp(fineContour * 0.22 + majorContour * 0.26, 0.0, 0.42));
  lightContours = mix(lightContours, vec3(1.0), clamp(glassRibbon * 0.34, 0.0, 0.40));
  float lightContourDust = (bokehFar.x + bokehFar.y) * 0.22 + (bokehMid.x + bokehMid.y) * 0.16;
  lightContours = mix(lightContours, vec3(1.0, 0.995, 0.985), clamp(lightContourDust, 0.0, 0.34));

  // Dedicated Light Depth composition: crisp alpine-blue shade + sunlit shafts + luminous pearl bokeh discs
  vec3 lightDepthBase = mix(u_bg * 0.92, mix(u_primary, u_bg, 0.42), smoothstep(0.10, 0.95, uv.y) * 0.62);
  lightDepthBase = mix(lightDepthBase, u_secondary, clamp(horizonGlow * 0.20, 0.0, 0.30));
  vec3 lightDepth = mix(lightDepthBase, vec3(1.0, 0.996, 0.985), clamp(shaftPrimary * 0.64 + shaftSecondary * 0.38, 0.0, 0.76));
  float lightBokehCool = (bokehFar.x * 0.32 + depthBokehMid.x * 0.48 + depthBokehNear.x * 0.42 + depthBokehHero.x * 0.32) * shaftBoost;
  float lightBokehWarm = (bokehFar.y * 0.32 + depthBokehMid.y * 0.46 + depthBokehNear.y * 0.40 + depthBokehHero.y * 0.30) * shaftBoost;
  lightDepth = mix(lightDepth, vec3(1.0, 0.998, 0.995), clamp(lightBokehCool * 0.72, 0.0, 0.62));
  lightDepth = mix(lightDepth, vec3(1.0, 0.972, 0.925), clamp(lightBokehWarm * 0.72, 0.0, 0.60));

  // Dedicated Light Quiet composition: pure soft silk aurora
  vec3 lightZenith = mix(u_bg, u_primary, 0.36);
  vec3 lightQuiet = mix(u_bg, lightZenith, smoothstep(0.26, 0.96, uv.y));
  lightQuiet = mix(lightQuiet, u_primary, clamp(silk1 * 0.56 + zenithGlow * 0.20, 0.0, 0.72));
  lightQuiet = mix(lightQuiet, u_secondary, clamp(silk2 * 0.48 + horizonGlow * 0.16, 0.0, 0.64));
  lightQuiet = mix(lightQuiet, u_accent, clamp(silk3 * 0.42 + horizonGlow * (0.48 + 0.12 * u_pulse) + horizonBand * 0.22, 0.0, 0.78));

  vec3 lightCol = lightContours * wContours + lightDepth * wDepth + lightQuiet * wQuiet;

  vec3 col = mix(darkCol, lightCol, u_lightMode);

  // Recessed depth softening (Mission Control / Summon overlay)
  vec3 recessedTarget = mix(u_bg * 0.72, u_bg * 0.94, u_lightMode);
  col = mix(col, recessedTarget, u_recessed * mix(0.36, 0.26, u_lightMode));

  // Interleaved gradient noise micro-dither eliminates 8-bit gradient banding completely
  float ign = fract(52.9829189 * fract(dot(frag, vec2(0.06711056, 0.00583715))));
  col += (ign - 0.5) * (1.4 / 255.0);

  fragColor = vec4(clamp(col, 0.0, 1.0), 1.0);
}
`;

interface GlResources {
  gl: WebGL2RenderingContext;
  program: WebGLProgram;
  vs: WebGLShader;
  fs: WebGLShader;
  vao: WebGLVertexArrayObject | null;
  uResolution: WebGLUniformLocation | null;
  uTime: WebGLUniformLocation | null;
  uBg: WebGLUniformLocation | null;
  uPrimary: WebGLUniformLocation | null;
  uSecondary: WebGLUniformLocation | null;
  uAccent: WebGLUniformLocation | null;
  uSpaceOffset: WebGLUniformLocation | null;
  uZoom: WebGLUniformLocation | null;
  uPointer: WebGLUniformLocation | null;
  uRecessed: WebGLUniformLocation | null;
  uLightMode: WebGLUniformLocation | null;
  uPulse: WebGLUniformLocation | null;
  uStyleWeights: WebGLUniformLocation | null;
}

interface SmoothedState {
  bg: RgbTuple;
  primary: RgbTuple;
  secondary: RgbTuple;
  accent: RgbTuple;
  speed: number;
  spaceOffset: number;
  zoom: number;
  pointerX: number;
  pointerY: number;
  recessed: number;
  lightMode: number;
  pulse: number;
  styleWeights: RgbTuple;
}

function detectDocumentTheme(): 'dark' | 'light' {
  if (typeof document === 'undefined' || typeof window === 'undefined') return 'dark';
  const attr = document.documentElement.dataset.theme;
  if (attr === 'light') return 'light';
  if (attr === 'dark') return 'dark';
  return typeof window.matchMedia === 'function' &&
    window.matchMedia('(prefers-color-scheme: light)').matches
    ? 'light'
    : 'dark';
}

function compileShader(
  gl: WebGL2RenderingContext,
  type: number,
  source: string,
): WebGLShader | null {
  const shader = gl.createShader(type);
  if (!shader) return null;
  gl.shaderSource(shader, source);
  gl.compileShader(shader);
  if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) {
    gl.deleteShader(shader);
    return null;
  }
  return shader;
}

function initWebGL2(canvas: HTMLCanvasElement): GlResources | null {
  let gl: WebGL2RenderingContext | null = null;
  try {
    gl = canvas.getContext('webgl2', {
      alpha: false,
      antialias: false,
      depth: false,
      stencil: false,
      powerPreference: 'low-power',
      preserveDrawingBuffer: false,
    });
  } catch {
    return null;
  }
  if (!gl) return null;

  const vs = compileShader(gl, gl.VERTEX_SHADER, VERTEX_SHADER_SRC);
  if (!vs) return null;
  const fs = compileShader(gl, gl.FRAGMENT_SHADER, FRAGMENT_SHADER_SRC);
  if (!fs) {
    gl.deleteShader(vs);
    return null;
  }

  const program = gl.createProgram();
  if (!program) {
    gl.deleteShader(vs);
    gl.deleteShader(fs);
    return null;
  }
  gl.attachShader(program, vs);
  gl.attachShader(program, fs);
  gl.linkProgram(program);
  if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
    gl.deleteProgram(program);
    gl.deleteShader(vs);
    gl.deleteShader(fs);
    return null;
  }

  const vao = gl.createVertexArray();
  return {
    gl,
    program,
    vs,
    fs,
    vao,
    uResolution: gl.getUniformLocation(program, 'u_resolution'),
    uTime: gl.getUniformLocation(program, 'u_time'),
    uBg: gl.getUniformLocation(program, 'u_bg'),
    uPrimary: gl.getUniformLocation(program, 'u_primary'),
    uSecondary: gl.getUniformLocation(program, 'u_secondary'),
    uAccent: gl.getUniformLocation(program, 'u_accent'),
    uSpaceOffset: gl.getUniformLocation(program, 'u_spaceOffset'),
    uZoom: gl.getUniformLocation(program, 'u_zoom'),
    uPointer: gl.getUniformLocation(program, 'u_pointer'),
    uRecessed: gl.getUniformLocation(program, 'u_recessed'),
    uLightMode: gl.getUniformLocation(program, 'u_lightMode'),
    uPulse: gl.getUniformLocation(program, 'u_pulse'),
    uStyleWeights: gl.getUniformLocation(program, 'u_styleWeights'),
  };
}

function disposeWebGL2(res: GlResources | null): void {
  if (!res) return;
  const { gl, program, vs, fs, vao } = res;
  if (vao) gl.deleteVertexArray(vao);
  gl.deleteProgram(program);
  gl.deleteShader(vs);
  gl.deleteShader(fs);
}

function lerpNum(current: number, target: number, alpha: number): number {
  return current + (target - current) * alpha;
}

function lerpRgb(current: RgbTuple, target: RgbTuple, alpha: number): void {
  current[0] += (target[0] - current[0]) * alpha;
  current[1] += (target[1] - current[1]) * alpha;
  current[2] += (target[2] - current[2]) * alpha;
}

function toCssRgba(rgb: RgbTuple, alpha: number): string {
  const r = Math.round(Math.max(0, Math.min(1, rgb[0])) * 255);
  const g = Math.round(Math.max(0, Math.min(1, rgb[1])) * 255);
  const b = Math.round(Math.max(0, Math.min(1, rgb[2])) * 255);
  return `rgba(${r}, ${g}, ${b}, ${alpha.toFixed(3)})`;
}

function drawCanvas2DFallback(
  ctx: CanvasRenderingContext2D,
  w: number,
  h: number,
  state: SmoothedState,
  phase: number,
): void {
  ctx.fillStyle = toCssRgba(state.bg, 1);
  ctx.fillRect(0, 0, w, h);

  const shiftX = (state.spaceOffset * 0.04 + state.pointerX * 0.025) * w;
  const shiftY = state.pointerY * 0.025 * h;
  const zoomScale = 1 / Math.max(state.zoom, 0.5);
  const dim = 1 - state.recessed * 0.3;
  const breath = 1 + state.pulse * (0.12 * Math.sin(phase * 1.6) + 0.08);
  const baseR = Math.max(w, h) * 0.72 * zoomScale;

  // Primary atmospheric veil
  const x1 = w * (0.34 + 0.06 * Math.sin(phase * 0.32)) - shiftX;
  const y1 = h * (0.36 + 0.05 * Math.cos(phase * 0.25)) - shiftY;
  const g1 = ctx.createRadialGradient(x1, y1, 0, x1, y1, baseR);
  g1.addColorStop(0, toCssRgba(state.primary, 0.44 * dim));
  g1.addColorStop(1, toCssRgba(state.primary, 0));
  ctx.fillStyle = g1;
  ctx.fillRect(0, 0, w, h);

  // Secondary sweeping silk ribbon glow
  const x2 = w * (0.68 + 0.07 * Math.cos(phase * 0.28)) - shiftX * 1.25;
  const y2 = h * (0.58 + 0.05 * Math.sin(phase * 0.34)) - shiftY * 1.1;
  const g2 = ctx.createRadialGradient(x2, y2, 0, x2, y2, baseR * 0.88);
  g2.addColorStop(0, toCssRgba(state.secondary, 0.38 * dim));
  g2.addColorStop(1, toCssRgba(state.secondary, 0));
  ctx.fillStyle = g2;
  ctx.fillRect(0, 0, w, h);

  // Horizon luminosity halo & accent sheen
  const x3 = w * 0.5 - shiftX * 0.75;
  const y3 = h * 0.82 - shiftY * 0.6;
  const g3 = ctx.createRadialGradient(x3, y3, 0, x3, y3, baseR * 0.72 * breath);
  g3.addColorStop(0, toCssRgba(state.accent, (0.24 + 0.1 * state.pulse) * dim));
  g3.addColorStop(1, toCssRgba(state.accent, 0));
  ctx.fillStyle = g3;
  ctx.fillRect(0, 0, w, h);

  // Depth style fallback: diagonal light shafts & soft bokeh orbs when WebGL2 is unavailable
  const depthAmt = state.styleWeights[1];
  if (depthAmt > 0.02) {
    ctx.save();
    for (let i = 0; i < 4; i++) {
      const bx = w * (0.12 + i * 0.24) - shiftX * (0.8 + i * 0.2);
      const grad = ctx.createLinearGradient(bx, 0, bx + w * 0.28, h);
      const beamAlpha = (state.lightMode > 0.5 ? 0.26 : 0.16) * depthAmt * dim;
      grad.addColorStop(0, state.lightMode > 0.5 ? `rgba(255,255,255,${beamAlpha.toFixed(3)})` : toCssRgba(state.accent, beamAlpha));
      grad.addColorStop(1, 'rgba(0,0,0,0)');
      ctx.fillStyle = grad;
      ctx.beginPath();
      ctx.moveTo(bx - w * 0.04, 0);
      ctx.lineTo(bx + w * 0.09, 0);
      ctx.lineTo(bx + w * 0.36, h);
      ctx.lineTo(bx + w * 0.14, h);
      ctx.closePath();
      ctx.fill();
    }
    const bokehSeeds = [
      [0.18, 0.26, 26], [0.42, 0.18, 16], [0.68, 0.34, 34], [0.82, 0.22, 18],
      [0.25, 0.62, 42], [0.54, 0.54, 22], [0.76, 0.68, 30], [0.36, 0.82, 18],
    ];
    for (let i = 0; i < bokehSeeds.length; i++) {
      const [sx, sy, sr] = bokehSeeds[i]!;
      const ox = w * sx + Math.sin(phase * 0.4 + i * 1.7) * 14 - shiftX * (0.6 + (i % 3) * 0.35);
      const oy = h * sy + Math.cos(phase * 0.32 + i * 2.1) * 10 - shiftY;
      const r = sr * (Math.min(w, h) / 720);
      const bg = ctx.createRadialGradient(ox, oy, r * 0.2, ox, oy, r);
      const ba = (state.lightMode > 0.5 ? 0.38 : 0.28) * depthAmt * dim;
      bg.addColorStop(0, state.lightMode > 0.5 ? `rgba(255,255,255,${(ba * 0.7).toFixed(3)})` : toCssRgba(state.accent, ba * 0.7));
      bg.addColorStop(0.82, state.lightMode > 0.5 ? `rgba(255,255,255,${ba.toFixed(3)})` : toCssRgba(state.accent, ba));
      bg.addColorStop(1, 'rgba(0,0,0,0)');
      ctx.fillStyle = bg;
      ctx.beginPath();
      ctx.arc(ox, oy, r, 0, Math.PI * 2);
      ctx.fill();
    }
    ctx.restore();
  }
}

export function SpatialAtmosphere(props: SpatialAtmosphereProps) {
  let canvasEl: HTMLCanvasElement | undefined;
  let triggerStaticRedraw: (() => void) | undefined;

  const initialPalette = resolveAtmospherePalette('calm', 'dark');
  const target: SmoothedState = {
    bg: [...initialPalette.bg],
    primary: [...initialPalette.primary],
    secondary: [...initialPalette.secondary],
    accent: [...initialPalette.accent],
    speed: initialPalette.speed,
    spaceOffset: 0,
    zoom: DEPTH_ZOOM.workbench,
    pointerX: 0,
    pointerY: 0,
    recessed: 0,
    lightMode: 0,
    pulse: 0,
    styleWeights: [1, 0, 0],
  };

  const setTargetStyle = (style: BackgroundStyle) => {
    const idx = STYLE_INDEX[style] ?? 0;
    target.styleWeights[0] = idx === 0 ? 1 : 0;
    target.styleWeights[1] = idx === 1 ? 1 : 0;
    target.styleWeights[2] = idx === 2 ? 1 : 0;
  };

  let explicitTheme: 'dark' | 'light' | undefined;
  let activeMood: AtmosphereMood = 'calm';
  let activeEnv: WorkspaceEnvironment = 'obsidian';
  let activeStyle: BackgroundStyle = 'contours';

  const applyTargetPalette = (mood: AtmosphereMood, theme: 'dark' | 'light', env: WorkspaceEnvironment = activeEnv) => {
    const pal = resolveEnvironmentPalette(mood, theme, env);
    target.bg[0] = pal.bg[0];
    target.bg[1] = pal.bg[1];
    target.bg[2] = pal.bg[2];
    target.primary[0] = pal.primary[0];
    target.primary[1] = pal.primary[1];
    target.primary[2] = pal.primary[2];
    target.secondary[0] = pal.secondary[0];
    target.secondary[1] = pal.secondary[1];
    target.secondary[2] = pal.secondary[2];
    target.accent[0] = pal.accent[0];
    target.accent[1] = pal.accent[1];
    target.accent[2] = pal.accent[2];
    target.speed = pal.speed;
    target.lightMode = theme === 'light' ? 1 : 0;
    target.pulse = mood === 'needs-you' ? 1 : 0;
  };

  createEffect(
    () => ({
      mood: props.mood,
      depth: props.depth,
      spaceIndex: props.spaceIndex,
      environment: props.environment ?? 'obsidian',
      backgroundStyle: props.backgroundStyle ?? 'contours',
      theme: props.theme,
      recessed: Boolean(props.recessed),
    }),
    (next) => {
      activeMood = next.mood;
      activeEnv = next.environment;
      activeStyle = next.backgroundStyle;
      explicitTheme = next.theme;
      const resolvedTheme = next.theme ?? detectDocumentTheme();
      applyTargetPalette(next.mood, resolvedTheme, next.environment);
      target.zoom = DEPTH_ZOOM[next.depth] ?? DEPTH_ZOOM.workbench;
      target.spaceOffset = Number.isFinite(next.spaceIndex) ? next.spaceIndex : 0;
      target.recessed = next.recessed ? 1 : 0;
      setTargetStyle(next.backgroundStyle);
      triggerStaticRedraw?.();
    },
  );

  onSettled(() => {
    const canvas = canvasEl;
    if (!canvas || typeof window === 'undefined' || typeof document === 'undefined') return;

    const initial = untrack(() => ({
      mood: props.mood,
      depth: props.depth,
      spaceIndex: props.spaceIndex,
      environment: props.environment ?? 'obsidian',
      backgroundStyle: props.backgroundStyle ?? 'contours',
      theme: props.theme,
      recessed: Boolean(props.recessed),
    }));
    activeMood = initial.mood;
    activeEnv = initial.environment;
    activeStyle = initial.backgroundStyle;
    explicitTheme = initial.theme;
    const resolvedTheme = initial.theme ?? detectDocumentTheme();
    applyTargetPalette(initial.mood, resolvedTheme, initial.environment);
    target.zoom = DEPTH_ZOOM[initial.depth] ?? DEPTH_ZOOM.workbench;
    target.spaceOffset = Number.isFinite(initial.spaceIndex) ? initial.spaceIndex : 0;
    target.recessed = initial.recessed ? 1 : 0;
    setTargetStyle(initial.backgroundStyle);

    // Initialize smoothed state directly to initial target (zero dark/light flash on mount)
    const current: SmoothedState = {
      bg: [...target.bg],
      primary: [...target.primary],
      secondary: [...target.secondary],
      accent: [...target.accent],
      speed: target.speed,
      spaceOffset: target.spaceOffset,
      zoom: target.zoom,
      pointerX: 0,
      pointerY: 0,
      recessed: target.recessed,
      lightMode: target.lightMode,
      pulse: target.pulse,
      styleWeights: [...target.styleWeights],
    };

    let glRes = initWebGL2(canvas);
    let ctx2d: CanvasRenderingContext2D | null = glRes ? null : canvas.getContext('2d');

    const reducedMq =
      typeof window.matchMedia === 'function'
        ? window.matchMedia('(prefers-reduced-motion: reduce)')
        : null;
    let reducedMotion = reducedMq?.matches ?? false;

    let rafId = 0;
    let lastTimestamp = 0;
    let phase = 1.6;
    let disposed = false;

    const resize = () => {
      const dpr = Math.min(window.devicePixelRatio || 1, 1.5);
      const width = Math.max(1, Math.round(window.innerWidth * dpr));
      const height = Math.max(1, Math.round(window.innerHeight * dpr));
      if (canvas.width !== width || canvas.height !== height) {
        canvas.width = width;
        canvas.height = height;
      }
      if (glRes) {
        glRes.gl.viewport(0, 0, canvas.width, canvas.height);
      }
    };

    const snapCurrentToTarget = () => {
      current.bg[0] = target.bg[0];
      current.bg[1] = target.bg[1];
      current.bg[2] = target.bg[2];
      current.primary[0] = target.primary[0];
      current.primary[1] = target.primary[1];
      current.primary[2] = target.primary[2];
      current.secondary[0] = target.secondary[0];
      current.secondary[1] = target.secondary[1];
      current.secondary[2] = target.secondary[2];
      current.accent[0] = target.accent[0];
      current.accent[1] = target.accent[1];
      current.accent[2] = target.accent[2];
      current.speed = target.speed;
      current.spaceOffset = target.spaceOffset;
      current.zoom = target.zoom;
      current.recessed = target.recessed;
      current.lightMode = target.lightMode;
      current.pulse = target.pulse;
      current.styleWeights[0] = target.styleWeights[0];
      current.styleWeights[1] = target.styleWeights[1];
      current.styleWeights[2] = target.styleWeights[2];
    };

    const renderFrame = () => {
      if (glRes) {
        const { gl } = glRes;
        gl.useProgram(glRes.program);
        gl.uniform2f(glRes.uResolution, canvas.width, canvas.height);
        gl.uniform1f(glRes.uTime, phase);
        gl.uniform3f(glRes.uBg, current.bg[0], current.bg[1], current.bg[2]);
        gl.uniform3f(glRes.uPrimary, current.primary[0], current.primary[1], current.primary[2]);
        gl.uniform3f(
          glRes.uSecondary,
          current.secondary[0],
          current.secondary[1],
          current.secondary[2],
        );
        gl.uniform3f(glRes.uAccent, current.accent[0], current.accent[1], current.accent[2]);
        gl.uniform1f(glRes.uSpaceOffset, current.spaceOffset);
        gl.uniform1f(glRes.uZoom, current.zoom);
        gl.uniform2f(glRes.uPointer, current.pointerX, current.pointerY);
        gl.uniform1f(glRes.uRecessed, current.recessed);
        gl.uniform1f(glRes.uLightMode, current.lightMode);
        gl.uniform1f(glRes.uPulse, current.pulse);
        gl.uniform3f(
          glRes.uStyleWeights,
          current.styleWeights[0],
          current.styleWeights[1],
          current.styleWeights[2],
        );
        if (glRes.vao) gl.bindVertexArray(glRes.vao);
        gl.drawArrays(gl.TRIANGLES, 0, 3);
      } else if (ctx2d) {
        drawCanvas2DFallback(ctx2d, canvas.width, canvas.height, current, phase);
      } else {
        canvas.style.backgroundColor = toCssRgba(current.bg, 1);
      }
    };

    const stopLoop = () => {
      if (rafId !== 0) {
        cancelAnimationFrame(rafId);
        rafId = 0;
      }
      lastTimestamp = 0;
    };

    const tick = (now: number) => {
      rafId = 0;
      if (disposed || document.hidden) return;

      const dt = lastTimestamp === 0 ? 1 / 60 : Math.min(Math.max((now - lastTimestamp) / 1000, 0), 0.05);
      lastTimestamp = now;

      const paletteAlpha = 1 - Math.exp(-dt * 2.6);
      const spatialAlpha = 1 - Math.exp(-dt * 3.4);

      lerpRgb(current.bg, target.bg, paletteAlpha);
      lerpRgb(current.primary, target.primary, paletteAlpha);
      lerpRgb(current.secondary, target.secondary, paletteAlpha);
      lerpRgb(current.accent, target.accent, paletteAlpha);
      current.speed = lerpNum(current.speed, target.speed, paletteAlpha);
      current.lightMode = lerpNum(current.lightMode, target.lightMode, paletteAlpha);
      current.pulse = lerpNum(current.pulse, target.pulse, paletteAlpha);
      lerpRgb(current.styleWeights, target.styleWeights, spatialAlpha);
      current.recessed = lerpNum(current.recessed, target.recessed, paletteAlpha);
      current.zoom = lerpNum(current.zoom, target.zoom, spatialAlpha);
      current.spaceOffset = lerpNum(current.spaceOffset, target.spaceOffset, spatialAlpha);
      current.pointerX = lerpNum(current.pointerX, target.pointerX, spatialAlpha);
      current.pointerY = lerpNum(current.pointerY, target.pointerY, spatialAlpha);

      phase += dt * current.speed;
      renderFrame();

      if (activeStyle !== 'solid' && !reducedMotion && !document.hidden) {
        rafId = requestAnimationFrame(tick);
      }
    };

    const renderStaticOrResume = () => {
      if (disposed) return;
      if (activeStyle === 'solid') {
        stopLoop();
        return;
      }
      if (reducedMotion) {
        stopLoop();
        snapCurrentToTarget();
        renderFrame();
        return;
      }
      if (!document.hidden && rafId === 0) {
        lastTimestamp = 0;
        rafId = requestAnimationFrame(tick);
      }
    };

    triggerStaticRedraw = () => {
      if (activeStyle === 'solid') {
        stopLoop();
        return;
      }
      resize();
      if (reducedMotion) {
        snapCurrentToTarget();
        renderFrame();
      } else {
        renderStaticOrResume();
      }
    };

    const onResize = () => {
      if (activeStyle === 'solid') return;
      resize();
      if (reducedMotion) {
        snapCurrentToTarget();
        renderFrame();
      }
    };

    const onVisibilityChange = () => {
      if (document.hidden) {
        stopLoop();
      } else {
        renderStaticOrResume();
      }
    };

    const onReducedMotionChange = (e: MediaQueryListEvent) => {
      reducedMotion = e.matches;
      renderStaticOrResume();
    };

    const syncDocumentTheme = () => {
      if (explicitTheme !== undefined) return;
      applyTargetPalette(activeMood, detectDocumentTheme());
      if (reducedMotion) {
        snapCurrentToTarget();
        renderFrame();
      }
    };

    const onContextLost = (e: Event) => {
      e.preventDefault();
      disposeWebGL2(glRes);
      glRes = null;
      ctx2d = canvas.getContext('2d');
      renderFrame();
    };

    const themeObserver = new MutationObserver(syncDocumentTheme);
    themeObserver.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ['data-theme'],
    });
    const colorSchemeMq =
      typeof window.matchMedia === 'function'
        ? window.matchMedia('(prefers-color-scheme: light)')
        : null;

    const onPointerMove = (e: PointerEvent) => {
      if (activeStyle === 'solid' || reducedMotion || window.innerWidth <= 0 || window.innerHeight <= 0) return;
      target.pointerX = (e.clientX / window.innerWidth - 0.5) * 2;
      target.pointerY = (0.5 - e.clientY / window.innerHeight) * 2;
    };

    window.addEventListener('resize', onResize, { passive: true });
    window.addEventListener('pointermove', onPointerMove, { passive: true });
    document.addEventListener('visibilitychange', onVisibilityChange);
    reducedMq?.addEventListener('change', onReducedMotionChange);
    colorSchemeMq?.addEventListener('change', syncDocumentTheme);
    canvas.addEventListener('webglcontextlost', onContextLost);

    resize();
    renderStaticOrResume();

    return () => {
      disposed = true;
      triggerStaticRedraw = undefined;
      stopLoop();
      window.removeEventListener('resize', onResize);
      window.removeEventListener('pointermove', onPointerMove);
      document.removeEventListener('visibilitychange', onVisibilityChange);
      reducedMq?.removeEventListener('change', onReducedMotionChange);
      colorSchemeMq?.removeEventListener('change', syncDocumentTheme);
      canvas.removeEventListener('webglcontextlost', onContextLost);
      themeObserver.disconnect();
      disposeWebGL2(glRes);
      glRes = null;
      ctx2d = null;
    };
  });

  return (
    <canvas
      ref={(el) => {
        canvasEl = el;
      }}
      class={['spatial-atmosphere', `mood-${props.mood}`, `depth-${props.depth}`, { recessed: Boolean(props.recessed) }]}
      aria-hidden="true"
      style={{
        position: 'absolute',
        inset: '0',
        width: '100%',
        height: '100%',
        'z-index': '0',
        'pointer-events': 'none',
        display: props.backgroundStyle === 'solid' ? 'none' : 'block',
      }}
    />
  );
}
