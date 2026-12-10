// Antigravity through Google's official `agy acp --stdio` Agent Client Protocol over stdio,
// inside a session's detached runner (server/runner.ts).
//
// - Unmodified `agy acp --stdio --sandbox --disable-telemetry` on Oskar's personal Google login
//   (`authenticate({ methodId: "oauth-personal" })`), never `--dangerously-skip-permissions`.
// - On macOS, wrapped in Seatbelt (`sandbox-exec`) denying kernel-level reads & writes on
//   Superspace's state/socket folders and writes on guarded files, plus defense-in-depth
//   guarded-path auto-denial on incoming `session/request_permission` requests.
// - Superspace's 4 cross-agent tools (`agentTools.ts`) are exposed via a runner-local
//   messaging-only Unix socket + stdio MCP bridge (`server/mcpBridge.ts`) authenticated with a
//   per-run random token (zero access to runner approvals or host controls).
// - Completed items (and interrupted partial output) are appended to `<sessionDir>/items.jsonl`.

import { randomBytes, randomUUID, timingSafeEqual } from 'node:crypto';
import { appendFileSync, chmodSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { createServer, type Server, type Socket } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { PERMISSION_MODES, type Effort, type ModelOption, type PermissionMode } from '../shared/types.ts';
import type { AgentIO, AgentRun } from './backends.ts';
import { INSTRUCTIONS, SERVER, TOOLS, type ToolAnswer } from './agentTools.ts';
import { acpMode, acpSeatbeltProfile, acpThoughtLevel, classifyAcpPermission, fromAcpMode, isGuardedPermission, type AcpLaunch } from './acp.ts';
import { ACP_CONTROL_RES, ACP_INIT_ID, ACP_MODELS_META, ACP_SESSION_META } from './acpState.ts';
import { attachedFileName } from './attachments.ts';
import { codexItemsPath } from './codexEntries.ts';
import { buildMcpBridgeSource } from './mcpBridge.ts';
import { stableNode } from './node.ts';
import { lines, type Launch } from './runner.ts';
import { TOOL_CALL, TOOL_DONE } from './streamState.ts';

const TOOL_WAIT_MS = Number(process.env.SUPERSPACE_TOOL_WAIT_MS) || 10 * 60_000;
const RPC_TIMEOUT_MS = Number(process.env.SUPERSPACE_ACP_RPC_TIMEOUT_MS) || 60_000;
const MAX_BRIDGE_FRAME = 256 * 1024;
const MAX_BRIDGE_CONCURRENCY = 16;
const ALLOWED_TOOLS = new Set<string>(TOOLS);

type JsonRpcId = string | number;

interface QueuedTurn {
  uuid: string;
  content: unknown;
  prompt: unknown[];
}

interface TrackedToolCall {
  id: string;
  name: string;
  kind?: string;
  title?: string;
  input: Record<string, unknown>;
  output: string;
  status: string;
  persisted: boolean;
}

function toAcpPrompt(content: unknown): unknown[] {
  if (typeof content === 'string') return [{ type: 'text', text: content }];
  if (!Array.isArray(content)) return [{ type: 'text', text: String(content ?? '') }];
  const out: unknown[] = [];
  for (const block of content) {
    if (!block || typeof block !== 'object') continue;
    if (block.type === 'text' && typeof block.text === 'string') {
      out.push({ type: 'text', text: block.text });
    } else if (block.type === 'image' && block.source?.type === 'base64' && typeof block.source.data === 'string') {
      const mimeType = typeof block.source.media_type === 'string' ? block.source.media_type : 'image/png';
      out.push({ type: 'image', mimeType, data: block.source.data });
    }
  }
  return out.length ? out : [{ type: 'text', text: '' }];
}

function toStoredUserContent(content: unknown): unknown[] {
  if (typeof content === 'string') return [{ type: 'text', text: content }];
  if (!Array.isArray(content)) return [{ type: 'text', text: String(content ?? '') }];
  const out: unknown[] = [];
  for (const block of content) {
    if (!block || typeof block !== 'object') continue;
    if (block.type === 'text' && typeof block.text === 'string') {
      const name = attachedFileName(block.text);
      if (name) out.push({ type: 'attachment', name });
      else out.push({ type: 'text', text: block.text });
    } else if (block.type === 'image') out.push({ type: 'image' });
    else if (block.type === 'document') out.push({ type: 'document', title: typeof block.title === 'string' ? block.title : 'document' });
  }
  return out;
}

function extractModels(sess: any): { models: ModelOption[]; currentModel?: string; currentThought?: string } {
  let currentThought: string | undefined;
  if (Array.isArray(sess?.configOptions)) {
    const thoughtOpt = sess.configOptions.find((c: any) => c?.id === 'thought_level' || c?.category === 'thought_level');
    if (typeof thoughtOpt?.currentValue === 'string' && thoughtOpt.currentValue) currentThought = thoughtOpt.currentValue;
    const opt = sess.configOptions.find((c: any) => c?.id === 'model' || c?.category === 'model');
    if (opt && Array.isArray(opt.options)) {
      const flat = opt.options.flatMap((entry: any) => (Array.isArray(entry?.options) ? entry.options : [entry]));
      const models: ModelOption[] = flat
        .filter((e: any) => typeof e?.value === 'string' && e.value)
        .map((e: any) => ({
          value: e.value,
          label: typeof e.name === 'string' && e.name ? e.name : e.value,
          ...(typeof e.description === 'string' ? { description: e.description } : {}),
        }));
      if (models.length) {
        return { models, currentModel: typeof opt.currentValue === 'string' ? opt.currentValue : undefined, currentThought };
      }
    }
  }
  if (Array.isArray(sess?.models?.availableModels)) {
    const models: ModelOption[] = sess.models.availableModels
      .filter((m: any) => typeof m?.modelId === 'string' && m.modelId)
      .map((m: any) => ({
        value: m.modelId,
        label: typeof m.name === 'string' && m.name ? m.name : m.modelId,
      }));
    if (models.length) {
      return { models, currentModel: typeof sess.models.currentModelId === 'string' ? sess.models.currentModelId : undefined, currentThought };
    }
  }
  return { models: [], currentThought };
}

function extractToolOutput(u: any): string {
  const parts: string[] = [];
  if (Array.isArray(u?.content)) {
    for (const c of u.content) {
      if (typeof c?.text === 'string' && c.text) parts.push(c.text);
      else if (c?.content?.type === 'text' && typeof c.content.text === 'string' && c.content.text) parts.push(c.content.text);
      else if (typeof c?.diff === 'string' && c.diff) parts.push(c.diff);
    }
  }
  if (typeof u?.rawOutput === 'string' && u.rawOutput) parts.push(u.rawOutput);
  else if (u?.rawOutput && typeof u.rawOutput === 'object') {
    const ro = u.rawOutput as Record<string, unknown>;
    const text = ro.combinedOutput ?? ro.combined_output ?? ro.output ?? ro.text ?? ro.error;
    if (typeof text === 'string' && text) parts.push(text);
  }
  return parts.join('\n').trim();
}

function tokenEquals(expected: string, actual: unknown): boolean {
  if (typeof actual !== 'string') return false;
  const a = Buffer.from(expected, 'utf8');
  const b = Buffer.from(actual, 'utf8');
  return a.length === b.length && timingSafeEqual(a, b);
}

export async function runAcp(launch: Launch, env: NodeJS.ProcessEnv, io: AgentIO): Promise<AgentRun> {
  if (typeof launch.bin !== 'string' || !launch.bin.trim()) throw new Error('No agy binary to run');
  const o = launch.options as AcpLaunch;
  if (!PERMISSION_MODES.includes(o.permissionMode)) throw new Error(`Superspace never starts Antigravity in ${String(o.permissionMode)} mode`);

  const runGen = randomUUID().slice(0, 8);
  const requestedMode: PermissionMode = o.review ? 'plan' : o.permissionMode;
  const launchedSuper = !o.review && requestedMode === 'super';
  let currentMode: PermissionMode = requestedMode;
  let pendingSuperSwitch = false;
  let currentModel: string | undefined = o.model;
  let currentEffort: Effort | undefined = o.effort;
  let initialModel: string | undefined;
  let initialThought: string | undefined;

  // Runner-local messaging-only Unix socket + standalone zero-import MCP bridge script placed in
  // a private `0700` temp dir OUTSIDE STATE_DIR so Seatbelt never blocks loading the bridge in
  // installed LaunchAgent releases.
  const mcpToken = randomBytes(32).toString('hex');
  const scrubToken = (s: string) => (s.includes(mcpToken) ? s.split(mcpToken).join('[redacted]') : s);
  const sockDir = mkdtempSync(join(tmpdir(), 'superspace-mcp-'));
  chmodSync(sockDir, 0o700);
  const sockPath = join(sockDir, 'mcp.sock');
  const bridgeScript = join(sockDir, 'bridge.mjs');
  writeFileSync(bridgeScript, buildMcpBridgeSource(), { mode: 0o600 });

  const toolCalls = new Map<string, { sock: Socket; timer: NodeJS.Timeout }>();
  const cleanupSockDir = () => {
    try {
      mcpServer?.close();
    } catch {
      // Already closed.
    }
    rmSync(sockDir, { recursive: true, force: true });
  };
  process.once('exit', cleanupSockDir);

  let mcpServer: Server | undefined;
  await new Promise<void>((resolve, reject) => {
    const srv = createServer((conn) => {
      let buf = '';
      let handled = false;
      conn.setEncoding('utf8');
      conn.on('data', (chunk: string) => {
        if (handled) return;
        buf += chunk;
        if (buf.length > MAX_BRIDGE_FRAME) {
          handled = true;
          conn.end(JSON.stringify({ text: 'Tool request too large', error: true }) + '\n');
          return;
        }
        const nl = buf.indexOf('\n');
        if (nl < 0) return;
        handled = true;
        let req: any;
        try {
          req = JSON.parse(buf.slice(0, nl));
        } catch {
          conn.end(JSON.stringify({ text: 'Malformed tool request', error: true }) + '\n');
          return;
        }
        if (!tokenEquals(mcpToken, req?.token)) {
          conn.end(JSON.stringify({ text: 'Unauthorized tool request', error: true }) + '\n');
          return;
        }
        const tool = typeof req?.tool === 'string' ? req.tool : '';
        if (!ALLOWED_TOOLS.has(tool)) {
          conn.end(JSON.stringify({ text: `Unsupported tool: ${tool}`, error: true }) + '\n');
          return;
        }
        if (toolCalls.size >= MAX_BRIDGE_CONCURRENCY) {
          conn.end(JSON.stringify({ text: 'Too many concurrent Superspace tool calls', error: true }) + '\n');
          return;
        }
        const callArgs = req?.args && typeof req.args === 'object' && !Array.isArray(req.args) ? req.args : {};
        const id = randomUUID();
        const timer = setTimeout(() => {
          if (!toolCalls.delete(id)) return;
          io.log({ dir: 'meta', msg: { type: TOOL_DONE, id, expired: true } });
          if (!conn.destroyed) {
            conn.end(
              JSON.stringify({
                text: 'Superspace did not answer in time, and won’t do it now. Check list_sessions before trying again.',
                error: true,
              }) + '\n',
            );
          }
        }, TOOL_WAIT_MS);
        timer.unref();
        toolCalls.set(id, { sock: conn, timer });
        conn.once('close', () => {
          const entry = toolCalls.get(id);
          if (!entry) return;
          toolCalls.delete(id);
          clearTimeout(entry.timer);
          io.log({ dir: 'meta', msg: { type: TOOL_DONE, id, expired: true } });
        });
        io.log({ dir: 'meta', msg: { type: TOOL_CALL, id, tool, args: callArgs } });
      });
    });
    mcpServer = srv;
    srv.once('error', reject);
    srv.listen(sockPath, () => {
      try {
        chmodSync(sockPath, 0o600);
      } catch {
        // Best-effort permission tightening.
      }
      resolve();
    });
  });

  // Spawn unmodified `agy acp --stdio --disable-telemetry` (with `--sandbox` outside Super),
  // ALWAYS wrapped in macOS Seatbelt when guarded paths/files (or read-only review repo) are configured.
  // Never passes `--dangerously-skip-permissions`.
  const agyArgs = launchedSuper
    ? ['acp', '--stdio', '--disable-telemetry']
    : ['acp', '--stdio', '--sandbox', '--disable-telemetry'];
  const roDirs = o.review ? (o.readOnlyDirs?.length ? o.readOnlyDirs : launch.cwd ? [launch.cwd] : []) : [];
  const seatbelt = process.platform === 'darwin' ? acpSeatbeltProfile(o.guardedPaths, o.guardedFiles, roDirs) : undefined;
  const spawnCmd = seatbelt ? '/usr/bin/sandbox-exec' : launch.bin;
  const spawnArgs = seatbelt ? ['-p', seatbelt, launch.bin, ...agyArgs] : agyArgs;
  const child = io.spawn(spawnCmd, spawnArgs, launch.cwd, env);
  const itemsPath = codexItemsPath(io.dir);

  let nextRpcId = 1;
  const pendingRpc = new Map<string, { resolve: (v: any) => void; reject: (e: Error) => void; timer?: NodeJS.Timeout }>();
  const waiting = new Map<string, { rawId: JsonRpcId; method: string; params: any }>();

  let sessionId: string | undefined = o.sessionId;
  let supportsClose = false;
  let ready = false;
  let ended = false;
  let closing = false;
  let replayingHistory = false;
  let turnBusy = false;
  let activeTurn: {
    uuid: string;
    content: unknown;
    acked: boolean;
    cancelling: boolean;
    userPersisted: boolean;
    assistantText: string;
    thoughtText: string;
    tools: Map<string, TrackedToolCall>;
  } | undefined;
  const queue: QueuedTurn[] = [];

  const appendItem = (item: Record<string, unknown>) => {
    const lineData = JSON.stringify({ t: Date.now(), item }) + '\n';
    let persisted = false;
    for (let attempt = 0; attempt < 2 && !persisted; attempt++) {
      try {
        appendFileSync(itemsPath, lineData);
        persisted = true;
      } catch {
        // Retry once before surfacing an explicit sticky persistence error.
      }
    }
    if (!persisted) {
      io.log({ dir: 'out', msg: { type: 'acp_history_error', message: 'Superspace could not save conversation history (items.jsonl)' } });
    }
  };

  const persistUserIfNeeded = () => {
    if (!activeTurn || activeTurn.userPersisted) return;
    activeTurn.userPersisted = true;
    appendItem({ type: 'userMessage', id: activeTurn.uuid, content: toStoredUserContent(activeTurn.content) });
  };

  const ackTurnIfNeeded = () => {
    if (!activeTurn || activeTurn.acked) return;
    activeTurn.acked = true;
    persistUserIfNeeded();
    io.log({ dir: 'out', msg: { type: 'acp_turn_ack', clientUserMessageId: activeTurn.uuid } });
  };

  const flushTurnItems = (markPartialCancelled = false) => {
    if (!activeTurn) return;
    const t = activeTurn;
    for (const tc of t.tools.values()) {
      if (tc.persisted) continue;
      tc.persisted = true;
      appendItem({
        type: 'toolCall',
        id: tc.id,
        name: tc.name,
        ...(tc.title ? { title: tc.title } : {}),
        input: tc.input,
        output: tc.output,
        failed: tc.status === 'failed' || markPartialCancelled,
      });
    }
    if (t.thoughtText.trim()) {
      appendItem({ type: 'reasoning', id: `${t.uuid}:thought`, summary: [t.thoughtText.trim()], content: [] });
    }
    if (t.assistantText.trim()) {
      appendItem({ type: 'agentMessage', id: `${t.uuid}:reply`, text: t.assistantText.trim() });
    }
  };

  const writeRpc = (payload: Record<string, unknown>) => {
    if (ended || child.stdin.destroyed) return;
    child.stdin.write(JSON.stringify(payload) + '\n');
  };

  const rpcRequest = (method: string, params: Record<string, unknown>, timeoutMs = RPC_TIMEOUT_MS): Promise<any> =>
    new Promise((resolve, reject) => {
      const id = nextRpcId++;
      const key = String(id);
      let timer: NodeJS.Timeout | undefined;
      if (timeoutMs > 0) {
        timer = setTimeout(() => {
          pendingRpc.delete(key);
          reject(new Error(`agy acp ${method} timed out`));
        }, timeoutMs);
        timer.unref();
      }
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

  const cancelPendingPermissions = () => {
    for (const [key, entry] of [...waiting.entries()]) {
      waiting.delete(key);
      rpcRespond(entry.rawId, { outcome: { outcome: 'cancelled' } });
      io.log({ dir: 'out', msg: { type: 'acp_request_cancelled', requestId: key } });
    }
  };

  const expireAllToolCalls = (reason: string) => {
    for (const [id, tc] of [...toolCalls.entries()]) {
      toolCalls.delete(id);
      clearTimeout(tc.timer);
      io.log({ dir: 'meta', msg: { type: TOOL_DONE, id, expired: true } });
      if (!tc.sock.destroyed) tc.sock.end(JSON.stringify({ text: reason, error: true }) + '\n');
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

  const pumpQueue = () => {
    if (!ready || ended || closing || turnBusy || awaitingCheckpoint || !sessionId || !queue.length) return;
    const next = queue.shift()!;
    turnBusy = true;
    activeTurn = {
      uuid: next.uuid,
      content: next.content,
      acked: false,
      cancelling: false,
      userPersisted: false,
      assistantText: '',
      thoughtText: '',
      tools: new Map(),
    };
    // Prompt turns can run indefinitely (waiting on approvals/tools): no fixed RPC timeout.
    void rpcRequest('session/prompt', { sessionId, prompt: next.prompt }, 0)
      .then((res) => {
        ackTurnIfNeeded();
        const stopReason = typeof res?.stopReason === 'string' ? res.stopReason : 'end_turn';
        const reply = activeTurn?.assistantText.trim() || undefined;
        flushTurnItems(stopReason === 'cancelled');
        cancelPendingPermissions();
        expireAllToolCalls(stopReason === 'cancelled' ? 'Turn cancelled' : 'Turn ended');
        const finishedUuid = activeTurn?.uuid ?? next.uuid;
        activeTurn = undefined;
        turnBusy = false;
        io.log({
          dir: 'out',
          msg: {
            type: 'acp_turn_done',
            clientUserMessageId: finishedUuid,
            stopReason,
            ...(reply ? { reply } : {}),
          },
        });
        holdForCheckpoint();
      })
      .catch((err) => {
        const message = scrubToken(err instanceof Error ? err.message : String(err));
        const wasAcked = activeTurn?.acked === true;
        if (wasAcked) flushTurnItems(true);
        if (!ended) cancelPendingPermissions();
        expireAllToolCalls('Turn failed');
        const failedUuid = activeTurn?.uuid ?? next.uuid;
        activeTurn = undefined;
        turnBusy = false;
        if (ended) return;
        io.log({
          dir: 'out',
          msg: wasAcked
            ? { type: 'acp_turn_done', clientUserMessageId: failedUuid, stopReason: 'error', error: message }
            : { type: 'acp_turn_failed', clientUserMessageId: failedUuid, error: message },
        });
        if (wasAcked) holdForCheckpoint();
        else pumpQueue();
      });
  };

  const handleServerRequest = (rawId: JsonRpcId, method: string, params: any) => {
    if (method === 'session/request_permission') {
      // ACP cancellation requires cancelling any pending or arriving permission requests immediately.
      if (activeTurn?.cancelling || closing || ended) {
        rpcRespond(rawId, { outcome: { outcome: 'cancelled' } });
        return;
      }
      // Defense-in-depth: auto-deny all prompts in read-only review mode or any request touching guarded paths.
      if (o.review || isGuardedPermission(params, launch.cwd, o.guardedPaths, o.guardedFiles)) {
        const options = Array.isArray(params?.options) ? params.options : [];
        const rejectOpt = options.find((opt: any) => opt?.kind === 'reject_once' || opt?.kind === 'reject_always');
        rpcRespond(
          rawId,
          rejectOpt?.optionId
            ? { outcome: { outcome: 'selected', optionId: rejectOpt.optionId } }
            : { outcome: { outcome: 'cancelled' } },
        );
        return;
      }
      // Host-owned Superspace MCP tools (`ServerName === SERVER` and `ToolName` in `TOOLS`) match
      // Claude Code's `ALLOWED` and Codex's `dynamicTools`: they never bypass approvals, never run
      // shell commands, and enforce all host quotas/guards. Auto-allow their `allow_once` prompt so
      // Antigravity can orchestrate and read/patch artifacts without stalling on every tool call.
      if (!o.review && activeTurn && !activeTurn.cancelling) {
        const tc = params?.toolCall;
        const rawArgs = tc?.rawInput ?? tc?.args;
        const isSuperspaceMcp =
          tc?.name === 'call_mcp_tool' &&
          rawArgs?.ServerName === SERVER &&
          typeof rawArgs?.ToolName === 'string' &&
          (TOOLS as readonly string[]).includes(rawArgs.ToolName);
        if (isSuperspaceMcp) {
          const cls = classifyAcpPermission(params);
          if (cls.kind === 'executable_permission' && cls.allowOnceOptionId) {
            ackTurnIfNeeded();
            rpcRespond(rawId, { outcome: { outcome: 'selected', optionId: cls.allowOnceOptionId } });
            return;
          }
        }
      }
      // Super mode: auto-select ONLY an explicit, unambiguous `allow_once` option on a verified
      // executable permission request during an active turn (never questions, never `allow_always`,
      // and strictly AFTER review + guarded-path auto-deny checks above).
      if (!o.review && currentMode === 'super' && activeTurn && !activeTurn.cancelling) {
        const cls = classifyAcpPermission(params);
        if (cls.kind === 'executable_permission' && cls.allowOnceOptionId) {
          ackTurnIfNeeded();
          const reqKey = `${runGen}:${String(rawId)}`;
          rpcRespond(rawId, { outcome: { outcome: 'selected', optionId: cls.allowOnceOptionId } });
          io.log({
            dir: 'in',
            by: 'runner',
            msg: {
              type: 'acp_super_allow',
              requestId: reqKey,
              optionId: cls.allowOnceOptionId,
              tool: typeof params?.toolCall?.name === 'string' ? params.toolCall.name : typeof params?.toolCall?.kind === 'string' ? params.toolCall.kind : undefined,
            },
          });
          return;
        }
      }
      ackTurnIfNeeded();
      const reqKey = `${runGen}:${String(rawId)}`;
      io.log({ dir: 'out', msg: { type: 'acp_request', requestId: reqKey, method, params } });
      waiting.set(reqKey, { rawId, method, params });
      return;
    }

    // Refuse client fs/terminal/elicitation requests cleanly (never hang).
    if (method === 'elicitation/create') {
      return rpcRespond(rawId, { action: 'decline' });
    }
    rpcRespondError(rawId, -32601, `Unsupported ACP client request: ${method}`);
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
          if (pending.timer) clearTimeout(pending.timer);
          if (msg.error) pending.reject(new Error(scrubToken(msg.error.message ?? `RPC error ${msg.error.code}`)));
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
        if (msg.method === 'session/update') {
          const kind = msg.params?.update?.sessionUpdate;
          if (replayingHistory) {
            // Ignore historical transcript replay during session/load.
            if (kind === 'user_message_chunk' || kind === 'agent_message_chunk' || kind === 'agent_thought_chunk' || kind === 'tool_call' || kind === 'tool_call_update') {
              return;
            }
          }
          // Before handshake finishes applying requestedMode via session/set_mode, never let
          // resumed/replayed mode updates overwrite currentMode or reach stream.jsonl for adoption.
          if (!ready && (kind === 'current_mode_update' || kind === 'config_option_update')) {
            return;
          }
        }
        if (msg.method === 'session/update' && msg.params?.update && typeof msg.params.update === 'object') {
          const u = msg.params.update;
          if (activeTurn) {
            if (
              u.sessionUpdate === 'agent_message_chunk' ||
              u.sessionUpdate === 'agent_thought_chunk' ||
              u.sessionUpdate === 'tool_call' ||
              u.sessionUpdate === 'tool_call_update'
            ) {
              ackTurnIfNeeded();
            }
            if (u.sessionUpdate === 'agent_message_chunk' && u.content?.type === 'text' && typeof u.content.text === 'string') {
              activeTurn.assistantText += u.content.text;
            } else if (u.sessionUpdate === 'agent_thought_chunk' && u.content?.type === 'text' && typeof u.content.text === 'string') {
              activeTurn.thoughtText += u.content.text;
            } else if ((u.sessionUpdate === 'tool_call' || u.sessionUpdate === 'tool_call_update') && typeof u.toolCallId === 'string') {
              const prev = activeTurn.tools.get(u.toolCallId);
              const name = typeof u.name === 'string' && u.name ? u.name : prev?.name ?? (typeof u.kind === 'string' ? u.kind : 'tool');
              const title = typeof u.title === 'string' && u.title ? u.title : prev?.title;
              const input =
                u.rawInput && typeof u.rawInput === 'object'
                  ? (u.rawInput as Record<string, unknown>)
                  : u.args && typeof u.args === 'object'
                    ? (u.args as Record<string, unknown>)
                    : prev?.input ?? {};
              const out = extractToolOutput(u) || prev?.output || '';
              const status = typeof u.status === 'string' ? u.status : prev?.status ?? 'in_progress';
              const entry: TrackedToolCall = {
                id: u.toolCallId,
                name,
                title,
                kind: typeof u.kind === 'string' ? u.kind : prev?.kind,
                input,
                output: out,
                status,
                persisted: prev?.persisted ?? false,
              };
              activeTurn.tools.set(u.toolCallId, entry);
              if (!entry.persisted && (status === 'completed' || status === 'failed')) {
                entry.persisted = true;
                persistUserIfNeeded();
                appendItem({
                  type: 'toolCall',
                  id: entry.id,
                  name: entry.name,
                  ...(entry.title ? { title: entry.title } : {}),
                  input: entry.input,
                  output: entry.output,
                  failed: status === 'failed',
                });
              }
            }
          }
          if (ready && u.sessionUpdate === 'current_mode_update') {
            const m = fromAcpMode(u.currentModeId);
            // Never let ACP reports override review lock or downgrade Super's underlying 'default' wire mode.
            if (m && !o.review && !((currentMode === 'super' || pendingSuperSwitch) && m === 'default')) {
              currentMode = m;
            }
          }
        }
        io.log({ dir: 'out', msg });
      }
    }),
  );

  child.stdout.on('end', () => {
    // Mark transport terminal BEFORE rejecting pending RPCs so no rejection handler can pumpQueue().
    ended = true;
    closing = true;
    if (activeTurn?.acked) flushTurnItems(true);
    turnBusy = false;
    for (const p of pendingRpc.values()) {
      if (p.timer) clearTimeout(p.timer);
      p.reject(new Error('agy acp server closed'));
    }
    pendingRpc.clear();
    activeTurn = undefined;
    expireAllToolCalls('Session ended');
    cleanupSockDir();
    drainedResolve();
  });

  // Start the official ACP handshake asynchronously (never block runner socket creation).
  io.log({ dir: 'in', by: 'runner', msg: { type: 'acp_init', permissionMode: requestedMode } });
  void (async () => {
    try {
      const init = await rpcRequest('initialize', {
        protocolVersion: 1,
        clientInfo: { name: 'superspace', title: 'Superspace', version: '0.1.0' },
        clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false },
      });

      // Enforce personal Google login (never API keys or external token scraping).
      await rpcRequest('authenticate', { methodId: 'oauth-personal' });

      const mcpServers = o.review
        ? []
        : [
            {
              name: SERVER,
              command: stableNode(),
              args: [bridgeScript],
              env: [
                { name: 'SUPERSPACE_MCP_SOCKET', value: sockPath },
                { name: 'SUPERSPACE_MCP_TOKEN', value: mcpToken },
              ],
            },
          ];

      const supportsSystemPromptAppend = init?.agentCapabilities?._meta?.antigravity?.systemPrompt?.append === true;
      const meta = !o.review && supportsSystemPromptAppend ? { antigravity: { systemPrompt: { append: INSTRUCTIONS } } } : undefined;
      const caps = init?.agentCapabilities?.sessionCapabilities ?? init?.agentCapabilities?.session_capabilities ?? {};
      supportsClose = caps?.close !== undefined;
      const wasResumed = !!sessionId;

      let sessRes: any;
      if (sessionId) {
        if (caps?.resume !== undefined) {
          sessRes = await rpcRequest('session/resume', {
            sessionId,
            cwd: launch.cwd,
            mcpServers,
            ...(meta ? { _meta: meta } : {}),
          });
        } else if (caps?.load !== undefined || init?.agentCapabilities?.loadSession === true) {
          replayingHistory = true;
          try {
            sessRes = await rpcRequest('session/load', {
              sessionId,
              cwd: launch.cwd,
              mcpServers,
              ...(meta ? { _meta: meta } : {}),
            });
          } finally {
            replayingHistory = false;
          }
        } else {
          throw new Error('Antigravity ACP server does not advertise session/resume or session/load');
        }
      } else {
        sessRes = await rpcRequest('session/new', {
          cwd: launch.cwd,
          mcpServers,
          ...(meta ? { _meta: meta } : {}),
        });
      }

      const resolvedSessionId = typeof sessRes?.sessionId === 'string' && sessRes.sessionId ? sessRes.sessionId : sessionId;
      if (!resolvedSessionId) throw new Error('Antigravity returned no session id');
      sessionId = resolvedSessionId;

      // Always apply the originally requested permission mode explicitly (even `default`), so a
      // resumed session or replayed notification can never silently keep an elevated mode.
      const targetModeId = acpMode(requestedMode);
      await rpcRequest('session/set_mode', { sessionId, modeId: targetModeId });
      currentMode = requestedMode;

      // Record the session's initial default model and thought_level only on a fresh session/new
      // (a resumed session reports whatever override was previously active, not the backend default).
      const initial = extractModels(sessRes);
      if (!wasResumed) {
        initialModel = initial.currentModel;
        initialThought = initial.currentThought;
      }
      let resolvedModel = initial.currentModel;
      if (currentModel && currentModel !== 'default') {
        const res = await rpcRequest('session/set_config_option', { sessionId, configId: 'model', value: currentModel });
        resolvedModel = extractModels(res).currentModel ?? currentModel;
      }
      const thought = acpThoughtLevel(currentEffort);
      if (thought) {
        await rpcRequest('session/set_config_option', { sessionId, configId: 'thought_level', value: thought });
      }

      if (initial.models.length) io.log({ dir: 'meta', msg: { type: ACP_MODELS_META, models: initial.models } });

      io.log({
        dir: 'meta',
        msg: {
          type: ACP_SESSION_META,
          sessionId,
          cwd: launch.cwd,
          model: resolvedModel ?? currentModel,
          permissionMode: currentMode,
        },
      });
      io.log({ dir: 'out', msg: { type: ACP_CONTROL_RES, requestId: ACP_INIT_ID, ok: true } });
      ready = true;
      pumpQueue();
    } catch (err) {
      io.log({
        dir: 'out',
        msg: {
          type: ACP_CONTROL_RES,
          requestId: ACP_INIT_ID,
          ok: false,
          error: scrubToken(err instanceof Error ? err.message : String(err)),
        },
      });
      ended = true;
      child.stdin.end();
    }
  })();

  return {
    drained,
    send(msg, by, cid) {
      if (ended || closing) return;
      const uuid = typeof msg?.uuid === 'string' ? msg.uuid : randomUUID();
      const content = msg?.message?.content;
      const prompt = toAcpPrompt(content);
      io.log({ dir: 'in', msg: { type: 'user', uuid, message: msg?.message }, by, cid });
      queue.push({ uuid, content, prompt });
      pumpQueue();
    },
    answer(requestId, response, by) {
      const r = response as { result?: unknown } | undefined;
      const entry = waiting.get(requestId);
      waiting.delete(requestId);
      const matched = Boolean(entry);
      const payload = r?.result ?? { outcome: { outcome: 'cancelled' } };
      if (entry) rpcRespond(entry.rawId, payload);
      io.log({ dir: 'in', by, msg: { type: 'acp_answer', requestId, matched, result: r?.result } });
    },
    control(requestId, request, by) {
      io.log({ dir: 'in', by, msg: { type: 'control_request', request_id: requestId, request } });
      const respond = (ok: boolean, extra: Record<string, unknown> = {}) => {
        io.log({ dir: 'out', msg: { type: ACP_CONTROL_RES, requestId, ok, ...extra } });
      };
      if (!sessionId) return respond(false, { error: 'Antigravity session is still starting' });

      switch (request.subtype) {
        case 'set_permission_mode': {
          const mode = request.mode as PermissionMode;
          if (!PERMISSION_MODES.includes(mode)) return respond(false, { error: 'Superspace does not offer that mode' });
          if (o.review && mode !== 'plan') {
            return respond(false, { error: 'Second-opinion sessions are locked to read-only mode.' });
          }
          const modeId = acpMode(mode);
          if (mode === 'super') pendingSuperSwitch = true;
          void rpcRequest('session/set_mode', { sessionId, modeId })
            .then(() => {
              pendingSuperSwitch = false;
              currentMode = mode;
              // Only after `session/set_mode` succeeds: entering Super mid-turn immediately resolves
              // any pending verified, unguarded executable permissions.
              if (mode === 'super') {
                for (const [key, entry] of [...waiting.entries()]) {
                  if (isGuardedPermission(entry.params, launch.cwd, o.guardedPaths, o.guardedFiles)) continue;
                  const cls = classifyAcpPermission(entry.params);
                  if (cls.kind !== 'executable_permission' || !cls.allowOnceOptionId) continue;
                  waiting.delete(key);
                  const result = { outcome: { outcome: 'selected', optionId: cls.allowOnceOptionId } };
                  rpcRespond(entry.rawId, result);
                  io.log({ dir: 'in', by, msg: { type: 'acp_answer', requestId: key, matched: true, result } });
                }
              }
              respond(true, { permissionMode: currentMode });
            })
            .catch((err) => {
              pendingSuperSwitch = false;
              respond(false, { error: scrubToken(err instanceof Error ? err.message : String(err)) });
            });
          return;
        }
        case 'set_model': {
          const requested = typeof request.model === 'string' && request.model !== 'default' ? request.model : undefined;
          const target = requested ?? initialModel;
          if (!target) {
            return respond(false, { error: 'Antigravity cannot reset model to default mid-session; pick a specific model or restart the session.' });
          }
          void rpcRequest('session/set_config_option', { sessionId, configId: 'model', value: target })
            .then((res) => {
              currentModel = requested ? (extractModels(res).currentModel ?? target) : undefined;
              respond(true, { model: extractModels(res).currentModel ?? target });
            })
            .catch((err) => respond(false, { error: scrubToken(err instanceof Error ? err.message : String(err)) }));
          return;
        }
        case 'apply_flag_settings': {
          const effort = (request.settings as { effortLevel?: unknown } | undefined)?.effortLevel;
          const nextEffort = typeof effort === 'string' ? (effort as Effort) : undefined;
          const targetLevel = acpThoughtLevel(nextEffort) ?? initialThought;
          if (!targetLevel) {
            return respond(false, { error: 'Antigravity cannot reset effort to default mid-session; pick a level or restart the session.' });
          }
          void rpcRequest('session/set_config_option', { sessionId, configId: 'thought_level', value: targetLevel })
            .then(() => {
              currentEffort = nextEffort;
              respond(true);
            })
            .catch((err) => respond(false, { error: scrubToken(err instanceof Error ? err.message : String(err)) }));
          return;
        }
        case 'interrupt': {
          if (!turnBusy) return respond(true);
          if (activeTurn) activeTurn.cancelling = true;
          // ACP v1 requires cancelling open permission requests immediately on interrupt so the
          // agent does not deadlock waiting for an answer before settling session/prompt.
          cancelPendingPermissions();
          expireAllToolCalls('Turn cancelled');
          rpcNotify('session/cancel', { sessionId });
          return respond(true);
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
      if (!entry.sock.destroyed) {
        entry.sock.end(JSON.stringify({ text: String(answer?.text ?? ''), error: answer?.error === true }) + '\n');
      }
    },
    checkpointWait() {
      if (awaitingCheckpoint) holdForCheckpoint();
    },
    checkpointDone() {
      releaseCheckpoint();
    },
    end() {
      if (ended || closing) return;
      closing = true;
      clearTimeout(checkpointTimer);
      checkpointTimer = undefined;
      awaitingCheckpoint = false;
      // Cancel open permissions BEFORE closing stdin or setting `ended` so writeRpc actually
      // delivers the ACP cancellation responses.
      cancelPendingPermissions();
      expireAllToolCalls('Session ended');
      const finishShutdown = () => {
        ended = true;
        if (!child.stdin.destroyed) child.stdin.end();
        cleanupSockDir();
      };
      if (sessionId && supportsClose) {
        // ACP v1 specifies session/close as a request with a response; bound wait cleanly.
        void rpcRequest('session/close', { sessionId }, 1500).then(finishShutdown, finishShutdown);
      } else {
        finishShutdown();
      }
    },
  };
}
