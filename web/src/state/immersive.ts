// Local-only state & pure turn-extraction helpers for Immersive Artifact Mode.
// Promotes any non-thread artifact/preview/widget/surface to full-bleed 100vw x 100vh background
// while workspace UI recedes into a Sky-inspired stacked frosted glass card + floating action strip.
// Intentionally local-only (never mutates WorkspaceSpec or pollutes Workspace Undo history).

import type { Entry, LiveState, WorkspaceSlot } from '../../../shared/types.ts';
import { Store } from './store.ts';

export type ImmersiveHudState = 'collapsed' | 'card' | 'history';

export interface ImmersiveRect {
  left: number;
  top: number;
  width: number;
  height: number;
}

export interface SpatialFlipGeometry {
  tx: number;
  ty: number;
  scale: number;
  cropX: number;
  cropY: number;
  radius: number;
}

export interface ImmersiveState {
  /** Currently promoted full-bleed slot, or undefined when in standard stage view. */
  slot: WorkspaceSlot | undefined;
  /** Floating HUD mode: compact prompt slab, Sky single-turn card, or full scrollable thread history. */
  hud: ImmersiveHudState;
  /** True when user is actively interacting with the background artifact so floating chrome dims/recedes. */
  quiet: boolean;
  /** Live screen rect of the originating stage slot for seamless shared-element FLIP zoom. */
  sourceRect?: ImmersiveRect;
  /** True while smoothly morphing back down into `sourceRect` before unmounting. */
  exiting: boolean;
}

export interface SkyToolChip {
  id: string;
  label: string;
  done: boolean;
  failed?: boolean;
}

export interface SkyTurnCard {
  id: string;
  promptText?: string;
  tools: SkyToolChip[];
  extraTools: number;
  replyText?: string;
  streaming: boolean;
  statusText?: string;
}

export interface SkyTurnSummary {
  /** Total number of user-initiated turns in the loaded conversation. */
  turnCount: number;
  /** Up to the last N turns for Sky's stacked compact cards. */
  recentTurns: SkyTurnCard[];
  /** Latest user prompt text (if any). */
  promptText?: string;
  /** Compact tool pills for the latest turn (matching Sky's translucent tool badges). */
  tools: SkyToolChip[];
  /** Extra hidden tool count beyond the visible chip cap. */
  extraTools: number;
  /** Latest assistant reply markdown text (or live streaming partial text). */
  replyText?: string;
  /** True while replyText is actively streaming. */
  streaming: boolean;
  /** Live working/thinking status label when no reply text has arrived yet. */
  statusText?: string;
}

const MAX_TOOL_CHIPS = 3;
const IGNORED_META_TOOLS = new Set(['TodoWrite', 'update_steps', 'update_focus']);
const IMMERSIVE_CTX_PREFIX_RE = /^\[Viewing [^\n]+\]\n\n/;

export function stripImmersiveContextPrefix(text: string): string {
  return text.replace(IMMERSIVE_CTX_PREFIX_RE, '').trim();
}

export const immersiveStore = new Store<ImmersiveState>({
  slot: undefined,
  hud: 'collapsed',
  quiet: false,
  sourceRect: undefined,
  exiting: false,
});

/** Measures a stage slot's current on-screen visual rect (including any active pinch transform). */
export function measureSlotRect(slotId: string | undefined): ImmersiveRect | undefined {
  if (!slotId || typeof document === 'undefined') return undefined;
  const escaped = typeof CSS !== 'undefined' && typeof CSS.escape === 'function' ? CSS.escape(slotId) : slotId;
  const body = document.querySelector<HTMLElement>(`.dstage-slot[data-slot-id="${escaped}"] .dstage-slot-body`);
  const el = body ?? document.querySelector<HTMLElement>(`.dstage-slot[data-slot-id="${escaped}"]`);
  if (!el) return undefined;
  const r = el.getBoundingClientRect();
  if (r.width < 24 || r.height < 24) return undefined;
  return { left: r.left, top: r.top, width: r.width, height: r.height };
}

/**
 * Computes an aspect-preserving uniform scale + symmetric clip-path inset so the 100vw x 100vh
 * Immersive surface aligns pixel-for-pixel with `rect` with zero text/shape squishing.
 */
export function computeSpatialFlip(
  rect: ImmersiveRect,
  vw: number,
  vh: number,
  visualRadius = 14,
): SpatialFlipGeometry {
  const safeVw = Math.max(1, vw);
  const safeVh = Math.max(1, vh);
  const scale = Math.max(0.18, Math.min(1, Math.max(rect.width / safeVw, rect.height / safeVh)));
  const cx = rect.left + rect.width * 0.5;
  const cy = rect.top + rect.height * 0.5;
  const tx = cx - safeVw * 0.5;
  const ty = cy - safeVh * 0.5;
  const cropX = Math.max(0, (safeVw - rect.width / scale) * 0.5);
  const cropY = Math.max(0, (safeVh - rect.height / scale) * 0.5);
  const radius = Math.max(0, visualRadius / scale);
  return { tx, ty, scale, cropX, cropY, radius };
}

export function formatSpatialFlipStyle(
  geo: SpatialFlipGeometry,
  factor: number,
): { transform: string; 'clip-path': string } {
  const f = Math.max(0, Math.min(1, factor));
  const tx = geo.tx * f;
  const ty = geo.ty * f;
  const s = 1 + (geo.scale - 1) * f;
  const cx = geo.cropX * f;
  const cy = geo.cropY * f;
  const r = geo.radius * f;
  return {
    transform: `translate3d(${tx.toFixed(2)}px, ${ty.toFixed(2)}px, 0) scale(${s.toFixed(5)})`,
    'clip-path': `inset(${cy.toFixed(2)}px ${cx.toFixed(2)}px ${cy.toFixed(2)}px ${cx.toFixed(2)}px round ${r.toFixed(2)}px)`,
  };
}

/** True for surfaces that benefit from full-bleed background promotion (everything except chat threads). */
export function isImmersibleSlot(slot: WorkspaceSlot | undefined): slot is WorkspaceSlot {
  if (!slot) return false;
  return slot.kind !== 'thread';
}

/**
 * Picks the best candidate slot to immerse when triggered via keyboard shortcut (⌘⇧F):
 * prefers an open preview/widget/artifact companion slot, falling back to any non-thread visible slot.
 */
export function pickImmersibleSlot(visibleSlots: readonly WorkspaceSlot[]): WorkspaceSlot | undefined {
  const candidates = visibleSlots.filter((s) => isImmersibleSlot(s));
  if (candidates.length === 0) return undefined;
  const preferred = candidates.find((s) => s.kind === 'preview' || s.kind === 'widget' || s.kind === 'artifact');
  return preferred ?? candidates[0];
}

function summarizeToolLabel(name: string, input?: Record<string, unknown>): string {
  const cleanName = name.replace(/^mcp__[^_]+__/, '');
  if (!input) return cleanName;
  const raw =
    (typeof input.description === 'string' && input.description) ||
    (typeof input.file_path === 'string' && input.file_path.split('/').pop()) ||
    (typeof input.path === 'string' && input.path.split('/').pop()) ||
    (typeof input.pattern === 'string' && input.pattern) ||
    (typeof input.query === 'string' && input.query) ||
    (typeof input.command === 'string' && input.command.split('\n')[0]);
  if (!raw) return cleanName;
  const compact = raw.trim().slice(0, 32);
  return compact ? `${cleanName} · ${compact}${raw.trim().length > 32 ? '…' : ''}` : cleanName;
}

/**
 * Extracts the latest prompt, compact tool pills, and reply for the Sky-style single-turn card
 * without duplicating full conversation state.
 */
export function extractLatestSkyTurn(entries: readonly Entry[], live: LiveState | null): SkyTurnSummary {
  const resultsById = new Map<string, Extract<Entry, { kind: 'tool-result' }>>();
  for (const e of entries) {
    if (e.kind === 'tool-result') resultsById.set(e.toolUseId, e);
  }

  const turns: Entry[][] = [];
  for (const e of entries) {
    if (e.kind === 'user' || e.kind === 'compact-summary') {
      turns.push([e]);
    } else if (turns.length > 0) {
      turns[turns.length - 1]!.push(e);
    } else if (e.kind === 'assistant' || e.kind === 'tool-use') {
      turns.push([e]);
    }
  }

  const buildTurnCard = (turn: Entry[], isLatest: boolean, idx: number): SkyTurnCard => {
    let promptText: string | undefined;
    let lastAssistant: string | undefined;
    const allTools: SkyToolChip[] = [];

    for (const e of turn) {
      if (e.kind === 'user' && e.text.trim()) {
        promptText = stripImmersiveContextPrefix(e.text.trim());
      } else if (e.kind === 'assistant' && e.text.trim()) {
        lastAssistant = e.text.trim();
      } else if (e.kind === 'tool-use' && !IGNORED_META_TOOLS.has(e.name)) {
        const res = resultsById.get(e.toolUseId);
        allTools.push({
          id: e.toolUseId,
          label: summarizeToolLabel(e.name, e.input),
          done: Boolean(res),
          ...(res?.isError ? { failed: true } : {}),
        });
      }
    }

    if (isLatest && live?.activeTools?.length) {
      const seen = new Set(allTools.map((t) => t.id));
      for (const active of live.activeTools) {
        if (seen.has(active.id) || IGNORED_META_TOOLS.has(active.name)) continue;
        const summary = active.summary?.trim();
        const label = summary
          ? `${active.name} · ${summary.slice(0, 32)}${summary.length > 32 ? '…' : ''}`
          : active.name;
        allTools.push({ id: active.id, label, done: false });
      }
    }

    const partialText = isLatest && live?.phase === 'working' ? live.partial?.text?.trim() : undefined;
    const streaming = Boolean(partialText);
    const replyText = partialText || lastAssistant;

    let statusText: string | undefined;
    if (isLatest && live?.phase === 'working' && !partialText) {
      statusText = live.focus?.trim() || (live.partial?.thinking ? 'Thinking…' : 'Working…');
    }

    const visibleTools = allTools.slice(-MAX_TOOL_CHIPS);
    const extraTools = Math.max(0, allTools.length - visibleTools.length);

    return {
      id: turn[0]?.id ?? `turn-${idx}`,
      ...(promptText ? { promptText } : {}),
      tools: visibleTools,
      extraTools,
      ...(replyText ? { replyText } : {}),
      streaming,
      ...(statusText ? { statusText } : {}),
    };
  };

  const recentSlice = turns.slice(-2);
  const recentTurns = recentSlice.map((turn, i) =>
    buildTurnCard(turn, i === recentSlice.length - 1, turns.length - recentSlice.length + i),
  );
  const latest = recentTurns[recentTurns.length - 1] ?? buildTurnCard([], true, 0);

  return {
    turnCount: turns.length,
    recentTurns: recentTurns.length > 0 ? recentTurns : [latest],
    ...(latest.promptText ? { promptText: latest.promptText } : {}),
    tools: latest.tools,
    extraTools: latest.extraTools,
    ...(latest.replyText ? { replyText: latest.replyText } : {}),
    streaming: latest.streaming,
    ...(latest.statusText ? { statusText: latest.statusText } : {}),
  };
}

export function enterImmersive(slot: WorkspaceSlot, explicitRect?: ImmersiveRect): void {
  if (!isImmersibleSlot(slot)) return;
  const sourceRect = explicitRect ?? measureSlotRect(slot.id);
  immersiveStore.set({
    slot: { ...slot },
    hud: 'collapsed',
    quiet: false,
    sourceRect,
    exiting: false,
  });
}

export function finalizeExitImmersive(): void {
  if (!immersiveStore.get().slot) return;
  immersiveStore.set({
    slot: undefined,
    hud: 'collapsed',
    quiet: false,
    sourceRect: undefined,
    exiting: false,
  });
}

export function exitImmersive(immediate = false): void {
  const cur = immersiveStore.get();
  if (!cur.slot) return;
  const reduced =
    typeof window !== 'undefined' &&
    typeof window.matchMedia === 'function' &&
    window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  if (immediate || reduced) {
    finalizeExitImmersive();
    return;
  }
  if (cur.exiting) return;
  const liveRect = measureSlotRect(cur.slot.id) ?? cur.sourceRect;
  immersiveStore.set({
    ...cur,
    hud: 'collapsed',
    quiet: false,
    sourceRect: liveRect,
    exiting: true,
  });
}

export function setImmersiveHud(hud: ImmersiveHudState): void {
  const cur = immersiveStore.get();
  if (!cur.slot) return;
  if (cur.hud === hud && (!cur.quiet || hud === 'collapsed')) return;
  immersiveStore.set({
    ...cur,
    hud,
    quiet: hud !== 'collapsed' ? false : cur.quiet,
  });
}

export function toggleImmersiveHud(): void {
  const cur = immersiveStore.get();
  if (!cur.slot) return;
  const next: ImmersiveHudState = cur.hud === 'collapsed' ? 'card' : 'collapsed';
  immersiveStore.set({
    ...cur,
    hud: next,
    quiet: false,
  });
}

export function setImmersiveQuiet(quiet: boolean): void {
  const cur = immersiveStore.get();
  if (!cur.slot) return;
  if (cur.quiet === quiet && !(quiet && cur.hud !== 'collapsed')) return;
  immersiveStore.set({
    ...cur,
    hud: quiet ? 'collapsed' : cur.hud,
    quiet,
  });
}

/**
 * Handles Escape inside Immersive Mode:
 * 1) Full history -> Sky single-turn card
 * 2) Sky card -> collapsed prompt bar
 * 3) Collapsed -> exit Immersive Mode back to normal workspace
 */
export function handleImmersiveEscape(): boolean {
  const cur = immersiveStore.get();
  if (!cur.slot) return false;
  if (cur.hud === 'history') {
    immersiveStore.set({ ...cur, hud: 'card', quiet: false });
    return true;
  }
  if (cur.hud === 'card') {
    immersiveStore.set({ ...cur, hud: 'collapsed', quiet: false });
    return true;
  }
  exitImmersive();
  return true;
}
