// Claude Code through Anthropic's Claude Agent SDK, inside a session's runner (server/runner.ts).
// The SDK starts the installed `claude` (never its own bundled one) with the scrubbed environment,
// speaks its stream-json protocol, and hands permission prompts, questions and plans to
// canUseTool; they wait here, in the runner, for Oskar's answer, so they survive host restarts.
//
// Everything that passes is logged in the shape Claude Code's stream-json uses, so the host's
// reducer (streamState.ts) reads new logs and those from before the SDK alike. What claude
// writes is logged as it comes off the wire, before the SDK reads it, so the log keeps its
// order: a prompt never lands ahead of the turn's result that came before it (the SDK hands
// prompts over at once but yields other messages later). Oskar's messages and answers and
// Superspace's own requests are `in` lines; the outcomes of Superspace's requests are logged as
// `control_response`s under Superspace's ids, in place of the SDK's own.

import { lstatSync, readlinkSync, realpathSync } from 'node:fs';
import { basename, dirname, isAbsolute, join, resolve } from 'node:path';
import { PassThrough } from 'node:stream';
import { randomUUID } from 'node:crypto';
import { query, type CanUseTool, type McpSdkServerConfigWithInstance, type Options, type PermissionResult, type SDKUserMessage, type SpawnOptions, type SpawnedProcess } from '@anthropic-ai/claude-agent-sdk';
import { PERMISSION_MODES, type PermissionMode } from '../shared/types.ts';
import type { AgentIO, AgentRun } from './backends.ts';
import { claudePermissionMode, type ClaudeLaunch } from './claude.ts';
import { lines, type Launch } from './runner.ts';
import { ALLOWED, sanitizeToolAnswerImages, SERVER, superspaceTools, type ToolAnswer } from './agentTools.ts';
import { acpSeatbeltProfile } from './acp.ts';
import { TOOL_CALL, TOOL_DONE } from './streamState.ts';

/** How long a Superspace tool call waits for the host (which may be restarting) before giving up. */
const TOOL_WAIT_MS = Number(process.env.SUPERSPACE_TOOL_WAIT_MS) || 10 * 60_000;

/** The request id the log gives a runner's start; the reducer begins afresh there. */
export const INIT_ID = 'superspace-init';

const READ_ONLY_TOOLS = new Set(['read', 'glob', 'grep', 'ls', 'view', 'list', 'find']);
const SHELL_TOOLS = new Set(['bash', 'shell', 'exec', 'terminal', 'run_command']);
const COMMAND_KEYS = new Set(['command', 'cmd', 'script']);
const BODY_KEYS = new Set(['content', 'new_string', 'old_string', 'new_source', 'patch', 'diff']);

function stripTrailingSlash(p: string): string {
  return p.length > 1 && p.endsWith('/') ? p.replace(/\/+$/, '') || '/' : p;
}

/**
 * Resolves symlinks (including dangling leaf symlinks and existing ancestors such as macOS
 * `/var` -> `/private/var`) so symlink escapes and `..` traversals cannot bypass guarded paths.
 */
function canonicalPath(p: string, depth = 0): string {
  const resolved = stripTrailingSlash(resolve(p));
  let cur = resolved;
  const tail: string[] = [];
  for (;;) {
    try {
      const st = lstatSync(cur);
      if (st.isSymbolicLink() && depth < 16) {
        const target = readlinkSync(cur);
        const next = isAbsolute(target) ? target : resolve(dirname(cur), target);
        const combined = tail.length ? join(next, ...tail.reverse()) : next;
        return canonicalPath(combined, depth + 1);
      }
      const real = realpathSync(cur);
      return stripTrailingSlash(tail.length ? join(real, ...tail.reverse()) : real);
    } catch {
      const parent = dirname(cur);
      if (parent === cur) return resolved;
      tail.push(basename(cur));
      cur = parent;
    }
  }
}

function expandGuarded(paths: string[]): string[] {
  const out = new Set<string>();
  for (const raw of paths) {
    if (!raw || typeof raw !== 'string') continue;
    const norm = stripTrailingSlash(resolve(raw));
    out.add(norm);
    out.add(canonicalPath(norm));
  }
  return [...out];
}

function expandHome(raw: string): string {
  const home = process.env.HOME;
  if (!home) return raw;
  let out = raw;
  if (out === '~') out = home;
  else if (out.startsWith('~/')) out = join(home, out.slice(2));
  return out.replace(/\$\{HOME\}(?=\/|$)/g, home).replace(/\$HOME(?=\/|$)/g, home);
}

const MAX_ACTIVE_CWDS = 8;
const MAX_SHELL_TOKENS = 256;

function stripGlobTail(raw: string): string {
  const idx = raw.search(/[*?[\]]/);
  if (idx < 0) return raw;
  const prefix = raw.slice(0, idx);
  if (!prefix) return '';
  return prefix.endsWith('/') ? stripTrailingSlash(prefix) : stripTrailingSlash(dirname(prefix));
}

function matchCandidate(
  raw: string,
  cwds: string[],
  dirs: string[],
  files: string[],
): { kind: 'folder' | 'file'; matched: string } | undefined {
  const trimmed = expandHome(raw.trim());
  if (!trimmed) return undefined;
  const probes = [trimmed];
  const globBase = stripGlobTail(trimmed);
  if (globBase && globBase !== trimmed) probes.push(globBase);
  for (const probe of probes) {
    const candidates: string[] = [];
    if (isAbsolute(probe)) {
      candidates.push(probe);
    } else {
      for (const c of cwds) candidates.push(resolve(c, probe));
    }
    for (const cand of candidates) {
      const resolved = stripTrailingSlash(resolve(cand));
      const canonical = canonicalPath(resolved);
      for (const v of resolved === canonical ? [resolved] : [resolved, canonical]) {
        for (const d of dirs) {
          if (d === '/' || v === d || v.startsWith(d + '/')) return { kind: 'folder', matched: d };
        }
        for (const f of files) {
          if (v === f) return { kind: 'file', matched: f };
        }
      }
    }
  }
  return undefined;
}

/** Extracts shell tokens preserving quoted paths while also exposing embedded path literals (bounded). */
function shellTokens(command: string): string[] {
  const tokens: string[] = [];
  const push = (t: string) => {
    if (t && tokens.length < MAX_SHELL_TOKENS) tokens.push(t);
  };
  const regex = /"([^"\\]*(?:\\.[^"\\]*)*)"|'([^']*)'|([^\s;|&()<>`\n\r\t]+)/g;
  let match: RegExpExecArray | null;
  while ((match = regex.exec(command)) !== null && tokens.length < MAX_SHELL_TOKENS) {
    if (match[1] !== undefined) {
      const unescaped = match[1].replace(/\\(["\\$`])/g, '$1');
      push(unescaped);
      for (const sub of unescaped.split(/[\s;|&()<>`\n\r\t"',=]+/)) push(sub);
    } else if (match[2] !== undefined) {
      push(match[2]);
      for (const sub of match[2].split(/[\s;|&()<>`\n\r\t"',=]+/)) push(sub);
    } else if (match[3] !== undefined) {
      push(match[3]);
    }
  }
  return tokens;
}

function checkShellCommand(
  command: string,
  cwds: string[],
  dirs: string[],
  files: string[],
): { kind: 'folder' | 'file'; matched: string } | undefined {
  const tokens = shellTokens(command);
  const activeCwdSet = new Set<string>(cwds.slice(0, MAX_ACTIVE_CWDS));
  for (let i = 0; i < tokens.length; i++) {
    const tok = tokens[i]!;
    const activeCwds = [...activeCwdSet];
    // Track `cd <dir>` with strict deduplication and cap to prevent exponential expansion.
    if (tok === 'cd' && activeCwdSet.size < MAX_ACTIVE_CWDS) {
      let nextIdx = i + 1;
      while (nextIdx < tokens.length && tokens[nextIdx]!.startsWith('-')) nextIdx++;
      const dirArg = tokens[nextIdx];
      if (dirArg) {
        const expanded = expandHome(dirArg);
        if (isAbsolute(expanded)) {
          activeCwdSet.add(stripTrailingSlash(resolve(expanded)));
        } else {
          for (const base of activeCwds) {
            if (activeCwdSet.size >= MAX_ACTIVE_CWDS) break;
            activeCwdSet.add(stripTrailingSlash(resolve(base, expanded)));
          }
        }
      }
    }
    const hit = matchCandidate(tok, activeCwds, dirs, files);
    if (hit) return hit;
    const eq = tok.indexOf('=');
    if (eq > 0 && eq < tok.length - 1) {
      const rhsHit = matchCandidate(tok.slice(eq + 1), activeCwds, dirs, files);
      if (rhsHit) return rhsHit;
    }
  }
  return undefined;
}

/**
 * Wraps the spawned `claude` binary in macOS Seatbelt (`sandbox-exec -p`) when guarded paths or
 * files are configured, enforcing filesystem isolation at the OS kernel layer across all child
 * interpreters (python3, node, bash, compiled binaries, wildcards, and symlinks).
 */
export const REVIEW_DISALLOWED_TOOLS = ['Edit', 'Write', 'NotebookEdit', 'ExitPlanMode', 'AskUserQuestion', 'Bash'] as const;

export function claudeSpawnSpec(
  command: string,
  args: string[],
  guardedPaths: string[] = [],
  guardedFiles: string[] = [],
  platform: NodeJS.Platform = process.platform,
  readOnlyDirs: string[] = [],
): { command: string; args: string[]; seatbelt?: string } {
  const seatbelt = platform === 'darwin' ? acpSeatbeltProfile(guardedPaths, guardedFiles, readOnlyDirs) : undefined;
  if (!seatbelt) return { command, args };
  return { command: '/usr/bin/sandbox-exec', args: ['-p', seatbelt, command, ...args], seatbelt };
}

/**
 * Pure defense-in-depth PreToolUse guard: inspects tool inputs (paths, nested path fields, and
 * shell command tokens) with `path.resolve` + `realpathSync` to block access to guarded folders
 * and writes/edits/shell commands targeting guarded files.
 */
export function checkGuardedToolCall(
  toolName: string,
  toolInput: unknown,
  cwd: string | undefined,
  guardedPaths: string[] = [],
  guardedFiles: string[] = [],
): { blocked: boolean; reason?: string } {
  const dirs = expandGuarded(guardedPaths);
  const checkFiles = !READ_ONLY_TOOLS.has(toolName.toLowerCase());
  const files = checkFiles ? expandGuarded(guardedFiles) : [];
  if (!dirs.length && !files.length) return { blocked: false };

  const cwds: string[] = [];
  if (cwd && typeof cwd === 'string') cwds.push(stripTrailingSlash(resolve(cwd)));
  if (toolInput && typeof toolInput === 'object') {
    const inp = toolInput as Record<string, unknown>;
    for (const k of ['cwd', 'working_directory', 'directory']) {
      if (typeof inp[k] === 'string' && inp[k].trim()) {
        const expanded = expandHome(inp[k].trim());
        if (isAbsolute(expanded)) cwds.push(stripTrailingSlash(resolve(expanded)));
        else if (cwds[0]) cwds.push(stripTrailingSlash(resolve(cwds[0], expanded)));
      }
    }
  }

  const isShellTool = SHELL_TOOLS.has(toolName.toLowerCase());
  let visited = 0;

  const inspect = (val: unknown, key: string | undefined, depth: number): { kind: 'folder' | 'file'; matched: string } | undefined => {
    if (depth > 6 || ++visited > 400 || val == null) return undefined;
    if (typeof val === 'string') {
      const k = key?.toLowerCase();
      if (k && BODY_KEYS.has(k)) return undefined;
      if ((k && COMMAND_KEYS.has(k)) || isShellTool) {
        return checkShellCommand(val, cwds, dirs, files) ?? matchCandidate(val, cwds, dirs, files);
      }
      return matchCandidate(val, cwds, dirs, files);
    }
    if (Array.isArray(val)) {
      for (const item of val) {
        const hit = inspect(item, key, depth + 1);
        if (hit) return hit;
      }
      return undefined;
    }
    if (typeof val === 'object') {
      for (const [k, v] of Object.entries(val as Record<string, unknown>)) {
        const hit = inspect(v, k, depth + 1);
        if (hit) return hit;
      }
    }
    return undefined;
  };

  const hit = inspect(toolInput, undefined, 0);
  if (!hit) return { blocked: false };
  return {
    blocked: true,
    reason: `Blocked by Superspace guard: ${toolName} cannot access guarded ${hit.kind} (${hit.matched}).`,
  };
}

/**
 * The SDK options for a launch. Everything that matters for Oskar's plan and his approvals is
 * explicit here: the installed claude, the scrubbed environment, a mode Superspace offers,
 * prompts through canUseTool, and Claude Code's own system prompt.
 * Never enables `allowDangerouslySkipPermissions` or `bypassPermissions`: `super` runs over
 * `'acceptEdits'` + runner-owned `canUseTool` so all 5 modes switch immediately mid-turn while
 * preserving PreToolUse guarded-path hooks, macOS Seatbelt, and clarifying-question prompts.
 */
export function sdkOptions(launch: Launch, env: NodeJS.ProcessEnv, canUseTool: CanUseTool, spawn: (options: SpawnOptions) => SpawnedProcess, tools?: McpSdkServerConfigWithInstance): Options {
  const o = launch.options as ClaudeLaunch;
  // Without a path the SDK would quietly run its own bundled claude.
  if (typeof launch.bin !== 'string' || !launch.bin.trim()) throw new Error('No claude to run');
  const isReview = o.review === true;
  if (!PERMISSION_MODES.includes(o.permissionMode)) throw new Error(`Superspace never starts claude in ${String(o.permissionMode)} mode`);
  const effectiveMode: PermissionMode = isReview ? 'plan' : o.permissionMode;
  const guardedPaths = o.guardedPaths?.filter(Boolean) ?? [];
  const guardedFiles = o.guardedFiles?.filter(Boolean) ?? [];
  const hooks: Options['hooks'] =
    guardedPaths.length || guardedFiles.length
      ? {
          PreToolUse: [
            {
              hooks: [
                async (input) => {
                  if (input.hook_event_name !== 'PreToolUse') return {};
                  const verdict = checkGuardedToolCall(input.tool_name, input.tool_input, input.cwd || launch.cwd, guardedPaths, guardedFiles);
                  if (!verdict.blocked) return {};
                  return {
                    hookSpecificOutput: {
                      hookEventName: 'PreToolUse',
                      permissionDecision: 'deny',
                      permissionDecisionReason: verdict.reason ?? 'Blocked by Superspace guard.',
                    },
                  };
                },
              ],
            },
          ],
        }
      : undefined;
  return {
    pathToClaudeCodeExecutable: launch.bin,
    cwd: launch.cwd,
    env,
    permissionMode: claudePermissionMode(effectiveMode),
    canUseTool,
    includePartialMessages: true,
    // Without this the SDK gives claude an empty system prompt.
    systemPrompt: { type: 'preset', preset: 'claude_code' },
    ...(o.model ? { model: o.model } : {}),
    ...(o.effort ? { effort: o.effort } : {}),
    ...(o.settings ? { settings: o.settings } : {}),
    ...(hooks ? { hooks } : {}),
    ...(o.sessionId ? { sessionId: o.sessionId } : {}),
    ...(o.resume ? { resume: o.resume } : {}),
    ...(o.forkSession ? { forkSession: true } : {}),
    // Read-only second-opinion audits get zero Superspace MCP tools and strictly disallow write/shell/escalation tools.
    ...(isReview
      ? { disallowedTools: [...REVIEW_DISALLOWED_TOOLS] }
      : tools
        ? { mcpServers: { [SERVER]: tools }, allowedTools: ALLOWED }
        : {}),
    // Claude Code's own flags with no SDK option: echo each message once claude reads it (that
    // echo is what makes it delivered), and make a new worktree.
    extraArgs: { 'replay-user-messages': null, ...(o.worktree && !isReview ? { worktree: null } : {}) },
    spawnClaudeCodeProcess: spawn,
  };
}

/** Messages for the SDK, in order, until closed. `onDrained` runs once the SDK has taken (and written) the last one. */
class Inbox implements AsyncIterable<SDKUserMessage> {
  private items: SDKUserMessage[] = [];
  private wake?: () => void;
  private turnActive = false;
  private awaitingCheckpoint = false;
  private checkpointTimer?: NodeJS.Timeout;
  closed = false;
  onDrained?: () => void;

  push(item: SDKUserMessage): boolean {
    if (this.closed) return false;
    this.items.push(item);
    this.wake?.();
    return true;
  }

  private armCheckpointFallback(): void {
    clearTimeout(this.checkpointTimer);
    // Idle-host fallback (reset every 2s by host `checkpoint_wait` heartbeats while capture runs)
    // so slow captures/leases never release prematurely while an offline host never deadlocks.
    this.checkpointTimer = setTimeout(() => this.releaseCheckpoint(), 15_000);
    this.checkpointTimer.unref();
  }

  onTurnCompleted(): void {
    this.turnActive = false;
    // Arm the checkpoint barrier unconditionally after every completed turn (even if no follow-up
    // message is queued yet) so a message arriving milliseconds later cannot race capture.
    if (!this.closed) {
      this.awaitingCheckpoint = true;
      this.armCheckpointFallback();
    } else {
      this.wake?.();
    }
  }

  extendCheckpointWait(): void {
    if (this.awaitingCheckpoint && !this.closed) this.armCheckpointFallback();
  }

  releaseCheckpoint(): void {
    clearTimeout(this.checkpointTimer);
    this.checkpointTimer = undefined;
    if (!this.awaitingCheckpoint) return;
    this.awaitingCheckpoint = false;
    this.wake?.();
  }

  close(): void {
    this.closed = true;
    clearTimeout(this.checkpointTimer);
    this.checkpointTimer = undefined;
    this.awaitingCheckpoint = false;
    this.wake?.();
  }

  async *[Symbol.asyncIterator](): AsyncIterator<SDKUserMessage> {
    for (;;) {
      while (this.items.length && !this.turnActive && !this.awaitingCheckpoint) {
        this.turnActive = true;
        yield this.items.shift()!;
      }
      if (this.closed) return this.onDrained?.();
      await new Promise<void>((r) => (this.wake = r));
      this.wake = undefined;
    }
  }
}

const messageOf = (err: unknown) => (err instanceof Error ? err.message : String(err));

export function runClaude(launch: Launch, env: NodeJS.ProcessEnv, io: AgentIO): AgentRun {
  const inbox = new Inbox();
  // Prompts waiting for Oskar, by request id (retaining toolName & input so switching to Super
  // mid-turn can immediately unblock and allow pending executable permission prompts).
  const waiting = new Map<
    string,
    { resolve: (result: PermissionResult | null) => void; toolName: string; input: Record<string, unknown> }
  >();

  const launchOpts = launch.options as ClaudeLaunch;
  const isReview = launchOpts.review === true;
  const launchedMode: PermissionMode = isReview ? 'plan' : launchOpts.permissionMode;
  let currentMode: PermissionMode = launchedMode;
  const guardedPaths = launchOpts.guardedPaths?.filter(Boolean) ?? [];
  const guardedFiles = launchOpts.guardedFiles?.filter(Boolean) ?? [];
  const isInteractivePrompt = (toolName: string) => toolName === 'AskUserQuestion' || toolName === 'ExitPlanMode';

  const retiredRequestIds = new Set<string>();
  // The request itself was logged off the wire (see spawn); here it waits for Oskar, auto-denies in
  // review mode or on malformed/duplicate requests, or auto-allows unguarded executable tools in Super mode.
  const canUseTool: CanUseTool = (toolName, input, o) => {
    if (isReview) {
      retiredRequestIds.add(o.requestId);
      const deny: PermissionResult = { behavior: 'deny', message: 'Read-only second opinion: not available.' };
      io.log({ dir: 'in', by: 'runner', msg: { type: 'control_response', matched: true, response: { subtype: 'success', request_id: o.requestId, response: deny } } });
      return Promise.resolve(deny);
    }
    if (typeof toolName !== 'string' || !toolName.trim() || retiredRequestIds.has(o.requestId) || waiting.has(o.requestId)) {
      retiredRequestIds.add(o.requestId);
      const prev = waiting.get(o.requestId);
      if (prev) {
        waiting.delete(o.requestId);
        prev.resolve({ behavior: 'deny', message: 'Duplicate permission request invalidated.' });
      }
      const deny: PermissionResult = { behavior: 'deny', message: 'Invalid or duplicate tool request.' };
      io.log({ dir: 'in', by: 'runner', msg: { type: 'control_response', matched: true, response: { subtype: 'success', request_id: o.requestId, response: deny } } });
      return Promise.resolve(deny);
    }
    if (currentMode === 'super' && !isInteractivePrompt(toolName)) {
      if (guardedPaths.length || guardedFiles.length) {
        const verdict = checkGuardedToolCall(toolName, input, launch.cwd, guardedPaths, guardedFiles);
        if (verdict.blocked) {
          retiredRequestIds.add(o.requestId);
          const deny: PermissionResult = { behavior: 'deny', message: verdict.reason ?? 'Blocked by Superspace guard.' };
          io.log({ dir: 'in', by: 'runner', msg: { type: 'control_response', matched: true, response: { subtype: 'success', request_id: o.requestId, response: deny } } });
          return Promise.resolve(deny);
        }
      }
      retiredRequestIds.add(o.requestId);
      const allow: PermissionResult = { behavior: 'allow', updatedInput: input };
      io.log({ dir: 'in', by: 'runner', msg: { type: 'control_response', matched: true, response: { subtype: 'success', request_id: o.requestId, response: allow } } });
      return Promise.resolve(allow);
    }
    return new Promise((resolve) => {
      waiting.set(o.requestId, { resolve, toolName, input });
      // Claude Code withdrew it (its turn was stopped): nothing is sent back for it.
      o.signal.addEventListener('abort', () => (waiting.delete(o.requestId), retiredRequestIds.add(o.requestId), resolve(null)), { once: true });
    });
  };

  // claude's output, logged line by line as it arrives, then passed on to the SDK unchanged.
  let drainedResolve!: () => void;
  const drained = new Promise<void>((r) => (drainedResolve = r));
  let activeChild: ReturnType<AgentIO['spawn']> | undefined;
  let quarantined = false;
  const quarantineUnexpectedBypass = (detail: string) => {
    if (quarantined) return;
    quarantined = true;
    io.log({ dir: 'out', msg: { type: 'system', subtype: 'error', error: detail } });
    inbox.close();
    try {
      activeChild?.kill('SIGTERM');
    } catch {
      // Already exited.
    }
  };
  const spawn = (s: SpawnOptions): SpawnedProcess => {
    const o = launch.options as ClaudeLaunch;
    const roDirs = o.review ? (o.readOnlyDirs?.length ? o.readOnlyDirs : launch.cwd ? [launch.cwd] : []) : [];
    const spec = claudeSpawnSpec(s.command, s.args, o.guardedPaths, o.guardedFiles, process.platform, roDirs);
    const child = io.spawn(spec.command, spec.args, s.cwd, s.env);
    activeChild = child;
    // Stopping: once the SDK has written every message, claude's input ends at once, as it did
    // before the SDK (the SDK itself would wait for the turn, and any prompt in it, to end).
    inbox.onDrained = () => child.stdin.end();
    const stdout = new PassThrough();
    child.stdout.setEncoding('utf8');
    child.stdout.on(
      'data',
      lines((line) => {
        let msg: any;
        try {
          msg = JSON.parse(line);
        } catch {
          msg = undefined;
        }
        // Fail-closed quarantine: Superspace never runs Claude in bypassPermissions mode; if external
        // settings ever inject bypassPermissions, terminate the runner immediately.
        if (
          msg &&
          typeof msg === 'object' &&
          msg.type === 'system' &&
          (msg.subtype === 'init' || msg.subtype === 'status') &&
          msg.permissionMode === 'bypassPermissions'
        ) {
          quarantineUnexpectedBypass('Unexpected bypassPermissions mode detected; stopping session.');
          return;
        }
        // Answers to the SDK's own requests are logged under Superspace's ids instead (below).
        if (msg && typeof msg === 'object' && msg.type !== 'keep_alive' && msg.type !== 'control_response') io.log({ dir: 'out', msg });
        if (msg && typeof msg === 'object' && msg.type === 'result') inbox.onTurnCompleted();
        stdout.write(line + '\n');
      }),
    );
    child.stdout.on('end', () => {
      stdout.end();
      drainedResolve();
    });
    return {
      stdin: child.stdin,
      stdout,
      get killed() {
        return child.killed;
      },
      get exitCode() {
        return child.exitCode;
      },
      get signalCode() {
        return child.signalCode;
      },
      kill: (signal) => child.kill(signal),
      on: (event: 'exit' | 'error', listener: (...args: any[]) => void) => void child.on(event, listener),
      once: (event: 'exit' | 'error', listener: (...args: any[]) => void) => void child.once(event, listener),
      off: (event: 'exit' | 'error', listener: (...args: any[]) => void) => void child.off(event, listener),
    } as SpawnedProcess;
  };

  // Superspace's tools: each call is logged, and waits for the host's answer (toolResult).
  const calls = new Map<string, (answer: ToolAnswer) => void>();
  const tools = superspaceTools(
    (tool, args, signal) =>
      new Promise((resolve) => {
        const id = randomUUID();
        calls.set(id, resolve);
        io.log({ dir: 'meta', msg: { type: TOOL_CALL, id, tool, args } });
        // Given up on (too long, or its turn was stopped): marked done, so a host that comes back later never carries it out.
        const giveUp = (text: string) => {
          if (!calls.delete(id)) return;
          io.log({ dir: 'meta', msg: { type: TOOL_DONE, id, expired: true } });
          resolve({ text, error: true });
        };
        setTimeout(() => giveUp('Superspace did not answer in time, and won’t do it now. Check list_sessions before trying again.'), TOOL_WAIT_MS).unref();
        signal?.addEventListener('abort', () => giveUp('Stopped.'), { once: true });
      }),
  );

  io.log({
    dir: 'in',
    by: 'runner',
    msg: { type: 'control_request', request_id: INIT_ID, request: { subtype: 'initialize', permissionMode: launchedMode, ...(isReview ? { review: true } : {}) } },
  });
  const q = query({ prompt: inbox, options: sdkOptions(launch, env, canUseTool, spawn, isReview ? undefined : tools) });
  q.initializationResult().then(
    (response) => {
      const initMode = (response as { current_permission_mode?: unknown } | undefined)?.current_permission_mode;
      if (initMode === 'bypassPermissions') {
        const reason = 'Unexpected bypassPermissions mode reported during Claude initialization; stopping session.';
        quarantineUnexpectedBypass(reason);
        io.log({ dir: 'out', msg: { type: 'control_response', response: { subtype: 'error', request_id: INIT_ID, error: reason } } });
        return;
      }
      io.log({ dir: 'out', msg: { type: 'control_response', response: { subtype: 'success', request_id: INIT_ID, response } } });
    },
    (err) => io.log({ dir: 'out', msg: { type: 'control_response', response: { subtype: 'error', request_id: INIT_ID, error: messageOf(err) } } }),
  );
  // Read to the end (already logged off the wire), so the SDK never holds on to them.
  void (async () => {
    try {
      for await (const _ of q);
    } catch {
      // The process ended; the runner logs how.
    }
  })();

  const outcome = (requestId: string, done: Promise<unknown>) =>
    done.then(
      (response) => io.log({ dir: 'out', msg: { type: 'control_response', response: { subtype: 'success', request_id: requestId, response: response ?? {} } } }),
      (err) => io.log({ dir: 'out', msg: { type: 'control_response', response: { subtype: 'error', request_id: requestId, error: messageOf(err) } } }),
    );

  return {
    drained,
    send(msg, by, cid) {
      const m = { type: 'user', uuid: msg?.uuid, message: msg?.message, parent_tool_use_id: null } as SDKUserMessage;
      if (inbox.push(m)) io.log({ dir: 'in', msg: m, by, cid });
    },
    answer(requestId, response, by) {
      const r = response as PermissionResult;
      const result: PermissionResult = r?.behavior === 'allow' ? r : { behavior: 'deny', message: typeof (r as any)?.message === 'string' ? (r as any).message : 'Denied in Superspace.' };
      retiredRequestIds.add(requestId);
      const entry = waiting.get(requestId);
      waiting.delete(requestId);
      const matched = Boolean(entry);
      if (entry) entry.resolve(result);
      // Logged even when nothing waits any more so stale cards clear, with `matched` reflecting actual delivery.
      io.log({ dir: 'in', by, msg: { type: 'control_response', matched, response: { subtype: 'success', request_id: requestId, response } } });
    },
    control(requestId, request, by) {
      io.log({ dir: 'in', by, msg: { type: 'control_request', request_id: requestId, request } });
      const run = async () => {
        switch (request.subtype) {
          case 'set_permission_mode': {
            const nextMode = request.mode as PermissionMode;
            if (!PERMISSION_MODES.includes(nextMode)) throw new Error('Superspace does not offer that mode');
            if (isReview && nextMode !== 'plan') throw new Error('Second-opinion sessions are locked to read-only mode');
            const prevMode = currentMode;
            const prevWire = claudePermissionMode(prevMode);
            const nextWire = claudePermissionMode(nextMode);
            if (prevWire !== nextWire) {
              await q.setPermissionMode(nextWire);
            }
            currentMode = nextMode;
            // Entering Super mid-turn immediately unblocks and allows any pending non-question,
            // non-plan, unguarded executable permission prompts already waiting on screen.
            if (nextMode === 'super') {
              for (const [reqId, entry] of [...waiting.entries()]) {
                if (typeof entry.toolName !== 'string' || !entry.toolName.trim()) {
                  waiting.delete(reqId);
                  retiredRequestIds.add(reqId);
                  const deny: PermissionResult = { behavior: 'deny', message: 'Invalid tool request: missing tool name.' };
                  entry.resolve(deny);
                  io.log({ dir: 'in', by, msg: { type: 'control_response', matched: true, response: { subtype: 'success', request_id: reqId, response: deny } } });
                  continue;
                }
                if (isInteractivePrompt(entry.toolName)) continue;
                if (guardedPaths.length || guardedFiles.length) {
                  const verdict = checkGuardedToolCall(entry.toolName, entry.input, launch.cwd, guardedPaths, guardedFiles);
                  if (verdict.blocked) continue;
                }
                waiting.delete(reqId);
                retiredRequestIds.add(reqId);
                const allow: PermissionResult = { behavior: 'allow', updatedInput: entry.input };
                entry.resolve(allow);
                io.log({ dir: 'in', by, msg: { type: 'control_response', matched: true, response: { subtype: 'success', request_id: reqId, response: allow } } });
              }
            }
            return { permissionMode: nextMode };
          }
          case 'set_model':
            return q.setModel(typeof request.model === 'string' ? request.model : undefined);
          case 'apply_flag_settings': {
            // Effort only: flag settings could also carry permission rules.
            const effort = (request.settings as { effortLevel?: unknown } | undefined)?.effortLevel;
            return q.applyFlagSettings({ effortLevel: typeof effort === 'string' ? (effort as 'low') : null });
          }
          case 'interrupt':
            return q.interrupt();
          default:
            throw new Error(`Superspace does not support ${String(request.subtype)}`);
        }
      };
      void outcome(requestId, run());
    },
    toolResult(id, answer) {
      // Logged even when nothing waits any more, so the host doesn't answer it again.
      io.log({ dir: 'meta', msg: { type: TOOL_DONE, id } });
      const resolve = calls.get(id);
      calls.delete(id);
      const images = sanitizeToolAnswerImages(answer?.images);
      resolve?.({
        text: String(answer?.text ?? ''),
        error: answer?.error === true,
        ...(images.length ? { images } : {}),
      });
    },
    checkpointWait: () => inbox.extendCheckpointWait(),
    checkpointDone: () => inbox.releaseCheckpoint(),
    end: () => inbox.close(),
  };
}
