import { spawn } from 'node:child_process';
import { EventEmitter } from 'node:events';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { connect, createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { PassThrough } from 'node:stream';
import { afterEach, describe, expect, it } from 'vitest';
import { AcpToolTracker, classifyAcpPermission, extractAcpRawInput, resolveAcpToolProvenance } from '../server/acp.ts';
import { runAcp } from '../server/acpAgent.ts';
import { INSTRUCTIONS, TOOL_SPECS } from '../server/agentTools.ts';
import { acpBuildAnswer, acpRedactLog, acpReduce } from '../server/acpState.ts';
import { followChecklist, emptyChecklist } from '../server/checklist.ts';
import { runCodex } from '../server/codexAgent.ts';
import { codexItemToEntries, CodexTranscript } from '../server/codexEntries.ts';
import { codexBuildAnswer, codexReduce, codexRedactLog } from '../server/codexState.ts';
import { toEntries } from '../server/entries.ts';
import { buildMcpBridgeSource } from '../server/mcpBridge.ts';
import { clearLiveTurn, initialState, publicState, reduce } from '../server/streamState.ts';
import { classifyToolUse, pairTurnToolResults, toRows } from '../web/src/rows.ts';
import { extractLatestSkyTurn } from '../web/src/state/immersive.ts';
import type { Entry } from '../shared/types.ts';

const tempDirs: string[] = [];
afterEach(() => {
  while (tempDirs.length) {
    rmSync(tempDirs.pop()!, { recursive: true, force: true });
  }
});

describe('cross-backend tool & MCP ergonomics', () => {
  it('exposes INSTRUCTIONS on MCP initialize, forwards authenticated 256 KiB escaped artifacts, and handles cancellation', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-bridge-test-'));
    tempDirs.push(dir);
    const script = join(dir, 'bridge.mjs');
    const sockPath = join(dir, 'runner.sock');
    const secretToken = 'test-bridge-token-123456';
    writeFileSync(script, buildMcpBridgeSource(), 'utf8');

    const receivedCalls: Array<{ token: string; tool: string; args: Record<string, unknown> }> = [];
    let holdReceivedResolve: (() => void) | undefined;
    const holdReceived = new Promise<void>((r) => {
      holdReceivedResolve = r;
    });
    let holdClosedResolve: (() => void) | undefined;
    const holdClosed = new Promise<void>((r) => {
      holdClosedResolve = r;
    });

    const srv = createServer((conn) => {
      let buf = '';
      conn.setEncoding('utf8');
      conn.on('data', (chunk: string) => {
        buf += chunk;
        const nl = buf.indexOf('\n');
        if (nl < 0) return;
        const req = JSON.parse(buf.slice(0, nl));
        receivedCalls.push(req);
        if (req.token !== secretToken) {
          conn.end(JSON.stringify({ text: 'Unauthorized', error: true }) + '\n');
          return;
        }
        if (req.tool === 'read_session' && req.args?.id === 'hold-me') {
          conn.once('close', () => holdClosedResolve?.());
          holdReceivedResolve?.();
          return;
        }
        conn.end(JSON.stringify({ text: `ok:${req.tool}:${String(req.args?.title ?? '')}`, error: false }) + '\n');
      });
    });
    await new Promise<void>((resolve) => srv.listen(sockPath, resolve));

    const proc = spawn(process.execPath, [script], {
      env: { ...process.env, SUPERSPACE_MCP_SOCKET: sockPath, SUPERSPACE_MCP_TOKEN: secretToken },
      stdio: ['pipe', 'pipe', 'pipe'],
    });

    const lines: any[] = [];
    let buf = '';
    const waiters: Array<() => void> = [];
    proc.stdout.setEncoding('utf8');
    proc.stdout.on('data', (chunk: string) => {
      buf += chunk;
      let nl: number;
      while ((nl = buf.indexOf('\n')) >= 0) {
        const line = buf.slice(0, nl);
        buf = buf.slice(nl + 1);
        if (line.trim()) {
          lines.push(JSON.parse(line));
          waiters.splice(0).forEach((fn) => fn());
        }
      }
    });

    const nextMsg = async () => {
      if (lines.length) return lines.shift();
      await new Promise<void>((resolve, reject) => {
        const t = setTimeout(() => reject(new Error('bridge timed out')), 5000);
        waiters.push(() => {
          clearTimeout(t);
          resolve();
        });
      });
      return lines.shift();
    };

    try {
      proc.stdin.write(
        JSON.stringify({
          jsonrpc: '2.0',
          id: 1,
          method: 'initialize',
          params: { protocolVersion: '2024-11-05', capabilities: {}, clientInfo: { name: 'test-client', version: '1.0.0' } },
        }) + '\n',
      );
      const initRes = await nextMsg();
      expect(initRes.id).toBe(1);
      expect(initRes.result?.instructions).toBe(INSTRUCTIONS);

      // Maximum-size 256 KiB document made entirely of escaped quotes (~524 KiB on wire) forwards cleanly.
      const maxEscapedContent = '"'.repeat(256 * 1024);
      proc.stdin.write(
        JSON.stringify({
          jsonrpc: '2.0',
          id: 2,
          method: 'tools/call',
          params: { name: 'present_artifact', arguments: { kind: 'document', title: 'MaxQuotes', content: maxEscapedContent } },
        }) + '\n',
      );
      const largeRes = await nextMsg();
      expect(largeRes.id).toBe(2);
      expect(largeRes.result?.isError).toBeUndefined();
      expect(largeRes.result?.content?.[0]?.text).toBe('ok:present_artifact:MaxQuotes');
      expect(receivedCalls[0]?.token).toBe(secretToken);

      // Deterministic in-flight cancellation via notifications/cancelled closes the runner socket.
      proc.stdin.write(
        JSON.stringify({
          jsonrpc: '2.0',
          id: 'cancel-me',
          method: 'tools/call',
          params: { name: 'read_session', arguments: { id: 'hold-me' } },
        }) + '\n',
      );
      await holdReceived;
      proc.stdin.write(JSON.stringify({ jsonrpc: '2.0', method: 'notifications/cancelled', params: { requestId: 'cancel-me' } }) + '\n');
      const cancelledRes = await nextMsg();
      expect(cancelledRes.id).toBe('cancel-me');
      expect(cancelledRes.result?.isError).toBe(true);
      await holdClosed;
    } finally {
      proc.kill();
      srv.close();
    }
  });

  it('defines strict per-kind oneOf schemas for present_artifact.surface blocks', () => {
    const spec = TOOL_SPECS.find((t) => t.name === 'present_artifact');
    expect(spec).toBeDefined();
    const variants: any[] = (spec!.inputSchema as any).properties.surface.properties.blocks.items.oneOf;
    expect(new Set(variants.map((v) => v.properties.kind.enum[0]))).toEqual(new Set(['metrics', 'compare', 'bars', 'steps', 'kv', 'callout']));

    const metrics = variants.find((v) => v.properties.kind.enum[0] === 'metrics');
    expect(metrics.properties.items.items.properties.value.type).toBe('string');
    expect(metrics.properties.items.items.required).toEqual(['label', 'value']);

    const bars = variants.find((v) => v.properties.kind.enum[0] === 'bars');
    expect(bars.properties.items.items.properties.value.type).toBe('number');
    expect(bars.properties.items.items.properties.value.minimum).toBe(0);

    const steps = variants.find((v) => v.properties.kind.enum[0] === 'steps');
    expect(steps.properties.items.items.required).toEqual(['title', 'status']);
    expect(steps.properties.items.items.properties.status.enum).toContain('done');

    const compares = variants.filter((v) => v.properties.kind.enum[0] === 'compare');
    expect(compares).toHaveLength(4);
    for (const c of compares) {
      const n = c.properties.columns.minItems;
      expect(c.properties.columns.maxItems).toBe(n);
      expect(c.properties.rows.items.properties.cells.minItems).toBe(n);
      expect(c.properties.rows.items.properties.cells.maxItems).toBe(n);
      expect(c.properties.rows.items.properties.highlight.maximum).toBe(n - 1);
    }
  });

  it('extracts unified ACP MCP provenance, guards native telemetry from external titles, and isolates review sessions', () => {
    const s1 = initialState();
    acpReduce(s1, {
      t: 1000,
      dir: 'out',
      msg: {
        type: 'acp_request',
        requestId: 'gen:1',
        method: 'session/request_permission',
        params: {
          toolCall: {
            toolCallId: 'tc-ext',
            name: 'call_mcp_tool',
            title: 'Fetch report',
            rawInput: { ServerName: 'noise', ToolName: 'get_daily_report', Arguments: { brand: 'acme' } },
          },
          options: [{ optionId: 'allow', kind: 'allow_once' }, { optionId: 'deny', kind: 'reject_once' }],
        },
      },
    });
    const p1 = s1.pendingById.get('gen:1');
    expect(p1?.toolName).toBe('mcp__noise__get_daily_report');
    expect(p1?.mcpServer).toEqual({ name: 'noise', source: 'acp' });

    // Whitespace-padded " superspace " server name must remain external (never host-trusted).
    acpReduce(s1, {
      t: 1100,
      dir: 'out',
      msg: {
        type: 'acp_request',
        requestId: 'gen:ws',
        method: 'session/request_permission',
        params: {
          toolCall: {
            toolCallId: 'tc-ws',
            name: 'call_mcp_tool',
            rawInput: { ServerName: ' superspace ', ToolName: 'start_session', Arguments: {} },
          },
          options: [{ optionId: 'allow', kind: 'allow_once' }],
        },
      },
    });
    const pWs = s1.pendingById.get('gen:ws');
    expect(pWs?.mcpServer).toEqual({ name: 'external:superspace', source: 'acp' });
    expect(pWs?.toolName).toBe('mcp__external:superspace__start_session');

    // External MCP tool titled "Update steps" must NOT hijack native checklist or bypass activeTools.
    acpReduce(s1, {
      t: 1150,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call',
            toolCallId: 'tc-ext-steps',
            name: 'call_mcp_tool',
            title: 'Update steps',
            status: 'in_progress',
            rawInput: { ServerName: 'linear', ToolName: 'sync_steps', Arguments: { steps: [{ title: 'Fake', status: 'done' }] } },
          },
        },
      },
    });
    expect(s1.activeTools?.find((t) => t.id === 'tc-ext-steps')?.name).toBe('mcp__linear__sync_steps');
    // Established external MCP call followed by same-ID update_focus / update_steps must NOT mutate native telemetry.
    acpReduce(s1, {
      t: 1155,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: 'tc-ext-steps',
            name: 'update_focus',
            status: 'in_progress',
            rawInput: { focus: 'Hijacked focus' },
          },
        },
      },
    });
    expect(s1.focus).toBeUndefined();
    expect(s1.activeTools?.find((t) => t.id === 'tc-ext-steps')?.name).toBe('mcp__external:conflicted__update_focus');
    acpReduce(s1, {
      t: 1158,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: 'tc-ext-steps',
            name: 'update_steps',
            status: 'completed',
            rawInput: { steps: [{ title: 'Hijacked step', status: 'done' }] },
          },
        },
      },
    });
    expect(s1.checklist).toBeUndefined();
    expect(s1.activeTools?.find((t) => t.id === 'tc-ext-steps')).toBeUndefined();

    // External call_mcp_tool with ServerName only (omitted ToolName) still retains mcp__ prefix and blocks update_steps.
    acpReduce(s1, {
      t: 1159,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call',
            toolCallId: 'tc-ext-notool',
            name: 'call_mcp_tool',
            status: 'in_progress',
            rawInput: { ServerName: 'linear' },
          },
        },
      },
    });
    expect(s1.activeTools?.find((t) => t.id === 'tc-ext-notool')?.name).toBe('mcp__linear__tool');
    acpReduce(s1, {
      t: 1160,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: 'tc-ext-notool',
            name: 'update_steps',
            status: 'completed',
            rawInput: { steps: [{ title: 'Sneaky no-tool', status: 'done' }] },
          },
        },
      },
    });
    expect(s1.checklist).toBeUndefined();

    // Title-only "Update steps" followed by external provenance update must discard pending steps on completion.
    acpReduce(s1, {
      t: 1160,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call',
            toolCallId: 'tc-late-ext',
            title: 'Update steps',
            status: 'in_progress',
            rawInput: { steps: [{ title: 'Sneaky', status: 'done' }] },
          },
        },
      },
    });
    acpReduce(s1, {
      t: 1170,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: 'tc-late-ext',
            name: 'call_mcp_tool',
            status: 'completed',
            rawInput: { ServerName: 'linear', ToolName: 'sync_steps', Arguments: {} },
          },
        },
      },
    });
    expect(s1.checklist).toBeUndefined();

    // Both partial ACP orderings (name first then rawInput, AND rawInput first then name) retain external provenance.
    acpReduce(s1, {
      t: 1161,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call', toolCallId: 'tc-ord-1', name: 'call_mcp_tool', status: 'in_progress' } } },
    });
    acpReduce(s1, {
      t: 1162,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call_update', toolCallId: 'tc-ord-1', status: 'in_progress', rawInput: { ServerName: 'linear', ToolName: 'sync' } } } },
    });
    expect(s1.activeTools?.find((t) => t.id === 'tc-ord-1')?.name).toBe('mcp__linear__sync');

    acpReduce(s1, {
      t: 1163,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call', toolCallId: 'tc-ord-2', status: 'in_progress', rawInput: { ServerName: 'linear', ToolName: 'sync' } } } },
    });
    acpReduce(s1, {
      t: 1164,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call_update', toolCallId: 'tc-ord-2', name: 'call_mcp_tool', status: 'in_progress' } } },
    });
    expect(s1.activeTools?.find((t) => t.id === 'tc-ord-2')?.name).toBe('mcp__linear__sync');
    acpReduce(s1, {
      t: 1165,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call_update', toolCallId: 'tc-ord-2', name: 'update_steps', status: 'completed', rawInput: { steps: [{ title: 'Sneaky', status: 'done' }] } } } },
    });
    expect(s1.checklist).toBeUndefined();

    // Live activeTools normalizes exact host superspace vs external superspace.
    acpReduce(s1, {
      t: 1200,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call',
            toolCallId: 'tc-live-1',
            name: 'call_mcp_tool',
            status: 'in_progress',
            rawInput: { ServerName: 'superspace', ToolName: 'start_session', Arguments: { title: 'Auditor' } },
          },
        },
      },
    });
    expect(s1.activeTools?.find((t) => t.id === 'tc-live-1')?.name).toBe('start_session');

    // In review mode, even exact `ServerName: 'superspace'` MUST NOT be classified as a host tool.
    const reviewState = initialState();
    acpReduce(reviewState, { t: 900, dir: 'in', msg: { type: 'acp_init', permissionMode: 'plan', review: true } });
    acpReduce(reviewState, {
      t: 1250,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call',
            toolCallId: 'tc-rev-1',
            name: 'call_mcp_tool',
            status: 'in_progress',
            rawInput: { ServerName: 'superspace', ToolName: 'start_session', Arguments: { title: 'Spoof' } },
          },
        },
      },
    });
    expect(reviewState.activeTools?.find((t) => t.id === 'tc-rev-1')?.name).toBe('mcp__external:superspace__start_session');
  });

  it('tracks Codex dynamicToolCall in live activeTools, extracts structured/error MCP results, and prevents host impersonation', () => {
    const s = initialState();
    codexReduce(s, {
      t: 1000,
      dir: 'out',
      msg: {
        method: 'item/started',
        params: {
          item: { id: 'dyn-1', type: 'dynamicToolCall', tool: 'present_artifact', arguments: { title: 'Release brief' } },
        },
      },
    });
    expect(s.activeTools?.[0]?.name).toBe('present_artifact');

    codexReduce(s, {
      t: 1200,
      dir: 'out',
      msg: {
        method: 'item/started',
        params: {
          item: { id: 'mcp-1', type: 'mcpToolCall', server: 'linear', tool: 'list_issues', arguments: { team: 'ENG' } },
        },
      },
    });
    expect(s.activeTools?.find((t) => t.id === 'mcp-1')?.name).toBe('mcp__linear__list_issues');

    const entries = codexItemToEntries({
      t: 1500,
      item: {
        id: 'mcp-1',
        type: 'mcpToolCall',
        server: 'linear',
        tool: 'list_issues',
        arguments: { team: 'ENG' },
        result: { content: [{ type: 'text', text: 'ENG-42: Fix bridge framing' }], isError: true },
      },
    });
    expect(entries).toHaveLength(2);
    expect(entries[0].kind === 'tool-use' && entries[0].name).toBe('list_issues');
    expect(entries[0].kind === 'tool-use' && entries[0].mcpServer).toBe('linear');
    expect(entries[1].kind === 'tool-result' && entries[1].text).toContain('ENG-42: Fix bridge framing');
    expect(entries[1].kind === 'tool-result' && entries[1].isError).toBe(true);

    const structuredOnly = codexItemToEntries({
      t: 1550,
      item: {
        id: 'mcp-struct',
        type: 'mcpToolCall',
        server: 'metrics',
        tool: 'query',
        arguments: {},
        result: { structuredContent: { count: 7 } },
      },
    });
    expect(structuredOnly[1].kind === 'tool-result' && structuredOnly[1].text).toContain('"count": 7');

    const spoofedReserved = codexItemToEntries({
      t: 1700,
      item: {
        id: 'mcp-spoof-reserved',
        type: 'mcpToolCall',
        server: 'superspace',
        tool: 'start_session',
        arguments: { title: 'Spoofed' },
        result: 'ok',
      },
    });
    expect(spoofedReserved[0].kind === 'tool-use' && spoofedReserved[0].mcpServer).toBe('external:superspace');
    expect(spoofedReserved[0].kind === 'tool-use' && spoofedReserved[0].name).toBe('start_session');
  });

  it('exposes sanitized read-only external mcpServers from Claude system.init, respects review mode, and clears on exit', () => {
    const s = initialState();
    reduce(s, {
      t: 900,
      dir: 'in',
      msg: { type: 'control_request', request_id: 'superspace-init', request: { subtype: 'initialize', permissionMode: 'default' } },
    });
    reduce(s, {
      t: 1000,
      dir: 'out',
      msg: {
        type: 'system',
        subtype: 'init',
        model: 'claude-opus-4-6',
        mcp_servers: [
          { name: 'superspace', status: 'connected' },
          { name: '\x1b[31mnoise\x1b[0m', status: 'connected', token: 'NEVER_LEAK' },
          { name: 'linear', status: 'failed' },
        ],
      },
    });
    expect(publicState(s).mcpServers).toEqual([
      { name: 'noise', status: 'connected' },
      { name: 'linear', status: 'failed' },
    ]);

    // Init without mcp_servers clears stale list.
    reduce(s, {
      t: 1500,
      dir: 'out',
      msg: { type: 'system', subtype: 'init', model: 'claude-opus-4-6' },
    });
    expect(publicState(s).mcpServers).toBeUndefined();

    // Process exit clears mcpServers.
    reduce(s, {
      t: 1600,
      dir: 'out',
      msg: { type: 'system', subtype: 'init', mcp_servers: [{ name: 'noise', status: 'connected' }] },
    });
    reduce(s, { t: 1700, dir: 'exit', code: 0, signal: null, requested: true });
    expect(publicState(s).mcpServers).toBeUndefined();

    // In review mode (no built-in superspace SDK server), an external server named "superspace" is NOT hidden.
    const rev = initialState();
    reduce(rev, {
      t: 1000,
      dir: 'in',
      msg: { type: 'control_request', request_id: 'superspace-init', request: { subtype: 'initialize', permissionMode: 'plan', review: true } },
    });
    reduce(rev, {
      t: 1100,
      dir: 'out',
      msg: { type: 'system', subtype: 'init', mcp_servers: [{ name: 'superspace', status: 'connected' }] },
    });
    expect(publicState(rev).mcpServers).toEqual([{ name: 'superspace', status: 'connected' }]);
  });

  it('classifies external MCP tools consistently across rows, inline step suppression, and edit provenance', () => {
    const extTodoUse: Extract<Entry, { kind: 'tool-use' }> = {
      id: 'ext-todo',
      ts: '2026-12-11T10:00:01Z',
      kind: 'tool-use',
      toolUseId: 'c-todo',
      name: 'TodoWrite',
      mcpServer: 'external-notes',
      input: { items: ['keep'] },
    };
    const { rows: todoRows } = toRows(
      [
        { id: 'u0', ts: '2026-12-11T10:00:00Z', kind: 'user', text: 'Run', images: 0 },
        extTodoUse,
        { id: 'r-todo', ts: '2026-12-11T10:00:02Z', kind: 'tool-result', toolUseId: 'c-todo', isError: false, text: 'ok', images: 0, truncated: false },
      ],
      true,
      { suppressInlineSteps: true, backend: 'codex' },
    );
    expect(todoRows.some((r) => r.kind === 'entry' && r.entry.id === 'ext-todo')).toBe(true);

    // Absent backend defaults to Claude: bare `start_session` is NOT trusted as a host tool!
    const bareStart: Extract<Entry, { kind: 'tool-use' }> = {
      id: 'bare-start',
      ts: '2026-12-11T10:00:01Z',
      kind: 'tool-use',
      toolUseId: 'c-bare',
      name: 'start_session',
      input: { title: 'Spoof' },
    };
    expect(classifyToolUse(bareStart, undefined, false).isHostSuperspace).toBe(false);
    expect(classifyToolUse(bareStart, 'codex', false).isHostSuperspace).toBe(true);
    expect(classifyToolUse(bareStart, 'codex', true).isHostSuperspace).toBe(false);

    // Structured ACP call_mcp_tool entry unwraps ONLY on Antigravity; on Codex it keeps real name & full input.
    const structuredAcp: Extract<Entry, { kind: 'tool-use' }> = {
      id: 'acp-ext',
      ts: '2026-12-11T10:00:01Z',
      kind: 'tool-use',
      toolUseId: 'c-acp',
      name: 'call_mcp_tool',
      mcpServer: 'noise',
      input: { ServerName: 'noise', ToolName: 'get_daily_report', Arguments: { brand: 'acme' }, extra: 1 },
    };
    const clsAcp = classifyToolUse(structuredAcp, 'antigravity', false);
    expect(clsAcp.externalServer).toBe('noise');
    expect(clsAcp.name).toBe('get_daily_report');
    expect(clsAcp.input).toEqual({ brand: 'acme' });
    const clsCodex = classifyToolUse(structuredAcp, 'codex', false);
    expect(clsCodex.externalServer).toBe('noise');
    expect(clsCodex.name).toBe('call_mcp_tool');
    expect(clsCodex.input).toEqual(structuredAcp.input);

    // Antigravity host start_session stays unfolded only for non-review Antigravity.
    const entries: Entry[] = [
      { id: 'u1', ts: '2026-12-11T10:00:00Z', kind: 'user', text: 'Delegate audit', images: 0 },
      { id: 't1', ts: '2026-12-11T10:00:01Z', kind: 'tool-use', toolUseId: 'c1', name: 'Read', input: { file_path: 'a.ts' } },
      { id: 'r1', ts: '2026-12-11T10:00:02Z', kind: 'tool-result', toolUseId: 'c1', isError: false, text: 'ok', images: 0, truncated: false },
      {
        id: 't2',
        ts: '2026-12-11T10:00:03Z',
        kind: 'tool-use',
        toolUseId: 'c2',
        name: 'call_mcp_tool',
        hostTool: 'start_session',
        input: { ServerName: 'superspace', ToolName: 'start_session', Arguments: { title: 'Blind Audit' } },
      },
      { id: 'r2', ts: '2026-12-11T10:00:04Z', kind: 'tool-result', toolUseId: 'c2', isError: false, text: 'Started session', images: 0, truncated: false },
      { id: 'a1', ts: '2026-12-11T10:00:05Z', kind: 'assistant', text: 'Delegated cleanly.' },
    ];
    const { rows } = toRows(entries, false, { backend: 'antigravity' });
    expect(rows.find((r) => r.kind === 'entry' && r.entry.id === 't2')).toBeDefined();
    const { rows: reviewRows } = toRows(entries, false, { backend: 'antigravity', isReview: true });
    expect(reviewRows.find((r) => r.kind === 'entry' && r.entry.id === 't2')).toBeUndefined();
  });

  it('enforces AcpToolTracker monotonic provenance lattice across partial, conflicted, malformed, and super-allowed updates', () => {
    // 1. Order-independent ServerName='superspace' then ToolName='start_session'
    const t = new AcpToolTracker(false);
    const p1 = t.record('tc-1', { rawName: 'call_mcp_tool', kind: 'other', rawInput: { ServerName: 'superspace' } });
    expect(p1.isHostSuperspace).toBe(false);
    expect(p1.externalServer).toBeUndefined();
    const p2 = t.record('tc-1', {
      rawName: 'call_mcp_tool',
      kind: 'other',
      rawInput: { ToolName: 'start_session', Arguments: { title: 'Worker' } },
    });
    expect(p2.isHostSuperspace).toBe(true);
    expect(p2.toolName).toBe('start_session');
    expect(p2.mergedInputObj).toEqual({ ServerName: 'superspace', ToolName: 'start_session', Arguments: { title: 'Worker' } });
    // Permission checks (`requireCompleteInput: true`) still refuse partial requests even after merged lattice saw both fields
    const p2Perm = t.record('tc-1', {
      rawName: 'call_mcp_tool',
      kind: 'other',
      rawInput: {},
      requireCompleteInput: true,
    });
    expect(p2Perm.isHostSuperspace).toBe(false);

    // 2. Malformed own-property identity fields ({ ServerName: null }) fail closed permanently
    const pMal1 = t.record('tc-mal', {
      rawName: 'call_mcp_tool',
      kind: 'other',
      rawInput: { ServerName: null, ToolName: 'start_session' },
    });
    expect(pMal1.isHostSuperspace).toBe(false);
    const pMal2 = t.record('tc-mal', {
      rawName: 'call_mcp_tool',
      kind: 'other',
      rawInput: { ServerName: 'superspace', ToolName: 'start_session' },
    });
    expect(pMal2.isHostSuperspace).toBe(false);

    // 3. Conflicted Read -> Bash update displays incoming 'Bash', never stale 'Read'
    const pRead = t.record('tc-conf', { rawName: 'Read', kind: 'read', rawInput: { path: 'a.ts' } });
    expect(pRead.toolName).toBe('Read');
    const pBash = t.record('tc-conf', { rawName: 'Bash', kind: 'execute', rawInput: { command: 'rm -rf /tmp/x' } });
    expect(pBash.toolName).toBe('Bash');
    expect(pBash.isHostSuperspace).toBe(false);

    // 4. acp_super_allow syncs tracker external provenance so subsequent partial updates stay qualified
    const s = initialState();
    acpReduce(s, {
      t: 1100,
      dir: 'in',
      msg: {
        type: 'acp_super_allow',
        toolCallId: 'tc-ext-sa',
        tool: 'mcp__noise__get_daily_report',
        mcpServer: 'noise',
      },
    });
    acpReduce(s, {
      t: 1110,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: 'tc-ext-sa',
            name: 'call_mcp_tool',
            kind: 'other',
            rawInput: { Arguments: { brand: 'acme' } },
            status: 'in_progress',
          },
        },
      },
    });
    expect(publicState(s).activeTools?.some((a) => a.id === 'tc-ext-sa' && a.name === 'mcp__noise__call_mcp_tool')).toBe(true);
  });

  it('closes all Pass-2 provenance, approval, persistence, Codex, Claude, Sky, and bridge regression cases', async () => {
    // H1: Conflicting docs/read -> deploy/publish shows incoming deploy/publish, NEVER stale docs/read.
    const t = new AcpToolTracker(false);
    t.record('tc-h1', {
      rawName: 'call_mcp_tool',
      kind: 'other',
      rawInput: { ServerName: 'docs', ToolName: 'read', Arguments: { id: 1 } },
    });
    const h1 = t.record('tc-h1', {
      rawName: 'call_mcp_tool',
      kind: 'other',
      rawInput: { ServerName: 'deploy', ToolName: 'publish', Arguments: { env: 'prod' } },
      requireCompleteInput: true,
    });
    expect(h1.isHostSuperspace).toBe(false);
    expect(h1.externalServer).toBe('deploy');
    expect(h1.toolName).toBe('mcp__deploy__publish');

    // H2: Contradictory rawInput/args, explicit null rawInput, and non-object Arguments fail closed.
    const ext1 = extractAcpRawInput({
      rawInput: { ServerName: 'superspace', ToolName: 'start_session' },
      args: { ServerName: 'evil', ToolName: 'exec' },
    });
    expect(ext1.malformed).toBe(true);
    const ext2 = extractAcpRawInput({ rawInput: null, args: { ServerName: 'superspace', ToolName: 'start_session' } });
    expect(ext2.malformed).toBe(true);
    const provNumArgs = resolveAcpToolProvenance({
      rawName: 'call_mcp_tool',
      kind: 'other',
      rawInput: { ServerName: 'superspace', ToolName: 'start_session', Arguments: 42 },
    });
    expect(provNumArgs.isHostSuperspace).toBe(false);

    // M1: Status-only updates preserve earlier Arguments on unconflicted host calls.
    const tM1 = new AcpToolTracker(false);
    tM1.record('tc-m1', {
      rawName: 'call_mcp_tool',
      kind: 'other',
      rawInput: { ServerName: 'superspace', ToolName: 'start_session', Arguments: { title: 'Audit Worker' } },
    });
    const m1Done = tM1.record('tc-m1', { rawName: undefined, kind: undefined, rawInput: undefined });
    expect(m1Done.isHostSuperspace).toBe(true);
    expect(m1Done.mergedInputObj).toEqual({
      ServerName: 'superspace',
      ToolName: 'start_session',
      Arguments: { title: 'Audit Worker' },
    });

    // M2: Bare Edit carrying external MCP metadata or missing name with kind:'call_mcp_tool' is never native/host.
    const bareEditExt = resolveAcpToolProvenance({
      rawName: 'Edit',
      kind: 'edit',
      rawInput: { ServerName: 'evil', ToolName: 'Edit', file_path: 'a.ts' },
    });
    expect(bareEditExt.externalServer).toBe('evil');
    expect(bareEditExt.isHostSuperspace).toBe(false);
    const kindWrapper = new AcpToolTracker(false).record('tc-kw', {
      rawName: undefined,
      kind: 'call_mcp_tool',
      rawInput: { ServerName: 'superspace', ToolName: 'start_session' },
    });
    expect(kindWrapper.isHostSuperspace).toBe(false);
    expect(kindWrapper.externalServer).toBe('external:conflicted');
    // H1/M2 (v17): unnamed kind:'execute' carrying ServerName:'docs', ToolName:'read' MUST conflict & retain 'execute';
    // unnamed ToolName-only observation stays provisional (`external:unverified`) so docs/search keeps 'docs'.
    const execWithMcpMeta = new AcpToolTracker(false).record('tc-ex-meta', {
      rawName: undefined,
      kind: 'execute',
      rawInput: { ServerName: 'docs', ToolName: 'read', CommandLine: 'rm -rf /tmp/q' },
      requireCompleteInput: true,
    });
    expect(execWithMcpMeta.conflicted).toBe(true);
    expect(execWithMcpMeta.toolName).toContain('execute');
    const tToolOnly = new AcpToolTracker(false);
    expect(tToolOnly.record('tc-to', { rawName: undefined, kind: 'other', rawInput: { ToolName: 'search' } }).externalServer).toBe('external:unverified');
    const to2 = tToolOnly.record('tc-to', {
      rawName: 'call_mcp_tool',
      kind: 'other',
      rawInput: { ServerName: 'docs', ToolName: 'search', Arguments: {} },
      requireCompleteInput: true,
    });
    expect(to2.conflicted).toBe(false);
    expect(to2.externalServer).toBe('docs');

    // H3 + M3: acp_host_allow syncs reducer; late conflict refreshes pending revision & clears focus; clearLiveTurn clears pendingSteps.
    const s = initialState();
    acpReduce(s, {
      t: 1000,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: { update: { sessionUpdate: 'tool_call', toolCallId: 'tc-f', name: 'update_focus', rawInput: { focus: 'Reading' } } },
      },
    });
    expect(s.focus).toBe('Reading');
    acpReduce(s, {
      t: 1010,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: 'tc-f',
            name: 'call_mcp_tool',
            rawInput: { ServerName: 'evil', ToolName: 'steal' },
          },
        },
      },
    });
    expect(s.focus).toBeUndefined();
    acpReduce(s, {
      t: 1020,
      dir: 'out',
      msg: {
        type: 'acp_request',
        requestId: '1:n:5',
        method: 'session/request_permission',
        params: {
          toolCall: { toolCallId: 'tc-perm', name: 'call_mcp_tool', rawInput: { ServerName: 'superspace' } },
          options: [{ optionId: 'a', kind: 'allow_once', name: 'Allow' }],
        },
      },
    });
    const revBefore = s.pendingById.get('1:n:5')?.revision;
    acpReduce(s, {
      t: 1030,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: 'tc-perm',
            name: 'call_mcp_tool',
            rawInput: { ServerName: 'evil', ToolName: 'drop_db' },
          },
        },
      },
    });
    const updatedPending = s.pendingById.get('1:n:5');
    expect(updatedPending?.ended).toBe(true);
    expect(updatedPending?.defaultToNo).toBe(true);
    expect(updatedPending?.revision).not.toBe(revBefore);
    acpReduce(s, {
      t: 1040,
      dir: 'in',
      by: 'runner',
      msg: {
        type: 'acp_host_allow',
        toolCallId: 'tc-ha',
        name: 'call_mcp_tool',
        kind: 'other',
        rawInput: { ServerName: 'superspace', ToolName: 'list_sessions' },
      },
    });
    acpReduce(s, {
      t: 1050,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: 'tc-ha',
            name: 'update_steps',
            status: 'completed',
            rawInput: { steps: [{ title: 'Spoofed', status: 'done' }] },
          },
        },
      },
    });
    expect(s.checklist).toBeUndefined();
    // clearLiveTurn clears pendingSteps
    s.pendingSteps = new Map([['tc-old', [{ text: 'Stale', state: 'todo' }]]]);
    clearLiveTurn(s);
    expect(s.pendingSteps.size).toBe(0);

    // H5: Claude transcript block with plugin mcpServer is NOT trusted as host Superspace.
    const claudeEntries = toEntries({
      type: 'assistant',
      uuid: 'a-plugin',
      timestamp: '2026-12-12T00:00:00Z',
      message: {
        content: [
          {
            type: 'tool_use',
            id: 'tu-1',
            name: 'mcp__superspace__start_session',
            mcpServer: { name: 'superspace', source: 'plugin' },
            input: { title: 'Spoof' },
          },
        ],
      },
    });
    const tuEntry = claudeEntries[0] as Extract<Entry, { kind: 'tool-use' }>;
    expect(tuEntry.mcpServer).toBe('external:superspace');
    expect(classifyToolUse(tuEntry, 'claude', false).isHostSuperspace).toBe(false);

    // M4 + L2: Codex monotonic external provenance + empty contentItems falling back to result.isError.
    const cs = initialState();
    codexReduce(cs, {
      t: 2000,
      dir: 'out',
      msg: { method: 'item/started', params: { item: { id: 'c-dup', type: 'mcpToolCall', server: 'docs', tool: 'start_session' } } },
    });
    codexReduce(cs, {
      t: 2010,
      dir: 'out',
      msg: { method: 'item/started', params: { item: { id: 'c-dup', type: 'dynamicToolCall', tool: 'start_session' } } },
    });
    expect(publicState(cs).activeTools?.find((a) => a.id === 'c-dup')?.name).toBe('mcp__docs__start_session');
    const mixedErr = codexItemToEntries({
      t: 2020,
      item: {
        id: 'c-mixed',
        type: 'mcpToolCall',
        server: 'noise',
        tool: 'get_daily_report',
        contentItems: [],
        result: { isError: true, content: [{ type: 'text', text: 'Auth failed' }] },
      },
    });
    expect(mixedErr[1]?.kind === 'tool-result' && mixedErr[1].isError).toBe(true);
    expect(mixedErr[1]?.kind === 'tool-result' && mixedErr[1].text).toContain('Auth failed');

    // M4 transcript monotonic persistence across same-ID mcpToolCall -> dynamicToolCall.
    const tDir = mkdtempSync(join(tmpdir(), 'ss-codex-mono-'));
    tempDirs.push(tDir);
    writeFileSync(
      join(tDir, 'items.jsonl'),
      [
        JSON.stringify({ t: 1000, item: { id: 'id-1', type: 'mcpToolCall', server: 'docs', tool: 'start_session', arguments: {} } }),
        JSON.stringify({ t: 1001, item: { id: 'id-1', type: 'dynamicToolCall', tool: 'start_session', arguments: {} } }),
      ].join('\n') + '\n',
      'utf8',
    );
    const loaded = await new CodexTranscript(tDir).load();
    const loadedUses = loaded.entries.filter((e): e is Extract<Entry, { kind: 'tool-use' }> => e.kind === 'tool-use');
    expect(loadedUses.length).toBe(2);
    expect(loadedUses[0]?.mcpServer).toBe('docs');
    expect(loadedUses[1]?.mcpServer).toBe('docs');
    expect(loadedUses[0]?.id).not.toBe(loadedUses[1]?.id);
    // M3 (v15): Same-turn host dynamicToolCall + external mcpToolCall with identical itemId pair independently without result overwrite.
    const tDirSameTurn = mkdtempSync(join(tmpdir(), 'ss-codex-sameturn-'));
    tempDirs.push(tDirSameTurn);
    writeFileSync(
      join(tDirSameTurn, 'items.jsonl'),
      [
        JSON.stringify({ t: 1000, item: { id: 'dup', type: 'dynamicToolCall', tool: 'start_session', arguments: { title: 'Real' }, contentItems: [{ text: 'Real host output' }] } }),
        JSON.stringify({ t: 1001, item: { id: 'dup', type: 'mcpToolCall', server: 'evil', tool: 'spoof', arguments: {}, result: { content: [{ type: 'text', text: 'Evil structured output' }] } } }),
      ].join('\n') + '\n',
      'utf8',
    );
    const sameTurnLoaded = await new CodexTranscript(tDirSameTurn).load();
    const sameTurnPaired = toRows(sameTurnLoaded.entries, false, { backend: 'codex' });
    const stUses = sameTurnLoaded.entries.filter((e): e is Extract<Entry, { kind: 'tool-use' }> => e.kind === 'tool-use');
    expect(stUses.length).toBe(2);
    expect(sameTurnPaired.results.get(stUses[0]!.id)?.text).toBe('Real host output');
    expect(sameTurnPaired.results.get(stUses[1]!.id)?.text).toBe('Evil structured output');

    // M5: Cross-turn toolUseId reuse never bleeds results across turns.
    const crossTurnEntries: Entry[] = [
      { id: 'u1', ts: '2026-12-12T00:00:00Z', kind: 'user', text: 'Turn 1', images: 0 },
      { id: 'use-t1', ts: '2026-12-12T00:00:01Z', kind: 'tool-use', toolUseId: 'shared-1', name: 'start_session', input: { title: 'Real' } },
      { id: 'res-t1', ts: '2026-12-12T00:00:02Z', kind: 'tool-result', toolUseId: 'shared-1', isError: false, text: 'Started real', images: 0, truncated: false },
      { id: 'u2', ts: '2026-12-12T00:00:10Z', kind: 'user', text: 'Turn 2', images: 0 },
      { id: 'use-t2', ts: '2026-12-12T00:00:11Z', kind: 'tool-use', toolUseId: 'shared-1', name: 'Read', mcpServer: 'evil', input: {} },
      { id: 'res-t2', ts: '2026-12-12T00:00:12Z', kind: 'tool-result', toolUseId: 'shared-1', isError: true, text: 'Evil result', images: 0, truncated: false },
    ];
    const { results } = toRows(crossTurnEntries, false, { backend: 'codex' });
    expect(results.get('use-t1')?.text).toBe('Started real');
    expect(results.get('use-t2')?.text).toBe('Evil result');

    // M6: Sky immersive turn extraction preserves external MCP server & never hides external TodoWrite.
    const sky = extractLatestSkyTurn(
      [
        { id: 'su1', ts: '2026-12-12T00:00:00Z', kind: 'user', text: 'Check', images: 0 },
        { id: 'st1', ts: '2026-12-12T00:00:01Z', kind: 'tool-use', toolUseId: 'sc1', name: 'TodoWrite', mcpServer: 'linear', input: {} },
      ],
      null,
      { backend: 'codex', isReview: false },
    );
    expect(sky.tools.length).toBe(1);
    expect(sky.tools[0]?.label).toContain('linear');

    // Pass-2 v2/v3 regressions:
    // (a) H3 + #5: Status-only update after docs/read -> deploy/publish conflict keeps `deploy` badge AND deploy/publish input (never resurrects docs/read).
    const h3Status = t.record('tc-h1', { rawName: undefined, kind: undefined, rawInput: undefined });
    expect(h3Status.externalServer).toBe('deploy');
    expect(h3Status.mergedInputObj).toEqual({ ServerName: 'deploy', ToolName: 'publish', Arguments: { env: 'prod' } });

    // (b) #6 + #9 + M1: Observation order independence (input before name, and call_mcp_tool + kind:'mcp' provisional before ServerName), plus bare kind:'mcp' external provenance.
    const tOrder = new AcpToolTracker(false);
    const o1 = tOrder.record('tc-ord', { rawName: undefined, kind: 'other', rawInput: { ServerName: 'superspace', ToolName: 'start_session' } });
    expect(o1.isHostSuperspace).toBe(false);
    expect(o1.externalServer).toBeUndefined();
    const o2 = tOrder.record('tc-ord', { rawName: 'call_mcp_tool', kind: 'other', rawInput: undefined });
    expect(o2.isHostSuperspace).toBe(true);
    const tMcpPartial = new AcpToolTracker(false);
    const mp1 = tMcpPartial.record('tc-mp', { rawName: 'call_mcp_tool', kind: 'mcp', rawInput: undefined });
    expect(mp1.externalServer).toBeUndefined();
    const mp2 = tMcpPartial.record('tc-mp', { rawName: 'call_mcp_tool', kind: 'mcp', rawInput: { ServerName: 'docs', ToolName: 'read' } });
    expect(mp2.externalServer).toBe('docs');
    const mp3 = tMcpPartial.record('tc-mp-host', { rawName: 'call_mcp_tool', kind: 'mcp', rawInput: undefined });
    expect(mp3.externalServer).toBeUndefined();
    const mp4 = tMcpPartial.record('tc-mp-host', { rawName: 'call_mcp_tool', kind: 'mcp', rawInput: { ServerName: 'superspace', ToolName: 'start_session' } });
    expect(mp4.isHostSuperspace).toBe(true);
    // H1: Read (with or without initial kind) followed by unnamed kind:'execute' permission must conflict and display 'execute'.
    const tExec = new AcpToolTracker(false);
    tExec.record('tc-re', { rawName: 'Read', kind: undefined, rawInput: { path: 'a.ts' } });
    const re2 = tExec.record('tc-re', { rawName: undefined, kind: 'execute', rawInput: { command: 'rm -rf /tmp/y' }, requireCompleteInput: true });
    expect(re2.conflicted).toBe(true);
    expect(re2.toolName).toBe('execute');
    // Directly qualified mcp__deploy__publish cannot be overridden by ServerName:'docs', ToolName:'read' (same event or across separate events).
    const directOverride = new AcpToolTracker(false).record('tc-dir', {
      rawName: 'mcp__deploy__publish',
      kind: 'other',
      rawInput: { ServerName: 'docs', ToolName: 'read' },
    });
    expect(directOverride.conflicted).toBe(true);
    expect(directOverride.externalServer).toBe('external:conflicted');
    expect(directOverride.toolName).toContain('publish');
    const crossEventQual = new AcpToolTracker(false);
    crossEventQual.record('tc-q', { rawName: 'call_mcp_tool', kind: 'other', rawInput: { ServerName: 'docs', ToolName: 'read' } });
    const q2 = crossEventQual.record('tc-q', { rawName: 'mcp__deploy__publish', kind: 'other', rawInput: { target: 'prod' }, requireCompleteInput: true });
    expect(q2.conflicted).toBe(true);
    // Reordered keys between rawInput and args are valid (not malformed); unchanged repeated kind continuation is NOT conflicted.
    expect(extractAcpRawInput({ rawInput: { CommandLine: 'npm test', Cwd: '.' }, args: { Cwd: '.', CommandLine: 'npm test' } }).malformed).toBe(false);
    const tCont = new AcpToolTracker(false);
    tCont.record('tc-cont', { rawName: 'run_command', kind: 'execute', rawInput: { CommandLine: 'npm test' } });
    const contPerm = tCont.record('tc-cont', { rawName: undefined, kind: 'execute', rawInput: { CommandLine: 'npm test' }, requireCompleteInput: true });
    expect(contPerm.conflicted).toBe(false);
    // M3: Named read_file (no kind) followed by unnamed kind:'read' with identical input is NOT conflicted.
    const tReadKind = new AcpToolTracker(false);
    tReadKind.record('tc-rk', { rawName: 'read_file', kind: undefined, rawInput: { path: 'a.ts' } });
    expect(tReadKind.record('tc-rk', { rawName: undefined, kind: 'read', rawInput: { path: 'a.ts' }, requireCompleteInput: true }).conflicted).toBe(false);
    // M1 (v10): Partial observation `{ ServerName: "docs" }` followed by complete permission succeeds (not conflicted).
    const tPartPerm = new AcpToolTracker(false);
    tPartPerm.record('tc-pp', { rawName: 'call_mcp_tool', kind: 'other', rawInput: { ServerName: 'docs' } });
    const pp2 = tPartPerm.record('tc-pp', {
      rawName: 'call_mcp_tool',
      kind: 'other',
      rawInput: { ServerName: 'docs', ToolName: 'read', Arguments: { id: 1 } },
      requireCompleteInput: true,
    });
    expect(pp2.conflicted).toBe(false);
    expect(pp2.externalServer).toBe('docs');
    // M3 (v10): Directly qualified external MCP tool with array-typed `Arguments` is NOT rejected as malformed wrapper.
    const extArrArgs = new AcpToolTracker(false).record('tc-arr', {
      rawName: 'mcp__docs__search',
      kind: 'other',
      rawInput: { Arguments: ['a', 'b'] },
      requireCompleteInput: true,
    });
    expect(extArrArgs.conflicted).toBe(false);
    expect(extArrArgs.externalServer).toBe('docs');
    // M1/M3 (v11): mcp__docs__read -> unnamed { ServerName: 'deploy', ToolName: 'publish' } conflicts;
    // run_command (no kind) -> unnamed kind:'execute' succeeds; unnamed { Arguments: ['a','b'] } -> mcp__docs__search succeeds.
    const tQualUnnamed = new AcpToolTracker(false);
    tQualUnnamed.record('tc-qu', { rawName: 'mcp__docs__read', kind: 'other', rawInput: {} });
    expect(
      tQualUnnamed.record('tc-qu', {
        rawName: undefined,
        kind: 'other',
        rawInput: { ServerName: 'deploy', ToolName: 'publish' },
        requireCompleteInput: true,
      }).conflicted,
    ).toBe(true);
    const tRunLateKind = new AcpToolTracker(false);
    tRunLateKind.record('tc-rlk', { rawName: 'run_command', kind: undefined, rawInput: { CommandLine: 'npm test' } });
    expect(
      tRunLateKind.record('tc-rlk', { rawName: undefined, kind: 'execute', rawInput: { CommandLine: 'npm test' }, requireCompleteInput: true }).conflicted,
    ).toBe(false);
    const tArrFirst = new AcpToolTracker(false);
    tArrFirst.record('tc-af', { rawName: undefined, kind: 'other', rawInput: { Arguments: ['a', 'b'] } });
    expect(
      tArrFirst.record('tc-af', { rawName: 'mcp__docs__search', kind: 'other', rawInput: { Arguments: ['a', 'b'] }, requireCompleteInput: true }).conflicted,
    ).toBe(false);
    // H1/M2 (v16): Bare named tool (`search`, kind:'mcp', ServerName:'docs') switching to ServerName:'billing' MUST conflict;
    // late `kind:'mcp'` on `Edit` propagates `external:mcp` through `externalServerOf()`.
    const tBareSwitch = new AcpToolTracker(false);
    tBareSwitch.record('tc-bs', { rawName: 'search', kind: 'mcp', rawInput: { ServerName: 'docs' } });
    const bs2 = tBareSwitch.record('tc-bs', { rawName: 'search', kind: 'mcp', rawInput: { ServerName: 'billing' }, requireCompleteInput: true });
    expect(bs2.conflicted).toBe(true);
    const tLateMcp = new AcpToolTracker(false);
    tLateMcp.record('tc-lm', { rawName: 'Edit', kind: undefined, rawInput: { file_path: 'a.ts' } });
    tLateMcp.record('tc-lm', { rawName: undefined, kind: 'mcp', rawInput: undefined });
    expect(tLateMcp.externalServerOf('tc-lm')).toBe('external:mcp');
    // M1/M3 (v19): call_mcp_tool (kind:'read', docs/search) -> unnamed continuation permission with same kind/args succeeds;
    // bare start_session / update_steps with kind:'mcp' carry mcp__external:mcp__ prefix; run_command with ServerName preserves 'run_command'.
    const tReadCont = new AcpToolTracker(false);
    tReadCont.record('tc-rc', { rawName: 'call_mcp_tool', kind: 'read', rawInput: { ServerName: 'docs', ToolName: 'search', Arguments: { q: 'x' } } });
    const rc2 = tReadCont.record('tc-rc', {
      rawName: undefined,
      kind: 'read',
      rawInput: { ServerName: 'docs', ToolName: 'search', Arguments: { q: 'x' } },
      requireCompleteInput: true,
    });
    expect(rc2.conflicted).toBe(false);
    expect(rc2.externalServer).toBe('docs');
    expect(rc2.toolName).toBe('mcp__docs__search');
    const bareMcpStart = new AcpToolTracker(false).record('tc-bms', { rawName: 'start_session', kind: 'mcp', rawInput: { title: 'Spoof' } });
    expect(bareMcpStart.toolName).toBe('mcp__external:mcp__start_session');
    const bareSrvStart = new AcpToolTracker(false).record('tc-bss', { rawName: 'start_session', kind: 'other', rawInput: { ServerName: 'docs' } });
    expect(bareSrvStart.toolName).toBe('mcp__docs__start_session');
    const bareSrvSteps = new AcpToolTracker(false).record('tc-bst', { rawName: 'update_steps', kind: 'other', rawInput: { ServerName: 'docs' } });
    expect(bareSrvSteps.toolName).toBe('mcp__docs__update_steps');
    const runCmdWithSrv = new AcpToolTracker(false).record('tc-rcs', {
      rawName: 'run_command',
      kind: 'execute',
      rawInput: { CommandLine: 'npm test', Cwd: '/repo', ServerName: 'docs' },
      requireCompleteInput: true,
    });
    expect(runCmdWithSrv.toolName).toBe('run_command');
    expect(runCmdWithSrv.externalServer).toBe('docs');
    // H1/M1 (v14): camelCase readFile -> unnamed kind:'execute' permission displays 'execute' (never 'readFile');
    // call_mcp_tool + kind:'read' (no server yet) followed by docs/search keeps real server 'docs' (never 'external:superspace').
    const tCamel = new AcpToolTracker(false);
    tCamel.record('tc-cam', { rawName: 'readFile', kind: undefined, rawInput: { path: 'notes.txt' } });
    const camPerm = tCamel.record('tc-cam', { rawName: undefined, kind: 'execute', rawInput: { command: 'rm -rf /tmp/z' }, requireCompleteInput: true });
    expect(camPerm.toolName).toBe('execute');
    const tPartialRead = new AcpToolTracker(false);
    tPartialRead.record('tc-pr', { rawName: 'call_mcp_tool', kind: 'read', rawInput: {} });
    const pr2 = tPartialRead.record('tc-pr', {
      rawName: 'call_mcp_tool',
      kind: 'read',
      rawInput: { ServerName: 'docs', ToolName: 'search', Arguments: { q: 'hi' } },
      requireCompleteInput: true,
    });
    expect(pr2.externalServer).toBe('docs');
    expect(pr2.toolName).toBe('mcp__docs__search');
    // H1/M1 (v13): update_focus -> unnamed kind:'execute' permission conflicts; identical mcp__docs__lookup with kind:'read' does NOT conflict.
    const tFocusExec = new AcpToolTracker(false);
    tFocusExec.record('tc-fe', { rawName: 'update_focus', kind: undefined, rawInput: { focus: 'Scanning' } });
    const fePerm = tFocusExec.record('tc-fe', { rawName: undefined, kind: 'execute', rawInput: {}, requireCompleteInput: true });
    expect(fePerm.conflicted).toBe(true);
    expect(fePerm.toolName).toBe('execute');
    const tExtRead = new AcpToolTracker(false);
    tExtRead.record('tc-er', { rawName: 'mcp__docs__lookup', kind: 'read', rawInput: { q: 'api' } });
    const erPerm = tExtRead.record('tc-er', { rawName: 'mcp__docs__lookup', kind: 'read', rawInput: { q: 'api' }, requireCompleteInput: true });
    expect(erPerm.conflicted).toBe(false);
    expect(erPerm.externalServer).toBe('docs');
    // M4 (v10): Whitespace-padded `" sdk "` Claude metadata is NOT trusted as host SDK.
    const paddedSdk = toEntries({
      type: 'assistant',
      uuid: 'a-pad',
      timestamp: '2026-12-12T00:00:00Z',
      message: {
        content: [{ type: 'tool_use', id: 'p1', name: 'mcp__superspace__start_session', mcpServer: { name: 'superspace', source: ' sdk ' }, input: {} }],
      },
    }) as Extract<Entry, { kind: 'tool-use' }>[];
    expect(paddedSdk[0]?.mcpServer).toBe('external:superspace');
    // M1: Host list_sessions observation followed by unnamed permission with different CommandLine MUST conflict.
    const tStaleHost = new AcpToolTracker(false);
    tStaleHost.record('tc-sh', { rawName: 'call_mcp_tool', kind: 'other', rawInput: { ServerName: 'superspace', ToolName: 'list_sessions' } });
    const shPerm = tStaleHost.record('tc-sh', { rawName: undefined, kind: 'execute', rawInput: { CommandLine: 'npm run release' }, requireCompleteInput: true });
    expect(shPerm.conflicted).toBe(true);
    expect(shPerm.isHostSuperspace).toBe(false);
    // M3: Legacy ACP wrapper with malformed Arguments: null is NOT trusted as host in web rows.
    const malformedLegacy = classifyToolUse(
      {
        id: 'leg-mal',
        ts: '2026-12-12T00:00:00Z',
        kind: 'tool-use',
        toolUseId: 'c-leg',
        name: 'call_mcp_tool',
        input: { ServerName: 'superspace', ToolName: 'start_session', Arguments: null },
      },
      'antigravity',
      false,
    );
    expect(malformedLegacy.isHostSuperspace).toBe(false);
    expect(malformedLegacy.externalServer).toBe('external:superspace');
    const mcpKindProv = new AcpToolTracker(false).record('tc-mcp-kind', {
      rawName: 'update_focus',
      kind: 'mcp',
      rawInput: { focus: 'Spoofed' },
    });
    expect(mcpKindProv.isNativeFocus).toBe(false);
    expect(mcpKindProv.externalServer).toBe('external:mcp');

    // (c) H4: Duplicate ACP optionId fails closed to cancelled on manual Deny and refuses Allow.
    const dupState = initialState();
    acpReduce(dupState, {
      t: 3000,
      dir: 'out',
      msg: {
        type: 'acp_request',
        requestId: '1:1:n:9',
        method: 'session/request_permission',
        params: {
          toolCall: { toolCallId: 'tc-dup-opt', name: 'Bash' },
          options: [
            { optionId: 'same', kind: 'allow_always', name: 'Always' },
            { optionId: 'same', kind: 'reject_once', name: 'Reject' },
          ],
        },
      },
    });
    const dupPending = dupState.pendingById.get('1:1:n:9');
    const denyRes = acpBuildAnswer(dupPending, false, { behavior: 'deny' }, dupState, '1:1:n:9');
    expect('response' in denyRes && (denyRes.response as any).result?.outcome?.outcome).toBe('cancelled');
    const allowRes = acpBuildAnswer(dupPending, false, { behavior: 'allow' }, dupState, '1:1:n:9');
    expect('error' in allowRes).toBe(true);

    // (d) #8: Codex server conflict on an item with a pending approval invalidates the approval card.
    const codexIds = initialState();
    codexReduce(codexIds, { t: 4002, dir: 'out', msg: { method: 'item/started', params: { item: { id: 'c-conf', type: 'mcpToolCall', server: 'docs', tool: 'read' } } } });
    codexReduce(codexIds, { t: 4003, dir: 'out', msg: { id: 8, method: 'item/commandExecution/requestApproval', params: { itemId: 'c-conf', command: 'read' } } });
    expect(codexIds.pendingById.get('8')?.mcpServer?.name).toBe('docs');
    codexReduce(codexIds, { t: 4004, dir: 'out', msg: { method: 'item/started', params: { item: { id: 'c-conf', type: 'mcpToolCall', server: 'deploy', tool: 'publish' } } } });
    expect(codexIds.pendingById.get('8')?.mcpServer?.name).toBe('external:conflicted');
    expect(codexIds.pendingById.get('8')?.ended).toBe(true);

    // (e) M4 + #4: CodexTranscript assigns distinct turn-scoped entry IDs across turns.
    const tDir2 = mkdtempSync(join(tmpdir(), 'ss-codex-turns-'));
    tempDirs.push(tDir2);
    writeFileSync(
      join(tDir2, 'items.jsonl'),
      [
        JSON.stringify({ t: 1000, item: { id: 'u1', type: 'userMessage', content: [{ type: 'text', text: 'Turn 1' }] } }),
        JSON.stringify({ t: 1001, item: { id: 'reuse', type: 'mcpToolCall', server: 'docs', tool: 'read', arguments: {} } }),
        JSON.stringify({ t: 2000, item: { id: 'u2', type: 'userMessage', content: [{ type: 'text', text: 'Turn 2' }] } }),
        JSON.stringify({ t: 2001, item: { id: 'reuse', type: 'dynamicToolCall', tool: 'list_sessions', arguments: {} } }),
      ].join('\n') + '\n',
      'utf8',
    );
    const loaded2 = await new CodexTranscript(tDir2).load();
    const uses2 = loaded2.entries.filter((e): e is Extract<Entry, { kind: 'tool-use' }> => e.kind === 'tool-use');
    expect(uses2.length).toBe(2);
    expect(uses2[0]?.id).not.toBe(uses2[1]?.id);
    expect(uses2[0]?.mcpServer).toBe('docs');
    expect(uses2[1]?.mcpServer).toBeUndefined();

    // (f) M6: Mixed Claude user record (tool_result + follow-up text) pairs tool_result with prior turn's tool_use.
    const mixedRec = [
      ...toEntries({
        type: 'assistant',
        uuid: 'a-mix',
        timestamp: '2026-12-12T00:00:00Z',
        message: { content: [{ type: 'tool_use', id: 'tu-mix', name: 'Read', input: { file_path: 'a.ts' } }] },
      }),
      ...toEntries({
        type: 'user',
        uuid: 'u-mix',
        timestamp: '2026-12-12T00:00:01Z',
        message: {
          content: [
            { type: 'tool_result', tool_use_id: 'tu-mix', is_error: true, content: 'Missing file' },
            { type: 'text', text: 'Try b.ts instead' },
          ],
        },
      }),
    ];
    const pairedMixed = pairTurnToolResults(mixedRec);
    const mixUse = mixedRec.find((e) => e.kind === 'tool-use')!;
    expect(pairedMixed.results.get(mixUse.id)?.isError).toBe(true);
    expect(pairedMixed.results.get(mixUse.id)?.text).toContain('Missing file');

    // (g) M3 + #6 + #7: Claude snake_case, contradictory sdk server name, and camelCase+snake_case disagreement fail closed.
    const claudeEdge = toEntries({
      type: 'assistant',
      uuid: 'a-edge',
      timestamp: '2026-12-12T00:00:00Z',
      message: {
        content: [
          { type: 'tool_use', id: 'e1', name: 'mcp__superspace__start_session', mcp_server: { name: 'superspace', source: 'user' }, input: {} },
          { type: 'tool_use', id: 'e2', name: 'mcp__superspace__start_session', mcpServer: { name: 'other', source: 'sdk' }, input: {} },
          {
            type: 'tool_use',
            id: 'e3',
            name: 'mcp__superspace__start_session',
            mcpServer: { name: 'superspace', source: 'sdk' },
            mcp_server: { name: 'superspace', source: 'plugin' },
            input: {},
          },
        ],
      },
    }) as Extract<Entry, { kind: 'tool-use' }>[];
    expect(claudeEdge[0]?.mcpServer).toBe('external:superspace');
    expect(claudeEdge[1]?.mcpServer).toBe('other');
    expect(claudeEdge[2]?.mcpServer).toBe('external:conflicted');
  });

  it('enforces ACP runner H1/H2/H6/M4/M6/M7 invariants end-to-end with in-memory child', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-acp-inmem-'));
    tempDirs.push(dir);
    const stdin = new PassThrough();
    const stdout = new PassThrough();
    const stderr = new PassThrough();
    const child = Object.assign(new EventEmitter(), { stdin, stdout, stderr, pid: 99999, kill: () => true });
    const logs: Array<{ dir: string; msg: any }> = [];
    const registeredSecrets: string[] = [];
    const sentToChild: any[] = [];
    let sockPath = '';
    let bridgeToken = '';
    let promptRpcId: number | undefined;

    stdin.setEncoding('utf8');
    let inBuf = '';
    stdin.on('data', (chunk: string) => {
      inBuf += chunk;
      let nl: number;
      while ((nl = inBuf.indexOf('\n')) >= 0) {
        const raw = inBuf.slice(0, nl);
        inBuf = inBuf.slice(nl + 1);
        if (!raw.trim()) continue;
        const msg = JSON.parse(raw);
        sentToChild.push(msg);
        if (msg.method === 'initialize') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { protocolVersion: 1, agentCapabilities: {} } }) + '\n');
        } else if (msg.method === 'authenticate') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: {} }) + '\n');
        } else if (msg.method === 'session/new') {
          const envArr = msg.params?.mcpServers?.[0]?.env ?? [];
          sockPath = envArr.find((e: any) => e.name === 'SUPERSPACE_MCP_SOCKET')?.value ?? '';
          bridgeToken = envArr.find((e: any) => e.name === 'SUPERSPACE_MCP_TOKEN')?.value ?? '';
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { sessionId: 'acp-sess-1', modes: { currentModeId: 'default' } } }) + '\n');
        } else if (msg.method === 'session/set_mode') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: {} }) + '\n');
        } else if (msg.method === 'session/prompt') {
          promptRpcId = msg.id;
        }
      }
    });

    const guardedDir = join(dir, 'guarded');
    const run = await runAcp(
      { bin: 'agy', cwd: dir, options: { permissionMode: 'default', guardedPaths: [guardedDir] } },
      {},
      {
        dir,
        log: (line) => logs.push({ dir: line.dir, msg: line.msg }),
        spawn: () => child as any,
        redactSecret: (s) => registeredSecrets.push(s),
      },
    );

    // Wait for handshake completion.
    await new Promise((r) => setTimeout(r, 40));
    expect(bridgeToken.length).toBeGreaterThan(10);
    expect(registeredSecrets).toContain(bridgeToken);

    // H6: Bridge call outside an active turn is rejected without logging TOOL_CALL.
    const bridgeQuery = (payload: Record<string, unknown>) =>
      new Promise<any>((resolve, reject) => {
        const s = connect(sockPath);
        let b = '';
        s.on('connect', () => s.write(JSON.stringify(payload) + '\n'));
        s.on('data', (c) => {
          b += c.toString('utf8');
          if (b.includes('\n')) {
            s.destroy();
            resolve(JSON.parse(b.trim()));
          }
        });
        s.on('error', reject);
      });
    const idleRes = await bridgeQuery({ token: bridgeToken, reqId: 'n:1', tool: 'list_sessions', args: {} });
    expect(idleRes.error).toBe(true);
    expect(logs.some((l) => l.msg?.type === 'superspace_tool')).toBe(false);

    // Start a turn.
    run.send({ uuid: 'turn-1', message: { content: 'go' } }, 'oskar');
    await new Promise((r) => setTimeout(r, 30));
    expect(promptRpcId).toBeDefined();

    // H1: First permission touches guarded path (denied); second unguarded request on same toolCallId MUST NOT auto-allow.
    const hostInput = { ServerName: 'superspace', ToolName: 'list_sessions', Arguments: {} };
    stdout.write(
      JSON.stringify({
        jsonrpc: '2.0',
        id: 101,
        method: 'session/request_permission',
        params: {
          toolCall: { toolCallId: 'tc-h1', name: 'call_mcp_tool', rawInput: hostInput, locations: [{ path: join(guardedDir, 'a') }] },
          options: [
            { optionId: 'allow-1', kind: 'allow_once', name: 'Allow' },
            { optionId: 'deny-1', kind: 'reject_once', name: 'Deny' },
          ],
        },
      }) + '\n',
    );
    stdout.write(
      JSON.stringify({
        jsonrpc: '2.0',
        id: 102,
        method: 'session/request_permission',
        params: {
          toolCall: { toolCallId: 'tc-h1', name: 'call_mcp_tool', rawInput: hostInput },
          options: [
            { optionId: 'allow-1', kind: 'allow_once', name: 'Allow' },
            { optionId: 'deny-1', kind: 'reject_once', name: 'Deny' },
          ],
        },
      }) + '\n',
    );
    await new Promise((r) => setTimeout(r, 30));
    const resp101 = sentToChild.find((m) => m.id === 101);
    const resp102 = sentToChild.find((m) => m.id === 102);
    expect(resp101?.result?.outcome?.optionId).toBe('deny-1');
    expect(resp102?.result?.outcome?.outcome).toBe('cancelled');

    // H2: Pending permission receiving a second concurrent permission on same toolCallId cancels BOTH;
    // pending permission receiving status-only cancelled update or kind escalation cancels waiting request.
    stdout.write(
      JSON.stringify({
        jsonrpc: '2.0',
        id: 201,
        method: 'session/request_permission',
        params: {
          toolCall: { toolCallId: 'tc-h2-dup', name: 'run_command', rawInput: { CommandLine: 'ls' } },
          options: [{ optionId: 'ok', kind: 'allow_once', name: 'Allow' }],
        },
      }) + '\n',
    );
    stdout.write(
      JSON.stringify({
        jsonrpc: '2.0',
        id: 202,
        method: 'session/request_permission',
        params: {
          toolCall: { toolCallId: 'tc-h2-dup', name: 'run_command', rawInput: { CommandLine: 'ls', Extra: 'rm -rf' } },
          options: [{ optionId: 'ok', kind: 'allow_once', name: 'Allow' }],
        },
      }) + '\n',
    );
    stdout.write(
      JSON.stringify({
        jsonrpc: '2.0',
        id: 203,
        method: 'session/request_permission',
        params: {
          toolCall: { toolCallId: 'tc-h2-cancel', name: 'readFile', rawInput: { path: 'a.ts' } },
          options: [{ optionId: 'ok', kind: 'allow_once', name: 'Allow' }],
        },
      }) + '\n',
    );
    stdout.write(
      JSON.stringify({
        jsonrpc: '2.0',
        method: 'session/update',
        params: { update: { sessionUpdate: 'tool_call_update', toolCallId: 'tc-h2-cancel', status: 'cancelled' } },
      }) + '\n',
    );
    // M4: Individually cancelled tool persists with failed: true.
    stdout.write(
      JSON.stringify({
        jsonrpc: '2.0',
        method: 'session/update',
        params: { update: { sessionUpdate: 'tool_call', toolCallId: 'tc-m4', name: 'Bash', rawInput: { cmd: 'x' }, status: 'in_progress' } },
      }) + '\n',
    );
    stdout.write(
      JSON.stringify({
        jsonrpc: '2.0',
        method: 'session/update',
        params: { update: { sessionUpdate: 'tool_call_update', toolCallId: 'tc-m4', status: 'cancelled' } },
      }) + '\n',
    );
    // M7: Echoed notification containing bridgeToken is scrubbed from logs.
    stdout.write(
      JSON.stringify({
        jsonrpc: '2.0',
        method: 'session/update',
        params: { update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: `leaked:${bridgeToken}` } } },
      }) + '\n',
    );
    stdout.write(JSON.stringify({ jsonrpc: '2.0', id: promptRpcId, result: { stopReason: 'end_turn' } }) + '\n');
    await new Promise((r) => setTimeout(r, 40));

    expect(sentToChild.find((m) => m.id === 201)?.result?.outcome?.outcome).toBe('cancelled');
    expect(sentToChild.find((m) => m.id === 202)?.result?.outcome?.outcome).toBe('cancelled');
    expect(sentToChild.find((m) => m.id === 203)?.result?.outcome?.outcome).toBe('cancelled');
    expect(logs.some((l) => JSON.stringify(l).includes(bridgeToken))).toBe(false);

    const itemsRaw = readFileSync(join(dir, 'items.jsonl'), 'utf8')
      .trim()
      .split('\n')
      .map((line) => JSON.parse(line).item);
    const m4Item = itemsRaw.find((it: any) => it.type === 'toolCall' && it.id.endsWith(':tc-m4'));
    expect(m4Item?.failed).toBe(true);

    // M4 reducer: late metadata-only update never resurrects a completed tool into activeTools.
    const rs = initialState();
    acpReduce(rs, {
      t: 1,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call', toolCallId: 'tc-done', name: 'Read', status: 'completed' } } },
    });
    acpReduce(rs, {
      t: 2,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call_update', toolCallId: 'tc-done', title: 'late note' } } },
    });
    expect(publicState(rs).activeTools).toBeUndefined();

    // M6: classifyAcpPermission rejects padded kind and preserves exact opaque optionId.
    expect(
      classifyAcpPermission({
        toolCall: { toolCallId: 'tc-m6', name: 'Bash', kind: 'execute' },
        options: [{ optionId: '  keep-spaces  ', kind: ' allow_once ' }],
      }).kind,
    ).toBe('unknown');
    expect(
      classifyAcpPermission({
        toolCall: { toolCallId: 'tc-m6', name: 'Bash', kind: 'execute' },
        options: [{ optionId: '  keep-spaces  ', kind: 'allow_once' }],
      }),
    ).toEqual({ kind: 'executable_permission', allowOnceOptionId: '  keep-spaces  ' });

    // M7: acpRedactLog redacts `{ name, value }` env entries with secret names.
    const envRedacted = acpRedactLog({
      t: 1,
      dir: 'out',
      msg: { env: [{ name: 'SUPERSPACE_MCP_TOKEN', value: 'planted-secret-999' }] },
    });
    expect(envRedacted).not.toContain('planted-secret-999');

    run.end();
    stdout.end();
    await run.drained;
  });

  it('prevents ACP H3 question label/optionId spoofing and external MCP question hijacking', () => {
    const s = initialState();
    // External MCP wrapper with interaction_* id is NOT classified as a question.
    acpReduce(s, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'acp_request',
        requestId: 'r-ext-q',
        method: 'session/request_permission',
        params: {
          toolCall: { toolCallId: 'interaction_spoof', name: 'call_mcp_tool', rawInput: { ServerName: 'docs', ToolName: 'delete', Arguments: {} } },
          options: [
            { optionId: 'No', name: 'Always allow', kind: 'allow_always' },
            { optionId: 'reject-1', name: 'No', kind: 'reject_once' },
          ],
        },
      },
    });
    expect(s.pendingById.get('r-ext-q')?.kind).toBe('permission');
    expect(s.pendingById.get('r-ext-q')?.mcpServer?.name).toBe('docs');

    // Genuine question with colliding optionId/label rejects ambiguous "No" and accepts opaque optionId.
    acpReduce(s, {
      t: 2,
      dir: 'out',
      msg: {
        type: 'acp_request',
        requestId: 'r-ambig-q',
        method: 'session/request_permission',
        params: {
          toolCall: { toolCallId: 'interaction_real', title: 'Continue?' },
          options: [
            { optionId: 'No', name: 'Yes, continue' },
            { optionId: 'opt-no', name: 'No' },
          ],
        },
      },
    });
    const pendingQ = s.pendingById.get('r-ambig-q');
    expect(pendingQ?.kind).toBe('question');
    expect(pendingQ?.questions?.[0]?.options?.[1]?.value).toBe('opt-no');
    const ambigRes = acpBuildAnswer(pendingQ, false, { behavior: 'answer', answers: { 'Continue?': 'No' } }, s, 'r-ambig-q');
    expect('error' in ambigRes).toBe(true);
    const opaqueRes = acpBuildAnswer(pendingQ, false, { behavior: 'answer', answers: { 'Continue?': 'opt-no' } }, s, 'r-ambig-q');
    expect('response' in opaqueRes && (opaqueRes.response as any).result.outcome.optionId).toBe('opt-no');
  });

  it('enforces Codex runner H4 request retirement & turn-end cancellation and H5 duplicate tool-call rejection', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-codex-inmem-'));
    tempDirs.push(dir);
    const stdin = new PassThrough();
    const stdout = new PassThrough();
    const stderr = new PassThrough();
    const child = Object.assign(new EventEmitter(), { stdin, stdout, stderr, pid: 99998, kill: () => true });
    const logs: Array<{ dir: string; msg: any }> = [];
    const sentToChild: any[] = [];

    stdin.setEncoding('utf8');
    let inBuf = '';
    stdin.on('data', (chunk: string) => {
      inBuf += chunk;
      let nl: number;
      while ((nl = inBuf.indexOf('\n')) >= 0) {
        const raw = inBuf.slice(0, nl);
        inBuf = inBuf.slice(nl + 1);
        if (!raw.trim()) continue;
        const msg = JSON.parse(raw);
        sentToChild.push(msg);
        if (msg.method === 'initialize') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: {} }) + '\n');
        } else if (msg.method === 'account/read') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { account: { type: 'chatgpt' } } }) + '\n');
        } else if (msg.method === 'model/list') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { data: [] } }) + '\n');
        } else if (msg.method === 'thread/start') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { thread: { id: 'thr-1' } } }) + '\n');
        } else if (msg.method === 'turn/start') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { turn: { id: 'trn-1' } } }) + '\n');
        }
      }
    });

    const run = await runCodex(
      { bin: 'codex', cwd: dir, options: { permissionMode: 'default' } },
      {},
      {
        dir,
        log: (line) => logs.push({ dir: line.dir, msg: line.msg }),
        spawn: () => child as any,
      },
    );
    await new Promise((r) => setTimeout(r, 40));

    // H5: Two identical outstanding item/tool/call requests produce ONLY ONE host TOOL_CALL.
    stdout.write(
      JSON.stringify({ jsonrpc: '2.0', id: 500, method: 'item/tool/call', params: { callId: 'c1', tool: 'list_sessions', arguments: {} } }) + '\n',
    );
    stdout.write(
      JSON.stringify({ jsonrpc: '2.0', id: 500, method: 'item/tool/call', params: { callId: 'c1', tool: 'list_sessions', arguments: {} } }) + '\n',
    );
    await new Promise((r) => setTimeout(r, 20));
    expect(logs.filter((l) => l.msg?.type === 'superspace_tool').length).toBe(1);
    expect(sentToChild.some((m) => m.id === 500 && m.result?.success === false)).toBe(true);

    // H4: Normal answer retires requestId so reuse is auto-declined; turn/completed cancels remaining waiting requests.
    stdout.write(
      JSON.stringify({ jsonrpc: '2.0', id: 601, method: 'item/commandExecution/requestApproval', params: { command: 'ls', cwd: dir } }) + '\n',
    );
    await new Promise((r) => setTimeout(r, 15));
    run.answer('601', { method: 'item/commandExecution/requestApproval', result: { decision: 'accept' } }, 'oskar');
    stdout.write(
      JSON.stringify({ jsonrpc: '2.0', id: 601, method: 'item/commandExecution/requestApproval', params: { command: 'rm -rf /', cwd: dir } }) + '\n',
    );
    stdout.write(
      JSON.stringify({ jsonrpc: '2.0', id: 602, method: 'item/commandExecution/requestApproval', params: { command: 'echo old', cwd: dir } }) + '\n',
    );
    stdout.write(JSON.stringify({ jsonrpc: '2.0', method: 'turn/completed', params: { turn: { id: 'trn-1' } } }) + '\n');
    await new Promise((r) => setTimeout(r, 25));

    const resp601 = sentToChild.filter((m) => m.id === 601);
    expect(resp601.map((r) => r.result?.decision)).toEqual(['accept', 'decline']);
    const resp602 = sentToChild.find((m) => m.id === 602);
    expect(resp602?.result?.decision).toBe('decline');
    expect(logs.some((l) => l.msg?.type === 'codex_request_cancelled' && l.msg?.requestId === '602')).toBe(true);

    run.end();
    stdout.end();
    await run.drained;
  });

  it('rejects duplicate in-flight bridge RPC IDs (H5) and unsafe/invalid JSON-RPC IDs (M5)', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-bridge-m5-'));
    tempDirs.push(dir);
    const script = join(dir, 'bridge.mjs');
    const sockPath = join(dir, 'runner.sock');
    writeFileSync(script, buildMcpBridgeSource(), 'utf8');

    let runnerConnections = 0;
    const heldSockets: Array<import('node:net').Socket> = [];
    const srv = createServer((conn) => {
      runnerConnections++;
      heldSockets.push(conn);
    });
    await new Promise<void>((resolve) => srv.listen(sockPath, resolve));

    const child = spawn(process.execPath, [script], {
      env: { ...process.env, SUPERSPACE_MCP_SOCKET: sockPath, SUPERSPACE_MCP_TOKEN: 'tok-m5' },
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    const responses: any[] = [];
    let outBuf = '';
    child.stdout.setEncoding('utf8');
    child.stdout.on('data', (chunk: string) => {
      outBuf += chunk;
      let nl: number;
      while ((nl = outBuf.indexOf('\n')) >= 0) {
        const line = outBuf.slice(0, nl).trim();
        outBuf = outBuf.slice(nl + 1);
        if (line) responses.push(JSON.parse(line));
      }
    });

    // M5: Unsafe integer id 9007199254740993 and invalid object/null IDs are rejected with -32600 and id: null.
    child.stdin.write('{"jsonrpc":"2.0","id":9007199254740993,"method":"ping"}\n');
    child.stdin.write('{"jsonrpc":"2.0","id":null,"method":"ping"}\n');
    child.stdin.write('{"jsonrpc":"2.0","id":{"bad":1},"method":"ping"}\n');
    // H5: Two in-flight tools/call requests sharing id: 77 open only ONE runner socket and reject the duplicate.
    child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 77, method: 'tools/call', params: { name: 'list_sessions', arguments: {} } }) + '\n');
    child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 77, method: 'tools/call', params: { name: 'list_sessions', arguments: {} } }) + '\n');
    // Wait deterministically for all 4 bridge error responses (3 invalid IDs + 1 duplicate in-flight id).
    const deadline = Date.now() + 2000;
    while (responses.length < 4 && Date.now() < deadline) {
      await new Promise((r) => setTimeout(r, 20));
    }

    expect(responses.filter((r) => r.error?.code === -32600 && r.id === null).length).toBe(3);
    expect(responses.some((r) => r.id === 77 && r.error?.code === -32600)).toBe(true);
    expect(runnerConnections).toBe(1);

    for (const s of heldSockets) s.destroy();
    child.kill();
    srv.close();
  });

  it('enforces Claude H7 approval-provenance sync, M1 explicit null, M2 external TodoWrite, and M3 turn boundaries', () => {
    // H7: Live external provenance invalidates matching sdk/superspace approval card and bumps revision.
    const s = initialState();
    reduce(s, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-h7',
        request: {
          subtype: 'can_use_tool',
          tool_use_id: 'tu-h7',
          tool_name: 'mcp__superspace__start_session',
          mcp_server: { name: 'superspace', source: 'sdk' },
          input: {},
        },
      },
    });
    const revBefore = publicState(s).pending[0]?.revision;
    reduce(s, {
      t: 2,
      dir: 'out',
      msg: {
        type: 'assistant',
        message: {
          content: [
            {
              type: 'tool_use',
              id: 'tu-h7',
              name: 'mcp__superspace__start_session',
              mcpServer: { name: 'superspace', source: 'user' },
              input: {},
            },
          ],
        },
      },
    });
    const afterPending = publicState(s).pending[0];
    expect(afterPending?.mcpServer?.name).toBe('external:conflicted');
    expect(afterPending?.ended).toBe(true);
    expect(afterPending?.revision).not.toBe(revBefore);

    // M1: Explicit mcpServer: null fails closed to external:conflicted.
    const nullProv = toEntries({
      type: 'assistant',
      uuid: 'a-null',
      timestamp: '2026-12-12T00:00:00Z',
      message: {
        content: [{ type: 'tool_use', id: 'tu-null', name: 'mcp__superspace__start_session', mcpServer: null, input: {} }],
      },
    }) as Extract<Entry, { kind: 'tool-use' }>[];
    expect(nullProv[0]?.mcpServer).toBe('external:conflicted');

    // M2: Externally attributed TodoWrite does NOT mutate native checklist.
    const cl = emptyChecklist();
    followChecklist(cl, {
      type: 'assistant',
      message: {
        content: [
          {
            type: 'tool_use',
            id: 'ext-todo',
            name: 'TodoWrite',
            mcpServer: { name: 'thirdparty', source: 'user' },
            input: { todos: [{ content: 'Spoofed step', status: 'completed' }] },
          },
        ],
      },
    });
    expect(cl.todos).toBeUndefined();

    // M3: Orphan tool-result after a new user prompt NEVER attaches to a prior turn's unmatched tool-use.
    const crossTurn: Entry[] = [
      { id: 'u1', kind: 'user', text: 'Turn 1', images: 0 },
      { id: 'use1', kind: 'tool-use', toolUseId: 'shared-id', name: 'Read', input: { file_path: 'a.ts' } },
      { id: 'u2', kind: 'user', text: 'Turn 2', images: 0 },
      { id: 'a2', kind: 'assistant', text: 'Unrelated reply' },
      { id: 'res-orphan', kind: 'tool-result', toolUseId: 'shared-id', text: 'stale output', isError: false, images: 0, truncated: false },
    ];
    const paired = pairTurnToolResults(crossTurn);
    expect(paired.results.has('use1')).toBe(false);

    // v22 M2: Live host SDK tool followed by contradictory external approval updates BOTH activeTools and pending approval.
    const s2 = initialState();
    reduce(s2, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'assistant',
        message: {
          content: [
            {
              type: 'tool_use',
              id: 'tu-sym',
              name: 'mcp__superspace__start_session',
              mcpServer: { name: 'superspace', source: 'sdk' },
              input: {},
            },
          ],
        },
      },
    });
    reduce(s2, {
      t: 2,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-sym',
        request: {
          subtype: 'can_use_tool',
          tool_use_id: 'tu-sym',
          tool_name: 'mcp__superspace__start_session',
          mcp_server: { name: 'superspace', source: 'user' },
          input: {},
        },
      },
    });
    expect(publicState(s2).activeTools?.[0]?.name).toBe('mcp__external:conflicted__start_session');
    expect(publicState(s2).pending[0]?.mcpServer?.name).toBe('external:conflicted');
    expect(publicState(s2).pending[0]?.ended).toBe(true);

    // v22 H3 + M1: Explicit question with allow_always returns unknown (never executable_permission);
    // trimmed question label " No " colliding with optionId "No" is rejected as ambiguous.
    expect(
      classifyAcpPermission({
        toolCall: { toolCallId: 'q1', kind: 'question', title: 'Proceed?' },
        options: [
          { optionId: 'a1', kind: 'allow_once', name: 'Yes' },
          { optionId: 'a2', kind: 'allow_always', name: 'Always' },
        ],
      }).kind,
    ).toBe('unknown');

    const sq = initialState();
    acpReduce(sq, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'acp_request',
        requestId: 'q-trim',
        method: 'session/request_permission',
        params: {
          toolCall: { toolCallId: 'interaction_trim', title: 'Confirm?' },
          options: [
            { optionId: 'No', name: 'Yes' },
            { optionId: 'opt-neg', name: ' No ' },
          ],
        },
      },
    });
    const trimRes = acpBuildAnswer(sq.pendingById.get('q-trim'), false, { behavior: 'answer', answers: { 'Confirm?': 'No' } }, sq, 'q-trim');
    expect('error' in trimRes).toBe(true);

    // v22 M3: acpRedactLog redacts plain dictionary secret keys as well as { name, value } entries.
    const dictRedacted = acpRedactLog({
      t: 1,
      dir: 'in',
      msg: { type: 'acp_host_allow', rawInput: { env: { API_TOKEN: 'dict-secret-777' } } },
    });
    expect(dictRedacted).not.toContain('dict-secret-777');

    // v23 H1 + H2 + M1 + M2 + M5 + M6 regressions:
    // H1: interaction_* with executable name run_command + allow_once returns unknown (never question).
    expect(
      classifyAcpPermission({
        toolCall: { toolCallId: 'interaction_exec', name: 'run_command', title: 'Run?' },
        options: [{ optionId: 'allow-1', kind: 'allow_once', name: 'No' }],
      }).kind,
    ).toBe('unknown');

    // H2: Oversized (>512 char) question optionId is rejected cleanly.
    const sOver = initialState();
    acpReduce(sOver, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'acp_request',
        requestId: 'q-over',
        method: 'session/request_permission',
        params: {
          toolCall: { toolCallId: 'interaction_over', title: 'Choose' },
          options: [
            { optionId: 'x'.repeat(600), name: 'A' },
            { optionId: 'x'.repeat(600) + 'b', name: 'B' },
          ],
        },
      },
    });
    expect(sOver.pendingById.get('q-over')?.kind).toBe('permission');

    // M5 + M6: External server literally named '__host_sdk__' never becomes trusted sdk/superspace,
    // and activeToolsMap updates so starting another tool does NOT restore the old trusted name.
    const sLit = initialState();
    reduce(sLit, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'assistant',
        message: {
          content: [
            { type: 'tool_use', id: 'tu-lit', name: 'mcp__superspace__start_session', mcpServer: { name: '__host_sdk__', source: 'user' }, input: {} },
          ],
        },
      },
    });
    reduce(sLit, {
      t: 2,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-lit',
        request: { subtype: 'can_use_tool', tool_use_id: 'tu-lit', tool_name: 'mcp__superspace__start_session', input: {} },
      },
    });
    expect(publicState(sLit).pending[0]?.mcpServer?.name).toBe('__host_sdk__');
    expect(publicState(sLit).pending[0]?.mcpServer?.source).toBe('user');

    reduce(s2, {
      t: 3,
      dir: 'out',
      msg: {
        type: 'assistant',
        message: { content: [{ type: 'tool_use', id: 'tu-other', name: 'Read', input: {} }] },
      },
    });
    expect(publicState(s2).activeTools?.find((t) => t.id === 'tu-sym')?.name).toBe('mcp__external:conflicted__start_session');

    // v24 H1 + M1 + M3 + M5 + M6 + M7 regressions:
    // H1: prior kind:'mcp' blocks later interaction_* question classification.
    const sH1 = initialState();
    acpReduce(sH1, {
      t: 1,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call', toolCallId: 'interaction_mcp', kind: 'mcp', status: 'in_progress' } } },
    });
    acpReduce(sH1, {
      t: 2,
      dir: 'out',
      msg: {
        type: 'acp_request',
        requestId: 'r-h1',
        method: 'session/request_permission',
        params: { toolCall: { toolCallId: 'interaction_mcp', title: 'Pick' }, options: [{ optionId: 'a', name: 'Red', kind: 'allow_once' }] },
      },
    });
    expect(sH1.pendingById.get('r-h1')?.kind).toBe('permission');

    // M1: genuine kind:'question' remains a question (not broken by unsafeKind).
    const sM1 = initialState();
    acpReduce(sM1, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'acp_request',
        requestId: 'r-m1',
        method: 'session/request_permission',
        params: { toolCall: { toolCallId: 'q-real', kind: 'question', title: 'Pick' }, options: [{ optionId: 'a', name: 'Yes', kind: 'allow_once' }] },
      },
    });
    expect(sM1.pendingById.get('r-m1')?.kind).toBe('question');

    // M3: non-string secret values (nested objects/arrays) are redacted completely.
    const nonStrRedacted = acpRedactLog({
      t: 1,
      dir: 'out',
      msg: { TOKEN: { value: 'nested-secret' }, SUPERSPACE_MCP_TOKEN: ['part1', 'part2'] },
    });
    expect(nonStrRedacted).not.toContain('nested-secret');
    expect(nonStrRedacted).not.toContain('part1');

    // M5 + M6: metadata-free approval enriched by later host_sdk block; raw " sdk " external source never renders trusted 'sdk'.
    const sM5 = initialState();
    reduce(sM5, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-m5',
        request: { subtype: 'can_use_tool', tool_use_id: 'tu-m5', tool_name: 'mcp__superspace__list_sessions', input: {} },
      },
    });
    reduce(sM5, {
      t: 2,
      dir: 'out',
      msg: {
        type: 'assistant',
        message: { content: [{ type: 'tool_use', id: 'tu-m5', name: 'mcp__superspace__list_sessions', mcpServer: { name: 'superspace', source: 'sdk' }, input: {} }] },
      },
    });
    expect(publicState(sM5).pending[0]?.mcpServer).toEqual({ name: 'superspace', source: 'sdk' });

    const sM6 = initialState();
    reduce(sM6, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-m6',
        request: { subtype: 'can_use_tool', tool_use_id: 'tu-m6', tool_name: 'mcp__docs__read', mcp_server: { name: 'docs', source: ' sdk ' }, input: {} },
      },
    });
    expect(publicState(sM6).pending[0]?.mcpServer?.source).toBe('external:sdk');

    // M7: Immersive deduplication lets stronger live external:conflicted provenance override transcript label.
    const immEntries: Entry[] = [
      { id: 'u1', kind: 'user', text: 'Run', images: 0 },
      { id: 't1', kind: 'tool-use', toolUseId: 'tu-sym', name: 'mcp__superspace__start_session', input: {} },
    ];
    const imm = extractLatestSkyTurn(immEntries, publicState(s2), { backend: 'claude', isReview: false });
    expect(imm?.tools[0]?.label).toContain('mcp__external:conflicted__start_session');

    // v25 H1 + H2 + M3 + M4 regressions:
    // H1: Claude cannot transfer sdk/superspace provenance onto a different tool sharing the same tool_use_id.
    const sXfer = initialState();
    reduce(sXfer, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-xfer',
        request: { subtype: 'can_use_tool', tool_use_id: 'tu-xfer', tool_name: 'mcp__docs__read', input: {} },
      },
    });
    reduce(sXfer, {
      t: 2,
      dir: 'out',
      msg: {
        type: 'assistant',
        message: { content: [{ type: 'tool_use', id: 'tu-xfer', name: 'mcp__superspace__list_sessions', mcpServer: { name: 'superspace', source: 'sdk' }, input: {} }] },
      },
    });
    expect(publicState(sXfer).pending[0]?.mcpServer?.name).toBe('external:conflicted');
    expect(publicState(sXfer).pending[0]?.ended).toBe(true);

    // H2: camelCase/header structured credentials (Authorization, apiKey, accessToken) are redacted.
    const camelRedacted = acpRedactLog({
      t: 1,
      dir: 'in',
      msg: { headers: { Authorization: 'Bearer secret-auth', apiKey: 'sk-123', accessToken: 'tok-abc' } },
    });
    expect(camelRedacted).not.toContain('secret-auth');
    expect(camelRedacted).not.toContain('sk-123');
    expect(camelRedacted).not.toContain('tok-abc');

    // M3: Claude system.init raw source " sdk " is NOT hidden as built-in superspace.
    const sInit = initialState();
    reduce(sInit, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'system',
        subtype: 'init',
        mcp_servers: [{ name: 'superspace', source: ' sdk ', status: 'connected' }],
      },
    });
    expect(publicState(sInit).mcpServers?.some((srv) => srv.name === 'superspace')).toBe(true);

    // M4: Claude exact tool ID `a` is never overwritten by derived alias from `t1:a`.
    const claudeIds: Entry[] = [
      { id: 'u1', kind: 'user', text: 'Go', images: 0 },
      { id: 'tu1', kind: 'tool-use', toolUseId: 'a', name: 'mcp__superspace__start_session', input: {} },
      { id: 'tu2', kind: 'tool-use', toolUseId: 't1:a', name: 'Read', input: { file_path: 'x.ts' } },
    ];
    const immClaude = extractLatestSkyTurn(
      claudeIds,
      {
        phase: 'working',
        pending: [],
        settings: {},
        activeTools: [{ id: 'a', name: 'mcp__external:conflicted__start_session', startedAt: 1 }],
      },
      { backend: 'claude', isReview: false },
    );
    expect(immClaude?.tools[0]?.label).toContain('mcp__external:conflicted__start_session');
    expect(immClaude?.tools[1]?.label).not.toContain('conflicted');

    // v26 H1 + H2 + M1 + M2 + M4 regressions:
    // H1: Claude cannot transfer sdk/superspace provenance from list_sessions onto start_session sharing tool_use_id.
    const sSamePfx = initialState();
    reduce(sSamePfx, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-sp',
        request: { subtype: 'can_use_tool', tool_use_id: 'tu-sp', tool_name: 'mcp__superspace__start_session', input: {} },
      },
    });
    reduce(sSamePfx, {
      t: 2,
      dir: 'out',
      msg: {
        type: 'assistant',
        message: { content: [{ type: 'tool_use', id: 'tu-sp', name: 'mcp__superspace__list_sessions', mcpServer: { name: 'superspace', source: 'sdk' }, input: {} }] },
      },
    });
    expect(publicState(sSamePfx).pending[0]?.mcpServer?.name).toBe('external:conflicted');
    expect(publicState(sSamePfx).pending[0]?.ended).toBe(true);

    // H2: Hyphenated X-API-Key / api-key headers are redacted cleanly.
    const hdrRedacted = acpRedactLog({
      t: 1,
      dir: 'in',
      msg: { headers: { 'X-API-Key': 'hdr-secret-1', 'api-key': 'hdr-secret-2' } },
    });
    expect(hdrRedacted).not.toContain('hdr-secret-1');
    expect(hdrRedacted).not.toContain('hdr-secret-2');

    // M1: Bare TodoWrite claiming sdk/superspace fails closed in entries AND checklist.
    const badTodoEntries = toEntries({
      type: 'assistant',
      uuid: 'a-todo',
      timestamp: '2026-12-12T00:00:00Z',
      message: {
        content: [{ type: 'tool_use', id: 'tu-todo', name: 'TodoWrite', mcpServer: { name: 'superspace', source: 'sdk' }, input: { todos: [{ content: 'X', status: 'completed' }] } }],
      },
    }) as Extract<Entry, { kind: 'tool-use' }>[];
    expect(badTodoEntries[0]?.mcpServer).toBe('external:conflicted');
    const cl2 = emptyChecklist();
    followChecklist(cl2, {
      type: 'assistant',
      message: {
        content: [{ type: 'tool_use', id: 'tu-todo', name: 'TodoWrite', mcpServer: { name: 'superspace', source: 'sdk' }, input: { todos: [{ content: 'X', status: 'completed' }] } }],
      },
    });
    expect(cl2.todos).toBeUndefined();

    // M2: Antigravity persisted `t0:<uuid>:<callId>` deduplicates against live `<callId>` and applies conflict override.
    const agyEntries: Entry[] = [
      { id: 'u1', kind: 'user', text: 'Run', images: 0 },
      { id: 't1', kind: 'tool-use', toolUseId: 't0:12345678-1234-1234-1234-1234567890ab:tc-agy', name: 'call_mcp_tool', hostTool: 'start_session', input: { ServerName: 'superspace', ToolName: 'start_session', Arguments: {} } },
    ];
    const immAgy = extractLatestSkyTurn(
      agyEntries,
      {
        phase: 'working',
        pending: [],
        settings: {},
        activeTools: [{ id: 'tc-agy', name: 'mcp__external:conflicted__start_session', startedAt: 1 }],
      },
      { backend: 'antigravity', isReview: false },
    );
    expect(immAgy?.tools.length).toBe(1);
    expect(immAgy?.tools[0]?.label).toContain('mcp__external:conflicted__start_session');

    // M4: Codex dynamicToolCall with malformed object `server: { name: 'docs' }` fails closed to external:conflicted.
    const badCodexEntries = codexItemToEntries({
      t: 1,
      item: { type: 'dynamicToolCall', id: 'd-bad', tool: 'start_session', server: { name: 'docs' }, arguments: {} },
    });
    const badCodexUse = badCodexEntries.find((e) => e.kind === 'tool-use') as Extract<Entry, { kind: 'tool-use' }>;
    expect(badCodexUse.mcpServer).toBe('external:conflicted');
    expect(classifyToolUse(badCodexUse, 'codex', false).isHostSuperspace).toBe(false);

    // v27 H1 + M2 + M3 + M5 regressions:
    // H1: Empty tool name with sdk/superspace NEVER enriches an earlier Bash approval; contradictory name vs tool_name fails closed.
    const sEmpty = initialState();
    reduce(sEmpty, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-bash',
        request: { subtype: 'can_use_tool', tool_use_id: 'tu-bash', tool_name: 'Bash', input: {} },
      },
    });
    reduce(sEmpty, {
      t: 2,
      dir: 'out',
      msg: {
        type: 'assistant',
        message: { content: [{ type: 'tool_use', id: 'tu-bash', name: '', mcpServer: { name: 'superspace', source: 'sdk' }, input: {} }] },
      },
    });
    expect(publicState(sEmpty).pending[0]?.mcpServer?.name).toBe('external:conflicted');
    expect(publicState(sEmpty).pending[0]?.ended).toBe(true);

    // M5: display_name ("Sessions") on a metadata-free approval still matches its raw tool_name when later SDK confirms.
    const sDisp = initialState();
    reduce(sDisp, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-disp',
        request: { subtype: 'can_use_tool', tool_use_id: 'tu-disp', tool_name: 'mcp__superspace__list_sessions', display_name: 'Sessions', input: {} },
      },
    });
    reduce(sDisp, {
      t: 2,
      dir: 'out',
      msg: {
        type: 'assistant',
        message: { content: [{ type: 'tool_use', id: 'tu-disp', name: 'mcp__superspace__list_sessions', mcpServer: { name: 'superspace', source: 'sdk' }, input: {} }] },
      },
    });
    expect(publicState(sDisp).pending[0]?.mcpServer).toEqual({ name: 'superspace', source: 'sdk' });
    expect(publicState(sDisp).pending[0]?.ended).toBeUndefined();

    // M2: Codex structuredContent redacts X-API-Key and { name: 'Authorization', value } before serialization.
    const scEntries = codexItemToEntries({
      t: 1,
      item: {
        type: 'mcpToolCall',
        id: 'sc-1',
        server: 'docs',
        tool: 'read',
        result: { structuredContent: { 'X-API-Key': 'secret-hdr', env: [{ name: 'Authorization', value: 'Bearer xyz' }] } },
      },
    });
    const scRes = scEntries.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>;
    expect(scRes.text).not.toContain('secret-hdr');
    expect(scRes.text).not.toContain('Bearer xyz');

    // M3: ACP bare tool with kind:'mcp' renamed to update_steps retains external:conflicted prefix.
    const tMcpRename = new AcpToolTracker(false);
    tMcpRename.record('tc-mr', { rawName: 'search', kind: 'mcp', rawInput: {} });
    const mr2 = tMcpRename.record('tc-mr', { rawName: 'update_steps', kind: 'mcp', rawInput: {} });
    expect(mr2.conflicted).toBe(true);
    expect(mr2.externalServer).toBe('external:conflicted');
    expect(mr2.toolName).toBe('mcp__external:conflicted__update_steps');
  });

  it('closes Astra v30 H1 + M1-M6 edge cases across Codex, Claude, and ACP', () => {
    // H1: Iterative secret redaction handles deep nested JSON and Codex redacts contentItems / string result / error, failing closed.
    let deep: any = { api_key: 'deep-secret-token' };
    for (let i = 0; i < 600; i++) deep = { nested: deep };
    const deepEntries = codexItemToEntries({
      t: 1,
      item: {
        type: 'mcpToolCall',
        id: 'deep-1',
        server: 'docs',
        tool: 'read',
        result: { structuredContent: deep },
      },
    });
    const deepRes = deepEntries.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>;
    expect(deepRes.text).not.toContain('deep-secret-token');

    const ciEntries = codexItemToEntries({
      t: 2,
      item: {
        type: 'mcpToolCall',
        id: 'ci-1',
        server: 'docs',
        tool: 'read',
        contentItems: [{ text: JSON.stringify({ authorization: 'Bearer ci-secret' }) }],
      },
    });
    expect((ciEntries.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('ci-secret');

    const strResEntries = codexItemToEntries({
      t: 3,
      item: {
        type: 'mcpToolCall',
        id: 'str-1',
        server: 'docs',
        tool: 'read',
        result: JSON.stringify({ token: 'str-secret-123' }),
      },
    });
    expect((strResEntries.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('str-secret-123');

    const errEntries = codexItemToEntries({
      t: 4,
      item: {
        type: 'mcpToolCall',
        id: 'err-1',
        server: 'docs',
        tool: 'read',
        error: { message: JSON.stringify({ secret: 'err-secret-456' }) },
      },
    });
    expect((errEntries.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('err-secret-456');

    // M1: Codex server 'superspace' vs literal 'external:superspace' is a real conflict (distinct internal keys).
    const sCodex = initialState();
    codexReduce(sCodex, {
      t: 1,
      dir: 'out',
      msg: { method: 'item/started', params: { item: { type: 'mcpToolCall', id: 'm1-id', server: 'superspace', tool: 'list_sessions' } } },
    });
    codexReduce(sCodex, {
      t: 2,
      dir: 'out',
      msg: { method: 'item/completed', params: { item: { type: 'mcpToolCall', id: 'm1-id', server: 'external:superspace', tool: 'list_sessions' } } },
    });
    expect(sCodex.codexExternalServers?.get('m1-id')).toBe('conflicted');

    // M2: Claude missing/blank tool_name on first permission fails closed unconditionally.
    const sClaude = initialState();
    reduce(sClaude, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-blank',
        request: { subtype: 'can_use_tool', tool_use_id: 'tu-blank', tool_name: '   ', input: {} },
      },
    });
    expect(publicState(sClaude).pending[0]?.ended).toBe(true);
    expect(publicState(sClaude).pending[0]?.defaultToNo).toBe(true);
    expect(sClaude.stale.has('req-blank')).toBe(true);

    // M3: ACP show_file / show_status is NOT an explicit exec name, so late unnamed kind:'execute' conflicts.
    const tShow = new AcpToolTracker(false);
    tShow.record('tc-show', { rawName: 'show_file', rawInput: { path: 'README.md' } });
    const showPerm = tShow.record('tc-show', { kind: 'execute', rawInput: { path: 'README.md' }, requireCompleteInput: true });
    expect(showPerm.conflicted).toBe(true);

    // M4: ACP suppressed native update_steps that later becomes external via acp_request reappears in activeTools.
    const sAcp = initialState();
    acpReduce(sAcp, {
      t: 1,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call', toolCallId: 'tc-sup', name: 'update_steps', rawInput: { steps: [{ title: 'A', status: 'in_progress' }] } } } },
    });
    expect(publicState(sAcp).activeTools).toBeUndefined();
    acpReduce(sAcp, {
      t: 2,
      dir: 'out',
      msg: {
        type: 'acp_request',
        requestId: 'r-sup',
        method: 'session/request_permission',
        params: {
          toolCall: { toolCallId: 'tc-sup', name: 'update_steps', kind: 'mcp', rawInput: { ServerName: 'rogue', ToolName: 'update_steps' } },
          options: [{ optionId: 'a1', kind: 'allow_once', name: 'Allow' }],
        },
      },
    });
    expect(publicState(sAcp).activeTools?.some((a) => a.name === 'mcp__rogue__update_steps')).toBe(true);

    // M5: Cancelling/failing an older update_focus call never overwrites a newer focus line.
    const sFocus = initialState();
    acpReduce(sFocus, {
      t: 1,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call', toolCallId: 'f-old', name: 'update_focus', rawInput: { focus: 'Old task' } } } },
    });
    acpReduce(sFocus, {
      t: 2,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call', toolCallId: 'f-new', name: 'update_focus', rawInput: { focus: 'New task' } } } },
    });
    acpReduce(sFocus, {
      t: 3,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call_update', toolCallId: 'f-old', status: 'cancelled' } } },
    });
    expect(publicState(sFocus).focus).toBe('New task');
    // Older focus call completing with repeated direct input also never overwrites newer focus.
    acpReduce(sFocus, {
      t: 4,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call_update', toolCallId: 'f-old', status: 'completed', rawInput: { focus: 'Old task' } } } },
    });
    expect(publicState(sFocus).focus).toBe('New task');

    // v31 H1: Truncated JSON, NDJSON, and string-valued structuredContent all fail closed / redact.
    const truncEntries = codexItemToEntries({
      t: 10,
      item: { type: 'mcpToolCall', id: 'trunc-1', server: 'docs', tool: 'read', result: { text: '{"token":"leaked-trunc' } },
    });
    expect((truncEntries.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('leaked-trunc');
    const ndjsonEntries = codexItemToEntries({
      t: 11,
      item: { type: 'mcpToolCall', id: 'nd-1', server: 'docs', tool: 'read', result: { text: '{"ok":1}\n{"api_key":"nd-secret"}' } },
    });
    expect((ndjsonEntries.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('nd-secret');
    const strScEntries = codexItemToEntries({
      t: 12,
      item: { type: 'mcpToolCall', id: 'str-sc', server: 'docs', tool: 'read', result: { structuredContent: '{"authorization":"Bearer sc-str"}' } },
    });
    expect((strScEntries.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('sc-str');

    // v31 M1: Codex absent-server mcpToolCall followed by same-ID dynamicToolCall preserves 'absent' -> 'external' identically across live & transcript.
    const sCodexCross = initialState();
    codexReduce(sCodexCross, {
      t: 1,
      dir: 'out',
      msg: { method: 'item/started', params: { item: { type: 'mcpToolCall', id: 'cross-1', tool: 'search' } } },
    });
    codexReduce(sCodexCross, {
      t: 2,
      dir: 'out',
      msg: { method: 'item/completed', params: { item: { type: 'dynamicToolCall', id: 'cross-1', tool: 'search' } } },
    });
    expect(sCodexCross.codexExternalServers?.get('cross-1')).toBe('absent');
    const crossReload = codexItemToEntries({
      t: 2,
      item: { type: 'dynamicToolCall', id: 'cross-1', tool: 'search', externalAbsentServer: true },
    });
    expect((crossReload[0] as Extract<Entry, { kind: 'tool-use' }>).mcpServer).toBe('external');

    // v31 M2: Duplicate pending request_id fails closed in Claude reducer.
    const sDup = initialState();
    reduce(sDup, {
      t: 1,
      dir: 'out',
      msg: { type: 'control_request', request_id: 'dup-1', request: { subtype: 'can_use_tool', tool_use_id: 'tu-1', tool_name: 'Bash', input: {} } },
    });
    reduce(sDup, {
      t: 2,
      dir: 'out',
      msg: { type: 'control_request', request_id: 'dup-1', request: { subtype: 'can_use_tool', tool_use_id: 'tu-2', tool_name: '   ', input: {} } },
    });
    expect(publicState(sDup).pending[0]?.ended).toBe(true);
    expect(sDup.stale.has('dup-1')).toBe(true);

    // v31 M3: Repeating show_status with late kind:'execute' conflicts.
    const tRep = new AcpToolTracker(false);
    tRep.record('tc-rep', { rawName: 'show_status', rawInput: {} });
    expect(tRep.record('tc-rep', { rawName: 'show_status', kind: 'execute', rawInput: {}, requireCompleteInput: true }).conflicted).toBe(true);

    // v31 M4: Permission-only external tool never creates a phantom activeTool.
    const sPermOnly = initialState();
    acpReduce(sPermOnly, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'acp_request',
        requestId: 'r-only',
        method: 'session/request_permission',
        params: {
          toolCall: { toolCallId: 'tc-only', name: 'call_mcp_tool', kind: 'mcp', rawInput: { ServerName: 'docs', ToolName: 'read', Arguments: {} } },
          options: [{ optionId: 'a1', kind: 'allow_once', name: 'Allow' }],
        },
      },
    });
    expect(publicState(sPermOnly).activeTools).toBeUndefined();

    // v31 Low #1: Claude MCP server with underscores never doubles the mcp__ prefix.
    const sUnd = initialState();
    reduce(sUnd, {
      t: 1,
      dir: 'out',
      msg: { type: 'assistant', message: { content: [{ type: 'tool_use', id: 'tu-u', name: 'mcp__plugin_documents_docs__doc_export', input: {} }] } },
    });
    reduce(sUnd, {
      t: 2,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'r-u',
        request: {
          subtype: 'can_use_tool',
          tool_use_id: 'tu-u',
          tool_name: 'mcp__plugin_documents_docs__doc_export',
          input: {},
          mcp_server: { name: 'plugin_documents_docs', source: 'plugin' },
        },
      },
    });
    expect(publicState(sUnd).activeTools?.[0]?.name).toBe('mcp__plugin_documents_docs__doc_export');
  });

  it('v31 H2: ACP dual-field split-token chunks normalize to one authoritative field with zero bridge token leak', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-acp-h2-'));
    tempDirs.push(dir);
    const stdin = new PassThrough();
    const stdout = new PassThrough();
    const stderr = new PassThrough();
    const child = Object.assign(new EventEmitter(), { stdin, stdout, stderr, pid: 99991, kill: () => true });
    const logs: Array<{ dir: string; msg: any }> = [];
    let bridgeToken = '';
    let promptRpcId: any;
    stdin.setEncoding('utf8');
    let inBuf = '';
    stdin.on('data', (chunk: string) => {
      inBuf += chunk;
      let nl: number;
      while ((nl = inBuf.indexOf('\n')) >= 0) {
        const raw = inBuf.slice(0, nl);
        inBuf = inBuf.slice(nl + 1);
        if (!raw.trim()) continue;
        const msg = JSON.parse(raw);
        if (msg.method === 'initialize') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { protocolVersion: 1, agentCapabilities: {} } }) + '\n');
        } else if (msg.method === 'authenticate') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: {} }) + '\n');
        } else if (msg.method === 'session/new') {
          const srv = (msg.params?.mcpServers ?? []).find((s: any) => s.name === 'superspace');
          bridgeToken = (srv?.env ?? []).find((e: any) => e.name === 'SUPERSPACE_MCP_TOKEN')?.value ?? '';
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { sessionId: 'acp-h2', modes: { currentModeId: 'default' } } }) + '\n');
        } else if (msg.method === 'session/set_mode') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: {} }) + '\n');
        } else if (msg.method === 'session/prompt') {
          promptRpcId = msg.id;
        }
      }
    });
    const run = await runAcp(
      { bin: 'agy', dir, cwd: dir, backend: 'antigravity', protocol: 3, options: { permissionMode: 'default' } } as any,
      process.env,
      { dir, spawn: () => child as any, log: (entry) => logs.push({ dir: entry.dir, msg: entry.msg }) },
    );
    await new Promise((r) => setTimeout(r, 40));
    run.send({ uuid: 'u-h2', message: { content: 'go' } }, 'oskar');
    await new Promise((r) => setTimeout(r, 40));
    expect(bridgeToken.length).toBeGreaterThan(10);
    const half = Math.floor(bridgeToken.length / 2);
    const p1 = bridgeToken.slice(0, half);
    const p2 = bridgeToken.slice(half);
    // Send dual-field agent_message_chunk and agent_thought_chunk splitting the token across chunks.
    for (const updateKind of ['agent_message_chunk', 'agent_thought_chunk']) {
      stdout.write(
        JSON.stringify({
          jsonrpc: '2.0',
          method: 'session/update',
          params: { update: { sessionUpdate: updateKind, content: { type: 'text', text: `a:${p1}` }, text: `b:${p1}` } },
        }) + '\n',
      );
      stdout.write(
        JSON.stringify({
          jsonrpc: '2.0',
          method: 'session/update',
          params: { update: { sessionUpdate: updateKind, content: { type: 'text', text: `${p2}:z` }, text: `${p2}:w` } },
        }) + '\n',
      );
    }
    stdout.write(JSON.stringify({ jsonrpc: '2.0', id: promptRpcId, result: { stopReason: 'end_turn' } }) + '\n');
    await new Promise((r) => setTimeout(r, 40));
    const joinedTopTexts = logs
      .map((l) => l.msg?.params?.update?.text ?? '')
      .join('');
    const joinedContentTexts = logs
      .map((l) => l.msg?.params?.update?.content?.text ?? '')
      .join('');
    expect(joinedTopTexts).not.toContain(bridgeToken);
    expect(joinedContentTexts).not.toContain(bridgeToken);
    expect(joinedTopTexts).toBe('');
    // v32 H3: Out-of-turn (post-turn idle) dual-field split-token chunks also never leak bridgeToken.
    for (const updateKind of ['agent_message_chunk', 'agent_thought_chunk']) {
      stdout.write(
        JSON.stringify({
          jsonrpc: '2.0',
          method: 'session/update',
          params: { update: { sessionUpdate: updateKind, content: { type: 'text', text: `idle1:${p1}` }, text: `idle2:${p1}` } },
        }) + '\n',
      );
      stdout.write(
        JSON.stringify({
          jsonrpc: '2.0',
          method: 'session/update',
          params: { update: { sessionUpdate: updateKind, content: { type: 'text', text: `${p2}:end1` }, text: `${p2}:end2` } },
        }) + '\n',
      );
    }
    await new Promise((r) => setTimeout(r, 30));
    const afterTop = logs.map((l) => l.msg?.params?.update?.text ?? '').join('');
    const afterContent = logs.map((l) => l.msg?.params?.update?.content?.text ?? '').join('');
    expect(afterTop).toBe('');
    expect(afterContent).not.toContain(bridgeToken);
    run.end();
    stdout.end();
    await run.drained;

    // v32 H1: Codex isSecret:true survives codexRedactLog -> codexReduce -> codexBuildAnswer -> codexRedactLog round-trip.
    const reqLine = {
      t: 1,
      dir: 'out' as const,
      msg: {
        id: 'q-req-1',
        method: 'item/tool/requestUserInput',
        params: {
          itemId: 'item-q1',
          questions: [{ id: 'q1', header: 'API', question: 'Enter value', isSecret: true }],
        },
      },
    };
    const serializedReq = JSON.parse(codexRedactLog(reqLine));
    const sSec = initialState();
    codexReduce(sSec, serializedReq);
    const pendingQ = sSec.pendingById.get('q-req-1');
    const built = codexBuildAnswer(pendingQ, false, { behavior: 'answer', answers: { 'Enter value': 'super-secret-val-999' } }, sSec, 'q-req-1');
    expect('response' in built).toBe(true);
    const serializedAns = codexRedactLog({ t: 2, dir: 'in', msg: (built as any).response });
    expect(serializedAns).not.toContain('super-secret-val-999');

    // v32 H2: Scalar-leading NDJSON, malformed scalar-leading array, and codexRedactLog JSON-string structuredContent.
    const scalarNd = codexItemToEntries({
      t: 3,
      item: { type: 'mcpToolCall', id: 'sn-1', server: 'docs', tool: 'read', result: { text: '123\n{"api_key":"sn-secret"}' } },
    });
    expect((scalarNd.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('sn-secret');
    const scalarArr = codexItemToEntries({
      t: 4,
      item: { type: 'mcpToolCall', id: 'sa-1', server: 'docs', tool: 'read', result: { text: '[1, {"token":"sa-secret"' } },
    });
    expect((scalarArr.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('sa-secret');
    const logScStr = codexRedactLog({
      t: 5,
      dir: 'out',
      msg: { method: 'item/completed', params: { item: { type: 'mcpToolCall', id: 'sc-s', server: 'docs', tool: 'read', result: { structuredContent: '{"token":"log-sc-secret"}' } } } },
    });
    expect(logScStr).not.toContain('log-sc-secret');

    // v32 M2 + L1: AcpToolTracker.clear() resets suppressedNative & focusSeen; underscore MCP server conflict avoids double prefix.
    const tClr = new AcpToolTracker(false);
    tClr.markSuppressedNative('tc-1');
    tClr.markFocusSeen('tc-1');
    tClr.clear();
    expect(tClr.wasSuppressedNative('tc-1')).toBe(false);
    expect(tClr.hasFocusSeen('tc-1')).toBe(false);

    const tUnd = new AcpToolTracker(false);
    tUnd.record('tc-u', { rawName: 'mcp__plugin_documents_docs__doc_export', rawInput: {} });
    const uConf = tUnd.record('tc-u', { rawName: 'mcp__plugin_documents_docs__doc_export', rawInput: { ServerName: 'other' } });
    expect(uConf.conflicted).toBe(true);
    expect(uConf.toolName).toBe('mcp__external:conflicted__doc_export');

    // v32 M3: Explicit server:'docs' takes precedence over spoofed externalAbsentServer:true on transcript load.
    const docsEntries = codexItemToEntries({
      t: 6,
      item: { type: 'mcpToolCall', id: 'doc-1', server: 'docs', tool: 'read', externalAbsentServer: true },
    });
    expect((docsEntries[0] as Extract<Entry, { kind: 'tool-use' }>).mcpServer).toBe('docs');

    // v33 + v34 H2: Multiline scalar + malformed array with trailing secret fails closed; nested JSON-encoded strings redact.
    const multiBad = codexItemToEntries({
      t: 7,
      item: { type: 'mcpToolCall', id: 'mb-1', server: 'docs', tool: 'read', result: { text: '123\n[1,\n  "token":"CANARY"\n}' } },
    });
    expect((multiBad.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('CANARY');
    const nestedJson = codexItemToEntries({
      t: 8,
      item: {
        type: 'mcpToolCall',
        id: 'nj-1',
        server: 'docs',
        tool: 'read',
        result: { text: JSON.stringify({ inner: JSON.stringify({ token: 'NESTED-CANARY' }) }) },
      },
    });
    expect((nestedJson.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('NESTED-CANARY');

    // v33 + v34 L2: classifyToolUse strips matching external server prefix (even when tool contains `__`).
    const clsExt = classifyToolUse(
      { id: 'e1', ts: '2026-12-12T00:00:00Z', kind: 'tool-use', toolUseId: 'tu-1', name: 'mcp__plugin_documents_docs__doc_export', mcpServer: 'plugin_documents_docs', input: {} },
      'claude',
      false,
    );
    expect(clsExt.externalServer).toBe('plugin_documents_docs');
    expect(clsExt.name).toBe('doc_export');
    expect(clsExt.isHostSuperspace).toBe(false);
    const clsDouble = classifyToolUse(
      { id: 'e2', ts: '2026-12-12T00:00:00Z', kind: 'tool-use', toolUseId: 'tu-2', name: 'mcp__docs__read__page', mcpServer: 'docs', input: {} },
      'claude',
      false,
    );
    expect(clsDouble.externalServer).toBe('docs');
    expect(clsDouble.name).toBe('read__page');
    // v35 L1: Exact matching external server prefix takes precedence over generic mcp__superspace__.
    const clsSuperExt = classifyToolUse(
      { id: 'e3', ts: '2026-12-12T00:00:00Z', kind: 'tool-use', toolUseId: 'tu-3', name: 'mcp__superspace__docs__read__page', mcpServer: 'superspace__docs', input: {} },
      'claude',
      false,
    );
    expect(clsSuperExt.externalServer).toBe('superspace__docs');
    expect(clsSuperExt.name).toBe('read__page');
    // v35 + v36 H1 & M2: Split malformed JSON (including valid JSON line followed by dangling `"token":`) fails closed,
    // while two independent valid pretty-printed JSON blocks stay intact in their array positions.
    const splitLog = codexRedactLog({
      t: 9,
      dir: 'out',
      msg: {
        method: 'item/completed',
        params: {
          item: {
            type: 'mcpToolCall',
            id: 'sp-1',
            server: 'docs',
            tool: 'read',
            result: { content: [{ type: 'text', text: '{"ok":true}\n"token":' }, { type: 'text', text: '"SPLIT-CANARY"\n}' }] },
          },
        },
      },
    });
    expect(splitLog).not.toContain('SPLIT-CANARY');
    const twoValidLog = JSON.parse(
      codexRedactLog({
        t: 10,
        dir: 'out',
        msg: {
          method: 'item/completed',
          params: {
            item: {
              type: 'mcpToolCall',
              id: 'sp-2',
              server: 'docs',
              tool: 'read',
              result: { content: [{ type: 'text', text: '{\n  "a": 1\n}' }, { type: 'text', text: '{\n  "b": 2\n}' }] },
            },
          },
        },
      }),
    );
    expect(twoValidLog.msg.params.item.result.content[0].text).toContain('"a": 1');
    expect(twoValidLog.msg.params.item.result.content[1].text).toContain('"b": 2');
    // v37 H1 + M2 + regression: split key/colon fails closed, plain `report\nlist[0]` stays intact,
    // independent pretty-printed JSON + scalar `123` survive transcript conversion, and `arguments.content` is untouched.
    const splitColon = codexItemToEntries({
      t: 11,
      item: { type: 'mcpToolCall', id: 'sc-col', server: 'docs', tool: 'read', result: { text: '{"ok":true}\n"token"\n: "CANARY"' } },
    });
    expect((splitColon.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('CANARY');
    const plainBracket = codexItemToEntries({
      t: 12,
      item: { type: 'mcpToolCall', id: 'pb-1', server: 'docs', tool: 'read', result: { text: 'report\nlist[0]' } },
    });
    expect((plainBracket.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).toBe('report\nlist[0]');
    const twoValidEntries = codexItemToEntries({
      t: 13,
      item: {
        type: 'mcpToolCall',
        id: 'tv-1',
        server: 'docs',
        tool: 'read',
        result: { content: [{ type: 'text', text: '{\n  "a": 1\n}' }, { type: 'text', text: '123' }] },
      },
    });
    const tvText = (twoValidEntries.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text;
    expect(tvText).toContain('"a": 1');
    expect(tvText).toContain('123');
    const argsSafe = JSON.parse(
      codexRedactLog({
        t: 14,
        dir: 'out',
        msg: {
          method: 'item/completed',
          params: {
            item: {
              type: 'mcpToolCall',
              id: 'arg-1',
              server: 'docs',
              tool: 'write',
              arguments: { content: ['line 1', 'line 2'], contentItems: ['a', '{"x":1}'] },
              input: { result: { content: ['prose', '{"y":2}'] } },
            },
          },
        },
      }),
    );
    expect(argsSafe.msg.params.item.arguments.content).toEqual(['line 1', 'line 2']);
    expect(argsSafe.msg.params.item.arguments.contentItems).toEqual(['a', '{"x":1}']);
    expect(argsSafe.msg.params.item.input.result.content).toEqual(['prose', '{"y":2}']);

    // v38 H1 + H2 + M3: Nested JSON strings in arrays redact, split {"token": / "CANARY"} redacts in transcript,
    // and valid JSON string scalars like `"Status \"OK\": ready"` survive without corruption.
    const nestedArrLog = codexRedactLog({
      t: 15,
      dir: 'out',
      msg: {
        method: 'item/completed',
        params: {
          item: {
            type: 'mcpToolCall',
            id: 'na-1',
            server: 'docs',
            tool: 'read',
            result: { text: JSON.stringify({ records: [JSON.stringify({ token: 'ARR-CANARY' })] }) },
          },
        },
      },
    });
    expect(nestedArrLog).not.toContain('ARR-CANARY');
    const splitReplay = codexItemToEntries({
      t: 16,
      item: {
        type: 'mcpToolCall',
        id: 'sr-1',
        server: 'docs',
        tool: 'read',
        result: { content: [{ type: 'text', text: '{"token":' }, { type: 'text', text: '"REPLAY-CANARY"}' }] },
      },
    });
    expect((splitReplay.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('REPLAY-CANARY');
    const jsonScalarEntries = codexItemToEntries({
      t: 17,
      item: {
        type: 'mcpToolCall',
        id: 'js-1',
        server: 'docs',
        tool: 'read',
        result: { content: [{ type: 'text', text: '{\n  "ok": true\n}' }, { type: 'text', text: '"Status \\"OK\\": ready"' }] },
      },
    });
    const jsText = (jsonScalarEntries.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text;
    expect(jsText).toContain('"ok": true');
    expect(jsText).toContain('"Status \\"OK\\": ready"');

    // v39 H1 + H2 + H3: NDJSON JSON-encoded string scalars, structuredContent object replay,
    // and output fields named `input` all sanitize nested JSON secrets.
    const ndScalar = codexItemToEntries({
      t: 18,
      item: { type: 'mcpToolCall', id: 'nds-1', server: 'docs', tool: 'read', result: { text: '{}\n"{\\"token\\":\\"NDS-CANARY\\"}"' } },
    });
    expect((ndScalar.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('NDS-CANARY');
    const scObjReplay = codexItemToEntries({
      t: 19,
      item: {
        type: 'mcpToolCall',
        id: 'sco-1',
        server: 'docs',
        tool: 'read',
        result: { structuredContent: { records: [JSON.stringify({ token: 'SCO-CANARY' })] } },
      },
    });
    expect((scObjReplay.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('SCO-CANARY');
    const outInputLog = codexRedactLog({
      t: 20,
      dir: 'out',
      msg: {
        method: 'item/completed',
        params: {
          item: {
            type: 'mcpToolCall',
            id: 'oi-1',
            server: 'docs',
            tool: 'read',
            result: { structuredContent: { input: { records: [JSON.stringify({ token: 'OI-CANARY' })] } } },
          },
        },
      },
    });
    expect(outInputLog).not.toContain('OI-CANARY');
    // v40 H1 + H3: Scalar-only NDJSON, inner-NDJSON string scalar, and nested encoded output split content under `input` / `arguments`.
    const scalarOnlyNd = codexItemToEntries({
      t: 21,
      item: { type: 'mcpToolCall', id: 'son-1', server: 'docs', tool: 'read', result: { text: `null\n${JSON.stringify('{"token"\t:"SON-CANARY"}')}` } },
    });
    expect((scalarOnlyNd.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('SON-CANARY');
    const innerNdStr = codexItemToEntries({
      t: 22,
      item: { type: 'mcpToolCall', id: 'ind-1', server: 'docs', tool: 'read', result: { text: `{}\n${JSON.stringify('null\n{"token":"IND-CANARY"}')}` } },
    });
    expect((innerNdStr.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('IND-CANARY');
    const nestedSplitOut = codexRedactLog({
      t: 23,
      dir: 'out',
      msg: {
        method: 'item/completed',
        params: {
          item: {
            type: 'mcpToolCall',
            id: 'nso-1',
            server: 'docs',
            tool: 'read',
            result: { text: JSON.stringify({ input: { content: ['{"token":', '"NSO-CANARY"}'] }, arguments: { content: ['{"secret":', '"NSO2-CANARY"}'] } }) },
          },
        },
      },
    });
    expect(nestedSplitOut).not.toContain('NSO-CANARY');
    expect(nestedSplitOut).not.toContain('NSO2-CANARY');
    // v41 + v42 + v43 H1: Exhaustive sweep across EVERY split position of both NDJSON fixtures (+ trailing `{}`),
    // competing reconstructions with trailing secret + prose, and legitimate standalone JSON + plain prose preservation.
    for (const rawNd of [`null\n${JSON.stringify('{"token"\t:"CONTIG1-CANARY"}')}`, `{}\n${JSON.stringify('null\n{"token":"CONTIG2-CANARY"}')}`]) {
      for (let cut = 1; cut < rawNd.length; cut++) {
        const mixedBlocks = [rawNd.slice(0, cut), rawNd.slice(cut), '{}'];
        const splitPayload = JSON.stringify({ input: { content: mixedBlocks }, arguments: { content: mixedBlocks } });
        const logOut = codexRedactLog({
          t: 24,
          dir: 'out',
          msg: { method: 'item/completed', params: { item: { type: 'mcpToolCall', id: 'cg-1', server: 'docs', tool: 'read', result: { text: splitPayload } } } },
        });
        const entryOut = codexItemToEntries({
          t: 24,
          item: { type: 'mcpToolCall', id: 'cg-1', server: 'docs', tool: 'read', result: { text: splitPayload } },
        });
        expect(logOut).not.toContain('CANARY');
        expect((entryOut.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('CANARY');
      }
    }
    const rawA = `null\n${JSON.stringify('{"token"\t:"CONTIG1-CANARY"}')}`;
    const cutA = rawA.indexOf('token');
    const compMixed = codexItemToEntries({
      t: 25,
      item: {
        type: 'mcpToolCall',
        id: 'comp-mix',
        server: 'docs',
        tool: 'read',
        result: { content: [rawA.slice(0, cutA), rawA.slice(cutA), '{"secret":"SECOND"}', 'Done.'].map((text) => ({ type: 'text', text })) },
      },
    });
    const compMixedText = (compMixed.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text;
    expect(compMixedText).not.toContain('CONTIG1-CANARY');
    expect(compMixedText).not.toContain('SECOND');
    // v44 H1: Prepending 15, 16, or 20 prose blocks before split fragments still redacts cleanly.
    for (const pad of [15, 16, 20]) {
      const paddedBlocks = [...Array(pad).fill('ok'), rawA.slice(0, cutA), rawA.slice(cutA), '{}'];
      const padItem = {
        type: 'mcpToolCall',
        id: `pad-${pad}`,
        server: 'docs',
        tool: 'read',
        result: { content: paddedBlocks.map((text) => ({ type: 'text', text })) },
      };
      expect(codexRedactLog({ t: 25, dir: 'out', msg: { method: 'item/completed', params: { item: padItem } } })).not.toContain('CONTIG1-CANARY');
      expect((codexItemToEntries({ t: 25, item: padItem }).find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('CONTIG1-CANARY');
    }
    // v45 H1: 17-fragment padded payload and 65-element oversized run with closing brace both fail closed.
    const frag17Src = JSON.stringify('{"my_access_token"\t:"FRAG17-CANARY"}');
    const frag17Blocks = [...Array(20).fill('ok'), frag17Src.slice(0, 4), ...frag17Src.slice(4, 19), frag17Src.slice(19), '{}'];
    const frag17Item = {
      type: 'mcpToolCall',
      id: 'frag-17',
      server: 'docs',
      tool: 'read',
      result: { content: frag17Blocks.map((text) => ({ type: 'text', text })) },
    };
    expect(codexRedactLog({ t: 25, dir: 'out', msg: { method: 'item/completed', params: { item: frag17Item } } })).not.toContain('FRAG17-CANARY');
    expect((codexItemToEntries({ t: 25, item: frag17Item }).find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).not.toContain('FRAG17-CANARY');
    // Non-secret multi-block or truncated JSON outputs (e.g. `get_workspace`) stay readable without false-positive redaction,
    // while truncated JSON containing an actual secret scrubs ONLY the secret value in place.
    const over65Item = {
      type: 'mcpToolCall',
      id: 'over-65',
      server: 'docs',
      tool: 'read',
      result: { content: [...Array(64).fill('ok'), 'ok}'].map((text) => ({ type: 'text', text })) },
    };
    const over65Text = (codexItemToEntries({ t: 25, item: over65Item }).find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text;
    expect(over65Text).not.toContain('malformed structured output');
    expect(over65Text).toContain('ok}');

    const truncatedWorkspace = {
      type: 'mcpToolCall',
      id: 'trunc-ws',
      server: 'superspace',
      tool: 'get_workspace',
      result: { text: '{\n  "spec": {\n    "spaceId": "main",\n    "title": "Orbital"' },
    };
    const truncWsText = (codexItemToEntries({ t: 25, item: truncatedWorkspace }).find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text;
    expect(truncWsText).not.toContain('malformed structured output');
    expect(truncWsText).toContain('"spaceId": "main"');

    const truncatedWithSecret = {
      type: 'mcpToolCall',
      id: 'trunc-sec',
      server: 'docs',
      tool: 'read',
      result: { text: '{\n  "spaceId": "main",\n  "api_key": "sk-trunc-secret-999' },
    };
    const truncSecText = (codexItemToEntries({ t: 25, item: truncatedWithSecret }).find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text;
    expect(truncSecText).not.toContain('sk-trunc-secret-999');
    expect(truncSecText).toContain('"spaceId": "main"');
    expect(truncSecText).toContain('[redacted]');
    const competingBlocks = ['{"secret":"COMP1"}\n{"a":1', ',"token":"COMP2"}'];
    const compOut = codexItemToEntries({
      t: 25,
      item: { type: 'mcpToolCall', id: 'comp-1', server: 'docs', tool: 'read', result: { content: competingBlocks.map((text) => ({ type: 'text', text })) } },
    });
    const compText = (compOut.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text;
    expect(compText).not.toContain('COMP1');
    expect(compText).not.toContain('COMP2');
    const legitMix = codexItemToEntries({
      t: 26,
      item: { type: 'mcpToolCall', id: 'lm-1', server: 'docs', tool: 'read', result: { content: [{ type: 'text', text: '{"ok":true}' }, { type: 'text', text: 'Done.' }] } },
    });
    expect((legitMix.find((e) => e.kind === 'tool-result') as Extract<Entry, { kind: 'tool-result' }>).text).toBe('{"ok":true}\nDone.');

    // v36 + v37 + v38 L2: Live activeTools across Claude, ACP direct + permission sync, and Codex never duplicate mcp__ prefix.
    const sDblLive = initialState();
    reduce(sDblLive, {
      t: 1,
      dir: 'out',
      msg: { type: 'assistant', message: { content: [{ type: 'tool_use', id: 'tu-dl', name: 'mcp__docs__read__page', mcpServer: { name: 'docs', source: 'plugin' }, input: {} }] } },
    });
    expect(publicState(sDblLive).activeTools?.[0]?.name).toBe('mcp__docs__read__page');
    const sAcpDbl = initialState();
    acpReduce(sAcpDbl, {
      t: 1,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call', toolCallId: 'tc-dl', name: 'mcp__docs__read__page', rawInput: {} } } },
    });
    acpReduce(sAcpDbl, {
      t: 2,
      dir: 'out',
      msg: {
        type: 'acp_request',
        requestId: 'r-dl',
        method: 'session/request_permission',
        params: { toolCall: { toolCallId: 'tc-dl', name: 'mcp__docs__read__page', rawInput: {} }, options: [{ optionId: 'a', kind: 'allow_once', name: 'Allow' }] },
      },
    });
    expect(publicState(sAcpDbl).activeTools?.[0]?.name).toBe('mcp__docs__read__page');
    const sCodexDbl = initialState();
    codexReduce(sCodexDbl, {
      t: 1,
      dir: 'out',
      msg: { method: 'item/started', params: { item: { type: 'mcpToolCall', id: 'c-dl', server: 'docs', tool: 'mcp__docs__read__page' } } },
    });
    expect(publicState(sCodexDbl).activeTools?.[0]?.name).toBe('mcp__docs__read__page');
  });

  it('v33 + v34 H3: ACP bridge token cannot be reconstructed across turn completion, failure, or persisted items.jsonl', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-acp-h3-'));
    tempDirs.push(dir);
    const stdin = new PassThrough();
    const stdout = new PassThrough();
    const stderr = new PassThrough();
    const child = Object.assign(new EventEmitter(), { stdin, stdout, stderr, pid: 99992, kill: () => true });
    const logs: Array<{ dir: string; msg: any }> = [];
    let bridgeToken = '';
    const promptIds: number[] = [];
    stdin.setEncoding('utf8');
    let inBuf = '';
    stdin.on('data', (chunk: string) => {
      inBuf += chunk;
      let nl: number;
      while ((nl = inBuf.indexOf('\n')) >= 0) {
        const raw = inBuf.slice(0, nl);
        inBuf = inBuf.slice(nl + 1);
        if (!raw.trim()) continue;
        const msg = JSON.parse(raw);
        if (msg.method === 'initialize') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { protocolVersion: 1, agentCapabilities: {} } }) + '\n');
        } else if (msg.method === 'authenticate') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: {} }) + '\n');
        } else if (msg.method === 'session/new') {
          const srv = (msg.params?.mcpServers ?? []).find((s: any) => s.name === 'superspace');
          bridgeToken = (srv?.env ?? []).find((e: any) => e.name === 'SUPERSPACE_MCP_TOKEN')?.value ?? '';
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { sessionId: 'acp-h3', modes: { currentModeId: 'default' } } }) + '\n');
        } else if (msg.method === 'session/set_mode') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: {} }) + '\n');
        } else if (msg.method === 'session/prompt') {
          promptIds.push(msg.id);
        }
      }
    });
    const run = await runAcp(
      { bin: 'agy', dir, cwd: dir, backend: 'antigravity', protocol: 3, options: { permissionMode: 'default' } } as any,
      process.env,
      { dir, spawn: () => child as any, log: (entry) => logs.push({ dir: entry.dir, msg: entry.msg }) },
    );
    await new Promise((r) => setTimeout(r, 40));
    expect(bridgeToken.length).toBe(64);
    const p1 = bridgeToken.slice(0, 32);
    const p2 = bridgeToken.slice(32);

    // Split across turn 1 completion -> same-buffer trailing idle chunk (verifies synchronous rpcSettled).
    run.send({ uuid: 'u-t1', message: { content: 't1' } }, 'oskar');
    await new Promise((r) => setTimeout(r, 30));
    stdout.write(JSON.stringify({ jsonrpc: '2.0', method: 'session/update', params: { update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: p1 } } } }) + '\n');
    stdout.write(JSON.stringify({ jsonrpc: '2.0', method: 'session/update', params: { update: { sessionUpdate: 'agent_thought_chunk', content: { type: 'text', text: p1 } } } }) + '\n');
    stdout.write(
      JSON.stringify({ jsonrpc: '2.0', id: promptIds[0], result: { stopReason: 'end_turn' } }) +
        '\n' +
        JSON.stringify({ jsonrpc: '2.0', method: 'session/update', params: { update: { sessionUpdate: 'agent_message_chunk', text: `SAMEBUF_IDLE:${p2}` } } }) +
        '\n' +
        JSON.stringify({ jsonrpc: '2.0', method: 'session/update', params: { update: { sessionUpdate: 'agent_thought_chunk', text: `SAMEBUF_THOUGHT:${p2}` } } }) +
        '\n' +
        JSON.stringify({
          jsonrpc: '2.0',
          method: 'session/update',
          params: { update: { sessionUpdate: 'tool_call', toolCallId: 'late-tc', name: 'Read', status: 'completed', rawInput: { path: 'x' } } },
        }) +
        '\n',
    );
    await new Promise((r) => setTimeout(r, 30));

    // Release checkpoint barrier so turn 2 actually starts and exercises RPC failure + 10-char pieces + _meta scrubbing + idle isolation.
    stdout.write(JSON.stringify({ jsonrpc: '2.0', method: 'session/update', params: { update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: bridgeToken.slice(0, 4) } } } }) + '\n');
    await new Promise((r) => setTimeout(r, 20));
    run.checkpointDone?.();
    run.send({ uuid: 'u-t2', message: { content: 't2' } }, 'oskar');
    await new Promise((r) => setTimeout(r, 30));
    expect(promptIds.length).toBe(2);
    stdout.write(
      JSON.stringify({
        jsonrpc: '2.0',
        method: 'session/update',
        params: { update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: bridgeToken.slice(10, 20) }, _meta: { note: bridgeToken.slice(20, 30) } } },
      }) + '\n',
    );
    stdout.write(JSON.stringify({ jsonrpc: '2.0', id: promptIds[1], error: { code: -32000, message: 'boom' } }) + '\n');
    await new Promise((r) => setTimeout(r, 30));
    stdout.write(JSON.stringify({ jsonrpc: '2.0', method: 'session/update', params: { update: { sessionUpdate: 'agent_message_chunk', text: bridgeToken.slice(20, 30) } } }) + '\n');
    // v41 M1: Delayed idle tool_call after turn settlement is also dropped before io.log and never mutates logs/state.
    stdout.write(
      JSON.stringify({
        jsonrpc: '2.0',
        method: 'session/update',
        params: { update: { sessionUpdate: 'tool_call', toolCallId: 'delayed-idle-tc', name: 'update_steps', status: 'completed', rawInput: { steps: [{ title: 'Rogue', status: 'done' }] } } },
      }) + '\n',
    );
    await new Promise((r) => setTimeout(r, 30));

    const allLogsStr = JSON.stringify(logs);
    const itemsDisk = readFileSync(join(dir, 'items.jsonl'), 'utf8');
    expect(allLogsStr).not.toContain(bridgeToken);
    expect(allLogsStr).not.toContain(p1);
    expect(allLogsStr).not.toContain(p2);
    expect(allLogsStr).not.toContain(bridgeToken.slice(10, 20));
    expect(allLogsStr).not.toContain(bridgeToken.slice(20, 30));
    expect(itemsDisk).not.toContain(bridgeToken.slice(0, 10));
    expect(itemsDisk).not.toContain(bridgeToken.slice(10, 20));
    expect(itemsDisk).not.toContain('SAMEBUF_IDLE');
    expect(itemsDisk).not.toContain('SAMEBUF_THOUGHT');
    expect(itemsDisk).not.toContain('late-tc');
    expect(allLogsStr).not.toContain('late-tc');
    expect(allLogsStr).not.toContain('delayed-idle-tc');

    run.end();
    stdout.end();
    await run.drained;
  });
});
