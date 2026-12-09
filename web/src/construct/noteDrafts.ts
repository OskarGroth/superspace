// Per-artifact Markdown note draft & save-generation manager.
// Lives outside component instances so unsaved/failed drafts survive inspector switches and
// remounts, while monotonic per-artifact generations prevent late-settling older save requests
// from deleting or overwriting newer drafts or errors.

import { Store } from '../state/store.ts';

export interface NoteDraft {
  draft: string;
  saving: boolean;
  error?: string;
  gen: number;
}

export class NoteDraftManager {
  readonly store = new Store<Record<string, NoteDraft>>({});
  private gens = new Map<string, number>();

  private nextGen(artifactId: string): number {
    const g = (this.gens.get(artifactId) ?? 0) + 1;
    this.gens.set(artifactId, g);
    return g;
  }

  get(artifactId: string): NoteDraft | undefined {
    return this.store.get()[artifactId];
  }

  /** Opens or updates an active draft, invalidating any earlier in-flight save settlement. */
  edit(artifactId: string, draft: string): void {
    const gen = this.nextGen(artifactId);
    this.store.update((cur) => ({
      ...cur,
      [artifactId]: { draft, saving: false, error: undefined, gen },
    }));
  }

  /** Cancels editing and discards the draft, invalidating any in-flight save settlement. */
  cancel(artifactId: string): void {
    this.nextGen(artifactId);
    this.store.update((cur) => {
      if (!(artifactId in cur)) return cur;
      const next = { ...cur };
      delete next[artifactId];
      return next;
    });
  }

  /**
   * Saves `draft` for `artifactId` with generation tracking.
   * Returns `'saved'` on success, `'noop'` if unchanged or already saving the exact same draft,
   * `'superseded'` if a newer edit/save replaced this request before it settled,
   * or `'error'` if this request was still current when it rejected.
   */
  async save(
    artifactId: string,
    draft: string,
    savedContent: string,
    persist: (content: string) => Promise<void>,
  ): Promise<'saved' | 'noop' | 'superseded' | 'error'> {
    const existing = this.store.get()[artifactId];
    if (existing?.saving && existing.draft === draft) return 'noop';
    if (draft === savedContent) {
      this.cancel(artifactId);
      return 'noop';
    }

    const gen = this.nextGen(artifactId);
    this.store.update((cur) => ({
      ...cur,
      [artifactId]: { draft, saving: true, error: undefined, gen },
    }));

    try {
      await persist(draft);
      const latest = this.store.get()[artifactId];
      if (!latest || latest.gen !== gen) return 'superseded';
      this.store.update((cur) => {
        if (cur[artifactId]?.gen !== gen) return cur;
        const next = { ...cur };
        delete next[artifactId];
        return next;
      });
      return 'saved';
    } catch (err) {
      const msg = (err as Error)?.message || 'Could not save note';
      const latest = this.store.get()[artifactId];
      if (!latest || latest.gen !== gen) return 'superseded';
      this.store.update((cur) => {
        if (cur[artifactId]?.gen !== gen) return cur;
        return {
          ...cur,
          [artifactId]: { draft: cur[artifactId]!.draft, saving: false, error: msg, gen },
        };
      });
      return 'error';
    }
  }
}

export const noteDrafts = new NoteDraftManager();
