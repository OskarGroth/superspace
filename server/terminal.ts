// Host-owned interactive POSIX PTY terminal manager (zero native C++ addons).
// Spawns `server/ptyHelper.py` under Python 3 with a scrubbed environment, maintains
// a bounded UTF-8-safe sequence ring buffer per terminal for delta SSE reconnects,
// and tears down child process groups cleanly on close or host shutdown.

import { spawn, type ChildProcessWithoutNullStreams } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { EventEmitter } from 'node:events';
import { accessSync, constants as fsConstants, statSync } from 'node:fs';
import { StringDecoder } from 'node:string_decoder';
import { fileURLToPath } from 'node:url';
import type { TerminalChunk, TerminalInfo } from '../shared/types.ts';
import { DriveError } from './driver.ts';

const PTY_HELPER = fileURLToPath(new URL('./ptyHelper.py', import.meta.url));

export const MAX_TERMINALS = 12;
export const MAX_SCROLLBACK_BYTES = 2 * 1024 * 1024; // 2 MiB ring buffer per terminal
export const MAX_INPUT_BYTES = 64 * 1024; // 64 KiB per input frame

export const MIN_COLS = 20;
export const MAX_COLS = 400;
export const DEFAULT_COLS = 100;

export const MIN_ROWS = 5;
export const MAX_ROWS = 200;
export const DEFAULT_ROWS = 28;

export type TerminalSignal = 'SIGINT' | 'SIGTERM' | 'SIGHUP';

export interface CreateTerminalOptions {
  cwd: string;
  sessionId?: string;
  cols?: number;
  rows?: number;
  shell?: string;
  loginShell?: boolean;
  /** Optional base environment override (defaults to `process.env`; always scrubbed). */
  env?: NodeJS.ProcessEnv;
}

export interface TerminalManagerOptions {
  maxTerminals?: number;
  maxScrollbackBytes?: number;
  pythonBin?: string;
}

export interface TerminalReadResult {
  info: TerminalInfo;
  chunks: TerminalChunk[];
  truncated: boolean;
}

const SCRUB_EXACT = new Set([
  'ANTHROPIC_API_KEY',
  'ANTHROPIC_AUTH_TOKEN',
  'ANTHROPIC_BASE_URL',
  'OPENAI_API_KEY',
  'OPENAI_BASE_URL',
  'GEMINI_API_KEY',
  'GOOGLE_API_KEY',
  'CODEX_API_KEY',
  'CLAUDECODE',
  'CLAUDE_CODE_ENTRYPOINT',
]);

const SCRUB_PREFIX = ['ANTHROPIC_', 'CLAUDE_CODE_', 'CLAUDE_AGENT_SDK_'];

/**
 * Scrubs provider API keys, billing/provider overrides, and parent Claude session
 * markers from the child shell environment, configures xterm-256color/truecolor,
 * and binds `SUPERSPACE_SESSION_ID` when attached to a session.
 */
export function scrubTerminalEnv(baseEnv: NodeJS.ProcessEnv = process.env, sessionId?: string): NodeJS.ProcessEnv {
  const out: NodeJS.ProcessEnv = {};
  for (const [k, v] of Object.entries(baseEnv)) {
    if (v === undefined) continue;
    if (SCRUB_EXACT.has(k) || SCRUB_PREFIX.some((prefix) => k.startsWith(prefix))) continue;
    if (k === 'SUPERSPACE_SESSION_ID') continue;
    out[k] = v;
  }
  out.TERM = 'xterm-256color';
  out.COLORTERM = 'truecolor';
  if (sessionId && sessionId.trim().length > 0) {
    out.SUPERSPACE_SESSION_ID = sessionId;
  }
  return out;
}

function clampDim(value: number | undefined, min: number, max: number, fallback: number): number {
  if (typeof value !== 'number' || !Number.isFinite(value)) return fallback;
  const rounded = Math.round(value);
  if (rounded < min) return min;
  if (rounded > max) return max;
  return rounded;
}

function isExecutableFile(path: string): boolean {
  try {
    const st = statSync(path);
    if (!st.isFile()) return false;
    accessSync(path, fsConstants.X_OK);
    return true;
  } catch {
    return false;
  }
}

function resolveShell(requested?: string): string {
  const candidates = [requested, process.env.SHELL, '/bin/zsh', '/bin/sh'];
  for (const candidate of candidates) {
    if (candidate && isExecutableFile(candidate)) return candidate;
  }
  return '/bin/sh';
}

interface BufferedChunk extends TerminalChunk {
  bytes: number;
}

interface TerminalEntry {
  id: string;
  sessionId?: string;
  cwd: string;
  shell: string;
  cols: number;
  rows: number;
  running: boolean;
  exitCode: number | null;
  exitSignal: string | null;
  createdAt: number;
  lastSeq: number;
  chunks: BufferedChunk[];
  bufferBytes: number;
  evicted: boolean;
  proc: ChildProcessWithoutNullStreams;
  decoder: StringDecoder;
  stdoutBuf: string;
  exitEmitted: boolean;
  killTimer?: ReturnType<typeof setTimeout>;
}

interface HelperFrame {
  op?: unknown;
  data?: unknown;
  code?: unknown;
  signal?: unknown;
}

export class TerminalManager extends EventEmitter {
  private readonly terminals = new Map<string, TerminalEntry>();
  private readonly maxTerminals: number;
  private readonly maxScrollbackBytes: number;
  private readonly pythonBin: string;

  constructor(opts: TerminalManagerOptions = {}) {
    super();
    this.maxTerminals = opts.maxTerminals ?? MAX_TERMINALS;
    this.maxScrollbackBytes = opts.maxScrollbackBytes ?? MAX_SCROLLBACK_BYTES;
    this.pythonBin = opts.pythonBin ?? 'python3';
  }

  /** Creates and starts a new PTY-backed shell terminal. */
  create(opts: CreateTerminalOptions): TerminalInfo {
    const cwd = typeof opts.cwd === 'string' ? opts.cwd.trim() : '';
    if (!cwd) throw new DriveError(400, 'Terminal working directory is required');
    try {
      const st = statSync(cwd);
      if (!st.isDirectory()) throw new DriveError(400, `Not a directory: ${cwd}`);
    } catch (err) {
      if (err instanceof DriveError) throw err;
      throw new DriveError(400, `Working directory does not exist: ${cwd}`);
    }

    let runningCount = 0;
    for (const entry of this.terminals.values()) {
      if (entry.running) runningCount++;
    }
    if (runningCount >= this.maxTerminals) {
      throw new DriveError(429, `Maximum of ${this.maxTerminals} active terminals reached`);
    }

    // Keep exited terminal history bounded so closed/exited entries never accumulate unboundedly.
    this.pruneExitedIfNeeded();

    const cols = clampDim(opts.cols, MIN_COLS, MAX_COLS, DEFAULT_COLS);
    const rows = clampDim(opts.rows, MIN_ROWS, MAX_ROWS, DEFAULT_ROWS);
    const shell = resolveShell(opts.shell);
    const sessionId = opts.sessionId && opts.sessionId.trim().length > 0 ? opts.sessionId.trim() : undefined;
    const id = `term_${randomUUID().slice(0, 12)}`;

    const args = [PTY_HELPER, '--cwd', cwd, '--shell', shell, '--cols', String(cols), '--rows', String(rows)];
    if (opts.loginShell === false) args.push('--no-login');

    const proc = spawn(this.pythonBin, args, {
      cwd,
      env: scrubTerminalEnv(opts.env ?? process.env, sessionId),
      stdio: ['pipe', 'pipe', 'pipe'],
    });

    const entry: TerminalEntry = {
      id,
      sessionId,
      cwd,
      shell,
      cols,
      rows,
      running: true,
      exitCode: null,
      exitSignal: null,
      createdAt: Date.now(),
      lastSeq: 0,
      chunks: [],
      bufferBytes: 0,
      evicted: false,
      proc,
      decoder: new StringDecoder('utf8'),
      stdoutBuf: '',
      exitEmitted: false,
    };

    this.terminals.set(id, entry);
    this.attachProcessHandlers(entry);
    return this.snapshotInfo(entry);
  }

  /** Lists active and recently exited terminals, optionally filtered by bound sessionId. */
  list(sessionId?: string): TerminalInfo[] {
    const results: TerminalInfo[] = [];
    for (const entry of this.terminals.values()) {
      if (sessionId !== undefined && entry.sessionId !== sessionId) continue;
      results.push(this.snapshotInfo(entry));
    }
    results.sort((a, b) => a.createdAt - b.createdAt);
    return results;
  }

  /** Returns current metadata for a terminal, or undefined if unknown. */
  get(id: string): TerminalInfo | undefined {
    const entry = this.terminals.get(id);
    return entry ? this.snapshotInfo(entry) : undefined;
  }

  /** Reuses an existing running terminal bound to `sessionId`, or spawns a fresh one. */
  getOrCreateForSession(
    sessionId: string,
    cwd: string,
    opts?: { cols?: number; rows?: number; shell?: string; loginShell?: boolean; env?: NodeJS.ProcessEnv },
  ): TerminalInfo {
    const trimmed = sessionId.trim();
    if (!trimmed) throw new DriveError(400, 'sessionId is required');
    for (const entry of this.terminals.values()) {
      if (entry.sessionId === trimmed && entry.running) {
        return this.snapshotInfo(entry);
      }
    }
    return this.create({
      cwd,
      sessionId: trimmed,
      cols: opts?.cols,
      rows: opts?.rows,
      shell: opts?.shell,
      loginShell: opts?.loginShell,
      env: opts?.env,
    });
  }

  /**
   * Returns all buffered chunks with `seq > sinceSeq`.
   * Sets `truncated: true` when older chunks after `sinceSeq` were evicted from the ring buffer.
   */
  readSince(id: string, sinceSeq = 0): TerminalReadResult | undefined {
    const entry = this.terminals.get(id);
    if (!entry) return undefined;

    const since = Number.isFinite(sinceSeq) && sinceSeq > 0 ? Math.floor(sinceSeq) : 0;
    const earliest = entry.chunks.length > 0 ? entry.chunks[0].seq : entry.lastSeq + 1;
    const truncated = entry.evicted && earliest > since + 1;

    const chunks: TerminalChunk[] = [];
    for (const item of entry.chunks) {
      if (item.seq > since) {
        chunks.push({ seq: item.seq, data: item.data });
      }
    }

    return {
      info: this.snapshotInfo(entry),
      chunks,
      truncated,
    };
  }

  /** Writes UTF-8 input bytes to a running terminal's PTY. */
  write(id: string, data: string): void {
    const entry = this.terminals.get(id);
    if (!entry) throw new DriveError(404, 'Terminal not found');
    if (!entry.running) throw new DriveError(409, 'Terminal is no longer running');
    if (typeof data !== 'string') throw new DriveError(400, 'Terminal input must be a string');
    const byteLen = Buffer.byteLength(data, 'utf8');
    if (byteLen > MAX_INPUT_BYTES) {
      throw new DriveError(413, `Terminal input exceeds ${MAX_INPUT_BYTES} bytes`);
    }
    if (byteLen === 0) return;

    this.sendFrame(entry, {
      op: 'input',
      data: Buffer.from(data, 'utf8').toString('base64'),
    });
  }

  /** Sends an allowlisted POSIX signal to a running terminal's foreground process group. */
  signal(id: string, sig: TerminalSignal): void {
    const entry = this.terminals.get(id);
    if (!entry) throw new DriveError(404, 'Terminal not found');
    if (!entry.running) throw new DriveError(409, 'Terminal is no longer running');
    this.sendFrame(entry, { op: 'signal', sig });
  }

  /** Resizes the terminal PTY (clamped to safe bounds) and emits SIGWINCH. */
  resize(id: string, cols: number, rows: number): TerminalInfo {
    const entry = this.terminals.get(id);
    if (!entry) throw new DriveError(404, 'Terminal not found');

    entry.cols = clampDim(cols, MIN_COLS, MAX_COLS, entry.cols);
    entry.rows = clampDim(rows, MIN_ROWS, MAX_ROWS, entry.rows);

    if (entry.running) {
      this.sendFrame(entry, { op: 'resize', cols: entry.cols, rows: entry.rows });
    }
    return this.snapshotInfo(entry);
  }

  /** Gracefully terminates a terminal's shell process group and removes it from the manager. */
  close(id: string): boolean {
    const entry = this.terminals.get(id);
    if (!entry) return false;
    this.terminals.delete(id);

    if (entry.running) {
      this.sendFrame(entry, { op: 'signal', sig: 'SIGHUP' });
      try {
        entry.proc.stdin.end();
      } catch {
        // Ignore broken pipe if helper is already exiting.
      }
      this.scheduleForcedStop(entry);
      this.markExited(entry, null, 'SIGHUP');
    } else if (entry.killTimer) {
      clearTimeout(entry.killTimer);
      entry.killTimer = undefined;
    }

    return true;
  }

  /** Cleanly terminates every active terminal (used on host shutdown). */
  closeAll(): void {
    for (const id of [...this.terminals.keys()]) {
      this.close(id);
    }
  }

  private snapshotInfo(entry: TerminalEntry): TerminalInfo {
    const info: TerminalInfo = {
      id: entry.id,
      cwd: entry.cwd,
      shell: entry.shell,
      cols: entry.cols,
      rows: entry.rows,
      running: entry.running,
      createdAt: entry.createdAt,
      lastSeq: entry.lastSeq,
    };
    if (entry.sessionId !== undefined) info.sessionId = entry.sessionId;
    if (!entry.running) {
      info.exitCode = entry.exitCode;
      info.exitSignal = entry.exitSignal;
    }
    return info;
  }

  private sendFrame(entry: TerminalEntry, frame: Record<string, unknown>): void {
    if (entry.proc.stdin.destroyed || !entry.proc.stdin.writable) return;
    try {
      entry.proc.stdin.write(`${JSON.stringify(frame)}\n`);
    } catch {
      // Child process is tearing down; exit handler will reconcile state.
    }
  }

  private appendOutput(entry: TerminalEntry, text: string): void {
    if (!text) return;
    const chunk: BufferedChunk = {
      seq: ++entry.lastSeq,
      data: text,
      bytes: Buffer.byteLength(text, 'utf8'),
    };
    entry.chunks.push(chunk);
    entry.bufferBytes += chunk.bytes;

    while (entry.chunks.length > 0 && entry.bufferBytes > this.maxScrollbackBytes) {
      const dropped = entry.chunks.shift()!;
      entry.bufferBytes -= dropped.bytes;
      entry.evicted = true;
    }

    this.emit('output', entry.id, { seq: chunk.seq, data: chunk.data } satisfies TerminalChunk);
  }

  private markExited(entry: TerminalEntry, code: number | null, signal: string | null): void {
    if (entry.exitEmitted) return;
    entry.exitEmitted = true;

    const tail = entry.decoder.end();
    if (tail) this.appendOutput(entry, tail);

    entry.running = false;
    entry.exitCode = code;
    entry.exitSignal = signal;

    if (entry.killTimer) {
      clearTimeout(entry.killTimer);
      entry.killTimer = undefined;
    }

    this.emit('exit', entry.id, { code, signal });
  }

  private attachProcessHandlers(entry: TerminalEntry): void {
    const { proc } = entry;

    proc.stdin.on('error', () => {
      // Ignore EPIPE when writing right as the shell exits.
    });

    proc.stdout.setEncoding('utf8');
    proc.stdout.on('data', (raw: string) => {
      entry.stdoutBuf += raw;
      let nl = entry.stdoutBuf.indexOf('\n');
      while (nl !== -1) {
        const line = entry.stdoutBuf.slice(0, nl).trim();
        entry.stdoutBuf = entry.stdoutBuf.slice(nl + 1);
        if (line) this.handleHelperLine(entry, line);
        nl = entry.stdoutBuf.indexOf('\n');
      }
    });

    // Drain stderr so the helper can never block on a full stderr pipe.
    proc.stderr.resume();

    proc.on('error', () => {
      this.markExited(entry, null, null);
    });

    proc.on('exit', (code, signal) => {
      // Flush any trailing line without newline if present.
      const rem = entry.stdoutBuf.trim();
      entry.stdoutBuf = '';
      if (rem) this.handleHelperLine(entry, rem);

      if (entry.killTimer) {
        clearTimeout(entry.killTimer);
        entry.killTimer = undefined;
      }
      this.markExited(entry, code ?? null, signal ?? null);
    });
  }

  private handleHelperLine(entry: TerminalEntry, line: string): void {
    let frame: HelperFrame;
    try {
      frame = JSON.parse(line) as HelperFrame;
    } catch {
      return;
    }
    if (!frame || typeof frame !== 'object') return;

    if (frame.op === 'output' && typeof frame.data === 'string') {
      const bytes = Buffer.from(frame.data, 'base64');
      if (bytes.length > 0) {
        const decoded = entry.decoder.write(bytes);
        if (decoded) this.appendOutput(entry, decoded);
      }
    } else if (frame.op === 'exit') {
      const code = typeof frame.code === 'number' ? frame.code : null;
      const signal = typeof frame.signal === 'string' ? frame.signal : null;
      this.markExited(entry, code, signal);
    }
  }

  private scheduleForcedStop(entry: TerminalEntry): void {
    if (entry.proc.exitCode !== null || entry.proc.signalCode !== null) return;
    entry.killTimer = setTimeout(() => {
      try {
        entry.proc.kill('SIGTERM');
      } catch {
        // Already exited.
      }
      const hardTimer = setTimeout(() => {
        try {
          entry.proc.kill('SIGKILL');
        } catch {
          // Already exited.
        }
      }, 600);
      hardTimer.unref();
    }, 800);
    entry.killTimer.unref();
  }

  private pruneExitedIfNeeded(): void {
    const maxTotal = this.maxTerminals * 2;
    if (this.terminals.size < maxTotal) return;
    const exited = [...this.terminals.values()]
      .filter((t) => !t.running)
      .sort((a, b) => a.createdAt - b.createdAt);
    while (this.terminals.size >= maxTotal && exited.length > 0) {
      const oldest = exited.shift()!;
      this.terminals.delete(oldest.id);
    }
  }
}
