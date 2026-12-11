// Ephemeral in-memory registry of connected Superspace client devices (e.g. a user's MacBook Pro
// connecting to a Mac Studio host over Tailscale) and synchronous SSE action relay for
// presentation-only macOS app streaming (`list_client_apps` / `present_client_app`).
//
// Privacy & safety invariants:
// - Stores ONLY sanitized app names (never private window titles, browser tabs, or screen pixels).
// - Strictly ephemeral in memory (zero disk/DB persistence; stale clients expire automatically).
// - Pure presentation actions only (never clicks, types, or sends messages on the user's behalf).

import { randomUUID } from 'node:crypto';

export type ClientPlatform = 'macos' | 'web' | 'ios' | 'other';

export interface ClientDeviceHeartbeatInput {
  deviceId: string;
  deviceName?: string;
  platform?: string;
  canCaptureWindows?: boolean;
  screenRecordingGranted?: boolean;
  openApps?: unknown;
  installedApps?: unknown;
  activeApp?: unknown;
}

export interface ClientDeviceRecord {
  deviceId: string;
  deviceName: string;
  platform: ClientPlatform;
  canCaptureWindows: boolean;
  screenRecordingGranted: boolean;
  openApps: string[];
  installedApps: string[];
  activeApp: string | null;
  lastSeenAt: number;
}

export interface ClientActionDispatchEvent {
  actionId: string;
  deviceId: string;
  action: 'present_app';
  appName: string;
  focus: boolean;
  sessionId?: string;
}

export interface ClientActionResultInput {
  actionId: string;
  ok: boolean;
  status?: string;
  appName?: string;
  error?: string;
}

export interface ClientActionOutcome {
  ok: boolean;
  status: 'presented' | 'permission_required' | 'not_found' | 'offline' | 'timeout' | 'error';
  deviceId?: string;
  deviceName?: string;
  appName: string;
  message: string;
}

const DEVICE_ID_RE = /^[\w-]{1,80}$/;
const DEFAULT_TTL_MS = 90_000;
const DEFAULT_ACTION_TIMEOUT_MS = 8_000;
const MAX_DEVICES = 32;
const MAX_OPEN_APPS = 80;
const MAX_INSTALLED_APPS = 300;
const MAX_PENDING_ACTIONS = 64;

function stripControlChars(raw: string): string {
  // Remove ASCII control chars / newlines so names never break formatting or logs.
  let out = '';
  for (let i = 0; i < raw.length; i++) {
    const code = raw.charCodeAt(i);
    if (code >= 0x20 && code !== 0x7f) out += raw[i];
  }
  return out.trim();
}

function sanitizeAppList(raw: unknown, limit: number): string[] {
  if (!Array.isArray(raw)) return [];
  const seen = new Set<string>();
  const out: string[] = [];
  for (const item of raw) {
    if (typeof item !== 'string') continue;
    const cleaned = stripControlChars(item).slice(0, 80);
    if (!cleaned) continue;
    const key = cleaned.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    out.push(cleaned);
    if (out.length >= limit) break;
  }
  out.sort((a, b) => a.localeCompare(b, undefined, { sensitivity: 'base' }));
  return out;
}

function parsePlatform(raw: unknown): ClientPlatform {
  if (raw === 'macos' || raw === 'web' || raw === 'ios') return raw;
  return 'other';
}

interface PendingAction {
  deviceId: string;
  deviceName: string;
  appName: string;
  resolve: (outcome: ClientActionOutcome) => void;
  timer: ReturnType<typeof setTimeout>;
}

export class ClientDeviceRegistry {
  private readonly devices = new Map<string, ClientDeviceRecord>();
  private readonly sessionDevice = new Map<string, string>();
  private readonly pending = new Map<string, PendingAction>();
  private readonly ttlMs: number;
  private readonly now: () => number;
  private readonly onDispatch?: (event: ClientActionDispatchEvent) => void;

  constructor(opts?: {
    ttlMs?: number;
    now?: () => number;
    onDispatch?: (event: ClientActionDispatchEvent) => void;
  }) {
    this.ttlMs = opts?.ttlMs ?? DEFAULT_TTL_MS;
    this.now = opts?.now ?? (() => Date.now());
    this.onDispatch = opts?.onDispatch;
  }

  static isValidDeviceId(raw: unknown): raw is string {
    return typeof raw === 'string' && DEVICE_ID_RE.test(raw);
  }

  heartbeat(input: ClientDeviceHeartbeatInput): ClientDeviceRecord {
    if (!ClientDeviceRegistry.isValidDeviceId(input.deviceId)) {
      throw new Error('Invalid deviceId.');
    }
    this.pruneExpired();

    const ts = this.now();
    const deviceName =
      typeof input.deviceName === 'string' && stripControlChars(input.deviceName)
        ? stripControlChars(input.deviceName).slice(0, 80)
        : 'Connected Mac';
    const activeApp =
      typeof input.activeApp === 'string' && stripControlChars(input.activeApp)
        ? stripControlChars(input.activeApp).slice(0, 80)
        : null;

    const record: ClientDeviceRecord = {
      deviceId: input.deviceId,
      deviceName,
      platform: parsePlatform(input.platform),
      canCaptureWindows: input.canCaptureWindows === true,
      screenRecordingGranted: input.screenRecordingGranted === true,
      openApps: sanitizeAppList(input.openApps, MAX_OPEN_APPS),
      installedApps: sanitizeAppList(input.installedApps, MAX_INSTALLED_APPS),
      activeApp,
      lastSeenAt: ts,
    };

    if (!this.devices.has(record.deviceId) && this.devices.size >= MAX_DEVICES) {
      // Evict the oldest device entry to keep memory strictly bounded.
      let oldestId: string | undefined;
      let oldestTs = Infinity;
      for (const [id, dev] of this.devices) {
        if (dev.lastSeenAt < oldestTs) {
          oldestTs = dev.lastSeenAt;
          oldestId = id;
        }
      }
      if (oldestId) this.devices.delete(oldestId);
    }

    this.devices.set(record.deviceId, record);
    return record;
  }

  noteSessionDevice(sessionId: string, deviceId: unknown): void {
    if (!sessionId || !ClientDeviceRegistry.isValidDeviceId(deviceId)) return;
    this.sessionDevice.set(sessionId, deviceId);
    // Refresh liveness timestamp if already registered so an active session's device stays preferred.
    const existing = this.devices.get(deviceId);
    if (existing) {
      existing.lastSeenAt = this.now();
    }
  }

  /** Returns the most recently associated client device ID for `sessionId`, if any. */
  deviceForSession(sessionId: string): string | undefined {
    if (!sessionId) return undefined;
    return this.sessionDevice.get(sessionId);
  }

  listOnline(): ClientDeviceRecord[] {
    this.pruneExpired();
    return [...this.devices.values()].sort((a, b) => b.lastSeenAt - a.lastSeenAt);
  }

  resolveTargetDevice(sessionId?: string, requestedDeviceId?: string): ClientDeviceRecord | null {
    this.pruneExpired();
    if (requestedDeviceId) {
      const explicit = this.devices.get(requestedDeviceId);
      if (explicit) return explicit;
      return null;
    }
    if (sessionId) {
      const preferredId = this.sessionDevice.get(sessionId);
      if (preferredId) {
        const preferred = this.devices.get(preferredId);
        if (preferred && preferred.canCaptureWindows) return preferred;
      }
    }
    const online = this.listOnline();
    return online.find((d) => d.canCaptureWindows) ?? online[0] ?? null;
  }

  formatListForAgent(sessionId?: string, query?: string): string {
    const online = this.listOnline();
    if (online.length === 0) {
      return 'No connected Superspace client Mac is currently reporting local apps. The user may be on the web UI or a client without live app capture.';
    }

    const preferredId = sessionId ? this.sessionDevice.get(sessionId) : undefined;
    const needle = query ? stripControlChars(query).toLowerCase() : '';
    const lines: string[] = [];

    for (const dev of online) {
      const isPreferred = dev.deviceId === preferredId;
      const capNote = dev.canCaptureWindows
        ? dev.screenRecordingGranted
          ? 'live window capture ready'
          : 'live window capture supported (Screen Recording permission not yet granted)'
        : 'no live window capture';
      lines.push(
        `Device: ${dev.deviceName} (deviceId: ${dev.deviceId}${isPreferred ? ', active for this session' : ''}) — ${dev.platform}, ${capNote}`,
      );
      if (dev.activeApp) {
        lines.push(`  Currently shown in Space: ${dev.activeApp}`);
      }

      const openMatches = needle
        ? dev.openApps.filter((a) => a.toLowerCase().includes(needle))
        : dev.openApps;
      lines.push(`  Open apps (${openMatches.length}): ${openMatches.length > 0 ? openMatches.join(', ') : '(none matching)'}`);

      const installedMatches = needle
        ? dev.installedApps.filter((a) => a.toLowerCase().includes(needle))
        : dev.installedApps;
      if (installedMatches.length > 0) {
        const cap = needle ? 80 : 60;
        const shown = installedMatches.slice(0, cap).join(', ');
        const extra = installedMatches.length > cap ? ` … (+${installedMatches.length - cap} more; pass query to filter)` : '';
        lines.push(`  Installed apps (${installedMatches.length}): ${shown}${extra}`);
      } else {
        lines.push(`  Installed apps (0): (none matching)`);
      }
    }

    return lines.join('\n');
  }

  dispatchPresentApp(params: {
    sessionId?: string;
    deviceId?: string;
    appName: string;
    focus?: boolean;
    timeoutMs?: number;
  }): Promise<ClientActionOutcome> {
    const cleanApp = stripControlChars(params.appName).slice(0, 80);
    if (!cleanApp) {
      return Promise.resolve({
        ok: false,
        status: 'error',
        appName: '',
        message: 'Provide an appName (for example "Signal", "Safari", or "Notes").',
      });
    }

    const target = this.resolveTargetDevice(params.sessionId, params.deviceId);
    if (!target) {
      return Promise.resolve({
        ok: false,
        status: 'offline',
        appName: cleanApp,
        message: params.deviceId
          ? `Connected client device "${params.deviceId}" is not currently online.`
          : 'No connected Superspace Mac client is currently online to stream a live app window.',
      });
    }
    if (!target.canCaptureWindows) {
      return Promise.resolve({
        ok: false,
        status: 'error',
        deviceId: target.deviceId,
        deviceName: target.deviceName,
        appName: cleanApp,
        message: `${target.deviceName} does not support live macOS window capture.`,
      });
    }

    if (this.pending.size >= MAX_PENDING_ACTIONS) {
      return Promise.resolve({
        ok: false,
        status: 'error',
        deviceId: target.deviceId,
        deviceName: target.deviceName,
        appName: cleanApp,
        message: 'Too many pending client presentation actions; wait a moment and try again.',
      });
    }

    const actionId = randomUUID();
    const timeoutMs = Math.max(500, Math.min(20_000, params.timeoutMs ?? DEFAULT_ACTION_TIMEOUT_MS));

    return new Promise<ClientActionOutcome>((resolve) => {
      const timer = setTimeout(() => {
        this.pending.delete(actionId);
        resolve({
          ok: false,
          status: 'timeout',
          deviceId: target.deviceId,
          deviceName: target.deviceName,
          appName: cleanApp,
          message: `Sent request to open ${cleanApp} on ${target.deviceName}, but the client did not confirm within ${Math.round(timeoutMs / 1000)}s.`,
        });
      }, timeoutMs);
      timer.unref();

      this.pending.set(actionId, {
        deviceId: target.deviceId,
        deviceName: target.deviceName,
        appName: cleanApp,
        resolve,
        timer,
      });

      this.onDispatch?.({
        actionId,
        deviceId: target.deviceId,
        action: 'present_app',
        appName: cleanApp,
        focus: params.focus === true,
        ...(params.sessionId ? { sessionId: params.sessionId } : {}),
      });
    });
  }

  resolveActionResult(input: ClientActionResultInput): boolean {
    if (typeof input.actionId !== 'string' || !input.actionId) return false;
    const entry = this.pending.get(input.actionId);
    if (!entry) return false;
    this.pending.delete(input.actionId);
    clearTimeout(entry.timer);

    const appName =
      typeof input.appName === 'string' && stripControlChars(input.appName)
        ? stripControlChars(input.appName).slice(0, 80)
        : entry.appName;
    const errDetail =
      typeof input.error === 'string' && stripControlChars(input.error)
        ? stripControlChars(input.error).slice(0, 240)
        : undefined;

    if (input.ok) {
      const status = input.status === 'permission_required' ? 'permission_required' : 'presented';
      const message =
        status === 'permission_required'
          ? `Opened the Space app slot for ${appName} on ${entry.deviceName}, waiting for the user to grant Screen Recording permission.`
          : `Presented ${appName} live inside the user’s Space on ${entry.deviceName}.`;
      entry.resolve({
        ok: true,
        status,
        deviceId: entry.deviceId,
        deviceName: entry.deviceName,
        appName,
        message,
      });
      return true;
    }

    const status =
      input.status === 'not_found'
        ? 'not_found'
        : input.status === 'permission_required'
          ? 'permission_required'
          : 'error';
    const message =
      errDetail ??
      (status === 'not_found'
        ? `${appName} was not found installed on ${entry.deviceName}.`
        : status === 'permission_required'
          ? `Screen Recording permission is required on ${entry.deviceName} to stream ${appName} inside Space.`
          : `Could not present ${appName} on ${entry.deviceName}.`);

    entry.resolve({
      ok: false,
      status,
      deviceId: entry.deviceId,
      deviceName: entry.deviceName,
      appName,
      message,
    });
    return true;
  }

  private pruneExpired(): void {
    const cutoff = this.now() - this.ttlMs;
    for (const [id, dev] of this.devices) {
      if (dev.lastSeenAt < cutoff) {
        this.devices.delete(id);
      }
    }
  }
}
