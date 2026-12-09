import { afterAll, describe, expect, it } from 'vitest';
import { existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { logTo, rotate } from '../server/log.ts';
import { installSecret } from '../server/secret.ts';

const dir = mkdtempSync(join(tmpdir(), 'ss-log-'));
afterAll(() => rmSync(dir, { recursive: true, force: true }));

describe('host log rotation', () => {
  it('keeps a few previous logs and drops the oldest', () => {
    const file = join(dir, 'host.log');
    for (let i = 1; i <= 5; i++) {
      writeFileSync(file, `run ${i}`.padEnd(20, '.'));
      rotate(file, 10, 3);
    }
    expect(existsSync(file)).toBe(false);
    expect(['.1', '.2', '.3'].map((s) => readFileSync(file + s, 'utf8').slice(0, 5))).toEqual(['run 5', 'run 4', 'run 3']);
    expect(existsSync(file + '.4')).toBe(false);
    writeFileSync(file, 'small');
    rotate(file, 10, 3);
    expect(readFileSync(file, 'utf8')).toBe('small');
  });
});

describe('host log', () => {
  it('writes timestamped lines and starts afresh past the limit', () => {
    const file = join(dir, 'console.log');
    const saved = { log: console.log, error: console.error, warn: console.warn, info: console.info, debug: console.debug, trace: console.trace };
    try {
      logTo(file, 200);
      console.log('hello', { a: 1 });
      expect(readFileSync(file, 'utf8')).toMatch(/^\S+Z info hello \{ a: 1 \}\n$/);
      for (let i = 0; i < 10; i++) console.error('x'.repeat(40));
    } finally {
      Object.assign(console, saved);
    }
    expect(readFileSync(file, 'utf8').length).toBeLessThanOrEqual(200);
    expect(existsSync(file + '.1')).toBe(true);
  });
});

describe('install key', () => {
  it('is made once, kept owner-only, and replaced if damaged', () => {
    const state = join(dir, 'state');
    const key = installSecret(state);
    expect(key).toMatch(/^[0-9a-f]{64}$/);
    expect(installSecret(state)).toBe(key);
    expect(statSync(join(state, 'secret')).mode & 0o777).toBe(0o600);
    writeFileSync(join(state, 'secret'), 'garbage');
    const fresh = installSecret(state);
    expect(fresh).not.toBe(key);
    expect(fresh).toMatch(/^[0-9a-f]{64}$/);
  });
});
