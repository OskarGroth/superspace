// Turns raw transcript records into the visible entries the UI renders.
// Records are untrusted data: nothing here acts on their content.

import type { DiffHunk, Entry } from '../shared/types.ts';
import { unwrap } from '../shared/envelope.ts';
import { attachedFileName } from './attachments.ts';
import { resolveClaudeBlockExternalServer } from './streamState.ts';

export type RawRecord = Record<string, any>;

const MAX_RESULT_CHARS = 30_000;
const MAX_INPUT_STRING = 20_000;
const ANSI = /\x1b\[[0-9;?]*[ -/]*[@-~]/g;

function capString(s: string, max: number): string {
  return s.length > max ? s.slice(0, max) + `\n… (${(s.length - max).toLocaleString()} more characters)` : s;
}

function capInput(value: unknown, depth = 0): unknown {
  if (typeof value === 'string') return capString(value, MAX_INPUT_STRING);
  if (depth > 6 || value === null || typeof value !== 'object') return value;
  if (Array.isArray(value)) return value.slice(0, 200).map((v) => capInput(v, depth + 1));
  const out: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(value)) out[k] = capInput(v, depth + 1);
  return out;
}

function tag(text: string, name: string): string | undefined {
  const m = text.match(new RegExp(`<${name}>([\\s\\S]*?)</${name}>`));
  return m ? m[1].trim() : undefined;
}

function stripReminders(text: string): string {
  return text
    .replace(/^<superspace-voice-context>[\s\S]*?<\/superspace-voice-context>\s*/, '')
    .replace(/<system-reminder>[\s\S]*?<\/system-reminder>/g, '')
    .trim();
}

/** User text: Oskar's, or messages and notices from other Superspace sessions (each its own entry). */
function userTextEntries(id: string, ts: string | undefined, raw: string, images: number, files: string[] = [], imageKeys: string[] = []): Entry[] {
  const envelopes = images || files.length ? undefined : unwrap(raw);
  if (envelopes) {
    return envelopes.map((e, i) => ({ id: i ? `${id}:a${i}` : id, ts, kind: 'user', text: e.body, images: 0, from: { session: e.from, ...(e.title ? { title: e.title } : {}), ...(e.kind === 'notice' ? { notice: e.event ?? 'turn' } : {}) } }));
  }
  const e = userTextEntry(id, ts, raw, images, files, imageKeys);
  return e ? [e] : [];
}

function userTextEntry(id: string, ts: string | undefined, raw: string, images: number, files: string[] = [], imageKeys: string[] = []): Entry | undefined {
  const command = tag(raw, 'command-name');
  if (command) {
    const args = tag(raw, 'command-args');
    return { id, ts, kind: 'user', text: '', images, command: args ? `${command} ${args}` : command };
  }
  if (raw.includes('<local-command-caveat>')) return undefined;
  const stdout = tag(raw, 'local-command-stdout') ?? tag(raw, 'local-command-stderr');
  if (stdout !== undefined) {
    const text = stdout.replace(ANSI, '').trim();
    return text ? { id, ts, kind: 'notice', tone: 'info', text } : undefined;
  }
  if (/^\[Request interrupted by user[^\]]*\]$/.test(raw.trim())) {
    return { id, ts, kind: 'notice', tone: 'info', text: 'Interrupted' };
  }
  const text = stripReminders(raw);
  if (!text && images === 0 && !files.length) return undefined;
  return { id, ts, kind: 'user', text, images, ...(imageKeys.length ? { imageKeys } : {}), ...(files.length ? { files } : {}) };
}

/** `key` is the result block's place in the record (uuid.index), for keys of its images. */
function resultContent(content: unknown, key?: string): { text: string; images: number; imageKeys: string[] } {
  if (typeof content === 'string') return { text: content, images: 0, imageKeys: [] };
  let text = '';
  const imageKeys: string[] = [];
  if (Array.isArray(content)) {
    content.forEach((block: any, j: number) => {
      if (block?.type === 'text' && typeof block.text === 'string') text += (text ? '\n' : '') + block.text;
      else if (block?.type === 'image') imageKeys.push(`${key}.${j}`);
    });
  }
  return { text, images: imageKeys.length, imageKeys: key ? imageKeys : [] };
}

function patchOf(toolUseResult: unknown): DiffHunk[] | undefined {
  const patch = (toolUseResult as any)?.structuredPatch;
  if (!Array.isArray(patch)) return undefined;
  return patch
    .filter((h: any) => h && Array.isArray(h.lines))
    .map((h: any) => ({
      oldStart: Number(h.oldStart) || 0,
      oldLines: Number(h.oldLines) || 0,
      newStart: Number(h.newStart) || 0,
      newLines: Number(h.newLines) || 0,
      lines: h.lines.slice(0, 5000).map(String),
    }));
}

/** Visible entries for one record; internal records yield none. */
export function toEntries(rec: RawRecord): Entry[] {
  const uuid: string | undefined = rec.uuid;
  if (!uuid) return [];
  const ts: string | undefined = rec.timestamp;
  const out: Entry[] = [];

  if (rec.type === 'user') {
    if (rec.isMeta) return [];
    const content = rec.message?.content;
    if (rec.isCompactSummary) {
      const { text } = typeof content === 'string' ? { text: content } : resultContent(content);
      return [{ id: uuid, ts, kind: 'compact-summary', text }];
    }
    if (typeof content === 'string') return userTextEntries(uuid, ts, content, 0);
    if (!Array.isArray(content)) return [];
    const results = content.filter((b: any) => b?.type === 'tool_result');
    let text = '';
    let images = 0;
    const imageKeys: string[] = [];
    const files: string[] = [];
    content.forEach((block: any, i: number) => {
      // A text file attached in Superspace is shown by its name, not its contents.
      const attached = block?.type === 'text' && typeof block.text === 'string' ? attachedFileName(block.text) : undefined;
      if (attached) files.push(attached);
      else if (block?.type === 'text' && typeof block.text === 'string') text += (text ? '\n\n' : '') + block.text;
      else if (block?.type === 'image') {
        images++;
        imageKeys.push(`${uuid}.${i}`);
      } else if (block?.type === 'document') files.push(typeof block.title === 'string' ? block.title : 'document');
      else if (block?.type === 'tool_result') {
        const r = resultContent(block.content, `${uuid}.${i}`);
        const tur = results.length === 1 ? rec.toolUseResult : undefined;
        const agentId = typeof tur?.agentId === 'string' ? tur.agentId : undefined;
        out.push({
          id: `${uuid}:${i}`,
          ts,
          kind: 'tool-result',
          toolUseId: String(block.tool_use_id ?? ''),
          isError: block.is_error === true,
          text: capString(r.text.replace(ANSI, ''), MAX_RESULT_CHARS),
          images: r.images,
          ...(r.imageKeys.length ? { imageKeys: r.imageKeys } : {}),
          truncated: r.text.length > MAX_RESULT_CHARS,
          patch: patchOf(tur),
          agentId,
        });
      }
    });
    // Emit tool_result blocks BEFORE accompanying user text so results answer the prior turn's
    // tool_use blocks and the user text cleanly starts the next turn.
    if (text || images || files.length) out.push(...userTextEntries(`${uuid}:t`, ts, text, images, files, imageKeys));
    return out;
  }

  if (rec.type === 'assistant') {
    const content = rec.message?.content;
    if (rec.isApiErrorMessage) {
      const text = Array.isArray(content) ? content.map((b: any) => b?.text ?? '').join('\n') : String(content ?? '');
      return [{ id: uuid, ts, kind: 'notice', tone: 'error', text: text || 'API error' }];
    }
    if (!Array.isArray(content)) return [];
    content.forEach((block: any, i: number) => {
      const id = `${uuid}:${i}`;
      if (block?.type === 'text' && typeof block.text === 'string') {
        const text = block.text.trim();
        if (text && text !== '(no content)') out.push({ id, ts, kind: 'assistant', text: block.text });
      } else if (block?.type === 'thinking' && typeof block.thinking === 'string' && block.thinking.trim()) {
        out.push({ id, ts, kind: 'thinking', text: block.thinking });
      } else if (block?.type === 'tool_use') {
        const mcpServer = resolveClaudeBlockExternalServer(block as Record<string, unknown>);
        out.push({
          id,
          ts,
          kind: 'tool-use',
          toolUseId: String(block.id ?? ''),
          name: String(block.name ?? 'tool'),
          ...(mcpServer ? { mcpServer } : {}),
          input: (capInput(block.input ?? {}) as Record<string, unknown>) ?? {},
        });
      }
    });
    return out;
  }

  if (rec.type === 'system') {
    if (rec.subtype === 'compact_boundary') return [{ id: uuid, ts, kind: 'notice', tone: 'info', text: 'Conversation compacted' }];
    if (rec.subtype === 'api_error') {
      return [{ id: uuid, ts, kind: 'notice', tone: 'error', text: 'API error, retrying' }];
    }
    if (rec.subtype === 'informational' && typeof rec.content === 'string' && rec.content.trim()) {
      return [{ id: uuid, ts, kind: 'notice', tone: rec.level === 'error' ? 'error' : 'info', text: rec.content.replace(ANSI, '') }];
    }
  }
  return [];
}
