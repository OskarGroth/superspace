// Bounded growth: Superspace's own records of its sessions stay small. Attachments aren't
// copied into runner logs, claude's stderr is capped, ended sessions' logs are cut down after
// a while, Oskar can delete Superspace's record of a session, and worktrees are only listed.

import { afterAll, afterEach, beforeAll, describe, expect, it } from 'vitest';
import { spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Driver } from '../server/driver.ts';
import { logLine } from '../server/runner.ts';
import { slugOf } from '../server/paths.ts';
import type { LiveState } from '../shared/types.ts';

const FAKE = fileURLToPath(new URL('../tools/fake-claude.ts', import.meta.url));
const RUNNER = fileURLToPath(new URL('../server/runner.ts', import.meta.url));
let root: string;
let drivers: Driver[] = [];

beforeAll(() => {
  root = realpathSync(mkdtempSync(join(tmpdir(), 'ss-growth-')));
  process.env.SUPERSPACE_CLAUDE_DIR = join(root, 'claude');
});
afterEach(async () => {
  for (const d of drivers) {
    for (const id of d.ids()) await d.stop(id).catch(() => {});
    d.close();
  }
  drivers = [];
});
afterAll(() => rmSync(root, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 }));

function driver(stateDir: string): Driver {
  const d = new Driver({ stateDir, claudeBin: FAKE });
  drivers.push(d);
  return d;
}

async function until(d: Driver, id: string, check: (l: LiveState) => boolean): Promise<LiveState> {
  for (let i = 0; i < 200; i++) {
    const live = d.live(id);
    if (live && check(live)) return live;
    await new Promise((r) => setTimeout(r, 40));
  }
  throw new Error(`timed out: ${JSON.stringify(d.live(id))}`);
}

const PNG = Buffer.alloc(3000, 7).toString('base64');
const old = (path: string) => {
  const then = new Date(Date.now() - 31 * 24 * 3600_000);
  utimesSync(path, then, then);
};

describe('runner logs', () => {
  it('leave attachments out, with their size', async () => {
    expect(logLine({ t: 1, dir: 'in', msg: { content: [{ type: 'image', source: { type: 'base64', media_type: 'image/png', data: PNG } }] } })).toBe(
      JSON.stringify({ t: 1, dir: 'in', msg: { content: [{ type: 'image', source: { type: 'base64', media_type: 'image/png', omittedBytes: 3000 } }] } }),
    );
    const state = join(root, 'attach');
    const d = driver(state);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'look', attachments: [{ name: 'a.png', type: 'image/png', data: PNG }] });
    await until(d, id, (l) => l.phase === 'idle');
    const log = readFileSync(join(state, 'sessions', id, 'stream.jsonl'), 'utf8');
    expect(log).not.toContain(PNG.slice(0, 200));
    expect(log).toContain('"omittedBytes":3000');
  });

  it('keep claude’s stderr to about its cap, with one previous file', () => {
    const dir = join(root, 'stderr');
    mkdirSync(dir);
    // An agent that only writes to stderr, then ends.
    writeFileSync(join(dir, 'agent'), '#!/bin/sh\nfor i in 1 2 3 4 5 6 7 8; do head -c 4000 /dev/zero | tr "\\\\0" x >&2; sleep 0.05; done\n', { mode: 0o755 });
    writeFileSync(join(dir, 'launch.json'), JSON.stringify({ bin: join(dir, 'agent'), options: { permissionMode: 'default' }, cwd: root }));
    const r = spawnSync(process.execPath, [RUNNER, dir], { env: { ...process.env, SUPERSPACE_STDERR_MAX: '10000' }, timeout: 20_000 });
    expect(r.status).toBe(0);
    expect(statSync(join(dir, 'stderr.log')).size).toBeLessThanOrEqual(10000);
    expect(statSync(join(dir, 'stderr.1.log')).size).toBeLessThanOrEqual(10000);
  });
});

describe('ended sessions', () => {
  it('are cut down to how they ended after a month untouched; the conversation stays and goes on', async () => {
    const state = join(root, 'compact');
    const d = driver(state);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi there' });
    await until(d, id, (l) => l.phase === 'idle');
    await d.stop(id);
    await until(d, id, (l) => l.phase === 'exited');
    const dir = join(state, 'sessions', id);
    const transcript = join(root, 'claude', 'projects', slugOf(root), `${id}.jsonl`);
    const before = readFileSync(transcript, 'utf8');
    writeFileSync(join(dir, 'stderr.log'), 'noise');
    // Recent: left alone.
    expect(await d.compactEnded()).toEqual([]);
    old(join(dir, 'stream.jsonl'));
    expect(await d.compactEnded()).toEqual([id]);
    const lines = readFileSync(join(dir, 'stream.jsonl'), 'utf8').trim().split('\n');
    expect(lines.map((l) => JSON.parse(l).dir)).toEqual(['meta', 'exit']);
    expect(existsSync(join(dir, 'stderr.log'))).toBe(false);
    expect(d.meta(id)?.compactedAt).toBeGreaterThan(0);
    expect(d.live(id)?.phase).toBe('exited');
    expect(readFileSync(transcript, 'utf8')).toBe(before);
    // Once is enough.
    expect(await d.compactEnded()).toEqual([]);
    // It goes on from its transcript.
    await d.send(id, 'still here');
    await until(d, id, (l) => l.phase === 'idle' && !l.partial);
    expect(readFileSync(transcript, 'utf8')).toContain('You said: still here');
  });

  it('that still need Oskar are left as they are', async () => {
    const state = join(root, 'needs');
    const d = driver(state);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hit the limit' });
    await until(d, id, (l) => l.phase === 'idle' && !!l.error);
    await d.stop(id);
    await until(d, id, (l) => l.phase === 'exited');
    old(join(state, 'sessions', id, 'stream.jsonl'));
    expect(await d.compactEnded()).toEqual([]);
  });
});

describe('tidying never gets in the way', () => {
  it('a compaction that fails is logged and skipped, never crashing the host', async () => {
    const state = join(root, 'compact-fail');
    const d = driver(state);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi' });
    await until(d, id, (l) => l.phase === 'idle');
    await d.stop(id);
    await until(d, id, (l) => l.phase === 'exited');
    const dir = join(state, 'sessions', id);
    old(join(dir, 'stream.jsonl'));
    chmodSync(dir, 0o555);
    try {
      expect(await d.compactEnded()).toEqual([]);
    } finally {
      chmodSync(dir, 0o755);
    }
    expect(d.live(id)?.phase).toBe('exited');
    // And it can be done later.
    expect(await d.compactEnded()).toEqual([id]);
  });

  it('nothing starts a session while it is being tidied or deleted, and unread messages block delete', async () => {
    const state = join(root, 'tidying');
    const d = driver(state);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi' });
    await until(d, id, (l) => l.phase === 'idle');
    await d.stop(id);
    await until(d, id, (l) => l.phase === 'exited');
    const inner = (d as any).sessions.get(id);
    inner.maintaining = true;
    // A send meanwhile is told to try again (the outbox does), and nothing is started.
    await expect(d.send(id, 'now')).rejects.toMatchObject({ status: 503 });
    await expect(d.remove(id)).rejects.toThrow(/tidying/);
    inner.maintaining = false;
    // Messages Claude never read live only in Superspace's record: deleting it would lose them.
    inner.state.lost = [{ text: 'not read yet', at: Date.now() }];
    await expect(d.remove(id)).rejects.toThrow(/didn’t read/);
    expect(d.has(id)).toBe(true);
  });
});

describe('deleting Superspace’s record of a session', () => {
  it('waits until it has ended, and never touches the transcript', async () => {
    const state = join(root, 'delete');
    const d = driver(state);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hello' });
    await until(d, id, (l) => l.phase === 'idle');
    await expect(d.remove(id)).rejects.toThrow(/End the session first/);
    await d.stop(id);
    await until(d, id, (l) => l.phase === 'exited');
    await d.remove(id, 'test device');
    expect(d.has(id)).toBe(false);
    expect(existsSync(join(state, 'sessions', id))).toBe(false);
    expect(readFileSync(join(root, 'claude', 'projects', slugOf(root), `${id}.jsonl`), 'utf8')).toContain('You said: hello');
  });
});

describe('worktrees', () => {
  it('made by Superspace’s sessions are listed, and stay', async () => {
    const state = join(root, 'trees');
    const d = driver(state);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi', worktree: true });
    await until(d, id, (l) => l.phase === 'idle');
    const tree = join(root, '.claude', 'worktrees', `fake-${id.slice(0, 6)}`);
    expect(d.worktrees()).toEqual([expect.objectContaining({ session: id, path: tree, origin: root, exists: true })]);
    await d.stop(id);
    await until(d, id, (l) => l.phase === 'exited');
    old(join(state, 'sessions', id, 'stream.jsonl'));
    await d.compactEnded();
    await d.remove(id);
    expect(existsSync(tree)).toBe(true);
  });
});
