// Wave 1A Work Ledger tests:
// - In-place migration from legacy `mission_tasks` -> `work_items` + `work_links` + `work_operations`
// - Goal column consolidation + `goals.work_id`
// - Optimistic concurrency (`expectedRevision` -> 409) & atomic idempotency (`work_operations`)
// - Evidence protection (`Spaces.removePlacement` preserves work-linked artifacts)
// - Canonical `resolveProjectKey` across main git repo & linked worktrees + async `backfillWorkProjectKeys`
// - `/api/health` visibility when recovering from a corrupt database

import { afterEach, describe, expect, it } from 'vitest';
import { execFileSync, spawn, type ChildProcess } from 'node:child_process';
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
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
