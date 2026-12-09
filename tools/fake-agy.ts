#!/usr/bin/env -S node
// Fake Antigravity (`agy`) CLI implementing the official `agy acp --stdio` protocol for
// deterministic tests without touching Google auth or consuming quota.
//
// Special prompt triggers:
// - `ASK_PERM`: emits `session/request_permission` (normal tool approval) before completing.
// - `ASK_GUARDED <path>`: emits `session/request_permission` touching `<path>` (expects auto-deny).
// - `ASK_QUESTION`: emits `session/request_permission` with `interaction_q1` options.
// - `MCP_CALL <tool> <jsonArgs>`: spawns the `mcpServers[0]` stdio bridge from `session/new` and calls `<tool>`.
// - `SLOW_CANCEL`: streams partial text, waits for `session/cancel`, then resolves with `stopReason: "cancelled"`.
// - `UPDATE_STEPS`: emits an `update_steps` tool_call checklist update.
// - `FAIL_TURN`: rejects `session/prompt` with a JSON-RPC error.

import { spawn, type ChildProcessByStdio } from 'node:child_process';
import { writeFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
import type { Readable, Writable } from 'node:stream';

const args = process.argv.slice(2);

if (args[0] === '--version') {
  process.stdout.write('1.5.23-fake\n');
  process.exit(0);
}

if (args[0] === 'usage') {
  if (process.env.FAKE_AGY_AUTH === 'fail') {
    process.stderr.write('Error: Please sign in to view account usage.\n');
    process.exit(1);
  }
  process.stdout.write('Gemini Models\tWeekly Limit Remaining\t100%\t2099-01-01T00:00:00Z\n');
  process.exit(0);
}

if (args[0] !== 'acp') {
  process.stderr.write(`fake-agy: unexpected args: ${args.join(' ')}\n`);
  process.exit(2);
}

const send = (msg: Record<string, unknown>) => process.stdout.write(JSON.stringify(msg) + '\n');
let nextServerReqId = 1;
const serverPending = new Map<string, (res: any) => void>();

let sessionId = 'acp-sess-1';
let currentMode = 'default';
let currentModel = 'gemini-4-neon';
let currentThought = 'high';
let mcpConfig: { name: string; command: string; args?: string[]; env?: { name: string; value: string }[] } | undefined;
let activeCancel: (() => void) | undefined;

function askClient(method: string, params: Record<string, unknown>): Promise<any> {
  const id = String(nextServerReqId++);
  return new Promise((resolve) => {
    serverPending.set(id, resolve);
    send({ jsonrpc: '2.0', id, method, params });
  });
}

function callMcpBridge(tool: string, toolArgs: Record<string, unknown>): Promise<{ text: string; isError: boolean }> {
  return new Promise((resolve) => {
    if (!mcpConfig) return resolve({ text: 'No MCP bridge configured', isError: true });
    const env: NodeJS.ProcessEnv = { ...process.env };
    for (const kv of mcpConfig.env ?? []) env[kv.name] = kv.value;
    const child: ChildProcessByStdio<Writable, Readable, Readable> = spawn(mcpConfig.command, mcpConfig.args ?? [], {
      stdio: ['pipe', 'pipe', 'pipe'],
      env,
    });
    const rl = createInterface({ input: child.stdout });
    let resolved = false;
    const finish = (res: { text: string; isError: boolean }) => {
      if (resolved) return;
      resolved = true;
      rl.close();
      child.kill();
      resolve(res);
    };
    rl.on('line', (line) => {
      if (!line.trim()) return;
      const msg = JSON.parse(line);
      if (msg.id === 1) {
        child.stdin.write(JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized', params: {} }) + '\n');
        child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/list', params: {} }) + '\n');
      } else if (msg.id === 2) {
        child.stdin.write(
          JSON.stringify({ jsonrpc: '2.0', id: 3, method: 'tools/call', params: { name: tool, arguments: { ...toolArgs, toolSummary: 'fake summary' } } }) + '\n',
        );
      } else if (msg.id === 3) {
        const text = msg.result?.content?.[0]?.text ?? JSON.stringify(msg.result ?? msg.error);
        finish({ text, isError: msg.result?.isError === true || !!msg.error });
      }
    });
    child.on('error', (err) => finish({ text: err.message, isError: true }));
    child.stdin.write(
      JSON.stringify({
        jsonrpc: '2.0',
        id: 1,
        method: 'initialize',
        params: { protocolVersion: '2024-11-05', capabilities: {}, clientInfo: { name: 'fake-agy', version: '1.0' } },
      }) + '\n',
    );
  });
}

function configOptions() {
  return [
    {
      id: 'model',
      name: 'Model',
      category: 'model',
      type: 'select',
      currentValue: currentModel,
      options: [
        { value: 'gemini-4-neon', name: 'Gemini 4 Neon' },
        { value: 'gemini-4-hydrogen', name: 'Gemini 4 Hydrogen' },
      ],
    },
    {
      id: 'thought_level',
      name: 'Thinking',
      category: 'thought_level',
      type: 'select',
      currentValue: currentThought,
      options: [
        { value: 'low', name: 'Low' },
        { value: 'medium', name: 'Medium' },
        { value: 'high', name: 'High' },
        { value: 'xhigh', name: 'Extra' },
      ],
    },
    {
      id: 'mode',
      name: 'Mode',
      category: 'mode',
      type: 'select',
      currentValue: currentMode,
      options: [
        { value: 'default', name: 'Default' },
        { value: 'accept-edits', name: 'Accept edits' },
        { value: 'auto', name: 'Auto' },
        { value: 'plan', name: 'Plan' },
      ],
    },
  ];
}

const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', (line) => {
  if (!line.trim()) return;
  let msg: any;
  try {
    msg = JSON.parse(line);
  } catch {
    return;
  }

  // Response to our server-initiated request (e.g. session/request_permission).
  if (msg.id !== undefined && msg.id !== null && !msg.method) {
    const key = String(msg.id);
    const resolve = serverPending.get(key);
    serverPending.delete(key);
    if (resolve) resolve(msg.result);
    return;
  }

  // Notifications from client.
  if (msg.method === 'session/cancel') {
    activeCancel?.();
    return;
  }
  if (msg.method === 'session/close') {
    const marker = process.env.FAKE_AGY_PERM_ON_CLOSE;
    if (marker) {
      void askClient('session/request_permission', {
        sessionId,
        toolCall: { toolCallId: 'late-perm', name: 'bash', title: 'Late prompt during close' },
        options: [{ optionId: 'allow', name: 'Allow', kind: 'allow_once' }],
      }).then((res) => {
        const outcome = res?.outcome?.outcome ?? 'missing';
        writeFileSync(marker, outcome);
        if (msg.id !== undefined && msg.id !== null) send({ jsonrpc: '2.0', id: msg.id, result: {} });
      });
      return;
    }
    if (msg.id !== undefined && msg.id !== null) send({ jsonrpc: '2.0', id: msg.id, result: {} });
    return;
  }

  const { id, method, params } = msg;

  if (method === 'initialize') {
    return send({
      jsonrpc: '2.0',
      id,
      result: {
        protocolVersion: 1,
        agentInfo: { name: 'Fake Antigravity ACP Server', version: '1.5.23-fake' },
        agentCapabilities: {
          loadSession: true,
          promptCapabilities: { image: true, audio: false, embeddedContext: true },
          sessionCapabilities: { resume: {}, close: {}, load: {} },
          _meta: { antigravity: { tier: true, systemPrompt: { append: true } } },
        },
        authMethods: [{ id: 'oauth-personal', name: 'Log in with Google' }],
      },
    });
  }

  if (method === 'authenticate') {
    if (process.env.FAKE_AGY_RPC_AUTH === 'fail' || params?.methodId !== 'oauth-personal') {
      return send({ jsonrpc: '2.0', id, error: { code: -32001, message: 'Authentication required' } });
    }
    return send({
      jsonrpc: '2.0',
      id,
      result: { _meta: { antigravity: { tier: { name: 'Google AI Ultra', id: 'g1-ultra-tier' } } } },
    });
  }

  if (method === 'session/new' || method === 'session/resume') {
    if (method === 'session/resume' && typeof params?.sessionId === 'string') sessionId = params.sessionId;
    else sessionId = `acp-${Date.now()}`;
    mcpConfig = Array.isArray(params?.mcpServers) ? params.mcpServers[0] : undefined;
    // Simulate a resumed session initially reporting `auto` AND emitting an early
    // current_mode_update('auto') before responding, so we prove Superspace enforces `default`.
    currentMode = method === 'session/resume' ? 'auto' : 'default';
    if (method === 'session/resume') {
      send({
        jsonrpc: '2.0',
        method: 'session/update',
        params: { sessionId, update: { sessionUpdate: 'current_mode_update', currentModeId: 'auto' } },
      });
    }
    send({
      jsonrpc: '2.0',
      id,
      result: {
        sessionId,
        modes: { currentModeId: currentMode, availableModes: configOptions()[2].options },
        configOptions: configOptions(),
      },
    });
    send({
      jsonrpc: '2.0',
      method: 'session/update',
      params: {
        sessionId,
        update: {
          sessionUpdate: 'available_commands_update',
          availableCommands: [{ name: 'plan', description: 'Plan before executing' }],
        },
      },
    });
    return;
  }

  if (method === 'session/set_mode') {
    const modeId = params?.modeId;
    if (!['default', 'accept-edits', 'auto', 'plan'].includes(modeId)) {
      return send({ jsonrpc: '2.0', id, error: { code: -32602, message: `Unknown mode: ${modeId}` } });
    }
    currentMode = modeId;
    send({
      jsonrpc: '2.0',
      method: 'session/update',
      params: { sessionId, update: { sessionUpdate: 'current_mode_update', currentModeId: currentMode } },
    });
    return send({ jsonrpc: '2.0', id, result: {} });
  }

  if (method === 'session/set_config_option') {
    if (params?.configId === 'model') currentModel = String(params.value);
    else if (params?.configId === 'thought_level') currentThought = String(params.value);
    send({
      jsonrpc: '2.0',
      method: 'session/update',
      params: { sessionId, update: { sessionUpdate: 'config_option_update', configOptions: configOptions() } },
    });
    return send({ jsonrpc: '2.0', id, result: { configOptions: configOptions() } });
  }

  if (method === 'session/prompt') {
    const blocks = Array.isArray(params?.prompt) ? params.prompt : [];
    const text = blocks.filter((b: any) => b?.type === 'text').map((b: any) => b.text).join('\n');

    void (async () => {
      if (text.includes('FAIL_TURN')) {
        return send({ jsonrpc: '2.0', id, error: { code: -32000, message: 'Simulated backend failure' } });
      }

      if (text.includes('UPDATE_STEPS')) {
        send({
          jsonrpc: '2.0',
          method: 'session/update',
          params: {
            sessionId,
            update: {
              sessionUpdate: 'tool_call',
              toolCallId: 'steps-1',
              name: 'update_steps',
              status: 'completed',
              rawInput: {
                steps: [
                  { title: 'Inspect files', status: 'done' },
                  { title: 'Write fix', status: 'in_progress' },
                ],
              },
            },
          },
        });
      }

      if (text.includes('ASK_PERM_CANCEL')) {
        // Wait for the client to cancel the permission prompt BEFORE resolving session/prompt!
        const res = await askClient('session/request_permission', {
          sessionId,
          toolCall: {
            toolCallId: 'call-perm-cancel',
            name: 'run_command',
            kind: 'execute',
            title: 'Run blocked command',
            rawInput: { CommandLine: 'sleep 99' },
          },
          options: [
            { optionId: 'allow', name: 'Allow', kind: 'allow_once' },
            { optionId: 'deny', name: 'Deny', kind: 'reject_once' },
          ],
        });
        const cancelled = res?.outcome?.outcome === 'cancelled';
        return send({ jsonrpc: '2.0', id, result: { stopReason: cancelled ? 'cancelled' : 'end_turn' } });
      }

      if (text.includes('ASK_PERM')) {
        const res = await askClient('session/request_permission', {
          sessionId,
          toolCall: {
            toolCallId: 'call-perm-1',
            name: 'run_command',
            kind: 'execute',
            title: 'Run npm test',
            rawInput: { CommandLine: 'npm test' },
          },
          options: [
            { optionId: 'allow', name: 'Allow', kind: 'allow_once' },
            { optionId: 'allow_always', name: 'Allow always', kind: 'allow_always' },
            { optionId: 'deny', name: 'Deny', kind: 'reject_once' },
          ],
        });
        const decision = res?.outcome?.optionId ?? res?.outcome?.outcome ?? 'unknown';
        send({
          jsonrpc: '2.0',
          method: 'session/update',
          params: { sessionId, update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: `perm=${decision} mode=${currentMode}` } } },
        });
        return send({ jsonrpc: '2.0', id, result: { stopReason: 'end_turn' } });
      }

      if (text.includes('ASK_GUARDED ')) {
        const target = text.split('ASK_GUARDED ')[1].trim().split(/\s+/)[0];
        const res = await askClient('session/request_permission', {
          sessionId,
          toolCall: {
            toolCallId: 'call-guard-1',
            name: 'read_file',
            kind: 'read',
            title: `Read ${target}`,
            locations: [{ path: target }],
            rawInput: { Path: target },
          },
          options: [
            { optionId: 'allow', name: 'Allow', kind: 'allow_once' },
            { optionId: 'deny', name: 'Deny', kind: 'reject_once' },
          ],
        });
        const decision = res?.outcome?.optionId ?? res?.outcome?.outcome ?? 'unknown';
        send({
          jsonrpc: '2.0',
          method: 'session/update',
          params: { sessionId, update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: `guarded=${decision}` } } },
        });
        return send({ jsonrpc: '2.0', id, result: { stopReason: 'end_turn' } });
      }

      if (text.includes('ASK_QUESTION')) {
        const res = await askClient('session/request_permission', {
          sessionId,
          toolCall: {
            toolCallId: 'interaction_q1',
            title: 'Pick a color',
            status: 'pending',
          },
          options: [
            { optionId: 'opt_blue', name: 'Blue', kind: 'allow_once' },
            { optionId: 'opt_green', name: 'Green', kind: 'allow_once' },
          ],
        });
        const picked = res?.outcome?.optionId ?? 'none';
        send({
          jsonrpc: '2.0',
          method: 'session/update',
          params: { sessionId, update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: `picked=${picked}` } } },
        });
        return send({ jsonrpc: '2.0', id, result: { stopReason: 'end_turn' } });
      }

      if (text.includes('MCP_CALL ')) {
        const rest = text.split('MCP_CALL ')[1].trim();
        const space = rest.indexOf(' ');
        const toolName = space < 0 ? rest : rest.slice(0, space);
        const toolArgs = space < 0 ? {} : JSON.parse(rest.slice(space + 1));
        const res = await callMcpBridge(toolName, toolArgs);
        send({
          jsonrpc: '2.0',
          method: 'session/update',
          params: {
            sessionId,
            update: {
              sessionUpdate: 'tool_call',
              toolCallId: 'mcp-1',
              name: toolName,
              status: res.isError ? 'failed' : 'completed',
              rawInput: toolArgs,
              rawOutput: res.text,
            },
          },
        });
        send({
          jsonrpc: '2.0',
          method: 'session/update',
          params: { sessionId, update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: `mcp(${toolName})=${res.text}` } } },
        });
        return send({ jsonrpc: '2.0', id, result: { stopReason: 'end_turn' } });
      }

      if (text.includes('SLOW_CANCEL')) {
        send({
          jsonrpc: '2.0',
          method: 'session/update',
          params: { sessionId, update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'partial-before-cancel' } } },
        });
        await new Promise<void>((resolve) => {
          activeCancel = resolve;
        });
        activeCancel = undefined;
        return send({ jsonrpc: '2.0', id, result: { stopReason: 'cancelled' } });
      }

      send({
        jsonrpc: '2.0',
        method: 'session/update',
        params: { sessionId, update: { sessionUpdate: 'agent_thought_chunk', content: { type: 'text', text: 'thinking...' } } },
      });
      send({
        jsonrpc: '2.0',
        method: 'session/update',
        params: {
          sessionId,
          update: {
            sessionUpdate: 'agent_message_chunk',
            content: { type: 'text', text: `agy(${currentMode}/${currentModel}/${currentThought}): ${text}` },
          },
        },
      });
      send({ jsonrpc: '2.0', id, result: { stopReason: 'end_turn' } });
    })();
    return;
  }

  send({ jsonrpc: '2.0', id, error: { code: -32601, message: `Unknown method: ${method}` } });
});
