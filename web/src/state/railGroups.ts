// Per-browser collapse/expand state for collapsed worker groups in the left rail.
//
// Invariants (locked by 3-model council):
// - Default is collapsed always (even while children are working), so the stored set stays tiny.
// - Namespaced per host + Space in `localStorage` so desktop and phone keep independent choices.
// - Explicit child navigation calls `expandRoot` once on the navigation event (never continuously
//   derived from selection), so Oskar can still collapse a group while viewing one of its children.

import { Store } from './store.ts';

export interface RailGroupsState {
  /** Map of `spaceId` -> list of explicitly expanded root keys. */
  bySpace: Record<string, string[]>;
}

const STORAGE_PREFIX = 'superspace.railExpanded';

function hostNamespace(): string {
  try {
    return typeof location !== 'undefined' && location.host ? location.host : 'local';
  } catch {
    return 'local';
  }
}

export function railGroupsStorageKey(spaceId: string, host = hostNamespace()): string {
  return `${STORAGE_PREFIX}:${host}:${spaceId}`;
}

export function loadExpandedRoots(spaceId: string, storage?: Storage, host?: string): string[] {
  const store = storage ?? (typeof localStorage !== 'undefined' ? localStorage : undefined);
  if (!store) return [];
  try {
    const raw = store.getItem(railGroupsStorageKey(spaceId, host));
    if (!raw) return [];
    const parsed = JSON.parse(raw) as unknown;
    if (!Array.isArray(parsed)) return [];
    const seen = new Set<string>();
    const out: string[] = [];
    for (const item of parsed) {
      if (typeof item === 'string' && item && !seen.has(item)) {
        seen.add(item);
        out.push(item);
      }
    }
    return out;
  } catch {
    return [];
  }
}

export function saveExpandedRoots(spaceId: string, keys: readonly string[], storage?: Storage, host?: string): void {
  const store = storage ?? (typeof localStorage !== 'undefined' ? localStorage : undefined);
  if (!store) return;
  try {
    const key = railGroupsStorageKey(spaceId, host);
    if (keys.length === 0) {
      store.removeItem(key);
    } else {
      store.setItem(key, JSON.stringify(keys));
    }
  } catch {
    // Ignore storage errors in restricted environments.
  }
}

export const railGroupsStore = new Store<RailGroupsState>({ bySpace: {} });

export function ensureSpaceExpandedLoaded(spaceId: string): void {
  const cur = railGroupsStore.get().bySpace[spaceId];
  if (cur !== undefined) return;
  const loaded = loadExpandedRoots(spaceId);
  railGroupsStore.update((s) => {
    if (s.bySpace[spaceId] !== undefined) return s;
    return { bySpace: { ...s.bySpace, [spaceId]: loaded } };
  });
}

export function isRootExpanded(state: RailGroupsState, spaceId: string, rootKey: string): boolean {
  const list = state.bySpace[spaceId];
  return Array.isArray(list) && list.includes(rootKey);
}

export function toggleRootExpanded(spaceId: string, rootKey: string): boolean {
  let nextOpen = false;
  railGroupsStore.update((s) => {
    const prev = s.bySpace[spaceId] ?? loadExpandedRoots(spaceId);
    const has = prev.includes(rootKey);
    const next = has ? prev.filter((k) => k !== rootKey) : [...prev, rootKey];
    nextOpen = !has;
    saveExpandedRoots(spaceId, next);
    return { bySpace: { ...s.bySpace, [spaceId]: next } };
  });
  return nextOpen;
}

export function expandRoot(spaceId: string, rootKey: string): void {
  railGroupsStore.update((s) => {
    const prev = s.bySpace[spaceId] ?? loadExpandedRoots(spaceId);
    if (prev.includes(rootKey)) return s;
    const next = [...prev, rootKey];
    saveExpandedRoots(spaceId, next);
    return { bySpace: { ...s.bySpace, [spaceId]: next } };
  });
}

export function pruneExpandedRoots(spaceId: string, validRootKeys: ReadonlySet<string>): void {
  const prev = railGroupsStore.get().bySpace[spaceId];
  if (!prev || prev.length === 0) return;
  const next = prev.filter((k) => validRootKeys.has(k));
  if (next.length === prev.length) return;
  saveExpandedRoots(spaceId, next);
  railGroupsStore.update((s) => ({
    bySpace: { ...s.bySpace, [spaceId]: next },
  }));
}
