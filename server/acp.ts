// How Superspace runs the unmodified, installed Antigravity CLI (`agy`) on Oskar's personal
// Google login through its official Agent Client Protocol (`agy acp --stdio`), inside each
// session's detached runner (server/acpAgent.ts).
//
// Hard boundaries (AGENTS.md):
// - Personal Google login only (`agy usage` + ACP `authenticate({ methodId: "oauth-personal" })`).
// - Never reads OAuth credentials, never uses API keys or endpoint overrides, never pools accounts.
// - Never passes `--dangerously-skip-permissions`.
// - Runs `agy acp --stdio --sandbox --disable-telemetry`, wrapped in macOS Seatbelt
//   (`sandbox-exec`) denying reads/writes on Superspace's state & socket folders and writes on
//   guarded files, plus defense-in-depth guarded-path auto-denial on permission requests.

import { execFile } from 'node:child_process';
import { existsSync, realpathSync } from 'node:fs';
import { dirname, isAbsolute, resolve } from 'node:path';
import { PERMISSION_MODES, type Effort, type PermissionMode, type ProviderQuota, type SessionSettings } from '../shared/types.ts';
import type { AuthStatus, LaunchMode } from './claude.ts';
import type { LaunchExtra } from './backends.ts';
import { parseAgyUsageJson } from './quota.ts';

const SCRUB_EXACT = new Set([
  'CLAUDECODE',
  'NODE_OPTIONS',
  'DEBUG',
  'GEMINI_API_KEY',
  'GOOGLE_API_KEY',
  'GOOGLE_APPLICATION_CREDENTIALS',
  'GOOGLE_GENAI_USE_VERTEXAI',
  'CODEX_API_KEY',
  'OPENAI_API_KEY',
  'OPENAI_BASE_URL',
  'ANTHROPIC_API_KEY',
  'SUPERSPACE_MCP_TOKEN',
  'SUPERSPACE_MCP_SOCKET',
]);

const SCRUB_PREFIX = [
  'GEMINI_',
  'GOOGLE_CLOUD_',
  'GOOGLE_API_',
  'VERTEX_',
  'OPENAI_',
  'AZURE_OPENAI_',
  'CODEX_',
  'ANTHROPIC_',
  'CLAUDE_',
  'OTEL_',
  'ANTIGRAVITY_API_',
  'AGY_CLOUD_CODE_',
];

/** Scrubbed environment for Antigravity (`agy`) child processes (zero API-key or endpoint overrides). */
export function acpEnv(env: NodeJS.ProcessEnv = process.env): NodeJS.ProcessEnv {
  const out: NodeJS.ProcessEnv = {};
  for (const [k, v] of Object.entries(env)) {
    if (
      SCRUB_EXACT.has(k) ||
      SCRUB_PREFIX.some((p) => k.startsWith(p)) ||
      k.endsWith('_BASE_URL') ||
      k.endsWith('_API_KEY')
    ) {
      continue;
    }
    out[k] = v;
  }
  return out;
}

export type AcpModeId = 'default' | 'accept-edits' | 'auto' | 'plan';
export type AcpLaunchClass = 'super' | 'standard';
export type AcpThoughtLevel = 'low' | 'medium' | 'high' | 'xhigh';

/** Launch-time sandbox class: crossing into or out of Super requires a fresh runner. */
export function acpLaunchClass(mode: PermissionMode): AcpLaunchClass {
  return mode === 'super' ? 'super' : 'standard';
}

/**
 * Maps Superspace permission modes to Antigravity ACP mode IDs (never yolo/bypass flags).
 * `super` uses ACP `'default'` without `--sandbox` so tool calls route through our runner's
 * guarded classifier (`classifyAcpPermission`) instead of engaging Antigravity's inner auto-sandbox.
 */
export function acpMode(mode: PermissionMode): AcpModeId {
  switch (mode) {
    case 'default':
    case 'super':
      return 'default';
    case 'acceptEdits':
      return 'accept-edits';
    case 'auto':
      return 'auto';
    case 'plan':
      return 'plan';
    default:
      throw new Error(`Superspace never runs Antigravity in ${String(mode)} mode`);
  }
}

/** Inverse of `acpMode`: maps an Antigravity ACP mode ID back to Superspace's PermissionMode. */
export function fromAcpMode(modeId: unknown): PermissionMode | undefined {
  switch (modeId) {
    case 'default':
      return 'default';
    case 'accept-edits':
      return 'acceptEdits';
    case 'auto':
      return 'auto';
    case 'plan':
      return 'plan';
    default:
      return undefined;
  }
}

/** Maps Superspace neutral effort levels to Antigravity ACP `thought_level` values (`max` -> `xhigh`). */
export function acpThoughtLevel(effort: Effort | undefined): AcpThoughtLevel | undefined {
  if (!effort) return undefined;
  return effort === 'max' ? 'xhigh' : effort;
}

/**
 * Expands a path list with realpath variants so macOS `/var` vs `/private/var` or symlinks cannot
 * slip past Seatbelt or path-prefix guards.
 */
function expandPaths(paths: string[] = []): string[] {
  const out = new Set<string>();
  for (const raw of paths) {
    if (!raw || typeof raw !== 'string') continue;
    const norm = resolve(raw);
    out.add(norm);
    try {
      if (existsSync(norm)) out.add(realpathSync(norm));
    } catch {
      // Non-existent or inaccessible: keep resolved path.
    }
  }
  return [...out];
}

function escapeSeatbeltString(s: string): string {
  return s.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
}

function ancestorsOf(paths: string[]): string[] {
  const out = new Set<string>();
  for (const p of paths) {
    let cur = dirname(p);
    while (cur && cur !== '/' && cur !== dirname(cur)) {
      out.add(cur);
      cur = dirname(cur);
    }
  }
  return [...out];
}

/**
 * Builds a macOS Seatbelt (`sandbox-exec -p`) profile that permits normal operation while denying
 * kernel-level reads & writes under `guardedPaths`, writes to `guardedFiles`/`readOnlyDirs`,
 * and rename/unlink of ancestor directories that could relocate guarded targets outside their
 * pathname rules. Inherited by all subprocesses. Returns `undefined` when no guards are configured.
 */
export function acpSeatbeltProfile(
  guardedPaths: string[] = [],
  guardedFiles: string[] = [],
  readOnlyDirs: string[] = [],
): string | undefined {
  const dirs = expandPaths(guardedPaths);
  const files = expandPaths(guardedFiles);
  const roDirs = expandPaths(readOnlyDirs);
  if (!dirs.length && !files.length && !roDirs.length) return undefined;
  const rules = ['(version 1)', '(allow default)'];
  for (const d of dirs) {
    rules.push(`(deny file-read* file-write* (subpath "${escapeSeatbeltString(d)}"))`);
  }
  for (const f of files) {
    rules.push(`(deny file-write* (literal "${escapeSeatbeltString(f)}"))`);
  }
  for (const r of roDirs) {
    rules.push(`(deny file-write* (subpath "${escapeSeatbeltString(r)}"))`);
  }
  for (const ancestor of ancestorsOf([...dirs, ...files, ...roDirs])) {
    rules.push(`(deny file-write-unlink (literal "${escapeSeatbeltString(ancestor)}"))`);
  }
  return rules.join('\n');
}

function matchesGuardedPath(candidate: string, cwd: string | undefined, dirs: string[], files: string[]): boolean {
  const trimmed = candidate.trim();
  if (!trimmed) return false;
  const resolved = isAbsolute(trimmed) ? resolve(trimmed) : cwd ? resolve(cwd, trimmed) : undefined;
  const variants = new Set<string>([trimmed]);
  if (resolved) {
    variants.add(resolved);
    try {
      if (existsSync(resolved)) variants.add(realpathSync(resolved));
    } catch {
      // Ignore unreadable paths.
    }
  }
  for (const v of variants) {
    for (const d of dirs) {
      if (v === d || v.startsWith(d + '/')) return true;
    }
    for (const f of files) {
      if (v === f) return true;
    }
  }
  return false;
}

function collectStrings(value: unknown, out: string[], depth = 0): void {
  if (depth > 6 || out.length > 200) return;
  if (typeof value === 'string') {
    out.push(value);
  } else if (Array.isArray(value)) {
    for (const item of value) collectStrings(item, out, depth + 1);
  } else if (value && typeof value === 'object') {
    for (const v of Object.values(value as Record<string, unknown>)) collectStrings(v, out, depth + 1);
  }
}

/**
 * Defense-in-depth check on incoming ACP `session/request_permission` params: returns true if any
 * location, argument path, or command string touches a guarded directory or guarded file.
 */
export function isGuardedPermission(params: any, cwd: string | undefined, guardedPaths: string[] = [], guardedFiles: string[] = []): boolean {
  const dirs = expandPaths(guardedPaths);
  const files = expandPaths(guardedFiles);
  if (!dirs.length && !files.length) return false;
  const tc = params?.toolCall;
  if (!tc || typeof tc !== 'object') return false;

  if (Array.isArray(tc.locations)) {
    for (const loc of tc.locations) {
      if (typeof loc?.path === 'string' && matchesGuardedPath(loc.path, cwd, dirs, files)) return true;
    }
  }

  const strings: string[] = [];
  collectStrings(tc.rawInput, strings);
  collectStrings(tc.args, strings);
  for (const s of strings) {
    if (matchesGuardedPath(s, cwd, dirs, files)) return true;
    // Also catch shell command strings mentioning a guarded path directly.
    for (const d of dirs) if (s.includes(d)) return true;
    for (const f of files) if (s.includes(f)) return true;
  }
  return false;
}

export interface AcpPermissionClassification {
  kind: 'question' | 'executable_permission' | 'unknown';
  /** Present ONLY when `kind === 'executable_permission'` and an unambiguous `allow_once` option exists. */
  allowOnceOptionId?: string;
}

/**
 * Shared classifier used by both `acpAgent.ts` and `acpState.ts` so Super auto-approval ONLY
 * accepts explicit, unambiguous one-time (`allow_once`) executable permission requests — never
 * questions, malformed options, or `allow_always` escalations.
 */
const ACP_PERMISSION_OPTION_KINDS = new Set(['allow_once', 'allow_always', 'reject_once', 'reject_always']);

export function classifyAcpPermission(params: any): AcpPermissionClassification {
  const tc = params?.toolCall;
  if (!tc || typeof tc !== 'object') return { kind: 'unknown' };
  const toolCallId = typeof tc.toolCallId === 'string' ? tc.toolCallId.trim() : '';
  const toolName = typeof tc.name === 'string' ? tc.name.trim() : '';
  const toolKind = typeof tc.kind === 'string' ? tc.kind.trim().toLowerCase() : '';
  if (toolCallId.startsWith('interaction_') || toolKind === 'question' || toolKind === 'elicitation') {
    return { kind: 'question' };
  }
  // Require strict, well-formed ACP v1 permission options with unique optionIds and recognized kinds.
  if (!Array.isArray(params?.options) || params.options.length === 0) return { kind: 'unknown' };
  const seenIds = new Set<string>();
  const allowOnceIds: string[] = [];
  for (const opt of params.options) {
    if (!opt || typeof opt !== 'object') return { kind: 'unknown' };
    const id = typeof opt.optionId === 'string' ? opt.optionId.trim() : '';
    const kind = typeof opt.kind === 'string' ? opt.kind.trim() : '';
    if (!id || !ACP_PERMISSION_OPTION_KINDS.has(kind)) return { kind: 'unknown' };
    if (seenIds.has(id)) return { kind: 'unknown' };
    seenIds.add(id);
    if (kind === 'allow_once') allowOnceIds.push(id);
  }
  // Require positive executable tool identity (toolCallId + concrete tool name or kind; never title-only).
  const hasExecutableIdentity = Boolean(toolCallId && (toolName || toolKind));
  if (hasExecutableIdentity && allowOnceIds.length === 1) {
    return { kind: 'executable_permission', allowOnceOptionId: allowOnceIds[0] };
  }
  return { kind: 'unknown' };
}

export interface AcpLaunch {
  permissionMode: PermissionMode;
  model?: string;
  effort?: Effort;
  /** Existing Antigravity ACP session id when resuming an already-started session. */
  sessionId?: string;
  /** Folders blocked via Seatbelt `deny file-read* file-write*` and permission guard. */
  guardedPaths?: string[];
  /** Files protected from modification via Seatbelt `deny file-write*` and permission guard. */
  guardedFiles?: string[];
  /** Immutable read-only second-opinion audit session (disables Superspace MCP bridge, auto-rejects prompts, write-denies repo). */
  review?: true;
  /** Directories write-denied via Seatbelt (cwd, repo root, gitDir, commonDir). */
  readOnlyDirs?: string[];
}

export function acpLaunchOptions(_sessionId: string, mode: LaunchMode, settings: SessionSettings = {}, _worktree = false, _guard?: string, extra?: LaunchExtra): AcpLaunch {
  const isReview = extra?.review === true;
  const permissionMode: PermissionMode = isReview ? 'plan' : (settings.permissionMode ?? 'default');
  if (!PERMISSION_MODES.includes(permissionMode)) throw new Error(`Superspace never starts Antigravity in ${String(permissionMode)} mode`);
  const options: AcpLaunch = { permissionMode };
  if (isReview) options.review = true;
  if (settings.model && settings.model !== 'default') options.model = settings.model;
  if (settings.effort) options.effort = settings.effort;
  if (mode.kind === 'resume' && extra?.threadId) options.sessionId = extra.threadId;
  if (extra?.guardedPaths?.length) options.guardedPaths = extra.guardedPaths;
  if (extra?.guardedFiles?.length) options.guardedFiles = extra.guardedFiles;
  if (isReview && extra?.readOnlyDirs?.length) options.readOnlyDirs = extra.readOnlyDirs;
  return options;
}

function execAgy(agyBin: string, args: string[]): Promise<{ err: Error | null; stdout: string; stderr: string }> {
  return new Promise((resolve) => {
    execFile(agyBin, args, { env: acpEnv(process.env), timeout: 15_000 }, (err, stdout, stderr) => {
      resolve({ err, stdout: String(stdout ?? ''), stderr: String(stderr ?? '') });
    });
  });
}

const UNKNOWN_FLAG_RE = /unknown (?:flag|option)|unrecognized (?:flag|option|argument)|unexpected argument.*--json|invalid option.*--json/i;

/**
 * Checks Antigravity sign-in status and reads ToS-safe local usage via `agy usage --json`
 * with a scrubbed environment (falls back cleanly to `agy usage` on older CLIs without `--json`).
 * Never launches a browser and never reads OAuth credential files.
 */
export async function readAgyUsage(agyBin = 'agy'): Promise<{ auth: AuthStatus; quota?: ProviderQuota }> {
  let res = await execAgy(agyBin, ['usage', '--json']);
  if (res.err && UNKNOWN_FLAG_RE.test(`${res.stdout}\n${res.stderr}\n${res.err.message}`)) {
    res = await execAgy(agyBin, ['usage']);
  }
  const text = `${res.stdout}\n${res.stderr}`.trim();
  if (res.err) {
    const msg = text.split('\n').find((l) => l.trim())?.slice(0, 160) || res.err.message;
    return { auth: { ok: false, reason: `Antigravity is not signed in (${msg})` } };
  }
  if (/please sign in|not signed in|unauthenticated/i.test(text)) {
    return { auth: { ok: false, reason: 'Antigravity is not signed in with Google (run `agy` to sign in)' } };
  }
  const quota = parseAgyUsageJson(res.stdout);
  return quota ? { auth: { ok: true }, quota } : { auth: { ok: true } };
}

/**
 * Checks Antigravity sign-in status via `agy usage --json` (with fallback to `agy usage`)
 * using a scrubbed environment (fast, non-interactive, never launches a browser).
 */
export function checkAgyAuth(agyBin = 'agy'): Promise<AuthStatus> {
  return readAgyUsage(agyBin).then((r) => r.auth);
}

/** `agy --version`, e.g. "1.5.23"; undefined if it can't be run. */
export function agyVersion(agyBin = 'agy'): Promise<string | undefined> {
  return new Promise((resolve) => {
    execFile(agyBin, ['--version'], { env: acpEnv(process.env), timeout: 15_000 }, (err, stdout) => resolve(err ? undefined : stdout.trim().split('\n')[0]?.slice(0, 80) || undefined));
  });
}
