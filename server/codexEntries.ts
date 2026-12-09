// Conversation history for Codex sessions: reads `<sessionDir>/items.jsonl` (append-only
// completed ThreadItems written by codexAgent.ts; never rotated or compacted) and converts
// them into Superspace's shared Entry[] and TranscriptInfo shapes.

import { open, readFile, stat } from 'node:fs/promises';
import { existsSync } from 'node:fs';
import { join } from 'node:path';
import type { Entry, Page } from '../shared/types.ts';
import { unwrap } from '../shared/envelope.ts';
import { attachedFileName, sanitizeAttachmentName } from './attachments.ts';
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
export function codexItemToEntries(rec: StoredCodexItem, fallbackIdx = 0): Entry[] {
  const item = rec?.item;
  if (!item || typeof item !== 'object') return [];
  const baseId = typeof item.id === 'string' && item.id ? item.id : `codex-${rec.t}-${fallbackIdx}`;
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
      const joined = texts.join('\n').trim();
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
        { id: `${baseId}:use`, ts, kind: 'tool-use', toolUseId, name: 'Bash', input: { command: cmd, ...(item.cwd ? { cwd: item.cwd } : {}) } },
        { id: `${baseId}:res`, ts, kind: 'tool-result', toolUseId, isError: failed, text, images: 0, truncated },
      ];
    }
    case 'fileChange': {
      const toolUseId = baseId;
      const changes = Array.isArray(item.changes) ? item.changes : [];
      const paths = changes.map((c: any) => c?.path).filter((p: unknown): p is string => typeof p === 'string');
      const diffText = changes.map((c: any) => (typeof c?.diff === 'string' ? c.diff : '')).filter(Boolean).join('\n');
      const { text, truncated } = cap(diffText || paths.join('\n'));
      return [
        { id: `${baseId}:use`, ts, kind: 'tool-use', toolUseId, name: 'Edit', input: { files: paths } },
        { id: `${baseId}:res`, ts, kind: 'tool-result', toolUseId, isError: item.status === 'failed', text, images: 0, truncated },
      ];
    }
    case 'dynamicToolCall':
    case 'mcpToolCall': {
      const toolUseId = baseId;
      const name = typeof item.tool === 'string' ? item.tool : typeof item.name === 'string' ? item.name : 'tool';
      const args = item.arguments && typeof item.arguments === 'object' ? item.arguments : {};
      const rawOut = Array.isArray(item.contentItems)
        ? item.contentItems.map((c: any) => c?.text ?? '').filter(Boolean).join('\n')
        : typeof item.result === 'string'
          ? item.result
          : item.error
            ? String(item.error.message ?? item.error)
            : '';
      const { text, truncated } = cap(rawOut);
      return [
        { id: `${baseId}:use`, ts, kind: 'tool-use', toolUseId, name, input: args },
        { id: `${baseId}:res`, ts, kind: 'tool-result', toolUseId, isError: item.success === false || item.status === 'failed' || !!item.error, text, images: 0, truncated },
      ];
    }
    case 'plan': {
      const text = typeof item.text === 'string' ? item.text.trim() : '';
      return text ? [{ id: `${baseId}:0`, ts, kind: 'assistant', text }] : [];
    }
    case 'toolCall': {
      const toolUseId = baseId;
      const name = typeof item.name === 'string' && item.name ? item.name : 'tool';
      const input = item.input && typeof item.input === 'object' ? item.input : {};
      const rawOut = typeof item.output === 'string' ? item.output : '';
      const { text, truncated } = cap(rawOut);
      return [
        { id: `${baseId}:use`, ts, kind: 'tool-use', toolUseId, name, input },
        { id: `${baseId}:res`, ts, kind: 'tool-result', toolUseId, isError: item.failed === true, text, images: 0, truncated },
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

  constructor(sessionDir: string, opts: { pageSize?: number } = {}) {
    this.path = codexItemsPath(sessionDir);
    this.pageSize = opts.pageSize ?? 200;
  }

  async load(): Promise<Page> {
    this.lines = [];
    this.offset = 0;
    if (!existsSync(this.path)) return { entries: [] };
    const buf = await readFile(this.path);
    const end = buf.lastIndexOf(0x0a);
    if (end < 0) return { entries: [] };
    this.offset = end + 1;
    let idx = 0;
    for (const line of buf.toString('utf8', 0, end).split('\n')) {
      if (!line) continue;
      try {
        this.lines.push(...codexItemToEntries(JSON.parse(line), idx++));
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
      let idx = this.lines.length;
      for (const line of buf.toString('utf8', 0, end).split('\n')) {
        if (!line) continue;
        try {
          const entries = codexItemToEntries(JSON.parse(line), idx++);
          this.lines.push(...entries);
          added.push(...entries);
        } catch {
          // Ignore malformed line.
        }
      }
      return added;
    } finally {
      await fh.close();
    }
  }
}
