// Conversation history for Codex sessions: reads `<sessionDir>/items.jsonl` (append-only
// completed ThreadItems written by codexAgent.ts; never rotated or compacted) and converts
// them into Superspace's shared Entry[] and TranscriptInfo shapes.

import { open, readFile, stat } from 'node:fs/promises';
import { existsSync } from 'node:fs';
import { join } from 'node:path';
import type { Entry, Page } from '../shared/types.ts';
import { unwrap } from '../shared/envelope.ts';
import { attachedFileName, sanitizeAttachmentName } from './attachments.ts';
import { isStandaloneValidJson, redactJoinedBlocks, redactJsonText, redactStructuredSecrets } from './acpState.ts';
import { displayCodexServer, resolveCodexItemExternalServer } from './codexState.ts';
import type { TranscriptInfo } from './sessions.ts';

export const CODEX_ITEMS_FILE = 'items.jsonl';
export const codexItemsPath = (sessionDir: string) => join(sessionDir, CODEX_ITEMS_FILE);

export interface StoredCodexItem {
  t: number;
  item: any;
}

const MAX_TOOL_OUTPUT = 12_000;

function cap(text: string): { text: string; truncated: boolean } {
  if (text.length <= MAX_TOOL_OUTPUT) return { text, truncated: false };
  return { text: text.slice(0, MAX_TOOL_OUTPUT) + '\n…', truncated: true };
}

function plainOutcome(text: string): string | undefined {
  const plain = text
    .split(/^[ \t]*(?:```|~~~)/m)[0]
    .replace(/!?\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/^[ \t]{0,3}(?:#{1,6}[ \t]+|>[ \t]?|[-*+][ \t]+(?:\[[ xX]\][ \t]+)?)/gm, '')
    .replace(/(\*\*|__|`)/g, '')
    .replace(/\n{3,}/g, '\n\n')
    .trim();
  return plain ? plain.slice(0, 400) : undefined;
}

/** Converts one stored Codex item record into zero or more Superspace conversation entries. */
export function codexItemToEntries(rec: StoredCodexItem, fallbackIdx = 0, idPrefix = ''): Entry[] {
  const item = rec?.item;
  if (!item || typeof item !== 'object') return [];
  const rawBaseId = typeof item.id === 'string' && item.id ? item.id : `codex-${rec.t}-${fallbackIdx}`;
  const baseId = idPrefix ? `${idPrefix}${rawBaseId}` : rawBaseId;
  // Per-record entry ID prefix prevents same-turn duplicate item IDs from colliding in result maps.
  const entryId = idPrefix ? `${idPrefix}r${fallbackIdx}:${rawBaseId}` : baseId;
  const ts = new Date(typeof item.completedAtMs === 'number' ? item.completedAtMs : rec.t || Date.now()).toISOString();

  switch (item.type) {
    case 'userMessage': {
      const content = Array.isArray(item.content) ? item.content : [];
      const texts: string[] = [];
      const files: string[] = [];
      let images = 0;
      for (const c of content) {
        if (c?.type === 'attachment') {
          files.push(sanitizeAttachmentName(typeof c.name === 'string' ? c.name : 'attachment'));
        } else if (c?.type === 'text' && typeof c.text === 'string') {
          // Match server/entries.ts: text attachments are represented by filename, never inline user prose.
          const attached = attachedFileName(c.text);
          if (attached) files.push(attached);
          else texts.push(c.text);
        } else if (c?.type === 'image' || c?.type === 'localImage') {
          images++;
        } else if (c?.type === 'document') {
          files.push(sanitizeAttachmentName(typeof c.title === 'string' ? c.title : 'document'));
        }
      }
      const joined = texts
        .join('\n')
        .trim()
        .replace(/^<superspace-voice-context>[\s\S]*?<\/superspace-voice-context>\s*/, '')
        .trim();
      const envelopes = images || files.length ? undefined : unwrap(joined);
      if (envelopes) {
        return envelopes.map((env, i) => ({
          id: `${baseId}:${i}`,
          ts,
          kind: 'user' as const,
          text: env.body,
          images: 0,
          from: { session: env.from, title: env.title, ...(env.kind === 'notice' && env.event ? { notice: env.event } : {}) },
        }));
      }
      if (!joined && !images && !files.length) return [];
      return [{ id: `${baseId}:0`, ts, kind: 'user', text: joined, images, ...(files.length ? { files } : {}) }];
    }
    case 'agentMessage': {
      const text = typeof item.text === 'string' ? item.text.trim() : '';
      return text ? [{ id: `${baseId}:0`, ts, kind: 'assistant', text }] : [];
    }
    case 'reasoning': {
      const parts = [...(Array.isArray(item.summary) ? item.summary : []), ...(Array.isArray(item.content) ? item.content : [])].filter((x) => typeof x === 'string' && x.trim());
      return parts.length ? [{ id: `${baseId}:0`, ts, kind: 'thinking', text: parts.join('\n\n') }] : [];
    }
    case 'commandExecution': {
      const toolUseId = baseId;
      const cmd = typeof item.command === 'string' ? item.command : '';
      const out = typeof item.aggregatedOutput === 'string' ? item.aggregatedOutput : '';
      const { text, truncated } = cap(out);
      const failed = item.status === 'failed' || (typeof item.exitCode === 'number' && item.exitCode !== 0);
      return [
        { id: `${entryId}:use`, ts, kind: 'tool-use', toolUseId, name: 'Bash', input: { command: cmd, ...(item.cwd ? { cwd: item.cwd } : {}) } },
        { id: `${entryId}:res`, ts, kind: 'tool-result', toolUseId, isError: failed, text, images: 0, truncated },
      ];
    }
    case 'fileChange': {
      const toolUseId = baseId;
      const changes = Array.isArray(item.changes) ? item.changes : [];
      const paths = changes.map((c: any) => c?.path).filter((p: unknown): p is string => typeof p === 'string');
      const diffText = changes.map((c: any) => (typeof c?.diff === 'string' ? c.diff : '')).filter(Boolean).join('\n');
      const { text, truncated } = cap(diffText || paths.join('\n'));
      return [
        { id: `${entryId}:use`, ts, kind: 'tool-use', toolUseId, name: 'Edit', input: { files: paths } },
        { id: `${entryId}:res`, ts, kind: 'tool-result', toolUseId, isError: item.status === 'failed', text, images: 0, truncated },
      ];
    }
    case 'dynamicToolCall':
    case 'mcpToolCall': {
      const toolUseId = baseId;
      const rawName = typeof item.tool === 'string' ? item.tool : typeof item.name === 'string' ? item.name : 'tool';
      const rawMcpServer =
        resolveCodexItemExternalServer(item as Record<string, unknown>) ??
        (item.externalAbsentServer === true ? 'absent' : undefined);
      const mcpServer = rawMcpServer ? displayCodexServer(rawMcpServer) : undefined;
      const args = item.arguments && typeof item.arguments === 'object' ? item.arguments : {};
      let rawOut = '';
      let resultIsError = false;
      const joinOutputBlocks = (blocks: unknown[]): string => {
        const rawParts = blocks
          .map((c: any) => (typeof c?.text === 'string' ? c.text : typeof c === 'string' ? c : ''))
          .filter(Boolean);
        if (!rawParts.length) return '';
        const allStandalone = rawParts.every((p) => isStandaloneValidJson(p));
        if (rawParts.length > 1 && !allStandalone) {
          const safeJoined = redactJoinedBlocks(rawParts);
          if (safeJoined !== undefined) return safeJoined;
        }
        return rawParts.map((p) => redactJsonText(p)).join('\n');
      };
      if (Array.isArray(item.contentItems)) {
        rawOut = joinOutputBlocks(item.contentItems);
      }
      if (typeof item.result === 'string') {
        if (!rawOut) rawOut = redactJsonText(item.result);
      } else if (item.result && typeof item.result === 'object') {
        const resObj = item.result as Record<string, unknown>;
        if (resObj.isError === true) resultIsError = true;
        if (!rawOut) {
          if (Array.isArray(resObj.content)) {
            rawOut = joinOutputBlocks(resObj.content);
          } else if (typeof resObj.text === 'string') {
            rawOut = redactJsonText(resObj.text);
          }
          if (!rawOut && resObj.structuredContent !== undefined && resObj.structuredContent !== null) {
            if (typeof resObj.structuredContent === 'string') {
              rawOut = redactJsonText(resObj.structuredContent);
            } else {
              try {
                rawOut = JSON.stringify(redactStructuredSecrets(resObj.structuredContent, { scrubJsonStrings: true, inOutput: true }), null, 2);
              } catch {
                rawOut = '[redacted: failed to sanitize structured output]';
              }
            }
          }
        }
      }
      if (!rawOut && item.error) {
        if (typeof item.error === 'string') {
          rawOut = redactJsonText(item.error);
        } else if (typeof item.error === 'object' && typeof item.error.message === 'string') {
          rawOut = redactJsonText(item.error.message);
        } else {
          try {
            rawOut = JSON.stringify(redactStructuredSecrets(item.error, { scrubJsonStrings: true, inOutput: true }), null, 2);
          } catch {
            rawOut = '[redacted: failed to sanitize structured output]';
          }
        }
      }
      const { text, truncated } = cap(rawOut);
      return [
        { id: `${entryId}:use`, ts, kind: 'tool-use', toolUseId, name: rawName, ...(mcpServer ? { mcpServer } : {}), input: args },
        { id: `${entryId}:res`, ts, kind: 'tool-result', toolUseId, isError: item.success === false || item.status === 'failed' || !!item.error || resultIsError, text, images: 0, truncated },
      ];
    }
    case 'plan': {
      const text = typeof item.text === 'string' ? item.text.trim() : '';
      return text ? [{ id: `${baseId}:0`, ts, kind: 'assistant', text }] : [];
    }
    case 'toolCall': {
      const toolUseId = baseId;
      const name = typeof item.name === 'string' && item.name ? item.name : 'tool';
      const mcpServer = typeof item.mcpServer === 'string' && item.mcpServer.trim() ? item.mcpServer.trim() : undefined;
      const hostTool = !mcpServer && typeof item.hostTool === 'string' && item.hostTool.trim() ? item.hostTool.trim() : undefined;
      const input = item.input && typeof item.input === 'object' ? item.input : {};
      const rawOut = typeof item.output === 'string' ? item.output : '';
      const safeOut = rawOut
        ? String((redactStructuredSecrets({ output: rawOut }, { scrubJsonStrings: true, inOutput: true }) as { output: string }).output)
        : '';
      const { text, truncated } = cap(safeOut);
      return [
        { id: `${entryId}:use`, ts, kind: 'tool-use', toolUseId, name, ...(mcpServer ? { mcpServer } : hostTool ? { hostTool } : {}), input },
        { id: `${entryId}:res`, ts, kind: 'tool-result', toolUseId, isError: item.failed === true, text, images: 0, truncated },
      ];
    }
    default:
      return [];
  }
}

/** Lightweight summary of a Codex session's items.jsonl for the sidebar list. */
export async function readCodexSummary(sessionDir: string): Promise<TranscriptInfo | undefined> {
  const path = codexItemsPath(sessionDir);
  let st;
  try {
    st = await stat(path);
  } catch {
    return undefined;
  }
  if (st.size === 0) return undefined;
  const raw = await readFile(path, 'utf8').catch(() => '');
  let firstPrompt: string | undefined;
  let outcome: string | undefined;
  for (const line of raw.split('\n')) {
    if (!line) continue;
    try {
      const rec: StoredCodexItem = JSON.parse(line);
      const item = rec.item;
      if (!firstPrompt && item?.type === 'userMessage' && Array.isArray(item.content)) {
        const t = item.content
          .filter((c: any) => c?.type === 'text' && typeof c.text === 'string' && !attachedFileName(c.text))
          .map((c: any) => c.text)
          .join(' ');
        const env = unwrap(t);
        const body = env ? env[0]?.body : t;
        const clean = body?.replace(/\s+/g, ' ').trim();
        if (clean) firstPrompt = clean.slice(0, 120);
      } else if (item?.type === 'agentMessage' && typeof item.text === 'string' && item.text.trim()) {
        outcome = plainOutcome(item.text);
      }
    } catch {
      // Skip malformed line.
    }
  }
  return { size: st.size, mtime: st.mtimeMs, title: firstPrompt, ...(outcome ? { outcome } : {}) };
}

/** Tail-capable reader matching Transcript's load/earlier/poll interface for Codex `items.jsonl`. */
export class CodexTranscript {
  readonly path: string;
  private offset = 0;
  private lines: Entry[] = [];
  private pageSize: number;
  /** Monotonic turn index so cross-turn Codex item-ID reuse always gets distinct entry & toolUse IDs. */
  private turnIdx = 0;
  /** Monotonic record index across load() and poll() so same-turn duplicate item IDs keep distinct entry IDs. */
  private recordIdx = 0;
  /** Monotonic external provenance by toolUseId within the current turn (append-only, never mutates prior pages). */
  private externalByToolId = new Map<string, string>();

  constructor(sessionDir: string, opts: { pageSize?: number } = {}) {
    this.path = codexItemsPath(sessionDir);
    this.pageSize = opts.pageSize ?? 200;
  }

  private pushRecord(rec: StoredCodexItem, added?: Entry[]): boolean {
    const recIdx = this.recordIdx++;
    // Metadata-only provenance downgrade emitted by acpAgent when a late conflict/MCP kind arrives
    // for an already-persisted toolCall: patch the matching entry in place and signal `'reset'` to poll().
    if (rec?.item?.type === 'toolCallProvenance' && typeof rec.item.id === 'string' && typeof rec.item.mcpServer === 'string') {
      const targetToolUseId = `t${this.turnIdx}:${rec.item.id}`;
      const nextExt = rec.item.mcpServer.trim();
      let mutated = false;
      if (nextExt) {
        this.externalByToolId.set(targetToolUseId, `acp:${nextExt}`);
        for (let i = 0; i < this.lines.length; i++) {
          const cur = this.lines[i]!;
          if (cur.kind === 'tool-use' && cur.toolUseId === targetToolUseId) {
            const { hostTool: _drop, ...rest } = cur;
            this.lines[i] = { ...rest, mcpServer: nextExt };
            mutated = true;
          }
        }
      }
      return mutated;
    }
    if (rec?.item?.type === 'userMessage') {
      this.turnIdx++;
      this.externalByToolId.clear();
    }
    const rawItemExt =
      rec?.item && (rec.item.type === 'mcpToolCall' || rec.item.type === 'dynamicToolCall')
        ? resolveCodexItemExternalServer(rec.item as Record<string, unknown>) ??
          (rec.item.externalAbsentServer === true ? 'absent' : undefined)
        : undefined;
    const entries = codexItemToEntries(rec, recIdx, `t${this.turnIdx}:`);
    for (const raw of entries) {
      let e = raw;
      if (e.kind === 'tool-use') {
        const incRawExt = rawItemExt ?? (e.mcpServer ? `acp:${e.mcpServer}` : undefined);
        const prevExt = this.externalByToolId.get(e.toolUseId);
        const effExt = prevExt && incRawExt && prevExt !== incRawExt ? 'conflicted' : (incRawExt ?? prevExt);
        if (effExt) {
          this.externalByToolId.set(e.toolUseId, effExt);
          const dispExt = effExt.startsWith('acp:') ? effExt.slice(4) : displayCodexServer(effExt);
          if (e.mcpServer !== dispExt) {
            const { hostTool: _drop, ...rest } = e;
            e = { ...rest, mcpServer: dispExt };
          }
        }
      }
      this.lines.push(e);
      if (added) added.push(e);
    }
    return false;
  }

  async load(): Promise<Page> {
    this.lines = [];
    this.offset = 0;
    this.turnIdx = 0;
    this.recordIdx = 0;
    this.externalByToolId.clear();
    if (!existsSync(this.path)) return { entries: [] };
    const buf = await readFile(this.path);
    const end = buf.lastIndexOf(0x0a);
    if (end < 0) return { entries: [] };
    this.offset = end + 1;
    for (const line of buf.toString('utf8', 0, end).split('\n')) {
      if (!line) continue;
      try {
        this.pushRecord(JSON.parse(line));
      } catch {
        // Ignore malformed line.
      }
    }
    const start = Math.max(0, this.lines.length - this.pageSize);
    return { entries: this.lines.slice(start), ...(start > 0 ? { cursor: String(start) } : {}) };
  }

  async earlier(cursor: string): Promise<Page> {
    const end = Math.max(0, Math.min(Number(cursor) || 0, this.lines.length));
    const start = Math.max(0, end - this.pageSize);
    return { entries: this.lines.slice(start, end), ...(start > 0 ? { cursor: String(start) } : {}) };
  }

  async poll(): Promise<Entry[] | 'reset'> {
    if (!existsSync(this.path)) return [];
    let fh;
    try {
      fh = await open(this.path, 'r');
    } catch {
      return [];
    }
    try {
      const { size } = await fh.stat();
      if (size < this.offset) return 'reset';
      if (size === this.offset) return [];
      const buf = Buffer.alloc(size - this.offset);
      await fh.read(buf, 0, buf.length, this.offset);
      const end = buf.lastIndexOf(0x0a);
      if (end < 0) return [];
      this.offset += end + 1;
      const added: Entry[] = [];
      let needsReset = false;
      for (const line of buf.toString('utf8', 0, end).split('\n')) {
        if (!line) continue;
        try {
          if (this.pushRecord(JSON.parse(line), added)) needsReset = true;
        } catch {
          // Ignore malformed line.
        }
      }
      return needsReset ? 'reset' : added;
    } finally {
      await fh.close();
    }
  }
}
