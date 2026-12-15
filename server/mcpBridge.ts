// Generates a completely self-contained, zero-import ESM stdio MCP server script written into a
// private `0700` temp directory outside Superspace's guarded state/release folder.
//
// Why self-contained: when Superspace runs as an installed LaunchAgent service, its release tree
// lives under `~/Library/Application Support/Superspace/releases/`, which is read-denied by the
// macOS Seatbelt profile wrapping `agy acp`. Writing a standalone `.mjs` file (with `TOOL_SPECS`
// baked in and zero local imports) into the runner's private `tmpdir` socket folder guarantees
// the bridge always loads cleanly without ever weakening Seatbelt's guard on `STATE_DIR`.

import {
  INSTRUCTIONS,
  MAX_TOOL_ANSWER_IMAGE_BASE64_CHARS,
  MAX_TOOL_ANSWER_IMAGES,
  SERVER,
  TOOL_SPECS,
  TOOLS,
} from './agentTools.ts';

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
  const instructionsJson = JSON.stringify(INSTRUCTIONS);

  return `// Auto-generated runner-local Superspace MCP stdio bridge (zero external imports).
import { connect } from 'node:net';
import { StringDecoder } from 'node:string_decoder';

const SOCKET = process.env.SUPERSPACE_MCP_SOCKET ?? '';
const TOKEN = process.env.SUPERSPACE_MCP_TOKEN ?? '';
const SERVER_NAME = ${serverNameJson};
const SERVER_INSTRUCTIONS = ${instructionsJson};
const ALLOWED_TOOLS = new Set(${toolsJson});
const TOOL_DEFS = ${specsJson};
// 8 MiB accommodates valid multi-edit patch_artifact and 256 KiB UTF-8 payloads even under worst-case JSON escaping.
const MAX_LINE_BYTES = 8 * 1024 * 1024;
// 9 MiB runner response cap accommodates up to 4 x 2 MiB base64 images plus text and JSON framing.
const MAX_RUNNER_RESPONSE_BYTES = 9 * 1024 * 1024;
const ALLOWED_IMAGE_MIMES = new Set(['image/png', 'image/jpeg', 'image/webp']);
const MAX_TOOL_IMAGES = ${MAX_TOOL_ANSWER_IMAGES};
const MAX_TOOL_IMAGE_B64 = ${MAX_TOOL_ANSWER_IMAGE_BASE64_CHARS};
const BASE64_RE = /^[A-Za-z0-9+/]+={0,2}$/;
const CALL_TIMEOUT_MS = Number(process.env.SUPERSPACE_TOOL_WAIT_MS) || 10 * 60_000;
const MAX_SAFE_BIG = BigInt(Number.MAX_SAFE_INTEGER);
const MIN_SAFE_BIG = BigInt(Number.MIN_SAFE_INTEGER);

const inFlight = new Map();

function sanitizeImages(raw) {
  if (!Array.isArray(raw) || raw.length === 0) return [];
  const out = [];
  for (const item of raw) {
    if (out.length >= MAX_TOOL_IMAGES) break;
    if (!item || typeof item !== 'object') continue;
    const mimeType = typeof item.mimeType === 'string' && ALLOWED_IMAGE_MIMES.has(item.mimeType) ? item.mimeType : '';
    const data = typeof item.data === 'string' ? item.data : '';
    if (!mimeType || !data || data.length > MAX_TOOL_IMAGE_B64 || data.length % 4 !== 0 || !BASE64_RE.test(data)) continue;
    out.push({ mimeType, data });
  }
  return out;
}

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

function isValidRpcId(id) {
  return typeof id === 'string' || (typeof id === 'number' && Number.isSafeInteger(id));
}

function idKey(id) {
  return (typeof id === 'number' ? 'n:' : 's:') + String(id);
}

/**
 * Inspects a JSON object string in a single O(N) pass for all occurrences of a property name at a
 * target object nesting depth (targetDepth === 1 for top-level 'id', targetDepth === 2 inside
 * 'params' for 'requestId'). Rejects duplicate occurrences and unsafe/fractional numeric tokens.
 */
function inspectJsonIdToken(line, propName, parentProp) {
  let depth = 0;
  let inStr = false;
  let esc = false;
  let i = 0;
  const n = line.length;
  let count = 0;
  let firstResult = { found: false };
  let inTargetParent = !parentProp;
  let parentDepth = 0;
  while (i < n) {
    const ch = line.charCodeAt(i);
    if (inStr) {
      if (esc) { esc = false; }
      else if (ch === 92) { esc = true; }
      else if (ch === 34) { inStr = false; }
      i++;
      continue;
    }
    if (ch === 34) {
      let endStr = i + 1;
      let sEsc = false;
      while (endStr < n) {
        const c = line.charCodeAt(endStr);
        if (sEsc) { sEsc = false; }
        else if (c === 92) { sEsc = true; }
        else if (c === 34) { break; }
        endStr++;
      }
      if (endStr >= n) return count === 1 && firstResult.found && firstResult.valid ? firstResult : { found: count > 0, valid: false };
      const targetDepth = parentProp ? 2 : 1;
      let key;
      if ((depth === 1 || depth === 2) && endStr - i <= 64) {
        try { key = JSON.parse(line.slice(i, endStr + 1)); } catch { key = undefined; }
      }
      let j = endStr + 1;
      while (j < n && (line.charCodeAt(j) === 32 || line.charCodeAt(j) === 9 || line.charCodeAt(j) === 13 || line.charCodeAt(j) === 10)) j++;
      if (line.charCodeAt(j) === 58) {
        j++;
        while (j < n && (line.charCodeAt(j) === 32 || line.charCodeAt(j) === 9 || line.charCodeAt(j) === 13 || line.charCodeAt(j) === 10)) j++;
        if (parentProp && depth === 1 && key === parentProp && line.charCodeAt(j) === 123) {
          inTargetParent = true;
          parentDepth = 2;
          depth++;
          i = j + 1;
          continue;
        }
        if (depth === targetDepth && inTargetParent && key === propName) {
          count++;
          if (count > 1) return { found: true, valid: false };
          if (line.charCodeAt(j) === 34) {
            let k = j + 1;
            let vEsc = false;
            while (k < n) {
              const c = line.charCodeAt(k);
              if (vEsc) { vEsc = false; }
              else if (c === 92) { vEsc = true; }
              else if (c === 34) {
                try { firstResult = { found: true, valid: true, id: JSON.parse(line.slice(j, k + 1)) }; } catch { firstResult = { found: true, valid: false }; }
                i = k + 1;
                break;
              }
              k++;
            }
            if (!firstResult.found) return { found: true, valid: false };
            continue;
          }
          let k = j;
          while (k < n && k - j < 1024) {
            const c = line.charCodeAt(k);
            if (c === 44 || c === 125 || c === 93 || c === 32 || c === 9 || c === 13 || c === 10) break;
            k++;
          }
          // Require an explicit JSON delimiter after a numeric token so truncated oversized prefixes (e.g. "31" of "319") never pass as complete IDs.
          if (k >= n) {
            return { found: true, valid: false };
          }
          const rawTok = line.slice(j, k);
          if (/^-?(?:0|[1-9]\\d*)$/.test(rawTok)) {
            try {
              const big = BigInt(rawTok);
              firstResult = big > MAX_SAFE_BIG || big < MIN_SAFE_BIG ? { found: true, valid: false } : { found: true, valid: true, id: Number(rawTok) };
            } catch {
              firstResult = { found: true, valid: false };
            }
          } else {
            firstResult = { found: true, valid: false };
          }
          i = k;
          continue;
        }
      }
      i = endStr + 1;
      continue;
    }
    if (ch === 123 || ch === 91) depth++;
    else if (ch === 125 || ch === 93) {
      if (parentProp && inTargetParent && depth === parentDepth) inTargetParent = false;
      depth--;
    }
    i++;
  }
  return count > 0 ? firstResult : { found: false };
}

function inspectTopLevelJsonRpcId(line) {
  return inspectJsonIdToken(line, 'id', null);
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
      sock.write(JSON.stringify({ token: TOKEN, reqId: reqKey, tool, args }) + '\\n');
    });
    sock.setEncoding('utf8');
    sock.on('data', (chunk) => {
      buf += chunk;
      if (Buffer.byteLength(buf, 'utf8') > MAX_RUNNER_RESPONSE_BYTES) return done({ text: 'Oversized response from Superspace runner', error: true });
      const nl = buf.indexOf('\\n');
      if (nl < 0) return;
      try {
        const res = JSON.parse(buf.slice(0, nl));
        const images = sanitizeImages(res?.images);
        done({
          text: typeof res?.text === 'string' ? res.text : '',
          error: res?.error === true,
          ...(images.length ? { images } : {}),
        });
      } catch {
        done({ text: 'Malformed response from Superspace runner', error: true });
      }
    });
    sock.on('error', () => done({ text: 'Superspace session runner is unavailable', error: true }));
    sock.on('close', () => done({ text: 'Superspace session runner closed the tool call', error: true }));
  });
}

// Streaming O(1)-memory top-level JSON-RPC id tracker for oversized lines where "id" may appear
// either before or AFTER a multi-megabyte payload.
function createStreamingTopLevelIdScanner() {
  const decoder = new StringDecoder('utf8');
  let depth = 0;
  let inStr = false;
  let esc = false;
  let strBuf = '';
  let strTooLong = false;
  let expectColon = false;
  let expectIdValue = false;
  let readingNum = false;
  let numBuf = '';
  let readingIdStr = false;
  let idStrBuf = '';
  let count = 0;
  let first = { found: false };

  function finishNum() {
    readingNum = false;
    if (/^-?(?:0|[1-9]\\d*)$/.test(numBuf)) {
      try {
        const big = BigInt(numBuf);
        first = big > MAX_SAFE_BIG || big < MIN_SAFE_BIG ? { found: true, valid: false } : { found: true, valid: true, id: Number(numBuf) };
      } catch {
        first = { found: true, valid: false };
      }
    } else {
      first = { found: true, valid: false };
    }
    numBuf = '';
  }

  function appendKeyChar(chStr) {
    if (depth !== 1 || strTooLong) return;
    if (strBuf.length < 64) strBuf += chStr;
    else strTooLong = true;
  }

  function feedText(s) {
    for (let i = 0; i < s.length; i++) {
      const ch = s.charCodeAt(i);
      if (readingIdStr) {
        if (idStrBuf.length < 2048) idStrBuf += s[i];
        if (esc) { esc = false; }
        else if (ch === 92) { esc = true; }
        else if (ch === 34) {
          readingIdStr = false;
          try { first = { found: true, valid: true, id: JSON.parse(idStrBuf) }; } catch { first = { found: true, valid: false }; }
          idStrBuf = '';
        }
        continue;
      }
      if (readingNum) {
        if (ch === 44 || ch === 125 || ch === 93 || ch === 32 || ch === 9 || ch === 13 || ch === 10) {
          finishNum();
          // fall through to process delimiter ch
        } else {
          if (numBuf.length < 1024) numBuf += s[i];
          continue;
        }
      }
      if (inStr) {
        if (esc) { esc = false; appendKeyChar(s[i]); }
        else if (ch === 92) { esc = true; appendKeyChar(s[i]); }
        else if (ch === 34) {
          inStr = false;
          if (depth === 1 && !strTooLong) {
            try {
              if (JSON.parse('"' + strBuf + '"') === 'id') expectColon = true;
            } catch {}
          }
          strBuf = '';
          strTooLong = false;
        } else {
          appendKeyChar(s[i]);
        }
        continue;
      }
      if (expectIdValue) {
        if (ch === 32 || ch === 9 || ch === 13 || ch === 10) continue;
        expectIdValue = false;
        count++;
        if (count > 1) {
          first = { found: true, valid: false };
          // still process structural char below
        } else if (ch === 34) {
          readingIdStr = true;
          idStrBuf = '"';
          esc = false;
          continue;
        } else if ((ch >= 48 && ch <= 57) || ch === 45) {
          readingNum = true;
          numBuf = s[i];
          continue;
        } else {
          first = { found: true, valid: false };
        }
      }
      if (expectColon) {
        if (ch === 32 || ch === 9 || ch === 13 || ch === 10) continue;
        expectColon = false;
        if (ch === 58) { expectIdValue = true; continue; }
      }
      if (ch === 34) { inStr = true; esc = false; strBuf = ''; strTooLong = false; }
      else if (ch === 123 || ch === 91) depth++;
      else if (ch === 125 || ch === 93) depth--;
    }
  }

  function feed(buf) {
    feedText(decoder.write(buf));
  }

  function finish() {
    const tail = decoder.end();
    if (tail) feedText(tail);
    if (readingNum || readingIdStr || expectIdValue) return { found: true, valid: false };
    return count === 1 ? first : count > 1 ? { found: true, valid: false } : { found: false };
  }

  return { feed, finish };
}

function handleOversizedLine(inspected) {
  if (inspected.found && inspected.valid) {
    writeJson({
      jsonrpc: '2.0',
      id: inspected.id,
      error: { code: -32600, message: 'Request exceeds maximum bridge payload size (8 MiB)' },
    });
  } else {
    writeJson({
      jsonrpc: '2.0',
      id: null,
      error: { code: -32600, message: 'Request exceeds maximum bridge payload size (8 MiB)' },
    });
  }
}

function handleLine(line) {
  if (!line.trim()) return;
  const inspectedId = inspectTopLevelJsonRpcId(line);
  let msg;
  try {
    msg = JSON.parse(line);
  } catch {
    return;
  }
  if (!msg || typeof msg !== 'object' || Array.isArray(msg)) return;
  const hasOwnId = Object.prototype.hasOwnProperty.call(msg, 'id') && msg.id !== undefined;
  const method = typeof msg.method === 'string' ? msg.method : '';

  // Handle MCP cancellation notifications using strict raw-token validation so fractional or duplicate IDs never round into an active ID.
  if (!hasOwnId) {
    if (method === 'notifications/cancelled') {
      const inspectedCancel = inspectJsonIdToken(line, 'requestId', 'params');
      if (inspectedCancel.found && inspectedCancel.valid && isValidRpcId(msg.params?.requestId) && inspectedCancel.id === msg.params.requestId) {
        const cancel = inFlight.get(idKey(inspectedCancel.id));
        if (cancel) cancel();
      }
    }
    return;
  }

  // Strictly validate JSON-RPC id: only strings and safe integers (never null, objects, booleans, floats, duplicate id keys, or unsafe >2^53 ints).
  if (!isValidRpcId(msg.id) || (inspectedId.found && !inspectedId.valid)) {
    return writeJson({
      jsonrpc: '2.0',
      id: null,
      error: { code: -32600, message: 'Invalid JSON-RPC request id' },
    });
  }

  // Enforce in-flight request ID uniqueness BEFORE ALL method handlers (including ping/initialize/tools/list).
  const reqKey = idKey(msg.id);
  if (inFlight.has(reqKey)) {
    return writeJson({
      jsonrpc: '2.0',
      id: msg.id,
      error: { code: -32600, message: 'Duplicate in-flight request id' },
    });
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
        instructions: SERVER_INSTRUCTIONS,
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
    const args = stripToolSummary(msg.params?.arguments);
    void callRunner(reqKey, name, args).then((ans) => {
      const content = [{ type: 'text', text: ans.text }];
      if (Array.isArray(ans.images)) {
        for (const img of ans.images) {
          content.push({ type: 'image', data: img.data, mimeType: img.mimeType });
        }
      }
      writeJson({
        jsonrpc: '2.0',
        id: msg.id,
        result: {
          content,
          ...(ans.error ? { isError: true } : {}),
        },
      });
    });
    return;
  }

  writeJson({ jsonrpc: '2.0', id: msg.id, error: { code: -32601, message: 'Method not found: ' + method } });
}

// Bounded streaming byte line reader: never buffers more than MAX_LINE_BYTES per line.
let chunks = [];
let bufferedBytes = 0;
let droppingOversized = false;
let oversizedScanner = null;

function flushCurrentLine() {
  if (droppingOversized) {
    handleOversizedLine(oversizedScanner ? oversizedScanner.finish() : { found: false });
    droppingOversized = false;
    oversizedScanner = null;
    chunks = [];
    bufferedBytes = 0;
    return;
  }
  if (bufferedBytes === 0) return;
  const full = chunks.length === 1 ? chunks[0] : Buffer.concat(chunks, bufferedBytes);
  chunks = [];
  bufferedBytes = 0;
  let end = full.length;
  if (end > 0 && full[end - 1] === 13) end--;
  handleLine(full.subarray(0, end).toString('utf8'));
}

process.stdin.on('data', (chunk) => {
  const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk, 'utf8');
  let offset = 0;
  while (offset < buf.length) {
    const nl = buf.indexOf(10, offset);
    const segEnd = nl >= 0 ? nl : buf.length;
    const seg = buf.subarray(offset, segEnd);
    if (!droppingOversized) {
      if (bufferedBytes + seg.length > MAX_LINE_BYTES) {
        oversizedScanner = createStreamingTopLevelIdScanner();
        for (const prev of chunks) oversizedScanner.feed(prev);
        oversizedScanner.feed(seg);
        chunks = [];
        bufferedBytes = 0;
        droppingOversized = true;
      } else if (seg.length > 0) {
        chunks.push(seg);
        bufferedBytes += seg.length;
      }
    } else if (seg.length > 0 && oversizedScanner) {
      oversizedScanner.feed(seg);
    }
    if (nl >= 0) {
      flushCurrentLine();
      offset = nl + 1;
    } else {
      offset = buf.length;
    }
  }
});

process.stdin.on('end', () => {
  if (droppingOversized || bufferedBytes > 0) flushCurrentLine();
});
`;
}
