// Codex backend tests: official `codex app-server` stdio lifecycle, ChatGPT-only auth, env
// scrubbing, approvals (including numeric RequestId 0), isSecret redaction, dynamicTools,
// items.jsonl history, runner resume, and live macOS Seatbelt read-deny on secret folders.

import { afterAll, afterEach, describe, expect, it } from 'vitest';
import { execFileSync } from 'node:child_process';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Db } from '../server/db.ts';
import { TOOLS } from '../server/agentTools.ts';
import { Driver } from '../server/driver.ts';
import { Messaging } from '../server/messaging.ts';
import { codexEnv, codexGuardConfigArgs } from '../server/codex.ts';
import { CodexTranscript, readCodexSummary } from '../server/codexEntries.ts';

const FAKE_CODEX = fileURLToPath(new URL('../tools/fake-codex.ts', import.meta.url));
chmodSync(FAKE_CODEX, 0o755);

const root = realpathSync(mkdtempSync(join(tmpdir(), 'ss-codex-')));
const drivers: Driver[] = [];
const dbs: Db[] = [];
const msgs: Messaging[] = [];

afterEach(async () => {
  for (const m of msgs) m.close();
  for (const d of drivers) {
    for (const id of d.ids()) await d.stop(id).catch(() => {});
    d.close();
  }
  for (const db of dbs) db.close();
  msgs.length = 0;
  drivers.length = 0;
  dbs.length = 0;
  delete process.env.FAKE_CODEX_ACCOUNT;
  delete process.env.FAKE_CODEX_AUTH;
  delete process.env.FAKE_CODEX_RECORD;
  delete process.env.FAKE_CODEX_PROVIDER;
});

afterAll(() => rmSync(root, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 }));

async function until<T>(check: () => T | undefined | false, ms = 15_000, what = 'condition'): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = check();
    if (v) return v;
    if (Date.now() > end) throw new Error(`timed out waiting for ${what}`);
    await new Promise((r) => setTimeout(r, 40));
  }
}

function makeDriver(name: string, guarded?: string[]) {
  const stateDir = join(root, name);
  mkdirSync(stateDir, { recursive: true });
  const d = new Driver({ stateDir, codexBin: FAKE_CODEX, guarded });
  drivers.push(d);
  return { d, stateDir };
}

describe('Codex backend', { timeout: 30_000 }, () => {
  it('scrubs OpenAI, Codex, Claude, and base-URL env vars while keeping explicit CODEX_HOME', () => {
    const env = codexEnv(
      { PATH: '/usr/bin', OPENAI_API_KEY: 'sk-bad', CODEX_API_KEY: 'ck-bad', CUSTOM_BASE_URL: 'https://evil', ANTHROPIC_API_KEY: 'ak-bad', HOME: '/tmp/home' },
      '/tmp/codex-profile',
    );
    expect(env.PATH).toBe('/usr/bin');
    expect(env.CODEX_HOME).toBe('/tmp/codex-profile');
    expect(env.OPENAI_API_KEY).toBeUndefined();
    expect(env.CODEX_API_KEY).toBeUndefined();
    expect(env.CUSTOM_BASE_URL).toBeUndefined();
    expect(env.ANTHROPIC_API_KEY).toBeUndefined();
  });

  it('starts over stdio, enforces ChatGPT login, registers dynamicTools, records items.jsonl, and resumes the same thread', async () => {
    const record = join(root, 'codex-record.jsonl');
    process.env.FAKE_CODEX_RECORD = record;
    const { d, stateDir } = makeDriver('basic', [join(root, 'secret-dir')]);
    await d.init();

    const id = await d.start({ cwd: root, backend: 'codex', prompt: 'hello codex', title: 'Codex test' });
    await until(() => d.live(id)?.phase === 'idle' && d.lastTurn(id).reply, 15_000, 'codex reply');

    expect(d.meta(id)?.backend).toBe('codex');
    expect(d.meta(id)?.codexThread).toMatch(/^codex-thread-/);
    expect(d.lastTurn(id).reply).toContain(`Hello from fake Codex (${TOOLS.length} tools). You said: hello codex`);
    expect(d.models('codex')?.map((m) => m.value)).toEqual(['gpt-6-astra', 'gpt-5-codex']);
    expect(d.checklist(id)).toEqual([{ text: 'Respond cleanly', state: 'done' }]);

    // Verify official stdio launch contract & Seatbelt deny config args.
    const recorded = readFileSync(record, 'utf8').trim().split('\n').map((l) => JSON.parse(l));
    expect(recorded[0].argv).toContain('app-server');
    expect(recorded[0].argv).toContain('--stdio');
    expect(recorded[0].argv.join(' ')).toContain('forced_login_method="chatgpt"');
    expect(recorded[0].argv.join(' ')).toContain('default_permissions="superspace"');
    expect(recorded[0].argv.join(' ')).toContain('"none"');
    const threadStart = recorded.find((r) => r.method === 'thread/start');
    expect(threadStart.params.approvalPolicy).toBe('untrusted');
    expect(new Set(threadStart.params.dynamicTools.map((t: any) => t.name))).toEqual(new Set(TOOLS));

    // History persists in items.jsonl and maps cleanly to Entry[] + summary.
    const transcript = new CodexTranscript(d.sessionDir(id));
    const page = await transcript.load();
    expect(page.entries.map((e) => e.kind)).toEqual(['user', 'assistant']);
    const summary = await readCodexSummary(d.sessionDir(id));
    expect(summary?.outcome).toContain('Hello from fake Codex');

    // Stop runner and send a follow-up: must call thread/resume with the exact persisted codexThread id!
    const savedThread = d.meta(id)!.codexThread!;
    await d.stop(id);
    await until(() => d.live(id)?.phase === 'exited', 15_000, 'exited');
    await d.send(id, 'needs permission');
    // Resumed app-server process reuses numeric RequestId 0: approval prompt must still surface!
    const resumedPrompt = await until(() => d.live(id)?.pending[0], 15_000, 'resumed approval prompt');
    expect(resumedPrompt.requestId).toBe('0');
    await d.answer(id, resumedPrompt.requestId, { behavior: 'allow' }, 'oskar-mac');
    await until(() => d.live(id)?.phase === 'idle' && d.lastTurn(id).reply?.includes('Permission decision: accept'), 15_000, 'resumed approval reply');
    const recorded2 = readFileSync(record, 'utf8').trim().split('\n').map((l) => JSON.parse(l));
    const resumed = recorded2.find((r) => r.method === 'thread/resume');
    expect(resumed?.params?.threadId).toBe(savedThread);
  });

  it('refuses worktree: true on Codex outside a git repo and handles turn/start rejection & cancelled dynamic tools cleanly', async () => {
    const { d } = makeDriver('worktree-refuse');
    await d.init();
    await expect(d.start({ cwd: root, backend: 'codex', prompt: 'hi', worktree: true })).rejects.toThrow(/not in a git repository/i);

    // Pure reducer regression: turn/start rejection restores idle and marks unconfirmed message lost.
    const { codexInitialState, codexReduce } = await import('../server/codexState.ts');
    const s = codexInitialState();
    codexReduce(s, { t: 1, dir: 'in', msg: { type: 'user', uuid: 'u1', message: { content: 'hi' } }, cid: 'c1' });
    expect(s.phase).toBe('working');
    codexReduce(s, { t: 2, dir: 'out', msg: { type: 'codex_turn_failed', clientUserMessageId: 'u1', error: 'busy' } });
    expect(s.phase).toBe('idle');
    expect(s.lost?.[0]?.text).toBe('hi');
    expect(s.error).toContain('busy');
  });

  it('refuses api-key accounts in both login status and account/read handshake', async () => {
    const { d } = makeDriver('apikey-pre');
    await d.init();
    process.env.FAKE_CODEX_AUTH = 'api-key';
    await expect(d.start({ cwd: root, backend: 'codex', prompt: 'hi' })).rejects.toThrow(/ChatGPT/i);

    // Even if login status passed, account/read returning apiKey fails startup cleanly.
    delete process.env.FAKE_CODEX_AUTH;
    process.env.FAKE_CODEX_ACCOUNT = 'apiKey';
    const { d: d2 } = makeDriver('apikey-rpc');
    await d2.init();
    const id = await d2.start({ cwd: root, backend: 'codex', prompt: 'hi' });
    await until(() => d2.live(id)?.error?.includes('ChatGPT'), 15_000, 'account/read refusal');
    expect(d2.live(id)?.error).toMatch(/Codex refused to start.*ChatGPT/);
  });

  it('handles command approvals (including numeric id 0), auto-declines elicitations, and redacts isSecret answers', async () => {
    const { d, stateDir } = makeDriver('prompts');
    await d.init();

    // Elicitation is auto-declined without surfacing to Oskar.
    const id = await d.start({ cwd: root, backend: 'codex', prompt: 'elicit something' });
    await until(() => d.live(id)?.phase === 'idle' && d.lastTurn(id).reply, 15_000, 'elicitation reply');
    expect(d.live(id)?.pending).toEqual([]);
    expect(d.lastTurn(id).reply).toContain('Elicitation answered: decline.');

    // Command approval uses numeric id 0 (falsy in JS) and resolves cleanly on allow for session.
    await d.send(id, 'needs permission');
    const prompt = await until(() => d.live(id)?.pending[0], 15_000, 'approval prompt');
    expect(prompt.requestId).toBe('1'); // 0 was elicitation, 1 is approval (still tests numeric id)
    expect(prompt.kind).toBe('permission');
    await d.answer(id, prompt.requestId, { behavior: 'allow', remember: 'session' }, 'oskar-mac');
    await until(() => d.live(id)?.phase === 'idle' && d.lastTurn(id).reply?.includes('acceptForSession'), 15_000, 'approval reply');

    // Secret user-input question: answer reaches Codex, but plaintext secret is redacted in stream.jsonl!
    await d.send(id, 'ask secret');
    const q = await until(() => d.live(id)?.pending[0], 15_000, 'secret question');
    expect(q.kind).toBe('question');
    await d.answer(id, q.requestId, { behavior: 'answer', answers: { q_token: 'SUPER_SECRET_OTP_999' } }, 'oskar-mac');
    await until(() => d.live(id)?.phase === 'idle' && d.lastTurn(id).reply?.includes('Secret received length: 20'), 15_000, 'secret reply');
    const rawLog = readFileSync(join(stateDir, 'sessions', id, 'stream.jsonl'), 'utf8');
    expect(rawLog).not.toContain('SUPER_SECRET_OTP_999');
    expect(rawLog).toContain('[redacted]');
  });

  it('queues follow-up sends while busy, handles usage limits, and marks unread messages lost on crash', async () => {
    const { d } = makeDriver('lifecycle');
    await d.init();

    // Busy turn queueing + interrupt.
    const id = await d.start({ cwd: root, backend: 'codex', prompt: 'something slow' });
    await until(() => (d.live(id)?.partial?.text.length ?? 0) > 10, 15_000, 'codex streaming');
    await d.send(id, 'after interrupt');
    await d.interrupt(id);
    await until(() => d.live(id)?.phase === 'idle' && d.lastTurn(id).reply?.includes('after interrupt'), 15_000, 'queued turn after interrupt');

    // Usage limit turns into needs-you with limit flag.
    await d.send(id, 'usage limit');
    await until(() => d.live(id)?.phase === 'idle' && d.live(id)?.limit, 15_000, 'usage limit');
    expect(d.live(id)?.error).toBe('Usage limit reached');

    // Crash before echoing marks message as lost.
    await d.send(id, 'crash now');
    await until(() => d.live(id)?.phase === 'exited', 15_000, 'crash exit');
    expect(d.live(id)?.error).toMatch(/Codex stopped unexpectedly/);
    expect(d.live(id)?.lost?.some((l) => l.text.includes('crash now'))).toBe(true);
  });

  it('exposes Superspace messaging dynamicTools to Codex and delivers replies from the host', async () => {
    const { d, stateDir } = makeDriver('dyn-tools');
    const db = Db.in(stateDir);
    dbs.push(db);
    const m = new Messaging(d, { db });
    msgs.push(m);
    await m.load();
    await d.init();
    m.start();

    const id = await d.start({ cwd: root, backend: 'codex', prompt: 'call superspace.list_sessions {}', title: 'Codex Caller' });
    await until(() => d.live(id)?.phase === 'idle' && d.lastTurn(id).reply, 15_000, 'dynamic tool reply');
    expect(d.lastTurn(id).reply).toContain(`You are ${id} (“Codex Caller”)`);
  });

  it('blocks reading guarded secret files at the OS level via real codex Seatbelt sandbox', () => {
    // Runs only on macOS when the real `codex` binary is installed on PATH.
    if (process.platform !== 'darwin') return;
    let hasCodex = false;
    try {
      execFileSync('codex', ['--version'], { stdio: 'ignore' });
      hasCodex = true;
    } catch {
      return;
    }
    if (!hasCodex) return;

    const secretDir = join(root, 'seatbelt-secret');
    mkdirSync(secretDir, { recursive: true });
    writeFileSync(join(secretDir, 'secret'), 'PAIRING_KEY_DO_NOT_READ');
    const guardArgs = codexGuardConfigArgs('default', [secretDir]);
    let out = '';
    try {
      execFileSync('codex', ['sandbox', ...guardArgs, '--', '/bin/cat', join(secretDir, 'secret')], { cwd: root, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
    } catch (err: any) {
      out = `${err.stdout ?? ''}${err.stderr ?? ''}`;
    }
    expect(out).not.toContain('PAIRING_KEY_DO_NOT_READ');
    expect(out).toMatch(/Operation not permitted/i);
  });
});
