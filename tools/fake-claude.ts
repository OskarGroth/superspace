#!/usr/bin/env node
// A stand-in for `claude` that speaks the same stream-json protocol, for tests and demos; the
// Agent SDK starts it in the runner exactly as it starts the real one. It never calls any API:
// replies are canned. Messages containing
// "permission" ask to run a command; "question" asks a multiple-choice question;
// "slow" streams a long reply (to interrupt); "cancel" asks then cancels the ask;
// "plan" asks to approve a plan (ExitPlanMode); "elicit" asks as an MCP server would;
// `call superspace.<tool> {json}` calls one of the host's in-process MCP tools (as Claude Code
// does, over the SDK's mcp_message control requests), asking first unless --allowedTools allows
// it; anything else streams a short reply. Messages and notices from other Superspace sessions
// (shared/envelope.ts) are read for their messages' words only, so a notice never sets anything off. Like Claude Code, it echoes a message it reads only with
// --replay-user-messages and asks before using a tool only with --permission-prompt-tool stdio
// (otherwise it is denied). It honours --permission-mode, --model and --worktree, and the
// matching control requests (FAKE_NO_AUTO refuses Auto). With FAKE_RECORD set it appends what
// it was started with (arguments, the names in its environment, the initialize request) there. It writes a transcript like Claude Code does
// under $CLAUDE_CONFIG_DIR (a profile) or $SUPERSPACE_CLAUDE_DIR /projects when set, and a
// fork starts from the original's transcript.

import { appendFileSync, existsSync, mkdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { Conversation, jsonl, slugOf, type Rec } from './fixtures.ts';
import { unwrap } from '../shared/envelope.ts';

const args = process.argv.slice(2);
// A profile (CLAUDE_CONFIG_DIR) holding a "fake-logged-out" file isn't logged in.
const configDir = process.env.CLAUDE_CONFIG_DIR;
if (args[0] === '--version') {
  console.log('0.0.0-fake (Claude Code)');
  process.exit(0);
}
if (args[0] === 'auth' && args[1] === 'status') {
  const loggedIn = !(configDir && existsSync(join(configDir, 'fake-logged-out')));
  console.log(JSON.stringify(loggedIn ? { loggedIn, authMethod: process.env.FAKE_AUTH_METHOD ?? 'claude.ai', apiProvider: 'firstParty' } : { loggedIn }));
  process.exit(0);
}

// `--name value` or `--name=value`, as the SDK writes them.
const flag = (name: string) => {
  const i = args.indexOf(name);
  if (i >= 0) return args[i + 1];
  return args.find((a) => a.startsWith(`${name}=`))?.slice(name.length + 1);
};
const replay = args.includes('--replay-user-messages');
const allowedTools = new Set((flag('--allowedTools') ?? '').split(',').filter(Boolean));
const asks = flag('--permission-prompt-tool') === 'stdio';
const recordStart = (init: unknown) => {
  if (process.env.FAKE_RECORD) appendFileSync(process.env.FAKE_RECORD, JSON.stringify({ args, env: Object.keys(process.env).sort(), init, bin: process.argv[1] }) + '\n');
};
const sessionId = flag('--session-id') ?? flag('--resume') ?? randomUUID();
if (args.includes('--worktree')) {
  // Like Claude Code: a new worktree under the project's .claude/worktrees, and work there.
  const dir = join(process.cwd(), '.claude', 'worktrees', `fake-${sessionId.slice(0, 6)}`);
  mkdirSync(dir, { recursive: true });
  process.chdir(dir);
}
const cwd = process.cwd();
let mode = flag('--permission-mode') ?? 'default';
let model = flag('--model') ?? 'fake-model';
const conv = new Conversation(sessionId, cwd, Date.now());
// Like Claude Code, a profile's transcripts go to its own folder.
const claudeHome = configDir ?? process.env.SUPERSPACE_CLAUDE_DIR;
const transcriptDir = claudeHome ? join(claudeHome, 'projects', slugOf(cwd)) : undefined;
const record = (...recs: Rec[]) => {
  if (!transcriptDir) return;
  mkdirSync(transcriptDir, { recursive: true });
  appendFileSync(join(transcriptDir, `${sessionId}.jsonl`), jsonl(recs));
};
// A fork starts with the original's conversation (resumed by id, or by its transcript's path).
const resumed = flag('--resume');
if (args.includes('--fork-session') && resumed && transcriptDir) {
  const from = resumed.startsWith('/') ? resumed : join(transcriptDir, `${resumed}.jsonl`);
  if (existsSync(from)) {
    mkdirSync(transcriptDir, { recursive: true });
    const history = readFileSync(from, 'utf8').split('\n').filter(Boolean).map((l) => ({ ...JSON.parse(l), sessionId }));
    appendFileSync(join(transcriptDir, `${sessionId}.jsonl`), jsonl(history));
    // Like Claude Code, the copy carries on from where the history ends.
    conv.last = history.findLast((r) => typeof r.uuid === 'string' && (r.type === 'user' || r.type === 'assistant'))?.uuid ?? null;
  }
}

const out = (m: unknown) => process.stdout.write(JSON.stringify(m) + '\n');
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const DELAY = Number(process.env.FAKE_DELAY_MS ?? 25);

let interrupted = false;
const waiting = new Map<string, (response: any) => void>();

function ask(request: Record<string, unknown>): Promise<any> {
  // Nobody to ask: claude -p denies it.
  if (request.subtype === 'can_use_tool' && !asks) return Promise.resolve({ behavior: 'deny', message: 'Permission prompts are not available' });
  const id = randomUUID();
  out({ type: 'control_request', request_id: id, request });
  if (process.env.FAKE_DUPLICATE_ASKS) out({ type: 'control_request', request_id: id, request });
  return new Promise((resolve) => waiting.set(id, resolve));
}

let mcpStarted: Promise<unknown> | undefined;
let mcpId = 0;
/** The tool call in progress, so an interrupt can cancel it as Claude Code does. */
let mcpCall: { server: string; id: number; cancel: () => void } | undefined;
const mcp = (server: string, message: Record<string, unknown>) => ask({ subtype: 'mcp_message', server_name: server, message: { jsonrpc: '2.0', ...message } });

/** One call to an SDK MCP server's tool, the way Claude Code makes it; resolves to the tool's text. */
async function callTool(server: string, tool: string, input: Record<string, unknown>): Promise<{ text: string; isError: boolean }> {
  const name = `mcp__${server}__${tool}`;
  const use = conv.toolUse(name, input);
  record(use);
  out({ type: 'assistant', message: use.message, session_id: sessionId });
  let text: string;
  let isError = false;
  const asked = allowedTools.has(name) ? { behavior: 'allow' } : await ask({ subtype: 'can_use_tool', tool_name: name, input, tool_use_id: use.toolUseId });
  if (asked?.behavior !== 'allow') {
    text = String(asked?.message ?? 'Denied');
    isError = true;
  } else {
    mcpStarted ??= mcp(server, { id: ++mcpId, method: 'initialize', params: { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'fake-claude', version: '0' } } }).then(() => mcp(server, { method: 'notifications/initialized' }));
    await mcpStarted;
    const id = ++mcpId;
    const cancelled = new Promise<undefined>((resolve) => (mcpCall = { server, id, cancel: () => resolve(undefined) }));
    const r = await Promise.race([mcp(server, { id, method: 'tools/call', params: { name: tool, arguments: input } }), cancelled]);
    mcpCall = undefined;
    if (!r) return { text: 'Interrupted', isError: true };
    const result = r?.mcp_response?.result;
    text = Array.isArray(result?.content) ? result.content.map((c: any) => c?.text ?? '').join('\n') : String(r?.mcp_response?.error?.message ?? 'No result');
    isError = result?.isError === true || !result;
  }
  const res = conv.toolResult(use.toolUseId, text, { isError });
  record(res);
  out({ type: 'user', message: res.message, session_id: sessionId });
  return { text, isError };
}

async function streamText(text: string): Promise<boolean> {
  out({ type: 'stream_event', event: { type: 'message_start' }, session_id: sessionId });
  out({ type: 'stream_event', event: { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }, session_id: sessionId });
  for (const word of text.split(/(?<= )/)) {
    if (interrupted) return false;
    out({ type: 'stream_event', event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: word } }, session_id: sessionId });
    await sleep(DELAY);
  }
  const rec = conv.assistantText(text);
  record(rec);
  out({ type: 'assistant', message: rec.message, session_id: sessionId });
  return true;
}

function finish(subtype = 'success') {
  // Like Claude Code, a turn that didn't succeed lists why (the SDK reads `errors`).
  out({ type: 'result', subtype, is_error: subtype !== 'success', ...(subtype === 'success' ? {} : { errors: [] }), session_id: sessionId });
}

async function turn(text: string, content?: unknown[], uuid?: string) {
  interrupted = false;
  // "crash now": stop without reading this message (like a crash), saying why on stderr.
  if (text.includes('crash now')) {
    process.stderr.write('Error: something broke inside claude\n');
    process.exit(3);
  }
  const user = conv.user(text);
  // Attachments are kept in the transcript as sent, like Claude Code does.
  if (content) (user.message as { content: unknown }).content = content;
  record(user);
  if (replay) out({ type: 'user', message: user.message, session_id: sessionId, isReplay: true, ...(uuid ? { uuid } : {}) });
  // "hit the limit": the subscription's usage limit stops the turn.
  if (text.includes('hit the limit')) {
    out({ type: 'rate_limit_event', rate_limit_info: { status: 'rejected', resetsAt: 1893456000, rateLimitType: 'five_hour' }, session_id: sessionId });
    out({ type: 'result', subtype: 'success', is_error: true, result: 'Claude AI usage limit reached', session_id: sessionId });
    return;
  }
  // "api error": the API failed the turn, as Claude Code reports it.
  if (text.includes('api error')) {
    out({ type: 'result', subtype: 'success', is_error: true, result: 'API Error: 529 Overloaded', session_id: sessionId });
    return;
  }
  out({ type: 'system', subtype: 'status', status: 'requesting' });

  // From other Superspace sessions: only their messages' words count; notices are only taken in.
  const envelopes = unwrap(text);
  if (envelopes) {
    const said = envelopes.filter((e) => e.kind === 'message').map((e) => e.body).join('\n');
    if (!said) {
      await streamText(`Noted: ${envelopes.map((e) => `${e.title ?? e.from} ${e.event ?? 'notice'}`).join('; ')}.`);
      return finish();
    }
    text = said;
  }

  const calls = [...text.matchAll(/call (\w+)\.(\w+)( \{.*\})?/g)];
  if (calls.length) {
    const said: string[] = [];
    for (const c of calls) {
      const r = await callTool(c[1], c[2], c[3] ? JSON.parse(c[3]) : {});
      said.push(`${c[2]}${r.isError ? ' failed' : ''}: ${r.text}`);
      if (interrupted) return finish('error_during_execution');
    }
    await streamText(said.join('\n\n'));
    return finish();
  }

  if (text.includes('permission')) {
    const use = conv.toolUse('Bash', { command: 'touch fake.txt', description: 'Create fake.txt' });
    record(use);
    out({ type: 'assistant', message: use.message, session_id: sessionId });
    const permission_suggestions = [{ type: 'addRules', rules: [{ toolName: 'Bash', ruleContent: 'touch:*' }], behavior: 'allow', destination: 'localSettings' }];
    const r = await ask({ subtype: 'can_use_tool', tool_name: 'Bash', display_name: 'Bash', input: (use.message as any).content[0].input, description: 'Create fake.txt', permission_suggestions, tool_use_id: use.toolUseId });
    const allowed = r?.behavior === 'allow';
    if (allowed && r.updatedPermissions?.length) {
      const result = conv.toolResult(use.toolUseId, '');
      record(result);
      out({ type: 'user', message: result.message, session_id: sessionId });
      await streamText(`Created fake.txt, and will allow touch (${r.updatedPermissions[0].destination}).`);
      return finish();
    }
    const result = conv.toolResult(use.toolUseId, allowed ? '' : String(r?.message ?? 'Denied'), { isError: !allowed });
    record(result);
    out({ type: 'user', message: result.message, session_id: sessionId });
    await streamText(allowed ? 'Created fake.txt.' : 'Okay, I left it alone.');
  } else if (text.includes('question')) {
    const input = { questions: [{ question: 'Which color?', header: 'Color', multiSelect: false, options: [{ label: 'Red' }, { label: 'Blue', description: 'Calm' }] }] };
    const use = conv.toolUse('AskUserQuestion', input);
    record(use);
    out({ type: 'assistant', message: use.message, session_id: sessionId });
    const r = await ask({ subtype: 'can_use_tool', tool_name: 'AskUserQuestion', input, tool_use_id: use.toolUseId, requires_user_interaction: true });
    const answer = r?.updatedInput?.answers?.['Which color?'];
    const result = conv.toolResult(use.toolUseId, answer ? `Answered: ${answer}` : 'No answer', { isError: !answer });
    record(result);
    out({ type: 'user', message: result.message, session_id: sessionId });
    await streamText(answer ? `You picked ${answer}.` : 'No answer.');
  } else if (text.includes('plan')) {
    const input = { plan: '# Fake plan\n\n1. Create fake.txt\n2. Say done' };
    const use = conv.toolUse('ExitPlanMode', input);
    record(use);
    out({ type: 'assistant', message: use.message, session_id: sessionId });
    const r = await ask({ subtype: 'can_use_tool', tool_name: 'ExitPlanMode', display_name: 'ExitPlanMode', input, tool_use_id: use.toolUseId, requires_user_interaction: true });
    const approved = r?.behavior === 'allow';
    const setMode = r?.updatedPermissions?.find((u: any) => u.type === 'setMode');
    if (setMode) setPermissionMode(setMode.mode);
    const result = conv.toolResult(use.toolUseId, approved ? 'Approved' : String(r?.message ?? 'Rejected'), { isError: !approved });
    record(result);
    out({ type: 'user', message: result.message, session_id: sessionId });
    await streamText(approved ? `Plan approved; now in ${mode}.` : `Still planning: ${r?.message ?? ''}`);
  } else if (text.includes('tasks')) {
    const todos = [
      { content: 'Read the theme code', activeForm: 'Reading the theme code', status: 'completed' },
      { content: 'Add the dark palette', activeForm: 'Adding the dark palette', status: 'in_progress' },
      { content: 'Wire up the toggle', activeForm: 'Wiring up the toggle', status: 'pending' },
    ];
    const use = conv.toolUse('TodoWrite', { todos });
    record(use);
    out({ type: 'assistant', message: use.message, session_id: sessionId });
    const result = conv.toolResult(use.toolUseId, 'Todos have been modified successfully.');
    record(result);
    out({ type: 'user', message: result.message, session_id: sessionId });
    await streamText('Working through the list.');
  } else if (text.includes('elicit')) {
    const r = await ask({ subtype: 'elicitation', mcp_server_name: 'fake-mcp', message: 'Your name?', requested_schema: { type: 'object', properties: { name: { type: 'string' } } } });
    await streamText(`The elicitation was answered: ${r?.action ?? 'nothing'}.`);
  } else if (text.includes('cancel')) {
    const id = randomUUID();
    out({ type: 'control_request', request_id: id, request: { subtype: 'can_use_tool', tool_name: 'Bash', input: { command: 'true' } } });
    await sleep(200);
    out({ type: 'control_cancel_request', request_id: id });
    await streamText('Never mind.');
  } else if (text.includes('slow')) {
    if (!(await streamText('Once upon a time '.repeat(400)))) {
      const note = conv.user('[Request interrupted by user]');
      record(note);
      out({ type: 'user', message: note.message, session_id: sessionId });
      return finish('error_during_execution');
    }
  } else {
    await streamText(`Hello from the fake Claude. You said: ${text}`);
  }
  finish();
}

function setPermissionMode(m: string) {
  mode = m;
  out({ type: 'system', subtype: 'status', status: null, permissionMode: mode, session_id: sessionId });
}

let queue = Promise.resolve();
let buf = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', (chunk: string) => {
  buf += chunk;
  let nl: number;
  while ((nl = buf.indexOf('\n')) >= 0) {
    const line = buf.slice(0, nl);
    buf = buf.slice(nl + 1);
    let m: any;
    try {
      m = JSON.parse(line);
    } catch {
      continue;
    }
    if (m.type === 'control_request' && m.request?.subtype === 'initialize') {
      recordStart(m.request);
      const models = [
        { value: 'default', displayName: 'Default', description: 'The fake default' },
        { value: 'fake-opus', displayName: 'Fake Opus' },
      ];
      const commands = [
        { name: 'compact', description: 'Clear conversation history but keep a summary', argumentHint: '<optional instructions>' },
        { name: 'review', description: 'Review a pull request', argumentHint: '' },
      ];
      out({ type: 'control_response', response: { subtype: 'success', request_id: m.request_id, response: { account: { subscriptionType: 'Fake' }, models, commands, current_permission_mode: mode, capabilities: ['ui_surface_v1'], session_state: 'idle' } } });
      out({ type: 'system', subtype: 'init', session_id: sessionId, cwd, model, permissionMode: mode, apiKeySource: 'none', capabilities: ['interrupt_receipt_v1'] });
    } else if (m.type === 'control_request' && m.request?.subtype === 'set_permission_mode') {
      if (m.request.mode === 'auto' && process.env.FAKE_NO_AUTO) {
        out({ type: 'control_response', response: { subtype: 'error', request_id: m.request_id, error: 'Auto mode is not available' } });
      } else {
        out({ type: 'control_response', response: { subtype: 'success', request_id: m.request_id, response: { mode: m.request.mode } } });
        setPermissionMode(m.request.mode);
      }
    } else if (m.type === 'control_request' && (m.request?.subtype === 'set_model' || m.request?.subtype === 'apply_flag_settings')) {
      if (m.request.subtype === 'set_model') model = m.request.model ?? 'fake-model';
      out({ type: 'control_response', response: { subtype: 'success', request_id: m.request_id } });
    } else if (m.type === 'control_request' && m.request?.subtype === 'interrupt') {
      interrupted = true;
      // A tool call in progress is cancelled, as MCP does it.
      if (mcpCall) {
        void mcp(mcpCall.server, { method: 'notifications/cancelled', params: { requestId: mcpCall.id, reason: 'interrupted' } });
        mcpCall.cancel();
      }
      out({ type: 'control_response', response: { subtype: 'success', request_id: m.request_id, response: { still_queued: [] } } });
    } else if (m.type === 'control_response') {
      const resolve = waiting.get(m.response?.request_id);
      waiting.delete(m.response?.request_id);
      resolve?.(m.response?.response);
    } else if (m.type === 'user') {
      const content = m.message?.content;
      // Attachments come first as image, document or text blocks; the typed text is last.
      const blocks = Array.isArray(content) ? content : [];
      const attached = blocks.filter((b: any) => b?.type === 'image' || b?.type === 'document' || (b?.type === 'text' && String(b.text).startsWith('Attached file '))).length;
      const typed = typeof content === 'string' ? content : String(blocks.filter((b: any) => b?.type === 'text' && !String(b.text).startsWith('Attached file ')).map((b: any) => b.text).join(' '));
      const text = attached ? `${typed} (with ${attached} attachment${attached === 1 ? '' : 's'})` : typed;
      queue = queue.then(() => turn(text, Array.isArray(content) ? content : undefined, typeof m.uuid === 'string' ? m.uuid : undefined));
    }
  }
});
process.stdin.on('end', () => void queue.then(() => process.exit(0)));
