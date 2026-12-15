import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { describe, expect, it, vi } from 'vitest';
import type { SessionSummary } from '../shared/types.ts';
import { acpReduce } from '../server/acpState.ts';
import { codexReduce } from '../server/codexState.ts';
import { capInputWithFlag, initialState, reduce } from '../server/streamState.ts';
import { Driver, DriveError } from '../server/driver.ts';
import { RUNNER_PROTOCOL } from '../server/runner.ts';
import {
  buildTriageEntries,
  formatFullPendingInput,
  mergeFrozenTriageOrder,
  stepTriageSessionId,
  visibleArmingKey,
} from '../web/src/state/triage.ts';
import { buildZeroContentNotification, watcher } from '../web/src/state/notify.ts';

function makeSession(overrides: Partial<SessionSummary> & { id: string }): SessionSummary {
  return {
    project: { key: '/repo/app', name: 'app', path: '/repo/app' },
    cwd: '/repo/app',
    title: overrides.title ?? `Session ${overrides.id}`,
    lastActivity: overrides.lastActivity ?? 1000,
    size: 100,
    status: overrides.status ?? 'idle',
    ...overrides,
  };
}

describe('Host pending request identity, truncation & concurrency hardening', () => {
  it('changes revision when a restarted Codex runner reuses raw requestId 0 and flags truncated inputs', () => {
    const s = initialState();
    // Generation 1: codex_init + approval request id 0
    codexReduce(s, { t: 100, dir: 'in', msg: { type: 'codex_init', permissionMode: 'default' } });
    codexReduce(s, {
      t: 110,
      dir: 'out',
      msg: {
        id: 0,
        method: 'item/commandExecution/requestApproval',
        params: { command: 'ls -la', cwd: '/repo/app', itemId: 'item-1' },
      },
    });
    const rev1 = s.pending[0]?.revision;
    expect(rev1).toBeTruthy();
    expect(s.pending[0]?.inputTruncated).toBeUndefined();

    // Generation 2: runner restarts (new codex_init) and reuses raw request id 0 with a DIFFERENT command!
    codexReduce(s, { t: 200, dir: 'in', msg: { type: 'codex_init', permissionMode: 'default' } });
    codexReduce(s, {
      t: 210,
      dir: 'out',
      msg: {
        id: 0,
        method: 'item/commandExecution/requestApproval',
        params: { command: 'rm -rf /tmp/build', cwd: '/repo/app', itemId: 'item-2' },
      },
    });
    const rev2 = s.pending[0]?.revision;
    expect(rev2).toBeTruthy();
    expect(rev2).not.toBe(rev1);

    // Oversized AND log-redacted/omitted inputs set inputTruncated: true explicitly
    const big = capInputWithFlag({ command: 'echo ' + 'x'.repeat(5000), nested: { a: 'y'.repeat(4500) } });
    expect(big.truncated).toBe(true);
    const omittedDataUrl = capInputWithFlag({ url: 'data:[omitted 5019 chars]' });
    expect(omittedDataUrl.truncated).toBe(true);
    const omittedImage = capInputWithFlag({ image: { type: 'base64', media_type: 'image/png', omittedBytes: 4096 } });
    expect(omittedImage.truncated).toBe(true);
    // Deeply nested omitted attachment (depth 5, e.g. input.payload.content[0].source.omittedBytes) must also flag truncated: true!
    const deepOmitted = capInputWithFlag({
      payload: { content: [{ source: { type: 'base64', media_type: 'image/png', omittedBytes: 2048 } }] },
    });
    expect(deepOmitted.truncated).toBe(true);
    // Depth-12 boundary fail-safe: depth 11 safe object stays false; depth >= 12 fails safe as truncated: true!
    const nest = (leaf: unknown, levels: number): Record<string, unknown> => {
      let cur: unknown = leaf;
      for (let i = 0; i < levels; i++) cur = { child: cur };
      return cur as Record<string, unknown>;
    };
    expect(capInputWithFlag(nest({ ok: 'safe' }, 11)).truncated).toBe(false);
    expect(capInputWithFlag(nest({ ok: 'safe' }, 12)).truncated).toBe(true);
    expect(capInputWithFlag(nest({ omittedBytes: 42 }, 15)).truncated).toBe(true);
    const small = capInputWithFlag({ command: 'git status' });
    expect(small.truncated).toBe(false);

    // Durable runner incarnation across log rotation (fresh initialState, generation 1 again,
    // identical raw ID 0 + identical payload, different init timestamp -> DISTINCT revision!).
    const sRot1 = initialState();
    codexReduce(sRot1, { t: 1000, dir: 'in', msg: { type: 'codex_init', permissionMode: 'default' } });
    codexReduce(sRot1, { t: 1010, dir: 'out', msg: { id: 0, method: 'item/commandExecution/requestApproval', params: { command: 'npm test', cwd: '/repo/app' } } });
    const sRot2 = initialState();
    codexReduce(sRot2, { t: 9000, dir: 'in', msg: { type: 'codex_init', permissionMode: 'default' } });
    codexReduce(sRot2, { t: 9010, dir: 'out', msg: { id: 0, method: 'item/commandExecution/requestApproval', params: { command: 'npm test', cwd: '/repo/app' } } });
    expect(sRot2.pending[0]?.revision).not.toBe(sRot1.pending[0]?.revision);
  });

  it('updates revision when a pending Claude request flips to ended=true', () => {
    const s = initialState();
    reduce(s, { t: 10, dir: 'in', msg: { type: 'control_request', request_id: 'superspace-init', request: { subtype: 'initialize' } } });
    reduce(s, {
      t: 20,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-1',
        request: { subtype: 'can_use_tool', tool_name: 'Bash', input: { command: 'npm test' } },
      },
    });
    const liveRev = s.pending[0]?.revision;
    expect(liveRev).toBeTruthy();
    reduce(s, { t: 30, dir: 'out', msg: { type: 'result', subtype: 'success', is_error: false } });
    expect(s.pending[0]?.ended).toBe(true);
    expect(s.pending[0]?.revision).not.toBe(liveRev);
  });

  it('requires strict matched === true across Claude, Codex, and ACP reducers before marking matchedAnswers', () => {
    const cases: Array<{
      name: string;
      fn: typeof reduce;
      base: Record<string, unknown>;
    }> = [
      { name: 'claude', fn: reduce, base: { type: 'control_response', response: { request_id: 'r1' } } },
      { name: 'codex', fn: codexReduce, base: { type: 'codex_answer', requestId: 'r1' } },
      { name: 'acp', fn: acpReduce, base: { type: 'acp_answer', requestId: 'r1' } },
    ];
    for (const c of cases) {
      for (const matched of [undefined, false, true, 'true', 1]) {
        const s = initialState();
        c.fn(s, { t: 10, dir: 'in', msg: { ...c.base, ...(matched === undefined ? {} : { matched }) } });
        expect(s.answered.has('r1'), `${c.name} answered (${String(matched)})`).toBe(true);
        expect(s.matchedAnswers.has('r1'), `${c.name} matchedAnswers (${String(matched)})`).toBe(matched === true);
      }
    }
  });

  it('Driver.answer enforces expectedRevision, rejects ended allows, prevents concurrent races, and reports unconfirmed outcomes honestly', async () => {
    const driver = new Driver({ stateDir: '/tmp/unused-state' });
    const state = initialState();
    codexReduce(state, { t: 100, dir: 'in', msg: { type: 'codex_init', permissionMode: 'default' } });
    codexReduce(state, {
      t: 110,
      dir: 'out',
      msg: {
        id: 0,
        method: 'item/commandExecution/requestApproval',
        params: { command: 'npm test', cwd: '/repo/app' },
      },
    });
    const validRev = state.pending[0]!.revision!;

    const driven = {
      meta: { id: 's1', backend: 'codex' as const, cwd: '/repo/app', startedAt: 100 },
      dir: '/tmp/unused-sessions/s1',
      state,
      offset: 0,
      answering: new Set<string>(),
      sending: new Map(),
      ticks: 0,
      configuring: 0,
      toolsSeen: new Set<string>(),
    };
    (driver as any).sessions.set('s1', driven);
    (driver as any).catchUp = vi.fn(async () => {});

    let releaseRunnerInfo!: () => void;
    const pinnedInfo = { pid: 1234, socket: '/tmp/r1.sock', key: 'key-incarnation-1', protocol: RUNNER_PROTOCOL };
    const runnerInfoGate = new Promise<typeof pinnedInfo>((resolve) => {
      releaseRunnerInfo = () => resolve(pinnedInfo);
    });
    let infoCalls = 0;
    (driver as any).runnerInfo = vi.fn(() => {
      infoCalls++;
      return infoCalls === 1 ? runnerInfoGate : Promise.resolve(pinnedInfo);
    });
    const cmdSpy = vi.fn(async (..._args: unknown[]) => {});
    (driver as any).command = cmdSpy;
    // Simulate legacy pre-fix runner logging answer WITHOUT `matched` field -> must NOT falsely report confirmed: true!
    (driver as any).untilLogged = vi.fn(async () => {
      codexReduce(state, { t: 120, dir: 'in', msg: { type: 'codex_answer', requestId: '0' } });
      return true;
    });

    // 1. Concurrent answers racing around runnerInfo() — second must fail synchronously with 409!
    const p1 = driver.answer('s1', '0', { behavior: 'allow' }, 'phone', { expectedRevision: validRev });
    await expect(
      driver.answer('s1', '0', { behavior: 'deny' }, 'desktop', { expectedRevision: validRev }),
    ).rejects.toThrow(DriveError);
    releaseRunnerInfo();
    const res1 = await p1;
    expect(res1).toEqual({ confirmed: false });
    expect(cmdSpy).toHaveBeenCalledTimes(1);
    // Must pass pinned RunnerInfo directly to command() so replacement runner can never receive it
    expect(cmdSpy.mock.calls[0]?.[2]).toEqual(pinnedInfo);

    // Re-seed pending request and verify `matched: true` returns `{ confirmed: true }`
    codexReduce(state, { t: 150, dir: 'in', msg: { type: 'codex_init', permissionMode: 'default' } });
    codexReduce(state, {
      t: 160,
      dir: 'out',
      msg: { id: 0, method: 'item/commandExecution/requestApproval', params: { command: 'npm test', cwd: '/repo/app' } },
    });
    const revMatched = state.pending[0]!.revision!;
    (driver as any).runnerInfo = vi.fn(async () => pinnedInfo);
    (driver as any).untilLogged = vi.fn(async () => {
      codexReduce(state, { t: 170, dir: 'in', msg: { type: 'codex_answer', requestId: '0', matched: true } });
      return true;
    });
    const resMatched = await driver.answer('s1', '0', { behavior: 'allow' }, 'phone', { expectedRevision: revMatched });
    expect(resMatched).toEqual({ confirmed: true });
    expect(cmdSpy).toHaveBeenCalledTimes(2);

    // Re-seed pending request for remaining checks
    codexReduce(state, { t: 200, dir: 'in', msg: { type: 'codex_init', permissionMode: 'default' } });
    codexReduce(state, {
      t: 210,
      dir: 'out',
      msg: { id: 0, method: 'item/commandExecution/requestApproval', params: { command: 'npm test', cwd: '/repo/app' } },
    });
    const rev2 = state.pending[0]!.revision!;

    // 2. Runner incarnation changes between validation and dispatch -> must reject with 409 and dispatch NOTHING!
    const replacementInfo = { pid: 5678, socket: '/tmp/r2.sock', key: 'key-incarnation-2', protocol: RUNNER_PROTOCOL };
    let swapCalls = 0;
    (driver as any).runnerInfo = vi.fn(async () => (++swapCalls === 1 ? pinnedInfo : replacementInfo));
    await expect(
      driver.answer('s1', '0', { behavior: 'allow' }, 'phone', { expectedRevision: rev2 }),
    ).rejects.toThrow(/runner restarted/i);
    expect(cmdSpy).toHaveBeenCalledTimes(2);

    // 3. Stale expectedRevision (e.g. after runner restart reusing ID 0) must reject with 409 and dispatch NOTHING!
    (driver as any).runnerInfo = vi.fn(async () => pinnedInfo);
    await expect(
      driver.answer('s1', '0', { behavior: 'allow' }, 'phone', { expectedRevision: 'stale-old-rev' }),
    ).rejects.toThrow(/changed or was superseded/i);
    expect(cmdSpy).toHaveBeenCalledTimes(2);

    // 4. Ended request must reject Allow with 409 (only Deny permitted)
    state.stale.add('0');
    state.pendingById.set('0', { ...state.pending[0]!, ended: true });
    await expect(driver.answer('s1', '0', { behavior: 'allow' }, 'phone')).rejects.toThrow(/can only be declined/i);
    expect(cmdSpy).toHaveBeenCalledTimes(2);
  });
});

describe('Triage queue scope, priority ordering & frozen thumb-stability', () => {
  it('orders live requests (oldest pendingSince first) > errors > holds > ended cleanup and respects archive rules', () => {
    const sessions: SessionSummary[] = [
      makeSession({ id: 'idle-1', status: 'idle', lastActivity: 5000 }),
      makeSession({ id: 'arch-err', status: 'waiting', attention: 'error', error: 'Boom', archived: true, lastActivity: 4000 }),
      makeSession({ id: 'arch-live', status: 'waiting', attention: 'approval', pendingCount: 1, pendingLiveCount: 1, pendingSince: 300, archived: true, lastActivity: 9000 }),
      makeSession({ id: 'ended-1', status: 'waiting', attention: 'approval', pendingCount: 1, pendingLiveCount: 0, pendingSince: 50, lastActivity: 8000 }),
      makeSession({ id: 'hold-1', status: 'waiting', attention: 'hold', agentNote: 'Needs guidance', lastActivity: 200 }),
      makeSession({ id: 'err-1', status: 'waiting', attention: 'error', error: 'Build failed', lastActivity: 600 }),
      makeSession({ id: 'req-newer', status: 'waiting', attention: 'question', pendingCount: 1, pendingLiveCount: 1, pendingSince: 500, lastActivity: 100 }),
      makeSession({ id: 'req-older', status: 'waiting', attention: 'approval', pendingCount: 1, pendingLiveCount: 1, pendingSince: 100, lastActivity: 9999 }),
    ];

    const entries = buildTriageEntries(sessions);
    // arch-err & idle-1 excluded; req-older beats req-newer despite higher lastActivity!
    expect(entries.map((e) => e.session.id)).toEqual([
      'req-older',
      'arch-live',
      'req-newer',
      'err-1',
      'hold-1',
      'ended-1',
    ]);
    expect(entries.map((e) => e.kind)).toEqual([
      'live-request',
      'live-request',
      'live-request',
      'error',
      'hold',
      'ended-request',
    ]);
  });

  it('freezes relative positions while open and appends new arrivals without reordering active cards', () => {
    const initial = [
      makeSession({ id: 'a', status: 'waiting', attention: 'approval', pendingCount: 1, pendingLiveCount: 1, pendingSince: 200 }),
      makeSession({ id: 'b', status: 'waiting', attention: 'approval', pendingCount: 1, pendingLiveCount: 1, pendingSince: 300 }),
    ];
    const openEntries = buildTriageEntries(initial);
    const frozen = mergeFrozenTriageOrder([], openEntries);
    expect(frozen).toEqual(['a', 'b']);

    // New urgent arrival `c` with older pendingSince arrives while queue is open; `b` gets newer lastActivity.
    const updated = [
      makeSession({ id: 'a', status: 'waiting', attention: 'approval', pendingCount: 1, pendingLiveCount: 1, pendingSince: 200 }),
      makeSession({ id: 'b', status: 'waiting', attention: 'approval', pendingCount: 1, pendingLiveCount: 1, pendingSince: 300, lastActivity: 999_999 }),
      makeSession({ id: 'c', status: 'waiting', attention: 'question', pendingCount: 1, pendingLiveCount: 1, pendingSince: 50 }),
    ];
    const nextEntries = buildTriageEntries(updated, frozen);
    expect(nextEntries.map((e) => e.session.id)).toEqual(['a', 'b', 'c']);
    expect(stepTriageSessionId(nextEntries, 'a', 1)).toBe('b');
    expect(stepTriageSessionId(nextEntries, 'a', -1)).toBeUndefined();
    expect(stepTriageSessionId(nextEntries, 'c', 1)).toBeUndefined();
  });

  it('formats all fields in formatFullPendingInput so extra arguments are never dropped', () => {
    const text = formatFullPendingInput({ command: 'npm run deploy', cwd: '/repo/app', timeout: 30 });
    expect(text).toContain('command: npm run deploy');
    expect(text).toContain('cwd: /repo/app');
    expect(text).toContain('timeout: 30');
  });

  it('keeps arming guard disarmed while anchored beyond 450ms and starts a fresh 450ms delay when Next reveals B', () => {
    vi.useFakeTimers();
    try {
      let armed = false;
      let timer: ReturnType<typeof setTimeout> | undefined;
      const syncArming = (isAnchored: boolean, reqKey: string) => {
        if (timer) clearTimeout(timer);
        const visibleKey = visibleArmingKey(isAnchored, reqKey);
        if (!visibleKey) {
          armed = false;
          return;
        }
        armed = false;
        timer = setTimeout(() => {
          armed = true;
        }, 450);
      };

      // User is viewing A, then A resolves elsewhere (anchored=true) while B becomes activeRequestKey
      syncArming(true, 's1::reqB::revB');
      vi.advanceTimersByTime(1000);
      expect(armed).toBe(false);

      // User clicks explicit Next -> anchored becomes false -> fresh 450ms guard starts!
      syncArming(false, 's1::reqB::revB');
      vi.advanceTimersByTime(449);
      expect(armed).toBe(false);
      vi.advanceTimersByTime(1);
      expect(armed).toBe(true);
    } finally {
      vi.useRealTimers();
    }
  });
});

describe('Zero-content notification privacy (AGENTS.md hard limit)', () => {
  it('never leaks session title, repo, waitingFor, error, or agentNote into notifications, deduplicates consecutive prompts, and ignores turn completions', () => {
    expect(buildZeroContentNotification(0)).toBeUndefined();
    expect(buildZeroContentNotification(1)).toEqual({
      title: 'Superspace',
      body: 'An agent needs your input',
      tag: 'superspace-needs-you',
    });
    expect(buildZeroContentNotification(3)).toEqual({
      title: 'Superspace',
      body: '3 agents need your input',
      tag: 'superspace-needs-you',
    });

    const fired: Array<{ title: string; body?: string; tag?: string }> = [];
    const prevNotif = (globalThis as any).Notification;
    class FakeNotification {
      static permission = 'granted';
      onclick: (() => void) | null = null;
      constructor(title: string, opts?: { body?: string; tag?: string }) {
        fired.push({ title, body: opts?.body, tag: opts?.tag });
      }
      close() {}
    }
    (globalThis as any).Notification = FakeNotification;
    try {
      const openSpy = vi.fn();
      const watch = watcher(openSpy);

      const secretSession = makeSession({
        id: 's-secret',
        title: 'SECRET-PROMPT-API-KEY-123',
        project: { key: '/secret/repo', name: 'SECRET-REPO', path: '/secret/repo' },
        status: 'working',
      });
      // First snapshot sets baseline (no alert)
      watch([secretSession], '');
      expect(fired).toHaveLength(0);

      // Ordinary turn completion (working -> idle) must NOT notify
      watch([{ ...secretSession, status: 'idle' }], '');
      expect(fired).toHaveLength(0);

      // First permission prompt fires zero-content alert
      watch([
        {
          ...secretSession,
          status: 'waiting',
          attention: 'approval',
          waitingFor: 'SECRET-WAIT-TEXT',
          error: 'SECRET-ERROR',
          pendingCount: 1,
          pendingVersion: 'req1:rev1:0',
        },
      ], '');
      expect(fired).toHaveLength(1);
      expect(fired[0]).toEqual({
        title: 'Superspace',
        body: 'An agent needs your input',
        tag: 'superspace-needs-you',
      });
      const serialized = JSON.stringify(fired[0]);
      expect(serialized).not.toContain('SECRET');

      // Same pendingVersion does NOT re-fire
      watch([
        {
          ...secretSession,
          status: 'waiting',
          attention: 'approval',
          pendingCount: 1,
          pendingVersion: 'req1:rev1:0',
        },
      ], '');
      expect(fired).toHaveLength(1);

      // Consecutive second permission prompt (same wording, new pendingVersion) DOES fire!
      watch([
        {
          ...secretSession,
          status: 'waiting',
          attention: 'approval',
          pendingCount: 1,
          pendingVersion: 'req2:rev2:0',
        },
      ], '');
      expect(fired).toHaveLength(2);
    } finally {
      (globalThis as any).Notification = prevNotif;
    }
  });
});

describe('Phone triage static safety, accessibility & SoftBoxMask guardrails', () => {
  it('never introduces an Approve-all / Allow-all action and preserves 44px touch targets, safe areas, reduced-transparency system-light parity, and SoftBoxMask selectors', () => {
    const triageTsx = readFileSync(join(process.cwd(), 'web/src/construct/TriageQueue.tsx'), 'utf8');
    const liveTsx = readFileSync(join(process.cwd(), 'web/src/Live.tsx'), 'utf8');
    const triageCss = readFileSync(join(process.cwd(), 'web/src/construct/triage.css'), 'utf8');
    const liveCss = readFileSync(join(process.cwd(), 'web/src/styles/live.css'), 'utf8');
    const orbitalCss = readFileSync(join(process.cwd(), 'web/src/construct/orbitalHud.css'), 'utf8');
    const softMaskTs = readFileSync(join(process.cwd(), 'web/src/construct/softBoxMask.ts'), 'utf8');

    const stripComments = (src: string) => src.replace(/\/\*[\s\S]*?\*\//g, '').replace(/\/\/.*$/gm, '');
    expect(stripComments(triageTsx)).not.toMatch(/(approve|allow)\s+all/i);
    expect(stripComments(liveTsx)).not.toMatch(/(approve|allow)\s+all/i);
    expect(triageCss).toContain('min-height: 44px');
    expect(triageCss).toContain('env(safe-area-inset-top)');
    expect(triageCss).toContain('env(safe-area-inset-bottom)');
    expect(triageCss).toContain('prefers-reduced-motion: reduce');
    expect(liveCss).toMatch(/@media\s*\(pointer:\s*coarse\)[\s\S]*min-height:\s*44px/);
    expect(orbitalCss).toContain('env(safe-area-inset-top)');
    expect(orbitalCss).toContain('min-height: calc(52px + env(safe-area-inset-top))');
    expect(orbitalCss).toMatch(/@media\s*\(prefers-reduced-transparency:\s*reduce\)[\s\S]*@media\s*\(prefers-color-scheme:\s*light\)/);
    expect(softMaskTs).toContain('.triage-head');
    expect(softMaskTs).toContain('.triage-card');
  });
});
