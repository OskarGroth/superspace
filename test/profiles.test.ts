// Claude profiles: each of Oskar's accounts is its own Claude Code config folder. Conversations
// to import come from every profile; each session runs under its own profile; at a usage limit a
// conversation carries on under another profile as a copy, the original untouched.

import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from 'vitest';
import { createHash } from 'node:crypto';
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Driver } from '../server/driver.ts';
import { Conversations } from '../server/conversations.ts';
import { checkAuth } from '../server/claude.ts';
import { createProfile, listProfiles, loginCommand, profileEnv, profilesRoot, ProfileAuth } from '../server/profiles.ts';
import { Conversation, jsonl, slugOf } from '../tools/fixtures.ts';
import type { LiveState } from '../shared/types.ts';

const FAKE = fileURLToPath(new URL('../tools/fake-claude.ts', import.meta.url));
let root: string;
let drivers: Driver[] = [];

beforeAll(() => {
  root = realpathSync(mkdtempSync(join(tmpdir(), 'ss-profiles-')));
  process.env.SUPERSPACE_CLAUDE_DIR = join(root, 'claude');
  process.env.SUPERSPACE_PROFILES_DIR = join(root, 'profiles');
  mkdirSync(join(root, 'claude', 'projects'), { recursive: true });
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

async function until(d: Driver, id: string, check: (l: LiveState) => boolean, ms = 8000): Promise<LiveState> {
  const end = Date.now() + ms;
  for (;;) {
    const live = d.live(id);
    if (live && check(live)) return live;
    if (Date.now() > end) throw new Error(`timed out; last state ${JSON.stringify(live)}`);
    await new Promise((r) => setTimeout(r, 40));
  }
}

const transcriptIn = (claudeDir: string, id: string) => join(claudeDir, 'projects', slugOf(root), `${id}.jsonl`);

describe('profiles', () => {
  it('are main plus the folders in the profiles folder, and a fixture host never sees real ones', () => {
    createProfile('work');
    mkdirSync(join(root, 'profiles', 'Bad Name'));
    writeFileSync(join(root, 'profiles', 'a-file'), '');
    expect(listProfiles().map((p) => p.name)).toEqual(['main', 'work']);
    expect(() => createProfile('work')).toThrow();
    expect(() => createProfile('main')).toThrow();
    expect(() => createProfile('../x')).toThrow();

    const saved = process.env.SUPERSPACE_PROFILES_DIR;
    delete process.env.SUPERSPACE_PROFILES_DIR;
    try {
      // Reading fixtures: no extra profiles unless a profiles folder is named.
      expect(profilesRoot()).toBeUndefined();
      expect(listProfiles().map((p) => p.name)).toEqual(['main']);
    } finally {
      process.env.SUPERSPACE_PROFILES_DIR = saved;
    }
  });

  it('run claude with their own config folder, and log in through Anthropic’s own command', async () => {
    const [main, work] = listProfiles();
    expect(profileEnv(main)).toEqual({});
    expect(profileEnv(work)).toEqual({ CLAUDE_CONFIG_DIR: work.dir });
    expect(loginCommand(main)).toBe('claude auth login --claudeai');
    expect(loginCommand({ name: 'x', dir: join(homedir(), '.claude-profiles', 'x') })).toBe('CLAUDE_CONFIG_DIR=~/.claude-profiles/x claude auth login --claudeai');
    // The login state comes from `claude auth status` under that profile.
    expect(await checkAuth(FAKE, profileEnv(work))).toEqual({ ok: true });
    writeFileSync(join(work.dir, 'fake-logged-out'), '');
    expect((await checkAuth(FAKE, profileEnv(work))).ok).toBe(false);
    rmSync(join(work.dir, 'fake-logged-out'));
  });

  it('remember "logged in" for a while, but "not logged in" only for a few seconds', async () => {
    let calls = 0;
    let ok = false;
    const auth = new ProfileAuth(FAKE, async () => (calls++, ok ? { ok: true } : { ok: false, reason: 'Claude Code is not logged in' }));
    const [, work] = listProfiles();
    const clock = vi.spyOn(Date, 'now');
    let now = 1_000_000;
    clock.mockImplementation(() => now);
    expect((await auth.status(work)).ok).toBe(false);
    await new Promise((r) => setTimeout(r, 0));
    // Asked again at once (a page polling health, say): the recent answer, not another process.
    expect((await auth.status(work)).ok).toBe(false);
    expect(calls).toBe(1);
    // Oskar logs in through Terminal, then taps Check again a few seconds later: the answer is new.
    ok = true;
    now += 11_000;
    expect((await auth.status(work)).ok).toBe(true);
    expect((await auth.status(work)).ok).toBe(true);
    expect(calls).toBe(2);
    // Starting a session always asks.
    await auth.status(work, true);
    expect(calls).toBe(3);
    clock.mockRestore();
  });
});

describe('conversations to import, across profiles', () => {
  it('lists every profile’s conversations, tagged with theirs, and finds each in its own folder', async () => {
    const work = join(root, 'profiles', 'work');
    const write = (dir: string, id: string, text: string) => {
      mkdirSync(join(dir, 'projects', slugOf(root)), { recursive: true });
      writeFileSync(transcriptIn(dir, id), jsonl([new Conversation(id, root).user(text)]));
    };
    write(join(root, 'claude'), '11111111-0000-0000-0000-000000000001', 'From main');
    write(work, '11111111-0000-0000-0000-000000000002', 'From work');
    const conversations = new Conversations();
    const list = await conversations.list('from', () => false, new Map());
    expect(list.map((c) => [c.title, c.profile])).toEqual(
      expect.arrayContaining([
        ['From main', undefined],
        ['From work', 'work'],
      ]),
    );
    expect((await conversations.find('11111111-0000-0000-0000-000000000002', 'work'))?.profile.name).toBe('work');
    expect(await conversations.find('11111111-0000-0000-0000-000000000002')).toBeUndefined();
    expect(conversations.profileOf(transcriptIn(work, '11111111-0000-0000-0000-000000000002'))?.registry).toBe(join(work, 'sessions'));
    for (const id of ['11111111-0000-0000-0000-000000000001', '11111111-0000-0000-0000-000000000002']) {
      rmSync(transcriptIn(join(root, 'claude'), id), { force: true });
      rmSync(transcriptIn(work, id), { force: true });
    }
  });
});

describe('sessions under a profile', () => {
  it('start under the chosen profile, refused when it isn’t logged in or is gone', async () => {
    const work = join(root, 'profiles', 'work');
    const d = driver(join(root, 'state-a'));
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi from work', profile: 'work' });
    await until(d, id, (l) => l.phase === 'idle' && !l.partial);
    expect(JSON.parse(readFileSync(join(root, 'state-a', 'sessions', id, 'launch.json'), 'utf8')).configDir).toBe(work);
    expect(readFileSync(transcriptIn(work, id), 'utf8')).toContain('You said: hi from work');
    expect(d.meta(id)?.profile).toBe('work');

    writeFileSync(join(work, 'fake-logged-out'), '');
    await expect(d.start({ cwd: root, prompt: 'x', profile: 'work' })).rejects.toThrow(/work: .*not logged in/i);
    rmSync(join(work, 'fake-logged-out'));
    await expect(d.start({ cwd: root, prompt: 'x', profile: 'nope' })).rejects.toThrow(/no Claude profile called/);
    // "main" is the usual folder.
    const mainId = await d.start({ cwd: root, prompt: 'hi from main', profile: 'main' });
    await until(d, mainId, (l) => l.phase === 'idle' && !l.partial);
    expect(d.meta(mainId)?.profile).toBeUndefined();
    expect(readFileSync(transcriptIn(join(root, 'claude'), mainId), 'utf8')).toContain('You said: hi from main');
  });

  it('carry on at a usage limit under another profile, with the history, the original untouched', async () => {
    const work = join(root, 'profiles', 'work');
    const d = driver(join(root, 'state-b'));
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'first, then hit the limit' });
    await until(d, id, (l) => l.phase === 'idle' && !!l.limit);
    const original = transcriptIn(join(root, 'claude'), id);
    const hash = () => createHash('sha256').update(readFileSync(original)).digest('hex');
    const before = hash();

    // What the host does: a copy in the other profile, resuming the original by its path.
    const copy = await d.start({ cwd: root, forkOf: id, forkPath: original, profile: 'work', prompt: 'go on' });
    await until(d, copy, (l) => l.phase === 'idle' && !l.partial && !l.error);
    const launch = JSON.parse(readFileSync(join(root, 'state-b', 'sessions', copy, 'launch.json'), 'utf8'));
    expect(launch.configDir).toBe(work);
    expect(launch.options).toMatchObject({ resume: original, forkSession: true, sessionId: copy });
    const carried = readFileSync(transcriptIn(work, copy), 'utf8');
    expect(carried).toContain('first, then hit the limit');
    expect(carried).toContain('You said: go on');
    expect(hash()).toBe(before);
  });

  it('never start a copy over when its conversation turns up outside its profile’s folder', async () => {
    const elsewhere = join(root, 'elsewhere.jsonl');
    let found: string | undefined;
    const d = new Driver({ stateDir: join(root, 'state-c'), claudeBin: FAKE, findTranscript: async () => found });
    drivers.push(d);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi', profile: 'work' });
    await until(d, id, (l) => l.phase === 'idle' && !l.partial);
    await d.stop(id);
    await until(d, id, (l) => l.phase === 'exited');
    // Claude Code wrote it somewhere else (say, beside the original): resuming here would start over.
    rmSync(transcriptIn(join(root, 'profiles', 'work'), id));
    writeFileSync(elsewhere, '');
    found = elsewhere;
    await expect(d.send(id, 'again')).rejects.toThrow(/won’t start it over/);
  });
});
