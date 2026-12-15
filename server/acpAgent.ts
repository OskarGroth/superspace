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
import { INSTRUCTIONS, sanitizeToolAnswerImages, SERVER, TOOLS, type ToolAnswer } from './agentTools.ts';
import { acpInputsCompatible, acpMode, acpSeatbeltProfile, acpThoughtLevel, AcpToolTracker, classifyAcpPermission, extractAcpRawInput, fromAcpMode, isGuardedPermission, type AcpLaunch } from './acp.ts';
import { ACP_CONTROL_RES, ACP_INIT_ID, ACP_MODELS_META, ACP_SESSION_META, redactBinaryImageBlock, redactJsonText, redactStructuredSecrets } from './acpState.ts';
import { attachedFileName } from './attachments.ts';
import { codexItemsPath } from './codexEntries.ts';
import { buildMcpBridgeSource } from './mcpBridge.ts';
import { stableNode } from './node.ts';
import { lines, type Launch } from './runner.ts';
import { TOOL_CALL, TOOL_DONE } from './streamState.ts';

const TOOL_WAIT_MS = Number(process.env.SUPERSPACE_TOOL_WAIT_MS) || 10 * 60_000;
const RPC_TIMEOUT_MS = Number(process.env.SUPERSPACE_ACP_RPC_TIMEOUT_MS) || 60_000;
const MAX_BRIDGE_FRAME = 8 * 1024 * 1024;
const MAX_BRIDGE_CONCURRENCY = 16;
const ALLOWED_TOOLS = new Set<string>(TOOLS);

type JsonRpcId = string | number;

function jsonRpcIdKey(id: JsonRpcId): string {
  return typeof id === 'number' ? `n:${id}` : `s:${id}`;
}

const VALID_ACP_OPTION_KINDS = new Set(['allow_once', 'allow_always', 'reject_once', 'reject_always']);

function findSafeRejectOptionId(options: unknown): string | undefined {
  if (!Array.isArray(options) || options.length === 0) return undefined;
  const seen = new Set<string>();
  const seenTrimmed = new Set<string>();
  let rejectId: string | undefined;
  for (const opt of options) {
    if (!opt || typeof opt !== 'object') return undefined;
    const rawId = typeof (opt as any).optionId === 'string' ? (opt as any).optionId : '';
    const trimmed = rawId.trim();
    const kind = typeof (opt as any).kind === 'string' ? (opt as any).kind : '';
    // Require exact recognized ACP option kinds and unique non-empty IDs; otherwise cancel.
    if (!trimmed || !VALID_ACP_OPTION_KINDS.has(kind) || seen.has(rawId) || seenTrimmed.has(trimmed)) return undefined;
    seen.add(rawId);
    seenTrimmed.add(trimmed);
    // Preserve exact opaque optionId (never trim away whitespace that was part of the offered ID).
    if (!rejectId && (kind === 'reject_once' || kind === 'reject_always')) rejectId = rawId;
  }
  return rejectId;
}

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
  mcpServer?: string;
  hostTool?: string;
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
      if (typeof c?.text === 'string' && c.text) parts.push(redactJsonText(c.text));
      else if (c?.content?.type === 'text' && typeof c.content.text === 'string' && c.content.text) parts.push(redactJsonText(c.content.text));
      else if (typeof c?.diff === 'string' && c.diff) parts.push(c.diff);
    }
  }
  if (typeof u?.rawOutput === 'string' && u.rawOutput) parts.push(redactJsonText(u.rawOutput));
  else if (u?.rawOutput && typeof u.rawOutput === 'object') {
    const ro = u.rawOutput as Record<string, unknown>;
    const text = ro.combinedOutput ?? ro.combined_output ?? ro.output ?? ro.text ?? ro.error;
    if (typeof text === 'string' && text) parts.push(redactJsonText(text));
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
  // installed LaunchAgent releases. Skipped entirely in read-only `review` mode.
  const mcpToken = o.review ? '' : randomBytes(32).toString('hex');
  if (mcpToken) io.redactSecret?.(mcpToken);
  // Sliding 8-hex-char windows (32-bit entropy each) prevent cross-turn, cross-failure, or
  // persisted-history reconstruction of `mcpToken` at any arbitrary offset/chunk size >= 8.
  const mcpTokenWindows: string[] = [];
  if (mcpToken) {
    mcpTokenWindows.push(mcpToken);
    for (let i = 0; i <= mcpToken.length - 8; i++) {
      mcpTokenWindows.push(mcpToken.slice(i, i + 8));
    }
  }
  const scrubToken = (s: string) => {
    if (!mcpTokenWindows.length) return s;
    let out = s;
    for (const seg of mcpTokenWindows) {
      if (out.includes(seg)) out = out.split(seg).join('[redacted]');
    }
    return out;
  };
  /** Boundary-aware prefix-matching holdback so a bridge token split across adjacent text chunks never leaks. */
  const splitSafeStreamScrub = (pendingRef: { buf: string }, incoming: string): string => {
    if (!mcpToken) return incoming;
    const combined = scrubToken(pendingRef.buf + incoming);
    let holdLen = 0;
    const maxCheck = Math.min(7, combined.length);
    for (let len = maxCheck; len >= 1; len--) {
      const tail = combined.slice(combined.length - len);
      if (mcpTokenWindows.some((seg) => len < seg.length && seg.startsWith(tail))) {
        holdLen = len;
        break;
      }
    }
    pendingRef.buf = holdLen > 0 ? combined.slice(combined.length - holdLen) : '';
    return holdLen > 0 ? combined.slice(0, combined.length - holdLen) : combined;
  };
  const flushStreamHoldback = (pendingRef: { buf: string }, sessionUpdate: 'agent_message_chunk' | 'agent_thought_chunk'): string => {
    if (!pendingRef.buf) return '';
    // Never emit a non-trivial pending token prefix (>= 6 hex chars) verbatim across turn boundaries.
    const raw = pendingRef.buf;
    pendingRef.buf = '';
    const text = raw.length >= 6 ? '[redacted]' : scrubToken(raw);
    if (!text) return '';
    io.log({
      dir: 'out',
      msg: {
        jsonrpc: '2.0',
        method: 'session/update',
        params: { update: { sessionUpdate, content: { type: 'text', text } } },
      },
    });
    return text;
  };
  const assistantHoldback = { buf: '' };
  const thoughtHoldback = { buf: '' };
  const flushAllChunkHoldbacks = () => {
    const flushedAssistant = flushStreamHoldback(assistantHoldback, 'agent_message_chunk');
    const flushedThought = flushStreamHoldback(thoughtHoldback, 'agent_thought_chunk');
    if (activeTurn) {
      if (flushedAssistant) activeTurn.assistantText = scrubToken(activeTurn.assistantText + flushedAssistant);
      if (flushedThought) activeTurn.thoughtText = scrubToken(activeTurn.thoughtText + flushedThought);
    }
  };
  /** Structurally scrubs string values and keys without touching numeric/boolean JSON primitives. */
  const scrubMsgToken = (val: unknown): unknown => {
    if (!mcpTokenWindows.length || val === null || val === undefined) return val;
    if (typeof val === 'string') return scrubToken(val);
    if (typeof val !== 'object') return val;
    const root: any = Array.isArray(val) ? new Array(val.length) : {};
    const clones = new WeakMap<object, unknown>();
    clones.set(val as object, root);
    const stack: Array<{ src: object; dst: any }> = [{ src: val as object, dst: root }];
    let changed = false;
    while (stack.length > 0) {
      const { src, dst } = stack.pop()!;
      if (Array.isArray(src)) {
        for (let i = 0; i < src.length; i++) {
          const item = src[i];
          if (typeof item === 'string') {
            const safe = scrubToken(item);
            dst[i] = safe;
            if (safe !== item) changed = true;
          } else if (!item || typeof item !== 'object') {
            dst[i] = item;
          } else if (clones.has(item)) {
            dst[i] = clones.get(item);
          } else {
            const child: any = Array.isArray(item) ? new Array(item.length) : {};
            clones.set(item, child);
            dst[i] = child;
            stack.push({ src: item, dst: child });
          }
        }
        continue;
      }
      for (const [k, v] of Object.entries(src as Record<string, unknown>)) {
        const safeKey = scrubToken(k);
        if (safeKey !== k) changed = true;
        if (typeof v === 'string') {
          const safe = scrubToken(v);
          dst[safeKey] = safe;
          if (safe !== v) changed = true;
        } else if (!v || typeof v !== 'object') {
          dst[safeKey] = v;
        } else if (clones.has(v)) {
          dst[safeKey] = clones.get(v);
        } else {
          const child: any = Array.isArray(v) ? new Array(v.length) : {};
          clones.set(v, child);
          dst[safeKey] = child;
          stack.push({ src: v, dst: child });
        }
      }
    }
    return changed ? root : val;
  };
  let sockDir: string | undefined;
  let sockPath = '';
  let bridgeScript = '';

  const toolCalls = new Map<string, { sock: Socket; timer: NodeJS.Timeout; bridgeReqId?: string }>();
  const activeBridgeReqIds = new Set<string>();
  const pendingBridgeSockets = new Set<Socket>();
  let turnGen = 0;
  const cleanupSockDir = () => {
    try {
      mcpServer?.close();
    } catch {
      // Already closed.
    }
    if (sockDir) rmSync(sockDir, { recursive: true, force: true });
  };

  let mcpServer: Server | undefined;
  if (!o.review) {
    sockDir = mkdtempSync(join(tmpdir(), 'superspace-mcp-'));
    chmodSync(sockDir, 0o700);
    sockPath = join(sockDir, 'mcp.sock');
    bridgeScript = join(sockDir, 'bridge.mjs');
    writeFileSync(bridgeScript, buildMcpBridgeSource(), { mode: 0o600 });
    process.once('exit', cleanupSockDir);

    await new Promise<void>((resolve, reject) => {
      const srv = createServer((conn) => {
        conn.on('error', () => {
          pendingBridgeSockets.delete(conn);
          if (!conn.destroyed) conn.destroy();
        });
        // Bind incoming bridge connection immediately to the current active turn generation
        // so partial frames started in one turn can never execute in a subsequent turn.
        const connTurnGen = activeTurn && !activeTurn.cancelling && !closing && !ended ? turnGen : -1;
        if (connTurnGen < 0) {
          conn.end(JSON.stringify({ text: 'No active turn.', error: true }) + '\n');
          return;
        }
        pendingBridgeSockets.add(conn);
        conn.once('close', () => pendingBridgeSockets.delete(conn));
        let buf = '';
        let handled = false;
        conn.setEncoding('utf8');
        conn.on('data', (chunk: string) => {
          if (handled) return;
          if (!activeTurn || activeTurn.cancelling || closing || ended || turnGen !== connTurnGen) {
            handled = true;
            pendingBridgeSockets.delete(conn);
            conn.end(JSON.stringify({ text: 'No active turn.', error: true }) + '\n');
            return;
          }
          buf += chunk;
          if (Buffer.byteLength(buf, 'utf8') > MAX_BRIDGE_FRAME) {
            handled = true;
            pendingBridgeSockets.delete(conn);
            conn.end(JSON.stringify({ text: 'Tool request too large', error: true }) + '\n');
            return;
          }
          const nl = buf.indexOf('\n');
          if (nl < 0) return;
          handled = true;
          pendingBridgeSockets.delete(conn);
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
          // Reject bridge tool calls arriving outside their originating active, non-cancelling, unsettled turn.
          if (!activeTurn || activeTurn.cancelling || activeTurn.rpcSettled || closing || ended || turnGen !== connTurnGen) {
            conn.end(JSON.stringify({ text: 'No active turn.', error: true }) + '\n');
            return;
          }
          const tool = typeof req?.tool === 'string' ? req.tool : '';
          if (!ALLOWED_TOOLS.has(tool)) {
            conn.end(JSON.stringify({ text: `Unsupported tool: ${tool}`, error: true }) + '\n');
            return;
          }
          const bridgeReqId = typeof req?.reqId === 'string' && req.reqId ? req.reqId : undefined;
          if (bridgeReqId && activeBridgeReqIds.has(bridgeReqId)) {
            conn.end(JSON.stringify({ text: 'Duplicate in-flight tool request', error: true }) + '\n');
            return;
          }
          if (toolCalls.size >= MAX_BRIDGE_CONCURRENCY) {
            conn.end(JSON.stringify({ text: 'Too many concurrent Superspace tool calls', error: true }) + '\n');
            return;
          }
          const callArgs = req?.args && typeof req.args === 'object' && !Array.isArray(req.args) ? req.args : {};
          const id = randomUUID();
          if (bridgeReqId) activeBridgeReqIds.add(bridgeReqId);
          const releaseBridgeReq = () => {
            if (bridgeReqId) activeBridgeReqIds.delete(bridgeReqId);
          };
          const timer = setTimeout(() => {
            if (!toolCalls.delete(id)) return;
            releaseBridgeReq();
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
          toolCalls.set(id, { sock: conn, timer, bridgeReqId });
          conn.once('close', () => {
            const entry = toolCalls.get(id);
            if (!entry) return;
            toolCalls.delete(id);
            releaseBridgeReq();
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
  }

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
  let nextReqSeq = 0;
  const pendingRpc = new Map<string, { resolve: (v: any) => void; reject: (e: Error) => void; timer?: NodeJS.Timeout }>();
  const waiting = new Map<string, { rawId: JsonRpcId; rawKey: string; method: string; params: any; observedInput?: Record<string, unknown> }>();
  const outstandingRawKeys = new Set<string>();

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
    rpcSettled: boolean;
    promptRpcKey?: string;
    userPersisted: boolean;
    assistantText: string;
    thoughtText: string;
    tools: Map<string, TrackedToolCall>;
    tracker: AcpToolTracker;
  } | undefined;
  const queue: QueuedTurn[] = [];

  const appendItem = (item: Record<string, unknown>) => {
    const safeItem = scrubMsgToken(redactStructuredSecrets(item, { scrubJsonStrings: true })) as Record<string, unknown>;
    const lineData = JSON.stringify({ t: Date.now(), item: safeItem }, (_key, value) => redactBinaryImageBlock(value)) + '\n';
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
      persistUserIfNeeded();
      const conflicted = t.tracker.isConflicted(tc.id);
      const mcpServer = conflicted
        ? 'external:conflicted'
        : (tc.mcpServer ??
          t.tracker.externalServerOf(tc.id) ??
          (!tc.hostTool &&
          (Object.prototype.hasOwnProperty.call(tc.input, 'ServerName') || Object.prototype.hasOwnProperty.call(tc.input, 'ToolName'))
            ? 'external:unverified'
            : undefined));
      appendItem({
        type: 'toolCall',
        id: `${t.uuid}:${tc.id}`,
        name: tc.name,
        ...(tc.title ? { title: tc.title } : {}),
        ...(mcpServer ? { mcpServer } : tc.hostTool ? { hostTool: tc.hostTool } : {}),
        input: tc.input,
        output: tc.output,
        failed: tc.status === 'failed' || tc.status === 'cancelled' || (markPartialCancelled && tc.status !== 'completed'),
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
      outstandingRawKeys.delete(entry.rawKey);
      rpcRespond(entry.rawId, { outcome: { outcome: 'cancelled' } });
      io.log({ dir: 'out', msg: { type: 'acp_request_cancelled', requestId: key } });
    }
  };

  const expireAllToolCalls = (reason: string) => {
    turnGen++;
    activeBridgeReqIds.clear();
    for (const sock of [...pendingBridgeSockets]) {
      pendingBridgeSockets.delete(sock);
      if (!sock.destroyed) sock.end(JSON.stringify({ text: reason, error: true }) + '\n');
    }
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
    // Reset any stale holdback buffers BEFORE assigning `activeTurn` so inter-turn fragments never contaminate the next turn.
    assistantHoldback.buf = '';
    thoughtHoldback.buf = '';
    turnBusy = true;
    turnGen++;
    activeTurn = {
      uuid: next.uuid,
      content: next.content,
      acked: false,
      cancelling: false,
      rpcSettled: false,
      promptRpcKey: String(nextRpcId),
      userPersisted: false,
      assistantText: '',
      thoughtText: '',
      tools: new Map(),
      tracker: new AcpToolTracker(Boolean(o.review)),
    };
    // Prompt turns can run indefinitely (waiting on approvals/tools): no fixed RPC timeout.
    void rpcRequest('session/prompt', { sessionId, prompt: next.prompt }, 0)
      .then((res) => {
        ackTurnIfNeeded();
        flushAllChunkHoldbacks();
        const stopReason = typeof res?.stopReason === 'string' ? res.stopReason : 'end_turn';
        const reply = activeTurn?.assistantText.trim() ? scrubToken(activeTurn.assistantText.trim()) : undefined;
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
        flushAllChunkHoldbacks();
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
      // ACP cancellation, idle/out-of-turn state, or synchronous settlement cancels arriving permission requests immediately.
      if (!activeTurn || activeTurn.cancelling || activeTurn.rpcSettled || closing || ended) {
        rpcRespond(rawId, { outcome: { outcome: 'cancelled' } });
        return;
      }
      const tc = params?.toolCall;
      const extracted = extractAcpRawInput(tc && typeof tc === 'object' ? (tc as Record<string, unknown>) : undefined);
      const tcId = typeof tc?.toolCallId === 'string' && tc.toolCallId ? tc.toolCallId : undefined;
      const cancelWaitingForToolCall = (id: string) => {
        for (const [wKey, wEntry] of [...waiting.entries()]) {
          if (wEntry.params?.toolCall?.toolCallId === id) {
            waiting.delete(wKey);
            outstandingRawKeys.delete(wEntry.rawKey);
            rpcRespond(wEntry.rawId, { outcome: { outcome: 'cancelled' } });
            io.log({ dir: 'out', msg: { type: 'acp_request_cancelled', requestId: wKey } });
          }
        }
      };
      const emitProvenanceDowngrade = (id: string, nextExt: string) => {
        const existingTc = activeTurn?.tools.get(id);
        if (!activeTurn || !existingTc?.persisted) return;
        if (existingTc.mcpServer === nextExt && !existingTc.hostTool) return;
        existingTc.mcpServer = nextExt;
        existingTc.hostTool = undefined;
        appendItem({
          type: 'toolCallProvenance',
          id: `${activeTurn.uuid}:${existingTc.id}`,
          mcpServer: nextExt,
        });
      };
      const tcStatus = typeof tc?.status === 'string' ? tc.status : undefined;
      const permIsTerminal = tcStatus === 'completed' || tcStatus === 'failed' || tcStatus === 'cancelled';
      const applyTerminalStatus = (id: string, status: string) => {
        activeTurn?.tracker.markTerminal(id);
        if (!activeTurn) return;
        let entry = activeTurn.tools.get(id);
        if (entry) {
          if (entry.status !== 'completed' && entry.status !== 'failed' && entry.status !== 'cancelled') {
            entry.status = status;
          }
        } else {
          // Preserve a minimal terminal record when a self-terminal permission arrives BEFORE any
          // `tool_call` update so history never loses the failed/cancelled outcome.
          const rawObj =
            extracted.rawInput && typeof extracted.rawInput === 'object' && !Array.isArray(extracted.rawInput)
              ? (extracted.rawInput as Record<string, unknown>)
              : {};
          entry = {
            id,
            name: typeof tc?.name === 'string' && tc.name ? tc.name : typeof tc?.kind === 'string' && tc.kind ? tc.kind : 'tool',
            title: typeof tc?.title === 'string' && tc.title ? tc.title : undefined,
            kind: typeof tc?.kind === 'string' && tc.kind.trim() ? tc.kind.trim() : undefined,
            mcpServer: 'external:conflicted',
            input: rawObj,
            output: '',
            status,
            persisted: false,
          };
          activeTurn.tools.set(id, entry);
        }
        // Persist immediately through the ordinary completion path and acknowledge the turn so a
        // subsequent prompt failure never marks the already-persisted user message unread.
        if (!entry.persisted) {
          entry.persisted = true;
          ackTurnIfNeeded();
          persistUserIfNeeded();
          appendItem({
            type: 'toolCall',
            id: `${activeTurn.uuid}:${entry.id}`,
            name: entry.name,
            ...(entry.title ? { title: entry.title } : {}),
            mcpServer: entry.mcpServer ?? 'external:conflicted',
            input: entry.input,
            output: entry.output,
            failed: entry.status === 'failed' || entry.status === 'cancelled',
          });
        }
      };
      // Reject duplicate outstanding JSON-RPC IDs BEFORE any approval/auto-allow side effect,
      // permanently invalidating BOTH affected toolCallIds, propagating terminal status if present,
      // cancelling all their waiting permissions, and synchronizing the reducer.
      const rawKey = jsonRpcIdKey(rawId);
      if (outstandingRawKeys.has(rawKey)) {
        const affectedToolIds = new Set<string>();
        if (tcId) affectedToolIds.add(tcId);
        for (const [wKey, wEntry] of [...waiting.entries()]) {
          if (wEntry.rawKey === rawKey) {
            const wTcId = typeof wEntry.params?.toolCall?.toolCallId === 'string' && wEntry.params.toolCall.toolCallId ? wEntry.params.toolCall.toolCallId : undefined;
            if (wTcId) affectedToolIds.add(wTcId);
            waiting.delete(wKey);
            io.log({ dir: 'out', msg: { type: 'acp_request_cancelled', requestId: wKey } });
          }
        }
        outstandingRawKeys.delete(rawKey);
        if (permIsTerminal && tcId && tcStatus) applyTerminalStatus(tcId, tcStatus);
        for (const affId of affectedToolIds) {
          const isTerm = Boolean((permIsTerminal && affId === tcId) || activeTurn?.tracker.isTerminal(affId));
          activeTurn?.tracker.markConflicted(affId);
          cancelWaitingForToolCall(affId);
          emitProvenanceDowngrade(affId, 'external:conflicted');
          io.log({ dir: 'out', msg: { type: 'acp_tool_denied', toolCallId: affId, ...(isTerm ? { terminal: true } : {}) } });
        }
        rpcRespond(rawId, { outcome: { outcome: 'cancelled' } });
        return;
      }
      const reqKey = `${runGen}:${++nextReqSeq}:${rawKey}`;
      if (permIsTerminal && tcId && tcStatus) applyTerminalStatus(tcId, tcStatus);
      // Permanently reject any permission request arriving for an already-terminal (or self-terminal) toolCallId.
      if (permIsTerminal || (tcId && activeTurn?.tracker.isTerminal(tcId))) {
        if (tcId) {
          activeTurn?.tracker.markTerminal(tcId);
          activeTurn?.tracker.markConflicted(tcId);
          cancelWaitingForToolCall(tcId);
          emitProvenanceDowngrade(tcId, 'external:conflicted');
          io.log({ dir: 'out', msg: { type: 'acp_tool_denied', toolCallId: tcId, terminal: true } });
        }
        rpcRespond(rawId, { outcome: { outcome: 'cancelled' } });
        return;
      }
      const permProv = activeTurn
        ? activeTurn.tracker.record(tcId, {
            rawName: tc?.name,
            kind: tc?.kind,
            rawInput: extracted.rawInput,
            malformed: extracted.malformed,
            requireCompleteInput: true,
          })
        : undefined;
      // If a permission observation establishes external provenance for an already-persisted tool
      // (e.g. completed host tool followed by a `kind: "execute"` permission), immediately emit a
      // metadata-only provenance downgrade so persisted history never retains stale `hostTool`.
      if (tcId && permProv?.externalServer) {
        emitProvenanceDowngrade(tcId, permProv.conflicted ? 'external:conflicted' : permProv.externalServer);
      }
      // If ANY permission is already waiting for the same `toolCallId` under a different RPC ID,
      // cancel all waiting permissions for that `toolCallId`, mark the call permanently conflicted,
      // and cancel the incoming request so two concurrent/mutating cards can never remain approvable.
      const hasExistingWaitingForTc = Boolean(
        tcId && [...waiting.values()].some((wEntry) => wEntry.params?.toolCall?.toolCallId === tcId),
      );
      if (hasExistingWaitingForTc && tcId) {
        activeTurn?.tracker.markConflicted(tcId);
        cancelWaitingForToolCall(tcId);
        emitProvenanceDowngrade(tcId, 'external:conflicted');
        io.log({
          dir: 'out',
          msg: { type: 'acp_tool_denied', toolCallId: tcId, ...(permProv?.externalServer ? { mcpServer: permProv.externalServer } : {}) },
        });
        rpcRespond(rawId, { outcome: { outcome: 'cancelled' } });
        return;
      }
      // Fail closed on malformed/contradictory rawInput vs args or conflicted provenance so
      // misleading/concealed permissions are never approvable, cancel any earlier waiting
      // permission, and emit a metadata-only provenance downgrade if already persisted.
      if (extracted.malformed || permProv?.conflicted) {
        if (tcId) {
          activeTurn?.tracker.markConflicted(tcId);
          cancelWaitingForToolCall(tcId);
          emitProvenanceDowngrade(tcId, 'external:conflicted');
          io.log({
            dir: 'out',
            msg: { type: 'acp_tool_denied', toolCallId: tcId, ...(permProv?.externalServer ? { mcpServer: permProv.externalServer } : {}) },
          });
        }
        rpcRespond(rawId, { outcome: { outcome: 'cancelled' } });
        return;
      }
      // Defense-in-depth: auto-deny all prompts in read-only review mode or any request touching guarded paths,
      // permanently invalidate the runner's tracked call for the rest of the turn, and cancel any earlier
      // waiting permission sharing the same `toolCallId` so Super can never approve it.
      if (o.review || isGuardedPermission(params, launch.cwd, o.guardedPaths, o.guardedFiles)) {
        if (tcId) {
          activeTurn?.tracker.markConflicted(tcId);
          cancelWaitingForToolCall(tcId);
          io.log({
            dir: 'out',
            msg: { type: 'acp_tool_denied', toolCallId: tcId, ...(permProv?.externalServer ? { mcpServer: permProv.externalServer } : {}) },
          });
        }
        const rejectOptionId = findSafeRejectOptionId(params?.options);
        rpcRespond(
          rawId,
          rejectOptionId ? { outcome: { outcome: 'selected', optionId: rejectOptionId } } : { outcome: { outcome: 'cancelled' } },
        );
        return;
      }
      // Host-owned Superspace MCP tools (`ServerName === SERVER` and `ToolName` in `TOOLS`) match
      // Claude Code's `ALLOWED` and Codex's `dynamicTools`: they never bypass approvals, never run
      // shell commands, and enforce all host quotas/guards. Auto-allow their `allow_once` prompt so
      // Antigravity can orchestrate and read/patch artifacts without stalling on every tool call.
      const provenanceOnlyInput = (() => {
        const rawObj =
          extracted.rawInput && typeof extracted.rawInput === 'object' && !Array.isArray(extracted.rawInput)
            ? (extracted.rawInput as Record<string, unknown>)
            : undefined;
        if (!rawObj) return undefined;
        const out: Record<string, unknown> = {};
        if (typeof rawObj.ServerName === 'string') out.ServerName = rawObj.ServerName;
        if (typeof rawObj.ToolName === 'string') out.ToolName = rawObj.ToolName;
        return Object.keys(out).length ? out : undefined;
      })();
      if (!o.review && activeTurn && !activeTurn.cancelling && permProv?.isHostSuperspace) {
        const cls = classifyAcpPermission(params);
        if (cls.kind === 'executable_permission' && cls.allowOnceOptionId) {
          ackTurnIfNeeded();
          rpcRespond(rawId, { outcome: { outcome: 'selected', optionId: cls.allowOnceOptionId } });
          if (tcId) {
            io.log({
              dir: 'in',
              by: 'runner',
              msg: {
                type: 'acp_host_allow',
                toolCallId: tcId,
                name: tc?.name,
                kind: tc?.kind,
                ...(provenanceOnlyInput ? { rawInput: provenanceOnlyInput } : {}),
              },
            });
          }
          return;
        }
      }
      // Super mode: auto-select ONLY an explicit, unambiguous `allow_once` option on a verified
      // executable permission request during an active turn (never questions, never `allow_always`,
      // and strictly AFTER review + guarded-path auto-deny checks above).
      if (!o.review && currentMode === 'super' && activeTurn && !activeTurn.cancelling) {
        const cls = classifyAcpPermission(params);
        if (cls.kind === 'executable_permission' && cls.allowOnceOptionId) {
          ackTurnIfNeeded();
          rpcRespond(rawId, { outcome: { outcome: 'selected', optionId: cls.allowOnceOptionId } });
          io.log({
            dir: 'in',
            by: 'runner',
            msg: {
              type: 'acp_super_allow',
              requestId: reqKey,
              optionId: cls.allowOnceOptionId,
              ...(tcId ? { toolCallId: tcId } : {}),
              ...(permProv?.externalServer ? { mcpServer: permProv.externalServer } : {}),
              ...(typeof tc?.name === 'string' ? { name: tc.name } : {}),
              ...(typeof tc?.kind === 'string' ? { kind: tc.kind } : {}),
              ...(provenanceOnlyInput ? { rawInput: provenanceOnlyInput } : {}),
              tool: typeof params?.toolCall?.name === 'string' ? params.toolCall.name : typeof params?.toolCall?.kind === 'string' ? params.toolCall.kind : undefined,
            },
          });
          return;
        }
      }
      ackTurnIfNeeded();
      outstandingRawKeys.add(rawKey);
      io.log({ dir: 'out', msg: { type: 'acp_request', requestId: reqKey, method, params } });
      waiting.set(reqKey, { rawId, rawKey, method, params });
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
        if (activeTurn && activeTurn.promptRpcKey === key) {
          // Mark turn settled synchronously before promise microtasks run so trailing idle chunks
          // arriving in the same stdout buffer never contaminate the completed turn.
          activeTurn.rpcSettled = true;
        }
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
          // Drop out-of-turn text/thought chunks completely (so idle fragments can neither leak tokens
          // nor contaminate the next live turn), and normalize + stream-scrub active-turn chunks.
          if (u.sessionUpdate === 'agent_message_chunk' || u.sessionUpdate === 'agent_thought_chunk') {
            if (!activeTurn || activeTurn.rpcSettled) return;
            ackTurnIfNeeded();
            const hasContentText = u.content?.type === 'text' && typeof u.content.text === 'string';
            const hasTopText = typeof u.text === 'string';
            const chunkText = hasContentText ? u.content.text : hasTopText ? u.text : undefined;
            if (chunkText !== undefined) {
              const isThought = u.sessionUpdate === 'agent_thought_chunk';
              const safeChunk = splitSafeStreamScrub(isThought ? thoughtHoldback : assistantHoldback, chunkText);
              if (safeChunk) {
                if (isThought) activeTurn.thoughtText = scrubToken(activeTurn.thoughtText + safeChunk);
                else activeTurn.assistantText = scrubToken(activeTurn.assistantText + safeChunk);
                const { text: _dropText, content: _dropContent, ...restUpdate } = u;
                const nextUpdate = hasContentText
                  ? { ...restUpdate, content: { ...u.content, text: safeChunk } }
                  : { ...restUpdate, text: safeChunk };
                io.log({
                  dir: 'out',
                  msg: scrubMsgToken({ ...msg, params: { ...msg.params, update: nextUpdate } }),
                });
              }
              return;
            }
          }
          if ((u.sessionUpdate === 'tool_call' || u.sessionUpdate === 'tool_call_update') && (!activeTurn || activeTurn.rpcSettled)) {
            return;
          }
          if (activeTurn && !activeTurn.rpcSettled) {
            if (u.sessionUpdate === 'tool_call' || u.sessionUpdate === 'tool_call_update') {
              ackTurnIfNeeded();
            }
            if ((u.sessionUpdate === 'tool_call' || u.sessionUpdate === 'tool_call_update') && typeof u.toolCallId === 'string') {
              const prev = activeTurn.tools.get(u.toolCallId);
              const name = typeof u.name === 'string' && u.name ? u.name : prev?.name ?? (typeof u.kind === 'string' ? u.kind : 'tool');
              const title = typeof u.title === 'string' && u.title ? u.title : prev?.title;
              const kind = typeof u.kind === 'string' && u.kind.trim() ? u.kind.trim() : prev?.kind;
              const extracted = extractAcpRawInput(u as Record<string, unknown>);
              const rawInputObj =
                extracted.rawInput && typeof extracted.rawInput === 'object' && !Array.isArray(extracted.rawInput)
                  ? (extracted.rawInput as Record<string, unknown>)
                  : undefined;
              const prov = activeTurn.tracker.record(u.toolCallId, {
                rawName: u.name,
                kind: u.kind,
                rawInput: extracted.rawInput,
                malformed: extracted.malformed,
              });
              const becameGuarded = isGuardedPermission({ toolCall: u }, launch.cwd, o.guardedPaths, o.guardedFiles);
              if (becameGuarded) {
                activeTurn.tracker.markConflicted(u.toolCallId);
                io.log({
                  dir: 'out',
                  msg: { type: 'acp_tool_denied', toolCallId: u.toolCallId, ...(prov.externalServer ? { mcpServer: prov.externalServer } : {}) },
                });
              }
              const wasAlreadyTerminal = activeTurn.tracker.isTerminal(u.toolCallId);
              const incomingTerminal = u.status === 'completed' || u.status === 'failed' || u.status === 'cancelled';
              if (incomingTerminal) activeTurn.tracker.markTerminal(u.toolCallId);
              // If a conflicting/guarded/incompatible/terminal/kind-changing/name-changing update arrives
              // for a toolCallId with an outstanding human permission or question, immediately cancel it
              // in the runner so neither manual Allow/Answer nor a later Super switch can authorize it.
              for (const [wKey, wEntry] of [...waiting.entries()]) {
                if (wEntry.params?.toolCall?.toolCallId !== u.toolCallId) continue;
                const wExtracted = extractAcpRawInput(
                  wEntry.params?.toolCall && typeof wEntry.params.toolCall === 'object'
                    ? (wEntry.params.toolCall as Record<string, unknown>)
                    : undefined,
                );
                const inputMismatch = !acpInputsCompatible(wExtracted.rawInput, extracted.rawInput);
                const wKind = typeof wEntry.params?.toolCall?.kind === 'string' ? wEntry.params.toolCall.kind.trim() : '';
                const uKind = typeof u.kind === 'string' ? u.kind.trim() : '';
                const hasExplicitInvalidKind = Object.prototype.hasOwnProperty.call(u, 'kind') && u.kind !== undefined && !uKind;
                const kindChanged = Boolean(hasExplicitInvalidKind || (uKind && uKind !== wKind));
                const wName = typeof wEntry.params?.toolCall?.name === 'string' ? wEntry.params.toolCall.name : '';
                const uName = typeof u.name === 'string' ? u.name : '';
                const hasExplicitInvalidName = Object.prototype.hasOwnProperty.call(u, 'name') && u.name !== undefined && !uName.trim();
                const nameChanged = Boolean(hasExplicitInvalidName || (uName && uName !== wName));
                if (prov.conflicted || activeTurn.tracker.isConflicted(u.toolCallId) || extracted.malformed || inputMismatch || becameGuarded || incomingTerminal || kindChanged || nameChanged) {
                  waiting.delete(wKey);
                  outstandingRawKeys.delete(wEntry.rawKey);
                  rpcRespond(wEntry.rawId, { outcome: { outcome: 'cancelled' } });
                  io.log({ dir: 'out', msg: { type: 'acp_request_cancelled', requestId: wKey } });
                }
              }
              // Once a tool call reaches terminal status (`completed` / `failed` / `cancelled`), freeze its
              // name, input, output, and terminal status permanently; subsequent conflicts or late external
              // provenance may only emit a metadata-only `toolCallProvenance` downgrade.
              const prevTerminal =
                wasAlreadyTerminal || prev?.status === 'completed' || prev?.status === 'failed' || prev?.status === 'cancelled';
              if (prevTerminal) {
                if (prev) {
                  const nextExt = prov.conflicted || activeTurn.tracker.isConflicted(u.toolCallId) ? 'external:conflicted' : prov.externalServer;
                  if (nextExt && (nextExt !== prev.mcpServer || prev.hostTool)) {
                    const updated: TrackedToolCall = { ...prev, mcpServer: nextExt, hostTool: undefined };
                    activeTurn.tools.set(u.toolCallId, updated);
                    if (prev.persisted) {
                      appendItem({
                        type: 'toolCallProvenance',
                        id: `${activeTurn.uuid}:${prev.id}`,
                        mcpServer: nextExt,
                      });
                    }
                  }
                }
              } else {
                const input = prov.mergedInputObj ?? (rawInputObj ? { ...(prev?.input ?? {}), ...rawInputObj } : prev?.input) ?? {};
                const isNowConflicted = prov.conflicted || activeTurn.tracker.isConflicted(u.toolCallId);
                const mcpServer = !isNowConflicted && prov.isHostSuperspace ? undefined : (isNowConflicted ? 'external:conflicted' : (prov.externalServer ?? prev?.mcpServer));
                const hostTool = !isNowConflicted && prov.isHostSuperspace ? prov.toolName : undefined;
                const out = extractToolOutput(u) || prev?.output || '';
                const status = typeof u.status === 'string' ? u.status : prev?.status ?? 'in_progress';
                // Once confirmed as host Superspace wrapper, always persist `call_mcp_tool` even if
                // an earlier unnamed observation recorded a placeholder kind like `"other"`.
                const resolvedName = !isNowConflicted && prov.isHostSuperspace
                  ? 'call_mcp_tool'
                  : typeof u.name === 'string' && u.name
                    ? u.name
                    : prev?.name ?? (prov.externalServer ? prov.toolName : typeof u.kind === 'string' ? u.kind : 'tool');
                const entry: TrackedToolCall = {
                  id: u.toolCallId,
                  name: resolvedName,
                  title,
                  kind,
                  ...(mcpServer ? { mcpServer } : {}),
                  ...(hostTool ? { hostTool } : {}),
                  input,
                  output: out,
                  status,
                  persisted: prev?.persisted ?? false,
                };
                activeTurn.tools.set(u.toolCallId, entry);
                // Persist ALL completed/failed/cancelled tools immediately in exact completion order;
                // late conflicts/external updates emit append-only `toolCallProvenance` records.
                if (!entry.persisted && (status === 'completed' || status === 'failed' || status === 'cancelled')) {
                  entry.persisted = true;
                  persistUserIfNeeded();
                  const persistMcpServer = isNowConflicted
                    ? 'external:conflicted'
                    : (mcpServer ??
                      activeTurn.tracker.externalServerOf(entry.id) ??
                      (!entry.hostTool &&
                      (Object.prototype.hasOwnProperty.call(entry.input, 'ServerName') || Object.prototype.hasOwnProperty.call(entry.input, 'ToolName'))
                        ? 'external:unverified'
                        : undefined));
                  appendItem({
                    type: 'toolCall',
                    id: `${activeTurn.uuid}:${entry.id}`,
                    name: entry.name,
                    ...(entry.title ? { title: entry.title } : {}),
                    ...(persistMcpServer ? { mcpServer: persistMcpServer } : entry.hostTool ? { hostTool: entry.hostTool } : {}),
                    input: entry.input,
                    output: entry.output,
                    failed: status === 'failed' || status === 'cancelled',
                  });
                }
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
        io.log({ dir: 'out', msg: scrubMsgToken(msg) });
      }
    }),
  );

  child.stdout.on('end', () => {
    // Mark transport terminal BEFORE rejecting pending RPCs so no rejection handler can pumpQueue().
    flushAllChunkHoldbacks();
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
  io.log({ dir: 'in', by: 'runner', msg: { type: 'acp_init', permissionMode: requestedMode, ...(o.review ? { review: true } : {}) } });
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
          ...(o.review ? { review: true } : {}),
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
      if (entry) outstandingRawKeys.delete(entry.rawKey);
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
                  const entryTcId = typeof entry.params?.toolCall?.toolCallId === 'string' ? entry.params.toolCall.toolCallId : undefined;
                  if (entryTcId && activeTurn?.tracker.isConflicted(entryTcId)) continue;
                  if (isGuardedPermission(entry.params, launch.cwd, o.guardedPaths, o.guardedFiles)) continue;
                  const cls = classifyAcpPermission(entry.params);
                  if (cls.kind !== 'executable_permission' || !cls.allowOnceOptionId) continue;
                  waiting.delete(key);
                  outstandingRawKeys.delete(entry.rawKey);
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
      if (entry.bridgeReqId) activeBridgeReqIds.delete(entry.bridgeReqId);
      clearTimeout(entry.timer);
      if (!entry.sock.destroyed) {
        const images = sanitizeToolAnswerImages(answer?.images);
        entry.sock.end(
          JSON.stringify({
            text: String(answer?.text ?? ''),
            error: answer?.error === true,
            ...(images.length ? { images } : {}),
          }) + '\n',
        );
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
