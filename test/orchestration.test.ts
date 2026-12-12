import { describe, expect, it } from 'vitest';
import { mkdtempSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { Db } from '../server/db.ts';
import {
  OrchestrationStore,
  buildOrchestrationSnapshot,
  resolveRootSessionId,
  sanitizeOrchestrationText,
} from '../server/orchestration.ts';
import type { GoalRecord, MissionCohort, SessionSummary } from '../shared/types.ts';

function makeSession(overrides: Partial<SessionSummary> & { id: string }): SessionSummary {
  return {
    backend: 'claude',
    project: { key: 'repo', name: 'superspace', path: '/tmp/superspace' },
    cwd: '/tmp/superspace',
    title: overrides.id,
    lastActivity: 1000,
    size: 100,
    status: 'idle',
    ...overrides,
  };
}

describe('orchestration store and Constellation projection', () => {
  it('redacts common secret tokens and caps length in summaries', () => {
    const raw =
      'Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9   sk-1234567890abcdef1234 ghp_1234567890abcdef123456 api_key=supersecretvalue123';
    const clean = sanitizeOrchestrationText(raw, 220);
    expect(clean).not.toContain('eyJhbGci');
    expect(clean).not.toContain('sk-1234567890');
    expect(clean).not.toContain('ghp_1234567890');
    expect(clean).not.toContain('supersecretvalue123');
    expect(clean).toContain('Bearer [redacted]');
    expect(clean).toContain('[redacted-key]');
    expect(clean).toContain('[redacted-token]');
    expect(clean).toContain('api_key=[redacted]');
    expect(sanitizeOrchestrationText('a'.repeat(400), 40).length).toBe(40);
  });

  it('resolves multi-hop parent and reviewOf chains safely with cycle guard', () => {
    const links: Record<string, { parent?: string; reviewOf?: string }> = {
      aud: { reviewOf: 'child' },
      child: { parent: 'root' },
      loopA: { parent: 'loopB' },
      loopB: { parent: 'loopA' },
    };
    expect(resolveRootSessionId('aud', (id) => links[id])).toBe('root');
    expect(resolveRootSessionId('loopA', (id) => links[id])).toBe('loopB');
  });

  it('persists redacted events in SQLite in chronological order and enforces retention', () => {
    const dir = mkdtempSync(join(tmpdir(), 'sp-orch-'));
    try {
      const db = new Db(join(dir, 'superspace.db'));
      const changedRoots: string[] = [];
      const store = new OrchestrationStore(db, {
        onChange: (root) => changedRoots.push(root),
      });

      const first = store.record({
        id: 'ev-1',
        rootSessionId: 'root-1',
        at: 1000,
        kind: 'spawn',
        fromSession: 'root-1',
        toSession: 'worker-1',
        label: 'Spawned worker',
        summary: 'Run tests with token Bearer abcdef1234567890',
        stateHint: 'working',
      });
      expect(first).not.toBeNull();
      // Duplicate id is ignored cleanly
      expect(
        store.record({
          id: 'ev-1',
          rootSessionId: 'root-1',
          at: 1000,
          kind: 'spawn',
          label: 'Duplicate',
          summary: 'ignored',
        }),
      ).toBeNull();

      store.record({
        id: 'ev-2',
        rootSessionId: 'root-1',
        at: 2000,
        kind: 'message',
        fromSession: 'root-1',
        toSession: 'worker-1',
        label: 'Follow-up',
        summary: 'Check light mode contrast',
      });

      const list = store.listEvents('root-1');
      expect(list.map((e) => e.id)).toEqual(['ev-1', 'ev-2']);
      expect(list[0].summary).toContain('Bearer [redacted]');
      expect(changedRoots).toEqual(['root-1', 'root-1']);

      // Deleting a worker prunes all events referencing that worker
      store.deleteForSession('worker-1');
      expect(store.listEvents('root-1')).toEqual([]);
      db.close();
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('preserves goal completion, deduplicates cohort settlement by cohortId, and redacts titles/goals', () => {
    const sessions: SessionSummary[] = [
      makeSession({ id: 'root', title: 'Run with sk-1234567890abcdef1234', backend: 'claude', status: 'idle', lastActivity: 5000 }),
      makeSession({ id: 'w1', title: 'Worker 1', backend: 'claude', parent: 'root', status: 'idle', lastActivity: 3000 }),
      makeSession({ id: 'w2', title: 'Worker 2', backend: 'antigravity', parent: 'root', status: 'idle', lastActivity: 3200 }),
    ];
    const cohorts: MissionCohort[] = [
      {
        cohortId: 'c1',
        parentSession: 'root',
        createdAt: 1500,
        settledAt: 3300,
        members: [
          { childSession: 'w1', settled: true, settledAt: 3000, summary: 'Done 1' },
          { childSession: 'w2', settled: true, settledAt: 3300, summary: 'Done 2' },
        ],
      },
    ];
    const goal: GoalRecord = {
      id: 'g-done',
      sessionId: 'root',
      spaceId: 'main',
      objective: 'Deploy with Bearer supersecret12345678',
      verification: 'tests',
      constraints: '',
      status: 'met',
      maxTurns: 5,
      turnsUsed: 2,
      maxWallMs: 600_000,
      verifyRoundsUsed: 0,
      maxVerifyRounds: 2,
      stagnantTurns: 0,
      revision: 3,
      summary: 'Completed cleanly',
      createdBy: 'oskar',
      createdAt: 1000,
      updatedAt: 4000,
      completedAt: 4000,
      audits: [],
    };
    const snap = buildOrchestrationSnapshot({
      sessionId: 'root',
      sessions,
      cohorts,
      goal,
      recordedEvents: [
        {
          id: 'rec-cohort',
          rootSessionId: 'root',
          at: 3300,
          kind: 'cohort_settled',
          fromSession: 'w2',
          toSession: 'root',
          cohortId: 'c1',
          label: 'Cohort settled',
          summary: 'Done 1 · Done 2',
          stateHint: 'done',
        },
      ],
    });
    expect(snap.nodes[0].title).not.toContain('sk-1234567890');
    expect(snap.goal?.objective).toContain('Bearer [redacted]');
    // Both goal creation and goal completion survive!
    const goalEvents = snap.events.filter((e) => e.kind === 'goal_status');
    expect(goalEvents.map((e) => e.label)).toEqual(['Goal started', 'Goal met']);
    // Only 1 cohort_settled event survives even when recorded sender (w2) != first member (w1)!
    expect(snap.events.filter((e) => e.kind === 'cohort_settled')).toHaveLength(1);
  });

  it('builds lineage-scoped Constellation snapshot with synthetic cohort & audit backfill', () => {
    const sessions: SessionSummary[] = [
      makeSession({ id: 'root', title: 'Orchestrator', backend: 'claude', status: 'working', lastActivity: 5000 }),
      makeSession({ id: 'w1', title: 'Scout', backend: 'antigravity', parent: 'root', status: 'idle', lastActivity: 3000 }),
      makeSession({
        id: 'aud1',
        title: 'Astra audit',
        backend: 'codex',
        reviewOf: 'root',
        status: 'waiting',
        attention: 'question',
        waitingFor: 'Confirm retention cap',
        lastActivity: 4500,
      }),
      makeSession({ id: 'unrelated', title: 'Other chat', backend: 'claude', status: 'working', lastActivity: 6000 }),
    ];

    const cohorts: MissionCohort[] = [
      {
        cohortId: 'c1',
        parentSession: 'root',
        createdAt: 1500,
        settledAt: 3100,
        members: [{ childSession: 'w1', settled: true, settledAt: 3100, summary: 'Scout complete' }],
      },
    ];

    const goal: GoalRecord = {
      id: 'g1',
      sessionId: 'root',
      spaceId: 'main',
      objective: 'Ship Constellation',
      verification: 'vitest + swift test',
      constraints: '',
      status: 'verifying',
      maxTurns: 8,
      turnsUsed: 3,
      maxWallMs: 3_600_000,
      verifyBackend: 'codex',
      verifyRoundsUsed: 1,
      maxVerifyRounds: 2,
      stagnantTurns: 0,
      revision: 2,
      createdBy: 'oskar',
      createdAt: 1000,
      updatedAt: 4500,
      audits: [
        {
          id: 'ga1',
          goalId: 'g1',
          round: 1,
          auditorSessionId: 'aud1',
          backend: 'codex',
          status: 'approved',
          verdictExcerpt: 'VERDICT: APPROVED',
          createdAt: 3500,
          settledAt: 4600,
        },
      ],
    };

    const snap = buildOrchestrationSnapshot({
      sessionId: 'w1', // querying from a child resolves up to `root`!
      sessions,
      cohorts,
      goal,
      recordedEvents: [],
      sessionDetails: (sid) => ({
        model: sid === 'root' ? 'opus-4-6' : undefined,
        createdAt: sid === 'root' ? 1000 : sid === 'w1' ? 1500 : 3500,
      }),
    });

    expect(snap.rootSessionId).toBe('root');
    expect(snap.nodes.map((n) => `${n.id}:${n.role}:${n.status}`)).toEqual([
      'root:orchestrator:working',
      'w1:worker:done',
      'aud1:auditor:needs_you',
    ]);
    expect(snap.nodes.some((n) => n.id === 'unrelated')).toBe(false);
    expect(snap.activeCount).toBe(1);
    expect(snap.needsYouCount).toBe(1);
    expect(snap.edges.some((e) => e.from === 'root' && e.to === 'w1' && e.kind === 'spawn')).toBe(true);
    expect(snap.edges.some((e) => e.from === 'root' && e.to === 'aud1' && e.kind === 'audit')).toBe(true);
    expect(snap.events.some((e) => e.kind === 'cohort_settled')).toBe(true);
    expect(snap.events.some((e) => e.kind === 'audit_verdict' && e.stateHint === 'done')).toBe(true);
  });
});
