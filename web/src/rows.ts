// Turns transcript entries into list rows: tool results move into their calls, contiguous stretches
// of thinking and ordinary tool work fold cleanly ("Worked for …" / "Working · …") while keeping
// mid-turn assistant narration, subagents, artifacts, errors, and the active live tail unfolded.

import type { Entry } from '../../shared/types.ts';
import { canRender } from './extensions.ts';

export type ToolResult = Extract<Entry, { kind: 'tool-result' }>;

export type Row =
  | { kind: 'entry'; id: string; entry: Entry; live: boolean }
  | { kind: 'fold'; id: string; entries: Entry[]; durationMs: number; failed: number; live?: boolean; steps?: number }
  | { kind: 'streaming'; id: string };

export interface ToRowsOptions {
  /** When the pinned hairline Steps strip is active, suppress redundant inline TodoWrite/update_steps/update_focus rows in the latest turn. */
  suppressInlineSteps?: boolean;
}

const isPrompt = (e: Entry) => e.kind === 'user' || e.kind === 'compact-summary';
const LIVE_KEEP_TAIL = 3;

const NARRATIVE_TOOL_NAMES = new Set([
  'mcp__superspace__start_session',
  'start_session',
  'mcp__superspace__present_artifact',
  'present_artifact',
  'Agent',
  'Task',
]);

const INLINE_STEP_META_TOOLS = new Set(['TodoWrite', 'update_steps', 'update_focus']);

function isNarrativePinned(e: Entry): boolean {
  if (e.kind === 'assistant') return true;
  if (e.kind === 'notice' && e.tone === 'error') return true;
  if (e.kind === 'tool-use' && NARRATIVE_TOOL_NAMES.has(e.name)) return true;
  return false;
}

function duration(entries: Entry[]): number {
  const times = entries.map((e) => (e.ts ? Date.parse(e.ts) : NaN)).filter((t) => !Number.isNaN(t));
  return times.length > 1 ? Math.max(...times) - Math.min(...times) : 0;
}

function stepCount(entries: Entry[]): number {
  return entries.filter((e) => e.kind === 'tool-use').length;
}

/**
 * `running` says whether the session is mid-turn: its last turn folds earlier completed tool
 * batches once they grow past the visible tail while keeping mid-turn narration, subagents,
 * artifacts, recent activity, and errors unfolded.
 */
export function toRows(all: Entry[], running: boolean, opts?: ToRowsOptions): { rows: Row[]; results: Map<string, ToolResult> } {
  // An extension entry this page can't render isn't shown at all, not even as an empty row.
  const entries = all.filter((e) => e.kind !== 'extension' || canRender(e.extension));
  const results = new Map<string, ToolResult>();
  const uses = new Set<string>();
  for (const e of entries) {
    if (e.kind === 'tool-result') results.set(e.toolUseId, e);
    else if (e.kind === 'tool-use') uses.add(e.toolUseId);
  }
  const visible = entries.filter((e) => e.kind !== 'tool-result' || !uses.has(e.toolUseId));

  // Split into turns, each starting at a prompt (the first may start mid-turn after paging).
  const turns: Entry[][] = [];
  for (const e of visible) {
    if (isPrompt(e) || turns.length === 0) turns.push([e]);
    else turns[turns.length - 1].push(e);
  }

  const rows: Row[] = [];
  turns.forEach((turn, i) => {
    const isLastTurn = i === turns.length - 1;
    const live = running && isLastTurn;
    const head = isPrompt(turn[0]) ? [turn[0]] : [];
    const rawBody = turn.slice(head.length);
    const body =
      opts?.suppressInlineSteps && isLastTurn
        ? rawBody.filter((e) => !(e.kind === 'tool-use' && INLINE_STEP_META_TOOLS.has(e.name) && !results.get(e.toolUseId)?.isError))
        : rawBody;
    for (const e of head) rows.push({ kind: 'entry', id: e.id, entry: e, live });

    const turnAnchorId = head[0]?.id ?? body[0]?.id ?? `t${i}`;
    let foldIdx = 0;
    const nextFoldId = () => (foldIdx++ === 0 ? `fold:turn:${turnAnchorId}` : `fold:turn:${turnAnchorId}:${foldIdx - 1}`);

    const emitChunkedWork = (items: Entry[], options: { liveFold: boolean; minFoldLen: number; trailingAnchor?: Entry }) => {
      let run: Entry[] = [];
      let isFirstRun = true;
      const flush = (nextBoundary?: Entry) => {
        if (!run.length) return;
        const hasWork = run.some((e) => e.kind === 'tool-use' || e.kind === 'thinking');
        if (hasWork && run.length >= options.minFoldLen) {
          const failed = run.filter((e) => e.kind === 'tool-use' && results.get(e.toolUseId)?.isError).length;
          const timingScope = [...(isFirstRun ? head : []), ...run, ...(nextBoundary ? [nextBoundary] : [])];
          rows.push({
            kind: 'fold',
            id: nextFoldId(),
            entries: run,
            durationMs: duration(timingScope),
            failed,
            ...(options.liveFold ? { live: true } : {}),
            steps: stepCount(run),
          });
        } else {
          for (const e of run) rows.push({ kind: 'entry', id: e.id, entry: e, live });
        }
        isFirstRun = false;
        run = [];
      };

      for (const e of items) {
        const foldable =
          !isNarrativePinned(e) &&
          (options.liveFold
            ? e.kind === 'thinking' || (e.kind === 'tool-use' && results.has(e.toolUseId))
            : e.kind === 'thinking' || e.kind === 'tool-use' || e.kind === 'notice');
        if (foldable) {
          run.push(e);
        } else {
          flush(e);
          rows.push({ kind: 'entry', id: e.id, entry: e, live });
        }
      }
      flush(options.trailingAnchor);
    };

    if (live) {
      // Fold earlier completed tool/thinking stretches in long live turns while keeping the active
      // tail, mid-turn assistant narration, subagents, artifacts, unanswered tools, and errors visible.
      if (body.length > LIVE_KEEP_TAIL + 1) {
        const candidate = body.slice(0, body.length - LIVE_KEEP_TAIL);
        const tail = body.slice(body.length - LIVE_KEEP_TAIL);
        emitChunkedWork(candidate, { liveFold: true, minFoldLen: 2 });
        for (const e of tail) rows.push({ kind: 'entry', id: e.id, entry: e, live });
        return;
      }
      for (const e of body) rows.push({ kind: 'entry', id: e.id, entry: e, live });
      return;
    }

    // Completed turn: fold contiguous thinking + ordinary tool-use stretches before any assistant
    // message (keeping mid-turn assistant narration, subagents, artifacts, and errors unfolded).
    let lastAssistant = -1;
    body.forEach((e, j) => e.kind === 'assistant' && (lastAssistant = j));
    if (lastAssistant <= 0) {
      for (const e of body) rows.push({ kind: 'entry', id: e.id, entry: e, live });
      return;
    }
    const work = body.slice(0, lastAssistant);
    const worthFolding = work.some((e) => !isNarrativePinned(e) && (e.kind === 'tool-use' || e.kind === 'thinking'));
    if (!worthFolding) {
      for (const e of body) rows.push({ kind: 'entry', id: e.id, entry: e, live });
      return;
    }
    emitChunkedWork(work, { liveFold: false, minFoldLen: 1, trailingAnchor: body[lastAssistant] });
    for (const e of body.slice(lastAssistant)) rows.push({ kind: 'entry', id: e.id, entry: e, live });
  });
  return { rows, results };
}

export function formatElapsed(ms: number): string | undefined {
  if (!Number.isFinite(ms) || ms < 1000) return undefined;
  const totalSec = Math.floor(ms / 1000);
  if (totalSec < 60) return `${totalSec}s`;
  const m = Math.floor(totalSec / 60);
  const s = totalSec % 60;
  if (m < 60) return s > 0 ? `${m}m ${s}s` : `${m}m`;
  const h = Math.floor(m / 60);
  const remM = m % 60;
  return remM > 0 ? `${h}h ${remM}m` : `${h}h`;
}

export function workedFor(ms: number, live = false, steps?: number): string {
  const elapsed = formatElapsed(ms);
  const stepText = steps && steps > 0 ? `${steps} ${steps === 1 ? 'step' : 'steps'}` : undefined;
  if (live) {
    return ['Working', elapsed, stepText].filter(Boolean).join(' · ');
  }
  if (elapsed) {
    return stepText ? `Worked for ${elapsed} · ${stepText}` : `Worked for ${elapsed}`;
  }
  return stepText ? `Worked · ${stepText}` : 'Worked';
}
