// Lightweight Solid 2 canvas island for Superspace's Living Glass Companion on desktop & mobile web.
// Follows Solid 2 island rules: never destructures props, mounts on canvas ref, returns cleanup from createEffect,
// reacts live to theme/motion/DPR changes, honors `prefers-reduced-motion`, and stays at 0Hz on static states.

import { createEffect } from 'solid-js';
import type { PresenceEmote } from '../../shared/types.ts';
import { fromStore } from './adapter.ts';
import type { WebOrbProjection } from './state/presence.ts';
import {
  COMPANION_VESSEL_FINISHES,
  expressivityStore,
  eyeColorStore,
  orbIdleStyleStore,
  vesselFinishStore,
  type CompanionExpressivity,
  type CompanionEyeColor,
  type CompanionVesselFinish,
  type OrbIdleStyle,
} from './theme.ts';

interface VesselPalette {
  darkStops: [string, string, string];
  lightStops: [string, string, string];
  darkDome: string;
  lightDome: string;
  darkRim: string;
  lightRim: string;
  /** Optional subtle specular sheen band (Mercury chrome / Quartz frost / Bronze satin). */
  darkSheen?: string;
  lightSheen?: string;
}

const VESSEL_PALETTES: Record<CompanionVesselFinish, VesselPalette> = {
  obsidian: {
    darkStops: ['#141926', '#070910', '#020307'],
    lightStops: ['#f7f9fc', '#e8edf5', '#cbd4e3'],
    darkDome: 'rgba(255,255,255,0.34)',
    lightDome: 'rgba(255,255,255,0.88)',
    darkRim: 'rgba(255, 255, 255, 0.20)',
    lightRim: 'rgba(15, 23, 42, 0.14)',
  },
  mercury: {
    darkStops: ['#3e4552', '#1d212b', '#0a0c12'],
    lightStops: ['#fafcff', '#dde3ed', '#b4bece'],
    darkDome: 'rgba(240, 246, 255, 0.48)',
    lightDome: 'rgba(255, 255, 255, 0.96)',
    darkRim: 'rgba(235, 244, 255, 0.42)',
    lightRim: 'rgba(15, 23, 42, 0.22)',
    darkSheen: 'rgba(218, 228, 245, 0.18)',
    lightSheen: 'rgba(255, 255, 255, 0.42)',
  },
  quartz: {
    darkStops: ['#2b3240', '#181d28', '#0d1018'],
    lightStops: ['#ffffff', '#eef2f9', '#dae2ef'],
    darkDome: 'rgba(244, 248, 255, 0.42)',
    lightDome: 'rgba(255, 255, 255, 0.96)',
    darkRim: 'rgba(242, 247, 255, 0.34)',
    lightRim: 'rgba(30, 41, 59, 0.14)',
    darkSheen: 'rgba(226, 236, 255, 0.14)',
    lightSheen: 'rgba(255, 255, 255, 0.50)',
  },
  bronze: {
    darkStops: ['#30271f', '#18130f', '#0b0907'],
    lightStops: ['#f4ede3', '#e0d5c6', '#c2b4a2'],
    darkDome: 'rgba(242, 220, 194, 0.36)',
    lightDome: 'rgba(255, 249, 240, 0.88)',
    darkRim: 'rgba(236, 210, 178, 0.32)',
    lightRim: 'rgba(68, 50, 34, 0.22)',
    darkSheen: 'rgba(216, 184, 150, 0.15)',
    lightSheen: 'rgba(255, 244, 228, 0.32)',
  },
};

function expressivityRate(level: CompanionExpressivity): number {
  if (level === 'quiet') return 0.65;
  if (level === 'playful') return 1.24;
  return 1.0;
}

interface EyePalette {
  darkMain: string;
  darkShadow: string;
  darkGrad: [string, string, string];
  lightMain: string;
  lightAmazed: string;
  lightGrad: [string, string, string];
}

const EYE_PALETTES: Record<CompanionEyeColor, EyePalette> = {
  glacier: {
    darkMain: '#c6e8ff',
    darkShadow: 'rgba(92, 196, 255, 0.65)',
    darkGrad: ['#8ed4ff', '#dff4ff', '#ffffff'],
    lightMain: '#1a2238',
    lightAmazed: '#246bf5',
    lightGrad: ['#141a2e', '#1f325e', '#3d88eb'],
  },
  emerald: {
    darkMain: '#7ef5cb',
    darkShadow: 'rgba(51, 214, 158, 0.65)',
    darkGrad: ['#42e0ab', '#b8fce2', '#ffffff'],
    lightMain: '#12382e',
    lightAmazed: '#149e6f',
    lightGrad: ['#0f2b23', '#165944', '#24b384'],
  },
  violet: {
    darkMain: '#ccb0ff',
    darkShadow: 'rgba(158, 117, 250, 0.65)',
    darkGrad: ['#a77dff', '#e1d1ff', '#ffffff'],
    lightMain: '#2b1c47',
    lightAmazed: '#7850eb',
    lightGrad: ['#22163b', '#412a78', '#8a61eb'],
  },
  rose: {
    darkMain: '#ffb3cf',
    darkShadow: 'rgba(245, 122, 168, 0.65)',
    darkGrad: ['#ff85b2', '#ffd6e6', '#ffffff'],
    lightMain: '#471a2e',
    lightAmazed: '#de3b79',
    lightGrad: ['#3b1426', '#7a264b', '#e65c94'],
  },
  amber: {
    darkMain: '#ffe09e',
    darkShadow: 'rgba(245, 179, 61, 0.65)',
    darkGrad: ['#ffbd4a', '#ffebc2', '#ffffff'],
    lightMain: '#422912',
    lightAmazed: '#d98a1a',
    lightGrad: ['#38220d', '#734717', '#eb9929'],
  },
  cobalt: {
    darkMain: '#a6caff',
    darkShadow: 'rgba(71, 138, 250, 0.68)',
    darkGrad: ['#5c9bff', '#cce0ff', '#ffffff'],
    lightMain: '#142457',
    lightAmazed: '#2968f5',
    lightGrad: ['#101e47', '#1e3c8f', '#387afa'],
  },
  frost: {
    darkMain: '#e6edf7',
    darkShadow: 'rgba(204, 217, 235, 0.60)',
    darkGrad: ['#b8c7db', '#eef3fa', '#ffffff'],
    lightMain: '#2e3340',
    lightAmazed: '#6b788f',
    lightGrad: ['#242933', '#495263', '#94a3bd'],
  },
};

export interface LivingOrbProps {
  projection: WebOrbProjection;
  emote?: PresenceEmote;
  /** Defined (`0..1`) for determinate static progress arc; `undefined` for indeterminate sweep. */
  progress?: number;
  size?: number;
  class?: string;
  vesselFinish?: CompanionVesselFinish;
  expressivity?: CompanionExpressivity;
  idleStyle?: OrbIdleStyle;
  /** True ONLY when the orb is in true resting idle (not an explicit SSE `calm` presence projection). */
  restingIdle?: boolean;
}

function isLightTheme(): boolean {
  if (typeof document === 'undefined') return false;
  const attr = document.documentElement.getAttribute('data-theme');
  if (attr === 'light') return true;
  if (attr === 'dark') return false;
  return typeof matchMedia === 'function' && matchMedia('(prefers-color-scheme: light)').matches;
}

function prefersReducedMotion(): boolean {
  return typeof matchMedia === 'function' && matchMedia('(prefers-reduced-motion: reduce)').matches;
}

function isAnimatedProjection(
  proj: WebOrbProjection,
  emote: PresenceEmote,
  progress: number | undefined,
): boolean {
  if (proj === 'calm') return false;
  if (proj === 'eyes') return emote === 'dizzy';
  if (proj === 'progress' && progress !== undefined) return false;
  return true;
}

function drawLivingOrbFrame(
  ctx: CanvasRenderingContext2D,
  size: number,
  t: number,
  proj: WebOrbProjection,
  emote: PresenceEmote,
  progress: number | undefined,
  light: boolean,
  eyeColor: CompanionEyeColor,
  vesselFinish: CompanionVesselFinish,
  expressivity: CompanionExpressivity,
  idleStyle: OrbIdleStyle,
  restingIdle: boolean,
): void {
  const cx = size * 0.5;
  const cy = size * 0.5;
  const r = size * 0.46;
  const vesselPal = VESSEL_PALETTES[vesselFinish] ?? VESSEL_PALETTES.obsidian;
  const tEff = t * expressivityRate(expressivity);
  const effectiveProj: WebOrbProjection | 'horizon' = restingIdle
    ? idleStyle === 'eyes'
      ? 'eyes'
      : idleStyle === 'eclipse'
        ? 'eclipse'
        : 'horizon'
    : proj;

  ctx.clearRect(0, 0, size, size);
  ctx.save();
  ctx.beginPath();
  ctx.arc(cx, cy, r, 0, Math.PI * 2);
  ctx.clip();

  // 1. Vessel base: Sculpted Obsidian / Mercury / Quartz / Bronze across Dark Obsidian & Light Opal
  const vessel = ctx.createRadialGradient(
    cx - r * 0.32,
    cy - r * 0.36,
    r * 0.08,
    cx,
    cy,
    r * 1.08,
  );
  const stops = light ? vesselPal.lightStops : vesselPal.darkStops;
  vessel.addColorStop(0, stops[0]);
  vessel.addColorStop(0.65, stops[1]);
  vessel.addColorStop(1, stops[2]);
  ctx.fillStyle = vessel;
  ctx.fillRect(0, 0, size, size);

  // Subtle finish-specific optical luster (Mercury chrome band, Quartz frosted glow, Bronze satin sheen)
  const sheenColor = light ? vesselPal.lightSheen : vesselPal.darkSheen;
  if (sheenColor) {
    ctx.save();
    if (vesselFinish === 'mercury') {
      const band = ctx.createLinearGradient(cx - r, cy - r * 0.55, cx + r, cy + r * 0.55);
      band.addColorStop(0, 'rgba(255,255,255,0)');
      band.addColorStop(0.46, sheenColor);
      band.addColorStop(0.62, 'rgba(255,255,255,0)');
      ctx.fillStyle = band;
      ctx.fillRect(0, 0, size, size);
    } else if (vesselFinish === 'quartz') {
      const milky = ctx.createRadialGradient(cx, cy, r * 0.1, cx, cy, r * 0.96);
      milky.addColorStop(0, sheenColor);
      milky.addColorStop(0.75, 'rgba(255,255,255,0)');
      milky.addColorStop(1, sheenColor);
      ctx.fillStyle = milky;
      ctx.fillRect(0, 0, size, size);
    } else if (vesselFinish === 'bronze') {
      const satin = ctx.createLinearGradient(cx - r * 0.85, cy - r, cx + r * 0.85, cy + r);
      satin.addColorStop(0, sheenColor);
      satin.addColorStop(0.55, 'rgba(255,255,255,0)');
      satin.addColorStop(1, sheenColor);
      ctx.fillStyle = satin;
      ctx.fillRect(0, 0, size, size);
    }
    ctx.restore();
  }

  // 2. Projection layer
  if (effectiveProj === 'needs_you') {
    const ph1 = (t * 0.36) % 1;
    const ph2 = (t * 0.36 + 0.5) % 1;
    for (const ph of [ph1, ph2]) {
      const rr = r * (0.18 + 0.72 * Math.pow(ph, 0.8));
      const alpha = Math.sin(ph * Math.PI);
      ctx.save();
      ctx.strokeStyle = light
        ? `rgba(245, 118, 22, ${(0.82 * alpha).toFixed(3)})`
        : `rgba(255, 166, 48, ${(0.88 * alpha).toFixed(3)})`;
      ctx.lineWidth = Math.max(1.4, r * 0.12);
      ctx.beginPath();
      ctx.arc(cx, cy, rr, 0, Math.PI * 2);
      ctx.stroke();
      ctx.strokeStyle = `rgba(255, 250, 232, ${(0.72 * alpha).toFixed(3)})`;
      ctx.lineWidth = Math.max(0.75, r * 0.045);
      ctx.stroke();
      ctx.restore();
    }
    ctx.fillStyle = light ? '#f56a10' : '#ffcf70';
    ctx.beginPath();
    ctx.arc(cx, cy, Math.max(1.5, r * 0.085), 0, Math.PI * 2);
    ctx.fill();
    ctx.fillStyle = 'rgba(255, 252, 240, 0.92)';
    ctx.beginPath();
    ctx.arc(cx - r * 0.025, cy - r * 0.028, Math.max(0.7, r * 0.032), 0, Math.PI * 2);
    ctx.fill();
  } else if (effectiveProj === 'eyes') {
    const sep = r * 0.32;
    const eyeW = Math.max(1.8, r * 0.145);
    const eyeH = Math.max(2.6, r * 0.235);
    const drawEye = (side: -1 | 1) => {
      const ex = cx + side * sep;
      let ey = cy - r * 0.02;
      if (emote === 'skeptical' && side === 1) ey += r * 0.04;
      if (emote === 'confused' && side === -1) ey -= r * 0.03;
      if (emote === 'thinking') ey += side === -1 ? -r * 0.02 : r * 0.014;
      ctx.save();
      ctx.translate(ex, ey);
      if (emote === 'skeptical') ctx.rotate(side === 1 ? -0.14 : 0.08);
      if (emote === 'confused') ctx.rotate(side === -1 ? -0.10 : 0.12);
      if (emote === 'thinking') ctx.rotate(side === -1 ? -0.05 : 0.06);
      if (emote === 'proud') ctx.rotate(-side * 0.06);
      const isLove = emote === 'love';
      const isAmazed = emote === 'amazed';
      const isDizzy = emote === 'dizzy';
      const isProud = emote === 'proud';
      const isSurprised = emote === 'surprised';
      const isWarmBlush =
        emote === 'happy' ||
        emote === 'joyful' ||
        emote === 'wink' ||
        emote === 'love' ||
        emote === 'proud';
      const isHero = size >= 44;

        // Whisper-quiet warm subsurface cheek blush on joyful/happy/wink/love/proud hero orbs
      if (isWarmBlush && isHero && expressivity !== 'quiet') {
        const bx = side * eyeW * 0.32;
        const by = eyeH * 0.66;
        const br = eyeW * 0.85;
        const bg = ctx.createRadialGradient(bx, by, 0, bx, by, br);
        const exprMult = expressivity === 'playful' ? 1.18 : 1.0;
        const blushAlphaLight = (isProud ? 0.22 : 0.34) * exprMult;
        const blushAlphaDark = (isProud ? 0.20 : 0.30) * exprMult;
        bg.addColorStop(
          0,
          light
            ? `rgba(252, 134, 168, ${blushAlphaLight})`
            : `rgba(255, 118, 152, ${blushAlphaDark})`,
        );
        bg.addColorStop(1, 'rgba(255, 118, 152, 0)');
        ctx.save();
        ctx.fillStyle = bg;
        ctx.beginPath();
        ctx.ellipse(bx, by, br, br * 0.62, 0, 0, Math.PI * 2);
        ctx.fill();
        ctx.restore();
      }

      const eyePal = EYE_PALETTES[eyeColor] ?? EYE_PALETTES.glacier;
      const col = light
        ? isLove
          ? '#eb3d7a'
          : isAmazed
            ? eyePal.lightAmazed
            : isDizzy
              ? '#6b4ce0'
              : eyePal.lightMain
        : isLove
          ? '#ff70a6'
          : isDizzy
            ? '#9b8aff'
            : eyePal.darkMain;
      if (!light) {
        ctx.shadowColor = isLove ? 'rgba(255, 90, 155, 0.65)' : eyePal.darkShadow;
        ctx.shadowBlur = Math.max(2, r * 0.18);
      }
      ctx.fillStyle = col;
      ctx.strokeStyle = col;
      ctx.lineWidth = Math.max(1.7, r * 0.085);
      ctx.lineCap = 'round';
      ctx.lineJoin = 'round';
      if (emote === 'happy' || (emote === 'wink' && side === 1)) {
        ctx.beginPath();
        ctx.arc(0, eyeH * 0.2, eyeW * 0.98, Math.PI * 1.14, Math.PI * 1.86);
        ctx.stroke();
      } else if (emote === 'joyful') {
        const cw = eyeW * 0.84;
        const ch = eyeH * 0.34;
        ctx.beginPath();
        ctx.moveTo(-cw, ch);
        ctx.lineTo(0, -ch);
        ctx.lineTo(cw, ch);
        ctx.stroke();
      } else if (emote === 'amazed') {
        const drawStar4 = (sx: number, sy: number, sr: number) => {
          ctx.beginPath();
          for (let i = 0; i < 8; i++) {
            const ang = (i * Math.PI) / 4;
            const rad = i % 2 === 0 ? sr : sr * 0.34;
            const px = sx + Math.cos(ang) * rad;
            const py = sy + Math.sin(ang) * rad;
            if (i === 0) ctx.moveTo(px, py);
            else ctx.lineTo(px, py);
          }
          ctx.closePath();
          ctx.fill();
        };
        const s = eyeH * 0.88;
        drawStar4(0, 0, s);
        if (isHero) {
          // Twinkling corner micro-sparkle satellite matching native Metal Amazed
          drawStar4(side * s * 0.72, -s * 0.68, s * 0.24);
          ctx.shadowBlur = 0;
          ctx.fillStyle = 'rgba(255, 255, 255, 0.90)';
          ctx.beginPath();
          ctx.arc(-s * 0.14, -s * 0.16, Math.max(1.1, s * 0.14), 0, Math.PI * 2);
          ctx.fill();
        }
      } else if (emote === 'love') {
        const s = eyeW * 0.94;
        ctx.beginPath();
        ctx.moveTo(0, s * 0.85);
        ctx.bezierCurveTo(-s * 1.24, s * 0.1, -s * 1.12, -s * 0.92, 0, -s * 0.24);
        ctx.bezierCurveTo(s * 1.12, -s * 0.92, s * 1.24, s * 0.1, 0, s * 0.85);
        ctx.fill();
        if (isHero) {
          ctx.shadowBlur = 0;
          ctx.fillStyle = 'rgba(255, 255, 255, 0.86)';
          ctx.beginPath();
          ctx.arc(-s * 0.34, -s * 0.22, Math.max(1.2, s * 0.17), 0, Math.PI * 2);
          ctx.fill();
        }
      } else if (emote === 'dizzy') {
        // Distinct luminous violet counter-rotating crystal spiral eyes matching Metal Dizzy
        const maxR = Math.min(eyeW * 0.92, eyeH * 0.62);
        ctx.strokeStyle = light ? '#6b4ce0' : '#a78bfa';
        ctx.lineWidth = Math.max(1.2, r * 0.048);
        ctx.beginPath();
        const turns = 2.15;
        const steps = 28;
        for (let i = 0; i <= steps; i++) {
          const frac = i / steps;
          const ang = frac * turns * Math.PI * 2 * side + tEff * 2.4 * side;
          const sr = maxR * frac;
          const sx = Math.cos(ang) * sr;
          const sy = Math.sin(ang) * sr;
          if (i === 0) ctx.moveTo(sx, sy);
          else ctx.lineTo(sx, sy);
        }
        ctx.stroke();
      } else if (emote === 'proud') {
        // Proud: cool relaxed half-lidded upper brow + Duchenne cheek-lifted smiling lower arc ("nailed it")
        const ww = eyeW * 1.14;
        const hh = eyeH * 0.72;
        const proudGrad = ctx.createLinearGradient(0, -hh * 0.45, 0, hh * 0.45);
        if (light) {
          proudGrad.addColorStop(0, eyePal.lightGrad[0]);
          proudGrad.addColorStop(0.65, eyePal.lightGrad[1]);
          proudGrad.addColorStop(1, eyeColor === 'glacier' ? '#d9a441' : eyePal.lightGrad[2]);
        } else {
          proudGrad.addColorStop(0, eyePal.darkGrad[0]);
          proudGrad.addColorStop(0.55, eyeColor === 'glacier' ? '#f2e8cc' : eyePal.darkGrad[1]);
          proudGrad.addColorStop(1, eyePal.darkGrad[2]);
        }
        ctx.fillStyle = proudGrad;
        ctx.beginPath();
        ctx.moveTo(-ww * 0.5, -hh * 0.18);
        ctx.quadraticCurveTo(0, -hh * 0.34, ww * 0.5, -hh * 0.18);
        ctx.quadraticCurveTo(ww * 0.54, hh * 0.34, ww * 0.36, hh * 0.34);
        ctx.quadraticCurveTo(0, hh * 0.04, -ww * 0.36, hh * 0.34);
        ctx.quadraticCurveTo(-ww * 0.54, hh * 0.34, -ww * 0.5, -hh * 0.18);
        ctx.closePath();
        ctx.fill();
        if (hh >= 5.5) {
          ctx.shadowBlur = 0;
          ctx.fillStyle = light ? 'rgba(255, 255, 255, 0.92)' : 'rgba(255, 255, 255, 0.95)';
          ctx.beginPath();
          ctx.arc(-ww * 0.20, -hh * 0.06, Math.max(1.0, ww * 0.14), 0, Math.PI * 2);
          ctx.fill();
        }
      } else {
        let wScale = 1.06;
        let hScale = 1.0;
        if (emote === 'sleepy') hScale = 0.38;
        else if (emote === 'thinking') {
          wScale = side === -1 ? 1.12 : 0.98;
          hScale = side === -1 ? 1.04 : 0.78;
        } else if (emote === 'skeptical') hScale = side === 1 ? 0.56 : 1.04;
        else if (emote === 'confused') {
          wScale = side === -1 ? 1.18 : 0.76;
          hScale = side === -1 ? 1.10 : 0.74;
        } else if (isSurprised) {
          wScale = 1.20;
          hScale = 1.16;
        }
        const ww = eyeW * wScale;
        const hh = eyeH * hScale;
        const rad = Math.min(ww * 0.5, hh * 0.5);
        // Glossy cabochon depth gradient inside each solid lens
        const eyeGrad = ctx.createLinearGradient(0, -hh * 0.5, 0, hh * 0.5);
        if (light) {
          eyeGrad.addColorStop(0, eyePal.lightGrad[0]);
          eyeGrad.addColorStop(0.68, eyePal.lightGrad[1]);
          eyeGrad.addColorStop(1, isSurprised && eyeColor === 'glacier' ? '#52adff' : eyePal.lightGrad[2]);
        } else {
          eyeGrad.addColorStop(0, eyePal.darkGrad[0]);
          eyeGrad.addColorStop(0.55, eyePal.darkGrad[1]);
          eyeGrad.addColorStop(1, eyePal.darkGrad[2]);
        }
        ctx.fillStyle = eyeGrad;
        ctx.beginPath();
        ctx.roundRect(-ww * 0.5, -hh * 0.5, ww, hh, rad);
        ctx.fill();
        // Twin studio catchlights for genuine Pixar cabochon lens life (enlarged on Surprised; upward-right ponder shift on Thinking)
        if (hh >= 6) {
          ctx.shadowBlur = 0;
          const c1Mult = isSurprised ? 1.28 : 1.0;
          const c2Mult = isSurprised ? 1.32 : 1.0;
          const thinkShiftX = emote === 'thinking' ? ww * 0.14 : 0;
          const thinkShiftY = emote === 'thinking' ? -hh * 0.10 : 0;
          ctx.fillStyle = light ? 'rgba(255, 255, 255, 0.94)' : 'rgba(255, 255, 255, 0.96)';
          ctx.beginPath();
          ctx.arc(-ww * 0.20 + thinkShiftX, -hh * 0.22 + thinkShiftY, Math.max(1.1, ww * 0.17 * c1Mult), 0, Math.PI * 2);
          ctx.fill();
          if (isHero && hh >= 7) {
            ctx.fillStyle = light ? 'rgba(255, 255, 255, 0.72)' : 'rgba(255, 255, 255, 0.76)';
            ctx.beginPath();
            ctx.arc(ww * 0.18 + thinkShiftX * 0.6, hh * 0.20 + thinkShiftY * 0.6, Math.max(0.85, ww * 0.095 * c2Mult), 0, Math.PI * 2);
            ctx.fill();
          }
        }
      }
      ctx.restore();
    };
    drawEye(-1);
    drawEye(1);
  } else if (effectiveProj === 'progress') {
    const ringR = r * 0.58;
    ctx.strokeStyle = light ? 'rgba(59, 130, 246, 0.16)' : 'rgba(255, 255, 255, 0.14)';
    ctx.lineWidth = Math.max(1.5, r * 0.1);
    ctx.beginPath();
    ctx.arc(cx, cy, ringR, 0, Math.PI * 2);
    ctx.stroke();

    const grad = ctx.createLinearGradient(cx - ringR, cy - ringR, cx + ringR, cy + ringR);
    if (light) {
      grad.addColorStop(0, '#2ebef8');
      grad.addColorStop(0.55, '#6b63f6');
      grad.addColorStop(1, '#f26eb8');
    } else {
      grad.addColorStop(0, '#38e2ff');
      grad.addColorStop(0.6, '#7cb2ff');
      grad.addColorStop(1, '#fff2c2');
    }
    ctx.strokeStyle = grad;
    ctx.lineCap = 'round';
    if (progress !== undefined) {
      // Determinate progress (0..1): explicit 0 shows only the quiet guide track + 12-o'clock start bead
      const clamped = Math.max(0, Math.min(1, progress));
      if (clamped > 0.005) {
        ctx.beginPath();
        ctx.arc(cx, cy, ringR, -Math.PI * 0.5, -Math.PI * 0.5 + clamped * Math.PI * 2);
        ctx.stroke();
      } else {
        ctx.fillStyle = light ? '#2ebef8' : '#7cb2ff';
        ctx.beginPath();
        ctx.arc(cx, cy - ringR, Math.max(1.2, r * 0.055), 0, Math.PI * 2);
        ctx.fill();
      }
    } else {
      // Indeterminate progress sweep when `progress` is omitted
      const head = -Math.PI * 0.5 + tEff * 2.1;
      ctx.beginPath();
      ctx.arc(cx, cy, ringR, head, head + Math.PI * 0.85);
      ctx.stroke();
    }
  } else if (effectiveProj === 'thinking') {
    const coreR = r * 0.36 * (1 + 0.04 * Math.sin(tEff * 2.0));
    const ox = Math.cos(tEff * 1.3) * r * 0.035;
    const oy = Math.sin(tEff * 1.1) * r * 0.035;
    const halo = ctx.createRadialGradient(cx - ox * 1.1, cy - oy * 1.1, coreR * 0.72, cx, cy, coreR * 1.65);
    if (light) {
      halo.addColorStop(0, 'rgba(56, 189, 248, 0.85)');
      halo.addColorStop(0.45, 'rgba(139, 92, 246, 0.55)');
      halo.addColorStop(0.75, 'rgba(244, 114, 182, 0.35)');
      halo.addColorStop(1, 'rgba(244, 114, 182, 0)');
    } else {
      halo.addColorStop(0, 'rgba(255, 224, 160, 0.92)');
      halo.addColorStop(0.42, 'rgba(64, 210, 255, 0.72)');
      halo.addColorStop(1, 'rgba(42, 92, 255, 0)');
    }
    ctx.fillStyle = halo;
    ctx.beginPath();
    ctx.arc(cx, cy, coreR * 1.65, 0, Math.PI * 2);
    ctx.fill();

    const sphere = ctx.createRadialGradient(
      cx + ox - coreR * 0.3,
      cy + oy - coreR * 0.3,
      coreR * 0.08,
      cx + ox,
      cy + oy,
      coreR,
    );
    sphere.addColorStop(0, '#2a3346');
    sphere.addColorStop(0.55, '#0b0e17');
    sphere.addColorStop(1, '#04060b');
    ctx.fillStyle = sphere;
    ctx.beginPath();
    ctx.arc(cx + ox, cy + oy, coreR, 0, Math.PI * 2);
    ctx.fill();
  } else if (effectiveProj === 'eclipse') {
    // Sculptural obsidian lunar ring & diamond-ring corona (0Hz stationary when resting idle or reduced motion)
    const sunX = cx - r * 0.05;
    const sunY = cy - r * 0.03;
    const sunR = r * 0.455;
    const moonX = restingIdle
      ? cx + r * 0.05
      : cx + r * (0.045 + 0.035 * Math.sin(tEff * 0.6));
    const moonY = restingIdle
      ? cy + r * 0.025
      : cy + r * (0.02 + 0.022 * Math.cos(tEff * 0.5));
    const moonR = r * 0.425;

    // 1) Radiant lunar corona wash
    const corona = ctx.createRadialGradient(sunX, sunY, sunR * 0.76, sunX, sunY, sunR * 1.68);
    if (light) {
      corona.addColorStop(0, 'rgba(72, 138, 245, 0.72)');
      corona.addColorStop(0.42, 'rgba(126, 98, 232, 0.38)');
      corona.addColorStop(0.76, 'rgba(218, 128, 186, 0.16)');
      corona.addColorStop(1, 'rgba(218, 128, 186, 0)');
    } else {
      corona.addColorStop(0, 'rgba(255, 228, 166, 0.90)');
      corona.addColorStop(0.42, 'rgba(112, 192, 255, 0.56)');
      corona.addColorStop(0.78, 'rgba(54, 96, 224, 0.18)');
      corona.addColorStop(1, 'rgba(42, 72, 186, 0)');
    }
    ctx.fillStyle = corona;
    ctx.beginPath();
    ctx.arc(sunX, sunY, sunR * 1.68, 0, Math.PI * 2);
    ctx.fill();

    // 2) Crisp luminous corona ring
    ctx.save();
    const ringGrad = ctx.createLinearGradient(sunX - sunR, sunY - sunR, sunX + sunR, sunY + sunR);
    if (light) {
      ringGrad.addColorStop(0, 'rgba(255, 255, 255, 0.96)');
      ringGrad.addColorStop(0.45, 'rgba(92, 152, 250, 0.88)');
      ringGrad.addColorStop(1, 'rgba(148, 118, 236, 0.58)');
    } else {
      ringGrad.addColorStop(0, 'rgba(255, 248, 226, 0.98)');
      ringGrad.addColorStop(0.5, 'rgba(255, 210, 130, 0.84)');
      ringGrad.addColorStop(1, 'rgba(116, 188, 255, 0.52)');
    }
    ctx.strokeStyle = ringGrad;
    ctx.lineWidth = Math.max(1.2, r * 0.072);
    ctx.beginPath();
    ctx.arc(sunX, sunY, sunR, 0, Math.PI * 2);
    ctx.stroke();
    ctx.restore();

    // 3) Sculptural 3D obsidian lunar disc
    const moon = ctx.createRadialGradient(
      moonX - moonR * 0.28,
      moonY - moonR * 0.30,
      moonR * 0.08,
      moonX,
      moonY,
      moonR,
    );
    if (light) {
      moon.addColorStop(0, '#3a4254');
      moon.addColorStop(0.55, '#191e2b');
      moon.addColorStop(1, '#0b0e16');
    } else {
      moon.addColorStop(0, '#293142');
      moon.addColorStop(0.55, '#0b0e17');
      moon.addColorStop(1, '#030408');
    }
    ctx.fillStyle = moon;
    ctx.beginPath();
    ctx.arc(moonX, moonY, moonR, 0, Math.PI * 2);
    ctx.fill();

    ctx.strokeStyle = light ? 'rgba(255, 255, 255, 0.24)' : 'rgba(255, 244, 218, 0.22)';
    ctx.lineWidth = Math.max(0.6, r * 0.026);
    ctx.beginPath();
    ctx.arc(moonX, moonY, moonR, 0, Math.PI * 2);
    ctx.stroke();

    // 4) Diamond-ring lens kiss flare on the leading tangent
    const dx = sunX - moonX;
    const dy = sunY - moonY;
    const dist = Math.hypot(dx, dy) || 1;
    const kissX = sunX + (dx / dist) * sunR;
    const kissY = sunY + (dy / dist) * sunR;
    const flareR = Math.max(2.4, r * 0.24);
    const flare = ctx.createRadialGradient(kissX, kissY, 0, kissX, kissY, flareR);
    if (light) {
      flare.addColorStop(0, 'rgba(255, 255, 255, 0.98)');
      flare.addColorStop(0.35, 'rgba(130, 192, 255, 0.72)');
      flare.addColorStop(1, 'rgba(130, 192, 255, 0)');
    } else {
      flare.addColorStop(0, 'rgba(255, 253, 244, 0.98)');
      flare.addColorStop(0.35, 'rgba(255, 224, 152, 0.68)');
      flare.addColorStop(1, 'rgba(255, 200, 120, 0)');
    }
    ctx.fillStyle = flare;
    ctx.beginPath();
    ctx.arc(kissX, kissY, flareR, 0, Math.PI * 2);
    ctx.fill();
  } else if (effectiveProj === 'horizon') {
    // Serene glowing equatorial pearl horizon ribbon (0Hz calm, Dark Obsidian & Light Opal parity)
    ctx.save();
    ctx.translate(cx, cy);
    ctx.rotate(-0.10);

    const traceHorizon = () => {
      const steps = 32;
      ctx.beginPath();
      for (let i = 0; i <= steps; i++) {
        const u = (i / steps) * 2 - 1;
        const env = Math.cos(u * Math.PI * 0.5);
        const y = Math.sin(u * 2.5 - 0.5) * r * 0.044 * env;
        const x = u * r * 0.96;
        if (i === 0) ctx.moveTo(x, y);
        else ctx.lineTo(x, y);
      }
    };

    // 1) Soft atmospheric equatorial glow
    const glowGrad = ctx.createLinearGradient(-r * 0.96, 0, r * 0.96, 0);
    if (light) {
      glowGrad.addColorStop(0, 'rgba(56, 132, 242, 0)');
      glowGrad.addColorStop(0.24, 'rgba(56, 132, 242, 0.24)');
      glowGrad.addColorStop(0.5, 'rgba(42, 68, 136, 0.34)');
      glowGrad.addColorStop(0.76, 'rgba(148, 108, 226, 0.24)');
      glowGrad.addColorStop(1, 'rgba(148, 108, 226, 0)');
    } else {
      glowGrad.addColorStop(0, 'rgba(116, 198, 255, 0)');
      glowGrad.addColorStop(0.24, 'rgba(128, 204, 255, 0.34)');
      glowGrad.addColorStop(0.5, 'rgba(246, 250, 255, 0.52)');
      glowGrad.addColorStop(0.76, 'rgba(238, 204, 158, 0.36)');
      glowGrad.addColorStop(1, 'rgba(238, 204, 158, 0)');
    }
    ctx.lineCap = 'round';
    ctx.strokeStyle = glowGrad;
    ctx.lineWidth = Math.max(2.6, r * 0.28);
    traceHorizon();
    ctx.stroke();

    // 2) Luminous chromatic horizon ribbon
    const ribbonGrad = ctx.createLinearGradient(-r * 0.94, 0, r * 0.94, 0);
    if (light) {
      ribbonGrad.addColorStop(0, 'rgba(46, 166, 242, 0.20)');
      ribbonGrad.addColorStop(0.22, '#2f9cf0');
      ribbonGrad.addColorStop(0.5, '#253969');
      ribbonGrad.addColorStop(0.78, '#7b5ee0');
      ribbonGrad.addColorStop(1, 'rgba(214, 114, 174, 0.20)');
    } else {
      ribbonGrad.addColorStop(0, 'rgba(92, 200, 255, 0.22)');
      ribbonGrad.addColorStop(0.24, '#7fd4ff');
      ribbonGrad.addColorStop(0.5, '#f5f9ff');
      ribbonGrad.addColorStop(0.76, '#f0cc9c');
      ribbonGrad.addColorStop(1, 'rgba(110, 154, 255, 0.22)');
    }
    ctx.strokeStyle = ribbonGrad;
    ctx.lineWidth = Math.max(1.4, r * 0.115);
    traceHorizon();
    ctx.stroke();

    // 3) Crisp pearl specular spine
    const spineGrad = ctx.createLinearGradient(-r * 0.88, 0, r * 0.88, 0);
    spineGrad.addColorStop(0, 'rgba(255, 255, 255, 0)');
    spineGrad.addColorStop(0.25, light ? 'rgba(244, 248, 255, 0.55)' : 'rgba(255, 255, 255, 0.72)');
    spineGrad.addColorStop(0.5, light ? 'rgba(255, 255, 255, 0.88)' : 'rgba(255, 255, 255, 0.96)');
    spineGrad.addColorStop(0.75, light ? 'rgba(244, 248, 255, 0.55)' : 'rgba(255, 255, 255, 0.72)');
    spineGrad.addColorStop(1, 'rgba(255, 255, 255, 0)');
    ctx.strokeStyle = spineGrad;
    ctx.lineWidth = Math.max(0.75, r * 0.044);
    traceHorizon();
    ctx.stroke();

    ctx.restore();
  } else if (effectiveProj === 'eureka') {
    // Clean Sculpted 3D Liquid-Glass Lightbulb (`Eureka` — iconic bulb + glowing filament + soft warm aura, zero busy rays)
    const pulse = 0.5 + 0.5 * Math.sin(tEff * 3.4);
    const by = cy - r * 0.16;
    const br = r * 0.36;

    // Smooth sunlit-gold radiant aura glowing gently from inside the bulb
    const glow = ctx.createRadialGradient(cx, by, br * 0.08, cx, by, r * 0.80);
    if (light) {
      glow.addColorStop(0, `rgba(255, 214, 72, ${(0.72 + 0.10 * pulse).toFixed(3)})`);
      glow.addColorStop(0.55, 'rgba(245, 168, 36, 0.22)');
      glow.addColorStop(1, 'rgba(245, 168, 36, 0)');
    } else {
      glow.addColorStop(0, `rgba(255, 240, 178, ${(0.88 + 0.08 * pulse).toFixed(3)})`);
      glow.addColorStop(0.48, 'rgba(255, 192, 56, 0.42)');
      glow.addColorStop(1, 'rgba(255, 168, 24, 0)');
    }
    ctx.fillStyle = glow;
    ctx.beginPath();
    ctx.arc(cx, by, r * 0.80, 0, Math.PI * 2);
    ctx.fill();

    // Clean teardrop glass bulb outline
    ctx.save();
    ctx.lineCap = 'round';
    ctx.lineJoin = 'round';
    ctx.strokeStyle = light ? '#cf7e0c' : '#fff6d6';
    ctx.lineWidth = Math.max(1.4, r * 0.072);
    ctx.beginPath();
    ctx.arc(cx, by, br, Math.PI * 0.76, Math.PI * 0.24, false);
    ctx.quadraticCurveTo(cx + br * 0.56, by + br * 1.16, cx + br * 0.44, by + br * 1.54);
    ctx.lineTo(cx - br * 0.44, by + br * 1.54);
    ctx.quadraticCurveTo(cx - br * 0.56, by + br * 1.16, cx - Math.cos(Math.PI * 0.24) * br, by + Math.sin(Math.PI * 0.24) * br);
    ctx.stroke();

    // Glowing V-stem & M-coil filament inside the bulb
    ctx.strokeStyle = light ? '#ffffff' : '#fffdf0';
    ctx.lineWidth = Math.max(1.0, r * 0.050);
    ctx.beginPath();
    ctx.moveTo(cx - br * 0.16, by + br * 1.18);
    ctx.lineTo(cx - br * 0.34, by + br * 0.14);
    ctx.lineTo(cx - br * 0.15, by - br * 0.14);
    ctx.lineTo(cx, by + br * 0.08);
    ctx.lineTo(cx + br * 0.15, by - br * 0.14);
    ctx.lineTo(cx + br * 0.34, by + br * 0.14);
    ctx.lineTo(cx + br * 0.16, by + br * 1.18);
    ctx.stroke();

    // Sleek screw-base lines beneath a clean negative-space gap
    ctx.strokeStyle = light ? '#b86c0a' : '#ffcf66';
    ctx.lineWidth = Math.max(1.2, r * 0.058);
    ctx.beginPath();
    ctx.moveTo(cx - br * 0.36, by + br * 1.84);
    ctx.lineTo(cx + br * 0.36, by + br * 1.84);
    ctx.moveTo(cx - br * 0.24, by + br * 2.10);
    ctx.lineTo(cx + br * 0.24, by + br * 2.10);
    ctx.stroke();
    ctx.restore();
  } else if (effectiveProj === 'raindrop') {
    const drawRipple = (phase: number, ox: number, oy: number) => {
      const ph = (((tEff * 0.42 + phase) % 1) + 1) % 1;
      const life = Math.sin(ph * Math.PI);
      const rr = r * (0.12 + 0.70 * Math.pow(ph, 0.82));
      const rx = cx + ox * r;
      const ry = cy + oy * r;
      const grad = ctx.createRadialGradient(
        rx,
        ry,
        Math.max(0.5, rr - r * 0.14),
        rx,
        ry,
        rr + r * 0.14,
      );
      if (light) {
        grad.addColorStop(0, 'rgba(46, 190, 248, 0)');
        grad.addColorStop(0.5, `rgba(74, 134, 248, ${(0.84 * life).toFixed(3)})`);
        grad.addColorStop(1, 'rgba(182, 114, 244, 0)');
      } else {
        grad.addColorStop(0, 'rgba(54, 221, 255, 0)');
        grad.addColorStop(0.5, `rgba(210, 244, 255, ${(0.90 * life).toFixed(3)})`);
        grad.addColorStop(1, 'rgba(93, 124, 255, 0)');
      }
      ctx.save();
      ctx.strokeStyle = grad;
      ctx.lineWidth = Math.max(1.5, r * (0.09 + 0.05 * ph));
      ctx.beginPath();
      ctx.arc(rx, ry, rr, 0, Math.PI * 2);
      ctx.stroke();
      ctx.restore();
    };
    drawRipple(0.28, -0.14, 0.10);
    drawRipple(0.78, 0.14, -0.10);
  } else {
    const amp = r * (effectiveProj === 'listening' ? 0.24 : 0.17);
    const freq = effectiveProj === 'helix' ? 4.2 : effectiveProj === 'listening' ? 3.2 : 2.1;
    const grad = ctx.createLinearGradient(cx - r, cy, cx + r, cy);
    if (light) {
      grad.addColorStop(0, '#2ebef8');
      grad.addColorStop(0.35, '#5478f7');
      grad.addColorStop(0.7, '#a865f4');
      grad.addColorStop(1, '#f26eb8');
    } else {
      grad.addColorStop(0, '#36ddff');
      grad.addColorStop(0.45, '#e8f6ff');
      grad.addColorStop(0.8, '#ffaf5c');
      grad.addColorStop(1, '#5d7cff');
    }
    const drawWave = (phaseOffset: number, alpha: number, width: number) => {
      ctx.save();
      ctx.strokeStyle = grad;
      ctx.globalAlpha = alpha;
      ctx.lineWidth = width;
      ctx.lineCap = 'round';
      ctx.beginPath();
      const steps = 28;
      for (let i = 0; i <= steps; i++) {
        const u = (i / steps) * 2 - 1;
        const env = Math.cos(u * Math.PI * 0.5);
        const y = cy + Math.sin(u * freq - tEff * 2.1 + phaseOffset) * amp * env;
        const x = cx + u * r * 0.94;
        if (i === 0) ctx.moveTo(x, y);
        else ctx.lineTo(x, y);
      }
      ctx.stroke();
      ctx.restore();
    };
    drawWave(0, 0.92, Math.max(1.5, r * 0.14));
    drawWave(Math.PI, 0.55, Math.max(1.0, r * 0.08));
  }

  // 3. Upper specular dome & Fresnel rim
  const dome = ctx.createRadialGradient(
    cx - r * 0.28,
    cy - r * 0.58,
    r * 0.04,
    cx - r * 0.22,
    cy - r * 0.42,
    r * 0.52,
  );
  dome.addColorStop(0, light ? vesselPal.lightDome : vesselPal.darkDome);
  dome.addColorStop(1, 'rgba(255,255,255,0)');
  ctx.fillStyle = dome;
  ctx.fillRect(0, 0, size, size);

  ctx.restore();

  ctx.strokeStyle = light ? vesselPal.lightRim : vesselPal.darkRim;
  ctx.lineWidth = Math.max(0.75, size * 0.025);
  ctx.beginPath();
  ctx.arc(cx, cy, r, 0, Math.PI * 2);
  ctx.stroke();
}

export function LivingOrb(props: LivingOrbProps) {
  let canvas: HTMLCanvasElement | undefined;
  const activeEyeColor = fromStore(eyeColorStore);
  const activeVesselFinish = fromStore(vesselFinishStore);
  const activeExpressivity = fromStore(expressivityStore);
  const orbIdleStyle = fromStore(orbIdleStyleStore);

  const resolvedFinish = () => props.vesselFinish ?? activeVesselFinish();
  const resolvedExpressivity = () => props.expressivity ?? activeExpressivity();
  const resolvedIdleStyle = () => props.idleStyle ?? orbIdleStyle();
  const resolvedSwatch = () =>
    COMPANION_VESSEL_FINISHES.find((f) => f.id === resolvedFinish())?.swatch ?? '#2e3038';

  createEffect(
    () => {
      const projection = props.projection;
      const restingIdle = Boolean(props.restingIdle);
      // Subscribe to `resolvedIdleStyle()` ONLY while truly resting idle so explicit SSE `calm`
      // presence projections and active animations are never overridden.
      const idleStyle: OrbIdleStyle = restingIdle ? resolvedIdleStyle() : 'eyes';
      const usesEyeColor =
        (!restingIdle && projection === 'eyes') || (restingIdle && idleStyle === 'eyes');
      return {
        projection,
        restingIdle,
        emote: props.emote ?? 'curious',
        progress: props.progress,
        size: props.size ?? 22,
        eyeColor: usesEyeColor ? activeEyeColor() : ('glacier' as CompanionEyeColor),
        vesselFinish: resolvedFinish(),
        expressivity: resolvedExpressivity(),
        idleStyle,
      };
    },
    (cfg) => {
      const el = canvas;
      if (!el) return;
      const ctx = el.getContext('2d');
      if (!ctx) return;

      let rafId = 0;
      let startedAt = performance.now();
      let dpr = 1;

      const stopLoop = () => {
        if (rafId) {
          cancelAnimationFrame(rafId);
          rafId = 0;
        }
      };

      const syncBackingSize = () => {
        dpr = Math.min(2, typeof devicePixelRatio === 'number' && devicePixelRatio > 0 ? devicePixelRatio : 1);
        const px = Math.max(1, Math.round(cfg.size * dpr));
        if (el.width !== px || el.height !== px) {
          el.width = px;
          el.height = px;
        }
      };

      const renderAt = (sec: number) => {
        syncBackingSize();
        ctx.save();
        ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
        drawLivingOrbFrame(
          ctx,
          cfg.size,
          sec,
          cfg.projection,
          cfg.emote,
          cfg.progress,
          isLightTheme(),
          cfg.eyeColor,
          cfg.vesselFinish,
          cfg.expressivity,
          cfg.idleStyle,
          cfg.restingIdle,
        );
        ctx.restore();
      };

      const syncMotion = () => {
        stopLoop();
        const wantsAnim =
          !prefersReducedMotion() && isAnimatedProjection(cfg.projection, cfg.emote, cfg.progress);
        if (!wantsAnim) {
          renderAt(0.6);
          return;
        }
        if (typeof document !== 'undefined' && document.hidden) {
          renderAt(0.6);
          return;
        }
        startedAt = performance.now();
        const tick = (now: number) => {
          if (typeof document !== 'undefined' && document.hidden) {
            rafId = 0;
            return;
          }
          renderAt((now - startedAt) * 0.001);
          rafId = requestAnimationFrame(tick);
        };
        rafId = requestAnimationFrame(tick);
      };

      syncMotion();

      const onVis = () => {
        if (typeof document !== 'undefined' && !document.hidden) {
          syncMotion();
        } else {
          stopLoop();
        }
      };
      const onEnvChange = () => syncMotion();

      document.addEventListener('visibilitychange', onVis);
      window.addEventListener('resize', onEnvChange);

      const themeObserver =
        typeof MutationObserver === 'function'
          ? new MutationObserver(() => syncMotion())
          : undefined;
      themeObserver?.observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] });

      const schemeMq = typeof matchMedia === 'function' ? matchMedia('(prefers-color-scheme: light)') : undefined;
      const motionMq = typeof matchMedia === 'function' ? matchMedia('(prefers-reduced-motion: reduce)') : undefined;
      schemeMq?.addEventListener('change', onEnvChange);
      motionMq?.addEventListener('change', onEnvChange);

      // Rearming resolution media query so static orbs immediately rescale on standalone DPR changes
      let dprMq: MediaQueryList | undefined;
      const onDprChange = () => {
        rearmDprListener();
        syncMotion();
      };
      const rearmDprListener = () => {
        dprMq?.removeEventListener('change', onDprChange);
        dprMq = undefined;
        if (typeof matchMedia === 'function' && typeof devicePixelRatio === 'number' && devicePixelRatio > 0) {
          dprMq = matchMedia(`(resolution: ${devicePixelRatio}dppx)`);
          dprMq.addEventListener('change', onDprChange);
        }
      };
      rearmDprListener();

      return () => {
        stopLoop();
        document.removeEventListener('visibilitychange', onVis);
        window.removeEventListener('resize', onEnvChange);
        themeObserver?.disconnect();
        schemeMq?.removeEventListener('change', onEnvChange);
        motionMq?.removeEventListener('change', onEnvChange);
        dprMq?.removeEventListener('change', onDprChange);
      };
    },
  );

  const pxSize = () => `${props.size ?? 22}px`;

  return (
    <canvas
      ref={(el) => {
        canvas = el;
      }}
      data-vessel-finish={resolvedFinish()}
      data-expressivity={resolvedExpressivity()}
      data-idle-style={resolvedIdleStyle()}
      class={[
        'living-orb-canvas',
        `orb-vessel-${resolvedFinish()}`,
        `orb-idle-${resolvedIdleStyle()}`,
        {
          'orb-expressivity-quiet': resolvedExpressivity() === 'quiet',
          'orb-expressivity-balanced': resolvedExpressivity() === 'balanced',
          'orb-expressivity-playful': resolvedExpressivity() === 'playful',
        },
        props.class,
      ]}
      style={{
        width: pxSize(),
        height: pxSize(),
        display: 'block',
        'flex-shrink': '0',
        '--orb-vessel-swatch': resolvedSwatch(),
      }}
      aria-hidden="true"
    />
  );
}
