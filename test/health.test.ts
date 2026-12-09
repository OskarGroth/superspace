// What the host writes to its log and reports at /api/health: enough to trace a problem
// afterwards, never anything from a session.

import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from 'vitest';
import { spawn, type ChildProcess } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { errorCode, oplog, oplogThrottled } from '../server/oplog.ts';
import { Driver } from '../server/driver.ts';
import { claudeVersion, loginProblem } from '../server/health.ts';
import type { LiveState } from '../shared/types.ts';

const ROOT = fileURLToPath(new URL('..', import.meta.url));
const FAKE = join(ROOT, 'tools', 'fake-claude.ts');
let root: string;
let logged: string[] = [];

beforeAll(() => {
  root = realpathSync(mkdtempSync(join(tmpdir(), 'ss-health-')));
  process.env.SUPERSPACE_CLAUDE_DIR = join(root, 'claude');
});
afterEach(() => {
  vi.restoreAllMocks();
  logged = [];
});
afterAll(() => rmSync(root, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 }));

const capture = () => vi.spyOn(console, 'log').mockImplementation((line: string) => void logged.push(line));

async function until(d: Driver, id: string, check: (l: LiveState) => boolean): Promise<void> {
  for (let i = 0; i < 200; i++) {
    const live = d.live(id);
    if (live && check(live)) return;
    await new Promise((r) => setTimeout(r, 40));
  }
  throw new Error('timed out');
}

describe('the host log', () => {
  it('writes one line per event, with short values and nothing undefined', () => {
    capture();
    oplog('remote-refused', { status: 403, reason: 'x'.repeat(500), peer: undefined, asked: false });
    expect(logged).toEqual([`remote-refused status=403 reason="${'x'.repeat(200)}" asked=false`]);
  });

  it('notes a session needing Oskar and its ending once each, without what was said, and not the past again at a restart', async () => {
    capture();
    const state = join(root, 'driver');
    const d = new Driver({ stateDir: state, claudeBin: FAKE });
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'secret words, then hit the limit' });
    await until(d, id, (l) => l.phase === 'idle' && !!l.limit);
    await d.stop(id);
    await until(d, id, (l) => l.phase === 'exited');
    await new Promise((r) => setTimeout(r, 200));
    d.close();
    const mine = logged.filter((l) => l.includes(id));
    expect(mine).toEqual([`session-needs-you session="${id}" reason="usage limit" resetsAt=1893456000`, `session-exited session="${id}" code=0 signal=null asked=true`]);
    expect(logged.join('\n')).not.toContain('secret words');
    // A restart replays the session's log: that's not news.
    logged = [];
    const again = new Driver({ stateDir: state, claudeBin: FAKE });
    await again.init();
    await new Promise((r) => setTimeout(r, 200));
    again.close();
    expect(logged.filter((l) => l.includes(id))).toEqual([]);
  });

  it('names an error by its code, never its message, and writes a repeated refusal once a minute with a count', () => {
    capture();
    expect(errorCode(Object.assign(new Error('Unexpected token in {"secret":"words"}'), { code: 'ENOENT' }))).toBe('ENOENT');
    expect(errorCode(new SyntaxError('Unexpected token in {"secret":"words"}'))).toBe('SyntaxError');
    const clock = vi.spyOn(Date, 'now');
    let now = 5_000_000;
    clock.mockImplementation(() => now);
    for (let i = 0; i < 5; i++) oplogThrottled('remote-refused', 'tagged|100.1.2.3', { status: 403, peer: '100.1.2.3' });
    now += 61_000;
    oplogThrottled('remote-refused', 'tagged|100.1.2.3', { status: 403, peer: '100.1.2.3' });
    expect(logged).toEqual(['remote-refused status=403 peer="100.1.2.3"', 'remote-refused status=403 peer="100.1.2.3" repeats=4']);
  });

  it('notes a session found ended at a restart (a crash or reboot), once', async () => {
    capture();
    const state = join(root, 'lost');
    const d = new Driver({ stateDir: state, claudeBin: FAKE });
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi' });
    await until(d, id, (l) => l.phase === 'idle');
    d.close();
    // The runner dies without logging its exit, as in a reboot.
    const { pid } = JSON.parse(readFileSync(join(state, 'sessions', id, 'runner.json'), 'utf8'));
    process.kill(pid, 'SIGKILL');
    await new Promise((r) => setTimeout(r, 300));
    logged = [];
    const again = new Driver({ stateDir: state, claudeBin: FAKE });
    await again.init();
    await new Promise((r) => setTimeout(r, 300));
    again.close();
    expect(logged.filter((l) => l.includes(id))).toEqual([`session-exited session="${id}" signal="lost" foundAtStart=true`]);
    // And not again at the next restart: the ending is in its log now.
    logged = [];
    const third = new Driver({ stateDir: state, claudeBin: FAKE });
    await third.init();
    await new Promise((r) => setTimeout(r, 300));
    expect(third.live(id)?.phase).toBe('exited');
    third.close();
    expect(logged.filter((l) => l.includes(id))).toEqual([]);
  });

  it('notes a refused login, by profile and reason', async () => {
    capture();
    const d = new Driver({ stateDir: join(root, 'noauth'), claudeBin: FAKE, auth: async () => ({ ok: false, reason: 'Claude Code is not logged in' }) });
    await d.init();
    await expect(d.start({ cwd: root, prompt: 'hi' })).rejects.toThrow();
    d.close();
    expect(logged).toContain('login-refused profile="main" reason="Claude Code is not logged in"');
  });
});

describe('health problems', () => {
  it('say plainly which profile is logged out and how to fix it', () => {
    expect(loginProblem({ name: 'main', ready: false, reason: 'Claude Code is not logged in', login: 'claude auth login --claudeai' })).toBe(
      'Claude Code (the main profile) isn’t logged in, so it can’t start or resume sessions. On the Mac, run: claude auth login --claudeai',
    );
    expect(loginProblem({ name: 'work', ready: false, reason: 'Claude Code uses console, not the claude.ai subscription' })).toBe(
      'The Claude profile “work” can’t start sessions: Claude Code uses console, not the claude.ai subscription.',
    );
  });
});

describe('/api/health', () => {
  let host: ChildProcess;
  const PORT = 4800 + Math.floor(Math.random() * 150);
  afterAll(() => host?.kill());

  it('reports the claude version, logins, remote access, disk and sessions', async () => {
    expect(await claudeVersion(FAKE)).toBe('0.0.0-fake (Claude Code)');
    mkdirSync(join(root, 'claude', 'projects'), { recursive: true });
    host = spawn(process.execPath, [join(ROOT, 'server', 'main.ts')], {
      env: { ...process.env, PORT: String(PORT), SUPERSPACE_CLAUDE_DIR: join(root, 'claude'), SUPERSPACE_STATE_DIR: join(root, 'state'), SUPERSPACE_CLAUDE_BIN: FAKE, SUPERSPACE_SERVE_SOCKET: 'off' },
      stdio: 'ignore',
    });
    let health: any;
    for (let i = 0; i < 150 && !health?.claude?.version; i++) {
      await new Promise((r) => setTimeout(r, 100));
      health = await fetch(`http://127.0.0.1:${PORT}/api/health`).then((r) => r.json(), () => undefined);
    }
    expect(health).toMatchObject({
      ok: true,
      problems: [],
      ready: true,
      claude: { version: '0.0.0-fake (Claude Code)' },
      profiles: [{ name: 'main', loggedIn: true }],
      serve: 'off',
      sessions: { driven: 0, running: 0 },
    });
    expect(health.disk.freeBytes).toBeGreaterThan(0);
  }, 30_000);
});
