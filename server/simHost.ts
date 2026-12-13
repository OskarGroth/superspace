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

const REPO_ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const SIM_UDID_RE = /^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$/;
const MAX_STDOUT_LINE_BYTES = 8 * 1024 * 1024;
const IDLE_TIMEOUT_MS = 5 * 60 * 1000;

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

interface ActiveSimStreamRun {
  runId: string;
  udid: string;
  phase: 'connecting' | 'running' | 'error';
  statusNote: string;
  latestFrame: SimulatorStreamFrame | null;
  subscribers: Set<ServerResponse>;
  pendingDrainSubscribers: WeakSet<ServerResponse>;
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
