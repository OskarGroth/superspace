// One open conversation: the transcript entries the host streams (a snapshot on every
// connect, then appends), pages loaded on demand, and the live state of a session
// Superspace drives.

import type { ConversationEvent, Entry, LiveState, Page } from '../../../shared/types.ts';
import { openStream } from '../stream.ts';
import { Store } from './store.ts';

export interface ConversationState {
  entries: Entry[];
  cursor?: string;
  /** Bumped on every snapshot, so the list starts again at the end. */
  generation: number;
  loaded: boolean;
  missing: boolean;
  /** Loading earlier entries failed; reaching the top again retries. */
  earlierFailed: boolean;
  live: LiveState | null;
  /** The stream is up; while it isn't, it keeps reconnecting. */
  connected: boolean;
}

const MAX_CACHED_CONVERSATIONS = 24;
const WARM_CLOSE_MS = 20_000;

export class Conversation {
  readonly store = new Store<ConversationState>({ entries: [], generation: 0, loaded: false, missing: false, earlierFailed: false, live: null, connected: true });
  private streamId?: string;
  private loadingEarlier = false;
  private sessionId: string;
  private refs = 0;
  private stopStream?: () => void;
  private closeTimer?: ReturnType<typeof setTimeout>;

  constructor(sessionId: string) {
    this.sessionId = sessionId;
  }

  /**
   * Acquires a live subscription on this conversation. Multiple mounts share one stream,
   * and releasing keeps the stream warm briefly so switching back between chats is instant
   * with zero blank flash or reconnect churn.
   */
  open(): () => void {
    this.refs++;
    if (this.closeTimer !== undefined) {
      clearTimeout(this.closeTimer);
      this.closeTimer = undefined;
    }
    if (!this.stopStream) {
      this.stopStream = openStream(
        `/api/sessions/${encodeURIComponent(this.sessionId)}/stream`,
        {
          hello: (data: { streamId: string }) => {
            this.streamId = data.streamId;
          },
          conversation: (ev: ConversationEvent) => this.apply(ev),
        },
        (connected) => this.store.update((s) => (s.connected === connected ? s : { ...s, connected })),
      );
    }
    let released = false;
    return () => {
      if (released) return;
      released = true;
      this.refs = Math.max(0, this.refs - 1);
      if (this.refs === 0 && this.stopStream && this.closeTimer === undefined) {
        this.closeTimer = setTimeout(() => {
          this.closeTimer = undefined;
          if (this.refs === 0 && this.stopStream) {
            this.stopStream();
            this.stopStream = undefined;
            this.streamId = undefined;
          }
        }, WARM_CLOSE_MS);
      }
    };
  }

  /** Immediately tears down any background stream (used when evicted from LRU cache). */
  dispose(): void {
    if (this.closeTimer !== undefined) {
      clearTimeout(this.closeTimer);
      this.closeTimer = undefined;
    }
    if (this.refs === 0 && this.stopStream) {
      this.stopStream();
      this.stopStream = undefined;
      this.streamId = undefined;
    }
  }

  private apply(ev: ConversationEvent): void {
    this.store.update((s) => {
      if (ev.type === 'live') return { ...s, live: ev.live };
      if (ev.type === 'reset') {
        // Avoid destroying & remounting VirtualList on warm/reconnect snapshots when entries match.
        const prev = s.entries;
        const next = ev.entries;
        let sameTail =
          s.loaded &&
          prev.length === next.length &&
          (prev.length === 0 || (prev[0]!.id === next[0]!.id && prev[prev.length - 1]!.id === next[next.length - 1]!.id));
        if (sameTail) {
          for (let i = 0; i < prev.length; i++) {
            const a = prev[i]!;
            const b = next[i]!;
            if (a.id !== b.id || (a.kind === 'tool-use' && b.kind === 'tool-use' && (a.mcpServer !== b.mcpServer || a.hostTool !== b.hostTool))) {
              sameTail = false;
              break;
            }
          }
        }
        if (sameTail && s.cursor === ev.cursor && !s.missing) {
          return s.earlierFailed ? { ...s, earlierFailed: false } : s;
        }
        // Only bump generation on initial load or when existing tail was rewound/replaced.
        const isPureAppend =
          s.loaded &&
          prev.length > 0 &&
          next.length >= prev.length &&
          next[0]!.id === prev[0]!.id &&
          next[prev.length - 1]!.id === prev[prev.length - 1]!.id;
        return {
          ...s,
          entries: next,
          cursor: ev.cursor,
          generation: isPureAppend ? s.generation : s.generation + 1,
          loaded: true,
          missing: false,
          earlierFailed: false,
        };
      }
      if (ev.type === 'append') {
        const seen = new Set(s.entries.map((x) => x.id));
        const fresh = ev.entries.filter((x) => !seen.has(x.id));
        return fresh.length ? { ...s, entries: [...s.entries, ...fresh], loaded: true } : { ...s, loaded: true };
      }
      return { ...s, loaded: true, missing: true };
    });
  }

  /**
   * Loads the page before the earliest entry. A page of transcript records can hold no
   * visible entries at all (only internal records), which changes nothing on screen; keep
   * going until something visible arrives or the conversation's start is reached.
   */
  async loadEarlier(): Promise<void> {
    if (this.loadingEarlier || !this.streamId) return;
    this.loadingEarlier = true;
    const { generation } = this.store.get();
    try {
      for (let pages = 0; pages < 20; pages++) {
        const { cursor } = this.store.get();
        if (!cursor || this.store.get().generation !== generation) return;
        const url = `/api/sessions/${encodeURIComponent(this.sessionId)}/earlier?stream=${this.streamId}&cursor=${encodeURIComponent(cursor)}`;
        const res = await fetch(url);
        if (!res.ok) throw new Error(String(res.status));
        const page: Page = await res.json();
        let added = 0;
        this.store.update((s) => {
          if (s.generation !== generation) return s;
          const seen = new Set(s.entries.map((x) => x.id));
          const fresh = page.entries.filter((x) => !seen.has(x.id));
          added = fresh.length;
          return { ...s, entries: [...fresh, ...s.entries], cursor: page.cursor, earlierFailed: false };
        });
        if (added > 0) return;
      }
    } catch {
      this.store.update((s) => (s.generation === generation ? { ...s, earlierFailed: true } : s));
    } finally {
      this.loadingEarlier = false;
    }
  }
}

const conversationCache = new Map<string, Conversation>();

/** Returns a cached Conversation store (bounded LRU) so switching between chats renders instantaneously. */
export function getConversation(sessionId: string): Conversation {
  const existing = conversationCache.get(sessionId);
  if (existing) {
    // Refresh LRU recency order.
    conversationCache.delete(sessionId);
    conversationCache.set(sessionId, existing);
    return existing;
  }
  const conv = new Conversation(sessionId);
  conversationCache.set(sessionId, conv);
  if (conversationCache.size > MAX_CACHED_CONVERSATIONS) {
    const oldestKey = conversationCache.keys().next().value;
    if (oldestKey !== undefined && oldestKey !== sessionId) {
      const oldest = conversationCache.get(oldestKey);
      conversationCache.delete(oldestKey);
      oldest?.dispose();
    }
  }
  return conv;
}
