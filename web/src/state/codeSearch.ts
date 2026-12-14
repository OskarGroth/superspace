// Plain-TypeScript state store for Solid 2 Web & iPhone Instant Workspace Code Search (M19).
// Zero Solid imports — components read via `fromStore(codeSearchStore)` and derive with `createMemo`.
//
// Invariants:
// - Normalizes & bounds queries (<= 120 chars, C0/C1/Bidi controls stripped) before transmitting.
// - Immediately clears stale matches when session or query changes so stale rows are never clickable.
// - Aborts prior in-flight requests via `AbortController` and validates generation + pairing state
//   before committing any response or error.

import type { WorkspaceSearchMatch } from '../../../shared/types.ts';
import { searchWorkspaceCodeApi } from '../api.ts';
import { pairingGeneration, unpaired } from './key.ts';
import { Store } from './store.ts';

export interface WebCodeSearchState {
  sessionId: string;
  query: string;
  matches: WorkspaceSearchMatch[];
  loading: boolean;
  truncated: boolean;
  error: string | null;
}

export function initialWebCodeSearchState(): WebCodeSearchState {
  return {
    sessionId: '',
    query: '',
    matches: [],
    loading: false,
    truncated: false,
    error: null,
  };
}

export const codeSearchStore = new Store<WebCodeSearchState>(initialWebCodeSearchState());

// eslint-disable-next-line no-control-regex
const UNSAFE_CONTROLS_RE = /[\u0000-\u001f\u007f-\u009f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069\u2028\u2029]/g;

export function normalizeCodeSearchQuery(raw: string): string {
  return raw.replace(UNSAFE_CONTROLS_RE, ' ').replace(/\s+/g, ' ').trim().slice(0, 120);
}

let searchGen = 0;
let debounceTimer: ReturnType<typeof setTimeout> | null = null;
let activeController: AbortController | null = null;

function cancelPendingSearch(): void {
  if (debounceTimer !== null) {
    clearTimeout(debounceTimer);
    debounceTimer = null;
  }
  if (activeController) {
    activeController.abort();
    activeController = null;
  }
}

export function resetWebCodeSearch(): void {
  searchGen += 1;
  cancelPendingSearch();
  codeSearchStore.set(initialWebCodeSearchState());
}

pairingGeneration.subscribe(() => {
  resetWebCodeSearch();
});

unpaired.subscribe(() => {
  if (unpaired.get()) {
    resetWebCodeSearch();
  }
});

/**
 * Schedules a debounced, abortable literal code search against `GET /api/sessions/:id/search`.
 * Stale matches are cleared immediately on session/query change so previous results are never clickable.
 */
export function scheduleWebCodeSearch(sessionId: string, rawQuery: string, debounceMs = 140): void {
  const sid = sessionId.trim();
  const normalized = normalizeCodeSearchQuery(rawQuery);
  cancelPendingSearch();
  const myGen = ++searchGen;
  const startPairGen = pairingGeneration.get();

  if (!sid || normalized.length < 2) {
    codeSearchStore.set({
      sessionId: sid,
      query: normalized,
      matches: [],
      loading: false,
      truncated: false,
      error: null,
    });
    return;
  }

  // Clear stale rows immediately while loading the new query
  codeSearchStore.set({
    sessionId: sid,
    query: normalized,
    matches: [],
    loading: true,
    truncated: false,
    error: null,
  });

  const execute = async () => {
    debounceTimer = null;
    if (searchGen !== myGen || pairingGeneration.get() !== startPairGen) return;
    const ac = new AbortController();
    activeController = ac;
    try {
      const res = await searchWorkspaceCodeApi(sid, normalized, { limit: 30, signal: ac.signal });
      if (searchGen !== myGen || pairingGeneration.get() !== startPairGen || ac.signal.aborted) return;
      codeSearchStore.set({
        sessionId: sid,
        query: normalized,
        matches: res.matches,
        loading: false,
        truncated: res.truncated,
        error: null,
      });
    } catch (err) {
      if (searchGen !== myGen || pairingGeneration.get() !== startPairGen || ac.signal.aborted) return;
      const message = err instanceof Error && err.message.trim() ? err.message.trim() : 'Could not search workspace';
      codeSearchStore.set({
        sessionId: sid,
        query: normalized,
        matches: [],
        loading: false,
        truncated: false,
        error: message,
      });
    } finally {
      if (activeController === ac) {
        activeController = null;
      }
    }
  };

  if (debounceMs <= 0) {
    void execute();
  } else {
    debounceTimer = setTimeout(() => {
      void execute();
    }, debounceMs);
  }
}
