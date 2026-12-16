// Superspace's database: its own data survives and migrates; the session index is only a
// cache of what the agents' files say, and can be dropped without losing anything.

import { afterAll, describe, expect, it } from 'vitest';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Db, isSqliteCorruptionError, MigrationError } from '../server/db.ts';
import { DatabaseSync } from 'node:sqlite';
import { Archive } from '../server/archive.ts';
import { TranscriptIndex } from '../server/sessions.ts';
import { Conversation, jsonl, slugOf } from '../tools/fixtures.ts';
import { listDelta } from '../server/listDelta.ts';
import { applyDelta } from '../web/src/state/sessions.ts';
import type { SessionSummary } from '../shared/types.ts';

const root = mkdtempSync(join(tmpdir(), 'ss-db-'));
afterAll(() => rmSync(root, { recursive: true, force: true }));

describe('database', () => {
  it('keeps the archive across restarts, importing the old archived.json once', async () => {
    const state = join(root, 'archive');
    mkdirSync(state);
    writeFileSync(join(state, 'archived.json'), JSON.stringify({ old: { at: 5, by: 'phone' } }));
    const db = Db.in(state);
    const a = new Archive(db, state);
    expect(a.has('old')).toBe(true);
    expect(existsSync(join(state, 'archived.json.imported'))).toBe(true);
    await a.set('s1', true, 'laptop');
    await a.set('old', false, 'laptop');
    db.close();
    const again = new Archive(Db.in(state), state);
    expect([again.has('s1'), again.has('old')]).toEqual([true, false]);
  });

  it('imports archived.json only once, even if it comes back', async () => {
    const state = join(root, 'archive-once');
    mkdirSync(state);
    writeFileSync(join(state, 'archived.json'), JSON.stringify({ old: { at: 5, by: 'phone' } }));
    const db = Db.in(state);
    await new Archive(db, state).set('old', false, 'laptop'); // Unarchived since.
    writeFileSync(join(state, 'archived.json'), JSON.stringify({ old: { at: 5, by: 'phone' } })); // As if the rename had failed.
    expect(new Archive(db, state).has('old')).toBe(false);
  });

  it('moves a damaged database aside (with wal/shm), records recoveredFromCorruption, and starts a new one', () => {
    const state = join(root, 'corrupt');
    mkdirSync(state);
    writeFileSync(join(state, 'superspace.db'), 'not a database at all, just text that is long enough to be read');
    writeFileSync(join(state, 'superspace.db-wal'), 'stale wal bytes');
    const said: string[] = [];
    const db = Db.in(state, (m) => said.push(m));
    try {
      expect(db.sql.prepare('SELECT count(*) AS n FROM archived').get()).toEqual({ n: 0 });
      expect(said[0]).toMatch(/moved it to .*superspace\.db\.corrupt-/);
      expect(db.recoveredFromCorruption).not.toBeNull();
      expect(db.recoveredFromCorruption?.backupPath).toMatch(/superspace\.db\.corrupt-\d+$/);
      expect(db.recoveredFromCorruption?.reason).toMatch(/not a database/i);
      expect(existsSync(db.recoveredFromCorruption!.backupPath)).toBe(true);
      expect(existsSync(`${db.recoveredFromCorruption!.backupPath}-wal`)).toBe(true);
      expect(readdirSync(state).some((f) => f.startsWith('superspace.db.corrupt-'))).toBe(true);
    } finally {
      db.close();
    }
  });

  it('refuses to quarantine or wipe the database on SQLITE_BUSY / transient lock errors', () => {
    const state = join(root, 'busy-lock');
    mkdirSync(state);
    const seed = Db.in(state);
    seed.sql.prepare('INSERT INTO archived (session_id, at, by) VALUES (?, ?, ?)').run('precious-session', 42, 'oskar');
    seed.close();

    // Hold an exclusive lock on superspace.db from another connection (triggering real SQLITE_BUSY).
    const blocker = new DatabaseSync(join(state, 'superspace.db'));
    blocker.exec("PRAGMA locking_mode = EXCLUSIVE; BEGIN EXCLUSIVE; INSERT INTO archived (session_id, at, by) VALUES ('tmp-lock', 43, 'test');");
    try {
      const said: string[] = [];
      expect(() => Db.in(state, (m) => said.push(m), { timeout: 30 })).toThrow(/locked|busy/i);
      expect(said).toEqual([]);
      expect(readdirSync(state).some((f) => f.includes('.corrupt-'))).toBe(false);
    } finally {
      blocker.exec('ROLLBACK');
      blocker.close();
    }

    // After the transient lock clears, the original database and all rows are completely intact.
    const reopened = Db.in(state);
    try {
      expect(reopened.recoveredFromCorruption).toBeNull();
      expect(reopened.sql.prepare('SELECT session_id FROM archived').all()).toEqual([{ session_id: 'precious-session' }]);
    } finally {
      reopened.close();
    }
  });

  it('classifies only genuine SQLite corruption errors as corrupt', () => {
    expect(isSqliteCorruptionError({ errcode: 11, message: 'database disk image is malformed' })).toBe(true);
    expect(isSqliteCorruptionError({ errcode: 26, message: 'file is not a database' })).toBe(true);
    expect(isSqliteCorruptionError({ errcode: 267, message: 'SQLITE_CORRUPT_VTAB' })).toBe(true);
    expect(isSqliteCorruptionError(new Error('SQLITE_CORRUPT: malformed'))).toBe(true);
    // Preserves corruption cause wrapped inside MigrationError, while rejecting schema migration errors.
    expect(
      isSqliteCorruptionError(new MigrationError('step failed', { cause: { errcode: 11, message: 'database disk image is malformed' } })),
    ).toBe(true);
    expect(isSqliteCorruptionError(new MigrationError('step failed', { cause: { errcode: 1, message: 'no such table' } }))).toBe(false);
    // Non-corruption numeric SQLite error codes or OS errno/codes must NEVER fall through to substring matching.
    expect(isSqliteCorruptionError({ errcode: 5, message: 'database is locked near /tmp/SQLITE_CORRUPT/db' })).toBe(false);
    expect(isSqliteCorruptionError({ errno: -13, code: 'EACCES', message: 'EACCES: /tmp/SQLITE_CORRUPT/superspace.db' })).toBe(false);
    expect(isSqliteCorruptionError({ errcode: 5, message: 'database is locked' })).toBe(false);
    expect(isSqliteCorruptionError({ errcode: 6, message: 'database table is locked' })).toBe(false);
    expect(isSqliteCorruptionError({ errcode: 10, message: 'disk I/O error' })).toBe(false);
    expect(isSqliteCorruptionError({ errcode: 14, message: 'unable to open database file' })).toBe(false);
    expect(isSqliteCorruptionError(new Error('EACCES: permission denied'))).toBe(false);
  });

  it('creates standalone WAL-safe backups, names pre-migration backups by source version without overwriting, and prunes strictly', () => {
    const state = join(root, 'backups');
    mkdirSync(state);
    const db = Db.in(state);
    db.sql.prepare('INSERT INTO archived (session_id, at, by) VALUES (?, ?, ?)').run('keep-me', 99, 'oskar');
    const explicitBackup = join(state, 'manual.bak');
    db.createBackup(explicitBackup);
    db.close();

    const inspect = new DatabaseSync(explicitBackup);
    try {
      expect(inspect.prepare('SELECT session_id FROM archived').all()).toEqual([{ session_id: 'keep-me' }]);
    } finally {
      inspect.close();
    }

    // Plant 2 pre-migration backups (including a higher version than `fromVer`) + 1 non-matching user backup file.
    writeFileSync(join(state, 'superspace.db.pre-v10.bak'), 'old-10');
    writeFileSync(join(state, 'superspace.db.pre-v99.bak'), 'higher-99');
    writeFileSync(join(state, 'superspace.db.pre-v10.saved.bak'), 'user-saved');

    const raw = new DatabaseSync(join(state, 'superspace.db'));
    // Wind back right before migration 23 (which creates work_items / work_links / work_operations).
    const fromVer = 22;
    raw.exec(`PRAGMA user_version = ${fromVer}`);
    raw.exec('DROP TABLE work_links; DROP TABLE work_operations; DROP TABLE work_items;');
    raw.close();

    // Plant an empty 0-byte stub at `pre-v<fromVer>.bak` — must be replaced with a real SQLite backup, NOT reused!
    const currentBakPath = join(state, `superspace.db.pre-v${fromVer}.bak`);
    writeFileSync(currentBakPath, '');

    const migrated = Db.in(state);
    migrated.close();

    // Current migration backup MUST survive pruning (even alongside `pre-v99.bak`) and contain valid SQLite data.
    const preBaks = readdirSync(state)
      .filter((f) => /^superspace\.db\.pre-v\d+\.bak$/.test(f))
      .sort();
    expect(preBaks.length).toBe(2);
    expect(preBaks).toContain(`superspace.db.pre-v${fromVer}.bak`);
    expect(preBaks).toContain('superspace.db.pre-v99.bak');
    expect(preBaks).not.toContain('superspace.db.pre-v10.bak');
    // Non-matching `.saved.bak` file must NEVER be pruned.
    expect(existsSync(join(state, 'superspace.db.pre-v10.saved.bak'))).toBe(true);

    const checkReplaced = new DatabaseSync(currentBakPath);
    try {
      expect(checkReplaced.prepare('SELECT session_id FROM archived').all()).toEqual([{ session_id: 'keep-me' }]);
    } finally {
      checkReplaced.close();
    }

    // Retry from the same source version must preserve an existing VALID SQLite recovery snapshot without overwriting it.
    const sentinelDb = new DatabaseSync(currentBakPath);
    sentinelDb.exec("CREATE TABLE IF NOT EXISTS sentinel_marker (tag TEXT PRIMARY KEY); INSERT OR REPLACE INTO sentinel_marker VALUES ('original');");
    sentinelDb.close();

    const rawRetry = new DatabaseSync(join(state, 'superspace.db'));
    rawRetry.exec(`PRAGMA user_version = ${fromVer}`);
    rawRetry.exec('DROP TABLE work_links; DROP TABLE work_operations; DROP TABLE work_items;');
    rawRetry.close();

    const retried = Db.in(state);
    retried.close();
    const inspectSentinel = new DatabaseSync(currentBakPath);
    try {
      expect(inspectSentinel.prepare('SELECT tag FROM sentinel_marker').all()).toEqual([{ tag: 'original' }]);
    } finally {
      inspectSentinel.close();
    }
  });

  it('idempotently upgrades an early v23 3-column work_links PK to 4-column (work_id, kind, target, role)', () => {
    const state = join(root, 'work-links-v24');
    mkdirSync(state);
    const seed = Db.in(state);
    seed.close();

    const early = new DatabaseSync(join(state, 'superspace.db'));
    early.exec(`
      PRAGMA foreign_keys = OFF;
      DROP TABLE work_links;
      CREATE TABLE work_links (
        work_id TEXT NOT NULL REFERENCES work_items(id) ON DELETE CASCADE,
        kind TEXT NOT NULL,
        target TEXT NOT NULL,
        role TEXT NOT NULL DEFAULT 'linked',
        version TEXT,
        created_by TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        PRIMARY KEY (work_id, kind, target)
      );
      INSERT INTO work_items (id, space_id, title, status, depends_on_json, revision, created_at, updated_at)
      VALUES ('work:1', 'main', 'Upgrade link PK', 'active', '[]', 1, 100, 100);
      INSERT INTO work_links (work_id, kind, target, role, version, created_by, created_at)
      VALUES ('work:1', 'artifact', 'doc:1', 'proof', '1', 'oskar', 100);
      PRAGMA user_version = 23;
    `);
    early.close();

    const upgraded = Db.in(state);
    try {
      const cols = upgraded.sql.prepare('PRAGMA table_info(work_links)').all() as Array<{ name: string; pk: number }>;
      expect(cols.find((c) => c.name === 'role')?.pk).toBeGreaterThan(0);
      // Coexisting proof + outcome links on same target now succeed.
      upgraded.sql
        .prepare("INSERT INTO work_links (work_id, kind, target, role, version, created_by, created_at) VALUES ('work:1', 'artifact', 'doc:1', 'outcome', '2', 'oskar', 200)")
        .run();
      const rows = upgraded.sql.prepare("SELECT role, version FROM work_links WHERE work_id = 'work:1' ORDER BY role").all();
      expect(rows).toEqual([
        { role: 'outcome', version: '2' },
        { role: 'proof', version: '1' },
      ]);
      // Migration v27 adds `kind TEXT NOT NULL DEFAULT 'task'` to `work_items` cleanly with existing rows defaulting to 'task'.
      const workCols = upgraded.sql.prepare('PRAGMA table_info(work_items)').all() as Array<{ name: string; dflt_value: string | null }>;
      expect(workCols.find((c) => c.name === 'kind')).toBeDefined();
      const rowKind = upgraded.sql.prepare("SELECT kind FROM work_items WHERE id = 'work:1'").get() as { kind: string } | undefined;
      expect(rowKind?.kind).toBe('task');
      const userVer = upgraded.sql.prepare('PRAGMA user_version').get() as { user_version: number };
      expect(userVer.user_version).toBeGreaterThanOrEqual(27);
    } finally {
      upgraded.close();
    }
  });

  it('rebuilds the index, never the data, when the index changes version', () => {
    const state = join(root, 'versions');
    mkdirSync(state);
    const db = Db.in(state);
    db.sql.prepare('INSERT INTO archived (session_id, at, by) VALUES (?, ?, ?)').run('keep', 1, 'x');
    db.sql.prepare('INSERT INTO transcript_meta (path, size, mtime) VALUES (?, ?, ?)').run('/p', 1, 1);
    db.sql.exec("UPDATE index_info SET value = '0' WHERE key = 'version'");
    db.close();
    const again = Db.in(state);
    expect(again.sql.prepare('SELECT count(*) AS n FROM transcript_meta').get()).toEqual({ n: 0 });
    expect(again.sql.prepare('SELECT session_id FROM archived').all()).toEqual([{ session_id: 'keep' }]);
  });

  it('remembers what transcripts say, so a restart reads only the ones that changed', async () => {
    const claude = join(root, 'claude');
    const folder = join(claude, 'projects', slugOf('/p/app'));
    mkdirSync(folder, { recursive: true });
    mkdirSync(join(claude, 'sessions'));
    const file = join(folder, '11111111-1111-1111-1111-111111111111.jsonl');
    writeFileSync(file, jsonl([new Conversation('11111111-1111-1111-1111-111111111111', '/p/app').user('First prompt here')]));
    const state = join(root, 'index');
    mkdirSync(state);
    const db = Db.in(state);
    expect((await new TranscriptIndex(db).read(file))?.title).toBe('First prompt here');
    db.close();
    // Same size and time, different content: a restart with the database doesn't read it again…
    const { size, mtime } = statSync(file);
    writeFileSync(file, readFileSync(file, 'utf8').replace('First prompt here', 'Other prompt here'));
    utimesSync(file, mtime, mtime);
    expect(statSync(file).size).toBe(size);
    expect((await new TranscriptIndex(Db.in(state)).read(file))?.title).toBe('First prompt here');
    // …and without it (deleted: just a cache), everything is read from the transcripts.
    rmSync(join(state, 'superspace.db'));
    expect((await new TranscriptIndex(Db.in(state)).read(file))?.title).toBe('Other prompt here');
    // Transcripts that aren't Superspace's own sessions' any more leave the index too.
    const db2 = Db.in(state);
    new TranscriptIndex(db2).prune(new Set());
    rmSync(file);
    expect(await new TranscriptIndex(db2).read(file)).toBeUndefined();
    expect(db2.sql.prepare('SELECT count(*) AS n FROM transcript_meta').get()).toEqual({ n: 0 });
  });
});

describe('session list pushes', () => {
  const s = (id: string, extra: Partial<SessionSummary> = {}): SessionSummary => ({ id, title: id, project: { key: 'p', name: 'p', path: '/p' }, cwd: '/p', lastActivity: 1, size: 1, status: 'idle', ...extra });

  it('sends only what changed, and tells time-only changes apart', () => {
    let d = listDelta(new Map(), [s('a'), s('b')]);
    expect([d.upsert.map((x) => x.id), d.remove, d.timeOnly]).toEqual([['a', 'b'], [], false]);
    d = listDelta(d.next, [s('a', { lastActivity: 5, size: 9 }), s('b')]);
    expect([d.upsert.map((x) => x.id), d.timeOnly]).toEqual([['a'], true]);
    d = listDelta(d.next, [s('a', { lastActivity: 5, size: 9, status: 'waiting' })]);
    expect([d.upsert.map((x) => x.id), d.remove, d.timeOnly]).toEqual([['a'], ['b'], false]);
    expect(listDelta(d.next, [s('a', { lastActivity: 5, size: 9, status: 'waiting' })]).upsert).toEqual([]);
  });

  it('applies a change to the page’s list, newest first', () => {
    const list = applyDelta([s('a', { lastActivity: 2 }), s('b', { lastActivity: 1 })], { upsert: [s('b', { lastActivity: 3 }), s('c', { lastActivity: 0 })], remove: ['a'] });
    expect(list.map((x) => x.id)).toEqual(['b', 'c']);
  });
});
