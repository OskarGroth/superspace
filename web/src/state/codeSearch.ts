// Plain-TypeScript state store for Solid 2 Web & iPhone Instant Workspace Code Search (M19).
// Zero Solid imports — components read via `fromStore(codeSearchStore)` and derive with `createMemo`.
//
// Invariants:
// - Normalizes & bounds queries (<= 120 chars, C0/C1/Bidi controls stripped) before transmitting.
// - Immediately clears stale matches when session or query changes so stale rows are never clickable.
// - Aborts prior in-flight requests via `AbortController` and validates generation + pairing state
//   before committing any response or error.

import type { Artifact, WorkspaceSearchMatch, WorkspaceSlot } from '../../../shared/types.ts';
import { ApiError, searchWorkspaceCodeApi } from '../api.ts';
import { sameSlotTarget } from '../construct/layoutEngine.ts';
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

// Replaces any lone UTF-16 surrogates so `encodeURIComponent()` can never throw `URIError`.
const LONE_SURROGATE_RE = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/g;

/** Normalizes and bounds query at a complete Unicode code-point boundary (never splits surrogate pairs). */
export function normalizeCodeSearchQuery(raw: string): string {
  const cleaned = raw.replace(UNSAFE_CONTROLS_RE, ' ').replace(LONE_SURROGATE_RE, '\uFFFD').replace(/\s+/g, ' ').trim();
  return Array.from(cleaned).slice(0, 120).join('');
}

/** Validates a positive integer line number (1..1_000_000) for preview jumps. */
export function validatePreviewLineNumber(v: unknown): number | undefined {
  if (typeof v !== 'number' || !Number.isInteger(v) || v < 1 || v > 1_000_000) return undefined;
  return v;
}

/**
 * Resolves the owning session ID for any displayed stage slot using the exact same rules
 * as `DeclarativeStage` (honoring explicit `sessionId` on thread/changes/terminal/artifact slots
 * and falling back to `fallbackSessionId` for unbound utilities or threads).
 */
export function resolvePrimarySlotSessionId(
  slot: WorkspaceSlot | undefined,
  artifacts: Map<string, Artifact>,
  fallbackSessionId?: string,
): string | undefined {
  if (!slot) return fallbackSessionId;
  if (slot.kind === 'thread') {
    // Match DeclarativeStage.resolveThreadArtifact: explicit sessionId always wins over artifactId.
    if (slot.sessionId) return slot.sessionId;
    if (slot.artifactId) {
      const byId = artifacts.get(slot.artifactId);
      if (byId?.sessionId) return byId.sessionId;
      if (slot.artifactId.startsWith('thread:')) return slot.artifactId.slice('thread:'.length);
    }
    return fallbackSessionId;
  }
  if (slot.kind === 'changes' || slot.kind === 'terminal') {
    return slot.sessionId ?? fallbackSessionId;
  }
  const art = slot.artifactId ? artifacts.get(slot.artifactId) : undefined;
  return art?.sessionId ?? slot.sessionId ?? fallbackSessionId;
}

/** Generates a deterministic, collision-free slot ID for a transient ephemeral thread slot. */
export function ephemeralSlotIdForSession(sessionId: string, existingIds: ReadonlySet<string>): string {
  const slug = sessionId.replace(/[^a-zA-Z0-9_-]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 32) || 'session';
  let candidate = `eph-${slug}`;
  let suffix = 2;
  while (existingIds.has(candidate)) {
    candidate = `eph-${slug}-${suffix}`;
    suffix += 1;
  }
  return candidate;
}

/**
 * Builds the effective slot list when a local-only ephemeral session is focused at index 0:
 * - If that session already exists as a thread slot in `specSlots` (matched via `sameSlotTarget`,
 *   supporting both explicit `sessionId` and shorthand `artifactId: "thread:<id>"`), reuses that
 *   exact slot object (preserving its real `id` and `pinned` flag) and moves it to index 0.
 * - Otherwise mints a unique collision-free per-session slot ID so subsequent workspace mutations
 *   never produce duplicate slot IDs (`server/workspace.ts` uniqueness invariant).
 */
export function mergeEphemeralPrimarySlot(
  specSlots: WorkspaceSlot[],
  ephemeralSessionId: string | undefined,
  hasSession: (id: string) => boolean,
): WorkspaceSlot[] | undefined {
  if (!ephemeralSessionId || !hasSession(ephemeralSessionId)) return undefined;
  const target: WorkspaceSlot = { id: '', kind: 'thread', sessionId: ephemeralSessionId };
  const existingIdx = specSlots.findIndex((s) => sameSlotTarget(s, target));
  if (existingIdx >= 0) {
    const existing = specSlots[existingIdx]!;
    // Preserve real slot id, pinned flag, and artifactId while ensuring explicit sessionId is set
    // so Displayed Thread, Code Search, and Changes/Terminal all route consistently even before artifacts load.
    const promoted: WorkspaceSlot = existing.sessionId ? existing : { ...existing, sessionId: ephemeralSessionId };
    return [promoted, ...specSlots.filter((_, idx) => idx !== existingIdx)];
  }
  const existingIds = new Set(specSlots.map((s) => s.id));
  const eph: WorkspaceSlot = {
    id: ephemeralSlotIdForSession(ephemeralSessionId, existingIds),
    kind: 'thread',
    sessionId: ephemeralSessionId,
  };
  if (specSlots.length <= 1) return [eph];
  const rest = specSlots.filter((s, idx) => idx > 0 && !sameSlotTarget(s, eph));
  return [eph, ...rest];
}

/**
 * Inserts an explicit user-opened Quick File preview right after the primary slot (marked locally pinned)
 * so it stays visible even when a companion slot is pinned at capacity 2, without mutating WorkspaceSpec or Undo.
 */
export function insertQuickFileSlot(
  baseSlots: WorkspaceSlot[],
  quickFileSlot: WorkspaceSlot | undefined,
): WorkspaceSlot[] {
  if (!quickFileSlot) return baseSlots;
  const prioritized: WorkspaceSlot = { ...quickFileSlot, pinned: true };
  if (baseSlots.length === 0) return [prioritized];
  return [baseSlots[0]!, prioritized, ...baseSlots.slice(1)];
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

  if (unpaired.get()) {
    codeSearchStore.set({
      sessionId: sid,
      query: normalized,
      matches: [],
      loading: false,
      truncated: false,
      error: 'Pair device to search workspace code',
    });
    return;
  }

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
    if (searchGen !== myGen || pairingGeneration.get() !== startPairGen || unpaired.get()) return;
    const ac = new AbortController();
    activeController = ac;
    try {
      const res = await searchWorkspaceCodeApi(sid, normalized, { limit: 30, signal: ac.signal });
      if (searchGen !== myGen || pairingGeneration.get() !== startPairGen || unpaired.get() || ac.signal.aborted) {
        return;
      }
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
      if (err instanceof ApiError && err.status === 401) {
        unpaired.set(true);
        return;
      }
      if (unpaired.get()) return;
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
