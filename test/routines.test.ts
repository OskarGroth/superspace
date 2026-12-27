import { mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it, vi } from 'vitest';
import {
  SUPERSPACE_TOOLS,
  type GoalRecord,
  type ProviderQuota,
  type RoutineRecord,
  type SessionSummary,
} from '../shared/types.ts';
import { TOOL_SPECS, superspaceTools } from '../server/agentTools.ts';
import { Db } from '../server/db.ts';
import { DriveError } from '../server/driver.ts';
import { deriveFlow } from '../server/flow.ts';
import { buildMcpBridgeSource } from '../server/mcpBridge.ts';
import {
  computeNextRunAt,
  dispatchRoutinesHttp,
  MAX_ROUTINE_PROMPT_CHARS,
  MAX_ROUTINE_TURNS,
  MAX_ROUTINE_WALL_MS,
  MIN_ROUTINE_TURNS,
  MIN_ROUTINE_WALL_MS,
  parseRoutineSchedule,
  RoutineScheduler,
  splitNaturalRoutineInput,
} from '../server/routines.ts';
import { WorkLedger } from '../server/work.ts';
import { flowStore, openFlow, setFlowDisplayMode } from '../web/src/state/flow.ts';
import {
  describeRoutineStatus,
  formatNextRunTime,
  formatRunStatusLabel,
  mergeFreshRunsIntoExpanded,
  ROUTINE_QUICK_PRESETS,
} from '../web/src/state/routines.ts';

function tempWorkspace() {
  const dir = mkdtempSync(join(tmpdir(), 'ss-routines-test-'));
  const db = Db.in(dir);
  const work = new WorkLedger(db);
  return {
    dir,
    db,
    work,
    cleanup: () => {
      db.close();
      rmSync(dir, { recursive: true, force: true });
    },
  };
}

function makeGoal(overrides: Partial<GoalRecord> & { id: string; sessionId: string }): GoalRecord {
  return {
    id: overrides.id,
    sessionId: overrides.sessionId,
    spaceId: overrides.spaceId ?? 'main',
    objective: overrides.objective ?? 'Run scheduled check',
    verification: overrides.verification ?? '',
    constraints: overrides.constraints ?? '',
    status: overrides.status ?? 'met',
    maxTurns: overrides.maxTurns ?? 6,
    turnsUsed: overrides.turnsUsed ?? 1,
    maxWallMs: overrides.maxWallMs ?? 1_800_000,
    verifyRoundsUsed: 0,
    maxVerifyRounds: 2,
    stagnantTurns: 0,
    revision: overrides.revision ?? 2,
    createdBy: overrides.createdBy ?? 'routine:test',
    createdAt: overrides.createdAt ?? 1_700_000_000_000,
    updatedAt: overrides.updatedAt ?? 1_700_000_060_000,
    audits: [],
    ...(overrides.workId ? { workId: overrides.workId } : {}),
    ...(overrides.summary ? { summary: overrides.summary } : {}),
    ...(overrides.pauseReason ? { pauseReason: overrides.pauseReason } : {}),
  };
}

describe('parseRoutineSchedule & splitNaturalRoutineInput', () => {
  const fixedNow = new Date(2026, 4, 15, 8, 30, 0, 0).getTime(); // Fri May 15 2026 08:30 local

  it('parses daily, shorthand, weekdays, weekly, interval, and 5-field cron schedules', () => {
    const weekday9 = parseRoutineSchedule('every weekday at 9', fixedNow);
    expect(weekday9.ok).toBe(true);
    if (weekday9.ok) {
      expect(weekday9.scheduleSpec).toMatchObject({ kind: 'weekdays', hour: 9, minute: 0, days: [1, 2, 3, 4, 5] });
      expect(weekday9.nextRunAt).toBe(new Date(2026, 4, 15, 9, 0, 0, 0).getTime());
    }

    const weekday930 = parseRoutineSchedule('weekdays at 9:30', fixedNow);
    expect(weekday930.ok).toBe(true);
    if (weekday930.ok) {
      expect(weekday930.scheduleSpec).toMatchObject({ kind: 'weekdays', hour: 9, minute: 30 });
    }

    const weekday5pm = parseRoutineSchedule('every weekday at 5pm', fixedNow);
    expect(weekday5pm.ok).toBe(true);
    if (weekday5pm.ok) {
      expect(weekday5pm.scheduleSpec).toMatchObject({ kind: 'weekdays', hour: 17, minute: 0 });
    }

    const daily2am = parseRoutineSchedule('every day at 2am', fixedNow);
    expect(daily2am.ok).toBe(true);
    if (daily2am.ok) {
      expect(daily2am.scheduleSpec).toMatchObject({ kind: 'daily', hour: 2, minute: 0 });
    }

    const daily0200 = parseRoutineSchedule('daily at 02:00', fixedNow);
    expect(daily0200.ok).toBe(true);
    if (daily0200.ok) {
      expect(daily0200.scheduleSpec).toMatchObject({ kind: 'daily', hour: 2, minute: 0, label: 'Daily 02:00' });
    }

    const morning = parseRoutineSchedule('every morning', fixedNow);
    expect(morning.ok).toBe(true);
    if (morning.ok) {
      expect(morning.scheduleSpec).toMatchObject({ kind: 'daily', hour: 8, minute: 0 });
    }

    const night = parseRoutineSchedule('every night', fixedNow);
    expect(night.ok).toBe(true);
    if (night.ok) {
      expect(night.scheduleSpec).toMatchObject({ kind: 'daily', hour: 2, minute: 0 });
    }

    const mon10 = parseRoutineSchedule('every monday at 10', fixedNow);
    expect(mon10.ok).toBe(true);
    if (mon10.ok) {
      expect(mon10.scheduleSpec).toMatchObject({ kind: 'weekly', hour: 10, minute: 0, days: [1] });
    }

    const mwf = parseRoutineSchedule('every mon, wed and fri at 8:30', fixedNow);
    expect(mwf.ok).toBe(true);
    if (mwf.ok) {
      expect(mwf.scheduleSpec).toMatchObject({ kind: 'weekly', hour: 8, minute: 30, days: [1, 3, 5] });
    }

    const every4h = parseRoutineSchedule('every 4 hours', fixedNow);
    expect(every4h.ok).toBe(true);
    if (every4h.ok) {
      expect(every4h.scheduleSpec).toMatchObject({ kind: 'interval', intervalMinutes: 240, label: 'Every 4h' });
      expect(every4h.nextRunAt).toBe(fixedNow + 240 * 60_000);
    }

    const every30m = parseRoutineSchedule('every 30 minutes', fixedNow);
    expect(every30m.ok).toBe(true);
    if (every30m.ok) {
      expect(every30m.scheduleSpec).toMatchObject({ kind: 'interval', intervalMinutes: 30, label: 'Every 30m' });
    }

    const cronWeekdays = parseRoutineSchedule('0 2 * * 1-5', fixedNow);
    expect(cronWeekdays.ok).toBe(true);
    if (cronWeekdays.ok) {
      expect(cronWeekdays.scheduleSpec).toMatchObject({ kind: 'cron', cron: '0 2 * * 1-5', label: 'Weekdays 02:00' });
    }

    const cronStep = parseRoutineSchedule('*/30 * * * *', fixedNow);
    expect(cronStep.ok).toBe(true);
    if (cronStep.ok) {
      expect(cronStep.scheduleSpec).toMatchObject({ kind: 'cron', cron: '*/30 * * * *' });
      expect(cronStep.nextRunAt).toBe(new Date(2026, 4, 15, 9, 0, 0, 0).getTime());
    }

    const cronListRange = parseRoutineSchedule('15,45 9-17/2 * * mon,wed,fri', fixedNow);
    expect(cronListRange.ok).toBe(true);
  });

  it('rejects out-of-bounds intervals, malformed times, and invalid cron expressions', () => {
    expect(parseRoutineSchedule('')).toMatchObject({ ok: false });
    expect(parseRoutineSchedule('every 5 minutes')).toMatchObject({ ok: false });
    expect(parseRoutineSchedule('every 200 hours')).toMatchObject({ ok: false });
    expect(parseRoutineSchedule('every day at 25:00')).toMatchObject({ ok: false });
    expect(parseRoutineSchedule('every day at 13pm')).toMatchObject({ ok: false });
    expect(parseRoutineSchedule('60 2 * * *')).toMatchObject({ ok: false });
    expect(parseRoutineSchedule('0 0 31 2 *')).toMatchObject({ ok: false });
    expect(parseRoutineSchedule('sometimes maybe')).toMatchObject({ ok: false });
  });

  it('splits natural one-line routine inputs cleanly without breaking multi-day lists or HH:MM times', () => {
    expect(splitNaturalRoutineInput('every weekday at 9, check flaky tests')).toEqual({
      scheduleText: 'every weekday at 9',
      prompt: 'check flaky tests',
    });

    expect(splitNaturalRoutineInput('every night at 2am: clean dead code')).toEqual({
      scheduleText: 'every night at 2am',
      prompt: 'clean dead code',
    });

    expect(splitNaturalRoutineInput('every mon, wed and fri at 8:30, audit bundle size')).toEqual({
      scheduleText: 'every mon, wed and fri at 8:30',
      prompt: 'audit bundle size',
    });

    expect(splitNaturalRoutineInput('0 2 * * 1-5: run nightly lint')).toEqual({
      scheduleText: '0 2 * * 1-5',
      prompt: 'run nightly lint',
    });

    expect(splitNaturalRoutineInput('check flaky tests and open a PR')).toBeNull();
  });
});

describe('computeNextRunAt boundaries', () => {
  it('rolls weekdays cleanly over Friday -> Monday', () => {
    const fridayAfter9 = new Date(2026, 4, 15, 9, 5, 0, 0).getTime(); // Fri 09:05
    const next = computeNextRunAt(
      { kind: 'weekdays', hour: 9, minute: 0, days: [1, 2, 3, 4, 5], label: 'Weekdays 09:00' },
      fridayAfter9,
    );
    const nextDate = new Date(next);
    expect(nextDate.getDay()).toBe(1); // Monday
    expect(nextDate.getFullYear()).toBe(2026);
    expect(nextDate.getMonth()).toBe(4);
    expect(nextDate.getDate()).toBe(18);
    expect(nextDate.getHours()).toBe(9);
    expect(nextDate.getMinutes()).toBe(0);
  });

  it('crosses midnight cleanly for daily and cron schedules', () => {
    const lateNight = new Date(2026, 4, 31, 23, 50, 0, 0).getTime(); // May 31 23:50
    const nextDaily = computeNextRunAt({ kind: 'daily', hour: 2, minute: 0, label: 'Daily 02:00' }, lateNight);
    const d = new Date(nextDaily);
    expect(d.getMonth()).toBe(5); // June
    expect(d.getDate()).toBe(1);
    expect(d.getHours()).toBe(2);
    expect(d.getMinutes()).toBe(0);

    const nextCron = computeNextRunAt({ kind: 'cron', cron: '0 2 * * 1-5', label: 'Weekdays 02:00' }, lateNight);
    const c = new Date(nextCron);
    expect(c.getDay()).toBe(1); // June 1, 2026 is Monday
    expect(c.getDate()).toBe(1);
    expect(c.getHours()).toBe(2);
    expect(c.getMinutes()).toBe(0);
  });

  it('advances intervals strictly past fromMs', () => {
    const t0 = 1_750_000_000_000;
    const next = computeNextRunAt({ kind: 'interval', intervalMinutes: 45, label: 'Every 45m' }, t0);
    expect(next).toBe(t0 + 45 * 60_000);
  });
});

describe('SQLite schema, RoutineScheduler, safety & REST endpoints', () => {
  it('creates routines and routine_runs tables with required indexes', () => {
    const ws = tempWorkspace();
    try {
      const indexes = ws.db.sql
        .prepare("SELECT name FROM sqlite_master WHERE type = 'index' AND name LIKE 'idx_routine%'")
        .all() as Array<{ name: string }>;
      const names = indexes.map((r) => r.name);
      expect(names).toContain('idx_routines_next_run');
      expect(names).toContain('idx_routine_runs_routine_started');
      expect(names).toContain('idx_routine_runs_goal');
    } finally {
      ws.cleanup();
    }
  });

  it('prevents overlapping runs, respects sleep catch-up <=12h once, and skips >12h stale slots without storm-firing', async () => {
    const ws = tempWorkspace();
    try {
      let currentNow = new Date(2026, 4, 15, 10, 0, 0, 0).getTime();
      const launches: Array<{ routineId: string; trigger: string }> = [];

      const scheduler = new RoutineScheduler({
        db: ws.db,
        now: () => currentNow,
        launchRun: async ({ routine, trigger }) => {
          launches.push({ routineId: routine.id, trigger });
          return {
            sessionId: `sess-${launches.length}`,
            goalId: `goal-${launches.length}`,
            workId: `work-${launches.length}`,
          };
        },
        detectChanges: async () => false,
        archiveWorkItem: () => {},
      });

      const routine = await scheduler.createRoutine(
        {
          title: 'Flaky test sweep',
          prompt: 'Find and fix flaky tests',
          cwd: ws.dir,
          scheduleText: 'every 1 hour',
          maxWallMs: 120 * 60_000, // 2h cap so the 1h slot triggers overlap guard rather than wall-clock timeout
          enabled: true,
        },
        'human',
      );
      expect(routine.enabled).toBe(true);
      expect(routine.nextRunAt).toBe(currentNow + 60 * 60_000);

      // Simulate Mac sleeping 3 hours past scheduled slot (<= 12h catch-up window).
      currentNow = routine.nextRunAt! + 3 * 60 * 60_000;
      await scheduler.tick();
      expect(launches).toEqual([{ routineId: routine.id, trigger: 'catchup' }]);
      const afterCatchup = scheduler.getRoutine(routine.id)!;
      expect(afterCatchup.nextRunAt).toBeGreaterThan(currentNow);
      expect(afterCatchup.lastRunStatus).toBe('running');

      // While first run is still `'running'`, advance past next slot -> must record `'skipped_overlap'` (no duplicate launch!).
      currentNow = afterCatchup.nextRunAt! + 5_000;
      await scheduler.tick();
      expect(launches).toHaveLength(1);
      const runsAfterOverlap = scheduler.listRuns(routine.id, 10);
      expect(runsAfterOverlap.some((r) => r.status === 'skipped_overlap')).toBe(true);

      // Finish the running goal so routine is idle again.
      await scheduler.handleGoalTransition(makeGoal({ id: 'goal-1', sessionId: 'sess-1', status: 'met' }));

      // Simulate > 12h sleep (18 hours late): must silently advance nextRunAt WITHOUT launching!
      const beforeStale = scheduler.getRoutine(routine.id)!;
      currentNow = beforeStale.nextRunAt! + 18 * 60 * 60_000;
      await scheduler.tick();
      expect(launches).toHaveLength(1); // Still only 1 launch total!
      const afterStale = scheduler.getRoutine(routine.id)!;
      expect(afterStale.nextRunAt).toBeGreaterThan(currentNow);
    } finally {
      ws.cleanup();
    }
  });

  it('enforces Quota-Pace Guard deferral when quota is tight or exhausted, and allows manual ignoreQuotaPace override', async () => {
    const ws = tempWorkspace();
    try {
      const now = 1_750_000_000_000;
      let activeQuota: ProviderQuota | undefined = {
        backend: 'claude',
        status: 'warning',
        remainingPercent: 18,
        resetsAt: now + 2 * 3600_000,
        updatedAt: now,
        source: 'claude-stream',
        windows: [
          {
            label: '5h',
            remainingPercent: 18,
            resetsAt: now + 2 * 3600_000,
            windowDurationMins: 300,
            tone: 'orange',
            pace: {
              elapsedFraction: 0.6,
              projectedPercent: 136,
              runsOutAt: now + 45 * 60_000,
              paceLabel: 'At this rate, hits limit before reset',
            },
            status: 'warning',
          },
        ],
      };

      const launchedIds: string[] = [];
      const scheduler = new RoutineScheduler({
        db: ws.db,
        now: () => now,
        quotaProvider: () => activeQuota,
        launchRun: async ({ runId }) => {
          launchedIds.push(runId);
          return { sessionId: `sess-${runId}`, goalId: `goal-${runId}` };
        },
        detectChanges: async () => false,
        archiveWorkItem: () => {},
      });

      const routine = await scheduler.createRoutine(
        {
          title: 'Nightly cleanup',
          prompt: 'Remove dead code',
          cwd: ws.dir,
          backend: 'claude',
          scheduleText: 'every night at 2am',
          enabled: true,
          skipWhenQuotaTight: true,
        },
        'human',
      );

      // Tight pace defers without launching.
      const deferred = await scheduler.runNow(routine.id);
      expect(deferred.run.status).toBe('deferred_quota');
      expect(deferred.run.reason).toContain('Claude 5h');
      expect(deferred.run.surfacedToNow).toBe(false);
      expect(launchedIds).toHaveLength(0);

      // Manual run with `ignoreQuotaPace: true` proceeds past tight warning.
      const forced = await scheduler.runNow(routine.id, { ignoreQuotaPace: true });
      expect(forced.run.status).toBe('running');
      expect(launchedIds).toHaveLength(1);
      await scheduler.handleGoalTransition(makeGoal({ id: forced.run.goalId!, sessionId: forced.run.sessionId!, status: 'met' }));

      // Exhausted quota still blocks even with `ignoreQuotaPace: true`.
      activeQuota = {
        backend: 'claude',
        status: 'limited',
        remainingPercent: 0,
        resetsAt: now + 3600_000,
        updatedAt: now,
        source: 'claude-stream',
        windows: [{ label: '5h', remainingPercent: 0, resetsAt: now + 3600_000, status: 'limited' }],
      };
      const blocked = await scheduler.runNow(routine.id, { ignoreQuotaPace: true });
      expect(blocked.run.status).toBe('deferred_quota');
      expect(blocked.run.reason).toContain('usage limit reached');
      expect(launchedIds).toHaveLength(1);
    } finally {
      ws.cleanup();
    }
  });

  it('keeps Tasks -> Now uncluttered on clean runs (auto-archives WorkItem) and surfaces runs with changes or blockers', async () => {
    const ws = tempWorkspace();
    try {
      let nextHasChanges = false;
      let seq = 0;

      const scheduler = new RoutineScheduler({
        db: ws.db,
        launchRun: async ({ routine }) => {
          seq++;
          const { data: workItem } = ws.work.createWorkItem({
            spaceId: routine.spaceId,
            cwd: routine.cwd,
            title: routine.title,
            description: routine.prompt,
            creatorSession: `routine:${routine.id}`,
            actor: `routine:${routine.id}`,
          });
          return {
            sessionId: `sess-${seq}`,
            goalId: `goal-${seq}`,
            workId: workItem.id,
            worktreePath: ws.dir,
          };
        },
        detectChanges: async () => nextHasChanges,
        archiveWorkItem: (workId, actor) => {
          ws.work.archiveWorkItem(workId, { actor });
        },
      });

      const routine = await scheduler.createRoutine(
        {
          title: 'Dependency audit',
          prompt: 'Check outdated deps',
          cwd: ws.dir,
          scheduleText: 'every weekday at 9',
          enabled: true,
        },
        'human',
      );

      // 1. Clean run (zero changes) -> completed_quiet + WorkItem auto-archived!
      nextHasChanges = false;
      const run1 = await scheduler.runNow(routine.id);
      const settled1 = await scheduler.handleGoalTransition(
        makeGoal({ id: run1.run.goalId!, sessionId: run1.run.sessionId!, workId: run1.run.workId, status: 'met', summary: 'All clean.' }),
      );
      expect(settled1?.status).toBe('completed_quiet');
      expect(settled1?.hasChanges).toBe(false);
      expect(settled1?.surfacedToNow).toBe(false);
      expect(settled1?.sessionId).toBe('sess-1');
      const archivedWork = ws.work.getWorkItem(run1.run.workId!);
      expect(archivedWork?.archivedAt).toBeDefined();

      // 2. Run with code changes -> surfaced + WorkItem stays active in Tasks -> Now!
      nextHasChanges = true;
      const run2 = await scheduler.runNow(routine.id);
      const settled2 = await scheduler.handleGoalTransition(
        makeGoal({ id: run2.run.goalId!, sessionId: run2.run.sessionId!, workId: run2.run.workId, status: 'met', summary: 'Fixed 2 flaky specs.' }),
      );
      expect(settled2?.status).toBe('surfaced');
      expect(settled2?.hasChanges).toBe(true);
      expect(settled2?.surfacedToNow).toBe(true);
      const activeWork2 = ws.work.getWorkItem(run2.run.workId!);
      expect(activeWork2?.archivedAt).toBeUndefined();

      // 3. Run hitting needs_human -> needs_human + WorkItem stays active!
      const run3 = await scheduler.runNow(routine.id);
      const settled3 = await scheduler.handleGoalTransition(
        makeGoal({
          id: run3.run.goalId!,
          sessionId: run3.run.sessionId!,
          workId: run3.run.workId,
          status: 'needs_human',
          pauseReason: 'Need confirmation before upgrading major version.',
        }),
      );
      expect(settled3?.status).toBe('needs_human');
      expect(settled3?.surfacedToNow).toBe(true);
      expect(ws.work.getWorkItem(run3.run.workId!)?.archivedAt).toBeUndefined();
    } finally {
      ws.cleanup();
    }
  });

  it('supports rolling_session reuse, skips when rolling session is busy, and recovers stale running runs on startup', async () => {
    const ws = tempWorkspace();
    try {
      let rollingBusy = false;
      let launchCount = 0;
      const goalMap = new Map<string, GoalRecord>();

      const scheduler = new RoutineScheduler({
        db: ws.db,
        isSessionBusy: () => rollingBusy,
        getGoal: (id) => goalMap.get(id),
        hasSession: () => false,
        launchRun: async ({ routine }) => {
          launchCount++;
          const sid = routine.rollingSessionId ?? 'rolling-sess-1';
          const gid = `rolling-goal-${launchCount}`;
          return { sessionId: sid, goalId: gid };
        },
        detectChanges: async () => false,
        archiveWorkItem: () => {},
      });

      const routine = await scheduler.createRoutine(
        {
          title: 'Rolling PR watcher',
          prompt: 'Check PR review comments',
          cwd: ws.dir,
          sessionMode: 'rolling_session',
          scheduleText: 'every 30 minutes',
          enabled: true,
        },
        'human',
      );

      const first = await scheduler.runNow(routine.id);
      expect(first.routine.rollingSessionId).toBe('rolling-sess-1');

      // Simulate restart while run1's goal finished `met` with zero changes -> startup recovery reconciles it cleanly!
      goalMap.set(first.run.goalId!, makeGoal({ id: first.run.goalId!, sessionId: 'rolling-sess-1', status: 'met' }));
      const recovered = await scheduler.recoverStaleRuns();
      expect(recovered).toBe(1);
      expect(scheduler.getRun(first.run.id)?.status).toBe('completed_quiet');

      // When user is actively typing/turn running in rolling session -> skips overlap cleanly!
      rollingBusy = true;
      const busySkip = await scheduler.runNow(routine.id);
      expect(busySkip.run.status).toBe('skipped_overlap');
      expect(launchCount).toBe(1);

      // Once idle, reuses the stored rollingSessionId.
      rollingBusy = false;
      const second = await scheduler.runNow(routine.id);
      expect(second.run.status).toBe('running');
      expect(second.run.sessionId).toBe('rolling-sess-1');
      expect(launchCount).toBe(2);

      // Simulate orphaned run with missing goal on restart -> marked `'failed'`.
      const recoveredOrphan = await scheduler.recoverStaleRuns();
      expect(recoveredOrphan).toBe(1);
      expect(scheduler.getRun(second.run.id)?.status).toBe('failed');
    } finally {
      ws.cleanup();
    }
  });

  it('enforces draft_routine safety invariants (always disabled, rejects checkCommand, validates allowed cwd) and registers in MCP', async () => {
    // MCP registration across shared types, agentTools, Claude SDK MCP server, and standalone mcpBridge.
    expect(SUPERSPACE_TOOLS).toContain('draft_routine');
    const spec = TOOL_SPECS.find((t) => t.name === 'draft_routine');
    expect(spec).toBeDefined();
    expect(Object.keys((spec!.inputSchema.properties as Record<string, unknown>) ?? {})).not.toContain('enabled');
    expect(Object.keys((spec!.inputSchema.properties as Record<string, unknown>) ?? {})).not.toContain('checkCommand');
    expect(buildMcpBridgeSource()).toContain('"draft_routine"');
    const mcpServer = superspaceTools(async () => ({ text: 'ok' }));
    expect(mcpServer.name).toBe('superspace');

    const ws = tempWorkspace();
    const outsideDir = mkdtempSync(join(tmpdir(), 'ss-routines-outside-'));
    try {
      const realWsDir = realpathSync(ws.dir);
      const scheduler = new RoutineScheduler({
        db: ws.db,
        isAllowedCwd: (cwd) => cwd === realWsDir || cwd.startsWith(`${realWsDir}/`),
        launchRun: async () => ({ sessionId: 's', goalId: 'g' }),
        detectChanges: async () => false,
        archiveWorkItem: () => {},
      });

      // Agent draft MUST always be disabled, even if caller passes enabled: true.
      const drafted = await scheduler.draftRoutine('sess-agent-42', {
        title: 'Daily test check',
        prompt: 'Run test suite and report regressions',
        schedule: 'every weekday at 9',
        cwd: ws.dir,
        enabled: true,
      });
      expect(drafted.enabled).toBe(false);
      expect(drafted.nextRunAt).toBeUndefined();
      expect(drafted.draftedBy).toBe('agent:sess-agent-42');
      expect(drafted.checkCommand).toBeUndefined();

      // Agent MUST NOT be allowed to set checkCommand.
      await expect(
        scheduler.draftRoutine('sess-agent-42', {
          prompt: 'Check build',
          schedule: 'daily at 9',
          cwd: ws.dir,
          checkCommand: 'rm -rf /',
        }),
      ).rejects.toThrow(DriveError);

      // Agent MUST NOT draft a routine targeting a folder outside allowed workspace roots.
      await expect(
        scheduler.draftRoutine('sess-agent-42', {
          prompt: 'Check outside folder',
          schedule: 'daily at 9',
          cwd: outsideDir,
        }),
      ).rejects.toThrow(DriveError);
    } finally {
      ws.cleanup();
      rmSync(outsideDir, { recursive: true, force: true });
    }
  });

  it('clamps bounds, enforces optimistic revision conflicts, and serves all REST endpoints cleanly', async () => {
    const ws = tempWorkspace();
    try {
      const onChange = vi.fn();
      const scheduler = new RoutineScheduler({
        db: ws.db,
        launchRun: async ({ runId }) => ({ sessionId: `s-${runId}`, goalId: `g-${runId}` }),
        detectChanges: async () => false,
        archiveWorkItem: () => {},
        onChange,
      });

      // POST /api/routines/parse-schedule
      const parseOk = await dispatchRoutinesHttp({
        scheduler,
        method: 'POST',
        parts: ['api', 'routines', 'parse-schedule'],
        searchParams: new URLSearchParams(),
        body: { text: 'every weekday at 9' },
        actor: 'human',
      });
      expect(parseOk?.status).toBe(200);
      expect((parseOk?.body as { ok: boolean }).ok).toBe(true);

      const parseBad = await dispatchRoutinesHttp({
        scheduler,
        method: 'POST',
        parts: ['api', 'routines', 'parse-schedule'],
        searchParams: new URLSearchParams(),
        body: { text: 'every 2 minutes' },
        actor: 'human',
      });
      expect(parseBad?.status).toBe(200);
      expect((parseBad?.body as { ok: boolean }).ok).toBe(false);

      // POST /api/routines (with out-of-range maxTurns & maxWallMs -> clamped cleanly)
      const createdRes = await dispatchRoutinesHttp({
        scheduler,
        method: 'POST',
        parts: ['api', 'routines'],
        searchParams: new URLSearchParams(),
        body: {
          title: 'Security check',
          prompt: 'Audit dependencies',
          cwd: ws.dir,
          scheduleText: '0 2 * * 1-5',
          enabled: false,
          maxTurns: 999,
          maxWallMs: 1000,
          checkCommand: 'npm test',
        },
        actor: 'human',
      });
      expect(createdRes?.status).toBe(200);
      const created = (createdRes?.body as { routine: RoutineRecord }).routine;
      expect(created.maxTurns).toBe(MAX_ROUTINE_TURNS);
      expect(created.maxWallMs).toBe(MIN_ROUTINE_WALL_MS);
      expect(created.revision).toBe(1);
      expect(created.checkCommand).toBe('npm test');

      // PATCH /api/routines/:id — valid revision succeeds and bumps revision
      const patchedRes = await dispatchRoutinesHttp({
        scheduler,
        method: 'PATCH',
        parts: ['api', 'routines', created.id],
        searchParams: new URLSearchParams(),
        body: { enabled: true, maxTurns: 0, maxWallMs: 999_999_999, expectedRevision: 1 },
        actor: 'human',
      });
      expect(patchedRes?.status).toBe(200);
      const patched = (patchedRes?.body as { routine: RoutineRecord }).routine;
      expect(patched.enabled).toBe(true);
      expect(patched.revision).toBe(2);
      expect(patched.maxTurns).toBe(MIN_ROUTINE_TURNS);
      expect(patched.maxWallMs).toBe(MAX_ROUTINE_WALL_MS);

      // PATCH /api/routines/:id — stale expectedRevision throws 409
      await expect(
        dispatchRoutinesHttp({
          scheduler,
          method: 'PATCH',
          parts: ['api', 'routines', created.id],
          searchParams: new URLSearchParams(),
          body: { title: 'Stale write', expectedRevision: 1 },
          actor: 'human',
        }),
      ).rejects.toMatchObject({ status: 409 });

      // POST /api/routines/:id/run
      const runRes = await dispatchRoutinesHttp({
        scheduler,
        method: 'POST',
        parts: ['api', 'routines', created.id, 'run'],
        searchParams: new URLSearchParams(),
        body: { ignoreQuotaPace: true },
        actor: 'human',
      });
      expect(runRes?.status).toBe(200);

      // GET /api/routines?includeArchived=0
      const listRes = await dispatchRoutinesHttp({
        scheduler,
        method: 'GET',
        parts: ['api', 'routines'],
        searchParams: new URLSearchParams('includeArchived=0'),
        actor: 'human',
      });
      expect(listRes?.status).toBe(200);
      const listBody = listRes?.body as { routines: RoutineRecord[]; recentRuns: Record<string, unknown[]> };
      expect(listBody.routines).toHaveLength(1);
      expect(listBody.recentRuns[created.id]).toHaveLength(1);

      // GET /api/routines/:id/runs?limit=20
      const runsRes = await dispatchRoutinesHttp({
        scheduler,
        method: 'GET',
        parts: ['api', 'routines', created.id, 'runs'],
        searchParams: new URLSearchParams('limit=20'),
        actor: 'human',
      });
      expect(runsRes?.status).toBe(200);
      expect((runsRes?.body as { runs: unknown[] }).runs).toHaveLength(1);

      // POST /api/routines/:id/archive — stale revision throws 409, current revision archives cleanly
      await expect(
        dispatchRoutinesHttp({
          scheduler,
          method: 'POST',
          parts: ['api', 'routines', created.id, 'archive'],
          searchParams: new URLSearchParams(),
          body: { expectedRevision: 1 },
          actor: 'human',
        }),
      ).rejects.toMatchObject({ status: 409 });

      const archiveRes = await dispatchRoutinesHttp({
        scheduler,
        method: 'POST',
        parts: ['api', 'routines', created.id, 'archive'],
        searchParams: new URLSearchParams(),
        body: { expectedRevision: patched.revision },
        actor: 'human',
      });
      expect(archiveRes?.status).toBe(200);
      expect((archiveRes?.body as { routine: RoutineRecord }).routine.archivedAt).toBeDefined();

      // Active list now empty, includeArchived=1 still shows it
      const activeAfter = await dispatchRoutinesHttp({
        scheduler,
        method: 'GET',
        parts: ['api', 'routines'],
        searchParams: new URLSearchParams('includeArchived=0'),
        actor: 'human',
      });
      expect((activeAfter?.body as { routines: RoutineRecord[] }).routines).toHaveLength(0);

      const withArchived = await dispatchRoutinesHttp({
        scheduler,
        method: 'GET',
        parts: ['api', 'routines'],
        searchParams: new URLSearchParams('includeArchived=1'),
        actor: 'human',
      });
      expect((withArchived?.body as { routines: RoutineRecord[] }).routines).toHaveLength(1);
      expect(onChange).toHaveBeenCalled();
    } finally {
      ws.cleanup();
    }
  });
});

describe('Web Routines store helpers & Solid 2 UI hygiene', () => {
  it('formats routine and run statuses calmly for web UI', () => {
    const base: RoutineRecord = {
      id: 'rtn_1',
      spaceId: 'main',
      title: 'Check flaky tests',
      prompt: 'Check flaky tests',
      cwd: '/repos/superspace',
      backend: 'claude',
      sessionMode: 'fresh_worktree',
      scheduleText: 'every weekday at 9',
      scheduleSpec: { kind: 'weekdays', hour: 9, minute: 0, days: [1, 2, 3, 4, 5], label: 'Weekdays 09:00' },
      timezone: 'UTC',
      enabled: false,
      draftedBy: 'agent:s1',
      skipWhenQuotaTight: true,
      maxTurns: 6,
      maxWallMs: 1_800_000,
      revision: 1,
      createdAt: 1000,
      updatedAt: 1000,
    };

    expect(describeRoutineStatus(base)).toEqual({ label: 'Draft · Enable', tone: 'amber', isDraft: true });
    expect(describeRoutineStatus({ ...base, enabled: true, draftedBy: undefined, lastRunStatus: 'completed_quiet' })).toEqual({
      label: 'Quiet',
      tone: 'emerald',
      isDraft: false,
    });
    expect(describeRoutineStatus({ ...base, enabled: true, draftedBy: undefined, lastRunStatus: 'deferred_quota' })).toEqual({
      label: 'Deferred · quota tight',
      tone: 'amber',
      isDraft: false,
    });
    expect(formatRunStatusLabel('surfaced')).toBe('Surfaced');
    expect(formatRunStatusLabel('running')).toBe('Running…');

    const now = new Date(2026, 4, 15, 8, 0, 0, 0).getTime();
    expect(formatNextRunTime(now + 30 * 60_000, now)).toBe('Next in 30m');
    expect(formatNextRunTime(undefined, now)).toBe('Paused');
  });

  it('wires the quiet borderless Routines tab into FlowSurface with Light Opal parity and zero anti-slop regressions', () => {
    const flowTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/FlowSurface.tsx', import.meta.url)), 'utf8');
    const routinesTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/RoutinesSurface.tsx', import.meta.url)), 'utf8');
    const css = readFileSync(fileURLToPath(new URL('../web/src/construct/flowSurface.css', import.meta.url)), 'utf8');

    expect(flowTsx).toContain("setFlowDisplayMode('routines')");
    expect(flowTsx).toMatch(/>\s*Routines\s*</);
    expect(flowTsx).toContain('<RoutinesSurface');
    expect(ROUTINE_QUICK_PRESETS.map((p) => p.label)).toEqual(['Weekdays 9:00', 'Nightly 2:00', 'Every 4h']);
    expect(routinesTsx).toContain('ROUTINE_QUICK_PRESETS');
    expect(routinesTsx).toContain('Fresh worktree');
    expect(routinesTsx).toContain('Rolling session');
    expect(routinesTsx).toContain('Skip when quota tight');
    expect(routinesTsx).toContain('Open thread');
    expect(routinesTsx).toContain("'/api/options'");
    expect(routinesTsx).not.toContain('/api/start-options');
    expect(routinesTsx).not.toContain('<kbd');
    expect(css).toContain(":root[data-theme='light'] .routine-composer");
    expect(css).toContain(":root[data-theme='light'] .routine-primary-btn");
  });
});

describe('PR #74 Blind Audit Regressions (P1 #1-#15 & P2 #16-#27)', () => {
  it('P1 #2: preserves "routines" displayMode in openFlow() and setFlowDisplayMode()', () => {
    openFlow('focus');
    expect(flowStore.get().displayMode).toBe('focus');

    setFlowDisplayMode('routines');
    expect(flowStore.get().displayMode).toBe('routines');

    openFlow('routines');
    expect(flowStore.get().open).toBe(true);
    expect(flowStore.get().displayMode).toBe('routines');

    setFlowDisplayMode('work');
    expect(flowStore.get().displayMode).toBe('work');
  });

  it('P1 #15 & P2 #20/#21/#22: honors IANA timezone (America/New_York 09:00 Dec -> 14:00 UTC), handles DST transitions, cron */1 & fri-sun, and rejects prototype keys', () => {
    // America/New_York in December is EST (UTC-5): 09:00 EST == 14:00 UTC!
    const decFromUtc = Date.UTC(2026, 11, 15, 12, 0, 0); // Tue Dec 15 2026 07:00 EST
    const parsedNy = parseRoutineSchedule('every weekday at 9', decFromUtc, 'America/New_York');
    expect(parsedNy.ok).toBe(true);
    if (parsedNy.ok) {
      expect(new Date(parsedNy.nextRunAt).toISOString()).toBe('2026-12-15T14:00:00.000Z');
    }

    // P2 #20: `*/1` is wildcard so `0 0 */1 * mon` ONLY fires on Mondays (not every day!).
    const tueUtc = Date.UTC(2026, 4, 12, 10, 0, 0); // Tue May 12 2026
    const monOnly = parseRoutineSchedule('0 0 */1 * mon', tueUtc, 'UTC');
    expect(monOnly.ok).toBe(true);
    if (monOnly.ok) {
      const next = new Date(monOnly.nextRunAt);
      expect(next.getUTCDay()).toBe(1); // Monday May 18 2026
      expect(next.toISOString()).toBe('2026-05-18T00:00:00.000Z');
    }

    // P2 #20: `fri-sun` wrap-around DOW range matches Fri (5), Sat (6), Sun (0).
    const satBefore = Date.UTC(2026, 4, 16, 8, 0, 0); // Sat May 16 2026 08:00 UTC
    const friSun = parseRoutineSchedule('0 9 * * fri-sun', satBefore, 'UTC');
    expect(friSun.ok).toBe(true);
    if (friSun.ok) {
      expect(new Date(friSun.nextRunAt).toISOString()).toBe('2026-05-16T09:00:00.000Z');
      const nextSun = computeNextRunAt(friSun.scheduleSpec, friSun.nextRunAt, 'UTC');
      expect(new Date(nextSun).toISOString()).toBe('2026-05-17T09:00:00.000Z');
      const nextFri = computeNextRunAt(friSun.scheduleSpec, nextSun, 'UTC');
      expect(new Date(nextFri).toISOString()).toBe('2026-05-22T09:00:00.000Z');
    }

    // P2 #21: Autumn fall-back in America/New_York (2026-11-01): `*/30 * * * *` walks strictly across both 01:30 EDT and 01:30 EST!
    const fallStart = Date.UTC(2026, 10, 1, 5, 10, 0); // 01:10 EDT (UTC-4)
    const cron30 = parseRoutineSchedule('*/30 * * * *', fallStart, 'America/New_York');
    expect(cron30.ok).toBe(true);
    if (cron30.ok) {
      expect(new Date(cron30.nextRunAt).toISOString()).toBe('2026-11-01T05:30:00.000Z'); // 01:30 EDT
      const t2 = computeNextRunAt(cron30.scheduleSpec, cron30.nextRunAt, 'America/New_York');
      expect(new Date(t2).toISOString()).toBe('2026-11-01T06:00:00.000Z'); // 01:00 EST (repeated hour!)
      const t3 = computeNextRunAt(cron30.scheduleSpec, t2, 'America/New_York');
      expect(new Date(t3).toISOString()).toBe('2026-11-01T06:30:00.000Z'); // 01:30 EST
    }

    // P2 #21: Spring-forward gap in America/New_York (2026-03-08 02:30 nonexistent -> lands cleanly at 03:00 EDT = 07:00 UTC).
    const springStart = Date.UTC(2026, 2, 8, 6, 0, 0); // 01:00 EST
    const springNext = computeNextRunAt(
      { kind: 'daily', hour: 2, minute: 30, label: 'Daily 02:30' },
      springStart,
      'America/New_York',
    );
    expect(springNext).toBeGreaterThan(springStart);
    expect(new Date(springNext).toISOString()).toBe('2026-03-08T07:00:00.000Z');

    // P2 #22: Prototype keys (`constructor`, `toString`, `__proto__`) fail cleanly with `{ ok: false }`.
    expect(parseRoutineSchedule('every constructor at 9')).toMatchObject({ ok: false });
    expect(parseRoutineSchedule('every toString at 9')).toMatchObject({ ok: false });
    expect(parseRoutineSchedule('every __proto__ at 9')).toMatchObject({ ok: false });
  });

  it('P1 #1: atomic tick claim aborts if routine is concurrently disabled or archived before launch', async () => {
    const ws = tempWorkspace();
    try {
      let now = Date.UTC(2026, 4, 15, 10, 0, 0);
      const launched: string[] = [];
      let disableOnValidateId: string | undefined;

      const scheduler = new RoutineScheduler({
        db: ws.db,
        now: () => now,
        isAllowedCwd: async () => {
          // Simulate routine being disabled concurrently while async cwd validation runs right before launch!
          if (disableOnValidateId) {
            ws.db.sql.prepare('UPDATE routines SET enabled = 0 WHERE id = ?').run(disableOnValidateId);
          }
          return true;
        },
        launchRun: async ({ routine }) => {
          launched.push(routine.id);
          return { sessionId: `s-${routine.id}`, goalId: `g-${routine.id}` };
        },
        detectChanges: async () => false,
        archiveWorkItem: () => {},
      });

      const r1 = await scheduler.createRoutine(
        { title: 'R1', prompt: 'Check 1', cwd: ws.dir, scheduleText: 'every 1 hour', enabled: true },
        'human',
      );
      const r2 = await scheduler.createRoutine(
        { title: 'R2', prompt: 'Check 2', cwd: ws.dir, scheduleText: 'every 1 hour', enabled: true },
        'human',
      );

      // Disable r1 before tick starts; r2 gets disabled mid-tick during async cwd validation!
      await scheduler.updateRoutine(r1.id, { enabled: false, expectedRevision: r1.revision }, 'human');
      disableOnValidateId = r2.id;
      now = r2.nextRunAt! + 1_000;
      await scheduler.tick();
      expect(launched).toEqual([]);
    } finally {
      ws.cleanup();
    }
  });

  it('P1 #3, #6, #13, #14: enforces rollingSessionId ownership & auto-reset, preserves scheduler nextRunAt across PATCH, caps prompt at 1200 chars, and clears checkCommand/profile via null or ""', async () => {
    const ws = tempWorkspace();
    const dir2 = mkdtempSync(join(tmpdir(), 'ss-routines-dir2-'));
    try {
      let now = Date.UTC(2026, 4, 15, 10, 0, 0);
      let releaseValidate!: () => void;
      let blockNextValidate = false;

      const scheduler = new RoutineScheduler({
        db: ws.db,
        now: () => now,
        isAllowedCwd: async () => {
          if (blockNextValidate) {
            blockNextValidate = false;
            await new Promise<void>((resolve) => {
              releaseValidate = resolve;
            });
          }
          return true;
        },
        launchRun: async () => ({ sessionId: 'roll-1', goalId: 'g-roll-1' }),
        detectChanges: async () => false,
        archiveWorkItem: () => {},
      });

      // P1 #13: Reject prompt > 1200 chars.
      expect(MAX_ROUTINE_PROMPT_CHARS).toBe(1200);
      await expect(
        scheduler.createRoutine(
          { prompt: 'x'.repeat(1201), cwd: ws.dir, scheduleText: 'every 1 hour' },
          'human',
        ),
      ).rejects.toMatchObject({ status: 400 });

      const routine = await scheduler.createRoutine(
        {
          title: 'Rolling test',
          prompt: 'Check build',
          cwd: ws.dir,
          backend: 'claude',
          profile: 'work',
          sessionMode: 'rolling_session',
          scheduleText: 'every 1 hour',
          checkCommand: 'npm test',
          enabled: true,
        },
        'human',
      );

      // P1 #3: Client cannot set arbitrary rollingSessionId via PATCH.
      await expect(
        dispatchRoutinesHttp({
          scheduler,
          method: 'PATCH',
          parts: ['api', 'routines', routine.id],
          searchParams: new URLSearchParams(),
          body: { rollingSessionId: 'attacker-session', expectedRevision: routine.revision },
          actor: 'human',
        }),
      ).rejects.toMatchObject({ status: 400 });

      // Launch once so host records rollingSessionId = 'roll-1'.
      await scheduler.runNow(routine.id);
      expect(scheduler.getRoutine(routine.id)?.rollingSessionId).toBe('roll-1');

      // P1 #6: Concurrent scheduler advance to next_run_at while PATCH awaits async cwd validation MUST NOT be clobbered!
      blockNextValidate = true;
      const patchPromise = scheduler.updateRoutine(
        routine.id,
        { cwd: dir2, expectedRevision: routine.revision },
        'human',
      );
      await new Promise((r) => setTimeout(r, 10));
      const schedulerAdvancedNext = now + 5 * 3_600_000;
      ws.db.sql.prepare('UPDATE routines SET next_run_at = ? WHERE id = ?').run(schedulerAdvancedNext, routine.id);
      releaseValidate();
      const afterCwdPatch = await patchPromise;
      expect(afterCwdPatch.nextRunAt).toBe(schedulerAdvancedNext);
      // P1 #3: Changing cwd MUST auto-clear rollingSessionId!
      expect(afterCwdPatch.rollingSessionId).toBeUndefined();

      // P1 #14: Clear checkCommand & profile via explicit "" AND via explicit null.
      const clearedEmpty = await scheduler.updateRoutine(
        routine.id,
        { checkCommand: '', profile: '', expectedRevision: afterCwdPatch.revision },
        'human',
      );
      expect(clearedEmpty.checkCommand).toBeUndefined();
      expect(clearedEmpty.profile).toBeUndefined();

      const restored = await scheduler.updateRoutine(
        routine.id,
        { checkCommand: 'npm run lint', profile: 'work', expectedRevision: clearedEmpty.revision },
        'human',
      );
      expect(restored.checkCommand).toBe('npm run lint');
      expect(restored.profile).toBe('work');

      const clearedNull = await scheduler.updateRoutine(
        routine.id,
        { checkCommand: null, profile: null, expectedRevision: restored.revision },
        'human',
      );
      expect(clearedNull.checkCommand).toBeUndefined();
      expect(clearedNull.profile).toBeUndefined();
    } finally {
      ws.cleanup();
      rmSync(dir2, { recursive: true, force: true });
    }
  });

  it('P1 #4, #8, #9, #10, #11, #12 & P2 #19: execution-time symlink re-validation, conservative change errors, deriveFlow quiet suppression, immediate goal reconciliation, liveness recovery, wall-clock timeout, and skipped_overlap preservation', async () => {
    const ws = tempWorkspace();
    const outsideDir = mkdtempSync(join(tmpdir(), 'ss-routines-escape-'));
    try {
      const realWsDir = realpathSync(ws.dir);
      let now = Date.UTC(2026, 4, 15, 10, 0, 0);
      const goalStore = new Map<string, GoalRecord>();
      let detectShouldThrow = false;
      let stoppedWallRuns: string[] = [];
      let aliveSessions = new Set<string>();

      const scheduler = new RoutineScheduler({
        db: ws.db,
        now: () => now,
        isAllowedCwd: (cwd) => cwd === realWsDir || cwd.startsWith(`${realWsDir}/`),
        getGoal: (id) => goalStore.get(id),
        isSessionAlive: (sid) => aliveSessions.has(sid),
        stopRun: ({ run }) => {
          stoppedWallRuns.push(run.id);
        },
        launchRun: async ({ routine, runId }) => {
          const { data: workItem } = ws.work.createWorkItem({
            spaceId: routine.spaceId,
            cwd: routine.cwd,
            title: routine.title,
            description: routine.prompt,
            creatorSession: `routine:${routine.id}`,
            actor: `routine:${routine.id}`,
          });
          const goalId = `goal-${runId}`;
          const sessionId = `sess-${runId}`;
          // For "immediate" routine, Goal is ALREADY `met` before launchRun returns (P1 #10)!
          if (routine.title === 'Immediate goal') {
            goalStore.set(goalId, makeGoal({ id: goalId, sessionId, workId: workItem.id, status: 'met', summary: 'Instant clean check.' }));
          } else {
            goalStore.set(goalId, makeGoal({ id: goalId, sessionId, workId: workItem.id, status: 'active' }));
          }
          return { sessionId, goalId, workId: workItem.id };
        },
        detectChanges: async () => {
          if (detectShouldThrow) throw new Error('git status failed');
          return false;
        },
        archiveWorkItem: (workId, actor) => {
          ws.work.archiveWorkItem(workId, { actor });
        },
      });

      // P1 #10 + P1 #9: Immediate Goal completion reconciles right after launch AND deriveFlow suppresses quiet Goal + archived WorkItem!
      const immediateRoutine = await scheduler.createRoutine(
        { title: 'Immediate goal', prompt: 'Quick check', cwd: ws.dir, scheduleText: 'every 1 hour', enabled: true },
        'human',
      );
      const immRes = await scheduler.runNow(immediateRoutine.id);
      expect(immRes.run.status).toBe('completed_quiet');
      expect(immRes.run.surfacedToNow).toBe(false);
      const quietGoalId = immRes.run.goalId!;
      expect(scheduler.listQuietGoalIds().has(quietGoalId)).toBe(true);

      const quietSession: SessionSummary = {
        id: immRes.run.sessionId!,
        backend: 'claude',
        project: { key: realWsDir, name: 'repo', path: realWsDir },
        cwd: realWsDir,
        title: 'Immediate goal',
        lastActivity: now,
        size: 100,
        status: 'idle',
      };
      const flowSnap = deriveFlow({
        sessions: [quietSession],
        pendingBySession: new Map(),
        artifacts: [],
        cohorts: [],
        goals: [goalStore.get(quietGoalId)!],
        suppressedGoalIds: scheduler.listQuietGoalIds(),
        workItems: ws.work.listWorkItems({ includeLinks: true }),
        latestBriefBySession: new Map(),
        snoozes: [],
        now,
      });
      expect(flowSnap.decisions.some((d) => d.goalId === quietGoalId)).toBe(false);
      expect(flowSnap.workItems?.some((w) => w.id === immRes.run.workId)).toBe(false);

      // P1 #8: Change-inspection failure fails CONSERVATIVELY (surfaces, NEVER auto-archives!).
      detectShouldThrow = true;
      const errRes = await scheduler.runNow(immediateRoutine.id);
      expect(errRes.run.status).toBe('surfaced');
      expect(errRes.run.surfacedToNow).toBe(true);
      expect(ws.work.getWorkItem(errRes.run.workId!)?.archivedAt).toBeUndefined();
      detectShouldThrow = false;

      // P2 #19 + P1 #12: While a run is active, skipped_overlap MUST NOT clobber last_run_id/last_run_status,
      // and exceeding maxWallMs stops & surfaces it!
      const longRoutine = await scheduler.createRoutine(
        {
          title: 'Long check',
          prompt: 'Run long sweep',
          cwd: ws.dir,
          scheduleText: 'every 1 hour',
          maxWallMs: MIN_ROUTINE_WALL_MS, // 5m
          enabled: true,
        },
        'human',
      );
      const activeRun = await scheduler.runNow(longRoutine.id);
      expect(activeRun.run.status).toBe('running');
      const overlapRes = await scheduler.runNow(longRoutine.id);
      expect(overlapRes.run.status).toBe('skipped_overlap');
      expect(scheduler.getRoutine(longRoutine.id)?.lastRunStatus).toBe('running');
      expect(scheduler.getRoutine(longRoutine.id)?.lastRunId).toBe(activeRun.run.id);

      // Advance past maxWallMs (5m) -> tick() enforces wall-clock cap!
      now += MIN_ROUTINE_WALL_MS + 1_000;
      await scheduler.tick();
      expect(stoppedWallRuns).toContain(activeRun.run.id);
      expect(scheduler.getRun(activeRun.run.id)?.status).toBe('failed');
      expect(scheduler.getRun(activeRun.run.id)?.surfacedToNow).toBe(true);

      // P1 #11: Startup recovery checks live runner liveness (`isSessionAlive` false -> reconciled to `'failed'`).
      const deadRun = await scheduler.runNow(longRoutine.id);
      expect(deadRun.run.status).toBe('running');
      aliveSessions.clear(); // session exited even though goal status is still 'active'
      const rec = await scheduler.recoverStaleRuns();
      expect(rec).toBe(1);
      expect(scheduler.getRun(deadRun.run.id)?.status).toBe('failed');
      expect(scheduler.getRun(deadRun.run.id)?.surfacedToNow).toBe(true);

      // P1 #4: Post-approval symlink replacement escaping workspace root fails closed at execution time!
      const subDir = mkdtempSync(join(realWsDir, 'sub-'));
      const symRoutine = await scheduler.createRoutine(
        { title: 'Symlink guard', prompt: 'Check', cwd: subDir, scheduleText: 'every 1 hour', enabled: true },
        'human',
      );
      rmSync(subDir, { recursive: true, force: true });
      symlinkSync(outsideDir, subDir);
      const escaped = await scheduler.runNow(symRoutine.id);
      expect(escaped.run.status).toBe('failed');
      expect(escaped.run.surfacedToNow).toBe(true);
      expect(escaped.run.reason).toMatch(/symlink|allowed Superspace workspace root/i);
    } finally {
      ws.cleanup();
      rmSync(outsideDir, { recursive: true, force: true });
    }
  });

  it('P2 #27: mergeFreshRunsIntoExpanded replaces stale running entries with freshly settled runs', () => {
    const merged = mergeFreshRunsIntoExpanded(
      [
        { id: 'r1', routineId: 'rtn', trigger: 'manual', status: 'running', startedAt: 2000 },
        { id: 'r0', routineId: 'rtn', trigger: 'schedule', status: 'completed_quiet', startedAt: 1000, finishedAt: 1500 },
      ],
      [
        { id: 'r1', routineId: 'rtn', trigger: 'manual', status: 'surfaced', startedAt: 2000, finishedAt: 2500 },
      ],
    );
    expect(merged?.map((r) => `${r.id}:${r.status}`)).toEqual(['r1:surfaced', 'r0:completed_quiet']);
  });
});

describe('PR #74 Pass-2 Audit Regressions (P1 #1-#7 & P2 #8-#12)', () => {
  it('P1 #5, #6 & P2 #11: explicit stopGoal transitions run to cancelled (never later wall-clock stopped), dead-runner recovery cleans orphaned Goal via stopRun, and onRunSettled gates quiet pushes', async () => {
    const ws = tempWorkspace();
    try {
      let now = Date.UTC(2026, 4, 15, 10, 0, 0);
      const goalStore = new Map<string, GoalRecord>();
      const stoppedGoals: string[] = [];
      const settledEvents: Array<{ status: string; goalId: string }> = [];
      let alive = true;

      const scheduler = new RoutineScheduler({
        db: ws.db,
        now: () => now,
        getGoal: (id) => goalStore.get(id),
        isSessionAlive: () => alive,
        stopRun: ({ run }) => {
          if (run.goalId) stoppedGoals.push(run.goalId);
          // Simulate GoalEngine firing onGoalTransition('stopped') when stopGoal runs!
          const g = run.goalId ? goalStore.get(run.goalId) : undefined;
          if (g) {
            const stopped = { ...g, status: 'stopped' as const };
            goalStore.set(g.id, stopped);
            void scheduler.handleGoalTransition(stopped);
          }
        },
        launchRun: async ({ runId }) => {
          const gid = `goal-${runId}`;
          const sid = `sess-${runId}`;
          goalStore.set(gid, makeGoal({ id: gid, sessionId: sid, status: 'active' }));
          return { sessionId: sid, goalId: gid };
        },
        detectChanges: async () => false,
        archiveWorkItem: () => {},
        onRunSettled: (run, goal) => {
          settledEvents.push({ status: run.status, goalId: goal.id });
        },
      });

      const routine = await scheduler.createRoutine(
        {
          title: 'Stoppable routine',
          prompt: 'Watch build',
          cwd: ws.dir,
          scheduleText: 'every 1 hour',
          maxWallMs: MIN_ROUTINE_WALL_MS,
          enabled: true,
        },
        'human',
      );

      // P1 #5: Explicit human stopGoal -> transitions run immediately to `'cancelled'`,
      // so advancing past `maxWallMs` NEVER later calls `stopRun` on unrelated work in that session!
      const run1 = await scheduler.runNow(routine.id);
      expect(run1.run.status).toBe('running');
      const g1 = { ...goalStore.get(run1.run.goalId!)!, status: 'stopped' as const, pauseReason: 'Stopped by user' };
      goalStore.set(g1.id, g1);
      await scheduler.handleGoalTransition(g1);
      expect(scheduler.getRun(run1.run.id)?.status).toBe('cancelled');
      expect(settledEvents).toEqual([{ status: 'cancelled', goalId: g1.id }]);

      now += MIN_ROUTINE_WALL_MS + 60_000;
      await scheduler.tick();
      expect(stoppedGoals).toEqual([]); // Must NOT interrupt session after explicit stop!

      // P1 #6: Startup dead-runner recovery marks run `'failed'` AND invokes `stopRun` to clear orphaned active Goal
      // without letting stopGoal's transition downgrade `'failed'` to `'cancelled'`.
      const run2 = await scheduler.runNow(routine.id);
      expect(run2.run.status).toBe('running');
      alive = false;
      const recovered = await scheduler.recoverStaleRuns();
      expect(recovered).toBe(1);
      expect(stoppedGoals).toEqual([run2.run.goalId!]);
      expect(scheduler.getRun(run2.run.id)?.status).toBe('failed');
      expect(scheduler.getRun(run2.run.id)?.surfacedToNow).toBe(true);
    } finally {
      ws.cleanup();
    }
  });

  it('P1 #1 & #2: re-validates when cwd changes concurrently during dispatch and blocks execution-time symlink redirection even if isAllowedCwd returns true', async () => {
    const ws = tempWorkspace();
    const dirB = mkdtempSync(join(tmpdir(), 'ss-routines-dirb-'));
    const outsideDir = mkdtempSync(join(tmpdir(), 'ss-routines-symtarget-'));
    try {
      const realDirB = realpathSync(dirB);
      let switchedOnce = false;
      const launchedCwds: string[] = [];

      const scheduler = new RoutineScheduler({
        db: ws.db,
        isAllowedCwd: async (_cwd, ctx) => {
          if (ctx.isExecution && !switchedOnce) {
            switchedOnce = true;
            // Concurrent cwd edit during async validation!
            ws.db.sql.prepare('UPDATE routines SET cwd = ? WHERE id = ?').run(realDirB, r.id);
          }
          return true;
        },
        launchRun: async ({ resolvedCwd, runId }) => {
          launchedCwds.push(resolvedCwd);
          return { sessionId: `s-${runId}`, goalId: `g-${runId}` };
        },
        detectChanges: async () => false,
        archiveWorkItem: () => {},
      });

      const r = await scheduler.createRoutine(
        { title: 'Concurrent cwd', prompt: 'Check', cwd: ws.dir, scheduleText: 'every 1 hour', enabled: true },
        'human',
      );
      const res = await scheduler.runNow(r.id);
      expect(res.run.status).toBe('running');
      // Must have launched against the updated `realDirB`, NEVER the stale `ws.dir`!
      expect(launchedCwds).toEqual([realDirB]);

      // P1 #2: Replacing approved folder with symlink fails closed EVEN when `isAllowedCwd` returns true!
      const subDir = mkdtempSync(join(realpathSync(ws.dir), 'approved-'));
      const symR = await scheduler.createRoutine(
        { title: 'Sym escape', prompt: 'Check', cwd: subDir, scheduleText: 'every 1 hour', enabled: true },
        'human',
      );
      rmSync(subDir, { recursive: true, force: true });
      symlinkSync(outsideDir, subDir);
      const symRun = await scheduler.runNow(symR.id);
      expect(symRun.run.status).toBe('failed');
      expect(symRun.run.reason).toMatch(/symlink/i);
    } finally {
      ws.cleanup();
      rmSync(dirB, { recursive: true, force: true });
      rmSync(outsideDir, { recursive: true, force: true });
    }
  });

  it('P2 #8 & #9: unchanged scheduleText preserves nextRunAt on PATCH and concurrent PATCH prevents stale rollingSessionId writeback', async () => {
    const ws = tempWorkspace();
    try {
      let now = Date.UTC(2026, 4, 15, 10, 0, 0);
      let releaseLaunch!: () => void;

      const scheduler = new RoutineScheduler({
        db: ws.db,
        now: () => now,
        launchRun: async () => {
          await new Promise<void>((resolve) => {
            releaseLaunch = resolve;
          });
          return { sessionId: 'stale-rolling-sess', goalId: 'g-roll' };
        },
        detectChanges: async () => false,
        archiveWorkItem: () => {},
      });

      const r = await scheduler.createRoutine(
        {
          title: 'Interval routine',
          prompt: 'Check',
          cwd: ws.dir,
          sessionMode: 'rolling_session',
          scheduleText: 'every 1 hour',
          enabled: true,
        },
        'human',
      );
      const originalNextRun = r.nextRunAt!;

      // Advance clock 25 minutes and submit PATCH with the SAME scheduleText (like the Edit form).
      now += 25 * 60_000;
      const edited = await scheduler.updateRoutine(
        r.id,
        { title: 'Renamed interval routine', scheduleText: 'every 1 hour', expectedRevision: r.revision },
        'human',
      );
      // P2 #9: Must preserve `originalNextRun` instead of resetting to `now + 1h`!
      expect(edited.nextRunAt).toBe(originalNextRun);

      // P2 #8: Start launch, then concurrently PATCH model while launch is in flight -> stale rollingSessionId must NOT overwrite!
      const runPromise = scheduler.runNow(r.id);
      await new Promise((resolve) => setTimeout(resolve, 10));
      await scheduler.updateRoutine(r.id, { model: 'opus', expectedRevision: edited.revision }, 'human');
      releaseLaunch();
      await runPromise;
      expect(scheduler.getRoutine(r.id)?.rollingSessionId).toBeUndefined();
    } finally {
      ws.cleanup();
    }
  });

  it('P2 #10 & P1 #7: deriveFlow suppresses quiet routine outcomes & ready streams, and RoutinesSurface snapshots initialRevision on edit open', () => {
    const now = Date.UTC(2026, 4, 15, 12, 0, 0);
    const quietGoal = makeGoal({
      id: 'goal-quiet-1',
      sessionId: 'sess-quiet-1',
      status: 'met',
      createdAt: now - 10_000,
      updatedAt: now - 5_000,
      summary: 'No issues found.',
    });
    const quietSession: SessionSummary = {
      id: 'sess-quiet-1',
      backend: 'claude',
      project: { key: '/repo', name: 'repo', path: '/repo' },
      cwd: '/repo',
      title: 'Nightly lint',
      lastActivity: now - 4_000,
      size: 200,
      status: 'idle',
      outcome: 'All lint checks passed with zero changes.',
    };

    const snap = deriveFlow({
      sessions: [quietSession],
      pendingBySession: new Map(),
      artifacts: [],
      cohorts: [],
      goals: [quietGoal],
      suppressedGoalIds: new Set(['goal-quiet-1']),
      workItems: [],
      latestBriefBySession: new Map(),
      snoozes: [],
      now,
    });

    expect(snap.decisions).toHaveLength(0);
    expect(snap.outcomes).toHaveLength(0);
    expect(snap.streams.find((s) => s.sessionId === 'sess-quiet-1')?.state).toBe('idle');

    // P1 #7: Edit form snapshots `initialRevision` once instead of reading reactive `props.initial.revision` on submit.
    const routinesTsx = readFileSync(fileURLToPath(new URL('../web/src/construct/RoutinesSurface.tsx', import.meta.url)), 'utf8');
    expect(routinesTsx).toContain('setInitialRevision(init.revision)');
    expect(routinesTsx).toContain('expectedRevision: initialRevision() ?? props.initial.revision');
  });
});
