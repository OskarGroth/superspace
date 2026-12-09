// Room to grow without reworking: a session names the agent backend it runs (Claude Code
// today), and a conversation can carry entries from extensions the page shows only when it
// has a renderer for them.

import { afterAll, describe, expect, it } from 'vitest';
import { mkdtempSync, readFileSync, realpathSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { backendOf, claudeBackend } from '../server/backends.ts';
import { Driver } from '../server/driver.ts';
import { toRows } from '../web/src/rows.ts';
import { extensionRenderers } from '../web/src/extensions.ts';
import type { Entry } from '../shared/types.ts';

const FAKE = fileURLToPath(new URL('../tools/fake-claude.ts', import.meta.url));
const root = realpathSync(mkdtempSync(join(tmpdir(), 'ss-seams-')));
process.env.SUPERSPACE_CLAUDE_DIR = join(root, 'claude');
afterAll(() => rmSync(root, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 }));

describe('agent backends', () => {
  it('are Claude Code unless a session names another, and an unknown one is refused', () => {
    expect(backendOf(undefined)).toBe(claudeBackend);
    expect(backendOf('claude')).toBe(claudeBackend);
    expect(() => backendOf('mystery')).toThrow(/Unknown agent backend/);
  });

  it('leave requests nobody needs to see to the Agent SDK, which declines an elicitation', async () => {
    const state = join(root, 'elicit');
    const d = new Driver({ stateDir: state, claudeBin: FAKE });
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'elicit something' });
    for (let i = 0; i < 200 && !(d.live(id)?.phase === 'idle' && !d.live(id)?.partial); i++) await new Promise((r) => setTimeout(r, 40));
    expect(d.live(id)?.pending).toEqual([]);
    expect(readFileSync(join(root, 'claude', 'projects', root.replace(/[^A-Za-z0-9]/g, '-'), `${id}.jsonl`), 'utf8')).toContain('The elicitation was answered: decline.');
    await d.stop(id);
    d.close();
  });

  it('are recorded with each session and its launch, which still carries the deny rules', async () => {
    const state = join(root, 'state');
    const d = new Driver({ stateDir: state, claudeBin: FAKE, guarded: [state] });
    await d.init();
    const id = await d.start({ cwd: root, prompt: 'hi' });
    for (let i = 0; i < 200 && d.live(id)?.phase !== 'idle'; i++) await new Promise((r) => setTimeout(r, 40));
    expect(d.live(id)?.phase).toBe('idle');
    expect(d.meta(id)?.backend).toBe('claude');
    const launch = JSON.parse(readFileSync(join(state, 'sessions', id, 'launch.json'), 'utf8'));
    expect(launch.backend).toBe('claude');
    // Through the backend, the session still may not read Superspace's own folders.
    expect(JSON.parse(launch.options.settings).permissions.deny).toContain(`Read(/${state}/**)`);
    await d.stop(id);
    d.close();
  });
});

describe('a backend this version doesn’t know', () => {
  it('is never started by the runner, and its session ends instead of hanging', async () => {
    const { mkdirSync, writeFileSync } = await import('node:fs');
    const { spawnSync } = await import('node:child_process');
    const dir = join(root, 'unknown-backend');
    mkdirSync(dir, { recursive: true });
    // An agent that would leave a mark if it ever ran.
    writeFileSync(join(dir, 'agent'), `#!/bin/sh\ntouch ${join(dir, 'ran')}\n`, { mode: 0o755 });
    writeFileSync(join(dir, 'launch.json'), JSON.stringify({ bin: join(dir, 'agent'), options: { permissionMode: 'default' }, cwd: root, backend: 'mystery' }));
    const runner = fileURLToPath(new URL('../server/runner.ts', import.meta.url));
    const r = spawnSync(process.execPath, [runner, dir], { timeout: 15_000 });
    expect(r.status).toBe(1);
    const { existsSync } = await import('node:fs');
    expect(existsSync(join(dir, 'ran'))).toBe(false);
    expect(readFileSync(join(dir, 'stream.jsonl'), 'utf8')).toContain('"signal":"spawn-error"');
  });
});

describe('extension entries', () => {
  const entries: Entry[] = [
    { id: 'u', kind: 'user', text: 'Show me', images: 0 },
    { id: 'x', kind: 'extension', extension: 'chart', data: { points: [1, 2, 3] } },
    { id: 'a', kind: 'assistant', text: 'Here it is' },
  ];
  const ids = (r: ReturnType<typeof toRows>) => r.rows.flatMap((row) => (row.kind === 'entry' ? [row.entry.id] : row.kind === 'fold' ? row.entries.map((e) => e.id) : []));

  it('are left out without a renderer, and shown with one', () => {
    expect(ids(toRows(entries, false))).toEqual(['u', 'a']);
    extensionRenderers.set('chart', () => null as any);
    try {
      expect(ids(toRows(entries, false))).toEqual(['u', 'x', 'a']);
    } finally {
      extensionRenderers.delete('chart');
    }
  });
});
