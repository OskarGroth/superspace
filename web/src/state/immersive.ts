// Local-only state for Immersive Artifact Mode.
// Promotes any non-thread artifact/preview/widget/surface to full-bleed 100vw x 100vh background
// while workspace chrome recedes into an auto-collapsing floating HUD.
// Intentionally local-only (never mutates WorkspaceSpec or pollutes Workspace Undo history).

import type { WorkspaceSlot } from '../../../shared/types.ts';
import { Store } from './store.ts';

export type ImmersiveHudState = 'collapsed' | 'expanded';

export interface ImmersiveState {
  /** Currently promoted full-bleed slot, or undefined when in standard stage view. */
  slot: WorkspaceSlot | undefined;
  /** Floating HUD mode: compact bottom command pill vs frosted conversation sheet. */
  hud: ImmersiveHudState;
  /** True when user is actively interacting with the background artifact so floating chrome dims/recedes. */
  quiet: boolean;
}

export const immersiveStore = new Store<ImmersiveState>({
  slot: undefined,
  hud: 'collapsed',
  quiet: false,
});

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

export function enterImmersive(slot: WorkspaceSlot): void {
  if (!isImmersibleSlot(slot)) return;
  immersiveStore.set({
    slot: { ...slot },
    hud: 'collapsed',
    quiet: false,
  });
}

export function exitImmersive(): void {
  if (!immersiveStore.get().slot) return;
  immersiveStore.set({
    slot: undefined,
    hud: 'collapsed',
    quiet: false,
  });
}

export function setImmersiveHud(hud: ImmersiveHudState): void {
  const cur = immersiveStore.get();
  if (!cur.slot) return;
  if (cur.hud === hud && (!cur.quiet || hud === 'collapsed')) return;
  immersiveStore.set({
    ...cur,
    hud,
    quiet: hud === 'expanded' ? false : cur.quiet,
  });
}

export function toggleImmersiveHud(): void {
  const cur = immersiveStore.get();
  if (!cur.slot) return;
  const next: ImmersiveHudState = cur.hud === 'expanded' ? 'collapsed' : 'expanded';
  immersiveStore.set({
    ...cur,
    hud: next,
    quiet: false,
  });
}

export function setImmersiveQuiet(quiet: boolean): void {
  const cur = immersiveStore.get();
  if (!cur.slot) return;
  if (cur.quiet === quiet && !(quiet && cur.hud === 'expanded')) return;
  immersiveStore.set({
    ...cur,
    hud: quiet ? 'collapsed' : cur.hud,
    quiet,
  });
}

/**
 * Handles Escape inside Immersive Mode:
 * 1) If the floating conversation sheet is expanded, collapse it back to the quiet pill.
 * 2) If already collapsed, exit Immersive Mode back to the standard stage.
 * Returns true if Immersive Mode consumed the Escape key.
 */
export function handleImmersiveEscape(): boolean {
  const cur = immersiveStore.get();
  if (!cur.slot) return false;
  if (cur.hud === 'expanded') {
    immersiveStore.set({ ...cur, hud: 'collapsed', quiet: false });
    return true;
  }
  exitImmersive();
  return true;
}
