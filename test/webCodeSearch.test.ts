import { afterEach, describe, expect, it, vi } from 'vitest';
import type { Artifact, WorkspaceSlot } from '../shared/types.ts';
import { parseFilePreviewPayload } from '../web/src/construct/filePreviewPayload.ts';
import { solveStageSlots, toggleStackSlot } from '../web/src/construct/layoutEngine.ts';
import {
  codeSearchStore,
  ephemeralSlotIdForSession,
  insertQuickFileSlot,
  mergeEphemeralPrimarySlot,
  normalizeCodeSearchQuery,
  resetWebCodeSearch,
  resolvePrimarySlotSessionId,
  scheduleWebCodeSearch,
  validatePreviewLineNumber,
} from '../web/src/state/codeSearch.ts';
import { pair, unpaired } from '../web/src/state/key.ts';

function stubLocalStorage(): void {
  const store = new Map<string, string>();
  vi.stubGlobal('localStorage', {
    getItem: (k: string) => store.get(k) ?? null,
    setItem: (k: string, v: string) => store.set(k, v),
    removeItem: (k: string) => store.delete(k),
    clear: () => store.clear(),
  });
}

async function flushAsyncTasks(): Promise<void> {
  for (let i = 0; i < 6; i += 1) {
    await Promise.resolve();
  }
  await new Promise((r) => setTimeout(r, 10));
}

describe('Web & iPhone Workspace Code Search state & routing (M19)', () => {
  afterEach(() => {
    unpaired.set(false);
    resetWebCodeSearch();
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  it('normalizes and bounds queries at Unicode code-point boundaries without splitting surrogate pairs', () => {
    expect(normalizeCodeSearchQuery('  host\u009b31m\u202eSwitch\nGen  ')).toBe('host 31m Switch Gen');
    expect(normalizeCodeSearchQuery('x'.repeat(200)).length).toBe(120);

    // 119 ASCII chars + emoji (surrogate pair in UTF-16) MUST stay valid for encodeURIComponent
    const emojiEdge = `${'a'.repeat(119)}🚀tail`;
    const normalized = normalizeCodeSearchQuery(emojiEdge);
    expect(Array.from(normalized).length).toBe(120);
    expect(() => encodeURIComponent(normalized)).not.toThrow();
    expect(normalized.endsWith('🚀')).toBe(true);
  });

  it('clears stale matches immediately, aborts superseded fetches, and gates unpaired state', async () => {
    stubLocalStorage();
    expect(pair('d'.repeat(64))).toBe(true);

    const seenSignals: AbortSignal[] = [];
    let resolveFirst!: (resp: Response) => void;

    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input);
        if (init?.signal) seenSignals.push(init.signal);
        if (url.includes('q=firstQuery')) {
          return new Promise<Response>((resolve) => {
            resolveFirst = resolve;
          });
        }
        return Promise.resolve(
          new Response(
            JSON.stringify({
              query: 'secondQuery',
              matches: [{ path: 'server/codeSearch.ts', line: 42, column: 3, preview: 'secondQuery match' }],
              truncated: true,
            }),
            { status: 200, headers: { 'Content-Type': 'application/json' } },
          ),
        );
      }),
    );

    scheduleWebCodeSearch('sess-1', 'firstQuery', 0);
    expect(codeSearchStore.get().loading).toBe(true);
    expect(codeSearchStore.get().matches).toEqual([]);

    scheduleWebCodeSearch('sess-1', 'secondQuery', 0);
    expect(seenSignals[0]?.aborted).toBe(true);
    await vi.waitFor(() => {
      expect(codeSearchStore.get().loading).toBe(false);
    });
    expect(codeSearchStore.get().matches).toHaveLength(1);
    expect(codeSearchStore.get().truncated).toBe(true);

    // Late resolution of first response MUST NOT overwrite second query's results (await full lifecycle)
    resolveFirst(
      new Response(
        JSON.stringify({
          query: 'firstQuery',
          matches: [{ path: 'stale.ts', line: 1, column: 1, preview: 'stale' }],
          truncated: false,
        }),
        { status: 200, headers: { 'Content-Type': 'application/json' } },
      ),
    );
    await flushAsyncTasks();
    expect(codeSearchStore.get().matches[0]?.path).toBe('server/codeSearch.ts');

    // Short (<2 char) query clears matches immediately without fetching
    scheduleWebCodeSearch('sess-1', 'a', 0);
    expect(codeSearchStore.get().matches).toEqual([]);
    expect(codeSearchStore.get().loading).toBe(false);

    // Unpaired state clears results AND blocks starting new searches until re-paired
    scheduleWebCodeSearch('sess-1', 'secondQuery', 0);
    await vi.waitFor(() => expect(codeSearchStore.get().matches).toHaveLength(1));
    unpaired.set(true);
    expect(codeSearchStore.get().matches).toEqual([]);

    const fetchMock = vi.mocked(fetch);
    const callsBefore = fetchMock.mock.calls.length;
    scheduleWebCodeSearch('sess-1', 'secondQuery', 0);
    await flushAsyncTasks();
    expect(fetchMock.mock.calls.length).toBe(callsBefore);
    expect(codeSearchStore.get().matches).toEqual([]);
    expect(codeSearchStore.get().error).toMatch(/Pair device/i);
  });

  it('obsolete 401 never invalidates a newer pairing, while a current 401 does mark unpaired', async () => {
    stubLocalStorage();
    expect(pair('a'.repeat(64))).toBe(true);

    let resolveOld401!: (resp: Response) => void;
    let secondSignal: AbortSignal | undefined;

    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input);
        if (url.includes('q=oldReq')) {
          // Intentionally abort-insensitive mock to test delayed obsolete 401 race
          return new Promise<Response>((resolve) => {
            resolveOld401 = resolve;
          });
        }
        if (url.includes('q=freshReq')) {
          secondSignal = init?.signal ?? undefined;
          return Promise.resolve(
            new Response(
              JSON.stringify({
                query: 'freshReq',
                matches: [{ path: 'web/src/api.ts', line: 62, column: 1, preview: 'freshReq' }],
                truncated: false,
              }),
              { status: 200, headers: { 'Content-Type': 'application/json' } },
            ),
          );
        }
        return Promise.resolve(new Response(JSON.stringify({ error: 'unauthorized' }), { status: 401 }));
      }),
    );

    // 1. Start old request under pairing A
    scheduleWebCodeSearch('sess-1', 'oldReq', 0);
    // 2. Install new pairing key B
    expect(pair('b'.repeat(64))).toBe(true);
    expect(unpaired.get()).toBe(false);
    // 3. Start fresh request under pairing B
    scheduleWebCodeSearch('sess-1', 'freshReq', 0);
    await vi.waitFor(() => expect(codeSearchStore.get().matches).toHaveLength(1));

    // 4. Resolve obsolete request A with HTTP 401 -> MUST NOT flip unpaired or abort B!
    resolveOld401(new Response(JSON.stringify({ error: 'unauthorized' }), { status: 401 }));
    await flushAsyncTasks();
    expect(unpaired.get()).toBe(false);
    expect(secondSignal?.aborted).toBe(false);
    expect(codeSearchStore.get().matches[0]?.path).toBe('web/src/api.ts');

    // 5. A current request returning 401 MUST flip unpaired and clear state
    scheduleWebCodeSearch('sess-1', 'current401', 0);
    await vi.waitFor(() => expect(unpaired.get()).toBe(true));
    expect(codeSearchStore.get().matches).toEqual([]);
  });

  it('resolves primary session for Changes/Terminal slots, deduplicates ephemeral companions, and keeps Quick File visible on desktop & iPhone', () => {
    const artifacts = new Map<string, Artifact>();

    // Primary Changes/Terminal slots with explicit sessionId B resolve to B, and unbound utility falls back to diffSessionId
    const changesB: WorkspaceSlot = { id: 'changes-b', kind: 'changes', sessionId: 'sess-b' };
    const terminalB: WorkspaceSlot = { id: 'term-b', kind: 'terminal', sessionId: 'sess-b' };
    const unboundChanges: WorkspaceSlot = { id: 'changes-unbound', kind: 'changes' };
    expect(resolvePrimarySlotSessionId(changesB, artifacts, 'sess-a')).toBe('sess-b');
    expect(resolvePrimarySlotSessionId(terminalB, artifacts, 'sess-a')).toBe('sess-b');
    expect(resolvePrimarySlotSessionId(unboundChanges, artifacts, 'sess-a')).toBe('sess-a');

    // Explicit thread slot sessionId ALWAYS wins over a mismatched artifactId (matching DeclarativeStage.resolveThreadArtifact)
    artifacts.set('thread:sess-b', {
      id: 'thread:sess-b',
      kind: 'thread',
      title: 'Session B',
      sessionId: 'sess-b',
      createdAt: 1,
      updatedAt: 1,
      revision: 1,
    });
    const mixedThreadSlot: WorkspaceSlot = {
      id: 'mixed',
      kind: 'thread',
      sessionId: 'sess-a',
      artifactId: 'thread:sess-b',
    };
    expect(resolvePrimarySlotSessionId(mixedThreadSlot, artifacts, 'sess-c')).toBe('sess-a');
    expect(
      resolvePrimarySlotSessionId({ id: 'shorthand-b', kind: 'thread', artifactId: 'thread:sess-b' }, artifacts, 'sess-c'),
    ).toBe('sess-b');

    // iPhone capacity-1 transient inspection of B's Changes while A is primary resolves displayed session to B
    const slotA: WorkspaceSlot = { id: 't-a', kind: 'thread', sessionId: 'sess-a' };
    const slotB: WorkspaceSlot = { id: 't-b', kind: 'thread', sessionId: 'sess-b', pinned: true };
    const phoneInspectingChangesB = solveStageSlots([slotA, changesB], 390, 760, 'split', changesB);
    expect(resolvePrimarySlotSessionId(phoneInspectingChangesB.visible[0], artifacts, 'sess-a')).toBe('sess-b');

    // Opening companion B while [A, pinned B] is active preserves B's real slot id AND pinned flag (zero duplicate IDs!)
    const hasKnown = (id: string) => id === 'sess-a' || id === 'sess-b' || id === 'sess-c' || id === 'sess-d';
    const promotedB = mergeEphemeralPrimarySlot([slotA, slotB], 'sess-b', hasKnown)!;
    expect(promotedB.map((s) => ({ id: s.id, sid: s.sessionId, pinned: s.pinned }))).toEqual([
      { id: 't-b', sid: 'sess-b', pinned: true },
      { id: 't-a', sid: 'sess-a', pinned: undefined },
    ]);

    // Shorthand artifact-referenced pinned thread [A, pinned {artifactId: "thread:sess-b"}] preserves slot id, pin,
    // companion A, AND attaches explicit sessionId so Displayed Thread, Code Search, and Changes/Terminal all route to B
    // even when B's artifact is not yet loaded!
    const shorthandPinnedB: WorkspaceSlot = { id: 'art-b', kind: 'thread', artifactId: 'thread:sess-b', pinned: true };
    const promotedShorthandB = mergeEphemeralPrimarySlot([slotA, shorthandPinnedB], 'sess-b', hasKnown)!;
    expect(promotedShorthandB).toEqual([{ ...shorthandPinnedB, sessionId: 'sess-b' }, slotA]);
    expect(resolvePrimarySlotSessionId(promotedShorthandB[0], new Map(), 'sess-a')).toBe('sess-b');

    // Opening Changes after promoting an external session C then promoting D never produces duplicate slot IDs
    const promotedC = mergeEphemeralPrimarySlot([slotA], 'sess-c', hasKnown)!;
    const withChanges = toggleStackSlot(
      promotedC,
      { id: 'changes', kind: 'changes', title: 'Changes', sessionId: 'sess-c' },
      promotedC[0],
      'split',
    ).slots;
    const promotedD = mergeEphemeralPrimarySlot(withChanges, 'sess-d', hasKnown)!;
    const ids = promotedD.map((s) => s.id);
    expect(new Set(ids).size).toBe(ids.length);
    expect(ephemeralSlotIdForSession('sess-c', new Set(['eph-sess-c']))).toBe('eph-sess-c-2');

    // Desktop capacity-2 with a pinned companion B: explicit Quick File stays visible beside primary A
    const qfSlot: WorkspaceSlot = {
      id: 'quick-file',
      kind: 'artifact',
      artifactId: '__quick_file__',
      title: 'index.html',
      sessionId: 'sess-a',
    };
    const stageSlots = insertQuickFileSlot([slotA, slotB], qfSlot);
    const desktopSolved = solveStageSlots(stageSlots, 980, 760, 'split');
    expect(desktopSolved.capacity).toBe(2);
    expect(desktopSolved.visible.map((s) => s.id)).toEqual(['t-a', 'quick-file']);
    expect(desktopSolved.parked.map((s) => s.id)).toEqual(['t-b']);

    // iPhone capacity-1 (390px): transient Quick File shows fullscreen and clears cleanly back to thread
    const phoneWithPreview = solveStageSlots(stageSlots, 390, 760, 'split', qfSlot);
    expect(phoneWithPreview.capacity).toBe(1);
    expect(phoneWithPreview.visible.map((s) => s.id)).toEqual(['quick-file']);
    const phoneBackToThread = solveStageSlots([slotA], 390, 760, 'split', undefined);
    expect(phoneBackToThread.visible.map((s) => s.id)).toEqual(['t-a']);

    // Source-view payload & line validation for search jumps (e.g. HTML files stay escaped source at exact line)
    const parsed = parseFilePreviewPayload(
      JSON.stringify({ path: 'public/index.html', startLine: 18, endLine: 18, viewSource: true }),
    );
    expect(parsed).toEqual({ path: 'public/index.html', startLine: 18, endLine: 18, viewSource: true });
    expect(validatePreviewLineNumber(18)).toBe(18);
    expect(validatePreviewLineNumber(0)).toBeUndefined();
    expect(validatePreviewLineNumber('18')).toBeUndefined();
  });
});
