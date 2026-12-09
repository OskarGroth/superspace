// Development hosts must never touch Oskar's real sessions: only the service uses the real
// state folder by default, and a folder takes one host at a time.

import { afterAll, describe, expect, it } from 'vitest';
import { spawn } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { DatabaseSync } from 'node:sqlite';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { lockStateDir, REAL_STATE_DIR, stateDirFor } from '../server/stateDir.ts';

const dir = mkdtempSync(join(tmpdir(), 'ss-state-'));
afterAll(() => rmSync(dir, { recursive: true, force: true }));

describe('state folder', () => {
  it('is the real one only for the service, unless named', () => {
    expect(stateDirFor({ SUPERSPACE_SERVICE: '1' }, 4317)).toBe(REAL_STATE_DIR);
    expect(stateDirFor({}, 4317)).not.toBe(REAL_STATE_DIR);
    expect(stateDirFor({}, 4318)).toMatch(/Superspace Dev\/port-4318$/);
    expect(stateDirFor({ SUPERSPACE_STATE_DIR: '/x' }, 4318)).toBe('/x');
  });

  it('takes over a lock whose host is gone, or whose pid is now something else', () => {
    const release = lockStateDir(dir);
    expect(readFileSync(join(dir, 'host.lock'), 'utf8')).toBe(String(process.pid));
    release();
    expect(existsSync(join(dir, 'host.lock'))).toBe(false);
    // A dead pid.
    writeFileSync(join(dir, 'host.lock'), String(2 ** 22 + 4321));
    lockStateDir(dir)();
    // A live process that isn't a host (its pid reused after a crash).
    writeFileSync(join(dir, 'host.lock'), String(process.ppid));
    lockStateDir(dir)();
    expect(readdirSync(dir).filter((f) => f.startsWith('host.lock'))).toEqual([]);
  });

  it('refuses to start a second host on the same folder', async () => {
    const main = fileURLToPath(new URL('../server/main.ts', import.meta.url));
    const state = join(dir, 'shared');
    const start = (port: number) =>
      spawn(process.execPath, [main], { env: { ...process.env, SUPERSPACE_STATE_DIR: state, SUPERSPACE_CLAUDE_DIR: join(dir, 'claude'), PORT: String(port), SUPERSPACE_SERVE_SOCKET: 'off' }, stdio: ['ignore', 'ignore', 'pipe'] });
    const first = start(4400 + Math.floor(Math.random() * 200));
    for (let i = 0; i < 100 && !existsSync(join(state, 'host.lock')); i++) await new Promise((r) => setTimeout(r, 50));
    const second = start(4600 + Math.floor(Math.random() * 200));
    let err = '';
    second.stderr!.on('data', (d) => (err += d));
    const code = await new Promise((r) => second.on('exit', r));
    const exited = new Promise((r) => first.on('exit', (c) => r(c)));
    first.kill('SIGTERM');
    const firstCode = await exited;
    expect(code).toBe(1);
    expect(err).toMatch(/already uses/);
    expect(existsSync(join(state, 'host.lock'))).toBe(false); // Released on SIGTERM…
    expect(firstCode).toBe(143); // …and still an exit by signal, so launchd restarts the service.
  }, 20_000);
});

describe('a database update that fails', () => {
  it('stops the host cleanly and says why, and a good start clears it', async () => {
    const main = fileURLToPath(new URL('../server/main.ts', import.meta.url));
    const state = join(dir, 'migration');
    mkdirSync(state, { recursive: true });
    // A database whose first step can't run (its table is already there): a stand-in for a broken update.
    const db = new DatabaseSync(join(state, 'superspace.db'));
    db.exec('CREATE TABLE archived (x)');
    db.close();
    const run = () => {
      const host = spawn(process.execPath, [main], { env: { ...process.env, SUPERSPACE_STATE_DIR: state, SUPERSPACE_CLAUDE_DIR: join(dir, 'claude'), PORT: String(4800 + Math.floor(Math.random() * 100)), SUPERSPACE_SERVE_SOCKET: 'off' }, stdio: ['ignore', 'ignore', 'pipe'] });
      let err = '';
      host.stderr!.on('data', (d) => (err += d));
      return { host, err: () => err };
    };
    const first = run();
    const code = await new Promise((r) => first.host.on('exit', r));
    expect(code).toBe(0); // Not restarted by launchd into the same failure.
    expect(first.err()).toMatch(/could not be updated \(step 1\).*stays stopped/);
    expect(JSON.parse(readFileSync(join(state, 'stopped.json'), 'utf8')).reason).toMatch(/step 1/);
    // Fixed (here: the stray table removed), the next start clears it.
    const fix = new DatabaseSync(join(state, 'superspace.db'));
    fix.exec('DROP TABLE archived');
    fix.close();
    const second = run();
    for (let i = 0; i < 100 && existsSync(join(state, 'stopped.json')); i++) await new Promise((r) => setTimeout(r, 50));
    second.host.kill('SIGTERM');
    await new Promise((r) => second.host.on('exit', r));
    expect(existsSync(join(state, 'stopped.json'))).toBe(false);
  }, 20_000);
});
