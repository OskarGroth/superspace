import { spawn } from 'node:child_process';
import { EventEmitter } from 'node:events';
import { chmodSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { createServer, connect, type Server } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { PassThrough } from 'node:stream';
import { afterEach, describe, expect, it } from 'vitest';
import {
  MAX_TOOL_ANSWER_IMAGE_BASE64_CHARS,
  MAX_TOOL_ANSWER_IMAGES,
  sanitizeToolAnswerImages,
  stripToolAnswerImagesForStorage,
  superspaceTools,
  type ToolAnswer,
} from '../server/agentTools.ts';
import { runAcp } from '../server/acpAgent.ts';
import { acpRedactLog } from '../server/acpState.ts';
import type { AgentIO } from '../server/backends.ts';
import { runCodex } from '../server/codexAgent.ts';
import { codexRedactLog } from '../server/codexState.ts';
import { Db } from '../server/db.ts';
import type { Driver } from '../server/driver.ts';
import { buildMcpBridgeSource } from '../server/mcpBridge.ts';
import { Messaging } from '../server/messaging.ts';
import { logLine, RUNNER_PROTOCOL } from '../server/runner.ts';
import { SimAgentController, SimGrantStore } from '../server/simHost.ts';
import { TOOL_CALL } from '../server/streamState.ts';

const dirs: string[] = [];
const servers: Server[] = [];

afterEach(async () => {
  while (servers.length) {
    const s = servers.pop()!;
    await new Promise<void>((r) => s.close(() => r()));
  }
  while (dirs.length) rmSync(dirs.pop()!, { recursive: true, force: true });
});

function mkTmp(prefix: string): string {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  dirs.push(dir);
  return dir;
}

/** Builds a minimal valid PNG header buffer with explicit IHDR dimensions for testing. */
function makeFakePngBase64(width: number, height: number, extraBytes = 32): string {
  const buf = Buffer.alloc(24 + extraBytes, 0xab);
  // PNG signature
  Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).copy(buf, 0);
  // IHDR chunk length (13) + type 'IHDR'
  buf.writeUInt32BE(13, 8);
  buf.write('IHDR', 12, 'ascii');
  buf.writeUInt32BE(width, 16);
  buf.writeUInt32BE(height, 20);
  return buf.toString('base64');
}

const PNG_B64 = makeFakePngBase64(393, 852, 64); // 88 bytes -> ends with '=='
const JPEG_B64 = Buffer.from('fake-jpeg-frame-bytes-1234').toString('base64'); // 26 bytes -> ends with '='
const WEBP_B64 = Buffer.from('fake-webp-frame-bytes-5678').toString('base64'); // 26 bytes -> ends with '='
const PNG_BYTES = Buffer.from(PNG_B64, 'base64').length;
const JPEG_BYTES = Buffer.from(JPEG_B64, 'base64').length;
const WEBP_BYTES = Buffer.from(WEBP_B64, 'base64').length;

describe('Multimodal ToolAnswer sanitization & storage hygiene (agentTools.ts)', () => {
  it('enforces MIME allowlist, base64 validity, size cap, count cap (4), finite dims, and bounded frameId', () => {
    expect(MAX_TOOL_ANSWER_IMAGES).toBe(4);
    expect(MAX_TOOL_ANSWER_IMAGE_BASE64_CHARS).toBe(2 * 1024 * 1024);

    const oversized = 'A'.repeat(MAX_TOOL_ANSWER_IMAGE_BASE64_CHARS + 4);
    const longFrameId = 'f'.repeat(200);

    const result = sanitizeToolAnswerImages([
      null,
      'not-an-object',
      { mimeType: 'image/svg+xml', data: PNG_B64 },
      { mimeType: 'image/gif', data: PNG_B64 },
      { mimeType: 'text/html', data: PNG_B64 },
      { mimeType: 'image/png', data: '' },
      { mimeType: 'image/png', data: 'not-valid-base64!!!' },
      { mimeType: 'image/png', data: 'ABC' }, // len % 4 !== 0
      { mimeType: 'image/png', data: '====' }, // padding only
      { mimeType: 'image/png', data: oversized },
      { mimeType: 'image/png', data: PNG_B64, frameId: `  ${longFrameId}  `, width: 393, height: 852 },
      { mimeType: 'image/jpeg', data: JPEG_B64, frameId: '   ', width: -10, height: Number.NaN },
      { mimeType: 'image/webp', data: WEBP_B64, frameId: 'frame-3', width: Number.POSITIVE_INFINITY, height: 0 },
      { mimeType: 'image/png', data: PNG_B64, frameId: 'frame-4', width: 100, height: 200 },
      { mimeType: 'image/png', data: PNG_B64, frameId: 'frame-5-dropped-over-cap' },
    ]);

    expect(result).toHaveLength(4);
    expect(result[0]).toEqual({
      mimeType: 'image/png',
      data: PNG_B64,
      frameId: 'f'.repeat(120),
      width: 393,
      height: 852,
    });
    expect(result[1]).toEqual({ mimeType: 'image/jpeg', data: JPEG_B64 });
    expect(result[2]).toEqual({ mimeType: 'image/webp', data: WEBP_B64, frameId: 'frame-3' });
    expect(result[3]).toEqual({ mimeType: 'image/png', data: PNG_B64, frameId: 'frame-4', width: 100, height: 200 });
  });

  it('stripToolAnswerImagesForStorage removes binary images, preserves text verbatim, and records omittedImages metadata', () => {
    const raw: ToolAnswer = {
      text: 'Screenshot metadata text',
      images: [
        { mimeType: 'image/png', data: PNG_B64, frameId: 'fr-1', width: 393, height: 852 },
        { mimeType: 'image/webp', data: WEBP_B64 },
      ],
    };
    const stripped = stripToolAnswerImagesForStorage(raw);
    expect(stripped.text).toBe('Screenshot metadata text');
    expect(stripped.images).toBeUndefined();
    expect(stripped.error).toBeUndefined();
    expect(stripped.omittedImages).toEqual([
      {
        mimeType: 'image/png',
        bytes: PNG_BYTES,
        frameId: 'fr-1',
        width: 393,
        height: 852,
      },
      {
        mimeType: 'image/webp',
        bytes: WEBP_BYTES,
      },
    ]);
    // Idempotent when called again on an already-stripped answer.
    expect(stripToolAnswerImagesForStorage(stripped)).toEqual(stripped);
    // Plain text answers get no omittedImages noise.
    expect(stripToolAnswerImagesForStorage({ text: 'plain', error: true })).toEqual({ text: 'plain', error: true });
  });

  it('superspaceTools emits MCP text + image content blocks for sanitized ToolAnswer images', async () => {
    const server = superspaceTools(async () => ({
      text: '{"udid":"abc"}',
      images: [
        { mimeType: 'image/png', data: PNG_B64, width: 393, height: 852 },
        { mimeType: 'image/svg+xml' as 'image/png', data: PNG_B64 },
        { mimeType: 'image/jpeg', data: JPEG_B64 },
      ],
    }));

    // Invoke the registered MCP tool handler directly via the SDK's McpServer tool registry.
    const registeredTools = (server.instance as unknown as { _registeredTools: Record<string, { handler: (args: Record<string, unknown>, extra: unknown) => Promise<unknown> }> })._registeredTools;
    const handler = registeredTools['ios_simulator_screenshot']?.handler;
    expect(typeof handler).toBe('function');

    const res = (await handler({ udid: '11111111-1111-4111-8111-111111111111' }, {})) as {
      content: Array<Record<string, unknown>>;
      isError?: boolean;
    };
    expect(res.isError).toBeUndefined();
    expect(res.content).toEqual([
      { type: 'text', text: '{"udid":"abc"}' },
      { type: 'image', data: PNG_B64, mimeType: 'image/png' },
      { type: 'image', data: JPEG_B64, mimeType: 'image/jpeg' },
    ]);
  });
});

describe('Strict Ephemeral Frame Hygiene in stream.jsonl log redaction', () => {
  it('logLine strips Anthropic base64, MCP image, and Codex inputImage payloads (without fast-path skipping)', () => {
    // 1. Existing Anthropic base64 block
    const anthropicLine = logLine({
      t: 1,
      dir: 'in',
      msg: { content: [{ type: 'image', source: { type: 'base64', media_type: 'image/png', data: PNG_B64 } }] },
    });
    expect(anthropicLine).not.toContain(PNG_B64);
    expect(JSON.parse(anthropicLine).msg.content[0]).toEqual({
      type: 'image',
      source: { type: 'base64', media_type: 'image/png', omittedBytes: PNG_BYTES },
    });

    // 2. MCP image block (notice NO "base64" token appears anywhere in this JSON!)
    const mcpLine = logLine({
      t: 2,
      dir: 'out',
      msg: { result: { content: [{ type: 'text', text: 'ok' }, { type: 'image', mimeType: 'image/png', data: PNG_B64 }] } },
    });
    expect(mcpLine).not.toContain(PNG_B64);
    expect(JSON.parse(mcpLine).msg.result.content[1]).toEqual({
      type: 'image',
      mimeType: 'image/png',
      omittedBytes: PNG_BYTES,
    });

    // 3. Codex inputImage block with data URL (including small base64 payloads)
    const codexLine = logLine({
      t: 3,
      dir: 'out',
      msg: {
        contentItems: [
          { type: 'inputText', text: 'meta' },
          { type: 'inputImage', imageUrl: `data:image/jpeg;base64,${JPEG_B64}` },
          { type: 'inputImage', imageUrl: `data:image/webp;base64,${WEBP_B64}` },
        ],
      },
    });
    expect(codexLine).not.toContain(JPEG_B64);
    expect(codexLine).not.toContain(WEBP_B64);
    expect(JSON.parse(codexLine).msg.contentItems).toEqual([
      { type: 'inputText', text: 'meta' },
      { type: 'inputImage', mimeType: 'image/jpeg', omittedBytes: JPEG_BYTES },
      { type: 'inputImage', mimeType: 'image/webp', omittedBytes: WEBP_BYTES },
    ]);

    // 4. codexRedactLog and acpRedactLog also strip MCP image & Codex inputImage blocks
    const codexRedacted = codexRedactLog({
      t: 4,
      dir: 'out',
      msg: { contentItems: [{ type: 'inputImage', imageUrl: `data:image/png;base64,${JPEG_B64}` }] },
    });
    expect(codexRedacted).not.toContain(JPEG_B64);
    expect(JSON.parse(codexRedacted).msg.contentItems[0]).toEqual({
      type: 'inputImage',
      mimeType: 'image/png',
      omittedBytes: JPEG_BYTES,
    });

    const acpRedacted = acpRedactLog({
      t: 5,
      dir: 'out',
      msg: { contentItems: [{ type: 'inputImage', imageUrl: `data:image/webp;base64,${WEBP_B64}` }] },
    });
    expect(acpRedacted).not.toContain(WEBP_B64);
    expect(JSON.parse(acpRedacted).msg.contentItems[0]).toEqual({
      type: 'inputImage',
      mimeType: 'image/webp',
      omittedBytes: WEBP_BYTES,
    });

    // 5. Runner protocol bumped to 4 so pre-multimodal protocol-3 runners never silently drop images.
    expect(RUNNER_PROTOCOL).toBe(4);
  });

  it('acpRedactLog strips binary image blocks nested inside JSON-encoded rawOutput strings', () => {
    const stringifiedRawOutput = JSON.stringify({
      content: [
        { type: 'text', text: '{"udid":"u1"}' },
        { type: 'image', mimeType: 'image/png', data: PNG_B64 },
        { type: 'image', source: { type: 'base64', media_type: 'image/jpeg', data: JPEG_B64 } },
        { type: 'inputImage', imageUrl: `data:image/webp;base64,${WEBP_B64}` },
      ],
    });
    const redacted = acpRedactLog({
      t: 10,
      dir: 'out',
      msg: {
        jsonrpc: '2.0',
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: 'tc-1',
            status: 'completed',
            rawOutput: stringifiedRawOutput,
          },
        },
      },
    });
    expect(redacted).not.toContain(PNG_B64);
    expect(redacted).not.toContain(JPEG_B64);
    expect(redacted).not.toContain(WEBP_B64);
    const parsedOuter = JSON.parse(redacted);
    const parsedRawOutput = JSON.parse(parsedOuter.msg.params.update.rawOutput);
    expect(parsedRawOutput.content).toEqual([
      { type: 'text', text: '{"udid":"u1"}' },
      { type: 'image', mimeType: 'image/png', omittedBytes: PNG_BYTES },
      { type: 'image', source: { type: 'base64', media_type: 'image/jpeg', omittedBytes: JPEG_BYTES } },
      { type: 'inputImage', mimeType: 'image/webp', omittedBytes: WEBP_BYTES },
    ]);

    // Double-encoded JSON string literal inside rawOutput is also scrubbed.
    const doubleEncoded = acpRedactLog({
      t: 11,
      dir: 'out',
      msg: {
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            rawOutput: JSON.stringify(JSON.stringify({ type: 'image', mimeType: 'image/png', data: PNG_B64 })),
          },
        },
      },
    });
    expect(doubleEncoded).not.toContain(PNG_B64);
    expect(doubleEncoded).toContain('omittedBytes');

    // Prefixed mixed-text rawOutput (MCP image block, reversed key order, and inline data URL) is scrubbed in place.
    const mixedPrefixed = acpRedactLog({
      t: 12,
      dir: 'out',
      msg: {
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            rawOutput:
              `Screenshot captured: {"type":"image","mimeType":"image/png","data":"${PNG_B64}"}\n` +
              `Reversed: {"data":"${JPEG_B64}","mimeType":"image/jpeg","type":"image"}\n` +
              `Preview: data:image/webp;base64,${WEBP_B64}`,
          },
        },
      },
    });
    expect(mixedPrefixed).not.toContain(PNG_B64);
    expect(mixedPrefixed).not.toContain(JPEG_B64);
    expect(mixedPrefixed).not.toContain(WEBP_B64);
    expect(mixedPrefixed).toContain(`omitted-image-base64:${PNG_BYTES}B`);
    expect(mixedPrefixed).toContain(`omitted-image-base64:${JPEG_BYTES}B`);
    expect(mixedPrefixed).toContain(`omitted-image-data-url:${WEBP_BYTES}B`);

    // Deeply nested JSON string exceeding MAX_JSON_STRING_DEPTH (depth 6) still strips both MCP and Codex image payloads.
    let deepMcp = JSON.stringify({ type: 'image', mimeType: 'image/png', data: PNG_B64 });
    let deepDataUrl = JSON.stringify({ type: 'inputImage', imageUrl: `data:image/jpeg;base64,${JPEG_B64}` });
    for (let i = 0; i < 6; i++) {
      deepMcp = JSON.stringify(deepMcp);
      deepDataUrl = JSON.stringify(deepDataUrl);
    }
    const deepRedacted = acpRedactLog({
      t: 13,
      dir: 'out',
      msg: {
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            rawOutput: { output: deepMcp, text: deepDataUrl },
          },
        },
      },
    });
    expect(deepRedacted).not.toContain(PNG_B64);
    expect(deepRedacted).not.toContain(JPEG_B64);
    expect(deepRedacted).toContain(`omitted-image-base64:${PNG_BYTES}B`);
    expect(deepRedacted).toContain(`omitted-image-data-url:${JPEG_BYTES}B`);

    // Sibling/nested object containing "type":"image" must NOT cause unrelated "data" in parent object to be scrubbed.
    const nonImageData = '0123456789abcdef0123456789abcdef';
    const siblingPreserved = acpRedactLog({
      t: 14,
      dir: 'out',
      msg: {
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            rawOutput: `Report: {"preview":{"type":"image","url":"/preview.png"},"data":"${nonImageData}"}`,
          },
        },
      },
    });
    expect(siblingPreserved).toContain(nonImageData);

    const reverseSiblingPreserved = acpRedactLog({
      t: 15,
      dir: 'out',
      msg: {
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            rawOutput: `Report: {"data":"${nonImageData}","preview":{"type":"image","url":"/preview.png"}}`,
          },
        },
      },
    });
    expect(reverseSiblingPreserved).toContain(nonImageData);
  });
});

describe('Codex & ACP/mcpBridge multimodal ToolAnswer wire plumbing', () => {
  it('codexAgent toolResult emits inputText + inputImage data URLs in contentItems', async () => {
    const dir = mkTmp('ss-codex-mm-');
    const stdin = new PassThrough();
    const stdout = new PassThrough();
    const stderr = new PassThrough();
    const child = Object.assign(new EventEmitter(), {
      stdin,
      stdout,
      stderr,
      killed: false,
      exitCode: null,
      signalCode: null,
      kill: () => true,
    });

    const written: Array<Record<string, unknown>> = [];
    let stdinBuf = '';
    stdin.setEncoding('utf8');
    stdin.on('data', (chunk: string) => {
      stdinBuf += chunk;
      let nl: number;
      while ((nl = stdinBuf.indexOf('\n')) >= 0) {
        const line = stdinBuf.slice(0, nl).trim();
        stdinBuf = stdinBuf.slice(nl + 1);
        if (!line) continue;
        const msg = JSON.parse(line) as Record<string, unknown>;
        written.push(msg);
        // Respond to initialization handshake automatically.
        if (msg.method === 'initialize') stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: {} }) + '\n');
        else if (msg.method === 'account/read') stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { account: { type: 'chatgpt' } } }) + '\n');
        else if (msg.method === 'model/list') stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { data: [] } }) + '\n');
        else if (msg.method === 'thread/start') stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { thread: { id: 'thr-1' }, cwd: dir } }) + '\n');
        else if (msg.method === 'account/rateLimits/read') stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: {} }) + '\n');
      }
    });

    const loggedCalls: Array<{ id: string; tool: string }> = [];
    const loggedStreamLines: string[] = [];
    const io: AgentIO = {
      dir,
      log(line) {
        loggedStreamLines.push(codexRedactLog({ t: Date.now(), ...line }));
        if (line.dir === 'meta' && line.msg?.type === TOOL_CALL) {
          loggedCalls.push({ id: line.msg.id, tool: line.msg.tool });
        }
      },
      spawn: () => child as unknown as ReturnType<AgentIO['spawn']>,
    };

    const run = await runCodex(
      { bin: 'codex', cwd: dir, backend: 'codex', options: { permissionMode: 'default' } },
      {},
      io,
    );

    // Emit a server-initiated dynamic tool call from codex app-server.
    stdout.write(
      JSON.stringify({
        jsonrpc: '2.0',
        id: 77,
        method: 'item/tool/call',
        params: { tool: 'ios_simulator_screenshot', arguments: { udid: 'u1' } },
      }) + '\n',
    );
    await new Promise((r) => setTimeout(r, 20));
    expect(loggedCalls).toHaveLength(1);

    run.toolResult?.(loggedCalls[0]!.id, {
      text: '{"udid":"u1"}',
      images: [
        { mimeType: 'image/png', data: PNG_B64, width: 393, height: 852 },
        { mimeType: 'image/svg+xml' as 'image/png', data: PNG_B64 },
        { mimeType: 'image/webp', data: WEBP_B64 },
      ],
    });
    await new Promise((r) => setTimeout(r, 20));

    const resp = written.find((m) => m.id === 77 && 'result' in m);
    expect(resp).toBeDefined();
    expect(resp!.result).toEqual({
      contentItems: [
        { type: 'inputText', text: '{"udid":"u1"}' },
        { type: 'inputImage', imageUrl: `data:image/png;base64,${PNG_B64}` },
        { type: 'inputImage', imageUrl: `data:image/webp;base64,${WEBP_B64}` },
      ],
      success: true,
    });

    // Also verify item/completed with dynamicToolCall inputImage strips binary data from items.jsonl.
    stdout.write(
      JSON.stringify({
        jsonrpc: '2.0',
        method: 'item/completed',
        params: {
          item: {
            type: 'dynamicToolCall',
            id: 'item-1',
            tool: 'ios_simulator_screenshot',
            contentItems: [
              { type: 'inputText', text: '{"udid":"u1"}' },
              { type: 'inputImage', imageUrl: `data:image/png;base64,${PNG_B64}` },
            ],
          },
        },
      }) + '\n',
    );
    await new Promise((r) => setTimeout(r, 20));
    const itemsRaw = readFileSync(join(dir, 'items.jsonl'), 'utf8');
    expect(itemsRaw).not.toContain(PNG_B64);
    expect(itemsRaw).toContain(`"omittedBytes":${PNG_BYTES}`);
    expect(loggedStreamLines.join('\n')).not.toContain(PNG_B64);
    expect(loggedStreamLines.join('\n')).not.toContain(WEBP_B64);

    run.end();
    stdout.end();
    await run.drained;
  });

  it('acpAgent toolResult serializes sanitized images over the runner MCP bridge socket', async () => {
    const dir = mkTmp('ss-acp-mm-');
    const stdin = new PassThrough();
    const stdout = new PassThrough();
    const stderr = new PassThrough();
    const child = Object.assign(new EventEmitter(), {
      stdin,
      stdout,
      stderr,
      killed: false,
      exitCode: null,
      signalCode: null,
      kill: () => true,
    });

    let mcpSocket = '';
    let mcpToken = '';
    let promptRpcId: number | undefined;
    let stdinBuf = '';
    stdin.setEncoding('utf8');
    stdin.on('data', (chunk: string) => {
      stdinBuf += chunk;
      let nl: number;
      while ((nl = stdinBuf.indexOf('\n')) >= 0) {
        const line = stdinBuf.slice(0, nl).trim();
        stdinBuf = stdinBuf.slice(nl + 1);
        if (!line) continue;
        const msg = JSON.parse(line) as { id?: number; method?: string; params?: any };
        if (msg.method === 'initialize') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { protocolVersion: 1 } }) + '\n');
        } else if (msg.method === 'authenticate') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: {} }) + '\n');
        } else if (msg.method === 'session/new') {
          const srv = msg.params?.mcpServers?.[0];
          const envArr: Array<{ name: string; value: string }> = srv?.env ?? [];
          mcpSocket = envArr.find((e) => e.name === 'SUPERSPACE_MCP_SOCKET')?.value ?? '';
          mcpToken = envArr.find((e) => e.name === 'SUPERSPACE_MCP_TOKEN')?.value ?? '';
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { sessionId: 'acp-sess-1' } }) + '\n');
        } else if (msg.method === 'session/set_mode') {
          stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: {} }) + '\n');
        } else if (msg.method === 'session/prompt') {
          promptRpcId = msg.id;
        }
      }
    });

    const loggedCalls: Array<{ id: string; tool: string }> = [];
    const loggedStreamLines: string[] = [];
    const io: AgentIO = {
      dir,
      log(line) {
        loggedStreamLines.push(acpRedactLog({ t: Date.now(), ...line }));
        if (line.dir === 'meta' && line.msg?.type === TOOL_CALL) {
          loggedCalls.push({ id: line.msg.id, tool: line.msg.tool });
        }
      },
      spawn: () => child as unknown as ReturnType<AgentIO['spawn']>,
    };

    const run = await runAcp(
      { bin: 'agy', cwd: dir, backend: 'antigravity', options: { permissionMode: 'default' } },
      {},
      io,
    );

    // Wait for initialization handshake to complete & capture bridge socket/token, then start a turn.
    for (let i = 0; i < 50 && !mcpSocket; i++) await new Promise((r) => setTimeout(r, 15));
    expect(mcpSocket).toBeTruthy();
    expect(mcpToken).toBeTruthy();

    run.send({ uuid: 'u-turn-1', message: { content: 'take screenshot' } });
    for (let i = 0; i < 50 && promptRpcId === undefined; i++) await new Promise((r) => setTimeout(r, 15));
    expect(promptRpcId).toBeDefined();

    // Connect to the runner's MCP bridge Unix socket and send a tool call.
    const bridgeReplyPromise = new Promise<Record<string, unknown>>((resolve, reject) => {
      const sock = connect(mcpSocket, () => {
        sock.write(
          JSON.stringify({
            token: mcpToken,
            reqId: 's:bridge-1',
            tool: 'ios_simulator_screenshot',
            args: { udid: 'u-acp' },
          }) + '\n',
        );
      });
      sock.setEncoding('utf8');
      let buf = '';
      sock.on('data', (c: string) => {
        buf += c;
        const nl = buf.indexOf('\n');
        if (nl >= 0) resolve(JSON.parse(buf.slice(0, nl)));
      });
      sock.on('error', reject);
    });

    for (let i = 0; i < 50 && loggedCalls.length === 0; i++) await new Promise((r) => setTimeout(r, 15));
    expect(loggedCalls).toHaveLength(1);

    run.toolResult?.(loggedCalls[0]!.id, {
      text: '{"udid":"u-acp"}',
      images: [
        { mimeType: 'image/png', data: PNG_B64, frameId: 'f1', width: 393, height: 852 },
        { mimeType: 'image/gif' as 'image/png', data: PNG_B64 }, // dropped
      ],
    });

    const bridgeReply = await bridgeReplyPromise;
    expect(bridgeReply).toEqual({
      text: '{"udid":"u-acp"}',
      error: false,
      images: [{ mimeType: 'image/png', data: PNG_B64, frameId: 'f1', width: 393, height: 852 }],
    });

    // Simulate ACP reporting a completed MCP tool call whose `content` mixes descriptive prose
    // with a pretty-printed JSON image block, alongside JSON-encoded `rawOutput`.
    stdout.write(
      JSON.stringify({
        jsonrpc: '2.0',
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: 'acp-tc-shot',
            status: 'completed',
            content: [
              { type: 'text', text: 'Screenshot captured' },
              {
                type: 'text',
                text: JSON.stringify({ type: 'image', mimeType: 'image/jpeg', data: JPEG_B64 }, null, 2),
              },
            ],
            rawOutput: JSON.stringify(
              {
                content: [
                  { type: 'text', text: '{"udid":"u-acp"}' },
                  { type: 'image', mimeType: 'image/png', data: PNG_B64 },
                ],
              },
              null,
              2,
            ),
          },
        },
      }) + '\n',
    );
    await new Promise((r) => setTimeout(r, 20));
    const acpItemsRaw = readFileSync(join(dir, 'items.jsonl'), 'utf8');
    expect(acpItemsRaw).not.toContain(PNG_B64);
    expect(acpItemsRaw).not.toContain(JPEG_B64);
    expect(acpItemsRaw).toContain('omittedBytes');
    expect(loggedStreamLines.join('\n')).not.toContain(PNG_B64);
    expect(loggedStreamLines.join('\n')).not.toContain(JPEG_B64);

    stdout.write(JSON.stringify({ jsonrpc: '2.0', id: promptRpcId, result: { stopReason: 'end_turn' } }) + '\n');
    await new Promise((r) => setTimeout(r, 20));
    run.end();
    stdout.end();
    await run.drained;
  });

  it('mcpBridge validates runner images and emits MCP text + image blocks on tools/call', async () => {
    const dir = mkTmp('ss-bridge-mm-');
    const sockPath = join(dir, 'mcp.sock');
    const bridgeScript = join(dir, 'bridge.mjs');
    const token = 'test-bridge-token-123456';
    writeFileSync(bridgeScript, buildMcpBridgeSource(), { mode: 0o600 });

    const srv = createServer((conn) => {
      conn.setEncoding('utf8');
      let buf = '';
      conn.on('data', (chunk: string) => {
        buf += chunk;
        const nl = buf.indexOf('\n');
        if (nl < 0) return;
        const req = JSON.parse(buf.slice(0, nl)) as { token: string; tool: string };
        expect(req.token).toBe(token);
        expect(req.tool).toBe('ios_simulator_screenshot');
        conn.end(
          JSON.stringify({
            text: '{"udid":"u-bridge"}',
            error: false,
            images: [
              { mimeType: 'image/png', data: PNG_B64 },
              { mimeType: 'image/svg+xml', data: PNG_B64 }, // rejected by allowlist
              { mimeType: 'image/jpeg', data: 'not-b64!' }, // rejected by base64 validation
              { mimeType: 'image/jpeg', data: JPEG_B64 },
              { mimeType: 'image/webp', data: WEBP_B64 },
              { mimeType: 'image/png', data: PNG_B64 },
              { mimeType: 'image/png', data: PNG_B64 }, // 5th valid -> dropped by max 4 cap
            ],
          }) + '\n',
        );
      });
    });
    servers.push(srv);
    await new Promise<void>((resolve) => srv.listen(sockPath, () => resolve()));
    chmodSync(sockPath, 0o600);

    const proc = spawn(process.execPath, [bridgeScript], {
      env: { ...process.env, SUPERSPACE_MCP_SOCKET: sockPath, SUPERSPACE_MCP_TOKEN: token },
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    try {
      const response = await new Promise<Record<string, unknown>>((resolve, reject) => {
        let out = '';
        proc.stdout.setEncoding('utf8');
        proc.stdout.on('data', (chunk: string) => {
          out += chunk;
          const nl = out.indexOf('\n');
          if (nl >= 0) resolve(JSON.parse(out.slice(0, nl)));
        });
        proc.on('error', reject);
        proc.stdin.write(
          JSON.stringify({
            jsonrpc: '2.0',
            id: 1,
            method: 'tools/call',
            params: { name: 'ios_simulator_screenshot', arguments: { udid: 'u-bridge' } },
          }) + '\n',
        );
      });

      expect(response.id).toBe(1);
      expect(response.result).toEqual({
        content: [
          { type: 'text', text: '{"udid":"u-bridge"}' },
          { type: 'image', data: PNG_B64, mimeType: 'image/png' },
          { type: 'image', data: JPEG_B64, mimeType: 'image/jpeg' },
          { type: 'image', data: WEBP_B64, mimeType: 'image/webp' },
          { type: 'image', data: PNG_B64, mimeType: 'image/png' },
        ],
      });
    } finally {
      proc.kill('SIGTERM');
    }
  });
});

describe('Messaging SQLite frame hygiene & multimodal ios_simulator_screenshot', () => {
  const UDID = '11111111-1111-4111-8111-111111111111';

  it('delivers native screenshot image to runner while storing ZERO base64 bytes in SQLite agent_answers', async () => {
    const dir = mkTmp('ss-msg-mm-');
    const db = new Db(join(dir, 'superspace.db'));
    const grants = new SimGrantStore();
    let nextShot: { screenshotBase64: string; width?: number; height?: number } = { screenshotBase64: PNG_B64 };
    let screenshotCalls = 0;

    const simAgent = new SimAgentController({
      grants,
      listDevices: async () => [
        { udid: UDID, name: 'iPhone 16 Pro', state: 'Booted', runtime: 'iOS-18-0', osVersion: 'iOS 18.0', deviceFamily: 'iphone', isAvailable: true },
      ],
      captureScreenshot: async () => {
        screenshotCalls++;
        return nextShot;
      },
    });

    class MiniDriver extends EventEmitter {
      private sessions = new Map<string, { meta: { id: string; cwd: string; backend: string; settings: { permissionMode: string } }; live: { phase: string; pending: unknown[] } }>();
      waitingCalls = new Map<string, Set<string>>();
      add(id: string) {
        this.sessions.set(id, {
          meta: { id, cwd: dir, backend: 'claude', settings: { permissionMode: 'default' } },
          live: { phase: 'working', pending: [] },
        });
      }
      ids() { return [...this.sessions.keys()]; }
      has(id: string) { return this.sessions.has(id); }
      meta(id: string) { return this.sessions.get(id)?.meta; }
      live(id: string) { return this.sessions.get(id)?.live; }
      worktrees() { return []; }
      lastTurn() { return {}; }
      delivery(): 'read' { return 'read'; }
      startedBy() { return undefined; }
      toolCallWaiting(caller: string, callId: string) {
        return this.waitingCalls.get(caller)?.has(callId) ?? true;
      }
      toolCalls() { return []; }
      async toolResult(caller: string, callId: string, answer: ToolAnswer) {
        this.waitingCalls.get(caller)?.delete(callId);
        this.emit(`ans:${callId}`, answer);
      }
    }

    const driver = new MiniDriver();
    driver.add('s-sim');
    const messaging = new Messaging(driver as unknown as Driver, { db, simAgent });
    await messaging.load();
    messaging.start();
    grants.grant({ sessionId: 's-sim', udid: UDID });

    let seq = 0;
    const callTool = (tool: string, args: Record<string, unknown>) =>
      new Promise<{ callId: string; answer: ToolAnswer }>((resolve) => {
        const callId = `shot-${++seq}`;
        if (!driver.waitingCalls.has('s-sim')) driver.waitingCalls.set('s-sim', new Set());
        driver.waitingCalls.get('s-sim')!.add(callId);
        driver.once(`ans:${callId}`, (answer: ToolAnswer) => resolve({ callId, answer }));
        driver.emit('tool-call', 's-sim', { id: callId, tool, args, t: Date.now() });
      });

    // 1. Valid PNG screenshot -> clean metadata text (no base64 blob) + native ToolAnswer.images
    const { callId, answer } = await callTool('ios_simulator_screenshot', { udid: UDID });
    expect(answer.error).toBeUndefined();
    expect(answer.text).not.toContain(PNG_B64);
    const meta = JSON.parse(answer.text) as Record<string, unknown>;
    expect(meta).toMatchObject({
      udid: UDID,
      width: 393,
      height: 852,
      mimeType: 'image/png',
      truncated: false,
    });
    expect(meta.screenshotBase64).toBeUndefined();
    expect(answer.images).toEqual([
      { mimeType: 'image/png', data: PNG_B64, width: 393, height: 852 },
    ]);

    // Verify SQLite agent_answers persisted ZERO binary image data and recorded omittedImages metadata!
    const row = db.sql
      .prepare('SELECT answer_json FROM agent_answers WHERE call_key = ?')
      .get(`s-sim:${callId}`) as { answer_json: string } | undefined;
    expect(row).toBeDefined();
    expect(row!.answer_json).not.toContain(PNG_B64);
    const stored = JSON.parse(row!.answer_json) as ToolAnswer;
    expect(stored.images).toBeUndefined();
    expect(stored.text).toBe(answer.text);
    expect(stored.omittedImages).toEqual([
      {
        mimeType: 'image/png',
        bytes: PNG_BYTES,
        width: 393,
        height: 852,
      },
    ]);

    // 2. Host-restart replay with the SAME callId whose SQLite answer had omittedImages
    //    must return an explicit retryable error (never silent success with missing image).
    messaging.close();
    const restarted = new Messaging(driver as unknown as Driver, { db, simAgent });
    await restarted.load();
    restarted.start();
    const callsBeforeReplay = screenshotCalls;
    const replayed = await new Promise<ToolAnswer>((resolve) => {
      driver.waitingCalls.get('s-sim')!.add(callId);
      driver.once(`ans:${callId}`, resolve);
      driver.emit('tool-call', 's-sim', { id: callId, tool: 'ios_simulator_screenshot', args: { udid: UDID }, t: Date.now() });
    });
    expect(screenshotCalls).toBe(callsBeforeReplay);
    expect(replayed).toEqual({
      text: 'Ephemeral image payload is no longer available after host restart; call the tool again to capture a fresh frame.',
      error: true,
    });

    // 3. Empty screenshotBase64 -> graceful fallback with no images attached
    nextShot = { screenshotBase64: '' };
    const emptyRes = await callTool('ios_simulator_screenshot', { udid: UDID });
    expect(emptyRes.answer.error).toBeUndefined();
    expect(emptyRes.answer.images).toBeUndefined();
    expect(JSON.parse(emptyRes.answer.text)).toMatchObject({
      udid: UDID,
      mimeType: 'image/png',
      bytes: 0,
      truncated: false,
    });

    restarted.close();
    db.close();
  });
});
