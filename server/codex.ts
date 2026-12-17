// How Superspace runs the unmodified, installed `codex` on Oskar's ChatGPT subscription,
// through its official `codex app-server` JSON-RPC protocol over stdio (codexAgent.ts runs it
// inside each session's runner).
//
// Hard boundaries (AGENTS.md):
// - ChatGPT login only (`codex login status` + `account/read` enforcing type === 'chatgpt').
// - Never reads `~/.codex/auth.json`, never uses API keys or `chatgptAuthTokens`.
// - Never passes `danger-full-access`; `approvalPolicy: "never"` is used ONLY in Oskar-approved
//   `super` mode (never in read-only review sessions), always under a Seatbelt profile denying
//   Superspace's state & socket folders (`"none"`) and write-protecting guarded files (`"read"`).

import { execFile } from 'node:child_process';
import { PERMISSION_MODES, type Effort, type PermissionMode, type SessionSettings } from '../shared/types.ts';
import type { AuthStatus, LaunchMode } from './claude.ts';
import type { LaunchExtra } from './backends.ts';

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
const SCRUB_PREFIX = ['OPENAI_', 'AZURE_OPENAI_', 'CODEX_', 'ANTHROPIC_', 'CLAUDE_', 'GEMINI_', 'OTEL_'];
const KEEP = new Set(['CODEX_HOME', 'CODEX_SQLITE_HOME']);

/** Scrubbed environment for Codex child processes (zero API-key or base-URL overrides). */
export function codexEnv(env: NodeJS.ProcessEnv = process.env, configDir?: string): NodeJS.ProcessEnv {
  const out: NodeJS.ProcessEnv = {};
  for (const [k, v] of Object.entries(env)) {
    if (!KEEP.has(k) && (SCRUB_EXACT.has(k) || SCRUB_PREFIX.some((p) => k.startsWith(p)) || k.endsWith('_BASE_URL'))) continue;
    out[k] = v;
  }
  if (configDir) {
    out.CODEX_HOME = configDir;
    out.CODEX_SQLITE_HOME = configDir;
  }
  return out;
}

export type CodexApprovalPolicy = 'untrusted' | 'on-request' | 'never';
export type CodexLaunchClass = 'plan' | 'standard' | 'super';
export type CodexEffort = 'low' | 'medium' | 'high' | 'xhigh';

/** Launch-time Seatbelt profile class: crossing between plan, standard, and super requires a new runner. */
export function codexLaunchClass(mode: PermissionMode): CodexLaunchClass {
  if (mode === 'plan') return 'plan';
  if (mode === 'super') return 'super';
  return 'standard';
}

/** Monotone mapping from Superspace permission modes to Codex approval policies. */
export function codexApprovalPolicy(mode: PermissionMode): CodexApprovalPolicy {
  if (!PERMISSION_MODES.includes(mode)) throw new Error(`Superspace never runs Codex in ${String(mode)} mode`);
  if (mode === 'super') return 'never';
  return mode === 'acceptEdits' || mode === 'auto' ? 'on-request' : 'untrusted';
}

/** Maps Superspace neutral effort levels to Codex effort values (`max` -> `xhigh`). */
export function codexEffort(effort: Effort | undefined): CodexEffort | undefined {
  if (!effort) return undefined;
  return effort === 'max' ? 'xhigh' : effort;
}

/**
 * Formats TOML `-c` flags defining an OS-level Codex permissions profile:
 * - `plan`: `:root` read-only (`superspace_ro`)
 * - `default` / `acceptEdits` / `auto`: `:root` read + `:project_roots` write (`superspace`)
 * - `super`: `:root` write + network enabled (`superspace_super`)
 * In EVERY mode, every Superspace state/socket path is `"none"` and every guarded file is `"read"`
 * so macOS Seatbelt blocks raw `cat` / scripts from reading secrets or modifying LaunchAgents.
 */
export function codexGuardConfigArgs(mode: PermissionMode, guardedPaths: string[] = [], guardedFiles: string[] = []): string[] {
  const cls = codexLaunchClass(mode);
  const profile = cls === 'plan' ? 'superspace_ro' : cls === 'super' ? 'superspace_super' : 'superspace';
  const entries: Record<string, string> = { ':root': cls === 'super' ? 'write' : 'read' };
  if (cls === 'standard') entries[':project_roots'] = 'write';
  for (const p of guardedPaths) if (p) entries[p] = 'none';
  for (const f of guardedFiles) if (f) entries[f] = 'read';
  const tomlEntries = Object.entries(entries)
    .map(([k, v]) => `${JSON.stringify(k)}=${JSON.stringify(v)}`)
    .join(', ');
  const args = [
    '-c',
    'forced_login_method="chatgpt"',
    '-c',
    `default_permissions=${JSON.stringify(profile)}`,
  ];
  // Define the active Seatbelt policy under all three Superspace profile names so `thread/resume`
  // after switching modes (`default` ⇄ `super` ⇄ `plan`) never fails with "Could not load saved
  // permission profile" on Codex CLI >= 0.177, while strictly enforcing the launched runner's mode
  // (resuming a former `super` thread in `plan` or `standard` mode still stays read-only/standard).
  for (const alias of ['superspace_ro', 'superspace', 'superspace_super'] as const) {
    args.push('-c', `permissions.${alias}.filesystem={${tomlEntries}}`);
    if (cls === 'super') {
      args.push('-c', `permissions.${alias}.network.enabled=true`);
    }
  }
  return args;
}

export interface CodexLaunch {
  permissionMode: PermissionMode;
  model?: string;
  effort?: Effort;
  /** Existing Codex thread id when resuming an already-started session. */
  threadId?: string;
  /** Folders blocked via Seatbelt `none` access. */
  guardedPaths?: string[];
  /** Files protected as read-only (e.g. LaunchAgent plist). */
  guardedFiles?: string[];
  /** Immutable read-only second-opinion audit session (disables dynamicTools & auto-declines escalations). */
  review?: true;
}

export function codexLaunchOptions(_sessionId: string, mode: LaunchMode, settings: SessionSettings = {}, _worktree = false, _guard?: string, extra?: LaunchExtra): CodexLaunch {
  const isReview = extra?.review === true;
  const permissionMode: PermissionMode = isReview ? 'plan' : (settings.permissionMode ?? 'default');
  if (!PERMISSION_MODES.includes(permissionMode)) throw new Error(`Superspace never starts Codex in ${String(permissionMode)} mode`);
  const options: CodexLaunch = { permissionMode };
  if (isReview) options.review = true;
  if (settings.model && settings.model !== 'default') options.model = settings.model;
  if (settings.effort) options.effort = settings.effort;
  if (mode.kind === 'resume' && extra?.threadId) options.threadId = extra.threadId;
  if (extra?.guardedPaths?.length) options.guardedPaths = extra.guardedPaths;
  if (extra?.guardedFiles?.length) options.guardedFiles = extra.guardedFiles;
  return options;
}

/**
 * Checks `codex login status` with a scrubbed environment. Refuses unless logged in via ChatGPT.
 * Never reads `~/.codex/auth.json`.
 */
export function checkCodexAuth(codexBin = 'codex', configDir?: string): Promise<AuthStatus> {
  return new Promise((resolve) => {
    execFile(codexBin, ['login', 'status'], { env: codexEnv(process.env, configDir), timeout: 15_000 }, (err, stdout, stderr) => {
      const text = `${stdout}\n${stderr}`.trim();
      if (err) {
        const msg = text.split('\n')[0]?.slice(0, 160) || err.message;
        return resolve({ ok: false, reason: `Codex is not logged in with ChatGPT (${msg})` });
      }
      if (/chatgpt/i.test(text) && /logged in/i.test(text)) return resolve({ ok: true });
      resolve({ ok: false, reason: text ? `Codex login is not a ChatGPT plan (${text.slice(0, 140)})` : 'Codex is not logged in with ChatGPT' });
    });
  });
}

/** `codex --version`, e.g. "codex-cli 0.172.0"; undefined if it can't be run. */
export function codexVersion(codexBin = 'codex'): Promise<string | undefined> {
  return new Promise((resolve) => {
    execFile(codexBin, ['--version'], { env: codexEnv(), timeout: 15_000 }, (err, stdout) => resolve(err ? undefined : stdout.trim().split('\n')[0]?.slice(0, 80) || undefined));
  });
}
