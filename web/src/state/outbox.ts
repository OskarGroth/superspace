// Messages typed on a flaky connection are kept here (in this browser) until the host
// confirms them. Each has a client id, so resending after a dropped reply is safe: the
// host sends a given id to Claude only once. Every session's outbox keeps sending while the
// page is open, whichever thread is on screen (startOutboxes).

import type { Attachment } from '../../../shared/types.ts';
import { postHeaders, sessionPath } from '../api.ts';
import { unpaired } from './key.ts';
import { sessions } from './sessions.ts';
import { Store } from './store.ts';

export interface OutboxItem {
  clientId: string;
  text: string;
  attachments?: Attachment[];
  at: number;
  /** Set when the host refused it; such messages wait for Retry or Discard. */
  error?: string;
}

const PREFIX = 'superspace:outbox:';
const key = (sessionId: string) => PREFIX + sessionId;

/** The stored outbox, or undefined if storage can't be read. */
function load(sessionId: string): OutboxItem[] | undefined {
  try {
    return JSON.parse(localStorage.getItem(key(sessionId)) ?? '[]');
  } catch {
    return undefined;
  }
}

/** False if storage can't be written. */
function save(sessionId: string, items: OutboxItem[]): boolean {
  try {
    if (items.length) localStorage.setItem(key(sessionId), JSON.stringify(items));
    else localStorage.removeItem(key(sessionId));
    return true;
  } catch {
    return false;
  }
}

type Outcome = 'sent' | 'later' | 'gone' | { error: string };

/** A send that hangs (a phone dropping off the network mid-request) is given up on and tried again. */
const SEND_TIMEOUT_MS = 45_000;

async function deliver(sessionId: string, item: OutboxItem): Promise<Outcome> {
  let res: Response;
  try {
    res = await fetch(sessionPath(sessionId, 'messages'), {
      method: 'POST',
      headers: postHeaders(),
      body: JSON.stringify({ text: item.text, clientId: item.clientId, attachments: item.attachments }),
      signal: AbortSignal.timeout(SEND_TIMEOUT_MS),
    });
  } catch {
    return 'later'; // Offline, the connection dropped, or no answer in time.
  }
  if (res.ok) return 'sent';
  // Not paired (yet): kept as it is, and sent once this browser is.
  if (res.status === 401) {
    unpaired.set(true);
    return 'later';
  }
  // Not a session the host drives (now): gone, if the session list agrees, otherwise shown.
  if (res.status === 404) {
    const list = sessions.get().sessions;
    if (list && !list.some((s) => s.id === sessionId)) return 'gone';
    return { error: 'Superspace doesn’t know this session right now' };
  }
  // 5xx: host busy or the message didn't land yet. A 4xx is a refusal (for example the
  // original of a copy is still running): show it, and never send it later unattended.
  if (res.status >= 500) return 'later';
  const data = await res.json().catch(() => ({}));
  return { error: data?.error ?? `Not sent (${res.status})` };
}

export class Outbox {
  readonly store: Store<OutboxItem[]>;
  private sessionId: string;
  private flushing = false;
  // Without working storage the outbox still works for this page's lifetime.
  private memoryOnly = false;

  constructor(sessionId: string) {
    this.sessionId = sessionId;
    this.store = new Store(load(sessionId) ?? []);
  }

  /** Another tab changed this session's outbox. */
  reload(): void {
    if (!this.memoryOnly) this.store.set(load(this.sessionId) ?? this.store.get());
  }

  /** Large attachments may not fit in storage; the outbox then keeps this page's copy only. */
  send(text: string, attachments: Attachment[] = []): void {
    this.update((all) => [...all, { clientId: crypto.randomUUID(), text, attachments: attachments.length ? attachments : undefined, at: Date.now() }]);
    void this.flush();
  }

  retry(clientId: string): void {
    this.update((all) => all.map((i) => (i.clientId === clientId ? { ...i, error: undefined } : i)));
    void this.flush();
  }

  discard(clientId: string): void {
    this.update((all) => all.filter((i) => i.clientId !== clientId));
  }

  private current(): OutboxItem[] {
    return this.memoryOnly ? this.store.get() : (load(this.sessionId) ?? this.store.get());
  }

  private update(fn: (items: OutboxItem[]) => OutboxItem[]): void {
    // Start from storage, not this tab's copy: another tab may have queued or sent meanwhile.
    const next = fn(this.current());
    if (!save(this.sessionId, next)) this.memoryOnly = true;
    this.store.set(next);
  }

  /** Sends waiting messages in order; stops at the first that can't go yet, so order holds. */
  async flush(): Promise<void> {
    if (this.flushing) return;
    this.flushing = true;
    try {
      for (;;) {
        const next = this.current()[0];
        if (!next || next.error) return;
        const outcome = await deliver(this.sessionId, next);
        if (outcome === 'later') return;
        // Gone from the list too: no thread is left to show it in, so it's let go.
        if (outcome === 'gone') {
          this.update((all) => all.filter((i) => i.clientId !== next.clientId));
          continue;
        }
        if (outcome === 'sent') this.update((all) => all.filter((i) => i.clientId !== next.clientId));
        else this.update((all) => all.map((i) => (i.clientId === next.clientId ? { ...i, error: outcome.error } : i)));
      }
    } finally {
      this.flushing = false;
    }
  }
}

const outboxes = new Map<string, Outbox>();

/** The one outbox for a session on this page. */
export function outboxFor(sessionId: string): Outbox {
  let o = outboxes.get(sessionId);
  if (!o) outboxes.set(sessionId, (o = new Outbox(sessionId)));
  return o;
}

/** Every session with messages waiting in this browser's storage. */
function waitingSessions(): string[] {
  try {
    return Object.keys(localStorage)
      .filter((k) => k.startsWith(PREFIX))
      .map((k) => k.slice(PREFIX.length));
  } catch {
    return [];
  }
}

function flushAll(): void {
  if (unpaired.get()) return;
  for (const id of waitingSessions()) outboxFor(id);
  for (const o of outboxes.values()) void o.flush();
}

/**
 * Keeps every outbox sending while the page is open: now, every few seconds, when the
 * connection comes back and when the page is looked at again. Returns the function that stops it.
 */
export function startOutboxes(): () => void {
  flushAll();
  const timer = setInterval(flushAll, 5000);
  const fromOtherTab = (e: StorageEvent) => {
    if (e.key?.startsWith(PREFIX)) outboxFor(e.key.slice(PREFIX.length)).reload();
  };
  addEventListener('storage', fromOtherTab);
  addEventListener('online', flushAll);
  document.addEventListener('visibilitychange', flushAll);
  // Pairing this browser sends what waited for it.
  const stopPairing = unpaired.subscribe(() => !unpaired.get() && flushAll());
  return () => {
    clearInterval(timer);
    stopPairing();
    removeEventListener('storage', fromOtherTab);
    removeEventListener('online', flushAll);
    document.removeEventListener('visibilitychange', flushAll);
  };
}
