// The driver against a fake `claude` that speaks the stream-json protocol, which the runner's
// Agent SDK starts and talks to just as it does the real one.

import { afterAll, afterEach, beforeAll, describe, expect, it } from 'vitest';
import { existsSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { connect } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Driver } from '../server/driver.ts';
import { RUNNER_PROTOCOL } from '../server/runner.ts';
import { childEnv, guardSettings, launchOptions } from '../server/claude.ts';
import { sdkOptions } from '../server/claudeAgent.ts';
import { describeSuggestions, initialState, reduce, safeSuggestions } from '../server/streamState.ts';
import type { LiveState } from '../shared/types.ts';

const FAKE = fileURLToPath(new URL('../tools/fake-claude.ts', import.meta.url));
let root: string;
let drivers: Driver[] = [];

beforeAll(() => {
  root = realpathSync(mkdtempSync(join(tmpdir(), 'ss-driver-')));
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

function driver(stateDir = join(root, 'state')): Driver {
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

function logOf(stateDir: string, id: string): any[] {
  return readFileSync(join(stateDir, 'sessions', id, 'stream.jsonl'), 'utf8').trim().split('\n').map((l) => JSON.parse(l));
}

describe('Driver', () => {
  it('starts a session and streams the reply', async () => {
    const d = driver();
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi there' });
    const seen = await until(d, id, (l) => !!l.partial?.text);
    expect(seen.phase).toBe('working');
    await until(d, id, (l) => l.phase === 'idle' && !l.partial);
    const transcript = readFileSync(join(root, 'claude', 'projects', root.replace(/[^A-Za-z0-9]/g, '-'), `${id}.jsonl`), 'utf8');
    expect(transcript).toContain('You said: hi there');
  });

  it('approves one permission prompt and denies another', async () => {
    const d = driver();
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'needs permission' });
    let live = await until(d, id, (l) => l.pending.length === 1);
    expect(live.pending[0]).toMatchObject({ kind: 'permission', toolName: 'Bash', description: 'Create fake.txt' });
    await d.answer(id, live.pending[0].requestId, { behavior: 'allow' }, 'test device');
    await until(d, id, (l) => l.phase === 'idle' && l.pending.length === 0);

    await d.send(id, 'permission again');
    live = await until(d, id, (l) => l.pending.length === 1);
    await d.answer(id, live.pending[0].requestId, { behavior: 'deny' });
    await until(d, id, (l) => l.phase === 'idle');
    const responses = logOf(join(root, 'state'), id).filter((l) => l.dir === 'in' && l.msg.type === 'control_response' && l.by !== 'runner');
    expect(responses.map((r) => r.msg.response.response.behavior)).toEqual(['allow', 'deny']);
    expect(responses[0].by).toBe('test device');
    await expect(d.answer(id, live.pending[0].requestId, { behavior: 'allow' })).rejects.toThrow(/no longer waiting/);
  });

  it('switches Ask -> Super immediately mid-turn, auto-approves waiting Bash prompts, still asks questions, and switches back to Ask live', async () => {
    const d = driver();
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'needs permission', settings: { permissionMode: 'default' } });
    // Mid-turn, blocked on a Bash permission prompt in Ask mode.
    const blocked = await until(d, id, (l) => l.pending.length === 1);
    expect(blocked.pending[0]).toMatchObject({ kind: 'permission', toolName: 'Bash' });

    // Switch to Super RIGHT NOW mid-turn (must NOT throw 409!): waiting Bash prompt auto-approves & turn completes!
    await d.configure(id, { permissionMode: 'super' }, 'oskar');
    const afterSuper = await until(d, id, (l) => l.phase === 'idle' && l.pending.length === 0);
    expect(afterSuper.permissionMode).toBe('super');
    expect(d.meta(id)?.settings?.permissionMode).toBe('super');

    // Subsequent executable permission in Super auto-approves with zero prompt; clarifying questions STILL ask Oskar!
    await d.send(id, 'needs permission');
    await until(d, id, (l) => l.phase === 'idle' && l.pending.length === 0);

    await d.send(id, 'a question please');
    const qLive = await until(d, id, (l) => l.pending.length === 1);
    expect(qLive.pending[0]).toMatchObject({ kind: 'question' });
    await d.answer(id, qLive.pending[0].requestId, { behavior: 'answer', answers: { 'Which color?': 'Blue' } });
    await until(d, id, (l) => l.phase === 'idle');

    // Switch back Super -> Ask live: next permission prompts Oskar again!
    await d.configure(id, { permissionMode: 'default' }, 'oskar');
    await d.send(id, 'needs permission');
    const askAgain = await until(d, id, (l) => l.pending.length === 1);
    expect(askAgain.permissionMode).toBe('default');
    expect(askAgain.pending[0]).toMatchObject({ kind: 'permission', toolName: 'Bash' });
    await d.answer(id, askAgain.pending[0].requestId, { behavior: 'deny' });
    await until(d, id, (l) => l.phase === 'idle');
  });

  it('answers a question card', async () => {
    const d = driver();
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'a question please' });
    const live = await until(d, id, (l) => l.pending.length === 1);
    expect(live.pending[0]).toMatchObject({ kind: 'question', questions: [{ question: 'Which color?', options: [{ label: 'Red' }, { label: 'Blue' }] }] });
    await d.answer(id, live.pending[0].requestId, { behavior: 'answer', answers: { 'Which color?': 'Blue' } });
    await until(d, id, (l) => l.phase === 'idle');
    const sent = logOf(join(root, 'state'), id).find((l) => l.dir === 'in' && l.msg.type === 'control_response' && l.by !== 'runner');
    expect(sent.msg.response.response.updatedInput.answers).toEqual({ 'Which color?': 'Blue' });
  });

  it('interrupts a running turn', async () => {
    const d = driver();
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'something slow' });
    await until(d, id, (l) => (l.partial?.text.length ?? 0) > 20);
    await d.interrupt(id);
    const live = await until(d, id, (l) => l.phase === 'idle');
    expect(live.error).toBeUndefined(); // Stopping a turn is no failure.
  });

  it('keeps a pending prompt across a host restart', async () => {
    const stateDir = join(root, 'restart');
    const a = driver(stateDir);
    await a.init();
    const id = await a.start({ cwd: root, prompt: 'permission across restart' });
    const before = await until(a, id, (l) => l.pending.length === 1);
    a.close(); // The host goes away; the runner and claude keep going.

    const b = driver(stateDir);
    await b.init();
    const after = await until(b, id, (l) => l.pending.length === 1);
    expect(after.pending[0].requestId).toBe(before.pending[0].requestId);
    await b.answer(id, after.pending[0].requestId, { behavior: 'allow' });
    await until(b, id, (l) => l.phase === 'idle' && l.pending.length === 0);
  });

  it('starts once per client id, across a repeat, a race and a host restart', async () => {
    const state = join(root, 'idempotent');
    const d = driver(state);
    await d.init();
    // A double tap, or a retry while the first is still starting: one session.
    const [a, b] = await Promise.all([d.start({ cwd: root, prompt: 'just once', clientId: 'start-0001' }), d.start({ cwd: root, prompt: 'just once', clientId: 'start-0001' })]);
    expect(b).toBe(a);
    await until(d, a, (l) => l.phase === 'idle' && !l.partial);
    // A retry after the reply was lost: the same session, and its first message isn't sent again.
    expect(await d.start({ cwd: root, prompt: 'just once', clientId: 'start-0001' })).toBe(a);
    d.close();
    drivers = drivers.filter((x) => x !== d);
    const again = driver(state);
    await again.init();
    expect(await again.start({ cwd: root, prompt: 'just once', clientId: 'start-0001' })).toBe(a);
    expect(again.ids()).toEqual([a]);
    await until(again, a, (l) => l.phase === 'idle' && !l.partial);
    const said = logOf(state, a).filter((l) => l.dir === 'in' && l.msg.type === 'user');
    expect(said).toHaveLength(1);
    // A different request is a different session.
    expect(await again.start({ cwd: root, prompt: 'another', clientId: 'start-0002' })).not.toBe(a);
    // The same id for something else (here, a copy of another session) is refused, never sent into this one.
    await expect(again.start({ cwd: root, prompt: 'x', forkOf: 'other', clientId: 'start-0001' })).rejects.toThrow(/already used/);
  });

  it('stops a session, then resumes it on the next message', async () => {
    const d = driver();
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hello' });
    await until(d, id, (l) => l.phase === 'idle');
    const stopped = Date.now();
    await d.stop(id);
    await until(d, id, (l) => l.phase === 'exited');
    // Its input ends at once, so claude ends by itself: no signal, well before the 5 s SIGTERM.
    expect(Date.now() - stopped).toBeLessThan(3000);
    expect(logOf(join(root, 'state'), id).at(-1)).toMatchObject({ dir: 'exit', code: 0, signal: null, requested: true });
    await d.send(id, 'hello again');
    await until(d, id, (l) => l.phase === 'working' || l.phase === 'idle');
    await until(d, id, (l) => l.phase === 'idle');
    const launch = JSON.parse(readFileSync(join(root, 'state', 'sessions', id, 'launch.json'), 'utf8'));
    expect(launch.options).toMatchObject({ resume: id });
    expect(launch.options.forkSession).toBeUndefined();
  });

  it('answers a queued message’s permission prompt as given', async () => {
    const d = driver();
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'first' });
    await d.send(id, 'then this needs permission'); // queued while the first turn runs
    const live = await until(d, id, (l) => l.pending.length === 1);
    await d.answer(id, live.pending[0].requestId, { behavior: 'allow' });
    await until(d, id, (l) => l.phase === 'idle' && l.pending.length === 0);
    const sent = logOf(join(root, 'state'), id).filter((l) => l.dir === 'in' && l.msg.type === 'control_response' && l.by !== 'runner');
    expect(sent.map((l) => l.msg.response.response.behavior)).toEqual(['allow']);
  });

  it('starts one runner when two messages arrive for an ended session', async () => {
    const stateDir = join(root, 'double');
    const d = driver(stateDir);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hello' });
    await until(d, id, (l) => l.phase === 'idle');
    await d.stop(id);
    await until(d, id, (l) => l.phase === 'exited');
    await Promise.all([d.send(id, 'one'), d.send(id, 'two')]);
    await until(d, id, (l) => l.phase === 'idle');
    const inits = logOf(stateDir, id).filter((l) => l.dir === 'in' && l.msg.request_id === 'superspace-init');
    expect(inits).toHaveLength(2); // the first start and one restart
    const runners = execFileSync('pgrep', ['-f', `runner.ts ${join(stateDir, 'sessions', id)}`], { encoding: 'utf8' }).trim().split('\n');
    expect(runners).toHaveLength(1);
  });

  it('restarts a copy that never got its own transcript as a copy again', async () => {
    const d = driver();
    await d.init();
    const id = await d.start({ cwd: root, forkOf: 'some-original' });
    await until(d, id, (l) => l.phase === 'idle');
    await d.stop(id);
    await until(d, id, (l) => l.phase === 'exited');
    await d.send(id, 'now say something');
    await until(d, id, (l) => l.phase === 'idle');
    const launch = JSON.parse(readFileSync(join(root, 'state', 'sessions', id, 'launch.json'), 'utf8'));
    expect(launch.options).toMatchObject({ resume: 'some-original', forkSession: true, sessionId: id });
  });

  it('checks the original again before restarting an unstarted copy', async () => {
    let allowed = true;
    const d = new Driver({ stateDir: join(root, 'forkcheck'), claudeBin: FAKE, checkFork: async () => { if (!allowed) throw new Error('original is live'); } });
    drivers.push(d);
    await d.init();
    const id = await d.start({ cwd: root, forkOf: 'app-session' });
    await until(d, id, (l) => l.phase === 'idle');
    await d.stop(id);
    await until(d, id, (l) => l.phase === 'exited');
    allowed = false;
    await expect(d.send(id, 'hello')).rejects.toThrow(/original is live/);
    await expect(new Driver({ stateDir: join(root, 'forkcheck2'), claudeBin: FAKE, checkFork: async () => { throw new Error('nope'); } }).start({ cwd: root, forkOf: 'x' })).rejects.toThrow(/nope/);
  });

  it('notices a runner that died and resumes on the next message', async () => {
    const stateDir = join(root, 'died');
    const d = driver(stateDir);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hello' });
    await until(d, id, (l) => l.phase === 'idle');
    const info = JSON.parse(readFileSync(join(stateDir, 'sessions', id, 'runner.json'), 'utf8'));
    execFileSync('pkill', ['-KILL', '-P', String(info.pid)]); // its claude
    process.kill(info.pid, 'SIGKILL');
    await until(d, id, (l) => l.phase === 'exited', 6000);
    await d.send(id, 'still there?');
    await until(d, id, (l) => l.phase === 'idle');
  });

  it('after a restart, counts a message from before a log rotation that was never read', async () => {
    const stateDir = join(root, 'rotated');
    const d = driver(stateDir);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi' });
    await until(d, id, (l) => l.phase === 'idle');
    await d.stop(id);
    await until(d, id, (l) => l.phase === 'exited');
    d.close();
    // As if the log had rotated while a message waited, and claude then died.
    const dir = join(stateDir, 'sessions', id);
    const t = Date.now();
    writeFileSync(join(dir, 'stream.1.jsonl'), JSON.stringify({ t, dir: 'in', msg: { type: 'user', uuid: 'q1', message: { role: 'user', content: 'queued before rotation' } } }) + '\n');
    writeFileSync(join(dir, 'stream.jsonl'), JSON.stringify({ t: t + 1, dir: 'meta', msg: { phase: 'idle' } }) + '\n' + JSON.stringify({ t: t + 2, dir: 'exit', code: null, signal: 'SIGKILL', requested: false }) + '\n');
    const again = driver(stateDir);
    await again.init();
    expect(again.live(id)?.lost?.map((l) => l.text)).toEqual(['queued before rotation']);
  });

  it('starts a fresh log after a long turn and keeps its state', async () => {
    const stateDir = join(root, 'rotate');
    process.env.SUPERSPACE_ROTATE_BYTES = '1500';
    try {
      const d = driver(stateDir);
      await d.init();
      const id = await d.start({ cwd: root, prompt: 'a long hello' });
      await until(d, id, (l) => l.phase === 'idle');
      // The end of the turn was in the log that got rotated away: nothing left half-done.
      expect(d.live(id)).toMatchObject({ phase: 'idle', partial: undefined });
      expect(existsSync(join(stateDir, 'sessions', id, 'stream.1.jsonl'))).toBe(true);
      await d.send(id, 'and again');
      await until(d, id, (l) => l.phase === 'working');
      await until(d, id, (l) => l.phase === 'idle');
      const fresh = driver(stateDir); // a restarted host reads only the new log
      await fresh.init();
      const live = await until(fresh, id, (l) => l.phase === 'idle');
      expect(live).toMatchObject({ model: 'fake-model', pending: [] });
    } finally {
      delete process.env.SUPERSPACE_ROTATE_BYTES;
    }
  });

  it('sends a resent message once (same client id)', async () => {
    const stateDir = join(root, 'resend');
    const d = driver(stateDir);
    await d.init();
    const id = await d.start({ cwd: root });
    await until(d, id, (l) => l.phase === 'idle');
    await Promise.all([d.send(id, 'only once', 'phone', 'client-msg-0001'), d.send(id, 'only once', 'phone', 'client-msg-0001')]);
    await d.send(id, 'only once', 'phone', 'client-msg-0001'); // after a dropped reply
    await until(d, id, (l) => l.phase === 'idle');
    const sent = logOf(stateDir, id).filter((l) => l.dir === 'in' && l.msg.type === 'user');
    expect(sent).toHaveLength(1);
    expect(sent[0]).toMatchObject({ by: 'phone', cid: 'client-msg-0001' });
    // A restarted host still knows it was sent.
    const fresh = driver(stateDir);
    await fresh.init();
    await fresh.send(id, 'only once', 'phone', 'client-msg-0001');
    expect(logOf(stateDir, id).filter((l) => l.dir === 'in' && l.msg.type === 'user')).toHaveLength(1);
  });

  it('refuses to start without a claude.ai login', async () => {
    const d = new Driver({ stateDir: join(root, 'noauth'), claudeBin: FAKE, auth: async () => ({ ok: false, reason: 'uses console API key' }) });
    drivers.push(d);
    await d.init();
    await expect(d.start({ cwd: root, prompt: 'x' })).rejects.toThrow(/console API key/);
  });

  it('starts with the chosen mode and model, and switches them while running', async () => {
    const stateDir = join(root, 'settings');
    const d = driver(stateDir);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi', settings: { permissionMode: 'plan', model: 'fake-opus', effort: 'low' } });
    let live = await until(d, id, (l) => l.phase === 'idle' && l.permissionMode === 'plan');
    expect(live).toMatchObject({ model: 'fake-opus', settings: { permissionMode: 'plan', model: 'fake-opus', effort: 'low' } });
    expect(d.models()?.map((m) => m.value)).toEqual(['default', 'fake-opus']);

    await d.configure(id, { permissionMode: 'acceptEdits', effort: 'high' });
    live = await until(d, id, (l) => l.permissionMode === 'acceptEdits');
    expect(live.settings).toMatchObject({ permissionMode: 'acceptEdits', effort: 'high' });
    const sent = logOf(stateDir, id).filter((l) => l.dir === 'in' && l.msg.type === 'control_request').map((l) => l.msg.request);
    expect(sent).toEqual(expect.arrayContaining([{ subtype: 'set_permission_mode', mode: 'acceptEdits' }, { subtype: 'apply_flag_settings', settings: { effortLevel: 'high' } }]));

    // A stopped session starts again with what was chosen last.
    await d.stop(id);
    await until(d, id, (l) => l.phase === 'exited');
    await d.send(id, 'again');
    await until(d, id, (l) => l.phase === 'idle' && l.permissionMode === 'acceptEdits');
    const launch = JSON.parse(readFileSync(join(stateDir, 'sessions', id, 'launch.json'), 'utf8'));
    expect(launch.options).toMatchObject({ resume: id, permissionMode: 'acceptEdits', model: 'fake-opus', effort: 'high' });
  });

  it('keeps a mode chosen while stopped across a host restart, and clears effort', async () => {
    const stateDir = join(root, 'restart-settings');
    const d = driver(stateDir);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi', settings: { permissionMode: 'acceptEdits', effort: 'high' } });
    await until(d, id, (l) => l.phase === 'idle' && l.permissionMode === 'acceptEdits');
    await d.configure(id, { effort: undefined });
    expect(logOf(stateDir, id).some((l) => l.dir === 'in' && l.msg.request?.subtype === 'apply_flag_settings' && l.msg.request.settings.effortLevel === null)).toBe(true);
    await d.stop(id);
    await until(d, id, (l) => l.phase === 'exited');
    await d.configure(id, { permissionMode: 'default' });
    d.close();

    // The replayed log still says acceptEdits; what Oskar chose last wins.
    const again = driver(stateDir);
    await again.init();
    expect(again.live(id)?.settings).toEqual({ permissionMode: 'default' });
    await again.send(id, 'again');
    await until(again, id, (l) => l.phase === 'idle' && l.permissionMode === 'default');
    const launch = JSON.parse(readFileSync(join(stateDir, 'sessions', id, 'launch.json'), 'utf8'));
    expect(launch.options.permissionMode).toBe('default');
    expect(launch.options.effort).toBeUndefined();
  });

  it('sends attachments with a message and reports commands', async () => {
    const stateDir = join(root, 'attach');
    const d = driver(stateDir);
    await d.init();
    const png = Buffer.from('png').toString('base64');
    const id = await d.start({ cwd: root, prompt: 'look', attachments: [{ name: 'a.png', type: 'image/png', data: png }] });
    await until(d, id, (l) => l.phase === 'idle');
    const sent = logOf(stateDir, id).find((l) => l.dir === 'in' && l.msg.type === 'user').msg.message.content;
    // Sent whole; the log keeps its size, not the file (test/growth.test.ts).
    expect(sent).toEqual([{ type: 'image', source: { type: 'base64', media_type: 'image/png', omittedBytes: 3 } }, { type: 'text', text: 'look' }]);
    expect(d.commands(id)?.map((c) => c.name)).toEqual(['compact', 'review']);
    // A new session in the same folder is offered the same ones.
    expect(d.commands(undefined, root)?.map((c) => c.name)).toEqual(['compact', 'review']);
    await expect(d.send(id, '', undefined, undefined, [{ name: 'x.zip', type: 'application/zip', data: '' }])).rejects.toThrow(/only images/);
  });

  it('starts no session when an attachment is refused', async () => {
    const stateDir = join(root, 'attach-refused');
    const d = driver(stateDir);
    await d.init();
    await expect(d.start({ cwd: root, prompt: 'x', attachments: [{ name: 'x.zip', type: 'application/zip', data: '' }] })).rejects.toThrow(/only images/);
    expect(d.ids()).toEqual([]);
    expect(readdirSync(join(stateDir, 'sessions'))).toEqual([]);
  });

  it('renames a session it drives and records who did', async () => {
    const stateDir = join(root, 'rename');
    const d = driver(stateDir);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi' });
    await d.rename(id, 'Dark mode toggle', 'laptop');
    expect(d.meta(id)?.title).toBe('Dark mode toggle');
    expect(JSON.parse(readFileSync(join(stateDir, 'sessions', id, 'meta.json'), 'utf8')).title).toBe('Dark mode toggle');
    expect(readFileSync(join(stateDir, 'sessions', id, 'actions.jsonl'), 'utf8')).toContain('"by":"laptop","title":"Dark mode toggle"');
    await expect(d.rename('00000000-0000-0000-0000-000000000000', 'x')).rejects.toThrow(/did not start/);
  });

  it('records which device changed settings or stopped a session', async () => {
    const stateDir = join(root, 'device');
    const d = driver(stateDir);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi' });
    await until(d, id, (l) => l.phase === 'idle');
    await d.stop(id, 'phone');
    await until(d, id, (l) => l.phase === 'exited');
    await d.configure(id, { permissionMode: 'acceptEdits', effort: undefined }, 'laptop');
    const actions = readFileSync(join(stateDir, 'sessions', id, 'actions.jsonl'), 'utf8').trim().split('\n').map((l) => JSON.parse(l));
    expect(actions).toEqual([
      expect.objectContaining({ by: 'phone', stop: true }),
      expect.objectContaining({ by: 'laptop', running: false, settings: { permissionMode: 'acceptEdits', effort: null } }),
    ]);
  });

  it('only ever stops a runner from an older version, then continues on a current one', async () => {
    const stateDir = join(root, 'outdated');
    const d = driver(stateDir);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi' });
    await until(d, id, (l) => l.phase === 'idle');
    // As a runner from before versioning leaves it.
    const file = join(stateDir, 'sessions', id, 'runner.json');
    const info = JSON.parse(readFileSync(file, 'utf8'));
    // (The process behind it is a current runner, so it still needs its key to be stopped.)
    writeFileSync(file, JSON.stringify({ pid: info.pid, socket: info.socket, key: info.key }));
    await expect(d.send(id, 'again')).rejects.toThrow(/older Superspace runner/);
    await expect(d.configure(id, { permissionMode: 'plan' })).rejects.toThrow(/older Superspace runner/);
    await expect(d.interrupt(id)).rejects.toThrow(/older Superspace runner/);
    expect(d.live(id)?.outdated).toBe(true);
    await d.stop(id);
    const ended = await until(d, id, (l) => l.phase === 'exited');
    expect(ended.outdated).toBeUndefined();
    await d.send(id, 'again');
    const live = await until(d, id, (l) => l.phase === 'idle');
    expect(live.outdated).toBeUndefined();
    expect(JSON.parse(readFileSync(file, 'utf8')).protocol).toBe(RUNNER_PROTOCOL);
  });

  it('says when claude stops unexpectedly, and keeps a message it never read', async () => {
    const stateDir = join(root, 'crash');
    const d = driver(stateDir);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi' });
    await until(d, id, (l) => l.phase === 'idle');
    expect(d.live(id)?.lost).toBeUndefined(); // Echoed back: read.
    await d.send(id, 'crash now please');
    const live = await until(d, id, (l) => l.phase === 'exited');
    expect(live.error).toBe('Claude stopped unexpectedly (exit code 3): Error: something broke inside claude');
    expect(live.lost).toMatchObject([{ text: 'crash now please' }]);
    await d.dismissLost(id);
    expect(d.live(id)?.lost).toBeUndefined();
    // Ending a session on purpose is no error.
    const other = await d.start({ cwd: root, prompt: 'hi' });
    await until(d, other, (l) => l.phase === 'idle');
    await d.stop(other);
    expect((await until(d, other, (l) => l.phase === 'exited')).error).toBeUndefined();
  });

  it('turns a usage limit into an error with its reset time, cleared by the next good turn', async () => {
    const d = driver(join(root, 'limit'));
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hit the limit' });
    const live = await until(d, id, (l) => l.phase === 'idle' && !!l.error);
    expect(live).toMatchObject({ error: 'Usage limit reached', limit: { resetsAt: 1893456000, kind: 'five_hour' } });
    await d.send(id, 'hi again');
    const after = await until(d, id, (l) => l.phase === 'idle' && !l.error);
    expect(after.limit).toBeUndefined();
  });

  it('turns an API error into needing Oskar, and drops a prompt Claude Code withdraws', async () => {
    const d = driver(join(root, 'apierror'));
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'an api error please' });
    const failed = await until(d, id, (l) => l.phase === 'idle' && !!l.error);
    expect(failed.error).toBe('The turn failed: API Error: 529 Overloaded');
    // The session carries on: the next turn goes through and clears it.
    await d.send(id, 'please cancel that');
    await until(d, id, (l) => l.pending.length === 1);
    const live = await until(d, id, (l) => l.phase === 'idle' && l.pending.length === 0 && !l.partial);
    expect(live.error).toBeUndefined();
    const log = logOf(join(root, 'apierror'), id);
    const withdrawn = log.find((l) => l.dir === 'out' && l.msg.type === 'control_cancel_request').msg.request_id;
    // Nothing goes back to claude for a withdrawn prompt, and it can't be answered any more.
    expect(log.some((l) => l.dir === 'in' && l.msg.type === 'control_response' && l.msg.response.request_id === withdrawn)).toBe(false);
    await expect(d.answer(id, withdrawn, { behavior: 'allow' })).rejects.toThrow(/no longer waiting/);
  });

  it('shows a prompt Claude Code delivers twice once, and its answer goes through', async () => {
    process.env.FAKE_DUPLICATE_ASKS = '1';
    try {
      const d = driver(join(root, 'duplicate'));
      await d.init();
      const id = await d.start({ cwd: root, prompt: 'needs permission' });
      const live = await until(d, id, (l) => l.pending.length === 1);
      await d.answer(id, live.pending[0].requestId, { behavior: 'allow' });
      const done = await until(d, id, (l) => l.phase === 'idle' && l.pending.length === 0 && !l.partial);
      expect(done.error).toBeUndefined();
    } finally {
      delete process.env.FAKE_DUPLICATE_ASKS;
    }
  });

  it('reports a mode Claude Code refuses', async () => {
    process.env.FAKE_NO_AUTO = '1';
    try {
      const d = driver(join(root, 'noauto'));
      await d.init();
      const id = await d.start({ cwd: root, prompt: 'hi' });
      await until(d, id, (l) => l.phase === 'idle');
      await expect(d.configure(id, { permissionMode: 'auto' })).rejects.toThrow(/not available/);
      expect(d.live(id)?.settings.permissionMode).toBeUndefined();
    } finally {
      delete process.env.FAKE_NO_AUTO;
    }
  });

  it('allows for this session or always, as Claude Code suggests', async () => {
    const stateDir = join(root, 'always');
    const d = driver(stateDir);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'needs permission' });
    let live = await until(d, id, (l) => l.pending.length === 1);
    expect(live.pending[0]).toMatchObject({ always: 'Bash(touch:*) in this project', session: 'Bash(touch:*) in this session' });
    await d.answer(id, live.pending[0].requestId, { behavior: 'allow', remember: 'session' });
    await until(d, id, (l) => l.phase === 'idle' && l.pending.length === 0);

    await d.send(id, 'permission again');
    live = await until(d, id, (l) => l.pending.length === 1);
    await d.answer(id, live.pending[0].requestId, { behavior: 'allow', remember: 'always' });
    await until(d, id, (l) => l.phase === 'idle' && l.pending.length === 0);
    const answers = logOf(stateDir, id).filter((l) => l.dir === 'in' && l.msg.type === 'control_response' && l.by !== 'runner').map((l) => l.msg.response.response);
    const rule = { type: 'addRules', rules: [{ toolName: 'Bash', ruleContent: 'touch:*' }], behavior: 'allow' };
    expect(answers[0].updatedPermissions).toEqual([{ ...rule, destination: 'session' }]);
    // Always: exactly Claude Code's proposal, which Claude Code writes to the project's local settings itself.
    expect(answers[1].updatedPermissions).toEqual([{ ...rule, destination: 'localSettings' }]);
  });

  it('approves a plan into the chosen mode, or keeps planning', async () => {
    const stateDir = join(root, 'plan');
    const d = driver(stateDir);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'make a plan', settings: { permissionMode: 'plan' } });
    let live = await until(d, id, (l) => l.pending.length === 1);
    expect(live.pending[0]).toMatchObject({ kind: 'plan', plan: expect.stringContaining('Fake plan') });
    await d.answer(id, live.pending[0].requestId, { behavior: 'deny', message: 'Smaller steps' });
    await until(d, id, (l) => l.phase === 'idle');

    await d.send(id, 'plan again');
    live = await until(d, id, (l) => l.pending.length === 1);
    await d.answer(id, live.pending[0].requestId, { behavior: 'allow', mode: 'acceptEdits' });
    live = await until(d, id, (l) => l.phase === 'idle' && l.permissionMode === 'acceptEdits');
    // The mode Claude Code switched to is what a restart uses.
    expect(live.settings.permissionMode).toBe('acceptEdits');
    const answers = logOf(stateDir, id).filter((l) => l.dir === 'in' && l.msg.type === 'control_response' && l.by !== 'runner').map((l) => l.msg.response.response);
    expect(answers[0]).toMatchObject({ behavior: 'deny', message: 'Smaller steps' });
    expect(answers[1].updatedPermissions).toEqual([{ type: 'setMode', mode: 'acceptEdits', destination: 'session' }]);
  });

  it('starts in a new worktree and resumes there', async () => {
    const stateDir = join(root, 'worktree');
    const d = driver(stateDir);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi', worktree: true });
    await until(d, id, (l) => l.phase === 'idle');
    const tree = join(root, '.claude', 'worktrees', `fake-${id.slice(0, 6)}`);
    expect(d.meta(id)?.cwd).toBe(tree);
    expect(JSON.parse(readFileSync(join(stateDir, 'sessions', id, 'meta.json'), 'utf8')).cwd).toBe(tree);
    await d.stop(id);
    await until(d, id, (l) => l.phase === 'exited');
    await d.send(id, 'again');
    await until(d, id, (l) => l.phase === 'idle');
    const launch = JSON.parse(readFileSync(join(stateDir, 'sessions', id, 'launch.json'), 'utf8'));
    expect(launch).toMatchObject({ cwd: tree });
    expect(launch.options).toMatchObject({ resume: id });
    expect(launch.options.worktree).toBeUndefined();
  });
});

describe('launch contract', () => {
  it('starts the installed claude through the Agent SDK: two-way stream-json, stdio prompts, never --bare, scrubbed', async () => {
    const state = join(root, 'contract');
    const record = join(root, 'contract-record.jsonl');
    const planted = { ANTHROPIC_API_KEY: 'sk-fake', CLAUDE_CODE_OAUTH_TOKEN: 'o', OTEL_EXPORTER_OTLP_ENDPOINT: 'e', CLAUDECODE: '1', FAKE_RECORD: record };
    Object.assign(process.env, planted);
    try {
      const d = new Driver({ stateDir: state, claudeBin: FAKE, guarded: [state] });
      drivers.push(d);
      await d.init();
      const id = await d.start({ cwd: root, prompt: 'hi' });
      await until(d, id, (l) => l.phase === 'idle' && !l.partial);
      const [start] = readFileSync(record, 'utf8').trim().split('\n').map((l) => JSON.parse(l));
      // The executable Superspace names, never the SDK's own bundled claude.
      expect(start.bin).toBe(FAKE);
      const { args, env, init } = start;
      for (const arg of ['--input-format', '--output-format', '--verbose', '--permission-prompt-tool=stdio', '--permission-mode=default', '--include-partial-messages', '--replay-user-messages', `--session-id=${id}`, '--settings'])
        expect(args).toContain(arg);
      expect(args[args.indexOf('--input-format') + 1]).toBe('stream-json');
      expect(args[args.indexOf('--output-format') + 1]).toBe('stream-json');
      expect(JSON.parse(args[args.indexOf('--settings') + 1]).permissions.deny).toContain(`Read(/${state}/**)`);
      // No --bare, approvals never off, and Claude Code's own settings and system prompt.
      expect(args.filter((a: string) => /^--(bare|allow-dangerously-skip-permissions|dangerously-skip-permissions|setting-sources)\b/.test(a))).toEqual([]);
      expect(args.some((a: string) => a.includes('bypassPermissions'))).toBe(false);
      expect(init.systemPrompt).toBeUndefined();
      // Nothing that could move it off the plan login or send data elsewhere; only the SDK's own markers.
      expect(env.filter((k: string) => /^(ANTHROPIC_|OTEL_|CLAUDECODE$)/.test(k))).toEqual([]);
      expect(env.filter((k: string) => k.startsWith('CLAUDE_') && !/^(CLAUDE_CODE_ENTRYPOINT|CLAUDE_AGENT_SDK_VERSION|CLAUDE_CODE_SDK_[A-Z_]+)$/.test(k))).toEqual([]);
    } finally {
      for (const k of Object.keys(planted)) delete process.env[k];
    }
  });

  it('launches with the chosen mode, model, effort and worktree, and never a mode with approvals off', () => {
    expect(launchOptions('s1', { kind: 'new' })).toEqual({ permissionMode: 'default', sessionId: 's1' });
    expect(launchOptions('s1', { kind: 'new' }, { permissionMode: 'auto', model: 'opus', effort: 'xhigh' }, true)).toEqual({ permissionMode: 'auto', model: 'opus', effort: 'xhigh', sessionId: 's1', worktree: true });
    expect(launchOptions('s1', { kind: 'new' }, { model: 'default' }).model).toBeUndefined();
    expect(launchOptions('s1', { kind: 'resume' }, {}, true)).toEqual({ permissionMode: 'default', resume: 's1' });
    expect(launchOptions('new', { kind: 'fork', from: '/p/old.jsonl' })).toEqual({ permissionMode: 'default', resume: '/p/old.jsonl', forkSession: true, sessionId: 'new' });

    const can = async () => ({ behavior: 'deny' as const, message: '' });
    const spawn = () => undefined as never;
    const launch = { bin: '/usr/local/bin/claude', cwd: '/w', options: launchOptions('s1', { kind: 'new' }, {}, true) };
    const o = sdkOptions(launch, { PATH: '/bin' }, can, spawn);
    expect(o).toMatchObject({ pathToClaudeCodeExecutable: '/usr/local/bin/claude', cwd: '/w', env: { PATH: '/bin' }, permissionMode: 'default', includePartialMessages: true, systemPrompt: { type: 'preset', preset: 'claude_code' }, extraArgs: { 'replay-user-messages': null, worktree: null }, canUseTool: can, spawnClaudeCodeProcess: spawn });
    expect(o.allowDangerouslySkipPermissions).toBeUndefined();
    expect(o.settingSources).toBeUndefined();
    for (const mode of ['bypassPermissions', 'dontAsk']) expect(() => sdkOptions({ ...launch, options: { permissionMode: mode } }, {}, can, spawn)).toThrow(/never starts/);
    // Never the SDK's own bundled claude.
    expect(() => sdkOptions({ ...launch, bin: '' }, {}, can, spawn)).toThrow(/No claude/);
  });

  it('keeps every session out of Superspace’s own folders (its key and code)', async () => {
    // With nothing to guard, it still keeps the session out of Claude Code's own cross-session messaging.
    expect(JSON.parse(guardSettings([]))).toEqual({ permissions: { deny: ['SendMessage', 'ListAgents'] }, crossSessionInbound: 'refuse' });
    const guard = guardSettings(['/Users/o/Library/Application Support/Superspace'], ['/Users/o/Library/LaunchAgents/dev.superspace.host.plist'])!;
    expect(JSON.parse(guard)).toEqual({
      permissions: {
        // The folder itself too, so it can't be moved or copied away whole.
        deny: [
          'Read(//Users/o/Library/Application Support/Superspace)',
          'Read(//Users/o/Library/Application Support/Superspace/**)',
          'Edit(//Users/o/Library/Application Support/Superspace)',
          'Edit(//Users/o/Library/Application Support/Superspace/**)',
          'Edit(//Users/o/Library/LaunchAgents/dev.superspace.host.plist)',
          // Never Claude Code's own messaging, which reaches every Claude Code session on this Mac (the Claude app's too).
          'SendMessage',
          'ListAgents',
        ],
      },
      crossSessionInbound: 'refuse',
    });
    expect(launchOptions('s1', { kind: 'new' }, {}, false, guard).settings).toBe(guard);
    // Every launch carries it, resumes and copies included.
    const state = join(root, 'guarded');
    const d = new Driver({ stateDir: state, claudeBin: FAKE, guarded: [state] });
    drivers.push(d);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi' });
    await until(d, id, (l) => l.phase === 'idle');
    const launch = JSON.parse(readFileSync(join(state, 'sessions', id, 'launch.json'), 'utf8'));
    expect(JSON.parse(launch.options.settings).permissions.deny).toContain(`Read(/${state}/**)`);
  });

  it('takes commands on a runner’s socket only with the key kept in the session’s folder', async () => {
    const state = join(root, 'runnerkey');
    const d = new Driver({ stateDir: state, claudeBin: FAKE });
    drivers.push(d);
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi' });
    await until(d, id, (l) => l.phase === 'idle');
    const info = JSON.parse(readFileSync(join(state, 'sessions', id, 'runner.json'), 'utf8'));
    expect(info.key).toMatch(/^[0-9a-f]{64}$/);
    expect(statSync(join(state, 'sessions', id, 'runner.json')).mode & 0o777).toBe(0o600);
    // Anything that finds the socket (it may be in /tmp) but lacks the key is ignored.
    const say = (cmd: object) =>
      new Promise<void>((resolve) => {
        const sock = connect(info.socket, () => sock.end(JSON.stringify(cmd) + '\n'));
        sock.on('close', () => resolve());
      });
    const user = { type: 'user', message: { role: 'user', content: 'injected' } };
    await say({ op: 'send', msg: user });
    await say({ op: 'send', msg: user, key: 'f'.repeat(64) });
    await say({ op: 'stop' });
    await new Promise((r) => setTimeout(r, 300));
    expect(d.live(id)?.phase).toBe('idle');
    expect(JSON.stringify(logOf(state, id))).not.toContain('injected');
    // The host, with the key, still drives it.
    await d.send(id, 'from the host');
    await until(d, id, (l) => l.phase === 'idle' && !l.partial);
    expect(JSON.stringify(logOf(state, id))).toContain('from the host');
  });

  it('scrubs credentials and provider switches from the child environment', () => {
    const env = childEnv({
      PATH: '/bin',
      HOME: '/h',
      AWS_PROFILE: 'p',
      CLAUDE_CONFIG_DIR: '/c',
      ANTHROPIC_API_KEY: 'k',
      ANTHROPIC_AUTH_TOKEN: 't',
      ANTHROPIC_BASE_URL: 'u',
      CLAUDE_CODE_OAUTH_TOKEN: 'o',
      CLAUDE_CODE_USE_BEDROCK: '1',
      CLAUDE_CODE_SIMPLE: '1',
      // A host started from inside a Claude Code session inherits that session's wiring.
      CLAUDECODE: '1',
      CLAUDE_PID: '1',
      CLAUDE_CODE_MESSAGING_SOCKET: '/tmp/s.sock',
      CLAUDE_CODE_MESSAGING_TOKEN: 'secret',
      CLAUDE_CODE_SESSION_ID: 'parent',
      CLAUDE_AGENT_SDK_VERSION: '1',
      OTEL_EXPORTER_OTLP_ENDPOINT: 'e',
      NODE_OPTIONS: '--x',
    });
    expect(env).toEqual({ PATH: '/bin', HOME: '/h', AWS_PROFILE: 'p', CLAUDE_CONFIG_DIR: '/c' });
  });
});

describe('always-allow suggestions', () => {
  it('describes rules and modes in words', () => {
    expect(describeSuggestions([{ type: 'addRules', rules: [{ toolName: 'Bash', ruleContent: 'npm test:*' }, { toolName: 'WebFetch' }], behavior: 'allow', destination: 'localSettings' }])).toBe(
      'Bash(npm test:*), WebFetch in this project',
    );
    expect(describeSuggestions([{ type: 'setMode', mode: 'acceptEdits', destination: 'session' }])).toBe('file edits in this session');
    expect(describeSuggestions([{ type: 'removeRules' }])).toBeUndefined();
  });

  it('never applies a suggestion it can’t describe', () => {
    const rule = { type: 'addRules', rules: [{ toolName: 'Bash', ruleContent: 'ls:*' }], behavior: 'allow', destination: 'localSettings' };
    const mixed = [
      rule,
      { type: 'removeRules', rules: [{ toolName: 'Bash' }], behavior: 'deny', destination: 'localSettings' },
      { type: 'setMode', mode: 'bypassPermissions', destination: 'session' },
      { type: 'addRules', rules: [{ toolName: 'Bash' }], behavior: 'deny', destination: 'session' },
    ];
    expect(safeSuggestions(mixed)).toEqual([rule]);
    expect(describeSuggestions(mixed)).toBe('Bash(ls:*) in this project');
    expect(describeSuggestions(undefined)).toBeUndefined();
  });
});

describe('stream state: nothing lost silently', () => {
  const user = (t: number, uuid: string, text: string) => ({ t, dir: 'in' as const, msg: { type: 'user', uuid, message: { role: 'user', content: text } } });
  const echo = (t: number, uuid: string) => ({ t, dir: 'out' as const, msg: { type: 'user', isReplay: true, uuid, message: { role: 'user', content: '' } } });

  it('counts a message read once it, or a later one, is echoed', () => {
    const s = initialState();
    reduce(s, user(1, 'a', 'one'));
    reduce(s, user(2, 'b', 'two'));
    reduce(s, user(3, 'c', 'three'));
    reduce(s, user(3.5, 'd', '/context')); // Run by Claude Code itself, never echoed.
    reduce(s, user(3.6, 'e', '/Users/x/app is broken')); // A path, not a command: tracked.
    reduce(s, echo(4, 'b')); // Echoes come in order: "one" was read too.
    reduce(s, { t: 5, dir: 'exit', code: 1, signal: null, requested: false });
    expect(s.lost?.map((l) => l.text)).toEqual(['three', '/Users/x/app is broken']);
  });

  it('adds to the not-read list across crashes, and a resend takes a message off', () => {
    const s = initialState();
    reduce(s, user(1, 'a', 'A'));
    reduce(s, user(2, 'b', 'B'));
    reduce(s, { t: 3, dir: 'exit', code: 1, signal: null, requested: false });
    reduce(s, user(4, 'a2', 'A')); // Sent again.
    reduce(s, { t: 5, dir: 'exit', code: 1, signal: null, requested: false });
    expect(s.lost?.map((l) => l.text)).toEqual(['B', 'A']);
    reduce(s, { t: 6, dir: 'out', msg: { type: 'result', subtype: 'success' } });
    expect(s.lost?.length).toBe(2); // Kept until sent again or dismissed.
  });

  it('calls an exit unexpected only when a current runner says it wasn’t asked to stop', () => {
    const old = initialState();
    reduce(old, { t: 1, dir: 'exit', code: null, signal: 'SIGTERM' }); // An older runner's End session.
    expect(old.error).toBeUndefined();
    const asked = initialState();
    reduce(asked, { t: 1, dir: 'exit', code: null, signal: 'SIGTERM', requested: true });
    expect(asked.error).toBeUndefined();
    const crash = initialState();
    reduce(crash, { t: 1, dir: 'exit', code: null, signal: 'SIGKILL', requested: false, stderr: ['boom'] });
    expect(crash.error).toBe('Claude stopped unexpectedly (signal SIGKILL): boom');
  });

  it('treats a stopped turn as no failure, and a failed one as needing Oskar', () => {
    const s = initialState();
    reduce(s, { t: 1, dir: 'in', msg: { type: 'control_request', request_id: 'i', request: { subtype: 'interrupt' } } });
    reduce(s, { t: 2, dir: 'out', msg: { type: 'result', subtype: 'error_during_execution', is_error: true } });
    expect(s.error).toBeUndefined();
    reduce(s, { t: 3, dir: 'out', msg: { type: 'result', subtype: 'success', is_error: true, result: 'API Error: 529 overloaded' } });
    expect(s.error).toBe('The turn failed: API Error: 529 overloaded');
  });
});

describe('stream state', () => {
  it('offers only "for this session" when every suggestion is session-only', () => {
    const s = initialState();
    const request = { subtype: 'can_use_tool', tool_name: 'Edit', input: {}, permission_suggestions: [{ type: 'setMode', mode: 'acceptEdits', destination: 'session' }] };
    reduce(s, { t: 1, dir: 'out', msg: { type: 'control_request', request_id: 'r1', request } });
    expect(s.pending[0]).toMatchObject({ session: 'file edits in this session' });
    expect(s.pending[0].always).toBeUndefined();
  });

  const t = 1;
  const ask = (id: string) => ({ t, dir: 'out' as const, msg: { type: 'control_request', request_id: id, request: { subtype: 'can_use_tool', tool_name: 'Bash', input: { command: 'ls' } } } });

  it('shows a re-delivered request once and drops cancelled ones', () => {
    const s = initialState();
    reduce(s, { t, dir: 'in', msg: { type: 'user' } });
    reduce(s, ask('r1'));
    reduce(s, ask('r1'));
    expect(s.pending).toHaveLength(1);
    reduce(s, { t, dir: 'out', msg: { type: 'control_cancel_request', request_id: 'r1' } });
    expect(s.pending).toHaveLength(0);
  });

  it('keeps answered requests answered and makes requests from an ended turn stale', () => {
    const s = initialState();
    reduce(s, { t, dir: 'in', msg: { type: 'user' } });
    reduce(s, ask('r3'));
    reduce(s, { t, dir: 'in', msg: { type: 'control_response', response: { request_id: 'r3' } } });
    reduce(s, ask('r3')); // re-delivered after it was answered
    expect(s.pending).toHaveLength(0);
    reduce(s, ask('r4'));
    reduce(s, { t, dir: 'out', msg: { type: 'result' } });
    // Still shown (it needs an answer), but only as a denial.
    expect(s.pending).toMatchObject([{ requestId: 'r4', ended: true }]);
    expect(s.stale.has('r4')).toBe(true);
    reduce(s, { t, dir: 'in', msg: { type: 'control_response', response: { request_id: 'r4' } } });
    expect(s.pending).toHaveLength(0);
  });

  it('counts a queued turn as working after the previous turn’s result', () => {
    const s = initialState();
    reduce(s, { t, dir: 'in', msg: { type: 'user' } });
    reduce(s, { t, dir: 'in', msg: { type: 'user' } });
    reduce(s, { t, dir: 'out', msg: { type: 'result' } });
    expect(s.phase).toBe('idle');
    reduce(s, { t, dir: 'out', msg: { type: 'user', isReplay: true } });
    expect(s.phase).toBe('working');
  });

  it('clears pending prompts when the process exits', () => {
    const s = initialState();
    reduce(s, ask('r2'));
    reduce(s, { t, dir: 'exit', code: 0, signal: null });
    expect(s).toMatchObject({ phase: 'exited', pending: [] });
  });

  it('accumulates the streamed block and clears it when the message lands', () => {
    const s = initialState();
    reduce(s, { t, dir: 'in', msg: { type: 'user' } });
    reduce(s, { t, dir: 'out', msg: { type: 'stream_event', event: { type: 'content_block_start', content_block: { type: 'text' } } } });
    for (const w of ['Hel', 'lo']) reduce(s, { t, dir: 'out', msg: { type: 'stream_event', event: { type: 'content_block_delta', delta: { type: 'text_delta', text: w } } } });
    expect(s.partial).toEqual({ text: 'Hello', thinking: false });
    reduce(s, { t, dir: 'out', msg: { type: 'assistant', message: {} } });
    expect(s.partial).toBeUndefined();
  });
});
