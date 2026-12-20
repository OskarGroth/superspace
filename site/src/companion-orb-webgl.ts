import { COMPANION_ORB_FS, COMPANION_ORB_VS } from './companion-orb-shaders';
import type { Orb2DParams } from './companion-orb-2d';

interface KHRParallelShaderCompile {
  readonly COMPLETION_STATUS_KHR: number;
}

const UNIFORM_NAMES = [
  'uBackdrop',
  'uProjA',
  'uProjB',
  'uMorph',
  'uEmoteA',
  'uEmoteB',
  'uEmoteMorph',
  'uEyeColor',
  'uBlinkLR',
  'uHeadRot',
  'uEyeGaze',
  'uEyeSquash',
  'uDizzy',
  'uTime',
  'uDay',
  'uRefract',
  'uSizePx',
  'uTilt',
  'uAudio',
] as const;

type UniformName = (typeof UNIFORM_NAMES)[number];

export interface DesktopWebGLOrbRenderer {
  readonly isReady: () => boolean;
  readonly isFailed: () => boolean;
  readonly pollCompile: () => 'compiling' | 'ready' | 'failed';
  readonly setTheme: (lightTheme: boolean) => void;
  readonly render: (heroPx: number, heroCssSize: number, params: Orb2DParams, tiltX: number, tiltY: number) => void;
}

/**
 * Desktop-only WebGL2 hero orb renderer.
 * Uses KHR_parallel_shader_compile + compile timeout guard so it never stalls the UI thread.
 */
export function createDesktopWebGLOrbRenderer(
  canvas: HTMLCanvasElement,
  initialLight: boolean,
  onContextLost: () => void,
  onContextRestored: () => void,
): DesktopWebGLOrbRenderer | null {
  let gl: WebGL2RenderingContext | null = null;
  let parallelExt: KHRParallelShaderCompile | null = null;
  let prog: WebGLProgram | null = null;
  let vsShader: WebGLShader | null = null;
  let fsShader: WebGLShader | null = null;
  let vao: WebGLVertexArrayObject | null = null;
  let bgTex: WebGLTexture | null = null;
  let U = {} as Record<UniformName, WebGLUniformLocation | null>;
  let state: 'compiling' | 'ready' | 'failed' = 'compiling';
  let compileStartedAt = performance.now();
  let currentLight = initialLight;

  const bgCanvas = document.createElement('canvas');
  bgCanvas.width = 256;
  bgCanvas.height = 256;

  const paintBackdrop = (lightTheme: boolean) => {
    currentLight = lightTheme;
    if (!gl || !bgTex || state !== 'ready') return;
    const ctx = bgCanvas.getContext('2d');
    if (!ctx) return;
    const grad = ctx.createLinearGradient(0, 0, 256, 256);
    if (lightTheme) {
      grad.addColorStop(0, '#e5e8ee');
      grad.addColorStop(0.55, '#f4f5f7');
      grad.addColorStop(1, '#d8dde6');
    } else {
      grad.addColorStop(0, '#14161d');
      grad.addColorStop(0.5, '#0b0c10');
      grad.addColorStop(1, '#1e212a');
    }
    ctx.fillStyle = grad;
    ctx.fillRect(0, 0, 256, 256);
    const rad = ctx.createRadialGradient(128, 180, 10, 128, 180, 130);
    rad.addColorStop(0, lightTheme ? 'rgba(255,255,255,0.85)' : 'rgba(180,196,220,0.22)');
    rad.addColorStop(1, 'rgba(0,0,0,0)');
    ctx.fillStyle = rad;
    ctx.fillRect(0, 0, 256, 256);
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';
    ctx.fillStyle = lightTheme ? 'rgba(20,22,28,0.58)' : 'rgba(244,245,248,0.66)';
    ctx.font = '600 32px -apple-system, BlinkMacSystemFont, "SF Pro Display", sans-serif';
    ctx.fillText('Superspace', 128, 189);
    ctx.fillStyle = lightTheme ? 'rgba(40,44,54,0.34)' : 'rgba(210,216,228,0.28)';
    ctx.font = '500 11px -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif';
    ctx.fillText('Companion Orb', 128, 73);
    gl.bindTexture(gl.TEXTURE_2D, bgTex);
    gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, 256, 256, gl.RGBA, gl.UNSIGNED_BYTE, bgCanvas);
  };

  const cleanupShaders = () => {
    if (!gl) return;
    if (vsShader) gl.deleteShader(vsShader);
    if (fsShader) gl.deleteShader(fsShader);
    vsShader = null;
    fsShader = null;
  };

  const startCompile = (): boolean => {
    try {
      gl =
        gl ||
        canvas.getContext('webgl2', {
          alpha: true,
          premultipliedAlpha: true,
          antialias: false,
          depth: false,
          stencil: false,
          powerPreference: 'default',
        });
      if (!gl) {
        state = 'failed';
        return false;
      }
      parallelExt = gl.getExtension('KHR_parallel_shader_compile') as KHRParallelShaderCompile | null;
      vsShader = gl.createShader(gl.VERTEX_SHADER);
      fsShader = gl.createShader(gl.FRAGMENT_SHADER);
      prog = gl.createProgram();
      if (!vsShader || !fsShader || !prog) {
        state = 'failed';
        return false;
      }
      gl.shaderSource(vsShader, COMPANION_ORB_VS);
      gl.compileShader(vsShader);
      gl.shaderSource(fsShader, COMPANION_ORB_FS);
      gl.compileShader(fsShader);
      gl.attachShader(prog, vsShader);
      gl.attachShader(prog, fsShader);
      gl.linkProgram(prog);
      compileStartedAt = performance.now();
      state = 'compiling';
      return true;
    } catch {
      state = 'failed';
      return false;
    }
  };

  if (!startCompile()) return null;

  canvas.addEventListener('webglcontextlost', (e) => {
    e.preventDefault();
    prog = null;
    vao = null;
    bgTex = null;
    state = 'failed';
    onContextLost();
  });

  canvas.addEventListener('webglcontextrestored', () => {
    if (startCompile()) {
      onContextRestored();
    }
  });

  return {
    isReady: () => state === 'ready',
    isFailed: () => state === 'failed',
    pollCompile() {
      if (state !== 'compiling') return state;
      if (!gl || !prog) {
        state = 'failed';
        return state;
      }
      // Bail cleanly back to 2D if a slow/software driver takes > 3.5s to compile
      if (performance.now() - compileStartedAt > 3500) {
        cleanupShaders();
        gl.deleteProgram(prog);
        prog = null;
        state = 'failed';
        return state;
      }
      try {
        if (parallelExt && !gl.getProgramParameter(prog, parallelExt.COMPLETION_STATUS_KHR)) {
          return 'compiling';
        }
        if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
          cleanupShaders();
          gl.deleteProgram(prog);
          prog = null;
          state = 'failed';
          return state;
        }
        cleanupShaders();
        gl.useProgram(prog);
        vao = gl.createVertexArray();
        gl.bindVertexArray(vao);
        gl.disable(gl.DEPTH_TEST);
        gl.disable(gl.BLEND);
        gl.clearColor(0, 0, 0, 0);

        U = {} as Record<UniformName, WebGLUniformLocation | null>;
        for (const name of UNIFORM_NAMES) {
          U[name] = gl.getUniformLocation(prog, name);
        }

        bgTex = gl.createTexture();
        gl.activeTexture(gl.TEXTURE0);
        gl.bindTexture(gl.TEXTURE_2D, bgTex);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        gl.texStorage2D(gl.TEXTURE_2D, 1, gl.RGBA8, 256, 256);
        gl.uniform1i(U.uBackdrop, 0);

        state = 'ready';
        paintBackdrop(currentLight);
        return 'ready';
      } catch {
        state = 'failed';
        return state;
      }
    },
    setTheme(lightTheme: boolean) {
      paintBackdrop(lightTheme);
    },
    render(heroPx, heroCssSize, p, tiltX, tiltY) {
      if (!gl || state !== 'ready') return;
      if (canvas.width !== heroPx || canvas.height !== heroPx) {
        canvas.width = heroPx;
        canvas.height = heroPx;
      }
      gl.viewport(0, 0, heroPx, heroPx);
      gl.clear(gl.COLOR_BUFFER_BIT);
      gl.uniform1f(U.uTime, p.time);
      gl.uniform1f(U.uDay, p.day);
      gl.uniform1i(U.uProjA, p.projA);
      gl.uniform1i(U.uProjB, p.projB);
      gl.uniform1f(U.uMorph, p.morph);
      gl.uniform1i(U.uEmoteA, p.emoteA);
      gl.uniform1i(U.uEmoteB, p.emoteB);
      gl.uniform1f(U.uEmoteMorph, p.emoteMorph);
      gl.uniform1i(U.uEyeColor, p.eyeColor);
      gl.uniform2f(U.uBlinkLR, p.blinkL, p.blinkR);
      gl.uniform2f(U.uEyeSquash, p.squashX, p.squashY);
      gl.uniform1f(U.uRefract, p.refract);
      gl.uniform1f(U.uSizePx, heroCssSize);
      gl.uniform2f(U.uTilt, tiltX, tiltY);
      gl.uniform3f(U.uHeadRot, p.headYaw, p.headPitch, p.headRoll);
      gl.uniform2f(U.uEyeGaze, p.gazeX, p.gazeY);
      gl.uniform1f(U.uDizzy, p.dizzy);
      gl.uniform4f(U.uAudio, p.audio[0] || 0, p.audio[1] || 0, p.audio[2] || 0, p.audio[3] || 0);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
    },
  };
}
