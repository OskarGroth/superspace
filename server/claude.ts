// How Superspace runs the unmodified, installed `claude` on Oskar's subscription, through
// Anthropic's Claude Agent SDK (claudeAgent.ts runs it inside each session's runner).
// Never --bare, never API keys or tokens: claude gets a scrubbed environment and every start
// is preceded by a claude.ai login check.

import { execFile } from 'node:child_process';
import { PERMISSION_MODES, type Effort, type PermissionMode, type SessionSettings } from '../shared/types.ts';
import type { LaunchExtra } from './backends.ts';

export type ClaudeSdkPermissionMode = 'default' | 'acceptEdits' | 'plan' | 'auto';
export type ClaudeLaunchClass = 'standard';

/**
 * Maps Superspace's PermissionMode to Claude Agent SDK's wire mode.
 * `super` runs over Claude's `'acceptEdits'` wire mode + runner-owned `canUseTool` auto-approval
 * (still guarded by PreToolUse + macOS Seatbelt + interactive question/plan preservation), so
 * Claude never needs `bypassPermissions`/`allowDangerouslySkipPermissions` and switches across all
 * 5 modes immediately mid-turn without restarting the runner.
 */
export function claudePermissionMode(mode: PermissionMode): ClaudeSdkPermissionMode {
  if (!PERMISSION_MODES.includes(mode)) throw new Error(`Superspace never starts claude in ${String(mode)} mode`);
  return mode === 'super' ? 'acceptEdits' : mode;
}

/** Normalizes a Claude SDK wire permissionMode back to Superspace's PermissionMode. */
export function fromClaudePermissionMode(mode: unknown): PermissionMode | undefined {
  if (mode === 'bypassPermissions') return 'super';
  if (typeof mode === 'string' && PERMISSION_MODES.includes(mode as PermissionMode)) return mode as PermissionMode;
  return undefined;
}

/** All non-review Claude modes share one launch class — switching is always live mid-turn. */
export function claudeLaunchClass(_mode: PermissionMode): ClaudeLaunchClass {
  return 'standard';
}

/**
 * The child's environment: the host's, minus anything that could move a run off the
 * subscription login, hand it a token, tie it to another Claude Code session (when the
 * host itself was started from one, e.g. inside the Claude app) or send data elsewhere.
 */
const SCRUB_EXACT = new Set([
  'CLAUDECODE',
  'NODE_OPTIONS',
  'DEBUG',
  'CODEX_API_KEY',
  'OPENAI_API_KEY',
  'OPENAI_BASE_URL',
  'OPENAI_ORG_ID',
  'OPENAI_PROJECT_ID',
  'GEMINI_API_KEY',
  'GOOGLE_API_KEY',
  'GOOGLE_APPLICATION_CREDENTIALS',
  'GOOGLE_GENAI_USE_VERTEXAI',
]);
const KEEP = new Set(['CLAUDE_CONFIG_DIR']);
// Scrub all provider API keys, tokens, base URLs, and parent-session variables across harnesses.
const SCRUB_PREFIX = ['ANTHROPIC_', 'CLAUDE_', 'OPENAI_', 'AZURE_OPENAI_', 'CODEX_', 'GEMINI_', 'OTEL_'];

export function childEnv(env: NodeJS.ProcessEnv = process.env): NodeJS.ProcessEnv {
  const out: NodeJS.ProcessEnv = {};
  for (const [k, v] of Object.entries(env)) {
    if (!KEEP.has(k) && (SCRUB_EXACT.has(k) || SCRUB_PREFIX.some((p) => k.startsWith(p)))) continue;
    out[k] = v;
  }
  return out;
}

/**
 * Claude Code's own messaging between sessions on this Mac. A `claude -p` session binds an inbox
 * for it like an interactive one, so without these a Superspace session could list and write to the
 * Claude app's sessions, and they to it. Superspace's sessions reach only each other, through
 * Superspace's own tools (agentTools.ts).
 */
export const CROSS_SESSION_TOOLS = ['SendMessage', 'ListAgents'];

/**
 * Settings added to every session Superspace starts. Its file tools may not read or change the
 * folders that hold Superspace's key, its own code and its socket. Claude Code merges these deny
 * rules with Oskar's own; they cover its file tools and the shell file commands it recognises
 * (cat, head, sed, redirections), not a program that opens files itself. And it stays out of
 * Claude Code's cross-session messaging, both ways (CROSS_SESSION_TOOLS).
 */
export function guardSettings(paths: string[], files: string[] = []): string {
  // `//` anchors a rule at the filesystem root; the folder itself is covered too, so it can't be moved or copied whole.
  const rules = paths.flatMap((p) => [`Read(/${p})`, `Read(/${p}/**)`, `Edit(/${p})`, `Edit(/${p}/**)`]);
  rules.push(...files.map((f) => `Edit(/${f})`));
  rules.push(...CROSS_SESSION_TOOLS);
  return JSON.stringify({ permissions: { deny: rules }, crossSessionInbound: 'refuse' });
}

export type LaunchMode = { kind: 'new' } | { kind: 'resume' } | { kind: 'fork'; from: string };

/**
 * How a runner starts a Claude Code session: the Agent SDK options that can be written down in
 * launch.json (the runner adds the rest, see claudeAgent.ts). `worktree`: a new session starts in
 * a new git worktree that Claude Code creates and names. `settings` carries the deny rules.
 */
export interface ClaudeLaunch {
  /** Explicit: an unset mode may be "auto", which would keep prompts from reaching Oskar. */
  permissionMode: PermissionMode;
  model?: string;
  effort?: Effort;
  settings?: string;
  /** Folders blocked from read/write/execution via in-process PreToolUse hook. */
  guardedPaths?: string[];
  /** Individual files protected from modification via in-process PreToolUse hook. */
  guardedFiles?: string[];
  sessionId?: string;
  /** A session id, or a transcript's path (a copy continued in another profile). */
  resume?: string;
  forkSession?: true;
  worktree?: true;
  /** Immutable read-only second-opinion audit session (disables Superspace MCP tools & write/shell tools). */
  review?: true;
  /** Directories write-denied via Seatbelt (cwd, repo root, gitDir, commonDir). */
  readOnlyDirs?: string[];
}

export function launchOptions(sessionId: string, mode: LaunchMode, settings: SessionSettings = {}, worktree = false, guard?: string, extra?: LaunchExtra): ClaudeLaunch {
  const isReview = extra?.review === true;
  const options: ClaudeLaunch = { permissionMode: isReview ? 'plan' : (settings.permissionMode ?? 'default') };
  if (isReview) options.review = true;
  if (guard) options.settings = guard;
  if (settings.model && settings.model !== 'default') options.model = settings.model;
  if (settings.effort) options.effort = settings.effort;
  if (mode.kind === 'new') {
    options.sessionId = sessionId;
    if (worktree && !isReview) options.worktree = true;
  } else if (mode.kind === 'resume') options.resume = sessionId;
  else Object.assign(options, { resume: mode.from, forkSession: true, sessionId });
  if (extra?.guardedPaths?.length) options.guardedPaths = extra.guardedPaths;
  if (extra?.guardedFiles?.length) options.guardedFiles = extra.guardedFiles;
  if (isReview && extra?.readOnlyDirs?.length) options.readOnlyDirs = extra.readOnlyDirs;
  return options;
}

export interface AuthStatus {
  ok: boolean;
  reason?: string;
}

/**
 * Refuses unless `claude auth status` reports a claude.ai login on the first-party provider.
 * `env` picks a profile (its CLAUDE_CONFIG_DIR). Only the status is read, never a login itself.
 */
export function checkAuth(claudeBin = 'claude', env: Record<string, string> = {}): Promise<AuthStatus> {
  return new Promise((resolve) => {
    execFile(claudeBin, ['auth', 'status'], { env: { ...childEnv(), ...env }, timeout: 15_000 }, (err, stdout) => {
      let status: any;
      try {
        status = JSON.parse(stdout);
      } catch {
        return resolve({ ok: false, reason: err ? `claude auth status failed: ${err.message}` : 'claude auth status gave no JSON' });
      }
      if (status?.loggedIn !== true) return resolve({ ok: false, reason: 'Claude Code is not logged in' });
      if (status.authMethod !== 'claude.ai') return resolve({ ok: false, reason: `Claude Code uses ${status.authMethod ?? 'an unknown login'}, not the claude.ai subscription` });
      if (status.apiProvider && status.apiProvider !== 'firstParty') return resolve({ ok: false, reason: `Claude Code routes through ${status.apiProvider}` });
      resolve({ ok: true });
    });
  });
}
