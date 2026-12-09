// Real-Time WebGL GLSL Sky Smoke Shader Overlay.
//
// Renders true unclipped mathematical Gaussian outer Smoke bloom, smooth coordinate-aligned
// gradient light diffusion, subtle optical glass micro-grain, and razor-fine SDF Fresnel rims
// directly behind Superspace's floating Immersive Mode cards & borderless typing ribbon.
//
// Performance & craft invariants:
// - Single full-viewport transparent WebGL canvas (`pointer-events: none`), capped at DPR 2.
// - Smoothly lerps measured DOM shape rects (cards + bar) so resizing/unstacking glides like silk.
// - Automatically pauses continuous RAF when `prefers-reduced-motion` is enabled or shapes settle
//   to conserve battery; wakes instantly on ResizeObserver / MutationObserver / pointer activity.

import { createEffect, onSettled } from 'solid-js';
import type { SkyPalette } from './skyPalette.ts';

const VERT_SRC = `
attribute vec2 aPos;
void main() {
  gl_Position = vec4(aPos, 0.0, 1.0);
}
`;

// Exact rounded-box SDF + dual-stage unclipped Gaussian Smoke bloom + optical grain.
// Supports up to 3 simultaneous shapes (front card, back card, borderless bottom ribbon).
// uShapes[i] = vec4(centerX, centerY, halfW, halfH) in CSS pixels (origin top-left)
// uParams[i] = vec4(radius, bloomSigma, fillAlpha, bloomStrength)
const FRAG_SRC = `
precision highp float;

uniform vec2 uRes;
uniform float uTime;
uniform float uLight;
uniform vec3 uColorA;
uniform vec3 uColorB;
uniform vec4 uShapes[3];
uniform vec4 uParams[3];

float sdRoundBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + vec2(r);
  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

float hash12(vec2 p) {
  vec3 p3 = fract(vec3(p.xyx) * 0.1031);
  p3 += dot(p3, p3.yzx + 33.33);
  return fract((p3.x + p3.y) * p3.z);
}

void main() {
  // CSS pixel coordinates with top-left origin so DOM rects map 1:1.
  vec2 px = vec2(gl_FragCoord.x, uRes.y - gl_FragCoord.y);
  vec2 uv = px / max(uRes, vec2(1.0));

  // Slow diagonal smoke gradient across viewport space (mirrors Sky's coordinate-aligned wallpaper blend).
  float drift = sin(uTime * 0.35 + uv.x * 2.2 - uv.y * 1.4) * 0.08;
  float gradT = clamp(uv.x * 0.72 + uv.y * 0.28 + drift, 0.0, 1.0);
  vec3 smokeCol = mix(uColorA, uColorB, gradT);

  // Calm frosted tint (restrained Apple glass, zero neon bloom).
  vec3 bloomTint = mix(smokeCol * 0.95, mix(smokeCol, vec3(0.95), 0.28), uLight);
  vec3 glassTint = mix(smokeCol * 0.42 + vec3(0.04), mix(smokeCol, vec3(1.0), 0.58), uLight);

  vec3 accumRGB = vec3(0.0);
  float accumA = 0.0;

  // Fine tactile frost grain (subtle, never noisy).
  float grain = (hash12(floor(gl_FragCoord.xy)) - 0.5) * 0.032;

  for (int i = 0; i < 3; i++) {
    vec4 sh = uShapes[i];
    vec4 pm = uParams[i];
    float strength = pm.w;
    if (strength <= 0.001 || sh.z <= 1.0 || sh.w <= 1.0) continue;

    float d = sdRoundBox(px - sh.xy, sh.zw, pm.x);
    float sigma = max(pm.y, 6.0);

    // 1. Restrained unclipped mathematical Gaussian Smoke bloom (subtle halo, zero neon glare).
    float dPos = max(d, 0.0);
    float coreGlow = exp(-(dPos * dPos) / (2.0 * sigma * sigma));
    float wideSmoke = exp(-dPos / (sigma * 1.3)) * 0.22;
    float halo = (coreGlow * 0.56 + wideSmoke) * strength;

    // 2. Inside card tint + subtle optical grain + top-edge Fresnel specular sheen.
    float inside = smoothstep(1.2, -1.2, d);
    float fillA = inside * pm.z * strength;

    // Fine 1px specular rim hugging the exact SDF boundary (only for boxed cards, not borderless ribbon).
    float isCard = step(0.05, pm.z);
    float rim = exp(-abs(d) * 1.45) * isCard * strength;
    float topBias = clamp(1.0 - ((px.y - (sh.y - sh.w)) / max(sh.w * 2.0, 1.0)), 0.0, 1.0);
    float rimIntensity = rim * (0.1 + 0.16 * topBias);

    // Composite halo + card wash + specular rim in premultiplied alpha space.
    float outHaloA = halo * (1.0 - inside * 0.72) * mix(0.24, 0.17, uLight);
    vec3 outCol = bloomTint * outHaloA
                + (glassTint + vec3(grain)) * fillA
                + vec3(1.0) * rimIntensity;
    float outA = clamp(outHaloA + fillA + rimIntensity * 0.65, 0.0, 1.0);

    // Screen-like soft accumulation across shapes without harsh double-darkening.
    accumRGB += outCol * (1.0 - accumA * 0.45);
    accumA = clamp(accumA + outA * (1.0 - accumA * 0.55), 0.0, 1.0);
  }

  if (accumA <= 0.001) discard;
  gl_FragColor = vec4(min(accumRGB, vec3(accumA)), accumA);
}
`;

interface ShapeTarget {
  cx: number;
  cy: number;
  hw: number;
  hh: number;
  radius: number;
  sigma: number;
  fillAlpha: number;
  strength: number;
}

const EMPTY_SHAPE: ShapeTarget = {
  cx: 0,
  cy: 0,
  hw: 0,
  hh: 0,
  radius: 16,
  sigma: 22,
  fillAlpha: 0,
  strength: 0,
};

function compileShader(gl: WebGLRenderingContext, type: number, src: string): WebGLShader | null {
  const sh = gl.createShader(type);
  if (!sh) return null;
  gl.shaderSource(sh, src);
  gl.compileShader(sh);
  if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
    gl.deleteShader(sh);
    return null;
  }
  return sh;
}

function isLightThemeActive(): boolean {
  const attr = document.documentElement.dataset.theme;
  if (attr === 'light') return true;
  if (attr === 'dark') return false;
  return typeof matchMedia === 'function' && matchMedia('(prefers-color-scheme: light)').matches;
}

export function SkySmokeCanvas(props: { palette: SkyPalette; quiet: boolean }) {
  let canvasEl: HTMLCanvasElement | undefined;
  let latestPalette: SkyPalette = {
    a: [0.46, 0.48, 0.52],
    b: [0.42, 0.44, 0.48],
    hasChromatic: false,
    surfaceTone: 'dark',
  };
  let latestQuiet = false;
  let triggerDraw: (() => void) | undefined;

  createEffect(
    () => ({ pal: props.palette, q: props.quiet }),
    ({ pal, q }) => {
      latestPalette = pal;
      latestQuiet = q;
      triggerDraw?.();
    },
  );

  onSettled(() => {
    const canvas = canvasEl;
    const host = canvas?.parentElement;
    if (!canvas || !host) return;

    const gl = canvas.getContext('webgl', {
      alpha: true,
      antialias: false,
      depth: false,
      stencil: false,
      premultipliedAlpha: true,
      powerPreference: 'low-power',
    });
    if (!gl) return;

    const vs = compileShader(gl, gl.VERTEX_SHADER, VERT_SRC);
    const fs = compileShader(gl, gl.FRAGMENT_SHADER, FRAG_SRC);
    if (!vs || !fs) return;

    const prog = gl.createProgram();
    if (!prog) return;
    gl.attachShader(prog, vs);
    gl.attachShader(prog, fs);
    gl.linkProgram(prog);
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
      gl.deleteProgram(prog);
      return;
    }

    const buf = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, buf);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), gl.STATIC_DRAW);

    const aPos = gl.getAttribLocation(prog, 'aPos');
    const uRes = gl.getUniformLocation(prog, 'uRes');
    const uTime = gl.getUniformLocation(prog, 'uTime');
    const uLight = gl.getUniformLocation(prog, 'uLight');
    const uColorA = gl.getUniformLocation(prog, 'uColorA');
    const uColorB = gl.getUniformLocation(prog, 'uColorB');
    const uShapes = gl.getUniformLocation(prog, 'uShapes');
    const uParams = gl.getUniformLocation(prog, 'uParams');

    const reducedMotion =
      typeof matchMedia === 'function' && matchMedia('(prefers-reduced-motion: reduce)').matches;

    let disposed = false;
    let rafId = 0;
    let widthCss = 0;
    let heightCss = 0;
    let dpr = 1;
    const startTs = performance.now();

    const current: ShapeTarget[] = [{ ...EMPTY_SHAPE }, { ...EMPTY_SHAPE }, { ...EMPTY_SHAPE }];
    const targets: ShapeTarget[] = [{ ...EMPTY_SHAPE }, { ...EMPTY_SHAPE }, { ...EMPTY_SHAPE }];
    const shapeBuf = new Float32Array(12);
    const paramBuf = new Float32Array(12);

    const syncCanvasSize = () => {
      const rect = host.getBoundingClientRect();
      widthCss = Math.max(1, Math.round(rect.width));
      heightCss = Math.max(1, Math.round(rect.height));
      dpr = Math.min(window.devicePixelRatio || 1, 2);
      const pw = Math.round(widthCss * dpr);
      const ph = Math.round(heightCss * dpr);
      if (canvas.width !== pw || canvas.height !== ph) {
        canvas.width = pw;
        canvas.height = ph;
        gl.viewport(0, 0, pw, ph);
      }
    };

    const measureTargets = () => {
      const hostRect = host.getBoundingClientRect();
      const quietScale = latestQuiet ? 0.35 : 1.0;
      const chromaticScale = latestPalette.hasChromatic ? 1.0 : 0.42;

      // Slot 0: Front active card OR History card
      const frontCard = host.querySelector<HTMLElement>('.sky-deck-front .sky-card, .sky-card-history');
      if (frontCard) {
        const r = frontCard.getBoundingClientRect();
        if (r.width > 8 && r.height > 8) {
          targets[0] = {
            cx: r.left - hostRect.left + r.width * 0.5,
            cy: r.top - hostRect.top + r.height * 0.5,
            hw: r.width * 0.5,
            hh: r.height * 0.5,
            radius: 16,
            sigma: 20,
            fillAlpha: latestPalette.hasChromatic ? 0.1 : 0.04,
            strength: 1.0 * chromaticScale,
          };
        } else {
          targets[0] = { ...EMPTY_SHAPE };
        }
      } else {
        targets[0] = { ...EMPTY_SHAPE };
      }

      // Slot 1: Fanned back card (or subtle peek behind front card)
      const backCard = host.querySelector<HTMLElement>('.sky-deck-back .sky-card');
      if (backCard) {
        const r = backCard.getBoundingClientRect();
        const fanned = Boolean(backCard.closest('.sky-deck-back.is-fanned'));
        if (r.width > 8 && r.height > 8) {
          targets[1] = {
            cx: r.left - hostRect.left + r.width * 0.5,
            cy: r.top - hostRect.top + r.height * 0.5,
            hw: r.width * 0.5,
            hh: r.height * 0.5,
            radius: 16,
            sigma: fanned ? 18 : 13,
            fillAlpha: (fanned ? 0.09 : 0.05) * chromaticScale,
            strength: (fanned ? 0.82 : 0.32) * chromaticScale,
          };
        } else {
          targets[1] = { ...EMPTY_SHAPE };
        }
      } else {
        targets[1] = { ...EMPTY_SHAPE };
      }

      // Slot 2: Borderless bottom Sky typing/action ribbon (fillAlpha = 0 -> pure outer Smoke light!)
      const bar = host.querySelector<HTMLElement>('.sky-bar');
      if (bar) {
        const r = bar.getBoundingClientRect();
        const typing = bar.classList.contains('is-typing');
        if (r.width > 8 && r.height > 8) {
          targets[2] = {
            cx: r.left - hostRect.left + r.width * 0.5,
            cy: r.top - hostRect.top + r.height * 0.5,
            hw: Math.max(20, r.width * 0.46),
            hh: Math.max(8, r.height * 0.36),
            radius: Math.min(r.height * 0.5, 16),
            sigma: typing ? 18 : 13,
            fillAlpha: 0.0,
            strength: (typing ? 0.68 : 0.3) * quietScale * chromaticScale,
          };
        } else {
          targets[2] = { ...EMPTY_SHAPE };
        }
      } else {
        targets[2] = { ...EMPTY_SHAPE };
      }
    };

    const lerp = (a: number, b: number, t: number) => a + (b - a) * t;

    const draw = (nowTs: number) => {
      rafId = 0;
      if (disposed || !canvas.isConnected) return;

      syncCanvasSize();
      measureTargets();

      let needsMore = false;
      const smooth = reducedMotion ? 1.0 : 0.24;

      for (let i = 0; i < 3; i++) {
        const c = current[i]!;
        const t = targets[i]!;
        if (c.strength <= 0.005 && t.strength > 0.01) {
          // Snap geometry cleanly on first appear so bloom doesn't fly in from (0,0).
          c.cx = t.cx;
          c.cy = t.cy;
          c.hw = t.hw;
          c.hh = t.hh;
          c.radius = t.radius;
          c.sigma = t.sigma;
          c.fillAlpha = t.fillAlpha;
          c.strength = lerp(c.strength, t.strength, smooth);
        } else {
          c.cx = lerp(c.cx, t.cx, smooth);
          c.cy = lerp(c.cy, t.cy, smooth);
          c.hw = lerp(c.hw, t.hw, smooth);
          c.hh = lerp(c.hh, t.hh, smooth);
          c.radius = lerp(c.radius, t.radius, smooth);
          c.sigma = lerp(c.sigma, t.sigma, smooth);
          c.fillAlpha = lerp(c.fillAlpha, t.fillAlpha, smooth);
          c.strength = lerp(c.strength, t.strength, smooth);
        }

        if (
          Math.abs(c.cx - t.cx) > 0.4 ||
          Math.abs(c.cy - t.cy) > 0.4 ||
          Math.abs(c.hw - t.hw) > 0.4 ||
          Math.abs(c.hh - t.hh) > 0.4 ||
          Math.abs(c.strength - t.strength) > 0.008
        ) {
          needsMore = true;
        }

        const o = i * 4;
        shapeBuf[o] = c.cx * dpr;
        shapeBuf[o + 1] = c.cy * dpr;
        shapeBuf[o + 2] = c.hw * dpr;
        shapeBuf[o + 3] = c.hh * dpr;

        paramBuf[o] = c.radius * dpr;
        paramBuf[o + 1] = c.sigma * dpr;
        paramBuf[o + 2] = c.fillAlpha;
        paramBuf[o + 3] = c.strength;
      }

      const pal = latestPalette;
      const light = isLightThemeActive() ? 1.0 : 0.0;
      const elapsedSec = reducedMotion ? 0 : (nowTs - startTs) * 0.001;

      gl.clearColor(0, 0, 0, 0);
      gl.clear(gl.COLOR_BUFFER_BIT);
      gl.useProgram(prog);
      gl.bindBuffer(gl.ARRAY_BUFFER, buf);
      gl.enableVertexAttribArray(aPos);
      gl.vertexAttribPointer(aPos, 2, gl.FLOAT, false, 0, 0);

      gl.uniform2f(uRes, canvas.width, canvas.height);
      gl.uniform1f(uTime, elapsedSec);
      gl.uniform1f(uLight, light);
      gl.uniform3f(uColorA, pal.a[0], pal.a[1], pal.a[2]);
      gl.uniform3f(uColorB, pal.b[0], pal.b[1], pal.b[2]);
      gl.uniform4fv(uShapes, shapeBuf);
      gl.uniform4fv(uParams, paramBuf);

      gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);

      if (needsMore && !disposed) {
        rafId = requestAnimationFrame(draw);
      }
    };

    const schedule = () => {
      if (disposed || rafId !== 0) return;
      rafId = requestAnimationFrame(draw);
    };
    triggerDraw = schedule;

    const ro = new ResizeObserver(schedule);
    ro.observe(host);

    const mo = new MutationObserver((records) => {
      for (let i = 0; i < records.length; i++) {
        if (records[i]!.target !== canvas) {
          schedule();
          return;
        }
      }
    });
    mo.observe(host, {
      childList: true,
      subtree: true,
      attributes: true,
      attributeFilter: ['class', 'style'],
    });

    window.addEventListener('resize', schedule, { passive: true });
    schedule();
    const settleTimer = setTimeout(schedule, 220);

    return () => {
      disposed = true;
      triggerDraw = undefined;
      clearTimeout(settleTimer);
      if (rafId !== 0) cancelAnimationFrame(rafId);
      ro.disconnect();
      mo.disconnect();
      window.removeEventListener('resize', schedule);
      gl.deleteBuffer(buf);
      gl.deleteProgram(prog);
      gl.deleteShader(vs);
      gl.deleteShader(fs);
    };
  });

  return <canvas ref={(el) => (canvasEl = el)} class="sky-smoke-canvas" aria-hidden="true" />;
}
