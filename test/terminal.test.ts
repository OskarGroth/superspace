import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import type { TerminalChunk } from '../shared/types.ts';
import { DriveError } from '../server/driver.ts';
import { MAX_INPUT_BYTES, scrubTerminalEnv, TerminalManager } from '../server/terminal.ts';

function waitForOutput(
  mgr: TerminalManager,
  id: string,
  predicate: (fullText: string) => boolean,
  timeoutMs = 2500,
): Promise<string> {
  return new Promise((resolve, reject) => {
    const readAll = () =>
      (mgr.readSince(id, 0)?.chunks ?? []).map((c) => c.data).join('');

    const existing = readAll();
    if (predicate(existing)) return resolve(existing);

    const onOutput = (termId: string) => {
      if (termId !== id) return;
      const text = readAll();
      if (predicate(text)) {
        cleanup();
        resolve(text);
      }
    };

    const onExit = (termId: string) => {
      if (termId !== id) return;
      const text = readAll();
      cleanup();
      if (predicate(text)) resolve(text);
      else reject(new Error(`Terminal ${id} exited before expected output appeared.\nCaptured:\n${text}`));
    };

    const timer = setTimeout(() => {
      cleanup();
      reject(new Error(`Timed out waiting for terminal ${id} output.\nCaptured:\n${readAll()}`));
    }, timeoutMs);

    const cleanup = () => {
      clearTimeout(timer);
      mgr.off('output', onOutput);
      mgr.off('exit', onExit);
    };

    mgr.on('output', onOutput);
    mgr.on('exit', onExit);
  });
}

function waitForExit(
  mgr: TerminalManager,
  id: string,
  timeoutMs = 5000,
): Promise<{ code: number | null; signal: string | null }> {
  return new Promise((resolve, reject) => {
    const cur = mgr.get(id);
    if (cur && !cur.running) {
      return resolve({ code: cur.exitCode ?? null, signal: cur.exitSignal ?? null });
    }

    const onExit = (termId: string, ev: { code: number | null; signal: string | null }) => {
      if (termId !== id) return;
      clearTimeout(timer);
      mgr.off('exit', onExit);
      resolve(ev);
    };

    const timer = setTimeout(() => {
      mgr.off('exit', onExit);
      reject(new Error(`Timed out waiting for terminal ${id} to exit`));
    }, timeoutMs);

    mgr.on('exit', onExit);
  });
}

function isPidAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

async function waitForPidDead(pid: number, timeoutMs = 3000): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (!isPidAlive(pid)) return true;
    await new Promise((r) => setTimeout(r, 40));
  }
  return !isPidAlive(pid);
}

describe('scrubTerminalEnv', () => {
  it('strips provider keys/overrides and sets TERM, COLORTERM, and SUPERSPACE_SESSION_ID', () => {
    const scrubbed = scrubTerminalEnv(
      {
        PATH: '/usr/bin:/bin',
        HOME: '/tmp/home',
        ANTHROPIC_API_KEY: 'sk-ant-secret',
        ANTHROPIC_AUTH_TOKEN: 'tok-ant',
        ANTHROPIC_BASE_URL: 'https://evil.example',
        OPENAI_API_KEY: 'sk-openai-secret',
        OPENAI_BASE_URL: 'https://openai.override',
        GEMINI_API_KEY: 'gem-secret',
        GOOGLE_API_KEY: 'goog-secret',
        CODEX_API_KEY: 'codex-secret',
        CLAUDECODE: '1',
        CLAUDE_CODE_ENTRYPOINT: 'cli',
        SUPERSPACE_SESSION_ID: 'stale-session',
      },
      'sess-abc-123',
    );

    expect(scrubbed.PATH).toBe('/usr/bin:/bin');
    expect(scrubbed.HOME).toBe('/tmp/home');
    expect(scrubbed.TERM).toBe('xterm-256color');
    expect(scrubbed.COLORTERM).toBe('truecolor');
    expect(scrubbed.SUPERSPACE_SESSION_ID).toBe('sess-abc-123');

    for (const forbidden of [
      'ANTHROPIC_API_KEY',
      'ANTHROPIC_AUTH_TOKEN',
      'ANTHROPIC_BASE_URL',
      'OPENAI_API_KEY',
      'OPENAI_BASE_URL',
      'GEMINI_API_KEY',
      'GOOGLE_API_KEY',
      'CODEX_API_KEY',
      'CLAUDECODE',
      'CLAUDE_CODE_ENTRYPOINT',
    ]) {
      expect(scrubbed[forbidden]).toBeUndefined();
    }

    const unbound = scrubTerminalEnv({ SUPERSPACE_SESSION_ID: 'stale-session', PATH: '/bin' });
    expect(unbound.SUPERSPACE_SESSION_ID).toBeUndefined();
  });
});

describe('TerminalManager (real POSIX PTY via ptyHelper.py)', () => {
  let workDir: string;
  let managers: TerminalManager[];

  beforeEach(() => {
    workDir = mkdtempSync(join(tmpdir(), 'superspace-pty-test-'));
    managers = [];
  });

  afterEach(() => {
    for (const mgr of managers) {
      mgr.closeAll();
    }
    rmSync(workDir, { recursive: true, force: true });
  });

  function makeManager(opts?: ConstructorParameters<typeof TerminalManager>[0]): TerminalManager {
    const mgr = new TerminalManager(opts);
    managers.push(mgr);
    return mgr;
  }

  it('allocates a real POSIX PTY (isatty(0) is true), handles Ctrl+C, and preserves UTF-8 output', async () => {
    const mgr = makeManager();
    const info = mgr.create({ cwd: workDir, shell: '/bin/sh', loginShell: false });
    expect(info.running).toBe(true);
    expect(info.cwd).toBe(workDir);
    expect(info.cols).toBe(100);
    expect(info.rows).toBe(28);

    // Use printf format substitution so PTY command echo never vacuously matches output.
    mgr.write(info.id, 'test -t 0 && printf "IS_TTY_%s\\n" YES\n');
    const ttyOut = await waitForOutput(mgr, info.id, (s) => s.includes('IS_TTY_YES'));
    expect(ttyOut).toContain('IS_TTY_YES');

    // Verify controlling-TTY Ctrl+C interrupts a foreground process without killing the shell.
    mgr.write(info.id, 'sleep 30 && printf "AFTER_%s\\n" CTRL_C\n');
    await new Promise((r) => setTimeout(r, 80));
    mgr.write(info.id, '\x03');
    mgr.write(info.id, 'printf "ALIVE_%s\\n" AFTER_INT\n');
    const intOut = await waitForOutput(mgr, info.id, (s) => s.includes('ALIVE_AFTER_INT'));
    expect(intOut).toContain('ALIVE_AFTER_INT');
    expect(intOut).not.toContain('AFTER_CTRL_C');

    mgr.write(info.id, 'printf "UTF8_%s: café 🚀 日本語\\n" OK\n');
    const utfOut = await waitForOutput(mgr, info.id, (s) => s.includes('UTF8_OK: café 🚀 日本語'));
    expect(utfOut).toContain('UTF8_OK: café 🚀 日本語');
  });

  it('exports SUPERSPACE_SESSION_ID and scrubs ANTHROPIC_API_KEY even when set in host env', async () => {
    const mgr = makeManager();
    const prevKey = process.env.ANTHROPIC_API_KEY;
    process.env.ANTHROPIC_API_KEY = 'sk-ant-should-be-scrubbed';
    try {
      const info = mgr.create({
        cwd: workDir,
        sessionId: 'sess-bound-42',
        shell: '/bin/sh',
        loginShell: false,
      });

      mgr.write(info.id, 'echo "SID=$SUPERSPACE_SESSION_ID"\n');
      mgr.write(info.id, 'echo "KEY=${ANTHROPIC_API_KEY:-EMPTY}"\n');

      const out = await waitForOutput(
        mgr,
        info.id,
        (s) => s.includes('SID=sess-bound-42') && s.includes('KEY=EMPTY'),
      );
      expect(out).toContain('SID=sess-bound-42');
      expect(out).toContain('KEY=EMPTY');
      expect(out).not.toContain('sk-ant-should-be-scrubbed');
    } finally {
      if (prevKey === undefined) delete process.env.ANTHROPIC_API_KEY;
      else process.env.ANTHROPIC_API_KEY = prevKey;
    }
  });

  it('supports sinceSeq delta replay and marks truncated: true after ring-buffer eviction', async () => {
    // Part 1: exact delta replay without eviction
    const mgr = makeManager();
    const info = mgr.create({ cwd: workDir, shell: '/bin/sh', loginShell: false });

    mgr.write(info.id, 'printf "MARKER_%s\\n" ALPHA\n');
    await waitForOutput(mgr, info.id, (s) => s.includes('MARKER_ALPHA'));

    const full1 = mgr.readSince(info.id, 0);
    expect(full1).toBeDefined();
    expect(full1!.truncated).toBe(false);
    const midSeq = full1!.info.lastSeq;
    expect(midSeq).toBeGreaterThan(0);

    mgr.write(info.id, 'printf "MARKER_%s\\n" BETA\n');
    await waitForOutput(mgr, info.id, (s) => s.includes('MARKER_BETA'));

    const delta = mgr.readSince(info.id, midSeq);
    expect(delta).toBeDefined();
    expect(delta!.truncated).toBe(false);
    expect(delta!.chunks.length).toBeGreaterThan(0);
    expect(delta!.chunks.every((c: TerminalChunk) => c.seq > midSeq)).toBe(true);
    const deltaText = delta!.chunks.map((c) => c.data).join('');
    expect(deltaText).toContain('MARKER_BETA');
    expect(deltaText).not.toContain('MARKER_ALPHA');

    // Part 2: eviction sets truncated: true when client asks for evicted seq
    const smallMgr = makeManager({ maxScrollbackBytes: 512 });
    const small = smallMgr.create({ cwd: workDir, shell: '/bin/sh', loginShell: false });

    smallMgr.write(small.id, 'printf "EARLY_%s\\n" LINE_001\n');
    await waitForOutput(smallMgr, small.id, (s) => s.includes('EARLY_LINE_001'));
    const earlySeq = smallMgr.get(small.id)!.lastSeq;

    // Emit multiple separate chunks exceeding 512 bytes so early chunks are evicted.
    for (let i = 0; i < 12; i++) {
      smallMgr.write(small.id, `printf "BURST_%d_%s\\n" ${i} "${'X'.repeat(60)}"\n`);
      await waitForOutput(smallMgr, small.id, (s) => s.includes(`BURST_${i}_`));
    }

    const afterEvict = smallMgr.readSince(small.id, earlySeq);
    expect(afterEvict).toBeDefined();
    expect(afterEvict!.truncated).toBe(true);
    const recentSeq = afterEvict!.info.lastSeq;
    const atHead = smallMgr.readSince(small.id, recentSeq);
    expect(atHead!.truncated).toBe(false);
    expect(atHead!.chunks).toEqual([]);
  });

  it('resize(id, 120, 40) updates TerminalInfo and applies TIOCSWINSZ to the child PTY', async () => {
    const mgr = makeManager();
    const info = mgr.create({ cwd: workDir, shell: '/bin/sh', loginShell: false, cols: 80, rows: 24 });
    expect(info.cols).toBe(80);
    expect(info.rows).toBe(24);

    const resized = mgr.resize(info.id, 120, 40);
    expect(resized.cols).toBe(120);
    expect(resized.rows).toBe(40);
    expect(mgr.get(info.id)?.cols).toBe(120);
    expect(mgr.get(info.id)?.rows).toBe(40);

    mgr.write(info.id, 'stty size\n');
    const out = await waitForOutput(mgr, info.id, (s) => /\b40 120\b/.test(s));
    expect(out).toMatch(/\b40 120\b/);
  });

  it('getOrCreateForSession reuses a running terminal and spawns a fresh one after exit', async () => {
    const mgr = makeManager();
    const first = mgr.getOrCreateForSession('sess-reuse', workDir, {
      shell: '/bin/sh',
      loginShell: false,
    });
    const reused = mgr.getOrCreateForSession('sess-reuse', workDir, {
      shell: '/bin/sh',
      loginShell: false,
    });
    expect(reused.id).toBe(first.id);
    expect(mgr.list('sess-reuse')).toHaveLength(1);

    mgr.write(first.id, 'exit 0\n');
    const exitEv = await waitForExit(mgr, first.id);
    expect(exitEv.code).toBe(0);
    expect(mgr.get(first.id)?.running).toBe(false);

    const second = mgr.getOrCreateForSession('sess-reuse', workDir, {
      shell: '/bin/sh',
      loginShell: false,
    });
    expect(second.id).not.toBe(first.id);
    expect(second.running).toBe(true);
  });

  it('close(id) and closeAll() terminate child shells cleanly with zero orphans', async () => {
    const mgr = makeManager();
    const t1 = mgr.create({ cwd: workDir, shell: '/bin/sh', loginShell: false });
    const t2 = mgr.create({ cwd: workDir, shell: '/bin/sh', loginShell: false });

    mgr.write(t1.id, 'echo "PID1=$$"\n');
    mgr.write(t2.id, 'echo "PID2=$$"\n');

    const out1 = await waitForOutput(mgr, t1.id, (s) => /PID1=\d+/.test(s));
    const out2 = await waitForOutput(mgr, t2.id, (s) => /PID2=\d+/.test(s));
    const pid1 = Number(out1.match(/PID1=(\d+)/)![1]);
    const pid2 = Number(out2.match(/PID2=(\d+)/)![1]);

    expect(isPidAlive(pid1)).toBe(true);
    expect(isPidAlive(pid2)).toBe(true);

    expect(mgr.close(t1.id)).toBe(true);
    expect(mgr.close(t1.id)).toBe(false);
    expect(mgr.get(t1.id)).toBeUndefined();
    expect(await waitForPidDead(pid1)).toBe(true);

    mgr.closeAll();
    expect(mgr.list()).toEqual([]);
    expect(await waitForPidDead(pid2)).toBe(true);
  });

  it('enforces cwd validation, MAX_TERMINALS cap, and MAX_INPUT_BYTES limit', () => {
    const mgr = makeManager({ maxTerminals: 2 });

    expect(() => mgr.create({ cwd: join(workDir, 'does-not-exist') })).toThrowError(DriveError);
    try {
      mgr.create({ cwd: join(workDir, 'does-not-exist') });
    } catch (err) {
      expect((err as DriveError).status).toBe(400);
    }

    const t1 = mgr.create({ cwd: workDir, shell: '/bin/sh', loginShell: false });
    mgr.create({ cwd: workDir, shell: '/bin/sh', loginShell: false });

    try {
      mgr.create({ cwd: workDir, shell: '/bin/sh', loginShell: false });
      expect.unreachable('Should enforce maxTerminals');
    } catch (err) {
      expect(err).toBeInstanceOf(DriveError);
      expect((err as DriveError).status).toBe(429);
    }

    try {
      mgr.write(t1.id, 'a'.repeat(MAX_INPUT_BYTES + 1));
      expect.unreachable('Should enforce MAX_INPUT_BYTES');
    } catch (err) {
      expect(err).toBeInstanceOf(DriveError);
      expect((err as DriveError).status).toBe(413);
    }
  });
});
