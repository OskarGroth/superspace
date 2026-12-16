// Deterministic Master-Stack Stage Layout Solver & Pin-Safe Slot Reducers (Milestone 13A).
// Pure, zero-DOM OS window-manager layout engine for Superspace's single-plane stage.

import type { WorkspaceMode, WorkspaceSlot, WorkspaceSpec } from '../../../shared/types.ts';

export const MIN_STAGE_COL_WIDTH = 380;
export const MIN_STAGE_ROW_HEIGHT = 250;
export const MAX_STAGE_SLOTS = 4;
export const DEFAULT_MASTER_RATIO = 0.56;
export const MIN_MASTER_RATIO = 0.34;
export const MAX_MASTER_RATIO = 0.72;

export type SolvedStageLayout = 'focus' | 'split' | 'grid-2' | 'grid-3' | 'grid-4' | 'takeover';

export interface SolvedStage {
  layout: SolvedStageLayout;
  visible: WorkspaceSlot[];
  parked: WorkspaceSlot[];
  capacity: number;
}

function normRef(value?: string): string | undefined {
  if (typeof value !== 'string') return undefined;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

function extractThreadSession(artifactId?: string): string | undefined {
  const ref = normRef(artifactId);
  if (!ref || !ref.startsWith('thread:')) return undefined;
  const sid = ref.slice('thread:'.length).trim();
  return sid.length > 0 ? sid : undefined;
}

function ensureUniqueSlotId(slot: WorkspaceSlot, existing: readonly WorkspaceSlot[]): WorkspaceSlot {
  const taken = new Set(existing.map((s) => s.id));
  if (!taken.has(slot.id)) {
    return { ...slot };
  }
  const base = slot.id.slice(0, 40);
  let suffix = 2;
  while (taken.has(`${base}-${suffix}`)) {
    suffix++;
  }
  return { ...slot, id: `${base}-${suffix}` };
}

function findOldestUnpinnedStackIndex(slots: readonly WorkspaceSlot[]): number {
  for (let i = 1; i < slots.length; i++) {
    if (slots[i].pinned !== true) {
      return i;
    }
  }
  return -1;
}

/** Clamps master column split ratio into [0.34, 0.72]. */
export function clampMasterRatio(ratio: number): number {
  if (typeof ratio !== 'number' || !Number.isFinite(ratio)) return DEFAULT_MASTER_RATIO;
  if (ratio < MIN_MASTER_RATIO) return MIN_MASTER_RATIO;
  if (ratio > MAX_MASTER_RATIO) return MAX_MASTER_RATIO;
  return ratio;
}

/**
 * Computes how many slots the current stage viewport (width x height in CSS px) can hold
 * comfortably without crushing content below readable dimensions:
 * - width < 820 -> 1
 * - width < 1160 || height < 540 -> 2
 * - width >= 1160 && height >= 540 -> 4
 */
export function computeStageCapacity(stageWidth: number, stageHeight: number): number {
  if (!Number.isFinite(stageWidth) || !Number.isFinite(stageHeight)) return 1;
  if (stageWidth < 820) return 1;
  if (stageWidth < 1160 || stageHeight < 540) return 2;
  return MAX_STAGE_SLOTS;
}

function mapVisibleCountToLayout(visibleCount: number, mode: WorkspaceMode): SolvedStageLayout {
  if (visibleCount <= 1) return 'focus';
  if (visibleCount === 2) return mode === 'grid' ? 'grid-2' : 'split';
  if (visibleCount === 3) return 'grid-3';
  return 'grid-4';
}

/**
 * Solves which slots are visible vs cleanly parked into overflow chips:
 * - If mode === 'takeover' and slots.length > 0 -> layout 'takeover', visible [slots[0]], parked slots.slice(1).
 * - Otherwise cap = computeStageCapacity(stageWidth, stageHeight).
 * - Priority for visible (up to cap):
 *   1. Slot 0 (Master / Primary Focus) ALWAYS stays visible.
 *   2. Pinned slots (slot.pinned === true) in order.
 *   3. Most recently added unpinned slots (tail of stack) fill any remaining capacity.
 * - Preserves relative visual order of chosen visible slots (slot 0 first, then chosen stack slots in their original order).
 * - Unchosen slots are returned in `parked` (original order) so the top bar renders 1-click parked chips.
 * - Maps visible count + mode cleanly to SolvedStageLayout:
 *   0 or 1 -> 'focus', 2 -> (mode === 'grid' ? 'grid-2' : 'split'), 3 -> 'grid-3', 4 -> 'grid-4'.
 */
export function solveStageSlots(
  slots: readonly WorkspaceSlot[],
  stageWidth: number,
  stageHeight: number,
  mode: WorkspaceMode,
  transientSlot?: WorkspaceSlot,
): SolvedStage {
  const viewportCap = computeStageCapacity(stageWidth, stageHeight);

  if (slots.length === 0) {
    if (viewportCap === 1 && transientSlot) {
      return {
        layout: 'focus',
        visible: [transientSlot],
        parked: [],
        capacity: 1,
      };
    }
    return {
      layout: 'focus',
      visible: [],
      parked: [],
      capacity: viewportCap,
    };
  }

  const cap = mode === 'takeover' ? 1 : viewportCap;
  if (cap === 1 && transientSlot) {
    return {
      layout: mode === 'takeover' ? 'takeover' : 'focus',
      visible: [transientSlot],
      parked: slots.filter((s) => s.id !== transientSlot.id && !sameSlotTarget(s, transientSlot)),
      capacity: 1,
    };
  }

  if (mode === 'takeover') {
    return {
      layout: 'takeover',
      visible: [slots[0]],
      parked: slots.slice(1),
      capacity: 1,
    };
  }

  const chosen = new Set<number>([0]);

  // Priority 2: pinned stack slots in original order.
  for (let i = 1; i < slots.length && chosen.size < cap; i++) {
    if (slots[i].pinned === true) {
      chosen.add(i);
    }
  }

  // Priority 3: most recently added unpinned stack slots (tail of stack).
  for (let i = slots.length - 1; i >= 1 && chosen.size < cap; i--) {
    if (!chosen.has(i)) {
      chosen.add(i);
    }
  }

  const visible: WorkspaceSlot[] = [];
  const parked: WorkspaceSlot[] = [];
  for (let i = 0; i < slots.length; i++) {
    if (chosen.has(i)) {
      visible.push(slots[i]);
    } else {
      parked.push(slots[i]);
    }
  }

  return {
    layout: mapVisibleCountToLayout(visible.length, mode),
    visible,
    parked,
    capacity: cap,
  };
}

/** True when two slots target the exact same underlying surface (kind + sessionId/artifactId/widgetId, or singleton kind='mission'). */
export function sameSlotTarget(a: WorkspaceSlot, b: WorkspaceSlot): boolean {
  if (a.kind !== b.kind) return false;
  if (a.kind === 'mission') return true;

  const aSession = normRef(a.sessionId);
  const bSession = normRef(b.sessionId);
  const aArtifact = normRef(a.artifactId);
  const bArtifact = normRef(b.artifactId);
  const aWidget = normRef(a.widgetId);
  const bWidget = normRef(b.widgetId);

  switch (a.kind) {
    case 'thread': {
      const aThreadSession = aSession ?? extractThreadSession(aArtifact);
      const bThreadSession = bSession ?? extractThreadSession(bArtifact);
      if (aThreadSession || bThreadSession) {
        return aThreadSession === bThreadSession;
      }
      return aArtifact === bArtifact;
    }
    case 'changes':
    case 'terminal':
      return aSession === bSession;
    case 'artifact':
    case 'preview':
      return aArtifact === bArtifact;
    case 'widget':
      if (aWidget || bWidget) return aWidget === bWidget;
      return aArtifact === bArtifact;
  }
}

/** Resolves the clean WorkspaceMode for a slot count while preserving 'takeover' when count === 1. */
export function resolveModeForSlotCount(count: number, currentMode?: WorkspaceMode): WorkspaceMode {
  const n = Number.isFinite(count) ? Math.max(0, Math.floor(count)) : 0;
  if (n <= 1) {
    return n === 1 && currentMode === 'takeover' ? 'takeover' : 'focus';
  }
  if (n === 2) return 'split';
  return 'grid';
}

/**
 * Swaps ONLY slot 0 (Primary Focus) when the user clicks a different chat/note in the left rail:
 * - Never disturbs pinned or open stack slots!
 * - If `slots` is empty, returns `{ slots: [primarySlot], mode: 'focus' }`.
 * - If `primarySlot` is already in the stack (index > 0), cleanly swaps it into slot 0 (demoting old slot 0 into that stack position, preserving pins) without duplicating it.
 * - Otherwise replaces slot 0 with `primarySlot` while keeping slots[1..] intact.
 */
export function focusPrimarySlot(
  slots: readonly WorkspaceSlot[],
  nextPrimary: WorkspaceSlot,
  currentMode?: WorkspaceMode,
): { slots: WorkspaceSlot[]; mode: WorkspaceMode } {
  if (slots.length === 0) {
    return { slots: [{ ...nextPrimary }], mode: 'focus' };
  }

  // If target is already in the stack (index > 0), swap it with slot 0 preserving both slots & pins.
  const existingStackIdx = slots.findIndex((s, i) => i > 0 && sameSlotTarget(s, nextPrimary));
  if (existingStackIdx > 0) {
    const next = slots.map((s) => ({ ...s }));
    const promoted = next[existingStackIdx];
    next[existingStackIdx] = next[0];
    next[0] = promoted;
    return {
      slots: next,
      mode: resolveModeForSlotCount(next.length, currentMode),
    };
  }

  const tail = slots.slice(1).map((s) => ({ ...s }));
  const replacement = ensureUniqueSlotId(nextPrimary, tail);
  if (sameSlotTarget(slots[0], nextPrimary) && replacement.pinned === undefined && slots[0].pinned) {
    replacement.pinned = true;
  }

  const next = [replacement, ...tail];
  return {
    slots: next,
    mode: resolveModeForSlotCount(next.length, currentMode),
  };
}

/**
 * Adds or toggles a secondary surface (e.g. Changes, Terminal, Float beside) in the stack:
 * - If `slots` is empty, initializes `[primarySlot, targetSlot]`.
 * - If a matching target is already in the stack (index > 0), removes it cleanly (toggle off).
 * - If a matching target is currently slot 0, leaves it alone (no-op).
 * - Otherwise appends `targetSlot` to the stack; if length exceeds MAX_STAGE_SLOTS (4),
 *   evicts the OLDEST UNPINNED stack slot (index > 0) to make room — NEVER evicts slot 0 or a pinned slot!
 *   When all 3 stack slots are pinned, keeps pinned slots protected and returns `{ slots, mode, added: false, capped: true }`.
 */
export function toggleStackSlot(
  slots: readonly WorkspaceSlot[],
  targetSlot: WorkspaceSlot,
  primarySlot: WorkspaceSlot | undefined,
  currentMode?: WorkspaceMode,
): { slots: WorkspaceSlot[]; mode: WorkspaceMode; added: boolean; capped?: boolean } {
  if (slots.length === 0) {
    if (primarySlot && !sameSlotTarget(primarySlot, targetSlot)) {
      const first = { ...primarySlot };
      const second = ensureUniqueSlotId(targetSlot, [first]);
      const next = [first, second];
      return {
        slots: next,
        mode: resolveModeForSlotCount(next.length, currentMode),
        added: true,
      };
    }
    const solo = [{ ...targetSlot }];
    return {
      slots: solo,
      mode: resolveModeForSlotCount(1, currentMode),
      added: true,
    };
  }

  // Already in slot 0 -> no-op.
  if (sameSlotTarget(slots[0], targetSlot)) {
    const unchanged = slots.map((s) => ({ ...s }));
    return {
      slots: unchanged,
      mode: resolveModeForSlotCount(unchanged.length, currentMode),
      added: false,
    };
  }

  // Already in stack (index > 0) -> toggle off cleanly.
  const existingStackIdx = slots.findIndex((s, i) => i > 0 && sameSlotTarget(s, targetSlot));
  if (existingStackIdx > 0) {
    const next = slots.filter((_, i) => i !== existingStackIdx).map((s) => ({ ...s }));
    return {
      slots: next,
      mode: resolveModeForSlotCount(next.length, currentMode),
      added: false,
    };
  }

  // Append to stack, evicting oldest unpinned stack slot if at capacity.
  const working = slots.map((s) => ({ ...s }));
  while (working.length >= MAX_STAGE_SLOTS) {
    const evictIdx = findOldestUnpinnedStackIndex(working);
    if (evictIdx < 0) {
      const unchanged = slots.map((s) => ({ ...s }));
      return {
        slots: unchanged,
        mode: resolveModeForSlotCount(unchanged.length, currentMode),
        added: false,
        capped: true,
      };
    }
    working.splice(evictIdx, 1);
  }

  const appended = ensureUniqueSlotId(targetSlot, working);
  working.push(appended);
  return {
    slots: working,
    mode: resolveModeForSlotCount(working.length, currentMode),
    added: true,
  };
}

/**
 * Pins a surface into the stack (`pinned: true`):
 * - If already in stack (index > 0), marks it `pinned: true` in place (never removes it or other slots!).
 * - If not in stack, adds it with `pinned: true` (respecting MAX_STAGE_SLOTS by evicting oldest unpinned stack slot if needed).
 */
export function pinSlotToStack(
  slots: readonly WorkspaceSlot[],
  targetSlot: WorkspaceSlot,
  primarySlot: WorkspaceSlot | undefined,
  currentMode?: WorkspaceMode,
): { slots: WorkspaceSlot[]; mode: WorkspaceMode; capped?: boolean } {
  if (slots.length === 0) {
    if (primarySlot && !sameSlotTarget(primarySlot, targetSlot)) {
      const first = { ...primarySlot };
      const second = { ...ensureUniqueSlotId(targetSlot, [first]), pinned: true };
      const next = [first, second];
      return {
        slots: next,
        mode: resolveModeForSlotCount(next.length, currentMode),
      };
    }
    const solo = [{ ...targetSlot, pinned: true }];
    return {
      slots: solo,
      mode: resolveModeForSlotCount(1, currentMode),
    };
  }

  // Already in slot 0 -> mark pinned in place.
  if (sameSlotTarget(slots[0], targetSlot)) {
    const next = slots.map((s, i) => (i === 0 ? { ...s, pinned: true } : { ...s }));
    return {
      slots: next,
      mode: resolveModeForSlotCount(next.length, currentMode),
    };
  }

  // Already in stack (index > 0) -> mark pinned in place without removing it or others.
  const existingStackIdx = slots.findIndex((s, i) => i > 0 && sameSlotTarget(s, targetSlot));
  if (existingStackIdx > 0) {
    const next = slots.map((s, i) => (i === existingStackIdx ? { ...s, pinned: true } : { ...s }));
    return {
      slots: next,
      mode: resolveModeForSlotCount(next.length, currentMode),
    };
  }

  // Not in stack -> add with pinned: true, respecting MAX_STAGE_SLOTS.
  const working = slots.map((s) => ({ ...s }));
  while (working.length >= MAX_STAGE_SLOTS) {
    const evictIdx = findOldestUnpinnedStackIndex(working);
    if (evictIdx < 0) {
      const unchanged = slots.map((s) => ({ ...s }));
      return {
        slots: unchanged,
        mode: resolveModeForSlotCount(unchanged.length, currentMode),
        capped: true,
      };
    }
    working.splice(evictIdx, 1);
  }

  const pinnedSlot = { ...ensureUniqueSlotId(targetSlot, working), pinned: true };
  working.push(pinnedSlot);
  return {
    slots: working,
    mode: resolveModeForSlotCount(working.length, currentMode),
  };
}

/** Toggles `pinned` on a specific slot by id. */
export function toggleSlotPin(slots: readonly WorkspaceSlot[], slotId: string): WorkspaceSlot[] {
  return slots.map((slot) => (slot.id === slotId ? { ...slot, pinned: !slot.pinned } : { ...slot }));
}

/** Promotes a stack slot (by id) into slot 0 (Master), moving the previous slot 0 into its stack spot. */
export function promoteSlotToPrimary(slots: readonly WorkspaceSlot[], slotId: string): WorkspaceSlot[] {
  const idx = slots.findIndex((s) => s.id === slotId);
  if (idx <= 0) {
    return slots.map((s) => ({ ...s }));
  }
  const next = slots.map((s) => ({ ...s }));
  const promoted = next[idx];
  next[idx] = next[0];
  next[0] = promoted;
  return next;
}

/** Removes a slot by id and recomputes clean mode (if 0 or 1 left -> 'focus'). */
export function dismissStageSlot(
  slots: readonly WorkspaceSlot[],
  slotId: string,
  currentMode?: WorkspaceMode,
): { slots: WorkspaceSlot[]; mode: WorkspaceMode } {
  const next = slots.filter((s) => s.id !== slotId).map((s) => ({ ...s }));
  return {
    slots: next,
    mode: resolveModeForSlotCount(next.length, currentMode),
  };
}

/**
 * Moves a parked slot to the most-recent unpinned position (tail of slots) so `solveStageSlots`
 * makes it immediately visible while keeping slot 0 and pinned slots intact.
 */
export function restoreParkedSlot(slots: readonly WorkspaceSlot[], slotId: string): WorkspaceSlot[] {
  const idx = slots.findIndex((s) => s.id === slotId);
  if (idx <= 0 || idx === slots.length - 1) {
    return slots.map((s) => ({ ...s }));
  }
  const next = slots.map((s) => ({ ...s }));
  const [target] = next.splice(idx, 1);
  next.push(target);
  return next;
}

/** True when a stored WorkspaceSlot targets the retired legacy `MissionBoard` surface. */
export function isLegacyMissionSlot(slot: WorkspaceSlot): boolean {
  return slot.kind === 'mission' || Boolean(slot.artifactId && slot.artifactId.startsWith('mission:'));
}

/** Strips retired legacy `mission` slots from a slot list and reports whether any were migrated. */
export function stripLegacyMissionSlots(
  slots: readonly WorkspaceSlot[],
): { slots: WorkspaceSlot[]; hadMissionSlot: boolean } {
  let hadMissionSlot = false;
  const kept: WorkspaceSlot[] = [];
  for (const slot of slots) {
    if (isLegacyMissionSlot(slot)) {
      hadMissionSlot = true;
    } else {
      kept.push({ ...slot });
    }
  }
  return { slots: kept, hadMissionSlot };
}

/**
 * Gracefully migrates a saved `WorkspaceSpec` containing a legacy `mission` slot:
 * strips the retired `mission` slot, recomputes a valid `mode`, and flags `hadMissionSlot: true`
 * so the shell opens Flow in `work` mode instead of crashing or showing an empty pane.
 */
export function migrateLegacyMissionSlots(
  spec: WorkspaceSpec,
): { spec: WorkspaceSpec; hadMissionSlot: boolean; openFlowMode?: 'work' } {
  const { slots, hadMissionSlot } = stripLegacyMissionSlots(spec.slots);
  if (!hadMissionSlot) {
    return { spec, hadMissionSlot: false };
  }
  return {
    spec: {
      ...spec,
      slots,
      mode: resolveModeForSlotCount(slots.length, spec.mode),
    },
    hadMissionSlot: true,
    openFlowMode: 'work',
  };
}
