// Agent backends: what's specific to the agent a session runs, behind one small interface, so
// multiple agents (Claude Code, Codex, and future ACP harnesses) coexist cleanly without
// hardcoding provider assumptions in the host or runner.

import type { ChildProcessByStdio } from 'node:child_process';
import type { Readable, Writable } from 'node:stream';
import { PLAN_APPROVAL_MODES, type Answer, type BackendId, type PendingRequest, type SessionSettings } from '../shared/types.ts';
import type { ToolAnswer } from './agentTools.ts';
import { childEnv, launchOptions, type LaunchMode } from './claude.ts';
import { codexEnv, codexLaunchOptions } from './codex.ts';
import { codexBuildAnswer, codexInitialState, codexRedactLog, codexReduce, CODEX_THREAD_META } from './codexState.ts';
import { acpEnv, acpLaunchOptions } from './acp.ts';
import { acpBuildAnswer, acpInitialState, acpRedactLog, acpReduce, ACP_SESSION_META } from './acpState.ts';
import { forSession, initialState, reduce, type StreamState } from './streamState.ts';
import { logLine, type Launch, type LogLine } from './runner.ts';

export type { BackendId };

/** Extra host-supplied launch inputs passed to backend.launchOptions. */
export interface LaunchExtra {
  /** Folders no session may read or modify (state dirs, serve socket dir). */
  guardedPaths?: string[];
  /** Individual files no session may modify (e.g. LaunchAgent plist). */
  guardedFiles?: string[];
  /** Existing backend thread id when resuming a non-Claude thread (e.g. Codex). */
  threadId?: string;
  /** True for immutable read-only second-opinion audit sessions (zero Superspace tools, auto-deny writes). */
  review?: boolean;
  /** Directories explicitly write-denied via Seatbelt for read-only audit sessions (cwd, repo root, gitDir, commonDir). */
  readOnlyDirs?: string[];
}

/** What a runner gives the agent it runs. */
export interface AgentIO {
  /** The session's folder on disk (holds stream.jsonl, and items.jsonl for Codex). */
  dir: string;
  /** Appends a line to the session's log: what went to the agent (`in`) and what came back (`out`). */
  log(line: Omit<LogLine, 't'>): void;
  /** Starts the agent's process. The runner watches it: its stderr, and its exit ends the session. */
  spawn(command: string, args: string[], cwd: string | undefined, env: NodeJS.ProcessEnv): ChildProcessByStdio<Writable, Readable, Readable>;
  /** Registers an ephemeral runtime secret (e.g. local bridge token) to scrub from runner logs and stderr. */
  redactSecret?(secret: string): void;
}

/** A running agent, as the runner drives it on the host's commands. Each call is logged. */
export interface AgentRun {
  /** A message from Oskar (or another agent): `{ type: 'user', uuid, message }`. */
  send(msg: any, by?: string, cid?: string): void;
  /** Oskar's answer to one of the agent's requests (a permission, a question, a plan). */
  answer(requestId: string, response: unknown, by?: string): void;
  /** A change while it runs (mode, model, effort) or an interrupt; its outcome is logged as a control_response. */
  control(requestId: string, request: Record<string, unknown>, by?: string): void;
  /** The host's answer to one of Superspace's own tool calls (agentTools.ts), logged as it arrives. */
  toolResult?(id: string, answer: ToolAnswer): void;
  /** Heartbeat while the host is actively capturing a turn checkpoint (resets detached-host fallback). */
  checkpointWait?(): void;
  /** Signals that the host finished capturing the completed turn's checkpoint so queued turns may start. */
  checkpointDone?(): void;
  /** No more input: the agent finishes what it's doing and ends. */
  end(): void;
  /** Settles once everything the agent said has been logged, after its process ends. */
  drained: Promise<void>;
}

export type AnswerPayload = { response: Record<string, unknown> } | { error: string };

export interface AgentBackend {
  id: BackendId;
  label: string;
  /** Scrubbed child environment for this backend (plus profile configDir when set). */
  env(base?: NodeJS.ProcessEnv, configDir?: string): NodeJS.ProcessEnv;
  /** Whether a runner log line signals a finished turn (safe point to rotate stream.jsonl). */
  isTurnEnd(line: Omit<LogLine, 't'>): boolean;
  /** Model id reported by a log line, if any (carried across log rotation). */
  modelFromLog(line: Omit<LogLine, 't'>): string | undefined;
  /** Serializes a log line while redacting bulky/secret payloads. */
  redactLog(line: LogLine): string;
  /**
   * What starts (or resumes, or copies) a session, as written to launch.json. `guard` is Claude's
   * deny settings string; `extra` carries raw guarded paths/files and resume thread ids.
   */
  launchOptions(sessionId: string, mode: LaunchMode, settings: SessionSettings | undefined, worktree: boolean, guard: string | undefined, extra?: LaunchExtra): unknown;
  /** Translates Oskar's Answer into the backend's wire response for the runner socket. */
  buildAnswer(pending: PendingRequest | undefined, stale: boolean, answer: Answer, state: StreamState, requestId: string): AnswerPayload;
  /** A session's live state, rebuilt from its runner log one line at a time. */
  initialState(): StreamState;
  reduce(state: StreamState, line: LogLine): void;
  /** Inside the runner: starts the agent with the scrubbed `env`. */
  run(launch: Launch, env: NodeJS.ProcessEnv, io: AgentIO): Promise<AgentRun>;
}

export function claudeBuildAnswer(pending: PendingRequest | undefined, stale: boolean, answer: Answer, state: StreamState, requestId: string): AnswerPayload {
  if (stale || !pending) {
    return { response: { behavior: 'deny', message: 'The turn ended before this was answered.' } };
  }
  if (answer.behavior === 'deny') {
    return { response: { behavior: 'deny', message: answer.message || 'Denied in Superspace.' } };
  }
  if (answer.behavior === 'allow' && pending.kind === 'plan') {
    const mode = answer.mode && PLAN_APPROVAL_MODES.includes(answer.mode as (typeof PLAN_APPROVAL_MODES)[number]) ? answer.mode : 'default';
    return { response: { behavior: 'allow', updatedInput: state.inputs.get(requestId) ?? {}, updatedPermissions: [{ type: 'setMode', mode, destination: 'session' }] } };
  }
  if (answer.behavior === 'answer') {
    if (pending.kind !== 'question') return { error: 'Not a question' };
    return { response: { behavior: 'allow', updatedInput: { ...((state.inputs.get(requestId) as object) ?? {}), answers: answer.answers } } };
  }
  if (pending.kind !== 'permission') return { error: 'Questions need an answer' };
  if (answer.remember === 'always' && pending.suppressAlwaysAllowRule) {
    return { error: 'Always allow is not permitted for this request' };
  }
  const offered = state.suggestions.get(requestId) ?? [];
  if (answer.remember && !offered.length) return { error: 'Claude Code offers no way to skip this question next time' };
  const suggestions = answer.remember === 'always' ? offered : answer.remember === 'session' ? forSession(offered) : undefined;
  return { response: { behavior: 'allow', updatedInput: state.inputs.get(requestId) ?? {}, ...(suggestions ? { updatedPermissions: suggestions } : {}) } };
}

export const claudeBackend: AgentBackend = {
  id: 'claude',
  label: 'Claude Code',
  env: (base = process.env, configDir) => (configDir ? { ...childEnv(base), CLAUDE_CONFIG_DIR: configDir } : childEnv(base)),
  isTurnEnd: (line) => line.dir === 'out' && line.msg?.type === 'result',
  modelFromLog: (line) => (line.dir === 'out' && line.msg?.type === 'system' && line.msg.subtype === 'init' && typeof line.msg.model === 'string' ? line.msg.model : undefined),
  redactLog: logLine,
  launchOptions,
  buildAnswer: claudeBuildAnswer,
  initialState,
  reduce,
  // Loaded only in runners, so the host never loads the SDK.
  run: async (launch, env, io) => (await import('./claudeAgent.ts')).runClaude(launch, env, io),
};

export const codexBackend: AgentBackend = {
  id: 'codex',
  label: 'Codex',
  env: (base = process.env, configDir) => codexEnv(base, configDir),
  isTurnEnd: (line) => line.dir === 'out' && line.msg?.method === 'turn/completed',
  modelFromLog: (line) => (line.dir === 'meta' && line.msg?.type === CODEX_THREAD_META && typeof line.msg.model === 'string' ? line.msg.model : undefined),
  redactLog: codexRedactLog,
  launchOptions: codexLaunchOptions,
  buildAnswer: codexBuildAnswer,
  initialState: codexInitialState,
  reduce: codexReduce,
  // Loaded only in runners.
  run: async (launch, env, io) => (await import('./codexAgent.ts')).runCodex(launch, env, io),
};

export const antigravityBackend: AgentBackend = {
  id: 'antigravity',
  label: 'Antigravity',
  env: (base = process.env) => acpEnv(base),
  isTurnEnd: (line) => line.dir === 'out' && line.msg?.type === 'acp_turn_done',
  modelFromLog: (line) => (line.dir === 'meta' && line.msg?.type === ACP_SESSION_META && typeof line.msg.model === 'string' ? line.msg.model : undefined),
  redactLog: acpRedactLog,
  launchOptions: acpLaunchOptions,
  buildAnswer: acpBuildAnswer,
  initialState: acpInitialState,
  reduce: acpReduce,
  // Loaded only in runners.
  run: async (launch, env, io) => (await import('./acpAgent.ts')).runAcp(launch, env, io),
};

const BACKENDS: Partial<Record<BackendId, AgentBackend>> = {
  claude: claudeBackend,
  codex: codexBackend,
  antigravity: antigravityBackend,
};

/** Registers an additional backend (e.g. Codex). */
export function registerBackend(backend: AgentBackend): void {
  BACKENDS[backend.id] = backend;
}

/** A session's backend; one written before backends existed is Claude Code's. */
export function backendOf(id: string | undefined): AgentBackend {
  const backend = BACKENDS[(id ?? 'claude') as BackendId];
  if (!backend) throw new Error(`Unknown agent backend: ${id}`);
  return backend;
}

export function registeredBackends(): AgentBackend[] {
  return Object.values(BACKENDS).filter((b): b is AgentBackend => !!b);
}
