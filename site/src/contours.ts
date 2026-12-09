// Quiet sculpted obsidian topographic Contours shader for the superspace.sh hero.
// Runs at capped 0.5x DPR for minimal GPU overhead, pauses when off-screen or hidden,
// and renders a single still frame when prefers-reduced-motion is enabled.

const VERT = `
attribute vec2 aPos;
varying vec2 vUv;
void main() {
  vUv = aPos * 0.5 + 0.5;
  gl_Position = vec4(aPos, 0.0, 1.0);
}
`;

const FRAG = `
precision mediump float;
varying vec2 vUv;
uniform float uTime;
uniform vec2 uRes;
uniform vec2 uPointer;

vec2 hash2(vec2 p) {
  p = vec2(dot(p, vec2(127.1, 311.7)), dot(p, vec2(269.5, 183.3)));
  return -1.0 + 2.0 * fract(sin(p) * 43758.5453123);
}

float noise(vec2 p) {
  vec2 i = floor(p);
  vec2 f = fract(p);
  vec2 u = f * f * (3.0 - 2.0 * f);
  return mix(
    mix(dot(hash2(i + vec2(0.0, 0.0)), f - vec2(0.0, 0.0)),
        dot(hash2(i + vec2(1.0, 0.0)), f - vec2(1.0, 0.0)), u.x),
    mix(dot(hash2(i + vec2(0.0, 1.0)), f - vec2(0.0, 1.0)),
        dot(hash2(i + vec2(1.0, 1.0)), f - vec2(1.0, 1.0)), u.x),
    u.y
  );
}

float fbm(vec2 p) {
  float v = 0.0;
  float a = 0.5;
  mat2 rot = mat2(0.80, -0.60, 0.60, 0.80);
  for (int i = 0; i < 4; i++) {
    v += a * noise(p);
    p = rot * p * 2.02 + vec2(1.7, 9.2);
    a *= 0.5;
  }
  return v;
}

float heightAt(vec2 p, float t) {
  vec2 q = vec2(fbm(p * 0.85 + vec2(t * 0.06, -t * 0.04)), fbm(p * 0.85 + vec2(-t * 0.05, t * 0.05) + 4.3));
  return fbm(p * 1.15 + q * 0.85 + vec2(t * 0.03, t * 0.02));
}

void main() {
  vec2 aspect = vec2(uRes.x / max(uRes.y, 1.0), 1.0);
  vec2 p = (vUv - 0.5) * aspect * 2.1 + uPointer * 0.09;
  float t = uTime;

  float h = heightAt(p, t);
  float e = 0.012;
  float hx = heightAt(p + vec2(e, 0.0), t);
  float hy = heightAt(p + vec2(0.0, e), t);
  vec3 normal = normalize(vec3((h - hx) * 18.0, (h - hy) * 18.0, 1.0));

  vec3 lightDir = normalize(vec3(-0.35, 0.55, 0.85));
  float diff = clamp(dot(normal, lightDir), 0.0, 1.0);
  float rim = pow(1.0 - max(normal.z, 0.0), 2.2);

  // Sculpted obsidian palette matching Superspace's calm dark atmosphere
  vec3 voidCol = vec3(0.035, 0.037, 0.047);
  vec3 slateCol = vec3(0.092, 0.118, 0.195);
  vec3 silkCol = vec3(0.165, 0.185, 0.290);

  vec3 col = mix(voidCol, slateCol, smoothstep(-0.35, 0.55, h) * 0.85 + diff * 0.25);
  col = mix(col, silkCol, rim * 0.55);

  // Subtle topographic contour hairlines
  float bands = h * 11.0;
  float lineDist = abs(fract(bands - 0.5) - 0.5);
  float line = 1.0 - smoothstep(0.018, 0.062, lineDist);
  col += vec3(0.56, 0.64, 0.86) * line * (0.14 + rim * 0.20);

  // Vertical vignette into deep obsidian page canvas (#09090b)
  float radial = smoothstep(1.25, 0.12, length((vUv - vec2(0.5, 0.34)) * vec2(1.1, 1.25)));
  float bottomFade = smoothstep(0.0, 0.38, vUv.y);
  col = mix(vec3(0.035, 0.035, 0.043), col, radial * bottomFade);

  gl_FragColor = vec4(col, 1.0);
}
`;

export function mountContoursHero(canvas: HTMLCanvasElement): () => void {
  const gl = canvas.getContext('webgl', { alpha: false, antialias: false, powerPreference: 'low-power' });
  if (!gl) return () => {};

  const compile = (type: number, src: string) => {
    const sh = gl.createShader(type);
    if (!sh) return null;
    gl.shaderSource(sh, src);
    gl.compileShader(sh);
    if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
      gl.deleteShader(sh);
      return null;
    }
    return sh;
  };

  const vs = compile(gl.VERTEX_SHADER, VERT);
  const fs = compile(gl.FRAGMENT_SHADER, FRAG);
  if (!vs || !fs) return () => {};

  const prog = gl.createProgram();
  if (!prog) return () => {};
  gl.attachShader(prog, vs);
  gl.attachShader(prog, fs);
  gl.linkProgram(prog);
  if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) return () => {};

  const buf = gl.createBuffer();
  gl.bindBuffer(gl.ARRAY_BUFFER, buf);
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), gl.STATIC_DRAW);

  const aPos = gl.getAttribLocation(prog, 'aPos');
  const uTime = gl.getUniformLocation(prog, 'uTime');
  const uRes = gl.getUniformLocation(prog, 'uRes');
  const uPointer = gl.getUniformLocation(prog, 'uPointer');

  const reduced = window.matchMedia?.('(prefers-reduced-motion: reduce)').matches ?? false;
  let raf = 0;
  let visible = true;
  let pointerX = 0;
  let pointerY = 0;
  let targetX = 0;
  let targetY = 0;
  const start = performance.now();

  const resize = () => {
    const rect = canvas.getBoundingClientRect();
    const scale = Math.min(window.devicePixelRatio || 1, 1.5) * 0.55;
    const w = Math.max(1, Math.floor(rect.width * scale));
    const h = Math.max(1, Math.floor(rect.height * scale));
    if (canvas.width !== w || canvas.height !== h) {
      canvas.width = w;
      canvas.height = h;
      gl.viewport(0, 0, w, h);
    }
  };

  const draw = (now: number) => {
    resize();
    pointerX += (targetX - pointerX) * 0.04;
    pointerY += (targetY - pointerY) * 0.04;
    gl.useProgram(prog);
    gl.bindBuffer(gl.ARRAY_BUFFER, buf);
    gl.enableVertexAttribArray(aPos);
    gl.vertexAttribPointer(aPos, 2, gl.FLOAT, false, 0, 0);
    gl.uniform1f(uTime, reduced ? 4.2 : (now - start) * 0.001);
    gl.uniform2f(uRes, canvas.width, canvas.height);
    gl.uniform2f(uPointer, pointerX, pointerY);
    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
  };

  const loop = (now: number) => {
    if (!visible || document.hidden) {
      raf = 0;
      return;
    }
    draw(now);
    if (!reduced) raf = requestAnimationFrame(loop);
  };

  const onPointer = (e: PointerEvent) => {
    targetX = (e.clientX / Math.max(window.innerWidth, 1) - 0.5) * 2;
    targetY = -(e.clientY / Math.max(window.innerHeight, 1) - 0.5) * 2;
  };

  const io = new IntersectionObserver(
    (entries) => {
      visible = entries[0]?.isIntersecting ?? true;
      if (visible && !raf && !reduced) raf = requestAnimationFrame(loop);
    },
    { threshold: 0.01 },
  );
  io.observe(canvas);

  const onVis = () => {
    if (!document.hidden && visible && !raf && !reduced) raf = requestAnimationFrame(loop);
  };

  window.addEventListener('pointermove', onPointer, { passive: true });
  window.addEventListener('resize', resize, { passive: true });
  document.addEventListener('visibilitychange', onVis);

  draw(performance.now());
  if (!reduced) raf = requestAnimationFrame(loop);

  return () => {
    if (raf) cancelAnimationFrame(raf);
    io.disconnect();
    window.removeEventListener('pointermove', onPointer);
    window.removeEventListener('resize', resize);
    document.removeEventListener('visibilitychange', onVis);
  };
}
