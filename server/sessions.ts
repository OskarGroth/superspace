// What a transcript says, for a session's card: its folder, title, checklist and latest reply.
// Read for Superspace's own sessions (kept in its database, so a restart reads only what
// changed) and, only while Oskar picks one to import, for the conversations he may import
// (kept in memory only). Transcripts stay the truth and are never written.

import { open, readFile, stat } from 'node:fs/promises';
import { basename, dirname, join } from 'node:path';
import type { ChecklistItem, SessionSummary } from '../shared/types.ts';
import { checklistItems, emptyChecklist, followChecklist, hasChecklist, parseChecklist, type ChecklistState } from './checklist.ts';
import type { Db } from './db.ts';
import type { StatementSync } from 'node:sqlite';

const HEAD_BYTES = 64 * 1024;
const TAIL_BYTES = 256 * 1024;

interface FileMeta {
  size: number;
  mtime: number;
  cwd?: string;
  firstPrompt?: string;
  tailTitle?: string;
  checklist?: ChecklistState;
  outcome?: string;
}

/** The text of an assistant reply Claude wrote: not a subagent's, nor one Claude Code made up (an API error, a placeholder). */
function textOf(rec: any): string | undefined {
  if (rec.type !== 'assistant' || rec.isSidechain || rec.isApiErrorMessage || rec.message?.model === '<synthetic>') return undefined;
  const c = rec.message?.content;
  if (!Array.isArray(c)) return undefined;
  const parts = c.filter((b: any) => b?.type === 'text' && typeof b.text === 'string' && b.text.trim()).map((b: any) => b.text);
  return parts.length ? parts.join('\n') : undefined;
}

/** An assistant message's opening, as plain text for a card: up to the first code block, without markdown marks. */
export function replyText(rec: any): string | undefined {
  const text = textOf(rec) ?? '';
  const plain = text
    .split(/^[ \t]*(?:```|~~~)/m)[0]
    .replace(/!?\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/^[ \t]{0,3}(?:#{1,6}[ \t]+|>[ \t]?|[-*+][ \t]+(?:\[[ xX]\][ \t]+)?)/gm, '')
    .replace(/(\*\*|__|`)/g, '')
    .replace(/\n{3,}/g, '\n\n')
    .trim();
  return plain ? plain.slice(0, 400) : undefined;
}

async function readRange(path: string, start: number, length: number): Promise<string> {
  const fh = await open(path, 'r');
  try {
    const buf = Buffer.alloc(length);
    const { bytesRead } = await fh.read(buf, 0, length, start);
    return buf.toString('utf8', 0, bytesRead);
  } finally {
    await fh.close();
  }
}

function* jsonLines(text: string, dropFirst: boolean, dropLast: boolean): Generator<any> {
  const lines = text.split('\n');
  if (dropFirst) lines.shift();
  if (dropLast) lines.pop();
  for (const line of lines) {
    if (!line) continue;
    try {
      yield JSON.parse(line);
    } catch {
      // Cut-off or malformed line.
    }
  }
}

function promptText(rec: any): string | undefined {
  if (rec.type !== 'user' || rec.isMeta || rec.isSidechain || rec.isCompactSummary) return undefined;
  const c = rec.message?.content;
  let text = typeof c === 'string' ? c : Array.isArray(c) ? c.filter((b: any) => b?.type === 'text').map((b: any) => b.text).join(' ') : '';
  if (!text || text.includes('<local-command') || text.includes('<command-name>')) return undefined;
  text = text.replace(/<system-reminder>[\s\S]*?<\/system-reminder>/g, '').replace(/\s+/g, ' ').trim();
  return text ? text.slice(0, 120) : undefined;
}

/** Repository root for worktree sessions (Claude or Superspace worktrees), otherwise the folder itself. */
export function projectOf(cwd: string | undefined, slug: string): SessionSummary['project'] {
  if (!cwd) return { key: slug, name: slug.replace(/^-/, '').split('-').filter(Boolean).pop() ?? slug, path: '' };
  const root = cwd.split(/\/(?:\.claude|\.superspace)\/worktrees\//)[0];
  return { key: root, name: basename(root) || root, path: root };
}

/** What a transcript says, as of its size and time. */
export interface TranscriptInfo {
  size: number;
  mtime: number;
  cwd?: string;
  /** A title someone set (the title file, or one in the transcript), Claude's own, or the first prompt. */
  title?: string;
  checklist?: ChecklistItem[];
  outcome?: string;
}

export class TranscriptIndex {
  private meta = new Map<string, FileMeta>();
  private saveMeta?: StatementSync;
  private dropMeta?: StatementSync;

  /**
   * With a database, what each transcript's head and tail say is kept there, so a restart
   * reads only transcripts that changed since (the index is rebuildable; transcripts stay the truth).
   */
  constructor(db?: Db) {
    this.saveMeta = db?.sql.prepare('INSERT OR REPLACE INTO transcript_meta (path, size, mtime, cwd, first_prompt, tail_title, checklist, outcome) VALUES (?, ?, ?, ?, ?, ?, ?, ?)');
    this.dropMeta = db?.sql.prepare('DELETE FROM transcript_meta WHERE path = ?');
    for (const r of (db?.sql.prepare('SELECT path, size, mtime, cwd, first_prompt, tail_title, checklist, outcome FROM transcript_meta').all() ?? []) as any[]) {
      this.meta.set(r.path, { size: r.size, mtime: r.mtime, cwd: r.cwd ?? undefined, firstPrompt: r.first_prompt ?? undefined, tailTitle: r.tail_title ?? undefined, checklist: parseChecklist(r.checklist), outcome: r.outcome ?? undefined });
    }
  }

  /** What the transcript at `path` says; undefined when it's missing or empty. */
  async read(path: string): Promise<TranscriptInfo | undefined> {
    let st;
    try {
      st = await stat(path);
    } catch {
      return undefined;
    }
    if (st.size === 0) return undefined;
    const meta = await this.fileMeta(path, st.size, st.mtimeMs);
    const checklist = checklistItems(meta.checklist);
    return {
      size: st.size,
      mtime: st.mtimeMs,
      cwd: meta.cwd,
      title: (await titleFile(path)) ?? meta.tailTitle ?? meta.firstPrompt,
      ...(checklist ? { checklist } : {}),
      ...(meta.outcome ? { outcome: meta.outcome } : {}),
    };
  }

  /** Forgets every transcript but these (a rebuildable cache: nothing else is lost). */
  prune(keep: Set<string>): void {
    for (const path of this.meta.keys()) {
      if (keep.has(path)) continue;
      this.meta.delete(path);
      this.dropMeta?.run(path);
    }
  }

  /** Transcripts it knows, for tests and pruning. */
  paths(): string[] {
    return [...this.meta.keys()];
  }

  private async fileMeta(path: string, size: number, mtime: number): Promise<FileMeta> {
    const prev = this.meta.get(path);
    if (prev && prev.size === size && prev.mtime === mtime) return prev;
    const meta: FileMeta = { size, mtime, cwd: prev?.cwd, firstPrompt: prev?.firstPrompt };
    try {
      if (!meta.cwd || !meta.firstPrompt) {
        const head = await readRange(path, 0, Math.min(size, HEAD_BYTES));
        for (const rec of jsonLines(head, false, size > HEAD_BYTES)) {
          if (!meta.cwd && typeof rec.cwd === 'string') meta.cwd = rec.cwd;
          meta.firstPrompt ??= promptText(rec);
          if (meta.cwd && meta.firstPrompt) break;
        }
      }
      const start = Math.max(0, size - TAIL_BYTES);
      const tail = await readRange(path, start, size - start);
      let custom: string | undefined;
      let agent: string | undefined;
      let summary: string | undefined;
      let ai: string | undefined;
      // Carried from the last read: the checklist is built up over the whole transcript.
      const checklist = prev?.checklist ? structuredClone(prev.checklist) : emptyChecklist();
      let outcome = prev?.outcome;
      for (const rec of jsonLines(tail, start > 0, false)) {
        followChecklist(checklist, rec);
        // The latest reply, even one that's only code (then there's nothing to show).
        if (textOf(rec)) outcome = replyText(rec);
        if (rec.type === 'custom-title' && typeof rec.customTitle === 'string') custom = rec.customTitle;
        else if (rec.type === 'agent-name' && typeof rec.agentName === 'string') agent = rec.agentName;
        else if (rec.type === 'ai-title' && typeof (rec.aiTitle ?? rec.title) === 'string') ai = rec.aiTitle ?? rec.title;
        else if (rec.type === 'summary' && typeof rec.summary === 'string') summary = rec.summary;
        if (typeof rec.cwd === 'string') meta.cwd = rec.cwd;
      }
      // Titles someone set win over Claude's generated one.
      meta.tailTitle = (custom || agent || ai || summary || prev?.tailTitle)?.trim() || undefined;
      meta.checklist = hasChecklist(checklist) ? checklist : undefined;
      meta.outcome = outcome;
    } catch {
      // Unreadable right now: keep what we had, and don't remember this size and time as read,
      // so the next look reads it again (and carries on from what we had).
      return prev ?? meta;
    }
    this.meta.set(path, meta);
    this.saveMeta?.run(path, size, mtime, meta.cwd ?? null, meta.firstPrompt ?? null, meta.tailTitle ?? null, meta.checklist ? JSON.stringify(meta.checklist) : null, meta.outcome ?? null);
    return meta;
  }
}

/** A title Claude Code keeps beside the transcript (<id>/custom-title.json), when there is one. */
async function titleFile(path: string): Promise<string | undefined> {
  try {
    const raw = JSON.parse(await readFile(join(dirname(path), basename(path, '.jsonl'), 'custom-title.json'), 'utf8'));
    return typeof raw?.customTitle === 'string' && raw.customTitle.trim() ? raw.customTitle : undefined;
  } catch {
    return undefined;
  }
}
