import { afterEach, describe, it } from 'vitest';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Db } from '../server/db.ts';
import { DriveError } from '../server/driver.ts';
import { DEFAULT_SPACE_ID } from '../server/spaces.ts';
import {
  createDefaultWorkspaceSpec,
  MAX_NOTE_CHARS,
  MAX_SLOT_REF_CHARS,
  MAX_TITLE_CHARS,
  MAX_WORKSPACE_HISTORY,
  MAX_WORKSPACE_SLOTS,
  validateWorkspacePatch,
  WORKSPACE_PRESETS,
  WorkspaceStore,
  type WorkspaceStoreOptions,
} from '../server/workspace.ts';

const tempDirs: string[] = [];

function createTempDir(): string {
  const dir = mkdtempSync(join(tmpdir(), 'superspace-workspace-'));
  tempDirs.push(dir);
  return dir;
}

function makeStore(options: WorkspaceStoreOptions = {}): { dir: string; db: Db; store: WorkspaceStore } {
  const dir = createTempDir();
  const db = Db.in(dir);
  return { dir, db, store: new WorkspaceStore(db, options) };
}

function assertDrive400(fn: () => unknown, pattern?: RegExp): void {
  assert.throws(fn, (err: unknown) => {
    assert.ok(err instanceof DriveError, `Expected DriveError, got ${String(err)}`);
    assert.equal(err.status, 400);
    if (pattern) {
      assert.match(err.message, pattern);
    }
    return true;
  });
}

afterEach(() => {
  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

describe('WorkspaceStore — defaults, mutations, provenance, persistence', () => {
  it('returns default revision-0 obsidian state with canUndo=false when unset', () => {
    const { db, store } = makeStore();
    try {
      const state = store.getState();
      assert.equal(state.canUndo, false);
      assert.equal(state.historyCount, 0);
      assert.deepEqual(state.spec, {
        spaceId: DEFAULT_SPACE_ID,
        revision: 0,
        mode: 'focus',
        environment: 'obsidian',
        showRail: true,
        slots: [],
        updatedBy: 'default',
        updatedAt: 0,
      });

      const directSpec = store.getSpec('   ');
      assert.deepEqual(directSpec, createDefaultWorkspaceSpec(DEFAULT_SPACE_ID));

      const otherSpace = store.getState('design-lab');
      assert.equal(otherSpace.spec.spaceId, 'design-lab');
      assert.equal(otherSpace.spec.revision, 0);
      assert.equal(otherSpace.spec.environment, 'obsidian');
      assert.equal(otherSpace.canUndo, false);
    } finally {
      db.close();
    }
  });

  it('mutates by agent and human with provenance, revision increment, weight clamping, and null/empty clearing', () => {
    let clock = 1_750_000_000_000;
    const { dir, db, store } = makeStore({ now: () => clock });
    try {
      const s1 = store.mutate(
        undefined,
        {
          title: '  PR Review Cockpit  ',
          mode: 'split',
          environment: 'twilight',
          showRail: false,
          note: '  Comparing auth diff with live thread  ',
          slots: [
            {
              id: 'lead_1',
              kind: 'thread',
              title: '  Lead Thread  ',
              sessionId: '  sess-abc  ',
              weight: 0.25, // clamped up to 1
            },
            {
              id: 'diff-2',
              kind: 'changes',
              artifactId: 'art-diff-1',
              weight: 2.346, // rounded to 2.35
            },
            {
              id: 'widget3',
              kind: 'widget',
              widgetId: 'widget:abc123',
              weight: 9.8, // clamped down to 4
            },
          ],
        },
        { by: 'agent', sessionId: 'sess-orchestrator' },
      );

      assert.equal(s1.canUndo, true);
      assert.equal(s1.historyCount, 1);
      assert.equal(s1.spec.spaceId, DEFAULT_SPACE_ID);
      assert.equal(s1.spec.revision, 1);
      assert.equal(s1.spec.title, 'PR Review Cockpit');
      assert.equal(s1.spec.mode, 'split');
      assert.equal(s1.spec.environment, 'twilight');
      assert.equal(s1.spec.showRail, false);
      assert.equal(s1.spec.note, 'Comparing auth diff with live thread');
      assert.equal(s1.spec.updatedBy, 'agent');
      assert.equal(s1.spec.updatedBySession, 'sess-orchestrator');
      assert.equal(s1.spec.updatedAt, clock);
      assert.deepEqual(s1.spec.slots, [
        { id: 'lead_1', kind: 'thread', title: 'Lead Thread', sessionId: 'sess-abc', weight: 1 },
        { id: 'diff-2', kind: 'changes', artifactId: 'art-diff-1', weight: 2.35 },
        { id: 'widget3', kind: 'widget', widgetId: 'widget:abc123', weight: 4 },
      ]);

      // Human follow-up mutation: preserves unspecified fields, clears title via null, clears note via "", drops updatedBySession.
      clock += 5_000;
      const s2 = store.mutate(
        DEFAULT_SPACE_ID,
        {
          title: null,
          note: '',
          showRail: true,
        },
        { by: 'human', sessionId: 'ignored-for-human' },
      );

      assert.equal(s2.spec.revision, 2);
      assert.equal(s2.spec.title, undefined);
      assert.equal(s2.spec.note, undefined);
      assert.equal(s2.spec.mode, 'split');
      assert.equal(s2.spec.environment, 'twilight');
      assert.equal(s2.spec.showRail, true);
      assert.equal(s2.spec.slots.length, 3);
      assert.equal(s2.spec.updatedBy, 'human');
      assert.equal(s2.spec.updatedBySession, undefined);
      assert.equal(s2.spec.updatedAt, clock);
      assert.equal(s2.historyCount, 2);
    } finally {
      db.close();
    }

    // Reopen DB from disk and verify persisted state & history survive restart.
    const db2 = Db.in(dir);
    try {
      const store2 = new WorkspaceStore(db2);
      const persisted = store2.getState(DEFAULT_SPACE_ID);
      assert.equal(persisted.spec.revision, 2);
      assert.equal(persisted.spec.mode, 'split');
      assert.equal(persisted.spec.updatedBy, 'human');
      assert.equal(persisted.spec.title, undefined);
      assert.equal(persisted.canUndo, true);
      assert.equal(persisted.historyCount, 2);
    } finally {
      db2.close();
    }
  });
});

describe('WorkspaceStore — multi-step undo, idempotency, reset, history cap & isolation', () => {
  it('supports multi-step mutate -> undo -> undo back to default and idempotent undo on empty history', () => {
    let clock = 1_750_000_100_000;
    const { db, store } = makeStore({ now: () => clock });
    try {
      // Idempotent undo before any mutations
      const emptyUndo = store.undo();
      assert.equal(emptyUndo.spec.revision, 0);
      assert.equal(emptyUndo.canUndo, false);
      assert.equal(emptyUndo.historyCount, 0);

      clock += 1_000;
      const rev1 = store.mutate(
        undefined,
        { title: 'Step 1', mode: 'split', environment: 'dawn', slots: [{ id: 'a', kind: 'thread' }] },
        { by: 'human' },
      );
      assert.equal(rev1.spec.revision, 1);

      clock += 1_000;
      const rev2 = store.mutate(
        undefined,
        {
          title: 'Step 2',
          mode: 'grid',
          environment: 'midnight',
          note: 'Agent expanded stage',
          slots: [
            { id: 'a', kind: 'thread' },
            { id: 'b', kind: 'terminal' },
          ],
        },
        { by: 'agent', sessionId: 'sess-2' },
      );
      assert.equal(rev2.spec.revision, 2);
      assert.equal(rev2.historyCount, 2);

      // First undo restores exact rev1 snapshot
      const afterUndo1 = store.undo();
      assert.deepEqual(afterUndo1.spec, rev1.spec);
      assert.equal(afterUndo1.canUndo, true);
      assert.equal(afterUndo1.historyCount, 1);

      // Second undo restores revision 0 and removes row from workspace_specs
      const afterUndo2 = store.undo();
      assert.deepEqual(afterUndo2.spec, createDefaultWorkspaceSpec(DEFAULT_SPACE_ID));
      assert.equal(afterUndo2.canUndo, false);
      assert.equal(afterUndo2.historyCount, 0);
      const specRow = db.sql
        .prepare('SELECT COUNT(*) AS n FROM workspace_specs WHERE space_id = ?')
        .get(DEFAULT_SPACE_ID) as { n: number };
      assert.equal(specRow.n, 0);

      // Third undo on empty history is idempotent and never throws
      const afterUndo3 = store.undo();
      assert.deepEqual(afterUndo3, afterUndo2);
    } finally {
      db.close();
    }
  });

  it('reset() returns to default while preserving undoability, and is idempotent at revision 0', () => {
    let clock = 1_750_000_200_000;
    const { db, store } = makeStore({ now: () => clock });
    try {
      // Reset on fresh revision-0 space does not push spurious history
      const noopReset = store.reset();
      assert.equal(noopReset.spec.revision, 0);
      assert.equal(noopReset.canUndo, false);
      assert.equal(noopReset.historyCount, 0);

      clock += 1_000;
      const mutated = store.mutate(
        undefined,
        {
          title: 'Deep Focus',
          mode: 'takeover',
          environment: 'midnight',
          showRail: false,
          note: 'Ship milestone 12',
          slots: [{ id: 'stage', kind: 'preview', artifactId: 'preview:1' }],
        },
        { by: 'agent', sessionId: 'sess-99' },
      );
      assert.equal(mutated.spec.revision, 1);
      assert.equal(mutated.historyCount, 1);

      clock += 2_000;
      const afterReset = store.reset();
      assert.equal(afterReset.spec.revision, 0);
      assert.equal(afterReset.spec.mode, 'focus');
      assert.equal(afterReset.spec.environment, 'obsidian');
      assert.equal(afterReset.spec.showRail, true);
      assert.deepEqual(afterReset.spec.slots, []);
      assert.equal(afterReset.spec.title, undefined);
      assert.equal(afterReset.spec.note, undefined);
      assert.equal(afterReset.spec.updatedBy, 'default');
      assert.equal(afterReset.spec.updatedAt, clock);
      assert.equal(afterReset.canUndo, true);
      assert.equal(afterReset.historyCount, 2);

      // Undo recovers the exact pre-reset workspace spec
      const undoneReset = store.undo();
      assert.deepEqual(undoneReset.spec, mutated.spec);
      assert.equal(undoneReset.canUndo, true);
      assert.equal(undoneReset.historyCount, 1);
    } finally {
      db.close();
    }
  });

  it(`caps history at MAX_WORKSPACE_HISTORY (${MAX_WORKSPACE_HISTORY}) and prunes oldest snapshots`, () => {
    let clock = 1_750_000_300_000;
    const { db, store } = makeStore({ now: () => clock });
    try {
      const totalMutations = MAX_WORKSPACE_HISTORY + 10; // 35 mutations (revisions 1..35)
      for (let i = 1; i <= totalMutations; i++) {
        clock += 100;
        const state = store.mutate(undefined, { title: `Rev ${i}` }, { by: 'human' });
        assert.equal(state.spec.revision, i);
        assert.equal(state.historyCount, Math.min(i, MAX_WORKSPACE_HISTORY));
      }

      const current = store.getState();
      assert.equal(current.spec.revision, totalMutations);
      assert.equal(current.historyCount, MAX_WORKSPACE_HISTORY);
      assert.equal(current.canUndo, true);

      // Undo all 25 retained snapshots: should step down from revision 34 to revision 10 (oldest kept).
      let lastState = current;
      for (let expectedRev = totalMutations - 1; expectedRev >= totalMutations - MAX_WORKSPACE_HISTORY; expectedRev--) {
        lastState = store.undo();
        assert.equal(lastState.spec.revision, expectedRev);
        assert.equal(lastState.spec.title, `Rev ${expectedRev}`);
      }

      assert.equal(lastState.spec.revision, 10);
      assert.equal(lastState.canUndo, false);
      assert.equal(lastState.historyCount, 0);

      // Extra undo stays at revision 10
      const pinned = store.undo();
      assert.equal(pinned.spec.revision, 10);
    } finally {
      db.close();
    }
  });

  it('isolates spaces and works cleanly inside an outer SQLite transaction via SAVEPOINT', () => {
    let clock = 1_750_000_400_000;
    const { db, store } = makeStore({ now: () => clock });
    try {
      store.mutate('alpha', { title: 'Alpha', mode: 'split' }, { by: 'human' });
      store.mutate('beta', { title: 'Beta', mode: 'grid', environment: 'dawn' }, { by: 'agent', sessionId: 's-beta' });

      assert.equal(store.getSpec('alpha').title, 'Alpha');
      assert.equal(store.getSpec('beta').title, 'Beta');
      assert.equal(store.getSpec(DEFAULT_SPACE_ID).revision, 0);

      // Nested transaction test (SAVEPOINT path)
      db.sql.exec('BEGIN IMMEDIATE');
      try {
        clock += 1_000;
        const inside = store.mutate('alpha', { title: 'Alpha v2' }, { by: 'human' });
        assert.equal(inside.spec.revision, 2);
        assert.equal(inside.spec.title, 'Alpha v2');
        db.sql.exec('COMMIT');
      } catch (err) {
        db.sql.exec('ROLLBACK');
        throw err;
      }

      assert.equal(store.getSpec('alpha').revision, 2);
      assert.equal(store.getSpec('alpha').title, 'Alpha v2');
      assert.equal(store.getSpec('beta').revision, 1);

      // Rolling back an outer transaction rolls back the nested workspace mutation cleanly
      db.sql.exec('BEGIN IMMEDIATE');
      store.mutate('alpha', { title: 'Rolled back' }, { by: 'human' });
      assert.equal(store.getSpec('alpha').revision, 3);
      db.sql.exec('ROLLBACK');

      assert.equal(store.getSpec('alpha').revision, 2);
      assert.equal(store.getSpec('alpha').title, 'Alpha v2');
    } finally {
      db.close();
    }
  });
});

describe('validateWorkspacePatch & WORKSPACE_PRESETS', () => {
  it('validates all built-in WORKSPACE_PRESETS cleanly and applies them via WorkspaceStore', () => {
    const { db, store } = makeStore({ now: () => 1_750_000_500_000 });
    try {
      assert.ok(WORKSPACE_PRESETS.length >= 4);
      const ids = new Set<string>();
      for (const preset of WORKSPACE_PRESETS) {
        assert.ok(preset.id.length > 0);
        assert.ok(!ids.has(preset.id), `Duplicate preset id: ${preset.id}`);
        ids.add(preset.id);
        assert.ok(preset.name.length > 0);
        assert.ok(preset.description.length > 0);

        const validated = validateWorkspacePatch(preset.patch);
        assert.equal(validated.mode, preset.patch.mode);
        assert.equal(validated.environment, preset.patch.environment);

        const applied = store.mutate(`preset-${preset.id}`, preset.patch, { by: 'human' });
        assert.equal(applied.spec.revision, 1);
        assert.equal(applied.spec.mode, preset.patch.mode);
        assert.equal(applied.spec.environment, preset.patch.environment);
      }
    } finally {
      db.close();
    }
  });

  it('rejects non-object patches, invalid mode/environment/showRail, and overly long title/note', () => {
    assertDrive400(() => validateWorkspacePatch(null), /must be an object/i);
    assertDrive400(() => validateWorkspacePatch('split'), /must be an object/i);
    assertDrive400(() => validateWorkspacePatch([]), /must be an object/i);

    assertDrive400(() => validateWorkspacePatch({ mode: 'floating' }), /invalid workspace mode/i);
    assertDrive400(() => validateWorkspacePatch({ mode: 42 }), /invalid workspace mode/i);

    assertDrive400(() => validateWorkspacePatch({ environment: 'neon' }), /invalid workspace environment/i);
    assertDrive400(() => validateWorkspacePatch({ environment: null }), /invalid workspace environment/i);

    assertDrive400(() => validateWorkspacePatch({ showRail: 'yes' }), /showRail must be a boolean/i);

    assertDrive400(() => validateWorkspacePatch({ title: 123 }), /title must be a string or null/i);
    assertDrive400(
      () => validateWorkspacePatch({ title: 'x'.repeat(MAX_TITLE_CHARS + 1) }),
      new RegExp(`${MAX_TITLE_CHARS}`),
    );
    // Exact boundary passes
    assert.equal(validateWorkspacePatch({ title: 'x'.repeat(MAX_TITLE_CHARS) }).title?.length, MAX_TITLE_CHARS);

    assertDrive400(() => validateWorkspacePatch({ note: { text: 'no' } }), /note must be a string or null/i);
    assertDrive400(
      () => validateWorkspacePatch({ note: 'y'.repeat(MAX_NOTE_CHARS + 1) }),
      new RegExp(`${MAX_NOTE_CHARS}`),
    );
    assert.equal(validateWorkspacePatch({ note: 'y'.repeat(MAX_NOTE_CHARS) }).note?.length, MAX_NOTE_CHARS);
  });

  it('rejects invalid slots (>4, duplicate IDs, bad slug chars, unknown kind, bad refs, bad weight)', () => {
    assertDrive400(() => validateWorkspacePatch({ slots: 'not-an-array' }), /slots must be an array/i);

    // More than 4 slots
    assertDrive400(
      () =>
        validateWorkspacePatch({
          slots: Array.from({ length: MAX_WORKSPACE_SLOTS + 1 }, (_, i) => ({
            id: `slot-${i + 1}`,
            kind: 'thread',
          })),
        }),
      /at most 4 slots/i,
    );

    // Duplicate slot IDs
    assertDrive400(
      () =>
        validateWorkspacePatch({
          slots: [
            { id: 'main', kind: 'thread' },
            { id: 'main', kind: 'changes' },
          ],
        }),
      /duplicate workspace slot id/i,
    );

    // Bad slot ID characters / empty / leading punctuation / > 48 chars
    for (const badId of ['', ' ', '-leading', '_leading', 'has space', 'bad/slash', 'bad:colon', 'a'.repeat(49)]) {
      assertDrive400(
        () => validateWorkspacePatch({ slots: [{ id: badId, kind: 'thread' }] }),
        /id must be a non-empty slug/i,
      );
    }

    // Valid 48-char slug passes
    const maxId = `a${'b'.repeat(47)}`;
    assert.equal(validateWorkspacePatch({ slots: [{ id: maxId, kind: 'thread' }] }).slots?.[0]?.id, maxId);

    // Unknown slot kind
    assertDrive400(
      () => validateWorkspacePatch({ slots: [{ id: 's1', kind: 'browser' }] }),
      /invalid workspace slot 1 kind/i,
    );

    // Overly long slot title
    assertDrive400(
      () => validateWorkspacePatch({ slots: [{ id: 's1', kind: 'thread', title: 't'.repeat(MAX_TITLE_CHARS + 1) }] }),
      /slot 1 title/i,
    );

    // Control characters and excessive length in sessionId / artifactId / widgetId
    assertDrive400(
      () => validateWorkspacePatch({ slots: [{ id: 's1', kind: 'thread', sessionId: 'sess\n123' }] }),
      /control characters/i,
    );
    assertDrive400(
      () => validateWorkspacePatch({ slots: [{ id: 's1', kind: 'artifact', artifactId: 'art\x001' }] }),
      /control characters/i,
    );
    assertDrive400(
      () =>
        validateWorkspacePatch({
          slots: [{ id: 's1', kind: 'widget', widgetId: 'w'.repeat(MAX_SLOT_REF_CHARS + 1) }],
        }),
      new RegExp(`${MAX_SLOT_REF_CHARS}`),
    );

    // Non-finite or non-numeric weight
    assertDrive400(
      () => validateWorkspacePatch({ slots: [{ id: 's1', kind: 'thread', weight: Number.NaN }] }),
      /weight must be a finite number/i,
    );
    assertDrive400(
      () => validateWorkspacePatch({ slots: [{ id: 's1', kind: 'thread', weight: Number.POSITIVE_INFINITY }] }),
      /weight must be a finite number/i,
    );
    assertDrive400(
      () => validateWorkspacePatch({ slots: [{ id: 's1', kind: 'thread', weight: '2' }] }),
      /weight must be a finite number/i,
    );
  });
});
