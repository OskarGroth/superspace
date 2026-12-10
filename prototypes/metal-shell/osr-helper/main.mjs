// Isolated, zero-window Chromium OSR helper for Superspace Metal.
// Renders live HTML/CSS/JS/Canvas directly on Apple GPU into Chromium's IOSurface
// (`offscreen: { useSharedTexture: true }`) and forwards the Mach port zero-copy to Metal.
//
// Security invariants (AGENTS.md):
// - `sandbox: true`, `contextIsolation: true`, `nodeIntegration: false`, `webSecurity: true`
// - Only loads `data:text/html` (sandboxed artifact HTML) or loopback / Tailscale URLs
// - Denies external popup windows and unexpected navigations

import { app, BrowserWindow } from 'electron';
import { createRequire } from 'node:module';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import readline from 'node:readline';

const require = createRequire(import.meta.url);
const __dirname = dirname(fileURLToPath(import.meta.url));
const sender = require(join(__dirname, 'iosurface_sender.node'));

function parseArgs(argv) {
  const out = { width: 820, height: 760, fps: 60 };
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--width' && argv[i + 1]) out.width = Math.max(120, Math.min(3840, parseInt(argv[++i], 10) || 820));
    else if (argv[i] === '--height' && argv[i + 1]) out.height = Math.max(120, Math.min(2400, parseInt(argv[++i], 10) || 760));
    else if (argv[i] === '--fps' && argv[i + 1]) out.fps = Math.max(15, Math.min(120, parseInt(argv[++i], 10) || 60));
  }
  return out;
}

const cfg = parseArgs(process.argv);

function isRealTailnetHost(hostname) {
  const h = String(hostname || '').toLowerCase();
  return h.length > 7 && h.endsWith('.ts.net') && h[h.length - 8] !== '.';
}

function isAllowedURL(raw) {
  try {
    const u = new URL(raw);
    if (u.protocol === 'http:' && (u.hostname === 'localhost' || u.hostname === '127.0.0.1')) return true;
    if (u.protocol === 'https:' && isRealTailnetHost(u.hostname)) return true;
    return false;
  } catch {
    return false;
  }
}

function isAllowedRequestURL(raw, mode) {
  try {
    const u = new URL(raw);
    if (u.protocol === 'data:' || u.protocol === 'blob:') return true;
    if (mode === 'html') return false;
    if (u.protocol === 'http:' && (u.hostname === 'localhost' || u.hostname === '127.0.0.1')) return true;
    if (u.protocol === 'https:' && isRealTailnetHost(u.hostname)) return true;
    return false;
  } catch {
    return false;
  }
}

function emit(obj) {
  try {
    process.stdout.write(JSON.stringify(obj) + '\n');
  } catch {
    // Parent closed pipe
  }
}

// Keep helper invisible (no Dock icon, no menu bar takeover)
app.dock?.hide();

app.whenReady().then(() => {
  let authenticated = false;
  let currentMode = 'html';
  let expectedDataUrl = '';

  const win = new BrowserWindow({
    width: cfg.width,
    height: cfg.height,
    show: false,
    frame: false,
    transparent: false,
    backgroundColor: '#06080f',
    webPreferences: {
      partition: 'osr-ephemeral',
      offscreen: { useSharedTexture: true },
      sandbox: true,
      contextIsolation: true,
      nodeIntegration: false,
      webSecurity: true,
      backgroundThrottling: false,
    },
  });

  const sess = win.webContents.session;
  sess.setPermissionRequestHandler((_wc, _perm, cb) => cb(false));
  sess.webRequest.onBeforeRequest((details, cb) => {
    const ok = isAllowedRequestURL(details.url, currentMode);
    cb({ cancel: !ok });
  });

  win.webContents.setFrameRate(cfg.fps);
  win.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  win.webContents.on('will-navigate', (e, url) => {
    if (currentMode === 'html' || !isAllowedURL(url)) {
      e.preventDefault();
    }
  });
  win.webContents.on('will-redirect', (e, url) => {
    if (currentMode === 'html' || !isAllowedURL(url)) {
      e.preventDefault();
    }
  });
  win.webContents.on('will-frame-navigate', (details) => {
    const url = details?.url || '';
    if (currentMode === 'html') {
      if (!details.isMainFrame || url !== expectedDataUrl) {
        details.preventDefault();
      }
    } else if (!isAllowedURL(url)) {
      details.preventDefault();
    }
  });

  let generation = 0;
  const pendingTextures = new Map();
  const MAX_INFLIGHT_TEXTURES = 3;

  win.webContents.on('paint', (event) => {
    const tex = event.texture;
    if (!tex) return;
    if (!authenticated || !tex.textureInfo?.handle?.ioSurface) {
      try { tex.release(); } catch {}
      return;
    }

    if (pendingTextures.size >= MAX_INFLIGHT_TEXTURES) {
      // Backpressure: drop & release the incoming texture so in-flight textures Metal is blitting stay valid
      try { tex.release(); } catch {}
      return;
    }

    const gen = ++generation;
    const vis = tex.textureInfo.visibleRect;
    const coded = tex.textureInfo.codedSize;
    const w = (vis && vis.width > 0 ? vis.width : coded?.width) || cfg.width;
    const h = (vis && vis.height > 0 ? vis.height : coded?.height) || cfg.height;

    const ok = sender.sendSurface(tex.textureInfo.handle.ioSurface, w, h, gen);
    if (ok) {
      pendingTextures.set(gen, tex);
    } else {
      try { tex.release(); } catch {}
    }
  });

  const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
  rl.on('line', (line) => {
    if (!line.trim()) return;
    let cmd;
    try { cmd = JSON.parse(line); } catch { return; }

    if (cmd.type === 'auth') {
      if (authenticated) return;
      const service = typeof cmd.service === 'string' ? cmd.service : '';
      const token = typeof cmd.token === 'string' ? cmd.token : '';
      if (!service || token.length < 32) {
        emit({ type: 'error', message: 'Invalid auth payload' });
        app.quit();
        return;
      }
      const connected = sender.connect(service, token);
      if (!connected) {
        emit({ type: 'error', message: 'Mach bootstrap lookup failed for ' + service });
        app.quit();
        return;
      }
      authenticated = true;
      emit({ type: 'ready', width: cfg.width, height: cfg.height });
      return;
    }

    if (cmd.type === 'quit') {
      for (const t of pendingTextures.values()) { try { t.release(); } catch {} }
      pendingTextures.clear();
      app.quit();
      return;
    }

    if (!authenticated) return;

    switch (cmd.type) {
      case 'ack': {
        const g = Number(cmd.gen);
        const tex = pendingTextures.get(g);
        if (tex) {
          pendingTextures.delete(g);
          try { tex.release(); } catch {}
        }
        break;
      }
      case 'loadHTML': {
        currentMode = 'html';
        const html = typeof cmd.html === 'string' ? cmd.html : '';
        const dataUrl = 'data:text/html;charset=utf-8,' + encodeURIComponent(html);
        expectedDataUrl = dataUrl;
        win.loadURL(dataUrl).catch(() => {});
        break;
      }
      case 'loadURL': {
        if (typeof cmd.url === 'string' && isAllowedURL(cmd.url)) {
          currentMode = 'url';
          expectedDataUrl = '';
          win.loadURL(cmd.url).catch(() => {});
        }
        break;
      }
      case 'resize': {
        const w = Math.max(120, Math.min(3840, Math.round(Number(cmd.width) || 820)));
        const h = Math.max(120, Math.min(2400, Math.round(Number(cmd.height) || 760)));
        win.setContentSize(w, h);
        win.webContents.invalidate();
        break;
      }
      case 'mouseMove': {
        win.webContents.sendInputEvent({
          type: 'mouseMove',
          x: Math.round(Number(cmd.x) || 0),
          y: Math.round(Number(cmd.y) || 0),
        });
        break;
      }
      case 'mouseDown': {
        win.webContents.sendInputEvent({
          type: 'mouseDown',
          x: Math.round(Number(cmd.x) || 0),
          y: Math.round(Number(cmd.y) || 0),
          button: 'left',
          clickCount: Number(cmd.clickCount) || 1,
        });
        break;
      }
      case 'mouseUp': {
        win.webContents.sendInputEvent({
          type: 'mouseUp',
          x: Math.round(Number(cmd.x) || 0),
          y: Math.round(Number(cmd.y) || 0),
          button: 'left',
          clickCount: Number(cmd.clickCount) || 1,
        });
        break;
      }
      case 'mouseWheel': {
        win.webContents.sendInputEvent({
          type: 'mouseWheel',
          x: Math.round(Number(cmd.x) || 0),
          y: Math.round(Number(cmd.y) || 0),
          deltaX: Math.round(Number(cmd.deltaX) || 0),
          deltaY: Math.round(Number(cmd.deltaY) || 0),
          canScroll: true,
        });
        break;
      }
    }
  });

  rl.on('close', () => {
    for (const t of pendingTextures.values()) { try { t.release(); } catch {} }
    pendingTextures.clear();
    app.quit();
  });
});
