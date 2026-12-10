// Superspace macOS Desktop App (Electron main process).
//
// Security & privacy invariants:
// - Wraps the local Superspace Solid 2 host (http://localhost:4317 by default) with
//   contextIsolation: true, sandbox: true, nodeIntegration: false, webSecurity: true.
// - Never reads Claude, Codex, or Google credentials — only reads Superspace's own local
//   host pairing key (0600) strictly for the verified localhost main frame over private IPC,
//   and never leaks the default production secret to custom localhost dev ports.
// - Native notifications are strictly zero-content ("An agent needs your input").
// - External links open via shell.openExternal (http/https only); all popups, redirects off-origin,
//   and webview attachments are blocked.
// - Permissions (audio-only mic for local Metal Whisper, clipboard, notifications) are granted
//   strictly to mainWindow's main frame on TARGET.origin via both request and check handlers.

import {
  app,
  BrowserWindow,
  ipcMain,
  Menu,
  nativeImage,
  nativeTheme,
  Notification,
  screen,
  session,
  shell,
  systemPreferences,
  Tray,
} from 'electron';
import { execFile } from 'node:child_process';
import { createHmac, randomBytes, timingSafeEqual } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { promisify } from 'node:util';

const execFileAsync = promisify(execFile);
const __dirname = dirname(fileURLToPath(import.meta.url));

const DEFAULT_PORT = 4317;
const SERVICE_LABEL = process.env.SUPERSPACE_SERVICE_LABEL || 'dev.superspace.host';
const PLIST_PATH = join(homedir(), 'Library', 'LaunchAgents', `${SERVICE_LABEL}.plist`);
const DEFAULT_STATE_DIR = join(homedir(), 'Library', 'Application Support', 'Superspace');
const EXPLICIT_STATE_DIR = process.env.SUPERSPACE_STATE_DIR?.trim() || undefined;
const WINDOW_STATE_FILE = join(EXPLICIT_STATE_DIR || DEFAULT_STATE_DIR, 'desktop-window.json');
const TARGET_CONFIG_FILE = join(EXPLICIT_STATE_DIR || DEFAULT_STATE_DIR, 'desktop-target.json');
const APP_ICON_CONFIG_FILE = join(EXPLICIT_STATE_DIR || DEFAULT_STATE_DIR, 'desktop-icon.json');
const VALID_APP_ICON_MODES = new Set(['system', 'dark', 'light']);
const SECRET_FORMAT = /^[0-9a-f]{64}$/;

function readSavedAppIconMode() {
  try {
    const raw = JSON.parse(readFileSync(APP_ICON_CONFIG_FILE, 'utf8'));
    if (typeof raw?.mode === 'string' && VALID_APP_ICON_MODES.has(raw.mode)) {
      return raw.mode;
    }
  } catch {
    // Default to following macOS System Appearance.
  }
  return 'system';
}

function writeSavedAppIconMode(mode) {
  const clean = typeof mode === 'string' && VALID_APP_ICON_MODES.has(mode) ? mode : 'system';
  mkdirSync(dirname(APP_ICON_CONFIG_FILE), { recursive: true, mode: 0o700 });
  writeFileSync(APP_ICON_CONFIG_FILE, JSON.stringify({ mode: clean }, null, 2) + '\n', { mode: 0o600 });
  return clean;
}

function readSavedTargetUrl() {
  try {
    const raw = JSON.parse(readFileSync(TARGET_CONFIG_FILE, 'utf8'));
    return typeof raw?.url === 'string' && raw.url.trim() ? raw.url.trim() : undefined;
  } catch {
    return undefined;
  }
}

function writeSavedTargetUrl(url) {
  mkdirSync(dirname(TARGET_CONFIG_FILE), { recursive: true, mode: 0o700 });
  if (!url) {
    writeFileSync(TARGET_CONFIG_FILE, JSON.stringify({ url: `http://localhost:${DEFAULT_PORT}` }, null, 2) + '\n', {
      mode: 0o600,
    });
    return;
  }
  const parsed = parseTargetOrigin(url);
  writeFileSync(TARGET_CONFIG_FILE, JSON.stringify({ url: parsed.origin }, null, 2) + '\n', { mode: 0o600 });
}

function parseTargetOrigin(raw) {
  const input = (raw || `http://localhost:${DEFAULT_PORT}`).trim();
  let parsed;
  try {
    parsed = new URL(input);
  } catch {
    throw new Error(`Invalid SUPERSPACE_DESKTOP_URL: ${input}`);
  }
  const isLocal =
    parsed.protocol === 'http:' && (parsed.hostname === 'localhost' || parsed.hostname === '127.0.0.1');
  const isTailnet = parsed.protocol === 'https:' && parsed.hostname.endsWith('.ts.net');
  if (!isLocal && !isTailnet) {
    throw new Error(`Superspace Desktop only connects to localhost or Tailscale (.ts.net): ${input}`);
  }
  const portNum = parsed.port ? Number(parsed.port) : parsed.protocol === 'https:' ? 443 : 80;
  const isDefaultLocal = isLocal && portNum === DEFAULT_PORT;
  return { origin: parsed.origin, isLocal, isDefaultLocal };
}

function resolveInitialTarget() {
  const envUrl = process.env.SUPERSPACE_DESKTOP_URL?.trim();
  if (envUrl) return parseTargetOrigin(envUrl);
  const saved = readSavedTargetUrl();
  if (saved) {
    try {
      return parseTargetOrigin(saved);
    } catch {
      // Ignore corrupt saved target and fall back safely to localhost.
    }
  }
  return parseTargetOrigin(undefined);
}

const TARGET = resolveInitialTarget();
const OFFLINE_PATH = join(__dirname, 'offline.html');
const OFFLINE_URL = pathToFileURL(OFFLINE_PATH);

// Bind pairing secret strictly to the target host:
// - Default production localhost:4317 uses DEFAULT_STATE_DIR (or explicit override).
// - Custom localhost dev/QA ports NEVER inherit DEFAULT_STATE_DIR's production secret — they
//   only auto-pair when an explicit SUPERSPACE_STATE_DIR is supplied for that instance.
const SECRET_STATE_DIR = TARGET.isLocal
  ? (EXPLICIT_STATE_DIR ?? (TARGET.isDefaultLocal ? DEFAULT_STATE_DIR : undefined))
  : undefined;

// Ensure single instance so Dock clicks or relaunches focus the existing window.
if (!app.requestSingleInstanceLock()) {
  app.quit();
  process.exit(0);
}

app.setName('Superspace');

let mainWindow = null;
let tray = null;
let quitting = false;
let attentionCount = 0;
let offlinePollTimer = null;
let offlineRetryMs = 2500;
let showingOffline = false;
let navInFlight = false;
let activeNotification = null;
let loadedHostCommit = null;
let lastVersionProbeAt = 0;
let appIconMode = readSavedAppIconMode();
const dockIconCache = { dark: null, light: null };

function loadDockIconVariant(variant) {
  if (dockIconCache[variant]) return dockIconCache[variant];
  const fileName = variant === 'dark' ? 'dock-icon-dark.png' : 'dock-icon-light.png';
  const iconPath = join(__dirname, 'assets', fileName);
  if (!existsSync(iconPath)) return null;
  const img = nativeImage.createFromPath(iconPath);
  if (img.isEmpty()) return null;
  dockIconCache[variant] = img;
  return img;
}

function applyDockIcon() {
  if (process.platform !== 'darwin' || !app.dock) return;
  const resolved =
    appIconMode === 'dark'
      ? 'dark'
      : appIconMode === 'light'
        ? 'light'
        : nativeTheme.shouldUseDarkColors
          ? 'dark'
          : 'light';
  const img = loadDockIconVariant(resolved);
  if (img) {
    try {
      app.dock.setIcon(img);
    } catch {
      // Ignore if dock is momentarily unavailable during startup/shutdown.
    }
  }
}

function isOfflineUrl(raw) {
  try {
    const u = new URL(raw);
    return u.protocol === 'file:' && u.pathname === OFFLINE_URL.pathname;
  } catch {
    return false;
  }
}

function isTrustedMainFrame(event) {
  if (!mainWindow || mainWindow.isDestroyed()) return false;
  if (event.senderFrame !== mainWindow.webContents.mainFrame) return false;
  try {
    return new URL(event.senderFrame.url).origin === TARGET.origin;
  } catch {
    return false;
  }
}

function isOfflineMainFrame(event) {
  if (!mainWindow || mainWindow.isDestroyed()) return false;
  if (event.senderFrame !== mainWindow.webContents.mainFrame) return false;
  return isOfflineUrl(event.senderFrame.url);
}

function loadWindowBounds() {
  const fallback = { width: 1360, height: 880 };
  const primaryWorkArea = screen.getPrimaryDisplay().workArea;
  const maxDefaultW = Math.min(fallback.width, primaryWorkArea.width);
  const maxDefaultH = Math.min(fallback.height, primaryWorkArea.height);
  const safeFallback = { width: Math.max(780, maxDefaultW), height: Math.max(540, maxDefaultH) };

  try {
    const raw = JSON.parse(readFileSync(WINDOW_STATE_FILE, 'utf8'));
    if (!Number.isFinite(raw.width) || !Number.isFinite(raw.height)) return safeFallback;
    const width = Math.max(780, Math.min(3840, Math.round(raw.width)));
    const height = Math.max(540, Math.min(2400, Math.round(raw.height)));
    if (!Number.isFinite(raw.x) || !Number.isFinite(raw.y)) {
      return {
        width: Math.min(width, primaryWorkArea.width),
        height: Math.min(height, primaryWorkArea.height),
      };
    }
    const x = Math.round(raw.x);
    const y = Math.round(raw.y);

    // Ensure at least 160x100px of the restored window intersects a currently connected display work area.
    const displays = screen.getAllDisplays();
    const matched = displays.find((d) => {
      const wa = d.workArea;
      const overlapW = Math.min(x + width, wa.x + wa.width) - Math.max(x, wa.x);
      const overlapH = Math.min(y + height, wa.y + wa.height) - Math.max(y, wa.y);
      return overlapW >= 160 && overlapH >= 100;
    });
    if (!matched) {
      return {
        width: Math.min(width, primaryWorkArea.width),
        height: Math.min(height, primaryWorkArea.height),
      };
    }
    const wa = matched.workArea;
    const clampedW = Math.max(780, Math.min(width, wa.width));
    const clampedH = Math.max(540, Math.min(height, wa.height));
    const clampedX = Math.max(wa.x, Math.min(x, wa.x + wa.width - clampedW));
    const clampedY = Math.max(wa.y, Math.min(y, wa.y + wa.height - clampedH));
    return { x: clampedX, y: clampedY, width: clampedW, height: clampedH };
  } catch {
    return safeFallback;
  }
}

function saveWindowBounds(win) {
  if (!win || win.isDestroyed() || win.isMinimized() || win.isFullScreen()) return;
  try {
    mkdirSync(dirname(WINDOW_STATE_FILE), { recursive: true, mode: 0o700 });
    const b = win.getBounds();
    writeFileSync(WINDOW_STATE_FILE, JSON.stringify({ x: b.x, y: b.y, width: b.width, height: b.height }), {
      mode: 0o600,
    });
  } catch {
    // Best effort — never crash on state save.
  }
}

function readLocalPairingSecret() {
  if (!TARGET.isLocal || !SECRET_STATE_DIR) return null;
  try {
    const raw = readFileSync(join(SECRET_STATE_DIR, 'secret'), 'utf8').trim();
    return SECRET_FORMAT.test(raw) ? raw : null;
  } catch {
    return null;
  }
}

async function verifyLocalHostProof(secret, timeoutMs = 1500) {
  if (!secret || !TARGET.isLocal) return false;
  const nonce = randomBytes(16).toString('hex');
  const expected = createHmac('sha256', secret).update(`superspace-host-proof:${nonce}`).digest();
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const res = await fetch(`${TARGET.origin}/api/pair/prove?nonce=${nonce}`, { signal: ctrl.signal });
    if (!res.ok) return false;
    const data = await res.json();
    if (typeof data?.proof !== 'string' || !/^[0-9a-f]{64}$/i.test(data.proof)) return false;
    const actual = Buffer.from(data.proof, 'hex');
    return actual.length === expected.length && timingSafeEqual(expected, actual);
  } catch {
    return false;
  } finally {
    clearTimeout(timer);
  }
}

async function fetchHostCommit(timeoutMs = 1200) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const res = await fetch(`${TARGET.origin}/api/version`, { signal: ctrl.signal });
    if (!res.ok) return null;
    const data = await res.json();
    return typeof data?.commit === 'string' && data.commit.trim() ? data.commit.trim() : null;
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

async function checkHostUpdateAndReload(force = false) {
  if (!mainWindow || mainWindow.isDestroyed() || showingOffline || navInFlight) return false;
  const now = Date.now();
  if (!force && now - lastVersionProbeAt < 10_000) return false;
  lastVersionProbeAt = now;
  const latest = await fetchHostCommit(1200);
  if (!latest) return false;
  if (!loadedHostCommit) {
    loadedHostCommit = latest;
    return false;
  }
  if (latest !== loadedHostCommit) {
    loadedHostCommit = latest;
    mainWindow.webContents.reloadIgnoringCache();
    return true;
  }
  return false;
}

async function isHostReachable(timeoutMs = 1500) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const [verRes, rootRes] = await Promise.all([
      fetch(`${TARGET.origin}/api/version`, { signal: ctrl.signal }),
      fetch(`${TARGET.origin}/`, { method: 'HEAD', signal: ctrl.signal }),
    ]);
    if (!verRes.ok || !rootRes.ok) return false;
  } catch {
    return false;
  } finally {
    clearTimeout(timer);
  }
  // When targeting a local host with a known install secret, cryptographically prove the listener
  // owns that secret so a local port squatter can never spoof the UI or steal the pairing key.
  const localSecret = readLocalPairingSecret();
  if (localSecret) {
    return await verifyLocalHostProof(localSecret, timeoutMs);
  }
  return true;
}

function canStartLaunchAgent() {
  // Only allow controlling the installed production LaunchAgent when targeting its exact default origin.
  return process.platform === 'darwin' && TARGET.isDefaultLocal && !EXPLICIT_STATE_DIR && existsSync(PLIST_PATH);
}

async function kickstartHostService() {
  if (!canStartLaunchAgent()) {
    return { ok: false, error: 'LaunchAgent control is only available for the installed local service.' };
  }
  const uid = typeof process.getuid === 'function' ? process.getuid() : undefined;
  if (uid === undefined) return { ok: false, error: 'Unsupported platform.' };
  try {
    await execFileAsync('launchctl', ['kickstart', '-k', `gui/${uid}/${SERVICE_LABEL}`], { timeout: 5000 });
  } catch {
    try {
      await execFileAsync('launchctl', ['bootstrap', `gui/${uid}`, PLIST_PATH], { timeout: 5000 });
    } catch (err) {
      return { ok: false, error: err instanceof Error ? err.message : 'Could not start LaunchAgent.' };
    }
  }
  for (let i = 0; i < 16; i++) {
    if (await isHostReachable(800)) return { ok: true };
    await new Promise((r) => setTimeout(r, 350));
  }
  return { ok: false, error: 'Host service started, but is not responding yet.' };
}

function showAndFocusWindow() {
  if (!mainWindow || mainWindow.isDestroyed()) {
    void createWindow();
    return;
  }
  if (mainWindow.isMinimized()) mainWindow.restore();
  mainWindow.show();
  mainWindow.focus();
}

function sendCommand(cmd) {
  showAndFocusWindow();
  if (mainWindow && !mainWindow.isDestroyed() && !showingOffline) {
    mainWindow.webContents.send('superspace:command', cmd);
  }
}

function sendFocusTarget(sessionId) {
  showAndFocusWindow();
  if (mainWindow && !mainWindow.isDestroyed() && !showingOffline) {
    mainWindow.webContents.send('superspace:focus-target', { sessionId });
  }
}

function updateAttentionIndicators(count) {
  attentionCount = Number.isFinite(count) ? Math.max(0, Math.floor(count)) : 0;
  if (process.platform === 'darwin' && app.dock) {
    app.dock.setBadge(attentionCount > 0 ? String(attentionCount) : '');
  }
  if (tray && !tray.isDestroyed()) {
    tray.setTitle(attentionCount > 0 ? ` ${attentionCount}` : '');
    tray.setToolTip(
      attentionCount > 0
        ? `Superspace — ${attentionCount} ${attentionCount === 1 ? 'agent needs' : 'agents need'} you`
        : 'Superspace',
    );
    rebuildTrayMenu();
  }
}

function rebuildTrayMenu() {
  if (!tray || tray.isDestroyed()) return;
  const items = [
    {
      label: 'Open Superspace',
      click: () => showAndFocusWindow(),
    },
  ];
  if (attentionCount > 0) {
    items.push({
      label: `${attentionCount} ${attentionCount === 1 ? 'agent needs' : 'agents need'} your input`,
      click: () => sendFocusTarget(undefined),
    });
  }
  items.push(
    { type: 'separator' },
    { label: 'New Thread', accelerator: 'Command+N', click: () => sendCommand('new-thread') },
    { label: 'Command Palette', accelerator: 'Command+K', click: () => sendCommand('command-palette') },
    { label: 'Settings…', accelerator: 'Command+,', click: () => sendCommand('settings') },
    { type: 'separator' },
  );
  if (canStartLaunchAgent()) {
    items.push({
      label: 'Restart Host Service',
      click: () => {
        void kickstartHostService().then((r) => {
          if (r.ok && mainWindow && !mainWindow.isDestroyed()) {
            void loadSuperspaceOrOffline();
          }
        });
      },
    });
  }
  items.push({
    label: 'Quit Superspace',
    accelerator: 'Command+Q',
    click: () => {
      quitting = true;
      app.quit();
    },
  });
  tray.setContextMenu(Menu.buildFromTemplate(items));
}

function setupTray() {
  if (process.platform !== 'darwin') return;
  const iconPath = join(__dirname, 'assets', 'trayTemplate.png');
  if (!existsSync(iconPath)) return;
  const img = nativeImage.createFromPath(iconPath);
  img.setTemplateImage(true);
  tray = new Tray(img);
  tray.setToolTip('Superspace');
  rebuildTrayMenu();
}

function setupAppMenu() {
  const template = [
    {
      label: 'Superspace',
      submenu: [
        { role: 'about' },
        { type: 'separator' },
        { label: 'Settings…', accelerator: 'Command+,', click: () => sendCommand('settings') },
        {
          label: 'Check for Live UI Update',
          click: () => {
            void checkHostUpdateAndReload(true).then((reloaded) => {
              if (!reloaded && mainWindow && !mainWindow.isDestroyed() && !showingOffline) {
                mainWindow.webContents.reloadIgnoringCache();
              }
            });
          },
        },
        {
          label: 'Switch Host…',
          click: () => {
            void showOfflineScreen();
          },
        },
        { type: 'separator' },
        { role: 'services' },
        { type: 'separator' },
        { role: 'hide' },
        { role: 'hideOthers' },
        { role: 'unhide' },
        { type: 'separator' },
        {
          label: 'Quit Superspace',
          accelerator: 'Command+Q',
          click: () => {
            quitting = true;
            app.quit();
          },
        },
      ],
    },
    {
      label: 'File',
      submenu: [
        { label: 'New Thread', accelerator: 'Command+N', click: () => sendCommand('new-thread') },
        { label: 'Search & Commands…', accelerator: 'Command+K', click: () => sendCommand('command-palette') },
        { type: 'separator' },
        { role: 'close' },
      ],
    },
    {
      label: 'Edit',
      submenu: [
        { role: 'undo' },
        { role: 'redo' },
        { type: 'separator' },
        { role: 'cut' },
        { role: 'copy' },
        { role: 'paste' },
        { role: 'pasteAndMatchStyle' },
        { role: 'selectAll' },
      ],
    },
    {
      label: 'View',
      submenu: [
        { label: 'Toggle Sidebar', accelerator: 'Command+B', click: () => sendCommand('toggle-sidebar') },
        { label: 'Toggle Git Changes', accelerator: 'Command+\\', click: () => sendCommand('toggle-changes') },
        { label: 'Toggle Immersive Mode', accelerator: 'Command+Shift+F', click: () => sendCommand('toggle-immersive') },
        { type: 'separator' },
        { role: 'reload' },
        { role: 'forceReload' },
        { role: 'toggleDevTools', accelerator: 'Alt+Command+I' },
        { type: 'separator' },
        { role: 'resetZoom' },
        { role: 'zoomIn' },
        { role: 'zoomOut' },
        { type: 'separator' },
        { role: 'togglefullscreen' },
      ],
    },
    {
      label: 'Window',
      submenu: [
        { role: 'minimize' },
        { role: 'zoom' },
        { type: 'separator' },
        { role: 'front' },
      ],
    },
  ];
  Menu.setApplicationMenu(Menu.buildFromTemplate(template));
}

function stopOfflinePoll() {
  if (offlinePollTimer) {
    clearTimeout(offlinePollTimer);
    offlinePollTimer = null;
  }
}

function scheduleOfflinePoll() {
  stopOfflinePoll();
  offlinePollTimer = setTimeout(async () => {
    offlinePollTimer = null;
    if (!showingOffline || !mainWindow || mainWindow.isDestroyed()) return;
    if (await isHostReachable(1200)) {
      await loadSuperspaceOrOffline();
      return;
    }
    offlineRetryMs = Math.min(10_000, Math.round(offlineRetryMs * 1.6));
    scheduleOfflinePoll();
  }, offlineRetryMs);
}

async function showOfflineScreen() {
  if (!mainWindow || mainWindow.isDestroyed() || navInFlight) return;
  navInFlight = true;
  try {
    showingOffline = true;
    await mainWindow.loadFile(OFFLINE_PATH, {
      query: {
        target: TARGET.origin,
        service: canStartLaunchAgent() ? '1' : '0',
      },
    });
    scheduleOfflinePoll();
  } catch {
    // Ignore aborted or destroyed window load.
  } finally {
    navInFlight = false;
  }
}

async function loadSuperspaceOrOffline() {
  if (!mainWindow || mainWindow.isDestroyed() || navInFlight) return;
  navInFlight = true;
  try {
    const reachable = await isHostReachable(1500);
    if (reachable) {
      stopOfflinePoll();
      showingOffline = false;
      loadedHostCommit = await fetchHostCommit(1200);
      await mainWindow.loadURL(TARGET.origin);
      offlineRetryMs = 2500;
      return;
    }
    showingOffline = true;
    await mainWindow.loadFile(OFFLINE_PATH, {
      query: {
        target: TARGET.origin,
        service: canStartLaunchAgent() ? '1' : '0',
      },
    });
    scheduleOfflinePoll();
  } catch {
    // If loading TARGET.origin failed despite probe, settle cleanly on offline screen with backoff.
    if (mainWindow && !mainWindow.isDestroyed()) {
      showingOffline = true;
      offlineRetryMs = Math.min(10_000, Math.round(offlineRetryMs * 1.6));
      await mainWindow
        .loadFile(OFFLINE_PATH, {
          query: {
            target: TARGET.origin,
            service: canStartLaunchAgent() ? '1' : '0',
          },
        })
        .catch(() => {});
      scheduleOfflinePoll();
    }
  } finally {
    navInFlight = false;
  }
}

function isSafeExternalUrl(raw) {
  try {
    const u = new URL(raw);
    return u.protocol === 'http:' || u.protocol === 'https:';
  } catch {
    return false;
  }
}

function isPermittedMainNavigation(raw) {
  if (isOfflineUrl(raw)) return true;
  try {
    return new URL(raw).origin === TARGET.origin;
  } catch {
    return false;
  }
}

async function createWindow() {
  const bounds = loadWindowBounds();
  const win = new BrowserWindow({
    ...bounds,
    minWidth: 780,
    minHeight: 540,
    title: 'Superspace',
    backgroundColor: '#09090b',
    titleBarStyle: 'hiddenInset',
    trafficLightPosition: { x: 16, y: 16 },
    show: false,
    webPreferences: {
      preload: join(__dirname, 'preload.cjs'),
      additionalArguments: [
        `--superspace-origin=${TARGET.origin}`,
        `--superspace-offline-path=${OFFLINE_URL.pathname}`,
      ],
      contextIsolation: true,
      sandbox: true,
      nodeIntegration: false,
      webSecurity: true,
      allowRunningInsecureContent: false,
      webviewTag: false,
      spellcheck: true,
      // Keep SSE event stream, Dock badge, and zero-content notifications live when window is hidden (⌘W).
      backgroundThrottling: false,
    },
  });
  mainWindow = win;

  win.once('ready-to-show', () => {
    if (!win.isDestroyed()) win.show();
  });

  // Standard macOS close behavior: red close button / ⌘W hides the window while keeping Dock & Tray live.
  win.on('close', (event) => {
    saveWindowBounds(win);
    if (!quitting && process.platform === 'darwin') {
      event.preventDefault();
      win.hide();
    }
  });

  win.on('resized', () => saveWindowBounds(win));
  win.on('moved', () => saveWindowBounds(win));
  win.on('focus', () => {
    void checkHostUpdateAndReload(false);
  });
  win.on('closed', () => {
    stopOfflinePoll();
    if (mainWindow === win) mainWindow = null;
  });

  // Defense-in-depth: never allow webview attachments.
  win.webContents.on('will-attach-webview', (event) => {
    event.preventDefault();
  });

  // Strict popup, navigation, and redirect guards: external http(s) links open in default browser.
  win.webContents.setWindowOpenHandler(({ url }) => {
    if (isSafeExternalUrl(url)) {
      void shell.openExternal(url);
    }
    return { action: 'deny' };
  });

  win.webContents.on('will-navigate', (event, url) => {
    if (isPermittedMainNavigation(url)) return;
    event.preventDefault();
    if (isSafeExternalUrl(url)) {
      void shell.openExternal(url);
    }
  });

  win.webContents.on('will-redirect', (event, url, _isInPlace, isMainFrame) => {
    if (!isMainFrame) return;
    if (isPermittedMainNavigation(url)) return;
    event.preventDefault();
    if (isSafeExternalUrl(url)) {
      void shell.openExternal(url);
    }
  });

  // Native macOS right-click context menu for selections, inputs, and links.
  win.webContents.on('context-menu', (_event, params) => {
    const menuItems = [];
    if (params.selectionText) {
      if (process.platform === 'darwin') {
        menuItems.push({ label: `Look Up “${params.selectionText.slice(0, 28)}”`, click: () => win.webContents.showDefinitionForSelection() });
        menuItems.push({ type: 'separator' });
      }
      menuItems.push({ role: 'copy' });
    }
    if (params.isEditable) {
      menuItems.push({ role: 'cut' }, { role: 'copy' }, { role: 'paste' }, { role: 'selectAll' });
    }
    if (params.linkURL && isSafeExternalUrl(params.linkURL)) {
      if (menuItems.length) menuItems.push({ type: 'separator' });
      menuItems.push({ label: 'Open Link in Browser', click: () => void shell.openExternal(params.linkURL) });
    }
    if (menuItems.length) {
      Menu.buildFromTemplate(menuItems).popup({ window: win });
    }
  });

  // If the local host drops mid-session and reloads fail, settle cleanly on the offline screen with backoff.
  win.webContents.on('did-fail-load', (_event, errorCode, _desc, validatedURL, isMainFrame) => {
    if (!isMainFrame || errorCode === -3) return; // Ignore subframes & aborted navigations.
    if (validatedURL.startsWith(TARGET.origin) && !navInFlight) {
      offlineRetryMs = Math.min(10_000, Math.round(offlineRetryMs * 1.6));
      void showOfflineScreen();
    }
  });

  await loadSuperspaceOrOffline();
}

// IPC handlers (strictly origin-gated to the verified main frame)
ipcMain.handle('superspace:get-local-key', async (event) => {
  if (!isTrustedMainFrame(event) || !TARGET.isLocal) return null;
  const secret = readLocalPairingSecret();
  if (!secret) return null;
  // Re-verify host proof right before releasing the key over IPC.
  const proved = await verifyLocalHostProof(secret, 1500);
  return proved ? secret : null;
});

ipcMain.on('superspace:set-attention', (event, count) => {
  if (!isTrustedMainFrame(event)) return;
  updateAttentionIndicators(count);
});

ipcMain.on('superspace:notify', (event, payload) => {
  if (!isTrustedMainFrame(event)) return;
  if (!Notification.isSupported()) return;
  const waiting = Number.isFinite(payload?.waitingCount) ? Math.max(0, Math.floor(payload.waitingCount)) : 0;
  if (waiting <= 0) return;

  // Strictly zero-content OS notification (matches docs/SECURITY.md & web/src/state/notify.ts).
  const body = waiting === 1 ? 'An agent needs your input' : `${waiting} agents need your input`;
  const targetSessionId = typeof payload?.targetSessionId === 'string' && payload.targetSessionId.trim()
    ? payload.targetSessionId.trim()
    : undefined;

  if (activeNotification) {
    try {
      activeNotification.close();
    } catch {
      // Ignore close race
    }
  }
  const n = new Notification({ title: 'Superspace', body, silent: false });
  activeNotification = n;
  n.on('click', () => {
    sendFocusTarget(targetSessionId);
  });
  n.show();
});

ipcMain.handle('superspace:offline-start-host', async (event) => {
  if (!isOfflineMainFrame(event)) return { ok: false, error: 'Unauthorized' };
  const result = await kickstartHostService();
  if (result.ok) {
    await loadSuperspaceOrOffline();
  }
  return result;
});

ipcMain.handle('superspace:offline-retry', async (event) => {
  if (!isOfflineMainFrame(event)) return { ok: false };
  const reachable = await isHostReachable(1500);
  if (reachable) {
    await loadSuperspaceOrOffline();
  }
  return { ok: reachable };
});

ipcMain.handle('superspace:offline-set-target', async (event, rawUrl) => {
  if (!isOfflineMainFrame(event)) return { ok: false, error: 'Unauthorized' };
  try {
    const clean = typeof rawUrl === 'string' ? rawUrl.trim() : '';
    const parsed = parseTargetOrigin(clean || undefined);
    writeSavedTargetUrl(parsed.origin);
    quitting = true;
    app.relaunch();
    app.exit(0);
    return { ok: true };
  } catch (err) {
    return { ok: false, error: err instanceof Error ? err.message : 'Invalid host URL.' };
  }
});

ipcMain.handle('superspace:get-app-icon', (event) => {
  if (!isTrustedMainFrame(event)) return 'system';
  return appIconMode;
});

ipcMain.handle('superspace:set-app-icon', (event, rawMode) => {
  if (!isTrustedMainFrame(event)) return appIconMode;
  appIconMode = writeSavedAppIconMode(rawMode);
  applyDockIcon();
  return appIconMode;
});

// On-demand real-pixel luminance sampler for Immersive Mode borderless HUD ink contrast.
// Strictly captures a tiny capped strip of the live rendered viewport (never full screen, never raw pixels returned).
ipcMain.handle('superspace:sample-backdrop-luminance', async (event, rect) => {
  if (!isTrustedMainFrame(event) || !mainWindow || mainWindow.isDestroyed()) return null;
  if (!rect || typeof rect !== 'object') return null;
  const bounds = mainWindow.getContentBounds();
  const maxW = Math.max(1, Math.floor(bounds.width));
  const maxH = Math.max(1, Math.floor(bounds.height));

  const x = Math.max(0, Math.min(maxW - 2, Math.floor(Number(rect.x) || 0)));
  const y = Math.max(0, Math.min(maxH - 2, Math.floor(Number(rect.y) || 0)));
  const width = Math.max(2, Math.min(1200, maxW - x, Math.floor(Number(rect.width) || 0)));
  const height = Math.max(2, Math.min(120, maxH - y, Math.floor(Number(rect.height) || 0)));
  if (width < 2 || height < 2) return null;

  try {
    const img = await mainWindow.webContents.capturePage({ x, y, width, height });
    if (img.isEmpty()) return null;
    const small = img.resize({
      width: Math.max(2, Math.min(24, width)),
      height: Math.max(2, Math.min(6, height)),
      quality: 'good',
    });
    const buf = small.toBitmap();
    if (!buf || buf.length < 4) return null;
    let sumLum = 0;
    let count = 0;
    for (let i = 0; i + 3 < buf.length; i += 4) {
      // Electron NativeImage.toBitmap() uses BGRA byte order.
      const b = buf[i] / 255;
      const g = buf[i + 1] / 255;
      const r = buf[i + 2] / 255;
      sumLum += 0.2126 * r + 0.7152 * g + 0.0722 * b;
      count += 1;
    }
    if (count === 0) return null;
    const luminance = Number((sumLum / count).toFixed(3));
    return { luminance, tone: luminance < 0.5 ? 'dark' : 'light' };
  } catch {
    return null;
  }
});

// On-demand viewport snapshot for Immersive Mode visual feedback ("See view" opt-in pill).
// Strictly gated to the trusted main frame and downscaled to a compact JPEG for multimodal model input.
ipcMain.handle('superspace:capture-viewport-image', async (event) => {
  if (!isTrustedMainFrame(event) || !mainWindow || mainWindow.isDestroyed()) return null;
  try {
    const img = await mainWindow.webContents.capturePage();
    if (img.isEmpty()) return null;
    const size = img.getSize();
    const scaled =
      size.width > 1280
        ? img.resize({ width: 1280, quality: 'good' })
        : img;
    const jpeg = scaled.toJPEG(82);
    if (!jpeg || jpeg.length === 0) return null;
    return {
      name: 'immersive-view.jpg',
      type: 'image/jpeg',
      data: jpeg.toString('base64'),
    };
  } catch {
    return null;
  }
});

app.on('second-instance', () => {
  showAndFocusWindow();
});

app.on('before-quit', () => {
  quitting = true;
  stopOfflinePoll();
});

app.on('activate', () => {
  showAndFocusWindow();
});

app.on('window-all-closed', () => {
  if (process.platform !== 'darwin') {
    app.quit();
  }
});

function isApprovedPermissionOrigin(rawUrl) {
  if (!rawUrl) return false;
  try {
    return new URL(rawUrl).origin === TARGET.origin;
  } catch {
    return false;
  }
}

app.whenReady().then(async () => {
  // Strictly gate browser permissions (audio-only mic for local Metal Whisper, clipboard, notifications)
  // to mainWindow's main frame on TARGET.origin, denying video and all sandboxed/foreign subframes.
  session.defaultSession.setPermissionCheckHandler((webContents, permission, requestingOrigin, details) => {
    if (!mainWindow || mainWindow.isDestroyed() || webContents !== mainWindow.webContents) return false;
    if (details?.isMainFrame !== true) return false;
    if (!isApprovedPermissionOrigin(requestingOrigin || details?.securityOrigin)) return false;
    if (permission === 'media') {
      return details?.mediaType === 'audio';
    }
    return permission === 'clipboard-sanitized-write' || permission === 'notifications';
  });

  session.defaultSession.setPermissionRequestHandler((webContents, permission, callback, details) => {
    if (!mainWindow || mainWindow.isDestroyed() || webContents !== mainWindow.webContents) {
      callback(false);
      return;
    }
    if (!details?.isMainFrame || !isApprovedPermissionOrigin(details.requestingUrl)) {
      callback(false);
      return;
    }
    if (permission === 'media') {
      const types = Array.isArray(details.mediaTypes) ? details.mediaTypes : [];
      if (types.length === 0 || types.some((t) => t !== 'audio')) {
        callback(false);
        return;
      }
      if (process.platform === 'darwin') {
        void systemPreferences
          .askForMediaAccess('microphone')
          .then((granted) => callback(granted))
          .catch(() => callback(false));
        return;
      }
      callback(true);
      return;
    }
    if (permission === 'clipboard-sanitized-write' || permission === 'notifications') {
      callback(true);
      return;
    }
    callback(false);
  });

  applyDockIcon();
  nativeTheme.on('updated', () => {
    if (appIconMode === 'system') {
      applyDockIcon();
    }
  });
  setupAppMenu();
  setupTray();
  await createWindow();
});
