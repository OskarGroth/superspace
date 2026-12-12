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
import { buildVisualDocument, INTERACTIVE_SANDBOX_CSP, SANDBOX_CSP } from './visual-sandbox.mjs';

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

const STATIC_HTML_SANDBOX_CSP = SANDBOX_CSP;
const INTERACTIVE_HTML_SANDBOX_CSP = INTERACTIVE_SANDBOX_CSP;

function isLoopbackHost(hostname) {
  const h = String(hostname || '').toLowerCase();
  if (h === 'localhost' || h === '127.0.0.1') return true;
  // RFC 6761 single-label loopback subdomain (used by Superspace's separate-origin preview proxy: p<token>.localhost)
  return /^[a-z0-9-]+\.localhost$/.test(h);
}

function isRealTailnetHost(hostname) {
  const h = String(hostname || '').toLowerCase();
  if (h.length <= 7 || !h.endsWith('.ts.net')) return false;
  const prefix = h.slice(0, -7);
  if (!prefix || prefix.startsWith('.') || prefix.endsWith('.')) return false;
  return /^[a-z0-9.-]+$/.test(prefix);
}

function effectivePort(u) {
  if (u.port) return u.port;
  return u.protocol === 'https:' || u.protocol === 'wss:' ? '443' : '80';
}

/** Validates an explicit preview target URL and returns its exact origin, or null if disallowed. */
function allowedPreviewOriginFor(raw) {
  try {
    const u = new URL(raw);
    if (u.origin === 'null') return null;
    if (u.username || u.password) return null;
    if (u.protocol === 'http:' && isLoopbackHost(u.hostname)) return u.origin;
    if (u.protocol === 'https:' && isRealTailnetHost(u.hostname)) return u.origin;
    return null;
  } catch {
    return null;
  }
}

/** Strictly pins navigations in 'url' mode to the exact activeAllowedOrigin. */
function isAllowedURL(raw, activeAllowedOrigin) {
  if (!activeAllowedOrigin) return false;
  try {
    const u = new URL(raw);
    if (u.protocol !== 'http:' && u.protocol !== 'https:') return false;
    return u.origin === activeAllowedOrigin;
  } catch {
    return false;
  }
}

/**
 * Mode-gated + active-origin-pinned request filter:
 * - 'html' mode: ONLY `data:`, `blob:`, and internal `about:blank` unload.
 * - 'url' mode: ONLY `data:`, `blob:`, `about:blank`, and `http:`/`https:`/`ws:`/`wss:`
 *   matching the exact `activeAllowedOrigin` host+port (never arbitrary other localhost ports or *.ts.net hosts).
 */
function isAllowedRequestURL(raw, mode, activeAllowedOrigin) {
  if (raw === 'about:blank') return true;
  try {
    const u = new URL(raw);
    if (u.protocol === 'data:' || u.protocol === 'blob:') return true;
    if (mode === 'html') return false;
    if (!activeAllowedOrigin) return false;
    const allowed = new URL(activeAllowedOrigin);
    if (u.protocol === 'http:' || u.protocol === 'https:') {
      return u.origin === activeAllowedOrigin;
    }
    if (u.protocol === 'ws:' || u.protocol === 'wss:') {
      const expectedWsProto = allowed.protocol === 'https:' ? 'wss:' : 'ws:';
      return (
        u.protocol === expectedWsProto &&
        u.hostname === allowed.hostname &&
        effectivePort(u) === effectivePort(allowed)
      );
    }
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
  let activeHtmlCsp = STATIC_HTML_SANDBOX_CSP;
  let activeInteractive = false;
  let activeAppearance = 'system';
  let pendingRestoreScrollY = 0;
  let activeAllowedOrigin = '';
  let pendingAllowedOrigin = '';
  let stagedOriginNavEpoch = 0;
  let expectedDataUrl = '';
  let transitioningToBlank = false;
  let surfaceCleared = true;
  let loadSeq = 0;
  let originSeq = 0;
  let currentNavEpoch = 0;
  let activeLoadedNavEpoch = 0;
  let loadingLoadSeq = 0;
  let loadingNavEpoch = 0;
  let frameSeqInNav = 0;
  const NAV_EPOCH_STRIDE = 4294967296; // 2^32: packs (navEpoch << 32) | frameSeq inside exact 53-bit IEEE-754 integer
  let loadChain = Promise.resolve();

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
    const ok = isAllowedRequestURL(details.url, currentMode, activeAllowedOrigin);
    cb({ cancel: !ok });
  });
  sess.webRequest.onHeadersReceived((details, cb) => {
    if (currentMode === 'html') {
      const headers = { ...(details.responseHeaders || {}) };
      for (const k of Object.keys(headers)) {
        const lower = k.toLowerCase();
        if (lower === 'content-security-policy' || lower === 'content-security-policy-report-only') {
          delete headers[k];
        }
      }
      headers['Content-Security-Policy'] = [activeHtmlCsp];
      cb({ responseHeaders: headers });
    } else {
      cb({ responseHeaders: details.responseHeaders });
    }
  });

  win.webContents.setFrameRate(cfg.fps);
  win.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  win.webContents.on('will-navigate', (e, url) => {
    if (transitioningToBlank && url === 'about:blank') return;
    if (currentMode === 'html' || !isAllowedURL(url, activeAllowedOrigin)) {
      e.preventDefault();
    }
  });
  win.webContents.on('will-redirect', (e, url) => {
    if (currentMode === 'html' || !isAllowedURL(url, activeAllowedOrigin)) {
      e.preventDefault();
    }
  });
  win.webContents.on('will-frame-navigate', (details) => {
    const url = details?.url || '';
    if (transitioningToBlank && details.isMainFrame && url === 'about:blank') {
      return;
    }
    if (currentMode === 'html') {
      if (!details.isMainFrame || url !== expectedDataUrl) {
        details.preventDefault();
      }
    } else if (!isAllowedURL(url, activeAllowedOrigin)) {
      details.preventDefault();
    }
  });

  const pendingTextures = new Map();
  const MAX_INFLIGHT_TEXTURES = 4;

  // Coalesced resize pipeline state (drains queued resize lines in a single stdin chunk
  // and emits `resizeAck` once Chromium paints the resized surface or when size is unchanged).
  let appliedWidth = cfg.width;
  let appliedHeight = cfg.height;
  let pendingResize = null;
  let resizeScheduled = false;
  let pendingResizeAckSeq = 0;
  let resizeFallbackTimer = null;

  const ALLOWED_INPUT_MODIFIERS = new Set([
    'shift', 'control', 'ctrl', 'alt', 'meta', 'command', 'cmd',
    'isKeypad', 'isAutoRepeat', 'leftButtonDown', 'middleButtonDown', 'rightButtonDown',
    'capsLock', 'numLock', 'left', 'right',
  ]);

  function sanitizeModifiers(raw) {
    if (!Array.isArray(raw) || raw.length === 0) return [];
    return raw.filter((m) => typeof m === 'string' && ALLOWED_INPUT_MODIFIERS.has(m));
  }

  function sanitizeButton(raw) {
    return raw === 'right' || raw === 'middle' ? raw : 'left';
  }

  function clearResizeTimers() {
    if (resizeFallbackTimer) {
      clearTimeout(resizeFallbackTimer);
      resizeFallbackTimer = null;
    }
  }

  function flushPendingResize() {
    resizeScheduled = false;
    const req = pendingResize;
    pendingResize = null;
    if (!req || win.isDestroyed()) return;

    const { width: w, height: h, seq, forceInvalidate } = req;
    if (w === appliedWidth && h === appliedHeight && !forceInvalidate) {
      // Already at the exact target dimensions — ack immediately to unblock Swift's in-flight gate.
      if (seq > 0) {
        emit({ type: 'resizeAck', seq, width: w, height: h });
      }
      return;
    }

    const sizeChanged = w !== appliedWidth || h !== appliedHeight;
    appliedWidth = w;
    appliedHeight = h;
    if (seq > 0) {
      pendingResizeAckSeq = seq;
    }

    if (sizeChanged) {
      // On frameless offscreen windows (`frame: false`), `setSize(w, h, false)` avoids AppKit
      // content-rect frame conversion and disables macOS resize animation overhead while directly
      // notifying Chromium's RenderWidgetHostViewOSR to reflow & composite at the new size.
      win.setSize(w, h, false);
    }

    // Never call synchronous `invalidate()` right after `setSize()` (which causes a redundant
    // double-paint at the old/intermediate layout). Only invalidate if explicitly requested
    // (e.g. backing scale change) or as a 45ms safety fallback if a static document didn't repaint.
    clearResizeTimers();
    if (forceInvalidate && !sizeChanged) {
      try { win.webContents.invalidate(); } catch {}
    } else {
      const expectedSeq = seq;
      resizeFallbackTimer = setTimeout(() => {
        resizeFallbackTimer = null;
        if (!win.isDestroyed() && expectedSeq > 0 && pendingResizeAckSeq === expectedSeq) {
          try { win.webContents.invalidate(); } catch {}
        }
      }, 45);
    }
  }

  function stopActiveLoad() {
    try {
      if (!win.isDestroyed()) {
        win.webContents.stop();
      }
    } catch {}
  }

  function resolveNextNavEpoch(requestedNavEpoch, { allowStagedEqual = false, forceAdvance = false } = {}) {
    const n = Number(requestedNavEpoch);
    if (Number.isSafeInteger(n) && n > 0) {
      if (n > currentNavEpoch) return n;
      if (allowStagedEqual && n === currentNavEpoch && stagedOriginNavEpoch === n) return n;
      if (forceAdvance) return currentNavEpoch + 1;
      return null;
    }
    return currentNavEpoch + 1;
  }

  function revokeAndClearSynchronously(nextNavEpoch, stagedOrigin = '', stagedNavEpoch = 0) {
    currentNavEpoch = nextNavEpoch;
    activeLoadedNavEpoch = 0;
    loadingLoadSeq = 0;
    loadingNavEpoch = 0;
    currentMode = 'html';
    activeAllowedOrigin = '';
    pendingAllowedOrigin = stagedOrigin;
    stagedOriginNavEpoch = stagedNavEpoch;
    surfaceCleared = true;
    expectedDataUrl = 'about:blank';
    stopActiveLoad();
  }

  function markDocumentReady(seq, navEpoch, forceInvalidate = false) {
    if (transitioningToBlank) return;
    if (seq <= 0 || navEpoch <= 0) return;
    if (seq !== loadSeq || navEpoch !== currentNavEpoch) return;
    if (loadingLoadSeq !== seq || loadingNavEpoch !== navEpoch) return;
    let curUrl = '';
    try {
      curUrl = win.isDestroyed() ? '' : (win.webContents.getURL() || '');
    } catch {
      curUrl = '';
    }
    if (currentMode === 'html') {
      if (!curUrl.startsWith('data:text/html')) return;
    } else {
      if (!isAllowedURL(curUrl, activeAllowedOrigin)) return;
    }
    if (activeLoadedNavEpoch !== navEpoch) {
      activeLoadedNavEpoch = navEpoch;
      frameSeqInNav = 0;
      surfaceCleared = false;
      try {
        if (!win.isDestroyed()) win.webContents.invalidate();
      } catch {}
    } else if (forceInvalidate) {
      try {
        if (!win.isDestroyed()) win.webContents.invalidate();
      } catch {}
    }
  }

  win.webContents.on('dom-ready', () => {
    markDocumentReady(loadingLoadSeq, loadingNavEpoch, false);
  });

  win.webContents.on('did-finish-load', () => {
    const seq = loadingLoadSeq;
    const navEpoch = loadingNavEpoch;
    const restoreY = pendingRestoreScrollY;
    pendingRestoreScrollY = 0;
    if (restoreY > 0 && currentMode === 'html' && activeInteractive && !win.isDestroyed()) {
      win.webContents
        .executeJavaScript(`try { window.scrollTo(0, ${Math.max(0, Math.round(restoreY))}); } catch {}`)
        .catch(() => {});
    }
    markDocumentReady(seq, navEpoch, true);
    if (loadingLoadSeq === seq && loadingNavEpoch === navEpoch) {
      loadingLoadSeq = 0;
      loadingNavEpoch = 0;
    }
  });

  win.webContents.on('did-fail-load', (_event, errorCode, errorDescription, _validatedURL, isMainFrame) => {
    if (!isMainFrame || errorCode === -3 || transitioningToBlank) return;
    if (loadingLoadSeq > 0 && loadingLoadSeq === loadSeq && loadingNavEpoch === currentNavEpoch) {
      loadingLoadSeq = 0;
      loadingNavEpoch = 0;
      surfaceCleared = true;
      activeLoadedNavEpoch = 0;
      emit({ type: 'error', message: `Load failed (${errorCode}): ${errorDescription || 'unknown error'}` });
    }
  });

  win.webContents.on('paint', (event) => {
    const tex = event.texture;
    if (!tex) return;
    if (
      !authenticated ||
      transitioningToBlank ||
      surfaceCleared ||
      currentNavEpoch === 0 ||
      activeLoadedNavEpoch !== currentNavEpoch ||
      !tex.textureInfo?.handle?.ioSurface
    ) {
      try { tex.release(); } catch {}
      return;
    }

    if (pendingTextures.size >= MAX_INFLIGHT_TEXTURES) {
      // Backpressure: drop & release the incoming texture so in-flight textures Metal is blitting stay valid
      try { tex.release(); } catch {}
      return;
    }

    frameSeqInNav += 1;
    const gen = activeLoadedNavEpoch * NAV_EPOCH_STRIDE + frameSeqInNav;
    const vis = tex.textureInfo.visibleRect;
    const coded = tex.textureInfo.codedSize;
    const w = (vis && vis.width > 0 ? vis.width : coded?.width) || cfg.width;
    const h = (vis && vis.height > 0 ? vis.height : coded?.height) || cfg.height;

    const ok = sender.sendSurface(tex.textureInfo.handle.ioSurface, w, h, gen);
    if (ok) {
      pendingTextures.set(gen, tex);
      if (pendingResizeAckSeq > 0) {
        const ackSeq = pendingResizeAckSeq;
        pendingResizeAckSeq = 0;
        clearResizeTimers();
        emit({ type: 'resizeAck', seq: ackSeq, width: w, height: h });
      }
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
      clearResizeTimers();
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
      case 'clearOrigin': {
        const targetNavEpoch = resolveNextNavEpoch(cmd.navEpoch, { forceAdvance: true });
        const seq = ++loadSeq;
        originSeq++;
        // Immediately & synchronously revoke origin, suppress paint, and abort any in-flight load.
        revokeAndClearSynchronously(targetNavEpoch);
        loadChain = loadChain.then(async () => {
          if (seq !== loadSeq || targetNavEpoch !== currentNavEpoch) return;
          transitioningToBlank = true;
          expectedDataUrl = 'about:blank';
          try { await win.loadURL('about:blank'); } catch {}
          transitioningToBlank = false;
        });
        break;
      }
      case 'setAllowedOrigin': {
        const nextOrigin = typeof cmd.origin === 'string' ? allowedPreviewOriginFor(cmd.origin) : null;
        if (!nextOrigin) {
          const targetNavEpoch = resolveNextNavEpoch(cmd.navEpoch, { forceAdvance: true });
          const seq = ++loadSeq;
          originSeq++;
          revokeAndClearSynchronously(targetNavEpoch);
          emit({ type: 'error', message: 'Blocked disallowed preview origin' });
          loadChain = loadChain.then(async () => {
            if (seq !== loadSeq || targetNavEpoch !== currentNavEpoch) return;
            transitioningToBlank = true;
            expectedDataUrl = 'about:blank';
            try { await win.loadURL('about:blank'); } catch {}
            transitioningToBlank = false;
          });
          break;
        }
        const targetNavEpoch = resolveNextNavEpoch(cmd.navEpoch);
        if (targetNavEpoch === null) break;
        // Fail closed immediately & synchronously on origin change: revoke active origin, suppress paint, abort in-flight load.
        loadSeq++;
        const myOriginSeq = ++originSeq;
        revokeAndClearSynchronously(targetNavEpoch, nextOrigin, targetNavEpoch);
        loadChain = loadChain.then(async () => {
          if (myOriginSeq !== originSeq || targetNavEpoch !== currentNavEpoch) return;
          transitioningToBlank = true;
          expectedDataUrl = 'about:blank';
          try { await win.loadURL('about:blank'); } catch {}
          transitioningToBlank = false;
        });
        break;
      }
      case 'updateTheme': {
        if (currentMode !== 'html' || !activeInteractive || activeAppearance === 'custom' || win.isDestroyed()) break;
        const nextScheme = cmd.scheme === 'light' ? 'light' : 'dark';
        const charts =
          nextScheme === 'dark'
            ? ['#0a84ff', '#30d158', '#ff9f0a', '#bf5af2', '#ff375f', '#64d2ff']
            : ['#0071e3', '#248a3d', '#c96a00', '#8944ab', '#d70015', '#007aff'];
        const js = `(() => {
          const r = document.documentElement;
          r.dataset.theme = ${JSON.stringify(nextScheme)};
          r.style.colorScheme = ${JSON.stringify(nextScheme)};
          const c = ${JSON.stringify(charts)};
          for (let i = 0; i < c.length; i++) r.style.setProperty('--chart-' + (i + 1), c[i]);
        })();`;
        win.webContents
          .executeJavaScript(js)
          .then(() => {
            if (!win.isDestroyed()) win.webContents.invalidate();
          })
          .catch(() => {});
        break;
      }
      case 'loadVisual':
      case 'loadHTML': {
        const targetNavEpoch = resolveNextNavEpoch(cmd.navEpoch);
        if (targetNavEpoch === null) break;
        const wasUrlMode = currentMode !== 'html';
        const wasInteractiveHtml = !wasUrlMode && activeInteractive;
        const preserveScroll = cmd.type === 'loadVisual' && cmd.preserveScroll === true && wasInteractiveHtml && cmd.interactive === true;
        const seq = ++loadSeq;
        originSeq++;
        let html = '';
        let nextInteractive = false;
        let nextAppearance = 'system';
        if (cmd.type === 'loadVisual') {
          const rawHtml = typeof cmd.rawHtml === 'string' ? cmd.rawHtml : '';
          nextInteractive = cmd.interactive === true;
          const appearance = cmd.appearance === 'system' || cmd.appearance === 'custom' ? cmd.appearance : undefined;
          const scheme = cmd.scheme === 'light' ? 'light' : 'dark';
          const built = buildVisualDocument({
            rawHtml,
            interactive: nextInteractive,
            appearance,
            scheme,
            opaqueBackground: true,
          });
          html = built.html;
          activeHtmlCsp = built.csp;
          nextAppearance = built.appearance;
        } else {
          html = typeof cmd.html === 'string' ? cmd.html : '';
          nextInteractive = cmd.interactive === true;
          activeHtmlCsp = nextInteractive ? INTERACTIVE_HTML_SANDBOX_CSP : STATIC_HTML_SANDBOX_CSP;
          nextAppearance = 'system';
        }
        const dataUrl = 'data:text/html;charset=utf-8,' + encodeURIComponent(html);
        if (!preserveScroll) {
          // Immediately cancel any hung prior URL/preview load synchronously BEFORE chaining.
          revokeAndClearSynchronously(targetNavEpoch);
          activeInteractive = nextInteractive;
          activeAppearance = nextAppearance;
          pendingRestoreScrollY = 0;
        } else {
          // Immediately advance currentNavEpoch so any older load in the queue aborts right away.
          currentNavEpoch = targetNavEpoch;
        }
        loadChain = loadChain.then(async () => {
          if (seq !== loadSeq || targetNavEpoch !== currentNavEpoch) return;
          if (preserveScroll) {
            let capturedScrollY = 0;
            if (!win.isDestroyed()) {
              try {
                const y = await win.webContents.executeJavaScript('Number(window.scrollY || 0)');
                if (Number.isFinite(y) && y > 0) capturedScrollY = y;
              } catch {}
            }
            if (seq !== loadSeq || targetNavEpoch !== currentNavEpoch) return;
            revokeAndClearSynchronously(targetNavEpoch);
            activeInteractive = nextInteractive;
            activeAppearance = nextAppearance;
            pendingRestoreScrollY = capturedScrollY;
          }
          let curUrl = '';
          try {
            curUrl = win.isDestroyed() ? '' : (win.webContents.getURL() || '');
          } catch {}
          if (wasUrlMode || curUrl.startsWith('http://') || curUrl.startsWith('https://')) {
            transitioningToBlank = true;
            expectedDataUrl = 'about:blank';
            try { await win.loadURL('about:blank'); } catch {}
            transitioningToBlank = false;
            if (seq !== loadSeq || targetNavEpoch !== currentNavEpoch) return;
          }
          expectedDataUrl = dataUrl;
          loadingLoadSeq = seq;
          loadingNavEpoch = targetNavEpoch;
          try {
            await win.loadURL(dataUrl);
          } catch {
            if (loadingLoadSeq === seq && loadingNavEpoch === targetNavEpoch) {
              loadingLoadSeq = 0;
              loadingNavEpoch = 0;
              pendingRestoreScrollY = 0;
              surfaceCleared = true;
              activeLoadedNavEpoch = 0;
            }
            return;
          }
          markDocumentReady(seq, targetNavEpoch, true);
          if (loadingLoadSeq === seq && loadingNavEpoch === targetNavEpoch) {
            loadingLoadSeq = 0;
            loadingNavEpoch = 0;
          }
        });
        break;
      }
      case 'loadURL': {
        const targetOrigin = typeof cmd.url === 'string' ? allowedPreviewOriginFor(cmd.url) : null;
        const explicitOrigin = typeof cmd.allowedOrigin === 'string' ? allowedPreviewOriginFor(cmd.allowedOrigin) : null;
        const originMatchesExplicit = !cmd.allowedOrigin || (explicitOrigin !== null && explicitOrigin === targetOrigin);
        if (!targetOrigin || !originMatchesExplicit) {
          const targetNavEpoch = resolveNextNavEpoch(cmd.navEpoch, { forceAdvance: true });
          const seq = ++loadSeq;
          originSeq++;
          revokeAndClearSynchronously(targetNavEpoch);
          emit({ type: 'error', message: 'Blocked disallowed URL navigation' });
          loadChain = loadChain.then(async () => {
            if (seq !== loadSeq || targetNavEpoch !== currentNavEpoch) return;
            transitioningToBlank = true;
            expectedDataUrl = 'about:blank';
            try { await win.loadURL('about:blank'); } catch {}
            transitioningToBlank = false;
          });
          break;
        }
        const targetNavEpoch = resolveNextNavEpoch(cmd.navEpoch, { allowStagedEqual: true });
        if (targetNavEpoch === null) break;
        const stagedOrigin = pendingAllowedOrigin;
        if (stagedOrigin && stagedOrigin !== targetOrigin) {
          const seq = ++loadSeq;
          originSeq++;
          revokeAndClearSynchronously(targetNavEpoch);
          emit({ type: 'error', message: 'Origin mismatch during navigation' });
          loadChain = loadChain.then(async () => {
            if (seq !== loadSeq || targetNavEpoch !== currentNavEpoch) return;
            transitioningToBlank = true;
            expectedDataUrl = 'about:blank';
            try { await win.loadURL('about:blank'); } catch {}
            transitioningToBlank = false;
          });
          break;
        }
        const seq = ++loadSeq;
        originSeq++;
        // Immediately & synchronously revoke prior origin, suppress paint, and abort any slow in-flight load.
        revokeAndClearSynchronously(targetNavEpoch);
        const targetUrl = cmd.url;
        loadChain = loadChain.then(async () => {
          if (seq !== loadSeq || targetNavEpoch !== currentNavEpoch) return;
          // Unload previous document cleanly into about:blank while locked in 'html' mode
          // so an untrusted HTML artifact or prior origin can NEVER race into 'url' permissions!
          currentMode = 'html';
          activeAllowedOrigin = '';
          transitioningToBlank = true;
          expectedDataUrl = 'about:blank';
          try { await win.loadURL('about:blank'); } catch {}
          transitioningToBlank = false;
          if (seq !== loadSeq || targetNavEpoch !== currentNavEpoch) return;
          currentMode = 'url';
          activeAllowedOrigin = targetOrigin;
          pendingAllowedOrigin = '';
          expectedDataUrl = '';
          loadingLoadSeq = seq;
          loadingNavEpoch = targetNavEpoch;
          try {
            await win.loadURL(targetUrl);
          } catch {
            if (loadingLoadSeq === seq && loadingNavEpoch === targetNavEpoch) {
              loadingLoadSeq = 0;
              loadingNavEpoch = 0;
              surfaceCleared = true;
              activeLoadedNavEpoch = 0;
            }
            return;
          }
          markDocumentReady(seq, targetNavEpoch, true);
          if (loadingLoadSeq === seq && loadingNavEpoch === targetNavEpoch) {
            loadingLoadSeq = 0;
            loadingNavEpoch = 0;
          }
        });
        break;
      }
      case 'resize': {
        const w = Math.max(120, Math.min(3840, Math.round(Number(cmd.width) || 820)));
        const h = Math.max(120, Math.min(2400, Math.round(Number(cmd.height) || 760)));
        const seq = Number(cmd.seq) || 0;
        const forceInvalidate = Boolean(cmd.forceInvalidate);
        // Drain/coalesce any multiple resize commands arriving in the same stdin read chunk
        // so Electron only applies the single latest { width, height, seq }.
        pendingResize = {
          width: w,
          height: h,
          seq,
          forceInvalidate: forceInvalidate || Boolean(pendingResize?.forceInvalidate),
        };
        if (!resizeScheduled) {
          resizeScheduled = true;
          setImmediate(flushPendingResize);
        }
        break;
      }
      case 'mouseMove': {
        const x = Math.round(Number(cmd.x) || 0);
        const y = Math.round(Number(cmd.y) || 0);
        const modifiers = sanitizeModifiers(cmd.modifiers);
        const evt = { type: 'mouseMove', x, y };
        if (modifiers.length > 0) evt.modifiers = modifiers;
        if (cmd.movementX !== undefined && Number.isFinite(Number(cmd.movementX))) {
          evt.movementX = Math.round(Number(cmd.movementX));
        }
        if (cmd.movementY !== undefined && Number.isFinite(Number(cmd.movementY))) {
          evt.movementY = Math.round(Number(cmd.movementY));
        }
        win.webContents.sendInputEvent(evt);
        break;
      }
      case 'mouseDown': {
        win.webContents.focus();
        const x = Math.round(Number(cmd.x) || 0);
        const y = Math.round(Number(cmd.y) || 0);
        const button = sanitizeButton(cmd.button);
        const clickCount = Math.max(1, Math.round(Number(cmd.clickCount) || 1));
        const modifiers = sanitizeModifiers(cmd.modifiers);
        const evt = { type: 'mouseDown', x, y, button, clickCount };
        if (modifiers.length > 0) evt.modifiers = modifiers;
        win.webContents.sendInputEvent(evt);
        break;
      }
      case 'mouseUp': {
        const x = Math.round(Number(cmd.x) || 0);
        const y = Math.round(Number(cmd.y) || 0);
        const button = sanitizeButton(cmd.button);
        const clickCount = Math.max(1, Math.round(Number(cmd.clickCount) || 1));
        const modifiers = sanitizeModifiers(cmd.modifiers);
        const evt = { type: 'mouseUp', x, y, button, clickCount };
        if (modifiers.length > 0) evt.modifiers = modifiers;
        win.webContents.sendInputEvent(evt);
        break;
      }
      case 'mouseWheel': {
        const modifiers = sanitizeModifiers(cmd.modifiers);
        const evt = {
          type: 'mouseWheel',
          x: Math.round(Number(cmd.x) || 0),
          y: Math.round(Number(cmd.y) || 0),
          deltaX: Math.round(Number(cmd.deltaX) || 0),
          deltaY: Math.round(Number(cmd.deltaY) || 0),
          canScroll: true,
        };
        if (modifiers.length > 0) evt.modifiers = modifiers;
        win.webContents.sendInputEvent(evt);
        break;
      }
      case 'keyEvent': {
        const eventType = cmd.eventType;
        if (eventType !== 'keyDown' && eventType !== 'char' && eventType !== 'keyUp') break;
        const keyCode = typeof cmd.keyCode === 'string' ? cmd.keyCode : '';
        if (!keyCode) break;
        const modifiers = sanitizeModifiers(cmd.modifiers);
        win.webContents.sendInputEvent({
          type: eventType,
          keyCode,
          modifiers,
        });
        break;
      }
      case 'paste': {
        if (typeof cmd.text === 'string' && cmd.text.length > 0) {
          Promise.resolve(win.webContents.insertText(cmd.text)).catch(() => {});
        }
        break;
      }
    }
  });

  rl.on('close', () => {
    clearResizeTimers();
    for (const t of pendingTextures.values()) { try { t.release(); } catch {} }
    pendingTextures.clear();
    app.quit();
  });
});
