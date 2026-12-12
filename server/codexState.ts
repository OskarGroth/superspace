// Live state reducer for Codex sessions, rebuilding StreamState purely from stream.jsonl.
// Keeps Codex's native v2 JSON-RPC protocol intact on disk (no fake Claude stream-json
// translation), while exposing the exact same StreamState contract to Driver, Messaging, and UI.

import type { Answer, ChecklistItem, PendingRequest, Question } from '../shared/types.ts';
import type { AnswerPayload } from './backends.ts';
import type { LogLine } from './runner.ts';
import { appendActiveToolOutput, byOskar, capInputWithFlag, cleanMetaString, clearLiveTurn, endActiveTool, finalizePending, initialState, markStreamingText, markThinking, markWorking, NOT_READ, startActiveTool, summarizeToolInput, TOOL_CALL, TOOL_DONE, type StreamState } from './streamState.ts';
import { parseCodexRateLimits } from './quota.ts';
import { redactStructuredSecrets } from './acpState.ts';

const MAX_REPLY = 30_000;

export const CODEX_INIT_ID = 'codex-init';
export const CODEX_THREAD_META = 'codex_thread';
export const CODEX_MODELS_META = 'codex_models';
export const CODEX_RATE_LIMITS_META = 'codex_rate_limits';
export const CODEX_CONTROL_RES = 'codex_control_response';

function active(s: StreamState, t?: number): void {
  if (t !== undefined) markWorking(s, t);
  else if (s.phase !== 'exited') s.phase = 'working';
}

function finish(s: StreamState): void {
  finalizePending(s);
}

function textOfContent(content: unknown): string {
  if (typeof content === 'string') return content;
  if (!Array.isArray(content)) return '';
  return content
    .filter((b: any) => b?.type === 'text' && typeof b.text === 'string' && !b.text.startsWith('Attached file '))
    .map((b: any) => b.text)
    .join('\n');
}

function codexQuestions(params: any): { ui: Question[]; meta: { id: string; question: string; isSecret?: boolean }[] } | undefined {
  if (!Array.isArray(params?.questions)) return undefined;
  const ui: Question[] = [];
  const meta: { id: string; question: string; isSecret?: boolean }[] = [];
  for (const q of params.questions) {
    if (typeof q?.id !== 'string' || typeof q?.question !== 'string') continue;
    ui.push({
      question: q.question,
      header: typeof q.header === 'string' ? q.header : undefined,
      multiSelect: false,
      options: Array.isArray(q.options)
        ? q.options.filter((o: any) => typeof o?.label === 'string').map((o: any) => ({ label: o.label, description: typeof o.description === 'string' ? o.description : undefined }))
        : [],
    });
    meta.push({ id: q.id, question: q.question, isSecret: q.isSecret === true });
  }
  return ui.length ? { ui, meta } : undefined;
}

/**
 * Serializes a Codex runner log line while omitting bulky data-URL images/audio and redacting
 * answers marked `isSecret` so secrets never sit in plaintext inside stream.jsonl.
 */
export function codexRedactLog(line: LogLine): string {
  const secretKeys = new Set<string>(Array.isArray(line.msg?.secretKeys) ? line.msg.secretKeys : []);
  const itemType = line.msg?.params?.item?.type;
  const isToolItem = itemType === 'mcpToolCall' || itemType === 'dynamicToolCall';
  const safeLine = redactStructuredSecrets(line, { scrubJsonStrings: isToolItem });
  return JSON.stringify(safeLine, (key, value) => {
    if (secretKeys.size && key === 'answers' && value && typeof value === 'object') {
      const redacted: Record<string, unknown> = {};
      for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
        redacted[k] = secretKeys.has(k) ? { answers: ['[redacted]'] } : v;
      }
      return redacted;
    }
    if (typeof value === 'string' && value.startsWith('data:') && value.length > 256) {
      return `data:[omitted ${value.length} chars]`;
    }
    if (value && typeof value === 'object' && value.type === 'base64' && typeof value.data === 'string') {
      return { type: 'base64', media_type: value.media_type, omittedBytes: Math.floor((value.data.length * 3) / 4) };
    }
    return value;
  });
}

/** Translates Superspace's Answer into the exact Codex JSON-RPC server-request response payload. */
export function codexBuildAnswer(pending: PendingRequest | undefined, stale: boolean, answer: Answer, state: StreamState, requestId: string): AnswerPayload {
  const raw = state.inputs.get(requestId) as { method?: string; questionMeta?: { id: string; question: string; isSecret?: boolean }[] } | undefined;
  const method = raw?.method;

  if (stale || !pending) {
    if (method === 'item/tool/requestUserInput') return { response: { method, result: { answers: {} } } };
    if (method === 'item/permissions/requestApproval') return { response: { method, result: { permissions: {}, scope: 'turn' } } };
    return { response: { method, result: { decision: 'decline' } } };
  }

  if (answer.behavior === 'deny') {
    if (method === 'item/tool/requestUserInput') return { response: { method, result: { answers: {} } } };
    if (method === 'item/permissions/requestApproval') return { response: { method, result: { permissions: {}, scope: 'turn' } } };
    if (answer.cancel === true && method === 'item/commandExecution/requestApproval') {
      return { response: { method, result: { decision: 'cancel' } } };
    }
    return { response: { method, result: { decision: 'decline' } } };
  }

  if (answer.behavior === 'answer') {
    if (pending.kind !== 'question' || method !== 'item/tool/requestUserInput') return { error: 'Not a question' };
    const meta = raw?.questionMeta ?? [];
    const answers: Record<string, { answers: string[] }> = {};
    const secretKeys: string[] = [];
    for (const q of meta) {
      const val = answer.answers[q.id] ?? answer.answers[q.question];
      if (typeof val === 'string') answers[q.id] = { answers: [val] };
      if (q.isSecret) secretKeys.push(q.id);
    }
    return { response: { method, result: { answers }, ...(secretKeys.length ? { secretKeys } : {}) } };
  }

  if (pending.kind !== 'permission') return { error: 'Questions need an answer' };
  if (answer.remember === 'always') return { error: 'Codex does not support persistent "always allow" rules from Superspace yet; use Allow or Allow for session' };
  if (method === 'item/permissions/requestApproval') {
    const requested = (raw as any)?.params?.permissions ?? {};
    return { response: { method, result: { permissions: requested, scope: answer.remember === 'session' ? 'session' : 'turn' } } };
  }
  const decision = answer.remember === 'session' ? 'acceptForSession' : 'accept';
  return { response: { method, result: { decision } } };
}

const CODEX_ANSI_ESCAPE = /\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[@-Z\\-_])/g;

/**
 * Shared Codex item external-server identity resolver used identically by `codexAgent.ts`,
 * `codexState.ts`, and `codexEntries.ts`. Returns a collision-free internal identity key:
 * `'conflicted'`, `'absent'`, or `'srv:' + rawServer` (complete, untruncated).
 */
export function resolveCodexItemExternalServer(item: Record<string, unknown>): string | undefined {
  const hasOwnServer = Object.prototype.hasOwnProperty.call(item, 'server') && item.server !== undefined;
  const rawSrv = typeof item.server === 'string' ? item.server.replace(CODEX_ANSI_ESCAPE, '').trim() : '';
  if (item.type === 'mcpToolCall') {
    return !rawSrv ? (hasOwnServer ? 'conflicted' : 'absent') : `srv:${rawSrv}`;
  }
  if (item.type === 'dynamicToolCall' && hasOwnServer) {
    return !rawSrv ? 'conflicted' : `srv:${rawSrv}`;
  }
  return undefined;
}

export function displayCodexServer(key: string): string {
  if (key === 'conflicted') return 'external:conflicted';
  if (key === 'absent') return 'external';
  const raw = key.startsWith('srv:') ? key.slice(4) : key;
  if (raw === 'superspace') return 'external:superspace';
  return raw.length > 120 ? raw.slice(0, 120) : raw;
}

function codexQualifiedMcpName(server: string, rawTool: string): string {
  const exact = `mcp__${server}__`;
  if (rawTool.startsWith(exact) && rawTool.length > exact.length) return rawTool;
  const m = rawTool.match(/^mcp__(.+?)__(.+)$/);
  const bare = m ? m[2] : rawTool;
  return `${exact}${bare}`;
}

export function codexInitialState(): StreamState {
  return initialState();
}

export function codexReduce(s: StreamState, line: LogLine): void {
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
    if (m?.type === CODEX_THREAD_META && typeof m.threadId === 'string') {
      s.codexThread = m.threadId;
      if (typeof m.cwd === 'string') s.cwd = m.cwd;
      if (typeof m.model === 'string') s.model = m.model;
      if (typeof m.permissionMode === 'string') s.permissionMode = m.permissionMode;
      if (s.phase === 'starting') s.phase = 'idle';
      return finish(s);
    }
    if (m?.type === CODEX_MODELS_META && Array.isArray(m.models)) {
      s.models = m.models;
      return finish(s);
    }
    if (m?.type === CODEX_RATE_LIMITS_META) {
      const quota = parseCodexRateLimits(m.rateLimits ?? m, line.t);
      if (quota) {
        s.quota = quota;
        if (quota.status === 'limited') {
          s.limit = {
            resetsAt: quota.resetsAt !== undefined ? Math.floor(quota.resetsAt / 1000) : undefined,
            kind: quota.windows.find((w) => w.status === 'limited')?.label ?? 'usage',
          };
        } else if (quota.status === 'ok' || quota.status === 'warning') {
          s.limit = undefined;
          if (s.error === 'Usage limit reached') s.error = s.historyError;
        }
      }
      return finish(s);
    }
    if (m?.phase === 'idle' && s.phase !== 'exited') {
      s.phase = 'idle';
      clearLiveTurn(s);
    }
    if (typeof m?.model === 'string') s.model = m.model;
    if (Array.isArray(m?.checklist) && m.checklist.length) {
      s.checklist = m.checklist;
      if (m.checklistMeta && typeof m.checklistMeta === 'object') s.checklistMeta = m.checklistMeta;
    }
    return finish(s);
  }

  if (line.dir === 'exit') {
    s.phase = 'exited';
    s.lastExit = { code: line.code ?? null, signal: line.signal ?? null, requested: line.requested };
    if (s.unconfirmed.size) s.lost = [...(s.lost ?? []), ...s.unconfirmed.values()].slice(-20);
    s.unconfirmed.clear();
    const unexpected = line.requested === false && line.code !== 0;
    if (unexpected) {
      const why = line.code != null ? `exit code ${line.code}` : `signal ${line.signal ?? 'unknown'}`;
      const detail = line.stderr?.at(-1);
      s.error = `Codex stopped unexpectedly (${why})${detail ? `: ${detail.slice(0, 300)}` : ''}`;
    } else if (s.lost?.length && !s.error) s.error = NOT_READ;
    s.interrupted = false;
    s.pendingById.clear();
    s.inputs.clear();
    s.suggestions.clear();
    s.answered.clear();
    s.stale.clear();
    s.controls.clear();
    s.toolCalls.clear();
    clearLiveTurn(s);
    if (line.signal === 'spawn-error') s.error = 'Could not start codex';
    return finish(s);
  }

  const m = line.msg;
  if (!m || typeof m !== 'object') return;

  if (line.dir === 'in') {
    if (m.type === 'codex_init') {
      s.runnerGen++;
      s.runnerIncarnation = `${line.t}:${s.runnerGen}`;
      s.phase = 'starting';
      s.error = undefined;
      s.historyError = undefined;
      s.interrupted = false;
      s.permissionMode = typeof m.permissionMode === 'string' ? m.permissionMode : undefined;
      s.cwd = undefined;
      // Each new codex app-server process starts a fresh JSON-RPC RequestId sequence (0, 1, …).
      s.answered.clear();
      s.matchedAnswers.clear();
      s.pendingById.clear();
      s.inputs.clear();
      s.stale.clear();
      s.controls.clear();
      s.toolCalls.clear();
      clearLiveTurn(s);
    } else if (m.type === 'control_request' && m.request?.subtype === 'interrupt') {
      s.interrupted = true;
    } else if (m.type === 'user') {
      if (s.phase !== 'working') clearLiveTurn(s);
      active(s, line.t);
      if (line.cid) s.sent.add(line.cid);
      if (byOskar(line.by)) s.oskarAt = line.t;
      const text = textOfContent(m.message?.content).slice(0, 2000);
      if (typeof m.uuid === 'string') s.unconfirmed.set(m.uuid, { text, cid: line.cid, at: line.t });
      if (s.lost && text) s.lost = s.lost.filter((l) => l.text !== text);
    } else if (m.type === 'codex_answer' && typeof m.requestId === 'string') {
      if (byOskar(line.by)) s.oskarAt = line.t;
      s.answered.add(m.requestId);
      if (m.matched === true) s.matchedAnswers.add(m.requestId);
      s.pendingById.delete(m.requestId);
      s.inputs.delete(m.requestId);
      s.suggestions.delete(m.requestId);
      s.stale.delete(m.requestId);
    }
    return finish(s);
  }

  // Outgoing (from codex app-server or runner control outcomes)
  if (m.type === 'codex_history_error') {
    s.historyError = typeof m.message === 'string' ? m.message.slice(0, 300) : 'Superspace could not save conversation history (items.jsonl)';
    s.error = s.historyError;
    return finish(s);
  }

  if (m.type === 'codex_turn_failed') {
    s.phase = 'idle';
    clearLiveTurn(s);
    s.interrupted = false;
    const cid = typeof m.clientUserMessageId === 'string' ? m.clientUserMessageId : undefined;
    if (cid && s.unconfirmed.has(cid)) {
      const lostMsg = s.unconfirmed.get(cid)!;
      s.unconfirmed.delete(cid);
      s.lost = [...(s.lost ?? []), lostMsg].slice(-20);
    }
    const errText = typeof m.error === 'string' ? m.error.slice(0, 300) : 'Turn failed to start';
    s.error = /rate limit|usage limit|quota/i.test(errText) ? ((s.limit = { kind: 'usage' }), 'Usage limit reached') : `The turn failed: ${errText}`;
    return finish(s);
  }

  if (m.type === CODEX_CONTROL_RES) {
    const reqId = String(m.requestId ?? '');
    if (reqId === CODEX_INIT_ID) {
      if (m.ok) {
        if (s.phase === 'starting') s.phase = 'idle';
      } else {
        s.error = `Codex refused to start: ${String(m.error ?? 'initialize failed')}`;
      }
    } else if (reqId.startsWith('superspace-')) {
      s.controls.set(reqId, m.ok ? { ok: true } : { ok: false, error: String(m.error ?? 'Refused') });
      if (m.ok && typeof m.permissionMode === 'string') s.permissionMode = m.permissionMode;
      if (m.ok && typeof m.model === 'string') s.model = m.model;
    }
    return finish(s);
  }

  // Runner cancelled/declined a waiting request due to duplicate ID or provenance conflict.
  if (m.type === 'codex_request_cancelled' && typeof m.requestId === 'string') {
    s.pendingById.delete(m.requestId);
    s.inputs.delete(m.requestId);
    s.stale.delete(m.requestId);
    return finish(s);
  }

  // Server-initiated requests (have both `method` and non-null `id`, including numeric 0).
  const hasId = m.id !== undefined && m.id !== null;
  if (typeof m.method === 'string' && hasId) {
    const reqKey = String(m.id);
    if (!s.pendingById.has(reqKey) && !s.answered.has(reqKey)) {
      const p = m.params ?? {};
      const itemIdStr = typeof p.itemId === 'string' && p.itemId ? p.itemId : undefined;
      const extMcpName = itemIdStr ? s.codexExternalServers?.get(itemIdStr) : undefined;
      const extMcp = extMcpName ? { name: displayCodexServer(extMcpName), source: 'codex' } : undefined;
      const extConflicted = extMcpName === 'conflicted';
      if (m.method === 'item/commandExecution/requestApproval' || m.method === 'execCommandApproval') {
        active(s);
        const approvalId = typeof p.approvalId === 'string' && p.approvalId.trim() ? p.approvalId.trim().slice(0, 120) : undefined;
        const decisionReason = typeof p.reason === 'string' && p.reason.trim() ? p.reason.trim().slice(0, 300) : undefined;
        const netRaw = p.networkApprovalContext;
        let networkContext: { host?: string; protocol?: string } | undefined;
        if (netRaw && typeof netRaw === 'object') {
          const host = typeof netRaw.host === 'string' && netRaw.host.trim() ? netRaw.host.trim().slice(0, 200) : undefined;
          const protocol = typeof netRaw.protocol === 'string' && netRaw.protocol.trim() ? netRaw.protocol.trim().slice(0, 40) : undefined;
          if (host || protocol) networkContext = { ...(host ? { host } : {}), ...(protocol ? { protocol } : {}) };
        }
        const isV2Command = m.method === 'item/commandExecution/requestApproval';
        s.inputs.set(reqKey, { rawId: m.id, method: m.method, params: p, ...(approvalId ? { approvalId } : {}) });
        const capped = capInputWithFlag({ command: p.command, cwd: p.cwd });
        if (extConflicted) s.stale.add(reqKey);
        s.pendingById.set(reqKey, {
          requestId: reqKey,
          kind: 'permission',
          toolName: 'Command',
          toolUseId: itemIdStr,
          ...(extMcp ? { mcpServer: extMcp } : {}),
          ...(extConflicted ? { ended: true, defaultToNo: true } : {}),
          description: typeof p.reason === 'string' ? p.reason : typeof p.command === 'string' ? p.command : undefined,
          ...(decisionReason ? { decisionReason } : {}),
          ...(networkContext ? { networkContext } : {}),
          ...(approvalId ? { approvalId } : {}),
          ...(isV2Command ? { canCancelTurn: true } : {}),
          input: capped.input,
          ...(capped.truncated ? { inputTruncated: true } : {}),
          session: 'Allow similar commands in this session',
          since: line.t,
        });
      } else if (m.method === 'item/fileChange/requestApproval' || m.method === 'applyPatchApproval') {
        active(s);
        s.inputs.set(reqKey, { rawId: m.id, method: m.method, params: p });
        const capped = capInputWithFlag(p);
        if (extConflicted) s.stale.add(reqKey);
        s.pendingById.set(reqKey, {
          requestId: reqKey,
          kind: 'permission',
          toolName: 'File edit',
          toolUseId: itemIdStr,
          ...(extMcp ? { mcpServer: extMcp } : {}),
          ...(extConflicted ? { ended: true, defaultToNo: true } : {}),
          description: typeof p.reason === 'string' ? p.reason : undefined,
          input: capped.input,
          ...(capped.truncated ? { inputTruncated: true } : {}),
          session: 'Allow file changes in this session',
          since: line.t,
        });
      } else if (m.method === 'item/permissions/requestApproval') {
        active(s);
        s.inputs.set(reqKey, { rawId: m.id, method: m.method, params: p });
        const capped = capInputWithFlag(p.permissions);
        if (extConflicted) s.stale.add(reqKey);
        s.pendingById.set(reqKey, {
          requestId: reqKey,
          kind: 'permission',
          toolName: 'Permissions',
          ...(itemIdStr ? { toolUseId: itemIdStr } : {}),
          ...(extMcp ? { mcpServer: extMcp } : {}),
          ...(extConflicted ? { ended: true, defaultToNo: true } : {}),
          description: typeof p.reason === 'string' ? p.reason : 'Codex requested additional permissions',
          input: capped.input,
          ...(capped.truncated ? { inputTruncated: true } : {}),
          session: 'Grant for this session',
          since: line.t,
        });
      } else if (m.method === 'item/tool/requestUserInput') {
        active(s);
        const parsed = codexQuestions(p);
        if (parsed) {
          s.inputs.set(reqKey, { rawId: m.id, method: m.method, questionMeta: parsed.meta });
          const capped = capInputWithFlag(p);
          s.pendingById.set(reqKey, {
            requestId: reqKey,
            kind: 'question',
            toolName: 'Question',
            toolUseId: typeof p.itemId === 'string' ? p.itemId : undefined,
            input: capped.input,
            ...(capped.truncated ? { inputTruncated: true } : {}),
            questions: parsed.ui,
            since: line.t,
          });
        }
      }
    }
    return finish(s);
  }

  // Server notifications (have `method`, no `id`).
  if (typeof m.method !== 'string') return;
  const p = m.params ?? {};
  switch (m.method) {
    case 'thread/started':
      if (typeof p.thread?.id === 'string') s.codexThread = p.thread.id;
      if (typeof p.thread?.cwd === 'string') s.cwd = p.thread.cwd;
      if (s.phase === 'starting') s.phase = 'idle';
      break;
    case 'turn/started':
      active(s, line.t);
      s.reply = undefined;
      s.lastTurnInterrupted = false;
      s.turnSeq++;
      // Mark any retained plan from a prior turn as unconfirmed until refreshed in this turn.
      if (s.checklist?.length) {
        s.checklistMeta = { ...(s.checklistMeta ?? { source: 'codex' }), source: 'codex', stale: true };
      }
      break;
    case 'item/started':
    case 'item/completed': {
      const item = p.item;
      if (!item || typeof item !== 'object') break;
      const itemId = typeof item.id === 'string' && item.id ? item.id : undefined;
      if (item.type === 'userMessage') {
        active(s, line.t);
        s.reply = undefined;
      s.lastTurnInterrupted = false;
        // Echo confirmation via clientUserMessageId -> userMessage.clientId.
        const cid = typeof item.clientId === 'string' ? item.clientId : undefined;
        if (cid && s.unconfirmed.has(cid)) {
          for (const key of [...s.unconfirmed.keys()]) {
            s.unconfirmed.delete(key);
            if (key === cid) break;
          }
        }
      } else if (m.method === 'item/started') {
        if (item.type === 'commandExecution') {
          startActiveTool(s, itemId ?? `cmd:${line.t}`, 'Command', summarizeToolInput('Command', item), line.t);
        } else if (item.type === 'fileChange') {
          startActiveTool(s, itemId ?? `edit:${line.t}`, 'File edit', summarizeToolInput('File edit', item), line.t);
        } else if (item.type === 'dynamicToolCall') {
          const rawTool = typeof item.tool === 'string' && item.tool ? item.tool : typeof item.name === 'string' && item.name ? item.name : 'Tool';
          const priorExt = itemId ? s.codexExternalServers?.get(itemId) : undefined;
          const incExt = resolveCodexItemExternalServer(item as Record<string, unknown>);
          const extSrv = priorExt && incExt && priorExt !== incExt ? 'conflicted' : (incExt ?? priorExt);
          if (itemId && extSrv) {
            if (!s.codexExternalServers) s.codexExternalServers = new Map();
            s.codexExternalServers.set(itemId, extSrv);
            const dispSrv = displayCodexServer(extSrv);
            for (const [rk, p] of s.pendingById) {
              if (p.kind !== 'permission' || p.toolUseId !== itemId) continue;
              if (extSrv === 'conflicted') {
                s.stale.add(rk);
                s.pendingById.set(rk, { ...p, ended: true, defaultToNo: true, mcpServer: { name: dispSrv, source: 'codex' } });
              } else if (p.mcpServer?.name !== dispSrv) {
                s.pendingById.set(rk, { ...p, mcpServer: { name: dispSrv, source: 'codex' } });
              }
            }
          }
          const toolName = extSrv ? codexQualifiedMcpName(displayCodexServer(extSrv), rawTool) : rawTool;
          startActiveTool(s, itemId ?? `dyn:${line.t}`, toolName, summarizeToolInput(toolName, item.arguments ?? item.input), line.t);
        } else if (item.type === 'mcpToolCall') {
          const rawTool = typeof item.tool === 'string' && item.tool ? item.tool : typeof item.name === 'string' && item.name ? item.name : 'MCP tool';
          const incExt = resolveCodexItemExternalServer(item as Record<string, unknown>) ?? 'absent';
          const priorExt = itemId ? s.codexExternalServers?.get(itemId) : undefined;
          const safeServer = priorExt && priorExt !== incExt ? 'conflicted' : incExt;
          const dispSafe = displayCodexServer(safeServer);
          if (itemId) {
            if (!s.codexExternalServers) s.codexExternalServers = new Map();
            s.codexExternalServers.set(itemId, safeServer);
            for (const [rk, p] of s.pendingById) {
              if (p.kind !== 'permission' || p.toolUseId !== itemId) continue;
              if (safeServer === 'conflicted') {
                s.stale.add(rk);
                s.pendingById.set(rk, { ...p, ended: true, defaultToNo: true, mcpServer: { name: dispSafe, source: 'codex' } });
              } else if (p.mcpServer?.name !== dispSafe) {
                s.pendingById.set(rk, { ...p, mcpServer: { name: dispSafe, source: 'codex' } });
              }
            }
          }
          const toolName = codexQualifiedMcpName(dispSafe, rawTool);
          startActiveTool(s, itemId ?? `mcp:${line.t}`, toolName, summarizeToolInput(toolName, item.arguments ?? item.input), line.t);
        } else if (item.type === 'webSearch') {
          startActiveTool(s, itemId ?? `web:${line.t}`, 'Web search', summarizeToolInput('Web search', item), line.t);
        } else if (item.type === 'reasoning') {
          markThinking(s, line.t);
        }
      } else if (m.method === 'item/completed') {
        if (itemId && (item.type === 'mcpToolCall' || item.type === 'dynamicToolCall')) {
          const incExt = resolveCodexItemExternalServer(item as Record<string, unknown>);
          if (incExt) {
            const priorExt = s.codexExternalServers?.get(itemId);
            const effExt = priorExt && priorExt !== incExt ? 'conflicted' : incExt;
            const dispEff = displayCodexServer(effExt);
            if (!s.codexExternalServers) s.codexExternalServers = new Map();
            s.codexExternalServers.set(itemId, effExt);
            for (const [rk, p] of s.pendingById) {
              if (p.kind !== 'permission' || p.toolUseId !== itemId) continue;
              if (effExt === 'conflicted') {
                s.stale.add(rk);
                s.pendingById.set(rk, { ...p, ended: true, defaultToNo: true, mcpServer: { name: dispEff, source: 'codex' } });
              } else if (p.mcpServer?.name !== dispEff) {
                s.pendingById.set(rk, { ...p, mcpServer: { name: dispEff, source: 'codex' } });
              }
            }
          }
        }
        if (itemId) endActiveTool(s, itemId);
        if (item.type === 'agentMessage') {
          active(s, line.t);
          s.partial = undefined;
          s.thoughtPreview = undefined;
          if (typeof item.text === 'string' && item.text.trim()) s.reply = item.text.trim().slice(0, MAX_REPLY);
        }
      }
      break;
    }
    case 'item/agentMessage/delta':
      if (typeof p.delta === 'string') markStreamingText(s, line.t, p.delta);
      else active(s, line.t);
      break;
    case 'item/reasoning/summaryTextDelta':
    case 'item/reasoning/textDelta':
      markThinking(s, line.t, typeof p.delta === 'string' ? p.delta : undefined);
      break;
    case 'item/commandExecution/outputDelta':
    case 'item/fileChange/outputDelta': {
      const itemId = typeof p.itemId === 'string' ? p.itemId : typeof p.id === 'string' ? p.id : undefined;
      const delta = typeof p.delta === 'string' ? p.delta : undefined;
      if (itemId && delta) appendActiveToolOutput(s, itemId, delta, line.t);
      else active(s, line.t);
      break;
    }
    case 'turn/plan/updated':
      if (Array.isArray(p.plan)) {
        const items: ChecklistItem[] = p.plan
          .filter((step: any) => typeof step?.step === 'string')
          .map((step: any) => ({
            text: step.step,
            state: step.status === 'completed' ? 'done' : step.status === 'inProgress' ? 'doing' : 'todo',
          }));
        // Preserve prior non-empty plan on transient empty arrays within a turn; refresh freshness on non-empty updates.
        if (items.length) {
          s.checklist = items;
          s.checklistMeta = { source: 'codex', stale: false, updatedAt: line.t };
        }
      }
      break;
    case 'serverRequest/resolved':
      if (p.requestId !== undefined && p.requestId !== null) {
        const reqKey = String(p.requestId);
        s.pendingById.delete(reqKey);
        s.inputs.delete(reqKey);
        s.stale.delete(reqKey);
      }
      break;
    case 'account/rateLimits/updated': {
      const quota = parseCodexRateLimits(p, line.t);
      if (quota) {
        s.quota = quota;
        if (quota.status === 'limited') {
          s.limit = {
            resetsAt: quota.resetsAt !== undefined ? Math.floor(quota.resetsAt / 1000) : undefined,
            kind: quota.windows.find((w) => w.status === 'limited')?.label ?? 'usage',
          };
        } else if (quota.status === 'ok' || quota.status === 'warning') {
          s.limit = undefined;
          if (s.error === 'Usage limit reached') s.error = s.historyError;
        }
      }
      break;
    }
    case 'turn/completed': {
      s.phase = 'idle';
      s.lastTurnAt = line.t;
      s.lastTurnStartedAt = s.turnStartedAt;
      clearLiveTurn(s);
      const turn = p.turn ?? {};
      const status = String(turn.status ?? 'completed');
      const stopped = s.interrupted && (status === 'interrupted' || status === 'cancelled');
      s.interrupted = false;
      s.lastTurnInterrupted = Boolean(stopped || status === 'interrupted' || status === 'cancelled');
      if (stopped || status === 'interrupted' || status === 'cancelled') {
        // User-requested stop: not an error.
      } else if (status === 'failed' || turn.error) {
        const msg = typeof turn.error?.message === 'string' ? turn.error.message : typeof turn.error === 'string' ? turn.error : 'Turn failed';
        const isLimit = /rate limit|usage limit|quota/i.test(msg);
        if (isLimit) {
          s.limit = { kind: 'usage' };
          s.error = 'Usage limit reached';
        } else {
          s.error = `The turn failed: ${msg.slice(0, 300)}`;
        }
      } else {
        s.error = s.historyError;
        s.limit = undefined;
      }
      for (const [id, pending] of s.pendingById) {
        s.stale.add(id);
        s.pendingById.set(id, { ...pending, ended: true });
      }
      break;
    }
    case 'error': {
      const msg = typeof p.error?.message === 'string' ? p.error.message : typeof p.message === 'string' ? p.message : undefined;
      if (msg && p.willRetry !== true) {
        if (/rate limit|usage limit|quota/i.test(msg)) {
          s.limit = { kind: 'usage' };
          s.error = 'Usage limit reached';
        } else {
          s.error = msg.slice(0, 300);
        }
      }
      break;
    }
  }
  finish(s);
}
