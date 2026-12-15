// Explicit human-triggered headless iOS Simulator live frame stream manager (`superspace-sim-host --frame-stream`).
// Enables remote Tailscale Macs (e.g. MacBook Pro paired to Mac Studio) to view and interact with
// Mac Studio's iOS Simulators directly via CoreSimulator IOSurface + IndigoHID — zero Screen Recording
// permission and zero Simulator.app window required.

import { spawn, type ChildProcessWithoutNullStreams } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { existsSync, realpathSync } from 'node:fs';
import type { ServerResponse } from 'node:http';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import type {
  SimGrantRecord,
  SimSnapshotElement,
  SimSnapshotResult,
  SimulatorDeviceItem,
} from '../shared/types.ts';

const REPO_ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
export const SIM_UDID_RE = /^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$/;
const MAX_STDOUT_LINE_BYTES = 8 * 1024 * 1024;
const IDLE_TIMEOUT_MS = 5 * 60 * 1000;

export const DEFAULT_SIM_GRANT_TTL_MS = 15 * 60 * 1000;
export const MIN_SIM_GRANT_TTL_MS = 60_000;
export const MAX_SIM_GRANT_TTL_MS = 3_600_000;
export const SIM_SNAPSHOT_TTL_MS = 60_000;
export const MAX_SIM_SNAPSHOTS = 16;
export const MAX_SIM_ACTIONS_PER_CALL = 10;
export const MAX_SIM_ACTION_SUMMARY_CHARS = 120;
export const MAX_SIM_TYPE_CHARS = 200;
export const MAX_SIM_SCREENSHOT_BASE64_CHARS = 512 * 1024;
export const ALLOWED_SIM_BUTTONS = ['home', 'lock', 'volumeUp', 'volumeDown'] as const;
export type SimHardwareButton = (typeof ALLOWED_SIM_BUTTONS)[number];
export const MAX_BOOTED_SIMULATORS = 2;
export const DEFAULT_SIM_IDLE_SHUTDOWN_MS = 15 * 60 * 1000;

export class SimHostError extends Error {
  status: number;
  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

function normalizeUdid(raw: string): string {
  return raw.trim().toUpperCase();
}

export interface SimulatorStreamFrame {
  gen: number;
  width: number;
  height: number;
  imageBase64: string;
}

export interface SimulatorStreamInputEvent {
  type: 'mouseDown' | 'mouseUp' | 'mouseDragged' | 'scroll' | 'keyDown' | 'button' | 'appearance' | 'frameAck';
  nx?: number;
  ny?: number;
  dx?: number;
  dy?: number;
  chars?: string;
  keyCode?: number;
  modifiers?: number;
  name?: 'home' | 'lock' | 'volumeUp' | 'volumeDown';
  mode?: 'dark' | 'light';
  gen?: number;
}

interface PendingSnapshotWaiter {
  resolve: (result: SimSnapshotResult) => void;
  reject: (err: Error) => void;
  timer: ReturnType<typeof setTimeout>;
}

interface ActiveSimStreamRun {
  runId: string;
  udid: string;
  phase: 'connecting' | 'running' | 'error';
  statusNote: string;
  latestFrame: SimulatorStreamFrame | null;
  subscribers: Set<ServerResponse>;
  pendingDrainSubscribers: WeakSet<ServerResponse>;
  pendingSnapshots: Map<string, PendingSnapshotWaiter>;
  proc: ChildProcessWithoutNullStreams | null;
  cancelled: boolean;
  lastActivityAt: number;
  disconnectReapTimer: ReturnType<typeof setTimeout> | null;
}

function resolveSimHostBinary(): string | null {
  const candidates = [
    ...(process.env.SUPERSPACE_SIM_HOST_BIN ? [process.env.SUPERSPACE_SIM_HOST_BIN] : []),
    '/Applications/Superspace.app/Contents/Helpers/superspace-sim-host',
    join(REPO_ROOT, 'apps', 'macos', '.build', 'release', 'superspace-sim-host'),
    join(REPO_ROOT, 'apps', 'macos', '.build', 'debug', 'superspace-sim-host'),
  ];
  for (const c of candidates) {
    if (existsSync(c)) {
      try {
        return realpathSync(c);
      } catch {
        return c;
      }
    }
  }
  return null;
}

function sendSSE(res: ServerResponse, event: string, data: unknown, allowDropIfBackpressured = false): void {
  try {
    if (res.writableEnded || res.destroyed) return;
    if (allowDropIfBackpressured && res.writableNeedDrain) return;
    res.write(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
  } catch {
    // ignore broken pipe
  }
}

export class SimulatorStreamManager {
  private activeRun: ActiveSimStreamRun | null = null;
  private readonly runsById = new Map<string, ActiveSimStreamRun>();
  private readonly idleTimer: ReturnType<typeof setInterval>;

  constructor() {
    this.idleTimer = setInterval(() => this.reapIdleRuns(), 30_000);
    this.idleTimer.unref?.();
  }

  start(opts: { udid: string; appearance?: 'dark' | 'light' }): {
    runId: string;
    phase: string;
    statusNote: string;
  } {
    const udid = opts.udid.trim();
    if (!SIM_UDID_RE.test(udid)) {
      throw new Error('Invalid Simulator UDID.');
    }
    const helperBin = resolveSimHostBinary();
    if (!helperBin) {
      throw new Error('superspace-sim-host helper not found on host Mac. Rebuild Superspace.app.');
    }

    // Keep at most 1 active remote Simulator stream on the host Mac at a time
    if (this.activeRun) {
      this.terminateRun(this.activeRun);
    }

    const runId = randomUUID();
    const appearance = opts.appearance === 'light' ? 'light' : 'dark';
    const run: ActiveSimStreamRun = {
      runId,
      udid,
      phase: 'connecting',
      statusNote: 'Attaching headless CoreSimulator framebuffer…',
      latestFrame: null,
      subscribers: new Set(),
      pendingDrainSubscribers: new WeakSet(),
      pendingSnapshots: new Map(),
      proc: null,
      cancelled: false,
      lastActivityAt: Date.now(),
      disconnectReapTimer: null,
    };
    this.activeRun = run;
    this.runsById.set(runId, run);

    const proc = spawn(
      helperBin,
      ['--udid', udid, '--frame-stream', '--appearance', appearance],
      {
        stdio: ['pipe', 'pipe', 'pipe'],
      },
    );
    run.proc = proc;

    let stdoutBuf = '';
    let stderrBuf = '';
    proc.on('error', (err) => {
      if (run.proc === proc) run.proc = null;
      if (run.cancelled) return;
      this.failRun(run, err?.message || 'Failed to launch superspace-sim-host.');
      this.terminateRun(run);
    });
    proc.stdin.on('error', () => {
      // Ignore EPIPE when helper exits mid-write; close/error handlers clean up run state.
    });
    proc.stderr.on('data', (chunk: Buffer) => {
      if (stderrBuf.length < 16_384) stderrBuf += chunk.toString('utf8');
    });

    proc.stdout.on('data', (chunk: Buffer) => {
      if (run.cancelled) return;
      stdoutBuf += chunk.toString('utf8');
      if (stdoutBuf.length > MAX_STDOUT_LINE_BYTES) {
        this.failRun(run, 'Simulator frame exceeded 8 MiB limit.');
        this.terminateRun(run);
        return;
      }
      let nlIdx = stdoutBuf.indexOf('\n');
      while (nlIdx !== -1) {
        const line = stdoutBuf.slice(0, nlIdx).trim();
        stdoutBuf = stdoutBuf.slice(nlIdx + 1);
        nlIdx = stdoutBuf.indexOf('\n');
        if (!line) continue;
        try {
          const msg = JSON.parse(line) as Record<string, unknown>;
          if (msg.type === 'frame' && typeof msg.imageBase64 === 'string') {
            const frame: SimulatorStreamFrame = {
              gen: Number(msg.gen ?? 1),
              width: Number(msg.width ?? 0),
              height: Number(msg.height ?? 0),
              imageBase64: msg.imageBase64,
            };
            run.latestFrame = frame;
            if (run.phase !== 'running') {
              run.phase = 'running';
              run.statusNote = 'Live Remote Simulator · CoreSimulator';
              this.broadcastStatus(run);
            }
            for (const sub of run.subscribers) {
              this.sendFrameToSubscriber(run, sub, frame);
            }
          } else if (msg.type === 'snapshot') {
            const reqId = typeof msg.requestId === 'string' ? msg.requestId : '';
            const waiter = reqId ? run.pendingSnapshots.get(reqId) : undefined;
            if (waiter) {
              clearTimeout(waiter.timer);
              run.pendingSnapshots.delete(reqId);
              waiter.resolve(parseRawSnapshotMessage(msg, run.udid));
            }
          } else if (msg.type === 'error' && typeof msg.message === 'string') {
            this.failRun(run, msg.message);
            this.terminateRun(run);
          }
        } catch {
          // ignore malformed line
        }
      }
    });

    proc.on('close', (code) => {
      if (run.proc === proc) run.proc = null;
      if (run.cancelled) return;
      if (code !== 0) {
        const errText = stderrBuf.trim().slice(0, 300);
        this.failRun(run, errText || `Headless simulator exited (status ${code ?? -1})`);
      }
    });

    return {
      runId: run.runId,
      phase: run.phase,
      statusNote: run.statusNote,
    };
  }

  attachEvents(runId: string, res: ServerResponse): boolean {
    const run = this.runsById.get(runId);
    if (!run || run.cancelled) return false;
    run.lastActivityAt = Date.now();
    if (run.disconnectReapTimer) {
      clearTimeout(run.disconnectReapTimer);
      run.disconnectReapTimer = null;
    }

    res.writeHead(200, {
      'Content-Type': 'text/event-stream',
      'Cache-Control': 'no-cache, no-transform',
      Connection: 'keep-alive',
      'X-Accel-Buffering': 'no',
    });
    run.subscribers.add(res);
    sendSSE(res, 'status', {
      runId: run.runId,
      phase: run.phase,
      statusNote: run.statusNote,
    });
    if (run.latestFrame) {
      sendSSE(res, 'frame', run.latestFrame);
    }

    const keepalive = setInterval(() => {
      if (res.writableEnded || res.destroyed) return;
      try { res.write(': ping\n\n'); } catch { /* ignore */ }
    }, 15_000);

    res.on('close', () => {
      clearInterval(keepalive);
      run.subscribers.delete(res);
      if (!run.cancelled && run.subscribers.size === 0 && !run.disconnectReapTimer) {
        run.disconnectReapTimer = setTimeout(() => {
          run.disconnectReapTimer = null;
          if (!run.cancelled && run.subscribers.size === 0) {
            this.terminateRun(run);
          }
        }, 15_000);
        run.disconnectReapTimer.unref?.();
      }
    });
    return true;
  }

  sendInput(runId: string, event: SimulatorStreamInputEvent): boolean {
    const run = this.runsById.get(runId);
    if (!run || run.cancelled || !run.proc) return false;
    const stdin = run.proc.stdin;
    if (stdin.writableEnded || stdin.destroyed) return false;
    if (stdin.writableNeedDrain && stdin.writableLength > 64 * 1024) return false;
    run.lastActivityAt = Date.now();
    const clean = this.sanitizeInputEvent(event);
    if (!clean) return false;
    try {
      stdin.write(JSON.stringify(clean) + '\n');
      return true;
    } catch {
      return false;
    }
  }

  private sendFrameToSubscriber(run: ActiveSimStreamRun, sub: ServerResponse, frame: SimulatorStreamFrame): void {
    if (sub.writableEnded || sub.destroyed) return;
    if (sub.writableNeedDrain) {
      // Schedule a single drain retry so a static Simulator never leaves a backpressured client on a stale frame.
      if (!run.pendingDrainSubscribers.has(sub)) {
        run.pendingDrainSubscribers.add(sub);
        sub.once('drain', () => {
          run.pendingDrainSubscribers.delete(sub);
          if (run.cancelled || !run.subscribers.has(sub) || sub.writableEnded || sub.destroyed) return;
          if (run.latestFrame) {
            sendSSE(sub, 'frame', run.latestFrame, false);
          }
        });
      }
      return;
    }
    sendSSE(sub, 'frame', frame, false);
  }

  hasActiveRunForUdid(udid: string): boolean {
    const norm = normalizeUdid(udid);
    return Boolean(this.activeRun && !this.activeRun.cancelled && normalizeUdid(this.activeRun.udid) === norm && this.activeRun.proc);
  }

  requestSnapshotForUdid(udid: string, timeoutMs = 8000): Promise<SimSnapshotResult | null> {
    const norm = normalizeUdid(udid);
    const run = this.activeRun;
    if (!run || run.cancelled || !run.proc || normalizeUdid(run.udid) !== norm) {
      return Promise.resolve(null);
    }
    const stdin = run.proc.stdin;
    if (stdin.writableEnded || stdin.destroyed) return Promise.resolve(null);
    const requestId = `req-${randomUUID().slice(0, 10)}`;
    run.lastActivityAt = Date.now();
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        run.pendingSnapshots.delete(requestId);
        reject(new SimHostError(504, 'Timed out waiting for Simulator AX snapshot.'));
      }, timeoutMs);
      timer.unref?.();
      run.pendingSnapshots.set(requestId, { resolve, reject, timer });
      try {
        stdin.write(JSON.stringify({ type: 'snapshot', requestId }) + '\n');
      } catch (err) {
        clearTimeout(timer);
        run.pendingSnapshots.delete(requestId);
        reject(err instanceof Error ? err : new Error('Failed to send snapshot command.'));
      }
    });
  }

  sendInputForUdid(udid: string, event: SimulatorStreamInputEvent): boolean {
    const norm = normalizeUdid(udid);
    const run = this.activeRun;
    if (!run || run.cancelled || normalizeUdid(run.udid) !== norm) return false;
    return this.sendInput(run.runId, event);
  }

  stopRun(runId: string): boolean {
    const run = this.runsById.get(runId);
    if (!run) return false;
    this.terminateRun(run);
    return true;
  }

  stopAll(syncCleanup = false): void {
    clearInterval(this.idleTimer);
    for (const run of [...this.runsById.values()]) {
      this.terminateRun(run, syncCleanup);
    }
  }

  private sanitizeInputEvent(ev: SimulatorStreamInputEvent): Record<string, unknown> | null {
    switch (ev.type) {
      case 'mouseDown':
      case 'mouseUp':
      case 'mouseDragged':
        return {
          type: ev.type,
          nx: Math.max(0, Math.min(1, Number.isFinite(ev.nx) ? Number(ev.nx) : 0.5)),
          ny: Math.max(0, Math.min(1, Number.isFinite(ev.ny) ? Number(ev.ny) : 0.5)),
        };
      case 'scroll':
        return {
          type: 'scroll',
          dx: Number.isFinite(ev.dx) ? Number(ev.dx) : 0,
          dy: Number.isFinite(ev.dy) ? Number(ev.dy) : 0,
        };
      case 'keyDown':
        return {
          type: 'keyDown',
          chars: typeof ev.chars === 'string' ? ev.chars.slice(0, 16) : '',
          keyCode: Math.max(0, Math.min(255, Math.round(Number(ev.keyCode ?? 0) || 0))),
          modifiers: Math.max(0, Math.round(Number(ev.modifiers ?? 0) || 0)),
        };
      case 'button': {
        const name = ev.name;
        if (name !== 'home' && name !== 'lock' && name !== 'volumeUp' && name !== 'volumeDown') return null;
        return { type: 'button', name };
      }
      case 'appearance':
        return { type: 'appearance', mode: ev.mode === 'light' ? 'light' : 'dark' };
      case 'frameAck':
        return { type: 'frameAck', gen: Math.max(0, Math.round(Number(ev.gen ?? 0) || 0)) };
      default:
        return null;
    }
  }

  private broadcastStatus(run: ActiveSimStreamRun): void {
    const payload = {
      runId: run.runId,
      phase: run.phase,
      statusNote: run.statusNote,
    };
    for (const sub of run.subscribers) {
      sendSSE(sub, 'status', payload);
    }
  }

  private failRun(run: ActiveSimStreamRun, note: string): void {
    if (run.cancelled) return;
    run.phase = 'error';
    run.statusNote = note;
    this.broadcastStatus(run);
  }

  private terminateRun(run: ActiveSimStreamRun, syncCleanup = false): void {
    if (run.cancelled) return;
    run.cancelled = true;
    if (run.disconnectReapTimer) {
      clearTimeout(run.disconnectReapTimer);
      run.disconnectReapTimer = null;
    }
    if (this.activeRun?.runId === run.runId) {
      this.activeRun = null;
    }
    this.runsById.delete(run.runId);
    if (run.proc) {
      const p = run.proc;
      run.proc = null;
      try { p.stdin.end(); } catch { /* ignore */ }
      try { p.kill('SIGTERM'); } catch { /* ignore */ }
      if (syncCleanup) {
        try { p.kill('SIGKILL'); } catch { /* ignore */ }
      } else {
        setTimeout(() => { try { p.kill('SIGKILL'); } catch { /* ignore */ } }, 400).unref?.();
      }
    }
    for (const waiter of run.pendingSnapshots.values()) {
      clearTimeout(waiter.timer);
      waiter.reject(new SimHostError(410, 'Simulator stream ended before snapshot completed.'));
    }
    run.pendingSnapshots.clear();
    for (const sub of run.subscribers) {
      try { sub.end(); } catch { /* ignore */ }
    }
    run.subscribers.clear();
  }

  private reapIdleRuns(): void {
    const now = Date.now();
    for (const run of [...this.runsById.values()]) {
      if (now - run.lastActivityAt > IDLE_TIMEOUT_MS && run.subscribers.size === 0) {
        this.terminateRun(run);
      }
    }
  }
}

// ---- Host-Enforced Human Grants (`SimGrantStore`) -------------------------------------

/**
 * Explicit host-owned store for time-bounded human grants binding `(sessionId, udid)`.
 * CRITICAL SECURITY INVARIANT: Only authenticated human HTTP endpoints may create or revoke
 * grants (`grantedBy: 'human'`). Agent tools may NEVER create, extend, or bypass grants.
 */
export class SimGrantStore {
  private readonly grants = new Map<string, SimGrantRecord>();

  grant(opts: {
    sessionId: string;
    udid: string;
    deviceName?: string;
    ttlMs?: number;
    now?: number;
  }): SimGrantRecord {
    const sessionId = typeof opts.sessionId === 'string' ? opts.sessionId.trim() : '';
    if (!sessionId) {
      throw new SimHostError(400, 'Provide a valid sessionId for the Simulator grant.');
    }
    const rawUdid = typeof opts.udid === 'string' ? opts.udid.trim() : '';
    if (!SIM_UDID_RE.test(rawUdid)) {
      throw new SimHostError(400, 'Invalid Simulator UDID.');
    }
    const now = typeof opts.now === 'number' && Number.isFinite(opts.now) ? opts.now : Date.now();
    const rawTtl =
      typeof opts.ttlMs === 'number' && Number.isFinite(opts.ttlMs)
        ? Math.round(opts.ttlMs)
        : DEFAULT_SIM_GRANT_TTL_MS;
    const ttlMs = Math.max(MIN_SIM_GRANT_TTL_MS, Math.min(MAX_SIM_GRANT_TTL_MS, rawTtl));

    const normUdid = normalizeUdid(rawUdid);
    // Supersede any existing active grant for the exact same (sessionId, udid) pair.
    for (const g of this.grants.values()) {
      if (!g.revokedAt && g.sessionId === sessionId && normalizeUdid(g.udid) === normUdid) {
        g.revokedAt = now;
      }
    }

    const record: SimGrantRecord = {
      id: `sgrant-${randomUUID().slice(0, 12)}`,
      sessionId,
      udid: rawUdid,
      ...(opts.deviceName && opts.deviceName.trim() ? { deviceName: opts.deviceName.trim().slice(0, 120) } : {}),
      grantedBy: 'human',
      createdAt: now,
      expiresAt: now + ttlMs,
    };
    this.grants.set(record.id, record);
    return { ...record };
  }

  listActive(opts?: { sessionId?: string; now?: number }): SimGrantRecord[] {
    const now = typeof opts?.now === 'number' && Number.isFinite(opts.now) ? opts.now : Date.now();
    const sessionFilter = opts?.sessionId?.trim();
    const out: SimGrantRecord[] = [];
    for (const g of this.grants.values()) {
      if (g.revokedAt !== undefined) continue;
      if (now >= g.expiresAt) continue;
      if (sessionFilter && g.sessionId !== sessionFilter) continue;
      out.push({ ...g });
    }
    out.sort((a, b) => b.createdAt - a.createdAt);
    return out;
  }

  getActiveGrant(sessionId: string, udid: string, now = Date.now()): SimGrantRecord | undefined {
    const cleanSession = typeof sessionId === 'string' ? sessionId.trim() : '';
    const cleanUdid = typeof udid === 'string' ? udid.trim() : '';
    if (!cleanSession || !SIM_UDID_RE.test(cleanUdid)) return undefined;
    const normUdid = normalizeUdid(cleanUdid);
    for (const g of this.grants.values()) {
      if (g.revokedAt !== undefined) continue;
      if (now >= g.expiresAt) continue;
      if (g.sessionId === cleanSession && normalizeUdid(g.udid) === normUdid) {
        return { ...g };
      }
    }
    return undefined;
  }

  hasActiveGrant(sessionId: string, udid: string, now = Date.now()): boolean {
    return this.getActiveGrant(sessionId, udid, now) !== undefined;
  }

  hasAnyActiveGrantForUdid(udid: string, now = Date.now()): boolean {
    const normUdid = normalizeUdid(udid);
    for (const g of this.grants.values()) {
      if (g.revokedAt !== undefined) continue;
      if (now >= g.expiresAt) continue;
      if (normalizeUdid(g.udid) === normUdid) return true;
    }
    return false;
  }

  /** Fail-closed host check: refuses unless this exact `(sessionId, udid)` holds an active human grant. */
  assertGranted(sessionId: string, udid: string, now = Date.now()): SimGrantRecord {
    const grant = this.getActiveGrant(sessionId, udid, now);
    if (!grant) {
      throw new SimHostError(
        403,
        'iOS Simulator access denied: no active human grant exists for this session and simulator UDID. Ask the user to grant access in Superspace.',
      );
    }
    return grant;
  }

  /** Revalidates a specific previously-issued grant ID (blocks TOCTOU after mid-operation revocation or expiry). */
  assertGrantById(grantId: string, sessionId: string, udid: string, now = Date.now()): SimGrantRecord {
    const g = this.grants.get(grantId);
    if (!g || g.revokedAt !== undefined || now >= g.expiresAt || g.sessionId !== sessionId.trim() || normalizeUdid(g.udid) !== normalizeUdid(udid)) {
      throw new SimHostError(
        403,
        'iOS Simulator grant expired or was revoked during operation.',
      );
    }
    return g;
  }

  revoke(grantId: string, now = Date.now()): boolean {
    const cleanId = typeof grantId === 'string' ? grantId.trim() : '';
    if (!cleanId) return false;
    const g = this.grants.get(cleanId);
    if (!g || g.revokedAt !== undefined) return false;
    g.revokedAt = now;
    return true;
  }

  revokeForSession(sessionId: string, now = Date.now()): number {
    const cleanSession = typeof sessionId === 'string' ? sessionId.trim() : '';
    if (!cleanSession) return 0;
    let count = 0;
    for (const g of this.grants.values()) {
      if (g.sessionId === cleanSession && g.revokedAt === undefined) {
        g.revokedAt = now;
        count += 1;
      }
    }
    return count;
  }
}

// ---- AX Snapshot Redaction & Short-Lived Ref Cache (`SimSnapshotCache`) ----------------

const SECURE_ROLE_RE = /AXSecureTextField|secure.*text/i;
const SECURE_LABEL_RE = /\b(?:password|passcode|pin|secret\s*key|one[- ]time\s*code|otp)\b/i;

/** Defense-in-depth redaction for AX snapshot elements: never leaks secure/password field values. */
export function redactSimSnapshotElement(el: SimSnapshotElement): SimSnapshotElement {
  const isSecure =
    el.secure === true ||
    SECURE_ROLE_RE.test(el.role || '') ||
    (typeof el.label === 'string' && SECURE_LABEL_RE.test(el.label));
  if (!isSecure) {
    return {
      ref: el.ref,
      role: el.role,
      ...(el.label !== undefined ? { label: el.label } : {}),
      ...(el.value !== undefined ? { value: el.value } : {}),
      enabled: Boolean(el.enabled),
      frame: {
        x: Number(el.frame.x) || 0,
        y: Number(el.frame.y) || 0,
        w: Number(el.frame.w) || 0,
        h: Number(el.frame.h) || 0,
      },
    };
  }
  return {
    ref: el.ref,
    role: el.role,
    ...(el.label !== undefined ? { label: '[redacted]' } : {}),
    value: '[redacted]',
    enabled: Boolean(el.enabled),
    secure: true,
    frame: {
      x: Number(el.frame.x) || 0,
      y: Number(el.frame.y) || 0,
      w: Number(el.frame.w) || 0,
      h: Number(el.frame.h) || 0,
    },
  };
}

export function redactSimSnapshotElements(elements: SimSnapshotElement[]): SimSnapshotElement[] {
  return elements.map(redactSimSnapshotElement);
}

interface CachedSimSnapshot {
  snapshotId: string;
  udid: string;
  widthPt: number;
  heightPt: number;
  capturedAt: number;
  expiresAt: number;
  elementsByRef: Map<string, SimSnapshotElement>;
}

/**
 * Short-lived snapshot-bound element map (`snapshotId -> Map<ref, element>`, TTL 60s, max 16 snapshots)
 * so `ios_simulator_act` validates every `ref` strictly against its exact `snapshotId` and `udid`.
 */
export class SimSnapshotCache {
  private readonly entries = new Map<string, CachedSimSnapshot>();
  private readonly ttlMs: number;
  private readonly maxSnapshots: number;

  constructor(opts?: { ttlMs?: number; maxSnapshots?: number }) {
    this.ttlMs = opts?.ttlMs ?? SIM_SNAPSHOT_TTL_MS;
    this.maxSnapshots = opts?.maxSnapshots ?? MAX_SIM_SNAPSHOTS;
  }

  put(snapshot: SimSnapshotResult, now = Date.now()): SimSnapshotResult {
    this.prune(now);
    const redactedElements = redactSimSnapshotElements(snapshot.elements ?? []);
    const cleanSnapshot: SimSnapshotResult = {
      snapshotId: snapshot.snapshotId,
      udid: snapshot.udid,
      ...(snapshot.deviceName ? { deviceName: snapshot.deviceName } : {}),
      capturedAt: snapshot.capturedAt || now,
      widthPt: snapshot.widthPt > 0 ? snapshot.widthPt : 393,
      heightPt: snapshot.heightPt > 0 ? snapshot.heightPt : 852,
      elements: redactedElements,
      ...(snapshot.truncated ? { truncated: true } : {}),
    };

    const elementsByRef = new Map<string, SimSnapshotElement>();
    for (const el of redactedElements) {
      if (el.ref) elementsByRef.set(el.ref, el);
    }

    // Refresh insertion order if updating an existing id.
    this.entries.delete(cleanSnapshot.snapshotId);
    this.entries.set(cleanSnapshot.snapshotId, {
      snapshotId: cleanSnapshot.snapshotId,
      udid: cleanSnapshot.udid,
      widthPt: cleanSnapshot.widthPt,
      heightPt: cleanSnapshot.heightPt,
      capturedAt: cleanSnapshot.capturedAt,
      expiresAt: now + this.ttlMs,
      elementsByRef,
    });

    while (this.entries.size > this.maxSnapshots) {
      const oldestKey = this.entries.keys().next().value;
      if (oldestKey === undefined) break;
      this.entries.delete(oldestKey);
    }
    return cleanSnapshot;
  }

  get(snapshotId: string, udid: string, now = Date.now()): CachedSimSnapshot | undefined {
    const cleanId = typeof snapshotId === 'string' ? snapshotId.trim() : '';
    if (!cleanId) return undefined;
    const entry = this.entries.get(cleanId);
    if (!entry) return undefined;
    if (now >= entry.expiresAt) {
      this.entries.delete(cleanId);
      return undefined;
    }
    if (normalizeUdid(entry.udid) !== normalizeUdid(udid)) {
      return undefined;
    }
    return entry;
  }

  resolveRef(
    snapshotId: string | undefined,
    udid: string,
    ref: string,
    now = Date.now(),
  ): { element: SimSnapshotElement; widthPt: number; heightPt: number } {
    const cleanSnap = typeof snapshotId === 'string' ? snapshotId.trim() : '';
    if (!cleanSnap) {
      throw new SimHostError(400, 'Tapping by element ref requires a valid snapshotId from ios_simulator_snapshot.');
    }
    const entry = this.get(cleanSnap, udid, now);
    if (!entry) {
      throw new SimHostError(409, `Snapshot "${cleanSnap}" is missing, expired, or belongs to a different simulator. Take a fresh ios_simulator_snapshot.`);
    }
    const cleanRef = typeof ref === 'string' ? ref.trim() : '';
    const element = entry.elementsByRef.get(cleanRef);
    if (!element) {
      throw new SimHostError(400, `Element ref "${cleanRef}" does not exist in snapshot "${cleanSnap}".`);
    }
    return { element, widthPt: entry.widthPt, heightPt: entry.heightPt };
  }

  size(now = Date.now()): number {
    this.prune(now);
    return this.entries.size;
  }

  private prune(now: number): void {
    for (const [k, v] of this.entries.entries()) {
      if (now >= v.expiresAt) this.entries.delete(k);
    }
  }
}

// ---- Bounded Action Validation (NO pasteboard!) ---------------------------------------

export type ValidatedSimAction =
  | {
      type: 'tap';
      summary: string;
      ref?: string;
      x: number;
      y: number;
      nx: number;
      ny: number;
    }
  | {
      type: 'swipe';
      summary: string;
      fromX: number;
      fromY: number;
      toX: number;
      toY: number;
      fromNx: number;
      fromNy: number;
      toNx: number;
      toNy: number;
      durationMs: number;
    }
  | {
      type: 'type';
      summary: string;
      text: string;
    }
  | {
      type: 'button';
      summary: string;
      button: SimHardwareButton;
    };

function validateActionSummary(raw: unknown, index: number): string {
  if (typeof raw !== 'string') {
    throw new SimHostError(400, `Action #${index + 1} must include a non-empty 1-line summary (<= ${MAX_SIM_ACTION_SUMMARY_CHARS} chars).`);
  }
  if (/[\r\n]/.test(raw)) {
    throw new SimHostError(400, `Action #${index + 1} summary must be a single line (no newlines).`);
  }
  const trimmed = raw.trim();
  if (!trimmed) {
    throw new SimHostError(400, `Action #${index + 1} summary cannot be empty.`);
  }
  if (trimmed.length > MAX_SIM_ACTION_SUMMARY_CHARS) {
    throw new SimHostError(400, `Action #${index + 1} summary exceeds ${MAX_SIM_ACTION_SUMMARY_CHARS} characters.`);
  }
  return trimmed;
}

export function validateSimActions(
  input: { udid: string; snapshotId?: string; actions: unknown },
  snapshotCache: SimSnapshotCache,
  now = Date.now(),
): ValidatedSimAction[] {
  const udid = typeof input.udid === 'string' ? input.udid.trim() : '';
  if (!SIM_UDID_RE.test(udid)) {
    throw new SimHostError(400, 'Invalid Simulator UDID.');
  }
  if (!Array.isArray(input.actions) || input.actions.length === 0) {
    throw new SimHostError(400, 'Provide between 1 and 10 actions.');
  }
  if (input.actions.length > MAX_SIM_ACTIONS_PER_CALL) {
    throw new SimHostError(400, `Too many actions: maximum ${MAX_SIM_ACTIONS_PER_CALL} actions per ios_simulator_act call.`);
  }

  const cachedSnap = input.snapshotId ? snapshotCache.get(input.snapshotId, udid, now) : undefined;
  const screenW = cachedSnap?.widthPt ?? 393;
  const screenH = cachedSnap?.heightPt ?? 852;

  const validated: ValidatedSimAction[] = [];

  for (let i = 0; i < input.actions.length; i++) {
    const raw = input.actions[i];
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
      throw new SimHostError(400, `Action #${i + 1} must be an object.`);
    }
    const obj = raw as Record<string, unknown>;
    const summary = validateActionSummary(obj.summary, i);
    const kind = typeof obj.type === 'string' ? obj.type.trim() : '';

    if (/paste|clipboard|pbcopy|pbpaste/i.test(kind)) {
      throw new SimHostError(400, 'Pasteboard and clipboard actions are strictly forbidden on the host.');
    }

    switch (kind) {
      case 'tap': {
        if (obj.ref !== undefined && obj.ref !== null) {
          if (typeof obj.ref !== 'string' || !obj.ref.trim()) {
            throw new SimHostError(400, `Action #${i + 1}: tap ref must be a non-empty string.`);
          }
          const resolved = snapshotCache.resolveRef(input.snapshotId, udid, obj.ref, now);
          const cx = resolved.element.frame.x + resolved.element.frame.w / 2;
          const cy = resolved.element.frame.y + resolved.element.frame.h / 2;
          validated.push({
            type: 'tap',
            summary,
            ref: resolved.element.ref,
            x: cx,
            y: cy,
            nx: Math.max(0, Math.min(1, cx / Math.max(1, resolved.widthPt))),
            ny: Math.max(0, Math.min(1, cy / Math.max(1, resolved.heightPt))),
          });
        } else {
          const x = obj.x;
          const y = obj.y;
          if (typeof x !== 'number' || !Number.isFinite(x) || x < 0 || typeof y !== 'number' || !Number.isFinite(y) || y < 0) {
            throw new SimHostError(400, `Action #${i + 1}: tap requires either a valid ref or non-negative numeric x and y coordinates.`);
          }
          validated.push({
            type: 'tap',
            summary,
            x,
            y,
            nx: Math.max(0, Math.min(1, x / Math.max(1, screenW))),
            ny: Math.max(0, Math.min(1, y / Math.max(1, screenH))),
          });
        }
        break;
      }
      case 'swipe': {
        const fromX = obj.fromX;
        const fromY = obj.fromY;
        const toX = obj.toX;
        const toY = obj.toY;
        if (
          typeof fromX !== 'number' || !Number.isFinite(fromX) || fromX < 0 ||
          typeof fromY !== 'number' || !Number.isFinite(fromY) || fromY < 0 ||
          typeof toX !== 'number' || !Number.isFinite(toX) || toX < 0 ||
          typeof toY !== 'number' || !Number.isFinite(toY) || toY < 0
        ) {
          throw new SimHostError(400, `Action #${i + 1}: swipe requires non-negative numeric fromX, fromY, toX, toY.`);
        }
        const rawDur = typeof obj.durationMs === 'number' && Number.isFinite(obj.durationMs) ? Math.round(obj.durationMs) : 250;
        const durationMs = Math.max(50, Math.min(1500, rawDur));
        validated.push({
          type: 'swipe',
          summary,
          fromX,
          fromY,
          toX,
          toY,
          fromNx: Math.max(0, Math.min(1, fromX / Math.max(1, screenW))),
          fromNy: Math.max(0, Math.min(1, fromY / Math.max(1, screenH))),
          toNx: Math.max(0, Math.min(1, toX / Math.max(1, screenW))),
          toNy: Math.max(0, Math.min(1, toY / Math.max(1, screenH))),
          durationMs,
        });
        break;
      }
      case 'type': {
        if (typeof obj.text !== 'string' || obj.text.length === 0) {
          throw new SimHostError(400, `Action #${i + 1}: type requires a non-empty text string.`);
        }
        if (obj.text.length > MAX_SIM_TYPE_CHARS) {
          throw new SimHostError(400, `Action #${i + 1}: type text exceeds ${MAX_SIM_TYPE_CHARS} characters.`);
        }
        validated.push({
          type: 'type',
          summary,
          text: obj.text,
        });
        break;
      }
      case 'button': {
        const btn = obj.button;
        if (typeof btn !== 'string' || !(ALLOWED_SIM_BUTTONS as readonly string[]).includes(btn)) {
          throw new SimHostError(
            400,
            `Action #${i + 1}: button must be one of ${ALLOWED_SIM_BUTTONS.join(', ')}.`,
          );
        }
        validated.push({
          type: 'button',
          summary,
          button: btn as SimHardwareButton,
        });
        break;
      }
      default:
        throw new SimHostError(
          400,
          `Action #${i + 1}: unsupported action type "${kind}". Allowed types: tap, swipe, type, button.`,
        );
    }
  }

  return validated;
}

// ---- Idle Booted-Simulator Policy (`SimulatorLifecycleTracker`) ------------------------

interface BootedSimEntry {
  udid: string;
  bootedAt: number;
  lastActivityAt: number;
}

/**
 * Tracks ONLY simulators booted by Superspace (`superspaceBootedUdids`), enforces the
 * `MAX_BOOTED_SIMULATORS = 2` cap when Superspace boots new devices, and shuts down idle
 * Superspace-booted devices after `idleTimeoutMs` (default 15 min) — NEVER shutting down
 * Simulators that the user booted externally!
 */
export class SimulatorLifecycleTracker {
  private readonly superspaceBootedUdids = new Map<string, BootedSimEntry>();
  private readonly maxBooted: number;
  private readonly idleTimeoutMs: number;
  private readonly shutdownFn: (udid: string) => Promise<void>;
  private readonly isProtected: (udid: string) => boolean;
  private readonly nowFn: () => number;
  private readonly timer?: ReturnType<typeof setInterval>;

  constructor(opts: {
    maxBooted?: number;
    idleTimeoutMs?: number;
    shutdownFn: (udid: string) => Promise<void>;
    isProtected?: (udid: string) => boolean;
    nowFn?: () => number;
    autoReap?: boolean;
  }) {
    this.maxBooted = opts.maxBooted ?? MAX_BOOTED_SIMULATORS;
    this.idleTimeoutMs = opts.idleTimeoutMs ?? DEFAULT_SIM_IDLE_SHUTDOWN_MS;
    this.shutdownFn = opts.shutdownFn;
    this.isProtected = opts.isProtected ?? (() => false);
    this.nowFn = opts.nowFn ?? (() => Date.now());
    if (opts.autoReap !== false) {
      const intervalMs = Math.max(5_000, Math.min(60_000, Math.floor(this.idleTimeoutMs / 3)));
      this.timer = setInterval(() => {
        void this.reapIdleSimulators().catch(() => {});
      }, intervalMs);
      this.timer.unref?.();
    }
  }

  isSuperspaceBooted(udid: string): boolean {
    return this.superspaceBootedUdids.has(normalizeUdid(udid));
  }

  listSuperspaceBooted(): string[] {
    return [...this.superspaceBootedUdids.values()].map((e) => e.udid);
  }

  /**
   * Enforces `MAX_BOOTED_SIMULATORS` before Superspace boots a shutdown device.
   * Never adds or evicts externally booted simulators.
   */
  private bootQueue: Promise<void> = Promise.resolve();

  /** Serialized boot reservation + eviction so concurrent boots never exceed `maxBooted`. */
  async prepareBoot(
    udid: string,
    opts: { alreadyBooted: boolean; now?: number },
  ): Promise<{ evictedUdids: string[] }> {
    let release!: () => void;
    const prev = this.bootQueue;
    this.bootQueue = new Promise<void>((r) => {
      release = r;
    });
    await prev;
    try {
      return await this.prepareBootUnlocked(udid, opts);
    } finally {
      release();
    }
  }

  private async prepareBootUnlocked(
    udid: string,
    opts: { alreadyBooted: boolean; now?: number },
  ): Promise<{ evictedUdids: string[] }> {
    const cleanUdid = udid.trim();
    const norm = normalizeUdid(cleanUdid);
    const now = opts.now ?? this.nowFn();

    if (opts.alreadyBooted) {
      // Externally booted (or already tracked): if already tracked, refresh activity; never claim external ones!
      const existing = this.superspaceBootedUdids.get(norm);
      if (existing) existing.lastActivityAt = now;
      return { evictedUdids: [] };
    }

    // Device is currently Shutdown — clear any stale ownership from a prior boot cycle before reserving anew!
    if (this.superspaceBootedUdids.has(norm)) {
      this.superspaceBootedUdids.delete(norm);
    }

    const evictedUdids: string[] = [];
    while (this.superspaceBootedUdids.size >= this.maxBooted) {
      const candidates = [...this.superspaceBootedUdids.entries()]
        .filter(([, entry]) => !this.isProtected(entry.udid))
        .sort((a, b) => a[1].lastActivityAt - b[1].lastActivityAt);
      const victim = candidates[0];
      if (!victim) {
        throw new SimHostError(
          409,
          `Maximum of ${this.maxBooted} Superspace-booted simulators reached and all are actively in use. Stop a stream or revoke a grant before booting another.`,
        );
      }
      await this.shutdownFn(victim[1].udid);
      this.superspaceBootedUdids.delete(victim[0]);
      evictedUdids.push(victim[1].udid);
    }

    return { evictedUdids };
  }

  markBootedBySuperspace(udid: string, now?: number): void {
    const cleanUdid = udid.trim();
    const norm = normalizeUdid(cleanUdid);
    const ts = now ?? this.nowFn();
    const existing = this.superspaceBootedUdids.get(norm);
    if (existing) {
      existing.lastActivityAt = ts;
    } else {
      this.superspaceBootedUdids.set(norm, { udid: cleanUdid, bootedAt: ts, lastActivityAt: ts });
    }
  }

  touchActivity(udid: string, now?: number): void {
    const existing = this.superspaceBootedUdids.get(normalizeUdid(udid));
    if (existing) {
      existing.lastActivityAt = now ?? this.nowFn();
    }
  }

  markShutdown(udid: string): void {
    this.superspaceBootedUdids.delete(normalizeUdid(udid));
  }

  /** Shuts down ONLY idle Superspace-booted devices past `idleTimeoutMs`. Never touches external simulators. */
  async reapIdleSimulators(now?: number): Promise<string[]> {
    const ts = now ?? this.nowFn();
    const shutDown: string[] = [];
    for (const [norm, entry] of [...this.superspaceBootedUdids.entries()]) {
      if (this.isProtected(entry.udid)) continue;
      if (ts - entry.lastActivityAt >= this.idleTimeoutMs) {
        try {
          await this.shutdownFn(entry.udid);
          this.superspaceBootedUdids.delete(norm);
          shutDown.push(entry.udid);
        } catch {
          // Best-effort cleanup; keep entry so next tick can retry.
        }
      }
    }
    return shutDown;
  }

  stop(): void {
    if (this.timer) clearInterval(this.timer);
  }
}

// ---- Helper NDJSON Bridge & Embodied Simulator Agent Controller ------------------------

function parseRawSnapshotMessage(msg: Record<string, unknown>, fallbackUdid: string): SimSnapshotResult {
  const rawElements = Array.isArray(msg.elements) ? msg.elements : [];
  const elements: SimSnapshotElement[] = [];
  for (const item of rawElements) {
    if (!item || typeof item !== 'object') continue;
    const obj = item as Record<string, unknown>;
    const frameObj = (obj.frame && typeof obj.frame === 'object' ? obj.frame : {}) as Record<string, unknown>;
    const ref = typeof obj.ref === 'string' && obj.ref.trim() ? obj.ref.trim() : `e${elements.length + 1}`;
    const role = typeof obj.role === 'string' && obj.role.trim() ? obj.role.trim() : 'AXUnknown';
    elements.push(
      redactSimSnapshotElement({
        ref,
        role,
        ...(typeof obj.label === 'string' ? { label: obj.label } : {}),
        ...(typeof obj.value === 'string' ? { value: obj.value } : {}),
        enabled: obj.enabled !== false,
        ...(obj.secure === true ? { secure: true } : {}),
        frame: {
          x: Number(frameObj.x) || 0,
          y: Number(frameObj.y) || 0,
          w: Number(frameObj.w) || 0,
          h: Number(frameObj.h) || 0,
        },
      }),
    );
  }
  const widthPt = typeof msg.widthPt === 'number' && Number.isFinite(msg.widthPt) && msg.widthPt > 0 ? msg.widthPt : 393;
  const heightPt = typeof msg.heightPt === 'number' && Number.isFinite(msg.heightPt) && msg.heightPt > 0 ? msg.heightPt : 852;
  return {
    snapshotId: typeof msg.snapshotId === 'string' && msg.snapshotId.trim() ? msg.snapshotId.trim() : `snap-${randomUUID().slice(0, 12)}`,
    udid: typeof msg.udid === 'string' && msg.udid.trim() ? msg.udid.trim() : fallbackUdid,
    ...(typeof msg.deviceName === 'string' && msg.deviceName.trim() ? { deviceName: msg.deviceName.trim() } : {}),
    capturedAt: typeof msg.capturedAt === 'number' && Number.isFinite(msg.capturedAt) ? msg.capturedAt : Date.now(),
    widthPt,
    heightPt,
    elements,
    ...(msg.truncated === true ? { truncated: true } : {}),
  };
}

function sleepMs(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function runControlHelper(
  udid: string,
  task: (send: (payload: Record<string, unknown>) => void, waitForType: (type: string, timeoutMs?: number) => Promise<Record<string, unknown>>) => Promise<void>,
): Promise<void> {
  const helperBin = resolveSimHostBinary();
  if (!helperBin) {
    throw new SimHostError(503, 'superspace-sim-host helper not found on host Mac.');
  }
  const proc = spawn(helperBin, ['--udid', udid, '--control-only', '--no-boot'], { stdio: ['pipe', 'pipe', 'pipe'] });
  let stdoutBuf = '';
  let closed = false;
  const waiters: Array<{
    type: string;
    resolve: (msg: Record<string, unknown>) => void;
    reject: (err: Error) => void;
    timer: ReturnType<typeof setTimeout>;
  }> = [];

  const rejectAll = (err: Error) => {
    while (waiters.length > 0) {
      const w = waiters.shift()!;
      clearTimeout(w.timer);
      w.reject(err);
    }
  };

  proc.stdin.on('error', () => {});
  proc.on('error', (err) => rejectAll(err));
  proc.on('close', () => {
    closed = true;
    rejectAll(new SimHostError(502, 'superspace-sim-host exited unexpectedly.'));
  });
  proc.stdout.on('data', (chunk: Buffer) => {
    stdoutBuf += chunk.toString('utf8');
    let nl = stdoutBuf.indexOf('\n');
    while (nl !== -1) {
      const line = stdoutBuf.slice(0, nl).trim();
      stdoutBuf = stdoutBuf.slice(nl + 1);
      nl = stdoutBuf.indexOf('\n');
      if (!line) continue;
      try {
        const msg = JSON.parse(line) as Record<string, unknown>;
        const msgType = typeof msg.type === 'string' ? msg.type : '';
        if (msgType === 'error') {
          rejectAll(new SimHostError(400, typeof msg.message === 'string' ? msg.message : 'Simulator helper error.'));
          continue;
        }
        const idx = waiters.findIndex((w) => w.type === msgType);
        if (idx !== -1) {
          const [w] = waiters.splice(idx, 1);
          clearTimeout(w.timer);
          w.resolve(msg);
        }
      } catch {
        // ignore malformed lines
      }
    }
  });

  const waitForType = (type: string, timeoutMs = 8000): Promise<Record<string, unknown>> =>
    new Promise((resolve, reject) => {
      if (closed) {
        reject(new SimHostError(502, 'superspace-sim-host already exited.'));
        return;
      }
      const timer = setTimeout(() => {
        const idx = waiters.findIndex((w) => w.resolve === resolve);
        if (idx !== -1) waiters.splice(idx, 1);
        reject(new SimHostError(504, `Timed out waiting for simulator "${type}" response.`));
      }, timeoutMs);
      timer.unref?.();
      waiters.push({ type, resolve, reject, timer });
    });

  const send = (payload: Record<string, unknown>) => {
    if (!proc.stdin.writableEnded && !proc.stdin.destroyed) {
      proc.stdin.write(JSON.stringify(payload) + '\n');
    }
  };

  try {
    await waitForType('ready', 12_000);
    await task(send, waitForType);
    send({ type: 'quit' });
  } finally {
    try { proc.stdin.end(); } catch {}
    try { proc.kill('SIGTERM'); } catch {}
    setTimeout(() => {
      try { proc.kill('SIGKILL'); } catch {}
    }, 300).unref?.();
  }
}

async function emitValidatedActions(
  actions: ValidatedSimAction[],
  sendEvent: (ev: SimulatorStreamInputEvent) => void,
  assertStillGranted?: () => void,
): Promise<void> {
  for (const act of actions) {
    assertStillGranted?.();
    switch (act.type) {
      case 'tap':
        sendEvent({ type: 'mouseDown', nx: act.nx, ny: act.ny });
        await sleepMs(35);
        assertStillGranted?.();
        sendEvent({ type: 'mouseUp', nx: act.nx, ny: act.ny });
        await sleepMs(45);
        break;
      case 'swipe': {
        const steps = 6;
        const stepDelay = Math.max(12, Math.round(act.durationMs / steps));
        sendEvent({ type: 'mouseDown', nx: act.fromNx, ny: act.fromNy });
        for (let s = 1; s <= steps; s++) {
          const t = s / steps;
          await sleepMs(stepDelay);
          assertStillGranted?.();
          sendEvent({
            type: 'mouseDragged',
            nx: act.fromNx + (act.toNx - act.fromNx) * t,
            ny: act.fromNy + (act.toNy - act.fromNy) * t,
          });
        }
        await sleepMs(20);
        assertStillGranted?.();
        sendEvent({ type: 'mouseUp', nx: act.toNx, ny: act.toNy });
        await sleepMs(50);
        break;
      }
      case 'type': {
        // Pure IndigoHID keyboard events — NEVER touches macOS host pasteboard!
        for (const ch of act.text) {
          assertStillGranted?.();
          sendEvent({ type: 'keyDown', chars: ch, keyCode: 0, modifiers: 0 });
          await sleepMs(18);
        }
        await sleepMs(30);
        break;
      }
      case 'button':
        sendEvent({ type: 'button', name: act.button });
        await sleepMs(80);
        break;
    }
  }
}

export interface SimAgentListEntry extends SimulatorDeviceItem {
  granted: boolean;
  grantId?: string;
  grantExpiresAt?: number;
}

export interface SimAgentScreenshotResult {
  udid: string;
  mimeType: 'image/png';
  bytes: number;
  truncated: boolean;
  width?: number;
  height?: number;
  screenshotBase64?: string;
  note?: string;
}

function parsePngDimensions(b64: string): { width: number; height: number } | undefined {
  if (b64.length < 32) return undefined;
  try {
    const buf = Buffer.from(b64.slice(0, 32), 'base64');
    if (buf.length < 24) return undefined;
    if (
      buf[0] !== 0x89 || buf[1] !== 0x50 || buf[2] !== 0x4e || buf[3] !== 0x47 ||
      buf[4] !== 0x0d || buf[5] !== 0x0a || buf[6] !== 0x1a || buf[7] !== 0x0a ||
      buf[12] !== 0x49 || buf[13] !== 0x48 || buf[14] !== 0x44 || buf[15] !== 0x52
    ) {
      return undefined;
    }
    const width = buf.readUInt32BE(16);
    const height = buf.readUInt32BE(20);
    if (width > 0 && height > 0) return { width, height };
  } catch {
    // Ignore malformed PNG header.
  }
  return undefined;
}

export interface SimAgentActResult {
  ok: true;
  udid: string;
  executedCount: number;
  summaries: string[];
}

export interface SimAgentControllerOptions {
  grants: SimGrantStore;
  snapshots?: SimSnapshotCache;
  lifecycle?: SimulatorLifecycleTracker;
  streams?: SimulatorStreamManager;
  listDevices: () => Promise<SimulatorDeviceItem[]>;
  captureSnapshot?: (udid: string) => Promise<SimSnapshotResult>;
  captureScreenshot: (udid: string) => Promise<{ screenshotBase64: string; width?: number; height?: number }>;
  executeActions?: (udid: string, actions: ValidatedSimAction[]) => Promise<void>;
  nowFn?: () => number;
}

/**
 * Host-owned controller backing the 4 agent iOS Simulator MCP tools.
 * Enforces explicit human grants (`SimGrantStore`), short-lived snapshot-bound ref validation
 * (`SimSnapshotCache`), secure field redaction, bounded action batches, and zero pasteboard access.
 */
export class SimAgentController {
  readonly grants: SimGrantStore;
  readonly snapshots: SimSnapshotCache;
  private readonly lifecycle?: SimulatorLifecycleTracker;
  private readonly streams?: SimulatorStreamManager;
  private readonly listDevicesFn: () => Promise<SimulatorDeviceItem[]>;
  private readonly captureSnapshotFn?: (udid: string) => Promise<SimSnapshotResult>;
  private readonly captureScreenshotFn: (udid: string) => Promise<{ screenshotBase64: string; width?: number; height?: number }>;
  private readonly executeActionsFn?: (udid: string, actions: ValidatedSimAction[]) => Promise<void>;
  private readonly nowFn: () => number;

  constructor(opts: SimAgentControllerOptions) {
    this.grants = opts.grants;
    this.snapshots = opts.snapshots ?? new SimSnapshotCache();
    this.lifecycle = opts.lifecycle;
    this.streams = opts.streams;
    this.listDevicesFn = opts.listDevices;
    this.captureSnapshotFn = opts.captureSnapshot;
    this.captureScreenshotFn = opts.captureScreenshot;
    this.executeActionsFn = opts.executeActions;
    this.nowFn = opts.nowFn ?? (() => Date.now());
  }

  async list(sessionId: string): Promise<{ simulators: SimAgentListEntry[] }> {
    const now = this.nowFn();
    const devices = await this.listDevicesFn();
    const simulators: SimAgentListEntry[] = devices.map((d) => {
      const grant = this.grants.getActiveGrant(sessionId, d.udid, now);
      return {
        ...d,
        granted: Boolean(grant),
        ...(grant ? { grantId: grant.id, grantExpiresAt: grant.expiresAt } : {}),
      };
    });
    return { simulators };
  }

  async snapshot(sessionId: string, udid: string): Promise<SimSnapshotResult> {
    const now = this.nowFn();
    const cleanUdid = typeof udid === 'string' ? udid.trim() : '';
    if (!SIM_UDID_RE.test(cleanUdid)) {
      throw new SimHostError(400, 'Invalid Simulator UDID.');
    }
    const grant = this.grants.assertGranted(sessionId, cleanUdid, now);
    this.lifecycle?.touchActivity(cleanUdid, now);

    let rawSnap: SimSnapshotResult;
    if (this.captureSnapshotFn) {
      rawSnap = await this.captureSnapshotFn(cleanUdid);
    } else {
      rawSnap = await this.defaultCaptureSnapshot(cleanUdid);
    }
    // Fail closed if grant was revoked/expired during capture OR if returned snapshot UDID disagrees!
    this.grants.assertGrantById(grant.id, sessionId, cleanUdid, this.nowFn());
    if (normalizeUdid(rawSnap.udid || '') !== normalizeUdid(cleanUdid)) {
      throw new SimHostError(502, 'Simulator snapshot UDID mismatch; refusing cross-device disclosure.');
    }
    return this.snapshots.put(rawSnap, this.nowFn());
  }

  async screenshot(sessionId: string, udid: string): Promise<SimAgentScreenshotResult> {
    const now = this.nowFn();
    const cleanUdid = typeof udid === 'string' ? udid.trim() : '';
    if (!SIM_UDID_RE.test(cleanUdid)) {
      throw new SimHostError(400, 'Invalid Simulator UDID.');
    }
    const grant = this.grants.assertGranted(sessionId, cleanUdid, now);
    this.lifecycle?.touchActivity(cleanUdid, now);

    const shot = await this.captureScreenshotFn(cleanUdid);
    // Revalidate grant right before returning sensitive screenshot bytes
    this.grants.assertGrantById(grant.id, sessionId, cleanUdid, this.nowFn());
    const b64 = shot.screenshotBase64 ?? '';
    const pad = b64.endsWith('==') ? 2 : b64.endsWith('=') ? 1 : 0;
    const bytes = Math.max(0, Math.floor((b64.length * 3) / 4) - pad);
    const pngDims = parsePngDimensions(b64);
    const width = typeof shot.width === 'number' && Number.isFinite(shot.width) && shot.width > 0 ? shot.width : pngDims?.width;
    const height = typeof shot.height === 'number' && Number.isFinite(shot.height) && shot.height > 0 ? shot.height : pngDims?.height;
    const dimFields = {
      ...(width !== undefined ? { width } : {}),
      ...(height !== undefined ? { height } : {}),
    };
    if (b64.length > MAX_SIM_SCREENSHOT_BASE64_CHARS) {
      return {
        udid: cleanUdid,
        mimeType: 'image/png',
        bytes,
        truncated: true,
        ...dimFields,
        note: `Screenshot PNG (${bytes} bytes) exceeded inline base64 cap (${MAX_SIM_SCREENSHOT_BASE64_CHARS} chars); omit inline payload to protect agent context.`,
      };
    }
    return {
      udid: cleanUdid,
      mimeType: 'image/png',
      bytes,
      truncated: false,
      ...dimFields,
      screenshotBase64: b64,
    };
  }

  async act(
    sessionId: string,
    input: { udid: string; snapshotId?: string; actions: unknown },
  ): Promise<SimAgentActResult> {
    const now = this.nowFn();
    const cleanUdid = typeof input.udid === 'string' ? input.udid.trim() : '';
    if (!SIM_UDID_RE.test(cleanUdid)) {
      throw new SimHostError(400, 'Invalid Simulator UDID.');
    }
    const grant = this.grants.assertGranted(sessionId, cleanUdid, now);

    const validated = validateSimActions(
      { udid: cleanUdid, snapshotId: input.snapshotId, actions: input.actions },
      this.snapshots,
      now,
    );
    this.lifecycle?.touchActivity(cleanUdid, now);
    const assertStillGranted = () => {
      this.grants.assertGrantById(grant.id, sessionId, cleanUdid, this.nowFn());
    };

    if (this.executeActionsFn) {
      for (const step of validated) {
        assertStillGranted();
        await this.executeActionsFn(cleanUdid, [step]);
      }
    } else {
      await this.defaultExecuteActions(cleanUdid, validated, assertStillGranted);
    }

    return {
      ok: true,
      udid: cleanUdid,
      executedCount: validated.length,
      summaries: validated.map((a) => a.summary),
    };
  }

  private async defaultCaptureSnapshot(udid: string): Promise<SimSnapshotResult> {
    if (this.streams?.hasActiveRunForUdid(udid)) {
      const fromStream = await this.streams.requestSnapshotForUdid(udid);
      if (fromStream) return fromStream;
    }
    let captured: SimSnapshotResult | null = null;
    await runControlHelper(udid, async (send, waitForType) => {
      const requestId = `req-${randomUUID().slice(0, 10)}`;
      send({ type: 'snapshot', requestId });
      const msg = await waitForType('snapshot', 8000);
      captured = parseRawSnapshotMessage(msg, udid);
    });
    if (!captured) {
      throw new SimHostError(502, 'Simulator helper returned no snapshot response.');
    }
    return captured;
  }

  private async defaultExecuteActions(
    udid: string,
    actions: ValidatedSimAction[],
    assertStillGranted?: () => void,
  ): Promise<void> {
    if (this.streams?.hasActiveRunForUdid(udid)) {
      await emitValidatedActions(
        actions,
        (ev) => {
          const ok = this.streams!.sendInputForUdid(udid, ev);
          if (!ok) throw new SimHostError(502, 'Failed to deliver HID input to active simulator stream.');
        },
        assertStillGranted,
      );
      return;
    }
    await runControlHelper(udid, async (send) => {
      await emitValidatedActions(
        actions,
        (ev) => {
          send(ev as unknown as Record<string, unknown>);
        },
        assertStillGranted,
      );
    });
  }
}
