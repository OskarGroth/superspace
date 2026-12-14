// Single-Plane Reactive Declarative Stage (Milestone 12B).
// Renders up to 4 non-overlapping WorkspaceSpec slots directly on one clean CSS Grid / Flex
// plane over the open atmospheric backdrop — zero fixed overlays, zero heavy chrome cages.

import { createEffect, createMemo, createSignal, For, Match, onSettled, Show, Switch } from 'solid-js';
import type {
  Artifact,
  ArtifactIntent,
  Placement,
  SessionSummary,
  WorkspaceMode,
  WorkspaceSlot,
  WorkspaceSlotKind,
  WorkspaceSpec,
} from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { post } from '../api.ts';
import { Changes } from '../Changes.tsx';
import { Conversation } from '../Conversation.tsx';
import {
  APPLE_SPRING_ENTER,
  APPLE_SPRING_EXIT,
  exitImmersive,
  immersiveStore,
  measureSlotRect,
  setImmersivePinchProgress,
  setImmersiveQuiet,
  takePendingFlipRect,
  type ImmersiveRect,
} from '../state/immersive.ts';
import {
  ArtifactGlyph,
  ArtifactSurface,
  artifactTitle,
  type SurfaceMissionContext,
  type SurfaceWidgetContext,
} from './ArtifactSurface.tsx';
import { ChildBlockers } from './DecisionPane.tsx';
import {
  GitDiffIcon,
  GlobeIcon,
  LayersIcon,
  ListIcon,
  MinimizeIcon,
  SparklesIcon,
  UndoIcon,
  XIcon,
} from './icons.tsx';
import { MissionBoard } from './MissionBoard.tsx';
import { TerminalPane } from './TerminalPane.tsx';
import { WidgetPane } from './WidgetPane.tsx';
import './workspaceStage.css';

export type ResolvedStageLayout = 'focus' | 'split' | 'grid-2' | 'grid-3' | 'grid-4' | 'takeover';

/**
 * Resolves the concrete non-overlapping CSS layout variant from a WorkspaceSpec's mode and slot count.
 * Guarantees safe fallback even if an agent sends mode='split' with 1 slot or mode='grid' with 3 slots.
 */
export function resolveStageLayout(mode: WorkspaceMode, slotCount: number): ResolvedStageLayout {
  const count = Number.isFinite(slotCount) ? Math.max(0, Math.min(4, Math.floor(slotCount))) : 0;
  if (mode === 'takeover') return 'takeover';
  if (mode === 'focus' || count <= 1) return 'focus';
  if (mode === 'split') {
    if (count === 2) return 'split';
    if (count === 3) return 'grid-3';
    return 'grid-4';
  }
  if (count === 2) return 'grid-2';
  if (count === 3) return 'grid-3';
  return 'grid-4';
}

/**
 * Surfaces that represent a bounded foreign viewport / machine screen (PTY terminal,
 * embedded app preview iframe, sandboxed interactive widget) earn a crisp inner
 * viewport frame. Open typography/flow surfaces (chat, notes, mission board, diffs)
 * always sit directly on the open canvas with zero surrounding box.
 */
export function isBoundedViewportKind(kind: WorkspaceSlotKind): boolean {
  return kind === 'terminal' || kind === 'preview' || kind === 'widget';
}

/**
 * Collision-free reconciliation key for `<For each={...}>` so primary threads preserve DOM/scroll
 * across 1-up <-> 2-up <-> 3-up transitions while distinct terminals/changes slots never collide.
 */
function slotReconcileKey(slot: WorkspaceSlot, resolvedThreadSessionId?: string): string {
  if (slot.kind === 'thread') return `thread:${resolvedThreadSessionId ?? slot.sessionId ?? slot.artifactId ?? slot.id}`;
  if (slot.kind === 'artifact' || slot.kind === 'preview') return `${slot.kind}:${slot.artifactId ?? slot.id}`;
  if (slot.kind === 'widget') return `widget:${slot.widgetId ?? slot.artifactId ?? slot.id}`;
  return `${slot.kind}:${slot.sessionId ?? ''}:${slot.id}`;
}

/**
 * Computes a deterministic, valid CSS `<custom-ident>` `view-transition-name` keyed by
 * the surface's stable target identity (not ephemeral slot.id like "primary" vs "main"),
 * so existing surfaces (especially the user's Agent Thread) physically glide smoothly
 * across 1-up -> 2-up -> 3-up -> takeover -> Undo transitions without jump cuts.
 */
export function slotTransitionName(slot: WorkspaceSlot, index: number, seen?: Set<string>): string {
  const slug = (raw?: string): string =>
    (raw ?? '')
      .toLowerCase()
      .replace(/[^a-z0-9_-]+/g, '-')
      .replace(/^-+|-+$/g, '')
      .slice(0, 32) || 'slot';

  let base: string;
  if (slot.kind === 'thread') {
    base = `ss-thread-${slug(slot.sessionId ?? slot.artifactId ?? slot.id)}`;
  } else if (slot.kind === 'artifact' || slot.kind === 'preview') {
    base = `ss-art-${slug(slot.artifactId ?? slot.id)}`;
  } else if (slot.kind === 'widget') {
    base = `ss-wid-${slug(slot.widgetId ?? slot.artifactId ?? slot.id)}`;
  } else {
    base = `ss-${slot.kind}`;
  }

  if (!seen) return base;
  let candidate = base;
  if (seen.has(candidate)) {
    candidate = `${base}-${index}`;
    let n = 2;
    while (seen.has(candidate)) {
      candidate = `${base}-${index}-${n++}`;
    }
  }
  seen.add(candidate);
  return candidate;
}

function isBoundedArtifactKind(kind: Artifact['kind'] | undefined): boolean {
  return kind === 'visual' || kind === 'preview' || kind === 'widget';
}

export const MIN_MASTER_RATIO = 0.34;
export const MAX_MASTER_RATIO = 0.72;
export const DEFAULT_MASTER_RATIO = 0.56;
const KEYBOARD_RATIO_STEP = 0.04;

/**
 * Clamps a master/stack split ratio into the safe ergonomic band [0.34..0.72],
 * falling back to 0.56 for non-finite inputs.
 */
export function clampMasterRatio(ratio: number): number {
  if (typeof ratio !== 'number' || !Number.isFinite(ratio)) return 0.56;
  return Math.max(0.34, Math.min(0.72, ratio));
}

export interface DeclarativeStageProps {
  spec: WorkspaceSpec;
  artifacts: Map<string, Artifact>;
  sessions: Map<string, SessionSummary>;
  placements: Placement[];
  now: number;
  missionCtx?: SurfaceMissionContext;
  widgetCtx?: SurfaceWidgetContext;
  fallbackSessionId?: string;
  /** Optional solver-selected visible slots (overrides `spec.slots.slice(0, 4)`). */
  visibleSlots?: WorkspaceSlot[];
  /** Optional solver-resolved layout variant (overrides `resolveStageLayout`). */
  resolvedLayout?: ResolvedStageLayout;
  /** Optional master/stack column ratio (clamped `0.34..0.72`, default `0.56`). */
  masterRatio?: number;
  onMasterRatioChange?: (ratio: number, committed: boolean) => void;
  onTogglePin?: (slotId: string) => void;
  onPromoteSlot?: (slotId: string) => void;
  onImmerseSlot?: (slot: WorkspaceSlot, rect?: ImmersiveRect) => void;
  onSelectSession: (sessionId: string) => void;
  /** Opens a companion session (e.g. a newly started Second Opinion) beside the active thread on desktop, or navigates on phone. */
  onOpenCompanionSession?: (sessionId: string) => void;
  /** Opens a comparison or proof artifact cleanly without mutating workspace history. */
  onPeekArtifact?: (artifactId: string) => void;
  /** Returns to the active thread on capacity-1 viewports after adding a review note to the composer draft. */
  onReturnToThread?: () => void;
  onUpdateContent: (artifactId: string, content: string) => Promise<void>;
  onDismissSlot?: (slotId: string) => void;
  onExitTakeover?: () => void;
  onSendIntent?: (sourceTitle: string, intent: ArtifactIntent, expectedTargetSessionId?: string) => void;
  targetSessionId?: string;
  targetSessionTitle?: string;
}

const SLOT_KIND_LABELS: Record<WorkspaceSlotKind, string> = {
  thread: 'Thread',
  artifact: 'Artifact',
  preview: 'Preview',
  changes: 'Changes',
  terminal: 'Terminal',
  mission: 'Mission',
  widget: 'Widget',
};

function slotWeightFr(slot?: WorkspaceSlot): string {
  const w = slot?.weight;
  const clamped = typeof w === 'number' && Number.isFinite(w) ? Math.max(1, Math.min(4, w)) : 1;
  return `${clamped}fr`;
}

function parseWidgetArtifactId(content?: string): string | undefined {
  if (!content) return undefined;
  try {
    const parsed = JSON.parse(content) as { widgetId?: unknown } | null;
    return typeof parsed?.widgetId === 'string' && parsed.widgetId.trim() ? parsed.widgetId.trim() : undefined;
  } catch {
    return undefined;
  }
}

function TerminalGlyph(props: { size?: number; class?: string }) {
  return (
    <svg
      width={props.size ?? 13}
      height={props.size ?? 13}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="1.75"
      stroke-linecap="round"
      stroke-linejoin="round"
      class={props.class}
      aria-hidden="true"
    >
      <path d="m4 17 6-6-6-6" />
      <path d="M12 19h8" />
    </svg>
  );
}

function SlotEmpty(props: { title: string; detail: string }) {
  return (
    <div class="dstage-slot-empty">
      <div class="dstage-slot-empty-title">{props.title}</div>
      <p class="dstage-slot-empty-detail">{props.detail}</p>
    </div>
  );
}

export function DeclarativeStage(props: DeclarativeStageProps) {
  const [dragging, setDragging] = createSignal(false);
  const [dragRatio, setDragRatio] = createSignal<number | undefined>(undefined);
  const [pinchSlotId, setPinchSlotId] = createSignal<string | undefined>(undefined);
  const [pinchProgress, setPinchProgress] = createSignal(0);
  const [returningSlotId, setReturningSlotId] = createSignal<string | undefined>(undefined);
  const [restoringId, setRestoringId] = createSignal<string | undefined>(undefined);
  const immersive = fromStore(immersiveStore);
  let stageEl: HTMLDivElement | undefined;
  let dividerEl: HTMLDivElement | undefined;
  let cancelDrag: (() => void) | undefined;
  const surfaceEls = new Map<string, HTMLDivElement>();
  const slotEls = new Map<string, HTMLElement>();
  let pinchAccum = 0;
  let pinchResetTimer: ReturnType<typeof setTimeout> | undefined;
  let pinchOutAccum = 0;
  let pinchOutTimer: ReturnType<typeof setTimeout> | undefined;

  const runGpuFlip = (
    el: HTMLDivElement | undefined,
    before: ImmersiveRect | undefined,
    dir: 'enter' | 'exit',
    onDone?: () => void,
  ) => {
    if (!el || !before || typeof el.animate !== 'function') {
      onDone?.();
      return;
    }
    const reduced =
      typeof window !== 'undefined' &&
      typeof window.matchMedia === 'function' &&
      window.matchMedia('(prefers-reduced-motion: reduce)').matches;
    if (reduced) {
      onDone?.();
      return;
    }
    const after = el.getBoundingClientRect();
    if (after.width < 24 || after.height < 24) {
      onDone?.();
      return;
    }
    const dx = before.left + before.width * 0.5 - (after.left + after.width * 0.5);
    const dy = before.top + before.height * 0.5 - (after.top + after.height * 0.5);
    const sx = Math.max(0.12, before.width / after.width);
    const sy = Math.max(0.12, before.height / after.height);
    if (Math.abs(dx) < 1 && Math.abs(dy) < 1 && Math.abs(sx - 1) < 0.005 && Math.abs(sy - 1) < 0.005) {
      onDone?.();
      return;
    }
    for (const prev of el.getAnimations()) prev.cancel();
    const anim = el.animate(
      [
        {
          transform: `translate3d(${dx.toFixed(2)}px, ${dy.toFixed(2)}px, 0) scale(${sx.toFixed(5)}, ${sy.toFixed(5)})`,
        },
        {
          transform: 'translate3d(0px, 0px, 0) scale(1, 1)',
        },
      ],
      {
        duration: dir === 'enter' ? 400 : 340,
        easing: dir === 'enter' ? APPLE_SPRING_ENTER : APPLE_SPRING_EXIT,
        fill: 'none',
      },
    );
    let settled = false;
    const finish = () => {
      if (settled) return;
      settled = true;
      onDone?.();
    };
    anim.onfinish = finish;
    anim.oncancel = finish;
  };

  // Run zero-remount, 120fps Viz GPU FLIP on the live `.dstage-slot-surface` element itself
  // whenever a slot enters or exits Immersive fullscreen (zero iframe reload, zero end flash).
  let prevImmersedId: string | undefined;
  createEffect(
    () => immersive().slot?.id,
    (nextId) => {
      const prevId = prevImmersedId;
      prevImmersedId = nextId;
      if (nextId === prevId) return;
      const before = takePendingFlipRect();
      if (nextId) {
        setReturningSlotId(undefined);
        const el = surfaceEls.get(nextId);
        if (el) {
          el.style.transform = '';
          el.style.borderRadius = '';
          runGpuFlip(el, before, 'enter');
        }
      } else if (prevId) {
        const el = surfaceEls.get(prevId);
        if (el && before) {
          el.style.transform = '';
          el.style.borderRadius = '';
          setReturningSlotId(prevId);
          runGpuFlip(el, before, 'exit', () => {
            setReturningSlotId((cur) => (cur === prevId ? undefined : cur));
          });
        } else {
          setReturningSlotId(undefined);
        }
      }
    },
  );

  const resetPinch = () => {
    if (pinchResetTimer !== undefined) {
      clearTimeout(pinchResetTimer);
      pinchResetTimer = undefined;
    }
    pinchAccum = 0;
    setPinchSlotId(undefined);
    setPinchProgress(0);
  };

  const snapBackImmersedPinch = () => {
    if (pinchOutTimer !== undefined) {
      clearTimeout(pinchOutTimer);
      pinchOutTimer = undefined;
    }
    const sid = immersiveStore.get().slot?.id;
    const el = sid ? surfaceEls.get(sid) : undefined;
    if (el && pinchOutAccum > 0) {
      const liveRect = el.getBoundingClientRect();
      el.style.transform = '';
      el.style.borderRadius = '';
      runGpuFlip(el, liveRect, 'enter');
    }
    pinchOutAccum = 0;
    setImmersivePinchProgress(0);
  };

  onSettled(() => () => {
    cancelDrag?.();
    resetPinch();
    if (pinchOutTimer !== undefined) clearTimeout(pinchOutTimer);
  });

  // Bidirectional 1:1 trackpad pinch gestures (ctrlKey + wheel deltaY on macOS):
  // - Pinch OUT on a stage slot lifts it smoothly and launches the GPU spring FLIP into fullscreen.
  // - Pinch IN while immersed scrubs the live fullscreen surface directly toward its home slot
  //   underneath and springs smoothly back into place with zero reload or flash.
  onSettled(() => {
    const onWheel = (e: WheelEvent) => {
      if (!e.ctrlKey) return;
      const activeImmersed = immersiveStore.get().slot;
      if (activeImmersed) {
        const el = surfaceEls.get(activeImmersed.id);
        if (!el) return;
        e.preventDefault();
        if (e.deltaY <= 0) {
          pinchOutAccum = Math.max(0, pinchOutAccum + e.deltaY);
          if (pinchOutAccum <= 0.5) {
            snapBackImmersedPinch();
            return;
          }
        } else {
          pinchOutAccum = Math.min(44, pinchOutAccum + e.deltaY);
        }
        const p = 1 - Math.exp(-pinchOutAccum / 26);
        const homeRect = slotEls.get(activeImmersed.id)?.getBoundingClientRect();
        const dx = homeRect ? homeRect.left + homeRect.width * 0.5 - window.innerWidth * 0.5 : 0;
        const dy = homeRect ? homeRect.top + homeRect.height * 0.5 - window.innerHeight * 0.5 : 0;
        for (const anim of el.getAnimations()) anim.cancel();
        el.style.transform = `translate3d(${(dx * p * 0.44).toFixed(2)}px, ${(dy * p * 0.44).toFixed(2)}px, 0) scale(${(1 - p * 0.16).toFixed(4)})`;
        el.style.borderRadius = `${Math.round(p * 18)}px`;
        setImmersivePinchProgress(p);

        if (pinchOutTimer !== undefined) clearTimeout(pinchOutTimer);
        pinchOutTimer = setTimeout(snapBackImmersedPinch, 190);

        if (pinchOutAccum >= 20) {
          if (pinchOutTimer !== undefined) {
            clearTimeout(pinchOutTimer);
            pinchOutTimer = undefined;
          }
          const liveRect = el.getBoundingClientRect();
          el.style.transform = '';
          el.style.borderRadius = '';
          pinchOutAccum = 0;
          exitImmersive(false, liveRect);
        }
        return;
      }

      if (!props.onImmerseSlot || !stageEl) return;
      const target = e.target as HTMLElement | null;
      if (!target || !stageEl.contains(target)) return;
      const slotEl = target.closest<HTMLElement>('.dstage-slot[data-slot-id]');
      if (!slotEl) return;
      const sid = slotEl.dataset.slotId;
      if (!sid) return;
      const slot = visibleSlots().find((s) => s.id === sid);
      if (!slot || slot.kind === 'thread') return;
      e.preventDefault();
      if (e.deltaY >= 0) {
        if (pinchSlotId() === sid) {
          pinchAccum = Math.max(0, pinchAccum - e.deltaY);
          setPinchProgress(1 - Math.exp(-pinchAccum / 26));
          if (pinchAccum <= 0.5) resetPinch();
        }
        return;
      }
      if (pinchSlotId() !== sid) {
        pinchAccum = 0;
        setPinchSlotId(sid);
      }
      pinchAccum = Math.min(44, pinchAccum + Math.abs(e.deltaY));
      const progress = 1 - Math.exp(-pinchAccum / 26);
      setPinchProgress(progress);
      if (pinchResetTimer !== undefined) clearTimeout(pinchResetTimer);
      pinchResetTimer = setTimeout(resetPinch, 190);
      if (pinchAccum >= 20) {
        const surfaceEl = surfaceEls.get(sid);
        const liveRect = surfaceEl ? surfaceEl.getBoundingClientRect() : measureSlotRect(sid);
        resetPinch();
        props.onImmerseSlot(slot, liveRect);
      }
    };
    window.addEventListener('wheel', onWheel, { passive: false });
    return () => window.removeEventListener('wheel', onWheel);
  });

  const undoArtifactRevision = async (artifactId: string, expectedRevision: number) => {
    if (restoringId()) return;
    const spaceId = props.spec.spaceId || 'main';
    setRestoringId(artifactId);
    try {
      const resp = await fetch(
        `/api/spaces/${encodeURIComponent(spaceId)}/artifacts/${encodeURIComponent(artifactId)}/revisions`,
      );
      if (!resp.ok) return;
      const res = (await resp.json()) as { revisions?: Array<{ revision: number }> };
      const prevRev = res.revisions?.find((r) => r.revision < expectedRevision)?.revision;
      if (!prevRev) return;
      await post(`/api/spaces/${encodeURIComponent(spaceId)}/artifacts/${encodeURIComponent(artifactId)}/restore`, {
        revision: prevRev,
        expectedRevision,
      });
    } catch {
      // Ignore transient or HTTP 409 conflict restore error (newer revision arrived concurrently).
    } finally {
      setRestoringId(undefined);
    }
  };

  const visibleSlots = createMemo<WorkspaceSlot[]>(() => {
    if (props.visibleSlots) return props.visibleSlots;
    const capped = props.spec.slots.slice(0, 4);
    const mode = props.spec.mode;
    if ((mode === 'focus' || mode === 'takeover') && capped.length > 1) {
      return capped.slice(0, 1);
    }
    return capped;
  });

  const layout = createMemo<ResolvedStageLayout>(() =>
    props.resolvedLayout ?? resolveStageLayout(props.spec.mode, visibleSlots().length),
  );

  const slotVtNames = createMemo<string[]>(() => {
    const seen = new Set<string>();
    return visibleSlots().map((slot, idx) => slotTransitionName(slot, idx, seen));
  });

  const openSessionIds = createMemo<ReadonlySet<string>>(() => {
    const ids = new Set<string>();
    for (const s of visibleSlots()) {
      if (s.kind === 'thread' && s.sessionId) ids.add(s.sessionId);
    }
    return ids;
  });

  const showDivider = createMemo(() => {
    const cur = layout();
    return (
      (cur === 'split' || cur === 'grid-3') &&
      visibleSlots().length >= 2 &&
      Boolean(props.onMasterRatioChange)
    );
  });

  createEffect(
    () => showDivider(),
    (visible) => {
      if (!visible) cancelDrag?.();
    },
  );

  const activeMasterRatio = createMemo<number>(() => {
    const drag = dragRatio();
    if (drag !== undefined) return clampMasterRatio(drag);
    if (typeof props.masterRatio === 'number' && Number.isFinite(props.masterRatio)) {
      return clampMasterRatio(props.masterRatio);
    }
    return DEFAULT_MASTER_RATIO;
  });

  const roundRatio = (value: number): number =>
    Math.round(clampMasterRatio(value) * 10000) / 10000;

  const computeRatioFromPointer = (ev: PointerEvent): number | undefined => {
    const container = stageEl;
    if (!container) return undefined;
    const rect = container.getBoundingClientRect();
    if (rect.width <= 0) return undefined;
    return roundRatio((ev.clientX - rect.left) / rect.width);
  };

  const resetMasterRatio = () => {
    props.onMasterRatioChange?.(DEFAULT_MASTER_RATIO, true);
  };

  const onDividerPointerDown = (e: PointerEvent) => {
    if (e.button !== 0 || !props.onMasterRatioChange) return;
    const el = dividerEl;
    if (!el) return;
    e.preventDefault();
    cancelDrag?.();

    const pointerId = e.pointerId;
    const initialRatio = roundRatio(activeMasterRatio());
    let movedRatio: number | undefined;

    try {
      el.setPointerCapture(pointerId);
    } catch {
      // Ignore synthetic events where pointer capture is unavailable.
    }

    setDragging(true);
    setDragRatio(initialRatio);

    const onMove = (ev: PointerEvent) => {
      if (ev.pointerId !== pointerId) return;
      const next = computeRatioFromPointer(ev);
      if (next === undefined) return;
      movedRatio = next;
      setDragRatio(next);
      props.onMasterRatioChange?.(next, false);
    };

    const cleanup = () => {
      window.removeEventListener('pointermove', onMove);
      window.removeEventListener('pointerup', onFinish);
      window.removeEventListener('pointercancel', onFinish);
      try {
        if (typeof el.hasPointerCapture === 'function' && el.hasPointerCapture(pointerId)) {
          el.releasePointerCapture(pointerId);
        }
      } catch {
        // Ignore capture release failures after unmount or cancel.
      }
      cancelDrag = undefined;
      setDragging(false);
      setDragRatio(undefined);
    };

    const onFinish = (ev: PointerEvent) => {
      if (ev.pointerId !== pointerId) return;
      const finalRatio = computeRatioFromPointer(ev) ?? movedRatio ?? initialRatio;
      cleanup();
      props.onMasterRatioChange?.(finalRatio, true);
    };

    cancelDrag = cleanup;
    window.addEventListener('pointermove', onMove);
    window.addEventListener('pointerup', onFinish);
    window.addEventListener('pointercancel', onFinish);
  };

  const onDividerKeyDown = (e: KeyboardEvent) => {
    if (!props.onMasterRatioChange) return;
    if (e.key === 'ArrowLeft') {
      e.preventDefault();
      props.onMasterRatioChange(roundRatio(activeMasterRatio() - KEYBOARD_RATIO_STEP), true);
      return;
    }
    if (e.key === 'ArrowRight') {
      e.preventDefault();
      props.onMasterRatioChange(roundRatio(activeMasterRatio() + KEYBOARD_RATIO_STEP), true);
      return;
    }
    if (e.key === 'Home') {
      e.preventDefault();
      props.onMasterRatioChange(MIN_MASTER_RATIO, true);
      return;
    }
    if (e.key === 'End') {
      e.preventDefault();
      props.onMasterRatioChange(MAX_MASTER_RATIO, true);
      return;
    }
    if (e.key === 'Enter' || e.key === '0') {
      e.preventDefault();
      resetMasterRatio();
    }
  };

  const sessionList = createMemo(() => [...props.sessions.values()]);

  // Artifacts ordered by Space placement order first, then any remaining loaded artifacts.
  const orderedArtifacts = createMemo<Artifact[]>(() => {
    const out: Artifact[] = [];
    const seen = new Set<string>();
    for (const p of props.placements) {
      const a = props.artifacts.get(p.artifactId);
      if (a && !seen.has(a.id)) {
        seen.add(a.id);
        out.push(a);
      }
    }
    for (const a of props.artifacts.values()) {
      if (!seen.has(a.id)) {
        seen.add(a.id);
        out.push(a);
      }
    }
    return out;
  });

  const resolveThreadArtifact = (slot: WorkspaceSlot): Artifact | undefined => {
    // When a slot explicitly names a sessionId or shorthand `thread:<id>` artifactId,
    // NEVER fall back to displaying a different session's artifact.
    if (slot.sessionId) {
      return props.artifacts.get(`thread:${slot.sessionId}`);
    }
    if (slot.artifactId) {
      const byId = props.artifacts.get(slot.artifactId);
      if (byId || slot.artifactId.startsWith('thread:')) return byId;
    }
    if (props.fallbackSessionId) {
      const fallback = props.artifacts.get(`thread:${props.fallbackSessionId}`);
      if (fallback) return fallback;
    }
    return orderedArtifacts().find((a) => a.kind === 'thread');
  };

  const resolveArtifactTarget = (slot: WorkspaceSlot): Artifact | undefined => {
    if (slot.artifactId) {
      return props.artifacts.get(slot.artifactId);
    }
    const list = orderedArtifacts();
    if (slot.kind === 'preview') {
      return (
        list.find((a) => a.kind === 'preview') ??
        list.find((a) => a.kind === 'visual') ??
        list.find((a) => a.kind === 'document')
      );
    }
    return (
      list.find((a) => a.kind === 'preview') ??
      list.find((a) => a.kind === 'visual') ??
      list.find((a) => a.kind === 'document') ??
      list.find((a) => a.kind !== 'thread' && a.kind !== 'diff')
    );
  };

  const resolveWidgetTarget = (slot: WorkspaceSlot) => {
    const ctx = props.widgetCtx;
    if (!ctx) return undefined;
    if (slot.widgetId) {
      return ctx.widgets.find((w) => w.id === slot.widgetId);
    }
    if (slot.artifactId) {
      const art = props.artifacts.get(slot.artifactId);
      const linkedId = art ? parseWidgetArtifactId(art.content) : undefined;
      if (linkedId) return ctx.widgets.find((w) => w.id === linkedId);
    }
    return ctx.widgets.find((w) => w.enabled) ?? ctx.widgets[0];
  };

  const keyedVisibleSlots = createMemo(() => {
    const seen = new Set<string>();
    return visibleSlots().map((slot) => {
      const resolvedThreadSessionId =
        slot.kind === 'thread'
          ? (resolveThreadArtifact(slot)?.sessionId ?? slot.sessionId ?? props.fallbackSessionId)
          : undefined;
      const base = slotReconcileKey(slot, resolvedThreadSessionId);
      let key = base;
      if (seen.has(key)) {
        key = `${base}#${slot.id}`;
        let n = 2;
        while (seen.has(key)) {
          key = `${base}#${slot.id}#${n++}`;
        }
      }
      seen.add(key);
      return { key, slot };
    });
  });

  const stageStyle = createMemo(() => {
    const cur = layout();
    if (cur !== 'split' && cur !== 'grid-3') return undefined;
    const style: Record<string, string> = {};
    const hasExplicitRatio =
      dragRatio() !== undefined ||
      (typeof props.masterRatio === 'number' && Number.isFinite(props.masterRatio)) ||
      showDivider();
    if (hasExplicitRatio) {
      style['--master-ratio'] = `${(activeMasterRatio() * 100).toFixed(2)}%`;
    }
    if (cur === 'split' && !hasExplicitRatio) {
      const slots = visibleSlots();
      style['--w1'] = slotWeightFr(slots[0]);
      style['--w2'] = slotWeightFr(slots[1]);
    }
    return Object.keys(style).length > 0 ? style : undefined;
  });

  return (
    <div
      ref={(el) => (stageEl = el)}
      class={[
        'dstage',
        `dstage-${layout()}`,
        { 'has-divider': showDivider(), 'is-resizing': dragging() },
      ]}
      style={stageStyle()}
      data-stage-layout={layout()}
    >
      <Show when={layout() === 'takeover' && props.onExitTakeover}>
        <button
          type="button"
          class="dstage-takeover-exit"
          title="Return to standard Space view"
          onClick={() => props.onExitTakeover?.()}
        >
          <MinimizeIcon size={13} />
          <span>Return to Space</span>
        </button>
      </Show>

      <Show
        when={visibleSlots().length > 0}
        fallback={
          <div class="dstage-slot dstage-slot-solo">
            <SlotEmpty
              title={props.spec.title?.trim() || 'Empty stage'}
              detail="No surfaces are assigned to this stage yet."
            />
          </div>
        }
      >
        <For each={keyedVisibleSlots()} keyed={(item) => item.key}>
          {(item, index) => {
            const slot = () => item().slot;
            const threadArtifact = createMemo(() =>
              slot().kind === 'thread' ? resolveThreadArtifact(slot()) : undefined,
            );
            const surfaceArtifact = createMemo(() => {
              const kind = slot().kind;
              if (kind === 'artifact' || kind === 'preview') {
                return resolveArtifactTarget(slot());
              }
              return undefined;
            });
            const resolvedArtifact = createMemo(() => threadArtifact() ?? surfaceArtifact());

            const resolvedSessionId = createMemo(() => {
              const s = slot();
              const art = resolvedArtifact();
              if (s.kind === 'thread') {
                if (s.sessionId) return s.sessionId;
                if (art?.sessionId) return art.sessionId;
                if (s.artifactId?.startsWith('thread:')) return s.artifactId.slice('thread:'.length);
                return props.fallbackSessionId;
              }
              if (s.kind === 'changes' || s.kind === 'terminal') {
                return s.sessionId ?? props.fallbackSessionId;
              }
              return art?.sessionId;
            });

            const resolvedSession = createMemo(() => {
              const sid = resolvedSessionId();
              return sid ? props.sessions.get(sid) : undefined;
            });

            const resolvedWidget = createMemo(() =>
              slot().kind === 'widget' ? resolveWidgetTarget(slot()) : undefined,
            );

            const showHeader = createMemo(() => {
              // Primary Master chat already renders its own open Conversation header —
              // never stack a wrapper titlebar above the active thread.
              if (slot().kind === 'thread' && index() === 0) {
                return false;
              }
              return true;
            });

            const heading = createMemo(() => {
              const s = slot();
              if (s.title?.trim()) return s.title.trim();
              const art = resolvedArtifact();
              if (art) return artifactTitle(art, resolvedSession());
              if (s.kind === 'widget') return resolvedWidget()?.name ?? 'Widget';
              if (s.kind === 'mission') return 'Mission Board';
              if (s.kind === 'changes') {
                const sess = resolvedSession();
                return sess ? `Changes · ${sess.project.name}` : 'Changes';
              }
              if (s.kind === 'terminal') {
                const sess = resolvedSession();
                return sess ? `Terminal · ${sess.project.name}` : 'Terminal';
              }
              return SLOT_KIND_LABELS[s.kind];
            });

            const isPinned = createMemo(() => slot().pinned === true);
            const vtName = createMemo(() => slotVtNames()[index()] ?? `ss-slot-${index()}`);
            const canImmerse = createMemo(() => slot().kind !== 'thread' && Boolean(props.onImmerseSlot));
            const canUndoContent = createMemo(() => {
              const art = surfaceArtifact();
              return (
                Boolean(art) &&
                art!.revision > 1 &&
                (art!.kind === 'visual' || art!.kind === 'swiftui' || art!.kind === 'document' || art!.kind === 'surface')
              );
            });
            const isPinchingThis = createMemo(() => pinchSlotId() === slot().id && pinchProgress() > 0);
            const isSiblingReceding = createMemo(() => Boolean(pinchSlotId()) && pinchSlotId() !== slot().id && pinchProgress() > 0);
            const isImmersedHost = createMemo(() => {
              const im = immersive();
              return Boolean(im.slot) && im.slot!.id === slot().id;
            });
            const isReturningHost = createMemo(() => returningSlotId() === slot().id);
            const isFlowImmersed = createMemo(() => {
              const s = slot();
              if (s.kind === 'changes' || s.kind === 'mission') return true;
              const art = surfaceArtifact();
              return Boolean(art && (art.kind === 'document' || art.kind === 'surface' || art.kind === 'file' || art.kind === 'decision'));
            });

            return (
              <section
                ref={(el) => {
                  const id = slot().id;
                  slotEls.set(id, el);
                  onSettled(() => () => {
                    if (slotEls.get(id) === el) slotEls.delete(id);
                  });
                }}
                class={[
                  'dstage-slot',
                  `dstage-kind-${slot().kind}`,
                  `dstage-slot-${index()}`,
                  {
                    'is-pinned': isPinned(),
                    'is-pinching-in': isPinchingThis(),
                    'is-sibling-receding': isSiblingReceding(),
                    'is-immersed-host': isImmersedHost(),
                    'is-returning-host': isReturningHost(),
                  },
                ]}
                style={{
                  '--vt-slot': vtName(),
                  ...(isSiblingReceding()
                    ? {
                        transform: `scale(${(1 - pinchProgress() * 0.018).toFixed(4)})`,
                        opacity: `${(1 - pinchProgress() * 0.42).toFixed(3)}`,
                      }
                    : {}),
                }}
                aria-label={heading()}
                data-slot-id={slot().id}
                data-slot-index={index()}
                data-vt-slot={vtName()}
              >
                <div
                  ref={(el) => {
                    const id = slot().id;
                    surfaceEls.set(id, el);
                    onSettled(() => () => {
                      if (surfaceEls.get(id) === el) surfaceEls.delete(id);
                    });
                  }}
                  class={[
                    'dstage-slot-surface',
                    {
                      'is-immersed': isImmersedHost(),
                      'is-immersed-flow': isImmersedHost() && isFlowImmersed(),
                      'is-returning': isReturningHost(),
                      'is-pinching-in': isPinchingThis(),
                    },
                  ]}
                  style={
                    isPinchingThis()
                      ? { transform: `scale(${(1 + pinchProgress() * 0.08).toFixed(4)})` }
                      : undefined
                  }
                  onPointerDown={() => {
                    if (isImmersedHost()) {
                      setImmersiveQuiet(true);
                    }
                  }}
                >
                <Show when={showHeader() && !isImmersedHost()}>
                  <header
                    class={['dstage-slot-head', { 'can-immerse': canImmerse() }]}
                    title={canImmerse() ? 'Double-click or pinch out to zoom into full view (⌘⇧F)' : undefined}
                    onDblClick={() => {
                      if (canImmerse()) props.onImmerseSlot?.(slot(), measureSlotRect(slot().id));
                    }}
                  >
                    <div class="dstage-slot-head-left">
                      <span class="dstage-slot-glyph" aria-hidden="true">
                        <Show
                          when={resolvedArtifact()}
                          fallback={
                            <Switch fallback={<LayersIcon size={13} />}>
                              <Match when={slot().kind === 'changes'}>
                                <GitDiffIcon size={13} />
                              </Match>
                              <Match when={slot().kind === 'terminal'}>
                                <TerminalGlyph size={13} />
                              </Match>
                              <Match when={slot().kind === 'mission'}>
                                <ListIcon size={13} />
                              </Match>
                              <Match when={slot().kind === 'widget'}>
                                <SparklesIcon size={13} />
                              </Match>
                              <Match when={slot().kind === 'preview'}>
                                <GlobeIcon size={13} />
                              </Match>
                            </Switch>
                          }
                        >
                          {(art) => <ArtifactGlyph artifact={art()} session={resolvedSession()} size={13} />}
                        </Show>
                      </span>
                      <span class="dstage-slot-title" title={heading()}>
                        {heading()}
                      </span>
                    </div>

                    <div class="dstage-slot-actions">
                      <Show when={canUndoContent() ? surfaceArtifact() : undefined}>
                        {(art) => (
                          <button
                            type="button"
                            class="dstage-slot-action"
                            disabled={restoringId() === art().id}
                            title={`Undo last edit (v${art().revision} → previous)`}
                            aria-label={`Undo last edit on ${heading()}`}
                            onClick={() => void undoArtifactRevision(art().id, art().revision)}
                          >
                            <UndoIcon size={11} />
                            <span>v{art().revision}</span>
                          </button>
                        )}
                      </Show>

                      <Show when={props.onDismissSlot && !(layout() === 'takeover' && props.onExitTakeover)}>
                        <button
                          type="button"
                          class="dstage-slot-close"
                          title={`Remove ${heading()} from stage`}
                          aria-label={`Remove ${heading()} from stage`}
                          onClick={() => props.onDismissSlot?.(slot().id)}
                        >
                          <XIcon size={13} />
                        </button>
                      </Show>
                    </div>
                  </header>
                </Show>

                <div
                  class={[
                    'dstage-slot-body',
                    {
                      'is-viewport': isBoundedViewportKind(slot().kind) || (slot().kind === 'artifact' && isBoundedArtifactKind(resolvedArtifact()?.kind)),
                    },
                  ]}
                >
                  <Switch>
                    <Match when={slot().kind === 'thread'}>
                      <Show
                        when={threadArtifact()?.id}
                        keyed
                        fallback={
                          <Show
                            when={resolvedSession()}
                            fallback={
                              <SlotEmpty
                                title="Conversation unavailable"
                                detail="This thread hasn't loaded yet or is no longer in this Space."
                              />
                            }
                          >
                            {(s) => (
                              <div class="surface-thread-wrap">
                                <Show when={s().id} keyed>
                                  {(_sid) => (
                                    <Conversation
                                      session={s()}
                                      embedded
                                      onOpenCompanionSession={props.onOpenCompanionSession}
                                      childBlockers={
                                        <ChildBlockers
                                          parentId={s().id}
                                          sessions={sessionList()}
                                          excludeSessionIds={openSessionIds()}
                                          onSelectSession={props.onSelectSession}
                                        />
                                      }
                                    />
                                  )}
                                </Show>
                              </div>
                            )}
                          </Show>
                        }
                      >
                        {(artId) => (
                          <Show when={props.artifacts.get(artId)}>
                            {(art) => (
                              <ArtifactSurface
                                artifact={art()}
                                session={resolvedSession()}
                                sessions={sessionList()}
                                openSessionIds={openSessionIds()}
                                now={props.now}
                                mode="pane"
                                embedded
                                missionCtx={props.missionCtx}
                                widgetCtx={props.widgetCtx}
                                onSelectSession={props.onSelectSession}
                                onOpenCompanionSession={props.onOpenCompanionSession}
                                onPeekArtifact={props.onPeekArtifact}
                                onUpdateContent={(content) => props.onUpdateContent(artId, content)}
                              />
                            )}
                          </Show>
                        )}
                      </Show>
                    </Match>

                    <Match when={slot().kind === 'artifact' || slot().kind === 'preview'}>
                      <Show
                        when={surfaceArtifact()?.id}
                        keyed
                        fallback={
                          <SlotEmpty
                            title={slot().kind === 'preview' ? 'Preview unavailable' : 'Artifact unavailable'}
                            detail={
                              slot().artifactId
                                ? 'The referenced artifact was removed or has not loaded yet.'
                                : 'No matching artifact is available in this Space yet.'
                            }
                          />
                        }
                      >
                        {(artId) => (
                          <Show when={props.artifacts.get(artId)}>
                            {(art) => (
                              <ArtifactSurface
                                artifact={art()}
                                session={resolvedSession()}
                                sessions={sessionList()}
                                now={props.now}
                                mode="pane"
                                embedded
                                missionCtx={props.missionCtx}
                                widgetCtx={props.widgetCtx}
                                onSelectSession={props.onSelectSession}
                                onPeekArtifact={props.onPeekArtifact}
                                onUpdateContent={(content) => props.onUpdateContent(artId, content)}
                                onSendIntent={props.onSendIntent}
                                targetSessionId={props.targetSessionId}
                                targetSessionTitle={props.targetSessionTitle}
                              />
                            )}
                          </Show>
                        )}
                      </Show>
                    </Match>

                    <Match when={slot().kind === 'changes'}>
                      <Show
                        when={resolvedSessionId()}
                        keyed
                        fallback={
                          <SlotEmpty
                            title="No git session selected"
                            detail="Choose or start an agent thread to inspect uncommitted repository changes."
                          />
                        }
                      >
                        {(sid) => (
                          <div class="surface-diff-wrap">
                            <Changes
                              sessionId={sid}
                              session={resolvedSession()}
                              onOpenCompanionSession={props.onOpenCompanionSession}
                              onReturnToThread={props.onReturnToThread}
                            />
                          </div>
                        )}
                      </Show>
                    </Match>

                    <Match when={slot().kind === 'terminal'}>
                      <div class="dstage-terminal-wrap">
                        <TerminalPane
                          sessionId={resolvedSessionId()}
                          cwd={resolvedSession()?.cwd}
                          compact
                        />
                      </div>
                    </Match>

                    <Match when={slot().kind === 'mission'}>
                      <Show
                        when={props.missionCtx}
                        fallback={
                          <SlotEmpty
                            title="Mission Board loading"
                            detail="Host-owned tasks and cohorts will appear here once connected."
                          />
                        }
                      >
                        {(ctx) => (
                          <MissionBoard
                            snapshot={ctx().snapshot}
                            sessions={sessionList()}
                            spaceId={ctx().spaceId}
                            onCreateTask={ctx().onCreateTask}
                            onUpdateTask={ctx().onUpdateTask}
                            onDeleteTask={ctx().onDeleteTask}
                            onDismissAlert={ctx().onDismissAlert}
                            onOpenSession={props.onSelectSession}
                          />
                        )}
                      </Show>
                    </Match>

                    <Match when={slot().kind === 'widget'}>
                      <Show
                        when={resolvedWidget() && props.widgetCtx ? { widget: resolvedWidget()!, ctx: props.widgetCtx } : undefined}
                        fallback={
                          <SlotEmpty
                            title="Widget unavailable"
                            detail={
                              slot().widgetId
                                ? 'The referenced sandboxed widget was removed or has not loaded yet.'
                                : 'No widgets have been added to this Space yet.'
                            }
                          />
                        }
                      >
                        {(entry) => (
                          <WidgetPane
                            widget={entry().widget}
                            projection={entry().ctx.projections[entry().widget.id] ?? {}}
                            safeMode={entry().ctx.safeMode}
                            onSetEnabled={entry().ctx.onSetEnabled}
                            onRollback={entry().ctx.onRollback}
                            onDelete={entry().ctx.onDelete}
                            onIntent={
                              props.onSendIntent
                                ? (intent, expectedTargetSessionId) =>
                                    props.onSendIntent?.(entry().widget.name, intent, expectedTargetSessionId)
                                : undefined
                            }
                            targetSessionId={props.targetSessionId}
                            targetSessionTitle={props.targetSessionTitle}
                          />
                        )}
                      </Show>
                    </Match>
                  </Switch>
                </div>
                </div>
              </section>
            );
          }}
        </For>
      </Show>

      <Show when={showDivider()}>
        <div
          ref={(el) => (dividerEl = el)}
          role="separator"
          tabindex={0}
          aria-orientation="vertical"
          aria-label="Resize primary and stack columns"
          aria-valuemin={Math.round(MIN_MASTER_RATIO * 100)}
          aria-valuemax={Math.round(MAX_MASTER_RATIO * 100)}
          aria-valuenow={Math.round(activeMasterRatio() * 100)}
          title="Drag to resize · Double-click to reset"
          class={['dstage-divider', { 'is-dragging': dragging() }]}
          onPointerDown={onDividerPointerDown}
          onDblClick={resetMasterRatio}
          onKeyDown={onDividerKeyDown}
        >
          <span class="dstage-divider-track" aria-hidden="true" />
          <span class="dstage-divider-grip" aria-hidden="true" />
        </div>
      </Show>

      <Show when={dragging()}>
        <div class="dstage-resize-shield" aria-hidden="true" />
      </Show>
    </div>
  );
}
