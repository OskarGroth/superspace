// Sessions Superspace drives. The host owns them through one detached runner each
// (server/runner.ts); all session state lives here on the host and is rebuilt from
// the runner logs after a restart, so clients only ever need a snapshot plus updates.
//
// Superspace only writes to sessions it started. A conversation from the Claude app or a
// terminal comes in only when Oskar imports it, as a forked copy, which leaves the original
// transcript untouched.

import { spawn } from 'node:child_process';
import { EventEmitter } from 'node:events';
import { existsSync, realpathSync, statSync, watch, type FSWatcher } from 'node:fs';
import { appendFile, mkdir, open, readdir, readFile, rename, rm, stat, writeFile } from 'node:fs/promises';
import { connect } from 'node:net';
import { randomUUID } from 'node:crypto';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { PERMISSION_MODES, PLAN_APPROVAL_MODES, EFFORTS, permissionModeRank, type Answer, type Attachment, type CommandOption, type LiveState, type ModelOption, type PendingRequest, type PermissionMode, type SessionSettings } from '../shared/types.ts';
import type { ToolAnswer } from './agentTools.ts';
import { messageContent } from './attachments.ts';
import { checkAuth, childEnv, claudeLaunchClass, guardSettings, type AuthStatus, type LaunchMode } from './claude.ts';
import { checkCodexAuth, codexEnv, codexLaunchClass } from './codex.ts';
import { acpLaunchClass, checkAgyAuth } from './acp.ts';
import { backendSupportsNamedProfiles, MAIN, profileEnv, profileNamed, type Profile, type ProfileBackendInput } from './profiles.ts';
import { backendOf, type BackendId } from './backends.ts';
import { errorCode, oplog } from './oplog.ts';
import { claudeDir, slugOf } from './paths.ts';
import { isAlive } from './registry.ts';
import { stableNode } from './node.ts';
import { RUNNER_PROTOCOL, type Launch, type LogLine, type RunnerInfo } from './runner.ts';
import { NOT_READ, pendingRequestRevision, publicState, TOOL_DONE, type StreamState, type ToolCall } from './streamState.ts';
import { createWorktree, rollbackWorktree, WorktreeError, worktreePortEnvForSession, type CreatedWorktree } from './worktrees.ts';
import { captureBaselineIfEmpty, captureCheckpoint } from './checkpoints.ts';
import { beginCheckoutActivity } from './checkoutLock.ts';
import { findRepo, readHead } from './isolatedGit.ts';

/**
 * Resolves all directories that must be write-denied under Seatbelt for a read-only audit session:
 * `cwd`, plus the enclosing Git repository root, its `gitDir`, and any external worktree `commonDir`.
 */
export async function resolveReviewReadOnlyDirs(cwd: string): Promise<string[]> {
  const dirs = new Set<string>();
  const add = (p: string | undefined) => {
    if (!p) return;
    dirs.add(p);
    try {
      if (existsSync(p)) dirs.add(realpathSync(p));
    } catch {
      // Keep original path if realpath fails.
    }
  };
  add(cwd);
  const repo = await findRepo(cwd).catch(() => undefined);
  if (repo) {
    add(repo.root);
    add(repo.gitDir);
    add(repo.commonDir);
  }
  return [...dirs];
}

export interface SendOptions {
  /** Refuse with 409 if the session is working, starting, has open prompts, or has queued/in-flight work. */
  idleOnly?: boolean;
  /** When true alongside `idleOnly`, permits sending Turn 1 to a brand-new `starting` session with zero prior turns (`sent.size === 0`). */
  allowFreshStarting?: boolean;
  /** When false, refuse with 409 instead of restarting an exited/dead runner. Defaults to true. */
  allowResume?: boolean;
  /** Optional authority check re-evaluated right before writing to the runner (serialized with configure()). */
  assertTargetMode?: (mode: PermissionMode) => void;
  /** Optional final synchronous check executed inside the socket connect callback immediately before writing bytes. */
  assertBeforeWrite?: () => void;
  /** Optional synchronous callback invoked right after bytes are written to the live runner socket (after any runner replacement/startup). */
  onWritten?: () => void;
}

/** True when switching permission modes crosses a launch-time capability/sandbox boundary and requires runner replacement. */
export function needsRunnerReplacement(backend: BackendId | undefined, from: PermissionMode, to: PermissionMode): boolean {
  if (from === to) return false;
  if (backend === 'codex') return codexLaunchClass(from) !== codexLaunchClass(to);
  if (backend === 'antigravity') return acpLaunchClass(from) !== acpLaunchClass(to);
  return claudeLaunchClass(from) !== claudeLaunchClass(to);
}

const RUNNER = fileURLToPath(new URL('./runner.ts', import.meta.url));

/** How long an ended, untouched session keeps its full runner logs (see Driver.compactEnded). */
export const RETENTION_MS = (Number(process.env.SUPERSPACE_RETENTION_DAYS) || 30) * 24 * 3600_000;

/** Prefix identifying host-owned approval requests managed directly by `Driver` (never forwarded to runner sockets). */
export const HOST_APPROVAL_PREFIX = 'host-approval-';
/** Default timeout (2 minutes) for host-owned approval requests before fail-closed denial. */
export const DEFAULT_HOST_APPROVAL_TIMEOUT_MS = 120_000;

export interface HostApprovalResult {
  behavior: 'allow' | 'deny';
  by?: string;
  reason?: string;
}

export type HostApprovalRequestInput = Omit<PendingRequest, 'requestId' | 'revision' | 'ended' | 'since'> & {
  since?: number;
};

interface ActiveHostApproval {
  sessionId: string;
  request: PendingRequest;
  resolve: (result: HostApprovalResult) => void;
  timer?: ReturnType<typeof setTimeout>;
  settled: boolean;
}

export class DriveError extends Error {
  status: number;
  /** True ONLY when the driver proved the command failed before writing any bytes to the runner socket. */
  beforeWrite?: boolean;
  /** Optional machine-readable error code (e.g. `'review_stale'`). */
  code?: string;
  /** Optional structured fields merged into the HTTP JSON error body. */
  payload?: Record<string, unknown>;
  constructor(
    status: number,
    message: string,
    opts?: { beforeWrite?: boolean; code?: string; payload?: Record<string, unknown> },
  ) {
    super(message);
    this.status = status;
    if (opts?.beforeWrite !== undefined) this.beforeWrite = opts.beforeWrite;
    if (opts?.code !== undefined) this.code = opts.code;
    if (opts?.payload !== undefined) this.payload = opts.payload;
  }
}

export interface DrivenMeta {
  id: string;
  cwd: string;
  createdAt: number;
  /** The session this one was forked from, when continued as a copy. */
  forkOf?: string;
  /** The original's transcript, when it's in another profile's folder (Claude Code resumes it by path). */
  forkPath?: string;
  /** Imported: the transcript of the Claude app or terminal conversation it was copied from (only ever read). */
  source?: string;
  /** The Claude profile it runs under, when it isn't the main one. */
  profile?: string;
  firstPrompt?: string;
  title?: string;
  /** Mode, model and effort Oskar chose; a restarted process starts with them. */
  settings?: SessionSettings;
  /** Started in a new git worktree; `cwd` becomes the worktree once Claude Code reports it. */
  worktree?: boolean;
  /** The folder the session was started in, before any worktree. */
  origin?: string;
  /** Local base branch the worktree branched from (for cumulative Branch diff & safe fast-forward finish). */
  baseBranch?: string;
  /** Commit OID the worktree branched from. */
  baseOid?: string;
  /** Canonical worktree root provably created by Superspace during this session's `Driver.start` (never set for Claude origin cwds). */
  createdWorktreeRoot?: string;
  /** Exact `superspace/<shortId>` branch provably created alongside `createdWorktreeRoot` during `Driver.start`. */
  createdWorktreeBranch?: string;
  /** The client's id for the request that started it, so a repeated request starts nothing new. */
  clientId?: string;
  /** The agent it runs (server/backends.ts); missing means Claude Code. */
  backend?: BackendId;
  /** The Codex thread id assigned by codex app-server, needed to resume after runner exit. */
  codexThread?: string;
  /** The Antigravity ACP session id, needed to resume after runner exit. */
  acpSession?: string;
  /** Not-read messages sent before this (ms) were dismissed. */
  lostDismissedAt?: number;
  /** When its runner logs were cut down to how it ended (see compactEnded). */
  compactedAt?: number;
  /** The Superspace session that started it with its tools (server/messaging.ts). */
  parent?: string;
  /** The Superspace session Oskar explicitly handed off from (cross-model carry-over). */
  handoffFrom?: string;
  /** Immutable id of the session this read-only second-opinion session is auditing. */
  reviewOf?: string;
}

interface Driven {
  meta: DrivenMeta;
  dir: string;
  /** meta.json writes, one at a time. */
  saving?: Promise<void>;
  state: StreamState;
  offset: number;
  watcher?: FSWatcher;
  timer?: NodeJS.Timeout;
  emitTimer?: NodeJS.Timeout;
  lastEmitted?: string;
  /** Launching a runner; concurrent sends wait for it instead of starting another. */
  launching?: Promise<void>;
  /** Its runner is from an older Superspace: it can only be stopped, never driven. */
  outdated?: boolean;
  /** False when live runner protocol metadata is unreadable/indeterminate or mismatched (fail-closed for tool dispatch). */
  protocolVerified?: boolean;
  /** Requests being answered right now, so a double click sends one answer. */
  answering: Set<string>;
  /** Client message ids being sent right now, with the attempt in progress. */
  sending: Map<string, Promise<void>>;
  /** Count of all queued or in-flight deliver() calls, including sends without a clientId. */
  activeSends: number;
  ticks: number;
  /** Being compacted or deleted: nothing may start its runner meanwhile. */
  maintaining?: boolean;
  /** Number of active configure() calls updating settings/permissions on this session. */
  configuring: number;
  /** Superspace tool calls already handed to listeners (see the 'tool-call' event). */
  toolsSeen: Set<string>;
  /** Expired Superspace tool calls detected during log replay before reduction deleted them. */
  expiredToolCalls?: ToolCall[];
  /** Expired tool call IDs already emitted via 'tool-expired'. */
  expiredToolsSeen?: Set<string>;
  /** Phase and error as last written to the host log; unset while catching up at attach. */
  noted?: { phase: string; error?: string };
  /** True once a baseline checkpoint has been checked/captured before Turn 1 dispatch. */
  baselineChecked?: boolean;
  /** In-flight completed-turn checkpoint captures serialized per session. */
  pendingCheckpoints?: Promise<void>;
  /** Serialized send/deliver tail per session so idleOnly/allowResume checks are atomic with dispatch. */
  deliverQueue?: Promise<void>;
  /** True when a mid-turn cross-class mode switch on Codex/ACP should seamlessly swap the runner at idle. */
  pendingRunnerReplace?: boolean;
}

export interface StartRequest {
  cwd: string;
  prompt?: string;
  attachments?: Attachment[];
  backend?: BackendId;
  forkOf?: string;
  forkPath?: string;
  source?: string;
  profile?: string;
  title?: string;
  by?: string;
  settings?: SessionSettings;
  worktree?: boolean;
  clientId?: string;
  /** The session starting it with its tools. */
  parent?: string;
  /** The session Oskar explicitly handed off from. */
  handoffFrom?: string;
  /** The session this read-only second-opinion session is auditing. */
  reviewOf?: string;
  /** Optional synchronous guard called after auth/launch and immediately before writing the initial prompt. */
  assertBeforeWrite?: () => void;
  /** Optional authority check on the child runner's launched permission mode before writing the initial prompt. */
  assertTargetMode?: (mode: PermissionMode) => void;
  /** Optional synchronous hook called right after session attach, before emitting sessions or sending prompt. */
  onRegistered?: (id: string) => void;
}

export interface DriverOptions {
  stateDir: string;
  claudeBin?: string;
  codexBin?: string;
  agyBin?: string;
  /** Whether a Claude profile (undefined: main) is logged in. Overridable for tests. */
  auth?: (profile: Profile | undefined) => Promise<AuthStatus>;
  /** Whether Codex (undefined: main) is logged in with ChatGPT. Overridable for tests. */
  codexAuth?: (profile?: Profile) => Promise<AuthStatus>;
  /** Whether Antigravity is signed in with Google. Overridable for tests. */
  agyAuth?: () => Promise<AuthStatus>;
  /** Folders no session may read or change (Superspace's key, code and socket); see guardSettings. */
  guarded?: string[];
  /** Single files sessions may not change (the service's launch agent). */
  guardedFiles?: string[];
  /** Where any profile keeps a session's transcript, when it isn't where its own profile would. */
  findTranscript?: (id: string) => Promise<string | undefined>;
  /** A profile by name (undefined: main) for a backend; undefined when there's no such profile. */
  profile?: (name: string | undefined, backend?: ProfileBackendInput) => Profile | undefined;
  /** Where Claude Code keeps a session's transcript. */
  transcriptPath?: (meta: DrivenMeta) => string;
  /**
   * Throws (a DriveError) when a copy may not start from its original right now, e.g. because
   * the original may still be running. Checked before every launch that forks it.
   */
  checkFork?: (copy: DrivenMeta) => Promise<void>;
}

const NOT_RUNNING = new Set(['ECONNREFUSED', 'ENOENT', 'ECONNRESET']);

/** True when any process (leader or descendant) in detached process group `pgid` is still alive. */
export function isProcessGroupAlive(pgid: number): boolean {
  if (!Number.isInteger(pgid) || pgid <= 1) return false;
  try {
    process.kill(-pgid, 0);
    return true;
  } catch (err: any) {
    return err?.code === 'EPERM';
  }
}

/**
 * Emits 'change' (sessionId) whenever a driven session's live state changes, 'sessions' when
 * sessions are added, and 'tool-call' (sessionId, ToolCall) once per host for each call to
 * Superspace's own tools that is waiting for an answer (again after a restart, if still waiting).
 */
export class Driver extends EventEmitter {
  private sessions = new Map<string, Driven>();
  /** Host-owned pending approval requests per session, merged directly into `live(id).pending`. */
  private hostApprovals = new Map<string, Map<string, ActiveHostApproval>>();
  /** Active stop operations per session (human OR agent) tracked immediately before dispatch until confirmed exit. */
  private stopping = new Map<string, number>();
  /** Synchronous per-session interruption counter incremented immediately in interrupt()/stop()/cancel-deny for 0ms cancellation checks. */
  private interruptEpochs = new Map<string, number>();
  private compactTimer?: NodeJS.Timeout;
  /** Starts in progress, by client id, with their request signature so conflicting reuse throws 409. */
  private starting = new Map<string, { sig: string; promise: Promise<string> }>();
  /** Session folders that existed on disk at init but failed to load (unavailable, not deleted). */
  private skipped = new Set<string>();
  private sessionsDir: string;
  private bins: Record<BackendId, string>;
  private auth: (profile: Profile | undefined) => Promise<AuthStatus>;
  private codexAuth?: (profile?: Profile) => Promise<AuthStatus>;
  private agyAuth?: () => Promise<AuthStatus>;
  private profile: (name: string | undefined, backend?: ProfileBackendInput) => Profile | undefined;
  private findTranscript: (id: string) => Promise<string | undefined>;
  private guard: string;
  private guardedPaths: string[];
  private guardedFiles: string[];
  private transcriptPath: (meta: DrivenMeta) => string;
  private checkFork: (copy: DrivenMeta) => Promise<void>;

  constructor(opts: DriverOptions) {
    super();
    this.sessionsDir = join(opts.stateDir, 'sessions');
    this.bins = { claude: opts.claudeBin ?? 'claude', codex: opts.codexBin ?? 'codex', antigravity: opts.agyBin ?? 'agy' };
    this.auth = opts.auth ?? ((p) => checkAuth(this.bins.claude, profileEnv(p)));
    this.codexAuth = opts.codexAuth ?? ((p) => checkCodexAuth(this.bins.codex, p && p.name !== MAIN ? p.dir : undefined));
    this.agyAuth = opts.agyAuth ?? (() => checkAgyAuth(this.bins.antigravity));
    this.profile = opts.profile ?? profileNamed;
    this.findTranscript = opts.findTranscript ?? (async () => undefined);
    this.guardedPaths = opts.guarded ?? [];
    this.guardedFiles = opts.guardedFiles ?? [];
    this.guard = guardSettings(this.guardedPaths, this.guardedFiles);
    this.transcriptPath = opts.transcriptPath ?? ((m) => join(this.profile(m.profile)?.dir ?? claudeDir(), 'projects', slugOf(m.cwd), `${m.id}.jsonl`));
    this.checkFork = opts.checkFork ?? (async () => {});
  }

  /** Re-attaches to every session from earlier runs; live runners keep their pending prompts. */
  async init(): Promise<void> {
    await mkdir(this.sessionsDir, { recursive: true });
    // Several at a time: replaying long logs one by one would keep the host from being ready.
    const ids = await readdir(this.sessionsDir);
    let next = 0;
    const worker = async () => {
      while (next < ids.length) {
        const id = ids[next++];
        try {
          const meta: DrivenMeta = JSON.parse(await readFile(join(this.sessionsDir, id, 'meta.json'), 'utf8'));
          this.skipped.delete(id);
          await this.attach(meta);
        } catch (err) {
          // Not a session folder, or one this version can't run (an unknown agent backend): say which.
          // By the error's code only: a parse error would quote the file, which holds the first prompt.
          if (existsSync(join(this.sessionsDir, id, 'meta.json'))) {
            this.skipped.add(id);
            oplog('session-skipped', { session: id, error: errorCode(err) });
          }
        }
      }
    };
    await Promise.all(Array.from({ length: 8 }, worker));
    this.emit('sessions');
    // Ended sessions' logs are cut down now and then; never in the way of getting ready.
    void this.compactEnded().catch(() => {});
    this.compactTimer ??= setInterval(() => void this.compactEnded().catch(() => {}), 6 * 3600_000).unref();
  }

  /**
   * Bounded growth: an ended session nobody has touched for RETENTION_MS keeps only how it
   * ended in its runner log. The conversation itself is in the agent's transcript, which this
   * never touches; the device records (actions.jsonl) and settings stay. A session that still
   * needs Oskar (an error, messages Claude never read) is left as it is.
   */
  async compactEnded(now = Date.now()): Promise<string[]> {
    const compacted: string[] = [];
    for (const d of [...this.sessions.values()]) {
      // What Oskar sees: a session still needing him (an error, messages he hasn't dismissed) stays as it is.
      const shown = this.live(d.meta.id);
      if (d.meta.compactedAt || d.state.phase !== 'exited' || shown?.error || shown?.lost?.length || d.launching || d.maintaining) continue;
      // Old enough? Asked before the session is marked busy, so a recent one is never held up.
      const mtime = await stat(join(d.dir, 'stream.jsonl')).then((st) => st.mtimeMs, () => undefined);
      if (mtime === undefined || now - mtime < RETENTION_MS || d.launching || d.maintaining) continue;
      d.maintaining = true;
      try {
        if (await this.compactOne(d, now)) compacted.push(d.meta.id);
      } catch (err) {
        oplog('compact-failed', { session: d.meta.id, error: errorCode(err) });
      } finally {
        d.maintaining = false;
      }
    }
    if (compacted.length) oplog('sessions-compacted', { count: compacted.length });
    return compacted;
  }

  private async compactOne(d: Driven, now: number): Promise<boolean> {
    const { lastExit, model } = d.state;
    let mtime: number;
    try {
      mtime = (await stat(join(d.dir, 'stream.jsonl'))).mtimeMs;
    } catch {
      return false;
    }
    if (now - mtime < RETENTION_MS || d.launching || (await this.runnerUp(d))) return false;
    const kept: LogLine[] = [
      { t: now, dir: 'meta', msg: { phase: 'idle', ...(model ? { model } : {}) } },
      { t: now, dir: 'exit', code: lastExit?.code ?? null, signal: lastExit?.signal ?? null, requested: lastExit?.requested ?? true },
    ];
    const tmp = join(d.dir, 'stream.jsonl.compact');
    await writeFile(tmp, kept.map((l) => JSON.stringify(l)).join('\n') + '\n');
    await rename(tmp, join(d.dir, 'stream.jsonl'));
    for (const f of ['stream.1.jsonl', 'stderr.log', 'stderr.1.log']) await rm(join(d.dir, f), { force: true });
    await this.saveMeta(d, { ...d.meta, compactedAt: now });
    // Read again from the start of the shorter log.
    d.state = backendOf(d.meta.backend).initialState();
    if (d.meta.reviewOf) d.state.review = true;
    d.offset = 0;
    await this.catchUp(d);
    d.noted = { phase: d.state.phase, error: d.state.error };
    return true;
  }

  /**
   * Deletes Superspace's own record of a session it started: its folder (settings, runner logs,
   * device records). Never the agent's transcript, so the conversation stays in Claude Code
   * (and could be imported again). Only for a session that isn't running.
   */
  async remove(id: string, by?: string): Promise<void> {
    const d = this.need(id);
    if (d.maintaining) throw new DriveError(409, 'Superspace is tidying this session; try again in a moment');
    // Messages Claude never read live only here, not in the transcript: they'd be lost.
    if (this.live(id)?.lost?.length) throw new DriveError(409, 'Send again or dismiss the messages Claude didn’t read first');
    if (d.launching) throw new DriveError(409, 'End the session first, then delete it');
    d.maintaining = true;
    try {
      if (await this.runnerUp(d)) throw new DriveError(409, 'End the session first, then delete it');
    } catch (err) {
      d.maintaining = false;
      throw err;
    }
    this.cancelHostApprovals(id, 'session_deleted');
    this.unwatch(d);
    clearTimeout(d.emitTimer);
    this.sessions.delete(id);
    this.interruptEpochs.delete(id);
    await rm(d.dir, { recursive: true, force: true });
    oplog('session-deleted', { session: id, by });
    this.emit('sessions');
  }

  /** Worktrees Superspace's sessions run in. They're listed, never removed automatically. */
  worktrees(): { session: string; title?: string; path: string; origin: string; exists: boolean }[] {
    return [...this.sessions.values()]
      .filter((d) => d.meta.worktree && d.meta.origin && d.meta.cwd !== d.meta.origin)
      .map((d) => ({ session: d.meta.id, title: d.meta.title ?? d.meta.firstPrompt, path: d.meta.cwd, origin: d.meta.origin!, exists: existsSync(d.meta.cwd) }));
  }

  close(): void {
    clearInterval(this.compactTimer);
    this.cancelHostApprovals(undefined, 'host_closed');
    for (const d of this.sessions.values()) {
      this.unwatch(d);
      clearTimeout(d.emitTimer);
    }
  }

  has(id: string): boolean {
    return this.sessions.has(id);
  }

  /** True when a session folder existed on disk at init but failed to load (unavailable, not deleted). */
  unavailable(id: string): boolean {
    return this.skipped.has(id);
  }

  ids(): string[] {
    return [...this.sessions.keys()];
  }

  meta(id: string): DrivenMeta | undefined {
    return this.sessions.get(id)?.meta;
  }

  /** Folder on disk holding a session's meta.json, runner logs, and backend history (e.g. items.jsonl). */
  sessionDir(id: string): string {
    return join(this.sessionsDir, id);
  }

  /** Latest checklist reported over the live stream (e.g. Codex turn/plan/updated or ACP update_steps). */
  checklist(id: string): StreamState['checklist'] {
    return this.sessions.get(id)?.state.checklist;
  }

  /** Provenance and freshness metadata for the live stream checklist. */
  checklistMeta(id: string): StreamState['checklistMeta'] {
    return this.sessions.get(id)?.state.checklistMeta;
  }

  private hostApprovalCount(id: string): number {
    return this.hostApprovals.get(id)?.size ?? 0;
  }

  /**
   * Enqueues a host-owned approval prompt on `sessionId`, merges it into `live(sessionId).pending`,
   * broadcasts an immediate `live` update, and waits for an explicit human `answer()` (or timeout / cancellation).
   * Fail-closed: never auto-approves regardless of session permissionMode.
   */
  requestHostApproval(
    sessionId: string,
    req: HostApprovalRequestInput,
    opts?: { timeoutMs?: number; requestId?: string },
  ): Promise<HostApprovalResult> {
    const d = this.sessions.get(sessionId);
    if (!d || d.state.phase === 'exited' || d.maintaining || this.isStopping(sessionId)) {
      return Promise.resolve({ behavior: 'deny', reason: 'session_inactive' });
    }
    const requestedId =
      typeof opts?.requestId === 'string' &&
      opts.requestId.startsWith(HOST_APPROVAL_PREFIX) &&
      opts.requestId.length > HOST_APPROVAL_PREFIX.length &&
      opts.requestId.length <= 128 &&
      !this.hostApprovals.get(sessionId)?.has(opts.requestId)
        ? opts.requestId
        : undefined;
    const requestId = requestedId ?? `${HOST_APPROVAL_PREFIX}${randomUUID()}`;
    const since = typeof req.since === 'number' && Number.isFinite(req.since) ? req.since : Date.now();
    const base: PendingRequest = {
      ...req,
      requestId,
      since,
      input: req.input ?? {},
    };
    const revision = pendingRequestRevision('host', base);
    const request: PendingRequest = { ...base, revision };

    const rawTimeout = opts?.timeoutMs;
    const timeoutMs =
      typeof rawTimeout === 'number' && Number.isFinite(rawTimeout) && rawTimeout > 0
        ? Math.round(rawTimeout)
        : DEFAULT_HOST_APPROVAL_TIMEOUT_MS;

    return new Promise<HostApprovalResult>((resolve) => {
      let bySession = this.hostApprovals.get(sessionId);
      if (!bySession) {
        bySession = new Map();
        this.hostApprovals.set(sessionId, bySession);
      }
      const entry: ActiveHostApproval = {
        sessionId,
        request,
        resolve,
        settled: false,
      };
      entry.timer = setTimeout(() => {
        if (entry.settled) return;
        entry.settled = true;
        entry.timer = undefined;
        const map = this.hostApprovals.get(sessionId);
        map?.delete(requestId);
        if (map && map.size === 0) this.hostApprovals.delete(sessionId);
        const cur = this.sessions.get(sessionId);
        if (cur) this.emitLiveNow(cur);
        resolve({ behavior: 'deny', reason: 'timed_out' });
      }, timeoutMs);
      entry.timer.unref?.();

      bySession.set(requestId, entry);
      this.emitLiveNow(d);
    });
  }

  /**
   * Cancels active host-owned approval requests for `sessionId` (or all sessions when omitted),
   * resolving each waiting promise with `{ behavior: 'deny', reason }` and broadcasting updated live state.
   */
  cancelHostApprovals(sessionId?: string, reason = 'cancelled'): number {
    const sessionIds = sessionId !== undefined ? [sessionId] : [...this.hostApprovals.keys()];
    let cancelled = 0;
    for (const sid of sessionIds) {
      const map = this.hostApprovals.get(sid);
      if (!map || map.size === 0) continue;
      const entries = [...map.values()];
      this.hostApprovals.delete(sid);
      for (const entry of entries) {
        if (entry.settled) continue;
        entry.settled = true;
        if (entry.timer !== undefined) {
          clearTimeout(entry.timer);
          entry.timer = undefined;
        }
        cancelled += 1;
        entry.resolve({ behavior: 'deny', reason });
      }
      const d = this.sessions.get(sid);
      if (d) this.emitLiveNow(d);
    }
    return cancelled;
  }

  private cancelHostApprovalsByToolUse(sessionId: string, toolUseId: string, reason = 'tool_call_ended'): number {
    const map = this.hostApprovals.get(sessionId);
    if (!map || map.size === 0) return 0;
    const matching: ActiveHostApproval[] = [];
    for (const entry of map.values()) {
      if (!entry.settled && entry.request.toolUseId === toolUseId) {
        matching.push(entry);
      }
    }
    if (matching.length === 0) return 0;
    for (const entry of matching) {
      entry.settled = true;
      if (entry.timer !== undefined) {
        clearTimeout(entry.timer);
        entry.timer = undefined;
      }
      map.delete(entry.request.requestId);
      entry.resolve({ behavior: 'deny', reason });
    }
    if (map.size === 0) this.hostApprovals.delete(sessionId);
    const d = this.sessions.get(sessionId);
    if (d) this.emitLiveNow(d);
    return matching.length;
  }

  live(id: string): LiveState | undefined {
    const d = this.sessions.get(id);
    // Only while its old runner still runs: once it has ended, the next message starts a current one.
    if (!d) return undefined;
    const live = { ...publicState(d.state, d.meta.settings), ...(d.outdated && d.state.phase !== 'exited' ? { outdated: true } : {}) };
    const hostMap = this.hostApprovals.get(id);
    const hostPending = hostMap && hostMap.size > 0 ? [...hostMap.values()].map((a) => a.request) : [];
    const pending = hostPending.length > 0 ? [...live.pending, ...hostPending] : live.pending;
    // Not-read messages Oskar dismissed are left out.
    const dismissed = d.meta.lostDismissedAt ?? 0;
    const lost = live.lost?.filter((l) => (l.at ?? 0) > dismissed);
    // With them all dismissed, "stopped before reading" no longer needs Oskar.
    const error = !lost?.length && live.error === NOT_READ ? undefined : live.error;
    return { ...live, pending, lost: lost?.length ? lost : undefined, error };
  }

  /** Oskar has seen the messages claude never read and doesn't want them sent. */
  async dismissLost(id: string, by?: string): Promise<void> {
    const d = this.need(id);
    await this.note(d, by, { dismissLost: true });
    await this.saveMeta(d, { ...d.meta, lostDismissedAt: Date.now() });
    this.scheduleEmit(d);
  }

  /** Models an agent backend offers, optionally scoped to a specific Claude profile (undefined = main). */
  models(backend: BackendId = 'claude', profile?: string): ModelOption[] | undefined {
    const normalizedProfile = profile === MAIN ? undefined : profile;
    if (backend === 'claude' && arguments.length >= 2) {
      return this.latest(
        (d) =>
          (d.meta.backend ?? 'claude') === 'claude' &&
          (d.meta.profile ?? undefined) === normalizedProfile &&
          !!d.state.models,
      )?.state.models;
    }
    return this.latest((d) => (d.meta.backend ?? 'claude') === backend && !!d.state.models)?.state.models;
  }

  /**
   * Slash commands and skills: the session's own, or (for a new session or one that hasn't
   * reported yet) those the most recent session of the same backend in the same folder, or any, reported.
   */
  commands(id?: string, cwd?: string, backend?: BackendId): CommandOption[] | undefined {
    const own = id ? this.sessions.get(id) : undefined;
    if (own?.state.commands) return own.state.commands;
    const b = backend ?? own?.meta.backend ?? 'claude';
    const folder = cwd ?? own?.meta.origin ?? own?.meta.cwd;
    return (
      this.latest((d) => (d.meta.backend ?? 'claude') === b && !!d.state.commands && (d.meta.origin ?? d.meta.cwd) === folder) ??
      this.latest((d) => (d.meta.backend ?? 'claude') === b && !!d.state.commands)
    )?.state.commands;
  }

  private latest(match: (d: Driven) => boolean): Driven | undefined {
    let best: Driven | undefined;
    for (const d of this.sessions.values()) if (match(d) && (!best || d.meta.createdAt > best.meta.createdAt)) best = d;
    return best;
  }

  /** True while configure() is updating settings or permissionMode on this session. */
  isConfiguring(id: string): boolean {
    return (this.sessions.get(id)?.configuring ?? 0) > 0;
  }

  /**
   * Changes a session's mode, model or effort. Serialized per session with message dispatch so
   * permission transitions never race in-flight delegation checks. When a mode switch crosses a
   * launch-time Seatbelt/sandbox/bypass boundary, replaces the idle runner cleanly so the new
   * capability profile takes effect immediately without dormant privileges.
   */
  async configure(id: string, change: SessionSettings, by?: string, assertBeforeSpawn?: () => void): Promise<void> {
    const d = this.need(id);
    if (change.permissionMode && !PERMISSION_MODES.includes(change.permissionMode)) throw new DriveError(400, 'Unknown permission mode');
    if (d.meta.reviewOf && change.permissionMode && change.permissionMode !== 'plan') {
      throw new DriveError(409, 'Second-opinion sessions are locked to read-only mode.');
    }
    if (change.effort && !EFFORTS.includes(change.effort)) throw new DriveError(400, 'Unknown effort');
    return this.serializeSessionOp(d, () => this.configureSerial(d, change, by, assertBeforeSpawn));
  }

  private isBusyForReplace(d: Driven, ignoreQueuedSends = false): boolean {
    const s = d.state;
    return (
      s.phase === 'working' ||
      s.phase === 'starting' ||
      s.pending.length > 0 ||
      this.hostApprovalCount(d.meta.id) > 0 ||
      s.unconfirmed.size > 0 ||
      s.pendingTurnCount > 0 ||
      (!ignoreQueuedSends && (d.sending.size > 0 || d.activeSends > 0)) ||
      d.pendingCheckpoints !== undefined
    );
  }

  /** Stops a live runner, waits for clean exit, and restarts it under the session's current saved settings. */
  private async replaceRunnerNow(
    d: Driven,
    settingsChange?: SessionSettings,
    assertBeforeSpawn?: () => void,
  ): Promise<void> {
    try {
      await this.command(d, { op: 'stop' });
    } catch (err) {
      if (!(err instanceof DriveError && err.status === 409)) throw err;
    }
    for (let i = 0; i < 200; i++) {
      if (!(await this.runnerUp(d))) break;
      await new Promise((r) => setTimeout(r, 25));
    }
    await this.catchUp(d).catch(() => {});
    if (await this.runnerUp(d)) {
      throw new DriveError(504, 'Previous runner did not stop in time; stop the session manually and retry.');
    }
    d.pendingRunnerReplace = false;
    if (settingsChange) await this.saveSettings(d, settingsChange);
    assertBeforeSpawn?.();
    await this.ensureRunning(d, assertBeforeSpawn);
    await this.catchUp(d).catch(() => {});
    this.scheduleEmit(d);
  }

  /** Seamlessly swaps an idle runner if a prior mid-turn mode switch crossed a Seatbelt/sandbox launch class. */
  private async replaceRunnerIfStale(
    d: Driven,
    ignoreQueuedSends = false,
    assertBeforeSpawn?: () => void,
  ): Promise<void> {
    if (this.isBusyForReplace(d, ignoreQueuedSends)) return;
    if (!(await this.runnerUp(d))) {
      d.pendingRunnerReplace = false;
      return;
    }
    const desiredMode: PermissionMode = d.meta.settings?.permissionMode ?? 'default';
    const launchedMode = await this.launchedPermissionMode(d);
    if (!needsRunnerReplacement(d.meta.backend, launchedMode, desiredMode)) {
      d.pendingRunnerReplace = false;
      return;
    }
    await this.replaceRunnerNow(d, undefined, assertBeforeSpawn);
  }

  private async configureSerial(
    d: Driven,
    change: SessionSettings,
    by?: string,
    assertBeforeSpawn?: () => void,
  ): Promise<void> {
    // Each change is saved as soon as the runner accepts it, so a later refusal can't lose it.
    d.configuring++;
    try {
      await this.catchUp(d).catch(() => {});
      const running = await this.runnerUp(d);
      if (running && d.outdated) throw new DriveError(409, 'This session still runs on an older Superspace runner. End it, then send a message to continue.');
      await this.note(d, by, { settings: change, running });
      const currentMode: PermissionMode = d.meta.settings?.permissionMode ?? 'default';
      const runnerLaunchMode: PermissionMode = running ? await this.launchedPermissionMode(d) : currentMode;
      if (running && change.permissionMode && needsRunnerReplacement(d.meta.backend, runnerLaunchMode, change.permissionMode)) {
        if (!this.isBusyForReplace(d)) {
          // Idle: replace the runner right away so the new Seatbelt/sandbox class is active immediately.
          await this.replaceRunnerNow(d, change, assertBeforeSpawn);
          return;
        }
        // Guarded callers (e.g. thread switches) must never drop their pre-spawn guard onto an
        // unguarded deferred replacement; reject cleanly while the target is busy.
        if (assertBeforeSpawn) {
          throw new DriveError(409, 'Target segment is busy and cannot safely replace its runner right now.');
        }
        // Mid-turn: never block Oskar with a 409. Apply immediately to the live runner (auto-approving
        // or guarding pending & upcoming tool calls) and seamlessly swap the runner once this turn idles.
        d.pendingRunnerReplace = true;
      } else if (change.permissionMode) {
        d.pendingRunnerReplace = false;
      }
      if (change.permissionMode) {
        if (running) await this.control(d, { subtype: 'set_permission_mode', mode: change.permissionMode }, by);
        await this.saveSettings(d, { permissionMode: change.permissionMode });
      }
      if ('model' in change) {
        if (running) await this.control(d, { subtype: 'set_model', model: change.model ?? 'default' }, by);
        await this.saveSettings(d, { model: change.model });
      }
      if ('effort' in change) {
        // No effort means Claude Code's default again.
        if (running) await this.control(d, { subtype: 'apply_flag_settings', settings: { effortLevel: change.effort ?? null } }, by);
        await this.saveSettings(d, { effort: change.effort });
      }
      this.scheduleEmit(d);
    } finally {
      d.configuring--;
    }
  }

  private async saveSettings(d: Driven, change: SessionSettings): Promise<void> {
    const settings = { ...d.meta.settings, ...change };
    for (const k of Object.keys(settings) as (keyof SessionSettings)[]) if (settings[k] === undefined) delete settings[k];
    await this.saveMeta(d, { ...d.meta, settings });
  }

  /** Sends a control request and waits for Claude Code's answer; a refusal becomes a DriveError. */
  private async control(d: Driven, request: Record<string, unknown>, by?: string): Promise<void> {
    const requestId = `superspace-${randomUUID()}`;
    await this.command(d, { op: 'control', by, requestId, request });
    for (let i = 0; i < 200 && !d.state.controls.has(requestId); i++) {
      await new Promise((r) => setTimeout(r, 25));
      await this.catchUp(d);
    }
    const result = d.state.controls.get(requestId);
    d.state.controls.delete(requestId);
    if (!result) throw new DriveError(504, 'Claude Code did not answer in time; the change may still apply');
    if (!result.ok) throw new DriveError(400, result.error ?? 'Claude Code refused');
  }

  /** Replaces the meta and writes it atomically; writes run one at a time, each with the latest meta. */
  private saveMeta(d: Driven, meta: DrivenMeta): Promise<void> {
    d.meta = meta;
    const write = async () => {
      const tmp = join(d.dir, 'meta.json.tmp');
      await writeFile(tmp, JSON.stringify(d.meta, null, 2));
      await rename(tmp, join(d.dir, 'meta.json'));
    };
    const next = (d.saving ?? Promise.resolve()).then(write, write);
    d.saving = next.catch(() => {});
    return next;
  }

  private startSig(opts: { forkOf?: string; handoffFrom?: string; reviewOf?: string; profile?: string; backend?: BackendId }): string {
    return JSON.stringify([opts.forkOf ?? null, opts.handoffFrom ?? null, opts.reviewOf ?? null, opts.profile ?? MAIN, opts.backend ?? 'claude']);
  }

  /** Checks whether `clientId` already has an in-flight start and whether its request identity matches. */
  pendingStart(clientId: string, expected: { forkOf?: string; handoffFrom?: string; reviewOf?: string; profile?: string; backend?: BackendId }): 'none' | 'match' | 'conflict' {
    const pending = this.starting.get(clientId);
    if (!pending) return 'none';
    return pending.sig === this.startSig(expected) ? 'match' : 'conflict';
  }

  /**
   * Starts a new session, or a forked copy of `forkOf`, in `cwd`. Returns its id. With a
   * `clientId`, asking again (a retry after a dropped reply, or a double tap) returns the
   * session that request started, and its first message goes out once.
   */
  async start(opts: StartRequest): Promise<string> {
    const { clientId } = opts;
    if (!clientId) return this.startNew(opts);
    const sig = this.startSig(opts);
    const earlier = this.startedBy(clientId)?.id;
    if (earlier) {
      // The same id for a different request is a mistake, never a reason to send into another session.
      const was = this.meta(earlier)!;
      if (this.startSig(was) !== sig) throw new DriveError(409, 'That request id was already used for something else');
      opts.onRegistered?.(earlier);
      if (opts.prompt || opts.attachments?.length) {
        const sendOpts: SendOptions = {
          ...(opts.assertBeforeWrite ? { assertBeforeWrite: opts.assertBeforeWrite } : {}),
          ...(opts.assertTargetMode ? { assertTargetMode: opts.assertTargetMode } : {}),
        };
        await this.send(
          earlier,
          opts.prompt ?? '',
          opts.by,
          clientId,
          opts.attachments,
          Object.keys(sendOpts).length > 0 ? sendOpts : undefined,
        );
      }
      return earlier;
    }
    const pending = this.starting.get(clientId);
    if (pending) {
      if (pending.sig !== sig) throw new DriveError(409, 'That request id was already used for something else');
      return pending.promise;
    }
    const started = this.startNew(opts).finally(() => this.starting.delete(clientId));
    this.starting.set(clientId, { sig, promise: started });
    return started;
  }

  /** The session a client's start request made, if it made one. */
  startedBy(clientId: string): DrivenMeta | undefined {
    return [...this.sessions.values()].find((d) => d.meta.clientId === clientId)?.meta;
  }

  private async startNew(opts: StartRequest): Promise<string> {
    const backendId: BackendId = opts.backend ?? 'claude';
    try {
      backendOf(backendId);
    } catch {
      throw new DriveError(400, `Unknown agent backend: ${String(backendId)}`);
    }
    const profile = opts.profile === MAIN ? undefined : opts.profile;
    if (profile && !backendSupportsNamedProfiles(backendId)) throw new DriveError(400, `${backendOf(backendId).label} does not support named profiles`);
    if (backendId !== 'claude' && opts.forkOf) throw new DriveError(400, `Importing or forking is only supported for Claude Code right now`);
    await this.requireAuth(backendId, profile);
    opts.assertBeforeWrite?.();
    if (!existsSync(opts.cwd) || !statSync(opts.cwd).isDirectory()) throw new DriveError(400, 'That folder does not exist');
    // A refused attachment must not leave a started session behind.
    if (opts.attachments?.length) messageContent(opts.prompt ?? '', opts.attachments);
    const id = randomUUID();
    // Claude Code names transcript folders after the resolved path (/tmp → /private/tmp).
    const resolvedCwd = realpathSync(opts.cwd);
    const releaseOrigin = beginCheckoutActivity(resolvedCwd);
    if (!releaseOrigin) {
      throw new DriveError(409, 'A git revert, commit, or worktree removal is in progress for this checkout. Try again in a moment.');
    }
    let releaseWt: (() => void) | undefined;
    try {
      const wantWorktree = !!(opts.worktree && !opts.forkOf);
      let createdWorktree: CreatedWorktree | undefined;
      if (wantWorktree && backendId !== 'claude') {
        try {
          createdWorktree = await createWorktree(resolvedCwd, id);
        } catch (err) {
          if (err instanceof WorktreeError) throw new DriveError(err.status, err.message);
          throw new DriveError(500, `Could not create git worktree: ${err instanceof Error ? err.message : String(err)}`);
        }
        releaseWt = beginCheckoutActivity(createdWorktree.cwd);
        if (!releaseWt) {
          await rollbackWorktree(createdWorktree);
          throw new DriveError(409, 'A git revert, commit, or worktree removal is in progress for this checkout. Try again in a moment.');
        }
      }
      const isReview = Boolean(opts.reviewOf);
      const effectiveSettings: SessionSettings | undefined = isReview
        ? { ...opts.settings, permissionMode: 'plan' }
        : opts.settings;
      const meta: DrivenMeta = {
        id,
        cwd: createdWorktree ? createdWorktree.cwd : resolvedCwd,
        createdAt: Date.now(),
        forkOf: opts.forkOf,
        forkPath: opts.forkOf ? opts.forkPath : undefined,
        source: opts.forkOf ? opts.source : undefined,
        profile,
        firstPrompt: opts.prompt?.slice(0, 120),
        title: opts.title,
        settings: effectiveSettings,
        worktree: wantWorktree && !isReview ? true : undefined,
        clientId: opts.clientId,
        backend: backendId,
        ...(opts.parent ? { parent: opts.parent } : {}),
        ...(opts.handoffFrom ? { handoffFrom: opts.handoffFrom } : {}),
        ...(opts.reviewOf ? { reviewOf: opts.reviewOf } : {}),
      };
      if (meta.worktree) {
        meta.origin = resolvedCwd;
        if (createdWorktree) {
          if (createdWorktree.baseBranch) meta.baseBranch = createdWorktree.baseBranch;
          meta.baseOid = createdWorktree.baseOid;
          meta.createdWorktreeRoot = createdWorktree.worktreeRoot;
          meta.createdWorktreeBranch = createdWorktree.branch;
        } else {
          // Claude Code creates its own worktree from `resolvedCwd`: snapshot origin HEAD as base provenance.
          const originRepo = await findRepo(resolvedCwd).catch(() => undefined);
          if (originRepo) {
            const originHead = await readHead(originRepo).catch(() => undefined);
            if (originHead?.branch) meta.baseBranch = originHead.branch;
            if (originHead?.commit) meta.baseOid = originHead.commit;
          }
        }
      }
      if (meta.forkOf) await this.checkFork(meta);
      const dir = join(this.sessionsDir, id);
      const spawned: { pid?: number } = {};
      try {
        opts.assertBeforeWrite?.();
        await mkdir(dir, { recursive: true });
        await writeFile(join(dir, 'meta.json'), JSON.stringify(meta, null, 2));
        await this.launch(dir, meta, this.firstMode(meta), spawned, opts.assertBeforeWrite);
      } catch (err) {
        // Never delete a session dir or worktree while any runner or descendant in its process group is alive.
        const runnerLive =
          !!(await this.runnerInfo(dir)) ||
          !!(spawned.pid && (isAlive(spawned.pid) || isProcessGroupAlive(spawned.pid)));
        if (!runnerLive) {
          await rm(dir, { recursive: true, force: true }).catch(() => {});
          if (createdWorktree) await rollbackWorktree(createdWorktree);
        }
        throw err;
      }
      await this.attach(meta);
      opts.onRegistered?.(id);
      this.emit('sessions');
      if (opts.prompt || opts.attachments?.length) {
        const sendOpts: SendOptions = {
          ...(opts.assertBeforeWrite ? { assertBeforeWrite: opts.assertBeforeWrite } : {}),
          ...(opts.assertTargetMode ? { assertTargetMode: opts.assertTargetMode } : {}),
        };
        await this.send(
          id,
          opts.prompt ?? '',
          opts.by,
          opts.clientId,
          opts.attachments,
          Object.keys(sendOpts).length > 0 ? sendOpts : undefined,
        );
      }
      return id;
    } finally {
      releaseWt?.();
      releaseOrigin();
    }
  }

  /**
   * Sends a message. `clientId` makes resending safe: a client whose connection dropped
   * before it saw the reply sends again with the same id, and the message goes out once.
   */
  async send(id: string, text: string, by?: string, clientId?: string, attachments: Attachment[] = [], opts?: SendOptions): Promise<void> {
    const d = this.need(id);
    if (!text.trim() && !attachments.length) throw new DriveError(400, 'Empty message');
    // Checked before anything is sent, so a refused attachment never leaves a half-sent message.
    const content = messageContent(text, attachments);
    if (!clientId) return this.deliver(d, content, by, undefined, opts);
    // The same message resent while the first try is still going waits for that try.
    const running = d.sending.get(clientId);
    if (running) return running;
    // Registered before any await, so a resend arriving meanwhile joins this attempt.
    const attempt = (async () => {
      await this.catchUp(d);
      if (d.state.sent.has(clientId)) {
        // Even on an idempotent dedup hit (e.g., retry after a DB rollback), re-verify pre-write
        // and target-mode ceilings so a downgraded source never activates a broader target segment.
        if (opts?.assertBeforeWrite || opts?.assertTargetMode) {
          const check = await this.buildPreWriteCheck(d, opts);
          check();
        }
        return;
      }
      await this.deliver(d, content, by, clientId, opts);
      await this.untilLogged(d, () => d.state.sent.has(clientId));
      // Not in the log after socket write means delivery is uncertain: never classify as proven pre-write!
      if (!d.state.sent.has(clientId)) throw new DriveError(503, 'The message did not reach the session. It will be retried.', { beforeWrite: false });
    })();
    d.sending.set(clientId, attempt);
    try {
      await attempt;
    } finally {
      d.sending.delete(clientId);
    }
  }

  private enqueueTurnCheckpoint(d: Driven): void {
    const prev = d.pendingCheckpoints ?? Promise.resolve();
    const next = prev.then(async () => {
      // Keep the runner's checkpoint barrier alive while capture waits for a workspace lease or
      // stages a large repo, then release it the instant capture finishes.
      void this.command(d, { op: 'checkpoint_wait' }).catch(() => {});
      const hb = setInterval(() => void this.command(d, { op: 'checkpoint_wait' }).catch(() => {}), 2_000);
      hb.unref();
      try {
        // Read-only audit sessions must never mutate Git objects/refs in the source checkout.
        if (!d.meta.reviewOf && d.meta.cwd && existsSync(d.meta.cwd)) {
          await captureCheckpoint(d.meta.cwd, d.meta.id, 'turn').catch(() => {});
        }
      } finally {
        clearInterval(hb);
        await this.command(d, { op: 'checkpoint_done' }).catch(() => {});
      }
    });
    d.pendingCheckpoints = next;
    void next.finally(() => {
      if (d.pendingCheckpoints === next) d.pendingCheckpoints = undefined;
      if (d.pendingRunnerReplace && d.configuring === 0 && d.state.phase === 'idle' && !this.isBusyForReplace(d)) {
        d.pendingRunnerReplace = false;
        void this.serializeSessionOp(d, () => this.replaceRunnerIfStale(d)).catch(() => {});
      }
    });
  }

  /** Waits for any logged turn completions and in-flight turn checkpoints for `id` to finish. */
  async flushCheckpoints(id: string): Promise<void> {
    const d = this.sessions.get(id);
    if (!d) return;
    await this.catchUp(d).catch(() => {});
    if (d.pendingCheckpoints) await d.pendingCheckpoints;
  }

  /**
   * Synchronous snapshot of whether session `id` is busy (working, starting, open prompts,
   * queued/unconfirmed turns, mid-send, or pending checkpoint) — used inside synchronous
   * `assertBeforeWrite` / pre-spawn hooks right before process launch or socket dispatch.
   */
  isBusySync(id: string): boolean {
    const d = this.sessions.get(id);
    if (!d) return false;
    const s = d.state;
    return (
      s.phase === 'working' ||
      s.phase === 'starting' ||
      s.pending.length > 0 ||
      this.hostApprovalCount(id) > 0 ||
      s.unconfirmed.size > 0 ||
      s.pendingTurnCount > 0 ||
      d.sending.size > 0 ||
      d.activeSends > 0 ||
      d.pendingCheckpoints !== undefined
    );
  }

  /**
   * Returns true if session `id` is actively running, starting, waiting on an approval, has
   * queued/unconfirmed user turns, is mid-send, or has an in-flight checkpoint capture/barrier
   * release — used inside checkout reservations before destructive git revert/commit.
   */
  async isBusy(id: string): Promise<boolean> {
    const d = this.sessions.get(id);
    if (!d) return false;
    await this.catchUp(d).catch(() => {});
    return this.isBusySync(id);
  }

  private serializeSessionOp<T>(d: Driven, fn: () => Promise<T>): Promise<T> {
    const prev = d.deliverQueue ?? Promise.resolve();
    const run = prev.catch(() => {}).then(fn);
    const tail = run.then(
      () => {},
      () => {},
    );
    d.deliverQueue = tail;
    void tail.finally(() => {
      if (d.deliverQueue === tail) d.deliverQueue = undefined;
    });
    return run;
  }

  private deliver(d: Driven, content: string | unknown[], by?: string, clientId?: string, opts?: SendOptions): Promise<void> {
    d.activeSends++;
    return this.serializeSessionOp(d, () => this.deliverSerial(d, content, by, clientId, opts)).finally(() => {
      d.activeSends = Math.max(0, d.activeSends - 1);
    });
  }

  private async deliverSerial(d: Driven, content: string | unknown[], by?: string, clientId?: string, opts?: SendOptions): Promise<void> {
    const release = beginCheckoutActivity(d.meta.cwd);
    if (!release) {
      throw new DriveError(409, 'A git revert, commit, or worktree removal is in progress for this checkout. Try again in a moment.', { beforeWrite: true });
    }
    try {
      // Flush any just-completed turn checkpoint strictly BEFORE dispatching the next turn
      // so the previous turn's snapshot is sealed before new edits can happen.
      await this.catchUp(d).catch(() => {});
      if (d.pendingCheckpoints) await d.pendingCheckpoints;
      await this.catchUp(d).catch(() => {});
      if (clientId && d.state.sent.has(clientId)) {
        if (opts?.assertBeforeWrite || opts?.assertTargetMode) {
          const check = await this.buildPreWriteCheck(d, opts);
          check();
        }
        return;
      }

      if (opts?.idleOnly) {
        const s = d.state;
        const freshStarting = opts.allowFreshStarting === true && s.phase === 'starting' && s.sent.size === 0;
        if (
          s.phase === 'working' ||
          (s.phase === 'starting' && !freshStarting) ||
          s.pending.length > 0 ||
          this.hostApprovalCount(d.meta.id) > 0 ||
          s.unconfirmed.size > 0 ||
          s.pendingTurnCount > 0 ||
          d.pendingCheckpoints !== undefined
        ) {
          throw new DriveError(409, 'Wait for the original session to finish its turn or open prompts before forwarding findings', { beforeWrite: true });
        }
      }

      if (opts?.allowResume === false) {
        const up = await this.runnerUp(d);
        if (!up || d.state.phase === 'exited') {
          throw new DriveError(409, 'The original session has ended — confirm "Resume & send" to wake it with these findings', { beforeWrite: true });
        }
      }

      // Capture an initial baseline checkpoint strictly BEFORE dispatching Turn 1 so Turn 1 itself
      // cannot leak edits into the baseline and is always cleanly revertible. Skip while a Claude
      // `--worktree` session is still pointing at `origin` before its actual worktree cwd is adopted.
      const awaitingClaudeWorktree = !!(d.meta.backend === 'claude' && d.meta.worktree && d.meta.origin && d.meta.cwd === d.meta.origin);
      if (!d.meta.reviewOf && !d.baselineChecked && !awaitingClaudeWorktree && d.meta.cwd && existsSync(d.meta.cwd)) {
        await captureBaselineIfEmpty(d.meta.cwd, d.meta.id).catch(() => {});
        d.baselineChecked = true;
      }
      // A uuid Claude echoes back once it reads the message: only then is it delivered.
      const cmd = { op: 'send', by, cid: clientId, msg: { type: 'user', uuid: randomUUID(), message: { role: 'user', content } } };
      const revalidateBeforeWrite = async (): Promise<() => void> => this.buildPreWriteCheck(d, opts);
      const tagPreWrite = (err: unknown): never => {
        if (err instanceof DriveError) {
          if (err.beforeWrite === undefined) err.beforeWrite = true;
          throw err;
        }
        throw new DriveError(500, err instanceof Error ? err.message : String(err), { beforeWrite: true });
      };
      if (opts?.allowResume === false) {
        let check: () => void;
        try {
          const desiredMode: PermissionMode = d.meta.settings?.permissionMode ?? 'default';
          const launchedMode = await this.launchedPermissionMode(d);
          if (needsRunnerReplacement(d.meta.backend, launchedMode, desiredMode)) {
            throw new DriveError(409, 'Permission mode changed across sandbox classes — confirm "Resume & send" to restart the runner.', { beforeWrite: true });
          }
          check = await revalidateBeforeWrite();
        } catch (err) {
          tagPreWrite(err);
        }
        try {
          await this.command(d, cmd, undefined, check!, opts?.onWritten);
        } catch (err) {
          if (err instanceof DriveError && err.status === 409) {
            throw new DriveError(409, 'The original session has ended — confirm "Resume & send" to wake it with these findings', { beforeWrite: err.beforeWrite });
          }
          throw err;
        }
      } else {
        let check: () => void;
        try {
          // Validate source invariants & desired target permission ceiling BEFORE replacing a stale
          // runner so a target whose desired mode exceeds the caller's ceiling is never restarted.
          opts?.assertBeforeWrite?.();
          if (opts?.assertTargetMode) {
            const desiredMode: PermissionMode = d.meta.settings?.permissionMode ?? 'default';
            opts.assertTargetMode(desiredMode);
          }
          // Inside serializeSessionOp, other entries in `d.sending` are queued behind us (not active on
          // the runner), so ignore queued sends when checking whether the runner itself is idle to swap.
          await this.replaceRunnerIfStale(d, true, opts?.assertBeforeWrite);
          if (await this.runnerUp(d)) {
            const desiredMode: PermissionMode = d.meta.settings?.permissionMode ?? 'default';
            const launchedMode = await this.launchedPermissionMode(d);
            if (needsRunnerReplacement(d.meta.backend, launchedMode, desiredMode)) {
              throw new DriveError(409, 'Wait for the current turn to finish so the new sandbox profile can apply before sending the next turn.', { beforeWrite: true });
            }
          }
          // Validate target-mode ceiling & source invariants BEFORE restarting an exited runner so a
          // broader target segment is never booted only to be rejected at dispatch.
          const preRestartCheck = await revalidateBeforeWrite();
          preRestartCheck();
          await this.ensureRunning(d, opts?.assertBeforeWrite);
          check = await revalidateBeforeWrite();
        } catch (err) {
          tagPreWrite(err);
        }
        try {
          await this.command(d, cmd, undefined, check!, opts?.onWritten);
        } catch (err) {
          // NEVER retry an uncertain post-write socket error (e.g. ECONNRESET after write); only retry proven pre-write 409s!
          if (!(err instanceof DriveError && err.status === 409 && err.beforeWrite === true)) throw err;
          try {
            await this.catchUp(d).catch(() => {});
            if (clientId && d.state.sent.has(clientId)) {
              const dedupCheck = await revalidateBeforeWrite();
              dedupCheck();
              opts?.onWritten?.();
              return;
            }
            // The runner went away before any bytes were written: start it again once (only if still authorized).
            const preRetryCheck = await revalidateBeforeWrite();
            preRetryCheck();
            await this.ensureRunning(d, opts?.assertBeforeWrite);
            check = await revalidateBeforeWrite();
          } catch (retryPrepErr) {
            tagPreWrite(retryPrepErr);
          }
          await this.command(d, cmd, undefined, check!, opts?.onWritten);
        }
      }
      // Sync state from stream.jsonl before dropping checkout activity so destructive git ops
      // immediately observe the session's active `working` phase with zero gap.
      await this.catchUp(d).catch(() => {});
    } finally {
      release();
    }
  }

  async answer(
    id: string,
    requestId: string,
    answer: Answer,
    by?: string,
    opts?: { expectedRevision?: string },
  ): Promise<{ confirmed: boolean }> {
    const d = this.need(id);
    // Reserve synchronously BEFORE any await so concurrent phone + desktop answers cannot race past the check.
    if (d.answering.has(requestId)) throw new DriveError(409, 'That request is already being answered');
    d.answering.add(requestId);
    try {
      // Intercept host-owned approval requests FIRST inside the exact same single-fire race guard.
      if (requestId.startsWith(HOST_APPROVAL_PREFIX)) {
        const sessionMap = this.hostApprovals.get(id);
        const entry = sessionMap?.get(requestId);
        if (!entry || entry.settled) {
          throw new DriveError(409, 'That request is no longer waiting');
        }
        if (entry.request.ended && answer.behavior !== 'deny') {
          throw new DriveError(409, 'That request ended and can only be declined');
        }
        if (opts?.expectedRevision && entry.request.revision !== opts.expectedRevision) {
          throw new DriveError(409, 'That request changed or was superseded');
        }
        if (answer.behavior !== 'allow' && answer.behavior !== 'deny') {
          throw new DriveError(400, 'Host approval requests only accept allow or deny');
        }
        entry.settled = true;
        if (entry.timer !== undefined) {
          clearTimeout(entry.timer);
          entry.timer = undefined;
        }
        sessionMap!.delete(requestId);
        if (sessionMap!.size === 0) this.hostApprovals.delete(id);
        this.emitLiveNow(d);
        entry.resolve({
          behavior: answer.behavior === 'allow' ? 'allow' : 'deny',
          by,
          ...(answer.behavior === 'deny' && answer.message ? { reason: answer.message } : {}),
        });
        await this.note(d, by, {
          hostApproval: requestId,
          tool: entry.request.toolName,
          behavior: answer.behavior,
        }).catch(() => {});
        return { confirmed: true };
      }
      // Capture the exact runner incarnation (socket + key + pid) BEFORE validating state so a
      // replacement runner started in parallel can NEVER receive an answer validated for an older incarnation.
      const info = await this.runnerInfo(d.dir);
      if (!info) throw new DriveError(409, 'The session is no longer running');
      if (info.protocol !== RUNNER_PROTOCOL) {
        d.outdated = true;
        this.scheduleEmit(d);
        throw new DriveError(409, 'This session still runs on an older Superspace runner. End it, then send a message to continue.');
      }
      await this.catchUp(d);
      const latestStale = d.state.stale.has(requestId);
      const latestPending = d.state.pendingById.get(requestId);
      if (!latestPending && !latestStale) throw new DriveError(409, 'That request is no longer waiting');
      if ((latestStale || latestPending?.ended) && answer.behavior !== 'deny') {
        throw new DriveError(409, 'That request ended and can only be declined');
      }
      if (opts?.expectedRevision && latestPending?.revision !== opts.expectedRevision) {
        throw new DriveError(409, 'That request changed or was superseded');
      }
      // Re-verify the runner incarnation has not changed while catching up, then dispatch ONLY to `info`.
      const infoAfter = await this.runnerInfo(d.dir);
      if (!infoAfter || infoAfter.key !== info.key || infoAfter.pid !== info.pid || infoAfter.socket !== info.socket) {
        throw new DriveError(409, 'The session runner restarted; please review the current request');
      }
      const built = backendOf(d.meta.backend).buildAnswer(latestPending, latestStale, answer, d.state, requestId);
      if ('error' in built) throw new DriveError(400, built.error);
      const response = built.response;
      if (answer.behavior === 'deny' && answer.cancel === true) {
        this.bumpInterruptEpoch(id);
        this.emit('turn-interrupted', id);
      }
      await this.command(d, { op: 'answer', by, requestId, response }, info);
      const logged = await this.untilLogged(d, () => d.state.answered.has(requestId));
      const confirmed = logged && d.state.matchedAnswers.has(requestId);
      // Persist an explicit human-approved mode transition (e.g. approving a Plan card into
      // Accept edits / Auto / Ask, never Super) directly into host-authorized settings so `adopt()`
      // never needs to trust unsolicited provider-reported escalations.
      if (confirmed && !d.meta.reviewOf && answer.behavior === 'allow') {
        if (latestPending?.kind === 'plan') {
          const nextMode: PermissionMode =
            answer.mode && PLAN_APPROVAL_MODES.includes(answer.mode as (typeof PLAN_APPROVAL_MODES)[number])
              ? answer.mode
              : 'default';
          await this.saveSettings(d, { permissionMode: nextMode });
        } else if (latestPending?.kind === 'permission' && answer.remember) {
          const perms = (response as { updatedPermissions?: unknown[] } | undefined)?.updatedPermissions;
          const setModeEntry = Array.isArray(perms)
            ? (perms.find((u: any) => u?.type === 'setMode' && typeof u.mode === 'string') as { mode?: string } | undefined)
            : undefined;
          if (setModeEntry?.mode && PLAN_APPROVAL_MODES.includes(setModeEntry.mode as (typeof PLAN_APPROVAL_MODES)[number])) {
            await this.saveSettings(d, { permissionMode: setModeEntry.mode as PermissionMode });
          }
        }
      }
      return { confirmed };
    } finally {
      d.answering.delete(requestId);
    }
  }

  /** The host's answer to one of Superspace's tool calls; dropped when the runner is gone (the call ended with it). */
  async toolResult(id: string, callId: string, answer: ToolAnswer, beforeWrite?: () => void): Promise<void> {
    const d = this.need(id);
    await this.command(d, { op: 'tool_result', id: callId, answer }, undefined, beforeWrite).catch(() => {});
  }

  /** Whether one of Superspace's tool calls is still waiting for its answer (not given up on, its runner still there). */
  toolCallWaiting(id: string, callId: string): boolean {
    return !!this.sessions.get(id)?.state.toolCalls.has(callId);
  }

  /** When the session's latest turn ended (ms) and what it said then, and when Oskar last wrote to or answered it. */
  lastTurn(id: string): { at?: number; reply?: string; oskarAt?: number; interrupted?: boolean } {
    const s = this.sessions.get(id)?.state;
    return {
      at: s?.lastTurnAt,
      reply: s?.reply,
      oskarAt: s?.oskarAt,
      ...(s?.lastTurnInterrupted ? { interrupted: true } : {}),
    };
  }

  /** Whether a message sent with this client id has been read: echoed back, kept as not read, or still waiting. */
  delivery(id: string, clientId: string): 'read' | 'unread' | 'lost' | 'unknown' {
    const s = this.sessions.get(id)?.state;
    if (!s || !s.sent.has(clientId)) return 'unknown';
    if ([...s.unconfirmed.values()].some((m) => m.cid === clientId)) return 'unread';
    if (s.lost?.some((m) => m.cid === clientId)) return 'lost';
    return 'read';
  }

  /** Monotonic per-session interruption counter incremented synchronously on interrupt/stop/cancel. */
  interruptEpoch(id: string): number {
    return this.interruptEpochs.get(id) ?? 0;
  }

  /** True when the session's live StreamState currently records an interrupted turn. */
  isTurnInterrupted(id: string): boolean {
    return Boolean(this.sessions.get(id)?.state.interrupted);
  }

  private bumpInterruptEpoch(id: string): void {
    this.interruptEpochs.set(id, (this.interruptEpochs.get(id) ?? 0) + 1);
  }

  async interrupt(id: string, by?: string): Promise<void> {
    const d = this.need(id);
    this.bumpInterruptEpoch(id);
    this.cancelHostApprovals(id, 'interrupted');
    this.emit('turn-interrupted', id);
    await this.command(d, { op: 'control', by, requestId: `interrupt-${randomUUID()}`, request: { subtype: 'interrupt' } });
  }

  /** True while a stop (human or agent-initiated) is in flight on `id` before confirmed exit. */
  isStopping(id: string): boolean {
    return (this.stopping.get(id) ?? 0) > 0;
  }

  private enterStopping(id: string): void {
    this.stopping.set(id, (this.stopping.get(id) ?? 0) + 1);
  }

  private leaveStoppingOnPreWriteFailure(id: string): void {
    const next = (this.stopping.get(id) ?? 0) - 1;
    if (next <= 0) this.stopping.delete(id);
    else this.stopping.set(id, next);
  }

  /** Ends the session's process: closes its input, then SIGTERM, then SIGKILL. Returns true when confirmed exited. */
  async stop(
    id: string,
    by?: string,
    opts?: {
      assertBeforeWrite?: () => void;
      strict?: boolean;
      expectedPid?: number;
      onDispatching?: (pid?: number) => void;
      onDispatched?: () => void;
    },
  ): Promise<boolean> {
    const d = this.need(id);
    // Establish the stopping barrier IMMEDIATELY before awaiting serialization or socket write so
    // autonomous continuations and blind audits cannot slip through while stop is in flight!
    this.bumpInterruptEpoch(id);
    this.enterStopping(id);
    let enteredBarrier = true;
    const rollbackBarrier = () => {
      if (!enteredBarrier) return;
      enteredBarrier = false;
      this.leaveStoppingOnPreWriteFailure(id);
    };
    return this.serializeSessionOp(d, async () => {
      let dispatchStarted = false;
      try {
        opts?.assertBeforeWrite?.();
        const initialState = await this.runnerState(d.dir);
        if (initialState === 'indeterminate') {
          rollbackBarrier();
          if (opts?.strict) throw new DriveError(503, 'Could not verify runner state.', { beforeWrite: true });
          return false;
        }
        if (initialState === 'absent' || 'dead' in initialState) {
          await this.catchUp(d).catch(() => {});
          opts?.assertBeforeWrite?.();
          opts?.onDispatched?.();
          await this.finalizeDeadRunnerExit(d);
          this.stopping.delete(id);
          enteredBarrier = false;
          this.cancelHostApprovals(id, 'session_stopped');
          this.emit('session-stopped', id);
          return true;
        }
        if (opts?.expectedPid !== undefined && initialState.alive.pid !== opts.expectedPid) {
          rollbackBarrier();
          throw new DriveError(409, 'Runner incarnation changed before stop dispatch.', { beforeWrite: true });
        }
        opts?.assertBeforeWrite?.();
        let authFailed = false;
        const beforeWrite = () => {
          if (opts?.assertBeforeWrite) {
            try {
              opts.assertBeforeWrite();
            } catch (err) {
              authFailed = true;
              throw err;
            }
          }
          // Durably mark 'dispatching' (+ runner PID) strictly AFTER final authorization passes and BEFORE a single byte hits the socket!
          opts?.onDispatching?.(initialState.alive.pid);
          dispatchStarted = true;
        };
        if (opts?.strict) {
          try {
            await this.command(d, { op: 'stop' }, initialState.alive, beforeWrite);
          } catch (err) {
            // Never conflate an authorization/cancellation failure with a transport race!
            if (authFailed) {
              rollbackBarrier();
              throw err;
            }
            // Race: only treat as confirmed stopped if runner metadata proves absence/death (never indeterminate).
            if (err instanceof DriveError && err.status === 409) {
              const postErrState = await this.runnerState(d.dir);
              if (postErrState === 'absent' || (typeof postErrState === 'object' && 'dead' in postErrState)) {
                await this.catchUp(d).catch(() => {});
                opts?.assertBeforeWrite?.();
                opts?.onDispatched?.();
                await this.finalizeDeadRunnerExit(d);
                this.stopping.delete(id);
                enteredBarrier = false;
                this.emit('session-stopped', id);
                return true;
              }
            }
            if (err instanceof DriveError && err.beforeWrite === true) {
              rollbackBarrier();
            }
            throw err;
          }
          // Durably record dispatched stop BEFORE exit polling so a crash during shutdown never loses the stop marker!
          opts?.onDispatched?.();
          // Only emit interruption and record stop action AFTER final authorization & socket dispatch succeed!
          this.cancelHostApprovals(id, 'session_stopped');
          this.emit('session-stopped', id);
          this.emit('turn-interrupted', id);
          await this.note(d, by, { stop: true }).catch(() => {});
          for (let i = 0; i < 70; i++) {
            const st = await this.runnerState(d.dir);
            if (st === 'absent' || (typeof st === 'object' && 'dead' in st)) {
              await this.catchUp(d).catch(() => {});
              await this.finalizeDeadRunnerExit(d);
              this.stopping.delete(id);
              enteredBarrier = false;
              return true;
            }
            await new Promise((r) => setTimeout(r, 50));
          }
          return false;
        }
        let dispatched = false;
        try {
          await this.command(d, { op: 'stop' }, initialState.alive, beforeWrite);
          dispatched = true;
        } catch (err) {
          if (authFailed) {
            rollbackBarrier();
            throw err;
          }
          if (err instanceof DriveError && err.beforeWrite === true) {
            rollbackBarrier();
          } else {
            // Uncertain post-write socket error: keep stopping barrier active and emit session-stopped!
            dispatched = true;
          }
        }
        if (dispatched) {
          opts?.onDispatched?.();
          this.cancelHostApprovals(id, 'session_stopped');
          this.emit('session-stopped', id);
          this.emit('turn-interrupted', id);
          await this.note(d, by, { stop: true }).catch(() => {});
        }
        const finalState = await this.runnerState(d.dir);
        const exited = finalState === 'absent' || (typeof finalState === 'object' && 'dead' in finalState);
        if (exited) {
          await this.finalizeDeadRunnerExit(d);
          this.stopping.delete(id);
          enteredBarrier = false;
        }
        return exited;
      } catch (err) {
        if (!dispatchStarted || (err instanceof DriveError && err.beforeWrite === true)) {
          rollbackBarrier();
        }
        throw err;
      }
    });
  }

  /** Renames a session Superspace drives; only Superspace's list shows the name. */
  async rename(id: string, title: string, by?: string): Promise<void> {
    const d = this.need(id);
    await this.note(d, by, { title });
    await this.saveMeta(d, { ...d.meta, title });
  }

  /**
   * Records which device changed a session, for changes the runner log doesn't carry
   * (settings, stopping). Messages and answers are recorded in the runner log itself.
   */
  private async note(d: Driven, by: string | undefined, change: Record<string, unknown>): Promise<void> {
    // undefined (e.g. effort back to the default) is kept as null.
    await appendFile(join(d.dir, 'actions.jsonl'), JSON.stringify({ t: Date.now(), by: by ?? 'unknown', ...change }, (_k, v) => (v === undefined ? null : v)) + '\n');
  }

  private need(id: string): Driven {
    const d = this.sessions.get(id);
    if (!d) throw new DriveError(404, 'Superspace did not start this session', { beforeWrite: true });
    return d;
  }

  /** Refuses unless the chosen backend (and Claude profile, if any) is logged in on Oskar's subscription. */
  private async requireAuth(backendId: BackendId, name: string | undefined): Promise<Profile | undefined> {
    switch (backendId) {
      case 'codex': {
        const profile = this.profile(name, 'codex');
        if (name && !profile) throw new DriveError(412, `There’s no Codex profile called “${name}” any more`, { beforeWrite: true });
        const auth = this.codexAuth ? await this.codexAuth(profile) : { ok: false, reason: 'Codex auth checker not configured' };
        if (!auth.ok) {
          oplog('login-refused', { backend: 'codex', ...(name ? { profile: name } : {}), reason: auth.reason });
          throw new DriveError(412, name ? `${name}: ${auth.reason ?? 'not logged in with ChatGPT'}` : (auth.reason ?? 'Codex is not logged in with ChatGPT'), { beforeWrite: true });
        }
        return profile;
      }
      case 'antigravity': {
        const auth = this.agyAuth ? await this.agyAuth() : { ok: false, reason: 'Antigravity auth checker not configured' };
        if (!auth.ok) {
          oplog('login-refused', { backend: 'antigravity', reason: auth.reason });
          throw new DriveError(412, auth.reason ?? 'Antigravity is not signed in with Google', { beforeWrite: true });
        }
        return undefined;
      }
      case 'claude': {
        const profile = this.profile(name);
        if (name && !profile) throw new DriveError(412, `There’s no Claude profile called “${name}” any more`, { beforeWrite: true });
        const auth = await this.auth(profile);
        if (!auth.ok) {
          oplog('login-refused', { profile: name ?? 'main', reason: auth.reason });
          throw new DriveError(412, name ? `${name}: ${auth.reason ?? 'not logged in with claude.ai'}` : (auth.reason ?? 'Claude Code is not logged in with claude.ai'), { beforeWrite: true });
        }
        return profile;
      }
      default: {
        const exhaustive: never = backendId;
        throw new DriveError(400, `Unknown agent backend: ${String(exhaustive)}`, { beforeWrite: true });
      }
    }
  }

  /**
   * How to (re)start a session's process: resume its transcript, or, if it never got one
   * (ended before its first message), start it the way it was first started.
   */
  private firstMode(meta: DrivenMeta): LaunchMode {
    return meta.forkOf ? { kind: 'fork', from: meta.forkPath ?? meta.forkOf } : { kind: 'new' };
  }

  /**
   * Starts the session's runner if it isn't running. One start at a time: the check and the
   * start are one step, so two messages arriving together can't both start one.
   */
  /**
   * Builds a synchronous pre-write check combining `opts.assertBeforeWrite` and effective
   * `opts.assertTargetMode`. A non-Claude runner's launch-time mode only widens effective
   * privileges when it belongs to a broader sandbox launch class (`needsRunnerReplacement`),
   * so valid same-class downgrades (e.g. Codex `auto` -> `default`) take effect cleanly.
   */
  private async buildPreWriteCheck(d: Driven, opts?: SendOptions): Promise<() => void> {
    if (!opts?.assertTargetMode && !opts?.assertBeforeWrite) return () => {};
    const launched = opts.assertTargetMode ? await this.launchedPermissionMode(d) : undefined;
    return () => {
      opts.assertBeforeWrite?.();
      if (opts.assertTargetMode && launched) {
        const authMode: PermissionMode = d.meta.settings?.permissionMode ?? 'default';
        const launchWidens =
          (d.meta.backend ?? 'claude') !== 'claude' &&
          needsRunnerReplacement(d.meta.backend, launched, authMode) &&
          permissionModeRank(launched) > permissionModeRank(authMode);
        const effective: PermissionMode = launchWidens ? launched : authMode;
        opts.assertTargetMode(effective);
      }
    };
  }

  private ensureRunning(d: Driven, assertBeforeSpawn?: () => void): Promise<void> {
    // Being tidied or deleted right now: "try again" (the outbox does), never a start in the middle of it.
    if (d.maintaining) return Promise.reject(new DriveError(503, 'Superspace is tidying this session; try again in a moment', { beforeWrite: true }));
    d.launching ??= (async () => {
      try {
        if (await this.runnerUp(d)) return;
        const backendId = d.meta.backend ?? 'claude';
        await this.requireAuth(backendId, d.meta.profile);
        let mode: LaunchMode;
        if (backendId === 'codex') {
          mode = d.meta.codexThread ? { kind: 'resume' } : this.firstMode(d.meta);
        } else if (backendId === 'antigravity') {
          mode = d.meta.acpSession ? { kind: 'resume' } : this.firstMode(d.meta);
        } else {
          // A Superspace session is its own to resume (no fork needed).
          const expected = this.transcriptPath(d.meta);
          mode = existsSync(expected) ? { kind: 'resume' } : this.firstMode(d.meta);
          // Its conversation is somewhere other than its profile's folder: starting it over would
          // drop what it said since, so it waits for Oskar instead.
          const found = existsSync(expected) ? undefined : await this.findTranscript(d.meta.id);
          if (mode.kind !== 'resume' && found && found !== expected) throw new DriveError(409, `This session’s conversation is in ${found}, not in its profile’s folder, so Superspace won’t start it over`, { beforeWrite: true });
          // A copy that never got going forks its original again: same rules as the first time.
          if (mode.kind === 'fork' && d.meta.forkOf) await this.checkFork(d.meta);
        }
        await this.launch(d.dir, d.meta, mode, undefined, assertBeforeSpawn);
        d.outdated = undefined;
        d.protocolVerified = true;
        this.stopping.delete(d.meta.id);
        this.watch(d);
      } finally {
        d.launching = undefined;
      }
    })();
    return d.launching;
  }

  private async launch(
    dir: string,
    meta: DrivenMeta,
    mode: LaunchMode,
    spawned?: { pid?: number },
    assertBeforeSpawn?: () => void,
  ): Promise<void> {
    // Only a start before the worktree exists makes one; later starts run inside it.
    const makeWorktree = mode.kind === 'new' && !!meta.worktree && meta.cwd === meta.origin;
    const backend = backendOf(meta.backend);
    const configDir = meta.profile ? this.profile(meta.profile, backend.id)?.dir : undefined;
    if (meta.profile && !configDir) {
      const label = backend.id === 'claude' ? 'Claude' : backend.label;
      throw new DriveError(412, `There’s no ${label} profile called “${meta.profile}” any more`);
    }
    const readOnlyDirs = meta.reviewOf ? await resolveReviewReadOnlyDirs(meta.cwd) : undefined;
    // The deny rules (this.guard / guardedPaths) go on every launch, whichever backend runs it.
    const launch: Launch = {
      bin: this.bins[backend.id],
      options: backend.launchOptions(meta.id, mode, meta.settings, makeWorktree, this.guard, {
        guardedPaths: this.guardedPaths,
        guardedFiles: this.guardedFiles,
        threadId: backend.id === 'codex' ? meta.codexThread : backend.id === 'antigravity' ? meta.acpSession : undefined,
        ...(meta.reviewOf ? { review: true, readOnlyDirs } : {}),
      }),
      cwd: meta.cwd,
      ...(configDir ? { configDir } : {}),
      backend: backend.id,
    };
    await writeFile(join(dir, 'launch.json'), JSON.stringify(launch, null, 2));
    // Re-check caller pre-spawn invariants synchronously right before process launch so no
    // concurrent source turn or permission downgrade can slip through the async prep window.
    assertBeforeSpawn?.();
    // A stable node path (not the versioned one this host runs on), so Homebrew upgrades and cleanups don't strand runners.
    const node = stableNode();
    const wtPortEnv = worktreePortEnvForSession(meta);
    // Align Main Codex CODEX_HOME / CODEX_SQLITE_HOME between checkCodexAuth and the detached runner
    // (childEnv scrubs CODEX_*; codexEnv keeps CODEX_HOME and CODEX_SQLITE_HOME while scrubbing keys).
    const baseRunnerEnv = backend.id === 'codex' ? codexEnv(process.env) : childEnv();
    const runnerEnv = wtPortEnv ? { ...baseRunnerEnv, ...wtPortEnv } : baseRunnerEnv;
    const child = spawn(node, [RUNNER, dir], { cwd: dir, env: runnerEnv, detached: true, stdio: 'ignore' });
    if (spawned) spawned.pid = child.pid;
    // A missing binary is reported as an error event; without a listener it would crash the host.
    let failed: Error | undefined;
    let exited = false;
    child.once('error', (err) => (failed = err));
    child.once('exit', () => (exited = true));
    child.unref();
    // Wait for the runner's socket.
    for (let i = 0; i < 100; i++) {
      if (failed) {
        oplog('runner-start-failed', { session: meta.id, reason: errorCode(failed) });
        throw new DriveError(500, `Could not start the session runner with ${node}: ${failed.message}`, { beforeWrite: true });
      }
      if (await this.runnerInfo(dir)) return;
      if (exited) break;
      await new Promise((r) => setTimeout(r, 50));
    }
    // Establish termination of the ENTIRE detached process group (leader + any descendants)
    // before throwing, even if the leader exited first while a child remained alive.
    if (child.pid && (isAlive(child.pid) || isProcessGroupAlive(child.pid))) {
      try { process.kill(-child.pid, 'SIGTERM'); } catch {}
      try { process.kill(child.pid, 'SIGTERM'); } catch {}
      for (let i = 0; i < 20 && (isAlive(child.pid) || isProcessGroupAlive(child.pid)); i++) {
        await new Promise((r) => setTimeout(r, 50));
      }
      if (isAlive(child.pid) || isProcessGroupAlive(child.pid)) {
        try { process.kill(-child.pid, 'SIGKILL'); } catch {}
        try { process.kill(child.pid, 'SIGKILL'); } catch {}
        for (let i = 0; i < 10 && (isAlive(child.pid) || isProcessGroupAlive(child.pid)); i++) {
          await new Promise((r) => setTimeout(r, 50));
        }
      }
    }
    oplog('runner-start-failed', { session: meta.id, reason: exited ? 'exited before socket' : 'no socket after 5 s' });
    throw new DriveError(500, 'The session runner did not start', { beforeWrite: true });
  }

  private async runnerState(dir: string): Promise<'absent' | { dead: true; protocol?: number } | 'indeterminate' | { alive: RunnerInfo }> {
    let raw: string;
    try {
      raw = await readFile(join(dir, 'runner.json'), 'utf8');
    } catch (err) {
      return (err as NodeJS.ErrnoException)?.code === 'ENOENT' ? 'absent' : 'indeterminate';
    }
    try {
      const info: RunnerInfo = JSON.parse(raw);
      if (typeof info?.pid !== 'number' || !Number.isInteger(info.pid) || info.pid <= 0) return 'indeterminate';
      return isAlive(info.pid) ? { alive: info } : { dead: true, protocol: info.protocol };
    } catch {
      return 'indeterminate';
    }
  }

  private async runnerInfo(dir: string): Promise<RunnerInfo | undefined> {
    const st = await this.runnerState(dir);
    return typeof st === 'object' && 'alive' in st ? st.alive : undefined;
  }

  private async runnerUp(d: Driven): Promise<boolean> {
    const st = await this.runnerState(d.dir);
    if (st === 'indeterminate') {
      d.protocolVerified = false;
      return false;
    }
    if (typeof st === 'object' && 'dead' in st) {
      const outdated = st.protocol !== RUNNER_PROTOCOL;
      d.protocolVerified = !outdated;
      if (outdated !== !!d.outdated) {
        d.outdated = outdated || undefined;
        this.scheduleEmit(d);
      }
      return false;
    }
    const info = typeof st === 'object' && 'alive' in st ? st.alive : undefined;
    const outdated = !!info && info.protocol !== RUNNER_PROTOCOL;
    d.protocolVerified = !outdated;
    if (outdated !== !!d.outdated) {
      d.outdated = outdated || undefined;
      this.scheduleEmit(d);
    }
    return !!info;
  }

  /** Reads the immutable permissionMode recorded in `launch.json` for the currently running runner. */
  private async launchedPermissionMode(d: Driven): Promise<PermissionMode> {
    if (d.meta.reviewOf) return 'plan';
    try {
      const launch = JSON.parse(await readFile(join(d.dir, 'launch.json'), 'utf8')) as { options?: { permissionMode?: unknown } };
      const raw = launch?.options?.permissionMode;
      if (typeof raw === 'string' && PERMISSION_MODES.includes(raw as PermissionMode)) return raw as PermissionMode;
    } catch {
      // Missing/unreadable launch.json: fall back to host-saved settings.
    }
    return d.meta.settings?.permissionMode ?? 'default';
  }

  private async command(
    d: Driven,
    cmd: { op: string; [key: string]: unknown },
    pinnedInfo?: RunnerInfo,
    beforeWrite?: (info: RunnerInfo) => void,
    onWritten?: () => void,
  ): Promise<void> {
    const info = pinnedInfo ?? (await this.runnerInfo(d.dir));
    if (!info) throw new DriveError(409, 'The session is not running', { beforeWrite: true });
    // An older runner may read commands differently: never drive it, only let it be stopped
    // (a command every version has). The next message then starts a current one.
    if (info.protocol !== RUNNER_PROTOCOL && cmd.op !== 'stop') {
      throw new DriveError(409, 'This session still runs on an older Superspace runner. End it, then send a message to continue.', { beforeWrite: true });
    }
    await new Promise<void>((resolve, reject) => {
      let rejected = false;
      let wroteBytes = false;
      // A runner from before keys ignores the extra field; a current one refuses commands without it.
      const sock = connect(info.socket, () => {
        try {
          // Final synchronous authority/incarnation check immediately before writing bytes to the socket.
          beforeWrite?.(info);
        } catch (err) {
          rejected = true;
          sock.destroy();
          reject(err);
          return;
        }
        wroteBytes = true;
        sock.end(JSON.stringify({ ...cmd, key: info.key }) + '\n');
        onWritten?.();
      });
      sock.on('close', (hadError) => !hadError && !rejected && resolve());
      sock.on('error', (err: NodeJS.ErrnoException) => {
        if (rejected) return;
        if (wroteBytes) {
          // Socket failed AFTER bytes were written (e.g., ECONNRESET): delivery is uncertain, NEVER treat as proven pre-write!
          reject(new DriveError(502, `Connection reset after sending command: ${err.message}`, { beforeWrite: false }));
          return;
        }
        // A dead runner (or a reused pid) leaves a socket nobody listens on before any write.
        if (NOT_RUNNING.has(err.code ?? '')) reject(new DriveError(409, 'The session is not running', { beforeWrite: true }));
        else reject(new DriveError(502, `Could not reach the session: ${err.message}`, { beforeWrite: true }));
      });
    });
  }

  /** Waits briefly for the runner to log what was just sent; returns whether confirmation was observed. */
  private async untilLogged(d: Driven, done: () => boolean): Promise<boolean> {
    for (let i = 0; i < 40 && !done(); i++) {
      await new Promise((r) => setTimeout(r, 25));
      await this.catchUp(d);
    }
    return done();
  }

  private async attach(meta: DrivenMeta): Promise<void> {
    if (this.sessions.has(meta.id)) return;
    const dir = join(this.sessionsDir, meta.id);
    const initState = backendOf(meta.backend).initialState();
    if (meta.reviewOf) initState.review = true;
    const d: Driven = { meta, dir, state: initState, offset: 0, answering: new Set(), sending: new Map(), activeSends: 0, ticks: 0, configuring: 0, toolsSeen: new Set() };
    this.sessions.set(meta.id, d);
    // Fail-closed protocol verification BEFORE catchUp emits any replayed tool calls:
    // indeterminate or mismatched (alive OR dead!) runner.json must NOT dispatch live or expired tool calls.
    const initialRunner = await this.runnerState(dir);
    if (initialRunner === 'indeterminate') {
      d.protocolVerified = false;
    } else if (typeof initialRunner === 'object' && 'alive' in initialRunner) {
      const outdated = initialRunner.alive.protocol !== RUNNER_PROTOCOL;
      d.outdated = outdated || undefined;
      d.protocolVerified = !outdated;
    } else if (typeof initialRunner === 'object' && 'dead' in initialRunner) {
      const outdated = initialRunner.protocol !== RUNNER_PROTOCOL;
      d.outdated = outdated || undefined;
      d.protocolVerified = !outdated;
    } else {
      d.protocolVerified = true;
    }
    // The previous log first (kept after a rotation): a message sent there and never read
    // must still count after a restart.
    await this.readFrom(d, join(dir, 'stream.1.jsonl'), 0);
    await this.catchUp(d);
    await this.checkRunner(d);
    if (d.state.phase !== 'exited') this.watch(d);
    // From here on, what changes is news for the host log (replaying the past isn't).
    d.noted = { phase: d.state.phase, error: d.state.error };
    // Reconcile persisted turn-brief drafts against the replayed runner state after host restart.
    this.emit('session-reconciled', d.meta.id, {
      phase: d.state.phase,
      error: d.state.error,
      pendingCount: d.state.pending.length,
      lastTurnAt: d.state.lastTurnAt,
      turnStartedAt: d.state.turnStartedAt,
      lastTurnStartedAt: d.state.lastTurnStartedAt,
      reply: d.state.reply,
      interrupted: d.state.lastTurnInterrupted === true,
    });
    // If a live detached runner completed a turn while the host was offline/restarting, capture
    // its checkpoint (deduplicated if unchanged) and release any waiting checkpoint barrier.
    const awaitingClaudeWorktree = !!(d.meta.backend === 'claude' && d.meta.worktree && d.meta.origin && d.meta.cwd === d.meta.origin);
    if (d.state.phase === 'idle' && d.state.lastTurnAt && !awaitingClaudeWorktree) {
      this.enqueueTurnCheckpoint(d);
    }
  }

  /** Writes a session's ending and newly needing Oskar to the host log, without its content. */
  private noteChanges(d: Driven): void {
    const was = d.noted;
    if (!was) return;
    const { phase, error, lastExit, limit, lost } = d.state;
    if (error && error !== was.error) {
      const reason = limit ? 'usage limit' : error === 'Could not start claude' || error.startsWith('Claude refused to start') ? 'could not start claude' : error.startsWith('Claude stopped unexpectedly') ? 'stopped unexpectedly' : lost?.length ? 'messages not read' : 'turn failed';
      oplog('session-needs-you', { session: d.meta.id, reason, resetsAt: limit?.resetsAt });
    }
    if (phase === 'exited' && was.phase !== 'exited') {
      oplog('session-exited', { session: d.meta.id, code: lastExit?.code, signal: lastExit?.signal, asked: lastExit?.requested });
    }
    d.noted = { phase, error };
  }

  /** Finalizes an unlogged dead/absent runner via the normal exit reducer so pending calls expire and unread inputs become lost. */
  private async finalizeDeadRunnerExit(d: Driven): Promise<void> {
    if (d.state.phase === 'exited' || d.launching) return;
    const exit = { t: Date.now(), dir: 'exit', code: null, signal: 'lost' } as const;
    try {
      await appendFile(join(d.dir, 'stream.jsonl'), `\n${JSON.stringify(exit)}\n`);
      await this.catchUp(d);
    } catch {
      // Not written: apply directly to state so pending tool calls expire and unread inputs become lost.
    }
    if ((d.state.phase as string) !== 'exited') {
      this.applyLogLine(d, backendOf(d.meta.backend), exit);
      this.emitToolCalls(d);
    }
    this.cancelHostApprovals(d.meta.id, 'session_exited');
    this.scheduleEmit(d);
  }

  /** A runner that died without logging its exit (crash, reboot, kill) leaves an exited session. */
  private async checkRunner(d: Driven): Promise<void> {
    if (d.state.phase === 'exited' || d.launching) return;
    const st = await this.runnerState(d.dir);
    if (st === 'indeterminate') {
      d.protocolVerified = false;
      return;
    }
    if (typeof st === 'object' && 'alive' in st) {
      const outdated = st.alive.protocol !== RUNNER_PROTOCOL;
      d.protocolVerified = !outdated;
      if (outdated !== !!d.outdated) {
        d.outdated = outdated || undefined;
        this.scheduleEmit(d);
      }
      if (!outdated) this.emitToolCalls(d);
      return;
    }
    if (typeof st === 'object' && 'dead' in st) {
      const outdated = st.protocol !== RUNNER_PROTOCOL;
      d.protocolVerified = !outdated;
      if (outdated !== !!d.outdated) {
        d.outdated = outdated || undefined;
        this.scheduleEmit(d);
      }
    } else {
      d.protocolVerified = true;
    }
    await this.catchUp(d); // The exit may just not have been read yet.
    const phase: string = d.state.phase;
    // A message may have started it again meanwhile: then it isn't lost.
    if (phase === 'exited' || d.launching) return;
    await this.finalizeDeadRunnerExit(d);
    // Found ended at a restart (a crash, a reboot): the only time this is news. Later it's noteChanges'.
    if (!d.noted) oplog('session-exited', { session: d.meta.id, signal: 'lost', foundAtStart: true });
  }

  private watch(d: Driven): void {
    if (d.timer) return;
    try {
      d.watcher = watch(d.dir, () => void this.catchUp(d));
    } catch {
      // The interval below still picks changes up.
    }
    d.timer = setInterval(() => {
      void this.catchUp(d).then(async () => {
        // Every few seconds, make sure the runner is still there.
        if (++d.ticks % 4 === 0) await this.checkRunner(d);
        // An ended session needs no polling until it is started again.
        if (d.state.phase === 'exited' && !d.launching) this.unwatch(d);
      });
    }, 500);
    d.timer.unref();
  }

  private unwatch(d: Driven): void {
    d.watcher?.close();
    d.watcher = undefined;
    clearInterval(d.timer);
    d.timer = undefined;
  }

  private catching = new WeakMap<Driven, Promise<void>>();

  /** Applies log lines written since the last read. */
  private catchUp(d: Driven): Promise<void> {
    const prev = this.catching.get(d) ?? Promise.resolve();
    const next = prev.then(() => this.readLog(d)).catch(() => {});
    this.catching.set(d, next);
    return next;
  }

  private async readLog(d: Driven): Promise<void> {
    let fh;
    try {
      fh = await open(join(d.dir, 'stream.jsonl'), 'r');
    } catch {
      return;
    }
    try {
      const { size } = await fh.stat();
      if (size < d.offset) {
        // The runner started a fresh log after a finished turn: finish the old one first.
        await this.readFrom(d, join(d.dir, 'stream.1.jsonl'), d.offset);
        d.offset = 0;
      }
      if (size === d.offset) return;
      const buf = Buffer.alloc(size - d.offset);
      await fh.read(buf, 0, buf.length, d.offset);
      const end = buf.lastIndexOf(0x0a);
      if (end < 0) return;
      const backend = backendOf(d.meta.backend);
      for (const line of buf.toString('utf8', 0, end).split('\n')) {
        if (!line) continue;
        try {
          const parsed = JSON.parse(line);
          this.applyLogLine(d, backend, parsed);
        } catch {
          // Skip a corrupt line.
        }
      }
      d.offset += end + 1;
    } finally {
      await fh.close();
    }
    await this.adopt(d);
    this.emitToolCalls(d);
    this.scheduleEmit(d);
    if (d.pendingRunnerReplace && d.configuring === 0 && d.state.phase === 'idle' && !this.isBusyForReplace(d)) {
      d.pendingRunnerReplace = false;
      void this.serializeSessionOp(d, () => this.replaceRunnerIfStale(d)).catch(() => {});
    }
  }

  /** Hands each newly logged (or startup-expired) Superspace tool call to listeners, once. */
  private emitToolCalls(d: Driven): void {
    // Fail-closed: permanently quarantine legacy/unverified calls in BOTH toolsSeen and expiredToolsSeen
    // so they can never resurface as live OR expired calls after a later verification/relaunch!
    if (d.outdated || d.protocolVerified === false) {
      d.expiredToolsSeen ??= new Set();
      if (d.expiredToolCalls?.length) {
        for (const exp of d.expiredToolCalls.splice(0)) d.expiredToolsSeen.add(exp.id);
      }
      for (const call of d.state.toolCalls.values()) {
        d.toolsSeen.add(call.id);
        d.expiredToolsSeen.add(call.id);
      }
      return;
    }
    if (d.expiredToolCalls?.length) {
      d.expiredToolsSeen ??= new Set();
      for (const exp of d.expiredToolCalls.splice(0)) {
        if (d.expiredToolsSeen.has(exp.id)) continue;
        d.expiredToolsSeen.add(exp.id);
        this.emit('tool-expired', d.meta.id, exp);
      }
    }
    for (const id of d.toolsSeen) if (!d.state.toolCalls.has(id)) d.toolsSeen.delete(id);
    for (const call of d.state.toolCalls.values()) {
      if (d.toolsSeen.has(call.id)) continue;
      d.toolsSeen.add(call.id);
      this.emit('tool-call', d.meta.id, call);
    }
  }

  /**
   * Keeps what Claude Code reports that a restart needs: the worktree it made (where the
   * transcript lives and the session resumes) and a mode it switched to (e.g. after a plan).
   */
  private async adopt(d: Driven): Promise<void> {
    const { cwd, permissionMode, codexThread, acpSession } = d.state;
    let meta = d.meta;
    // The worktree is where the transcript lives, even if its process has already ended.
    // (Claude Code makes it under the repository's root, which may be above the folder chosen.)
    if (meta.worktree && meta.origin && cwd && cwd !== meta.cwd && cwd.includes('/.claude/worktrees/')) meta = { ...meta, cwd };
    // Persist Codex's assigned thread id and Antigravity's ACP session id so restarts resume them.
    if (codexThread && codexThread !== meta.codexThread) meta = { ...meta, codexThread };
    if (acpSession && acpSession !== meta.acpSession) meta = { ...meta, acpSession };
    // Host-authorized mode vs provider-observed mode:
    // - Review sessions stay immutably locked to 'plan' regardless of provider reports.
    // - A provider-reported mode (e.g., entering Plan mode) may downgrade meta while running,
    //   but MUST NEVER silently escalate host authorization upward (e.g. to Auto or Super).
    if (meta.reviewOf) {
      if (meta.settings?.permissionMode !== 'plan') meta = { ...meta, settings: { ...meta.settings, permissionMode: 'plan' } };
    } else {
      const authorized: PermissionMode = meta.settings?.permissionMode ?? 'default';
      const reported = d.state.phase === 'exited' ? undefined : PERMISSION_MODES.find((m) => m === permissionMode);
      if (reported && reported !== authorized && permissionModeRank(reported) < permissionModeRank(authorized)) {
        meta = { ...meta, settings: { ...meta.settings, permissionMode: reported } };
      }
    }
    if (meta === d.meta) return;
    const moved = meta.cwd !== d.meta.cwd;
    await this.saveMeta(d, meta);
    if (moved) {
      if (!d.baselineChecked && meta.cwd && existsSync(meta.cwd)) {
        d.baselineChecked = true;
        const prev = d.pendingCheckpoints ?? Promise.resolve();
        const next = prev.then(() => captureBaselineIfEmpty(meta.cwd, d.meta.id).then(() => {}, () => {}));
        d.pendingCheckpoints = next;
        void next.finally(() => {
          if (d.pendingCheckpoints === next) d.pendingCheckpoints = undefined;
        });
      }
      this.emit('sessions');
    }
  }

  /** Reduces one log record and emits synchronous turn lifecycle & checkpoint hooks across both active and rotated logs. */
  private applyLogLine(d: Driven, backend: ReturnType<typeof backendOf>, parsed: LogLine): void {
    const prevPhase = d.state.phase;
    const prevTurnStartedAt = d.state.turnStartedAt;
    const prevPendingSize = d.state.pending.length;
    const prevToolCalls = d.state.toolCalls.size > 0 ? new Map(d.state.toolCalls) : undefined;
    if (
      parsed.dir === 'meta' &&
      parsed.msg?.type === TOOL_DONE &&
      parsed.msg?.expired === true &&
      typeof parsed.msg?.id === 'string'
    ) {
      const expiredCall = d.state.toolCalls.get(parsed.msg.id);
      if (expiredCall) {
        d.expiredToolCalls ??= [];
        d.expiredToolCalls.push(expiredCall);
      }
    }
    if (
      parsed.dir === 'meta' &&
      parsed.msg?.type === TOOL_DONE &&
      typeof parsed.msg?.id === 'string'
    ) {
      this.cancelHostApprovalsByToolUse(d.meta.id, parsed.msg.id, 'tool_call_ended');
    }
    backend.reduce(d.state, parsed);
    if (d.state.phase === 'exited') {
      this.stopping.delete(d.meta.id);
      this.cancelHostApprovals(d.meta.id, 'session_exited');
    }
    if (prevToolCalls && parsed.dir === 'exit') {
      for (const [cid, call] of prevToolCalls) {
        if (!d.state.toolCalls.has(cid)) {
          d.expiredToolCalls ??= [];
          d.expiredToolCalls.push(call);
        }
      }
    }
    if (
      d.noted &&
      d.state.phase === 'working' &&
      (prevPhase !== 'working' || d.state.turnStartedAt !== prevTurnStartedAt)
    ) {
      this.emit('turn-started', d.meta.id, {
        turnStartedAt: d.state.turnStartedAt,
      });
    }
    const turnEnded =
      backend.isTurnEnd(parsed) ||
      (prevPhase === 'working' && d.state.phase !== 'working') ||
      (prevPhase !== 'exited' && d.state.phase === 'exited') ||
      (prevPendingSize > 0 && d.state.pending.length === 0 && d.state.phase === 'idle');
    if (d.noted && turnEnded) {
      this.emit('turn-ended', d.meta.id, {
        phase: d.state.phase,
        error: d.state.error,
        pendingCount: d.state.pending.length + this.hostApprovalCount(d.meta.id),
        lastTurnAt: d.state.lastTurnAt,
        turnStartedAt: d.state.turnStartedAt,
        lastTurnStartedAt: d.state.lastTurnStartedAt,
        reply: d.state.reply,
        interrupted: d.state.lastTurnInterrupted === true,
      });
    }
    if (d.noted && (backend.isTurnEnd(parsed) || (prevPhase === 'working' && d.state.phase === 'idle'))) {
      this.enqueueTurnCheckpoint(d);
    }
  }

  /** Applies the complete lines of `path` from `offset` to its end. */
  private async readFrom(d: Driven, path: string, offset: number): Promise<void> {
    try {
      const fh = await open(path, 'r');
      try {
        const { size } = await fh.stat();
        if (size <= offset) return;
        const buf = Buffer.alloc(size - offset);
        await fh.read(buf, 0, buf.length, offset);
        const backend = backendOf(d.meta.backend);
        for (const line of buf.toString('utf8').split('\n')) {
          if (!line) continue;
          try {
            const parsed = JSON.parse(line);
            this.applyLogLine(d, backend, parsed);
          } catch {
            // Skip a corrupt line.
          }
        }
      } finally {
        await fh.close();
      }
    } catch {
      // Nothing to finish.
    }
  }

  /** Immediately emits a live state update for `d` (cancelling any pending coalesce timer). */
  private emitLiveNow(d: Driven): void {
    if (d.emitTimer) {
      clearTimeout(d.emitTimer);
      d.emitTimer = undefined;
    }
    this.noteChanges(d);
    const json = JSON.stringify(this.live(d.meta.id));
    if (json === d.lastEmitted) return;
    d.lastEmitted = json;
    this.emit('change', d.meta.id);
  }

  /** Coalesces streaming updates to at most one every 80 ms per session. */
  private scheduleEmit(d: Driven): void {
    if (d.emitTimer) return;
    d.emitTimer = setTimeout(() => {
      d.emitTimer = undefined;
      this.noteChanges(d);
      const json = JSON.stringify(this.live(d.meta.id));
      if (json === d.lastEmitted) return;
      d.lastEmitted = json;
      this.emit('change', d.meta.id);
    }, 80);
  }
}

export type { LogLine };
