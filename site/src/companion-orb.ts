import { renderCompanionOrb2D, type Orb2DParams } from './companion-orb-2d';
import type { DesktopWebGLOrbRenderer } from './companion-orb-webgl';

interface ProjectionMeta {
  name: string;
  sub: string;
  cap: string;
  amber?: boolean;
}

interface EmoteMeta {
  id: number; // Shader uniform uEmoteA / uEmoteB ID
  name: string;
  cap: string;
  yaw: number;
  pitch: number;
  roll: number;
}

interface EyeColorMeta {
  id: string;
  name: string;
  swatch: string;
}

const PROJECTIONS: ProjectionMeta[] = [
  {
    name: 'Calm',
    sub: 'Quiet moonlight horizon, settled and waiting for your cue.',
    cap: 'Ask Superspace…',
  },
  {
    name: 'Listening',
    sub: 'Equatorial acoustic lens that ripples live to your voice and cadence.',
    cap: 'Listening to voice…',
  },
  {
    name: 'Ferrofluid',
    sub: 'Sculptural 3D ferrofluid pearl for deep inward synthesis.',
    cap: 'Deep ferrofluid synthesis…',
  },
  {
    name: 'Exploring',
    sub: 'Volumetric satin light silk while searching code, docs, and open directions.',
    cap: 'Exploring codebase & prior art…',
  },
  {
    name: 'Orchestrating',
    sub: 'Tilted 3D depth-of-field planes as multiple models and subagents work in concert.',
    cap: 'Orchestrating 3 agents…',
  },
  {
    name: 'Converging',
    sub: 'Folded sunlight caustics cross-checking proof into a clear answer.',
    cap: 'Verifying diff & tests…',
  },
  {
    name: 'Needs you',
    sub: 'Molten amber heartbeat beacon when a decision or approval is ready.',
    cap: 'Decision ready for review',
    amber: true,
  },
  {
    name: 'Eyes',
    sub: 'Luminous liquid-glass presence that tracks your cursor, blinks, and expresses emotes.',
    cap: 'Watching & ready',
  },
  {
    name: 'Progress',
    sub: 'Liquid-glass radial horizon ring tracking long builds, tests, and /goal runs.',
    cap: 'Building release bundle…',
  },
  {
    name: 'Eclipse',
    sub: 'Obsidian moon and diamond-ring corona for quiet sculptural focus.',
    cap: 'Quiet focus mode',
  },
  {
    name: 'Raindrop',
    sub: 'Acoustic crystal surface interference with gentle expanding caustics.',
    cap: 'Ambient presence',
  },
  {
    name: 'Helix',
    sub: 'Twin braided 3D depth-of-field strands during cross-model synthesis.',
    cap: 'Synthesizing 3 models…',
  },
  {
    name: 'Eureka',
    sub: 'Sculpted glowing glass lightbulb at the instant everything clicks into place.',
    cap: 'Aha! Just spotted why.',
  },
];

// Explicit shader emote IDs (11 = retired Proud, skipped cleanly)
const EMOTES: EmoteMeta[] = [
  { id: 0, name: 'Curious', cap: 'Curious & watching', yaw: 0.0, pitch: 0.03, roll: 0.04 },
  { id: 1, name: 'Happy', cap: 'Task complete!', yaw: 0.0, pitch: 0.1, roll: -0.06 },
  { id: 2, name: 'Wink', cap: 'Got it covered', yaw: -0.14, pitch: 0.05, roll: 0.16 },
  { id: 3, name: 'Skeptical', cap: 'Double-checking that…', yaw: 0.24, pitch: 0.12, roll: -0.14 },
  { id: 4, name: 'Thinking', cap: 'Pondering the best approach…', yaw: 0.18, pitch: 0.15, roll: 0.1 },
  { id: 5, name: 'Amazed', cap: 'Found something great!', yaw: 0.0, pitch: 0.08, roll: 0.0 },
  { id: 6, name: 'Sleepy', cap: 'Resting quietly…', yaw: -0.06, pitch: -0.18, roll: 0.09 },
  { id: 7, name: 'Love', cap: 'Appreciate you!', yaw: 0.0, pitch: 0.08, roll: -0.05 },
  { id: 8, name: 'Dizzy', cap: 'Whoa, spinning!', yaw: 0.0, pitch: 0.02, roll: 0.0 },
  { id: 9, name: 'Confused', cap: 'Wait… huh?', yaw: 0.22, pitch: 0.1, roll: 0.2 },
  { id: 10, name: 'Joyful', cap: 'All tests green!', yaw: 0.0, pitch: 0.12, roll: 0.0 },
  { id: 12, name: 'Surprised', cap: 'Whoa, plot twist!', yaw: 0.0, pitch: 0.16, roll: 0.0 },
];

const EYE_COLORS: EyeColorMeta[] = [
  { id: 'glacier', name: 'Glacier', swatch: '#52c7fa' },
  { id: 'emerald', name: 'Emerald', swatch: '#33d69e' },
  { id: 'violet', name: 'Violet', swatch: '#9e75fa' },
  { id: 'rose', name: 'Rose', swatch: '#f57aa8' },
  { id: 'amber', name: 'Amber', swatch: '#f5b33d' },
  { id: 'cobalt', name: 'Cobalt', swatch: '#478afa' },
  { id: 'frost', name: 'Frost', swatch: '#ccd9eb' },
];

const FORMANTS = [
  [0.92, 0.96, 0.45, 0.0, 0.9, 0.65, 1.0, 0.35, 0.0, 0.0, 0.85, 0.92, 0.55, 0.0],
  [0.75, 1.0, 0.68, 0.0, 0.82, 0.94, 0.88, 0.5, 0.0, 0.0, 0.96, 0.8, 0.72, 0.0],
  [0.88, 0.65, 0.92, 0.0, 1.0, 0.72, 0.76, 0.62, 0.0, 0.0, 0.78, 1.0, 0.48, 0.0],
  [0.64, 0.85, 0.54, 0.0, 0.78, 0.88, 0.94, 0.38, 0.0, 0.0, 0.9, 0.84, 0.6, 0.0],
];

const JOURNEY_SEQ = [7, 1, 2, 3, 4, 11, 12, 8, 5, 6, 7, 9, 10, 0];

export interface CompanionOrbController {
  setTheme: (theme: 'dark' | 'light') => void;
}

export function mountCompanionOrbShowcase(
  root: HTMLElement,
  initialTheme: 'dark' | 'light',
): CompanionOrbController | null {
  const glCanvas = root.querySelector<HTMLCanvasElement>('[data-orb-canvas]');
  const canvas2D = root.querySelector<HTMLCanvasElement>('[data-orb-canvas-2d]');
  const heroEl = root.querySelector<HTMLElement>('[data-orb-hero]');
  const projTitleEl = root.querySelector<HTMLElement>('[data-orb-title]');
  const projSubEl = root.querySelector<HTMLElement>('[data-orb-sub]');
  const rail = root.querySelector<HTMLElement>('[data-orb-mind-rail]');
  const emoteRail = root.querySelector<HTMLElement>('[data-orb-emote-rail]');
  const colorRail = root.querySelector<HTMLElement>('[data-orb-color-rail]');
  const capEl = root.querySelector<HTMLElement>('[data-orb-cap]');
  const capTextEl = root.querySelector<HTMLElement>('[data-orb-cap-text]');
  const strip = root.querySelector<HTMLElement>('[data-orb-strip]');
  const celebrateBtn = root.querySelector<HTMLButtonElement>('[data-orb-celebrate]');
  const journeyBtn = root.querySelector<HTMLButtonElement>('[data-orb-journey]');
  const micBtn = root.querySelector<HTMLButtonElement>('[data-orb-mic]');
  const refractBtn = root.querySelector<HTMLButtonElement>('[data-orb-refract]');

  if (
    !canvas2D ||
    !heroEl ||
    !projTitleEl ||
    !projSubEl ||
    !rail ||
    !emoteRail ||
    !colorRail ||
    !capEl ||
    !capTextEl ||
    !strip ||
    !celebrateBtn ||
    !journeyBtn ||
    !micBtn ||
    !refractBtn
  ) {
    return null;
  }

  const ctx2D = canvas2D.getContext('2d');
  if (!ctx2D) return null;

  const isMobileDevice = () =>
    /Android|iPhone|iPad|iPod|Mobile|EdgA|EdgiOS/i.test(navigator.userAgent || '') ||
    (typeof window.matchMedia === 'function' && window.matchMedia('(pointer: coarse)').matches) ||
    window.innerWidth <= 768;
  const prefersReducedMotion = () =>
    typeof window.matchMedia === 'function' && window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  let webglRenderer: DesktopWebGLOrbRenderer | null = null;
  let webglUpgradeStarted = false;

  const maybeUpgradeToDesktopWebGL = () => {
    // Strictly skip WebGL2 mega-shader on mobile/Android/touch devices so mobile GPU drivers
    // (Adreno/Mali/ANGLE on Edge Android) never stall compiling or lose context.
    if (webglUpgradeStarted || !glCanvas || isMobileDevice()) return;
    webglUpgradeStarted = true;
    void import('./companion-orb-webgl')
      .then(({ createDesktopWebGLOrbRenderer }) => {
        if (isMobileDevice()) return;
        webglRenderer = createDesktopWebGLOrbRenderer(
          glCanvas,
          day,
          () => {
            delete root.dataset.orbGl;
            wakeForInteraction();
          },
          () => {
            wakeForInteraction();
          },
        );
        wakeForInteraction();
      })
      .catch(() => {
        // Stay cleanly on live Canvas 2D renderer
      });
  };

  let targetProj = 7; // Start on expressive Eyes so visitors immediately feel Ari react to their cursor
  let projA = targetProj;
  let projB = targetProj;
  let morphPos = 1.0;
  let morphVel = 0.0;

  let activeEyeColor = 0;
  let targetEmoteIdx = 0;
  let emoteAId = EMOTES[0].id;
  let emoteBId = EMOTES[0].id;
  let emoteMorph = 1.0;
  let emoteMorphVel = 0.0;

  const headPose = {
    yaw: EMOTES[0].yaw,
    pitch: EMOTES[0].pitch,
    roll: EMOTES[0].roll,
    vy: 0,
    vp: 0,
    vr: 0,
  };
  let squashVal = 1.0;
  let squashVel = 0.0;

  const eyeGaze = { x: headPose.yaw * 0.9, y: headPose.pitch * 0.9, vx: 0, vy: 0 };
  let dizzyVal = 0.0;
  let lastPtrX = 0;
  let shakeEnergy = 0.0;

  let blinkL = 0.0;
  let blinkR = 0.0;
  let blinkTimer = 2.5;
  let blinkElapsed = -1.0;
  let blinkDuration = 0.19;
  let blinkCycleCount = 0;
  let pendingDoubleBlinkDelay = 0;

  const triggerBlink = (quick = false) => {
    pendingDoubleBlinkDelay = 0;
    blinkTimer = Math.max(blinkTimer, 2.2);
    if (blinkElapsed < 0) {
      blinkElapsed = 0.0;
      blinkDuration = quick ? 0.14 : 0.19;
    }
  };

  let idleTargetYaw = EMOTES[0].yaw;
  let idleTargetPitch = EMOTES[0].pitch;
  let idleGazeTimer = 2.8;
  let pointerHovering = false;

  let day = initialTheme === 'light';
  let refractOn = false;
  let journeyOn = false;
  let renderedDay = Number(day);
  let renderedRefract = 0;

  const railBtns: HTMLButtonElement[] = [];
  const stripNodes: HTMLButtonElement[] = [];
  const stripSlots: Array<{ canvas: HTMLCanvasElement; ctx: CanvasRenderingContext2D | null; fixedProj: number }> = [];

  const capCanvas = document.createElement('canvas');
  capCanvas.width = 40;
  capCanvas.height = 40;
  capCanvas.setAttribute('aria-hidden', 'true');
  capEl.appendChild(capCanvas);
  const capCtx = capCanvas.getContext('2d');

  const audioPos = new Float32Array(4);
  const audioVel = new Float32Array(4);

  const tilt = { x: 0, y: 0, tx: 0, ty: 0, vx: 0, vy: 0 };
  let heroScale = 1.0;
  let heroScaleVel = 0.0;

  let journeyStep = 0;
  let journeyTimer = 0;
  let beatTimers: number[] = [];

  const clearBeats = () => {
    for (const id of beatTimers) window.clearTimeout(id);
    beatTimers = [];
  };

  const stopJourney = () => {
    if (!journeyOn) return;
    journeyOn = false;
    window.clearInterval(journeyTimer);
    journeyBtn.setAttribute('aria-pressed', 'false');
  };

  const syncUI = () => {
    const p = PROJECTIONS[targetProj];
    const em = EMOTES[targetEmoteIdx];
    const isEyes = targetProj === 7;
    projTitleEl.textContent = isEyes ? `Eyes · ${em.name}` : p.name;
    projSubEl.textContent = p.sub;
    capTextEl.textContent = isEyes ? em.cap : p.cap;
    railBtns.forEach((b, i) => b.setAttribute('aria-pressed', String(i === targetProj)));
    stripNodes.forEach((b, i) => b.setAttribute('aria-pressed', String(i === targetProj)));
    emoteRail.classList.toggle('visible', isEyes);
    emoteRail.inert = !isEyes;
    emoteRail.setAttribute('aria-hidden', String(!isEyes));
    emoteBtns.forEach((b, i) => b.setAttribute('aria-pressed', String(i === targetEmoteIdx)));
    colorRail.classList.toggle('visible', isEyes);
    colorRail.inert = !isEyes;
    colorRail.setAttribute('aria-hidden', String(!isEyes));
    colorBtns.forEach((b, i) => b.setAttribute('aria-pressed', String(i === activeEyeColor)));
  };

  let pokeComboCount = 0;
  let lastPokeWallMs = -10000;
  let pokeEscalationCooldownUntilMs = -10000;
  let pokeEscalationToggle = false;

  const switchProjection = (nextIdx: number) => {
    if (nextIdx !== 7) {
      pokeComboCount = 0;
    }
    if (nextIdx === targetProj) {
      if (targetProj === 7) triggerBlink();
      heroScaleVel += 0.45;
      return;
    }
    projA = targetProj;
    projB = nextIdx;
    targetProj = nextIdx;
    morphPos = 0.0;
    morphVel = 0.65;
    heroScaleVel += 0.48;
    for (let b = 0; b < 4; b++) audioVel[b] += 1.9;
    syncUI();
  };

  const switchEmoteByIdx = (nextIdx: number) => {
    const em = EMOTES[nextIdx];
    if (!em) return;
    if (nextIdx === targetEmoteIdx) {
      triggerBlink(false);
      squashVel -= 2.2;
      heroScaleVel += 0.35;
      return;
    }
    emoteAId = EMOTES[targetEmoteIdx].id;
    emoteBId = em.id;
    targetEmoteIdx = nextIdx;
    emoteMorph = 0.0;
    emoteMorphVel = 1.05;
    triggerBlink(true);
    squashVel += em.id === 5 || em.id === 12 ? 3.2 : -2.6;
    heroScaleVel += 0.44;
    idleTargetYaw = em.yaw;
    idleTargetPitch = em.pitch;
    idleGazeTimer = 3.2;
    syncUI();
  };

  PROJECTIONS.forEach((p, idx) => {
    const rb = document.createElement('button');
    rb.type = 'button';
    rb.textContent = p.name;
    if (p.amber) rb.className = 'amber';
    rb.addEventListener('click', () => {
      stopJourney();
      clearBeats();
      switchProjection(idx);
    });
    rail.appendChild(rb);
    railBtns.push(rb);

    const nb = document.createElement('button');
    nb.type = 'button';
    nb.className = 'orb-node';
    const orb = document.createElement('span');
    orb.className = 'orb-mini';
    const thumbCanvas = document.createElement('canvas');
    thumbCanvas.width = 72;
    thumbCanvas.height = 72;
    thumbCanvas.setAttribute('aria-hidden', 'true');
    orb.appendChild(thumbCanvas);
    nb.append(orb, p.name);
    nb.addEventListener('click', () => {
      stopJourney();
      clearBeats();
      switchProjection(idx);
    });
    strip.appendChild(nb);
    stripNodes.push(nb);
    stripSlots.push({ canvas: thumbCanvas, ctx: thumbCanvas.getContext('2d'), fixedProj: idx });
  });

  const emoteBtns: HTMLButtonElement[] = [];
  EMOTES.forEach((em, idx) => {
    const eb = document.createElement('button');
    eb.type = 'button';
    eb.textContent = em.name;
    eb.addEventListener('click', () => {
      clearBeats();
      switchEmoteByIdx(idx);
    });
    emoteRail.appendChild(eb);
    emoteBtns.push(eb);
  });

  const colorBtns: HTMLButtonElement[] = [];
  EYE_COLORS.forEach((col, idx) => {
    const cb = document.createElement('button');
    cb.type = 'button';
    cb.className = 'orb-color-swatch';
    cb.style.setProperty('--swatch', col.swatch);
    cb.title = `${col.name} eyes`;
    cb.setAttribute('aria-label', `${col.name} eyes`);
    cb.addEventListener('click', () => {
      activeEyeColor = idx;
      triggerBlink(true);
      squashVel += 1.2;
      syncUI();
    });
    colorRail.appendChild(cb);
    colorBtns.push(cb);
  });

  heroEl.addEventListener('pointermove', (e) => {
    if (e.pointerType === 'touch') return;
    pointerHovering = true;
    const r = heroEl.getBoundingClientRect();
    if (r.width <= 0 || r.height <= 0) return;
    const nx = ((e.clientX - r.left) / r.width) * 2 - 1;
    const ny = -(((e.clientY - r.top) / r.height) * 2 - 1);
    const dx = Math.abs(nx - lastPtrX);
    lastPtrX = nx;
    if (dx > 0.16) shakeEnergy = Math.min(2.2, shakeEnergy + dx * 0.85);
    tilt.tx = nx;
    tilt.ty = ny;
  });

  heroEl.addEventListener('pointerleave', () => {
    pointerHovering = false;
    tilt.tx = 0;
    tilt.ty = 0;
  });

  heroEl.addEventListener('pointerenter', (e) => {
    if (targetProj === 7) {
      const r = heroEl.getBoundingClientRect();
      const nx = Math.max(-1, Math.min(1, ((e.clientX - r.left) / r.width) * 2 - 1));
      squashVel += 0.95;
      headPose.vr -= nx * 0.55;
    }
  });

  heroEl.addEventListener('pointerdown', (e) => {
    const r = heroEl.getBoundingClientRect();
    const nx = Math.max(-1, Math.min(1, ((e.clientX - r.left) / r.width) * 2 - 1));
    const ny = Math.max(-1, Math.min(1, -(((e.clientY - r.top) / r.height) * 2 - 1)));
    let mult = 1.0;
    if (targetProj === 7) {
      const nowMs = performance.now();
      pokeComboCount = nowMs - lastPokeWallMs <= 1800 ? pokeComboCount + 1 : 1;
      lastPokeWallMs = nowMs;
      mult = pokeComboCount >= 3 ? 1.24 : 1.0;
    } else {
      pokeComboCount = 0;
    }
    headPose.vy -= nx * 3.0 * mult;
    headPose.vp -= ny * 2.4 * mult;
    headPose.vr += nx * 1.8 * mult;
    heroScaleVel -= 0.42 * mult;
    if (targetProj === 7) {
      triggerBlink(false);
      squashVel -= 3.2 * mult;
      const nowMs = performance.now();
      if (pokeComboCount >= 4 && nowMs >= pokeEscalationCooldownUntilMs) {
        pokeComboCount = 0;
        pokeEscalationCooldownUntilMs = nowMs + 3500;
        switchEmoteByIdx(pokeEscalationToggle ? 7 : 8); // Love / Dizzy
        pokeEscalationToggle = !pokeEscalationToggle;
      } else if (pokeComboCount === 3) {
        switchEmoteByIdx(10); // Joyful
      }
    }
    for (let b = 0; b < 4; b++) audioVel[b] += 2.2;
  });

  celebrateBtn.addEventListener('click', () => {
    stopJourney();
    clearBeats();
    switchProjection(7);
    switchEmoteByIdx(5); // Amazed
    beatTimers.push(window.setTimeout(() => switchEmoteByIdx(10), 1100)); // Joyful
    beatTimers.push(window.setTimeout(() => switchEmoteByIdx(1), 2200)); // Happy
    beatTimers.push(window.setTimeout(() => switchProjection(0), 3500)); // Calm
  });

  const startJourney = () => {
    journeyOn = true;
    journeyBtn.setAttribute('aria-pressed', 'true');
    journeyStep = (JOURNEY_SEQ.indexOf(targetProj) + 1) % JOURNEY_SEQ.length;
    switchProjection(JOURNEY_SEQ[journeyStep]);
    window.clearInterval(journeyTimer);
    journeyTimer = window.setInterval(() => {
      journeyStep = (journeyStep + 1) % JOURNEY_SEQ.length;
      switchProjection(JOURNEY_SEQ[journeyStep]);
    }, 3400);
  };

  journeyBtn.addEventListener('click', () => (journeyOn ? stopJourney() : startJourney()));

  const syncRefract = () => {
    refractBtn.setAttribute('aria-pressed', String(refractOn));
  };
  refractBtn.addEventListener('click', () => {
    refractOn = !refractOn;
    syncRefract();
    heroScaleVel += 0.35;
  });

  // Live microphone FFT (drives Listening projection directly in browser)
  let micStream: MediaStream | null = null;
  let audioCtx: AudioContext | null = null;
  let analyser: AnalyserNode | null = null;
  let freqBuf: Uint8Array<ArrayBuffer> | null = null;

  const stopMic = () => {
    if (micStream) micStream.getTracks().forEach((t) => t.stop());
    micStream = null;
    analyser = null;
    if (audioCtx) void audioCtx.close().catch(() => {});
    audioCtx = null;
    micBtn.textContent = 'Use mic';
    micBtn.classList.remove('live');
    micBtn.setAttribute('aria-pressed', 'false');
  };

  micBtn.addEventListener('click', async () => {
    if (micStream) {
      stopMic();
      return;
    }
    try {
      audioCtx = new AudioContext();
      await audioCtx.resume();
      micStream = await navigator.mediaDevices.getUserMedia({ audio: true });
      analyser = audioCtx.createAnalyser();
      analyser.fftSize = 256;
      analyser.smoothingTimeConstant = 0.65;
      freqBuf = new Uint8Array(new ArrayBuffer(analyser.frequencyBinCount));
      audioCtx.createMediaStreamSource(micStream).connect(analyser);
      stopJourney();
      clearBeats();
      switchProjection(1);
      micBtn.textContent = 'Stop mic';
      micBtn.classList.add('live');
      micBtn.setAttribute('aria-pressed', 'true');
    } catch {
      stopMic();
    }
  });

  const formant = (t: number, b: number) => {
    const u = (t + b * 0.16) * 1.85 + 0.12 * Math.sin(t * 1.1 + b);
    const idx = Math.floor(u);
    const f = u - idx;
    const syl = FORMANTS[b][Math.abs(idx) % 14];
    return syl <= 0.01 ? 0 : syl * (1 - Math.exp(-15 * f)) * Math.exp(-1.7 * f * f);
  };

  const stepAudio = (t: number, dt: number, init = false) => {
    let mic: number[] | null = null;
    if (analyser && freqBuf) {
      analyser.getByteFrequencyData(freqBuf);
      const avg = (a: number, b: number) => {
        let s = 0;
        for (let i = a; i < b; i++) s += freqBuf![i];
        return Math.min(1, (s / ((b - a) * 255)) * 2.4);
      };
      mic = [avg(1, 6), avg(6, 16), avg(16, 36), avg(36, 72)];
    }
    const h = Math.min(0.025, dt) / 2;
    const k = targetProj === 1 ? 165 : 132;
    const c = targetProj === 1 ? 11.4 : 11.8;
    for (let b = 0; b < 4; b++) {
      let tgt: number;
      if (targetProj === 1 && mic) tgt = mic[b];
      else if (targetProj === 0) tgt = 0.08 + 0.04 * Math.sin(t * 0.55 + b * 1.3);
      else if (targetProj === 1) tgt = formant(t, b);
      else if (targetProj === 6) {
        const cyc = (((t * 0.6 - b * 0.04) % 1) + 1) % 1;
        const lub = Math.exp(-Math.pow((cyc - 0.18) / 0.095, 2));
        const dub = 0.74 * Math.exp(-Math.pow((cyc - 0.42) / 0.11, 2));
        tgt = 0.18 + 0.8 * Math.max(lub, dub);
      } else {
        tgt = 0.54 + 0.32 * (0.5 + 0.5 * Math.sin(t * (0.82 + b * 0.2) + b * 1.3));
      }
      if (init) {
        audioPos[b] = tgt;
        audioVel[b] = 0;
        continue;
      }
      let x = audioPos[b];
      let v = audioVel[b];
      for (let s = 0; s < 2; s++) {
        v += (k * (tgt - x) - c * v) * h;
        x += v * h;
      }
      audioPos[b] = Math.max(0, Math.min(1.25, x));
      audioVel[b] = v;
    }
  };

  let simTime = 1.25;
  let lastNow: number | null = null;
  let lastRenderNow = 0;
  let lastCapBlitNow = 0;
  let initialized = false;
  let isVisible = true;
  let rafId = 0;
  let heroCssSize = Math.max(160, heroEl.clientWidth || 240);
  let pendingStripIdx = 0;
  let dirtyFrames = 2;

  const updateHeroSize = (cssWidth: number) => {
    if (cssWidth > 20) {
      heroCssSize = cssWidth;
      dirtyFrames = Math.max(dirtyFrames, 2);
    }
  };

  if ('ResizeObserver' in window) {
    const ro = new ResizeObserver((entries) => {
      const entry = entries[0];
      if (entry && entry.contentRect.width > 20) {
        updateHeroSize(entry.contentRect.width);
      }
    });
    ro.observe(heroEl);
  }

  const previewAud = [0.68, 0.62, 0.58, 0.52];

  const paintAllStripThumbnails = (lightTheme: boolean) => {
    const dayVal = lightTheme ? 1 : 0;
    for (const sl of stripSlots) {
      if (!sl.ctx) continue;
      renderCompanionOrb2D(sl.ctx, sl.canvas.width, {
        projA: sl.fixedProj,
        projB: sl.fixedProj,
        morph: 1,
        emoteA: 0,
        emoteB: 0,
        emoteMorph: 1,
        eyeColor: activeEyeColor,
        blinkL: 0,
        blinkR: 0,
        headYaw: 0,
        headPitch: 0,
        headRoll: 0,
        gazeX: 0,
        gazeY: 0,
        squashX: 1,
        squashY: 1,
        dizzy: 0,
        time: 1.6,
        day: dayVal,
        refract: 0,
        audio: previewAud,
        isMini: true,
      });
    }
  };

  const frame = (now: number) => {
    rafId = 0;
    if (!isVisible || document.hidden) {
      lastNow = null;
      return;
    }

    if (webglRenderer && !webglRenderer.isReady() && !webglRenderer.isFailed()) {
      const glStatus = webglRenderer.pollCompile();
      if (glStatus === 'ready') {
        root.dataset.orbGl = 'true';
        dirtyFrames = Math.max(dirtyFrames, 2);
      } else if (glStatus === 'failed') {
        delete root.dataset.orbGl;
      }
    }

    const activeInteraction =
      morphPos < 0.999 ||
      emoteMorph < 0.999 ||
      Math.abs(heroScaleVel) > 0.02 ||
      Math.abs(renderedDay - Number(day)) > 0.001 ||
      Math.abs(renderedRefract - Number(refractOn)) > 0.001 ||
      Boolean(micStream);

    const reduced = prefersReducedMotion();
    const minIntervalMs = isMobileDevice() && !activeInteraction ? 32 : 0;
    if (minIntervalMs > 0 && lastRenderNow > 0 && now - lastRenderNow < minIntervalMs) {
      rafId = window.requestAnimationFrame(frame);
      return;
    }
    lastRenderNow = now;

    const dt = lastNow === null ? 1 / 60 : Math.min(0.05, Math.max(0.001, (now - lastNow) / 1000));
    lastNow = now;
    if (!reduced || activeInteraction) {
      simTime += dt;
    }

    const themeF = 1 - Math.exp(-dt / 0.085);
    renderedDay += (Number(day) - renderedDay) * themeF;
    renderedRefract += (Number(refractOn) - renderedRefract) * themeF;
    if (Math.abs(renderedDay - Number(day)) < 0.0005) renderedDay = Number(day);
    if (Math.abs(renderedRefract - Number(refractOn)) < 0.0005) renderedRefract = Number(refractOn);

    const sh = dt / 2;
    for (let s = 0; s < 2; s++) {
      morphVel += (26 * (1.0 - morphPos) - 8.8 * morphVel) * sh;
      morphPos += morphVel * sh;

      emoteMorphVel += (95 * (1.0 - emoteMorph) - 12.6 * emoteMorphVel) * sh;
      emoteMorph += emoteMorphVel * sh;

      squashVel += (220 * (1.0 - squashVal) - 14.5 * squashVel) * sh;
      squashVal += squashVel * sh;

      tilt.vx += (120 * (tilt.tx - tilt.x) - 12.2 * tilt.vx) * sh;
      tilt.vy += (120 * (tilt.ty - tilt.y) - 12.2 * tilt.vy) * sh;
      tilt.x += tilt.vx * sh;
      tilt.y += tilt.vy * sh;

      const isEyes = targetProj === 7;
      const em = EMOTES[targetEmoteIdx];
      const baseYaw = isEyes ? idleTargetYaw : 0;
      const basePitch = isEyes ? idleTargetPitch : 0;
      const baseRoll = isEyes ? em.roll : 0;
      const tgtYaw = pointerHovering
        ? tilt.x * 0.48
        : baseYaw + (isEyes ? 0.04 : 0.02) * Math.sin(simTime * 0.65);
      const tgtPitch = pointerHovering
        ? tilt.y * 0.36
        : basePitch + (isEyes ? 0.03 : 0.015) * Math.cos(simTime * 0.52);
      const tgtRoll =
        baseRoll - tgtYaw * (isEyes ? 0.26 : 0.14) + (isEyes ? 0.03 : 0.01) * Math.sin(simTime * 0.72);

      const gazeTgtX = Math.max(-0.65, Math.min(0.65, tgtYaw * 1.15));
      const gazeTgtY = Math.max(-0.55, Math.min(0.55, tgtPitch * 1.15));
      eyeGaze.vx += (210 * (gazeTgtX - eyeGaze.x) - 18.0 * eyeGaze.vx) * sh;
      eyeGaze.vy += (210 * (gazeTgtY - eyeGaze.y) - 18.0 * eyeGaze.vy) * sh;
      eyeGaze.x += eyeGaze.vx * sh;
      eyeGaze.y += eyeGaze.vy * sh;

      headPose.vy += (72 * (tgtYaw - headPose.yaw) - 10.4 * headPose.vy) * sh;
      headPose.vp += (72 * (tgtPitch - headPose.pitch) - 10.4 * headPose.vp) * sh;
      headPose.vr += (76 * (tgtRoll - headPose.roll) - 10.6 * headPose.vr) * sh;
      headPose.yaw += headPose.vy * sh;
      headPose.pitch += headPose.vp * sh;
      headPose.roll += headPose.vr * sh;

      const targetSc = 1.0 + 0.014 * audioPos[0];
      heroScaleVel += (195 * (targetSc - heroScale) - 13.5 * heroScaleVel) * sh;
      heroScale += heroScaleVel * sh;
    }

    if (morphPos > 0.999 && Math.abs(morphVel) < 0.004) {
      morphPos = 1.0;
      morphVel = 0.0;
      projA = projB;
    }
    if (emoteMorph > 0.999 && Math.abs(emoteMorphVel) < 0.004) {
      emoteMorph = 1.0;
      emoteMorphVel = 0.0;
      emoteAId = emoteBId;
    }

    if (!pointerHovering && targetProj === 7) {
      idleGazeTimer -= dt;
      if (idleGazeTimer <= 0) {
        const em = EMOTES[targetEmoteIdx];
        idleTargetYaw = em.yaw + (Math.random() - 0.5) * 0.34;
        idleTargetPitch = em.pitch + (Math.random() - 0.5) * 0.18;
        idleGazeTimer = 2.4 + Math.random() * 2.6;
        if (Math.random() < 0.65) triggerBlink(true);
      }
    }

    if (blinkElapsed >= 0) {
      blinkElapsed += dt;
      const pL = Math.max(0, Math.min(1, blinkElapsed / blinkDuration));
      const pR = Math.max(0, Math.min(1, (blinkElapsed - 0.014) / blinkDuration));
      blinkL = Math.sin(pL * Math.PI);
      blinkR = Math.sin(pR * Math.PI);
      if (blinkElapsed >= blinkDuration + 0.016) {
        blinkElapsed = -1.0;
        blinkL = 0.0;
        blinkR = 0.0;
        squashVel += 1.45;
      }
    } else if (pendingDoubleBlinkDelay > 0) {
      blinkL = 0.0;
      blinkR = 0.0;
      pendingDoubleBlinkDelay = Math.max(0, pendingDoubleBlinkDelay - dt);
      if (pendingDoubleBlinkDelay <= 0) triggerBlink(true);
    } else {
      blinkL = 0.0;
      blinkR = 0.0;
      blinkTimer -= dt;
      if (blinkTimer <= 0) {
        blinkCycleCount += 1;
        triggerBlink(false);
        if (blinkCycleCount % 4 === 0) pendingDoubleBlinkDelay = 0.11;
        blinkTimer = 2.6 + Math.random() * 2.8;
      }
    }

    shakeEnergy *= Math.exp(-dt * 2.4);
    const dizzyTgt = shakeEnergy > 0.75 ? Math.min(1, (shakeEnergy - 0.75) * 0.9) : 0;
    dizzyVal += (dizzyTgt - dizzyVal) * (1 - Math.exp(-dt * 4.5));

    heroEl.style.transform = `scale(${heroScale.toFixed(4)})`;

    stepAudio(simTime, dt, !initialized);
    initialized = true;

    const sqRoot = Math.sqrt(Math.max(0.68, Math.min(1.32, squashVal)));
    const clampedMorph = Math.max(0, Math.min(1, morphPos));
    const renderParams: Orb2DParams = {
      projA,
      projB,
      morph: clampedMorph,
      emoteA: emoteAId,
      emoteB: emoteBId,
      emoteMorph: Math.max(0, Math.min(1, emoteMorph)),
      eyeColor: activeEyeColor,
      blinkL,
      blinkR,
      headYaw: headPose.yaw,
      headPitch: headPose.pitch,
      headRoll: headPose.roll,
      gazeX: eyeGaze.x,
      gazeY: eyeGaze.y,
      squashX: 1.0 / sqRoot,
      squashY: sqRoot,
      dizzy: dizzyVal,
      time: simTime,
      day: renderedDay,
      refract: renderedRefract,
      audio: audioPos,
    };

    const mobile = isMobileDevice();
    const maxDpr = mobile ? 1.5 : 2;
    const dpr = Math.min(window.devicePixelRatio || 1, maxDpr);
    const heroPx = Math.max(72, Math.min(mobile ? 432 : 576, Math.round(heroCssSize * dpr)));

    if (webglRenderer && webglRenderer.isReady()) {
      webglRenderer.render(heroPx, heroCssSize, renderParams, tilt.x, tilt.y);
    } else {
      if (canvas2D.width !== heroPx || canvas2D.height !== heroPx) {
        canvas2D.width = heroPx;
        canvas2D.height = heroPx;
      }
      renderCompanionOrb2D(ctx2D, heroPx, renderParams);
    }

    if (pendingStripIdx === 0) {
      paintAllStripThumbnails(day);
      pendingStripIdx = stripSlots.length;
    }

    // Render 20px capsule mini orb directly in 2D (zero WebGL GPU->CPU readback)
    if (capCtx && (activeInteraction || now - lastCapBlitNow >= 66 || dirtyFrames > 0)) {
      lastCapBlitNow = now;
      renderCompanionOrb2D(capCtx, capCanvas.width, { ...renderParams, refract: 0, isMini: true });
    }

    if (dirtyFrames > 0) dirtyFrames -= 1;

    if (!reduced || activeInteraction || dirtyFrames > 0) {
      rafId = window.requestAnimationFrame(frame);
    }
  };

  const ensureRunning = () => {
    if (isVisible && !document.hidden && rafId === 0) {
      lastNow = null;
      rafId = window.requestAnimationFrame(frame);
    }
  };

  const wakeForInteraction = () => {
    dirtyFrames = Math.max(dirtyFrames, 2);
    ensureRunning();
  };

  root.addEventListener('click', wakeForInteraction, { passive: true });
  heroEl.addEventListener('pointerdown', wakeForInteraction, { passive: true });

  if ('IntersectionObserver' in window) {
    const observer = new IntersectionObserver(
      (entries) => {
        isVisible = entries.some((entry) => entry.isIntersecting);
        ensureRunning();
      },
      { rootMargin: '180px 0px' },
    );
    observer.observe(root);
  }

  document.addEventListener('visibilitychange', () => {
    ensureRunning();
  });

  syncRefract();
  syncUI();
  paintAllStripThumbnails(day);
  pendingStripIdx = stripSlots.length;
  root.dataset.orbReady = 'true';
  maybeUpgradeToDesktopWebGL();
  ensureRunning();

  return {
    setTheme(theme: 'dark' | 'light') {
      day = theme === 'light';
      webglRenderer?.setTheme(day);
      pendingStripIdx = 0;
      wakeForInteraction();
    },
  };
}
