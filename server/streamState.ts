// Live state of a driven session, rebuilt from its runner log. Pure, so the host
// can replay the log after a restart and arrive at the same pending prompts.

import { createHash } from 'node:crypto';
import { PERMISSION_MODES, type ChecklistItem, type ChecklistMeta, type LiveActiveTool, type LostMessage, type CommandOption, type LiveState, type ModelOption, type PendingRequest, type Question, type SessionSettings } from '../shared/types.ts';
import { fromClaudePermissionMode } from './claude.ts';
import type { LogLine } from './runner.ts';
import { mergeProviderQuota, parseClaudeRateLimit } from './quota.ts';

const MAX_INPUT_STRING = 4000;
const MAX_THOUGHT_PREVIEW = 1500;
const MAX_ACTIVE_TOOLS = 12;
const OMITTED_INPUT_MARKER = /\[omitted \d+ chars\]/i;
// Strip ANSI CSI/OSC escape sequences from untrusted CLI metadata before display.
const ANSI_ESCAPE = /\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[@-Z\\-_])/g;

export function cleanLiveLine(value: unknown, maxLen: number): string | undefined {
  if (typeof value !== 'string') return undefined;
  const cleaned = value.replace(ANSI_ESCAPE, '').replace(/\s+/g, ' ').trim();
  if (!cleaned) return undefined;
  return cleaned.length > maxLen ? `${cleaned.slice(0, maxLen - 1)}…` : cleaned;
}

export function summarizeToolInput(name: string, input: unknown): string | undefined {
  if (!input || typeof input !== 'object') return undefined;
  const i = input as Record<string, unknown>;
  const raw =
    i.toolSummary ??
    i.description ??
    i.command ??
    i.file_path ??
    i.path ??
    i.Path ??
    i.pattern ??
    i.query ??
    i.url ??
    i.focus ??
    i.title ??
    i.prompt;
  const line = cleanLiveLine(raw, 120);
  if (line && line !== name) return line;
  if (Array.isArray(i.changes) && i.changes.length) {
    const first = i.changes[0] as Record<string, unknown> | undefined;
    const p = cleanLiveLine(first?.path ?? first?.filePath, 100);
    if (p) return i.changes.length > 1 ? `${p} (+${i.changes.length - 1})` : p;
  }
  return undefined;
}

function cleanMetaString(value: unknown, maxLen: number): string | undefined {
  if (typeof value !== 'string') return undefined;
  const cleaned = value.replace(ANSI_ESCAPE, '').trim();
  if (!cleaned) return undefined;
  return cleaned.length > maxLen ? cleaned.slice(0, maxLen) : cleaned;
}

function parseMcpServer(raw: unknown): { name: string; source: string } | undefined {
  if (!raw || typeof raw !== 'object') return undefined;
  const obj = raw as Record<string, unknown>;
  const name = cleanMetaString(obj.name, 120);
  const source = cleanMetaString(obj.source, 120);
  if (!name || !source) return undefined;
  return { name, source };
}

function capValue(v: unknown, depth: number): { value: unknown; truncated: boolean } {
  if (typeof v === 'string') {
    const omitted = v === '[redacted]' || OMITTED_INPUT_MARKER.test(v);
    if (v.length > MAX_INPUT_STRING) {
      return { value: v.slice(0, MAX_INPUT_STRING) + '…', truncated: true };
    }
    return { value: v, truncated: omitted };
  }
  if (!v || typeof v !== 'object') return { value: v, truncated: false };
  // Fail safe on deeply nested uninspected subtrees so omitted/oversized payloads can never slip past quick-allow checks.
  if (depth >= 12) return { value: v, truncated: true };
  if (Array.isArray(v)) {
    let truncated = false;
    const out = v.map((item) => {
      const r = capValue(item, depth + 1);
      if (r.truncated) truncated = true;
      return r.value;
    });
    return { value: out, truncated };
  }
  const obj = v as Record<string, unknown>;
  let truncated = typeof obj.omittedBytes === 'number';
  const out: Record<string, unknown> = {};
  for (const [k, val] of Object.entries(obj)) {
    const r = capValue(val, depth + 1);
    if (r.truncated) truncated = true;
    out[k] = r.value;
  }
  return { value: out, truncated };
}

export function capInputWithFlag(input: unknown): { input: Record<string, unknown>; truncated: boolean } {
  if (!input || typeof input !== 'object' || Array.isArray(input)) return { input: {}, truncated: false };
  const r = capValue(input, 0);
  return { input: r.value as Record<string, unknown>, truncated: r.truncated };
}

/** Deterministic host revision binding durable runner incarnation, request identity, timestamp, payload, safety metadata, and ended bit. */
export function pendingRequestRevision(runnerIncarnation: string, p: PendingRequest): string {
  const payload = JSON.stringify({
    inc: runnerIncarnation,
    id: p.requestId,
    at: p.since,
    k: p.kind,
    t: p.toolName,
    tu: p.toolUseId ?? null,
    ti: p.title ?? null,
    d: p.description ?? null,
    bp: p.blockedPath ?? null,
    dr: p.decisionReason ?? null,
    ms: p.mcpServer ?? null,
    nc: p.networkContext ?? null,
    dn: p.defaultToNo === true,
    sa: p.suppressAlwaysAllowRule === true,
    ai: p.approvalId ?? null,
    cc: p.canCancelTurn === true,
    in: p.input,
    tr: p.inputTruncated === true,
    q: p.questions ?? null,
    pl: p.plan ?? null,
    se: p.session ?? null,
    al: p.always ?? null,
    en: p.ended === true,
  });
  return createHash('sha256').update(payload).digest('hex').slice(0, 16);
}

/** Stamps deterministic revisions onto all pending requests and synchronizes `s.pending`. */
export function finalizePending(s: StreamState): void {
  const out: PendingRequest[] = [];
  for (const [id, p] of s.pendingById) {
    const rev = pendingRequestRevision(s.runnerIncarnation, p);
    const stamped = p.revision === rev ? p : { ...p, revision: rev };
    if (stamped !== p) s.pendingById.set(id, stamped);
    out.push(stamped);
  }
  s.pending = out;
}

function questionsOf(input: any): Question[] | undefined {
  if (!Array.isArray(input?.questions)) return undefined;
  return input.questions
    .filter((q: any) => typeof q?.question === 'string')
    .map((q: any) => ({
      question: q.question,
      header: typeof q.header === 'string' ? q.header : undefined,
      multiSelect: q.multiSelect === true,
      options: Array.isArray(q.options)
        ? q.options.filter((o: any) => typeof o?.label === 'string').map((o: any) => ({ label: o.label, description: typeof o.description === 'string' ? o.description : undefined }))
        : [],
    }));
}

const MODE_WORDS: Record<string, string> = { acceptEdits: 'file edits', auto: 'Auto mode', default: 'Manual mode' };

function describe(u: any): string | undefined {
  const where = u?.destination === 'session' ? 'in this session' : u?.destination === 'userSettings' ? 'everywhere' : 'in this project';
  if (u?.type === 'addRules' && u.behavior === 'allow' && Array.isArray(u.rules) && u.rules.length) {
    const rules = u.rules.map((r: any) => (r?.ruleContent ? `${r.toolName}(${r.ruleContent})` : String(r?.toolName ?? ''))).filter(Boolean);
    return rules.length === u.rules.length ? `${rules.join(', ')} ${where}` : undefined;
  }
  if (u?.type === 'setMode' && MODE_WORDS[u.mode] && PERMISSION_MODES.includes(u.mode)) return `${MODE_WORDS[u.mode]} ${where}`;
  if (u?.type === 'addDirectories' && Array.isArray(u.directories) && u.directories.length) return `access to ${u.directories.join(', ')} ${where}`;
  return undefined;
}

/**
 * The part of Claude Code's "don't ask again" suggestions Superspace can put into words:
 * allow rules, a mode Superspace offers, extra directories. Nothing else is ever applied,
 * so "Always allow" grants exactly what its card says.
 */
export function safeSuggestions(suggestions: unknown): unknown[] {
  return Array.isArray(suggestions) ? suggestions.filter((u) => describe(u) !== undefined) : [];
}

/** The same suggestions, kept to this session: nothing is written to any settings file. */
export function forSession(suggestions: unknown[]): unknown[] {
  return suggestions.map((u) => ({ ...(u as object), destination: 'session' }));
}

/** Suggestions that would outlast the session (Claude Code writes them to a settings file). */
export function persists(suggestions: unknown[]): boolean {
  return suggestions.some((u) => (u as { destination?: string })?.destination !== 'session');
}

/** What a set of suggestions would allow, in words; undefined when there is nothing to offer. */
export function describeSuggestions(suggestions: unknown): string | undefined {
  const parts = safeSuggestions(suggestions).map(describe);
  return parts.length ? parts.join('; ') : undefined;
}

export interface StreamState extends Omit<LiveState, 'settings'> {
  /** How its process last ended, for the host log. */
  lastExit?: { code: number | null; signal: string | null; requested?: boolean };
  /** Full inputs of pending requests, needed to answer them. */
  inputs: Map<string, unknown>;
  /** Messages sent but not yet echoed back by Claude (read), by message uuid, in order. */
  unconfirmed: Map<string, LostMessage>;
  /** Count of logged user turns (including slash commands) awaiting completion; keeps checkout busy. */
  pendingTurnCount: number;
  /** Oskar stopped the current turn: its ending isn't a failure. */
  interrupted?: boolean;
  lastTurnInterrupted?: boolean;
  lastTurnStartedAt?: number;
  /** Claude Code's "always allow" suggestions for pending requests. */
  suggestions: Map<string, unknown[]>;
  /** Answers to Superspace's own control requests (mode, model, effort), by request id. */
  controls: Map<string, { ok: boolean; error?: string }>;
  /** Models Claude Code offers, from its initialize response. */
  models?: ModelOption[];
  /** Slash commands and skills Claude Code offers, from its initialize response. */
  commands?: CommandOption[];
  /** The folder the agent runs in (a new worktree's, when it made one). */
  cwd?: string;
  /** The backend's own thread id, when distinct from Superspace's session id (e.g. Codex). */
  codexThread?: string;
  /** The Antigravity ACP session id, needed to resume after runner exit. */
  acpSession?: string;
  /** Latest checklist reported over the live stream (e.g. Codex turn/plan/updated or ACP update_steps). */
  checklist?: ChecklistItem[];
  /** Provenance and freshness for `checklist` (carried across log rotation). */
  checklistMeta?: ChecklistMeta;
  /** Monotonic turn counter for distinguishing current-turn vs prior-turn retained plans. */
  turnSeq: number;
  /** Pending ACP `update_steps` inputs keyed by toolCallId — committed ONLY once completed (never on failure). */
  pendingSteps?: Map<string, ChecklistItem[]>;
  /** Sticky history persistence error (must not be cleared silently by a later turn/completed). */
  historyError?: string;
  /** Monotonic runner-process generation incremented on every backend init. */
  runnerGen: number;
  /** Durable runner incarnation id (`<initTimestamp>:<runnerGen>`) surviving log rotation. */
  runnerIncarnation: string;
  pendingById: Map<string, PendingRequest>;
  /** Requests already answered: a re-delivery doesn't show them again. */
  answered: Set<string>;
  /** Requests whose answer was confirmed matched to a live waiting request by the runner. */
  matchedAnswers: Set<string>;
  /** Requests whose turn ended before they were answered: any answer becomes a denial. */
  stale: Set<string>;
  /** Client ids of messages already sent. */
  sent: Set<string>;
  /**
   * When the latest turn ended (its `result`, ms). A time rather than a count, so it reads the
   * same after a host restart, when only the last two log files are replayed.
   */
  lastTurnAt?: number;
  /** When Oskar last wrote to it or answered it (ms), as opposed to another session or Superspace itself. */
  oskarAt?: number;
  /** The text of the latest reply in the main conversation (not a subagent's), capped. */
  reply?: string;
  /** Superspace tool calls the session made that the host hasn't answered yet (see server/messaging.ts). */
  toolCalls: Map<string, ToolCall>;
  /** In-flight tools keyed by tool call id, projected onto `activeTools`. */
  activeToolsMap: Map<string, LiveActiveTool>;
}

/** A call to one of Superspace's own tools, as the runner logged it. */
export interface ToolCall {
  id: string;
  tool: string;
  args: Record<string, unknown>;
  t: number;
}

/** Runner log lines (`meta`) for Superspace's own tools: a call, and the host's answer to it. */
export const TOOL_CALL = 'superspace_tool';
export const TOOL_DONE = 'superspace_tool_done';
const MAX_REPLY = 30_000;

/**
 * Whether a log line's `by` is Oskar (one of his devices) rather than Superspace: agent messages
 * and notices go in as `superspace`, a brief from another session as `session <id>`, and the
 * runner's own requests as `runner`. Unset (tests, older logs) counts as Oskar.
 */
export function byOskar(by: string | undefined): boolean {
  return by !== 'superspace' && by !== 'runner' && !by?.startsWith('session ');
}

export function initialState(): StreamState {
  return { phase: 'starting', pending: [], runnerGen: 0, runnerIncarnation: '0:0', turnSeq: 0, inputs: new Map(), suggestions: new Map(), controls: new Map(), unconfirmed: new Map(), pendingTurnCount: 0, pendingById: new Map(), answered: new Set(), matchedAnswers: new Set(), stale: new Set(), sent: new Set(), toolCalls: new Map(), activeToolsMap: new Map() };
}

/** Marks the session working and initializes live turn/phase timestamps. */
export function markWorking(s: StreamState, t: number): void {
  if (s.phase === 'exited') return;
  s.phase = 'working';
  if (s.turnStartedAt === undefined) s.turnStartedAt = t;
  if (s.phaseStartedAt === undefined) s.phaseStartedAt = t;
}

/** Begins or extends a live reasoning/thinking stretch with a bounded thought preview. */
export function markThinking(s: StreamState, t: number, delta?: string): void {
  markWorking(s, t);
  if (!s.partial?.thinking) {
    s.phaseStartedAt = t;
    s.thoughtPreview = '';
  }
  s.partial = { text: s.partial?.text ?? '', thinking: true };
  if (delta) {
    const clean = delta.replace(ANSI_ESCAPE, '');
    const combined = (s.thoughtPreview ?? '') + clean;
    s.thoughtPreview = combined.length > MAX_THOUGHT_PREVIEW ? `…${combined.slice(-(MAX_THOUGHT_PREVIEW - 1))}` : combined;
  }
}

/** Streams live assistant text, transitioning out of a thinking sub-phase when needed. */
export function markStreamingText(s: StreamState, t: number, delta: string): void {
  markWorking(s, t);
  if (s.partial?.thinking) s.phaseStartedAt = t;
  s.partial = { text: (s.partial?.text ?? '') + delta, thinking: false };
}

/** Tracks an in-flight tool call across Claude, Codex, and Antigravity. */
export function startActiveTool(s: StreamState, id: string, name: string, summary: string | undefined, t: number): void {
  markWorking(s, t);
  if (s.partial?.thinking) {
    s.partial = { text: s.partial.text, thinking: false };
    s.phaseStartedAt = t;
  }
  const cleanName = cleanLiveLine(name, 80) ?? 'Tool';
  const cleanSummary = cleanLiveLine(summary, 140);
  const prev = s.activeToolsMap.get(id);
  s.activeToolsMap.set(id, {
    id,
    name: cleanName,
    ...(cleanSummary ? { summary: cleanSummary } : prev?.summary ? { summary: prev.summary } : {}),
    startedAt: prev?.startedAt ?? t,
  });
  while (s.activeToolsMap.size > MAX_ACTIVE_TOOLS) {
    const oldest = s.activeToolsMap.keys().next().value;
    if (oldest === undefined) break;
    s.activeToolsMap.delete(oldest);
  }
  s.activeTools = [...s.activeToolsMap.values()];
}

/** Marks an in-flight tool call finished. */
export function endActiveTool(s: StreamState, id: string): void {
  if (!s.activeToolsMap.delete(id)) return;
  s.activeTools = s.activeToolsMap.size ? [...s.activeToolsMap.values()] : undefined;
}

/** Resets transient live-turn telemetry when a turn ends, starts fresh, or exits. */
export function clearLiveTurn(s: StreamState): void {
  s.partial = undefined;
  s.turnStartedAt = undefined;
  s.phaseStartedAt = undefined;
  s.thoughtPreview = undefined;
  s.focus = undefined;
  s.activeToolsMap.clear();
  s.activeTools = undefined;
}

/** Claude is doing something: a turn is running (including a queued one that just started). */
function active(s: StreamState, t?: number): void {
  if (t !== undefined) markWorking(s, t);
  else if (s.phase !== 'exited') s.phase = 'working';
}

export function reduce(s: StreamState, line: LogLine): void {
  if (line.dir === 'meta') {
    const m = line.msg;
    if (m?.type === TOOL_CALL && typeof m.id === 'string' && typeof m.tool === 'string') {
      s.toolCalls.set(m.id, { id: m.id, tool: m.tool, args: m.args && typeof m.args === 'object' ? m.args : {}, t: line.t });
      return finish(s);
    }
    if (m?.type === TOOL_DONE && typeof m.id === 'string') {
      s.toolCalls.delete(m.id);
      return finish(s);
    }
    // Written by the runner when it starts a fresh log at a quiet moment.
    if (line.msg?.phase === 'idle' && s.phase !== 'exited') {
      s.phase = 'idle';
      clearLiveTurn(s);
    }
    if (typeof line.msg?.model === 'string') s.model = line.msg.model;
    return finish(s);
  }
  if (line.dir === 'exit') {
    s.phase = 'exited';
    s.lastExit = { code: line.code ?? null, signal: line.signal ?? null, requested: line.requested };
    // Messages Claude never echoed back were never read: say so, and keep them (with any
    // still kept from before) to send again.
    if (s.unconfirmed.size) s.lost = [...(s.lost ?? []), ...s.unconfirmed.values()].slice(-20);
    s.unconfirmed.clear();
    s.pendingTurnCount = 0;
    // Only runners that say whether they were asked to stop (newer ones) can tell; an exit
    // logged by an older runner is never called unexpected.
    const unexpected = line.requested === false && line.code !== 0;
    if (unexpected) {
      const why = line.code != null ? `exit code ${line.code}` : `signal ${line.signal ?? 'unknown'}`;
      const detail = line.stderr?.at(-1);
      s.error = `Claude stopped unexpectedly (${why})${detail ? `: ${detail.slice(0, 300)}` : ''}`;
    } else if (s.lost?.length && !s.error) s.error = NOT_READ;
    s.interrupted = false;
    s.pendingById.clear();
    s.inputs.clear();
    s.suggestions.clear();
    s.stale.clear();
    s.controls.clear();
    // Nobody waits for an answer any more.
    s.toolCalls.clear();
    clearLiveTurn(s);
    if (line.signal === 'spawn-error') s.error = 'Could not start claude';
    return finish(s);
  }
  const m = line.msg;
  if (!m || typeof m !== 'object') return;

  if (line.dir === 'in') {
    // A (re)started runner begins with initialize.
    if (m.type === 'control_request' && m.request?.subtype === 'interrupt') s.interrupted = true;
    if (m.type === 'control_request' && m.request_id === 'superspace-init') {
      s.runnerGen++;
      s.runnerIncarnation = `${line.t}:${s.runnerGen}`;
      s.phase = 'starting';
      s.error = undefined;
      s.interrupted = false;
      // What the previous process reported no longer holds: seed with the requested launch mode (e.g. 'super').
      s.permissionMode = typeof m.request?.permissionMode === 'string' ? m.request.permissionMode : undefined;
      s.cwd = undefined;
      s.controls.clear();
      s.toolCalls.clear();
      clearLiveTurn(s);
    }
    if (m.type === 'user') {
      // Preserve live telemetry when queuing a follow-up while a turn is already running.
      if (s.phase !== 'working') clearLiveTurn(s);
      active(s, line.t);
      s.pendingTurnCount++;
      if (line.cid) s.sent.add(line.cid);
      if (byOskar(line.by)) s.oskarAt = line.t;
      // Sent, not yet read: delivered only once Claude echoes it back.
      const text = textOf(m.message?.content).slice(0, 2000);
      // Slash commands Claude Code runs itself (/context, /compact) aren't echoed back; a
      // message that only starts with a path ("/Users/…") is.
      if (typeof m.uuid === 'string' && !/^\/[\w:-]+(\s|$)/.test(text.trimStart())) s.unconfirmed.set(m.uuid, { text, cid: line.cid, at: line.t });
      // Sending a kept message again takes it off the list.
      if (s.lost && text) s.lost = s.lost.filter((l) => l.text !== text);
    }
    if (m.type === 'control_response') {
      const id = m.response?.request_id;
      if (byOskar(line.by)) s.oskarAt = line.t;
      s.answered.add(id);
      if (m.matched === true) s.matchedAnswers.add(id);
      s.pendingById.delete(id);
      s.inputs.delete(id);
      s.suggestions.delete(id);
      s.stale.delete(id);
    }
    return finish(s);
  }

  switch (m.type) {
    case 'control_response':
      if (m.response?.request_id === 'superspace-init') {
        if (m.response.subtype === 'success') {
          if (s.phase === 'starting') s.phase = 'idle';
          const r = m.response.response ?? {};
          if (typeof r.current_permission_mode === 'string') {
            const mapped = fromClaudePermissionMode(r.current_permission_mode) ?? r.current_permission_mode;
            // Super runs over Claude's 'acceptEdits' wire mode + runner canUseTool; don't let wire echo downgrade displayed mode.
            if (!(s.permissionMode === 'super' && mapped === 'acceptEdits')) s.permissionMode = mapped;
          }
          if (Array.isArray(r.models)) s.models = modelsOf(r.models);
          if (Array.isArray(r.commands)) s.commands = commandsOf(r.commands);
        } else s.error = `Claude refused to start: ${m.response.error ?? 'initialize failed'}`;
      } else if (typeof m.response?.request_id === 'string' && m.response.request_id.startsWith('superspace-')) {
        s.controls.set(m.response.request_id, m.response.subtype === 'success' ? { ok: true } : { ok: false, error: String(m.response.error ?? 'Refused') });
        if (m.response.subtype === 'success' && typeof m.response.response?.permissionMode === 'string') {
          s.permissionMode = m.response.response.permissionMode;
        }
      }
      break;
    case 'system':
      if (m.subtype === 'init') {
        if (typeof m.model === 'string') s.model = m.model;
        if (typeof m.cwd === 'string') s.cwd = m.cwd;
      }
      if ((m.subtype === 'init' || m.subtype === 'status') && typeof m.permissionMode === 'string') {
        const mapped = fromClaudePermissionMode(m.permissionMode) ?? m.permissionMode;
        if (!(s.permissionMode === 'super' && mapped === 'acceptEdits')) s.permissionMode = mapped;
      }
      if (m.subtype === 'error' && typeof m.error === 'string') s.error = m.error.slice(0, 300);
      if (m.subtype === 'status' && m.status === 'requesting') active(s, line.t);
      if (m.subtype === 'thinking_tokens') {
        markThinking(s, line.t);
      }
      break;
    case 'control_request':
      if (m.request?.subtype === 'can_use_tool' && typeof m.request_id === 'string' && !s.pendingById.has(m.request_id) && !s.answered.has(m.request_id)) {
        active(s);
        const r = m.request;
        const question = r.tool_name === 'AskUserQuestion';
        const plan = r.tool_name === 'ExitPlanMode';
        const suppressAlwaysAllowRule = r.suppress_always_allow_rule === true || r.suppressAlwaysAllowRule === true;
        const defaultToNo = r.default_to_no === true || r.defaultToNo === true;
        const title = cleanMetaString(r.title, 300);
        const blockedPath = cleanMetaString(r.blocked_path ?? r.blockedPath, 500);
        const decisionReason = cleanMetaString(r.decision_reason ?? r.decisionReason, 300);
        const mcpServer = parseMcpServer(r.mcp_server ?? r.mcpServer);
        s.inputs.set(m.request_id, r.input);
        const safe = safeSuggestions(r.permission_suggestions);
        if (safe.length) s.suggestions.set(m.request_id, safe);
        const capped = capInputWithFlag(r.input);
        s.pendingById.set(m.request_id, {
          requestId: m.request_id,
          kind: question ? 'question' : plan ? 'plan' : 'permission',
          toolName: String(r.display_name ?? r.tool_name ?? 'tool'),
          toolUseId: typeof r.tool_use_id === 'string' ? r.tool_use_id : undefined,
          ...(title ? { title } : {}),
          description: typeof r.description === 'string' ? r.description : undefined,
          ...(blockedPath ? { blockedPath } : {}),
          ...(decisionReason ? { decisionReason } : {}),
          ...(mcpServer ? { mcpServer } : {}),
          ...(defaultToNo ? { defaultToNo: true } : {}),
          ...(suppressAlwaysAllowRule ? { suppressAlwaysAllowRule: true } : {}),
          input: capped.input,
          ...(capped.truncated ? { inputTruncated: true } : {}),
          questions: question ? questionsOf(r.input) : undefined,
          plan: plan && typeof r.input?.plan === 'string' ? r.input.plan : undefined,
          session: question || plan || !safe.length ? undefined : describeSuggestions(forSession(safe)),
          always: question || plan || suppressAlwaysAllowRule || !persists(safe) ? undefined : describeSuggestions(safe),
          since: line.t,
        });
      }
      break;
    case 'control_cancel_request':
      s.pendingById.delete(m.request_id);
      s.inputs.delete(m.request_id);
      s.suggestions.delete(m.request_id);
      s.stale.delete(m.request_id);
      break;
    case 'user':
      // Echo of a sent message (--replay-user-messages): read, and its turn is starting.
      if (m.isReplay) {
        active(s, line.t);
        // A new turn reads a message: what it says next is its reply, not the last turn's.
        s.reply = undefined;
        s.lastTurnInterrupted = false;
        // Echoes come in order: this one, and anything sent before it, has been read.
        if (typeof m.uuid === 'string' && s.unconfirmed.has(m.uuid)) {
          for (const key of [...s.unconfirmed.keys()]) {
            s.unconfirmed.delete(key);
            if (key === m.uuid) break;
          }
        }
      }
      // Tool results returned to Claude complete the matching active tool call(s).
      if (!m.parent_tool_use_id && Array.isArray(m.message?.content)) {
        for (const b of m.message.content) {
          if (b?.type === 'tool_result' && typeof b.tool_use_id === 'string') {
            endActiveTool(s, b.tool_use_id);
          }
        }
      }
      break;
    case 'rate_limit_event': {
      const info = m.rate_limit_info;
      s.limit = info?.status === 'rejected' ? { resetsAt: typeof info.resetsAt === 'number' ? info.resetsAt : undefined, kind: typeof info.rateLimitType === 'string' ? info.rateLimitType : undefined } : undefined;
      const quota = parseClaudeRateLimit(info, line.t);
      if (quota) s.quota = mergeProviderQuota(s.quota, quota, line.t);
      break;
    }
    case 'stream_event': {
      const ev = m.event;
      active(s, line.t);
      if (m.parent_tool_use_id) break; // Subagent output streams separately; show the main reply only.
      if (ev?.type === 'content_block_start') {
        const block = ev.content_block?.type;
        if (block === 'text') {
          if (s.partial?.thinking) s.phaseStartedAt = line.t;
          s.partial = { text: '', thinking: false };
        } else if (block === 'thinking') {
          markThinking(s, line.t);
        } else if (block === 'tool_use' && typeof ev.content_block?.id === 'string' && typeof ev.content_block?.name === 'string') {
          startActiveTool(s, ev.content_block.id, ev.content_block.name, summarizeToolInput(ev.content_block.name, ev.content_block.input), line.t);
        } else {
          s.partial = undefined;
        }
      } else if (ev?.type === 'content_block_delta') {
        if (ev.delta?.type === 'text_delta' && typeof ev.delta.text === 'string') markStreamingText(s, line.t, ev.delta.text);
        else if (ev.delta?.type === 'thinking_delta') markThinking(s, line.t, typeof ev.delta.thinking === 'string' ? ev.delta.thinking : undefined);
      }
      break;
    }
    case 'assistant':
      active(s, line.t);
      if (!m.parent_tool_use_id) {
        s.partial = undefined;
        s.thoughtPreview = undefined;
        if (Array.isArray(m.message?.content)) {
          for (const b of m.message.content) {
            if (b?.type === 'tool_use' && typeof b.id === 'string' && typeof b.name === 'string') {
              startActiveTool(s, b.id, b.name, summarizeToolInput(b.name, b.input), line.t);
            }
          }
        }
        const text = textOf(m.message?.content).trim();
        if (text) s.reply = text.slice(0, MAX_REPLY);
      }
      break;
    case 'result':
      s.phase = 'idle';
      s.pendingTurnCount = Math.max(0, s.pendingTurnCount - 1);
      s.lastTurnAt = line.t;
      s.lastTurnStartedAt = s.turnStartedAt;
      clearLiveTurn(s);
      // A turn Oskar stopped ends as error_during_execution: that's no failure.
      const stopped = s.interrupted && m.subtype === 'error_during_execution';
      s.interrupted = false;
      s.lastTurnInterrupted = Boolean(stopped);
      if (stopped) {
        // Nothing to report.
      } else if (m.is_error || m.subtype !== 'success') {
        // The turn failed (an API error, a usage limit): it needs Oskar, with the reason.
        const said = typeof m.result === 'string' && m.result.trim() ? m.result.trim() : String(m.subtype ?? 'error').replace(/_/g, ' ');
        s.error = s.limit ? 'Usage limit reached' : `The turn failed: ${said.slice(0, 300)}`;
      } else {
        // A turn went through: whatever went wrong before is over. Messages kept as not read
        // stay until they are sent again or dismissed.
        s.error = undefined;
        s.limit = undefined;
      }
      // A request still open when its turn ends stays visible (it still needs an answer)
      // but can only be denied: a late answer never grants anything.
      for (const [id, p] of s.pendingById) {
        s.stale.add(id);
        s.pendingById.set(id, { ...p, ended: true });
      }
      break;
  }
  finish(s);
}

function finish(s: StreamState): void {
  finalizePending(s);
}

function commandsOf(commands: any[]): CommandOption[] {
  return commands
    .filter((c) => typeof c?.name === 'string' && c.name)
    .map((c) => ({
      name: c.name,
      description: typeof c.description === 'string' ? c.description.slice(0, 300) : undefined,
      argumentHint: typeof c.argumentHint === 'string' && c.argumentHint ? c.argumentHint : undefined,
    }));
}

function modelsOf(models: any[]): ModelOption[] {
  return models
    .filter((m) => typeof m?.value === 'string')
    .map((m) => ({ value: m.value, label: typeof m.displayName === 'string' ? m.displayName : m.value, description: typeof m.description === 'string' ? m.description : undefined }));
}

/** The part of the state clients see. */
export const NOT_READ = 'Claude stopped before reading your last message';

/** The text of a message's content, without its attachments. */
function textOf(content: unknown): string {
  if (typeof content === 'string') return content;
  if (!Array.isArray(content)) return '';
  return content
    .filter((b: any) => b?.type === 'text' && typeof b.text === 'string' && !b.text.startsWith('Attached file '))
    .map((b: any) => b.text)
    .join('\n');
}

export function publicState(s: StreamState, settings: SessionSettings = {}): LiveState {
  const queued = s.phase === 'working' && s.unconfirmed.size > 0 ? [...s.unconfirmed.values()].slice(-10) : undefined;
  return {
    phase: s.phase,
    pending: s.pending,
    partial: s.partial,
    ...(s.turnStartedAt !== undefined ? { turnStartedAt: s.turnStartedAt } : {}),
    ...(s.phaseStartedAt !== undefined ? { phaseStartedAt: s.phaseStartedAt } : {}),
    ...(s.thoughtPreview ? { thoughtPreview: s.thoughtPreview } : {}),
    ...(s.focus ? { focus: s.focus } : {}),
    ...(s.activeTools?.length ? { activeTools: s.activeTools } : {}),
    model: s.model,
    permissionMode: s.permissionMode,
    settings,
    error: s.error,
    limit: s.limit,
    quota: s.quota,
    ...(queued ? { queued } : {}),
    lost: s.lost,
  };
}
