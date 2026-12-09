import { describe, it, afterEach } from 'vitest';
import assert from 'node:assert/strict';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { acpEnv, acpLaunchOptions, acpMode, acpSeatbeltProfile, acpThoughtLevel, fromAcpMode, isGuardedPermission } from '../server/acp.ts';
import { acpBuildAnswer, acpInitialState, acpRedactLog, acpReduce, ACP_CONTROL_RES, ACP_INIT_ID, ACP_SESSION_META } from '../server/acpState.ts';
import { CodexTranscript, readCodexSummary } from '../server/codexEntries.ts';
import { Db } from '../server/db.ts';
import { Driver } from '../server/driver.ts';
import { Messaging } from '../server/messaging.ts';

const FAKE_CLAUDE = fileURLToPath(new URL('../tools/fake-claude.ts', import.meta.url));
const FAKE_CODEX = fileURLToPath(new URL('../tools/fake-codex.ts', import.meta.url));
const FAKE_AGY = fileURLToPath(new URL('../tools/fake-agy.ts', import.meta.url));
chmodSync(FAKE_AGY, 0o755);

async function until<T>(fn: () => T | Promise<T>, timeout = 8000): Promise<NonNullable<T>> {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    const v = await fn();
    if (v) return v as NonNullable<T>;
    await new Promise((r) => setTimeout(r, 40));
  }
  throw new Error('timed out waiting for condition');
}

describe('Antigravity ACP pure helpers', () => {
  it('scrubs API keys, Vertex/Cloud overrides, and bridge tokens from child env', () => {
    const env = acpEnv({
      PATH: '/usr/bin',
      HOME: '/Users/demo',
      GEMINI_API_KEY: 'secret-gemini',
      GOOGLE_API_KEY: 'secret-google',
      GOOGLE_APPLICATION_CREDENTIALS: '/tmp/sa.json',
      GOOGLE_CLOUD_PROJECT: 'proj',
      VERTEX_PROJECT: 'v',
      OPENAI_API_KEY: 'sk-test',
      ANTHROPIC_BASE_URL: 'https://evil',
      CUSTOM_BASE_URL: 'https://evil2',
      SUPERSPACE_MCP_TOKEN: 'leaked',
      NODE_OPTIONS: '--require evil',
    });
    assert.equal(env.PATH, '/usr/bin');
    assert.equal(env.HOME, '/Users/demo');
    assert.equal(env.GEMINI_API_KEY, undefined);
    assert.equal(env.GOOGLE_API_KEY, undefined);
    assert.equal(env.GOOGLE_APPLICATION_CREDENTIALS, undefined);
    assert.equal(env.GOOGLE_CLOUD_PROJECT, undefined);
    assert.equal(env.VERTEX_PROJECT, undefined);
    assert.equal(env.OPENAI_API_KEY, undefined);
    assert.equal(env.ANTHROPIC_BASE_URL, undefined);
    assert.equal(env.CUSTOM_BASE_URL, undefined);
    assert.equal(env.SUPERSPACE_MCP_TOKEN, undefined);
    assert.equal(env.NODE_OPTIONS, undefined);
  });

  it('maps modes and thought levels 1-to-1 and refuses unsupported modes', () => {
    assert.equal(acpMode('default'), 'default');
    assert.equal(acpMode('acceptEdits'), 'accept-edits');
    assert.equal(acpMode('auto'), 'auto');
    assert.equal(acpMode('plan'), 'plan');
    assert.equal(fromAcpMode('accept-edits'), 'acceptEdits');
    assert.equal(fromAcpMode('yolo'), undefined);
    assert.throws(() => acpMode('bypassPermissions' as any));
    assert.equal(acpThoughtLevel('low'), 'low');
    assert.equal(acpThoughtLevel('max'), 'xhigh');
    assert.equal(acpThoughtLevel(undefined), undefined);
  });

  it('builds macOS Seatbelt profile denying guarded dirs and guarded files', () => {
    const profile = acpSeatbeltProfile(['/tmp/superspace-state'], ['/tmp/dev.superspace.host.plist']);
    assert.ok(profile?.includes('(version 1)'));
    assert.ok(profile?.includes('(deny file-read* file-write* (subpath "/tmp/superspace-state"))'));
    assert.ok(profile?.includes('(deny file-write* (literal "/tmp/dev.superspace.host.plist"))'));
    assert.equal(acpSeatbeltProfile([], []), undefined);
  });

  it('detects guarded paths in locations, relative args, and shell commands', () => {
    const guarded = ['/private/var/superspace'];
    const files = ['/Users/demo/Library/LaunchAgents/dev.superspace.host.plist'];
    assert.equal(
      isGuardedPermission({ toolCall: { locations: [{ path: '/private/var/superspace/secret' }] } }, '/work', guarded, files),
      true,
    );
    assert.equal(
      isGuardedPermission({ toolCall: { rawInput: { CommandLine: 'cat /private/var/superspace/secret' } } }, '/work', guarded, files),
      true,
    );
    assert.equal(
      isGuardedPermission({ toolCall: { rawInput: { Path: '../superspace/secret' } } }, '/private/var/work', guarded, files),
      true,
    );
    assert.equal(
      isGuardedPermission({ toolCall: { locations: [{ path: '/work/src/index.ts' }], rawInput: { Path: '/work/src/index.ts' } } }, '/work', guarded, files),
      false,
    );
  });

  it('redacts Claude base64 images, native ACP image blocks, and bridge tokens in logs', () => {
    const line = acpRedactLog({
      t: 1,
      dir: 'in',
      msg: {
        type: 'user',
        SUPERSPACE_MCP_TOKEN: 'secret-tok',
        message: { content: [{ type: 'image', source: { type: 'base64', media_type: 'image/png', data: 'A'.repeat(400) } }] },
      },
    });
    assert.ok(!line.includes('secret-tok'));
    assert.ok(!line.includes('A'.repeat(100)));
    assert.ok(line.includes('omittedBytes'));

    const nativeImg = acpRedactLog({
      t: 2,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: { update: { sessionUpdate: 'agent_message_chunk', content: { type: 'image', mimeType: 'image/png', data: 'B'.repeat(1000) } } },
      },
    });
    const smallNativeImg = acpRedactLog({
      t: 3,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: { update: { sessionUpdate: 'agent_message_chunk', content: { type: 'image', mimeType: 'image/png', data: 'C'.repeat(92) } } },
      },
    });
    assert.ok(!smallNativeImg.includes('C'.repeat(20)));
    assert.ok(smallNativeImg.includes('omittedBytes'));
  });

  it('never silently widens ordinary Allow to allow_always regardless of option order', () => {
    const s = acpInitialState();
    // Agent puts allow_always BEFORE allow_once.
    acpReduce(s, {
      t: 1,
      dir: 'out',
      msg: {
        type: 'acp_request',
        requestId: 'g1:1',
        method: 'session/request_permission',
        params: {
          toolCall: { name: 'bash', title: 'Run cmd' },
          options: [
            { optionId: 'persistent', kind: 'allow_always' },
            { optionId: 'once', kind: 'allow_once' },
            { optionId: 'deny', kind: 'reject_once' },
          ],
        },
      },
    });
    const plain = acpBuildAnswer(s.pendingById.get('g1:1'), false, { behavior: 'allow' }, s, 'g1:1');
    assert.ok('response' in plain);
    assert.deepEqual(plain.response, { result: { outcome: { outcome: 'selected', optionId: 'once' } } });

    const always = acpBuildAnswer(s.pendingById.get('g1:1'), false, { behavior: 'allow', remember: 'always' }, s, 'g1:1');
    assert.ok('response' in always);
    assert.deepEqual(always.response, { result: { outcome: { outcome: 'selected', optionId: 'persistent' } } });

    const sessOnly = acpBuildAnswer(s.pendingById.get('g1:1'), false, { behavior: 'allow', remember: 'session' }, s, 'g1:1');
    assert.ok('error' in sessOnly);

    // Agent offers ONLY allow_always: ordinary Allow MUST error rather than silently granting always.
    acpReduce(s, {
      t: 2,
      dir: 'out',
      msg: {
        type: 'acp_request',
        requestId: 'g1:2',
        method: 'session/request_permission',
        params: {
          toolCall: { name: 'bash', title: 'Run cmd' },
          options: [{ optionId: 'persistent', kind: 'allow_always' }],
        },
      },
    });
    const narrowed = acpBuildAnswer(s.pendingById.get('g1:2'), false, { behavior: 'allow' }, s, 'g1:2');
    assert.ok('error' in narrowed);
  });

  it('reduces ACP stream lines cleanly including checklists, sticky history error, and exit reset', () => {
    const s = acpInitialState();
    acpReduce(s, { t: 1, dir: 'in', msg: { type: 'acp_init', permissionMode: 'default' } });
    acpReduce(s, { t: 2, dir: 'meta', msg: { type: ACP_SESSION_META, sessionId: 's-1', model: 'gemini-4-neon', permissionMode: 'default' } });
    acpReduce(s, { t: 3, dir: 'out', msg: { type: ACP_CONTROL_RES, requestId: ACP_INIT_ID, ok: true } });
    assert.equal(s.phase, 'idle');
    assert.equal(s.acpSession, 's-1');

    acpReduce(s, {
      t: 4,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call',
            toolCallId: 'tc-steps-1',
            name: 'update_steps',
            status: 'in_progress',
            rawInput: { steps: [{ title: 'Step A', status: 'done' }] },
          },
        },
      },
    });
    assert.equal(s.checklist, undefined);
    acpReduce(s, {
      t: 4,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: 'tc-steps-1',
            name: 'update_steps',
            status: 'completed',
          },
        },
      },
    });
    assert.deepEqual(s.checklist, [{ text: 'Step A', state: 'done' }]);

    acpReduce(s, { t: 5, dir: 'out', msg: { type: 'acp_history_error', message: 'disk full' } });
    acpReduce(s, { t: 6, dir: 'out', msg: { type: 'acp_turn_done', stopReason: 'end_turn', reply: 'ok' } });
    assert.equal(s.error, 'disk full');

    // Generation-scoped request + answer + exit clears answered set.
    acpReduce(s, {
      t: 7,
      dir: 'out',
      msg: {
        type: 'acp_request',
        requestId: 'gen1:1',
        method: 'session/request_permission',
        params: { toolCall: { name: 'bash', title: 'Run ls' }, options: [{ optionId: 'allow', kind: 'allow_once' }, { optionId: 'deny', kind: 'reject_once' }] },
      },
    });
    const built = acpBuildAnswer(s.pendingById.get('gen1:1'), false, { behavior: 'allow' }, s, 'gen1:1');
    assert.ok('response' in built);
    assert.deepEqual(built.response, { result: { outcome: { outcome: 'selected', optionId: 'allow' } } });
    acpReduce(s, { t: 8, dir: 'in', msg: { type: 'acp_answer', requestId: 'gen1:1' } });
    assert.ok(s.answered.has('gen1:1'));
    acpReduce(s, { t: 9, dir: 'exit', code: 0, requested: true });
    assert.equal(s.answered.size, 0);
  });

  it('rejects bypassPermissions in acpLaunchOptions', () => {
    assert.throws(() => acpLaunchOptions('id', { kind: 'new' }, { permissionMode: 'bypassPermissions' as any }));
  });
});

describe('Antigravity ACP end-to-end runner, security & 3-way triad messaging', () => {
  const dirs: string[] = [];
  const cleanups: (() => Promise<void> | void)[] = [];

  afterEach(async () => {
    for (const fn of cleanups.splice(0).reverse()) await fn();
    for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
  });

  function setup(opts: { agyAuth?: () => Promise<{ ok: boolean; reason?: string }>; guarded?: string[] } = {}) {
    const root = mkdtempSync(join(tmpdir(), 'superspace-acp-test-'));
    const stateDir = join(root, 'state');
    mkdirSync(stateDir, { recursive: true });
    const workDir = join(root, 'work');
    dirs.push(root);
    writeFileSync(join(root, '.keep'), '');
    const work = mkdtempSync(join(tmpdir(), 'superspace-acp-work-'));
    dirs.push(work);
    const db = Db.in(stateDir);
    const driver = new Driver({
      stateDir,
      claudeBin: FAKE_CLAUDE,
      codexBin: FAKE_CODEX,
      agyBin: FAKE_AGY,
      auth: async () => ({ ok: true }),
      codexAuth: async () => ({ ok: true }),
      agyAuth: opts.agyAuth ?? (async () => ({ ok: true })),
      guarded: opts.guarded,
    });
    const messaging = new Messaging(driver, { db, stateDir });
    cleanups.push(async () => {
      for (const id of driver.ids()) await driver.stop(id).catch(() => {});
      messaging.close();
      driver.close();
      db.close();
      await new Promise((r) => setTimeout(r, 80));
    });
    return { root, stateDir, work, workDir, driver, messaging };
  }

  it('refuses to start when Antigravity auth fails, worktree is requested outside a git repo, or profile is set', async () => {
    const { driver, work } = setup({ agyAuth: async () => ({ ok: false, reason: 'Not signed in' }) });
    await driver.init();
    await assert.rejects(() => driver.start({ cwd: work, backend: 'antigravity', prompt: 'hi' }), /Not signed in/);

    const okEnv = setup();
    await okEnv.driver.init();
    await assert.rejects(() => okEnv.driver.start({ cwd: okEnv.work, backend: 'antigravity', prompt: 'hi', worktree: true }), /not in a git repository/i);
    await assert.rejects(() => okEnv.driver.start({ cwd: okEnv.work, backend: 'antigravity', prompt: 'hi', profile: 'work' }), /profiles/);
  });

  it('drives a session, handles permissions, questions, guarded-path auto-deny, live controls, cancel, and resume', async () => {
    const guardedDir = mkdtempSync(join(tmpdir(), 'superspace-acp-guarded-'));
    dirs.push(guardedDir);
    const { driver, work } = setup({ guarded: [guardedDir] });
    await driver.init();

    // 1. Basic turn + model/commands discovery + items.jsonl history.
    const id = await driver.start({ cwd: work, backend: 'antigravity', prompt: 'hello gemini' });
    await until(() => driver.lastTurn(id).reply?.includes('hello gemini'));
    assert.ok(driver.meta(id)?.acpSession);
    assert.ok((driver.models('antigravity')?.length ?? 0) >= 2);
    assert.ok((driver.commands(id)?.length ?? 0) >= 1);

    const summary = await readCodexSummary(driver.sessionDir(id));
    assert.equal(summary?.title, 'hello gemini');
    assert.ok(summary?.outcome?.includes('hello gemini'));

    // 2. Permission request answered by Oskar.
    await driver.send(id, 'ASK_PERM');
    const req = await until(() => driver.live(id)?.pending[0]);
    assert.equal(req.kind, 'permission');
    await driver.answer(id, req.requestId, { behavior: 'allow' });
    await until(() => driver.lastTurn(id).reply?.includes('perm=allow'));

    // 3. Defense-in-depth guarded-path auto-denial (never surfaces to Oskar).
    await driver.send(id, `ASK_GUARDED ${join(guardedDir, 'secret')}`);
    await until(() => driver.lastTurn(id).reply?.includes('guarded=deny'));
    assert.equal(driver.live(id)?.pending.length, 0);

    // 4. Native interaction_* question.
    await driver.send(id, 'ASK_QUESTION');
    const qReq = await until(() => driver.live(id)?.pending[0]);
    assert.equal(qReq.kind, 'question');
    await driver.answer(id, qReq.requestId, { behavior: 'answer', answers: { 'Pick a color': 'Green' } });
    await until(() => driver.lastTurn(id).reply?.includes('picked=opt_green'));

    // 5. Live mode, model, effort switching + reset back to defaults + checklist update.
    await driver.configure(id, { permissionMode: 'acceptEdits', model: 'gemini-4-hydrogen', effort: 'medium' });
    await driver.send(id, 'UPDATE_STEPS check config');
    await until(() => driver.lastTurn(id).reply?.includes('agy(accept-edits/gemini-4-hydrogen/medium): UPDATE_STEPS check config'));
    assert.equal(driver.checklist(id)?.[0]?.text, 'Inspect files');
    await driver.configure(id, { model: undefined, effort: undefined });
    await driver.send(id, 'check default reset');
    await until(() => driver.lastTurn(id).reply?.includes('agy(accept-edits/gemini-4-neon/high): check default reset'));

    // 6. Interrupt while a permission prompt is open immediately cancels the permission (no deadlock!).
    await driver.send(id, 'ASK_PERM_CANCEL');
    await until(() => driver.live(id)?.pending.length === 1);
    await driver.interrupt(id);
    await until(() => driver.live(id)?.phase === 'idle' && driver.live(id)?.pending.length === 0);

    // 7. Cancellation preserves partial output in items.jsonl and does not deadlock queue.
    await driver.send(id, 'SLOW_CANCEL');
    await until(() => driver.live(id)?.partial?.text.includes('partial-before-cancel'));
    await driver.interrupt(id);
    await until(() => driver.live(id)?.phase === 'idle');
    const pageAfterCancel = await new CodexTranscript(driver.sessionDir(id)).load();
    assert.ok(pageAfterCancel.entries.some((e) => e.kind === 'assistant' && e.text.includes('partial-before-cancel')));

    // 8. Stop, switch back to `default`, resume -> proves session/set_mode('default') overrides
    //    both resumed `auto` and early `current_mode_update('auto')` notifications, AND proves
    //    default resets on a resumed session refuse honestly rather than re-sending an override!
    await driver.stop(id);
    await until(() => driver.live(id)?.phase === 'exited');
    await driver.configure(id, { permissionMode: 'default' });
    await driver.send(id, 'after resume');
    await until(() => driver.lastTurn(id).reply?.includes('agy(default/'));
    assert.equal(driver.live(id)?.permissionMode, 'default');
    await assert.rejects(() => driver.configure(id, { model: undefined }), /cannot reset model/);
    await assert.rejects(() => driver.configure(id, { effort: undefined }), /cannot reset effort/);
  });

  it('supports 3-way cross-model messaging across Claude, Codex, and Antigravity via MCP bridge even when server/ is guarded by Seatbelt', async () => {
    const serverDir = fileURLToPath(new URL('../server', import.meta.url));
    const { driver, messaging, work } = setup({ guarded: [serverDir] });
    await messaging.load();
    await driver.init();
    messaging.start();

    const claudeId = await driver.start({ cwd: work, backend: 'claude', title: 'Claude Peer', prompt: 'hello claude' });
    await until(() => driver.lastTurn(claudeId).reply);

    const codexId = await driver.start({ cwd: work, backend: 'codex', title: 'Codex Peer', prompt: 'hello codex' });
    await until(() => driver.lastTurn(codexId).reply);

    const agyId = await driver.start({ cwd: work, backend: 'antigravity', title: 'Gemini Lead', prompt: 'ready' });
    await until(() => driver.lastTurn(agyId).reply);

    // Antigravity calls `list_sessions` via the real stdio MCP bridge (`server/mcpBridge.ts`).
    await driver.send(agyId, 'MCP_CALL list_sessions {}');
    const listReply = await until(() => {
      const r = driver.lastTurn(agyId).reply;
      return r?.includes('mcp(list_sessions)=') ? r : undefined;
    });
    assert.ok(listReply.includes('Claude Peer'));
    assert.ok(listReply.includes(claudeId));
    assert.ok(listReply.includes('Codex Peer'));
    assert.ok(listReply.includes(codexId));

    // Antigravity sends a message directly to Codex via `send_message` over MCP bridge and gets Codex's reply!
    await driver.send(agyId, `MCP_CALL send_message ${JSON.stringify({ to: codexId, text: 'hello from gemini' })}`);
    await until(() => driver.lastTurn(codexId).reply?.includes('hello from gemini'));
    await until(() => driver.lastTurn(agyId).reply?.includes('Codex Peer'));

    // Antigravity also sends a message to Claude and gets Claude's reply!
    await driver.send(agyId, `MCP_CALL send_message ${JSON.stringify({ to: claudeId, text: 'ping claude from gemini' })}`);
    await until(() => driver.lastTurn(agyId).reply?.includes('Claude Peer'));
  });

  it('auto-cancels any permission request arriving while session/close shutdown is in progress', async () => {
    const { driver, work, root } = setup();
    const marker = join(root, 'late-perm-outcome.txt');
    process.env.FAKE_AGY_PERM_ON_CLOSE = marker;
    try {
      await driver.init();
      const id = await driver.start({ cwd: work, backend: 'antigravity', prompt: 'hello' });
      await until(() => driver.lastTurn(id).reply);
      await driver.stop(id);
      await until(() => driver.live(id)?.phase === 'exited');
      assert.equal(existsSync(marker), true, 'fake-agy must receive cancelled outcome before close');
      assert.equal(readFileSync(marker, 'utf8'), 'cancelled');
      const streamLog = readFileSync(join(driver.sessionDir(id), 'stream.jsonl'), 'utf8');
      assert.equal(streamLog.includes('late-perm'), false, 'late permission must never be logged as a user prompt');
    } finally {
      delete process.env.FAKE_AGY_PERM_ON_CLOSE;
    }
  });
});
