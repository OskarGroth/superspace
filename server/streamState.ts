// Live state of a driven session, rebuilt from its runner log. Pure, so the host
// can replay the log after a restart and arrive at the same pending prompts.

import { createHash } from 'node:crypto';
import { PERMISSION_MODES, SUPERSPACE_TOOLS, type ChecklistItem, type ChecklistMeta, type LiveActiveTool, type LiveMcpServer, type LostMessage, type CommandOption, type LiveState, type ModelOption, type PendingRequest, type Question, type SessionSettings } from '../shared/types.ts';
import { fromClaudePermissionMode } from './claude.ts';
import { classifyAlwaysConfirmAction } from './desktopGrants.ts';
import type { AcpToolTracker } from './acp.ts';
import type { LogLine } from './runner.ts';
import { mergeProviderQuota, parseClaudeRateLimit } from './quota.ts';

const MAX_INPUT_STRING = 4000;
const MAX_THOUGHT_PREVIEW = 1500;
const MAX_THOUGHT_BUFFER = 4096;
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

export function cleanMetaString(value: unknown, maxLen: number): string | undefined {
  if (typeof value !== 'string') return undefined;
  const cleaned = value.replace(ANSI_ESCAPE, '').trim();
  if (!cleaned) return undefined;
  return cleaned.length > maxLen ? cleaned.slice(0, maxLen) : cleaned;
}

export function parseMcpServer(raw: unknown): { name: string; source: string } | undefined {
  if (!raw || typeof raw !== 'object') return undefined;
  const obj = raw as Record<string, unknown>;
  const name = cleanMetaString(obj.name, 120);
  const source = cleanMetaString(obj.source, 120);
  if (!name || !source) return undefined;
  return { name, source };
}

const HOST_SUPERSPACE_TOOL_NAMES = new Set<string>(SUPERSPACE_TOOLS);

function extractClaudeToolName(obj: Record<string, unknown>): { name: string; conflicted: boolean } {
  const hasToolName = Object.prototype.hasOwnProperty.call(obj, 'tool_name') && obj.tool_name !== undefined;
  const hasName = Object.prototype.hasOwnProperty.call(obj, 'name') && obj.name !== undefined;
  const tn = typeof obj.tool_name === 'string' ? obj.tool_name : '';
  const n = typeof obj.name === 'string' ? obj.name : '';
  if ((hasToolName && typeof obj.tool_name !== 'string') || (hasName && typeof obj.name !== 'string')) {
    return { name: '', conflicted: true };
  }
  if (hasToolName && hasName && tn !== n) {
    return { name: '', conflicted: true };
  }
  return { name: tn || n, conflicted: false };
}

function isAllowlistedHostSuperspaceName(name: string): boolean {
  return Boolean(name && name.startsWith('mcp__superspace__') && HOST_SUPERSPACE_TOOL_NAMES.has(name.slice('mcp__superspace__'.length)));
}

/**
 * Resolves external MCP server provenance from a Claude tool_use block, inspecting BOTH camelCase
 * `mcpServer` and snake_case `mcp_server` and failing closed to `external:conflicted` if both exist
 * and disagree, or if `{ source: 'sdk', name: 'superspace' }` is attached to an empty/non-host/contradictory tool name.
 */
export function resolveClaudeBlockExternalServer(block: Record<string, unknown>): string | undefined {
  // Always reject contradictory `name` vs `tool_name` fields even when no mcpServer metadata is present.
  if (extractClaudeToolName(block).conflicted) return 'external:conflicted';
  const hasCamelKey = Object.prototype.hasOwnProperty.call(block, 'mcpServer') && block.mcpServer !== undefined;
  const hasSnakeKey = Object.prototype.hasOwnProperty.call(block, 'mcp_server') && block.mcp_server !== undefined;
  if (!hasCamelKey && !hasSnakeKey) return undefined;
  const rawExact = (v: unknown): { name: string; source: string } | undefined => {
    if (!v || typeof v !== 'object') return undefined;
    const o = v as Record<string, unknown>;
    if (typeof o.name !== 'string' || typeof o.source !== 'string' || !o.name || !o.source) return undefined;
    return { name: o.name, source: o.source };
  };
  const camelRaw = hasCamelKey ? rawExact(block.mcpServer) : undefined;
  const snakeRaw = hasSnakeKey ? rawExact(block.mcp_server) : undefined;
  if ((hasCamelKey && !camelRaw) || (hasSnakeKey && !snakeRaw)) return 'external:conflicted';
  if (camelRaw && snakeRaw && (camelRaw.name !== snakeRaw.name || camelRaw.source !== snakeRaw.source)) {
    return 'external:conflicted';
  }
  const exact = camelRaw ?? snakeRaw;
  if (!exact) return 'external';
  // Compare raw identity fields strictly BEFORE display sanitization AND require a non-empty,
  // uncontradicted, allowlisted `mcp__superspace__<tool>` name so bare/empty/mismatched tools fail closed.
  if (exact.source === 'sdk' && exact.name === 'superspace') {
    const extracted = extractClaudeToolName(block);
    return !extracted.conflicted && isAllowlistedHostSuperspaceName(extracted.name) ? undefined : 'external:conflicted';
  }
  const cleanName = cleanMetaString(exact.name, 120);
  if (!cleanName) return 'external';
  return cleanName === 'superspace' ? 'external:superspace' : cleanName;
}

export type ClaudeToolProvenance =
  | { kind: 'unattributed'; toolName: string }
  | { kind: 'host_sdk'; toolName: string }
  | { kind: 'external'; name: string; rawName: string; rawSource: string; displaySource: string; toolName?: string }
  | { kind: 'conflicted'; toolName?: string };

function resolveClaudePermissionMcpServer(
  r: Record<string, unknown>,
  prev: ClaudeToolProvenance | undefined,
  isPermission = false,
): { mcpServer?: { name: string; source: string }; nextProv?: ClaudeToolProvenance; extSrv?: string; conflicted: boolean } {
  const hasCamelKey = Object.prototype.hasOwnProperty.call(r, 'mcpServer') && r.mcpServer !== undefined;
  const hasSnakeKey = Object.prototype.hasOwnProperty.call(r, 'mcp_server') && r.mcp_server !== undefined;
  const rawExact = (v: unknown): { name: string; source: string } | undefined => {
    if (!v || typeof v !== 'object') return undefined;
    const o = v as Record<string, unknown>;
    if (typeof o.name !== 'string' || typeof o.source !== 'string' || !o.name || !o.source) return undefined;
    return { name: o.name, source: o.source };
  };
  const camelRaw = hasCamelKey ? rawExact(r.mcpServer) : undefined;
  const snakeRaw = hasSnakeKey ? rawExact(r.mcp_server) : undefined;
  const extractedName = extractClaudeToolName(r);
  // On `can_use_tool` permission requests, require a non-blank `tool_name` specifically (never fall back to `name`).
  const missingPermToolName = isPermission && (typeof r.tool_name !== 'string' || !r.tool_name.trim());
  const toolNameStr = isPermission ? (typeof r.tool_name === 'string' ? r.tool_name : '') : extractedName.name;
  // Malformed single metadata on a plain native non-MCP tool with no prior provenance
  // (e.g. Bash with `{ name: 'only-name' }`) drops the invalid metadata instead of fabricating a conflict.
  const onlyMalformedNonMcp =
    !prev &&
    !extractedName.conflicted &&
    !missingPermToolName &&
    !toolNameStr.startsWith('mcp__') &&
    !(hasCamelKey && hasSnakeKey) &&
    ((hasCamelKey && !camelRaw && r.mcpServer !== null) || (hasSnakeKey && !snakeRaw && r.mcp_server !== null));
  if (onlyMalformedNonMcp) {
    return { mcpServer: undefined, nextProv: toolNameStr ? { kind: 'unattributed', toolName: toolNameStr } : undefined, extSrv: undefined, conflicted: false };
  }
  const observedExt = resolveClaudeBlockExternalServer(r);
  const exact = hasSnakeKey ? snakeRaw : hasCamelKey ? camelRaw : undefined;
  const isHostSdk = Boolean((hasCamelKey || hasSnakeKey) && observedExt === undefined && exact?.source === 'sdk' && exact?.name === 'superspace');
  const isValidHostToolName = !extractedName.conflicted && !missingPermToolName && isAllowlistedHostSuperspaceName(toolNameStr);

  // Detect ANY tool-name contradiction across the same tool_use_id (including missing/blank permission tool_name).
  const prevToolName = prev?.toolName;
  const nameContradiction = Boolean(
    extractedName.conflicted ||
      missingPermToolName ||
      (prevToolName && toolNameStr && prevToolName !== toolNameStr) ||
      (prevToolName && !toolNameStr),
  );
  const effectiveToolName = prevToolName || toolNameStr || undefined;

  let incoming: ClaudeToolProvenance | undefined;
  if (observedExt === 'external:conflicted' || nameContradiction || (isHostSdk && !isValidHostToolName)) {
    incoming = { kind: 'conflicted', toolName: effectiveToolName };
  } else if (observedExt !== undefined) {
    const cleanSrc = exact ? cleanMetaString(exact.source, 120) ?? 'claude' : 'claude';
    const safeDisplaySource = cleanSrc === 'sdk' ? 'external:sdk' : cleanSrc;
    incoming = {
      kind: 'external',
      name: observedExt,
      rawName: exact?.name ?? observedExt,
      rawSource: exact?.source ?? '',
      displaySource: safeDisplaySource,
      toolName: effectiveToolName,
    };
  } else if (isHostSdk) {
    incoming = { kind: 'host_sdk', toolName: toolNameStr };
  } else if (toolNameStr) {
    incoming = { kind: 'unattributed', toolName: toolNameStr };
  }

  let merged: ClaudeToolProvenance | undefined;
  if (nameContradiction) {
    merged = { kind: 'conflicted', toolName: effectiveToolName };
  } else if (!prev) {
    merged = incoming;
  } else if (!incoming) {
    merged = prev;
  } else if (prev.kind === 'conflicted' || incoming.kind === 'conflicted') {
    merged = { kind: 'conflicted', toolName: effectiveToolName };
  } else if (prev.kind === 'unattributed') {
    if (incoming.kind === 'host_sdk' && (!isAllowlistedHostSuperspaceName(prev.toolName) || prev.toolName !== incoming.toolName)) {
      merged = { kind: 'conflicted', toolName: effectiveToolName };
    } else {
      merged = incoming.kind === 'unattributed' ? prev : incoming.kind === 'host_sdk' ? { kind: 'host_sdk', toolName: prev.toolName } : { ...incoming, toolName: effectiveToolName };
    }
  } else if (incoming.kind === 'unattributed') {
    if (prev.kind === 'host_sdk' && (!isAllowlistedHostSuperspaceName(incoming.toolName) || prev.toolName !== incoming.toolName)) {
      merged = { kind: 'conflicted', toolName: effectiveToolName };
    } else {
      merged = prev.toolName ? prev : { ...prev, toolName: incoming.toolName };
    }
  } else if (prev.kind !== incoming.kind) {
    merged = { kind: 'conflicted', toolName: effectiveToolName };
  } else if (prev.kind === 'external' && incoming.kind === 'external') {
    const srcDisagree = Boolean(prev.rawSource && incoming.rawSource && prev.rawSource !== incoming.rawSource);
    if (prev.rawName !== incoming.rawName || srcDisagree || prev.name !== incoming.name) {
      merged = { kind: 'conflicted', toolName: effectiveToolName };
    } else {
      merged = {
        ...prev,
        rawSource: prev.rawSource || incoming.rawSource,
        displaySource: prev.rawSource ? prev.displaySource : incoming.displaySource,
        toolName: effectiveToolName,
      };
    }
  } else {
    merged = { kind: 'host_sdk', toolName: prev.kind === 'host_sdk' ? prev.toolName : toolNameStr };
  }

  if (!merged || merged.kind === 'unattributed') {
    return { mcpServer: undefined, nextProv: merged, extSrv: undefined, conflicted: false };
  }
  if (merged.kind === 'conflicted') {
    return { mcpServer: { name: 'external:conflicted', source: 'claude' }, nextProv: merged, extSrv: 'external:conflicted', conflicted: true };
  }
  if (merged.kind === 'external') {
    const hasExplicitMeta = Boolean(merged.rawSource || hasCamelKey || hasSnakeKey || (prev?.kind === 'external' && prev.rawSource));
    return {
      mcpServer: hasExplicitMeta ? { name: merged.name, source: merged.displaySource } : undefined,
      nextProv: merged,
      extSrv: hasExplicitMeta ? merged.name : undefined,
      conflicted: false,
    };
  }
  return { mcpServer: { name: 'superspace', source: 'sdk' }, nextProv: merged, extSrv: undefined, conflicted: false };
}

function stripMcpServerPrefix(name: string, server?: string): string {
  if (server) {
    const exact = `mcp__${server}__`;
    if (name.startsWith(exact) && name.length > exact.length) return name.slice(exact.length);
  }
  const m = name.match(/^mcp__(.+?)__(.+)$/);
  return m ? m[2] : name;
}

function syncClaudePendingProvenance(s: StreamState, toolUseId: string, prov: ClaudeToolProvenance): void {
  if (prov.kind === 'unattributed') return;
  if (prov.kind === 'host_sdk') {
    for (const [rk, p] of s.pendingById) {
      if (p.toolUseId !== toolUseId) continue;
      // Compare strictly against the stored raw tool_name (NEVER falling back to display_name) before granting SDK trust.
      const rawPendingName = s.pendingRawToolNames?.get(rk) ?? '';
      const isExactMatch = Boolean(rawPendingName && prov.toolName && rawPendingName === prov.toolName);
      if (!isExactMatch) {
        s.stale.add(rk);
        s.pendingById.set(rk, { ...p, mcpServer: { name: 'external:conflicted', source: 'claude' }, ended: true, defaultToNo: true });
      } else if (!p.mcpServer) {
        s.pendingById.set(rk, { ...p, mcpServer: { name: 'superspace', source: 'sdk' } });
      }
    }
    return;
  }
  const safeSrv = prov.kind === 'conflicted' ? 'external:conflicted' : prov.name;
  const safeSource = prov.kind === 'conflicted' ? 'claude' : prov.displaySource;
  const hasExplicitExt = prov.kind === 'conflicted' || Boolean(prov.rawSource);
  // Update authoritative activeToolsMap AND rebuild activeTools array so starting another tool never restores an old trusted name.
  if (hasExplicitExt) {
    const curTool = s.activeToolsMap.get(toolUseId);
    if (curTool) {
      const bare = stripMcpServerPrefix(curTool.name, safeSrv);
      const nextName = `mcp__${safeSrv}__${bare}`;
      if (curTool.name !== nextName) {
        s.activeToolsMap.set(toolUseId, { ...curTool, name: nextName });
        s.activeTools = [...s.activeToolsMap.values()];
      }
    }
  }
  for (const [rk, p] of s.pendingById) {
    if (p.toolUseId !== toolUseId) continue;
    const curName = p.mcpServer?.name;
    const isConflicted =
      prov.kind === 'conflicted' ||
      (p.mcpServer?.source === 'sdk' && curName === 'superspace') ||
      (curName !== undefined && curName !== safeSrv) ||
      (hasExplicitExt && p.mcpServer?.source !== undefined && p.mcpServer.source !== safeSource);
    if (isConflicted) {
      s.stale.add(rk);
      s.pendingById.set(rk, {
        ...p,
        mcpServer: { name: 'external:conflicted', source: 'claude' },
        ended: true,
        defaultToNo: true,
      });
    } else if (!p.mcpServer && hasExplicitExt) {
      s.pendingById.set(rk, {
        ...p,
        mcpServer: { name: safeSrv, source: safeSource },
      });
    }
  }
}

function parseInitMcpServers(raw: unknown, isReview = false): LiveMcpServer[] | undefined {
  if (!Array.isArray(raw)) return undefined;
  const out: LiveMcpServer[] = [];
  const seen = new Set<string>();
  for (const item of raw) {
    if (!item || typeof item !== 'object') continue;
    const obj = item as Record<string, unknown>;
    const rawName = typeof obj.name === 'string' ? obj.name : undefined;
    const rawSource = typeof obj.source === 'string' ? obj.source : undefined;
    const name = cleanMetaString(obj.name, 120);
    // Compare RAW identity fields strictly BEFORE display sanitization (preserving absent-source compatibility)
    // so an external `{ name: 'superspace', source: ' sdk ' }` entry is NEVER hidden as built-in.
    const isBuiltInSuperspace =
      !isReview &&
      rawName === 'superspace' &&
      (obj.source === undefined || rawSource === 'sdk');
    if (!name || isBuiltInSuperspace || seen.has(name)) continue;
    seen.add(name);
    const rawStatus = typeof obj.status === 'string' ? obj.status.trim().toLowerCase() : '';
    const status: LiveMcpServer['status'] =
      rawStatus === 'connected' || rawStatus === 'ok' || rawStatus === 'ready'
        ? 'connected'
        : rawStatus === 'failed' || rawStatus === 'error' || rawStatus === 'disconnected'
          ? 'failed'
          : rawStatus === 'pending' || rawStatus === 'connecting' || rawStatus === 'needs-auth'
            ? 'pending'
            : 'unknown';
    out.push({ name, status });
    if (out.length >= 32) break;
  }
  return out.length ? out : undefined;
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

const IRREVERSIBLE_DESKTOP_ACTION_TYPES = new Set([
  'el_press',
  'el_type',
  'el_focus',
  'scroll',
  'request_focus_escalation',
  'click',
  'double',
  'drag',
  'type',
  'press',
  'hold',
  'confirm',
]);
const DESKTOP_ACT_TOOL_RE = /(?:^|__)desktop_act$/i;
const DESKTOP_ESCALATION_TOOL_RE = /desktop.*(?:grant|escalat|settings|pointer)/i;
const DESKTOP_BIOMETRIC_REASON_RE =
  /\b(?:always-confirm|irreversible_external|needs_focus_escalation_approval|focus\s+escalation|desktop_posture|desktop_mode|pointer_lease|confirm\s+gate)\b/i;

/**
 * Determines whether a pending approval requires Touch ID / biometric confirmation on capable
 * native clients (irreversible external / Always-Confirm desktop actions, `confirm` gates,
 * `Desktop` posture escalation, or desktop grant escalation).
 */
export function pendingRequiresBiometric(p: PendingRequest): boolean {
  if (p.requiresBiometric === true) return true;
  if (p.kind !== 'permission') return false;

  const toolName = p.toolName ?? '';
  const isDesktopAct = DESKTOP_ACT_TOOL_RE.test(toolName);
  const isDesktopEscalation = DESKTOP_ESCALATION_TOOL_RE.test(toolName);

  if (isDesktopEscalation) return true;

  if (isDesktopAct) {
    if (p.input?.posture === 'desktop' || p.input?.allowDesktopMode === true || p.input?.allowFocusEscalation === true) {
      return true;
    }
    const actions = Array.isArray(p.input?.actions) ? p.input.actions : [];
    for (const raw of actions) {
      if (!raw || typeof raw !== 'object' || Array.isArray(raw)) continue;
      const obj = raw as Record<string, unknown>;
      const type = typeof obj.type === 'string' ? obj.type.trim() : '';
      if (IRREVERSIBLE_DESKTOP_ACTION_TYPES.has(type)) return true;
      const summary = typeof obj.summary === 'string' ? obj.summary : '';
      if (summary) {
        const verdict = classifyAlwaysConfirmAction({
          type: 'el_press',
          ref: 1,
          summary,
        });
        if (verdict.decision === 'confirm' || verdict.decision === 'deny') return true;
      }
    }
  }

  if (isDesktopAct || /desktop/i.test(toolName)) {
    if (p.input?.posture === 'desktop' || p.input?.allowDesktopMode === true) return true;
    const metaText = `${p.title ?? ''} ${p.description ?? ''} ${p.decisionReason ?? ''}`;
    if (DESKTOP_BIOMETRIC_REASON_RE.test(metaText)) return true;
  }

  return false;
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
    rb: p.requiresBiometric === true,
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

/** Stamps biometric requirement & deterministic revisions onto all pending requests and synchronizes `s.pending`. */
export function finalizePending(s: StreamState): void {
  const out: PendingRequest[] = [];
  for (const [id, p] of s.pendingById) {
    const needsBiometric = pendingRequiresBiometric(p);
    const withBiometric =
      needsBiometric && p.requiresBiometric !== true ? { ...p, requiresBiometric: true } : p;
    const rev = pendingRequestRevision(s.runnerIncarnation, withBiometric);
    const stamped =
      withBiometric.revision === rev ? withBiometric : { ...withBiometric, revision: rev };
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
  /** UUIDs in `unconfirmed` that were submitted while a turn was already running (genuinely queued). */
  queuedIds: Set<string>;
  /** Bounded raw reasoning delta buffer used to derive clean word/sentence-boundary `thoughtPreview`. */
  thoughtBuffer?: string;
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
  /** Shared monotonic turn-scoped ACP tool provenance tracker (mirrors runner `acpAgent.ts`). */
  acpTracker?: AcpToolTracker;
  /** ToolCallId that set the current live `focus` line (cleared if that call later conflicts/becomes external). */
  focusToolCallId?: string;
  /** ToolCallId that committed the current ACP `checklist` (cleared if that call later conflicts/becomes external). */
  checklistToolCallId?: string;
  /** Monotonic turn-scoped Codex external MCP server map by itemId (prevents same-ID dynamicToolCall downgrade). */
  codexExternalServers?: Map<string, string>;
  /** Monotonic turn-scoped Claude tool provenance map by tool_use id (tagged host_sdk / external / conflicted). */
  claudeExternalServers?: Map<string, ClaudeToolProvenance>;
  /** Raw `tool_name` for pending Claude approvals so display_name overrides never break raw provenance matching. */
  pendingRawToolNames?: Map<string, string>;
  /** True when the runner initialized in immutable read-only review mode (no host superspace MCP server). */
  review?: boolean;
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
  /** Lossless bounded raw chunk buffers per active tool so mid-word/ANSI deltas reassemble cleanly. */
  activeToolOutputBuffers?: Map<string, string>;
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
  return { phase: 'starting', pending: [], runnerGen: 0, runnerIncarnation: '0:0', turnSeq: 0, inputs: new Map(), suggestions: new Map(), controls: new Map(), unconfirmed: new Map(), queuedIds: new Set(), pendingTurnCount: 0, pendingById: new Map(), answered: new Set(), matchedAnswers: new Set(), stale: new Set(), sent: new Set(), toolCalls: new Map(), activeToolsMap: new Map() };
}

/** Records an unconfirmed user send, marking it queued only if submitted while a turn is already running. */
export function recordUnconfirmedUser(s: StreamState, id: string, msg: LostMessage, wasWorking: boolean): void {
  s.unconfirmed.set(id, msg);
  if (wasWorking) s.queuedIds.add(id);
  else s.queuedIds.delete(id);
}

/** Confirms an unconfirmed user send (and any older sends before it) once echoed/acknowledged by the backend. */
export function confirmUnconfirmedThrough(s: StreamState, id: string): void {
  if (!s.unconfirmed.has(id)) return;
  for (const key of [...s.unconfirmed.keys()]) {
    s.unconfirmed.delete(key);
    s.queuedIds.delete(key);
    if (key === id) break;
  }
}

/** Removes a single failed unconfirmed send and returns it so callers can preserve it in `s.lost`. */
export function takeUnconfirmed(s: StreamState, id: string): LostMessage | undefined {
  const msg = s.unconfirmed.get(id);
  if (!msg) return undefined;
  s.unconfirmed.delete(id);
  s.queuedIds.delete(id);
  return msg;
}

/** Clears all unconfirmed sends (e.g. when a runner exits). */
export function clearUnconfirmed(s: StreamState): void {
  s.unconfirmed.clear();
  s.queuedIds.clear();
}

/** When a turn ends, the oldest remaining unconfirmed send (if any) becomes the next active turn rather than queued. */
export function promoteNextUnconfirmed(s: StreamState): void {
  const nextKey = s.unconfirmed.keys().next().value;
  if (nextKey !== undefined) s.queuedIds.delete(nextKey);
}

/**
 * Formats a bounded reasoning preview cleanly on a heading, paragraph, sentence, or word boundary
 * so live reasoning never starts mid-word (e.g. `…mplementation`).
 */
export function formatThoughtPreview(raw: string, maxLen: number = MAX_THOUGHT_PREVIEW): string {
  const cleaned = raw.replace(ANSI_ESCAPE, '').trim();
  if (!cleaned) return '';
  if (cleaned.length <= maxLen) return cleaned;

  const tail = cleaned.slice(-maxLen);
  const sectionWindow = Math.min(tail.length, Math.floor(maxLen * 0.45));

  // 1. Prefer starting at a markdown heading (`**...**` or `# ...`) or paragraph break near the head of the window.
  const sectionMatch = /\n(?:\*\*[^\n*]{2,80}\*\*|#{1,3}\s+\S|\n\s*\S)/.exec(tail.slice(0, sectionWindow));
  if (sectionMatch) {
    const candidate = tail.slice(sectionMatch.index).trimStart();
    if (candidate.length >= Math.floor(maxLen * 0.35)) {
      return candidate.slice(0, maxLen);
    }
  }

  // 1b. If a markdown heading appears later in the trailing window with substantive content after it, start there.
  const headingMatches = [...tail.matchAll(/\n(?:\*\*[^\n*]{2,80}\*\*|#{1,3}\s+\S)/g)];
  if (headingMatches.length > 0) {
    const latestHeading = headingMatches[headingMatches.length - 1];
    if (latestHeading.index !== undefined) {
      const candidate = tail.slice(latestHeading.index).trimStart();
      if (candidate.length >= 20) {
        return candidate.slice(0, maxLen);
      }
    }
  }

  // 2. Next prefer starting at a clean sentence boundary near the head of the window.
  const sentenceWindow = Math.min(tail.length, Math.floor(maxLen * 0.35));
  const sentenceMatch = /[.!?]\s+(?=\S)/.exec(tail.slice(0, sentenceWindow));
  if (sentenceMatch) {
    const startIdx = sentenceMatch.index + sentenceMatch[0].length;
    const candidate = tail.slice(startIdx).trimStart();
    if (candidate.length >= Math.floor(maxLen * 0.35)) {
      return candidate.slice(0, maxLen);
    }
  }

  // 3. Otherwise advance to the first word boundary so we never chop mid-word.
  const budget = Math.max(1, maxLen - 2);
  const wordTail = cleaned.slice(-budget);
  const wsMatch = /\s+(?=\S)/.exec(wordTail.slice(0, Math.min(wordTail.length, 160)));
  if (wsMatch) {
    const startIdx = wsMatch.index + wsMatch[0].length;
    const candidate = wordTail.slice(startIdx).trimStart();
    if (candidate.length > 0) {
      return `… ${candidate}`;
    }
  }

  return `…${cleaned.slice(-(maxLen - 1))}`;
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
    s.thoughtBuffer = '';
    s.thoughtPreview = '';
  }
  s.partial = { text: s.partial?.text ?? '', thinking: true };
  if (delta) {
    const clean = delta.replace(ANSI_ESCAPE, '');
    const combined = (s.thoughtBuffer ?? '') + clean;
    s.thoughtBuffer = combined.length > MAX_THOUGHT_BUFFER ? combined.slice(-MAX_THOUGHT_BUFFER) : combined;
    s.thoughtPreview = formatThoughtPreview(s.thoughtBuffer, MAX_THOUGHT_PREVIEW);
  }
}

/** Streams live assistant text, transitioning out of a thinking sub-phase when needed. */
export function markStreamingText(s: StreamState, t: number, delta: string): void {
  markWorking(s, t);
  if (s.partial?.thinking) s.phaseStartedAt = t;
  s.partial = { text: (s.partial?.text ?? '') + delta, thinking: false };
}

const MAX_TOOL_OUTPUT_TAIL = 360;
const MAX_TOOL_OUTPUT_LINES = 4;

const LIVE_SECRET_JSON_RE =
  /("(?:[a-z0-9_.-]*(?:token|secret|password|passwd|authorization|cookie|api[_-]?key|access[_-]?key|private[_-]?key|auth[_-]?key|bearer|credential)[a-z0-9_.-]*)"\s*:\s*)"(?:\\.|[^"\\])*"/gi;
const LIVE_SECRET_KV_RE =
  /\b([A-Za-z0-9_.-]*(?:TOKEN|SECRET|PASSWORD|PASSWD|AUTHORIZATION|COOKIE|API_?KEY|ACCESS_?KEY|PRIVATE_?KEY|AUTH_?KEY|CREDENTIAL)[A-Za-z0-9_.-]*)(\s*[:=]\s*)(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\s,;]+)/gi;
const LIVE_SECRET_PREFIX_RE =
  /\b(?:Bearer\s+[A-Za-z0-9._~+/=-]{8,}|Basic\s+[A-Za-z0-9+/=]{8,}|sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{20,}|xox[baprs]-[A-Za-z0-9-]{12,}|AIza[0-9A-Za-z_-]{20,}|AKIA[0-9A-Z]{16}|eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,})\b/g;
const LIVE_SECRET_URL_CRED_RE = /(\b[a-z][a-z0-9+.-]*:\/\/)([^/\s:@]+):([^/\s@]+)@/gi;
const LIVE_SECRET_PEM_RE = /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|$)/g;

/** Redacts credentials, tokens, env assignments, URL auth, and private keys before surfacing live output tails. */
export function redactLiveOutputText(raw: string): string {
  return raw
    .replace(LIVE_SECRET_PEM_RE, '[redacted]')
    .replace(LIVE_SECRET_JSON_RE, '$1"[redacted]"')
    .replace(LIVE_SECRET_KV_RE, '$1$2[redacted]')
    .replace(LIVE_SECRET_PREFIX_RE, '[redacted]')
    .replace(LIVE_SECRET_URL_CRED_RE, '$1[redacted]@');
}

/** Strips ANSI CSI/OSC sequences, redacts secrets, and bounds to clean printable lines for a live tail. */
function formatToolOutputTail(raw: string): string | undefined {
  const stripped = raw
    .replace(/\u001b\[[0-9;?]*[ -/]*[@-~]/g, '')
    .replace(/\u001b\][^\u0007\u001b]*(?:\u0007|\u001b\\)/g, '')
    .replace(/\r\n?/g, '\n')
    .replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/g, '');
  const safe = redactLiveOutputText(stripped);
  const lines = safe
    .split('\n')
    .map((l) => l.trimEnd())
    .filter((l) => l.trim().length > 0);
  if (!lines.length) return undefined;
  const tail = lines.slice(-MAX_TOOL_OUTPUT_LINES).join('\n');
  return tail.length > MAX_TOOL_OUTPUT_TAIL ? `…${tail.slice(-(MAX_TOOL_OUTPUT_TAIL - 1))}` : tail;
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
    ...(prev?.outputTail ? { outputTail: prev.outputTail } : {}),
    startedAt: prev?.startedAt ?? t,
  });
  while (s.activeToolsMap.size > MAX_ACTIVE_TOOLS) {
    const oldest = s.activeToolsMap.keys().next().value;
    if (oldest === undefined) break;
    s.activeToolsMap.delete(oldest);
  }
  s.activeTools = [...s.activeToolsMap.values()];
}

/** Appends a bounded streaming stdout/stderr delta onto an already-active tool call. */
export function appendActiveToolOutput(s: StreamState, id: string, chunk: string | undefined, t?: number): void {
  if (!chunk) return;
  const cur = s.activeToolsMap.get(id);
  if (!cur) return;
  if (t !== undefined) markWorking(s, t);
  if (!s.activeToolOutputBuffers) s.activeToolOutputBuffers = new Map();
  const prevRaw = s.activeToolOutputBuffers.get(id) ?? '';
  const nextRaw = (prevRaw + chunk).slice(-1024);
  s.activeToolOutputBuffers.set(id, nextRaw);
  const nextTail = formatToolOutputTail(nextRaw);
  if (!nextTail || nextTail === cur.outputTail) return;
  s.activeToolsMap.set(id, { ...cur, outputTail: nextTail });
  s.activeTools = [...s.activeToolsMap.values()];
}

/** Replaces an active tool's bounded live output tail from a cumulative snapshot (e.g. ACP tool_call_update). */
export function setActiveToolOutput(s: StreamState, id: string, rawOutput: string | undefined, t?: number): void {
  if (!rawOutput) return;
  const cur = s.activeToolsMap.get(id);
  if (!cur) return;
  if (t !== undefined) markWorking(s, t);
  const bounded = rawOutput.slice(-1024);
  if (!s.activeToolOutputBuffers) s.activeToolOutputBuffers = new Map();
  s.activeToolOutputBuffers.set(id, bounded);
  const nextTail = formatToolOutputTail(bounded);
  if (!nextTail || nextTail === cur.outputTail) return;
  s.activeToolsMap.set(id, { ...cur, outputTail: nextTail });
  s.activeTools = [...s.activeToolsMap.values()];
}

/** Sets a single-line live progress status (e.g. subagent step or SDK progress note) on an active tool call. */
export function setActiveToolProgress(s: StreamState, id: string, note: string | undefined, t?: number): void {
  if (!note) return;
  const clean = cleanLiveLine(redactLiveOutputText(note), 140);
  if (!clean) return;
  const cur = s.activeToolsMap.get(id);
  if (!cur) return;
  if (t !== undefined) markWorking(s, t);
  if (cur.outputTail === clean) return;
  s.activeToolsMap.set(id, { ...cur, outputTail: clean });
  s.activeTools = [...s.activeToolsMap.values()];
}

/** Marks an in-flight tool call finished. */
export function endActiveTool(s: StreamState, id: string): void {
  s.activeToolOutputBuffers?.delete(id);
  if (!s.activeToolsMap.delete(id)) return;
  s.activeTools = s.activeToolsMap.size ? [...s.activeToolsMap.values()] : undefined;
}

/** Resets transient live-turn telemetry when a turn ends, starts fresh, or exits. */
export function clearLiveTurn(s: StreamState): void {
  s.partial = undefined;
  s.turnStartedAt = undefined;
  s.phaseStartedAt = undefined;
  s.thoughtPreview = undefined;
  s.thoughtBuffer = undefined;
  s.focus = undefined;
  s.focusToolCallId = undefined;
  s.checklistToolCallId = undefined;
  s.activeToolsMap.clear();
  s.activeToolOutputBuffers?.clear();
  s.activeTools = undefined;
  s.pendingSteps?.clear();
  s.acpTracker?.clear();
  s.codexExternalServers?.clear();
  s.claudeExternalServers?.clear();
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
    clearUnconfirmed(s);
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
    s.mcpServers = undefined;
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
      s.mcpServers = undefined;
      if (m.request?.review === true) s.review = true;
      // What the previous process reported no longer holds: seed with the requested launch mode (e.g. 'super').
      s.permissionMode = typeof m.request?.permissionMode === 'string' ? m.request.permissionMode : undefined;
      s.cwd = undefined;
      s.controls.clear();
      s.toolCalls.clear();
      clearLiveTurn(s);
    }
    if (m.type === 'user') {
      // Preserve live telemetry when queuing a follow-up while a turn is already running.
      const wasWorking = s.phase === 'working';
      if (!wasWorking) clearLiveTurn(s);
      active(s, line.t);
      s.pendingTurnCount++;
      if (line.cid) s.sent.add(line.cid);
      if (byOskar(line.by)) s.oskarAt = line.t;
      // Sent, not yet read: delivered only once Claude echoes it back.
      const text = textOf(m.message?.content).slice(0, 2000);
      // Slash commands Claude Code runs itself (/context, /compact) aren't echoed back; a
      // message that only starts with a path ("/Users/…") is.
      if (typeof m.uuid === 'string' && !/^\/[\w:-]+(\s|$)/.test(text.trimStart())) {
        recordUnconfirmedUser(s, m.uuid, { text, cid: line.cid, at: line.t }, wasWorking);
      }
      // Sending a kept message again takes it off the list.
      if (s.lost && text) s.lost = s.lost.filter((l) => l.text !== text);
    }
    if (m.type === 'control_response') {
      const id = m.response?.request_id;
      if (byOskar(line.by)) s.oskarAt = line.t;
      s.answered.add(id);
      if (m.matched === true) s.matchedAnswers.add(id);
      s.pendingById.delete(id);
      s.pendingRawToolNames?.delete(id);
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
        s.mcpServers = Array.isArray(m.mcp_servers) ? parseInitMcpServers(m.mcp_servers, Boolean(s.review)) : undefined;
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
      if (m.subtype === 'task_progress' && s.phase === 'working' && typeof m.tool_use_id === 'string' && s.activeToolsMap.has(m.tool_use_id)) {
        const desc = cleanLiveLine(m.description ?? m.last_tool_name, 140);
        if (desc) setActiveToolProgress(s, m.tool_use_id, desc, line.t);
      }
      break;
    case 'tool_progress': {
      // Never resurrect a completed (`idle`/`exited`) turn on a late progress event; only update active in-flight tools.
      if (s.phase === 'working' && typeof m.tool_use_id === 'string' && s.activeToolsMap.has(m.tool_use_id)) {
        const desc = cleanLiveLine(
          m.output ?? m.message ?? m.description ?? (typeof m.tool_name === 'string' ? `Running ${m.tool_name}` : undefined),
          140,
        );
        if (desc) setActiveToolProgress(s, m.tool_use_id, desc, line.t);
      }
      break;
    }
    case 'control_request':
      if (m.request?.subtype === 'can_use_tool' && typeof m.request_id === 'string' && !s.answered.has(m.request_id)) {
        if (s.pendingById.has(m.request_id)) {
          // Duplicate pending request_id fails closed so a spoofed replacement cannot hijack approval.
          const existingPending = s.pendingById.get(m.request_id)!;
          s.stale.add(m.request_id);
          s.pendingById.set(m.request_id, { ...existingPending, ended: true, defaultToNo: true });
          break;
        }
        active(s);
        const r = m.request;
        const question = r.tool_name === 'AskUserQuestion';
        const plan = r.tool_name === 'ExitPlanMode';
        const suppressAlwaysAllowRule = r.suppress_always_allow_rule === true || r.suppressAlwaysAllowRule === true;
        const defaultToNo = r.default_to_no === true || r.defaultToNo === true;
        const requiresBiometric = r.requires_biometric === true || r.requiresBiometric === true;
        const title = cleanMetaString(r.title, 300);
        const blockedPath = cleanMetaString(r.blocked_path ?? r.blockedPath, 500);
        const decisionReason = cleanMetaString(r.decision_reason ?? r.decisionReason, 300);
        const toolUseId = typeof r.tool_use_id === 'string' ? r.tool_use_id : undefined;
        const prevProv = toolUseId ? s.claudeExternalServers?.get(toolUseId) : undefined;
        const permMcp = resolveClaudePermissionMcpServer(r as Record<string, unknown>, prevProv, true);
        if (toolUseId && permMcp.nextProv) {
          if (!s.claudeExternalServers) s.claudeExternalServers = new Map();
          s.claudeExternalServers.set(toolUseId, permMcp.nextProv);
          syncClaudePendingProvenance(s, toolUseId, permMcp.nextProv);
        }
        const mcpServer = permMcp.mcpServer;
        if (permMcp.conflicted) s.stale.add(m.request_id);
        if (!s.pendingRawToolNames) s.pendingRawToolNames = new Map();
        s.pendingRawToolNames.set(m.request_id, typeof r.tool_name === 'string' ? r.tool_name : '');
        s.inputs.set(m.request_id, r.input);
        const safe = safeSuggestions(r.permission_suggestions);
        if (safe.length) s.suggestions.set(m.request_id, safe);
        const capped = capInputWithFlag(r.input);
        s.pendingById.set(m.request_id, {
          requestId: m.request_id,
          kind: question ? 'question' : plan ? 'plan' : 'permission',
          toolName: String(r.display_name ?? r.tool_name ?? 'tool'),
          toolUseId,
          ...(title ? { title } : {}),
          description: typeof r.description === 'string' ? r.description : undefined,
          ...(blockedPath ? { blockedPath } : {}),
          ...(decisionReason ? { decisionReason } : {}),
          ...(mcpServer ? { mcpServer } : {}),
          ...(defaultToNo || permMcp.conflicted ? { defaultToNo: true } : {}),
          ...(requiresBiometric ? { requiresBiometric: true } : {}),
          ...(permMcp.conflicted ? { ended: true } : {}),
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
      s.pendingRawToolNames?.delete(m.request_id);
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
        if (typeof m.uuid === 'string') {
          confirmUnconfirmedThrough(s, m.uuid);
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
      if (typeof m.parent_tool_use_id === 'string' && m.parent_tool_use_id) {
        // Never pollute main reply `partial`, but surface live subagent tool steps on the parent active tool.
        if (ev?.type === 'content_block_start' && ev.content_block?.type === 'tool_use' && typeof ev.content_block?.name === 'string') {
          const step = summarizeToolInput(ev.content_block.name, ev.content_block.input) ?? ev.content_block.name;
          setActiveToolProgress(s, m.parent_tool_use_id, `Subagent · ${step}`, line.t);
        }
        break;
      }
      if (ev?.type === 'content_block_start') {
        const block = ev.content_block?.type;
        if (block === 'text') {
          if (s.partial?.thinking) s.phaseStartedAt = line.t;
          s.partial = { text: '', thinking: false };
        } else if (block === 'thinking') {
          markThinking(s, line.t);
        } else if (block === 'tool_use' && typeof ev.content_block?.id === 'string' && typeof ev.content_block?.name === 'string') {
          const prevProv = s.claudeExternalServers?.get(ev.content_block.id);
          const merged = resolveClaudePermissionMcpServer(ev.content_block as Record<string, unknown>, prevProv);
          const safeSrv = merged.extSrv;
          if (merged.nextProv) {
            if (!s.claudeExternalServers) s.claudeExternalServers = new Map();
            s.claudeExternalServers.set(ev.content_block.id, merged.nextProv);
            syncClaudePendingProvenance(s, ev.content_block.id, merged.nextProv);
          }
          const displayName = safeSrv ? `mcp__${safeSrv}__${stripMcpServerPrefix(ev.content_block.name, safeSrv)}` : ev.content_block.name;
          startActiveTool(s, ev.content_block.id, displayName, summarizeToolInput(displayName, ev.content_block.input), line.t);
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
  s.thoughtBuffer = undefined;
        if (Array.isArray(m.message?.content)) {
          for (const b of m.message.content) {
            if (b?.type === 'tool_use' && typeof b.id === 'string' && typeof b.name === 'string') {
              const prevProv = s.claudeExternalServers?.get(b.id);
              const merged = resolveClaudePermissionMcpServer(b as Record<string, unknown>, prevProv);
              const safeSrv = merged.extSrv;
              if (merged.nextProv) {
                if (!s.claudeExternalServers) s.claudeExternalServers = new Map();
                s.claudeExternalServers.set(b.id, merged.nextProv);
                syncClaudePendingProvenance(s, b.id, merged.nextProv);
              }
              const displayName = safeSrv ? `mcp__${safeSrv}__${stripMcpServerPrefix(b.name, safeSrv)}` : b.name;
              startActiveTool(s, b.id, displayName, summarizeToolInput(displayName, b.input), line.t);
            }
          }
        }
        const text = textOf(m.message?.content).trim();
        if (text) s.reply = text.slice(0, MAX_REPLY);
      } else if (s.phase === 'working' && typeof m.parent_tool_use_id === 'string' && m.parent_tool_use_id && s.activeToolsMap.has(m.parent_tool_use_id) && Array.isArray(m.message?.content)) {
        // Surface only subagent tool-call summaries (never raw child assistant prose) on the parent active tool.
        let subStep: string | undefined;
        for (const b of m.message.content) {
          if (b?.type === 'tool_use' && typeof b.name === 'string') {
            subStep = summarizeToolInput(b.name, b.input) ?? b.name;
          }
        }
        if (subStep) {
          setActiveToolProgress(s, m.parent_tool_use_id, `Subagent · ${subStep}`, line.t);
        }
      }
      break;
    case 'result':
      s.phase = 'idle';
      s.pendingTurnCount = Math.max(0, s.pendingTurnCount - 1);
      s.lastTurnAt = line.t;
      s.lastTurnStartedAt = s.turnStartedAt;
      clearLiveTurn(s);
      promoteNextUnconfirmed(s);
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
  const queuedList =
    s.phase === 'working' && s.unconfirmed.size > 0
      ? [...s.unconfirmed.entries()].filter(([id]) => s.queuedIds.has(id)).map(([, msg]) => msg).slice(-10)
      : [];
  const queued = queuedList.length > 0 ? queuedList : undefined;
  return {
    phase: s.phase,
    pending: s.pending,
    partial: s.partial,
    ...(s.turnStartedAt !== undefined ? { turnStartedAt: s.turnStartedAt } : {}),
    ...(s.phaseStartedAt !== undefined ? { phaseStartedAt: s.phaseStartedAt } : {}),
    ...(s.thoughtPreview ? { thoughtPreview: s.thoughtPreview } : {}),
    ...(s.focus ? { focus: s.focus } : {}),
    ...(s.activeTools?.length ? { activeTools: s.activeTools } : {}),
    ...(s.mcpServers?.length ? { mcpServers: s.mcpServers } : {}),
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
