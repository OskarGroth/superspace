// Through the real host: Superspace lists only its own sessions; a Claude app conversation
// comes in only by importing it, as a copy, never while it may still be running, and asking
// again (the reply was lost) gets the copy that request made, even when the checks a new copy
// needs would no longer pass. The original is never written.

import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { spawn, type ChildProcess } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { DatabaseSync } from 'node:sqlite';
import { Conversation, jsonl, slugOf } from '../tools/fixtures.ts';
import { Db } from '../server/db.ts';

const ROOT = fileURLToPath(new URL('..', import.meta.url));
const PORT = 4600 + Math.floor(Math.random() * 200);
let dir: string;
let host: ChildProcess;

const headers = () => ({ origin: `http://127.0.0.1:${PORT}`, 'content-type': 'application/json', 'x-superspace-key': readFileSync(join(dir, 'state', 'secret'), 'utf8').trim() });
const get = async (path: string) => (await fetch(`http://127.0.0.1:${PORT}${path}`)).json();
const ORIGINAL = '22222222-0000-0000-0000-000000000001';
const LIVE = '22222222-0000-0000-0000-000000000002';
const KEPT = '33333333-0000-0000-0000-000000000001';
let transcript: string;
const hash = () => createHash('sha256').update(readFileSync(transcript)).digest('hex');
const post = async (path: string, body: unknown) => {
  const res = await fetch(`http://127.0.0.1:${PORT}${path}`, { method: 'POST', headers: headers(), body: JSON.stringify(body) });
  return { status: res.status, body: await res.json() };
};

beforeAll(async () => {
  dir = realpathSync(mkdtempSync(join(tmpdir(), 'ss-once-')));
  const work = join(dir, 'work');
  mkdirSync(work);
  // Conversations from the Claude app: one that has stopped, and one still running there.
  mkdirSync(join(dir, 'claude', 'projects', slugOf(work)), { recursive: true });
  mkdirSync(join(dir, 'claude', 'sessions'), { recursive: true });
  transcript = join(dir, 'claude', 'projects', slugOf(work), `${ORIGINAL}.jsonl`);
  writeFileSync(transcript, jsonl([new Conversation(ORIGINAL, work).user('Original')]));
  const live = join(dir, 'claude', 'projects', slugOf(work), `${LIVE}.jsonl`);
  writeFileSync(live, jsonl([new Conversation(LIVE, work).user('Still open in the app')]));
  // Written an hour ago: not something that may still be running, unless the registry says so.
  const hourAgo = new Date(Date.now() - 3600_000);
  utimesSync(transcript, hourAgo, hourAgo);
  utimesSync(live, hourAgo, hourAgo);
  writeFileSync(join(dir, 'claude', 'sessions', `${process.pid}.json`), JSON.stringify({ pid: process.pid, sessionId: LIVE, status: 'idle', updatedAt: Date.now() }));
  // As an earlier version left things: one of Superspace's own sessions (archived), and the
  // index rows it kept for every transcript it mirrored.
  const kept = join(dir, 'claude', 'projects', slugOf(work), `${KEPT}.jsonl`);
  writeFileSync(kept, jsonl([new Conversation(KEPT, work).user('Kept from before')]));
  utimesSync(kept, hourAgo, hourAgo);
  mkdirSync(join(dir, 'state', 'sessions', KEPT), { recursive: true });
  writeFileSync(join(dir, 'state', 'sessions', KEPT, 'meta.json'), JSON.stringify({ id: KEPT, cwd: work, createdAt: 1, backend: 'claude' }));
  writeFileSync(join(dir, 'state', 'sessions', KEPT, 'stream.jsonl'), JSON.stringify({ t: 1, dir: 'exit', code: 0, signal: null, requested: true }) + '\n');
  const old = Db.in(join(dir, 'state'));
  old.sql.prepare('INSERT INTO archived (session_id, at, by) VALUES (?, ?, ?)').run(KEPT, 1, 'phone');
  for (const p of [transcript, live]) old.sql.prepare('INSERT INTO transcript_meta (path, size, mtime, first_prompt) VALUES (?, ?, ?, ?)').run(p, 1, 1, 'mirrored');
  old.close();
  host = spawn(process.execPath, [join(ROOT, 'server', 'main.ts')], {
    env: { ...process.env, PORT: String(PORT), SUPERSPACE_CLAUDE_DIR: join(dir, 'claude'), SUPERSPACE_STATE_DIR: join(dir, 'state'), SUPERSPACE_CLAUDE_BIN: join(ROOT, 'tools', 'fake-claude.ts'), SUPERSPACE_SERVE_SOCKET: 'off' },
    stdio: 'ignore',
  });
  for (let i = 0; i < 100; i++) {
    try {
      if ((await fetch(`http://127.0.0.1:${PORT}/api/version`)).ok) return;
    } catch {
      // Not up yet.
    }
    await new Promise((r) => setTimeout(r, 100));
  }
  throw new Error('host did not start');
}, 30_000);

let copy: string | undefined;
afterAll(async () => {
  // Its runner outlives the host otherwise.
  if (copy) await post(`/api/sessions/${copy}/stop`, {}).catch(() => {});
  host?.kill();
  rmSync(dir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
});

describe('importing a conversation', () => {
  it('lists only Superspace’s own sessions, and the app’s conversations only to pick from', async () => {
    // Superspace's own session from before the update keeps its archive mark; the app's don't show.
    expect((await get('/api/sessions')).map((s: any) => [s.id, s.title, !!s.archived])).toEqual([[KEPT, 'Kept from before', true]]);
    // The rows earlier versions kept for every mirrored transcript are gone; its own stays.
    const db = new DatabaseSync(join(dir, 'state', 'superspace.db'), { readOnly: true });
    const paths = (db.prepare('SELECT path FROM transcript_meta').all() as { path: string }[]).map((r) => r.path);
    db.close();
    expect(paths).toEqual([join(dir, 'claude', 'projects', slugOf(join(dir, 'work')), `${KEPT}.jsonl`)]);
    const picker = await get('/api/conversations');
    expect(picker.map((c: any) => [c.id, c.running ?? false])).toEqual(expect.arrayContaining([[ORIGINAL, false], [LIVE, 'live']]));
    expect((await get('/api/conversations?q=still%20open')).map((c: any) => c.id)).toEqual([LIVE]);
    // Only Superspace's own sessions can be continued as a copy or archived.
    expect((await post(`/api/sessions/${ORIGINAL}/fork`, { clientId: 'copy-mirror-0001' })).status).toBe(404);
    expect((await post(`/api/sessions/${ORIGINAL}/archive`, { archived: true })).status).toBe(404);
  });

  it('refuses one that may still be running, and a request without a client id', async () => {
    const live = await post('/api/import', { id: LIVE, clientId: 'import-live-0001' });
    expect(live.status).toBe(409);
    expect(live.body.error).toMatch(/is running.*Import it once it has stopped/);
    expect((await post('/api/import', { id: ORIGINAL })).status).toBe(400);
    expect((await post('/api/import', { id: '22222222-0000-0000-0000-000000000009', clientId: 'import-gone-0001' })).status).toBe(404);
    expect((await post('/api/import', { id: ORIGINAL, from: 'nope', clientId: 'import-nope-0001' })).status).toBe(404);
  });

  it('makes one copy per request, which becomes a session of its own, the original untouched', async () => {
    const before = hash();
    const first = await post('/api/import', { id: ORIGINAL, clientId: 'import-once-0001' });
    expect(first.status).toBe(200);
    copy = first.body.id;
    expect(copy).not.toBe(ORIGINAL);
    // The original's folder is gone now: a new import would be refused, but this is the same request.
    rmSync(join(dir, 'work'), { recursive: true, force: true });
    const again = await post('/api/import', { id: ORIGINAL, clientId: 'import-once-0001' });
    expect(again).toEqual({ status: 200, body: { id: copy } });
    // One copy per conversation: another request for it (another device, say) gets that copy.
    expect(await post('/api/import', { id: ORIGINAL, clientId: 'import-once-0002' })).toEqual({ status: 200, body: { id: copy } });
    // The same id for another conversation is a mistake, never a reason to return this copy.
    expect((await post('/api/import', { id: LIVE, clientId: 'import-once-0001' })).status).toBe(409);
    const sessions = await get('/api/sessions');
    expect(sessions.map((s: any) => [s.id, s.title]).filter(([id]: string[]) => id !== KEPT)).toEqual([[copy, 'Original']]);
    // The picker now names the copy, and leaves Superspace's own session out.
    const picker = await get('/api/conversations');
    expect(picker.find((c: any) => c.id === ORIGINAL)?.copy).toBe(copy);
    expect(picker.some((c: any) => c.id === copy || c.id === KEPT)).toBe(false);
    expect(hash()).toBe(before);
  });
});
