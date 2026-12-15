// Codex through OpenAI's official `codex app-server` JSON-RPC protocol over stdio, inside a
// session's detached runner (server/runner.ts).
//
// - Strictly stdio (never `--listen`), ChatGPT subscription login enforced via both
//   `-c forced_login_method="chatgpt"` and `account/read` (`type === 'chatgpt'`).
// - OS-level macOS Seatbelt read-deny on Superspace's state & socket directories via
//   `default_permissions` / `permissions.<id>.filesystem`.
// - Superspace's 4 cross-agent tools (`agentTools.ts`) are exposed natively via Codex
//   `dynamicTools` (`item/tool/call`) on the same stdio channel — zero extra socket keys.
// - Completed ThreadItems are appended to `<sessionDir>/items.jsonl` (uncompacted history).

import { randomUUID } from 'node:crypto';
import { appendFileSync } from 'node:fs';
import { PERMISSION_MODES, type Effort, type ModelOption, type PermissionMode } from '../shared/types.ts';
import type { AgentIO, AgentRun } from './backends.ts';
import { INSTRUCTIONS, sanitizeToolAnswerImages, TOOL_SPECS, type ToolAnswer } from './agentTools.ts';
import { isGuardedPermission } from './acp.ts';
import { codexApprovalPolicy, codexEffort, codexGuardConfigArgs, type CodexLaunch } from './codex.ts';
import { CODEX_CONTROL_RES, CODEX_INIT_ID, CODEX_MODELS_META, CODEX_RATE_LIMITS_META, CODEX_THREAD_META, resolveCodexItemExternalServer } from './codexState.ts';
import { redactBinaryImageBlock, redactStructuredSecrets } from './acpState.ts';
import { codexItemsPath } from './codexEntries.ts';
import { attachedFileName } from './attachments.ts';
import { lines, type Launch } from './runner.ts';
import { TOOL_CALL, TOOL_DONE } from './streamState.ts';

const TOOL_WAIT_MS = Number(process.env.SUPERSPACE_TOOL_WAIT_MS) || 10 * 60_000;
const RPC_TIMEOUT_MS = Number(process.env.SUPERSPACE_CODEX_RPC_TIMEOUT_MS) || 60_000;

type JsonRpcId = string | number;

interface QueuedTurn {
  uuid: string;
  input: unknown[];
}

function toCodexInput(content: unknown): unknown[] {
  if (typeof content === 'string') return [{ type: 'text', text: content, text_elements: [] }];
  if (!Array.isArray(content)) return [{ type: 'text', text: String(content ?? ''), text_elements: [] }];
  const out: unknown[] = [];
  for (const block of content) {
    if (!block || typeof block !== 'object') continue;
    if (block.type === 'text' && typeof block.text === 'string') {
      out.push({ type: 'text', text: block.text, text_elements: [] });
    } else if (block.type === 'image' && block.source?.type === 'base64' && typeof block.source.data === 'string') {
      const mime = typeof block.source.media_type === 'string' ? block.source.media_type : 'image/png';
      out.push({ type: 'image', url: `data:${mime};base64,${block.source.data}` });
    }
  }
  return out.length ? out : [{ type: 'text', text: '', text_elements: [] }];
}

const DYNAMIC_TOOLS = TOOL_SPECS.map((t) => ({
  type: 'function',
  name: t.name,
  description: t.description,
  inputSchema: t.inputSchema,
}));

export async function runCodex(launch: Launch, env: NodeJS.ProcessEnv, io: AgentIO): Promise<AgentRun> {
  if (typeof launch.bin !== 'string' || !launch.bin.trim()) throw new Error('No codex to run');
  const o = launch.options as CodexLaunch;
  if (!PERMISSION_MODES.includes(o.permissionMode)) throw new Error(`Superspace never starts Codex in ${String(o.permissionMode)} mode`);

  const launchedMode: PermissionMode = o.review ? 'plan' : o.permissionMode;
  let currentMode: PermissionMode = launchedMode;
  let currentModel: string | undefined = o.model;
  let currentEffort: Effort | undefined = o.effort;

  // Guard assertions: approvalPolicy='never' is only permitted for an explicit non-review Super runner.
  const initialPolicy = codexApprovalPolicy(currentMode);
  if (initialPolicy === 'never' && (o.review || launchedMode !== 'super')) {
    throw new Error('Superspace only allows approvalPolicy=never in non-review Super mode');
  }

  const args = ['app-server', '--stdio', ...codexGuardConfigArgs(currentMode, o.guardedPaths, o.guardedFiles)];
  const child = io.spawn(launch.bin, args, launch.cwd, env);
  const itemsPath = codexItemsPath(io.dir);

  let nextRpcId = 1;
  const pendingRpc = new Map<string, { resolve: (v: any) => void; reject: (e: Error) => void; timer: NodeJS.Timeout }>();
  // Pending server-initiated approval / user-input requests waiting for Oskar, keyed by String(rpcId).
  const waiting = new Map<string, { rawId: JsonRpcId; method: string; params: any }>();
  // Pending Superspace dynamic tool calls waiting for the host (messaging.ts).
  const toolCalls = new Map<string, { rawId: JsonRpcId; turnId?: string; timer: NodeJS.Timeout }>();

  let threadId: string | undefined = o.threadId;
  let activeTurnId: string | undefined;
  let activeTurnMode: PermissionMode | undefined;
  let pendingDowngrade: { requestId: string; prevMode: PermissionMode; nextMode: PermissionMode; interrupting?: boolean } | undefined;
  let turnBusy = false;
  let ready = false;
  let ended = false;
  const queue: QueuedTurn[] = [];

  const writeRpc = (payload: Record<string, unknown>) => {
    if (ended || child.stdin.destroyed) return;
    child.stdin.write(JSON.stringify(payload) + '\n');
  };

  const rpcRequest = (method: string, params: Record<string, unknown>): Promise<any> =>
    new Promise((resolve, reject) => {
      const id = nextRpcId++;
      const key = String(id);
      const timer = setTimeout(() => {
        pendingRpc.delete(key);
        reject(new Error(`codex ${method} timed out`));
      }, RPC_TIMEOUT_MS);
      timer.unref();
      pendingRpc.set(key, { resolve, reject, timer });
      writeRpc({ jsonrpc: '2.0', id, method, params });
    });

  const rpcNotify = (method: string, params?: Record<string, unknown>) => {
    writeRpc(params ? { jsonrpc: '2.0', method, params } : { jsonrpc: '2.0', method });
  };

  const rpcRespond = (id: JsonRpcId, result: unknown) => {
    writeRpc({ jsonrpc: '2.0', id, result });
  };

  const rpcRespondError = (id: JsonRpcId, code: number, message: string) => {
    writeRpc({ jsonrpc: '2.0', id, error: { code, message } });
  };

  const turnExternalServers = new Map<string, string>();
  /** Request keys retired once answered, cancelled, completed, or conflicted: never reusable by replacement requests. */
  const retiredRequestKeys = new Set<string>();
  /** Dynamic tool call RPC keys already seen in this session so duplicate wire requests never execute twice. */
  const seenToolCallKeys = new Set<string>();
  const declineWaitingEntry = (key: string, entry: { rawId: JsonRpcId; method: string; params: any }, emitCancelled = true) => {
    waiting.delete(key);
    retiredRequestKeys.add(key);
    if (entry.method === 'item/permissions/requestApproval') rpcRespond(entry.rawId, { permissions: {} });
    else if (entry.method === 'item/tool/requestUserInput') rpcRespond(entry.rawId, { answers: {} });
    else rpcRespond(entry.rawId, { decision: 'decline' });
    if (emitCancelled) io.log({ dir: 'out', msg: { type: 'codex_request_cancelled', requestId: key } });
  };
  const expireToolCallsForRpcKey = (rpcKey: string, collidingRawId?: JsonRpcId) => {
    for (const [id, tc] of [...toolCalls.entries()]) {
      if (String(tc.rawId) === rpcKey) {
        toolCalls.delete(id);
        clearTimeout(tc.timer);
        io.log({ dir: 'meta', msg: { type: TOOL_DONE, id, expired: true } });
        // If a cross-type alias collision retired a distinct original dynamic-tool wire ID, respond
        // explicitly with failure so the original RPC is never left stranded.
        if (collidingRawId !== undefined && tc.rawId !== collidingRawId) {
          rpcRespond(tc.rawId, {
            contentItems: [{ type: 'inputText', text: 'Tool call cancelled due to colliding request id.' }],
            success: false,
          });
        }
      }
    }
  };
  const cancelAllWaitingPermissions = () => {
    for (const [key, entry] of [...waiting.entries()]) {
      declineWaitingEntry(key, entry, true);
    }
  };
  let awaitingCheckpoint = false;
  let checkpointTimer: NodeJS.Timeout | undefined;
  const releaseCheckpoint = () => {
    clearTimeout(checkpointTimer);
    checkpointTimer = undefined;
    if (!awaitingCheckpoint) return;
    awaitingCheckpoint = false;
    pumpQueue();
  };
  const holdForCheckpoint = () => {
    awaitingCheckpoint = true;
    clearTimeout(checkpointTimer);
    // Idle-host fallback (reset every 2s by host `checkpoint_wait` heartbeats while capture runs)
    // so slow captures/leases never release prematurely while an offline host never deadlocks.
    checkpointTimer = setTimeout(releaseCheckpoint, 15_000);
    checkpointTimer.unref();
  };

  const finishPendingDowngrade = (ok: boolean, error?: string) => {
    const p = pendingDowngrade;
    if (!p) return;
    pendingDowngrade = undefined;
    if (!ok) currentMode = p.prevMode;
    io.log({
      dir: 'out',
      msg: {
        type: CODEX_CONTROL_RES,
        requestId: p.requestId,
        ok,
        ...(ok ? { permissionMode: currentMode } : { error: error ?? 'Could not interrupt the active turn to apply mode change.' }),
      },
    });
  };

  const triggerPendingDowngradeInterrupt = () => {
    const p = pendingDowngrade;
    if (!p || p.interrupting || !threadId || !activeTurnId) return;
    p.interrupting = true;
    void rpcRequest('turn/interrupt', { threadId, turnId: activeTurnId })
      .then(() => finishPendingDowngrade(true))
      .catch((err) => finishPendingDowngrade(false, `Could not interrupt active turn: ${err instanceof Error ? err.message : String(err)}`));
  };

  const pumpQueue = () => {
    if (!ready || ended || turnBusy || awaitingCheckpoint || !threadId || !queue.length) return;
    const next = queue.shift()!;
    turnBusy = true;
    activeTurnMode = currentMode;
    const approvalPolicy = codexApprovalPolicy(currentMode);
    const effort = codexEffort(currentEffort);
    const params: Record<string, unknown> = {
      threadId,
      input: next.input,
      clientUserMessageId: next.uuid,
      approvalPolicy,
      ...(currentModel && currentModel !== 'default' ? { model: currentModel } : {}),
      ...(effort ? { effort } : {}),
    };
    void rpcRequest('turn/start', params)
      .then((res) => {
        if (typeof res?.turn?.id === 'string') {
          activeTurnId = res.turn.id;
          triggerPendingDowngradeInterrupt();
        }
      })
      .catch((err) => {
        turnBusy = false;
        activeTurnId = undefined;
        activeTurnMode = undefined;
        finishPendingDowngrade(true);
        io.log({
          dir: 'out',
          msg: { type: 'codex_turn_failed', clientUserMessageId: next.uuid, error: err instanceof Error ? err.message : String(err) },
        });
        pumpQueue();
      });
  };

  const isExecutableApproval = (method: string) =>
    method === 'item/commandExecution/requestApproval' ||
    method === 'item/fileChange/requestApproval' ||
    method === 'execCommandApproval' ||
    method === 'applyPatchApproval';

  const isCodexGuardedRequest = (params: unknown): boolean => {
    if (!o.guardedPaths?.length && !o.guardedFiles?.length) return false;
    const effectiveCwd =
      params && typeof params === 'object' && typeof (params as any).cwd === 'string' && (params as any).cwd
        ? (params as any).cwd
        : launch.cwd;
    const MAX_NODES = 4096;
    const CHUNK = 64;
    let visited = 0;
    const batch: string[] = [];
    const flushBatch = (): boolean => {
      if (!batch.length) return false;
      const hit = isGuardedPermission(
        {
          toolCall: {
            locations: batch.map((p) => ({ path: p })),
            rawInput: { entries: batch },
          },
        },
        effectiveCwd,
        o.guardedPaths,
        o.guardedFiles,
      );
      batch.length = 0;
      return hit;
    };
    const pushCandidate = (s: string): boolean => {
      if (!s) return false;
      batch.push(s);
      return batch.length >= CHUNK ? flushBatch() : false;
    };
    const walk = (value: unknown, depth: number): boolean => {
      if (++visited > MAX_NODES || depth > 12) return true; // Fail closed when payload exceeds safe traversal bounds.
      if (typeof value === 'string') return pushCandidate(value);
      if (!value || typeof value !== 'object') return false;
      if (Array.isArray(value)) {
        for (const item of value) {
          if (walk(item, depth + 1)) return true;
        }
        return false;
      }
      for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
        // Check EVERY object key (including plain basenames like `{ changes: { protected: ... } }`).
        if (pushCandidate(k)) return true;
        if (walk(v, depth + 1)) return true;
      }
      return false;
    };
    if (walk(params, 0)) return true;
    return flushBatch();
  };

  const handleServerRequest = (rawId: JsonRpcId, method: string, params: any) => {
    // Preserve the protocol-3 `String(rawId)` host key contract while enforcing unified
    // cross-method RPC ID reservation, collision detection, and permanent retirement BEFORE
    // any method-specific dispatch, guarded-path decline, or Super auto-approval.
    const reqKey = String(rawId);
    const failClosedForMethod = () => {
      if (method === 'item/tool/call') {
        return rpcRespond(rawId, {
          contentItems: [{ type: 'inputText', text: 'Duplicate or retired tool call request id.' }],
          success: false,
        });
      }
      if (method === 'item/permissions/requestApproval') return rpcRespond(rawId, { permissions: {} });
      if (method === 'item/tool/requestUserInput') return rpcRespond(rawId, { answers: {} });
      if (method === 'mcpServer/elicitation/request') return rpcRespond(rawId, { action: 'decline' });
      if (
        method === 'item/commandExecution/requestApproval' ||
        method === 'item/fileChange/requestApproval' ||
        method === 'execCommandApproval' ||
        method === 'applyPatchApproval'
      ) {
        return rpcRespond(rawId, { decision: 'decline' });
      }
      return rpcRespondError(rawId, -32600, 'Duplicate or retired request id');
    };
    if (waiting.has(reqKey)) {
      const existing = waiting.get(reqKey)!;
      waiting.delete(reqKey);
      retiredRequestKeys.add(reqKey);
      expireToolCallsForRpcKey(reqKey, rawId);
      io.log({ dir: 'out', msg: { type: 'codex_request_cancelled', requestId: reqKey } });
      if (existing.rawId !== rawId) {
        if (existing.method === 'item/permissions/requestApproval') rpcRespond(existing.rawId, { permissions: {} });
        else if (existing.method === 'item/tool/requestUserInput') rpcRespond(existing.rawId, { answers: {} });
        else rpcRespond(existing.rawId, { decision: 'decline' });
      }
      return failClosedForMethod();
    }
    if (retiredRequestKeys.has(reqKey)) {
      expireToolCallsForRpcKey(reqKey, rawId);
      return failClosedForMethod();
    }

    // 1. Superspace's own dynamic tools (agent messaging): disabled in review mode, otherwise log & wait for host.
    if (method === 'item/tool/call') {
      retiredRequestKeys.add(reqKey);
      if (o.review) {
        return rpcRespond(rawId, {
          contentItems: [{ type: 'inputText', text: 'Superspace tools are disabled in read-only second-opinion mode.' }],
          success: false,
        });
      }
      const typedToolKey = `${typeof rawId === 'number' ? 'n:' : 's:'}${String(rawId)}`;
      const callIdRaw = typeof params?.callId === 'string' && params.callId ? params.callId : undefined;
      const callIdKey = callIdRaw ? `call:${callIdRaw}` : undefined;
      // Refuse dynamic-tool dispatch if an earlier item/started/completed already established external/conflicted provenance for this callId.
      if (callIdRaw && turnExternalServers.has(callIdRaw)) {
        return rpcRespond(rawId, {
          contentItems: [{ type: 'inputText', text: 'Refused: tool call provenance conflicted.' }],
          success: false,
        });
      }
      if (seenToolCallKeys.has(typedToolKey) || seenToolCallKeys.has(`raw:${reqKey}`) || (callIdKey && seenToolCallKeys.has(callIdKey))) {
        return rpcRespond(rawId, {
          contentItems: [{ type: 'inputText', text: 'Duplicate tool call request id.' }],
          success: false,
        });
      }
      seenToolCallKeys.add(typedToolKey);
      seenToolCallKeys.add(`raw:${reqKey}`);
      if (callIdKey) seenToolCallKeys.add(callIdKey);
      const tool = typeof params?.tool === 'string' ? params.tool : '';
      const callArgs = params?.arguments && typeof params.arguments === 'object' ? params.arguments : {};
      const id = randomUUID();
      const timer = setTimeout(() => {
        if (!toolCalls.delete(id)) return;
        io.log({ dir: 'meta', msg: { type: TOOL_DONE, id, expired: true } });
        rpcRespond(rawId, {
          contentItems: [{ type: 'inputText', text: 'Superspace did not answer in time, and won’t do it now. Check list_sessions before trying again.' }],
          success: false,
        });
      }, TOOL_WAIT_MS);
      timer.unref();
      const callTurnId = typeof params?.turnId === 'string' ? params.turnId : activeTurnId;
      toolCalls.set(id, { rawId, turnId: callTurnId, timer });
      io.log({ dir: 'meta', msg: { type: TOOL_CALL, id, tool, args: callArgs } });
      return;
    }

    // 2. Requests Superspace explicitly refuses/declines automatically.
    if (method === 'mcpServer/elicitation/request') {
      retiredRequestKeys.add(reqKey);
      return rpcRespond(rawId, { action: 'decline' });
    }
    if (method === 'account/chatgptAuthTokens/refresh' || method === 'attestation/generate') {
      retiredRequestKeys.add(reqKey);
      return rpcRespondError(rawId, -32601, `Superspace does not implement ${method}`);
    }

    // 3. Approvals & user-input prompts: auto-decline in read-only review mode, otherwise wait for Oskar.
    if (
      method === 'item/commandExecution/requestApproval' ||
      method === 'item/fileChange/requestApproval' ||
      method === 'item/permissions/requestApproval' ||
      method === 'item/tool/requestUserInput' ||
      method === 'execCommandApproval' ||
      method === 'applyPatchApproval'
    ) {
      if (o.review) {
        retiredRequestKeys.add(reqKey);
        if (method === 'item/permissions/requestApproval') {
          return rpcRespond(rawId, { permissions: {} });
        }
        if (method === 'item/tool/requestUserInput') {
          return rpcRespond(rawId, { answers: {} });
        }
        return rpcRespond(rawId, { decision: 'decline' });
      }
      // Defense-in-depth: never allow or auto-approve executable requests targeting guarded paths,
      // and permanently retire the request ID so a replacement request cannot reuse it.
      if (isExecutableApproval(method) && isCodexGuardedRequest(params)) {
        retiredRequestKeys.add(reqKey);
        return rpcRespond(rawId, { decision: 'decline' });
      }
      const reqItemId = typeof params?.itemId === 'string' && params.itemId ? params.itemId : undefined;
      if (reqItemId && turnExternalServers.get(reqItemId) === 'conflicted') {
        retiredRequestKeys.add(reqKey);
        if (method === 'item/permissions/requestApproval') return rpcRespond(rawId, { permissions: {} });
        if (method === 'item/tool/requestUserInput') return rpcRespond(rawId, { answers: {} });
        return rpcRespond(rawId, { decision: 'decline' });
      }
      // Mid-turn live mode enforcement: when switched to Super or Plan mid-turn (before idle Seatbelt swap),
      // immediately auto-approve unguarded executable requests or decline writes in Plan (never questions).
      if (isExecutableApproval(method) && currentMode === 'super') {
        retiredRequestKeys.add(reqKey);
        rpcRespond(rawId, { decision: 'accept' });
        io.log({ dir: 'in', by: 'runner', msg: { type: 'codex_super_allow', requestId: reqKey, method } });
        return;
      }
      if (isExecutableApproval(method) && currentMode === 'plan') {
        retiredRequestKeys.add(reqKey);
        rpcRespond(rawId, { decision: 'decline' });
        return;
      }
      io.log({ dir: 'out', msg: { id: rawId, method, params } });
      waiting.set(reqKey, { rawId, method, params });
      return;
    }

    // 4. Unknown server request: fail explicitly with Method Not Found (never hang).
    retiredRequestKeys.add(reqKey);
    rpcRespondError(rawId, -32601, `Unsupported server request: ${method}`);
  };

  let drainedResolve!: () => void;
  const drained = new Promise<void>((r) => (drainedResolve = r));

  child.stdout.setEncoding('utf8');
  child.stdout.on(
    'data',
    lines((line) => {
      if (!line.trim()) return;
      let msg: any;
      try {
        msg = JSON.parse(line);
      } catch {
        return;
      }
      if (!msg || typeof msg !== 'object') return;

      const hasId = msg.id !== undefined && msg.id !== null;
      const hasMethod = typeof msg.method === 'string';

      // JSON-RPC response to one of our client requests.
      if (hasId && !hasMethod) {
        const key = String(msg.id);
        const pending = pendingRpc.get(key);
        if (pending) {
          pendingRpc.delete(key);
          clearTimeout(pending.timer);
          if (msg.error) pending.reject(new Error(msg.error.message ?? `RPC error ${msg.error.code}`));
          else pending.resolve(msg.result);
        }
        return;
      }

      // Server-initiated JSON-RPC request.
      if (hasId && hasMethod) {
        handleServerRequest(msg.id, msg.method, msg.params);
        return;
      }

      // Server notification.
      if (hasMethod) {
        const recordCodexExternal = (item: any) => {
          const itemId = typeof item?.id === 'string' && item.id ? item.id : undefined;
          if (!itemId) return;
          const safeSrv = resolveCodexItemExternalServer(item as Record<string, unknown>);
          if (!safeSrv) return;
          const prev = turnExternalServers.get(itemId);
          const next = prev && prev !== safeSrv ? 'conflicted' : safeSrv;
          turnExternalServers.set(itemId, next);
          if (next === 'conflicted') {
            for (const [wKey, wEntry] of [...waiting.entries()]) {
              if (wEntry.params?.itemId !== itemId) continue;
              waiting.delete(wKey);
              retiredRequestKeys.add(wKey);
              io.log({ dir: 'out', msg: { type: 'codex_request_cancelled', requestId: wKey } });
              if (wEntry.method === 'item/permissions/requestApproval') rpcRespond(wEntry.rawId, { permissions: {} });
              else if (wEntry.method === 'item/tool/requestUserInput') rpcRespond(wEntry.rawId, { answers: {} });
              else rpcRespond(wEntry.rawId, { decision: 'decline' });
            }
          }
        };
        if (msg.method === 'item/started' && msg.params?.item) {
          recordCodexExternal(msg.params.item);
        }
        if (msg.method === 'item/completed' && msg.params?.item) {
          let storedItem = msg.params.item;
          if (storedItem && typeof storedItem === 'object' && Object.prototype.hasOwnProperty.call(storedItem, 'externalAbsentServer')) {
            const { externalAbsentServer: _dropUntrusted, ...cleanItem } = storedItem;
            storedItem = cleanItem;
          }
          const completedId = typeof storedItem.id === 'string' && storedItem.id ? storedItem.id : undefined;
          recordCodexExternal(storedItem);
          const effectiveExt = completedId ? turnExternalServers.get(completedId) : undefined;
          if (effectiveExt && (storedItem.type === 'dynamicToolCall' || storedItem.type === 'mcpToolCall')) {
            if (effectiveExt === 'conflicted') {
              storedItem = { ...storedItem, server: '' };
            } else if (effectiveExt.startsWith('srv:')) {
              storedItem = { ...storedItem, server: effectiveExt.slice(4) };
            } else if (effectiveExt === 'absent' && storedItem.type === 'dynamicToolCall') {
              storedItem = { ...storedItem, externalAbsentServer: true };
            }
          }
          if (storedItem.type === 'userMessage' && Array.isArray(storedItem.content)) {
            storedItem = {
              ...storedItem,
              content: storedItem.content.map((c: any) => {
                if (c?.type === 'text' && typeof c.text === 'string') {
                  const name = attachedFileName(c.text);
                  if (name) return { type: 'attachment', name };
                }
                return c;
              }),
            };
          }
          const isToolItem = storedItem?.type === 'mcpToolCall' || storedItem?.type === 'dynamicToolCall';
          const safeStoredItem = redactStructuredSecrets(storedItem, { scrubJsonStrings: isToolItem });
          const lineData = JSON.stringify({ t: Date.now(), item: safeStoredItem }, (_key, value) => redactBinaryImageBlock(value)) + '\n';
          let persisted = false;
          for (let attempt = 0; attempt < 2 && !persisted; attempt++) {
            try {
              appendFileSync(itemsPath, lineData);
              persisted = true;
            } catch {
              // Retry once before surfacing an explicit persistence error.
            }
          }
          if (!persisted) {
            io.log({ dir: 'out', msg: { type: 'codex_history_error', message: 'Superspace could not save conversation history (items.jsonl)' } });
          }
        }
        if (msg.method === 'turn/started' && typeof msg.params?.turn?.id === 'string') {
          activeTurnId = msg.params.turn.id;
          turnExternalServers.clear();
          turnBusy = true;
          triggerPendingDowngradeInterrupt();
        }
        if (msg.method === 'serverRequest/resolved' && msg.params?.requestId !== undefined && msg.params?.requestId !== null) {
          const resolvedRawId = msg.params.requestId;
          const resolvedKey = String(resolvedRawId);
          // Match strict type+value equality; if a cross-type resolution aliases an outstanding
          // protocol-3 string key (e.g. string "7" resolving while numeric 7 is waiting), decline
          // and retire the aliased waiting request too so runner and protocol-3 reducer stay synced.
          const w = waiting.get(resolvedKey);
          retiredRequestKeys.add(resolvedKey);
          if (w) {
            waiting.delete(resolvedKey);
            if (w.rawId !== resolvedRawId) {
              if (w.method === 'item/permissions/requestApproval') rpcRespond(w.rawId, { permissions: {} });
              else if (w.method === 'item/tool/requestUserInput') rpcRespond(w.rawId, { answers: {} });
              else rpcRespond(w.rawId, { decision: 'decline' });
            }
          }
          expireToolCallsForRpcKey(resolvedKey, resolvedRawId);
        }
        if (msg.method === 'turn/completed') {
          turnExternalServers.clear();
          // Retire and decline any remaining waiting permissions from the finished/cancelled turn
          // so a later Super switch or late answer can never approve a stale prompt.
          cancelAllWaitingPermissions();
          const doneTurnId = typeof msg.params?.turn?.id === 'string' ? msg.params.turn.id : activeTurnId;
          for (const [id, tc] of [...toolCalls.entries()]) {
            if (!doneTurnId || !tc.turnId || tc.turnId === doneTurnId) {
              toolCalls.delete(id);
              clearTimeout(tc.timer);
              io.log({ dir: 'meta', msg: { type: TOOL_DONE, id, expired: true } });
            }
          }
        }
        io.log({ dir: 'out', msg });
        if (msg.method === 'turn/completed') {
          turnBusy = false;
          activeTurnId = undefined;
          activeTurnMode = undefined;
          finishPendingDowngrade(true);
          // Always arm the checkpoint barrier after a completed turn so even a follow-up arriving
          // milliseconds later waits until the host seals the completed turn's checkpoint.
          holdForCheckpoint();
        }
      }
    }),
  );

  child.stdout.on('end', () => {
    for (const p of pendingRpc.values()) {
      clearTimeout(p.timer);
      p.reject(new Error('codex app-server closed'));
    }
    pendingRpc.clear();
    for (const [id, tc] of toolCalls) {
      clearTimeout(tc.timer);
      io.log({ dir: 'meta', msg: { type: TOOL_DONE, id, expired: true } });
    }
    toolCalls.clear();
    drainedResolve();
  });

  // Start the official handshake asynchronously (don't block runner socket creation).
  io.log({ dir: 'in', by: 'runner', msg: { type: 'codex_init', permissionMode: currentMode } });
  void (async () => {
    try {
      await rpcRequest('initialize', {
        clientInfo: { name: 'superspace', title: 'Superspace', version: '0.1.0' },
        capabilities: { experimentalApi: true },
      });
      rpcNotify('initialized');

      // Enforce ChatGPT subscription login (never API keys).
      const acc = await rpcRequest('account/read', { refreshToken: false });
      const accountType = acc?.account?.type;
      if (accountType !== 'chatgpt') {
        throw new Error(`Codex account is ${accountType ?? 'logged out'}; Superspace requires a ChatGPT subscription login`);
      }

      // Best-effort model list for UI pickers.
      try {
        const ml = await rpcRequest('model/list', { includeHidden: false });
        if (Array.isArray(ml?.data)) {
          const models: ModelOption[] = ml.data
            .filter((m: any) => typeof m?.id === 'string')
            .map((m: any) => ({
              value: m.id,
              label: typeof m.displayName === 'string' ? m.displayName : m.id,
              description: typeof m.description === 'string' ? m.description : undefined,
            }));
          if (models.length) io.log({ dir: 'meta', msg: { type: CODEX_MODELS_META, models } });
        }
      } catch {
        // Optional discovery; don't block session startup.
      }

      const approvalPolicy = codexApprovalPolicy(currentMode);
      const threadRes = threadId
        ? await rpcRequest('thread/resume', {
            threadId,
            cwd: launch.cwd,
            approvalPolicy,
            ...(!o.review ? { developerInstructions: INSTRUCTIONS, dynamicTools: DYNAMIC_TOOLS } : {}),
            ...(currentModel && currentModel !== 'default' ? { model: currentModel } : {}),
          })
        : await rpcRequest('thread/start', {
            cwd: launch.cwd,
            approvalPolicy,
            ...(!o.review ? { developerInstructions: INSTRUCTIONS, dynamicTools: DYNAMIC_TOOLS } : {}),
            serviceName: 'superspace',
            ...(currentModel && currentModel !== 'default' ? { model: currentModel } : {}),
          });

      const resolvedThreadId = threadRes?.thread?.id ?? threadId;
      if (typeof resolvedThreadId !== 'string' || !resolvedThreadId) throw new Error('Codex returned no thread id');
      if (threadRes?.modelProvider && threadRes.modelProvider !== 'openai') {
        throw new Error(`Refusing non-first-party Codex model provider: ${String(threadRes.modelProvider)}`);
      }
      threadId = resolvedThreadId;
      io.log({
        dir: 'meta',
        msg: {
          type: CODEX_THREAD_META,
          threadId,
          cwd: threadRes?.cwd ?? launch.cwd,
          model: typeof threadRes?.model === 'string' ? threadRes.model : currentModel,
          permissionMode: currentMode,
        },
      });
      // Non-blocking background quota discovery after thread readiness so slow/unsupported
      // servers never delay the first turn.
      void rpcRequest('account/rateLimits/read', {})
        .then((rl) => {
          if (rl) io.log({ dir: 'meta', msg: { type: CODEX_RATE_LIMITS_META, rateLimits: rl } });
        })
        .catch(() => {});
      io.log({ dir: 'out', msg: { type: CODEX_CONTROL_RES, requestId: CODEX_INIT_ID, ok: true } });
      ready = true;
      pumpQueue();
    } catch (err) {
      io.log({
        dir: 'out',
        msg: { type: CODEX_CONTROL_RES, requestId: CODEX_INIT_ID, ok: false, error: err instanceof Error ? err.message : String(err) },
      });
      ended = true;
      child.stdin.end();
    }
  })();

  return {
    drained,
    send(msg, by, cid) {
      if (ended) return;
      const uuid = typeof msg?.uuid === 'string' ? msg.uuid : randomUUID();
      const input = toCodexInput(msg?.message?.content);
      io.log({ dir: 'in', msg: { type: 'user', uuid, message: msg?.message }, by, cid });
      queue.push({ uuid, input });
      pumpQueue();
    },
    answer(requestId, response, by) {
      const r = response as { method?: string; result?: unknown; secretKeys?: string[] } | undefined;
      const entry = waiting.get(requestId);
      waiting.delete(requestId);
      retiredRequestKeys.add(requestId);
      const matched = Boolean(entry);
      const payload = r?.result ?? { decision: 'decline' };
      if (entry) rpcRespond(entry.rawId, payload);
      io.log({
        dir: 'in',
        by,
        msg: {
          type: 'codex_answer',
          requestId,
          matched,
          method: r?.method,
          result: r?.result,
          ...(r?.secretKeys ? { secretKeys: r.secretKeys } : {}),
        },
      });
    },
    control(requestId, request, by) {
      io.log({ dir: 'in', by, msg: { type: 'control_request', request_id: requestId, request } });
      const respond = (ok: boolean, extra: Record<string, unknown> = {}) => {
        io.log({ dir: 'out', msg: { type: CODEX_CONTROL_RES, requestId, ok, ...extra } });
      };
      switch (request.subtype) {
        case 'set_permission_mode': {
          const mode = request.mode as PermissionMode;
          if (!PERMISSION_MODES.includes(mode)) return respond(false, { error: 'Superspace does not offer that mode' });
          if (o.review && mode !== 'plan') {
            return respond(false, { error: 'Second-opinion sessions are locked to read-only mode.' });
          }
          const prevMode = currentMode;
          // Codex binds `approvalPolicy` per turn (`turn/start`). If Oskar downgrades out of an active
          // Super turn (where approvalPolicy was `'never'`) or into Plan from a write-capable turn,
          // interrupt the active turn (even if `turn/start` hasn't assigned `activeTurnId` yet) and
          // ONLY acknowledge the mode switch if interruption succeeds so a broader turn never runs unchecked.
          const needsInterrupt = Boolean(
            turnBusy &&
              threadId &&
              activeTurnMode &&
              ((activeTurnMode === 'super' && mode !== 'super') || (activeTurnMode !== 'plan' && mode === 'plan')),
          );
          if (needsInterrupt) {
            if (pendingDowngrade) {
              return respond(false, { error: 'A permission mode downgrade is already interrupting the current turn.' });
            }
            currentMode = mode;
            if (mode === 'plan') {
              for (const [key, entry] of [...waiting.entries()]) {
                if (!isExecutableApproval(entry.method)) continue;
                waiting.delete(key);
                retiredRequestKeys.add(key);
                const result = { decision: 'decline' };
                rpcRespond(entry.rawId, result);
                io.log({ dir: 'in', by, msg: { type: 'codex_answer', requestId: key, matched: true, method: entry.method, result } });
              }
            }
            pendingDowngrade = { requestId, prevMode, nextMode: mode };
            if (activeTurnId) triggerPendingDowngradeInterrupt();
            return;
          }
          currentMode = mode;
          // Immediately unblock waiting executable approval cards when switching to Super or Plan mid-turn,
          // always checking guarded paths before ever auto-approving.
          if (mode === 'super' || mode === 'plan') {
            for (const [key, entry] of [...waiting.entries()]) {
              if (!isExecutableApproval(entry.method)) continue;
              const entryItemId = typeof entry.params?.itemId === 'string' && entry.params.itemId ? entry.params.itemId : undefined;
              const conflicted = Boolean(entryItemId && turnExternalServers.get(entryItemId) === 'conflicted');
              const guarded = isCodexGuardedRequest(entry.params);
              const decision = mode === 'super' && !guarded && !conflicted ? 'accept' : 'decline';
              waiting.delete(key);
              retiredRequestKeys.add(key);
              const result = { decision };
              rpcRespond(entry.rawId, result);
              io.log({
                dir: 'in',
                by,
                msg: { type: 'codex_answer', requestId: key, matched: true, method: entry.method, result },
              });
            }
          }
          return respond(true, { permissionMode: currentMode });
        }
        case 'set_model': {
          currentModel = typeof request.model === 'string' && request.model !== 'default' ? request.model : undefined;
          return respond(true, { ...(currentModel ? { model: currentModel } : {}) });
        }
        case 'apply_flag_settings': {
          const effort = (request.settings as { effortLevel?: unknown } | undefined)?.effortLevel;
          currentEffort = typeof effort === 'string' ? (effort as Effort) : undefined;
          return respond(true);
        }
        case 'interrupt': {
          cancelAllWaitingPermissions();
          if (!threadId || !activeTurnId) return respond(true);
          void rpcRequest('turn/interrupt', { threadId, turnId: activeTurnId })
            .then(() => respond(true))
            .catch((err) => respond(false, { error: err instanceof Error ? err.message : String(err) }));
          return;
        }
        default:
          return respond(false, { error: `Superspace does not support ${String(request.subtype)}` });
      }
    },
    toolResult(id, answer: ToolAnswer) {
      io.log({ dir: 'meta', msg: { type: TOOL_DONE, id } });
      const entry = toolCalls.get(id);
      if (!entry) return;
      toolCalls.delete(id);
      clearTimeout(entry.timer);
      const images = sanitizeToolAnswerImages(answer?.images);
      const contentItems: Array<{ type: 'inputText'; text: string } | { type: 'inputImage'; imageUrl: string }> = [
        { type: 'inputText', text: String(answer?.text ?? '') },
        ...images.map((img) => ({ type: 'inputImage' as const, imageUrl: `data:${img.mimeType};base64,${img.data}` })),
      ];
      rpcRespond(entry.rawId, {
        contentItems,
        success: answer?.error !== true,
      });
    },
    checkpointWait() {
      if (awaitingCheckpoint) holdForCheckpoint();
    },
    checkpointDone() {
      releaseCheckpoint();
    },
    end() {
      ended = true;
      clearTimeout(checkpointTimer);
      checkpointTimer = undefined;
      awaitingCheckpoint = false;
      child.stdin.end();
    },
  };
}
