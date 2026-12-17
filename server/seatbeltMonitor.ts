// Orphan-proof macOS Seatbelt violation stream & pure NDJSON parser.
//
// Lifecycle safety:
// - Spawns `/usr/bin/log stream --predicate '(processIdentifier == 0) AND (composedMessage ENDSWITH "_SUPERSPACE_SBX")' --style ndjson`
//   inside an fd-3 EOF self-terminating `/bin/sh` wrapper. Even if Node crashes with SIGKILL,
//   closing the parent's stdin pipe delivers immediate EOF on fd 3 so the watcher kills `log stream`
//   with zero orphaned background processes.
// - Attributes violations directly by `(with message "SUPERSPACE_SBX_<session>_<cmd>_SUPERSPACE_SBX")`
//   kernel log tag (immune to short-lived grandchild PID races).
// - Filters noisy Apple system daemons and deduplicates rapid repeat denials into calm Observe events.

import { execFile, spawn, type ChildProcess } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { basename } from 'node:path';
import { formatSeatbeltTag, SEATBELT_LOG_SUFFIX } from './sandboxPolicy.ts';

export const SEATBELT_LOG_PREDICATE = `(processIdentifier == 0) AND (composedMessage ENDSWITH "${SEATBELT_LOG_SUFFIX}")`;

/**
 * Orphan-proof POSIX `/bin/sh` watchdog: duplicates stdin to fd 3, runs `"$@"` with stdin
 * redirected to `/dev/null`, and kills `$log` the instant fd 3 hits EOF (parent exit or crash).
 */
export const ORPHAN_PROOF_LOG_WRAPPER_SH = [
  'exec 3<&0 0</dev/null',
  '"$@" 3<&- &',
  'log=$!',
  '{ read -r _ <&3; kill "$log" 2>/dev/null; } >/dev/null &',
  'watcher=$!',
  'exec 3<&-',
  'wait "$log"',
  'status=$?',
  'kill "$watcher" 2>/dev/null',
  'exit "$status"',
].join('\n');

/** Noisy Apple system daemons excluded from user-facing sandbox violation streams. */
export const NOISY_APPLE_DAEMONS: ReadonlySet<string> = new Set([
  'mdnsresponder',
  'diagnosticd',
  'analyticsd',
  'cfprefsd',
  'trustd',
]);

export interface SeatbeltViolation {
  tag: string;
  sessionId: string;
  cmdId?: string;
  operation: string;
  targetPathOrEndpoint: string;
  processName: string;
  pid: number;
  timestamp: number;
}

export interface SeatbeltMonitorOptions {
  /** Callback invoked for each deduplicated, non-noisy Seatbelt violation. */
  onViolation: (violation: SeatbeltViolation) => void;
  /** Optional error/diagnostic callback. */
  onError?: (err: Error) => void;
  /** Deduplication window in milliseconds per `(sessionId, operation, target)` (default 5000). */
  dedupeWindowMs?: number;
  /** Maximum tracked deduplication keys (default 1024). */
  maxDedupeEntries?: number;
  /** Run a live startup probe denial to verify kernel log delivery (default false). */
  enableStartupProbe?: boolean;
  /** Timeout for startup health check / probe in milliseconds (default 5000). */
  startupTimeoutMs?: number;
  /** Override predicate for testing. */
  predicate?: string;
  /** Optional custom spawn function for deterministic lifecycle testing. */
  spawnFn?: (command: string, args: string[]) => ChildProcess;
  /** Startup health check settle delay in milliseconds (default 150). */
  startupHealthCheckMs?: number;
}

/** Builds the exact `/bin/sh` + `/usr/bin/log stream` spawn specification. */
export function buildSeatbeltLogStreamCommand(predicate = SEATBELT_LOG_PREDICATE): {
  command: string;
  args: string[];
} {
  return {
    command: '/bin/sh',
    args: [
      '-c',
      ORPHAN_PROOF_LOG_WRAPPER_SH,
      '_',
      '/usr/bin/log',
      'stream',
      '--predicate',
      predicate,
      '--style',
      'ndjson',
    ],
  };
}

/** Parses a Seatbelt tag (`SUPERSPACE_SBX_<session>[_<cmd>][_SUPERSPACE_SBX]`). */
export function parseSeatbeltTag(tag: string): { tag: string; sessionId: string; cmdId?: string } | undefined {
  const withSuffix = tag.match(/^SUPERSPACE_SBX_([A-Za-z0-9-]+?)(?:_([A-Za-z0-9-]+?))?_SUPERSPACE_SBX$/);
  if (withSuffix) {
    return {
      tag,
      sessionId: withSuffix[1]!,
      ...(withSuffix[2] ? { cmdId: withSuffix[2] } : {}),
    };
  }
  const bare = tag.match(/^SUPERSPACE_SBX_([A-Za-z0-9-]+?)(?:_([A-Za-z0-9-]+?))?$/);
  if (bare) {
    return {
      tag,
      sessionId: bare[1]!,
      ...(bare[2] ? { cmdId: bare[2] } : {}),
    };
  }
  return undefined;
}

function parseLogTimestamp(raw: unknown): number {
  if (typeof raw === 'number' && Number.isFinite(raw)) return raw;
  if (typeof raw === 'string' && raw.trim()) {
    // macOS `log stream --style ndjson` emits e.g. "2026-12-17 20:45:12.123456+0100"
    const normalized = raw.trim().replace(' ', 'T').replace(/([+-]\d{2})(\d{2})$/, '$1:$2');
    const parsed = Date.parse(normalized);
    if (!Number.isNaN(parsed)) return parsed;
  }
  return Date.now();
}

function isNoisyProcess(processName: string): boolean {
  const base = basename(processName.trim()).toLowerCase();
  return NOISY_APPLE_DAEMONS.has(base);
}

/**
 * Pure parser for a single macOS `/usr/bin/log stream --style ndjson` line.
 * Returns `undefined` for malformed JSON, non-Superspace log entries, non-denial entries,
 * or noisy Apple system daemons.
 */
export function parseSeatbeltViolationLine(ndjsonLine: string): SeatbeltViolation | undefined {
  if (typeof ndjsonLine !== 'string') return undefined;
  const trimmed = ndjsonLine.trim();
  if (!trimmed || !trimmed.startsWith('{')) return undefined;

  let record: Record<string, unknown>;
  try {
    const parsed: unknown = JSON.parse(trimmed);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return undefined;
    record = parsed as Record<string, unknown>;
  } catch {
    return undefined;
  }

  const rawMsg =
    typeof record.eventMessage === 'string'
      ? record.eventMessage
      : typeof record.composedMessage === 'string'
        ? record.composedMessage
        : '';
  if (!rawMsg) return undefined;

  // Extract trailing tag (`SUPERSPACE_SBX_..._SUPERSPACE_SBX` or `SUPERSPACE_SBX_<session>[_<cmd>]`).
  const tagMatch = rawMsg.match(/(SUPERSPACE_SBX_[A-Za-z0-9-]+(?:_[A-Za-z0-9-]+)?(?:_SUPERSPACE_SBX)?)\s*$/);
  if (!tagMatch) return undefined;
  const tagInfo = parseSeatbeltTag(tagMatch[1]!);
  if (!tagInfo) return undefined;

  const body = rawMsg
    .slice(0, tagMatch.index)
    .trim()
    .replace(/^Sandbox:\s*/i, '')
    .trim();
  if (!body) return undefined;

  let processName = '';
  let pid = 0;
  let operation = '';
  let targetPathOrEndpoint = '';

  // Format A (macOS standard): `curl(12345) deny(1) network-outbound 93.184.216.34:443`
  // or `sh(99) deny(1) file-write-create /repo/.git/hooks/pre-commit`
  const fmtA = body.match(/^(\S+?)\((\d+)\)\s+deny\(\d+\)\s+(\S+)(?:\s+(.+))?$/);
  if (fmtA) {
    processName = fmtA[1]!;
    pid = Number(fmtA[2]!);
    operation = fmtA[3]!;
    targetPathOrEndpoint = (fmtA[4] ?? '').trim();
  } else {
    // Format B (alternate): `deny file-write-create /repo/.git/hooks/pre-commit (sh(99))`
    // or `deny(1) file-write-data /path`
    const fmtB = body.match(/^deny(?:\(\d+\))?\s+(\S+)\s+(.+?)(?:\s+\(([^()]+?)\((\d+)\)\))?$/);
    if (!fmtB) return undefined;
    operation = fmtB[1]!;
    targetPathOrEndpoint = fmtB[2]!.trim();
    processName = fmtB[3] ?? (typeof record.processImagePath === 'string' ? basename(record.processImagePath) : 'unknown');
    pid = fmtB[4] ? Number(fmtB[4]) : typeof record.processID === 'number' ? record.processID : 0;
  }

  if (!operation) return undefined;
  if (isNoisyProcess(processName)) return undefined;

  return {
    tag: tagInfo.tag,
    sessionId: tagInfo.sessionId,
    ...(tagInfo.cmdId ? { cmdId: tagInfo.cmdId } : {}),
    operation,
    targetPathOrEndpoint,
    processName,
    pid: Number.isFinite(pid) ? pid : 0,
    timestamp: parseLogTimestamp(record.timestamp),
  };
}

/**
 * Bounded time-window deduplicator suppressing rapid repeat Seatbelt denials per
 * `(sessionId, operation, targetPathOrEndpoint)`.
 */
export class SeatbeltViolationDeduplicator {
  private readonly windowMs: number;
  private readonly maxEntries: number;
  private readonly lastSeen = new Map<string, number>();

  constructor(windowMs = 5_000, maxEntries = 1024) {
    this.windowMs = windowMs;
    this.maxEntries = maxEntries;
  }

  /** Returns `true` if this violation should be emitted, `false` if suppressed as a rapid repeat. */
  shouldEmit(violation: Pick<SeatbeltViolation, 'sessionId' | 'operation' | 'targetPathOrEndpoint' | 'timestamp'>, nowMs?: number): boolean {
    const ts = nowMs ?? violation.timestamp;
    const key = `${violation.sessionId}\0${violation.operation}\0${violation.targetPathOrEndpoint}`;
    const prev = this.lastSeen.get(key);
    if (prev !== undefined && ts - prev < this.windowMs) {
      return false;
    }
    if (this.lastSeen.has(key)) {
      this.lastSeen.delete(key);
    } else if (this.lastSeen.size >= this.maxEntries) {
      // Evict oldest entry (insertion-ordered Map).
      const oldestKey = this.lastSeen.keys().next().value;
      if (oldestKey !== undefined) this.lastSeen.delete(oldestKey);
    }
    this.lastSeen.set(key, ts);
    return true;
  }

  clear(): void {
    this.lastSeen.clear();
  }
}

/**
 * Manages the orphan-proof macOS `/usr/bin/log stream` child process and emits parsed,
 * filtered, deduplicated Seatbelt violation events.
 */
export class SeatbeltMonitor {
  private readonly options: SeatbeltMonitorOptions;
  private readonly deduper: SeatbeltViolationDeduplicator;
  private child: ChildProcess | undefined;
  private stdoutBuffer = '';
  private probeResolve: ((ok: boolean) => void) | undefined;
  private expectedProbeTag: string | undefined;
  private running = false;

  constructor(options: SeatbeltMonitorOptions) {
    this.options = options;
    this.deduper = new SeatbeltViolationDeduplicator(
      options.dedupeWindowMs ?? 5_000,
      options.maxDedupeEntries ?? 1024,
    );
  }

  isRunning(): boolean {
    return this.running;
  }

  async start(): Promise<{ started: boolean; probeVerified: boolean; reason?: string }> {
    if (this.running) return { started: true, probeVerified: false };
    if (process.platform !== 'darwin' && !this.options.spawnFn) {
      return { started: false, probeVerified: false, reason: 'Seatbelt violation monitor requires macOS' };
    }

    const spec = buildSeatbeltLogStreamCommand(this.options.predicate ?? SEATBELT_LOG_PREDICATE);
    const child = this.options.spawnFn
      ? this.options.spawnFn(spec.command, spec.args)
      : spawn(spec.command, spec.args, {
          stdio: ['pipe', 'pipe', 'pipe'],
        });
    this.child = child;
    this.running = true;
    this.stdoutBuffer = '';

    let earlyExitError: string | undefined;
    child.on('error', (err) => {
      earlyExitError = err.message;
      if (this.child !== child) return;
      this.running = false;
      this.child = undefined;
      this.options.onError?.(err);
    });

    child.on('exit', (code, signal) => {
      if (!earlyExitError && code !== 0 && code !== null) {
        earlyExitError = `log stream exited with code ${code}${signal ? ` (${signal})` : ''}`;
      }
      if (this.child !== child) return;
      this.running = false;
      this.child = undefined;
      if (this.probeResolve) {
        const res = this.probeResolve;
        this.probeResolve = undefined;
        res(false);
      }
    });

    child.stdout?.setEncoding('utf8');
    child.stdout?.on('data', (chunk: string) => {
      if (this.child !== child) return;
      this.stdoutBuffer += chunk;
      let nlIdx: number;
      while ((nlIdx = this.stdoutBuffer.indexOf('\n')) >= 0) {
        const line = this.stdoutBuffer.slice(0, nlIdx);
        this.stdoutBuffer = this.stdoutBuffer.slice(nlIdx + 1);
        this.handleLine(line);
      }
    });

    // Startup health check: verify process didn't immediately crash (or get replaced by stop/start).
    await new Promise((r) => setTimeout(r, this.options.startupHealthCheckMs ?? 150));
    if (!this.running || this.child !== child) {
      return { started: false, probeVerified: false, reason: earlyExitError ?? 'log stream exited immediately' };
    }

    if (!this.options.enableStartupProbe) {
      return { started: true, probeVerified: false };
    }

    const probeVerified = await this.runStartupProbe(this.options.startupTimeoutMs ?? 5_000);
    return {
      started: this.running && this.child === child,
      probeVerified,
      ...(!probeVerified ? { reason: 'Seatbelt violation monitor did not receive startup probe denial in time' } : {}),
    };
  }

  async stop(): Promise<void> {
    const child = this.child;
    this.running = false;
    this.child = undefined;
    this.expectedProbeTag = undefined;
    if (this.probeResolve) {
      const res = this.probeResolve;
      this.probeResolve = undefined;
      res(false);
    }
    if (!child) return;

    await new Promise<void>((resolve) => {
      let done = false;
      const finish = () => {
        if (done) return;
        done = true;
        clearTimeout(killTimer);
        resolve();
      };
      const killTimer = setTimeout(() => {
        try {
          child.kill('SIGKILL');
        } catch {
          // Process already gone.
        }
        finish();
      }, 2_000);
      killTimer.unref();

      child.once('exit', finish);
      child.once('close', finish);

      // Closing stdin delivers immediate EOF on fd 3 so the shell watcher kills `/usr/bin/log`.
      try {
        child.stdin?.end();
      } catch {
        // Ignore.
      }
      try {
        child.kill('SIGTERM');
      } catch {
        // Ignore.
      }
    });
  }

  /** Synchronous best-effort teardown for process exit hooks (triggers immediate fd-3 EOF + SIGTERM). */
  stopSync(): void {
    const child = this.child;
    this.running = false;
    this.child = undefined;
    this.expectedProbeTag = undefined;
    if (this.probeResolve) {
      const res = this.probeResolve;
      this.probeResolve = undefined;
      res(false);
    }
    if (!child) return;
    try {
      child.stdin?.end();
    } catch {
      // Ignore.
    }
    try {
      child.kill('SIGTERM');
    } catch {
      // Ignore.
    }
  }

  private handleLine(line: string): void {
    const violation = parseSeatbeltViolationLine(line);
    if (!violation) return;

    if (this.expectedProbeTag && violation.tag === this.expectedProbeTag) {
      this.expectedProbeTag = undefined;
      const res = this.probeResolve;
      this.probeResolve = undefined;
      res?.(true);
      return;
    }

    if (this.deduper.shouldEmit(violation)) {
      this.options.onViolation(violation);
    }
  }

  private runStartupProbe(timeoutMs: number): Promise<boolean> {
    const probeId = randomBytes(4).toString('hex');
    const tag = formatSeatbeltTag('probe', probeId);
    this.expectedProbeTag = tag;

    return new Promise((resolve) => {
      const timer = setTimeout(() => {
        this.expectedProbeTag = undefined;
        this.probeResolve = undefined;
        resolve(false);
      }, timeoutMs);
      timer.unref();

      this.probeResolve = (ok) => {
        clearTimeout(timer);
        resolve(ok);
      };

      // Deliberately trigger one harmless denied stat inside a tiny sandbox-exec profile.
      const profile = [
        '(version 1)',
        '(allow default)',
        `(deny file-read-data (literal "/etc/hosts") (with message "${tag}"))`,
      ].join('\n');
      execFile('/usr/bin/sandbox-exec', ['-p', profile, '/bin/cat', '/etc/hosts'], { timeout: 3_000 }, () => {
        // Expected EPERM denial; the kernel log entry resolves `probeResolve`.
      });
    });
  }
}
