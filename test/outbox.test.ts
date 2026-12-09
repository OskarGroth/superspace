// Messages waiting to send are sent from every page of the app, not only the open thread:
// a message typed in one thread keeps going while Oskar looks at another.

import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { requestIds } from '../web/src/api.ts';

/** localStorage as the browser has it: items are the object's own keys. */
class MemoryStorage {
  getItem(k: string) {
    return Object.hasOwn(this, k) ? (this as any)[k] : null;
  }
  setItem(k: string, v: string) {
    (this as any)[k] = String(v);
  }
  removeItem(k: string) {
    delete (this as any)[k];
  }
}

let sent: { url: string; body: any }[] = [];
let reply: (url: string) => number = () => 200;
const g = globalThis as any;

beforeEach(() => {
  sent = [];
  reply = () => 200;
  g.localStorage = new MemoryStorage();
  g.addEventListener = () => {};
  g.removeEventListener = () => {};
  g.document = { addEventListener() {}, removeEventListener() {} };
  g.fetch = async (url: string, init: any) => {
    sent.push({ url, body: JSON.parse(init.body) });
    const status = reply(url);
    return { ok: status < 300, status, json: async () => (status < 300 ? { ok: true } : { error: 'Refused' }) };
  };
});
afterEach(() => {
  for (const k of ['localStorage', 'addEventListener', 'removeEventListener', 'document', 'fetch']) delete g[k];
});

const settle = () => new Promise((r) => setTimeout(r, 10));

describe('the outbox', () => {
  it('sends what any thread left waiting, as soon as the page is open', async () => {
    const { startOutboxes, outboxFor } = await import('../web/src/state/outbox.ts');
    // Queued earlier in thread B (say, before a reload), with thread A on screen now.
    localStorage.setItem('superspace:outbox:b', JSON.stringify([{ clientId: 'cid-b-0001', text: 'for B', at: 1 }]));
    reply = (url) => (url.includes('/b/') ? 503 : 200);
    const stop = startOutboxes();
    await settle();
    // The host was busy: kept, and tried again later.
    expect(sent.map((s) => s.body.text)).toEqual(['for B']);
    expect(outboxFor('b').store.get()).toHaveLength(1);
    reply = () => 200;
    outboxFor('a').send('for A');
    await settle();
    // A goes at once; B waits for the next round.
    expect(sent.map((s) => s.body.text)).toEqual(['for B', 'for A']);
    stop();
    const again = startOutboxes();
    await settle();
    expect(sent.at(-1)).toMatchObject({ url: '/api/sessions/b/messages', body: { text: 'for B', clientId: 'cid-b-0001' } });
    expect(outboxFor('b').store.get()).toEqual([]);
    expect(localStorage.getItem('superspace:outbox:b')).toBeNull();
    again();
  });
});

describe('the outbox, unpaired or with a session gone', () => {
  it('waits for pairing instead of failing, and lets go only of what a session gone from the list can’t take', async () => {
    const { startOutboxes, outboxFor } = await import('../web/src/state/outbox.ts');
    const { unpaired } = await import('../web/src/state/key.ts');
    const { sessions } = await import('../web/src/state/sessions.ts');
    // "unknown" is still in the list (say the host couldn't load it): its message stays, to retry or discard.
    sessions.set({ connected: true, snapshotSeq: 1, sessions: [{ id: 'unknown' } as any, { id: 'p' } as any] });
    localStorage.setItem('superspace:outbox:p', JSON.stringify([{ clientId: 'cid-p-0001', text: 'after pairing', at: 1 }]));
    localStorage.setItem('superspace:outbox:gone', JSON.stringify([{ clientId: 'cid-g-0001', text: 'too late', at: 1 }, { clientId: 'cid-g-0002', text: 'also late', at: 2 }]));
    localStorage.setItem('superspace:outbox:unknown', JSON.stringify([{ clientId: 'cid-u-0001', text: 'keep me', at: 1 }]));
    unpaired.set(true);
    const stop = startOutboxes();
    await settle();
    expect(sent).toEqual([]);
    // A browser that turns out not to be paired keeps the message as it was, not failed.
    reply = (url) => (url.includes('/p/') ? 401 : 404);
    unpaired.set(false);
    await settle();
    expect(outboxFor('p').store.get()).toEqual([{ clientId: 'cid-p-0001', text: 'after pairing', at: 1 }]);
    expect(unpaired.get()).toBe(true);
    expect(localStorage.getItem('superspace:outbox:gone')).toBeNull();
    expect(outboxFor('unknown').store.get()).toEqual([{ clientId: 'cid-u-0001', text: 'keep me', at: 1, error: 'Superspace doesn’t know this session right now' }]);
    // Paired now: it goes.
    reply = () => 200;
    unpaired.set(false);
    await settle();
    expect(sent.at(-1)?.body).toMatchObject({ text: 'after pairing', clientId: 'cid-p-0001' });
    expect(outboxFor('p').store.get()).toEqual([]);
    stop();
  });
});

describe('request ids', () => {
  it('are the same for the same request, even after another one, and new for a different one', () => {
    const idFor = requestIds();
    const a = idFor({ cwd: '/x', prompt: 'hi' });
    expect(idFor({ cwd: '/x', prompt: 'hi' })).toBe(a);
    const b = idFor({ cwd: '/x', prompt: 'hi there' });
    expect(b).not.toBe(a);
    // Continue in A, then in B, then A again: still A's id, so A isn't copied twice.
    expect(idFor({ cwd: '/x', prompt: 'hi' })).toBe(a);
  });
});
