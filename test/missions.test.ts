import { afterEach, describe, it } from 'vitest';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Db } from '../server/db.ts';
import { DriveError } from '../server/driver.ts';
import {
  canonicalToolSignature,
  MAX_COHORT_SUMMARY_CHARS,
  MAX_OUTCOME_NOTE_CHARS,
  MissionEngine,
  REPEATABLE_TOOLS,
  type MissionEngineOptions,
} from '../server/missions.ts';
import { DEFAULT_SPACE_ID } from '../server/spaces.ts';

const tempDirs: string[] = [];

function createTempDir(): string {
  const dir = mkdtempSync(join(tmpdir(), 'superspace-missions-'));
  tempDirs.push(dir);
  return dir;
}

function makeEngine(opts: MissionEngineOptions = {}): { dir: string; db: Db; engine: MissionEngine } {
  const dir = createTempDir();
  const db = Db.in(dir);
  return { dir, db, engine: new MissionEngine(db, opts) };
}

afterEach(() => {
  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

describe('MissionEngine — SQLite tasks & dependency graph', () => {
  it('creates, reads, lists, updates, persists across DB reopen, and caps outcomeNote', () => {
    let clock = 1_700_000_000_000;
    const { dir, db, engine } = makeEngine({ now: () => clock });
    try {
      const t1 = engine.createTask({
        title: '  Build mission engine  ',
        description: 'Implement SQLite CRUD and watchdog',
        ownerSession: 'sess-owner-1',
        creatorSession: 'oskar',
        cohortId: 'cohort-alpha',
        outcomeArtifactId: 'document:plan-1',
      });

      assert.ok(t1.id.startsWith('task:'));
      assert.equal(t1.spaceId, DEFAULT_SPACE_ID);
      assert.equal(t1.title, 'Build mission engine');
      assert.equal(t1.description, 'Implement SQLite CRUD and watchdog');
      assert.equal(t1.status, 'pending');
      assert.equal(t1.ownerSession, 'sess-owner-1');
      assert.equal(t1.creatorSession, 'oskar');
      assert.equal(t1.cohortId, 'cohort-alpha');
      assert.equal(t1.outcomeArtifactId, 'document:plan-1');
      assert.deepEqual(t1.dependsOn, []);
      assert.equal(t1.createdAt, clock);
      assert.equal(t1.updatedAt, clock);

      const t2 = engine.createTask({
        spaceId: 'space-b',
        title: 'Wire UI',
        dependsOn: [t1.id, t1.id], // duplicates deduplicated
      });
      assert.equal(t2.spaceId, 'space-b');
      assert.deepEqual(t2.dependsOn, [t1.id]);

      assert.equal(engine.listTasks().length, 2);
      assert.deepEqual(
        engine.listTasks(DEFAULT_SPACE_ID).map((t) => t.id),
        [t1.id],
      );
      assert.deepEqual(
        engine.listTasks('space-b').map((t) => t.id),
        [t2.id],
      );

      clock += 5_000;
      const longNote = 'x'.repeat(700);
      const updated = engine.updateTask(t1.id, {
        status: 'done',
        outcomeNote: longNote,
        cohortId: null,
      });
      assert.equal(updated.status, 'done');
      assert.equal(updated.cohortId, undefined);
      assert.ok(updated.outcomeNote);
      assert.equal(updated.outcomeNote.length, MAX_OUTCOME_NOTE_CHARS);
      assert.ok(updated.outcomeNote.endsWith('…'));
      assert.equal(updated.updatedAt, clock);
    } finally {
      db.close();
    }

    // Reopen database from disk and confirm full durability.
    const reopened = Db.in(dir);
    try {
      const engine2 = new MissionEngine(reopened);
      const tasks = engine2.listTasks();
      assert.equal(tasks.length, 2);
      const first = tasks.find((t) => t.title === 'Build mission engine')!;
      assert.equal(first.status, 'done');
      assert.equal(first.outcomeNote?.length, MAX_OUTCOME_NOTE_CHARS);
      const second = tasks.find((t) => t.title === 'Wire UI')!;
      assert.deepEqual(second.dependsOn, [first.id]);
      assert.equal(engine2.isTaskReady(second.id), true);
    } finally {
      reopened.close();
    }
  });

  it('validates title/description lengths, status values, and missing dependencies', () => {
    const { db, engine } = makeEngine();
    try {
      assert.throws(() => engine.createTask({ title: '   ' }), DriveError);
      assert.throws(() => engine.createTask({ title: 'a'.repeat(161) }), DriveError);
      assert.throws(() => engine.createTask({ title: 'Ok', description: 'b'.repeat(2001) }), DriveError);
      assert.throws(() => engine.createTask({ title: 'Bad dep', dependsOn: ['task:does-not-exist'] }), DriveError);

      const t = engine.createTask({ title: 'Valid' });
      assert.throws(
        () => engine.updateTask(t.id, { status: 'bogus' as never }),
        DriveError,
      );
      assert.throws(() => engine.updateTask('task:missing', { status: 'done' }), (err: unknown) => {
        return err instanceof DriveError && err.status === 404;
      });
    } finally {
      db.close();
    }
  });

  it('enforces dependency readiness, supports force override, rejects cycles, and cleans up on delete', () => {
    const { db, engine } = makeEngine();
    try {
      const a = engine.createTask({ title: 'Task A' });
      const b = engine.createTask({ title: 'Task B', dependsOn: [a.id] });
      const c = engine.createTask({ title: 'Task C', dependsOn: [b.id] });

      assert.equal(engine.isTaskReady(a.id), true);
      assert.equal(engine.isTaskReady(b.id), false);
      assert.equal(engine.isTaskReady(c.id), false);

      // Cannot start or complete B while A is pending.
      assert.throws(
        () => engine.updateTask(b.id, { status: 'in_progress' }),
        (err: unknown) => err instanceof DriveError && err.status === 409,
      );
      assert.throws(
        () => engine.updateTask(b.id, { status: 'done' }),
        (err: unknown) => err instanceof DriveError && err.status === 409,
      );

      // Explicit force override is allowed.
      const forced = engine.updateTask(b.id, { status: 'in_progress', force: true });
      assert.equal(forced.status, 'in_progress');
      engine.updateTask(b.id, { status: 'pending' });

      // Self-dependency, 2-node cycle, and 3-node transitive cycle are rejected.
      assert.throws(() => engine.updateTask(a.id, { dependsOn: [a.id] }), DriveError);
      assert.throws(() => engine.updateTask(a.id, { dependsOn: [b.id] }), DriveError);
      assert.throws(() => engine.updateTask(a.id, { dependsOn: [c.id] }), DriveError);

      // Completing A unblocks B.
      engine.updateTask(a.id, { status: 'done' });
      assert.equal(engine.isTaskReady(b.id), true);
      assert.equal(engine.updateTask(b.id, { status: 'in_progress' }).status, 'in_progress');

      // Deleting B cleans up C's dependsOn reference and makes C ready.
      assert.equal(engine.deleteTask(b.id), true);
      assert.equal(engine.deleteTask(b.id), false);
      const cAfter = engine.getTask(c.id)!;
      assert.deepEqual(cAfter.dependsOn, []);
      assert.equal(engine.isTaskReady(c.id), true);
    } finally {
      db.close();
    }
  });
});

describe('MissionEngine — Cohort settlement & blocker release', () => {
  it('batches 3 parallel children into one parent wake when the last settles', () => {
    let clock = 1_700_000_000_000;
    const { dir, db, engine } = makeEngine({ now: () => clock });
    try {
      engine.registerCohortMember('cohort-1', 'parent-1', 'child-1');
      engine.registerCohortMember('cohort-1', 'parent-1', 'child-2');
      const cohort = engine.registerCohortMember('cohort-1', 'parent-1', 'child-3');

      assert.equal(cohort.members.length, 3);
      assert.equal(cohort.settledAt, undefined);
      assert.deepEqual(engine.isInActiveCohort('child-1'), { cohortId: 'cohort-1', parentSession: 'parent-1' });
      assert.deepEqual(engine.isInActiveCohort('child-2'), { cohortId: 'cohort-1', parentSession: 'parent-1' });
      assert.deepEqual(engine.isInActiveCohort('child-3'), { cohortId: 'cohort-1', parentSession: 'parent-1' });

      // First child settles with oversized summary -> bounded <= 400 chars, settledAll: false.
      clock += 10_000;
      const r1 = engine.recordCohortChildSettled('child-1', `Finished API ${'z'.repeat(500)}`);
      assert.equal(r1.settledAll, false);
      assert.equal(r1.batchedSummary, undefined);
      assert.equal(r1.cohort?.settledAt, undefined);
      const m1 = r1.cohort?.members.find((m) => m.childSession === 'child-1')!;
      assert.equal(m1.settled, true);
      assert.ok(m1.summary && m1.summary.length <= MAX_COHORT_SUMMARY_CHARS);

      // Second child settles -> still waiting on child-3.
      clock += 10_000;
      const r2 = engine.recordCohortChildSettled('child-2', 'UI tests green');
      assert.equal(r2.settledAll, false);
      assert.equal(r2.batchedSummary, undefined);

      // Third and last child settles -> settledAll: true + batchedSummary includes all 3.
      clock += 10_000;
      const r3 = engine.recordCohortChildSettled('child-3', 'Docs updated');
      assert.equal(r3.settledAll, true);
      assert.equal(r3.cohort?.settledAt, clock);
      assert.ok(r3.batchedSummary);
      assert.ok(r3.batchedSummary.includes('cohort-1'));
      assert.ok(r3.batchedSummary.includes('child-1'));
      assert.ok(r3.batchedSummary.includes('child-2'));
      assert.ok(r3.batchedSummary.includes('child-3'));
      assert.ok(r3.batchedSummary.includes('UI tests green'));
      assert.ok(r3.batchedSummary.includes('Docs updated'));

      // Cohort is no longer active for any member.
      assert.equal(engine.isInActiveCohort('child-1'), undefined);
      assert.equal(engine.isInActiveCohort('child-2'), undefined);
      assert.equal(engine.isInActiveCohort('child-3'), undefined);
    } finally {
      db.close();
    }

    // Verify persistence across reopen.
    const reopened = Db.in(dir);
    try {
      const engine2 = new MissionEngine(reopened);
      const cohorts = engine2.listCohorts('parent-1');
      assert.equal(cohorts.length, 1);
      assert.equal(cohorts[0]!.members.length, 3);
      assert.ok(cohorts[0]!.settledAt !== undefined);
    } finally {
      reopened.close();
    }
  });

  it('releases a blocked child immediately so needs-you is never suppressed by cohort batching', () => {
    let clock = 1_700_000_000_000;
    const { db, engine } = makeEngine({ now: () => clock });
    try {
      engine.registerCohortMember('cohort-2', 'parent-2', 'child-a');
      engine.registerCohortMember('cohort-2', 'parent-2', 'child-b');

      // child-b hits approval / needs-you -> immediately released.
      clock += 5_000;
      const released = engine.releaseCohortOnBlocker('child-b');
      assert.deepEqual(released, { cohortId: 'cohort-2', parentSession: 'parent-2' });
      assert.equal(engine.isInActiveCohort('child-b'), undefined);
      assert.equal(engine.releaseCohortOnBlocker('child-b'), undefined); // idempotent

      // Remaining sibling child-a is still in cohort and settles cleanly without wedging.
      assert.deepEqual(engine.isInActiveCohort('child-a'), { cohortId: 'cohort-2', parentSession: 'parent-2' });
      clock += 5_000;
      const settled = engine.recordCohortChildSettled('child-a', 'Completed refactor');
      assert.equal(settled.settledAll, true);
      assert.ok(settled.batchedSummary?.includes('child-a'));
      assert.ok(settled.batchedSummary?.includes('child-b'));
    } finally {
      db.close();
    }
  });
});

describe('MissionEngine — Deterministic zero-token stall watchdog', () => {
  it('detects task_stalled, child_waiting, and mail_blocked with anti-spam cap, dismissal, and auto-clear', () => {
    let clock = 1_700_000_000_000;
    const { db, engine } = makeEngine({
      now: () => clock,
      stallThresholdMs: 5 * 60_000,
      waitingThresholdMs: 3 * 60_000,
      mailThresholdMs: 2 * 60_000,
    });
    try {
      const stalledTask = engine.createTask({ title: 'Migrate DB', ownerSession: 'worker-idle' });
      engine.updateTask(stalledTask.id, { status: 'in_progress' });

      const healthyTask = engine.createTask({ title: 'Active task', ownerSession: 'worker-active' });
      engine.updateTask(healthyTask.id, { status: 'in_progress' });

      const signals = {
        sessions: [
          { id: 'root-1', title: 'Coordinator', status: 'waiting' as const, lastActivity: clock, attention: 'approval' as const },
          { id: 'worker-idle', title: 'Idle Worker', status: 'idle' as const, lastActivity: clock, parent: 'root-1' },
          { id: 'worker-active', title: 'Working Worker', status: 'working' as const, lastActivity: clock, parent: 'root-1' },
          {
            id: 'child-blocked',
            title: 'Blocked Child',
            status: 'waiting' as const,
            lastActivity: clock,
            parent: 'root-1',
            attention: 'approval' as const,
            waitingFor: 'Approve Bash command',
          },
        ],
        blockedMail: [
          { sessionId: 'worker-idle', title: 'Idle Worker', reason: 'Held after 20 wakes without Oskar', since: clock },
        ],
      };

      // At t + 1 min: nothing crossed any threshold yet.
      clock += 60_000;
      assert.deepEqual(engine.evaluateStalls(signals), []);
      assert.deepEqual(engine.activeAlerts(), []);

      // At t + 2 min: mail_blocked triggers (threshold 2m), others not yet.
      clock += 60_000;
      const at2m = engine.evaluateStalls(signals);
      assert.equal(at2m.length, 1);
      assert.equal(at2m[0]!.kind, 'mail_blocked');
      assert.equal(at2m[0]!.alertCount, 1);

      // At t + 3 min: child_waiting triggers (3m); mail_blocked increments to 2. Root waiting is NOT child_waiting.
      clock += 60_000;
      const at3m = engine.evaluateStalls(signals);
      assert.equal(at3m.length, 2);
      const childAlert = at3m.find((a) => a.kind === 'child_waiting')!;
      assert.equal(childAlert.sessionId, 'child-blocked');
      assert.equal(childAlert.alertCount, 1);
      const mailAlert2 = at3m.find((a) => a.kind === 'mail_blocked')!;
      assert.equal(mailAlert2.alertCount, 2);

      // At t + 5 min: task_stalled triggers (5m); child_waiting -> 2; mail_blocked -> 3 (cap reached).
      clock += 2 * 60_000;
      const at5m = engine.evaluateStalls(signals);
      assert.equal(at5m.length, 3);
      const taskAlert = at5m.find((a) => a.kind === 'task_stalled')!;
      assert.equal(taskAlert.taskId, stalledTask.id);
      assert.equal(taskAlert.alertCount, 1);
      assert.equal(at5m.find((a) => a.kind === 'mail_blocked')!.alertCount, 3);

      // At t + 6 min: mail_blocked is capped at 3 (not re-emitted!), child_waiting -> 3, task_stalled -> 2.
      clock += 60_000;
      const at6m = engine.evaluateStalls(signals);
      assert.equal(at6m.find((a) => a.kind === 'mail_blocked'), undefined);
      assert.equal(at6m.find((a) => a.kind === 'child_waiting')!.alertCount, 3);
      assert.equal(at6m.find((a) => a.kind === 'task_stalled')!.alertCount, 2);
      // Capped alert remains visible in activeAlerts until dismissed or resolved.
      assert.equal(engine.activeAlerts().length, 3);
      assert.equal(engine.activeAlerts().find((a) => a.kind === 'mail_blocked')!.alertCount, 3);

      // Dismissing task_stalled makes it auto-dormant while condition persists.
      assert.equal(engine.dismissAlert(taskAlert.id), true);
      assert.equal(engine.dismissAlert('nonexistent'), false);
      assert.equal(engine.activeAlerts().some((a) => a.id === taskAlert.id), false);

      clock += 60_000;
      const afterDismiss = engine.evaluateStalls(signals);
      assert.equal(afterDismiss.length, 0);
      assert.equal(engine.activeAlerts().some((a) => a.id === taskAlert.id), false);

      // Resolving all conditions clears alerts automatically.
      engine.updateTask(stalledTask.id, { status: 'done' });
      const resolvedSignals = {
        sessions: [
          { id: 'root-1', title: 'Coordinator', status: 'idle' as const, lastActivity: clock },
          { id: 'worker-idle', title: 'Idle Worker', status: 'idle' as const, lastActivity: clock, parent: 'root-1' },
          { id: 'worker-active', title: 'Working Worker', status: 'working' as const, lastActivity: clock, parent: 'root-1' },
          { id: 'child-blocked', title: 'Blocked Child', status: 'working' as const, lastActivity: clock, parent: 'root-1' },
        ],
        blockedMail: [],
      };
      assert.deepEqual(engine.evaluateStalls(resolvedSignals), []);
      assert.deepEqual(engine.activeAlerts(), []);

      // If a stall recurs later after resolution, it surfaces fresh with alertCount === 1.
      const reStalled = engine.createTask({ title: 'Orphaned task' }); // missing ownerSession
      engine.updateTask(reStalled.id, { status: 'in_progress' });
      clock += 5 * 60_000;
      const fresh = engine.evaluateStalls(resolvedSignals);
      assert.equal(fresh.length, 1);
      assert.equal(fresh[0]!.kind, 'task_stalled');
      assert.equal(fresh[0]!.taskId, reStalled.id);
      assert.equal(fresh[0]!.alertCount, 1);
    } finally {
      db.close();
    }
  });
});

describe('MissionEngine — Deterministic Tool-Loop Guard', () => {
  it('computes key-order-independent and circular-safe canonical signatures', () => {
    const sig1 = canonicalToolSignature('Edit', { b: 2, a: { z: true, y: [1, { k: 'v', j: 0 }] } });
    const sig2 = canonicalToolSignature('Edit', { a: { y: [1, { j: 0, k: 'v' }], z: true }, b: 2 });
    const sigDiffTool = canonicalToolSignature('Write', { a: { y: [1, { j: 0, k: 'v' }], z: true }, b: 2 });
    const sigDiffVal = canonicalToolSignature('Edit', { b: 3, a: { z: true, y: [1, { k: 'v', j: 0 }] } });

    assert.equal(sig1, sig2);
    assert.notEqual(sig1, sigDiffTool);
    assert.notEqual(sig1, sigDiffVal);

    // Circular object must not throw.
    const cyclic: Record<string, unknown> = { name: 'loop' };
    cyclic.self = cyclic;
    const cyclicSig = canonicalToolSignature('Bash', cyclic);
    assert.ok(cyclicSig.startsWith('Bash:'));
  });

  it('warns at 3rd consecutive identical call, interrupts with alert at 20th, and resets on change or turn reset', () => {
    const clock = 1_700_000_000_000;
    const { db, engine } = makeEngine({ now: () => clock });
    try {
      const argsA = { command: 'npm test', timeout: 5000 };
      const argsAReordered = { timeout: 5000, command: 'npm test' };

      assert.deepEqual(engine.recordToolCall('s1', 'Bash', argsA), { action: 'ok' });
      assert.deepEqual(engine.recordToolCall('s1', 'Bash', argsAReordered), { action: 'ok' });

      const third = engine.recordToolCall('s1', 'Bash', argsA);
      assert.equal(third.action, 'warn');
      if (third.action === 'warn') {
        assert.equal(third.count, 3);
        assert.equal(third.toolName, 'Bash');
        assert.ok(third.message.includes('Bash'));
      }

      // Calls 4..19 return ok.
      for (let i = 4; i <= 19; i++) {
        assert.deepEqual(engine.recordToolCall('s1', 'Bash', argsA), { action: 'ok' });
      }

      // 20th call interrupts and creates a 'tool_loop' MissionAlert.
      const twentieth = engine.recordToolCall('s1', 'Bash', argsA);
      assert.equal(twentieth.action, 'interrupt');
      if (twentieth.action === 'interrupt') {
        assert.equal(twentieth.count, 20);
        assert.equal(twentieth.toolName, 'Bash');
        assert.equal(twentieth.alert.kind, 'tool_loop');
        assert.equal(twentieth.alert.sessionId, 's1');
      }
      assert.equal(engine.activeAlerts().some((a) => a.kind === 'tool_loop' && a.sessionId === 's1'), true);

      // evaluateStalls must NOT erase active tool_loop alerts.
      engine.evaluateStalls({ sessions: [] });
      assert.equal(engine.activeAlerts().some((a) => a.kind === 'tool_loop' && a.sessionId === 's1'), true);

      // Different args reset streak.
      assert.deepEqual(engine.recordToolCall('s1', 'Bash', { command: 'git status' }), { action: 'ok' });
      assert.deepEqual(engine.recordToolCall('s1', 'Bash', argsA), { action: 'ok' });

      // resetToolLoop clears streak and tool_loop alert.
      engine.resetToolLoop('s1');
      assert.equal(engine.activeAlerts().some((a) => a.kind === 'tool_loop' && a.sessionId === 's1'), false);
    } finally {
      db.close();
    }
  });

  it('exempts repeatable read-only tools including mission_tasks list while guarding mutating mission_tasks', () => {
    const { db, engine } = makeEngine();
    try {
      for (const tool of ['Read', 'Glob', 'Grep', 'LS', 'list_sessions', 'read_session']) {
        assert.ok(REPEATABLE_TOOLS.has(tool));
        for (let i = 0; i < 25; i++) {
          assert.deepEqual(engine.recordToolCall('s-read', tool, { path: 'server/main.ts' }), { action: 'ok' });
        }
      }

      // Read-only mission_tasks list is exempt.
      for (let i = 0; i < 25; i++) {
        assert.deepEqual(
          engine.recordToolCall('s-read', 'mission_tasks', { action: 'list', spaceId: 'main' }),
          { action: 'ok' },
        );
      }

      // Mutating mission_tasks create/update/delete IS guarded.
      for (const mutAction of ['create', 'update', 'delete'] as const) {
        engine.resetToolLoop('s-mut');
        assert.deepEqual(engine.recordToolCall('s-mut', 'mission_tasks', { action: mutAction, title: 'x' }), {
          action: 'ok',
        });
        assert.deepEqual(engine.recordToolCall('s-mut', 'mission_tasks', { action: mutAction, title: 'x' }), {
          action: 'ok',
        });
        const warn = engine.recordToolCall('s-mut', 'mission_tasks', { action: mutAction, title: 'x' });
        assert.equal(warn.action, 'warn');
      }

      // Snapshot bundles tasks, cohorts, and active alerts cleanly.
      const task = engine.createTask({ title: 'Ship M7A', spaceId: 'space-snap' });
      engine.registerCohortMember('c-snap', 'p-snap', 'ch-snap');
      const snap = engine.snapshot('space-snap');
      assert.deepEqual(
        snap.tasks.map((t) => t.id),
        [task.id],
      );
      assert.equal(snap.cohorts.length, 1);
      assert.deepEqual(snap.alerts, []);
    } finally {
      db.close();
    }
  });
});
