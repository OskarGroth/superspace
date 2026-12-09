// Superspace's database: its own data survives and migrates; the session index is only a
// cache of what the agents' files say, and can be dropped without losing anything.

import { afterAll, describe, expect, it } from 'vitest';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Db } from '../server/db.ts';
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

  it('moves a damaged database aside and starts a new one, instead of stopping', () => {
    const state = join(root, 'corrupt');
    mkdirSync(state);
    writeFileSync(join(state, 'superspace.db'), 'not a database at all, just text that is long enough to be read');
    const said: string[] = [];
    const db = Db.in(state, (m) => said.push(m));
    expect(db.sql.prepare('SELECT count(*) AS n FROM archived').get()).toEqual({ n: 0 });
    expect(said[0]).toMatch(/moved it to .*superspace\.db\.corrupt-/);
    expect(readdirSync(state).some((f) => f.startsWith('superspace.db.corrupt-'))).toBe(true);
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
