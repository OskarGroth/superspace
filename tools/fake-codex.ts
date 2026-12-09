#!/usr/bin/env node
// A stand-in for the installed `codex` binary used by tests and demo runs.
// Speaks `codex login status`, `codex --version`, and `codex app-server --stdio` JSON-RPC 2.0.
//
// Scripted triggers inside a user message:
// - "needs permission"     -> sends item/commandExecution/requestApproval (with numeric id 0 on first prompt!)
// - "ask secret"           -> sends item/tool/requestUserInput with an isSecret question
// - "elicit something"     -> sends mcpServer/elicitation/request (runner auto-declines)
// - "something slow"       -> streams deltas until turn/interrupt arrives
// - "usage limit"          -> fails the turn with a rate/usage limit error
// - "crash now"            -> exits with code 3 before echoing the user message
// - "call superspace.<tool> {json}" -> sends item/tool/call (dynamicTools) and echoes tool results

import { appendFileSync } from 'node:fs';
import { randomUUID } from 'node:crypto';
import { createInterface } from 'node:readline';

const argv = process.argv.slice(2);

if (argv[0] === '--version') {
  console.log('codex-cli 0.172.0-fake');
  process.exit(0);
}

if (argv[0] === 'login' && argv[1] === 'status') {
  if (process.env.FAKE_CODEX_AUTH === 'logged-out') {
    console.log('Not logged in');
    process.exit(1);
  }
  if (process.env.FAKE_CODEX_AUTH === 'api-key') {
    console.log('Logged in using API key');
    process.exit(0);
  }
  console.log('Logged in using ChatGPT');
  process.exit(0);
}

if (argv[0] !== 'app-server') {
  console.error(`fake-codex: unexpected args ${argv.join(' ')}`);
  process.exit(2);
}

if (process.env.FAKE_CODEX_RECORD) {
  appendFileSync(
    process.env.FAKE_CODEX_RECORD,
    JSON.stringify({ argv, envKeys: Object.keys(process.env).sort() }) + '\n',
  );
}

const send = (msg: Record<string, unknown>) => process.stdout.write(JSON.stringify(msg) + '\n');
let nextServerReqId = 0; // Starts at 0 intentionally to exercise falsy numeric RequestId handling!
const pendingServerReqs = new Map<string, (res: any) => void>();

let threadId = `codex-thread-${randomUUID().slice(0, 8)}`;
let currentModel = 'gpt-6-astra';
let registeredTools: string[] = [];
let slowTimer: NodeJS.Timeout | undefined;
let slowTurnId: string | undefined;

function serverRequest(method: string, params: Record<string, unknown>): Promise<any> {
  const id = nextServerReqId++;
  return new Promise((resolve) => {
    pendingServerReqs.set(String(id), resolve);
    send({ jsonrpc: '2.0', id, method, params });
  });
}

async function runTurn(turnId: string, params: any): Promise<void> {
  const input = Array.isArray(params.input) ? params.input : [];
  const text = input
    .filter((i: any) => i?.type === 'text' && typeof i.text === 'string')
    .map((i: any) => i.text)
    .join('\n');
  const clientId = typeof params.clientUserMessageId === 'string' ? params.clientUserMessageId : null;

  if (text.includes('crash now')) {
    process.stderr.write('simulated codex crash\n');
    process.exit(3);
  }

  send({ jsonrpc: '2.0', method: 'turn/started', params: { threadId, turn: { id: turnId, status: 'inProgress', items: [], error: null } } });

  const userItem = { type: 'userMessage', id: `u-${randomUUID().slice(0, 6)}`, clientId, content: input };
  send({ jsonrpc: '2.0', method: 'item/started', params: { threadId, turnId, item: userItem } });
  send({ jsonrpc: '2.0', method: 'item/completed', params: { threadId, turnId, item: userItem, completedAtMs: Date.now() } });

  if (text.includes('something slow')) {
    slowTurnId = turnId;
    const itemId = `a-${randomUUID().slice(0, 6)}`;
    let ticks = 0;
    slowTimer = setInterval(() => {
      ticks++;
      send({ jsonrpc: '2.0', method: 'item/agentMessage/delta', params: { threadId, turnId, itemId, delta: `chunk-${ticks} ` } });
      if (ticks >= 40) {
        clearInterval(slowTimer);
        slowTimer = undefined;
        slowTurnId = undefined;
        const msgItem = { type: 'agentMessage', id: itemId, text: 'Slow turn finished.', phase: null, moderation: null, memoryCitation: null, delivery: null, questions: null };
        send({ jsonrpc: '2.0', method: 'item/completed', params: { threadId, turnId, item: msgItem, completedAtMs: Date.now() } });
        send({ jsonrpc: '2.0', method: 'turn/completed', params: { threadId, turn: { id: turnId, status: 'completed', items: [], error: null } } });
      }
    }, 30);
    return;
  }

  if (text.includes('usage limit')) {
    send({
      jsonrpc: '2.0',
      method: 'turn/completed',
      params: { threadId, turn: { id: turnId, status: 'failed', items: [], error: { message: 'ChatGPT usage limit reached' } } },
    });
    return;
  }

  const replyParts: string[] = [];

  if (text.includes('elicit something')) {
    const res = await serverRequest('mcpServer/elicitation/request', { serverName: 'test', message: 'enter token' });
    replyParts.push(`Elicitation answered: ${res?.result?.action ?? 'error'}.`);
  }

  if (text.includes('needs permission')) {
    const res = await serverRequest('item/commandExecution/requestApproval', {
      threadId,
      turnId,
      itemId: `cmd-${randomUUID().slice(0, 6)}`,
      command: 'ls -la',
      cwd: process.cwd(),
      reason: 'Inspect workspace files',
    });
    replyParts.push(`Permission decision: ${res?.result?.decision ?? 'unknown'}.`);
  }

  if (text.includes('ask secret')) {
    const res = await serverRequest('item/tool/requestUserInput', {
      threadId,
      turnId,
      itemId: `q-${randomUUID().slice(0, 6)}`,
      isBlocking: true,
      autoResolutionMs: null,
      questions: [
        { id: 'q_token', header: 'Secret', question: 'Paste temporary code', isOther: true, isSecret: true, options: null },
      ],
    });
    const got = res?.result?.answers?.q_token?.answers?.[0] ?? '';
    replyParts.push(`Secret received length: ${got.length}.`);
  }

  // Scripted dynamic tool calls: `call superspace.<tool> {json}`
  const callLines = text.split('\n').filter((l: string) => l.trim().startsWith('call superspace.'));
  for (const line of callLines) {
    const m = line.trim().match(/^call superspace\.(\w+)\s*(\{.*\})?$/);
    if (!m) continue;
    const tool = m[1];
    const args = m[2] ? JSON.parse(m[2]) : {};
    const callId = `dyn-${randomUUID().slice(0, 6)}`;
    const res = await serverRequest('item/tool/call', { threadId, turnId, callId, namespace: null, tool, arguments: args });
    const outText = res?.result?.contentItems?.[0]?.text ?? '';
    const item = { type: 'dynamicToolCall', id: callId, tool, arguments: args, contentItems: res?.result?.contentItems ?? [], success: res?.result?.success === true };
    send({ jsonrpc: '2.0', method: 'item/completed', params: { threadId, turnId, item, completedAtMs: Date.now() } });
    replyParts.push(`Tool ${tool}: ${outText}`);
  }

  if (!replyParts.length) {
    replyParts.push(`Hello from fake Codex (${registeredTools.length} tools). You said: ${text}`);
  }

  const finalText = replyParts.join('\n');
  const itemId = `a-${randomUUID().slice(0, 6)}`;
  send({ jsonrpc: '2.0', method: 'turn/plan/updated', params: { threadId, turnId, explanation: null, plan: [{ step: 'Respond cleanly', status: 'completed' }] } });
  send({ jsonrpc: '2.0', method: 'item/agentMessage/delta', params: { threadId, turnId, itemId, delta: finalText } });
  const msgItem = { type: 'agentMessage', id: itemId, text: finalText, phase: null, moderation: null, memoryCitation: null, delivery: null, questions: null };
  send({ jsonrpc: '2.0', method: 'item/completed', params: { threadId, turnId, item: msgItem, completedAtMs: Date.now() } });
  send({ jsonrpc: '2.0', method: 'turn/completed', params: { threadId, turn: { id: turnId, status: 'completed', items: [], error: null } } });
}

const rl = createInterface({ input: process.stdin });
rl.on('line', (line) => {
  if (!line.trim()) return;
  let msg: any;
  try {
    msg = JSON.parse(line);
  } catch {
    return;
  }
  const hasId = msg.id !== undefined && msg.id !== null;
  const hasMethod = typeof msg.method === 'string';

  // Response to one of our server requests.
  if (hasId && !hasMethod) {
    const key = String(msg.id);
    const resolve = pendingServerReqs.get(key);
    if (resolve) {
      pendingServerReqs.delete(key);
      resolve(msg);
    }
    return;
  }

  if (!hasMethod) return;

  if (msg.method === 'initialize') {
    if (process.env.FAKE_CODEX_RECORD) {
      appendFileSync(process.env.FAKE_CODEX_RECORD, JSON.stringify({ method: 'initialize', params: msg.params }) + '\n');
    }
    return send({ jsonrpc: '2.0', id: msg.id, result: { userAgent: 'fake-codex/0.172.0' } });
  }

  if (msg.method === 'initialized') return;

  if (msg.method === 'account/read') {
    const type = process.env.FAKE_CODEX_ACCOUNT ?? 'chatgpt';
    const account = type === 'none' ? null : { type };
    return send({ jsonrpc: '2.0', id: msg.id, result: { account, requiresOpenaiAuth: true } });
  }

  if (msg.method === 'model/list') {
    return send({
      jsonrpc: '2.0',
      id: msg.id,
      result: {
        data: [
          { id: 'gpt-6-astra', displayName: 'GPT-6 Astra', description: 'Reasoning model' },
          { id: 'gpt-5-codex', displayName: 'GPT-5 Codex', description: 'Coding model' },
        ],
      },
    });
  }

  if (msg.method === 'thread/start' || msg.method === 'thread/resume') {
    if (msg.method === 'thread/resume' && typeof msg.params?.threadId === 'string') threadId = msg.params.threadId;
    if (typeof msg.params?.model === 'string') currentModel = msg.params.model;
    registeredTools = Array.isArray(msg.params?.dynamicTools) ? msg.params.dynamicTools.map((t: any) => t.name) : [];
    if (process.env.FAKE_CODEX_RECORD) {
      appendFileSync(process.env.FAKE_CODEX_RECORD, JSON.stringify({ method: msg.method, params: msg.params }) + '\n');
    }
    const provider = process.env.FAKE_CODEX_PROVIDER ?? 'openai';
    send({
      jsonrpc: '2.0',
      id: msg.id,
      result: { thread: { id: threadId, cwd: msg.params?.cwd ?? process.cwd() }, model: currentModel, modelProvider: provider, cwd: msg.params?.cwd ?? process.cwd() },
    });
    send({ jsonrpc: '2.0', method: 'thread/started', params: { thread: { id: threadId, cwd: msg.params?.cwd ?? process.cwd() } } });
    return;
  }

  if (msg.method === 'turn/start') {
    const turnId = `turn-${randomUUID().slice(0, 8)}`;
    send({ jsonrpc: '2.0', id: msg.id, result: { turn: { id: turnId, status: 'inProgress', items: [], error: null } } });
    void runTurn(turnId, msg.params ?? {});
    return;
  }

  if (msg.method === 'turn/interrupt') {
    if (slowTimer) {
      clearInterval(slowTimer);
      slowTimer = undefined;
      const tid = slowTurnId ?? msg.params?.turnId ?? 'unknown';
      slowTurnId = undefined;
      send({ jsonrpc: '2.0', method: 'turn/completed', params: { threadId, turn: { id: tid, status: 'interrupted', items: [], error: null } } });
    }
    return send({ jsonrpc: '2.0', id: msg.id, result: {} });
  }

  if (hasId) {
    send({ jsonrpc: '2.0', id: msg.id, error: { code: -32601, message: `Unknown method ${msg.method}` } });
  }
});
rl.on('close', () => process.exit(0));
