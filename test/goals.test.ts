import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import type { BackendId, Entry, GoalRecord } from '../shared/types.ts';
import { Db } from '../server/db.ts';
import { GoalEngine, parseAuditVerdict, wrapGoalAuditFindings } from '../server/goals.ts';
import { MissionEngine } from '../server/missions.ts';
import { initialState, publicState, reduce } from '../server/streamState.ts';
import { codexInitialState, codexReduce } from '../server/codexState.ts';
import { acpInitialState, acpReduce } from '../server/acpState.ts';
import { buildReviewBrief } from '../server/review.ts';
import { isHostGeneratedEnvelope } from '../shared/envelope.ts';
import { applyGoalEvent, goalsStore } from '../web/src/state/goals.ts';
import { formatElapsed, toRows, workedFor } from '../web/src/rows.ts';
import { formatReviewComment } from '../web/src/state/drafts.ts';
import { markdownToHtml, parseSafeFileHref } from '../web/src/markdown.ts';
import { backendLabel } from '../web/src/format.ts';

function tempDb() {
  const dir = mkdtempSync(join(tmpdir(), 'ss-goals-test-'));
  const db = Db.in(dir);
  return {
    db,
    cleanup: () => {
      db.close();
      rmSync(dir, { recursive: true, force: true });
    },
  };
}

describe('Track A: unified checklist freshness & live-turn folding', () => {
  it('marks Codex checklist stale across turn/started and preserves non-empty plan on transient empty arrays', () => {
    const s = codexInitialState();
    codexReduce(s, {
      t: 100,
      dir: 'out',
      msg: { method: 'turn/plan/updated', params: { plan: [{ step: 'Write tests', status: 'inProgress' }] } },
    });
    expect(s.checklist).toEqual([{ text: 'Write tests', state: 'doing' }]);
    expect(s.checklistMeta).toEqual({ source: 'codex', stale: false, updatedAt: 100 });

    // Transient empty array in same turn preserves current checklist.
    codexReduce(s, { t: 101, dir: 'out', msg: { method: 'turn/plan/updated', params: { plan: [] } } });
    expect(s.checklist).toHaveLength(1);

    // Starting a new turn marks retained plan stale until refreshed.
    codexReduce(s, { t: 200, dir: 'out', msg: { method: 'turn/started', params: {} } });
    expect(s.checklistMeta?.stale).toBe(true);
  });

  it('stashes ACP update_steps until completed, drops failed calls, and marks retained checklist stale on new turn ack', () => {
    const s = acpInitialState();
    // Stash an in_progress update_steps call, then fail it -> must NOT commit.
    acpReduce(s, {
      t: 8,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call',
            toolCallId: 'tc-fail',
            name: 'update_steps',
            status: 'in_progress',
            rawInput: { steps: [{ title: 'Fake step', status: 'done' }] },
          },
        },
      },
    });
    expect(s.checklist).toBeUndefined();
    acpReduce(s, {
      t: 10,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: 'tc-fail',
            name: 'update_steps',
            status: 'failed',
          },
        },
      },
    });
    expect(s.checklist).toBeUndefined();

    // Stash an in_progress update_steps call, then complete it with ONLY toolCallId + status (no repeated name/title) -> commits!
    acpReduce(s, {
      t: 18,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call',
            toolCallId: 'tc-ok',
            name: 'update_steps',
            status: 'in_progress',
            rawInput: { steps: [{ title: 'Real step', status: 'in_progress' }] },
          },
        },
      },
    });
    expect(s.checklist).toBeUndefined();
    acpReduce(s, {
      t: 20,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: 'tc-ok',
            status: 'completed',
          },
        },
      },
    });
    expect(s.checklist).toEqual([{ text: 'Real step', state: 'doing' }]);
    expect(s.checklistMeta?.stale).toBe(false);

    acpReduce(s, { t: 30, dir: 'out', msg: { type: 'acp_turn_ack', clientUserMessageId: 'u2' } });
    expect(s.checklistMeta?.stale).toBe(true);
  });

  it('folds earlier completed tool calls inside long live turns while keeping last 3 items and errors visible', () => {
    const entries: Entry[] = [
      { id: 'u1', kind: 'user', text: 'Build feature', images: 0, ts: '2026-12-08T10:00:00.000Z' },
      { id: 't1', kind: 'tool-use', toolUseId: 'tu1', name: 'Read', input: {}, ts: '2026-12-08T10:00:01.000Z' },
      { id: 'r1', kind: 'tool-result', toolUseId: 'tu1', text: 'ok', isError: false, images: 0, truncated: false },
      { id: 't2', kind: 'tool-use', toolUseId: 'tu2', name: 'Grep', input: {}, ts: '2026-12-08T10:00:02.000Z' },
      { id: 'r2', kind: 'tool-result', toolUseId: 'tu2', text: 'ok', isError: false, images: 0, truncated: false },
      { id: 'e1', kind: 'notice', text: 'Something failed', tone: 'error', ts: '2026-12-08T10:00:03.000Z' },
      { id: 't3', kind: 'tool-use', toolUseId: 'tu3', name: 'Edit', input: {}, ts: '2026-12-08T10:00:04.000Z' },
      { id: 'r3', kind: 'tool-result', toolUseId: 'tu3', text: 'ok', isError: false, images: 0, truncated: false },
      { id: 't4', kind: 'tool-use', toolUseId: 'tu4', name: 'Bash', input: {}, ts: '2026-12-08T10:00:05.000Z' },
      { id: 'r4', kind: 'tool-result', toolUseId: 'tu4', text: 'ok', isError: false, images: 0, truncated: false },
      { id: 't5', kind: 'tool-use', toolUseId: 'tu5', name: 'Bash', input: {}, ts: '2026-12-08T10:00:06.000Z' },
    ];

    const { rows } = toRows(entries, true);
    const fold = rows.find((r) => r.kind === 'fold');
    expect(fold).toBeTruthy();
    if (fold && fold.kind === 'fold') {
      expect(fold.live).toBe(true);
      expect(fold.steps).toBe(2);
      expect(fold.id).toBe('fold:turn:u1');
    }
    // Error notice stays outside the fold.
    expect(rows.some((r) => r.kind === 'entry' && r.entry.id === 'e1')).toBe(true);
    // Missing/zero duration never fabricates "1 s".
    expect(workedFor(0, false, 3)).toBe('Worked · 3 steps');
    expect(workedFor(0, true, 2)).toBe('Working · 2 steps');
  });

  it('keeps .pinned-tasks open-canvas frameless (no border, background, or border-radius)', () => {
    const css = readFileSync(join(process.cwd(), 'web/src/styles/live.css'), 'utf8');
    const block = css.match(/\.pinned-tasks\s*\{[^}]+\}/)?.[0] ?? '';
    expect(block).toContain('background: transparent');
    expect(block).toContain('border: 0');
    expect(block).toContain('border-radius: 0');
  });
});

describe('Track B & C: Host-owned Goal Contract, sealed cohorts, and opt-in blind verification', () => {
  it('seals parallel cohorts so child #1 never settles before expected peers register and rejects cross-parent seals', () => {
    const { db, cleanup } = tempDb();
    try {
      const missions = new MissionEngine(db);
      missions.sealCohort('coh-1', 'parent-1', 2);
      expect(() => missions.sealCohort('coh-1', 'parent-2', 2)).toThrow(/belongs to another parent/);

      missions.registerCohortMember('coh-1', 'parent-1', 'child-a');
      expect(missions.hasUnsettledCohortForParent('parent-1')).toBe(true);

      // Even after child-a settles, parent still has an unsettled cohort until child-b registers and settles!
      const first = missions.recordCohortChildSettled('child-a', 'Child A done');
      expect(first.settledAll).toBe(false);
      expect(missions.hasUnsettledCohortForParent('parent-1')).toBe(true);

      missions.registerCohortMember('coh-1', 'parent-1', 'child-b');
      const second = missions.recordCohortChildSettled('child-b', 'Child B done');
      expect(second.settledAll).toBe(true);
      expect(missions.hasUnsettledCohortForParent('parent-1')).toBe(false);

      // Failed launch on an empty sealed cohort clears the block, AND failed-slot accounting persists
      // even when later siblings re-seal with the original cohortSize (e.g. 3 -> fail #2 -> re-seal 3 -> 2 survivors settle).
      missions.sealCohort('coh-fail', 'parent-fail', 2);
      expect(missions.hasUnsettledCohortForParent('parent-fail')).toBe(true);
      missions.recordCohortLaunchFailed('coh-fail', 'parent-fail');
      expect(missions.hasUnsettledCohortForParent('parent-fail')).toBe(false);

      missions.sealCohort('coh-3', 'parent-3', 3);
      missions.registerCohortMember('coh-3', 'parent-3', 'w1');
      missions.recordCohortLaunchFailed('coh-3', 'parent-3');
      // Worker 3 re-seals with original cohortSize=3; failed_count=1 must be preserved so effective expected is 2!
      missions.sealCohort('coh-3', 'parent-3', 3);
      missions.registerCohortMember('coh-3', 'parent-3', 'w3');
      expect(missions.recordCohortChildSettled('w1', 'w1 ok').settledAll).toBe(false);
      expect(missions.recordCohortChildSettled('w3', 'w3 ok').settledAll).toBe(true);
      expect(missions.hasUnsettledCohortForParent('parent-3')).toBe(false);

      // Read-only `goal { action: 'status' }` is exempt from consecutive tool-loop warnings/stops.
      for (let i = 0; i < 20; i++) {
        const loop = missions.recordToolCall('parent-1', 'goal', { action: 'status' });
        expect(loop.action).toBe('ok');
      }
    } finally {
      cleanup();
    }
  });

  it('enforces clientId idempotency, no-progress auto-pause, budget cap, and immediate met when verifyBackend is unset (default Off)', async () => {
    const { db, cleanup } = tempDb();
    try {
      const sent: Array<{ sessionId: string; prompt: string; cid: string }> = [];
      let digest = 'digest-v1';
      const engine = new GoalEngine({
        db,
        sendToSession: async (sessionId, prompt, cid) => {
          sent.push({ sessionId, prompt, cid });
        },
        sessionMeta: () => ({ backend: 'claude', cwd: '/repo' }),
        sessionLive: () => ({ phase: 'idle', pending: [], settings: {} }),
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: () => false,
        sessionChecklist: () => undefined,
        progressFingerprint: async () => digest,
        quotaStatus: () => 'ok',
        launchBlindAudit: async () => {
          throw new Error('Should not launch blind audit when verifyBackend is unset');
        },
      });

      const g = await engine.createGoal('sess-1', 'main', { objective: 'Ship Track A', maxTurns: 5, clientId: 'goal-req-1111' }, 'oskar');
      expect(g.verifyBackend).toBeUndefined();
      expect(g.turnsUsed).toBe(1);
      expect(sent).toHaveLength(1);

      // Same clientId & signature replays cleanly without starting a second Goal.
      const replay = await engine.createGoal('sess-1', 'main', { objective: 'Ship Track A', maxTurns: 5, clientId: 'goal-req-1111' }, 'oskar');
      expect(replay.id).toBe(g.id);
      expect(sent).toHaveLength(1);

      // Conflicting clientId reuse throws 409.
      await expect(
        engine.createGoal('sess-1', 'main', { objective: 'Different objective', maxTurns: 5, clientId: 'goal-req-1111' }, 'oskar'),
      ).rejects.toMatchObject({ status: 409 });

      // Turn 2 (first baseline digest) dispatches; Turn 3 (same digest = stagnant 1) dispatches; Turn 4 (same digest = stagnant 2) auto-pauses!
      await engine.onSessionIdle('sess-1');
      expect(engine.getGoal(g.id)?.turnsUsed).toBe(2);
      await engine.onSessionIdle('sess-1');
      expect(engine.getGoal(g.id)?.turnsUsed).toBe(3);
      await engine.onSessionIdle('sess-1');
      expect(engine.getGoal(g.id)?.status).toBe('paused');
      expect(engine.getGoal(g.id)?.pauseReason).toContain('2 consecutive turns');

      // Resume resets stagnant counter; completing with evidence marks Goal met immediately (no audit launched!).
      digest = 'digest-v2';
      await engine.resumeGoal(g.id, 'oskar');
      const res = engine.handleGoalTool('sess-1', { action: 'complete', evidence: 'All tests green' });
      expect(res.error).toBeUndefined();
      expect(engine.getGoal(g.id)?.status).toBe('met');
    } finally {
      cleanup();
    }
  });

  it('guards opt-in blind Goal verification on quota warning, runs checkpoint audit when ok, and enforces fail-closed verdict parsing', async () => {
    const { db, cleanup } = tempDb();
    try {
      const sent: Array<{ sessionId: string; prompt: string }> = [];
      let codexQuota: 'ok' | 'warning' | 'limited' | 'unknown' = 'warning';
      const launchedAudits: Array<{ goal: GoalRecord; round: number; backend: BackendId }> = [];

      const engine = new GoalEngine({
        db,
        sendToSession: async (sessionId, prompt) => {
          sent.push({ sessionId, prompt });
        },
        sessionMeta: () => ({ backend: 'claude', cwd: '/repo' }),
        sessionLive: () => ({ phase: 'idle', pending: [], settings: {} }),
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: () => false,
        sessionChecklist: () => undefined,
        progressFingerprint: async () => `fp-${sent.length}`,
        quotaStatus: (backend) => (backend === 'codex' ? codexQuota : 'ok'),
        launchBlindAudit: async ({ goal, round, targetBackend }) => {
          launchedAudits.push({ goal, round, backend: targetBackend });
          return { auditorSessionId: `auditor-r${round}`, backend: targetBackend };
        },
      });

      const g = await engine.createGoal(
        'sess-2',
        'main',
        { objective: 'Harden auth', verification: 'All tests pass', maxTurns: 6, verifyBackend: 'codex' },
        'oskar',
      );

      // Quota warning on Codex holds for Oskar instead of silently draining quota!
      const held = engine.handleGoalTool('sess-2', { action: 'complete', evidence: 'Tests pass' });
      expect(held.error).toBeUndefined();
      expect(engine.getGoal(g.id)?.status).toBe('needs_human');
      expect(launchedAudits).toHaveLength(0);

      // Once quota is ok and Oskar resumes, complete -> verifying -> launches blind audit at idle checkpoint.
      codexQuota = 'ok';
      await engine.resumeGoal(g.id, 'oskar');
      engine.handleGoalTool('sess-2', { action: 'complete', evidence: 'Tests pass' });
      expect(engine.getGoal(g.id)?.status).toBe('verifying');

      await engine.onSessionIdle('sess-2');
      expect(launchedAudits).toHaveLength(1);
      expect(engine.getGoal(g.id)?.activeAuditSessionId).toBe('auditor-r1');

      // Round 1 auditor returns changes required -> builder gets wrapped untrusted findings and resumes active.
      await engine.onAuditorTurnEnded('auditor-r1', 'Found edge case in auth.\nVERDICT: CHANGES REQUIRED');
      expect(engine.getGoal(g.id)?.status).toBe('active');
      expect(sent.at(-1)?.prompt).toContain('<<<SUPERSPACE_GOAL_AUDIT_');

      // Round 2 auditor approves -> Goal marked met!
      engine.handleGoalTool('sess-2', { action: 'complete', evidence: 'Fixed edge case' });
      await engine.onSessionIdle('sess-2');
      await engine.onAuditorTurnEnded('auditor-r2', 'Looks solid.\nVERDICT: APPROVED');
      expect(engine.getGoal(g.id)?.status).toBe('met');
      expect(engine.getGoal(g.id)?.audits).toHaveLength(2);
    } finally {
      cleanup();
    }
  });

  it('parses audit verdicts strictly fail-closed, excludes builder prose from host Goal review briefs, and guards audit exit & monotonic UI state', async () => {
    expect(parseAuditVerdict('All good.\nVERDICT: APPROVED')).toBe('approved');
    expect(parseAuditVerdict('**Verdict: Approved.**')).toBe('approved');
    expect(parseAuditVerdict('VERDICT: APPROVED WITH BLOCKERS')).toBe('changes_required');
    expect(parseAuditVerdict('VERDICT: APPROVED\nVERDICT: CANNOT TELL')).toBe('changes_required');
    expect(parseAuditVerdict('Looks mostly okay, maybe ship it')).toBe('changes_required');
    expect(parseAuditVerdict('VERDICT: CHANGES REQUIRED\n- fix bug')).toBe('changes_required');

    const wrapped = wrapGoalAuditFindings('codex', 1, 'Fix race condition');
    expect(wrapped).toContain('untrusted review findings');
    expect(wrapped).toContain('Fix race condition');
    expect(isHostGeneratedEnvelope(wrapped)).toBe(true);
    expect(isHostGeneratedEnvelope('[Superspace Goal Continuation — turn 2/10]\nObjective: x')).toBe(true);

    const brief = buildReviewBrief({
      cwd: '/repo',
      scope: 'proposal',
      entries: [{ id: 'a1', kind: 'assistant', text: 'Proposed plan should NOT leak' }],
      hostGoalBrief: {
        objective: 'Ship Goal mode',
        verification: 'typecheck and vitest pass',
        constraints: 'zero API keys',
        round: 1,
      },
    });
    expect(brief.brief).toContain('User’s Goal Contract (verification round 1):');
    expect(brief.brief).toContain('VERDICT: APPROVED');
    expect(brief.brief).not.toContain('Proposed plan should NOT leak');

    // Auditor exit and blocked builder gates move Goal cleanly to needs_human without dispatching to builder.
    const { db, cleanup } = tempDb();
    try {
      const sent: string[] = [];
      let needsHuman = false;
      const engine = new GoalEngine({
        db,
        sendToSession: async (_sid, prompt) => {
          sent.push(prompt);
        },
        sessionMeta: () => ({ backend: 'claude', cwd: '/repo' }),
        sessionLive: () => ({ phase: 'idle', pending: [], settings: {} }),
        sessionNeedsHuman: () => needsHuman,
        hasUnsettledWorkers: () => false,
        sessionChecklist: () => undefined,
        progressFingerprint: async () => `fp-${sent.length}`,
        quotaStatus: () => 'ok',
        launchBlindAudit: async ({ round, targetBackend }) => ({
          auditorSessionId: `aud-exit-${round}`,
          backend: targetBackend,
        }),
      });
      const g = await engine.createGoal('sess-exit', 'main', { objective: 'Test audit exit', verifyBackend: 'codex' }, 'oskar');
      engine.handleGoalTool('sess-exit', { action: 'complete', evidence: 'Done' });
      await engine.onSessionIdle('sess-exit');
      expect(engine.getGoal(g.id)?.activeAuditSessionId).toBe('aud-exit-1');

      // Auditor crashes/exits without a turn -> activeAuditSessionId cleared & needs_human.
      engine.onAuditorExited('aud-exit-1');
      expect(engine.getGoal(g.id)?.activeAuditSessionId).toBeUndefined();
      expect(engine.getGoal(g.id)?.status).toBe('needs_human');

      // Resume -> round 2 audit returns changes_required while builder needs human -> holds instead of sending!
      await engine.resumeGoal(g.id, 'oskar');
      engine.handleGoalTool('sess-exit', { action: 'complete', evidence: 'Done again' });
      await engine.onSessionIdle('sess-exit');
      const sentBefore = sent.length;
      needsHuman = true;
      await engine.onAuditorTurnEnded('aud-exit-2', 'VERDICT: CHANGES REQUIRED');
      expect(sent.length).toBe(sentBefore);
      expect(engine.getGoal(g.id)?.status).toBe('needs_human');

      // Monotonic Goal UI store ignores stale older revision updates and stale delayed `{ goal: null }` fetches.
      const latest = engine.getGoal(g.id)!;
      applyGoalEvent({ sessionId: latest.sessionId, goal: latest });
      applyGoalEvent({ sessionId: latest.sessionId, goal: { ...latest, revision: Math.max(0, latest.revision - 1), status: 'active' } });
      expect(goalsStore.get().bySession[latest.sessionId]?.revision).toBe(latest.revision);
      expect(goalsStore.get().bySession[latest.sessionId]?.status).toBe('needs_human');
      // Delayed HTTP hydration with an older fetchEpoch must NEVER erase an SSE-delivered Goal.
      applyGoalEvent({ sessionId: latest.sessionId, goal: null }, { fetchEpoch: 0 });
      expect(goalsStore.get().bySession[latest.sessionId]?.id).toBe(latest.id);
    } finally {
      cleanup();
    }
  });

  it('prevents stale auditor certification across pause/resume, preserves Goal contract under heavy diff truncation, and recovers maxTurns=1 lost dispatches with fresh CIDs', async () => {
    // 1. Review truncation with 300 long-path files MUST preserve Oskar's Goal contract & VERDICT instruction.
    const hugeFiles = Array.from({ length: 300 }, (_, i) => ({
      path: `packages/very/deeply/nested/module_${i}/subcomponent_${i}/implementation_file_${i}.ts`,
      status: 'modified' as const,
      added: 5,
      removed: 2,
      binary: false,
      hunks: [],
    }));
    const hugeBrief = buildReviewBrief({
      cwd: '/repo',
      scope: 'working-tree',
      changes: { git: true, files: hugeFiles, more: false, stateToken: 'tok-huge' },
      entries: [],
      hostGoalBrief: {
        objective: 'PRESERVE_THIS_OBJECTIVE_MARKER',
        verification: 'PRESERVE_THIS_VERIFICATION_MARKER',
        constraints: 'PRESERVE_THIS_CONSTRAINT_MARKER',
        round: 1,
      },
    });
    expect(hugeBrief.brief).toContain('PRESERVE_THIS_OBJECTIVE_MARKER');
    expect(hugeBrief.brief).toContain('PRESERVE_THIS_VERIFICATION_MARKER');
    expect(hugeBrief.brief).toContain('VERDICT: APPROVED');

    // 2. Pause + Resume while auditor is still running keeps status='verifying' (no new builder turn);
    //    and once an auditor is superseded, its late APPROVED verdict can never certify a newer checkpoint.
    const { db, cleanup } = tempDb();
    try {
      const sentCids: string[] = [];
      let auditorPhase: 'working' | 'idle' = 'working';
      const engine = new GoalEngine({
        db,
        sendToSession: async (_sid, _prompt, cid, assertBeforeWrite) => {
          assertBeforeWrite?.();
          sentCids.push(cid);
        },
        deliveryState: () => 'lost',
        sessionMeta: () => ({ backend: 'claude', cwd: '/repo' }),
        sessionLive: (sid) =>
          sid.startsWith('aud-stale')
            ? { phase: auditorPhase, pending: [], settings: {} }
            : { phase: 'idle', pending: [], settings: {} },
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: () => false,
        sessionChecklist: () => undefined,
        progressFingerprint: async () => `fp-${sentCids.length}`,
        quotaStatus: () => 'ok',
        launchBlindAudit: async ({ round, targetBackend, assertBeforeLaunch }) => {
          assertBeforeLaunch?.();
          return { auditorSessionId: `aud-stale-${round}`, backend: targetBackend };
        },
      });

      const g = await engine.createGoal('sess-stale', 'main', { objective: 'Guard audit', verifyBackend: 'codex' }, 'oskar');
      engine.handleGoalTool('sess-stale', { action: 'complete', evidence: 'Checkpoint 1' });
      await engine.onSessionIdle('sess-stale');
      expect(engine.getGoal(g.id)?.activeAuditSessionId).toBe('aud-stale-1');

      // Pause while auditing, then resume while auditor is STILL working -> stays 'verifying', zero extra builder sends.
      const sendsBeforeResume = sentCids.length;
      engine.pauseGoal(g.id, 'oskar');
      const resumedVerifying = await engine.resumeGoal(g.id, 'oskar');
      expect(resumedVerifying.status).toBe('verifying');
      expect(sentCids.length).toBe(sendsBeforeResume);

      // Pause again, auditor finishes/idles, resume -> old auditor superseded, returns to 'active'.
      engine.pauseGoal(g.id, 'oskar');
      auditorPhase = 'idle';
      await engine.resumeGoal(g.id, 'oskar');
      expect(engine.getGoal(g.id)?.status).toBe('active');
      // Late APPROVED from old aud-stale-1 MUST NOT mark Goal met!
      await engine.onAuditorTurnEnded('aud-stale-1', 'VERDICT: APPROVED');
      expect(engine.getGoal(g.id)?.status).not.toBe('met');

      // 3. Pending-dispatch recovery on maxTurns=1 delivers with a FRESH CID without double-charging turns!
      const g1 = await engine.createGoal('sess-rec', 'main', { objective: 'One turn goal', maxTurns: 1 }, 'oskar');
      // Simulate crash leaving pending_dispatch_cid set on turn 1 of maxTurns=1.
      db.sql.prepare("UPDATE goals SET pending_dispatch_cid = 'lost-cid-1' WHERE id = ?").run(g1.id);
      const countBefore = sentCids.length;
      await engine.onSessionIdle('sess-rec');
      expect(sentCids.length).toBe(countBefore + 1);
      expect(sentCids.at(-1)).not.toBe('lost-cid-1');
      expect(engine.getGoal(g1.id)?.turnsUsed).toBe(1);

      // 4. Interrupted `launching:` sentinel on maxTurns=1 reconciles on idle or resume without stranding!
      const gCrash = await engine.createGoal('sess-crash', 'main', { objective: 'Verify crash', maxTurns: 1, verifyBackend: 'codex' }, 'oskar');
      engine.handleGoalTool('sess-crash', { action: 'complete', evidence: 'Done on turn 1' });
      db.sql
        .prepare("UPDATE goals SET active_audit_session_id = 'launching:crashed-1', verify_rounds_used = 1 WHERE id = ?")
        .run(gCrash.id);
      await engine.onSessionIdle('sess-crash');
      expect(engine.getGoal(gCrash.id)?.activeAuditSessionId).toBe('aud-stale-1');
      expect(engine.getGoal(gCrash.id)?.verifyRoundsUsed).toBe(1);

      // Interrupted sentinel while paused on maxTurns=1 still allows Resume to recover into verifying.
      engine.pauseGoal(gCrash.id, 'oskar');
      db.sql
        .prepare("UPDATE goals SET active_audit_session_id = 'launching:crashed-2', verify_rounds_used = 1 WHERE id = ?")
        .run(gCrash.id);
      const recoveredVerifying = await engine.resumeGoal(gCrash.id, 'oskar');
      expect(recoveredVerifying.status).toBe('verifying');
      expect(recoveredVerifying.activeAuditSessionId).toBe('aud-stale-1');
    } finally {
      cleanup();
    }
  });
});

describe('Antigravity parity: live pulse telemetry, non-swallowing narration, and CSS tokens', () => {
  it('formats elapsed durations cleanly with second-level granularity (Xm Ys)', () => {
    expect(formatElapsed(0)).toBeUndefined();
    expect(formatElapsed(999)).toBeUndefined();
    expect(formatElapsed(35_000)).toBe('35s');
    expect(formatElapsed(120_000)).toBe('2m');
    expect(formatElapsed(154_000)).toBe('2m 34s');
    expect(formatElapsed(3_900_000)).toBe('1h 5m');
    expect(workedFor(154_000, false, 4)).toBe('Worked for 2m 34s · 4 steps');
    expect(workedFor(35_000, true, 2)).toBe('Working · 35s · 2 steps');
  });

  it('keeps mid-turn assistant narration, subagents, and artifacts unfolded while folding contiguous tool stretches and suppressing redundant inline TodoWrite', () => {
    const entries: Entry[] = [
      { id: 'u1', kind: 'user', text: 'Ship the fix', images: 0, ts: '2026-12-08T10:00:00.000Z' },
      { id: 'th1', kind: 'thinking', text: 'Inspecting files', ts: '2026-12-08T10:00:01.000Z' },
      { id: 't1', kind: 'tool-use', toolUseId: 'tu1', name: 'Read', input: { file_path: 'a.ts' }, ts: '2026-12-08T10:00:02.000Z' },
      { id: 'r1', kind: 'tool-result', toolUseId: 'tu1', text: 'ok', isError: false, images: 0, truncated: false },
      { id: 'todo1', kind: 'tool-use', toolUseId: 'tu-todo', name: 'TodoWrite', input: { todos: [{ content: 'Fix', status: 'in_progress' }] }, ts: '2026-12-08T10:00:03.000Z' },
      { id: 'rtodo1', kind: 'tool-result', toolUseId: 'tu-todo', text: 'ok', isError: false, images: 0, truncated: false },
      { id: 'a1', kind: 'assistant', text: 'Found the issue in a.ts — editing now.', ts: '2026-12-08T10:00:05.000Z' },
      { id: 't2', kind: 'tool-use', toolUseId: 'tu2', name: 'Edit', input: { file_path: 'a.ts' }, ts: '2026-12-08T10:00:06.000Z' },
      { id: 'r2', kind: 'tool-result', toolUseId: 'tu2', text: 'ok', isError: false, images: 0, truncated: false },
      { id: 'sub1', kind: 'tool-use', toolUseId: 'tu-sub', name: 'mcp__superspace__start_session', input: { title: 'Auditor' }, ts: '2026-12-08T10:00:08.000Z' },
      { id: 'rsub1', kind: 'tool-result', toolUseId: 'tu-sub', text: 'started', isError: false, images: 0, truncated: false },
      { id: 'art1', kind: 'tool-use', toolUseId: 'tu-art', name: 'mcp__superspace__present_artifact', input: { title: 'Report' }, ts: '2026-12-08T10:00:09.000Z' },
      { id: 'rart1', kind: 'tool-result', toolUseId: 'tu-art', text: 'ok', isError: false, images: 0, truncated: false },
      { id: 'a2', kind: 'assistant', text: 'All done and verified.', ts: '2026-12-08T10:00:12.000Z' },
    ];

    const { rows } = toRows(entries, false, { suppressInlineSteps: true });
    // Mid-turn assistant update, child worker spawn, artifact, and final reply all stay unfolded!
    expect(rows.some((r) => r.kind === 'entry' && r.entry.id === 'a1')).toBe(true);
    expect(rows.some((r) => r.kind === 'entry' && r.entry.id === 'sub1')).toBe(true);
    expect(rows.some((r) => r.kind === 'entry' && r.entry.id === 'art1')).toBe(true);
    expect(rows.some((r) => r.kind === 'entry' && r.entry.id === 'a2')).toBe(true);
    // Redundant TodoWrite is suppressed when the pinned Steps strip is active.
    const allIds = rows.flatMap((r) => (r.kind === 'entry' ? [r.entry.id] : r.kind === 'fold' ? r.entries.map((e) => e.id) : []));
    expect(allIds).not.toContain('todo1');
    // Contiguous tool stretches around narration still fold cleanly (2 separate folds).
    const folds = rows.filter((r) => r.kind === 'fold');
    expect(folds).toHaveLength(2);
    expect(folds[0].id).toBe('fold:turn:u1');
    expect(folds[1].id).toBe('fold:turn:u1:1');
  });

  it('tracks live timers, bounded thought preview, focus, and in-flight active tools across Claude, Codex, and Antigravity', () => {
    // 1. Claude
    const claude = initialState();
    reduce(claude, { t: 1000, dir: 'in', msg: { type: 'user', message: { content: 'Inspect' } } });
    expect(publicState(claude).turnStartedAt).toBe(1000);
    reduce(claude, {
      t: 1500,
      dir: 'out',
      msg: { type: 'stream_event', event: { type: 'content_block_delta', delta: { type: 'thinking_delta', thinking: 'Checking auth flow' } } },
    });
    expect(publicState(claude).thoughtPreview).toBe('Checking auth flow');
    expect(publicState(claude).phaseStartedAt).toBe(1500);
    reduce(claude, {
      t: 2000,
      dir: 'out',
      msg: { type: 'stream_event', event: { type: 'content_block_start', content_block: { type: 'tool_use', id: 'tu-c1', name: 'Bash', input: { command: 'npm test' } } } },
    });
    expect(publicState(claude).activeTools).toEqual([{ id: 'tu-c1', name: 'Bash', summary: 'npm test', startedAt: 2000 }]);
    // Queuing a follow-up message mid-turn preserves the running turn's timer and active tools.
    reduce(claude, { t: 2200, dir: 'in', msg: { type: 'user', message: { content: 'Queued follow-up' } } });
    expect(publicState(claude).turnStartedAt).toBe(1000);
    expect(publicState(claude).activeTools).toEqual([{ id: 'tu-c1', name: 'Bash', summary: 'npm test', startedAt: 2000 }]);
    reduce(claude, {
      t: 2500,
      dir: 'out',
      msg: { type: 'user', message: { content: [{ type: 'tool_result', tool_use_id: 'tu-c1', content: 'ok' }] } },
    });
    expect(publicState(claude).activeTools).toBeUndefined();
    reduce(claude, { t: 3000, dir: 'out', msg: { type: 'result', subtype: 'success' } });
    expect(publicState(claude).turnStartedAt).toBeUndefined();
    expect(publicState(claude).thoughtPreview).toBeUndefined();

    // 2. Codex
    const codex = codexInitialState();
    codexReduce(codex, { t: 10_000, dir: 'in', msg: { type: 'user', message: { content: 'Audit' } } });
    codexReduce(codex, { t: 10_200, dir: 'out', msg: { method: 'item/reasoning/summaryTextDelta', params: { delta: 'Tracing RPC state' } } });
    expect(publicState(codex).thoughtPreview).toBe('Tracing RPC state');
    codexReduce(codex, { t: 10_500, dir: 'out', msg: { method: 'item/started', params: { item: { id: 'cmd-1', type: 'commandExecution', command: 'npm run typecheck' } } } });
    expect(publicState(codex).activeTools).toEqual([{ id: 'cmd-1', name: 'Command', summary: 'npm run typecheck', startedAt: 10_500 }]);
    codexReduce(codex, { t: 11_000, dir: 'out', msg: { method: 'item/completed', params: { item: { id: 'cmd-1', type: 'commandExecution' } } } });
    expect(publicState(codex).activeTools).toBeUndefined();
    codexReduce(codex, { t: 11_500, dir: 'out', msg: { method: 'turn/completed', params: { turn: { status: 'completed' } } } });
    expect(publicState(codex).turnStartedAt).toBeUndefined();

    // 3. Antigravity ACP
    const acp = acpInitialState();
    acpReduce(acp, { t: 20_000, dir: 'in', msg: { type: 'user', message: { content: 'Build' } } });
    acpReduce(acp, {
      t: 20_200,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'agent_thought_chunk', content: { type: 'text', text: 'Planning edits' } } } },
    });
    expect(publicState(acp).thoughtPreview).toBe('Planning edits');
    acpReduce(acp, {
      t: 20_400,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call', toolCallId: 'f1', name: 'update_focus', rawInput: { focus: 'Verifying live UI' } } } },
    });
    expect(publicState(acp).focus).toBe('Verifying live UI');
    // update_focus does not clutter activeTools
    expect(publicState(acp).activeTools).toBeUndefined();
    acpReduce(acp, {
      t: 20_600,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call', toolCallId: 'tc1', name: 'run_command', title: 'Run vitest', status: 'in_progress' } } },
    });
    expect(publicState(acp).activeTools).toEqual([{ id: 'tc1', name: 'run_command', summary: 'Run vitest', startedAt: 20_600 }]);
    acpReduce(acp, {
      t: 21_000,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call_update', toolCallId: 'tc1', status: 'completed' } } },
    });
    expect(publicState(acp).activeTools).toBeUndefined();
    acpReduce(acp, { t: 22_000, dir: 'out', msg: { type: 'acp_turn_done', stopReason: 'end_turn' } });
    expect(publicState(acp).focus).toBeUndefined();
    expect(publicState(acp).turnStartedAt).toBeUndefined();
  });

  it('defines --warn in tokens.css and avoids undefined --danger in live.css', () => {
    const tokens = readFileSync(join(process.cwd(), 'web/src/styles/tokens.css'), 'utf8');
    const live = readFileSync(join(process.cwd(), 'web/src/styles/live.css'), 'utf8');
    expect((tokens.match(/--warn\s*:/g) ?? []).length).toBeGreaterThanOrEqual(3);
    expect(live).not.toContain('var(--danger)');
  });

  it('exposes queued follow-ups while working, formats line-level diff comments, converts file:// links safely, and unifies Antigravity naming', () => {
    // 1. Queued follow-up messages exposed while working and cleared on echo/result
    const s = initialState();
    reduce(s, { t: 1000, dir: 'in', cid: 'c1', msg: { type: 'user', uuid: 'u1', message: { content: 'First' } } });
    reduce(s, { t: 1100, dir: 'out', msg: { type: 'user', isReplay: true, uuid: 'u1' } });
    expect(publicState(s).queued).toBeUndefined();
    reduce(s, { t: 1200, dir: 'in', cid: 'c2', msg: { type: 'user', uuid: 'u2', message: { content: 'Queued follow-up' } } });
    expect(publicState(s).queued).toEqual([{ text: 'Queued follow-up', cid: 'c2', at: 1200 }]);
    reduce(s, { t: 1500, dir: 'out', msg: { type: 'result', subtype: 'success' } });
    expect(publicState(s).queued).toBeUndefined();

    // 2. Line-level diff review comment formatting & sanitization
    const note = formatReviewComment({
      path: 'web/src/Live.tsx',
      scopeLabel: 'Working tree',
      snapshotRef: 'abc1234',
      lineNumber: 42,
      lineSide: 'new',
      lineSnippet: 'const x = `foo`;\nbar',
      comment: 'Handle null case',
    });
    expect(note).toBe("Review note on `web/src/Live.tsx:42` [Working tree · abc1234]:\n> const x = 'foo'; bar\nHandle null case");

    // 3. Safe file:// links turn into non-navigating copy chips while uppercase/malformed file: and javascript: stay stripped
    expect(parseSafeFileHref('file:///Users/demo/superspace/web/src/Live.tsx#L48-L61')).toBe('/Users/demo/superspace/web/src/Live.tsx:48-61');
    expect(parseSafeFileHref('file:///bad\x00path')).toBeUndefined();
    expect(parseSafeFileHref('file:////server/share/doc.md')).toBeUndefined();
    expect(parseSafeFileHref('file:///%2Fserver/share/doc.md')).toBeUndefined();
    const html = markdownToHtml('[Live.tsx](file:///Users/demo/superspace/web/src/Live.tsx#L48-L61) [unc](file:////server/share/doc.md) [upper](FILE:///etc/passwd) [rel](file:/etc/hosts) [xss](javascript:alert(1))');
    expect(html).toContain('class="md-file-chip"');
    expect(html).toContain('data-file-copy="/Users/demo/superspace/web/src/Live.tsx:48-61"');
    expect(html).not.toContain('//server/share');
    expect(html).not.toMatch(/<a\b/);
    expect(html).not.toMatch(/href="file:/i);
    expect(html).not.toContain('javascript:');

    // 4. Unified Antigravity naming
    expect(backendLabel('antigravity')).toBe('Antigravity');
  });
});
