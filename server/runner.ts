// One runner per Superspace session: a small detached process that owns the agent (for
// Claude Code, the Agent SDK and the `claude` it starts), so sessions and their pending
// prompts survive host restarts.
//
//   node server/runner.ts <sessionDir>
//
// <sessionDir>/launch.json says what to run. The runner appends everything that passes to
// <sessionDir>/stream.jsonl ({t, dir: "out" | "in" | "exit" | "meta", msg}) and takes the
// host's commands on a unix socket (newline-delimited JSON, each with the runner's key):
// `send` a message, `answer` a prompt, `control` (mode, model, effort, interrupt), `tool_result`
// (the host's answer to one of Superspace's own tools) and `stop`.
// Permission prompts wait for the host; requests nobody needs to see (hooks, elicitation)
// are answered by the agent's SDK. It never reads or forwards credentials.

import { spawn, type ChildProcessByStdio } from 'node:child_process';
import type { Readable, Writable } from 'node:stream';
import { appendFileSync, closeSync, existsSync, openSync, readFileSync, renameSync, rmSync, statSync, writeFileSync, writeSync } from 'node:fs';
import { createServer } from 'node:net';
import { createHash, randomBytes, timingSafeEqual } from 'node:crypto';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { backendOf, type AgentBackend, type AgentIO, type AgentRun, type BackendId } from './backends.ts';
import { redactBinaryImageBlock } from './acpState.ts';

export interface Launch {
  /** The agent's own installed program (for Claude Code, the `claude` on this Mac). */
  bin: string;
  cwd: string;
  /** What the backend starts the agent with (for Claude Code, claude.ts ClaudeLaunch). */
  options: unknown;
  /** The Claude profile's config folder, when it isn't the main one. */
  configDir?: string;
  /** The agent it runs (server/backends.ts); missing means Claude Code. */
  backend?: BackendId;
}

/**
 * What host and runner agree on: the commands on the socket and the log format. Bump it
 * whenever either changes. A runner keeps running across host updates, so a host meets
 * runners from older versions: it only ever stops those (see Driver). 2: the Agent SDK runs
 * in the runner, and the socket takes send/answer/control instead of raw stream-json writes.
 * 3: adds `checkpoint_wait` / `checkpoint_done` turn-barrier commands so older detached runners
 * cannot race per-turn checkpoint capture.
 * 4: adds multimodal `images` delivery on `tool_result` answers so older detached runners never
 * silently drop image payloads.
 */
export const RUNNER_PROTOCOL = 4;

export interface RunnerInfo {
  pid: number;
  socket: string;
  /** Missing in runners from before versioning. */
  protocol?: number;
  /**
   * What every command on the socket must carry. The socket may sit in /tmp, where any
   * program (an agent included) can find it; the key is in the session's folder, which
   * sessions may not read. Missing in runners from before it existed.
   */
  key?: string;
}

/** Above this size the log starts afresh after a finished turn; one previous log is kept. */
export const ROTATE_BYTES = Number(process.env.SUPERSPACE_ROTATE_BYTES) || 8 * 1024 * 1024;

function isAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return (err as NodeJS.ErrnoException).code === 'EPERM';
  }
}

/** One runner per session: takes <dir>/runner.lock exclusively, replacing only a dead owner's. */
export function takeLock(dir: string): boolean {
  const lock = join(dir, 'runner.lock');
  for (let attempt = 0; attempt < 2; attempt++) {
    try {
      const fd = openSync(lock, 'wx');
      writeSync(fd, String(process.pid));
      closeSync(fd);
      return true;
    } catch {
      let owner = 0;
      try {
        owner = Number(readFileSync(lock, 'utf8').trim());
      } catch {
        continue; // Released in between: try again.
      }
      if (owner && isAlive(owner)) return false;
      rmSync(lock, { force: true });
    }
  }
  return false;
}

export interface LogLine {
  t: number;
  dir: 'out' | 'in' | 'exit' | 'meta';
  msg?: any;
  by?: string;
  /** Client message id, so a resent message (after a dropped connection) is sent once. */
  cid?: string;
  code?: number | null;
  signal?: string | null;
  /** On exit: Superspace asked it to stop (End session), so it isn't an error. */
  requested?: boolean;
  /** On exit: the last lines claude wrote to stderr. */
  stderr?: string[];
}

function keyMatches(given: string, key: string): boolean {
  const a = Buffer.from(given);
  const b = Buffer.from(key);
  return a.length === b.length && timingSafeEqual(a, b);
}

/** Above this, a session's stderr.log starts afresh (one previous file is kept). */
export const STDERR_MAX = Number(process.env.SUPERSPACE_STDERR_MAX) || 2 * 1024 * 1024;

/**
 * A log line as written: attachments (images, PDFs) are left out, with their size. The log only
 * needs to say what happened; the transcript keeps the files themselves.
 */
export function logLine(line: LogLine): string {
  const json = JSON.stringify(line);
  if (!json.includes('"base64"') && !json.includes('"image"') && !json.includes('"inputImage"')) return json;
  return JSON.stringify(line, (_key, value) => redactBinaryImageBlock(value));
}

/** Unix socket paths are limited to ~104 bytes on macOS; fall back to a short temp path. */
export function socketPath(dir: string): string {
  const p = join(dir, 'runner.sock');
  return Buffer.byteLength(p) < 100 ? p : join(tmpdir(), `ss-${createHash('sha1').update(dir).digest('hex').slice(0, 16)}.sock`);
}

/**
 * Splits a text stream into lines. Only each new chunk is searched, and a line's pieces
 * are joined once, so a long line (a message with attachments) in many chunks stays linear.
 */
export function lines(onLine: (line: string) => void): (chunk: string) => void {
  let parts: string[] = [];
  return (chunk) => {
    let start = 0;
    let nl: number;
    while ((nl = chunk.indexOf('\n', start)) >= 0) {
      parts.push(chunk.slice(start, nl));
      const line = parts.join('');
      parts = [];
      start = nl + 1;
      onLine(line);
    }
    if (start < chunk.length) parts.push(chunk.slice(start));
  };
}

async function main(dir: string): Promise<void> {
  // Another runner already owns this session (a double send, or two hosts): leave it be.
  if (!takeLock(dir)) process.exit(0);
  const launch: Launch = JSON.parse(readFileSync(join(dir, 'launch.json'), 'utf8'));
  const logPath = join(dir, 'stream.jsonl');
  const stderrPath = join(dir, 'stderr.log');
  // Once the exit is logged, nothing more is: another runner may own the session by then.
  let closed = false;
  let formatLog: (line: LogLine) => string = logLine;
  const secrets = new Set<string>();
  const scrubSecrets = (text: string): string => {
    let out = text;
    for (const secret of secrets) {
      if (secret && out.includes(secret)) out = out.split(secret).join('[redacted]');
    }
    return out;
  };
  const log = (line: Omit<LogLine, 't'>) => !closed && appendFileSync(logPath, scrubSecrets(formatLog({ t: Date.now(), ...line })) + '\n');
  let model: string | undefined;
  let carriedChecklist: unknown;
  let carriedChecklistMeta: unknown;
  // Token deltas make the log grow quickly; after a finished turn, start a fresh one while carrying checklist state.
  const maybeRotate = () => {
    try {
      if (statSync(logPath).size < ROTATE_BYTES) return;
      renameSync(logPath, join(dir, 'stream.1.jsonl'));
      log({
        dir: 'meta',
        msg: {
          phase: 'idle',
          model,
          ...(Array.isArray(carriedChecklist) && carriedChecklist.length ? { checklist: carriedChecklist, checklistMeta: carriedChecklistMeta } : {}),
        },
      });
    } catch {
      // Keep logging to the current file.
    }
  };
  const sock = socketPath(dir);
  const release = () => {
    rmSync(sock, { force: true });
    rmSync(join(dir, 'runner.json'), { force: true });
    rmSync(join(dir, 'runner.lock'), { force: true });
  };
  // The agent never started: the session says it ended (Superspace shows it couldn't start) instead of hanging.
  const failedToStart = (why?: string) => {
    if (why) appendFileSync(stderrPath, `${why}\n`);
    release();
    log({ dir: 'exit', code: null, signal: 'spawn-error' });
    closed = true;
    process.exit(1);
  };
  // Something inside the agent's SDK failing must not take the session down with it.
  process.on('unhandledRejection', (err) => {
    try {
      appendFileSync(stderrPath, `runner: ${err instanceof Error ? err.message : String(err)}\n`);
    } catch {
      // Not kept.
    }
  });

  // Before anything starts: a backend this version doesn't know never gets a process.
  let backend: AgentBackend;
  try {
    backend = backendOf(launch.backend);
    formatLog = backend.redactLog;
  } catch {
    return failedToStart();
  }

  // The agent's stderr, kept to about STDERR_MAX: past that it starts afresh, keeping one previous file.
  let stderrBytes = (() => {
    try {
      return statSync(stderrPath).size;
    } catch {
      return 0;
    }
  })();
  // The last few lines, to say why it stopped if it stops unexpectedly.
  let stderrTail = '';
  // Boundary-aware streaming holdback buffer so secrets split across adjacent stderr chunks are always scrubbed.
  let stderrPending = '';
  const writeStderrChunk = (cleanText: string) => {
    if (!cleanText) return;
    stderrTail = (stderrTail + cleanText).slice(-4000);
    const outBuf = Buffer.from(cleanText, 'utf8');
    try {
      if (stderrBytes + outBuf.length > STDERR_MAX) {
        stderrBytes = 0;
        // Gone already (removed by hand): just start a new one.
        if (existsSync(stderrPath)) renameSync(stderrPath, join(dir, 'stderr.1.log'));
      }
      appendFileSync(stderrPath, outBuf);
      stderrBytes += outBuf.length;
    } catch {
      // Not kept; the tail still says why it stopped.
    }
  };
  const keepStderr = (d: Buffer) => {
    const combined = scrubSecrets(stderrPending + d.toString('utf8'));
    let maxSecretLen = 0;
    for (const s of secrets) if (s.length > maxSecretLen) maxSecretLen = s.length;
    const holdback = maxSecretLen > 1 ? maxSecretLen - 1 : 0;
    if (holdback === 0 || combined.length <= holdback) {
      if (holdback === 0) {
        stderrPending = '';
        writeStderrChunk(combined);
      } else {
        stderrPending = combined;
      }
      return;
    }
    const safePrefix = combined.slice(0, combined.length - holdback);
    stderrPending = combined.slice(combined.length - holdback);
    writeStderrChunk(safePrefix);
  };
  const flushStderr = () => {
    if (!stderrPending) return;
    const rem = scrubSecrets(stderrPending);
    stderrPending = '';
    writeStderrChunk(rem);
  };

  let child: ChildProcessByStdio<Writable, Readable, Readable> | undefined;
  let run: AgentRun | undefined;
  let exited = false;
  let stopping = false;
  const onExit = async (code: number | null, signal: NodeJS.Signals | null) => {
    exited = true;
    // Everything the agent said is logged first (it can trail the exit by a little), but within
    // 2 s: something it started may hold its output open, and this runner must not keep the
    // session from being started again.
    await Promise.race([run?.drained, new Promise((r) => setTimeout(r, 2000))]);
    // Release the session before reporting the exit, so whoever reads the exit can start it again.
    server.close();
    release();
    flushStderr();
    const tail = stderrTail.split('\n').map((l) => l.trim()).filter(Boolean).slice(-5);
    log({ dir: 'exit', code, signal, requested: stopping, ...(tail.length ? { stderr: tail } : {}) });
    closed = true;
    process.exit(0);
  };
  const carryState = backend.initialState();
  const io: AgentIO = {
    dir,
    redactSecret(secret) {
      if (typeof secret === 'string' && secret.length > 0) secrets.add(secret);
    },
    log(line) {
      const m = backend.modelFromLog(line);
      if (m) model = m;
      try {
        backend.reduce(carryState, { t: Date.now(), ...line });
        if (carryState.checklist?.length) {
          carriedChecklist = carryState.checklist;
          carriedChecklistMeta = carryState.checklistMeta;
        } else {
          carriedChecklist = undefined;
          carriedChecklistMeta = undefined;
        }
      } catch {
        // Never let carry-state tracking break runner logging.
      }
      log(line);
      if (backend.isTurnEnd(line)) maybeRotate();
    },
    spawn(command, args, cwd, env) {
      if (child) throw new Error('The agent was started already');
      const c = spawn(command, args, { cwd, env, stdio: ['pipe', 'pipe', 'pipe'] });
      child = c;
      c.stderr.on('data', keepStderr);
      c.stdin.on('error', () => {});
      c.on('exit', (code, signal) => void onExit(code, signal));
      c.on('error', (err) => {
        // Only a process that never started; a running one reports its end through exit.
        if (exited || c.pid !== undefined) return;
        exited = true;
        server.close();
        failedToStart(`spawn failed: ${err.message}`);
      });
      return c;
    },
  };

  const key = randomBytes(32).toString('hex');
  const stop = () => {
    if (stopping || !run) return;
    stopping = true;
    run.end();
    setTimeout(() => !exited && child?.kill('SIGTERM'), 5000).unref();
    setTimeout(() => !exited && child?.kill('SIGKILL'), 10_000).unref();
  };
  const by = (cmd: any) => (typeof cmd.by === 'string' ? cmd.by : undefined);
  const server = createServer((conn) => {
    conn.setEncoding('utf8');
    conn.on('error', () => {});
    conn.on(
      'data',
      lines((line) => {
        try {
          const cmd = JSON.parse(line);
          // Only the host knows the key: anything else on the socket is ignored.
          if (typeof cmd.key !== 'string' || !keyMatches(cmd.key, key)) return;
          // An agent that has ended takes nothing more; the host notices and starts a new runner.
          if (exited || !run) return;
          if (cmd.op === 'send') run.send(cmd.msg, by(cmd), typeof cmd.cid === 'string' ? cmd.cid : undefined);
          else if (cmd.op === 'answer' && typeof cmd.requestId === 'string') run.answer(cmd.requestId, cmd.response, by(cmd));
          else if (cmd.op === 'control' && typeof cmd.requestId === 'string' && cmd.request && typeof cmd.request === 'object') run.control(cmd.requestId, cmd.request, by(cmd));
          else if (cmd.op === 'tool_result' && typeof cmd.id === 'string' && cmd.answer && typeof cmd.answer === 'object') run.toolResult?.(cmd.id, cmd.answer);
          else if (cmd.op === 'checkpoint_wait') run.checkpointWait?.();
          else if (cmd.op === 'checkpoint_done') run.checkpointDone?.();
          else if (cmd.op === 'stop') stop();
        } catch {
          // Ignore malformed commands.
        }
      }),
    );
  });

  const env = backend.env(process.env, launch.configDir);
  try {
    run = await backend.run(launch, env, io);
  } catch (err) {
    child?.kill('SIGKILL');
    return failedToStart(`start failed: ${err instanceof Error ? err.message : String(err)}`);
  }
  if (exited) return;

  rmSync(sock, { force: true });
  server.listen(sock, () => {
    writeFileSync(join(dir, 'runner.json'), JSON.stringify({ pid: process.pid, socket: sock, protocol: RUNNER_PROTOCOL, key } satisfies RunnerInfo), { mode: 0o600 });
  });

  // The host going away must not end the session.
  process.on('SIGHUP', () => {});
  process.on('SIGTERM', stop);
}

if (process.argv[1]?.endsWith('runner.ts')) void main(process.argv[2]);
