// Local-only transient stage focus for capacity-1 viewports (phones & narrow desktop stages).
// Never persists to WorkspaceSpec or pollutes Workspace Undo history.

import type { WorkspaceSlot } from '../../../shared/types.ts';
import { Store } from './store.ts';

export interface StageFocusState {
  transientSlot: WorkspaceSlot | undefined;
}

export const stageFocusStore = new Store<StageFocusState>({
  transientSlot: undefined,
});

export function setTransientSlot(slot: WorkspaceSlot | undefined): void {
  stageFocusStore.set({ transientSlot: slot ? { ...slot } : undefined });
}

export function clearTransientSlot(): void {
  if (stageFocusStore.get().transientSlot === undefined) return;
  stageFocusStore.set({ transientSlot: undefined });
}
