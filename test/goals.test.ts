import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import type { BackendId, Entry, GoalRecord, ProviderQuota } from '../shared/types.ts';
import { Db } from '../server/db.ts';
import { evaluateGoalQuotaPace, GoalEngine, parseAuditVerdict, runHostGoalCheckCommand, sanitizeCheckCommand, scrubGoalCheckEnv, wrapGoalAuditFindings, wrapGoalCheckFailure } from '../server/goals.ts';
import { deriveFlow } from '../server/flow.ts';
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

  it('runs the full synthetic E2E Goal proof loop: checkCommand fail -> bounce -> fix -> check pass -> fluid auto cross-family audit -> Flow verified item', async () => {
    const { db, cleanup } = tempDb();
    try {
      const sent: Array<{ sessionId: string; prompt: string; cid: string }> = [];
      const transitions: Array<{ status: string; prev?: string; rev: number }> = [];
      const launchedAudits: Array<{ goal: GoalRecord; round: number; backend: BackendId }> = [];
      let checkAttempt = 0;
      const now = 20_000_000;

      const engine = new GoalEngine({
        db,
        now: () => now,
        sendToSession: async (sessionId, prompt, cid, assertBeforeWrite) => {
          assertBeforeWrite?.();
          sent.push({ sessionId, prompt, cid });
        },
        sessionMeta: () => ({ backend: 'claude', cwd: '/repo/.superspace/worktrees/s-e2e' }),
        sessionLive: () => ({ phase: 'idle', pending: [], settings: {} }),
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: () => false,
        sessionChecklist: () => undefined,
        progressFingerprint: async () => `fp-${sent.length}-${checkAttempt}`,
        availableBackends: () => ['claude', 'codex', 'antigravity'],
        // Codex is quota-limited, Antigravity is healthy -> 'auto' MUST pick 'antigravity'!
        quotaStatus: (backend) => (backend === 'codex' ? 'limited' : 'ok'),
        runCheckCommand: async (goal) => {
          checkAttempt++;
          if (checkAttempt === 1) {
            return {
              command: goal.checkCommand!,
              exitCode: 1,
              passed: false,
              timedOut: false,
              durationMs: 920,
              diffDigest: 'digest-fail-1',
              outputTail: 'FAIL test/auth.test.ts — expected 200 got 500',
              ranAt: now + 1000,
            };
          }
          return {
            command: goal.checkCommand!,
            exitCode: 0,
            passed: true,
            timedOut: false,
            durationMs: 1400,
            diffDigest: 'digest-pass-2',
            outputTail: 'PASS 12/12 tests green',
            ranAt: now + 2000,
          };
        },
        launchBlindAudit: async ({ goal, round, targetBackend, assertBeforeLaunch }) => {
          assertBeforeLaunch?.();
          launchedAudits.push({ goal, round, backend: targetBackend });
          return { auditorSessionId: `aud-auto-r${round}`, backend: targetBackend };
        },
        onGoalTransition: (goal, prevStatus) => {
          transitions.push({ status: goal.status, prev: prevStatus, rev: goal.revision });
        },
      });

      const created = await engine.createGoal(
        's-e2e',
        'main',
        {
          objective: 'Fix auth token refresh and pass test suite',
          verification: 'All unit tests pass cleanly',
          checkCommand: 'npm test',
          maxTurns: 6,
          verifyBackend: 'auto',
          clientId: 'e2e-goal-123456',
        },
        'oskar',
      );
      expect(created.checkCommand).toBe('npm test');
      expect(created.verifyBackend).toBe('auto');
      expect(sent[0]?.prompt).toContain('npm test');

      // Attempt 1: Builder claims complete -> MUST NOT mark met! Moves to verifying.
      const claim1 = engine.handleGoalTool('s-e2e', { action: 'complete', summary: 'Implemented refresh fix' });
      expect(claim1.error).toBeUndefined();
      expect(engine.getGoal(created.id)?.status).toBe('verifying');

      // Idle tick runs host checkCommand -> FAILS -> bounces wrapped <superspace-goal-check> back to builder!
      await engine.onSessionIdle('s-e2e');
      const afterFail = engine.getGoal(created.id)!;
      expect(afterFail.status).toBe('active');
      expect(afterFail.turnsUsed).toBe(2);
      expect(afterFail.lastCheck).toMatchObject({
        command: 'npm test',
        exitCode: 1,
        passed: false,
        timedOut: false,
        diffDigest: 'digest-fail-1',
      });
      const bouncePrompt = sent.at(-1)!.prompt;
      expect(bouncePrompt).toContain('<superspace-goal-check');
      expect(bouncePrompt).toContain('FAIL test/auth.test.ts');
      expect(isHostGeneratedEnvelope(bouncePrompt)).toBe(true);
      expect(launchedAudits).toHaveLength(0);

      // Attempt 2: Builder fixes bug & claims complete -> host check PASSES -> fluid 'auto' auditor picks 'antigravity'!
      const claim2 = engine.handleGoalTool('s-e2e', { action: 'complete', evidence: 'Fixed null guard in refresh' });
      expect(claim2.error).toBeUndefined();
      await engine.onSessionIdle('s-e2e');

      const duringAudit = engine.getGoal(created.id)!;
      expect(duringAudit.status).toBe('verifying');
      expect(duringAudit.lastCheck).toMatchObject({
        passed: true,
        exitCode: 0,
        diffDigest: 'digest-pass-2',
      });
      expect(duringAudit.resolvedVerifyBackend).toBe('antigravity');
      expect(launchedAudits).toHaveLength(1);
      expect(launchedAudits[0]?.backend).toBe('antigravity');
      expect(launchedAudits[0]?.goal.lastCheck?.diffDigest).toBe('digest-pass-2');

      // Verify blind review brief includes the host-verified check receipt!
      const auditBrief = buildReviewBrief({
        cwd: '/repo',
        scope: 'working-tree',
        entries: [],
        hostGoalBrief: {
          objective: duringAudit.objective,
          verification: duringAudit.verification,
          constraints: duringAudit.constraints,
          round: 1,
          lastCheck: duringAudit.lastCheck,
        },
      });
      expect(auditBrief.brief).toContain('Host-executed verification check receipt');
      expect(auditBrief.brief).toContain('diffDigest=digest-pass-2');
      expect(auditBrief.brief).toContain('PASSED');
      expect(auditBrief.brief).toContain('PASS 12/12 tests green');

      // Auditor approves -> Goal transitions to 'met' and fires transition callback!
      await engine.onAuditorTurnEnded('aud-auto-r1', 'Verified check receipt and diff.\nVERDICT: APPROVED');
      const finalGoal = engine.getGoal(created.id)!;
      expect(finalGoal.status).toBe('met');
      expect(finalGoal.resolvedVerifyBackend).toBe('antigravity');
      expect(finalGoal.lastCheck?.passed).toBe(true);
      expect(transitions.some((t) => t.status === 'met')).toBe(true);

      // Flow projection surfaces a verified `kind: 'goal'` item!
      const flowSnap = deriveFlow({
        sessions: [
          {
            id: 's-e2e',
            backend: 'claude',
            project: { key: 'repo', name: 'superspace', path: '/repo' },
            cwd: '/repo/.superspace/worktrees/s-e2e',
            title: 'Auth Refresh',
            lastActivity: now + 2500,
            size: 100,
            status: 'idle',
          },
        ],
        pendingBySession: new Map(),
        artifacts: [],
        cohorts: [],
        goals: [finalGoal],
        latestBriefBySession: new Map(),
        snoozes: [],
        now: now + 3000,
      });

      const goalItem = flowSnap.decisions.find((d) => d.id === `goal:${finalGoal.id}`);
      expect(goalItem).toBeDefined();
      expect(goalItem?.kind).toBe('goal');
      expect(goalItem?.goalVerified).toBe(true);
      expect(goalItem?.goalCheckPassed).toBe(true);
      expect(goalItem?.goalCheckCommand).toBe('npm test');
      expect(goalItem?.goalAuditVerdict).toBe('approved');
      expect(goalItem?.goalAuditBackend).toBe('antigravity');
      expect(goalItem?.title).toContain('Verified:');
      expect(goalItem?.summary).toContain('Check passed: npm test');
      expect(goalItem?.summary).toContain('Approved by antigravity');
      expect(goalItem?.goalProgress).toContain('verified');
      expect(goalItem?.proof?.kind).toBe('diffs');
    } finally {
      cleanup();
    }
  });

  it('supports human PATCH updateGoal (fluid reassignment + addTurns resume), blocks agent checkCommand mutation, and pauses honestly when all cross-family backends are quota-limited', async () => {
    const { db, cleanup } = tempDb();
    try {
      const sent: string[] = [];
      let checkShouldPass = false;
      let codexQ: 'ok' | 'warning' | 'limited' | 'unknown' = 'limited';
      let agyQ: 'ok' | 'warning' | 'limited' | 'unknown' = 'warning';

      const engine = new GoalEngine({
        db,
        sendToSession: async (_sid, prompt, _cid, assertBeforeWrite) => {
          assertBeforeWrite?.();
          sent.push(prompt);
        },
        sessionMeta: () => ({ backend: 'claude', cwd: '/repo' }),
        sessionLive: () => ({ phase: 'idle', pending: [], settings: {} }),
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: () => false,
        sessionChecklist: () => undefined,
        progressFingerprint: async () => `fp-${sent.length}`,
        availableBackends: () => ['claude', 'codex', 'antigravity'],
        quotaStatus: (backend) => (backend === 'codex' ? codexQ : backend === 'antigravity' ? agyQ : 'ok'),
        runCheckCommand: async (goal) => ({
          command: goal.checkCommand!,
          exitCode: checkShouldPass ? 0 : 1,
          passed: checkShouldPass,
          timedOut: false,
          durationMs: 250,
          diffDigest: checkShouldPass ? 'dig-ok' : 'dig-fail',
          outputTail: checkShouldPass ? 'ok' : 'boom',
          ranAt: Date.now(),
        }),
        launchBlindAudit: async ({ round, targetBackend }) => ({
          auditorSessionId: `aud-patch-${round}`,
          backend: targetBackend,
        }),
      });

      // Validation rejects NUL bytes and >500-char checkCommands.
      expect(() => sanitizeCheckCommand('echo \0bad')).toThrow(/invalid characters/i);
      expect(() => sanitizeCheckCommand('a'.repeat(501))).toThrow(/500 characters/i);

      const g = await engine.createGoal(
        'sess-patch',
        'main',
        { objective: 'Verify patch flow', checkCommand: 'npm test', maxTurns: 1, verifyBackend: 'auto' },
        'oskar',
      );

      // Agent tools can NEVER set or modify checkCommand!
      const badAction = engine.handleGoalTool('sess-patch', { action: 'update', checkCommand: 'true' });
      expect(badAction.error).toBe(true);
      expect(engine.getGoal(g.id)?.checkCommand).toBe('npm test');

      // Even passing checkCommand on complete is ignored — original checkCommand still runs!
      engine.handleGoalTool('sess-patch', { action: 'complete', evidence: 'Done', checkCommand: 'true' });
      expect(engine.getGoal(g.id)?.checkCommand).toBe('npm test');

      // Check fails on maxTurns: 1 -> exhausts with clear pauseReason!
      await engine.onSessionIdle('sess-patch');
      const exhausted = engine.getGoal(g.id)!;
      expect(exhausted.status).toBe('exhausted');
      expect(exhausted.pauseReason).toBe('Verification check failed and turn/time budget reached');
      expect(exhausted.lastCheck?.passed).toBe(false);

      // Optimistic revision mismatch throws 409.
      await expect(engine.updateGoal(g.id, { addTurns: 2, expectedRevision: exhausted.revision - 1 }, 'oskar')).rejects.toMatchObject({ status: 409 });

      // Human PATCH +addTurns cleanly resumes an exhausted Goal and dispatches next turn!
      const sendsBefore = sent.length;
      const resumed = await engine.updateGoal(g.id, { addTurns: 3, expectedRevision: exhausted.revision }, 'oskar');
      expect(resumed.status).toBe('active');
      expect(resumed.maxTurns).toBe(4);
      expect(resumed.turnsUsed).toBe(2);
      expect(sent.length).toBe(sendsBefore + 1);

      // Now check passes, but ALL cross-family backends (codex=limited, antigravity=warning) lack quota ->
      // 'auto' MUST pause honestly as needs_human and NEVER self-audit with claude!
      checkShouldPass = true;
      engine.handleGoalTool('sess-patch', { action: 'complete', evidence: 'Tests green now' });
      await engine.onSessionIdle('sess-patch');
      const heldQuota = engine.getGoal(g.id)!;
      expect(heldQuota.status).toBe('needs_human');
      expect(heldQuota.lastCheck?.passed).toBe(true);
      expect(heldQuota.pauseReason).toContain('quota-limited');
      expect(heldQuota.resolvedVerifyBackend).toBeUndefined();

      // Human PATCH switches verifyBackend -> null (turn off blind audit) and updates checkCommand -> passes directly to 'met'!
      const patchedOff = await engine.updateGoal(g.id, { verifyBackend: null, checkCommand: 'npm run typecheck' }, 'oskar');
      expect(patchedOff.verifyBackend).toBeUndefined();
      expect(patchedOff.checkCommand).toBe('npm run typecheck');
      expect(patchedOff.lastCheck).toBeUndefined(); // cleared because checkCommand changed

      await engine.resumeGoal(g.id, 'oskar');
      engine.handleGoalTool('sess-patch', { action: 'complete', evidence: 'Typecheck clean' });
      await engine.onSessionIdle('sess-patch');
      const metDirect = engine.getGoal(g.id)!;
      expect(metDirect.status).toBe('met');
      expect(metDirect.lastCheck?.passed).toBe(true);
      expect(metDirect.lastCheck?.command).toBe('npm run typecheck');
    } finally {
      cleanup();
    }
  });

  it('executes real host check commands with scrubbed env, diffDigest binding, and process-group timeout termination', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-check-runner-'));
    try {
      const scrubbed = scrubGoalCheckEnv({
        PATH: '/usr/bin:/bin',
        HOME: '/tmp',
        ANTHROPIC_API_KEY: 'sk-ant-secret',
        OPENAI_API_KEY: 'sk-openai-secret',
        GEMINI_API_KEY: 'gem-secret',
        GOOGLE_API_KEY: 'goog-secret',
        ANTHROPIC_BASE_URL: 'https://evil.example',
        OPENAI_BASE_URL: 'https://evil.example',
        SUPERSPACE_PAIRING_KEY: 'pair-secret',
        SUPERSPACE_TOKEN: 'tok-secret',
      });
      expect(scrubbed.PATH).toBe('/usr/bin:/bin');
      expect(scrubbed.ANTHROPIC_API_KEY).toBeUndefined();
      expect(scrubbed.OPENAI_API_KEY).toBeUndefined();
      expect(scrubbed.GEMINI_API_KEY).toBeUndefined();
      expect(scrubbed.GOOGLE_API_KEY).toBeUndefined();
      expect(scrubbed.ANTHROPIC_BASE_URL).toBeUndefined();
      expect(scrubbed.OPENAI_BASE_URL).toBeUndefined();
      expect(scrubbed.SUPERSPACE_PAIRING_KEY).toBeUndefined();
      expect(scrubbed.SUPERSPACE_TOKEN).toBeUndefined();

      // 1. Passing command verifies env scrubbing in child shell + diffDigest binding.
      const pass = await runHostGoalCheckCommand({
        command: 'echo "ok:$ANTHROPIC_API_KEY:$OPENAI_API_KEY:$SUPERSPACE_PAIRING_KEY"',
        cwd: dir,
        baseEnv: {
          PATH: process.env.PATH,
          ANTHROPIC_API_KEY: 'leaked-key',
          OPENAI_API_KEY: 'leaked-openai',
          SUPERSPACE_PAIRING_KEY: 'leaked-pair',
        },
        computeDiffDigest: async () => 'deadbeef1234',
      });
      expect(pass.passed).toBe(true);
      expect(pass.exitCode).toBe(0);
      expect(pass.timedOut).toBe(false);
      expect(pass.diffDigest).toBe('deadbeef1234');
      expect(pass.outputTail).toBe('ok:::');

      // 2. Non-zero exit records failure + stderr tail.
      const fail = await runHostGoalCheckCommand({
        command: 'echo "err-line" >&2; exit 2',
        cwd: dir,
        computeDiffDigest: async () => 'cafebabe',
      });
      expect(fail.passed).toBe(false);
      expect(fail.exitCode).toBe(2);
      expect(fail.timedOut).toBe(false);
      expect(fail.outputTail).toContain('err-line');
      expect(wrapGoalCheckFailure(fail)).toContain('exitCode="2"');

      // 3. Timeout kills process cleanly and sets timedOut=true.
      const timed = await runHostGoalCheckCommand({
        command: 'sleep 5',
        cwd: dir,
        timeoutMs: 150,
      });
      expect(timed.passed).toBe(false);
      expect(timed.timedOut).toBe(true);

      // 4. Worktree mutation mid-check fails certification (Finding #2) & canonical provider env scrub strips Azure/Google cloud vars (Finding #15).
      let digCall = 0;
      const mutated = await runHostGoalCheckCommand({
        command: 'echo ok',
        cwd: dir,
        computeDiffDigest: async () => (++digCall === 1 ? 'pre-hash' : 'post-hash'),
      });
      expect(mutated.passed).toBe(false);
      expect(mutated.outputTail).toContain('Worktree changed during verification check');

      const extraScrub = scrubGoalCheckEnv({
        PATH: '/usr/bin:/bin',
        AZURE_OPENAI_API_KEY: 'az-secret',
        GOOGLE_APPLICATION_CREDENTIALS: '/tmp/gcp.json',
        GOOGLE_GENAI_USE_VERTEXAI: '1',
      });
      expect(extraScrub.AZURE_OPENAI_API_KEY).toBeUndefined();
      expect(extraScrub.GOOGLE_APPLICATION_CREDENTIALS).toBeUndefined();
      expect(extraScrub.GOOGLE_GENAI_USE_VERTEXAI).toBeUndefined();
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('enforces Codex Astra audit invariants: diffDigest revalidation, PATCH invalidation, async revision guard, stop abort, single-active guard, restart check hold, stagnation on failed checks, corrective prompt preservation, and legacy clientId replay', async () => {
    const { db, cleanup } = tempDb();
    try {
      const sent: Array<{ sessionId: string; prompt: string; allowResume?: boolean }> = [];
      let liveDigest = 'dig-v1';
      let livePhase: 'idle' | 'exited' = 'idle';
      let checkPassed = true;
      let launchedCount = 0;
      let clock = 10_000_000;
      let resolveSlowCheck: (() => void) | undefined;
      let slowCheckAborted = false;
      let resolveSlowAvail: ((list: BackendId[]) => void) | undefined;
      const seenClaudeProfiles: Array<string | undefined> = [];

      const engine = new GoalEngine({
        db,
        now: () => clock,
        sendToSession: async (sessionId, prompt, _cid, assertBeforeWrite, opts) => {
          assertBeforeWrite?.();
          sent.push({ sessionId, prompt, allowResume: opts?.allowResume });
        },
        sessionMeta: () => ({ backend: 'claude', cwd: '/repo' }),
        sessionLive: () => ({ phase: livePhase, pending: [], settings: {} }),
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: () => false,
        sessionChecklist: () => undefined,
        progressFingerprint: async () => liveDigest,
        diffDigest: async () => liveDigest,
        availableBackends: async (opts) => {
          seenClaudeProfiles.push(opts?.claudeProfile);
          if (resolveSlowAvail) {
            return await new Promise<BackendId[]>((resolve) => {
              const fn = resolveSlowAvail!;
              resolveSlowAvail = undefined;
              fn(['claude', 'codex', 'antigravity']);
              resolve(['claude', 'codex', 'antigravity']);
            });
          }
          return ['claude', 'codex', 'antigravity'];
        },
        quotaStatus: () => 'ok',
        runCheckCommand: async (goal, opts) => {
          opts?.assertBeforeSpawn?.();
          if (resolveSlowCheck) {
            await new Promise<void>((resolve) => {
              opts?.signal?.addEventListener('abort', () => {
                slowCheckAborted = true;
                resolve();
              });
              const done = resolveSlowCheck!;
              resolveSlowCheck = () => {
                done();
                resolve();
              };
            });
          }
          return {
            command: goal.checkCommand!,
            exitCode: checkPassed ? 0 : 1,
            passed: checkPassed,
            timedOut: false,
            durationMs: 100,
            diffDigest: liveDigest,
            outputTail: checkPassed ? 'ok' : 'FAIL_OUTPUT_MARKER',
            ranAt: clock,
          };
        },
        launchBlindAudit: async ({ round, targetBackend, assertBeforeLaunch }) => {
          assertBeforeLaunch?.();
          launchedCount++;
          return { auditorSessionId: `aud-sec-${launchedCount}-r${round}`, backend: targetBackend };
        },
      });

      // Finding #21: Legacy clientId signature without checkCommand replays identically.
      const legacy = await engine.createGoal('s-sec', 'main', { objective: 'Legacy replay', maxTurns: 5, clientId: 'legacy-cid-1234' }, 'oskar');
      const legacyReplay = await engine.createGoal('s-sec', 'main', { objective: 'Legacy replay', maxTurns: 5, clientId: 'legacy-cid-1234' }, 'oskar');
      expect(legacyReplay.id).toBe(legacy.id);
      await engine.stopGoal(legacy.id, 'oskar');

      // Finding #1 & #2: Worktree mutation between check pass and auditor APPROVED blocks 'met'!
      const gMut = await engine.createGoal(
        's-sec',
        'main',
        { objective: 'Digest bound', checkCommand: 'npm test', verifyBackend: 'codex', maxTurns: 5 },
        'oskar',
      );
      engine.handleGoalTool('s-sec', { action: 'complete', evidence: 'done' });
      await engine.onSessionIdle('s-sec');
      const audId = engine.getGoal(gMut.id)!.activeAuditSessionId!;
      liveDigest = 'dig-v2-mutated';
      await engine.onAuditorTurnEnded(audId, 'VERDICT: APPROVED');
      expect(engine.getGoal(gMut.id)?.status).toBe('needs_human');
      expect(engine.getGoal(gMut.id)?.pauseReason).toContain('Working tree changed');

      // Finding #12: Clearing verifyBackend while 'verifying' with passing check settles cleanly to 'met' (never strands).
      await engine.resumeGoal(gMut.id, 'oskar');
      engine.handleGoalTool('s-sec', { action: 'complete', evidence: 'done again' });
      await engine.onSessionIdle('s-sec');
      expect(engine.getGoal(gMut.id)?.status).toBe('verifying');
      // Finding #3: Changing verifyBackend to null while audit is running supersedes old auditor & settles cleanly to 'met'!
      const oldAud = engine.getGoal(gMut.id)!.activeAuditSessionId!;
      const settled = await engine.updateGoal(gMut.id, { verifyBackend: null }, 'oskar');
      expect(settled.status).toBe('met');
      // Late verdict from old auditor does nothing.
      await engine.onAuditorTurnEnded(oldAud, 'VERDICT: CHANGES REQUIRED');
      expect(engine.getGoal(gMut.id)?.status).toBe('met');

      // Finding #5 & #10 & #13: Failed check never auto-restarts exited builder, triggers stagnation after 2 identical failures,
      // and preserves corrective check failure prompt across exhausted -> addTurns!
      checkPassed = false;
      const gFail = await engine.createGoal(
        's-sec',
        'main',
        { objective: 'Fail checks', checkCommand: 'npm test', maxTurns: 4 },
        'oskar',
      );
      // 1st failed check on idle builder -> bounces with stagnant_turns=0.
      engine.handleGoalTool('s-sec', { action: 'complete', evidence: 'try 1' });
      await engine.onSessionIdle('s-sec');
      expect(engine.getGoal(gFail.id)?.status).toBe('active');
      expect(sent.at(-1)?.allowResume).toBe(false);
      // 2nd failed check with unchanged digest -> stagnant_turns=1 (still bounces).
      engine.handleGoalTool('s-sec', { action: 'complete', evidence: 'try 2' });
      await engine.onSessionIdle('s-sec');
      expect(engine.getGoal(gFail.id)?.status).toBe('active');
      expect(engine.getGoal(gFail.id)?.stagnantTurns).toBe(1);
      // 3rd failed check with unchanged digest -> stagnant_turns=2 -> pauses as needs_human!
      engine.handleGoalTool('s-sec', { action: 'complete', evidence: 'try 3' });
      await engine.onSessionIdle('s-sec');
      expect(engine.getGoal(gFail.id)?.status).toBe('needs_human');
      expect(engine.getGoal(gFail.id)?.pauseReason).toContain('no progress for 2 consecutive attempts');

      // Finding #1: resumeGoal after failed check clears stale lastCheck and returns to 'active' (never skips check into verifying).
      const resumedAfterFail = await engine.resumeGoal(gFail.id, 'oskar');
      expect(resumedAfterFail.status).toBe('active');
      expect(resumedAfterFail.lastCheck).toBeUndefined();

      // Exhaust on final turn with failed check -> corrective prompt preserved across addTurns!
      liveDigest = 'dig-v3';
      engine.handleGoalTool('s-sec', { action: 'complete', evidence: 'final try' });
      await engine.onSessionIdle('s-sec');
      const exh = engine.getGoal(gFail.id)!;
      expect(exh.status).toBe('exhausted');
      const sendsBeforeAdd = sent.length;
      await engine.updateGoal(gFail.id, { addTurns: 2 }, 'oskar');
      expect(sent.length).toBe(sendsBeforeAdd + 1);
      expect(sent.at(-1)?.prompt).toContain('<superspace-goal-check');
      expect(sent.at(-1)?.prompt).toContain('FAIL_OUTPUT_MARKER');

      // Finding #5: Failed check on exited builder transitions to needs_human instead of restarting stopped session!
      livePhase = 'exited';
      liveDigest = 'dig-v4';
      engine.handleGoalTool('s-sec', { action: 'complete', evidence: 'exited try' });
      const sendsBeforeExited = sent.length;
      await engine.onSessionIdle('s-sec');
      expect(engine.getGoal(gFail.id)?.status).toBe('needs_human');
      expect(sent.length).toBe(sendsBeforeExited);

      // Finding #8: Host restart during in-flight check transitions honestly to needs_human instead of duplicating check!
      livePhase = 'idle';
      await engine.resumeGoal(gFail.id, 'oskar');
      engine.handleGoalTool('s-sec', { action: 'complete', evidence: 'restart test' });
      db.sql.prepare('UPDATE goals SET check_in_flight_at = ? WHERE id = ?').run(clock - 1000, gFail.id);
      await engine.onSessionIdle('s-sec');
      expect(engine.getGoal(gFail.id)?.status).toBe('needs_human');
      expect(engine.getGoal(gFail.id)?.pauseReason).toContain('Host restarted during verification check');

      // Finding #6: stopGoal aborts an actively running verification check immediately!
      let checkRunningResolve: (() => void) | undefined;
      resolveSlowCheck = () => checkRunningResolve?.();
      const resumePromise = engine.resumeGoal(gFail.id, 'oskar');
      await new Promise((r) => setTimeout(r, 15));
      await engine.stopGoal(gFail.id, 'oskar');
      await resumePromise;
      resolveSlowCheck = undefined;
      expect(slowCheckAborted).toBe(true);
      expect(engine.getGoal(gFail.id)?.status).toBe('stopped');

      // Finding #7: addTurns cannot reactivate an older exhausted Goal when a newer open Goal owns the session!
      const gOldExh = await engine.createGoal('s-sec', 'main', { objective: 'Old exhausted', maxTurns: 1 }, 'oskar');
      await engine.onSessionIdle('s-sec');
      expect(engine.getGoal(gOldExh.id)?.status).toBe('exhausted');
      const gNewOpen = await engine.createGoal('s-sec', 'main', { objective: 'New open', maxTurns: 3, verifyBackend: 'auto', verifyProfile: 'work' }, 'oskar');
      await expect(engine.updateGoal(gOldExh.id, { addTurns: 2 }, 'oskar')).rejects.toMatchObject({ status: 409 });

      // Finding #4 & #14: async 'auto' discovery checks profile-specific readiness & aborts cleanly if revision changes mid-await!
      checkPassed = true;
      engine.handleGoalTool('s-sec', { action: 'complete', evidence: 'auto race' });
      await engine.onSessionIdle('s-sec');
      expect(seenClaudeProfiles).toContain('work');
      expect(engine.getGoal(gNewOpen.id)?.status).toBe('verifying');
      // Wall-clock cap (Finding #11): extending past MAX_GOAL_WALL_MS is rejected cleanly.
      await engine.stopGoal(gNewOpen.id, 'oskar');
      const gWall = await engine.createGoal('s-sec', 'main', { objective: 'Wall cap', maxTurns: 1, maxWallMs: 5 * 60_000 }, 'oskar');
      clock += 130 * 60_000;
      await engine.onSessionIdle('s-sec');
      expect(engine.getGoal(gWall.id)?.status).toBe('exhausted');
      await expect(engine.updateGoal(gWall.id, { addTurns: 2 }, 'oskar')).rejects.toMatchObject({ status: 409 });
    } finally {
      cleanup();
    }
  });

  it('locks Pass-2 audit invariants: addTurns during in-flight check, superseded audit immutability, pause->disable-auditor->resume settlement, newer terminal Goal blocking older reactivation, alternating failed-check+ordinary-turn stagnation, unavailable diffDigest fail-closed, and wall-clock guard inside assertBeforeSpawn', async () => {
    const { db, cleanup } = tempDb();
    try {
      let liveDigest: string | undefined = 'p2-dig-1';
      let checkPassed = true;
      let clock = 20_000_000;
      let checkCount = 0;
      let releaseCheck: (() => void) | undefined;
      let auditCount = 0;

      const engine = new GoalEngine({
        db,
        now: () => clock,
        sendToSession: async (_sessionId, _prompt, _cid, assertBeforeWrite) => {
          assertBeforeWrite?.();
        },
        sessionMeta: () => ({ backend: 'claude', cwd: '/repo' }),
        sessionLive: () => ({ phase: 'idle', pending: [], settings: {} }),
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: () => false,
        sessionChecklist: () => undefined,
        progressFingerprint: async () => liveDigest ?? 'unavailable',
        diffDigest: async () => liveDigest,
        availableBackends: async () => ['claude', 'codex'],
        quotaStatus: () => 'ok',
        runCheckCommand: async (goal, opts) => {
          opts?.assertBeforeSpawn?.();
          checkCount++;
          if (releaseCheck) {
            await new Promise<void>((resolve) => {
              const prev = releaseCheck!;
              releaseCheck = () => {
                prev();
                resolve();
              };
            });
          }
          return {
            command: goal.checkCommand!,
            exitCode: checkPassed ? 0 : 1,
            passed: checkPassed,
            timedOut: false,
            durationMs: 50,
            diffDigest: liveDigest ?? '',
            outputTail: checkPassed ? 'ok' : 'fail',
            ranAt: clock,
          };
        },
        launchBlindAudit: async ({ round, targetBackend, assertBeforeLaunch }) => {
          assertBeforeLaunch?.();
          auditCount++;
          return { auditorSessionId: `aud-p2-${auditCount}-r${round}`, backend: targetBackend };
        },
      });

      // 1. addTurns-only PATCH during an in-flight check must NOT invalidate or duplicate the check!
      const gInFlight = await engine.createGoal(
        's-p2',
        'main',
        { objective: 'In-flight addTurns', checkCommand: 'npm test', maxTurns: 1 },
        'oskar',
      );
      checkPassed = true;
      releaseCheck = () => {};
      engine.handleGoalTool('s-p2', { action: 'complete', evidence: 'done' });
      const idlePromise = engine.onSessionIdle('s-p2');
      await new Promise((r) => setTimeout(r, 15));
      expect(checkCount).toBe(1);
      // Apply addTurns ONLY while check is running.
      await engine.updateGoal(gInFlight.id, { addTurns: 2 }, 'oskar');
      expect(checkCount).toBe(1);
      // Finish in-flight check -> settles cleanly to 'met' without launching a duplicate check!
      releaseCheck!();
      releaseCheck = undefined;
      await idlePromise;
      expect(checkCount).toBe(1);
      expect(engine.getGoal(gInFlight.id)?.status).toBe('met');
      expect(engine.getGoal(gInFlight.id)?.maxTurns).toBe(3);

      // 2. Late approval from a superseded auditor must NEVER flip goal_audits.status to 'approved'!
      const gSup = await engine.createGoal(
        's-p2',
        'main',
        { objective: 'Superseded audit guard', verifyBackend: 'codex', maxTurns: 3 },
        'oskar',
      );
      engine.handleGoalTool('s-p2', { action: 'complete', evidence: 'v1' });
      await engine.onSessionIdle('s-p2');
      const supAuditId = engine.getGoal(gSup.id)!.activeAuditSessionId!;
      await engine.updateGoal(gSup.id, { verifyBackend: 'antigravity' }, 'oskar');
      // Old codex auditor finishes late with VERDICT: APPROVED -> must stay 'superseded'!
      await engine.onAuditorTurnEnded(supAuditId, 'VERDICT: APPROVED');
      const auditsAfterLate = engine.getGoal(gSup.id)!.audits;
      expect(auditsAfterLate[0]?.auditorSessionId).toBe(supAuditId);
      expect(auditsAfterLate[0]?.status).toBe('superseded');
      await engine.stopGoal(gSup.id, 'oskar');

      // 3. Pause after passing final-turn check -> disable auditor -> resumeGoal settles directly to 'met' (never strands in 'verifying')!
      const gDis = await engine.createGoal(
        's-p2',
        'main',
        { objective: 'Disable auditor while paused', checkCommand: 'npm test', verifyBackend: 'codex', maxTurns: 1 },
        'oskar',
      );
      expect(gDis.turnsUsed).toBe(1);
      engine.handleGoalTool('s-p2', { action: 'complete', evidence: 'final turn' });
      await engine.onSessionIdle('s-p2');
      expect(engine.getGoal(gDis.id)?.status).toBe('verifying');
      expect(engine.getGoal(gDis.id)?.lastCheck?.passed).toBe(true);
      engine.pauseGoal(gDis.id, 'oskar');
      await engine.updateGoal(gDis.id, { verifyBackend: null }, 'oskar');
      const resumedMet = await engine.resumeGoal(gDis.id, 'oskar');
      expect(resumedMet.status).toBe('met');

      // 4. Older exhausted Goal cannot be reactivated via addTurns or resumeGoal when ANY newer Goal (even terminal 'met') exists!
      const gOlder = await engine.createGoal('s-p2', 'main', { objective: 'Older exhausted', maxTurns: 1 }, 'oskar');
      await engine.onSessionIdle('s-p2');
      expect(engine.getGoal(gOlder.id)?.status).toBe('exhausted');
      clock += 1000;
      const gNewerMet = await engine.createGoal('s-p2', 'main', { objective: 'Newer terminal met', maxTurns: 2 }, 'oskar');
      engine.handleGoalTool('s-p2', { action: 'complete', evidence: 'done' });
      expect(engine.getGoal(gNewerMet.id)?.status).toBe('met');
      await expect(engine.updateGoal(gOlder.id, { addTurns: 2 }, 'oskar')).rejects.toMatchObject({ status: 409 });
      await expect(engine.resumeGoal(gOlder.id, 'oskar')).rejects.toMatchObject({ status: 409 });

      // 5. Alternating failed check + ordinary turn with unchanged worktree/checklist triggers 2-turn stagnation!
      checkPassed = false;
      liveDigest = 'p2-stagnant-fp';
      const gAlt = await engine.createGoal(
        's-p2',
        'main',
        { objective: 'Alternating stagnation', checkCommand: 'npm test', maxTurns: 6 },
        'oskar',
      );
      // Turn 1: failed check sets last_progress_digest = 'p2-stagnant-fp', stagnant_turns = 0.
      engine.handleGoalTool('s-p2', { action: 'complete', evidence: 'try 1' });
      await engine.onSessionIdle('s-p2');
      expect(engine.getGoal(gAlt.id)?.status).toBe('active');
      expect(engine.getGoal(gAlt.id)?.stagnantTurns).toBe(0);
      // Turn 2: ordinary idle turn with identical fingerprint -> stagnant_turns = 1.
      await engine.onSessionIdle('s-p2');
      expect(engine.getGoal(gAlt.id)?.status).toBe('active');
      expect(engine.getGoal(gAlt.id)?.stagnantTurns).toBe(1);
      // Turn 3: failed check again with identical fingerprint -> stagnant_turns = 2 -> pauses as needs_human!
      engine.handleGoalTool('s-p2', { action: 'complete', evidence: 'try 2' });
      await engine.onSessionIdle('s-p2');
      expect(engine.getGoal(gAlt.id)?.status).toBe('needs_human');
      await engine.stopGoal(gAlt.id, 'oskar');

      // 6. Unavailable working-tree digest fails closed in runHostGoalCheckCommand!
      const dir = mkdtempSync(join(tmpdir(), 'superspace-check-undef-'));
      try {
        const unavail = await runHostGoalCheckCommand({
          command: 'echo ok',
          cwd: dir,
          computeDiffDigest: async () => undefined,
        });
        expect(unavail.passed).toBe(false);
        expect(unavail.diffDigest).toBe('');
        expect(unavail.outputTail).toContain('diff digest');
      } finally {
        rmSync(dir, { recursive: true, force: true });
      }

      // 7. Wall-clock expiry inside assertBeforeSpawn transitions to 'exhausted' without spawning!
      checkPassed = true;
      liveDigest = 'p2-wall-dig';
      const gWallSpawn = await engine.createGoal(
        's-p2',
        'main',
        { objective: 'Wall expire before spawn', checkCommand: 'npm test', maxTurns: 3, maxWallMs: 5 * 60_000 },
        'oskar',
      );
      engine.handleGoalTool('s-p2', { action: 'complete', evidence: 'done' });
      // Wrap runCheckCommand to simulate clock ticking past maxWallMs between preDigest and assertBeforeSpawn.
      let spawnedAfterExpiry = false;
      const wallEngine = new GoalEngine({
        db,
        now: () => clock,
        sendToSession: async () => {},
        sessionMeta: () => ({ backend: 'claude', cwd: '/repo' }),
        sessionLive: () => ({ phase: 'idle', pending: [], settings: {} }),
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: () => false,
        sessionChecklist: () => undefined,
        progressFingerprint: async () => 'p2-wall-dig',
        diffDigest: async () => 'p2-wall-dig',
        quotaStatus: () => 'ok',
        runCheckCommand: async (goal, opts) => {
          // Advance clock past maxWallMs right before assertBeforeSpawn!
          clock += 6 * 60_000;
          opts?.assertBeforeSpawn?.();
          spawnedAfterExpiry = true;
          return {
            command: goal.checkCommand!,
            exitCode: 0,
            passed: true,
            timedOut: false,
            durationMs: 10,
            diffDigest: 'p2-wall-dig',
            outputTail: 'ok',
            ranAt: clock,
          };
        },
        launchBlindAudit: async () => ({ auditorSessionId: 'unused', backend: 'codex' }),
      });
      await wallEngine.onSessionIdle('s-p2');
      expect(spawnedAfterExpiry).toBe(false);
      expect(wallEngine.getGoal(gWallSpawn.id)?.status).toBe('exhausted');

      // Pass-3 #1: Earlier passing check -> auditor requests changes -> builder reports `blocked` (`needs_human`)
      // -> human disables verifyBackend -> resumeGoal MUST resume to `active`, NEVER flip silently to `met`!
      checkPassed = true;
      liveDigest = 'p3-blk-1';
      const gBlk = await engine.createGoal(
        's-p3-blk',
        'main',
        { objective: 'Blocked must not auto-met', checkCommand: 'npm test', verifyBackend: 'codex', maxTurns: 5 },
        'oskar',
      );
      engine.handleGoalTool('s-p3-blk', { action: 'complete', evidence: 'first attempt' });
      await engine.onSessionIdle('s-p3-blk');
      const blkAudId = engine.getGoal(gBlk.id)!.activeAuditSessionId!;
      expect(engine.getGoal(gBlk.id)?.lastCheck?.passed).toBe(true);
      await engine.onAuditorTurnEnded(blkAudId, 'VERDICT: CHANGES REQUIRED\nFix edge case.');
      expect(engine.getGoal(gBlk.id)?.status).toBe('active');
      // Builder now reports blocked instead of completing!
      engine.handleGoalTool('s-p3-blk', { action: 'blocked', question: 'Which API version should I target?' });
      const blockedGoal = engine.getGoal(gBlk.id)!;
      expect(blockedGoal.status).toBe('needs_human');
      expect(blockedGoal.lastCheck).toBeUndefined();
      expect(blockedGoal.summary).toBeUndefined();
      await engine.updateGoal(gBlk.id, { verifyBackend: null }, 'oskar');
      const resumedBlk = await engine.resumeGoal(gBlk.id, 'oskar');
      expect(resumedBlk.status).toBe('active');
      await engine.stopGoal(gBlk.id, 'oskar');

      // Pass-3 #2: Auditor approves AFTER deadline exhaustion -> human calls addTurns + disables verifyBackend
      // -> builder completes unaudited (`met`) -> audit must be `superseded` and Flow MUST NOT mark Goal `Verified`!
      const gLateAppr = await engine.createGoal(
        's-p3-late',
        'main',
        { objective: 'Post-exhaustion approval never certifies unaudited met', verifyBackend: 'codex', maxTurns: 2, maxWallMs: 5 * 60_000 },
        'oskar',
      );
      engine.handleGoalTool('s-p3-late', { action: 'complete', evidence: 'pre-deadline' });
      await engine.onSessionIdle('s-p3-late');
      const lateAudId = engine.getGoal(gLateAppr.id)!.activeAuditSessionId!;
      // Advance clock past maxWallMs before auditor replies VERDICT: APPROVED!
      clock += 6 * 60_000;
      await engine.onAuditorTurnEnded(lateAudId, 'VERDICT: APPROVED');
      const exhAfterLate = engine.getGoal(gLateAppr.id)!;
      expect(exhAfterLate.status).toBe('exhausted');
      expect(exhAfterLate.audits[0]?.status).toBe('superseded');
      expect(exhAfterLate.audits[0]?.verdictExcerpt).toContain('VERDICT: APPROVED');
      // Human extends turns AND disables verifyBackend, then builder finishes unaudited!
      await engine.updateGoal(gLateAppr.id, { addTurns: 2, verifyBackend: null }, 'oskar');
      expect(engine.getGoal(gLateAppr.id)?.status).toBe('active');
      engine.handleGoalTool('s-p3-late', { action: 'complete', evidence: 'unaudited follow-up' });
      const unauditedMet = engine.getGoal(gLateAppr.id)!;
      expect(unauditedMet.status).toBe('met');
      expect(unauditedMet.audits.every((a) => a.status === 'superseded')).toBe(true);
      const lateFlow = deriveFlow({
        sessions: [
          {
            id: 's-p3-late',
            backend: 'claude',
            project: { key: 'repo', name: 'superspace', path: '/repo' },
            cwd: '/repo',
            title: 'Late approval test',
            lastActivity: clock,
            size: 100,
            status: 'idle',
          },
        ],
        pendingBySession: new Map(),
        artifacts: [],
        cohorts: [],
        goals: [unauditedMet],
        latestBriefBySession: new Map(),
        snoozes: [],
        now: clock,
      });
      const lateGoalItem = lateFlow.decisions.find((d) => d.id === `goal:${gLateAppr.id}`);
      expect(lateGoalItem).toBeDefined();
      expect(lateGoalItem?.goalVerified).toBe(false);
      expect(lateGoalItem?.title).toMatch(/^Completed:/);
      expect(lateGoalItem?.goalAuditVerdict).toBeUndefined();
    } finally {
      cleanup();
    }
  });

  it('stopGoal refuses to interrupt the session or mutate terminal (exhausted/met/stopped) goals', async () => {
    const { db, cleanup } = tempDb();
    try {
      const interruptedSessions: string[] = [];
      const engine = new GoalEngine({
        db,
        now: () => 1_760_000_000_000,
        sendToSession: async (_sessionId, _prompt, _cid, assertBeforeWrite) => {
          assertBeforeWrite?.();
        },
        sessionMeta: () => ({ backend: 'claude', cwd: '/tmp/repo' }),
        sessionLive: () => ({ phase: 'idle', pending: [], settings: {} }),
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: () => false,
        sessionChecklist: () => undefined,
        progressFingerprint: async () => 'fp-1',
        availableBackends: async () => ['claude', 'codex'],
        quotaStatus: () => 'ok',
        launchBlindAudit: async ({ round, targetBackend }) => ({
          auditorSessionId: `aud-stop-${round}`,
          backend: targetBackend,
        }),
        interruptSession: async (sid) => {
          interruptedSessions.push(sid);
        },
      });

      // 1. Exhausted goal: stopGoal returns unchanged and NEVER calls interruptSession
      const gExh = await engine.createGoal('s-stop-guard', 'main', { objective: 'Exhausted test', maxTurns: 1 }, 'oskar');
      await engine.onSessionIdle('s-stop-guard');
      expect(engine.getGoal(gExh.id)?.status).toBe('exhausted');
      const revBefore = engine.getGoal(gExh.id)!.revision;
      const stoppedExh = await engine.stopGoal(gExh.id, 'oskar', revBefore);
      expect(stoppedExh.status).toBe('exhausted');
      expect(stoppedExh.revision).toBe(revBefore);
      expect(interruptedSessions).toEqual([]);

      // 2. Active owning goal: stopGoal transitions to stopped and interrupts session once; second call is a no-op
      const gOpen = await engine.createGoal('s-stop-guard', 'main', { objective: 'Active stop test', maxTurns: 5 }, 'oskar');
      const stoppedOpen = await engine.stopGoal(gOpen.id, 'oskar', gOpen.revision);
      expect(stoppedOpen.status).toBe('stopped');
      expect(interruptedSessions).toEqual(['s-stop-guard']);
      const stoppedAgain = await engine.stopGoal(gOpen.id, 'oskar', stoppedOpen.revision);
      expect(stoppedAgain.status).toBe('stopped');
      expect(stoppedAgain.revision).toBe(stoppedOpen.revision);
      expect(interruptedSessions).toEqual(['s-stop-guard']);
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

  it('audit-only Goal (no checkCommand) binds diffDigest & headOid at audit launch and rejects approval if working tree mutates mid-audit', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-goal-audit-only-digest-'));
    const db = new Db(join(dir, 'superspace.db'));
    try {
      let currentDigest = 'digest-audit-only-v1';
      let currentHeadOid = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      let roundLaunched = 0;

      const engine = new GoalEngine({
        db,
        sendToSession: async () => {},
        sessionMeta: () => ({ backend: 'claude', cwd: '/repo' }),
        sessionLive: () => ({ phase: 'idle', pending: [], settings: {} }),
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: () => false,
        progressFingerprint: async () => `fp-${currentDigest}`,
        diffDigest: async () => currentDigest,
        headOid: async () => currentHeadOid,
        sessionChecklist: () => undefined,
        quotaStatus: () => 'ok',
        availableBackends: () => ['claude', 'codex'],
        launchBlindAudit: async ({ round, targetBackend }) => {
          roundLaunched = round;
          return {
            auditorSessionId: `aud-only-r${round}`,
            backend: targetBackend,
            evidenceHeadOid: currentHeadOid,
            evidenceDiffDigest: currentDigest,
          };
        },
        now: () => 50_000,
      });

      // Create audit-only Goal (NO checkCommand!)
      const g = await engine.createGoal(
        'sess-audit-only',
        'main',
        { objective: 'Harden auth middleware', verifyBackend: 'codex' },
        'oskar',
      );
      expect(g.checkCommand).toBeUndefined();

      // Builder completes and enters verifying -> launches round 1 blind audit bound to v1 digest/head.
      engine.handleGoalTool('sess-audit-only', { action: 'complete', evidence: 'Done' });
      await engine.onSessionIdle('sess-audit-only');
      expect(roundLaunched).toBe(1);
      const midGoal = engine.getGoal(g.id)!;
      expect(midGoal.status).toBe('verifying');
      expect(midGoal.audits).toHaveLength(1);
      expect(midGoal.audits[0]?.evidenceDiffDigest).toBe('digest-audit-only-v1');
      expect(midGoal.audits[0]?.evidenceHeadOid).toBe('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');

      // Working tree mutates AFTER audit launch and BEFORE auditor sends APPROVED!
      currentDigest = 'digest-audit-only-v2-mutated';

      await engine.onAuditorTurnEnded('aud-only-r1', 'Looks good!\nVERDICT: APPROVED');

      // MUST invalidate the obsolete approval and require a fresh audit round (NEVER 'met')!
      const afterDrift = engine.getGoal(g.id)!;
      expect(afterDrift.status).toBe('needs_human');
      expect(afterDrift.activeAuditSessionId).toBeUndefined();
      expect(afterDrift.pauseReason).toMatch(/working tree changed since blind audit started/i);
      expect(afterDrift.audits[0]?.status).toBe('superseded');
      expect(afterDrift.audits[0]?.verdictExcerpt).toMatch(/invalidated/i);

      // Resume -> builder re-completes -> round 2 audit launches on v2 digest -> stays unchanged -> APPROVED succeeds!
      await engine.resumeGoal(g.id, 'oskar');
      engine.handleGoalTool('sess-audit-only', { action: 'complete', evidence: 'Re-verified on v2' });
      await engine.onSessionIdle('sess-audit-only');
      expect(roundLaunched).toBe(2);
      expect(engine.getGoal(g.id)?.audits[1]?.evidenceDiffDigest).toBe('digest-audit-only-v2-mutated');

      await engine.onAuditorTurnEnded('aud-only-r2', 'Verified clean.\nVERDICT: APPROVED');
      const finalGoal = engine.getGoal(g.id)!;
      expect(finalGoal.status).toBe('met');
      expect(finalGoal.audits[1]?.status).toBe('approved');
    } finally {
      db.close();
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('audit-only Goal fails closed to needs_human when working-tree diffDigest is unavailable (e.g. non-Git folder), never certifying null === null', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-goal-audit-only-unverifiable-'));
    const db = new Db(join(dir, 'superspace.db'));
    try {
      const engine = new GoalEngine({
        db,
        sendToSession: async () => {},
        sessionMeta: () => ({ backend: 'claude', cwd: '/non-git-folder' }),
        sessionLive: () => ({ phase: 'idle', pending: [], settings: {} }),
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: () => false,
        progressFingerprint: async () => 'fp-nongit',
        // Non-Git or unreadable workspace returns undefined at both launch and verdict!
        diffDigest: async () => undefined,
        headOid: async () => undefined,
        sessionChecklist: () => undefined,
        quotaStatus: () => 'ok',
        availableBackends: () => ['claude', 'codex'],
        launchBlindAudit: async ({ round, targetBackend }) => ({
          auditorSessionId: `aud-nongit-r${round}`,
          backend: targetBackend,
          evidenceHeadOid: undefined,
          evidenceDiffDigest: undefined,
        }),
        now: () => 60_000,
      });

      const g = await engine.createGoal(
        'sess-nongit',
        'main',
        { objective: 'Update non-git notes', verifyBackend: 'codex' },
        'oskar',
      );
      engine.handleGoalTool('sess-nongit', { action: 'complete', evidence: 'Done' });
      await engine.onSessionIdle('sess-nongit');
      expect(engine.getGoal(g.id)?.status).toBe('verifying');

      // Even when the auditor replies APPROVED, null === null MUST NOT certify 'met'!
      await engine.onAuditorTurnEnded('aud-nongit-r1', 'Looks fine.\nVERDICT: APPROVED');
      const after = engine.getGoal(g.id)!;
      expect(after.status).toBe('needs_human');
      expect(after.pauseReason).toMatch(/Could not verify unchanged working tree digest for audit-only Goal/i);
      expect(after.audits[0]?.status).toBe('superseded');
    } finally {
      db.close();
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('checked Goal (with checkCommand) ALSO fails closed to needs_human when audit evidence_diff_digest is null', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-goal-checked-null-audit-digest-'));
    const db = new Db(join(dir, 'superspace.db'));
    try {
      const engine = new GoalEngine({
        db,
        sendToSession: async () => {},
        sessionMeta: () => ({ backend: 'claude', cwd: '/repo' }),
        sessionLive: () => ({ phase: 'idle', pending: [], settings: {} }),
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: () => false,
        progressFingerprint: async () => 'fp-checked',
        diffDigest: async () => 'digest-check-pass-1',
        headOid: async () => 'dddddddddddddddddddddddddddddddddddddddd',
        sessionChecklist: () => undefined,
        quotaStatus: () => 'ok',
        availableBackends: () => ['claude', 'codex'],
        runCheckCommand: async () => ({
          command: 'npm test',
          passed: true,
          exitCode: 0,
          timedOut: false,
          durationMs: 120,
          outputTail: 'PASS',
          diffDigest: 'digest-check-pass-1',
          ranAt: 70_000,
        }),
        // Simulate audit launch unable to capture a verifiable snapshot digest!
        launchBlindAudit: async ({ round, targetBackend }) => ({
          auditorSessionId: `aud-checked-null-r${round}`,
          backend: targetBackend,
          evidenceHeadOid: undefined,
          evidenceDiffDigest: undefined,
        }),
        now: () => 70_000,
      });

      const g = await engine.createGoal(
        'sess-checked-null',
        'main',
        { objective: 'Ship verified fix', checkCommand: 'npm test', verifyBackend: 'codex' },
        'oskar',
      );
      engine.handleGoalTool('sess-checked-null', { action: 'complete', evidence: 'Tests green' });
      await engine.onSessionIdle('sess-checked-null');
      expect(engine.getGoal(g.id)?.status).toBe('verifying');
      expect(engine.getGoal(g.id)?.audits[0]?.evidenceDiffDigest).toBeUndefined();

      // Even though checkCommand passed with matching digest, null audit digest MUST fail closed (never 'met')!
      await engine.onAuditorTurnEnded('aud-checked-null-r1', 'LGTM\nVERDICT: APPROVED');
      const after = engine.getGoal(g.id)!;
      expect(after.status).toBe('needs_human');
      expect(after.pauseReason).toMatch(/Could not verify unchanged working tree digest/i);
      expect(after.audits[0]?.status).toBe('superseded');
    } finally {
      db.close();
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('surfaces non-blocking quotaPaceWarning on orange/red or imminent runsOutAt and auto-pauses into needs_human when usedPercent >= 100', async () => {
    const { db, cleanup } = tempDb();
    try {
      const baseNow = Date.parse('2026-12-17T22:00:00Z');
      let currentQuota: ProviderQuota | undefined = {
        backend: 'codex',
        profile: 'work',
        status: 'ok',
        remainingPercent: 12,
        resetsAt: baseNow + 2 * 3600_000,
        windows: [
          {
            label: '5h',
            remainingPercent: 12,
            resetsAt: baseNow + 2 * 3600_000,
            windowDurationMins: 300,
            tone: 'orange',
            pace: {
              elapsedFraction: 0.6,
              projectedPercent: 146.7,
              runsOutAt: baseNow + 25 * 60_000,
              paceLabel: 'At this rate, hits limit before reset',
            },
            status: 'warning',
          },
        ],
        updatedAt: baseNow,
        source: 'codex-rpc',
      };

      const pureWarn = evaluateGoalQuotaPace(currentQuota, baseNow);
      expect(pureWarn.exhausted).toBe(false);
      expect(pureWarn.warning).toContain('Codex (work)');
      expect(pureWarn.warning).toContain('88% used');
      expect(pureWarn.warning).toContain('25m');

      const sent: string[] = [];
      let fpSeq = 0;
      const engine = new GoalEngine({
        db,
        sendToSession: async (_sid, prompt) => {
          sent.push(prompt);
        },
        sessionMeta: () => ({ backend: 'codex', profile: 'work', cwd: '/repo' }),
        sessionLive: () => ({ phase: 'idle', pending: [], settings: {} }),
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: () => false,
        progressFingerprint: async () => `fp-${++fpSeq}`,
        sessionChecklist: () => undefined,
        quotaStatus: () => currentQuota?.status ?? 'unknown',
        quotaProvider: () => currentQuota,
        launchBlindAudit: async () => {
          throw new Error('not used');
        },
        now: () => baseNow,
      });

      const goal = await engine.createGoal('sess-pace-1', 'main', { objective: 'Finish pace test', maxTurns: 5 }, 'oskar');
      expect(sent.length).toBe(1);

      // Continuation turn under orange tone / imminent runsOutAt MUST NOT block, but MUST surface quotaPaceWarning!
      await engine.onSessionIdle('sess-pace-1');
      expect(sent.length).toBe(2);
      const afterWarn = engine.getGoal(goal.id)!;
      expect(afterWarn.status).toBe('active');
      expect(afterWarn.quotaPaceWarning).toContain('88% used');
      expect(engine.handleGoalTool('sess-pace-1', { action: 'status' }).text).toContain('Quota pace:');

      // Now simulate exhausted quota (usedPercent >= 100 -> remainingPercent: 0) -> MUST auto-pause cleanly into needs_human without sending Turn 3!
      currentQuota = {
        backend: 'codex',
        profile: 'work',
        status: 'limited',
        remainingPercent: 0,
        resetsAt: baseNow + 90 * 60_000,
        windows: [
          {
            label: '5h',
            remainingPercent: 0,
            resetsAt: baseNow + 90 * 60_000,
            windowDurationMins: 300,
            tone: 'red',
            pace: {
              elapsedFraction: 0.7,
              projectedPercent: 142.8,
              paceLabel: 'Limit reached',
            },
            status: 'limited',
          },
        ],
        updatedAt: baseNow,
        source: 'codex-rpc',
      };

      await engine.onSessionIdle('sess-pace-1');
      expect(sent.length).toBe(2); // Zero wasted retries!
      const afterLimit = engine.getGoal(goal.id)!;
      expect(afterLimit.status).toBe('needs_human');
      expect(afterLimit.pauseReason).toMatch(/Codex \(work\) usage limit reached/i);
      expect(afterLimit.pauseReason).toMatch(/1h 30m/);
      expect(afterLimit.quotaPaceWarning).toBeUndefined();
    } finally {
      cleanup();
    }
  });

  it('transitions active Goal to needs_human when live.limit is set (even if sessionNeedsHuman returns true) and uses LATEST reset across multiple exhausted windows (P2-8 & P2-9)', async () => {
    const baseNow = Date.parse('2026-12-17T22:00:00Z');

    // P2-9: When both 1h and 48h windows are exhausted, report the 48h (2d) reset — NOT 1h!
    const dualExhausted: ProviderQuota = {
      backend: 'claude',
      status: 'limited',
      remainingPercent: 0,
      resetsAt: baseNow + 1 * 3600_000,
      windows: [
        {
          label: '5h',
          remainingPercent: 0,
          resetsAt: baseNow + 1 * 3600_000,
          windowDurationMins: 300,
          tone: 'red',
          status: 'limited',
        },
        {
          label: '7d',
          remainingPercent: 0,
          resetsAt: baseNow + 48 * 3600_000,
          windowDurationMins: 7 * 1440,
          tone: 'red',
          status: 'limited',
        },
      ],
      updatedAt: baseNow,
      source: 'claude-stream',
    };
    const dualEval = evaluateGoalQuotaPace(dualExhausted, baseNow);
    expect(dualEval.exhausted).toBe(true);
    expect(dualEval.reason).toContain('2d');
    expect(dualEval.reason).not.toContain('1h');

    // P2-8: Active Goal with idle live.limit MUST NOT stall in 'active' even when sessionNeedsHuman(live) is true!
    const { db, cleanup } = tempDb();
    try {
      let currentLive: { phase: 'idle'; pending: []; settings: Record<string, never>; limit?: { resetsAt?: number } } = {
        phase: 'idle',
        pending: [],
        settings: {},
      };
      const sent: string[] = [];
      const engine = new GoalEngine({
        db,
        sendToSession: async (_sid, prompt) => {
          sent.push(prompt);
        },
        sessionMeta: () => ({ backend: 'claude', cwd: '/repo' }),
        sessionLive: () => currentLive,
        // Exact server/main.ts:1948 predicate: returns true when live.limit is set!
        sessionNeedsHuman: (live) => Boolean(live && (live.pending.length > 0 || live.error || live.limit || live.agentNote)),
        hasUnsettledWorkers: () => false,
        progressFingerprint: async () => 'fp-limit',
        sessionChecklist: () => undefined,
        quotaStatus: () => 'ok',
        quotaProvider: () => undefined,
        launchBlindAudit: async () => {
          throw new Error('not used');
        },
        now: () => baseNow,
      });

      const goal = await engine.createGoal('sess-live-limit', 'main', { objective: 'Handle live limit cleanly', maxTurns: 5 }, 'oskar');
      expect(sent.length).toBe(1);

      // Builder finishes turn with live.limit set (epoch seconds, 2h ahead)
      currentLive = {
        phase: 'idle',
        pending: [],
        settings: {},
        limit: { resetsAt: Math.floor((baseNow + 2 * 3600_000) / 1000) },
      };
      await engine.onSessionIdle('sess-live-limit');
      expect(sent.length).toBe(1);
      const after = engine.getGoal(goal.id)!;
      expect(after.status).toBe('needs_human');
      expect(after.pauseReason).toMatch(/Claude usage limit reached/i);
      expect(after.pauseReason).toContain('2h');
    } finally {
      cleanup();
    }
  });

  it('ignores expired live.limit (resetsAt <= now) and preserves strictSandboxEnforced in parseLastCheck (Pass-2 P2-3 & P2-4)', async () => {
    const { db, cleanup } = tempDb();
    try {
      let clock = Date.parse('2026-12-17T22:00:00Z');
      const expiredResetsAtSec = Math.floor((clock - 60_000) / 1000);
      const sent: string[] = [];
      let fpSeq = 0;

      const engine = new GoalEngine({
        db,
        sendToSession: async (_sid, prompt) => {
          sent.push(prompt);
        },
        sessionMeta: () => ({ backend: 'claude', cwd: '/repo' }),
        sessionLive: () => ({
          phase: 'idle',
          pending: [],
          settings: {},
          limit: { resetsAt: expiredResetsAtSec },
        }),
        sessionNeedsHuman: (live) => Boolean(live && (live.pending.length > 0 || live.error || live.agentNote)),
        hasUnsettledWorkers: () => false,
        progressFingerprint: async () => `fp-exp-${++fpSeq}`,
        diffDigest: async () => 'dig-sbx-1',
        sessionChecklist: () => undefined,
        quotaStatus: () => 'ok',
        quotaProvider: () => undefined,
        runCheckCommand: async (goal) => ({
          command: goal.checkCommand!,
          exitCode: 0,
          passed: true,
          timedOut: false,
          durationMs: 12,
          diffDigest: 'dig-sbx-1',
          outputTail: 'ok',
          ranAt: clock,
          strictSandboxEnforced: false,
        }),
        launchBlindAudit: async () => {
          throw new Error('not used');
        },
        now: () => clock,
      });

      const goal = await engine.createGoal(
        'sess-expired-limit',
        'main',
        { objective: 'Continue after limit expired', checkCommand: 'echo ok', maxTurns: 5 },
        'oskar',
      );
      expect(sent.length).toBe(1);

      // Expired live.limit MUST NOT re-pause the active Goal into needs_human — Turn 2 dispatches normally!
      await engine.onSessionIdle('sess-expired-limit');
      expect(sent.length).toBe(2);
      expect(engine.getGoal(goal.id)?.status).toBe('active');

      // Completing runs host check returning strictSandboxEnforced: false; parseLastCheck MUST preserve it!
      engine.handleGoalTool('sess-expired-limit', { action: 'complete', evidence: 'verified' });
      await engine.onSessionIdle('sess-expired-limit');
      const met = engine.getGoal(goal.id)!;
      expect(met.status).toBe('met');
      expect(met.lastCheck?.strictSandboxEnforced).toBe(false);
    } finally {
      cleanup();
    }
  });
});
