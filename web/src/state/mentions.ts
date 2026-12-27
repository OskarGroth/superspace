// Plain TypeScript state store for host-owned inline cross-model @mentions per parent session.
// Subscribes to global SSE `mentions_updated` events and reconnect snapshots without coupling to Solid.
// Uses monotonic state merging & dismissal tombstones so delayed POST/GET responses can never regress
// a completed, failed, forwarded, or dismissed mention card.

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
  private controller?: AbortController;
  /** Local tombstones preventing an overlapping GET/POST from resurrecting a dismissed card. */
  private dismissedIds = new Set<string>();

  constructor(sessionId: string) {
    this.sessionId = sessionId;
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
    this.controller?.abort();
    const ctrl = new AbortController();
    this.controller = ctrl;
    try {
      const { mentions } = await fetchSessionMentionsApi(this.sessionId, {
        includeDismissed: false,
        signal: ctrl.signal,
      });
      if (gen !== this.fetchGen) return;
      this.store.update((cur) => {
        const prevById = new Map(cur.mentions.map((m) => [m.id, m]));
        const next: InlineMentionRecord[] = [];
        for (const rec of mentions) {
          if (rec.status === 'dismissed' || this.dismissedIds.has(rec.id)) continue;
          next.push(mergeMentionMonotonic(prevById.get(rec.id), rec));
        }
        return { mentions: sortMentions(next), loaded: true };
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

  private upsert(records: InlineMentionRecord[]): void {
    if (!records.length) return;
    this.store.update((cur) => {
      const byId = new Map(cur.mentions.map((m) => [m.id, m]));
      for (const rec of records) {
        if (rec.status === 'dismissed' || this.dismissedIds.has(rec.id)) {
          this.dismissedIds.add(rec.id);
          byId.delete(rec.id);
          continue;
        }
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
    this.upsert(res.mentions);
    return res.mentions;
  }

  async forward(
    mentionId: string,
    opts?: { allowResume?: boolean; clientId?: string },
  ): Promise<{ mention: InlineMentionRecord; delivered: boolean }> {
    const res = await postForwardMentionApi(this.sessionId, mentionId, opts);
    this.upsert([res.mention]);
    return res;
  }

  async dismiss(mentionId: string): Promise<InlineMentionRecord> {
    this.dismissedIds.add(mentionId);
    const res = await postDismissMentionApi(this.sessionId, mentionId);
    this.upsert([res.mention]);
    return res.mention;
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
