import { EventEmitter } from 'node:events';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { acpRedactLog, redactStructuredSecrets } from '../server/acpState.ts';
import { codexItemToEntries } from '../server/codexEntries.ts';
import { Db } from '../server/db.ts';
import { DriveError } from '../server/driver.ts';
import { GoalEngine } from '../server/goals.ts';
import { Messaging } from '../server/messaging.ts';
import { MAX_BATCHED_SUMMARY_CHARS, MissionEngine, REPEATABLE_TOOLS } from '../server/missions.ts';
import { TOOL_SPECS, superspaceTools, type ToolAnswer } from '../server/agentTools.ts';
import { SUPERSPACE_TOOLS, sanitizeModelId, type BackendId, type LiveState, type PermissionMode } from '../shared/types.ts';

const tempDirs: string[] = [];
afterEach(() => {
  while (tempDirs.length) rmSync(tempDirs.pop()!, { recursive: true, force: true });
});

interface MockSession {
  id: string;
  cwd: string;
  title: string;
  backend?: BackendId;
  parent?: string;
  reviewOf?: string;
  worktree?: boolean;
  createdAt: number;
  settings: { permissionMode: PermissionMode; model?: string; effort?: 'low' | 'medium' | 'high' | 'max' };
  live: LiveState;
  lastTurn: { at?: number; reply?: string; oskarAt?: number };
  clientId?: string;
}

class MockDriver extends EventEmitter {
  sessions = new Map<string, MockSession>();
  sent: Array<{ id: string; text: string; by: string; cid?: string }> = [];
  stopped: Array<{ id: string; by: string }> = [];
  answers = new Map<string, ToolAnswer>();
  waitingCalls = new Map<string, Set<string>>();
  failNextStart?: Error;
  failNextPostRegisterStart?: Error;
  failNextStop?: Error;
  slowStop = false;
  unavailableIds = new Set<string>();
  deliveryOverrides = new Map<string, 'read' | 'unread' | 'lost' | 'unknown'>();
  onStartBeforeWriteHook?: () => void;
  private seq = 0;

  add(s: Omit<Partial<MockSession>, 'live'> & { id: string; live?: Partial<LiveState> }): MockSession {
    const settings = { permissionMode: 'default' as PermissionMode, ...(s.settings ?? {}) };
    const full: MockSession = {
      cwd: '/tmp/repo',
      title: s.title ?? s.id,
      createdAt: s.createdAt ?? Date.now(),
      ...s,
      settings,
      live: {
        phase: 'idle',
        pending: [],
        settings,
        ...(s.live ?? {}),
      },
      lastTurn: s.lastTurn ?? {},
    };
    this.sessions.set(full.id, full);
    return full;
  }

  ids(): string[] {
    return [...this.sessions.keys()];
  }
  has(id: string): boolean {
    return this.sessions.has(id);
  }
  unavailable(id?: string): boolean {
    return id ? this.unavailableIds.has(id) : false;
  }
  meta(id: string) {
    return this.sessions.get(id);
  }
  live(id: string) {
    return this.sessions.get(id)?.live;
  }
  lastTurn(id: string) {
    return this.sessions.get(id)?.lastTurn ?? {};
  }
  delivery(id?: string, cid?: string): 'read' | 'unread' | 'lost' | 'unknown' {
    if (id && cid && this.deliveryOverrides.has(`${id}:${cid}`)) {
      return this.deliveryOverrides.get(`${id}:${cid}`)!;
    }
    return 'read';
  }
  startedBy(clientId: string) {
    for (const s of this.sessions.values()) {
      if (s.clientId === clientId) return s;
    }
    return undefined;
  }
  toolCallWaiting(caller: string, callId: string): boolean {
    return this.waitingCalls.get(caller)?.has(callId) ?? true;
  }
  toolCalls(): Array<{ id: string; tool: string; args: Record<string, unknown>; t: number }> {
    return [];
  }
  async toolResult(caller: string, callId: string, answer: ToolAnswer): Promise<void> {
    this.waitingCalls.get(caller)?.delete(callId);
    this.answers.set(`${caller}:${callId}`, answer);
  }
  async start(opts: any): Promise<string> {
    if (this.failNextStart) {
      const err = this.failNextStart;
      this.failNextStart = undefined;
      throw err;
    }
    this.onStartBeforeWriteHook?.();
    opts.assertBeforeWrite?.();
    const id = `child-${++this.seq}-0000-0000-0000-000000000000`;
    this.add({
      id,
      cwd: opts.cwd,
      title: opts.title ?? id,
      backend: opts.backend,
      parent: opts.parent,
      worktree: opts.worktree,
      clientId: opts.clientId,
      settings: opts.settings,
      live: { phase: 'working', pending: [], permissionMode: opts.settings?.permissionMode, model: opts.settings?.model },
    });
    opts.onRegistered?.(id);
    if (this.failNextPostRegisterStart) {
      const err = this.failNextPostRegisterStart;
      this.failNextPostRegisterStart = undefined;
      throw err;
    }
    return id;
  }
  async send(id: string, text: string, by: string, cid?: string, _att?: unknown, opts?: any): Promise<void> {
    opts?.assertBeforeWrite?.();
    const s = this.sessions.get(id);
    if (s && opts?.assertTargetMode) {
      opts.assertTargetMode(s.live.permissionMode ?? s.settings.permissionMode);
    }
    this.sent.push({ id, text, by, cid });
  }
  async stop(id: string, by: string, opts?: { assertBeforeWrite?: () => void; strict?: boolean; onDispatching?: () => void; onDispatched?: () => void }): Promise<boolean> {
    opts?.assertBeforeWrite?.();
    if (this.failNextStop) {
      const err = this.failNextStop;
      this.failNextStop = undefined;
      throw err;
    }
    const s = this.sessions.get(id);
    if (s?.live.phase === 'exited') {
      opts?.onDispatched?.();
      return true;
    }
    opts?.onDispatching?.();
    this.stopped.push({ id, by });
    opts?.onDispatched?.();
    if (this.slowStop) {
      return false;
    }
    if (s) s.live = { ...s.live, phase: 'exited' };
    return true;
  }
}

async function invokeTool(driver: MockDriver, messaging: Messaging, caller: string, tool: string, args: Record<string, unknown>, callId = `tc-${Math.random().toString(36).slice(2)}`): Promise<ToolAnswer> {
  if (!driver.waitingCalls.has(caller)) driver.waitingCalls.set(caller, new Set());
  driver.waitingCalls.get(caller)!.add(callId);
  driver.emit('tool-call', caller, { id: callId, tool, args, t: Date.now() });
  const deadline = Date.now() + 2000;
  while (Date.now() < deadline) {
    const ans = driver.answers.get(`${caller}:${callId}`);
    if (ans) return ans;
    await new Promise((r) => setTimeout(r, 10));
  }
  throw new Error(`Timed out waiting for tool ${tool}`);
}

describe('Wave 2: Cross-model agent orchestration reliability & primitives', () => {
  it('registers list_backends & stop_session in SUPERSPACE_TOOLS, TOOL_SPECS, REPEATABLE_TOOLS, and Claude MCP adapter', async () => {
    expect(SUPERSPACE_TOOLS).toContain('list_backends');
    expect(SUPERSPACE_TOOLS).toContain('stop_session');
    expect(TOOL_SPECS.find((t) => t.name === 'list_backends')?.readOnly).toBe(true);
    expect(TOOL_SPECS.find((t) => t.name === 'stop_session')).toBeDefined();
    expect(REPEATABLE_TOOLS.has('list_backends')).toBe(true);
    expect(REPEATABLE_TOOLS.has('stop_session')).toBe(false);

    const seenCalls: Array<{ tool: string; args: Record<string, unknown> }> = [];
    const srv = superspaceTools(async (tool, args) => {
      seenCalls.push({ tool, args });
      return { text: 'ok' };
    });
    const callHandler = (srv.instance as any).server._requestHandlers.get('tools/call');
    const okBackends = await callHandler({ method: 'tools/call', params: { name: 'list_backends', arguments: {} } }, {});
    const okStop = await callHandler({ method: 'tools/call', params: { name: 'stop_session', arguments: { id: 'c1' } } }, {});
    // Must-Fix #1: Claude MCP SDK must forward `permissionMode` (not strip it) so the host rejects misspelled downgrades!
    const permStart = await callHandler(
      { method: 'tools/call', params: { name: 'start_session', arguments: { brief: 'audit', permissionMode: 'plan' } } },
      {},
    );
    expect(okBackends.isError).toBeUndefined();
    expect(okStop.isError).toBeUndefined();
    expect(permStart.isError).toBeUndefined();
    expect(seenCalls.map((c) => c.tool)).toEqual(['list_backends', 'stop_session', 'start_session']);
    expect(seenCalls[2]!.args.permissionMode).toBe('plan');

    // Must-Fix #2 + Nice-to-Have #1: ACP log/item redaction scrubs JSON-encoded secrets in `output`/`rawOutput`
    // while preserving ordinary multiline JavaScript/Swift functions ending in `}`.
    const redactedLog = acpRedactLog({
      t: 1,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { rawOutput: '{"token":"FAKE-canary-secret"}' } } },
    });
    expect(redactedLog).not.toContain('FAKE-canary-secret');
    expect(redactedLog).toContain('[redacted]');
    const safeCode = redactStructuredSecrets(
      { type: 'toolCall', output: 'function greet() {\n  return 42;\n}' },
      { scrubJsonStrings: true },
    ) as { output: string };
    expect(safeCode.output).toContain('function greet()');
    expect(safeCode.output).not.toContain('malformed structured output');
    // User prompts with inline JSON fragments must NEVER be mangled by tool-output JSON scrubbing.
    const userPromptLog = acpRedactLog({
      t: 2,
      dir: 'in',
      msg: {
        type: 'user',
        message: { role: 'user', content: [{ type: 'text', text: 'Please explain this object: {"a":1}' }] },
      },
    });
    expect(userPromptLog).toContain('Please explain this object');
    expect(userPromptLog).not.toContain('malformed structured output');
    // Historical Codex toolCall records without mcpServer/hostTool also scrub JSON secrets on read.
    const codexHist = codexItemToEntries({
      t: Date.now(),
      item: { id: 'tc-hist-1', type: 'toolCall', name: 'custom_tool', input: {}, output: '{"token":"FAKE-hist-secret"}' },
    });
    const histResult = codexHist.find((e) => e.kind === 'tool-result');
    expect(histResult && histResult.kind === 'tool-result' ? histResult.text : '').not.toContain('FAKE-hist-secret');
    expect(histResult && histResult.kind === 'tool-result' ? histResult.text : '').toContain('[redacted]');
  });

  it('enforces monotone-downgrade permissionMode on start_session (including live downgrade ceiling) and auto-starts ready linked tasks', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-w2-'));
    tempDirs.push(dir);
    const db = new Db(join(dir, 'superspace.db'));
    const missions = new MissionEngine(db);
    const driver = new MockDriver();
    const parent = driver.add({
      id: 'parent-1',
      cwd: dir,
      backend: 'claude',
      settings: { permissionMode: 'super', model: 'claude-opus-4-6' },
      live: { phase: 'idle', pending: [], permissionMode: 'super' },
    });
    const messaging = new Messaging(driver as any, { db, missions });
    await messaging.load();
    messaging.start();

    try {
      // 1. Valid downgrade super -> plan + ready pending task auto-transitions to in_progress.
      const readyTask = missions.createTask({ title: 'Audit module' });
      expect(readyTask.status).toBe('pending');
      const okDowngrade = await invokeTool(driver, messaging, parent.id, 'start_session', {
        brief: 'Audit read-only',
        title: 'Read-only auditor',
        backend: 'codex',
        mode: 'plan',
        taskId: readyTask.id,
      });
      expect(okDowngrade.error).toBeUndefined();
      const child1 = [...driver.sessions.values()].find((s) => s.title === 'Read-only auditor')!;
      expect(child1.settings.permissionMode).toBe('plan');
      expect(missions.getTask(readyTask.id)?.status).toBe('in_progress');
      expect(missions.getTask(readyTask.id)?.ownerSession).toBe(child1.id);

      // 2. Blocked pending task (unmet dep) stays pending while still linking ownerSession.
      const blockedTask = missions.createTask({ title: 'Merge after audit', dependsOn: [readyTask.id] });
      const okBlocked = await invokeTool(driver, messaging, parent.id, 'start_session', {
        brief: 'Prep merge',
        title: 'Prep worker',
        taskId: blockedTask.id,
      });
      expect(okBlocked.error).toBeUndefined();
      const child2 = [...driver.sessions.values()].find((s) => s.title === 'Prep worker')!;
      expect(missions.getTask(blockedTask.id)?.status).toBe('pending');
      expect(missions.getTask(blockedTask.id)?.ownerSession).toBe(child2.id);

      // 3. Invalid / forbidden mode (bypassPermissions) fails closed.
      const badBypass = await invokeTool(driver, messaging, parent.id, 'start_session', {
        brief: 'Try bypass',
        mode: 'bypassPermissions',
      });
      expect(badBypass.error).toBe(true);
      expect(badBypass.text).toMatch(/Unknown mode/);

      // 4. Live downgrade on parent (persisted super, live default) blocks spawning acceptEdits or super.
      parent.live = { ...parent.live, permissionMode: 'default' };
      const blockedEsc = await invokeTool(driver, messaging, parent.id, 'start_session', {
        brief: 'Try escalation',
        mode: 'acceptEdits',
      });
      expect(blockedEsc.error).toBe(true);
      expect(blockedEsc.text).toMatch(/broader permissions/);
    } finally {
      messaging.close();
      db.close();
    }
  });

  it('supports filtered list_sessions with safe metadata, PII-free list_backends, and direct-child-only stop_session', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-w2-list-'));
    tempDirs.push(dir);
    const db = new Db(join(dir, 'superspace.db'));
    const missions = new MissionEngine(db);
    const driver = new MockDriver();
    const hidden = new Set<string>(['archived-1']);

    const parent = driver.add({
      id: 'parent-aaaa-0000',
      cwd: dir,
      backend: 'claude',
      settings: { permissionMode: 'acceptEdits', model: 'claude-sonnet-4-6' },
      live: { phase: 'idle', pending: [], permissionMode: 'acceptEdits', model: 'claude-sonnet-4-6' },
    });
    const childWork = driver.add({
      id: 'child-1111-0000',
      cwd: dir,
      backend: 'codex',
      parent: parent.id,
      worktree: true,
      settings: { permissionMode: 'default', model: 'gpt-5.4' },
      live: { phase: 'working', pending: [], permissionMode: 'default', model: 'gpt-5.4' },
    });
    const grandchild = driver.add({
      id: 'grand-2222-0000',
      cwd: dir,
      backend: 'antigravity',
      parent: childWork.id,
      settings: { permissionMode: 'default' },
      live: { phase: 'idle', pending: [] },
    });
    const sibling = driver.add({
      id: 'sibl-3333-0000',
      cwd: dir,
      backend: 'codex',
      settings: { permissionMode: 'default' },
      live: { phase: 'idle', pending: [] },
    });
    const review = driver.add({
      id: 'rev-4444-0000',
      cwd: dir,
      backend: 'codex',
      parent: parent.id,
      reviewOf: parent.id,
      settings: { permissionMode: 'plan' },
      live: { phase: 'working', pending: [] },
    });
    driver.add({ id: 'archived-1', cwd: dir, backend: 'claude', parent: parent.id });
    driver.add({ id: 'child-of-archived', cwd: dir, backend: 'codex', parent: 'archived-1', live: { phase: 'idle', pending: [] } });

    const messaging = new Messaging(driver as any, {
      db,
      missions,
      hidden: (id) => hidden.has(id),
      listBackends: async () => [
        {
          id: 'claude',
          label: 'Claude Code',
          ready: true,
          models: [
            { value: 'claude-opus-4-6', label: 'Opus 4.6' },
            { value: 'user@private.example.com', label: 'Bad Email' },
            { value: '/Users/oskar/secret', label: 'Bad Path' },
          ],
        },
        { id: 'codex', label: 'Codex', ready: true, models: [{ value: 'gpt-5.4', label: 'GPT-5.4' }] },
        { id: 'antigravity', label: 'Antigravity', ready: false, models: [{ value: 'gemini-3-pro', label: 'Gemini 3 Pro' }] },
      ],
    });
    await messaging.load();
    messaging.start();

    try {
      // Filtered list_sessions: parent:'mine', status:'working', backend:'codex'
      const filtered = await invokeTool(driver, messaging, parent.id, 'list_sessions', { parent: 'mine', status: 'working', backend: 'codex' });
      expect(filtered.error).toBeUndefined();
      expect(filtered.text).toContain(`${childWork.id} [codex]`);
      expect(filtered.text).toContain('mode default; model gpt-5.4; worktree');
      expect(filtered.text).not.toContain(grandchild.id);
      expect(filtered.text).not.toContain(sibling.id);
      expect(filtered.text).not.toContain(review.id);
      expect(filtered.text).not.toContain('archived-1');

      // Hidden parent cannot be filtered by and never leaks through descendant lineage
      const byHiddenParent = await invokeTool(driver, messaging, parent.id, 'list_sessions', { parent: 'archived-1' });
      expect(byHiddenParent.error).toBeUndefined();
      expect(byHiddenParent.text).toContain('(No matching Superspace sessions.)');
      const allVisible = await invokeTool(driver, messaging, parent.id, 'list_sessions', {});
      expect(allVisible.text).toContain('child-of-archived');
      expect(allVisible.text).not.toContain('archived-1');

      // Invalid filter refused
      const badFilter = await invokeTool(driver, messaging, parent.id, 'list_sessions', { status: 'bogus' });
      expect(badFilter.error).toBe(true);

      // list_backends is PII-free and omits unsafe model IDs (emails / paths)
      const backendsRes = await invokeTool(driver, messaging, parent.id, 'list_backends', {});
      expect(backendsRes.error).toBeUndefined();
      expect(backendsRes.text).toContain('claude (Claude Code): ready; models: claude-opus-4-6');
      expect(backendsRes.text).not.toContain('user@private.example.com');
      expect(backendsRes.text).not.toContain('/Users/oskar/secret');
      expect(backendsRes.text).toContain('codex (Codex): ready; models: gpt-5.4');
      expect(backendsRes.text).toContain('antigravity (Antigravity): not ready');

      // Strict additionalProperties: false and non-object container enforcement at host boundary
      const extraBackendArg = await invokeTool(driver, messaging, parent.id, 'list_backends', { extra: true });
      expect(extraBackendArg.error).toBe(true);
      const arrBackendArg = await invokeTool(driver, messaging, parent.id, 'list_backends', [] as any);
      expect(arrBackendArg.error).toBe(true);
      const arrListArg = await invokeTool(driver, messaging, parent.id, 'list_sessions', [] as any);
      expect(arrListArg.error).toBe(true);
      const extraStopArg = await invokeTool(driver, messaging, parent.id, 'stop_session', { id: childWork.id, force: true });
      expect(extraStopArg.error).toBe(true);

      // stop_session rejects non-string id (e.g., array coercion) cleanly
      const badArrayId = await invokeTool(driver, messaging, parent.id, 'stop_session', { id: [childWork.id] });
      expect(badArrayId.error).toBe(true);
      expect(driver.stopped.length).toBe(0);

      // stop_session refuses self, sibling, grandchild, reviewOf, archived child, higher-privilege child, and unknown with IDENTICAL generic message (zero existence oracle)
      const expectedGeneric = 'You can only stop direct child sessions that you started.';
      for (const badId of [parent.id, sibling.id, grandchild.id, review.id, 'archived-1', 'nonexistent-9999']) {
        const res = await invokeTool(driver, messaging, parent.id, 'stop_session', { id: badId });
        expect(res.error).toBe(true);
        expect(res.text).toBe(expectedGeneric);
      }

      // stop_session refuses if child was elevated above caller's mode (persisted OR live) with the SAME generic message
      childWork.settings.permissionMode = 'super';
      childWork.live.permissionMode = 'default';
      const privRes = await invokeTool(driver, messaging, parent.id, 'stop_session', { id: childWork.id });
      expect(privRes.error).toBe(true);
      expect(privRes.text).toBe(expectedGeneric);
      expect(driver.stopped.length).toBe(0);

      // stop_session succeeds on direct child with <= permissions, and is idempotent when already exited
      childWork.settings.permissionMode = 'default';
      childWork.live.permissionMode = 'default';
      const stopOk = await invokeTool(driver, messaging, parent.id, 'stop_session', { id: childWork.id, reason: 'Superseded' });
      expect(stopOk.error).toBeUndefined();
      expect(driver.stopped).toEqual([{ id: childWork.id, by: `session ${parent.id}` }]);

      const stopAgain = await invokeTool(driver, messaging, parent.id, 'stop_session', { id: childWork.id });
      expect(stopAgain.error).toBeUndefined();
      expect(stopAgain.text).toContain('already ended');
      expect(driver.stopped.length).toBe(1);
    } finally {
      messaging.close();
      db.close();
    }
  });

  it('preserves full 2400-char cohort summary, separates turn vs needs-you notices, and flushes cohorts on blocker, launch failure, and stop_session', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-w2-cohort-'));
    tempDirs.push(dir);
    const db = new Db(join(dir, 'superspace.db'));
    const missions = new MissionEngine(db);
    const driver = new MockDriver();

    const parent = driver.add({
      id: 'p-coh-1',
      cwd: dir,
      backend: 'claude',
      settings: { permissionMode: 'default' },
      live: { phase: 'working', pending: [] },
    });
    const messaging = new Messaging(driver as any, { db, missions });
    await messaging.load();
    messaging.start();

    try {
      // Scenario A: Large cohort summary (> 1500 chars, <= 2400 chars) is NOT truncated at 1500 in agent_mail.
      missions.sealCohort('coh-big', parent.id, 5);
      for (let i = 1; i <= 5; i++) {
        const cid = `c-big-${i}`;
        driver.add({ id: cid, cwd: dir, parent: parent.id, createdAt: Date.now() - 1000 });
        missions.registerCohortMember('coh-big', parent.id, cid);
        const s = driver.sessions.get(cid)!;
        s.lastTurn = { at: Date.now() + i * 10, reply: `Worker ${i} summary: ` + 'x'.repeat(340) + ` END_MARKER_${i}` };
        driver.emit('change', cid);
      }
      const bigMail = db.sql
        .prepare("SELECT body FROM agent_mail WHERE to_session = ? AND kind = 'notice' AND event = 'turn'")
        .all(parent.id) as Array<{ body: string }>;
      expect(bigMail.length).toBe(1);
      expect(bigMail[0]!.body.length).toBeGreaterThan(1650);
      expect(bigMail[0]!.body).toContain('END_MARKER_5');
      expect(bigMail[0]!.body.length).toBeLessThanOrEqual(MAX_BATCHED_SUMMARY_CHARS + 120);
      db.sql.prepare('DELETE FROM agent_mail').run();

      // Scenario B: Cohort child 1 settles, child 2 hits a blocker -> BOTH `needs-you` AND batched `turn` cohort settlement coexist!
      missions.sealCohort('coh-blk', parent.id, 2);
      const c1 = driver.add({ id: 'c-blk-1', cwd: dir, parent: parent.id, createdAt: Date.now() - 1000 });
      const c2 = driver.add({ id: 'c-blk-2', cwd: dir, parent: parent.id, createdAt: Date.now() - 1000 });
      missions.registerCohortMember('coh-blk', parent.id, c1.id);
      missions.registerCohortMember('coh-blk', parent.id, c2.id);
      c1.lastTurn = { at: Date.now() + 100, reply: 'First child complete' };
      driver.emit('change', c1.id);
      // Child 2 hits a permission prompt (blocker) -> releases from cohort, settling the entire cohort.
      c2.live = {
        ...c2.live,
        pending: [{ requestId: 'p1', kind: 'permission', toolName: 'Bash', input: {}, since: Date.now() }],
      };
      driver.emit('change', c2.id);
      const blkNotices = db.sql
        .prepare("SELECT event, body FROM agent_mail WHERE to_session = ? AND kind = 'notice' ORDER BY event ASC")
        .all(parent.id) as Array<{ event: string; body: string }>;
      expect(blkNotices.map((n) => n.event)).toEqual(['needs-you', 'turn']);
      expect(blkNotices.find((n) => n.event === 'turn')?.body).toContain('First child complete');
      expect(blkNotices.find((n) => n.event === 'turn')?.body).toContain('Blocked — needs user');
      db.sql.prepare('DELETE FROM agent_mail').run();

      // Scenario D: Cohort child 1 settles, parent calls stop_session on child 2 -> flushes batchedSummary!
      const parentD = driver.add({
        id: 'p-coh-d',
        cwd: dir,
        backend: 'claude',
        settings: { permissionMode: 'default' },
        live: { phase: 'working', pending: [] },
      });
      missions.sealCohort('coh-stop', parentD.id, 2);
      const cs1 = driver.add({ id: 'c-stop-1', cwd: dir, parent: parentD.id, createdAt: Date.now() - 1000 });
      const cs2 = driver.add({ id: 'c-stop-2', cwd: dir, parent: parentD.id, createdAt: Date.now() - 1000, live: { phase: 'working', pending: [] } });
      missions.registerCohortMember('coh-stop', parentD.id, cs1.id);
      missions.registerCohortMember('coh-stop', parentD.id, cs2.id);
      cs1.lastTurn = { at: Date.now() + 300, reply: 'Sibling A done' };
      driver.emit('change', cs1.id);
      const stopRes = await invokeTool(driver, messaging, parentD.id, 'stop_session', { id: cs2.id, reason: 'No longer needed' });
      expect(stopRes.error).toBeUndefined();
      const stopNotices = db.sql
        .prepare("SELECT event, body FROM agent_mail WHERE to_session = ? AND kind = 'notice' AND event = 'turn'")
        .all(parentD.id) as Array<{ event: string; body: string }>;
      expect(stopNotices.length).toBe(1);
      expect(stopNotices[0]!.body).toContain('Sibling A done');
      expect(stopNotices[0]!.body).toContain('Stopped by parent: No longer needed');
    } finally {
      messaging.close();
      db.close();
    }
  });

  it('flushes settled cohort summary when a sibling fails to launch in start_session', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-w2-fail-'));
    tempDirs.push(dir);
    const db = new Db(join(dir, 'superspace.db'));
    const missions = new MissionEngine(db);
    const driver = new MockDriver();
    const parentC = driver.add({
      id: 'p-coh-c',
      cwd: dir,
      backend: 'claude',
      settings: { permissionMode: 'default' },
      live: { phase: 'working', pending: [] },
    });
    const messaging = new Messaging(driver as any, { db, missions });
    await messaging.load();
    messaging.start();

    try {
      const resLaunch1 = await invokeTool(driver, messaging, parentC.id, 'start_session', {
        brief: 'Worker 1',
        cohortId: 'coh-fail',
        cohortSize: 2,
      });
      expect(resLaunch1.error).toBeUndefined();
      const spawned1 = [...driver.sessions.values()].find((s) => s.parent === parentC.id && s.id.startsWith('child-'))!;
      spawned1.live = { ...spawned1.live, phase: 'idle' };
      spawned1.lastTurn = { at: Date.now() + 200, reply: 'Surviving worker done' };
      driver.emit('change', spawned1.id);

      driver.failNextStart = new Error('Simulated launch failure');
      const resLaunch2 = await invokeTool(driver, messaging, parentC.id, 'start_session', {
        brief: 'Worker 2 fails',
        cohortId: 'coh-fail',
        cohortSize: 2,
      });
      expect(resLaunch2.error).toBe(true);
      expect(resLaunch2.text).toContain('Simulated launch failure');

      const failNotices = db.sql
        .prepare("SELECT from_session, event, body FROM agent_mail WHERE to_session = ? AND kind = 'notice' AND event = 'turn'")
        .all(parentC.id) as Array<{ from_session: string; event: string; body: string }>;
      expect(failNotices.length).toBe(1);
      expect(failNotices[0]!.from_session).toBe(spawned1.id);
      expect(failNotices[0]!.body).toContain('Surviving worker done');

      // Retrying another launch failure on the already-settled cohort must NOT double-flush!
      driver.failNextStart = new Error('Simulated second failure');
      const resLaunch3 = await invokeTool(driver, messaging, parentC.id, 'start_session', {
        brief: 'Worker 3 fails after settlement',
        cohortId: 'coh-fail',
        cohortSize: 2,
      });
      expect(resLaunch3.error).toBe(true);
      const afterRetryNotices = db.sql
        .prepare("SELECT id FROM agent_mail WHERE to_session = ? AND kind = 'notice' AND event = 'turn'")
        .all(parentC.id) as Array<{ id: string }>;
      expect(afterRetryNotices.length).toBe(1);
    } finally {
      messaging.close();
      db.close();
    }
  });

  it('hardens mid-launch parent downgrade, refused cohort slots, cohort notice preservation, and stop mail draining', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-w2-hard-'));
    tempDirs.push(dir);
    const db = new Db(join(dir, 'superspace.db'));
    const missions = new MissionEngine(db);
    const driver = new MockDriver();
    const parent = driver.add({
      id: 'p-hard-1',
      cwd: dir,
      backend: 'claude',
      settings: { permissionMode: 'super' },
      live: { phase: 'working', pending: [], permissionMode: 'super' },
    });
    const messaging = new Messaging(driver as any, { db, missions });
    await messaging.load();
    messaging.start();

    try {
      // 1. Mid-launch parent downgrade is caught by assertBeforeWrite inside driver.start.
      driver.onStartBeforeWriteHook = () => {
        parent.live = { ...parent.live, permissionMode: 'plan' };
      };
      const downgraded = await invokeTool(driver, messaging, parent.id, 'start_session', {
        brief: 'Should be blocked mid-launch',
        mode: 'acceptEdits',
      });
      driver.onStartBeforeWriteHook = undefined;
      expect(downgraded.error).toBe(true);
      expect(downgraded.text).toMatch(/broader permissions/);

      // Restore parent mode to acceptEdits for remaining checks.
      parent.settings.permissionMode = 'acceptEdits';
      parent.live = { ...parent.live, permissionMode: 'acceptEdits' };

      // 2. Refused 2nd sibling launch on an already-owned cohort flushes the surviving settled member.
      const ok1 = await invokeTool(driver, messaging, parent.id, 'start_session', {
        brief: 'Worker A',
        cohortId: 'coh-refuse',
        cohortSize: 2,
      });
      expect(ok1.error).toBeUndefined();
      const workerA = [...driver.sessions.values()].find((s) => s.parent === parent.id && s.id.startsWith('child-'))!;
      workerA.live = { ...workerA.live, phase: 'idle' };
      workerA.lastTurn = { at: Date.now() + 100, reply: 'Worker A result' };
      driver.emit('change', workerA.id);
      const refused2 = await invokeTool(driver, messaging, parent.id, 'start_session', {
        brief: 'Worker B forbidden mode',
        cohortId: 'coh-refuse',
        cohortSize: 2,
        mode: 'super',
      });
      expect(refused2.error).toBe(true);
      expect(missions.hasUnsettledCohortForParent(parent.id)).toBe(false);
      const refuseNotices = db.sql
        .prepare("SELECT body, dedupe_key FROM agent_mail WHERE to_session = ? AND kind = 'notice' AND event = 'turn'")
        .all(parent.id) as Array<{ body: string; dedupe_key: string | null }>;
      expect(refuseNotices.length).toBe(1);
      expect(refuseNotices[0]!.dedupe_key).toBe('cohort:coh-refuse');
      expect(refuseNotices[0]!.body).toContain('Worker A result');

      // 3. Subsequent ordinary turn notice from workerA does NOT clobber the queued cohort summary!
      workerA.lastTurn = { at: Date.now() + 500, reply: 'Later ordinary reply' };
      driver.emit('change', workerA.id);
      const bothNotices = db.sql
        .prepare("SELECT body, dedupe_key FROM agent_mail WHERE to_session = ? AND kind = 'notice' AND event = 'turn'")
        .all(parent.id) as Array<{ body: string; dedupe_key: string | null }>;
      expect(bothNotices.length).toBe(2);
      expect(bothNotices.some((n) => n.dedupe_key === 'cohort:coh-refuse' && n.body.includes('Worker A result'))).toBe(true);
      expect(bothNotices.some((n) => n.dedupe_key === null && n.body.includes('Later ordinary reply'))).toBe(true);

      // 4. Failed stop preserves queued messages (never discards queued work on stop failure)!
      missions.sealCohort('coh-slow', parent.id, 1);
      const slowChild = driver.add({
        id: 'c-slow-1',
        cwd: dir,
        parent: parent.id,
        settings: { permissionMode: 'default' },
        live: { phase: 'working', pending: [], permissionMode: 'default' },
      });
      missions.registerCohortMember('coh-slow', parent.id, slowChild.id);
      const sendToSlow = await invokeTool(driver, messaging, parent.id, 'send_message', {
        to: slowChild.id,
        text: 'Old queued work that must survive a failed stop and be drained on successful stop',
      });
      expect(sendToSlow.error).toBeUndefined();

      driver.failNextStop = new Error('Simulated socket failure');
      const failStopRes = await invokeTool(driver, messaging, parent.id, 'stop_session', { id: slowChild.id, reason: 'Cancel' });
      expect(failStopRes.error).toBe(true);
      const preservedAfterFail = db.sql
        .prepare("SELECT id FROM agent_mail WHERE to_session = ? AND kind = 'message' AND state = 'queued'")
        .all(slowChild.id) as Array<{ id: string }>;
      expect(preservedAfterFail.length).toBe(1);

      // 5. Slow stop defers cohort settlement even across a final turn during shutdown, drains queued mail, and settles on confirmed exit!
      driver.slowStop = true;
      const slowRes = await invokeTool(driver, messaging, parent.id, 'stop_session', { id: slowChild.id, reason: 'Cancel' });
      driver.slowStop = false;
      expect(slowRes.error).toBeUndefined();
      expect(slowRes.text).toContain('shutting down');
      // A final turn arriving while still shutting down must NOT prematurely settle the cohort or lose the stop reason.
      slowChild.lastTurn = { at: Date.now() + 900, reply: 'Final shutdown output' };
      driver.emit('change', slowChild.id);
      expect(missions.hasUnsettledCohortForParent(parent.id)).toBe(true);
      // Queued message already drained after successful stop dispatch
      const leftForSlow = db.sql
        .prepare("SELECT id FROM agent_mail WHERE to_session = ? AND kind = 'message' AND state = 'queued'")
        .all(slowChild.id) as Array<{ id: string }>;
      expect(leftForSlow.length).toBe(0);

      // Now child actually exits -> cohort settles atomically with the stop reason and child is NEVER woken!
      slowChild.live = { ...slowChild.live, phase: 'exited' };
      driver.emit('change', slowChild.id);
      expect(missions.hasUnsettledCohortForParent(parent.id)).toBe(false);
      expect(driver.sent.filter((s) => s.id === slowChild.id).length).toBe(0);
      const slowCohortNotice = db.sql
        .prepare("SELECT body FROM agent_mail WHERE to_session = ? AND dedupe_key = 'cohort:coh-slow'")
        .all(parent.id) as Array<{ body: string }>;
      expect(slowCohortNotice.length).toBe(1);
      expect(slowCohortNotice[0]!.body).toContain('Stopped by parent: Cancel');

      // 6. High-volume ordinary notices (> 20) do NOT evict a queued cohort summary!
      for (let i = 1; i <= 24; i++) {
        const sid = `noisy-${i}`;
        driver.add({ id: sid, cwd: dir, parent: parent.id, createdAt: Date.now() - 1000, live: { phase: 'exited', pending: [] } });
        driver.sessions.get(sid)!.lastTurn = { at: Date.now() + 2000 + i, reply: `Noise ${i}` };
        driver.emit('change', sid);
      }
      const survivingCohort = db.sql
        .prepare("SELECT body FROM agent_mail WHERE to_session = ? AND dedupe_key = 'cohort:coh-slow'")
        .all(parent.id) as Array<{ body: string }>;
      expect(survivingCohort.length).toBe(1);

      // 7. Settled cohorts reject new members cleanly
      expect(() => missions.registerCohortMember('coh-slow', parent.id, 'late-child')).toThrow(/already settled/);

      // 8. Refused FIRST member of a 2-member cohort is accounted for so member 2 settles cleanly!
      const pFirst = driver.add({
        id: 'p-first-refuse',
        cwd: dir,
        backend: 'claude',
        settings: { permissionMode: 'default' },
        live: { phase: 'working', pending: [], permissionMode: 'default' },
      });
      const firstRefused = await invokeTool(driver, messaging, pFirst.id, 'start_session', {
        brief: 'Too broad mode on first member',
        cohortId: 'coh-first-refuse',
        cohortSize: 2,
        mode: 'super',
      });
      expect(firstRefused.error).toBe(true);
      const secondOk = await invokeTool(driver, messaging, pFirst.id, 'start_session', {
        brief: 'Valid second member',
        cohortId: 'coh-first-refuse',
        cohortSize: 2,
      });
      expect(secondOk.error).toBeUndefined();
      const secondWorker = [...driver.sessions.values()].find((s) => s.parent === pFirst.id)!;
      secondWorker.live = { ...secondWorker.live, phase: 'idle' };
      secondWorker.lastTurn = { at: Date.now() + 3000, reply: 'Second worker completed' };
      driver.emit('change', secondWorker.id);
      expect(missions.hasUnsettledCohortForParent(pFirst.id)).toBe(false);

      // 9. Ordinary child exit without a final turn settles its cohort cleanly!
      const pCrash = driver.add({
        id: 'p-crash-1',
        cwd: dir,
        backend: 'claude',
        settings: { permissionMode: 'default' },
        live: { phase: 'working', pending: [], permissionMode: 'default' },
      });
      missions.sealCohort('coh-crash', pCrash.id, 1);
      const crashChild = driver.add({
        id: 'c-crash-1',
        cwd: dir,
        parent: pCrash.id,
        live: { phase: 'working', pending: [] },
      });
      missions.registerCohortMember('coh-crash', pCrash.id, crashChild.id);
      crashChild.live = { ...crashChild.live, phase: 'exited' };
      driver.emit('change', crashChild.id);
      expect(missions.hasUnsettledCohortForParent(pCrash.id)).toBe(false);
      const crashNotices = db.sql
        .prepare("SELECT body FROM agent_mail WHERE to_session = ? AND dedupe_key = 'cohort:coh-crash'")
        .all(pCrash.id) as Array<{ body: string }>;
      expect(crashNotices.length).toBe(1);
      expect(crashNotices[0]!.body).toContain('Ended without a reply');
    } finally {
      messaging.close();
      db.close();
    }
  });

  it('handles post-registration prompt failure, unavailable parent persistence, and GoalEngine active-child + mailbox coordination', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-w2-goal-'));
    tempDirs.push(dir);
    const db = new Db(join(dir, 'superspace.db'));
    const missions = new MissionEngine(db);
    const driver = new MockDriver();
    const parent = driver.add({
      id: 'p-goal-1',
      cwd: dir,
      backend: 'claude',
      settings: { permissionMode: 'default' },
      live: { phase: 'working', pending: [], permissionMode: 'default' },
    });
    const messaging = new Messaging(driver as any, { db, missions });
    await messaging.load();
    messaging.start();

    try {
      // 1. Post-registration prompt failure on sibling 2 releases it from cohort so sibling 1 is never stranded.
      const r1 = await invokeTool(driver, messaging, parent.id, 'start_session', {
        brief: 'Worker 1',
        cohortId: 'coh-postreg',
        cohortSize: 2,
      });
      expect(r1.error).toBeUndefined();
      const w1 = [...driver.sessions.values()].find((s) => s.parent === parent.id)!;
      w1.live = { ...w1.live, phase: 'idle' };
      w1.lastTurn = { at: Date.now() + 100, reply: 'W1 finished' };
      driver.emit('change', w1.id);

      driver.failNextPostRegisterStart = new Error('Initial prompt send failed');
      const r2 = await invokeTool(driver, messaging, parent.id, 'start_session', {
        brief: 'Worker 2 fails after attach',
        cohortId: 'coh-postreg',
        cohortSize: 2,
      });
      expect(r2.error).toBe(true);
      expect(missions.hasUnsettledCohortForParent(parent.id)).toBe(false);
      const postRegNotices = db.sql
        .prepare("SELECT body FROM agent_mail WHERE to_session = ? AND dedupe_key = 'cohort:coh-postreg'")
        .all(parent.id) as Array<{ body: string }>;
      expect(postRegNotices.length).toBe(1);
      expect(postRegNotices[0]!.body).toContain('W1 finished');
      expect(postRegNotices[0]!.body).toContain('Launch failed');

      // 2. Temporarily unavailable parent still retains persisted cohort summary!
      const unavailParent = 'p-unavail-1';
      driver.unavailableIds.add(unavailParent);
      missions.sealCohort('coh-unavail', unavailParent, 1);
      const uChild = driver.add({ id: 'c-unavail-1', cwd: dir, parent: unavailParent, createdAt: Date.now() - 1000 });
      missions.registerCohortMember('coh-unavail', unavailParent, uChild.id);
      uChild.lastTurn = { at: Date.now() + 200, reply: 'Done while parent unavailable' };
      driver.emit('change', uChild.id);
      const unavailNotices = db.sql
        .prepare("SELECT body FROM agent_mail WHERE to_session = ? AND dedupe_key = 'cohort:coh-unavail'")
        .all(unavailParent) as Array<{ body: string }>;
      expect(unavailNotices.length).toBe(1);
      expect(unavailNotices[0]!.body).toContain('Done while parent unavailable');

      // 3. GoalEngine with active-child + mailbox awareness executes real assertBeforeWrite,
      //    rechecks mailbox arrival during fingerprinting, preserves exited resumeGoal, and respects child-exit ordering.
      const goalParent = driver.add({
        id: 'p-goal-real',
        cwd: dir,
        backend: 'claude',
        settings: { permissionMode: 'default' },
        live: { phase: 'idle', pending: [], permissionMode: 'default' },
      });

      const goalDispatches: string[] = [];
      let injectMailOnFingerprint = false;
      const goals = new GoalEngine({
        db,
        sendToSession: async (_sid, prompt, _cid, assertBeforeWrite) => {
          assertBeforeWrite?.();
          goalDispatches.push(prompt);
        },
        deliveryState: () => 'read',
        interruptSession: async () => {},
        sessionMeta: (sid) => driver.meta(sid) as any,
        sessionLive: (sid) => driver.live(sid),
        sessionLastTurn: (sid) => driver.lastTurn(sid),
        sessionNeedsHuman: () => false,
        sessionChecklist: () => undefined,
        progressFingerprint: async () => {
          if (injectMailOnFingerprint) {
            injectMailOnFingerprint = false;
            db.sql
              .prepare("INSERT INTO agent_mail (id, from_session, to_session, kind, event, title, body, at, state, cid, sent_at, dedupe_key) VALUES ('fp-mail-1', 'c-goal-work', ?, 'notice', 'turn', 'Worker', 'Done', ?, 'queued', NULL, NULL, NULL)")
              .run(goalParent.id, Date.now());
          }
          return `fp-${goalDispatches.length}-${Date.now()}`;
        },
        quotaStatus: () => 'ok',
        launchBlindAudit: async () => ({ auditorSessionId: 'aud-1', backend: 'codex' }),
        hasUnsettledWorkers: (sid, opts) => {
          if (missions.hasUnsettledCohortForParent(sid)) return true;
          const queuedMail = messaging.waiting(sid);
          if (queuedMail.length > 0) {
            const exitedExplicitResume =
              opts?.allowExitedResume === true &&
              driver.live(sid)?.phase === 'exited' &&
              queuedMail.every((m) => m.kind === 'notice');
            if (!exitedExplicitResume) return true;
          }
          for (const id of driver.ids()) {
            const m = driver.meta(id);
            if (!m || m.parent !== sid || m.reviewOf) continue;
            const ph = driver.live(id)?.phase;
            if (ph === 'working' || ph === 'starting') return true;
          }
          return false;
        },
      });
      // Create goal BEFORE spawning active child so initial guard passes cleanly!
      const goal = await goals.createGoal(
        goalParent.id,
        'main',
        { objective: 'Ship Wave 2', verification: 'All workers complete', maxTurns: 6 },
        'oskar',
      );
      expect(goal.status).toBe('active');
      expect(goalDispatches.length).toBe(1);

      const activeChild = driver.add({
        id: 'c-goal-work',
        cwd: dir,
        parent: goalParent.id,
        live: { phase: 'working', pending: [] },
      });
      driver.add({
        id: 'c-goal-review',
        cwd: dir,
        parent: goalParent.id,
        reviewOf: goalParent.id,
        live: { phase: 'working', pending: [] },
      });

      // Parent is idle, but activeChild is working -> GoalEngine must NOT dispatch a continuation turn!
      goalParent.lastTurn = { at: Date.now() + 50, reply: 'Spawned worker' };
      await goals.onSessionIdle(goalParent.id);
      expect(goalDispatches.length).toBe(1);

      // Child exits, AND mail arrives during async progressFingerprint -> reservation skips cleanly without incrementing turnsUsed!
      activeChild.live = { ...activeChild.live, phase: 'exited' };
      injectMailOnFingerprint = true;
      await goals.onSessionIdle(goalParent.id);
      expect(goalDispatches.length).toBe(1);
      expect(goals.getGoal(goal.id)?.turnsUsed).toBe(1);

      // Clear queued mail -> GoalEngine resumes cleanly even while reviewOf child is working!
      db.sql.prepare("DELETE FROM agent_mail WHERE id = 'fp-mail-1'").run();
      await goals.onSessionIdle(goalParent.id);
      expect(goalDispatches.length).toBe(2);

      // Explicit resumeGoal on an exited builder with a queued notice-only mail still dispatches (zero deadlock!)
      // while preserving the notice in agent_mail!
      goals.pauseGoal(goal.id, 'oskar');
      goalParent.live = { ...goalParent.live, phase: 'exited' };
      db.sql
        .prepare("INSERT INTO agent_mail (id, from_session, to_session, kind, event, title, body, at, state, cid, sent_at, dedupe_key) VALUES ('resume-notice-1', 'c-goal-work', ?, 'notice', 'turn', 'Worker', 'Preserved notice', ?, 'queued', NULL, NULL, NULL)")
        .run(goalParent.id, Date.now());
      await goals.resumeGoal(goal.id, 'oskar');
      expect(goalDispatches.length).toBe(3);
      expect(messaging.waiting(goalParent.id).length).toBe(1);

      // 4. Cohort notice survives unread -> lost transition (restored to 'queued' without auto-resuming exited parent)!
      const pLost = driver.add({
        id: 'p-lost-coh',
        cwd: dir,
        backend: 'claude',
        settings: { permissionMode: 'default' },
        live: { phase: 'idle', pending: [], permissionMode: 'default' },
      });
      missions.sealCohort('coh-lost-notice', pLost.id, 1);
      const cLost = driver.add({ id: 'c-lost-1', cwd: dir, parent: pLost.id, createdAt: Date.now() - 1000 });
      missions.registerCohortMember('coh-lost-notice', pLost.id, cLost.id);
      cLost.lastTurn = { at: Date.now() + 500, reply: 'Critical cohort result' };
      driver.emit('change', cLost.id);
      await new Promise((r) => setTimeout(r, 30));
      const deliveredCid = driver.sent.find((s) => s.id === pLost.id)?.cid;
      expect(deliveredCid).toBeTruthy();
      driver.deliveryOverrides.set(`${pLost.id}:${deliveredCid!}`, 'lost');
      pLost.live = { ...pLost.live, phase: 'exited' };
      const sentCountBeforeLost = driver.sent.filter((s) => s.id === pLost.id).length;
      driver.emit('change', pLost.id);
      const restored = db.sql
        .prepare("SELECT state, cid, body FROM agent_mail WHERE to_session = ? AND dedupe_key = 'cohort:coh-lost-notice'")
        .all(pLost.id) as Array<{ state: string; cid: string | null; body: string }>;
      expect(restored.length).toBe(1);
      expect(restored[0]!.state).toBe('queued');
      expect(restored[0]!.cid).toBeNull();
      expect(restored[0]!.body).toContain('Critical cohort result');
      expect(driver.sent.filter((s) => s.id === pLost.id).length).toBe(sentCountBeforeLost);

      // 5. Mutually exclusive attempt failure vs successful registration unwinds failed_count cleanly
      //    and enforces unique (cohort_id, attempt_key) across restarts!
      missions.sealCohort('coh-unwind', pLost.id, 2);
      missions.recordCohortLaunchFailed('coh-unwind', pLost.id, 'attempt-1');
      missions.registerCohortMember('coh-unwind', pLost.id, 'c-unw-1', 'attempt-1');
      const metaAfterUnwind = db.sql
        .prepare("SELECT failed_count FROM mission_cohort_meta WHERE cohort_id = 'coh-unwind'")
        .get() as { failed_count: number };
      expect(metaAfterUnwind.failed_count).toBe(0);
      expect(() => missions.registerCohortMember('coh-unwind', pLost.id, 'c-unw-dup', 'attempt-1')).toThrow(/already registered/);

      // 6. Safe-charset model sanitization rejects paths, emails, whitespace, and traversal while allowing current & future models.
      expect(sanitizeModelId('accounts/jane.smith', 'claude')).toBeUndefined();
      expect(sanitizeModelId('jane@example.com', 'codex')).toBeUndefined();
      expect(sanitizeModelId('../etc/passwd', 'antigravity')).toBeUndefined();
      expect(sanitizeModelId('bad model name', 'codex')).toBeUndefined();
      expect(sanitizeModelId('claude-opus-4-6[1m]', 'claude')).toBe('claude-opus-4-6[1m]');
      expect(sanitizeModelId('gpt-6.3-astra', 'codex')).toBe('gpt-6.3-astra');
      expect(sanitizeModelId('gemini-4-hydrogen', 'antigravity')).toBe('gemini-4-hydrogen');
      expect(sanitizeModelId('gemini-4-neon', 'antigravity')).toBe('gemini-4-neon');

      // 7. Strict start_session schema rejects unknown keys like permissionMode: 'plan' instead of inheriting parent mode.
      const strictParent = driver.add({
        id: 'p-strict-start',
        cwd: dir,
        backend: 'claude',
        settings: { permissionMode: 'auto' },
        live: { phase: 'working', pending: [], permissionMode: 'auto' },
      });
      const badKeyRes = await invokeTool(driver, messaging, strictParent.id, 'start_session', {
        brief: 'Read-only audit',
        permissionMode: 'plan',
      });
      expect(badKeyRes.error).toBe(true);
      expect(badKeyRes.text).toContain('Unexpected argument for start_session: permissionMode');

      // 8. Explicit resumeGoal preserves allow_exited_resume across active child settlement, and pre-write failure rolls back turns_used!
      const pResumeHold = driver.add({
        id: 'p-resume-hold',
        cwd: dir,
        backend: 'claude',
        settings: { permissionMode: 'default' },
        live: { phase: 'exited', pending: [], permissionMode: 'default' },
      });
      const cResumeHold = driver.add({
        id: 'c-resume-hold',
        cwd: dir,
        parent: pResumeHold.id,
        live: { phase: 'working', pending: [] },
      });
      let failPreWriteOnce = true;
      const resumeHoldDispatches: Array<{ cid: string; allowResume?: boolean }> = [];
      const holdGoals = new GoalEngine({
        db,
        sendToSession: async (_sid, _prompt, cid, assertBeforeWrite, opts) => {
          if (failPreWriteOnce) {
            failPreWriteOnce = false;
            // Simulate a concurrent worker becoming active right before socket write so assertBeforeWrite rejects!
            cResumeHold.live = { ...cResumeHold.live, phase: 'working' };
            assertBeforeWrite?.();
            throw new Error('should have rejected in assertBeforeWrite');
          }
          assertBeforeWrite?.();
          resumeHoldDispatches.push({ cid, allowResume: opts?.allowResume });
        },
        deliveryState: () => 'unknown',
        isStopPending: (sid) => messaging.hasPendingStop(sid),
        sessionMeta: (sid) => driver.meta(sid),
        sessionLive: (sid) => driver.live(sid),
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: (sid, opts) => {
          if (missions.hasUnsettledCohortForParent(sid)) return true;
          const queuedMail = messaging.waiting(sid);
          if (queuedMail.length > 0) {
            const phase = driver.live(sid)?.phase;
            const allowNoticeOnly =
              opts?.allowExitedResume === true &&
              (phase === 'exited' || phase === 'idle') &&
              queuedMail.every((m) => m.kind === 'notice');
            if (!allowNoticeOnly) return true;
          }
          for (const id of driver.ids()) {
            const m = driver.meta(id);
            if (!m || m.parent !== sid || m.reviewOf) continue;
            const ph = driver.live(id)?.phase;
            if (ph === 'working' || ph === 'starting') return true;
          }
          return false;
        },
        sessionChecklist: () => undefined,
        progressFingerprint: async () => `fp-${Date.now()}-${Math.random()}`,
        quotaStatus: () => 'ok',
        launchBlindAudit: async () => ({ auditorSessionId: 'unused', backend: 'codex' }),
      });

      const heldGoal = await holdGoals.createGoal(pResumeHold.id, 'main', { objective: 'Wait for worker', maxTurns: 1 }, 'oskar');
      expect(heldGoal.status).toBe('active');
      expect(heldGoal.turnsUsed).toBe(0);
      expect(holdGoals.hasPendingExitedResume(pResumeHold.id)).toBe(true);
      // Worker finishes, first attempt fails transport -> turnsUsed must roll back to 0 (not exhaust maxTurns: 1)!
      cResumeHold.live = { ...cResumeHold.live, phase: 'exited' };
      await holdGoals.onSessionIdle(pResumeHold.id);
      expect(holdGoals.getGoal(heldGoal.id)?.status).toBe('paused');
      expect(holdGoals.getGoal(heldGoal.id)?.turnsUsed).toBe(0);
      // Re-activate child, call resumeGoal while child is working -> intent persists until child finishes!
      cResumeHold.live = { ...cResumeHold.live, phase: 'working' };
      await holdGoals.resumeGoal(heldGoal.id, 'oskar');
      expect(holdGoals.hasPendingExitedResume(pResumeHold.id)).toBe(true);
      expect(resumeHoldDispatches.length).toBe(0);
      cResumeHold.live = { ...cResumeHold.live, phase: 'exited' };
      await holdGoals.onSessionIdle(pResumeHold.id);
      expect(resumeHoldDispatches.length).toBe(1);
      expect(resumeHoldDispatches[0]!.allowResume).toBe(true);
      expect(holdGoals.hasPendingExitedResume(pResumeHold.id)).toBe(false);
    } finally {
      messaging.close();
      db.close();
    }
  });

  it('hardens brief retry identity, compaction brief_confirmed, abandoned cohorts, corrective resume, and exited verification', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-w2-rec-'));
    tempDirs.push(dir);
    const db = new Db(join(dir, 'superspace.db'));
    const missions = new MissionEngine(db);
    const driver = new MockDriver();
    const messaging = new Messaging(driver as any, { db, missions });
    await messaging.load();
    messaging.start();

    try {
      // 1. Supported Antigravity Gemini 4 fixture models pass sanitizeModelId
      expect(sanitizeModelId('gemini-4-hydrogen', 'antigravity')).toBe('gemini-4-hydrogen');
      expect(sanitizeModelId('gemini-4-neon', 'antigravity')).toBe('gemini-4-neon');

      // 2. Uncertain post-write brief retry preserves original brief-cid across pre-write failure
      //    and does NOT create a parent watch that defeats cohort batching!
      const pCohort = driver.add({
        id: 'p-rec-cohort',
        cwd: dir,
        backend: 'claude',
        settings: { permissionMode: 'default' },
        live: { phase: 'working', pending: [], permissionMode: 'default' },
      });
      driver.failNextPostRegisterStart = new DriveError(502, 'socket reset after write', { beforeWrite: false });
      const resW1 = await invokeTool(driver, messaging, pCohort.id, 'start_session', {
        brief: 'Worker 1 uncertain',
        cohortId: 'coh-brief-retry',
        cohortSize: 2,
      });
      expect(resW1.error).toBe(true);
      const w1 = [...driver.sessions.values()].find((s) => s.parent === pCohort.id)!;
      const briefMail = db.sql
        .prepare('SELECT id, cid, dedupe_key FROM agent_mail WHERE to_session = ? AND id = ?')
        .get(w1.id, `brief:${w1.id}`) as { id: string; cid: string | null; dedupe_key: string | null } | undefined;
      expect(briefMail?.dedupe_key).toBe(`brief-cid:${w1.clientId}`);
      const originKey = briefMail!.cid!;

      // Simulate pre-write failure clearing cid, then retry delivering under the EXACT original key!
      driver.deliveryOverrides.set(`${w1.id}:${originKey}`, 'unknown');
      db.sql.prepare("UPDATE agent_mail SET cid = NULL, sent_at = NULL WHERE id = ?").run(`brief:${w1.id}`);
      w1.live = { ...w1.live, phase: 'idle' };
      const sentCids: string[] = [];
      const origSend = driver.send.bind(driver);
      driver.send = async (id: string, text: string, by?: string, clientId?: string, _att?: unknown, opts?: any) => {
        if (id === w1.id && clientId) sentCids.push(clientId);
        return origSend(id, text, by ?? 'superspace', clientId, _att, opts);
      };
      await (messaging as any).pump(w1.id);
      expect(sentCids).toEqual([originKey]);
      // Must NOT have created a parent reply watch that would fire before sibling 2 finishes!
      const watches = db.sql.prepare('SELECT * FROM agent_watches WHERE target = ?').all(w1.id);
      expect(watches.length).toBe(0);

      // Worker 1 reads originKey & finishes -> cohort still waits for worker 2 (0 individual turn notices!)
      driver.deliveryOverrides.set(`${w1.id}:${originKey}`, 'read');
      w1.lastTurn = { at: Date.now() + 500, reply: 'W1 done' };
      driver.emit('change', w1.id);
      const prematureNotices = db.sql.prepare('SELECT * FROM agent_mail WHERE to_session = ?').all(pCohort.id);
      expect(prematureNotices.length).toBe(0);

      // 3. Abandoned unlaunched second slot reconciles when parent goes idle with no waiting start_session!
      pCohort.live = { ...pCohort.live, phase: 'idle' };
      driver.emit('change', pCohort.id);
      expect(missions.hasUnsettledCohortForParent(pCohort.id)).toBe(false);
      const settledNotices = db.sql
        .prepare("SELECT body FROM agent_mail WHERE to_session = ? AND dedupe_key = 'cohort:coh-brief-retry'")
        .all(pCohort.id) as Array<{ body: string }>;
      expect(settledNotices.length).toBe(1);
      expect(settledNotices[0]!.body).toContain('W1 done');

      // 4. Exited child with unresolved brief retry deletes the brief row upon terminal cohort settlement!
      const pExit = driver.add({
        id: 'p-rec-exit',
        cwd: dir,
        backend: 'claude',
        settings: { permissionMode: 'default' },
        live: { phase: 'working', pending: [], permissionMode: 'default' },
      });
      driver.failNextPostRegisterStart = new DriveError(502, 'socket reset after write', { beforeWrite: false });
      await invokeTool(driver, messaging, pExit.id, 'start_session', {
        brief: 'Worker exits immediately',
        cohortId: 'coh-exit-brief',
        cohortSize: 1,
      });
      const wExit = [...driver.sessions.values()].find((s) => s.parent === pExit.id)!;
      wExit.live = { ...wExit.live, phase: 'exited' };
      driver.emit('change', wExit.id);
      expect(missions.hasUnsettledCohortForParent(pExit.id)).toBe(false);
      const remainingBriefs = db.sql.prepare('SELECT * FROM agent_mail WHERE to_session = ?').all(wExit.id);
      expect(remainingBriefs.length).toBe(0);

      // 5. Log compaction (delivery -> 'unknown' after first confirmed turn) still notifies parent on turn 2!
      const pCompact = driver.add({
        id: 'p-compact',
        cwd: dir,
        backend: 'claude',
        live: { phase: 'idle', pending: [] },
      });
      const cCompact = driver.add({
        id: 'c-compact',
        cwd: dir,
        parent: pCompact.id,
        clientId: 'cid-compact-1',
        createdAt: Date.now() - 1000,
        live: { phase: 'idle', pending: [] },
      });
      driver.deliveryOverrides.set(`${cCompact.id}:cid-compact-1`, 'read');
      cCompact.lastTurn = { at: Date.now() + 100, reply: 'Turn 1' };
      driver.emit('change', cCompact.id);
      // Now simulate log compaction wiping input history (`delivery` -> 'unknown')
      driver.deliveryOverrides.set(`${cCompact.id}:cid-compact-1`, 'unknown');
      db.sql.prepare('DELETE FROM agent_mail WHERE to_session = ?').run(pCompact.id);
      cCompact.lastTurn = { at: Date.now() + 200, reply: 'Turn 2 after compaction' };
      driver.emit('change', cCompact.id);
      const afterCompactMail = db.sql
        .prepare('SELECT body FROM agent_mail WHERE to_session = ?')
        .all(pCompact.id) as Array<{ body: string }>;
      expect(afterCompactMail.some((m) => m.body.includes('Turn 2 after compaction'))).toBe(true);

      // 6. GoalEngine: exited builder resuming into `verifying` launches blind audit cleanly,
      //    and reserved corrective turn is NOT discarded by resumeGoal!
      const bVerify = driver.add({
        id: 'b-verify-exited',
        cwd: dir,
        backend: 'claude',
        live: { phase: 'idle', pending: [] },
      });
      let qState: 'ok' | 'warning' = 'warning';
      let auditLaunches = 0;
      const gDispatches: string[] = [];
      const recGoals = new GoalEngine({
        db,
        sendToSession: async (_sid, prompt) => {
          gDispatches.push(prompt);
        },
        deliveryState: () => 'unknown',
        isStopPending: () => false,
        sessionMeta: (sid) => driver.meta(sid),
        sessionLive: (sid) => driver.live(sid),
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: (_sid, opts) => !opts?.allowExitedResume,
        reconcileAbandonedCohorts: (sid) => messaging.reconcileAbandonedCohortsForParent(sid),
        sessionChecklist: () => undefined,
        progressFingerprint: async () => `fp-${Date.now()}-${Math.random()}`,
        quotaStatus: () => qState,
        launchBlindAudit: async () => {
          auditLaunches += 1;
          return { auditorSessionId: `aud-${auditLaunches}`, backend: 'codex' };
        },
      });
      const g1 = await recGoals.createGoal(
        bVerify.id,
        'main',
        { objective: 'Ship fix', maxTurns: 1, verifyBackend: 'codex' },
        'oskar',
      );
      recGoals.handleGoalTool(bVerify.id, { action: 'complete', summary: 'All tests pass' });
      // Quota hold pauses verification -> builder exits -> quota recovers -> resume launches audit!
      expect(recGoals.getGoal(g1.id)?.status).toBe('needs_human');
      bVerify.live = { ...bVerify.live, phase: 'exited' };
      qState = 'ok';
      await recGoals.resumeGoal(g1.id, 'oskar');
      expect(auditLaunches).toBe(1);
      expect(recGoals.getGoal(g1.id)?.status).toBe('verifying');

      // 7. Expired Goal deadline evaluates BEFORE worker-readiness check!
      let fakeNow = Date.now();
      const bExp = driver.add({
        id: 'b-expired-goal',
        cwd: dir,
        backend: 'claude',
        live: { phase: 'idle', pending: [] },
      });
      const expGoals = new GoalEngine({
        db,
        now: () => fakeNow,
        sendToSession: async () => {},
        deliveryState: () => 'unknown',
        isStopPending: () => false,
        sessionMeta: (sid) => driver.meta(sid),
        sessionLive: (sid) => driver.live(sid),
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: () => true,
        sessionChecklist: () => undefined,
        progressFingerprint: async () => 'fp-1',
        quotaStatus: () => 'ok',
        launchBlindAudit: async () => ({ auditorSessionId: 'unused', backend: 'codex' }),
      });
      const gExp = await expGoals.createGoal(bExp.id, 'main', { objective: 'Bounded', maxTurns: 2, maxWallMs: 5 * 60_000 }, 'oskar');
      expect(gExp.status).toBe('active');
      fakeNow += 6 * 60_000;
      await expGoals.onSessionIdle(bExp.id);
      expect(expGoals.getGoal(gExp.id)?.status).toBe('exhausted');

      // 8. Must-Fix #5: createGoal with an abandoned cohort reconciles BEFORE opening Goal's SQLite tx (no nested BEGIN IMMEDIATE!).
      const pAbandGoal = driver.add({
        id: 'p-aband-goal',
        cwd: dir,
        backend: 'claude',
        live: { phase: 'idle', pending: [] },
      });
      missions.sealCohort('coh-aband-goal', pAbandGoal.id, 2);
      const wAband1 = driver.add({ id: 'w-aband-1', cwd: dir, parent: pAbandGoal.id, live: { phase: 'idle', pending: [] } });
      missions.registerCohortMember('coh-aband-goal', pAbandGoal.id, wAband1.id);
      missions.recordCohortChildSettled(wAband1.id, 'Done');
      expect(missions.hasUnsettledCohortForParent(pAbandGoal.id)).toBe(true);
      const gAband = await recGoals.createGoal(pAbandGoal.id, 'main', { objective: 'Run cleanly after abandoned cohort', maxTurns: 2 }, 'oskar');
      expect(gAband.status).toBe('active');
      expect(gAband.turnsUsed).toBe(1);
      expect(missions.hasUnsettledCohortForParent(pAbandGoal.id)).toBe(false);

      // 9. Must-Fix #6: Corrective audit findings survive pre-write delivery failure on exited builder and are sent on Resume!
      const bCorr = driver.add({ id: 'b-corr-exited', cwd: dir, backend: 'claude', live: { phase: 'idle', pending: [] } });
      const corrPrompts: string[] = [];
      let failWhenExited = true;
      const corrGoals = new GoalEngine({
        db,
        sendToSession: async (_sid, prompt, _cid, assertBeforeWrite, opts) => {
          assertBeforeWrite?.();
          if (failWhenExited && bCorr.live.phase === 'exited' && !opts?.allowResume) {
            throw new DriveError(409, 'Session has exited', { beforeWrite: true });
          }
          corrPrompts.push(prompt);
        },
        deliveryState: () => 'unknown',
        isStopPending: () => false,
        sessionMeta: (sid) => driver.meta(sid),
        sessionLive: (sid) => driver.live(sid),
        sessionNeedsHuman: () => false,
        hasUnsettledWorkers: (_sid, opts) => !opts?.allowExitedResume,
        sessionChecklist: () => undefined,
        progressFingerprint: async () => `fp-corr-${corrPrompts.length}`,
        quotaStatus: () => 'ok',
        launchBlindAudit: async () => ({ auditorSessionId: 'aud-corr-1', backend: 'codex' }),
      });
      const gCorr = await corrGoals.createGoal(bCorr.id, 'main', { objective: 'Fix bug', maxTurns: 3, verifyBackend: 'codex' }, 'oskar');
      corrGoals.handleGoalTool(bCorr.id, { action: 'complete', summary: 'Initial attempt' });
      await corrGoals.onSessionIdle(bCorr.id);
      expect(corrGoals.getGoal(gCorr.id)?.status).toBe('verifying');
      // Builder exits before auditor returns CHANGES_REQUIRED
      bCorr.live = { ...bCorr.live, phase: 'exited' };
      await corrGoals.onAuditorTurnEnded('aud-corr-1', 'Fix null dereference in parser.\n\nVERDICT: CHANGES_REQUIRED');
      expect(corrGoals.getGoal(gCorr.id)?.status).toBe('needs_human');
      // Explicit Resume delivers the preserved corrective audit findings (NOT a generic continuation)!
      failWhenExited = false;
      await corrGoals.resumeGoal(gCorr.id, 'oskar');
      expect(corrPrompts.some((p) => p.includes('Fix null dereference in parser'))).toBe(true);
    } finally {
      messaging.close();
      db.close();
    }
  });
});
