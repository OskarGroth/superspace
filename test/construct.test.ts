import { describe, it, afterEach } from 'vitest';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import type { Placement, SessionSummary } from '../shared/types.ts';
import { Db } from '../server/db.ts';
import {
  DEFAULT_SPACE_ID,
  MAX_AGENT_ARTIFACTS_PER_SESSION,
  MAX_ARTIFACT_BYTES,
  MAX_SNAPSHOT_PLACEMENTS,
  MAX_TOTAL_ARTIFACTS,
  Spaces,
} from '../server/spaces.ts';
import { clampZoom, fitRects, screenToWorld, worldToScreen, zoomAround } from '../web/src/construct/camera.ts';
import { computeLod, cullPlacements, MAX_LIVE_ISLANDS, UndoStack } from '../web/src/construct/spatial.ts';
import { NoteDraftManager } from '../web/src/construct/noteDrafts.ts';

const dirs: string[] = [];

function makeSpaces(): { db: Db; spaces: Spaces } {
  const dir = mkdtempSync(join(tmpdir(), 'superspace-spaces-'));
  dirs.push(dir);
  const db = Db.in(dir);
  return { db, spaces: new Spaces(db) };
}

function fakeSession(id: string, extra: Partial<SessionSummary> = {}): SessionSummary {
  return {
    id,
    project: { key: 'superspace', name: 'superspace', path: '/Users/demo/superspace' },
    cwd: '/Users/demo/superspace',
    title: `Session ${id}`,
    lastActivity: Date.now(),
    size: 1024,
    status: 'idle',
    ...extra,
  };
}

afterEach(() => {
  for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
});

describe('Construct SQLite Artifact Graph & Spaces', () => {
  it('auto-projects live sessions with relational spawned/handoff edges and respects dismissals', () => {
    const { db, spaces } = makeSpaces();
    try {
      const parent = fakeSession('p1', { title: 'Root orchestration', lastActivity: 1000 });
      const child = fakeSession('c1', { title: 'Codex worker', backend: 'codex', parent: 'p1', lastActivity: 2000 });
      const handoff = fakeSession('h1', { title: 'Gemini review', backend: 'antigravity', handoffFrom: 'c1', lastActivity: 3000 });

      const snap = spaces.snapshot(DEFAULT_SPACE_ID, [parent, child, handoff]);
      assert.equal(snap.space.id, DEFAULT_SPACE_ID);
      assert.equal(snap.placements.length, 3);
      assert.equal(snap.edges.length, 2);
      assert.ok(snap.edges.some((e) => e.fromId === 'thread:p1' && e.toId === 'thread:c1' && e.relation === 'spawned'));
      assert.ok(snap.edges.some((e) => e.fromId === 'thread:c1' && e.toId === 'thread:h1' && e.relation === 'handoff'));

      // Spawned child is placed strictly to the right of its parent without overlapping.
      const pPos = snap.placements.find((p) => p.artifactId === 'thread:p1')!;
      const cPos = snap.placements.find((p) => p.artifactId === 'thread:c1')!;
      assert.ok(cPos.x >= pPos.x + pPos.w);

      // Dismissing a card removes its placement & edges and prevents auto-reprojection on next snapshot.
      spaces.removePlacement(DEFAULT_SPACE_ID, cPos.id);
      const after = spaces.snapshot(DEFAULT_SPACE_ID, [parent, child, handoff]);
      assert.equal(after.placements.length, 2);
      assert.ok(!after.placements.some((p) => p.artifactId === 'thread:c1'));
    } finally {
      db.close();
    }
  });

  it('creates diff/document/visual artifacts, updates placements, and tidies layout while keeping pinned cards', () => {
    const { db, spaces } = makeSpaces();
    try {
      const root = fakeSession('r1', { title: 'Auth refactor' });
      const snap = spaces.snapshot(DEFAULT_SPACE_ID, [root]);
      const rootPlacement = snap.placements[0]!;

      // Pin root at custom coordinates.
      spaces.updatePlacement(DEFAULT_SPACE_ID, rootPlacement.id, { x: 800, y: 500, pinned: true });

      // Materialize a diff linked to root + a note + a visual.
      const diff = spaces.createArtifact(DEFAULT_SPACE_ID, {
        kind: 'diff',
        title: 'Changes · Auth refactor',
        sessionId: 'r1',
        nearArtifactId: 'thread:r1',
        relation: 'diff-of',
      });
      assert.equal(diff.edge?.relation, 'diff-of');
      assert.ok(diff.placement.x >= 800 + rootPlacement.w);

      const doc = spaces.createArtifact(DEFAULT_SPACE_ID, {
        kind: 'document',
        title: 'Notes',
        content: '# Notes',
      });
      const updated = spaces.updateArtifact(DEFAULT_SPACE_ID, doc.artifact.id, { content: '# Updated notes' });
      assert.equal(updated.artifact.content, '# Updated notes');
      assert.equal(updated.artifact.revision, 2);
      assert.deepEqual(updated.spaceIds, [DEFAULT_SPACE_ID]);

      const tidied = spaces.tidySpace(DEFAULT_SPACE_ID, false);
      const pinnedAfter = tidied.find((p) => p.id === rootPlacement.id)!;
      assert.equal(pinnedAfter.x, 800);
      assert.equal(pinnedAfter.y, 500);
    } finally {
      db.close();
    }
  });

  it('enforces replay-safe agent presentation, per-session quotas, unified 256 KiB byte cap, space-scoped edge IDs, and stale pruning', () => {
    const { db, spaces } = makeSpaces();
    try {
      const parent = fakeSession('p1', { title: 'Lead' });
      const child = fakeSession('c1', { title: 'Audit', handoffFrom: 'p1' });

      // 1. Cross-Space edge IDs do not collide.
      const s1 = spaces.snapshot(DEFAULT_SPACE_ID, [parent, child]);
      assert.equal(s1.edges.length, 1);
      const second = spaces.createSpace('Lab');
      spaces.createArtifact(second.id, { kind: 'thread', title: 'Lead', sessionId: 'p1' });
      spaces.createArtifact(second.id, { kind: 'thread', title: 'Audit', sessionId: 'c1' });
      const s2 = spaces.snapshot(second.id, [parent, child]);
      assert.equal(s2.edges.length, 1, 'same relation in another Space must have a distinct edge ID');
      assert.notEqual(s1.edges[0]!.id, s2.edges[0]!.id);

      // 2. Unified byte limit rejects >256 KiB rather than silently truncating, and accepts 220 KiB intact.
      const valid220k = 'a'.repeat(220_000);
      const doc220 = spaces.createArtifact(DEFAULT_SPACE_ID, { kind: 'document', title: 'Large note', content: valid220k });
      assert.equal(doc220.artifact.content?.length, 220_000);
      const oversized = 'b'.repeat(MAX_ARTIFACT_BYTES + 10);
      assert.throws(() => spaces.createArtifact(DEFAULT_SPACE_ID, { kind: 'document', title: 'Too big', content: oversized }));
      assert.throws(() => spaces.updateArtifact(DEFAULT_SPACE_ID, doc220.artifact.id, { content: oversized }));
      // Cross-Space artifact update must be refused with 404.
      assert.throws(() => spaces.updateArtifact(second.id, doc220.artifact.id, { content: 'hijack' }), /not found in this space/i);

      // 3. presentFromAgent is atomically replay-safe and enforces per-session quotas.
      const firstCall = spaces.presentFromAgent('p1', 'call-key-1', { kind: 'visual', title: 'Chart', content: '<div>ok</div>' });
      const replayedCall = spaces.presentFromAgent('p1', 'call-key-1', { kind: 'visual', title: 'Chart', content: '<div>ok</div>' });
      assert.equal(replayedCall.id, firstCall.id);
      assert.equal(replayedCall.replayed, true);

      for (let i = 2; i <= MAX_AGENT_ARTIFACTS_PER_SESSION; i++) {
        spaces.presentFromAgent('p1', `call-key-${i}`, { kind: 'document', title: `Note ${i}`, content: `body ${i}` });
      }
      assert.throws(
        () => spaces.presentFromAgent('p1', 'call-key-over', { kind: 'document', title: 'Over quota', content: 'x' }),
        /limit/,
      );

      // 4. Archived/deleted sessions prune their stale session-bound placements while preserving independent notes/visuals.
      const afterArchive = spaces.snapshot(DEFAULT_SPACE_ID, [parent, fakeSession('c1', { archived: true })]);
      assert.ok(!afterArchive.placements.some((p) => p.artifactId === 'thread:c1'));
      assert.ok(afterArchive.placements.some((p) => p.artifactId === firstCall.id), 'independent visual survives session archival');
    } finally {
      db.close();
    }
  });

  it('upgrades pre-fix branch v4 databases (reclaiming legacy orphans while preserving artifact_calls), reclaims quota on removal, and prioritizes pinned + oldest-waiting items with overflow pagination', () => {
    // 1. Upgrade from a pre-fix v4 database lacking artifact_calls AND containing 250 orphaned non-thread notes (0 placements).
    const dir = mkdtempSync(join(tmpdir(), 'superspace-v4-upgrade-'));
    dirs.push(dir);
    const dbFile = join(dir, 'superspace.db');
    const legacy = new DatabaseSync(dbFile);
    legacy.exec(`
      CREATE TABLE archived (session_id TEXT PRIMARY KEY, at INTEGER NOT NULL, by TEXT NOT NULL);
      CREATE TABLE spaces (id TEXT PRIMARY KEY, name TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
      CREATE TABLE artifacts (id TEXT PRIMARY KEY, kind TEXT NOT NULL, title TEXT NOT NULL, session_id TEXT, content TEXT, revision INTEGER NOT NULL DEFAULT 1, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
      CREATE TABLE placements (id TEXT PRIMARY KEY, space_id TEXT NOT NULL, artifact_id TEXT NOT NULL, x REAL NOT NULL, y REAL NOT NULL, w REAL NOT NULL, h REAL NOT NULL, z INTEGER NOT NULL DEFAULT 0, pinned INTEGER NOT NULL DEFAULT 0, collapsed INTEGER NOT NULL DEFAULT 0, updated_at INTEGER NOT NULL, UNIQUE (space_id, artifact_id));
      CREATE TABLE space_edges (id TEXT PRIMARY KEY, space_id TEXT NOT NULL, from_id TEXT NOT NULL, to_id TEXT NOT NULL, relation TEXT NOT NULL, created_at INTEGER NOT NULL, UNIQUE (space_id, from_id, to_id, relation));
      CREATE TABLE space_dismissed (space_id TEXT NOT NULL, artifact_id TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (space_id, artifact_id));
      PRAGMA user_version = 4;
    `);
    const ins = legacy.prepare(
      "INSERT INTO artifacts (id, kind, title, session_id, content, revision, created_at, updated_at) VALUES (?, 'document', 'Orphan', NULL, 'old', 1, 1, 1)",
    );
    for (let i = 0; i < MAX_TOTAL_ARTIFACTS; i++) ins.run(`document:orphan-${i}`);
    legacy.close();

    const upgradedDb = Db.in(dir);
    try {
      const upgradedSpaces = new Spaces(upgradedDb);
      // Pre-fix orphans must be cleaned up by migration 6 so creating a new note succeeds immediately.
      const freshNote = upgradedSpaces.createArtifact(DEFAULT_SPACE_ID, { kind: 'document', title: 'After upgrade', content: 'ok' });
      assert.equal(freshNote.artifact.title, 'After upgrade');
      const presented = upgradedSpaces.presentFromAgent('s-up', 'up-key-1', { kind: 'document', title: 'Upgraded', content: 'ok' });
      assert.equal(presented.replayed, false);
      const replayed = upgradedSpaces.presentFromAgent('s-up', 'up-key-1', { kind: 'document', title: 'Upgraded', content: 'ok' });
      assert.equal(replayed.replayed, true);
    } finally {
      upgradedDb.close();
    }

    // 2. Removing notes/visuals deletes orphaned artifact rows and reclaims the global quota.
    const { db, spaces } = makeSpaces();
    try {
      const createdIds: string[] = [];
      for (let i = 0; i < MAX_TOTAL_ARTIFACTS; i++) {
        const res = spaces.createArtifact(DEFAULT_SPACE_ID, { kind: 'document', title: `N${i}`, content: 'x' });
        createdIds.push(res.placement.id);
      }
      assert.throws(() => spaces.createArtifact(DEFAULT_SPACE_ID, { kind: 'document', title: 'Overflow', content: 'x' }), /limit/i);
      spaces.removePlacement(DEFAULT_SPACE_ID, createdIds[0]!);
      const recovered = spaces.createArtifact(DEFAULT_SPACE_ID, { kind: 'document', title: 'Recovered', content: 'ok' });
      assert.equal(recovered.artifact.title, 'Recovered');
    } finally {
      db.close();
    }

    // 3. Snapshot bounding keeps pinned notes AND oldest waiting sessions even with 201+ waiting threads, reports overflow metadata, and supports pagination.
    const { db: db2, spaces: spaces2 } = makeSpaces();
    try {
      const pinnedNote = spaces2.createArtifact(DEFAULT_SPACE_ID, { kind: 'document', title: 'Pinned brief', content: 'keep' });
      spaces2.updatePlacement(DEFAULT_SPACE_ID, pinnedNote.placement.id, { pinned: true });
      const sessions = Array.from({ length: MAX_SNAPSHOT_PLACEMENTS + 5 }, (_, i) =>
        fakeSession(`s${i}`, { lastActivity: 1000 + i, status: 'waiting' }),
      );
      const page1 = spaces2.snapshot(DEFAULT_SPACE_ID, sessions);
      assert.equal(page1.placements.length, MAX_SNAPSHOT_PLACEMENTS);
      assert.equal(page1.totalPlacements, MAX_SNAPSHOT_PLACEMENTS + 6);
      assert.equal(page1.truncated, true);
      assert.ok(page1.artifacts.some((a) => a.id === pinnedNote.artifact.id), 'pinned note must stay visible');
      assert.ok(page1.artifacts.some((a) => a.id === 'thread:s0'), 'oldest waiting thread must stay visible');

      const page2 = spaces2.snapshot(DEFAULT_SPACE_ID, sessions, { offset: MAX_SNAPSHOT_PLACEMENTS });
      assert.equal(page2.placements.length, 6);
      assert.equal(page2.truncated, false);
    } finally {
      db2.close();
    }
  });
});

describe('Construct camera, semantic zoom LOD, spatial culling, and undo stack', () => {
  it('round-trips world/screen coordinates and zooms around a fixed focal point', () => {
    const cam = { x: 100, y: 50, zoom: 1.0 };
    const worldBefore = screenToWorld(cam, 420, 260);
    const zoomed = zoomAround(cam, 420, 260, 1.6);
    const screenAfter = worldToScreen(zoomed, worldBefore.x, worldBefore.y);
    assert.ok(Math.abs(screenAfter.x - 420) < 0.001);
    assert.ok(Math.abs(screenAfter.y - 260) < 0.001);
    assert.equal(clampZoom(10), 2.0);
    assert.equal(clampZoom(0.01), 0.16);

    const fit = fitRects([{ x: 0, y: 0, w: 460, h: 420 }], 1200, 800);
    assert.ok(fit.zoom > 0.5 && fit.zoom <= 1.0);
  });

  it('applies semantic zoom hysteresis and bounds live islands to MAX_LIVE_ISLANDS', () => {
    // Hysteresis prevents flicker across boundaries.
    assert.equal(computeLod(0.25, 'live'), 'constellation');
    assert.equal(computeLod(0.30, 'constellation'), 'constellation'); // stays constellation until > 0.32
    assert.equal(computeLod(0.35, 'constellation'), 'chip');
    assert.equal(computeLod(0.80, 'preview'), 'preview'); // stays preview until > 0.82
    assert.equal(computeLod(0.85, 'preview'), 'live');
    assert.equal(computeLod(0.78, 'live'), 'live'); // stays live until < 0.76

    // Culling excludes off-screen cards and caps mounted live islands.
    const placements: Placement[] = Array.from({ length: 20 }, (_, i) => ({
      id: `p${i}`,
      spaceId: 'main',
      artifactId: `a${i}`,
      x: (i % 5) * 200,
      y: Math.floor(i / 5) * 200,
      w: 180,
      h: 180,
      z: i,
      updatedAt: 0,
    }));
    // Add one far off-screen placement.
    placements.push({ id: 'far', spaceId: 'main', artifactId: 'afar', x: 9000, y: 9000, w: 400, h: 400, z: 99, updatedAt: 0 });

    const res = cullPlacements(placements, { x: 0, y: 0, zoom: 1 }, 1200, 900, 'live', new Set(['p19']));
    assert.ok(!res.visible.some((p) => p.id === 'far'));
    assert.equal(res.liveIds.size, MAX_LIVE_ISLANDS);
    assert.ok(res.liveIds.has('p19'), 'priority card always receives a live slot');

    // Constellation mode mounts 0 DOM cards.
    const farOut = cullPlacements(placements, { x: 0, y: 0, zoom: 0.2 }, 1200, 900, 'constellation');
    assert.equal(farOut.visible.length, 0);
  });

  it('supports undo and redo batches cleanly', () => {
    const u = new UndoStack(5);
    const b1 = [{ id: 'p1', before: { x: 0, y: 0, w: 400, h: 300 }, after: { x: 100, y: 50, w: 400, h: 300 } }];
    u.push(b1);
    assert.deepEqual(u.undo(), b1);
    assert.equal(u.undo(), undefined);
    assert.deepEqual(u.redo(), b1);
  });

  it('tracks per-artifact note draft generations so older settlements never erase or overwrite newer drafts', async () => {
    const mgr = new NoteDraftManager();

    // Order 1: A1 stays pending -> user edits A2 & saves -> A2 rejects -> A1 later succeeds -> A2 draft & error MUST survive!
    let resolveA1!: () => void;
    const pA1 = mgr.save('doc:a', 'draft-A1', 'orig', () => new Promise<void>((r) => { resolveA1 = r; }));
    assert.equal(mgr.get('doc:a')?.saving, true);

    mgr.edit('doc:a', 'draft-A2');
    const rA2 = await mgr.save('doc:a', 'draft-A2', 'orig', () => Promise.reject(new Error('offline')));
    assert.equal(rA2, 'error');
    assert.equal(mgr.get('doc:a')?.draft, 'draft-A2');
    assert.equal(mgr.get('doc:a')?.error, 'offline');

    resolveA1();
    const rA1 = await pA1;
    assert.equal(rA1, 'superseded');
    assert.equal(mgr.get('doc:a')?.draft, 'draft-A2', 'late A1 success must not delete newer failed A2 draft');
    assert.equal(mgr.get('doc:a')?.error, 'offline');

    // Order 2: B1 stays pending -> user edits B2 -> B1 later rejects -> B2 draft MUST NOT be replaced by B1 or error!
    let rejectB1!: (e: Error) => void;
    const pB1 = mgr.save('doc:b', 'draft-B1', 'orig', () => new Promise<void>((_, rej) => { rejectB1 = rej; }));
    mgr.edit('doc:b', 'draft-B2');
    rejectB1(new Error('stale failure'));
    const rB1 = await pB1;
    assert.equal(rB1, 'superseded');
    assert.equal(mgr.get('doc:b')?.draft, 'draft-B2', 'late B1 rejection must not overwrite newer B2 draft');
    assert.equal(mgr.get('doc:b')?.error, undefined);

    // Final successful retry clears the draft cleanly.
    const rB2 = await mgr.save('doc:b', 'draft-B2', 'orig', () => Promise.resolve());
    assert.equal(rB2, 'saved');
    assert.equal(mgr.get('doc:b'), undefined);
  });
});
