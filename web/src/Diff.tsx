// Diff parsing for edit tool calls + Solid 2 ref-mounted DiffView island.
// DiffView builds pure DOM nodes via `createElement` + `textContent` (zero `innerHTML`)
// and cleans up in `onSettled` per AGENTS.md Solid 2 island rules.

import { createEffect, createMemo, onSettled } from 'solid-js';
import { structuredPatch } from 'diff';
import type { DiffHunk, Entry } from '../../shared/types.ts';

type ToolUse = Extract<Entry, { kind: 'tool-use' }>;
type ToolResult = Extract<Entry, { kind: 'tool-result' }>;

export interface FileDiff {
  hunks: DiffHunk[];
  added: number;
  removed: number;
}

export interface DiffLineSelection {
  lineNumber: number;
  side: 'old' | 'new';
  text: string;
}

const MAX_LINES = 2000;

function fromHunks(hunks: DiffHunk[]): FileDiff {
  let added = 0;
  let removed = 0;
  for (const h of hunks)
    for (const l of h.lines) {
      if (l.startsWith('+')) added++;
      else if (l.startsWith('-')) removed++;
    }
  return { hunks, added, removed };
}

function fromStrings(oldText: string, newText: string): FileDiff {
  return fromHunks(structuredPatch('a', 'b', oldText, newText, '', '', { context: 3 }).hunks);
}

/** Diffs for native edit-like tool calls, preferring the patch Claude Code recorded with the result. */
export function editDiffs(use: ToolUse, result?: ToolResult, isExternal = false): FileDiff[] | undefined {
  if (isExternal || use.mcpServer) return undefined;
  const i = use.input as Record<string, any>;
  if (!['Edit', 'MultiEdit', 'Write'].includes(use.name)) return undefined;
  if (result?.patch?.length) return [fromHunks(result.patch)];
  if (use.name === 'Edit' && typeof i.old_string === 'string' && typeof i.new_string === 'string')
    return [fromStrings(i.old_string, i.new_string)];
  if (use.name === 'MultiEdit' && Array.isArray(i.edits))
    return i.edits
      .filter((e: any) => typeof e?.old_string === 'string' && typeof e?.new_string === 'string')
      .map((e: any) => fromStrings(e.old_string, e.new_string));
  if (use.name === 'Write' && typeof i.content === 'string') {
    const lines = i.content.split('\n').slice(0, MAX_LINES).map((l: string) => '+' + l);
    return [fromHunks([{ oldStart: 0, oldLines: 0, newStart: 1, newLines: lines.length, lines }])];
  }
  return undefined;
}

interface DiffLine {
  kind: 'add' | 'del' | 'ctx' | 'meta';
  sign: string;
  left: number | '';
  right: number | '';
  compact: number | '';
  text: string;
}

/** Numbers each line of each hunk, returning whether any hunk exceeded `limit`. */
function numbered(diff: FileDiff, limit: number): { hunks: DiffLine[][]; clipped: boolean } {
  let clipped = false;
  const hunks: DiffLine[][] = diff.hunks.map((h) => {
    let oldNo = h.oldStart;
    let newNo = h.newStart;
    if (h.lines.length > limit) clipped = true;
    return h.lines.slice(0, limit).map((line) => {
      const ch = line[0];
      const kind: DiffLine['kind'] = ch === '+' ? 'add' : ch === '-' ? 'del' : ch === '\\' ? 'meta' : 'ctx';
      const left = kind === 'add' || kind === 'meta' ? '' : oldNo++;
      const right = kind === 'del' || kind === 'meta' ? '' : newNo++;
      const compact = kind === 'del' ? left : kind === 'meta' ? '' : right;
      const sign = kind === 'add' ? '+' : kind === 'del' ? '−' : kind === 'meta' ? '\\' : ' ';
      return {
        kind,
        sign,
        left,
        right,
        compact,
        text: line.slice(1) || ' ',
      };
    });
  });
  return { hunks, clipped };
}

function buildDiffDom(parsed: { hunks: DiffLine[][]; clipped: boolean }, limit: number, selectable: boolean): DocumentFragment {
  const frag = document.createDocumentFragment();
  for (let hi = 0; hi < parsed.hunks.length; hi++) {
    const lines = parsed.hunks[hi];
    const hunkEl = document.createElement('div');
    hunkEl.className = 'hunk';
    if (hi > 0) {
      const gap = document.createElement('div');
      gap.className = 'hunk-gap';
      gap.textContent = '⋯';
      hunkEl.appendChild(gap);
    }
    for (let li = 0; li < lines.length; li++) {
      const line = lines[li];
      const row = document.createElement('div');
      const side: 'old' | 'new' = line.kind === 'del' ? 'old' : 'new';
      const lineNum = side === 'old' ? line.left : line.right;
      const canSelect = selectable && line.kind !== 'meta' && typeof lineNum === 'number';
      row.className = canSelect ? `diff-line ${line.kind} diff-line-selectable` : `diff-line ${line.kind}`;
      if (canSelect) {
        row.dataset.line = String(lineNum);
        row.dataset.side = side;
        row.title = `Comment on line ${lineNum}`;
      }

      const lnOld = document.createElement('span');
      lnOld.className = 'ln ln-old';
      lnOld.textContent = line.left === '' ? '' : String(line.left);

      const lnNew = document.createElement('span');
      lnNew.className = 'ln ln-new';
      lnNew.textContent = line.right === '' ? '' : String(line.right);

      const lnCompact = document.createElement('span');
      lnCompact.className = 'ln ln-compact';
      lnCompact.textContent = line.compact === '' ? '' : String(line.compact);

      const signEl = document.createElement('span');
      signEl.className = 'diff-sign';
      signEl.setAttribute('aria-hidden', 'true');
      signEl.textContent = line.sign;

      const textEl = document.createElement('span');
      textEl.className = 'diff-text';
      textEl.textContent = line.text;

      row.append(lnOld, lnNew, lnCompact, signEl, textEl);
      hunkEl.appendChild(row);
    }
    frag.appendChild(hunkEl);
  }
  if (parsed.clipped) {
    const note = document.createElement('div');
    note.className = 'muted small diff-tier-note';
    note.textContent = `Showing first ${limit.toLocaleString()} lines of this hunk.`;
    frag.appendChild(note);
  }
  return frag;
}

export function DiffView(props: {
  diff: FileDiff;
  maxLines?: number;
  wrap?: boolean;
  onSelectLine?: (sel: DiffLineSelection) => void;
}) {
  let host: HTMLDivElement | undefined;
  const limit = createMemo(() => props.maxLines ?? MAX_LINES);
  const parsed = createMemo(() => numbered(props.diff, limit()));
  const selectable = createMemo(() => Boolean(props.onSelectLine));

  createEffect(
    () => ({ p: parsed(), max: limit(), sel: selectable() }),
    ({ p, max, sel }) => {
      if (!host) return;
      host.replaceChildren(buildDiffDom(p, max, sel));
    },
  );

  onSettled(() => {
    const el = host;
    if (!el) return;
    el.replaceChildren(buildDiffDom(parsed(), limit(), selectable()));
    const onClick = (ev: MouseEvent) => {
      const handler = props.onSelectLine;
      if (!handler) return;
      // Do not hijack text selection drags inside a diff.
      if (typeof window !== 'undefined' && window.getSelection()?.toString()) return;
      const target = ev.target as HTMLElement | null;
      const row = target?.closest<HTMLElement>('.diff-line-selectable');
      if (!row || !el.contains(row)) return;
      const lineNumber = Number(row.dataset.line);
      if (!Number.isInteger(lineNumber) || lineNumber <= 0) return;
      const side: 'old' | 'new' = row.dataset.side === 'old' ? 'old' : 'new';
      const text = row.querySelector('.diff-text')?.textContent ?? '';
      handler({ lineNumber, side, text });
    };
    el.addEventListener('click', onClick);
    return () => {
      el.removeEventListener('click', onClick);
      el.replaceChildren();
    };
  });

  return <div ref={(el) => (host = el)} class={['diff', { wrap: Boolean(props.wrap) }]} />;
}
