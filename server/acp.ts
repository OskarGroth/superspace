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
import { PERMISSION_MODES, SUPERSPACE_TOOLS, type Effort, type PermissionMode, type ProviderQuota, type SessionSettings } from '../shared/types.ts';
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
 * `super` uses ACP `'default'` with `--sandbox` always enabled so tool calls route through our runner's
 * guarded classifier (`classifyAcpPermission`) while strictly upholding AGENTS.md's `--sandbox` invariant.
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
const ACP_ESCALATING_KINDS = new Set(['execute', 'edit', 'write', 'delete', 'move', 'shell', 'terminal']);

export function classifyAcpPermission(params: any): AcpPermissionClassification {
  const tc = params?.toolCall;
  if (!tc || typeof tc !== 'object') return { kind: 'unknown' };
  const toolCallId = typeof tc.toolCallId === 'string' ? tc.toolCallId.trim() : '';
  const toolName = typeof tc.name === 'string' ? tc.name.trim() : '';
  const toolKind = typeof tc.kind === 'string' ? tc.kind.trim().toLowerCase() : '';
  const rawInputObj =
    tc.rawInput && typeof tc.rawInput === 'object' && !Array.isArray(tc.rawInput)
      ? (tc.rawInput as Record<string, unknown>)
      : tc.args && typeof tc.args === 'object' && !Array.isArray(tc.args)
        ? (tc.args as Record<string, unknown>)
        : undefined;
  const hasMcpIdentity = Boolean(
    toolName === 'call_mcp_tool' ||
      toolName.startsWith('mcp__') ||
      toolKind === 'mcp' ||
      (rawInputObj &&
        (Object.prototype.hasOwnProperty.call(rawInputObj, 'ServerName') ||
          Object.prototype.hasOwnProperty.call(rawInputObj, 'ToolName'))),
  );
  const hasAllowAlwaysOption =
    Array.isArray(params?.options) && params.options.some((opt: any) => opt && typeof opt === 'object' && opt.kind === 'allow_always');
  const isQuestionCandidate = toolCallId.startsWith('interaction_') || toolKind === 'question' || toolKind === 'elicitation';
  const hasExecutableName = Boolean(toolName && toolName !== 'AskUserQuestion' && toolName !== 'ask_question');
  // Never classify an MCP wrapper, executable/mutating kind, executable tool name, or allow_always
  // prompt as a benign question, and NEVER allow a contradictory question candidate to fall through into auto-approval.
  if (isQuestionCandidate) {
    if (hasMcpIdentity || ACP_ESCALATING_KINDS.has(toolKind) || hasExecutableName || hasAllowAlwaysOption) {
      return { kind: 'unknown' };
    }
    return { kind: 'question' };
  }
  // Require strict, well-formed ACP v1 permission options with exact kinds and unique opaque optionIds.
  if (!Array.isArray(params?.options) || params.options.length === 0) return { kind: 'unknown' };
  const seenIds = new Set<string>();
  const seenTrimmedIds = new Set<string>();
  const allowOnceIds: string[] = [];
  for (const opt of params.options) {
    if (!opt || typeof opt !== 'object') return { kind: 'unknown' };
    const rawId = typeof opt.optionId === 'string' ? opt.optionId : '';
    const trimmedId = rawId.trim();
    const exactKind = typeof opt.kind === 'string' ? opt.kind : '';
    if (!trimmedId || !ACP_PERMISSION_OPTION_KINDS.has(exactKind)) return { kind: 'unknown' };
    if (seenIds.has(rawId) || seenTrimmedIds.has(trimmedId)) return { kind: 'unknown' };
    seenIds.add(rawId);
    seenTrimmedIds.add(trimmedId);
    // Preserve exact opaque optionId without trimming away leading/trailing whitespace.
    if (exactKind === 'allow_once') allowOnceIds.push(rawId);
  }
  // Require positive executable tool identity (toolCallId + concrete tool name or kind; never title-only).
  const hasExecutableIdentity = Boolean(toolCallId && (toolName || toolKind));
  if (hasExecutableIdentity && allowOnceIds.length === 1) {
    return { kind: 'executable_permission', allowOnceOptionId: allowOnceIds[0] };
  }
  return { kind: 'unknown' };
}

const HOST_SUPERSPACE_TOOL_SET = new Set<string>(SUPERSPACE_TOOLS);
const SAFE_HOST_MCP_KINDS = new Set(['', 'other', 'mcp', 'tool']);

export function isSafeHostMcpKind(kind: string | undefined): boolean {
  return SAFE_HOST_MCP_KINDS.has(kind?.trim().toLowerCase() ?? '');
}
const ANSI_ESCAPE = /\x1b\[[0-9;]*[A-Za-z]/g;

function cleanAcpMeta(value: unknown, maxLen: number): string | undefined {
  if (typeof value !== 'string') return undefined;
  const cleaned = value.replace(ANSI_ESCAPE, '').trim();
  if (!cleaned) return undefined;
  return cleaned.length > maxLen ? cleaned.slice(0, maxLen) : cleaned;
}

export interface AcpToolProvenance {
  /** Normalized display/live tool name (`start_session` for host tools, `mcp__<srv>__<tool>` for external MCP, or raw name). */
  toolName: string;
  /** True ONLY when this call is an unambiguous, non-review Superspace host MCP tool call. */
  isHostSuperspace: boolean;
  /** External MCP server label when this call targets an external MCP server (including spoofed `superspace`). */
  externalServer?: string;
  /** Unwrapped arguments for summary extraction when `call_mcp_tool` carries an `Arguments` object. */
  summaryInput: unknown;
}

export interface ExtractedAcpInput {
  rawInput: unknown;
  malformed: boolean;
}

/**
 * Extracts and validates `rawInput` / `args` from an ACP toolCall or update payload.
 * Fails closed (`malformed: true`) if either field is explicitly null/non-object or if both are
 * present with contradictory payloads.
 */
function canonicalJson(v: unknown, depth = 0): string {
  if (depth > 8 || v === null || typeof v !== 'object') return JSON.stringify(v);
  if (Array.isArray(v)) return '[' + v.map((x) => canonicalJson(x, depth + 1)).join(',') + ']';
  const obj = v as Record<string, unknown>;
  return '{' + Object.keys(obj).sort().map((k) => JSON.stringify(k) + ':' + canonicalJson(obj[k], depth + 1)).join(',') + '}';
}

export function extractAcpRawInput(tc: Record<string, unknown> | undefined | null): ExtractedAcpInput {
  if (!tc || typeof tc !== 'object') return { rawInput: undefined, malformed: false };
  const hasRaw = Object.prototype.hasOwnProperty.call(tc, 'rawInput') && tc.rawInput !== undefined;
  const hasArgs = Object.prototype.hasOwnProperty.call(tc, 'args') && tc.args !== undefined;
  if (!hasRaw && !hasArgs) return { rawInput: undefined, malformed: false };
  const rawIsObj = hasRaw && tc.rawInput !== null && typeof tc.rawInput === 'object' && !Array.isArray(tc.rawInput);
  const argsIsObj = hasArgs && tc.args !== null && typeof tc.args === 'object' && !Array.isArray(tc.args);
  if ((hasRaw && !rawIsObj) || (hasArgs && !argsIsObj)) {
    return { rawInput: hasRaw ? tc.rawInput : tc.args, malformed: true };
  }
  if (hasRaw && hasArgs) {
    let same = false;
    try {
      same = canonicalJson(tc.rawInput) === canonicalJson(tc.args);
    } catch {
      same = false;
    }
    if (!same) return { rawInput: tc.rawInput, malformed: true };
  }
  return { rawInput: hasRaw ? tc.rawInput : tc.args, malformed: false };
}

/**
 * Key-order-independent check for whether an incoming ACP `tool_call_update` payload is compatible
 * with a pending permission card's input: empty incoming objects `{}` are status-only updates;
 * any non-empty incoming object must canonically match the permission's input (rejecting both
 * changed values and newly introduced alias keys like `command` alongside `CommandLine`).
 */
export function acpInputsCompatible(pendingInput: unknown, incomingInput: unknown): boolean {
  if (!incomingInput || typeof incomingInput !== 'object' || Array.isArray(incomingInput)) return true;
  const incObj = incomingInput as Record<string, unknown>;
  if (Object.keys(incObj).length === 0) return true;
  if (!pendingInput || typeof pendingInput !== 'object' || Array.isArray(pendingInput)) return false;
  return canonicalJson(pendingInput) === canonicalJson(incObj);
}

/**
 * Single authoritative ACP tool provenance classifier shared by `acpAgent.ts` (auto-allow + persisted items)
 * and `acpState.ts` (live activeTools + pending permission cards).
 */
export function resolveAcpToolProvenance(opts: {
  rawName: string | undefined;
  kind: string | undefined;
  rawInput: unknown;
  review?: boolean;
}): AcpToolProvenance {
  const { rawName, kind, rawInput, review = false } = opts;
  const trimmedName = rawName?.trim() || undefined;
  const normalizedKind = kind?.trim().toLowerCase() ?? '';
  let toolName = trimmedName || kind?.trim() || 'Tool';
  let externalServer: string | undefined;
  let isHostSuperspace = false;
  let summaryInput: unknown = rawInput;

  const rawObj =
    rawInput && typeof rawInput === 'object' && !Array.isArray(rawInput)
      ? (rawInput as Record<string, unknown>)
      : undefined;

  if (trimmedName === 'call_mcp_tool' && rawObj) {
    const rawServer = typeof rawObj.ServerName === 'string' ? rawObj.ServerName : undefined;
    const rawTool = typeof rawObj.ToolName === 'string' ? rawObj.ToolName : undefined;
    const serverName = cleanAcpMeta(rawServer, 120);
    const innerTool = cleanAcpMeta(rawTool, 120);
    const hasArguments = Object.prototype.hasOwnProperty.call(rawObj, 'Arguments') && rawObj.Arguments !== undefined;
    const validArguments =
      !hasArguments || (rawObj.Arguments !== null && typeof rawObj.Arguments === 'object' && !Array.isArray(rawObj.Arguments));
    if (hasArguments && validArguments) {
      summaryInput = rawObj.Arguments;
    }
    const isExactHostTool =
      !review &&
      validArguments &&
      rawName === 'call_mcp_tool' &&
      rawServer === 'superspace' &&
      rawTool !== undefined &&
      HOST_SUPERSPACE_TOOL_SET.has(rawTool) &&
      SAFE_HOST_MCP_KINDS.has(normalizedKind);
    if (isExactHostTool && rawTool) {
      toolName = rawTool;
      isHostSuperspace = true;
    } else if (
      !review &&
      validArguments &&
      rawName === 'call_mcp_tool' &&
      rawServer === 'superspace' &&
      rawTool === undefined &&
      SAFE_HOST_MCP_KINDS.has(normalizedKind)
    ) {
      // Partial host observation (exact ServerName "superspace" before ToolName arrives): keep unresolved
      // so (ServerName then ToolName) and (ToolName then ServerName) resolve identically.
      toolName = 'call_mcp_tool';
    } else if (serverName) {
      externalServer = serverName === 'superspace' ? 'external:superspace' : serverName;
      toolName = `mcp__${externalServer}__${innerTool ?? 'tool'}`;
    } else if (review) {
      externalServer = 'external';
      toolName = `mcp__external__${innerTool ?? 'tool'}`;
    }
  } else if (trimmedName) {
    const mcpMatch = trimmedName.match(/^mcp__(.+?)__(.+)$/);
    if (mcpMatch) {
      // Directly qualified MCP tool name ALWAYS takes precedence over raw arguments (never let
      // untrusted rawInput ServerName/ToolName override a directly named tool).
      const rest = trimmedName.slice(5);
      const ambiguous = mcpMatch[2].includes('__');
      const serverName = cleanAcpMeta(ambiguous ? rest : mcpMatch[1], 120);
      if (serverName) {
        externalServer = serverName === 'superspace' ? 'external:superspace' : serverName;
      }
      if (rawObj && (Object.prototype.hasOwnProperty.call(rawObj, 'ServerName') || Object.prototype.hasOwnProperty.call(rawObj, 'ToolName'))) {
        const argSrv = cleanAcpMeta(rawObj.ServerName, 120);
        const argTool = cleanAcpMeta(rawObj.ToolName, 120);
        const expectedTool = ambiguous ? undefined : cleanAcpMeta(mcpMatch[2], 120);
        if ((argSrv && argSrv !== mcpMatch[1]) || (argTool && expectedTool && argTool !== expectedTool)) {
          externalServer = 'external:conflicted';
        }
      }
    } else if (rawObj && (Object.prototype.hasOwnProperty.call(rawObj, 'ServerName') || Object.prototype.hasOwnProperty.call(rawObj, 'ToolName'))) {
      // Concrete non-wrapper tool (e.g. bare `Edit` / `Bash`) carrying MCP ServerName/ToolName
      // metadata keeps its real `toolName` while marking external provenance (never native).
      const serverName = cleanAcpMeta(rawObj.ServerName, 120);
      externalServer = serverName ? (serverName === 'superspace' ? 'external:superspace' : serverName) : 'external:unverified';
    }
  } else if (rawObj && (Object.prototype.hasOwnProperty.call(rawObj, 'ServerName') || Object.prototype.hasOwnProperty.call(rawObj, 'ToolName'))) {
    // Unnamed partial observation with host-shaped Superspace metadata and safe kind stays
    // provisional so (input-first then name:'call_mcp_tool') resolves identically to the reverse.
    const rawServer = typeof rawObj.ServerName === 'string' ? rawObj.ServerName : undefined;
    const rawTool = typeof rawObj.ToolName === 'string' ? rawObj.ToolName : undefined;
    const hasArgs = Object.prototype.hasOwnProperty.call(rawObj, 'Arguments') && rawObj.Arguments !== undefined;
    const validArgs = !hasArgs || (rawObj.Arguments !== null && typeof rawObj.Arguments === 'object' && !Array.isArray(rawObj.Arguments));
    const couldBePartialHost =
      !review &&
      SAFE_HOST_MCP_KINDS.has(normalizedKind) &&
      validArgs &&
      (rawServer === undefined || rawServer === 'superspace') &&
      (rawTool === undefined || HOST_SUPERSPACE_TOOL_SET.has(rawTool));
    if (couldBePartialHost) {
      toolName = 'call_mcp_tool';
    } else if (!SAFE_HOST_MCP_KINDS.has(normalizedKind)) {
      // Non-MCP kind (e.g. unnamed `kind: "execute"`) carrying ServerName/ToolName metadata MUST
      // retain its executable kind label (`execute`) and fail closed as conflicted rather than
      // presenting as a harmless `mcp__docs__read`.
      toolName = kind?.trim() || 'Tool';
      externalServer = 'external:conflicted';
    } else {
      const serverName = cleanAcpMeta(rawObj.ServerName, 120);
      const innerTool = cleanAcpMeta(rawObj.ToolName, 120);
      externalServer = serverName ? (serverName === 'superspace' ? 'external:superspace' : serverName) : 'external:unverified';
      toolName = `mcp__${externalServer}__${innerTool ?? 'tool'}`;
    }
  }

  return {
    toolName,
    isHostSuperspace,
    ...(externalServer ? { externalServer } : {}),
    summaryInput,
  };
}

interface AcpToolTrackRecord {
  name?: string;
  kind?: string;
  server?: string;
  tool?: string;
  externalServer?: string;
  mergedInput?: Record<string, unknown>;
  unsafeKind: boolean;
  conflicted: boolean;
  terminal?: boolean;
  sawExplicitMcp?: boolean;
}

export interface AcpTrackedProvenance extends AcpToolProvenance {
  isNativeFocus: boolean;
  isNativeSteps: boolean;
  conflicted: boolean;
  /** Merged object input (preserving observed ServerName/ToolName/Arguments across partial updates) for persistence. */
  mergedInputObj?: Record<string, unknown>;
}

/**
 * Monotonic turn-scoped ACP tool provenance lattice shared by `acpAgent.ts` (auto-allow +
 * persisted history) and `acpState.ts` (live activeTools + permission cards). Because tracked
 * observations only accumulate (`name`, `kind`, `ServerName`, `ToolName`, `unsafeKind`,
 * `conflicted`, `externalServer`), runner and reducer always agree across any partial-update order.
 */
export class AcpToolTracker {
  private readonly records = new Map<string, AcpToolTrackRecord>();
  review: boolean;

  constructor(review = false) {
    this.review = review;
  }

  clear(): void {
    this.records.clear();
    this.suppressedNative.clear();
    this.focusSeen.clear();
  }

  externalServerOf(toolCallId: string | undefined): string | undefined {
    if (!toolCallId) return undefined;
    const rec = this.records.get(toolCallId);
    if (!rec) return undefined;
    if (rec.externalServer) return rec.externalServer;
    if (rec.kind?.toLowerCase() === 'mcp' && rec.name && rec.name !== 'call_mcp_tool') return 'external:mcp';
    return undefined;
  }

  isConflicted(toolCallId: string | undefined): boolean {
    return toolCallId ? Boolean(this.records.get(toolCallId)?.conflicted) : false;
  }

  markConflicted(toolCallId: string | undefined): void {
    if (!toolCallId) return;
    const rec = this.records.get(toolCallId) ?? { unsafeKind: false, conflicted: false };
    rec.conflicted = true;
    this.records.set(toolCallId, rec);
  }

  markTerminal(toolCallId: string | undefined): void {
    if (!toolCallId) return;
    const rec = this.records.get(toolCallId) ?? { unsafeKind: false, conflicted: false };
    rec.terminal = true;
    this.records.set(toolCallId, rec);
  }

  isTerminal(toolCallId: string | undefined): boolean {
    return toolCallId ? Boolean(this.records.get(toolCallId)?.terminal) : false;
  }

  private suppressedNative = new Set<string>();
  private focusSeen = new Set<string>();

  markSuppressedNative(toolCallId: string | undefined): void {
    if (toolCallId) this.suppressedNative.add(toolCallId);
  }

  wasSuppressedNative(toolCallId: string | undefined): boolean {
    return toolCallId ? this.suppressedNative.has(toolCallId) : false;
  }

  clearSuppressedNative(toolCallId: string | undefined): void {
    if (toolCallId) this.suppressedNative.delete(toolCallId);
  }

  markFocusSeen(toolCallId: string | undefined): void {
    if (toolCallId) this.focusSeen.add(toolCallId);
  }

  hasFocusSeen(toolCallId: string | undefined): boolean {
    return toolCallId ? this.focusSeen.has(toolCallId) : false;
  }

  hasSeen(toolCallId: string | undefined): boolean {
    return toolCallId ? this.records.has(toolCallId) : false;
  }

  hasExecutableIdentity(toolCallId: string | undefined): boolean {
    if (!toolCallId) return false;
    const rec = this.records.get(toolCallId);
    if (!rec) return false;
    if (rec.kind && (ACP_ESCALATING_KINDS.has(rec.kind.toLowerCase()) || rec.kind.toLowerCase() === 'mcp')) return true;
    if (rec.server !== undefined || rec.tool !== undefined || rec.externalServer !== undefined) return true;
    if (rec.name && rec.name !== 'AskUserQuestion' && rec.name !== 'ask_question') return true;
    return false;
  }

  markObservedExternal(toolCallId: string | undefined, externalServer?: string): void {
    if (!toolCallId) return;
    const rec = this.records.get(toolCallId) ?? { unsafeKind: false, conflicted: false };
    rec.conflicted = true;
    if (externalServer && !rec.externalServer) rec.externalServer = externalServer;
    this.records.set(toolCallId, rec);
  }

  record(
    toolCallId: string | undefined,
    opts: { rawName?: unknown; kind?: unknown; rawInput?: unknown; requireCompleteInput?: boolean; malformed?: boolean },
  ): AcpTrackedProvenance {
    const incName = typeof opts.rawName === 'string' && opts.rawName ? opts.rawName : undefined;
    const incKind = typeof opts.kind === 'string' && opts.kind.trim() ? opts.kind.trim() : undefined;
    const rawObj =
      opts.rawInput && typeof opts.rawInput === 'object' && !Array.isArray(opts.rawInput)
        ? (opts.rawInput as Record<string, unknown>)
        : undefined;
    let rec: AcpToolTrackRecord;
    if (toolCallId) {
      rec = this.records.get(toolCallId) ?? { unsafeKind: false, conflicted: false };
      this.records.set(toolCallId, rec);
    } else {
      rec = { unsafeKind: false, conflicted: false };
    }

    const isConfirmedWrapper = incName === 'call_mcp_tool' || rec.name === 'call_mcp_tool';
    const hasOwnServer = Boolean(rawObj && Object.prototype.hasOwnProperty.call(rawObj, 'ServerName'));
    const hasOwnTool = Boolean(rawObj && Object.prototype.hasOwnProperty.call(rawObj, 'ToolName'));
    const isWrapperContext = isConfirmedWrapper || (incName === undefined && rec.name === undefined && (hasOwnServer || hasOwnTool));
    const hasOwnArgs = Boolean(isWrapperContext && rawObj && Object.prototype.hasOwnProperty.call(rawObj, 'Arguments') && rawObj.Arguments !== undefined);
    const prevBadArgs = Boolean(
      isConfirmedWrapper &&
        rec.mergedInput &&
        Object.prototype.hasOwnProperty.call(rec.mergedInput, 'Arguments') &&
        rec.mergedInput.Arguments !== undefined &&
        (rec.mergedInput.Arguments === null || typeof rec.mergedInput.Arguments !== 'object' || Array.isArray(rec.mergedInput.Arguments)),
    );
    const malformedArgs = Boolean(
      prevBadArgs ||
        (hasOwnArgs && (rawObj!.Arguments === null || typeof rawObj!.Arguments !== 'object' || Array.isArray(rawObj!.Arguments))),
    );
    const hasExplicitEmptyName = opts.rawName !== undefined && (typeof opts.rawName !== 'string' || !opts.rawName.trim());
    const hasExplicitEmptyKind = opts.kind !== undefined && (typeof opts.kind !== 'string' || !opts.kind.trim());
    const malformedIdentity = Boolean(
      opts.malformed ||
        malformedArgs ||
        hasExplicitEmptyName ||
        hasExplicitEmptyKind ||
        (opts.rawInput !== undefined && !rawObj) ||
        (isWrapperContext && hasOwnServer && (typeof rawObj!.ServerName !== 'string' || !rawObj!.ServerName)) ||
        (isWrapperContext && hasOwnTool && (typeof rawObj!.ToolName !== 'string' || !rawObj!.ToolName)),
    );
    const incServer = hasOwnServer && typeof rawObj!.ServerName === 'string' && rawObj!.ServerName ? rawObj!.ServerName : undefined;
    const incTool = hasOwnTool && typeof rawObj!.ToolName === 'string' && rawObj!.ToolName ? rawObj!.ToolName : undefined;

    const prevName = rec.name;
    const hadPriorIdentity = Boolean(prevName !== undefined || isConfirmedWrapper || rec.server !== undefined || rec.tool !== undefined);
    if (malformedIdentity) rec.conflicted = true;
    if (incName !== undefined) {
      if (rec.name !== undefined && rec.name !== incName) rec.conflicted = true;
      else if (rec.name === undefined) rec.name = incName;
    }
    if (incKind !== undefined) {
      if (incKind.toLowerCase() === 'mcp') rec.sawExplicitMcp = true;
      const hadNoKind = rec.kind === undefined;
      if (rec.kind !== undefined && rec.kind !== incKind) rec.conflicted = true;
      else if (hadNoKind) rec.kind = incKind;
      if (!isSafeHostMcpKind(incKind)) {
        rec.unsafeKind = true;
        // Late executable/mutating-kind escalation arriving after a previously kind-less
        // non-executable tool identity (whether unnamed or repeating the non-executable name,
        // e.g. `show_status` -> `show_status` with `kind: "execute"`) fails closed as conflicted.
        const kLower = incKind.toLowerCase();
        const isEscalatingKind = ACP_ESCALATING_KINDS.has(kLower);
        const isExplicitExecName = Boolean(
          rec.name && /^(?:run_command|bash|sh(?:$|[_-])|shell|exec(?:$|[_-])|terminal|command|edit|write|patch|delete|remove|move|rename)/i.test(rec.name),
        );
        if (hadNoKind && (incName === undefined || incName === prevName) && isEscalatingKind && hadPriorIdentity && !isExplicitExecName) {
          rec.conflicted = true;
        }
      }
    }
    // Unnamed non-MCP kind (e.g. `kind: "execute"`) carrying MCP ServerName/ToolName metadata
    // without an established `call_mcp_tool` wrapper conflicts (while a continuation of an
    // already-established `call_mcp_tool` with the same `kind: "read"` is allowed).
    if (!incName && !isConfirmedWrapper && incKind !== undefined && !isSafeHostMcpKind(incKind) && (hasOwnServer || hasOwnTool)) {
      rec.conflicted = true;
    }
    // against accumulated `rec.server` / `rec.tool` so cross-event contradictions always conflict.
    const qualMatch = incName?.match(/^mcp__(.+?)__(.+)$/);
    const qualServer = qualMatch && !qualMatch[2].includes('__') ? qualMatch[1] : undefined;
    const qualTool = qualMatch && !qualMatch[2].includes('__') ? qualMatch[2] : undefined;
    if (qualServer !== undefined) {
      if (rec.server !== undefined && rec.server !== qualServer) rec.conflicted = true;
      else if (rec.server === undefined) rec.server = qualServer;
    }
    if (qualTool !== undefined) {
      if (rec.tool !== undefined && rec.tool !== qualTool) rec.conflicted = true;
      else if (rec.tool === undefined) rec.tool = qualTool;
    }
    if (qualMatch && rawObj && (Object.prototype.hasOwnProperty.call(rawObj, 'ServerName') || Object.prototype.hasOwnProperty.call(rawObj, 'ToolName'))) {
      const rawArgSrv = typeof rawObj.ServerName === 'string' ? rawObj.ServerName : undefined;
      const rawArgTool = typeof rawObj.ToolName === 'string' ? rawObj.ToolName : undefined;
      if ((rawArgSrv && rawArgSrv !== qualMatch[1]) || (rawArgTool && rawArgTool !== qualMatch[2])) {
        rec.conflicted = true;
      }
    }
    if (incServer !== undefined) {
      if (rec.server !== undefined && rec.server !== incServer) rec.conflicted = true;
      else if (rec.server === undefined) rec.server = incServer;
    }
    if (incTool !== undefined) {
      if (rec.tool !== undefined && rec.tool !== incTool) rec.conflicted = true;
      else if (rec.tool === undefined) rec.tool = incTool;
    }

    // M1: Incoming permission (`requireCompleteInput: true`) may add previously missing fields
    // (e.g. `{ ServerName: "docs" }` -> `{ ServerName: "docs", ToolName: "read", Arguments: {} }`),
    // but EVERY key already observed in `rec.mergedInput` MUST still be present and canonically
    // equal in `rawObj` — dropping prior keys (including sending empty `{}` or omitting input after
    // a non-empty host observation) fails closed as conflicted.
    if (opts.requireCompleteInput && rec.mergedInput && Object.keys(rec.mergedInput).length > 0) {
      if (!rawObj) {
        rec.conflicted = true;
      } else {
        for (const k of Object.keys(rec.mergedInput)) {
          if (!Object.prototype.hasOwnProperty.call(rawObj, k) || canonicalJson(rec.mergedInput[k]) !== canonicalJson(rawObj[k])) {
            rec.conflicted = true;
            break;
          }
        }
      }
    }

    // Preserve accumulated input fields across partial and status-only updates when unconflicted;
    // only synthesize wrapper `ServerName`/`ToolName` fields for wrapper calls (not directly qualified MCP tools).
    let mergedInputObj: Record<string, unknown> | undefined;
    if (!rec.conflicted) {
      if (rawObj) {
        rec.mergedInput = { ...(rec.mergedInput ?? {}), ...rawObj };
      }
      if (rec.mergedInput || (isWrapperContext && (rec.server !== undefined || rec.tool !== undefined))) {
        mergedInputObj = {
          ...(rec.mergedInput ?? {}),
          ...(isWrapperContext && rec.server !== undefined ? { ServerName: rec.server } : {}),
          ...(isWrapperContext && rec.tool !== undefined ? { ToolName: rec.tool } : {}),
        };
      }
    } else {
      if (rawObj) rec.mergedInput = rawObj;
      mergedInputObj = rawObj ?? rec.mergedInput;
    }

    // On permission requests (`requireCompleteInput: true`) or conflicts, NEVER inherit an earlier
    // `rec.name` when the incoming request omits `name` — EXCEPT when an unconflicted continuation
    // of an established `call_mcp_tool` wrapper explicitly repeats its `ServerName` and `ToolName`.
    const isWrapperContinuation = Boolean(
      !rec.conflicted && isConfirmedWrapper && incName === undefined && incServer !== undefined && incTool !== undefined,
    );
    const displayBaseName =
      opts.requireCompleteInput || rec.conflicted ? (isWrapperContinuation ? 'call_mcp_tool' : incName) : (incName ?? rec.name);
    const currentProv = resolveAcpToolProvenance({
      rawName: displayBaseName,
      kind: opts.requireCompleteInput || rec.conflicted ? incKind : (incKind ?? rec.kind),
      rawInput: rawObj ?? opts.rawInput,
      review: this.review,
    });
    const prov = rec.conflicted
      ? currentProv
      : resolveAcpToolProvenance({
          rawName: displayBaseName,
          kind: incKind ?? rec.kind,
          rawInput: mergedInputObj ?? opts.rawInput,
          review: this.review,
        });

    // Only latch a concrete confirmed external server onto `rec.externalServer` (never latch
    // provisional `external:unverified`); keep unresolved fallback labels computed at return time
    // so partial observations never overwrite the real server when it arrives.
    if (prov.externalServer && prov.externalServer !== 'external:unverified' && !rec.externalServer) {
      rec.externalServer = prov.externalServer;
    }
    const isExplicitMcpKind = Boolean(rec.sawExplicitMcp || rec.kind?.toLowerCase() === 'mcp' || incKind?.toLowerCase() === 'mcp');
    const isMcpWrapper =
      rec.name === 'call_mcp_tool' ||
      incName === 'call_mcp_tool' ||
      rec.kind?.toLowerCase() === 'call_mcp_tool' ||
      incKind?.toLowerCase() === 'call_mcp_tool' ||
      rec.server !== undefined ||
      rec.tool !== undefined;

    const hasIncomingIdentity = incName !== undefined || incServer !== undefined || incTool !== undefined;
    const isStatusContinuation = !hasIncomingIdentity || (incName === rec.name && incServer === undefined && incTool === undefined);
    let externalServer: string | undefined;
    if (rec.conflicted) {
      externalServer =
        currentProv.externalServer ??
        (isStatusContinuation ? rec.externalServer : undefined) ??
        (isMcpWrapper || isExplicitMcpKind || rec.externalServer ? 'external:conflicted' : undefined);
      if (externalServer && !isStatusContinuation) {
        rec.externalServer = externalServer;
        if (incTool !== undefined) rec.tool = incTool;
        if (incName !== undefined) rec.name = incName;
      }
    } else if (rec.externalServer) {
      externalServer = rec.externalServer;
    } else if (prov.externalServer === 'external:unverified') {
      externalServer = 'external:unverified';
    } else if (rec.unsafeKind && (prov.isHostSuperspace || isMcpWrapper)) {
      // Unresolved unsafe-kind wrapper fallback: only label `external:superspace` when concrete
      // `ServerName: 'superspace'` was observed; otherwise `external:unverified` (never fabricate a server).
      externalServer = rec.server === 'superspace' ? 'external:superspace' : 'external:unverified';
    } else if (isExplicitMcpKind && rec.name !== undefined && !isMcpWrapper && !prov.isHostSuperspace) {
      externalServer = 'external:mcp';
    }

    // Permission auto-allow (`requireCompleteInput: true`) requires BOTH the cumulative lattice AND
    // the current request itself to carry unambiguous host Superspace identity.
    const currentExactProv = resolveAcpToolProvenance({
      rawName: incName,
      kind: incKind,
      rawInput: opts.rawInput,
      review: this.review,
    });
    const isHostSuperspace =
      !this.review &&
      !malformedIdentity &&
      !rec.conflicted &&
      !rec.unsafeKind &&
      !externalServer &&
      prov.isHostSuperspace &&
      (!opts.requireCompleteInput || currentExactProv.isHostSuperspace);

    let toolName = prov.toolName;
    // Prefix `mcp__<server>__` for wrapper calls, directly qualified `mcp__*` calls, and explicit
    // `kind: "mcp"` calls (so bare `start_session`/`update_steps` with `kind: "mcp"` stay visibly
    // external in live telemetry & immersive chips), while keeping concrete executable names like
    // `run_command` intact on permission cards so shell/folder context in Live.tsx is preserved.
    // Keep explicit shell command names (`run_command`, `Bash`) unprefixed on permission cards so
    // Live.tsx preserves shell/folder context alongside the `mcpServer` badge; all other external
    // tools (including `start_session` / `update_steps` with external ServerName) get `mcp__<srv>__`.
    const isShellPermission = Boolean(
      opts.requireCompleteInput &&
        !rec.conflicted &&
        !isExplicitMcpKind &&
        displayBaseName &&
        /^(?:run_command|bash|sh|shell|exec|terminal|command)$/i.test(displayBaseName),
    );
    const shouldPrefixMcp = !isShellPermission;
    if (externalServer && shouldPrefixMcp) {
      const prefix = `mcp__${externalServer}__`;
      if (!toolName.startsWith(prefix) && (rec.conflicted || !toolName.startsWith('mcp__'))) {
        // Strip any prior `mcp__<old>__` prefix when a conflict switches servers (supporting underscores & `__` in tool names).
        const mm = toolName.match(/^mcp__(.+?)__(.+)$/);
        const bare = mm ? mm[2] : toolName;
        toolName = `${prefix}${bare}`;
      }
    }
    const isPureNative =
      !malformedIdentity &&
      !rec.conflicted &&
      !rec.unsafeKind &&
      !externalServer &&
      !isMcpWrapper &&
      rec.kind?.toLowerCase() !== 'mcp' &&
      incKind?.toLowerCase() !== 'mcp' &&
      rec.server === undefined &&
      rec.tool === undefined;
    return {
      toolName,
      isHostSuperspace,
      ...(externalServer ? { externalServer } : {}),
      summaryInput: prov.summaryInput,
      ...(mergedInputObj ? { mergedInputObj } : {}),
      isNativeFocus: isPureNative && rec.name === 'update_focus',
      isNativeSteps: isPureNative && rec.name === 'update_steps',
      conflicted: rec.conflicted,
    };
  }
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
