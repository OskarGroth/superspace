// Zero-content browser notification invariants (AGENTS.md hard limit):
// OS/browser notifications NEVER include session titles, prompts, repo names, waitingFor text,
// tool output, errors, or Goal objectives/reasons — only generic zero-content wording.

import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { GoalRecord, SessionSummary } from '../shared/types.ts';
import {
  buildZeroContentGoalNotification,
  buildZeroContentNotification,
  goalWatcher,
  watcher,
} from '../web/src/state/notify.ts';

const shown: { title: string; body?: string; tag?: string }[] = [];
let visible = true;

beforeEach(() => {
  shown.length = 0;
  visible = true;
  (globalThis as any).Notification = class {
    static permission = 'granted';
    onclick?: () => void;
    constructor(title: string, opts: { body?: string; tag?: string } = {}) {
      shown.push({ title, body: opts.body, tag: opts.tag });
    }
    close() {}
  };
  (globalThis as any).document = {
    get visibilityState() {
      return visible ? 'visible' : 'hidden';
    },
    hasFocus: () => visible,
  };
});
afterEach(() => {
  delete (globalThis as any).Notification;
  delete (globalThis as any).document;
});

const session = (id: string, status: SessionSummary['status'], extra: Partial<SessionSummary> = {}): SessionSummary => ({
  id,
  title: `SECRET_TITLE_${id}`,
  status,
  cwd: '/secret/workspace',
  project: { key: '/secret/workspace', name: 'SECRET_REPO', path: '/secret/workspace' },
  lastActivity: 0,
  size: 0,
  ...extra,
});

const makeGoal = (overrides: Partial<GoalRecord> = {}): GoalRecord => ({
  id: 'goal-1',
  sessionId: 'sess-1',
  spaceId: 'default',
  objective: 'SECRET_GOAL_OBJECTIVE_TOKEN',
  verification: 'SECRET_VERIFICATION',
  constraints: 'SECRET_CONSTRAINTS',
  checkCommand: 'npm run secret-check',
  status: 'active',
  maxTurns: 10,
  turnsUsed: 2,
  maxWallMs: 3_600_000,
  verifyRoundsUsed: 0,
  maxVerifyRounds: 2,
  stagnantTurns: 0,
  revision: 1,
  pauseReason: 'SECRET_PAUSE_REASON',
  summary: 'SECRET_GOAL_SUMMARY',
  createdBy: 'oskar',
  createdAt: 1000,
  updatedAt: 2000,
  audits: [],
  ...overrides,
});

describe('zero-content session notifications', () => {
  it('emits strictly zero-content alerts for new blockers, never leaks session titles/text, and skips first list & turn completions', () => {
    expect(buildZeroContentNotification(0)).toBeUndefined();
    expect(buildZeroContentNotification(1)).toEqual({
      title: 'Superspace',
      body: 'An agent needs your input',
      tag: 'superspace-needs-you',
    });

    const notify = watcher(() => {});
    notify([session('a', 'working'), session('b', 'working')], 'a');
    expect(shown).toEqual([]);

    notify(
      [
        session('a', 'waiting', { waitingFor: 'SECRET_PROMPT_A', pendingCount: 1, pendingVersion: 'a1' }),
        session('b', 'waiting', { waitingFor: 'SECRET_QUESTION_B', pendingCount: 1, pendingVersion: 'b1' }),
      ],
      'a',
    );
    // `a` is focused in front, `b` is not -> one coalesced zero-content alert with zero leaked text.
    expect(shown).toEqual([
      { title: 'Superspace', body: '2 agents need your input', tag: 'superspace-needs-you' },
    ]);
    expect(JSON.stringify(shown)).not.toContain('SECRET_');

    // A new consecutive wait on `b` still notifies with strictly zero-content copy.
    notify(
      [
        session('a', 'waiting', { waitingFor: 'SECRET_PROMPT_A', pendingCount: 1, pendingVersion: 'a1' }),
        session('b', 'waiting', { waitingFor: 'SECRET_PLAN_B', pendingCount: 1, pendingVersion: 'b2' }),
      ],
      'a',
    );
    expect(shown).toHaveLength(2);
    expect(shown.at(-1)).toEqual({
      title: 'Superspace',
      body: '2 agents need your input',
      tag: 'superspace-needs-you',
    });
    expect(JSON.stringify(shown)).not.toContain('SECRET_');

    // waiting -> idle does NOT notify.
    notify([session('a', 'waiting', { pendingCount: 1, pendingVersion: 'a1' }), session('b', 'idle')], 'a');
    expect(shown).toHaveLength(2);
  });

  it('survives a browser that cannot make notifications directly', () => {
    (globalThis as any).Notification = class {
      static permission = 'granted';
      constructor() {
        throw new TypeError('Illegal constructor');
      }
    };
    const notify = watcher(() => {});
    notify([session('a', 'working')], undefined);
    expect(() => notify([session('a', 'waiting', { pendingCount: 1 })], undefined)).not.toThrow();
  });

  it('notifies about the focused session once hidden; ignores ordinary idle completions; notifies archived sessions only with live pending approvals', () => {
    const notify = watcher(() => {});
    notify([session('a', 'working'), session('z', 'working', { archived: true })], 'a');
    visible = false;

    // Ordinary working -> idle completion never sends a push/browser alert.
    notify([session('a', 'idle'), session('z', 'idle', { archived: true })], 'a');
    expect(shown).toEqual([]);

    // Archived session without pendingCount is ignored, with live pending approval notifies zero-content.
    notify([session('a', 'idle'), session('z', 'waiting', { archived: true, waitingFor: 'SECRET_ARCHIVED' })], 'a');
    expect(shown).toEqual([]);

    notify(
      [session('a', 'idle'), session('z', 'waiting', { archived: true, pendingCount: 1, pendingVersion: 'z1', waitingFor: 'SECRET_ARCHIVED' })],
      'a',
    );
    expect(shown).toEqual([
      { title: 'Superspace', body: 'An agent needs your input', tag: 'superspace-needs-you' },
    ]);
    expect(JSON.stringify(shown)).not.toContain('SECRET_');
  });
});

describe('zero-content Goal notifications', () => {
  it('maps Goal statuses to strictly generic copy and never leaks objective, check output, or pause reason', () => {
    expect(buildZeroContentGoalNotification('active')).toBeUndefined();
    expect(buildZeroContentGoalNotification('verifying')).toBeUndefined();
    expect(buildZeroContentGoalNotification('paused')).toBeUndefined();
    expect(buildZeroContentGoalNotification('stopped')).toBeUndefined();
    expect(buildZeroContentGoalNotification('needs_human')).toEqual({
      title: 'Superspace',
      body: 'Goal needs your attention',
      tag: 'superspace-goal',
    });
    expect(buildZeroContentGoalNotification('exhausted')).toEqual({
      title: 'Superspace',
      body: 'Goal needs your attention',
      tag: 'superspace-goal',
    });
    expect(buildZeroContentGoalNotification('met')).toEqual({
      title: 'Superspace',
      body: 'Goal finished',
      tag: 'superspace-goal',
    });

    const openFlow = vi.fn();
    const watchGoals = goalWatcher(openFlow);

    // First hydration baseline does not fire.
    watchGoals({ 'sess-1': makeGoal({ status: 'active', revision: 1 }) }, 'other-sess');
    expect(shown).toEqual([]);

    // Transition to needs_human while focused on another session fires zero-content Goal attention alert.
    watchGoals({ 'sess-1': makeGoal({ status: 'needs_human', revision: 2 }) }, 'other-sess');
    expect(shown).toEqual([
      { title: 'Superspace', body: 'Goal needs your attention', tag: 'superspace-goal' },
    ]);
    expect(JSON.stringify(shown)).not.toContain('SECRET_');

    // Identical revision does not re-fire.
    watchGoals({ 'sess-1': makeGoal({ status: 'needs_human', revision: 2 }) }, 'other-sess');
    expect(shown).toHaveLength(1);

    // Transition to met while focused on the Goal's own session is suppressed.
    watchGoals({ 'sess-1': makeGoal({ status: 'met', revision: 3 }) }, 'sess-1');
    expect(shown).toHaveLength(1);

    // Transition to met while hidden fires zero-content Goal finished alert.
    visible = false;
    watchGoals({ 'sess-1': makeGoal({ status: 'met', revision: 4 }) }, 'sess-1');
    expect(shown).toHaveLength(2);
    expect(shown.at(-1)).toEqual({
      title: 'Superspace',
      body: 'Goal finished',
      tag: 'superspace-goal',
    });
    expect(JSON.stringify(shown)).not.toContain('SECRET_');
  });
});
