import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  codeSearchStore,
  normalizeCodeSearchQuery,
  resetWebCodeSearch,
  scheduleWebCodeSearch,
} from '../web/src/state/codeSearch.ts';
import { pair, unpaired } from '../web/src/state/key.ts';

describe('Web & iPhone Workspace Code Search state (M19)', () => {
  afterEach(() => {
    resetWebCodeSearch();
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  it('normalizes and bounds queries while stripping C0/C1/Bidi controls', () => {
    expect(normalizeCodeSearchQuery('  host\u009b31m\u202eSwitch\nGen  ')).toBe('host 31m Switch Gen');
    expect(normalizeCodeSearchQuery('x'.repeat(200)).length).toBe(120);
  });

  it('clears stale matches immediately on query change, aborts superseded fetches, and respects pairing invalidation', async () => {
    const store = new Map<string, string>();
    vi.stubGlobal('localStorage', {
      getItem: (k: string) => store.get(k) ?? null,
      setItem: (k: string, v: string) => store.set(k, v),
      removeItem: (k: string) => store.delete(k),
      clear: () => store.clear(),
    });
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

    // Start first query (pending)
    scheduleWebCodeSearch('sess-1', 'firstQuery', 0);
    expect(codeSearchStore.get().loading).toBe(true);
    expect(codeSearchStore.get().matches).toEqual([]);

    // Supersede immediately with second query -> first signal MUST be aborted!
    scheduleWebCodeSearch('sess-1', 'secondQuery', 0);
    expect(seenSignals[0]?.aborted).toBe(true);
    await vi.waitFor(() => {
      expect(codeSearchStore.get().loading).toBe(false);
    });
    expect(codeSearchStore.get().matches).toHaveLength(1);
    expect(codeSearchStore.get().truncated).toBe(true);

    // Late resolution of first response MUST NOT overwrite second query's results!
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
    await Promise.resolve();
    expect(codeSearchStore.get().matches[0]?.path).toBe('server/codeSearch.ts');

    // Short (<2 char) query clears matches immediately without fetching
    scheduleWebCodeSearch('sess-1', 'a', 0);
    expect(codeSearchStore.get().matches).toEqual([]);
    expect(codeSearchStore.get().loading).toBe(false);

    // Pairing invalidation / unpaired flips immediately reset search state
    scheduleWebCodeSearch('sess-1', 'secondQuery', 0);
    await vi.waitFor(() => expect(codeSearchStore.get().matches).toHaveLength(1));
    unpaired.set(true);
    expect(codeSearchStore.get().matches).toEqual([]);
    unpaired.set(false);
  });
});
