// When Superspace notifies: only its own sessions, only about something new, and not
// about the session Oskar is looking at.

import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import type { SessionSummary } from '../shared/types.ts';
import { watcher } from '../web/src/state/notify.ts';

const shown: { title: string; body?: string }[] = [];
let visible = true;

beforeEach(() => {
  shown.length = 0;
  visible = true;
  (globalThis as any).Notification = class {
    static permission = 'granted';
    onclick?: () => void;
    constructor(title: string, opts: { body?: string }) {
      shown.push({ title, body: opts.body });
    }
    close() {}
  };
  (globalThis as any).document = { get visibilityState() { return visible ? 'visible' : 'hidden'; }, hasFocus: () => visible };
});
afterEach(() => {
  delete (globalThis as any).Notification;
  delete (globalThis as any).document;
});

const session = (id: string, status: SessionSummary['status'], extra: Partial<SessionSummary> = {}): SessionSummary => ({
  id,
  title: `Session ${id}`,
  status,
  cwd: '/x',
  project: { key: 'x', name: 'x', path: '/x' },
  lastActivity: 0,
  size: 0,
  ...extra,
});

describe('notifications', () => {
  it('notifies when another session needs Oskar or finishes, not for the first list', () => {
    const notify = watcher(() => {});
    notify([session('a', 'working'), session('b', 'working'), ], 'a');
    expect(shown).toEqual([]);
    notify([session('a', 'waiting', { waitingFor: 'permission prompt' }), session('b', 'waiting', { waitingFor: 'a question' })], 'a');
    // a is in front.
    expect(shown).toEqual([{ title: 'Session b', body: 'Needs you: a question' }]);
    // A new wait straight after another still notifies.
    notify([session('a', 'waiting', { waitingFor: 'permission prompt' }), session('b', 'waiting', { waitingFor: 'a plan to approve' })], 'a');
    expect(shown.at(-1)).toEqual({ title: 'Session b', body: 'Needs you: a plan to approve' });
    shown.length = 1;
    notify([session('a', 'waiting'), session('b', 'idle')], 'a');
    expect(shown).toHaveLength(1); // waiting → idle is not "finished"
  });

  it('survives a browser that can’t make notifications directly', () => {
    (globalThis as any).Notification = class {
      static permission = 'granted';
      constructor() {
        throw new TypeError('Illegal constructor');
      }
    };
    const notify = watcher(() => {});
    notify([session('a', 'working')], undefined);
    expect(() => notify([session('a', 'waiting')], undefined)).not.toThrow();
  });

  it('notifies about the session in front once the page is hidden; archived ones only when they need Oskar', () => {
    const notify = watcher(() => {});
    notify([session('a', 'working'), session('z', 'working', { archived: true })], 'a');
    visible = false;
    notify([session('a', 'idle'), session('z', 'idle', { archived: true })], 'a');
    expect(shown).toEqual([{ title: 'Session a', body: 'Finished' }]);
    notify([session('a', 'idle'), session('z', 'waiting', { archived: true })], 'a');
    expect(shown.at(-1)).toEqual({ title: 'Session z', body: 'Needs you: an answer' });
  });
});
