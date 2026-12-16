// Zero-content browser notification invariants (AGENTS.md hard limit):
// OS/browser notifications NEVER include session titles, prompts, repo names, waitingFor text,
// tool output, errors, or Goal objectives/reasons — only generic zero-content wording.

import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { GoalRecord, SessionSummary } from '../shared/types.ts';
import {
  buildZeroContentGoalNotification,
  buildZeroContentNotification,
  goalAlertFingerprint,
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

    // Unhydrated initial empty store must NOT burn the baseline flag.
    watchGoals({}, 'other-sess', { hydrated: false });
    expect(shown).toEqual([]);

    // First hydrated snapshot containing an already-met historical Goal seeds baseline silently (zero false alerts).
    const historicalMet = makeGoal({ id: 'goal-old', sessionId: 'sess-old', status: 'met', revision: 9 });
    watchGoals(
      { 'sess-old': historicalMet, 'sess-1': makeGoal({ status: 'active', revision: 1 }) },
      'other-sess',
      { hydrated: true },
    );
    expect(shown).toEqual([]);

    // Lazily hydrating another old thread's historical Goal via HTTP (seededKeys) must also stay silent.
    const lazyHistorical = makeGoal({ id: 'goal-lazy', sessionId: 'sess-lazy', status: 'needs_human', revision: 4 });
    watchGoals(
      {
        'sess-old': historicalMet,
        'sess-lazy': lazyHistorical,
        'sess-1': makeGoal({ status: 'active', revision: 1 }),
      },
      'other-sess',
      {
        hydrated: true,
        seededKeys: { [lazyHistorical.id]: goalAlertFingerprint(lazyHistorical) },
      },
    );
    expect(shown).toEqual([]);

    // Live transition to needs_human while focused on another session fires zero-content Goal attention alert.
    watchGoals({ 'sess-1': makeGoal({ status: 'needs_human', revision: 2 }) }, 'other-sess', { hydrated: true });
    expect(shown).toEqual([
      { title: 'Superspace', body: 'Goal needs your attention', tag: 'superspace-goal' },
    ]);
    expect(JSON.stringify(shown)).not.toContain('SECRET_');

    // Revision-only edits on a needs_human Goal (e.g. reviewer swap, +5 turns, checkCommand edit) must NOT re-fire!
    watchGoals({ 'sess-1': makeGoal({ status: 'needs_human', revision: 3 }) }, 'other-sess', { hydrated: true });
    watchGoals({ 'sess-1': makeGoal({ status: 'needs_human', revision: 4 }) }, 'other-sess', { hydrated: true });
    expect(shown).toHaveLength(1);

    // Transitioning out to active and back to needs_human DOES fire again.
    watchGoals({ 'sess-1': makeGoal({ status: 'active', revision: 5 }) }, 'other-sess', { hydrated: true });
    watchGoals({ 'sess-1': makeGoal({ status: 'needs_human', revision: 6 }) }, 'other-sess', { hydrated: true });
    expect(shown).toHaveLength(2);

    // Transition to met while focused on the Goal's own active visible session is suppressed.
    watchGoals({ 'sess-1': makeGoal({ status: 'met', revision: 7 }) }, 'sess-1', { hydrated: true });
    expect(shown).toHaveLength(2);

    // Transition on a new Goal to met while hidden fires zero-content Goal finished alert.
    visible = false;
    watchGoals({ 'sess-2': makeGoal({ id: 'goal-2', sessionId: 'sess-2', status: 'met', revision: 1 }) }, 'sess-2', {
      hydrated: true,
    });
    expect(shown).toHaveLength(3);
    expect(shown.at(-1)).toEqual({
      title: 'Superspace',
      body: 'Goal finished',
      tag: 'superspace-goal',
    });
    expect(JSON.stringify(shown)).not.toContain('SECRET_');
  });
});
