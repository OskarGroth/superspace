// Local-only state & pure turn-extraction helpers for Immersive Artifact Mode.
// Promotes any non-thread artifact/preview/widget/surface to full-bleed 100vw x 100vh background
// while workspace UI recedes into a Sky-inspired stacked frosted glass card + floating action strip.
// Intentionally local-only (never mutates WorkspaceSpec or pollutes Workspace Undo history).

import type { BackendId, Entry, LiveState, WorkspaceSlot } from '../../../shared/types.ts';
import { classifyToolUse, pairTurnToolResults } from '../rows.ts';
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
  /** Live 0..1 pinch-in progress while interactively scrubbing back toward the workspace. */
  pinchOutProgress: number;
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
  pinchOutProgress: 0,
});

// One-shot FLIP rect captured synchronously on the live surface element right before toggling.
let pendingFlipRect: ImmersiveRect | undefined;

export function takePendingFlipRect(): ImmersiveRect | undefined {
  const r = pendingFlipRect;
  pendingFlipRect = undefined;
  return r;
}

/** Measures a stage slot's current on-screen visual rect (including any active pinch transform). */
export function measureSlotRect(slotId: string | undefined): ImmersiveRect | undefined {
  if (!slotId || typeof document === 'undefined') return undefined;
  const escaped = typeof CSS !== 'undefined' && typeof CSS.escape === 'function' ? CSS.escape(slotId) : slotId;
  const surface = document.querySelector<HTMLElement>(`.dstage-slot[data-slot-id="${escaped}"] > .dstage-slot-surface`);
  const el = surface ?? document.querySelector<HTMLElement>(`.dstage-slot[data-slot-id="${escaped}"]`);
  if (!el) return undefined;
  const r = el.getBoundingClientRect();
  if (r.width < 24 || r.height < 24) return undefined;
  return { left: r.left, top: r.top, width: r.width, height: r.height };
}

/** Apple-calibrated damped spring curves for Web Animations API (100% GPU compositor transform). */
export const APPLE_SPRING_ENTER =
  'linear(0, 0.009 1.6%, 0.036 3.3%, 0.144 7.1%, 0.464 15.8%, 0.728 24.4%, 0.882 32.8%, 0.961 41.2%, 0.996 50.2%, 1.007 60.5%, 1.004 73.5%, 1.001 86.5%, 1)';
export const APPLE_SPRING_EXIT =
  'linear(0, 0.012 1.8%, 0.048 3.8%, 0.186 8.2%, 0.512 17.5%, 0.768 27.6%, 0.904 38.5%, 0.968 51.2%, 0.992 66.4%, 0.999 82.8%, 1)';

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

function summarizeClassifiedToolLabel(name: string, input?: Record<string, unknown>, externalServer?: string): string {
  const baseName = externalServer ? `${externalServer} · ${name}` : name.replace(/^mcp__superspace__/, '');
  if (!input) return baseName;
  const raw =
    (typeof input.description === 'string' && input.description) ||
    (typeof input.file_path === 'string' && input.file_path.split('/').pop()) ||
    (typeof input.path === 'string' && input.path.split('/').pop()) ||
    (typeof input.pattern === 'string' && input.pattern) ||
    (typeof input.query === 'string' && input.query) ||
    (typeof input.command === 'string' && input.command.split('\n')[0]);
  if (!raw) return baseName;
  const compact = raw.trim().slice(0, 32);
  return compact ? `${baseName} · ${compact}${raw.trim().length > 32 ? '…' : ''}` : baseName;
}

/**
 * Extracts the latest prompt, compact tool pills, and reply for the Sky-style single-turn card
 * without duplicating full conversation state.
 */
export function extractLatestSkyTurn(
  entries: readonly Entry[],
  live: LiveState | null,
  opts?: { backend?: BackendId; isReview?: boolean },
): SkyTurnSummary {
  const { turns, results: resultsByUseId } = pairTurnToolResults(entries);

  const buildTurnCard = (turn: Entry[], isLatest: boolean, idx: number): SkyTurnCard => {
    let promptText: string | undefined;
    let lastAssistant: string | undefined;
    const allTools: SkyToolChip[] = [];

    for (const e of turn) {
      if (e.kind === 'user' && e.text.trim()) {
        promptText = stripImmersiveContextPrefix(e.text.trim());
      } else if (e.kind === 'assistant' && e.text.trim()) {
        lastAssistant = e.text.trim();
      } else if (e.kind === 'tool-use') {
        const cls = classifyToolUse(e, opts?.backend, Boolean(opts?.isReview));
        if (!cls.externalServer && IGNORED_META_TOOLS.has(cls.name)) continue;
        const res = resultsByUseId.get(e.id);
        allTools.push({
          id: e.toolUseId,
          label: summarizeClassifiedToolLabel(cls.name, cls.input, cls.externalServer),
          done: Boolean(res),
          ...(res?.isError ? { failed: true } : {}),
        });
      }
    }

    if (isLatest && live?.activeTools?.length) {
      const exactIdxById = new Map<string, number>();
      const aliasIdxById = new Map<string, number>();
      allTools.forEach((t, idx) => {
        exactIdxById.set(t.id, idx);
        // Normalize turn-prefixed transcript IDs strictly according to backend so derived aliases
        // never overwrite unrelated exact IDs (e.g. Claude `a` vs `t1:a`).
        const stripped =
          opts?.backend === 'codex'
            ? t.id.replace(/^t\d+:/, '')
            : opts?.backend === 'antigravity'
              ? t.id.replace(/^t\d+:/, '').replace(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}:/i, '')
              : t.id;
        if (stripped && stripped !== t.id && !aliasIdxById.has(stripped)) {
          aliasIdxById.set(stripped, idx);
        }
      });
      for (const active of live.activeTools) {
        const isExtActive = active.name.startsWith('mcp__');
        const summary = active.summary?.trim();
        const label = summary
          ? `${active.name} · ${summary.slice(0, 32)}${summary.length > 32 ? '…' : ''}`
          : active.name;
        const existingIdx = exactIdxById.get(active.id) ?? aliasIdxById.get(active.id);
        if (existingIdx !== undefined) {
          // Only reconcile with an unfinished transcript entry so a new running tool reusing a
          // completed tool's ID never overwrites the completed outcome or inherits `done`/`failed`.
          if (!allTools[existingIdx]!.done) {
            if (isExtActive && !active.name.startsWith('mcp__superspace__')) {
              allTools[existingIdx] = { ...allTools[existingIdx]!, label };
            }
            continue;
          }
        }
        if (!isExtActive && IGNORED_META_TOOLS.has(active.name)) continue;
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
  pendingFlipRect = explicitRect ?? measureSlotRect(slot.id);
  immersiveStore.set({
    slot: { ...slot },
    hud: 'collapsed',
    quiet: false,
    pinchOutProgress: 0,
  });
}

export function exitImmersive(immediate = false, explicitRect?: ImmersiveRect): void {
  const cur = immersiveStore.get();
  if (!cur.slot) return;
  pendingFlipRect = immediate ? undefined : (explicitRect ?? measureSlotRect(cur.slot.id));
  immersiveStore.set({
    slot: undefined,
    hud: 'collapsed',
    quiet: false,
    pinchOutProgress: 0,
  });
}

export function setImmersivePinchProgress(progress: number): void {
  const cur = immersiveStore.get();
  if (!cur.slot) return;
  const clamped = Math.max(0, Math.min(1, progress));
  if (Math.abs(cur.pinchOutProgress - clamped) < 0.002) return;
  immersiveStore.set({ ...cur, pinchOutProgress: clamped });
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
