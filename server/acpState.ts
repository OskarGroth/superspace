// Live state reducer for Antigravity ACP sessions, rebuilding StreamState purely from stream.jsonl.
// Keeps native ACP JSON-RPC messages intact on disk while exposing the exact same StreamState
// contract to Driver, Messaging, and the Solid 2 UI.

import type { Answer, ChecklistItem, CommandOption, ModelOption, PendingRequest, Question } from '../shared/types.ts';
import type { AnswerPayload } from './backends.ts';
import { classifyAcpPermission, fromAcpMode } from './acp.ts';
import type { LogLine } from './runner.ts';
import { byOskar, capInputWithFlag, cleanLiveLine, clearLiveTurn, endActiveTool, finalizePending, initialState, markStreamingText, markThinking, markWorking, NOT_READ, startActiveTool, summarizeToolInput, TOOL_CALL, TOOL_DONE, type StreamState } from './streamState.ts';

const MAX_REPLY = 30_000;

export const ACP_INIT_ID = 'acp-init';
export const ACP_SESSION_META = 'acp_session';
export const ACP_MODELS_META = 'acp_models';
export const ACP_CONTROL_RES = 'acp_control_response';

interface AcpPermissionOption {
  optionId: string;
  name?: string;
  kind?: string;
}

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

function parseOptions(raw: unknown): AcpPermissionOption[] {
  if (!Array.isArray(raw)) return [];
  return raw
    .filter((o: any) => typeof o?.optionId === 'string' && o.optionId.trim())
    .map((o: any) => ({
      optionId: o.optionId,
      name: typeof o.name === 'string' ? o.name : undefined,
      kind: typeof o.kind === 'string' ? o.kind : undefined,
    }));
}

function isInteractionQuestion(params: any): boolean {
  return classifyAcpPermission(params).kind === 'question';
}

function modelsFromConfigOptions(configOptions: unknown): { models?: ModelOption[]; currentModel?: string; currentMode?: string } {
  if (!Array.isArray(configOptions)) return {};
  let models: ModelOption[] | undefined;
  let currentModel: string | undefined;
  let currentMode: string | undefined;
  for (const opt of configOptions) {
    if (!opt || typeof opt !== 'object') continue;
    if (opt.id === 'model' || opt.category === 'model') {
      if (typeof opt.currentValue === 'string' && opt.currentValue) currentModel = opt.currentValue;
      if (Array.isArray(opt.options)) {
        const flat = opt.options.flatMap((entry: any) => (Array.isArray(entry?.options) ? entry.options : [entry]));
        const mapped: ModelOption[] = flat
          .filter((e: any) => typeof e?.value === 'string' && e.value)
          .map((e: any) => ({
            value: e.value,
            label: typeof e.name === 'string' && e.name ? e.name : e.value,
            ...(typeof e.description === 'string' ? { description: e.description } : {}),
          }));
        if (mapped.length) models = mapped;
      }
    } else if (opt.id === 'mode' || opt.category === 'mode') {
      const m = fromAcpMode(opt.currentValue);
      if (m) currentMode = m;
    }
  }
  return { models, currentModel, currentMode };
}

function checklistFromSteps(rawInput: unknown): ChecklistItem[] | undefined {
  if (!rawInput || typeof rawInput !== 'object') return undefined;
  const steps = (rawInput as { steps?: unknown }).steps;
  if (!Array.isArray(steps)) return undefined;
  const items: ChecklistItem[] = steps
    .filter((st: any) => typeof st?.title === 'string' && st.title.trim())
    .map((st: any) => ({
      text: st.title.trim(),
      state: st.status === 'done' || st.status === 'completed' ? 'done' : st.status === 'in_progress' || st.status === 'doing' ? 'doing' : 'todo',
    }));
  return items.length ? items : undefined;
}

/**
 * Serializes an Antigravity ACP log line while omitting bulky base64 image payloads so runner
 * logs stay compact and never leak tokens.
 */
export function acpRedactLog(line: LogLine): string {
  const json = JSON.stringify(line);
  if (!json.includes('data:') && !json.includes('"base64"') && !json.includes('"image"') && !json.includes('SUPERSPACE_MCP_TOKEN')) return json;
  return JSON.stringify(line, (key, value) => {
    if (key === 'SUPERSPACE_MCP_TOKEN') return '[redacted]';
    if (typeof value === 'string' && value.startsWith('data:') && value.length > 256) {
      return `data:[omitted ${value.length} chars]`;
    }
    if (value && typeof value === 'object' && value.type === 'base64' && typeof value.data === 'string') {
      return { type: 'base64', media_type: value.media_type, omittedBytes: Math.floor((value.data.length * 3) / 4) };
    }
    if (value && typeof value === 'object' && value.type === 'image' && typeof value.data === 'string') {
      return { type: 'image', mimeType: value.mimeType, omittedBytes: Math.floor((value.data.length * 3) / 4) };
    }
    return value;
  });
}

/** Translates Superspace's Answer into the exact ACP JSON-RPC response payload. */
export function acpBuildAnswer(pending: PendingRequest | undefined, stale: boolean, answer: Answer, state: StreamState, requestId: string): AnswerPayload {
  const raw = state.inputs.get(requestId) as
    | {
        method?: string;
        options?: AcpPermissionOption[];
        questionKey?: string;
        questionId?: string;
      }
    | undefined;
  const options = raw?.options ?? [];
  // Match in caller-specified priority order so agent-supplied option ordering can never widen scope.
  const pickByKind = (...kinds: string[]): AcpPermissionOption | undefined => {
    for (const kind of kinds) {
      const found = options.find((o) => o.kind === kind);
      if (found) return found;
    }
    return undefined;
  };

  const cancelOrReject = (): Record<string, unknown> => {
    const reject = pickByKind('reject_once', 'reject_always');
    return {
      result: reject
        ? { outcome: { outcome: 'selected', optionId: reject.optionId } }
        : { outcome: { outcome: 'cancelled' } },
    };
  };

  if (stale || !pending) return { response: { result: { outcome: { outcome: 'cancelled' } } } };

  if (answer.behavior === 'deny') return { response: cancelOrReject() };

  if (answer.behavior === 'answer') {
    if (pending.kind !== 'question') return { error: 'Not a question' };
    const chosen =
      (raw?.questionKey ? answer.answers[raw.questionKey] : undefined) ??
      (raw?.questionId ? answer.answers[raw.questionId] : undefined) ??
      Object.values(answer.answers)[0];
    if (typeof chosen !== 'string' || !chosen.trim()) return { error: 'Pick an answer' };
    const exact = options.find((o) => o.optionId === chosen || (o.name && o.name === chosen));
    if (!exact) return { error: 'That option is not offered by this question' };
    return { response: { result: { outcome: { outcome: 'selected', optionId: exact.optionId } } } };
  }

  if (pending.kind !== 'permission') return { error: 'Questions need an answer' };
  if (answer.remember === 'always') {
    const always = pickByKind('allow_always');
    if (!always) return { error: 'Antigravity offers no “always allow” option for this prompt' };
    return { response: { result: { outcome: { outcome: 'selected', optionId: always.optionId } } } };
  }
  if (answer.remember === 'session') {
    return { error: 'Antigravity does not offer a separate session-only allow option; use Allow or Always allow' };
  }
  // Ordinary "Allow" MUST strictly select a one-time option; never silently broaden to allow_always.
  const once = pickByKind('allow_once');
  if (!once) return { error: 'Antigravity offers no one-time allow option for this prompt' };
  return { response: { result: { outcome: { outcome: 'selected', optionId: once.optionId } } } };
}

export function acpInitialState(): StreamState {
  return initialState();
}

export function acpReduce(s: StreamState, line: LogLine): void {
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
    if (m?.type === ACP_SESSION_META && typeof m.sessionId === 'string') {
      s.acpSession = m.sessionId;
      if (typeof m.cwd === 'string') s.cwd = m.cwd;
      if (typeof m.model === 'string') s.model = m.model;
      if (typeof m.permissionMode === 'string') s.permissionMode = m.permissionMode;
      if (s.phase === 'starting') s.phase = 'idle';
      return finish(s);
    }
    if (m?.type === ACP_MODELS_META && Array.isArray(m.models)) {
      s.models = m.models;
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
      s.error = `Antigravity stopped unexpectedly (${why})${detail ? `: ${detail.slice(0, 300)}` : ''}`;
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
    if (line.signal === 'spawn-error') s.error = 'Could not start agy';
    return finish(s);
  }

  const m = line.msg;
  if (!m || typeof m !== 'object') return;

  if (line.dir === 'in') {
    if (m.type === 'acp_init') {
      s.runnerGen++;
      s.runnerIncarnation = `${line.t}:${s.runnerGen}`;
      s.phase = 'starting';
      s.error = undefined;
      s.historyError = undefined;
      s.interrupted = false;
      s.permissionMode = typeof m.permissionMode === 'string' ? m.permissionMode : undefined;
      s.cwd = undefined;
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
    } else if (m.type === 'acp_answer' && typeof m.requestId === 'string') {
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

  // Outgoing (runner synthetic outcomes and ACP server messages).
  if (m.type === 'acp_history_error') {
    s.historyError = typeof m.message === 'string' ? m.message.slice(0, 300) : 'Superspace could not save conversation history (items.jsonl)';
    s.error = s.historyError;
    return finish(s);
  }

  if (m.type === 'acp_turn_ack') {
    active(s, line.t);
    s.reply = undefined;
    s.lastTurnInterrupted = false;
    s.turnSeq++;
    if (s.checklist?.length) {
      s.checklistMeta = { ...(s.checklistMeta ?? { source: 'antigravity' }), source: 'antigravity', stale: true };
    }
    const cid = typeof m.clientUserMessageId === 'string' ? m.clientUserMessageId : undefined;
    if (cid && s.unconfirmed.has(cid)) {
      for (const key of [...s.unconfirmed.keys()]) {
        s.unconfirmed.delete(key);
        if (key === cid) break;
      }
    }
    return finish(s);
  }

  if (m.type === 'acp_turn_failed') {
    s.phase = 'idle';
    clearLiveTurn(s);
    s.interrupted = false;
    const cid = typeof m.clientUserMessageId === 'string' ? m.clientUserMessageId : undefined;
    if (cid && s.unconfirmed.has(cid)) {
      const lostMsg = s.unconfirmed.get(cid)!;
      s.unconfirmed.delete(cid);
      s.lost = [...(s.lost ?? []), lostMsg].slice(-20);
    }
    const errText = typeof m.error === 'string' ? m.error.slice(0, 300) : 'Turn failed';
    s.error = /rate limit|usage limit|quota|resource_exhausted/i.test(errText) ? ((s.limit = { kind: 'usage' }), 'Usage limit reached') : `The turn failed: ${errText}`;
    for (const [id, pending] of s.pendingById) {
      s.stale.add(id);
      s.pendingById.set(id, { ...pending, ended: true });
    }
    return finish(s);
  }

  if (m.type === 'acp_turn_done') {
    s.phase = 'idle';
    s.lastTurnAt = line.t;
    s.lastTurnStartedAt = s.turnStartedAt;
    clearLiveTurn(s);
    const cid = typeof m.clientUserMessageId === 'string' ? m.clientUserMessageId : undefined;
    if (cid && s.unconfirmed.has(cid)) {
      for (const key of [...s.unconfirmed.keys()]) {
        s.unconfirmed.delete(key);
        if (key === cid) break;
      }
    }
    if (typeof m.reply === 'string' && m.reply.trim()) s.reply = m.reply.trim().slice(0, MAX_REPLY);
    const stopReason = String(m.stopReason ?? 'end_turn');
    const stopped = s.interrupted && (stopReason === 'cancelled' || stopReason === 'interrupted');
    s.interrupted = false;
    s.lastTurnInterrupted = Boolean(stopped || stopReason === 'cancelled' || stopReason === 'interrupted');
    if (stopped || stopReason === 'cancelled' || stopReason === 'interrupted') {
      // User-requested stop: not an error.
    } else if (m.error) {
      const errMsg = String(m.error).slice(0, 300);
      if (/rate limit|usage limit|quota|resource_exhausted/i.test(errMsg)) {
        s.limit = { kind: 'usage' };
        s.error = 'Usage limit reached';
      } else {
        s.error = `The turn failed: ${errMsg}`;
      }
    } else {
      s.error = s.historyError;
      s.limit = undefined;
    }
    for (const [id, pending] of s.pendingById) {
      s.stale.add(id);
      s.pendingById.set(id, { ...pending, ended: true });
    }
    return finish(s);
  }

  if (m.type === ACP_CONTROL_RES) {
    const reqId = String(m.requestId ?? '');
    if (reqId === ACP_INIT_ID) {
      if (m.ok) {
        if (s.phase === 'starting') s.phase = 'idle';
      } else {
        s.error = `Antigravity refused to start: ${String(m.error ?? 'initialize failed')}`;
      }
    } else if (reqId.startsWith('superspace-')) {
      s.controls.set(reqId, m.ok ? { ok: true } : { ok: false, error: String(m.error ?? 'Refused') });
      if (m.ok && typeof m.permissionMode === 'string') s.permissionMode = m.permissionMode;
      if (m.ok && typeof m.model === 'string') s.model = m.model;
    }
    return finish(s);
  }

  // Runner cancelled a pending permission request immediately during interrupt.
  if (m.type === 'acp_request_cancelled' && typeof m.requestId === 'string') {
    s.pendingById.delete(m.requestId);
    s.inputs.delete(m.requestId);
    s.suggestions.delete(m.requestId);
    s.stale.delete(m.requestId);
    return finish(s);
  }

  // Generation-scoped permission / interaction request forwarded by acpAgent.ts.
  if (m.type === 'acp_request' && typeof m.requestId === 'string' && typeof m.method === 'string') {
    const reqKey = m.requestId;
    if (!s.pendingById.has(reqKey) && !s.answered.has(reqKey) && m.method === 'session/request_permission') {
      active(s);
      const p = m.params ?? {};
      const tc = p.toolCall ?? {};
      const options = parseOptions(p.options);
      if (isInteractionQuestion(p) && options.length) {
        const questionText = typeof tc.title === 'string' && tc.title.trim() ? tc.title.trim() : 'Choose an option';
        const q: Question = {
          question: questionText,
          header: 'Question',
          multiSelect: false,
          options: options.map((o) => ({ label: o.name?.trim() || o.optionId })),
        };
        s.inputs.set(reqKey, { method: m.method, options, questionKey: questionText, questionId: tc.toolCallId });
        const capped = capInputWithFlag(tc.rawInput ?? tc.args);
        s.pendingById.set(reqKey, {
          requestId: reqKey,
          kind: 'question',
          toolName: 'Question',
          toolUseId: typeof tc.toolCallId === 'string' ? tc.toolCallId : undefined,
          input: capped.input,
          ...(capped.truncated ? { inputTruncated: true } : {}),
          questions: [q],
          since: line.t,
        });
      } else {
        const hasAlways = options.some((o) => o.kind === 'allow_always');
        s.inputs.set(reqKey, { method: m.method, options });
        const capped = capInputWithFlag(tc.rawInput ?? tc.args);
        s.pendingById.set(reqKey, {
          requestId: reqKey,
          kind: 'permission',
          toolName: typeof tc.name === 'string' && tc.name ? tc.name : typeof tc.kind === 'string' && tc.kind ? tc.kind : 'Tool',
          toolUseId: typeof tc.toolCallId === 'string' ? tc.toolCallId : undefined,
          description: typeof tc.title === 'string' && tc.title ? tc.title : undefined,
          input: capped.input,
          ...(capped.truncated ? { inputTruncated: true } : {}),
          ...(hasAlways ? { always: 'Always allow this action' } : {}),
          since: line.t,
        });
      }
    }
    return finish(s);
  }

  // Native ACP `session/update` notifications.
  if (m.method === 'session/update' && m.params?.update && typeof m.params.update === 'object') {
    const u = m.params.update;
    switch (u.sessionUpdate) {
      case 'agent_message_chunk': {
        const text = u.content?.type === 'text' && typeof u.content.text === 'string' ? u.content.text : '';
        if (text) markStreamingText(s, line.t, text);
        else active(s, line.t);
        break;
      }
      case 'agent_thought_chunk': {
        const thought =
          u.content?.type === 'text' && typeof u.content.text === 'string'
            ? u.content.text
            : typeof u.text === 'string'
              ? u.text
              : undefined;
        markThinking(s, line.t, thought);
        break;
      }
      case 'current_mode_update': {
        const mode = fromAcpMode(u.currentModeId);
        // Super runs over ACP's 'default' wire mode; don't let ACP echo downgrade displayed mode.
        if (mode && !(s.permissionMode === 'super' && mode === 'default')) s.permissionMode = mode;
        break;
      }
      case 'config_option_update': {
        const parsed = modelsFromConfigOptions(u.configOptions);
        if (parsed.models) s.models = parsed.models;
        if (parsed.currentModel) s.model = parsed.currentModel;
        if (parsed.currentMode && !(s.permissionMode === 'super' && parsed.currentMode === 'default')) s.permissionMode = parsed.currentMode;
        break;
      }
      case 'available_commands_update': {
        if (Array.isArray(u.availableCommands)) {
          const cmds: CommandOption[] = u.availableCommands
            .filter((c: any) => typeof c?.name === 'string' && c.name)
            .map((c: any) => ({
              name: c.name,
              description: typeof c.description === 'string' ? c.description.slice(0, 300) : undefined,
              argumentHint: typeof c.input?.hint === 'string' ? c.input.hint : undefined,
            }));
          if (cmds.length) s.commands = cmds;
        }
        break;
      }
      case 'plan': {
        if (Array.isArray(u.entries)) {
          const items: ChecklistItem[] = u.entries
            .filter((e: any) => typeof e?.content === 'string' && e.content.trim())
            .map((e: any) => ({
              text: e.content.trim(),
              state: e.status === 'completed' || e.status === 'done' ? 'done' : e.status === 'in_progress' ? 'doing' : 'todo',
            }));
          if (items.length) {
            s.checklist = items;
            s.checklistMeta = { source: 'antigravity', stale: false, updatedAt: line.t };
          }
        }
        break;
      }
      case 'tool_call':
      case 'tool_call_update': {
        active(s, line.t);
        const callId = typeof u.toolCallId === 'string' && u.toolCallId ? u.toolCallId : '__default__';
        const rawInput = u.rawInput ?? u.args;
        const isFocusUpdate = u.name === 'update_focus' || u.title === 'Update focus';
        const isStepsUpdate = u.name === 'update_steps' || u.title === 'Update steps' || Boolean(s.pendingSteps?.has(callId));
        if (isFocusUpdate) {
          const focusLine = cleanLiveLine((rawInput as Record<string, unknown> | undefined)?.focus, 140);
          if (focusLine) s.focus = focusLine;
        }
        if (isStepsUpdate) {
          const parsed = checklistFromSteps(rawInput);
          if (u.status === 'failed' || u.status === 'cancelled') {
            s.pendingSteps?.delete(callId);
          } else if (u.status === 'completed') {
            const committed = parsed ?? s.pendingSteps?.get(callId);
            s.pendingSteps?.delete(callId);
            if (committed?.length) {
              s.checklist = committed;
              s.checklistMeta = { source: 'antigravity', stale: false, updatedAt: line.t };
            }
          } else if (parsed?.length) {
            if (!s.pendingSteps) s.pendingSteps = new Map();
            s.pendingSteps.set(callId, parsed);
          }
        } else if (!isFocusUpdate) {
          if (u.status === 'completed' || u.status === 'failed' || u.status === 'cancelled') {
            endActiveTool(s, callId);
          } else {
            const toolName =
              (typeof u.name === 'string' && u.name.trim()) ||
              (typeof u.title === 'string' && u.title.trim()) ||
              (typeof u.kind === 'string' && u.kind.trim()) ||
              'Tool';
            const summary =
              (typeof u.title === 'string' && u.title.trim() && u.title.trim() !== toolName ? u.title.trim() : undefined) ??
              summarizeToolInput(toolName, rawInput);
            startActiveTool(s, callId, toolName, summary, line.t);
          }
        }
        break;
      }
    }
  }
  finish(s);
}
