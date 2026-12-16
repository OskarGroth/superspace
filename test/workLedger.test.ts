// Wave 1A Work Ledger tests:
// - In-place migration from legacy `mission_tasks` -> `work_items` + `work_links` + `work_operations`
// - Goal column consolidation + `goals.work_id`
// - Optimistic concurrency (`expectedRevision` -> 409) & atomic idempotency (`work_operations`)
// - Evidence protection (`Spaces.removePlacement` preserves work-linked artifacts)
// - Canonical `resolveProjectKey` across main git repo & linked worktrees + async `backfillWorkProjectKeys`
// - `/api/health` visibility when recovering from a corrupt database

import { afterEach, describe, expect, it } from 'vitest';
import { createHash } from 'node:crypto';
import { execFileSync, spawn, type ChildProcess } from 'node:child_process';
import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, unlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { fileURLToPath } from 'node:url';
import { Db } from '../server/db.ts';
import { DriveError } from '../server/driver.ts';
import { MissionEngine } from '../server/missions.ts';
import { DEFAULT_SPACE_ID, Spaces } from '../server/spaces.ts';
import { backfillWorkProjectKeys, clearProjectKeyCache, resolveProjectKey, WorkLedger } from '../server/work.ts';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const FAKE_CLAUDE = join(ROOT, 'tools', 'fake-claude.ts');

const tempDirs: string[] = [];

function makeTempDir(prefix = 'superspace-work-ledger-'): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}

afterEach(() => {
  clearProjectKeyCache();
  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

describe('Wave 1A: Legacy mission_tasks -> work_items/work_links in-place migration & goal columns', () => {
  it('migrates all legacy mission_tasks statuses, owner_session, outcome_artifact_id, and goals.work_id cleanly', () => {
    const dir = makeTempDir();
    // Create a fresh DB, then wind it back to pre-v22 (v21) with a populated legacy `mission_tasks` table & legacy `goals` table.
    const bootstrap = Db.in(dir);
    bootstrap.close();

    const legacy = new DatabaseSync(join(dir, 'superspace.db'));
    legacy.exec(`
      PRAGMA foreign_keys = OFF;
      DROP TABLE IF EXISTS work_links;
      DROP TABLE IF EXISTS work_operations;
      DROP TABLE IF EXISTS work_items;
      DROP TABLE IF EXISTS goal_push_sent;
      DROP TABLE IF EXISTS goals;

      CREATE TABLE goals (
        id TEXT PRIMARY KEY,
        session_id TEXT NOT NULL,
        space_id TEXT NOT NULL,
        objective TEXT NOT NULL,
        verification TEXT NOT NULL DEFAULT '',
        constraints TEXT NOT NULL DEFAULT '',
        status TEXT NOT NULL DEFAULT 'active',
        max_turns INTEGER NOT NULL DEFAULT 10,
        turns_used INTEGER NOT NULL DEFAULT 0,
        max_wall_ms INTEGER NOT NULL DEFAULT 3600000,
        verify_backend TEXT,
        verify_profile TEXT,
        verify_rounds_used INTEGER NOT NULL DEFAULT 0,
        max_verify_rounds INTEGER NOT NULL DEFAULT 2,
        active_audit_session_id TEXT,
        last_progress_digest TEXT,
        stagnant_turns INTEGER NOT NULL DEFAULT 0,
        pending_dispatch_cid TEXT,
        pending_dispatch_prompt TEXT,
        allow_exited_resume INTEGER NOT NULL DEFAULT 0,
        revision INTEGER NOT NULL DEFAULT 1,
        summary TEXT,
        pause_reason TEXT,
        created_by TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        completed_at INTEGER
      );

      CREATE TABLE mission_tasks (
        id TEXT PRIMARY KEY,
        space_id TEXT NOT NULL,
        title TEXT NOT NULL,
        description TEXT,
        status TEXT NOT NULL DEFAULT 'pending',
        owner_session TEXT,
        creator_session TEXT,
        cohort_id TEXT,
        depends_on_json TEXT NOT NULL DEFAULT '[]',
        outcome_artifact_id TEXT,
        outcome_note TEXT,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );

      INSERT INTO thread_segments (thread_id, seq, session_id, backend, handoff_mode, started_at, last_seen_at, last_seen_entry_count)
      VALUES ('thread-root-1', 0, 'thread-root-1', 'claude', 'initial', 100, 100, 1),
             ('thread-root-1', 1, 'sess-codex-seg', 'codex', 'full_brief', 200, 200, 2);

      INSERT INTO mission_tasks (id, space_id, title, description, status, owner_session, creator_session, cohort_id, depends_on_json, outcome_artifact_id, outcome_note, created_at, updated_at)
      VALUES
        ('task:pending1', 'main', 'Pending task', 'desc 1', 'pending', 'sess-plain', 'oskar', 'coh-1', '[]', NULL, NULL, 1000, 1000),
        ('task:active1', 'main', 'Active task', NULL, 'in_progress', 'sess-codex-seg', 'sess-lead', NULL, '["task:pending1"]', 'document:plan-1', NULL, 1100, 1150),
        ('task:blocked1', 'main', 'Blocked task', NULL, 'blocked', 'sess-b', 'oskar', NULL, '[]', NULL, 'Waiting on token', 1200, 1250),
        ('task:done1', 'space-2', 'Shipped task', 'done desc', 'done', 'sess-c', 'oskar', NULL, '[]', 'visual:proof-1', 'All tests green', 1300, 1399),
        ('task:failed1', 'main', 'Failed task', NULL, 'failed', 'sess-d', 'oskar', NULL, '[]', NULL, 'CI build failed on lint', 1400, 1450),
        ('task:canceled1', 'main', 'Canceled task', NULL, 'canceled', NULL, 'oskar', NULL, '[]', NULL, NULL, 1500, 1550);

      PRAGMA user_version = 21;
    `);
    legacy.close();

    // Reopen through Db.in() — triggers pre-migration backup + migrations 22 & 23.
    const db = Db.in(dir);
    try {
      // Legacy mission_tasks table must be gone (zero parallel second task store).
      const legacyTable = db.sql
        .prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'mission_tasks'")
        .get();
      expect(legacyTable).toBeUndefined();

      // Consolidated goal columns + goals.work_id + index + goal_push_sent table must exist.
      const goalCols = new Set(
        (db.sql.prepare('PRAGMA table_info(goals)').all() as Array<{ name: string }>).map((c) => c.name),
      );
      expect(goalCols.has('check_command')).toBe(true);
      expect(goalCols.has('last_check_json')).toBe(true);
      expect(goalCols.has('resolved_verify_backend')).toBe(true);
      expect(goalCols.has('check_in_flight_at')).toBe(true);
      expect(goalCols.has('work_id')).toBe(true);
      const goalIdx = db.sql
        .prepare("SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'goals_work_id'")
        .get();
      expect(goalIdx).toEqual({ name: 'goals_work_id' });

      const ledger = new WorkLedger(db);
      const items = ledger.listWorkItems({ includeLinks: true });
      expect(items.length).toBe(6);

      const byId = new Map(items.map((item) => [item.id, item]));

      expect(byId.get('task:pending1')).toMatchObject({
        id: 'task:pending1',
        status: 'pending',
        delegateThread: 'sess-plain',
        cohortId: 'coh-1',
        revision: 1,
      });

      // Legacy in_progress -> active, switched session resolved via thread_segments, outcome_artifact_id -> work_links.
      const active = byId.get('task:active1')!;
      expect(active.status).toBe('active');
      expect(active.delegateThread).toBe('thread-root-1');
      expect(active.dependsOn).toEqual(['task:pending1']);
      expect(active.links).toEqual(
        expect.arrayContaining([
          expect.objectContaining({ kind: 'artifact', target: 'document:plan-1', role: 'outcome' }),
          expect.objectContaining({ kind: 'thread', target: 'thread-root-1', role: 'builder' }),
        ]),
      );

      // Legacy blocked preserves note.
      const blocked = byId.get('task:blocked1')!;
      expect(blocked.status).toBe('blocked');
      expect(blocked.blockedNote).toBe('Waiting on token');

      // Legacy done sets shippedAt and migrates outcome artifact link.
      const done = byId.get('task:done1')!;
      expect(done.status).toBe('done');
      expect(done.spaceId).toBe('space-2');
      expect(done.shippedAt).toBe(1399);
      expect(done.outcomeNote).toBe('All tests green');
      expect(done.links).toEqual(
        expect.arrayContaining([
          expect.objectContaining({ kind: 'artifact', target: 'visual:proof-1', role: 'outcome' }),
        ]),
      );

      // Legacy failed -> blocked while preserving failure note.
      const failed = byId.get('task:failed1')!;
      expect(failed.status).toBe('blocked');
      expect(failed.outcomeNote).toBe('CI build failed on lint');
      expect(failed.blockedNote).toBe('CI build failed on lint');

      // Legacy canceled stays canceled.
      expect(byId.get('task:canceled1')?.status).toBe('canceled');

      // Legacy MissionEngine adapter reads all migrated tasks seamlessly.
      const engine = new MissionEngine(db);
      const legacyView = engine.listTasks();
      expect(legacyView.length).toBe(6);
      expect(engine.getTask('task:active1')).toMatchObject({
        status: 'in_progress',
        ownerSession: 'thread-root-1',
        outcomeArtifactId: 'document:plan-1',
      });
    } finally {
      db.close();
    }
  });
});

describe('Wave 1A: WorkLedger optimistic concurrency, idempotency, hierarchy, and links', () => {
  it('enforces expectedRevision (409 on mismatch) and atomic work_operations idempotency', () => {
    const dir = makeTempDir();
    let clock = 1_700_000_000_000;
    const db = Db.in(dir);
    try {
      const ledger = new WorkLedger(db, { now: () => clock });

      // 1. Idempotent createWorkItem: replay returns exact stored item without duplicating rows.
      const created1 = ledger.createWorkItem({
        title: 'Ship Work Ledger',
        description: 'Wave 1A host foundation',
        actor: 'agent-1',
        operationId: 'op-create-1',
      });
      expect(created1.replayed).toBe(false);
      expect(created1.data.revision).toBe(1);

      clock += 1000;
      const createdReplay = ledger.createWorkItem({
        title: 'Ship Work Ledger',
        description: 'Wave 1A host foundation',
        actor: 'agent-1',
        operationId: 'op-create-1',
      });
      expect(createdReplay.replayed).toBe(true);
      expect(createdReplay.data.id).toBe(created1.data.id);
      expect(ledger.listWorkItems().length).toBe(1);

      // Reusing the same operationId with a DIFFERENT payload rejects with 409!
      expect(() =>
        ledger.createWorkItem({
          title: 'Different title',
          actor: 'agent-1',
          operationId: 'op-create-1',
        }),
      ).toThrowError(DriveError);
      try {
        ledger.createWorkItem({ title: 'Different title', actor: 'agent-1', operationId: 'op-create-1' });
      } catch (err) {
        expect(err).toBeInstanceOf(DriveError);
        expect((err as DriveError).status).toBe(409);
      }

      // 2. Optimistic concurrency (`expectedRevision`): matching revision succeeds; stale revision rejects with 409.
      clock += 1000;
      const updated = ledger.updateWorkItem(created1.data.id, {
        status: 'active',
        expectedRevision: 1,
        actor: 'agent-1',
        operationId: 'op-update-1',
      });
      expect(updated.replayed).toBe(false);
      expect(updated.data.status).toBe('active');
      expect(updated.data.revision).toBe(2);

      // Replaying exact same update returns stored result even though DB revision is now 2!
      const updateReplay = ledger.updateWorkItem(created1.data.id, {
        status: 'active',
        expectedRevision: 1,
        actor: 'agent-1',
        operationId: 'op-update-1',
      });
      expect(updateReplay.replayed).toBe(true);
      expect(updateReplay.data.revision).toBe(2);

      // New operation with stale expectedRevision (1 instead of 2) fails with 409.
      let conflictErr: unknown;
      try {
        ledger.updateWorkItem(created1.data.id, {
          title: 'Stale write',
          expectedRevision: 1,
          actor: 'agent-2',
          operationId: 'op-stale-1',
        });
      } catch (err) {
        conflictErr = err;
      }
      expect(conflictErr).toBeInstanceOf(DriveError);
      expect((conflictErr as DriveError).status).toBe(409);
      expect(ledger.getWorkItem(created1.data.id)?.title).toBe('Ship Work Ledger');
      // Failed operation must NOT leave an operation receipt behind.
      expect(ledger.getOperation('agent-2', 'op-stale-1')).toBeUndefined();

      // 3. 1-level parent hierarchy & links with reverse lookup + cascade delete.
      const child = ledger.createWorkItem({ title: 'Sub-task', parentId: created1.data.id }).data;
      expect(child.parentId).toBe(created1.data.id);
      expect(() => ledger.createWorkItem({ title: 'Too deep', parentId: child.id })).toThrow(/1 level/i);

      const linkRes = ledger.addLink({
        workId: child.id,
        kind: 'artifact',
        target: 'visual:diff-123',
        role: 'proof',
        version: 'sha256:abc',
        actor: 'agent-1',
        operationId: 'op-link-1',
      });
      expect(linkRes.replayed).toBe(false);
      expect(linkRes.data.version).toBe('sha256:abc');
      expect(ledger.findWorkIdsByLink('artifact', 'visual:diff-123')).toEqual([child.id]);
      expect(ledger.hasArtifactLink('visual:diff-123')).toBe(true);

      // Deleting child cascades its work_links rows cleanly.
      ledger.deleteWorkItem(child.id);
      expect(ledger.hasArtifactLink('visual:diff-123')).toBe(false);
      expect(ledger.findWorkIdsByLink('artifact', 'visual:diff-123')).toEqual([]);
    } finally {
      db.close();
    }
  });
});

describe('Wave 1A: Evidence protection in Spaces.removePlacement', () => {
  it('preserves artifacts linked in work_links while still reclaiming unreferenced artifacts', () => {
    const dir = makeTempDir();
    const db = Db.in(dir);
    try {
      const spaces = new Spaces(db);
      const ledger = new WorkLedger(db);

      const proofDoc = spaces.createArtifact(DEFAULT_SPACE_ID, {
        kind: 'document',
        title: 'Verification Proof',
        content: 'All checks passed.',
      });
      const ephemeralDoc = spaces.createArtifact(DEFAULT_SPACE_ID, {
        kind: 'document',
        title: 'Scratchpad Note',
        content: 'Disposable note.',
      });

      const work = ledger.createWorkItem({ title: 'Ship evidence protection' }).data;
      ledger.addLink({
        workId: work.id,
        kind: 'artifact',
        target: proofDoc.artifact.id,
        role: 'proof',
      });

      // Remove both placements from the canvas.
      spaces.removePlacement(DEFAULT_SPACE_ID, proofDoc.placement.id);
      spaces.removePlacement(DEFAULT_SPACE_ID, ephemeralDoc.placement.id);

      // Both canvas placements are gone.
      const remainingPlacements = db.sql.prepare('SELECT artifact_id FROM placements').all() as Array<{ artifact_id: string }>;
      expect(remainingPlacements).toEqual([]);

      // Unreferenced ephemeral artifact IS deleted to reclaim quota.
      const ephemeralRow = db.sql.prepare('SELECT id FROM artifacts WHERE id = ?').get(ephemeralDoc.artifact.id);
      expect(ephemeralRow).toBeUndefined();

      // Work-linked proof artifact MUST survive as durable evidence!
      const proofRow = db.sql.prepare('SELECT id, title, content FROM artifacts WHERE id = ?').get(proofDoc.artifact.id);
      expect(proofRow).toEqual({
        id: proofDoc.artifact.id,
        title: 'Verification Proof',
        content: 'All checks passed.',
      });
    } finally {
      db.close();
    }
  });
});

describe('Wave 1A: Canonical resolveProjectKey & async backfillWorkProjectKeys', () => {
  it('maps a main git repo, its subdirectories, and its isolated linked worktree to the exact same project_key', async () => {
    const base = makeTempDir('superspace-git-proj-');
    const mainRepo = join(base, 'repo');
    const mainSub = join(mainRepo, 'packages', 'core');
    const wtDir = join(mainRepo, '.superspace', 'worktrees', 'wt-alpha');
    const extWtDir = join(base, 'external-wt');
    const plainDir = join(base, 'not-a-repo');

    mkdirSync(mainSub, { recursive: true });
    mkdirSync(plainDir, { recursive: true });

    const gitEnv = {
      ...process.env,
      GIT_AUTHOR_NAME: 'Test',
      GIT_AUTHOR_EMAIL: 'test@example.com',
      GIT_COMMITTER_NAME: 'Test',
      GIT_COMMITTER_EMAIL: 'test@example.com',
    };
    execFileSync('git', ['init', '-b', 'main'], { cwd: mainRepo, env: gitEnv, stdio: 'ignore' });
    writeFileSync(join(mainSub, 'index.ts'), 'export const ok = true;\n');
    execFileSync('git', ['add', '.'], { cwd: mainRepo, env: gitEnv, stdio: 'ignore' });
    execFileSync('git', ['commit', '-m', 'init'], { cwd: mainRepo, env: gitEnv, stdio: 'ignore' });

    mkdirSync(join(mainRepo, '.superspace', 'worktrees'), { recursive: true });
    execFileSync('git', ['worktree', 'add', '-b', 'wt-alpha', wtDir], { cwd: mainRepo, env: gitEnv, stdio: 'ignore' });
    execFileSync('git', ['worktree', 'add', '-b', 'wt-ext', extWtDir], { cwd: mainRepo, env: gitEnv, stdio: 'ignore' });

    const expectedRoot = realpathSync(mainRepo);
    expect(resolveProjectKey(mainRepo)).toBe(expectedRoot);
    expect(resolveProjectKey(mainSub)).toBe(expectedRoot);
    expect(resolveProjectKey(wtDir)).toBe(expectedRoot);
    expect(resolveProjectKey(join(wtDir, 'packages', 'core'))).toBe(expectedRoot);
    expect(resolveProjectKey(extWtDir)).toBe(expectedRoot);
    expect(resolveProjectKey(plainDir)).toBe(realpathSync(plainDir));

    // Verify async backfillWorkProjectKeys fills null project_key rows from worktree links and session cwds.
    const stateDir = makeTempDir('superspace-backfill-');
    const db = Db.in(stateDir);
    try {
      const ledger = new WorkLedger(db);
      const fromSession = ledger.createWorkItem({ title: 'From session', delegateThread: 'sess-wt' }).data;
      const fromWorktreeLink = ledger.createWorkItem({ title: 'From worktree link' }).data;
      ledger.addLink({ workId: fromWorktreeLink.id, kind: 'worktree', target: extWtDir, role: 'linked' });
      const alreadySet = ledger.createWorkItem({ title: 'Already set', projectKey: '/custom/key' }).data;

      expect(fromSession.projectKey).toBeUndefined();
      expect(fromWorktreeLink.projectKey).toBeUndefined();

      const count = await backfillWorkProjectKeys(db, (sid) => (sid === 'sess-wt' ? wtDir : undefined), { batchSize: 1 });
      expect(count).toBe(2);

      expect(ledger.getWorkItem(fromSession.id)?.projectKey).toBe(expectedRoot);
      expect(ledger.getWorkItem(fromWorktreeLink.id)?.projectKey).toBe(expectedRoot);
      expect(ledger.getWorkItem(alreadySet.id)?.projectKey).toBe('/custom/key');
    } finally {
      db.close();
    }
  });
});

describe('Wave 1A: /api/health corruption recovery visibility', () => {
  let host: ChildProcess | undefined;

  afterEach(() => {
    host?.kill();
    host = undefined;
  });

  it('surfaces recoveredFromCorruption in /api/health problems instead of silently presenting an empty DB', async () => {
    const dir = makeTempDir('superspace-health-corrupt-');
    const stateDir = join(dir, 'state');
    const claudeDir = join(dir, 'claude');
    mkdirSync(stateDir, { recursive: true });
    mkdirSync(join(claudeDir, 'projects'), { recursive: true });
    writeFileSync(join(stateDir, 'superspace.db'), 'corrupted garbage bytes not sqlite at all');

    const port = 4960 + Math.floor(Math.random() * 120);
    host = spawn(process.execPath, [join(ROOT, 'server', 'main.ts')], {
      env: {
        ...process.env,
        PORT: String(port),
        SUPERSPACE_CLAUDE_DIR: claudeDir,
        SUPERSPACE_STATE_DIR: stateDir,
        SUPERSPACE_CLAUDE_BIN: FAKE_CLAUDE,
        SUPERSPACE_SERVE_SOCKET: 'off',
      },
      stdio: 'ignore',
    });

    let health: { ok?: boolean; problems?: string[]; claude?: { version?: string } } | undefined;
    for (let i = 0; i < 150 && !health?.claude?.version; i++) {
      await new Promise((r) => setTimeout(r, 100));
      health = await fetch(`http://127.0.0.1:${port}/api/health`).then((r) => r.json(), () => undefined);
    }

    expect(health?.ok).toBe(false);
    expect(health?.problems?.some((p) => /corrupted database.*superspace\.db\.corrupt-/i.test(p))).toBe(true);
  }, 30_000);
});

describe('Wave 1A: P1/P2 audit invariants (concurrency, deps, proof revisions, logical thread stalls, separate-git-dir)', () => {
  it('bumps child revision on parent delete, clears goals.work_id, enforces dep readiness on create/dep-update, and hashes raw caller input', () => {
    const dir = makeTempDir('superspace-audit-work-');
    let clock = 1_700_000_000_000;
    const db = Db.in(dir);
    try {
      const ledger = new WorkLedger(db, { now: () => clock });
      const dep = ledger.createWorkItem({ title: 'Pending dep' }).data;

      // Creating an active/review/done item with an unfinished dependency must fail with 409.
      for (const badStatus of ['active', 'review', 'done'] as const) {
        let caught: unknown;
        try {
          ledger.createWorkItem({ title: `Bad ${badStatus}`, status: badStatus, dependsOn: [dep.id] });
        } catch (err) {
          caught = err;
        }
        expect(caught).toBeInstanceOf(DriveError);
        expect((caught as DriveError).status).toBe(409);
      }

      // Adding an unfinished dependency to an already-active item must also fail with 409.
      const active = ledger.createWorkItem({ title: 'Already active', status: 'active' }).data;
      let depUpdateErr: unknown;
      try {
        ledger.updateWorkItem(active.id, { dependsOn: [dep.id] });
      } catch (err) {
        depUpdateErr = err;
      }
      expect(depUpdateErr).toBeInstanceOf(DriveError);
      expect((depUpdateErr as DriveError).status).toBe(409);

      // Deleting a parent bumps child revision & updated_at (so stale expectedRevision -> 409) and clears goals.work_id.
      const parent = ledger.createWorkItem({ title: 'Parent' }).data;
      const child = ledger.createWorkItem({ title: 'Child', parentId: parent.id }).data;
      expect(child.revision).toBe(1);
      db.sql
        .prepare(
          `INSERT INTO goals (id, session_id, space_id, work_id, objective, status, created_by, created_at, updated_at)
           VALUES ('goal-1', 's-1', 'main', ?, 'Ship it', 'active', 'oskar', ?, ?)`,
        )
        .run(parent.id, clock, clock);

      clock += 5000;
      ledger.deleteWorkItem(parent.id);
      const childAfter = ledger.getWorkItem(child.id)!;
      expect(childAfter.parentId).toBeUndefined();
      expect(childAfter.revision).toBe(2);
      expect(childAfter.updatedAt).toBe(clock);
      expect(() => ledger.updateWorkItem(child.id, { title: 'Stale', expectedRevision: 1 })).toThrowError(DriveError);
      expect((db.sql.prepare("SELECT work_id FROM goals WHERE id = 'goal-1'").get() as { work_id: string | null }).work_id).toBeNull();

      // Raw caller input hashing: retrying identical request after session acquires a thread mapping replays cleanly.
      const first = ledger.createWorkItem({
        title: 'Idempotent raw hash',
        delegateThread: 'sess-raw',
        actor: 'agent-1',
        operationId: 'op-raw-1',
      });
      expect(first.replayed).toBe(false);
      db.sql
        .prepare(
          `INSERT INTO thread_segments (thread_id, seq, session_id, backend, handoff_mode, started_at, last_seen_at, last_seen_entry_count)
           VALUES ('thread-merged', 0, 'sess-raw', 'claude', 'initial', 1, 1, 1)`,
        )
        .run();
      const replay = ledger.createWorkItem({
        title: 'Idempotent raw hash',
        delegateThread: 'sess-raw',
        actor: 'agent-1',
        operationId: 'op-raw-1',
      });
      expect(replay.replayed).toBe(true);
      expect(replay.data.id).toBe(first.data.id);

      // addLink request_hash includes createdBy (same operationId with different createdBy -> 409).
      ledger.addLink({
        workId: first.data.id,
        kind: 'pr',
        target: 'https://example.test/pr/41',
        role: 'linked',
        createdBy: 'alice',
        actor: 'agent-1',
        operationId: 'op-link-cb',
      });
      let linkConflict: unknown;
      try {
        ledger.addLink({
          workId: first.data.id,
          kind: 'pr',
          target: 'https://example.test/pr/41',
          role: 'linked',
          createdBy: 'bob',
          actor: 'agent-1',
          operationId: 'op-link-cb',
        });
      } catch (err) {
        linkConflict = err;
      }
      expect(linkConflict).toBeInstanceOf(DriveError);
      expect((linkConflict as DriveError).status).toBe(409);
    } finally {
      db.close();
    }
  });

  it('preserves independent proof links + pinned artifact revisions across 25 edits, and reclaims orphaned artifacts on unlink', () => {
    const dir = makeTempDir('superspace-audit-proof-');
    const db = Db.in(dir);
    try {
      const spaces = new Spaces(db);
      const engine = new MissionEngine(db);
      const doc = spaces.createArtifact(DEFAULT_SPACE_ID, {
        kind: 'document',
        title: 'Proof Spec',
        content: 'rev-1 content',
      });

      const task = engine.createTask({ title: 'Verify proof', outcomeArtifactId: doc.artifact.id });
      // Attach an independent `proof` link pinned to revision 1 on the exact same artifact.
      engine.work.addLink({
        workId: task.id,
        kind: 'artifact',
        target: doc.artifact.id,
        role: 'proof',
        version: '1',
      });

      // Edit the artifact 24 more times (exceeding the 20-snapshot prune cap).
      for (let i = 2; i <= 25; i++) {
        spaces.updateArtifact(DEFAULT_SPACE_ID, doc.artifact.id, { content: `rev-${i} content` });
      }
      // Pinned revision 1 MUST survive pruning, whereas unpinned revision 2 is pruned.
      const rev1 = db.sql
        .prepare('SELECT revision, content FROM artifact_revisions WHERE artifact_id = ? AND revision = 1')
        .get(doc.artifact.id) as { revision: number; content: string } | undefined;
      const rev2 = db.sql
        .prepare('SELECT revision FROM artifact_revisions WHERE artifact_id = ? AND revision = 2')
        .get(doc.artifact.id);
      expect(rev1).toEqual({ revision: 1, content: 'rev-1 content' });
      expect(rev2).toBeUndefined();

      // Remove canvas placement: artifact stays because both `proof` and `outcome` links exist.
      spaces.removePlacement(DEFAULT_SPACE_ID, doc.placement.id);
      expect(db.sql.prepare('SELECT id FROM artifacts WHERE id = ?').get(doc.artifact.id)).toBeDefined();

      // Pin version on the `outcome` link too, then re-pass the unchanged outcomeArtifactId via legacy updateTask — version MUST stay intact!
      engine.work.addLink({
        workId: task.id,
        kind: 'artifact',
        target: doc.artifact.id,
        role: 'outcome',
        version: '3',
      });
      engine.updateTask(task.id, { outcomeArtifactId: doc.artifact.id });
      const outcomeLink = engine.work.listLinks(task.id).find((l) => l.kind === 'artifact' && l.role === 'outcome');
      expect(outcomeLink?.version).toBe('3');

      // Clearing legacy `outcomeArtifactId` must NOT destroy the independent `proof` link or the artifact.
      engine.updateTask(task.id, { outcomeArtifactId: null });
      const remainingLinks = engine.work.listLinks(task.id).filter((l) => l.kind === 'artifact');
      expect(remainingLinks.map((l) => l.role)).toEqual(['proof']);
      expect(db.sql.prepare('SELECT id FROM artifacts WHERE id = ?').get(doc.artifact.id)).toBeDefined();

      // Removing the final `proof` link on the unplaced artifact reclaims it so quota never leaks.
      engine.work.removeLink(task.id, 'artifact', doc.artifact.id, { role: 'proof' });
      expect(db.sql.prepare('SELECT id FROM artifacts WHERE id = ?').get(doc.artifact.id)).toBeUndefined();
    } finally {
      db.close();
    }
  });

  it('resolves switched logical threads in evaluateStalls, round-trips legacy failed, and clears blocked_note/shipped_by', () => {
    const dir = makeTempDir('superspace-audit-missions-');
    let clock = 1_700_000_000_000;
    const db = Db.in(dir);
    try {
      db.sql
        .prepare(
          `INSERT INTO thread_segments (thread_id, seq, session_id, backend, handoff_mode, started_at, last_seen_at, last_seen_entry_count)
           VALUES ('s-root', 0, 's-root', 'claude', 'initial', 1, 1, 1),
                  ('s-root', 1, 's-codex', 'codex', 'full_brief', 2, 2, 1)`,
        )
        .run();
      db.sql
        .prepare("INSERT INTO thread_active (thread_id, active_session_id, updated_at) VALUES ('s-root', 's-codex', 2)")
        .run();

      const engine = new MissionEngine(db, { now: () => clock, stallThresholdMs: 5 * 60_000 });
      const t = engine.createTask({ title: 'Switched thread work', ownerSession: 's-codex' });
      engine.updateTask(t.id, { status: 'in_progress' });

      // Advance past stall threshold while root segment is idle, but active switched segment `s-codex` is working.
      clock += 10 * 60_000;
      const noStall = engine.evaluateStalls({
        sessions: [
          { id: 's-root', title: 'Claude root', status: 'idle', lastActivity: clock - 10 * 60_000 },
          { id: 's-codex', title: 'Codex active', status: 'working', lastActivity: clock },
        ],
      });
      expect(noStall).toEqual([]);

      // When active switched segment ALSO goes idle past threshold, stall alert fires.
      const stalled = engine.evaluateStalls({
        sessions: [
          { id: 's-root', title: 'Claude root', status: 'idle', lastActivity: clock - 10 * 60_000 },
          { id: 's-codex', title: 'Codex active', status: 'idle', lastActivity: clock - 10 * 60_000 },
        ],
      });
      expect(stalled.length).toBe(1);
      expect(stalled[0]!.sessionId).toBe('s-codex');

      // Legacy `failed` round-trips cleanly and clearing outcomeNote clears blocked_note; reopening clears shipped_by.
      const failed = engine.updateTask(t.id, { status: 'failed', outcomeNote: 'Tests broke' });
      expect(failed.status).toBe('failed');
      expect(failed.outcomeNote).toBe('Tests broke');
      expect(engine.work.getWorkItem(t.id)?.status).toBe('blocked');

      const clearedFailed = engine.updateTask(t.id, { outcomeNote: null });
      expect(clearedFailed.status).toBe('failed');
      expect(clearedFailed.outcomeNote).toBeUndefined();

      engine.updateTask(t.id, { status: 'blocked', outcomeNote: 'Need key' });
      const clearedBlocked = engine.updateTask(t.id, { outcomeNote: null });
      expect(clearedBlocked.outcomeNote).toBeUndefined();
      expect(engine.work.getWorkItem(t.id)?.blockedNote).toBeUndefined();

      engine.work.updateWorkItem(t.id, { status: 'done', shippedBy: 'oskar' });
      expect(engine.work.getWorkItem(t.id)?.shippedBy).toBe('oskar');
      engine.updateTask(t.id, { status: 'in_progress' });
      const reopened = engine.work.getWorkItem(t.id)!;
      expect(reopened.shippedAt).toBeUndefined();
      expect(reopened.shippedBy).toBeUndefined();
    } finally {
      db.close();
    }
  });

  it('handles retargeted symlinks, --separate-git-dir worktrees, and revision-bumped backfillWorkProjectKeys', async () => {
    const base = makeTempDir('superspace-audit-git-');
    const gitEnv = {
      ...process.env,
      GIT_AUTHOR_NAME: 'Test',
      GIT_AUTHOR_EMAIL: 'test@example.com',
      GIT_COMMITTER_NAME: 'Test',
      GIT_COMMITTER_EMAIL: 'test@example.com',
    };

    // 1. --separate-git-dir main checkout and linked worktree must map to identical project_key.
    const sepGitDir = join(base, 'sep-git-dir');
    const sepMain = join(base, 'sep-main');
    const sepWt = join(base, 'sep-wt');
    execFileSync('git', ['init', '-b', 'main', `--separate-git-dir=${sepGitDir}`, sepMain], { env: gitEnv, stdio: 'ignore' });
    writeFileSync(join(sepMain, 'a.txt'), 'hi\n');
    execFileSync('git', ['add', '.'], { cwd: sepMain, env: gitEnv, stdio: 'ignore' });
    execFileSync('git', ['commit', '-m', 'init'], { cwd: sepMain, env: gitEnv, stdio: 'ignore' });
    execFileSync('git', ['worktree', 'add', '-b', 'wt1', sepWt], { cwd: sepMain, env: gitEnv, stdio: 'ignore' });

    const expectedSepKey = realpathSync(sepGitDir);
    expect(resolveProjectKey(sepMain)).toBe(expectedSepKey);
    expect(resolveProjectKey(sepWt)).toBe(expectedSepKey);

    // 2. Retargeted symlink must NOT return stale cached project_key.
    const dirA = join(base, 'dir-a');
    const dirB = join(base, 'dir-b');
    const linkPath = join(base, 'current-link');
    mkdirSync(dirA);
    mkdirSync(dirB);
    symlinkSync(dirA, linkPath);
    expect(resolveProjectKey(linkPath)).toBe(realpathSync(dirA));
    unlinkSync(linkPath);
    symlinkSync(dirB, linkPath);
    expect(resolveProjectKey(linkPath)).toBe(realpathSync(dirB));

    // 3. backfillWorkProjectKeys bumps revision & updated_at cleanly.
    const stateDir = makeTempDir('superspace-audit-bf-');
    const db = Db.in(stateDir);
    try {
      const ledger = new WorkLedger(db, { now: () => 1000 });
      const item = ledger.createWorkItem({ title: 'Needs backfill', delegateThread: 's-bf' }).data;
      expect(item.revision).toBe(1);
      const count = await backfillWorkProjectKeys(db, () => sepWt, { now: () => 2000 });
      expect(count).toBe(1);
      const after = ledger.getWorkItem(item.id)!;
      expect(after.projectKey).toBe(expectedSepKey);
      expect(after.revision).toBe(2);
      expect(after.updatedAt).toBe(2000);
    } finally {
      db.close();
    }
  });

  it('enforces all 4 Milestone invariants: default task kind, max 2 levels (no milestone-in-milestone), multi-repo milestones, and clean kind conversion', async () => {
    const dir = makeTempDir('superspace-milestones-');
    const db = Db.in(dir);
    try {
      const ledger = new WorkLedger(db);

      // Default kind is 'task'
      const looseTask = ledger.createWorkItem({ title: 'Fix typo' }).data;
      expect(looseTask.kind).toBe('task');

      // Multi-repo milestone: projectKey is optional and NOT force-backfilled
      const milestone = ledger.createWorkItem({
        title: 'v0.1 Launch',
        kind: 'milestone',
        creatorSession: 's-creator',
      }).data;
      expect(milestone.kind).toBe('milestone');
      expect(milestone.projectKey).toBeUndefined();

      const backfilled = await backfillWorkProjectKeys(db, () => '/Users/oskar/superspace');
      expect(backfilled).toBe(0);
      expect(ledger.getWorkItem(milestone.id)?.projectKey).toBeUndefined();

      // Tasks can live under a milestone across multiple repos
      const childA = ledger.createWorkItem({
        title: 'Ship API',
        parentId: milestone.id,
        projectKey: '/Users/oskar/backend',
      }).data;
      const childB = ledger.createWorkItem({
        title: 'Ship iOS UI',
        parentId: milestone.id,
        projectKey: '/Users/oskar/ios',
      }).data;
      expect(childA.kind).toBe('task');
      expect(childA.parentId).toBe(milestone.id);
      expect(childB.parentId).toBe(milestone.id);

      // Invariant 1: Reject creating a milestone inside another milestone
      expect(() =>
        ledger.createWorkItem({ title: 'Nested milestone', kind: 'milestone', parentId: milestone.id }),
      ).toThrow(/Milestones cannot be nested inside another milestone/i);

      // Reject moving an existing milestone inside another milestone
      const milestone2 = ledger.createWorkItem({ title: 'v0.2 Polish', kind: 'milestone' }).data;
      expect(() =>
        ledger.updateWorkItem(milestone2.id, { parentId: milestone.id, expectedRevision: milestone2.revision }),
      ).toThrow(/Milestones cannot be nested inside another milestone/i);

      // Reject converting a nested child task into a milestone
      expect(() =>
        ledger.updateWorkItem(childA.id, { kind: 'milestone', expectedRevision: childA.revision }),
      ).toThrow(/Milestones cannot be nested inside another milestone/i);

      // Reject agentCreateChild with kind: 'milestone' inside a milestone
      const latestMs = ledger.getWorkItem(milestone.id)!;
      expect(() =>
        ledger.agentCreateChild({
          parentId: milestone.id,
          kind: 'milestone',
          title: 'Sub milestone',
          expectedRevision: latestMs.revision,
          operationId: 'op-bad-ms',
          actor: 'agent-1',
          creatorSession: 'agent-1',
        }),
      ).toThrow(/Milestones cannot be nested inside another milestone/i);

      // Converting a top-level task cleanly to a milestone succeeds
      const promoted = ledger.updateWorkItem(looseTask.id, {
        kind: 'milestone',
        expectedRevision: looseTask.revision,
      }).data;
      expect(promoted.kind).toBe('milestone');

      // P1 #5: Milestones cannot reserve or attach a Goal at the ledger layer
      expect(() => ledger.reserveForLaunch(milestone.id, 'attempt-ms-goal')).toThrow(
        /Milestones are grouping containers and cannot launch a Goal/i,
      );
      expect(() =>
        ledger.attachGoalToWorkItem({ workId: milestone.id, threadId: 's-creator' }),
      ).toThrow(/Milestones are grouping containers and cannot launch a Goal/i);

      // Pass-2 P1 #3: Reject cross-space parenting on both create and reparent!
      const spaceAMilestone = ledger.createWorkItem({
        spaceId: 'space-a',
        title: 'Space A Milestone',
        kind: 'milestone',
      }).data;
      expect(() =>
        ledger.createWorkItem({
          spaceId: 'space-b',
          title: 'Cross-space child',
          parentId: spaceAMilestone.id,
        }),
      ).toThrow(/same space/i);
      const spaceBTask = ledger.createWorkItem({
        spaceId: 'space-b',
        title: 'Space B loose task',
      }).data;
      expect(() =>
        ledger.updateWorkItem(spaceBTask.id, {
          parentId: spaceAMilestone.id,
          expectedRevision: spaceBTask.revision,
        }),
      ).toThrow(/same space/i);

      // Pass-4 Bonus: Legacy `work_links` (`kind = 'goal'`) without `goals.work_id` also blocks conversion to milestone!
      const legacyGoalTask = ledger.createWorkItem({ title: 'Legacy linked-goal task' }).data;
      ledger.addLink({ workId: legacyGoalTask.id, kind: 'goal', target: 'goal-legacy-1', role: 'linked' });
      const latestLegacyGoalTask = ledger.getWorkItem(legacyGoalTask.id)!;
      expect(() =>
        ledger.updateWorkItem(legacyGoalTask.id, {
          kind: 'milestone',
          expectedRevision: latestLegacyGoalTask.revision,
        }),
      ).toThrow(/Cannot convert a Goal-linked task into a milestone/i);

      // Pass-5 P1: Unbounded `listForeignSpaceSessionIds` returns foreign-space Goal sessions even with >50 Goals!
      for (let i = 0; i < 55; i += 1) {
        const sp = i === 0 ? 'space-b' : 'space-a';
        db.sql
          .prepare(
            `INSERT INTO goals (id, session_id, space_id, objective, status, created_by, created_at, updated_at)
             VALUES (?, ?, ?, ?, 'active', 'oskar', ?, ?)`,
          )
          .run(`g-cap-${i}`, `s-goal-cap-${i}`, sp, `Obj ${i}`, 1000 + i, 1000 + i);
      }
      const foreignForA = ledger.listForeignSpaceSessionIds('space-a');
      expect(foreignForA.has('s-goal-cap-0')).toBe(true);
      expect(foreignForA.has('s-goal-cap-54')).toBe(false);
    } finally {
      db.close();
    }
  });

  it('P2 #6: preserves pre-v27 idempotency request hashes for createWorkItem and agentCreateChild retries', () => {
    const dir = makeTempDir('superspace-v27-idemp-');
    const db = Db.in(dir);
    try {
      const ledger = new WorkLedger(db);
      const stableStringify = (value: unknown): string => {
        if (value === null || typeof value !== 'object') return JSON.stringify(value);
        if (Array.isArray(value)) return `[${value.map((v) => stableStringify(v)).join(',')}]`;
        const entries = Object.entries(value as Record<string, unknown>)
          .filter(([, v]) => v !== undefined)
          .sort(([a], [b]) => a.localeCompare(b));
        return `{${entries.map(([k, v]) => `${JSON.stringify(k)}:${stableStringify(v)}`).join(',')}}`;
      };
      const sha = (payload: unknown) => createHash('sha256').update(stableStringify(payload)).digest('hex');

      // 1. Seed a pre-v27 `createWorkItem` receipt (NO `kind` field in the hashed payload!)
      const preV27CreatePayload = {
        op: 'createWorkItem',
        spaceId: DEFAULT_SPACE_ID,
        projectKey: null,
        cwd: null,
        parentId: null,
        title: 'Pre-v27 task',
        description: null,
        status: 'pending',
        creatorSession: null,
        delegateThread: null,
        cohortId: null,
        dependsOn: [],
        outcomeNote: null,
        blockedNote: null,
        force: false,
      };
      const legacyResult = {
        id: 'work:legacy-create',
        spaceId: DEFAULT_SPACE_ID,
        kind: 'task',
        title: 'Pre-v27 task',
        status: 'pending',
        dependsOn: [],
        revision: 1,
        createdAt: 1000,
        updatedAt: 1000,
      };
      db.sql
        .prepare(
          `INSERT INTO work_operations (actor, operation_id, request_hash, work_id, result_json, status, created_at)
           VALUES ('owner', 'op-pre-v27-create', ?, 'work:legacy-create', ?, 'completed', 1000)`,
        )
        .run(sha(preV27CreatePayload), JSON.stringify(legacyResult));

      // Retry `createWorkItem` without `kind` (and with explicit default `kind: 'task'`) -> MUST replay cleanly!
      const replayedCreate = ledger.createWorkItem({
        title: 'Pre-v27 task',
        operationId: 'op-pre-v27-create',
      });
      expect(replayedCreate.replayed).toBe(true);
      expect(replayedCreate.data.id).toBe('work:legacy-create');

      // Retrying the same operationId with `kind: 'milestone'` MUST still conflict with 409!
      expect(() =>
        ledger.createWorkItem({
          title: 'Pre-v27 task',
          kind: 'milestone',
          operationId: 'op-pre-v27-create',
        }),
      ).toThrow(/Idempotency conflict/i);

      // 2. Seed a pre-v27 `agentCreateChild` receipt (NO `kind` field in the hashed payload!)
      const parent = ledger.createWorkItem({ title: 'Parent task' }).data;
      const preV27ChildPayload = {
        op: 'agentCreateChild',
        parentId: parent.id,
        title: 'Pre-v27 child',
        description: null,
        dependsOn: [],
        expectedRevision: parent.revision,
      };
      const legacyChild = {
        id: 'work:legacy-child',
        spaceId: DEFAULT_SPACE_ID,
        kind: 'task',
        parentId: parent.id,
        title: 'Pre-v27 child',
        status: 'pending',
        dependsOn: [],
        revision: 1,
        createdAt: 1000,
        updatedAt: 1000,
      };
      db.sql
        .prepare(
          `INSERT INTO work_operations (actor, operation_id, request_hash, work_id, result_json, status, created_at)
           VALUES ('agent-1', 'op-pre-v27-child', ?, 'work:legacy-child', ?, 'completed', 1000)`,
        )
        .run(sha(preV27ChildPayload), JSON.stringify(legacyChild));

      const replayedChild = ledger.agentCreateChild({
        parentId: parent.id,
        title: 'Pre-v27 child',
        expectedRevision: parent.revision,
        operationId: 'op-pre-v27-child',
        actor: 'agent-1',
        creatorSession: 'agent-1',
      });
      expect(replayedChild.replayed).toBe(true);
      expect(replayedChild.data.id).toBe('work:legacy-child');
    } finally {
      db.close();
    }
  });
});
