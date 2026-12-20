export interface Orb2DParams {
  projA: number;
  projB: number;
  morph: number;
  emoteA: number;
  emoteB: number;
  emoteMorph: number;
  eyeColor: number;
  blinkL: number;
  blinkR: number;
  headYaw: number;
  headPitch: number;
  headRoll: number;
  gazeX: number;
  gazeY: number;
  squashX: number;
  squashY: number;
  dizzy: number;
  time: number;
  day: number;
  refract: number;
  audio: ArrayLike<number>;
  isMini?: boolean;
}

interface EyePalette2D {
  cyan: string;
  deep: string;
  opalBase: string;
  opalRim: string;
  glow: string;
}

const EYE_PALETTES: EyePalette2D[] = [
  { cyan: '#75dcff', deep: '#245ce0', opalBase: '#1a2138', opalRim: '#3d8aeb', glow: 'rgba(82, 199, 250, 0.55)' }, // Glacier
  { cyan: '#42f0b8', deep: '#0f7a61', opalBase: '#12382e', opalRim: '#24b385', glow: 'rgba(51, 214, 158, 0.52)' }, // Emerald
  { cyan: '#bd8fff', deep: '#5c2edb', opalBase: '#2b1c47', opalRim: '#8a61eb', glow: 'rgba(158, 117, 250, 0.54)' }, // Violet
  { cyan: '#ff94bd', deep: '#b82e6b', opalBase: '#471a2e', opalRim: '#e65c94', glow: 'rgba(245, 122, 168, 0.54)' }, // Rose
  { cyan: '#ffc75c', deep: '#bd6114', opalBase: '#422912', opalRim: '#eb9929', glow: 'rgba(245, 179, 61, 0.54)' }, // Amber
  { cyan: '#5ca3ff', deep: '#1f38e0', opalBase: '#142457', opalRim: '#387afa', glow: 'rgba(71, 138, 250, 0.54)' }, // Cobalt
  { cyan: '#dbe8f7', deep: '#70809e', opalBase: '#2e3340', opalRim: '#94a3bd', glow: 'rgba(204, 217, 235, 0.45)' }, // Frost
];

const clamp = (v: number, lo: number, hi: number) => Math.max(lo, Math.min(hi, v));
const lerp = (a: number, b: number, t: number) => a + (b - a) * t;
const smoothstep = (e0: number, e1: number, x: number) => {
  const t = clamp((x - e0) / (e1 - e0), 0, 1);
  return t * t * (3 - 2 * t);
};

function drawStar4(ctx: CanvasRenderingContext2D, cx: number, cy: number, r: number, innerRatio: number) {
  ctx.beginPath();
  for (let i = 0; i < 8; i++) {
    const a = (i * Math.PI) / 4;
    const rad = i % 2 === 0 ? r : r * innerRatio;
    const x = cx + Math.cos(a) * rad;
    const y = cy + Math.sin(a) * rad;
    if (i === 0) ctx.moveTo(x, y);
    else ctx.lineTo(x, y);
  }
  ctx.closePath();
}

function drawHeart(ctx: CanvasRenderingContext2D, cx: number, cy: number, s: number) {
  ctx.beginPath();
  ctx.moveTo(cx, cy + s * 0.72);
  ctx.bezierCurveTo(cx - s * 1.18, cy + s * 0.08, cx - s * 1.02, cy - s * 0.88, cx, cy - s * 0.28);
  ctx.bezierCurveTo(cx + s * 1.02, cy - s * 0.88, cx + s * 1.18, cy + s * 0.08, cx, cy + s * 0.72);
  ctx.closePath();
}

function drawSpiral(ctx: CanvasRenderingContext2D, cx: number, cy: number, maxR: number, side: number, t: number) {
  ctx.beginPath();
  const turns = 2.4;
  const steps = 42;
  for (let i = 0; i <= steps; i++) {
    const f = i / steps;
    const ang = f * turns * Math.PI * 2 * side - t * 3.8 * side;
    const rr = f * maxR;
    const x = cx + Math.cos(ang) * rr;
    const y = cy + Math.sin(ang) * rr;
    if (i === 0) ctx.moveTo(x, y);
    else ctx.lineTo(x, y);
  }
}

function drawProjectionLayer(
  ctx: CanvasRenderingContext2D,
  proj: number,
  R: number,
  p: Orb2DParams,
  alpha: number,
) {
  if (alpha <= 0.01) return;
  const day = p.day;
  const e = clamp((p.audio[0] || 0) * 0.48 + (p.audio[1] || 0) * 0.32 + (p.audio[2] || 0) * 0.2, 0, 1.2);
  const t = p.time;
  const isMini = Boolean(p.isMini);

  ctx.save();
  ctx.globalAlpha *= alpha;

  // 0: Calm / 1: Listening (Equatorial Chromatic Horizon)
  if (proj === 0 || proj === 1) {
    const isCalm = proj === 0;
    const speed = isCalm ? 0.28 : 0.95;
    const amp = R * (isCalm ? 0.032 : 0.055 + 0.14 * e);
    const tilt = (isCalm ? -0.1 : -0.18) + (isCalm ? 0.04 : 0.1) * Math.sin(t * speed * 0.7);
    ctx.save();
    ctx.rotate(tilt);

    // Subtle smoked upper dome
    const domeGrad = ctx.createLinearGradient(0, -R, 0, R * 0.25);
    if (day > 0.5) {
      domeGrad.addColorStop(0, 'rgba(186, 196, 214, 0.36)');
      domeGrad.addColorStop(1, 'rgba(220, 226, 236, 0.0)');
    } else {
      domeGrad.addColorStop(0, 'rgba(4, 6, 12, 0.62)');
      domeGrad.addColorStop(1, 'rgba(4, 6, 12, 0.0)');
    }
    ctx.fillStyle = domeGrad;
    ctx.fillRect(-R, -R, R * 2, R * 1.15);

    const drawRibbon = (phase: number, freq: number, scaleAmp: number, strokeCol: string, width: number, blur: number) => {
      ctx.save();
      ctx.beginPath();
      const steps = isMini ? 24 : 52;
      for (let i = 0; i <= steps; i++) {
        const u = (i / steps) * 2 - 1;
        const x = u * R * 0.96;
        const env = Math.exp(-u * u * 1.35);
        const y =
          Math.sin(u * freq - t * speed * 1.7 + phase) * amp * scaleAmp * (0.45 + 0.55 * env) +
          Math.sin(u * (freq * 1.65) + t * speed * 1.1) * amp * scaleAmp * 0.32 * env;
        if (i === 0) ctx.moveTo(x, y);
        else ctx.lineTo(x, y);
      }
      ctx.strokeStyle = strokeCol;
      ctx.lineWidth = width;
      ctx.lineCap = 'round';
      if (!isMini && blur > 0) {
        ctx.shadowColor = strokeCol;
        ctx.shadowBlur = blur;
      }
      ctx.stroke();
      ctx.restore();
    };

    const warmCol = day > 0.5 ? 'rgba(228, 108, 168, 0.55)' : isCalm ? 'rgba(235, 200, 155, 0.45)' : 'rgba(255, 112, 82, 0.72)';
    const cyanCol = day > 0.5 ? 'rgba(46, 154, 245, 0.72)' : isCalm ? 'rgba(138, 204, 250, 0.62)' : 'rgba(38, 220, 255, 0.84)';
    const spineCol = day > 0.5 ? 'rgba(58, 118, 240, 0.85)' : 'rgba(250, 252, 255, 0.94)';

    ctx.save();
    ctx.translate(0, -R * 0.032);
    drawRibbon(0.2, 3.2, 1.0, warmCol, R * 0.08, R * 0.14);
    ctx.restore();

    ctx.save();
    ctx.translate(0, R * 0.038);
    drawRibbon(0.0, 3.2, 1.0, cyanCol, R * 0.095, R * 0.18);
    ctx.restore();

    if (!isCalm) {
      drawRibbon(1.4, 4.4, 0.82, day > 0.5 ? 'rgba(155, 96, 242, 0.6)' : 'rgba(98, 146, 255, 0.65)', R * 0.045, R * 0.1);
    }
    drawRibbon(0.0, 3.2, 1.0, spineCol, R * (isCalm ? 0.022 : 0.03), R * 0.08);
    ctx.restore();
  }
  // 2: Ferrofluid (3D Sculptural Liquid-Obsidian Pearl)
  else if (proj === 2) {
    const pts = isMini ? 32 : 64;
    const baseR = R * 0.45;
    const morphAmp = R * (0.048 + 0.035 * e);
    ctx.save();
    ctx.beginPath();
    for (let i = 0; i <= pts; i++) {
      const ang = (i / pts) * Math.PI * 2;
      const dr =
        morphAmp *
        (0.52 * Math.sin(2 * ang - t * 0.75) +
          0.32 * Math.sin(3 * ang + t * 0.58 + 1.2) +
          0.16 * Math.cos(4 * ang - t * 0.92 + 2.4));
      const rr = baseR + dr;
      const x = Math.cos(ang) * rr;
      const y = Math.sin(ang) * rr;
      if (i === 0) ctx.moveTo(x, y);
      else ctx.lineTo(x, y);
    }
    ctx.closePath();

    // Iridescent halo behind pearl
    ctx.save();
    ctx.strokeStyle = day > 0.5 ? 'rgba(72, 134, 245, 0.55)' : 'rgba(64, 210, 255, 0.55)';
    ctx.lineWidth = R * 0.055;
    if (!isMini) {
      ctx.shadowColor = day > 0.5 ? 'rgba(110, 140, 245, 0.45)' : 'rgba(60, 195, 255, 0.6)';
      ctx.shadowBlur = R * 0.16;
    }
    ctx.stroke();
    ctx.restore();

    const dropGrad = ctx.createRadialGradient(-R * 0.14, -R * 0.18, R * 0.04, 0, 0, baseR * 1.15);
    dropGrad.addColorStop(0, '#3a4256');
    dropGrad.addColorStop(0.32, '#141824');
    dropGrad.addColorStop(0.75, '#07090f');
    dropGrad.addColorStop(1, '#1c3b5c');
    ctx.fillStyle = dropGrad;
    ctx.fill();

    // Chrome specular ribbon clipped inside ferrofluid
    ctx.clip();
    ctx.beginPath();
    ctx.ellipse(-R * 0.06, -R * 0.24, R * 0.34, R * 0.1, -0.35 + 0.15 * Math.sin(t * 0.6), 0, Math.PI * 2);
    ctx.fillStyle = 'rgba(248, 242, 232, 0.75)';
    ctx.fill();

    ctx.beginPath();
    ctx.ellipse(R * 0.12, R * 0.24, R * 0.32, R * 0.09, -0.25, 0, Math.PI * 2);
    ctx.fillStyle = 'rgba(56, 214, 255, 0.62)';
    ctx.fill();
    ctx.restore();
  }
  // 3: Exploring (Volumetric Satin Light Silk)
  else if (proj === 3) {
    for (let i = 0; i < 3; i++) {
      const ang = t * (0.28 + i * 0.11) * (i % 2 === 0 ? 1 : -1) + i * 1.9;
      const cx = Math.cos(ang) * R * 0.22;
      const cy = Math.sin(ang * 1.15) * R * 0.22;
      const g = ctx.createRadialGradient(cx, cy, R * 0.04, cx, cy, R * 0.68);
      if (i === 0) {
        g.addColorStop(0, day > 0.5 ? 'rgba(62, 168, 248, 0.62)' : 'rgba(52, 224, 255, 0.58)');
        g.addColorStop(1, 'rgba(52, 224, 255, 0)');
      } else if (i === 1) {
        g.addColorStop(0, day > 0.5 ? 'rgba(176, 98, 245, 0.52)' : 'rgba(255, 138, 62, 0.48)');
        g.addColorStop(1, 'rgba(255, 138, 62, 0)');
      } else {
        g.addColorStop(0, day > 0.5 ? 'rgba(242, 114, 178, 0.45)' : 'rgba(110, 148, 255, 0.50)');
        g.addColorStop(1, 'rgba(110, 148, 255, 0)');
      }
      ctx.fillStyle = g;
      ctx.beginPath();
      ctx.arc(cx, cy, R * 0.68, 0, Math.PI * 2);
      ctx.fill();
    }
    // Soft flowing silk wave
    ctx.beginPath();
    for (let i = 0; i <= 36; i++) {
      const u = (i / 36) * 2 - 1;
      const x = u * R * 0.8;
      const y = Math.sin(u * 3.1 + t * 0.7) * R * 0.22 + Math.cos(u * 1.7 - t * 0.5) * R * 0.08;
      if (i === 0) ctx.moveTo(x, y);
      else ctx.lineTo(x, y);
    }
    ctx.strokeStyle = day > 0.5 ? 'rgba(255, 255, 255, 0.85)' : 'rgba(240, 248, 255, 0.72)';
    ctx.lineWidth = R * 0.04;
    ctx.lineCap = 'round';
    ctx.stroke();
  }
  // 4: Orchestrating (Two Asymmetric 3D Orbital Planes + Focal Spark)
  else if (proj === 4) {
    const orbits = [
      { rot: -0.34 + 0.14 * Math.sin(t * 0.42), rx: R * 0.64, ry: R * (0.24 + 0.05 * Math.sin(t * 0.48)), phase: t * 0.9, col: day > 0.5 ? '#2d7ff6' : '#35d6ff' },
      { rot: 0.78 + 0.14 * Math.sin(t * 0.42 + 2.1), rx: R * 0.5, ry: R * (0.26 + 0.05 * Math.cos(t * 0.44)), phase: t * 1.2 + 2.2, col: day > 0.5 ? '#a25ff2' : '#ff9447' },
    ];
    for (const o of orbits) {
      ctx.save();
      ctx.rotate(o.rot);
      ctx.beginPath();
      ctx.ellipse(0, 0, o.rx, o.ry, 0, 0, Math.PI * 2);
      ctx.strokeStyle = o.col;
      ctx.lineWidth = R * 0.032;
      if (!isMini) {
        ctx.shadowColor = o.col;
        ctx.shadowBlur = R * 0.1;
      }
      ctx.stroke();

      const cx = Math.cos(o.phase) * o.rx;
      const cy = Math.sin(o.phase) * o.ry;
      ctx.beginPath();
      ctx.arc(cx, cy, R * 0.048, 0, Math.PI * 2);
      ctx.fillStyle = '#ffffff';
      ctx.fill();
      ctx.restore();
    }
    // Center convergence bead
    const cg = ctx.createRadialGradient(0, 0, 0, 0, 0, R * 0.14);
    cg.addColorStop(0, '#ffffff');
    cg.addColorStop(0.5, day > 0.5 ? 'rgba(66, 132, 245, 0.85)' : 'rgba(255, 222, 148, 0.78)');
    cg.addColorStop(1, 'rgba(255, 255, 255, 0)');
    ctx.fillStyle = cg;
    ctx.beginPath();
    ctx.arc(0, 0, R * 0.14, 0, Math.PI * 2);
    ctx.fill();
  }
  // 5: Converging (Two Intersecting Folded Sunlight Caustics)
  else if (proj === 5) {
    const angles = [0.52 + 0.14 * Math.sin(t * 0.48), -0.52 - 0.14 * Math.cos(t * 0.44)];
    angles.forEach((rot, idx) => {
      ctx.save();
      ctx.rotate(rot);
      ctx.beginPath();
      for (let i = 0; i <= 32; i++) {
        const u = (i / 32) * 2 - 1;
        const x = u * R * 0.74;
        const y = (Math.sin(u * 2.5 - t * 0.85 + idx * 1.1) * 0.24 + u * u * 0.12 - 0.05) * R * (idx === 0 ? 1 : -1);
        if (i === 0) ctx.moveTo(x, y);
        else ctx.lineTo(x, y);
      }
      const col = idx === 0
        ? (day > 0.5 ? 'rgba(42, 162, 248, 0.85)' : 'rgba(66, 224, 255, 0.88)')
        : (day > 0.5 ? 'rgba(182, 92, 245, 0.82)' : 'rgba(255, 168, 76, 0.84)');
      ctx.strokeStyle = col;
      ctx.lineWidth = R * 0.044;
      ctx.lineCap = 'round';
      if (!isMini) {
        ctx.shadowColor = col;
        ctx.shadowBlur = R * 0.14;
      }
      ctx.stroke();
      ctx.restore();
    });
  }
  // 6: Needs you (Molten Amber Heartbeat Expanding Ripples)
  else if (proj === 6) {
    const phases = [(t * 0.36) % 1, (t * 0.36 + 0.5) % 1];
    for (const ph of phases) {
      const rad = R * (0.14 + 0.68 * Math.pow(ph, 0.8));
      const life = Math.sin(ph * Math.PI) * smoothstep(0, 0.14, ph);
      ctx.save();
      ctx.beginPath();
      ctx.arc(0, 0, rad, 0, Math.PI * 2);
      ctx.strokeStyle = `rgba(255, 164, 48, ${(life * 0.92).toFixed(3)})`;
      ctx.lineWidth = R * (0.042 + 0.025 * ph);
      if (!isMini) {
        ctx.shadowColor = 'rgba(255, 114, 24, 0.85)';
        ctx.shadowBlur = R * 0.16;
      }
      ctx.stroke();
      ctx.restore();
    }
    const core = ctx.createRadialGradient(0, 0, 0, 0, 0, R * 0.18);
    core.addColorStop(0, '#fff7de');
    core.addColorStop(0.45, '#ff981f');
    core.addColorStop(1, 'rgba(255, 110, 12, 0)');
    ctx.fillStyle = core;
    ctx.beginPath();
    ctx.arc(0, 0, R * 0.18, 0, Math.PI * 2);
    ctx.fill();
  }
  // 8: Progress Arc (Liquid-Glass Radial Horizon Ring + Comet Head)
  else if (proj === 8) {
    const ringR = R * 0.56;
    const prog = 0.18 + 0.74 * (0.5 - 0.5 * Math.cos(t * 0.52));
    const startA = -Math.PI / 2;
    const endA = startA + prog * Math.PI * 2;
    ctx.beginPath();
    ctx.arc(0, 0, ringR, 0, Math.PI * 2);
    ctx.strokeStyle = day > 0.5 ? 'rgba(40, 62, 110, 0.14)' : 'rgba(255, 255, 255, 0.12)';
    ctx.lineWidth = R * 0.036;
    ctx.stroke();

    ctx.save();
    ctx.beginPath();
    ctx.arc(0, 0, ringR, startA, endA);
    ctx.strokeStyle = day > 0.5 ? '#2684f5' : '#40e0ff';
    ctx.lineWidth = R * 0.044;
    ctx.lineCap = 'round';
    if (!isMini) {
      ctx.shadowColor = day > 0.5 ? 'rgba(38, 132, 245, 0.55)' : 'rgba(64, 224, 255, 0.75)';
      ctx.shadowBlur = R * 0.14;
    }
    ctx.stroke();
    ctx.restore();

    const tipX = Math.cos(endA) * ringR;
    const tipY = Math.sin(endA) * ringR;
    const tipG = ctx.createRadialGradient(tipX, tipY, 0, tipX, tipY, R * 0.14);
    tipG.addColorStop(0, '#ffffff');
    tipG.addColorStop(0.5, 'rgba(130, 232, 255, 0.72)');
    tipG.addColorStop(1, 'rgba(64, 224, 255, 0)');
    ctx.fillStyle = tipG;
    ctx.beginPath();
    ctx.arc(tipX, tipY, R * 0.14, 0, Math.PI * 2);
    ctx.fill();
  }
  // 9: Eclipse (Obsidian Moon + Diamond-Ring Solar Corona)
  else if (proj === 9) {
    const sunX = -R * 0.07;
    const sunY = -R * 0.04;
    const moonX = R * (0.04 + 0.038 * Math.sin(t * 0.35));
    const moonY = R * (0.02 - 0.025 * Math.cos(t * 0.28));
    const sunR = R * 0.455;
    const moonR = R * 0.425;

    ctx.save();
    ctx.beginPath();
    ctx.arc(sunX, sunY, sunR, 0, Math.PI * 2);
    ctx.strokeStyle = 'rgba(255, 204, 112, 0.92)';
    ctx.lineWidth = R * 0.042;
    if (!isMini) {
      ctx.shadowColor = 'rgba(255, 152, 54, 0.9)';
      ctx.shadowBlur = R * 0.2;
    }
    ctx.stroke();
    ctx.restore();

    // Diamond flare
    const dx = sunX - moonX;
    const dy = sunY - moonY;
    const len = Math.hypot(dx, dy) || 1;
    const kx = sunX + (dx / len) * sunR;
    const ky = sunY + (dy / len) * sunR;
    const flare = ctx.createRadialGradient(kx, ky, 0, kx, ky, R * 0.22);
    flare.addColorStop(0, '#ffffff');
    flare.addColorStop(0.45, 'rgba(255, 220, 140, 0.75)');
    flare.addColorStop(1, 'rgba(255, 160, 50, 0)');
    ctx.fillStyle = flare;
    ctx.beginPath();
    ctx.arc(kx, ky, R * 0.22, 0, Math.PI * 2);
    ctx.fill();

    // Obsidian moon disc
    ctx.beginPath();
    ctx.arc(moonX, moonY, moonR, 0, Math.PI * 2);
    ctx.fillStyle = '#090b12';
    ctx.fill();
  }
  // 10: Raindrop Ripples
  else if (proj === 10) {
    const drops = [
      { ph: (t * 0.28) % 1, cyc: Math.floor(t * 0.28), sx: -1, sy: 1 },
      { ph: (t * 0.28 + 0.52) % 1, cyc: Math.floor(t * 0.28 + 0.52), sx: 1, sy: -1 },
    ];
    for (const d of drops) {
      const cx = d.sx * R * 0.22 * Math.cos(d.cyc * 1.9 + 0.4);
      const cy = d.sy * R * 0.18 * Math.sin(d.cyc * 2.3 + 0.8);
      const rad = R * (0.06 + 0.74 * Math.pow(d.ph, 0.78));
      const life = Math.sin(d.ph * Math.PI) * smoothstep(0, 0.14, d.ph);
      ctx.beginPath();
      ctx.arc(cx, cy, rad, 0, Math.PI * 2);
      ctx.strokeStyle = day > 0.5
        ? `rgba(48, 148, 240, ${(life * 0.75).toFixed(3)})`
        : `rgba(110, 224, 255, ${(life * 0.82).toFixed(3)})`;
      ctx.lineWidth = R * (0.026 + 0.02 * d.ph);
      ctx.stroke();
    }
  }
  // 11: Resonance Helix
  else if (proj === 11) {
    ctx.save();
    ctx.rotate(-0.26 + 0.08 * Math.sin(t * 0.35));
    const drawStrand = (sign: number, col: string) => {
      ctx.save();
      ctx.beginPath();
      const steps = isMini ? 24 : 48;
      for (let i = 0; i <= steps; i++) {
        const u = (i / steps) * 2 - 1;
        const x = u * R * 0.74;
        const env = 0.45 + 0.55 * Math.exp(-u * u * 1.2);
        const y = sign * Math.sin(u * 4.2 - t * 1.15) * R * 0.23 * env;
        if (i === 0) ctx.moveTo(x, y);
        else ctx.lineTo(x, y);
      }
      ctx.strokeStyle = col;
      ctx.lineWidth = R * 0.04;
      ctx.lineCap = 'round';
      if (!isMini) {
        ctx.shadowColor = col;
        ctx.shadowBlur = R * 0.12;
      }
      ctx.stroke();
      ctx.restore();
    };
    drawStrand(1, day > 0.5 ? '#2688f5' : '#35dcff');
    drawStrand(-1, day > 0.5 ? '#c45cf2' : '#ff8c52');
    ctx.restore();
  }
  // 12: Eureka Lightbulb
  else if (proj === 12) {
    const pulse = 0.94 + 0.06 * Math.sin(t * 3.4);
    const glow = ctx.createRadialGradient(0, -R * 0.12, R * 0.04, 0, -R * 0.12, R * 0.56 * pulse);
    glow.addColorStop(0, 'rgba(255, 244, 194, 0.92)');
    glow.addColorStop(0.45, 'rgba(255, 198, 68, 0.52)');
    glow.addColorStop(1, 'rgba(255, 174, 34, 0)');
    ctx.fillStyle = glow;
    ctx.beginPath();
    ctx.arc(0, -R * 0.12, R * 0.56 * pulse, 0, Math.PI * 2);
    ctx.fill();

    ctx.save();
    ctx.strokeStyle = day > 0.5 ? '#d9880f' : '#fff4c8';
    ctx.lineWidth = R * 0.036;
    ctx.lineCap = 'round';
    ctx.lineJoin = 'round';
    if (!isMini) {
      ctx.shadowColor = 'rgba(255, 200, 62, 0.85)';
      ctx.shadowBlur = R * 0.14;
    }
    // Bulb glass outline
    ctx.beginPath();
    ctx.arc(0, -R * 0.15, R * 0.29, Math.PI * 0.78, Math.PI * 2.22);
    ctx.lineTo(R * 0.14, R * 0.24);
    ctx.lineTo(-R * 0.14, R * 0.24);
    ctx.closePath();
    ctx.stroke();

    // Filament
    ctx.beginPath();
    ctx.moveTo(-R * 0.04, R * 0.2);
    ctx.lineTo(-R * 0.085, -R * 0.08);
    ctx.lineTo(-R * 0.04, -R * 0.15);
    ctx.lineTo(0, -R * 0.09);
    ctx.lineTo(R * 0.04, -R * 0.15);
    ctx.lineTo(R * 0.085, -R * 0.08);
    ctx.lineTo(R * 0.04, R * 0.2);
    ctx.stroke();

    // Base threads
    ctx.beginPath();
    ctx.moveTo(-R * 0.11, R * 0.36);
    ctx.lineTo(R * 0.11, R * 0.36);
    ctx.moveTo(-R * 0.08, R * 0.44);
    ctx.lineTo(R * 0.08, R * 0.44);
    ctx.stroke();
    ctx.restore();
  }
  // 7: Eyes (Superspace Companion Luminous Sculpted 3D Eyes)
  else {
    const emote = p.emoteMorph >= 0.5 ? p.emoteB : p.emoteA;
    const pal = EYE_PALETTES[p.eyeColor] || EYE_PALETTES[0];
    const isLove = emote === 7;
    const isDizzy = emote === 8;
    const isHappy = emote === 1;
    const isWink = emote === 2;
    const isSkeptical = emote === 3;
    const isThinking = emote === 4;
    const isAmazed = emote === 5;
    const isSleepy = emote === 6;
    const isConfused = emote === 9;
    const isJoyful = emote === 10;
    const isSurprised = emote === 12;

    const headOffsetX = isMini ? 0 : p.headYaw * R * 0.42;
    const headOffsetY = isMini ? 0 : -p.headPitch * R * 0.42;
    const roll = isMini ? 0 : -p.headRoll * 0.65;

    ctx.save();
    ctx.translate(headOffsetX, headOffsetY);
    ctx.rotate(roll);

    // Subtle warm cheek blush on joyful/happy/love/wink
    if (!isMini && (isHappy || isWink || isLove || isJoyful)) {
      for (const s of [-1, 1]) {
        const bx = s * R * 0.39;
        const by = R * 0.16;
        const bg = ctx.createRadialGradient(bx, by, 0, bx, by, R * 0.16);
        bg.addColorStop(0, day > 0.5 ? 'rgba(248, 128, 160, 0.28)' : 'rgba(255, 112, 144, 0.30)');
        bg.addColorStop(1, 'rgba(255, 112, 144, 0)');
        ctx.fillStyle = bg;
        ctx.beginPath();
        ctx.arc(bx, by, R * 0.16, 0, Math.PI * 2);
        ctx.fill();
      }
    }

    const sep = R * 0.295;
    const sqX = clamp(p.squashX, 0.72, 1.32);
    const sqY = clamp(p.squashY, 0.72, 1.32);

    for (const side of [-1, 1]) {
      const blink = side < 0 ? p.blinkL : p.blinkR;
      const ex = side * sep;
      let ey = -R * 0.015;
      if (isWink && side < 0) ey -= R * 0.014;
      if (isSkeptical) ey += side < 0 ? -R * 0.025 : R * 0.016;
      if (isThinking) ey += side < 0 ? -R * 0.02 : R * 0.014;
      if (isSleepy) ey += R * 0.024;
      if (isConfused) ey += side < 0 ? -R * 0.03 : R * 0.022;

      const eyeFill = isLove
        ? (day > 0.5 ? '#eb3d7a' : '#ff699e')
        : isDizzy
          ? (day > 0.5 ? '#6b47e0' : '#948fff')
          : day > 0.5
            ? pal.opalBase
            : pal.cyan;
      const eyeGlow = isLove
        ? 'rgba(255, 92, 146, 0.65)'
        : isDizzy
          ? 'rgba(130, 116, 255, 0.65)'
          : day > 0.5
            ? 'rgba(60, 110, 210, 0.22)'
            : pal.glow;

      ctx.save();
      ctx.translate(ex, ey);
      ctx.scale(sqX, sqY);

      if (!isMini) {
        ctx.shadowColor = eyeGlow;
        ctx.shadowBlur = day > 0.5 ? R * 0.08 : R * 0.24;
      }

      // 1. Smiling crescent (`Happy` or `Wink` right eye)
      if (isHappy || (isWink && side > 0)) {
        ctx.beginPath();
        ctx.arc(0, R * 0.05, R * 0.145, Math.PI * 1.15, Math.PI * 1.85);
        ctx.strokeStyle = day > 0.5 ? pal.opalBase : '#f5fbff';
        ctx.lineWidth = R * 0.068;
        ctx.lineCap = 'round';
        ctx.stroke();
      }
      // 2. Laughing `^ ^` chevrons (`Joyful`)
      else if (isJoyful) {
        const bounce = -R * 0.018 * Math.abs(Math.sin(t * 5.2));
        ctx.beginPath();
        ctx.moveTo(-R * 0.14, R * 0.055 + bounce);
        ctx.lineTo(0, -R * 0.075 + bounce);
        ctx.lineTo(R * 0.14, R * 0.055 + bounce);
        ctx.strokeStyle = day > 0.5 ? pal.opalBase : '#f6fcff';
        ctx.lineWidth = R * 0.064;
        ctx.lineCap = 'round';
        ctx.lineJoin = 'round';
        ctx.stroke();
      }
      // 3. 4-point gleaming stars (`Amazed`)
      else if (isAmazed) {
        const pulse = (0.96 + 0.045 * Math.sin(t * 3.8)) * Math.max(0.16, 1 - 0.84 * blink);
        ctx.save();
        ctx.rotate(0.08 * Math.sin(t * 1.5));
        drawStar4(ctx, 0, 0, R * 0.195 * pulse, 0.36);
        ctx.fillStyle = day > 0.5 ? pal.opalRim : '#f4fbff';
        ctx.fill();
        ctx.restore();
        if (!isMini && blink < 0.5) {
          drawStar4(ctx, side * R * 0.15, -R * 0.14, R * 0.046 * (0.76 + 0.24 * Math.sin(t * 4.6 + side)), 0.34);
          ctx.fillStyle = day > 0.5 ? pal.opalRim : pal.cyan;
          ctx.fill();
        }
      }
      // 4. Sculpted glossy hearts (`Love`)
      else if (isLove) {
        const beat = 1 + 0.055 * Math.pow(0.5 + 0.5 * Math.sin(t * 4.8), 3);
        ctx.save();
        ctx.scale(1, Math.max(0.18, 1 - 0.82 * blink));
        drawHeart(ctx, 0, 0, R * 0.17 * beat);
        const hg = ctx.createLinearGradient(0, -R * 0.16, 0, R * 0.16);
        hg.addColorStop(0, day > 0.5 ? '#ff6498' : '#ffdbe8');
        hg.addColorStop(1, day > 0.5 ? '#d42662' : '#ff4d88');
        ctx.fillStyle = hg;
        ctx.fill();
        ctx.restore();
      }
      // 5. Hypnotic counter-rotating spirals (`Dizzy`)
      else if (isDizzy) {
        drawSpiral(ctx, 0, 0, R * 0.16, side, t);
        ctx.strokeStyle = day > 0.5 ? '#6142e0' : '#d8d4ff';
        ctx.lineWidth = R * 0.032;
        ctx.lineCap = 'round';
        ctx.stroke();
      }
      // 6. Articulated sculpted oval lens (Curious, Wink left, Skeptical, Thinking, Sleepy, Confused, Surprised)
      else {
        let rx = R * 0.132;
        let ry = R * 0.204;
        if (isSurprised) {
          rx = R * 0.156;
          ry = R * 0.228;
        } else if (isSleepy) {
          rx = R * 0.14;
          ry = R * 0.115;
        } else if (isSkeptical && side > 0) {
          rx = R * 0.138;
          ry = R * 0.125;
        } else if (isThinking && side > 0) {
          rx = R * 0.126;
          ry = R * 0.152;
        } else if (isConfused) {
          rx = side < 0 ? R * 0.152 : R * 0.092;
          ry = side < 0 ? R * 0.218 : R * 0.098;
        }

        const openScale = Math.max(0.08, 1 - 0.92 * blink);
        const effRy = ry * openScale;

        const lg = ctx.createLinearGradient(0, -effRy, 0, effRy);
        if (day > 0.5) {
          lg.addColorStop(0, pal.opalBase);
          lg.addColorStop(0.75, pal.opalBase);
          lg.addColorStop(1, pal.opalRim);
        } else {
          lg.addColorStop(0, '#f7fcff');
          lg.addColorStop(0.55, '#e8f7ff');
          lg.addColorStop(1, eyeFill);
        }

        ctx.beginPath();
        ctx.ellipse(0, 0, rx, effRy, 0, 0, Math.PI * 2);
        ctx.fillStyle = lg;
        ctx.fill();

        // Crisp twin optical catchlights when eye is open
        if (blink < 0.45 && effRy > R * 0.06) {
          ctx.shadowBlur = 0;
          const gx = isMini ? 0 : p.gazeX * R * 0.042;
          const gy = isMini ? 0 : -p.gazeY * R * 0.042;
          const c1r = R * (isSurprised ? 0.05 : 0.038);
          ctx.fillStyle = day > 0.5 ? 'rgba(255, 255, 255, 0.95)' : 'rgba(255, 255, 255, 0.88)';
          ctx.beginPath();
          ctx.arc(-rx * 0.3 + gx, -effRy * 0.34 + gy, c1r, 0, Math.PI * 2);
          ctx.fill();
          if (!isMini) {
            ctx.fillStyle = day > 0.5 ? 'rgba(255, 255, 255, 0.65)' : 'rgba(255, 255, 255, 0.55)';
            ctx.beginPath();
            ctx.arc(rx * 0.28 + gx, effRy * 0.26 + gy, R * 0.018, 0, Math.PI * 2);
            ctx.fill();
          }
        }
      }
      ctx.restore();
    }
    ctx.restore();
  }

  ctx.restore();
}

export function renderCompanionOrb2D(ctx: CanvasRenderingContext2D, sizePx: number, p: Orb2DParams) {
  const half = sizePx * 0.5;
  const R = half * 0.985;
  const day = clamp(p.day, 0, 1);

  ctx.clearRect(0, 0, sizePx, sizePx);
  ctx.save();
  ctx.translate(half, half);

  // Clip strictly to the spherical Liquid Glass vessel
  ctx.beginPath();
  ctx.arc(0, 0, R, 0, Math.PI * 2);
  ctx.clip();

  // 1. Smoked Obsidian (Dark) <-> Ceramic Opal (Light) Vessel Body
  const vx = -R * 0.28 - (p.isMini ? 0 : p.headYaw * R * 0.08);
  const vy = -R * 0.36 + (p.isMini ? 0 : p.headPitch * R * 0.08);
  const bodyGrad = ctx.createRadialGradient(vx, vy, R * 0.06, 0, 0, R * 1.08);
  if (day > 0.5) {
    bodyGrad.addColorStop(0, '#fbfcfe');
    bodyGrad.addColorStop(0.55, '#eceff5');
    bodyGrad.addColorStop(1, '#cfd5e2');
  } else {
    bodyGrad.addColorStop(0, '#171c29');
    bodyGrad.addColorStop(0.55, '#090b11');
    bodyGrad.addColorStop(1, '#040508');
  }
  ctx.fillStyle = bodyGrad;
  ctx.fillRect(-half, -half, sizePx, sizePx);

  // Optional soft refracted backdrop hint when Refract is toggled on
  if (p.refract > 0.02 && !p.isMini) {
    ctx.save();
    ctx.globalAlpha = p.refract * 0.34;
    ctx.fillStyle = day > 0.5 ? '#1c202c' : '#e6edf8';
    ctx.font = `600 ${Math.round(R * 0.34)}px -apple-system, BlinkMacSystemFont, sans-serif`;
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';
    ctx.fillText('Superspace', -p.headYaw * R * 0.14, R * 0.42 + p.headPitch * R * 0.12);
    ctx.restore();
  }

  // Lower frosted pearl meniscus bowl
  const bowlGrad = ctx.createRadialGradient(0, R * 0.62, R * 0.05, 0, R * 0.52, R * 0.78);
  if (day > 0.5) {
    bowlGrad.addColorStop(0, 'rgba(255, 255, 255, 0.55)');
    bowlGrad.addColorStop(1, 'rgba(255, 255, 255, 0)');
  } else {
    bowlGrad.addColorStop(0, 'rgba(176, 198, 232, 0.16)');
    bowlGrad.addColorStop(1, 'rgba(176, 198, 232, 0)');
  }
  ctx.fillStyle = bowlGrad;
  ctx.fillRect(-half, -half, sizePx, sizePx);

  // 2. Projection field(s) with smooth morph blend
  const m = p.projA === p.projB ? 1 : clamp(p.morph, 0, 1);
  if (m >= 0.995 || p.projA === p.projB) {
    drawProjectionLayer(ctx, p.projB, R, p, 1);
  } else if (m <= 0.005) {
    drawProjectionLayer(ctx, p.projA, R, p, 1);
  } else {
    drawProjectionLayer(ctx, p.projA, R, p, 1 - m);
    drawProjectionLayer(ctx, p.projB, R, p, m);
  }

  // 3. Top studio softbox glass reflection (softly feathered — zero hard ellipse seam)
  ctx.save();
  ctx.translate(-R * 0.16, -R * 0.62);
  ctx.rotate(-0.2);
  ctx.scale(1.0, 0.48);
  const softbox = ctx.createRadialGradient(0, 0, R * 0.02, 0, 0, R * 0.52);
  softbox.addColorStop(0, day > 0.5 ? 'rgba(255, 255, 255, 0.72)' : 'rgba(236, 244, 255, 0.20)');
  softbox.addColorStop(0.5, day > 0.5 ? 'rgba(255, 255, 255, 0.24)' : 'rgba(220, 232, 255, 0.06)');
  softbox.addColorStop(1, 'rgba(255, 255, 255, 0)');
  ctx.fillStyle = softbox;
  ctx.beginPath();
  ctx.arc(0, 0, R * 0.52, 0, Math.PI * 2);
  ctx.fill();
  ctx.restore();

  // 4. Chromatic directional glass bevel rim
  const rimGrad = ctx.createLinearGradient(-R, -R * 0.85, R, R * 0.85);
  if (day > 0.5) {
    rimGrad.addColorStop(0, 'rgba(255, 255, 255, 0.92)');
    rimGrad.addColorStop(0.45, 'rgba(130, 158, 206, 0.24)');
    rimGrad.addColorStop(1, 'rgba(92, 108, 138, 0.42)');
  } else {
    rimGrad.addColorStop(0, 'rgba(130, 214, 255, 0.52)');
    rimGrad.addColorStop(0.5, 'rgba(240, 246, 255, 0.16)');
    rimGrad.addColorStop(1, 'rgba(255, 168, 102, 0.42)');
  }
  ctx.beginPath();
  ctx.arc(0, 0, R - Math.max(1, R * 0.014), 0, Math.PI * 2);
  ctx.strokeStyle = rimGrad;
  ctx.lineWidth = Math.max(1.2, R * 0.028);
  ctx.stroke();

  ctx.restore();
}
