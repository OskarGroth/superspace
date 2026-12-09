// Generates a completely self-contained, zero-import ESM stdio MCP server script written into a
// private `0700` temp directory outside Superspace's guarded state/release folder.
//
// Why self-contained: when Superspace runs as an installed LaunchAgent service, its release tree
// lives under `~/Library/Application Support/Superspace/releases/`, which is read-denied by the
// macOS Seatbelt profile wrapping `agy acp`. Writing a standalone `.mjs` file (with `TOOL_SPECS`
// baked in and zero local imports) into the runner's private `tmpdir` socket folder guarantees
// the bridge always loads cleanly without ever weakening Seatbelt's guard on `STATE_DIR`.

import { SERVER, TOOL_SPECS, TOOLS } from './agentTools.ts';

/** Returns standalone ESM source for the runner-local stdio MCP bridge. */
export function buildMcpBridgeSource(): string {
  const specsJson = JSON.stringify(
    TOOL_SPECS.map((t) => ({
      name: t.name,
      description: t.description,
      inputSchema: t.inputSchema,
      ...(t.readOnly ? { annotations: { readOnlyHint: true } } : {}),
    })),
  );
  const toolsJson = JSON.stringify([...TOOLS]);
  const serverNameJson = JSON.stringify(SERVER);

  return `// Auto-generated runner-local Superspace MCP stdio bridge (zero external imports).
import { connect } from 'node:net';
import { createInterface } from 'node:readline';

const SOCKET = process.env.SUPERSPACE_MCP_SOCKET ?? '';
const TOKEN = process.env.SUPERSPACE_MCP_TOKEN ?? '';
const SERVER_NAME = ${serverNameJson};
const ALLOWED_TOOLS = new Set(${toolsJson});
const TOOL_DEFS = ${specsJson};
const MAX_LINE_BYTES = 256 * 1024;
const CALL_TIMEOUT_MS = Number(process.env.SUPERSPACE_TOOL_WAIT_MS) || 10 * 60_000;

const inFlight = new Map();

function writeJson(msg) {
  process.stdout.write(JSON.stringify(msg) + '\\n');
}

function stripToolSummary(args) {
  if (!args || typeof args !== 'object' || Array.isArray(args)) return {};
  const out = {};
  for (const [k, v] of Object.entries(args)) {
    if (k === 'toolSummary') continue;
    out[k] = v;
  }
  return out;
}

function callRunner(reqKey, tool, args) {
  return new Promise((resolve) => {
    if (!SOCKET || !TOKEN) return resolve({ text: 'Superspace messaging bridge is not configured', error: true });
    const sock = connect(SOCKET);
    let buf = '';
    let settled = false;
    const done = (ans) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (inFlight.get(reqKey) === cancel) inFlight.delete(reqKey);
      sock.destroy();
      resolve(ans);
    };
    const cancel = () => done({ text: 'Tool call cancelled', error: true });
    inFlight.set(reqKey, cancel);
    const timer = setTimeout(() => done({ text: 'Superspace did not answer in time', error: true }), CALL_TIMEOUT_MS);
    timer.unref();

    sock.on('connect', () => {
      sock.write(JSON.stringify({ token: TOKEN, tool, args }) + '\\n');
    });
    sock.setEncoding('utf8');
    sock.on('data', (chunk) => {
      buf += chunk;
      if (buf.length > MAX_LINE_BYTES) return done({ text: 'Oversized response from Superspace runner', error: true });
      const nl = buf.indexOf('\\n');
      if (nl < 0) return;
      try {
        const res = JSON.parse(buf.slice(0, nl));
        done({ text: typeof res?.text === 'string' ? res.text : '', error: res?.error === true });
      } catch {
        done({ text: 'Malformed response from Superspace runner', error: true });
      }
    });
    sock.on('error', () => done({ text: 'Superspace session runner is unavailable', error: true }));
    sock.on('close', () => done({ text: 'Superspace session runner closed the tool call', error: true }));
  });
}

const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });

rl.on('line', (line) => {
  if (!line.trim()) return;
  if (Buffer.byteLength(line, 'utf8') > MAX_LINE_BYTES) return;
  let msg;
  try {
    msg = JSON.parse(line);
  } catch {
    return;
  }
  if (!msg || typeof msg !== 'object') return;
  const hasId = msg.id !== undefined && msg.id !== null;
  const method = typeof msg.method === 'string' ? msg.method : '';

  // Handle MCP cancellation notifications so cancelled calls immediately close their runner socket.
  if (!hasId) {
    if (method === 'notifications/cancelled' && msg.params?.requestId !== undefined && msg.params?.requestId !== null) {
      const cancel = inFlight.get(String(msg.params.requestId));
      if (cancel) cancel();
    }
    return;
  }

  if (method === 'initialize') {
    const version = typeof msg.params?.protocolVersion === 'string' ? msg.params.protocolVersion : '2024-11-05';
    return writeJson({
      jsonrpc: '2.0',
      id: msg.id,
      result: {
        protocolVersion: version,
        capabilities: { tools: {} },
        serverInfo: { name: SERVER_NAME, version: '0.1.0' },
      },
    });
  }

  if (method === 'ping' || method === 'server/discover') {
    return writeJson({ jsonrpc: '2.0', id: msg.id, result: {} });
  }

  if (method === 'tools/list') {
    return writeJson({ jsonrpc: '2.0', id: msg.id, result: { tools: TOOL_DEFS } });
  }

  if (method === 'tools/call') {
    const name = typeof msg.params?.name === 'string' ? msg.params.name : '';
    if (!ALLOWED_TOOLS.has(name)) {
      return writeJson({
        jsonrpc: '2.0',
        id: msg.id,
        result: { content: [{ type: 'text', text: 'Unknown Superspace tool: ' + name }], isError: true },
      });
    }
    const reqKey = String(msg.id);
    const args = stripToolSummary(msg.params?.arguments);
    void callRunner(reqKey, name, args).then((ans) => {
      writeJson({
        jsonrpc: '2.0',
        id: msg.id,
        result: {
          content: [{ type: 'text', text: ans.text }],
          ...(ans.error ? { isError: true } : {}),
        },
      });
    });
    return;
  }

  writeJson({ jsonrpc: '2.0', id: msg.id, error: { code: -32601, message: 'Method not found: ' + method } });
});
`;
}
