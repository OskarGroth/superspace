// Plain TypeScript state store for host-owned inline cross-model @mentions per parent session.
// Subscribes to global SSE `mentions_updated` events and reconnect snapshots without coupling to Solid.
// Uses monotonic state merging, fetch-vs-mutation generation tracking, and rollback-safe dismissal
// tombstones so delayed POST/GET responses can never regress, drop, or resurrect mention cards.

import type { InlineMentionRecord, InlineMentionStatus } from '../../../shared/types.ts';
import {
  fetchSessionMentionsApi,
  postDismissMentionApi,
  postForwardMentionApi,
  postSessionMentionsApi,
} from '../api.ts';
import { mentionsUpdates } from './sessions.ts';
import { Store } from './store.ts';

export interface SessionMentionsState {
  mentions: InlineMentionRecord[];
  loaded: boolean;
  error?: string;
}

const MAX_CACHED_SESSIONS = 32;
const MAX_TOMBSTONES = 256;

function statusRank(status: InlineMentionStatus): number {
  if (status === 'dismissed') return 2;
  if (status === 'completed' || status === 'failed') return 1;
  return 0;
}

/** Monotonically merges `incoming` onto `existing` so delayed responses never regress state. */
export function mergeMentionMonotonic(
  existing: InlineMentionRecord | undefined,
  incoming: InlineMentionRecord,
): InlineMentionRecord {
  if (!existing) return incoming;
  const prevRank = statusRank(existing.status);
  const nextRank = statusRank(incoming.status);
  if (nextRank < prevRank) {
    return existing;
  }
  if (nextRank === prevRank && incoming.updatedAt < existing.updatedAt) {
    return existing;
  }
  // Preserve monotonic `forwardedAt` once confirmed.
  if (existing.forwardedAt && !incoming.forwardedAt) {
    return { ...incoming, forwardedAt: existing.forwardedAt };
  }
  return incoming;
}

function sortMentions(list: InlineMentionRecord[]): InlineMentionRecord[] {
  return list.sort((a, b) =>
    a.createdAt !== b.createdAt ? a.createdAt - b.createdAt : a.id.localeCompare(b.id),
  );
}

export class SessionMentionsStore {
  readonly sessionId: string;
  readonly store = new Store<SessionMentionsState>({ mentions: [], loaded: false });
  private refs = 0;
  private unsubUpdates?: () => void;
  private fetchGen = 0;
  /** Monotonic counter incremented on every local mutation (`submit`, `forward`, `dismiss`). */
  private mutationGen = 0;
  /** Tracks which `mutationGen` last locally wrote each mention id (so an older GET never drops a newer local create). */
  private localWriteGen = new Map<string, number>();
  private controller?: AbortController;
  /** Local & remote dismissal tombstones preventing delayed POST/GET responses from resurrecting dismissed cards. */
  private dismissedIds = new Set<string>();

  constructor(sessionId: string) {
    this.sessionId = sessionId;
  }

  private rememberDismissed(id: string): void {
    this.dismissedIds.add(id);
    if (this.dismissedIds.size > MAX_TOMBSTONES) {
      const oldest = this.dismissedIds.values().next().value;
      if (oldest) this.dismissedIds.delete(oldest);
    }
  }

  /** Opens live sync for this session; returns a cleanup callback for `onSettled` / `createEffect`. */
  open(): () => void {
    this.refs++;
    if (this.refs === 1) {
      this.unsubUpdates = mentionsUpdates.subscribe(() => {
        const ev = mentionsUpdates.get();
        if (!ev.sessionId || ev.sessionId === this.sessionId) {
          void this.refresh();
        }
      });
    }
    void this.refresh();
    let closed = false;
    return () => {
      if (closed) return;
      closed = true;
      this.refs = Math.max(0, this.refs - 1);
      if (this.refs === 0) {
        this.unsubUpdates?.();
        this.unsubUpdates = undefined;
        this.controller?.abort();
        this.controller = undefined;
      }
    };
  }

  async refresh(): Promise<void> {
    const gen = ++this.fetchGen;
    const startMutGen = this.mutationGen;
    this.controller?.abort();
    const ctrl = new AbortController();
    this.controller = ctrl;
    try {
      const { mentions } = await fetchSessionMentionsApi(this.sessionId, {
        includeDismissed: false,
        signal: ctrl.signal,
      });
      if (gen !== this.fetchGen) return;
      const incomingIds = new Set(mentions.map((m) => m.id));
      this.store.update((cur) => {
        const prevById = new Map(cur.mentions.map((m) => [m.id, m]));
        const nextById = new Map<string, InlineMentionRecord>();

        for (const rec of mentions) {
          if (rec.status === 'dismissed' || this.dismissedIds.has(rec.id)) continue;
          nextById.set(rec.id, mergeMentionMonotonic(prevById.get(rec.id), rec));
        }

        // P2-5: Preserve any mentions written by a local mutation AFTER this GET started,
        // and tombstone previously-visible mentions omitted by an authoritative clean GET (remote dismissal).
        for (const [id, prev] of prevById) {
          if (incomingIds.has(id) || this.dismissedIds.has(id)) continue;
          const wroteAt = this.localWriteGen.get(id) ?? 0;
          if (wroteAt > startMutGen) {
            nextById.set(id, prev);
          } else {
            this.rememberDismissed(id);
          }
        }

        return { mentions: sortMentions([...nextById.values()]), loaded: true };
      });
    } catch (err) {
      if (gen !== this.fetchGen) return;
      if ((err as Error)?.name === 'AbortError') return;
      // Preserve last valid mentions snapshot if hydration fails.
      this.store.update((cur) => ({
        ...cur,
        error: (err as Error)?.message || 'Could not load mentions',
      }));
    }
  }

  private upsert(records: InlineMentionRecord[], mutGen: number): void {
    if (!records.length) return;
    this.store.update((cur) => {
      const byId = new Map(cur.mentions.map((m) => [m.id, m]));
      for (const rec of records) {
        if (rec.status === 'dismissed' || this.dismissedIds.has(rec.id)) {
          this.rememberDismissed(rec.id);
          byId.delete(rec.id);
          continue;
        }
        this.localWriteGen.set(rec.id, mutGen);
        byId.set(rec.id, mergeMentionMonotonic(byId.get(rec.id), rec));
      }
      return { mentions: sortMentions([...byId.values()]), loaded: true };
    });
  }

  async submit(
    text: string,
    opts?: { profile?: string; clientId?: string; fresh?: boolean },
  ): Promise<InlineMentionRecord[]> {
    const clientId = opts?.clientId ?? crypto.randomUUID();
    const res = await postSessionMentionsApi(this.sessionId, {
      text,
      clientId,
      ...(opts?.profile ? { profile: opts.profile } : {}),
      ...(opts?.fresh ? { fresh: true } : {}),
    });
    const mutGen = ++this.mutationGen;
    this.upsert(res.mentions, mutGen);
    return res.mentions;
  }

  async forward(
    mentionId: string,
    opts?: { allowResume?: boolean; clientId?: string },
  ): Promise<{ mention: InlineMentionRecord; delivered: boolean }> {
    const res = await postForwardMentionApi(this.sessionId, mentionId, opts);
    const mutGen = ++this.mutationGen;
    this.upsert([res.mention], mutGen);
    return res;
  }

  async dismiss(mentionId: string): Promise<InlineMentionRecord> {
    const hadTombstone = this.dismissedIds.has(mentionId);
    const snapshotBefore = this.store.get().mentions.find((m) => m.id === mentionId);
    this.rememberDismissed(mentionId);
    try {
      const res = await postDismissMentionApi(this.sessionId, mentionId);
      const mutGen = ++this.mutationGen;
      this.upsert([res.mention], mutGen);
      return res.mention;
    } catch (err) {
      // P2-6: Roll back optimistic tombstone AND restore snapshotted card if an overlapping refresh()
      // hid it while dismiss was in flight, then re-sync in the background!
      if (!hadTombstone) {
        this.dismissedIds.delete(mentionId);
      }
      if (snapshotBefore) {
        const mutGen = ++this.mutationGen;
        this.upsert([snapshotBefore], mutGen);
      }
      void this.refresh();
      throw err;
    }
  }
}

const cache = new Map<string, SessionMentionsStore>();

/** Returns the cached `SessionMentionsStore` for a parent session (LRU-bounded). */
export function mentionsFor(sessionId: string): SessionMentionsStore {
  let entry = cache.get(sessionId);
  if (entry) {
    cache.delete(sessionId);
    cache.set(sessionId, entry);
    return entry;
  }
  entry = new SessionMentionsStore(sessionId);
  cache.set(sessionId, entry);
  if (cache.size > MAX_CACHED_SESSIONS) {
    const oldest = cache.keys().next().value;
    if (oldest) cache.delete(oldest);
  }
  return entry;
}
