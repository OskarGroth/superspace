// Persisted local user preference for diff line wrapping.
// Defaults to ON on narrow/coarse viewports (phones) and OFF on wide desktop screens.

import { Store } from './store.ts';

const STORAGE_KEY = 'superspace:diffWrap';

function defaultWrap(): boolean {
  try {
    const stored = globalThis.localStorage?.getItem(STORAGE_KEY);
    if (stored === '1') return true;
    if (stored === '0') return false;
  } catch {
    // Ignore restricted storage environments.
  }
  try {
    if (typeof globalThis.matchMedia === 'function') {
      return globalThis.matchMedia('(max-width: 520px), (pointer: coarse)').matches;
    }
  } catch {
    // Ignore non-browser test environments.
  }
  return false;
}

export interface DiffPrefsState {
  wrapLines: boolean;
}

export const diffPrefsStore = new Store<DiffPrefsState>({
  wrapLines: defaultWrap(),
});

export function setDiffWrapLines(wrap: boolean): void {
  diffPrefsStore.set({ wrapLines: wrap });
  try {
    globalThis.localStorage?.setItem(STORAGE_KEY, wrap ? '1' : '0');
  } catch {
    // Ignore restricted storage environments.
  }
}

export function toggleDiffWrapLines(): void {
  setDiffWrapLines(!diffPrefsStore.get().wrapLines);
}
