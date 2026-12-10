// Sandboxed Electron preload bridge (contextIsolation: true, sandbox: true, nodeIntegration: false).
// Strictly gates exposure to the exact approved Superspace origin or exact offline.html document.

const { contextBridge, ipcRenderer, webUtils } = require('electron');

function readArg(prefix) {
  const hit = process.argv.find((a) => typeof a === 'string' && a.startsWith(prefix));
  return hit ? hit.slice(prefix.length) : '';
}

const ALLOWED_ORIGIN = readArg('--superspace-origin=');
const OFFLINE_PATHNAME = readArg('--superspace-offline-path=');

const isApprovedOnlineDoc =
  typeof window !== 'undefined' &&
  Boolean(ALLOWED_ORIGIN) &&
  window.location.origin === ALLOWED_ORIGIN;

const isApprovedOfflineDoc =
  typeof window !== 'undefined' &&
  window.location.protocol === 'file:' &&
  Boolean(OFFLINE_PATHNAME) &&
  window.location.pathname === OFFLINE_PATHNAME;

if (isApprovedOnlineDoc || isApprovedOfflineDoc) {
  const markDesktop = () => {
    if (document.documentElement) {
      document.documentElement.dataset.desktop = 'macos';
    }
  };
  if (document.readyState === 'loading') {
    window.addEventListener('DOMContentLoaded', markDesktop, { once: true });
  } else {
    markDesktop();
  }
}

if (isApprovedOfflineDoc) {
  const params = new URLSearchParams(window.location.search);
  contextBridge.exposeInMainWorld('superspaceOffline', {
    targetUrl: params.get('target') || ALLOWED_ORIGIN || 'http://localhost:4317',
    canStartService: params.get('service') === '1',
    startHost: () => ipcRenderer.invoke('superspace:offline-start-host'),
    retry: () => ipcRenderer.invoke('superspace:offline-retry'),
    setTargetUrl: (url) => ipcRenderer.invoke('superspace:offline-set-target', typeof url === 'string' ? url : ''),
  });
} else if (isApprovedOnlineDoc) {
  contextBridge.exposeInMainWorld('superspaceDesktop', {
    platform: 'macos',
    getLocalPairingKey: () => ipcRenderer.invoke('superspace:get-local-key'),
    getAppIconMode: () => ipcRenderer.invoke('superspace:get-app-icon'),
    setAppIconMode: (mode) =>
      ipcRenderer.invoke('superspace:set-app-icon', typeof mode === 'string' ? mode : 'system'),
    captureViewportImage: () => ipcRenderer.invoke('superspace:capture-viewport-image'),
    sampleBackdropLuminance: (rect) => {
      if (!rect || typeof rect !== 'object') return Promise.resolve(null);
      return ipcRenderer.invoke('superspace:sample-backdrop-luminance', {
        x: Number(rect.x) || 0,
        y: Number(rect.y) || 0,
        width: Number(rect.width) || 0,
        height: Number(rect.height) || 0,
      });
    },
    setAttentionCount: (count) => {
      const n = Number.isFinite(count) ? Math.max(0, Math.floor(count)) : 0;
      ipcRenderer.send('superspace:set-attention', n);
    },
    notify: (payload) => {
      if (!payload || typeof payload !== 'object') return;
      ipcRenderer.send('superspace:notify', {
        waitingCount: Number.isFinite(payload.waitingCount) ? Math.max(0, Math.floor(payload.waitingCount)) : 0,
        targetSessionId: typeof payload.targetSessionId === 'string' ? payload.targetSessionId : undefined,
      });
    },
    onFocusTarget: (cb) => {
      if (typeof cb !== 'function') return () => {};
      const listener = (_ev, payload) => cb(payload || {});
      ipcRenderer.on('superspace:focus-target', listener);
      return () => ipcRenderer.removeListener('superspace:focus-target', listener);
    },
    onCommand: (cb) => {
      if (typeof cb !== 'function') return () => {};
      const listener = (_ev, cmd) => {
        if (typeof cmd === 'string') cb(cmd);
      };
      ipcRenderer.on('superspace:command', listener);
      return () => ipcRenderer.removeListener('superspace:command', listener);
    },
    getPathForFile: (file) => {
      try {
        return webUtils.getPathForFile(file);
      } catch {
        return '';
      }
    },
  });
}
