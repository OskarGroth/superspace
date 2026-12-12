// Turns transcript entries into list rows: tool results move into their calls, contiguous stretches
// of thinking and ordinary tool work fold cleanly ("Worked for …" / "Working · …") while keeping
// mid-turn assistant narration, subagents, artifacts, errors, and the active live tail unfolded.

import { SUPERSPACE_TOOLS, type BackendId, type Entry } from '../../shared/types.ts';
import { canRender } from './extensions.ts';

export type ToolResult = Extract<Entry, { kind: 'tool-result' }>;
export type ToolUseEntry = Extract<Entry, { kind: 'tool-use' }>;

export interface ClassifiedToolUse {
  name: string;
  input: Record<string, any>;
  isHostSuperspace: boolean;
  hostTool?: string;
  externalServer?: string;
}

const HOST_SUPERSPACE_TOOLS = new Set<string>(SUPERSPACE_TOOLS);

/**
 * Single authoritative UI classifier for tool-use provenance across Claude, Codex, and Antigravity.
 * Prevents external MCP tools from receiving native UI treatment (`Agent`, `Edit`, `Bash`, `TodoWrite`,
 * or Superspace host labels/rows) and unwraps ACP `call_mcp_tool` wrappers consistently even when
 * structured `mcpServer` is present.
 */
export function classifyToolUse(use: ToolUseEntry, backend?: BackendId, isReview = false): ClassifiedToolUse {
  const raw = (use.input && typeof use.input === 'object' ? use.input : {}) as Record<string, any>;
  if (use.mcpServer) {
    if (backend === 'antigravity' && use.name === 'call_mcp_tool' && typeof raw.ToolName === 'string' && raw.ToolName.trim()) {
      const innerArgs = raw.Arguments && typeof raw.Arguments === 'object' && !Array.isArray(raw.Arguments) ? raw.Arguments : raw;
      return { name: raw.ToolName.trim(), input: innerArgs, isHostSuperspace: false, externalServer: use.mcpServer };
    }
    const matchingExtPrefix = `mcp__${use.mcpServer}__`;
    let stripped = use.name;
    if (stripped.startsWith(matchingExtPrefix) && stripped.length > matchingExtPrefix.length) {
      stripped = stripped.slice(matchingExtPrefix.length);
    } else if (stripped.startsWith('mcp__superspace__')) {
      stripped = stripped.slice('mcp__superspace__'.length);
    }
    return { name: stripped || use.name, input: raw, isHostSuperspace: false, externalServer: use.mcpServer };
  }
  if (backend === 'antigravity' && use.name === 'call_mcp_tool' && typeof raw.ServerName === 'string' && typeof raw.ToolName === 'string') {
    const rawSrv = raw.ServerName;
    const rawTn = raw.ToolName;
    const srv = rawSrv.trim();
    const tn = rawTn.trim();
    if (srv && tn) {
      const hasArgs = Object.prototype.hasOwnProperty.call(raw, 'Arguments') && raw.Arguments !== undefined;
      const validArgs = !hasArgs || (raw.Arguments !== null && typeof raw.Arguments === 'object' && !Array.isArray(raw.Arguments));
      // Require positive runner-persisted `hostTool` provenance so ambiguous legacy kind-only
      // records (`kind: 'call_mcp_tool'` with no name) can never acquire trusted host UI treatment.
      const exactHost =
        !isReview &&
        validArgs &&
        use.hostTool === rawTn &&
        rawSrv === 'superspace' &&
        rawTn === tn &&
        HOST_SUPERSPACE_TOOLS.has(rawTn);
      const innerArgs = validArgs && hasArgs ? (raw.Arguments as Record<string, any>) : validArgs ? {} : raw;
      if (exactHost) return { name: `mcp__superspace__${tn}`, input: innerArgs, isHostSuperspace: true, hostTool: tn };
      return { name: tn, input: innerArgs, isHostSuperspace: false, externalServer: srv === 'superspace' ? 'external:superspace' : srv };
    }
  }
  // Direct `mcp__superspace__*` is host-owned ONLY on non-review Claude sessions (absent backend === Claude).
  if (use.name.startsWith('mcp__superspace__')) {
    const suffix = use.name.slice('mcp__superspace__'.length);
    const isHost = !isReview && (backend === undefined || backend === 'claude') && HOST_SUPERSPACE_TOOLS.has(suffix);
    if (!isHost) {
      return { name: suffix, input: raw, isHostSuperspace: false, externalServer: 'external:superspace' };
    }
    return { name: use.name, input: raw, isHostSuperspace: true, hostTool: suffix };
  }
  // Direct external `mcp__<server>__<tool>` identifiers (never treat as native tools).
  const mcpMatch = use.name.match(/^mcp__(.+?)__(.+)$/);
  if (mcpMatch) {
    const rest = use.name.slice(5);
    const ambiguous = mcpMatch[2].includes('__');
    if (ambiguous) {
      return { name: rest, input: raw, isHostSuperspace: false, externalServer: 'external' };
    }
    const srv = mcpMatch[1] === 'superspace' ? 'external:superspace' : mcpMatch[1];
    return { name: mcpMatch[2], input: raw, isHostSuperspace: false, externalServer: srv };
  }
  // Bare host tool names are host-owned ONLY on non-review Codex (`dynamicToolCall`) sessions;
  // absent backend defaults to Claude Code (where host tools are prefixed `mcp__superspace__`).
  const isHostBare = !isReview && backend === 'codex' && HOST_SUPERSPACE_TOOLS.has(use.name);
  return { name: use.name, input: raw, isHostSuperspace: isHostBare, ...(isHostBare ? { hostTool: use.name } : {}) };
}

export type Row =
  | { kind: 'entry'; id: string; entry: Entry; live: boolean }
  | { kind: 'fold'; id: string; entries: Entry[]; durationMs: number; failed: number; live?: boolean; steps?: number }
  | { kind: 'streaming'; id: string };

export interface ToRowsOptions {
  /** When the pinned hairline Steps strip is active, suppress redundant inline TodoWrite/update_steps/update_focus rows in the latest turn. */
  suppressInlineSteps?: boolean;
  /** Session backend, used to distinguish host-owned MCP tools from external spoofs on Antigravity/Codex. */
  backend?: BackendId;
  /** True for immutable read-only review sessions (which register zero Superspace host tools). */
  isReview?: boolean;
}

const isPrompt = (e: Entry) => e.kind === 'user' || e.kind === 'compact-summary';
const LIVE_KEEP_TAIL = 3;

const INLINE_STEP_META_TOOLS = new Set(['TodoWrite', 'update_steps', 'update_focus']);
const HOST_NARRATIVE_TOOL_NAMES = new Set(['start_session', 'present_artifact']);

function isNarrativePinned(e: Entry, backend?: BackendId, isReview = false): boolean {
  if (e.kind === 'assistant') return true;
  if (e.kind === 'notice' && e.tone === 'error') return true;
  if (e.kind === 'tool-use') {
    const cls = classifyToolUse(e, backend, isReview);
    if (cls.isHostSuperspace && cls.hostTool && HOST_NARRATIVE_TOOL_NAMES.has(cls.hostTool)) return true;
    if (!cls.externalServer && (cls.name === 'Agent' || cls.name === 'Task')) return true;
  }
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
/**
 * Pairs tool-result entries with their preceding tool-use entries scoped per turn (with safe
 * fallback to an immediately preceding turn's still-unmatched tool-use when a mixed Claude user
 * record emitted user text before tool_results). Results are keyed by the matched `tool-use` entry
 * `id` so reused `toolUseId`s across turns never cross provenance boundaries.
 */
export function pairTurnToolResults(entries: readonly Entry[]): { turns: Entry[][]; visible: Entry[]; results: Map<string, ToolResult> } {
  const rawTurns: Entry[][] = [];
  for (const e of entries) {
    if (isPrompt(e) || rawTurns.length === 0) rawTurns.push([e]);
    else rawTurns[rawTurns.length - 1].push(e);
  }

  const results = new Map<string, ToolResult>();
  const turns: Entry[][] = [];
  const visible: Entry[] = [];

  for (const rawTurn of rawTurns) {
    const pendingUses = new Map<string, ToolUseEntry[]>();
    const consumedResultIds = new Set<string>();
    for (const e of rawTurn) {
      if (e.kind === 'tool-use') {
        const list = pendingUses.get(e.toolUseId) ?? [];
        list.push(e);
        pendingUses.set(e.toolUseId, list);
      } else if (e.kind === 'tool-result') {
        const matchedUse = pendingUses.get(e.toolUseId)?.shift();
        if (matchedUse) {
          results.set(matchedUse.id, e);
          consumedResultIds.add(e.id);
        }
      }
    }
    const visibleTurn = rawTurn.filter((e) => e.kind !== 'tool-result' || !consumedResultIds.has(e.id));
    if (visibleTurn.length) {
      turns.push(visibleTurn);
      visible.push(...visibleTurn);
    }
  }

  return { turns, visible, results };
}

export function toRows(all: Entry[], running: boolean, opts?: ToRowsOptions): { rows: Row[]; results: Map<string, ToolResult> } {
  // An extension entry this page can't render isn't shown at all, not even as an empty row.
  const entries = all.filter((e) => e.kind !== 'extension' || canRender(e.extension));
  const { turns, results } = pairTurnToolResults(entries);

  const rows: Row[] = [];
  turns.forEach((turn, i) => {
    const isLastTurn = i === turns.length - 1;
    const live = running && isLastTurn;
    const head = isPrompt(turn[0]) ? [turn[0]] : [];
    const rawBody = turn.slice(head.length);
    const body =
      opts?.suppressInlineSteps && isLastTurn
        ? rawBody.filter((e) => {
            if (e.kind !== 'tool-use' || results.get(e.id)?.isError) return true;
            const cls = classifyToolUse(e, opts?.backend, Boolean(opts?.isReview));
            return !(!cls.externalServer && INLINE_STEP_META_TOOLS.has(cls.name));
          })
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
          const failed = run.filter((e) => e.kind === 'tool-use' && results.get(e.id)?.isError).length;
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
          !isNarrativePinned(e, opts?.backend, Boolean(opts?.isReview)) &&
          (options.liveFold
            ? e.kind === 'thinking' || (e.kind === 'tool-use' && results.has(e.id))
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
    const worthFolding = work.some((e) => !isNarrativePinned(e, opts?.backend, Boolean(opts?.isReview)) && (e.kind === 'tool-use' || e.kind === 'thinking'));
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
