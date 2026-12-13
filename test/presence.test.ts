import { EventEmitter } from 'node:events';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { Db } from '../server/db.ts';
import { Messaging } from '../server/messaging.ts';
import { TOOL_SPECS, superspaceTools, type ToolAnswer } from '../server/agentTools.ts';
import {
  PRESENCE_EMOTES,
  PRESENCE_PROJECTIONS,
  PRESENCE_REACTIONS,
  SUPERSPACE_TOOLS,
  type LiveState,
  type PermissionMode,
  type PresenceEvent,
} from '../shared/types.ts';
import {
  applyPresenceEvent,
  clearPresence,
  presenceStore,
  resolveWebCompanionState,
} from '../web/src/state/presence.ts';

const tempDirs: string[] = [];
afterEach(() => {
  while (tempDirs.length) rmSync(tempDirs.pop()!, { recursive: true, force: true });
});

class MockDriver extends EventEmitter {
  sessions = new Map<string, { id: string; cwd: string; title: string; createdAt: number; settings: { permissionMode: PermissionMode }; live: LiveState; lastTurn: Record<string, unknown> }>();
  answers = new Map<string, ToolAnswer>();
  waitingCalls = new Map<string, Set<string>>();

  add(id: string): void {
    const settings = { permissionMode: 'default' as PermissionMode };
    this.sessions.set(id, {
      id,
      cwd: '/tmp/repo',
      title: id,
      createdAt: Date.now(),
      settings,
      live: { phase: 'working', pending: [], settings },
      lastTurn: {},
    });
  }

  ids(): string[] {
    return [...this.sessions.keys()];
  }
  has(id: string): boolean {
    return this.sessions.has(id);
  }
  unavailable(): boolean {
    return false;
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
  delivery(): 'read' {
    return 'read';
  }
  startedBy() {
    return undefined;
  }
  toolCallWaiting(caller: string, callId: string): boolean {
    return this.waitingCalls.get(caller)?.has(callId) ?? true;
  }
  toolCalls() {
    return [];
  }
  async toolResult(caller: string, callId: string, answer: ToolAnswer): Promise<void> {
    this.waitingCalls.get(caller)?.delete(callId);
    this.answers.set(`${caller}:${callId}`, answer);
  }
  async start(): Promise<string> {
    throw new Error('not used');
  }
  async send(): Promise<void> {}
  async stop(): Promise<boolean> {
    return true;
  }
}

async function invokeTool(
  driver: MockDriver,
  caller: string,
  tool: string,
  args: Record<string, unknown>,
  callId = `tc-${Math.random().toString(36).slice(2)}`,
): Promise<ToolAnswer> {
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

describe('Living Glass Companion set_presence MCP tool', () => {
  it('registers set_presence in SUPERSPACE_TOOLS, TOOL_SPECS, and Claude MCP adapter without needs_you', async () => {
    expect(SUPERSPACE_TOOLS).toContain('set_presence');
    expect(PRESENCE_PROJECTIONS as readonly string[]).not.toContain('needs_you');
    expect(PRESENCE_PROJECTIONS).toContain('eureka');
    expect(PRESENCE_EMOTES).toContain('thinking');
    expect(PRESENCE_EMOTES as readonly string[]).not.toContain('focused');
    expect(PRESENCE_EMOTES).toContain('amazed');
    expect(PRESENCE_EMOTES).toContain('love');
    expect(PRESENCE_EMOTES).toContain('proud');
    expect(PRESENCE_EMOTES).toContain('surprised');
    expect(PRESENCE_EMOTES).toHaveLength(13);
    expect(PRESENCE_REACTIONS).toContain('celebrate');

    const spec = TOOL_SPECS.find((t) => t.name === 'set_presence');
    expect(spec).toBeDefined();
    expect(spec?.inputSchema.additionalProperties).toBe(false);

    const seen: Array<{ tool: string; args: Record<string, unknown> }> = [];
    const srv = superspaceTools(async (tool, args) => {
      seen.push({ tool, args });
      return { text: 'ok' };
    });
    const callHandler = (srv.instance as any).server._requestHandlers.get('tools/call');
    const ok = await callHandler(
      { method: 'tools/call', params: { name: 'set_presence', arguments: { projection: 'helix', durationMs: 4000 } } },
      {},
    );
    expect(ok.isError).toBeUndefined();
    expect(seen).toEqual([{ tool: 'set_presence', args: { projection: 'helix', durationMs: 4000 } }]);
  });

  it('validates allowlists, rejects needs_you spoofing, clamps progress/durationMs, and emits PresenceEvent', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'superspace-presence-'));
    tempDirs.push(dir);
    const db = new Db(join(dir, 'superspace.db'));
    const driver = new MockDriver();
    const sid = 'sess-1111-1111-1111-111111111111';
    driver.add(sid);

    const emitted: PresenceEvent[] = [];
    const messaging = new Messaging(driver as any, {
      db,
      stateDir: dir,
      onPresenceEvent: (ev) => emitted.push(ev),
    });
    await messaging.load();
    messaging.start();

    try {
      // 1. Valid projection + emote + clamped durationMs
      const ok1 = await invokeTool(driver, sid, 'set_presence', {
        projection: 'eclipse',
        durationMs: 999_999,
      });
      expect(ok1.error).toBeUndefined();
      expect(emitted).toHaveLength(1);
      expect(emitted[0]).toMatchObject({
        sessionId: sid,
        projection: 'eclipse',
        durationMs: 15_000,
      });

      // 2. Progress alone auto-selects `progress` projection and clamps to [0, 1]
      const ok2 = await invokeTool(driver, sid, 'set_presence', {
        progress: 1.4,
        durationMs: 100,
      });
      expect(ok2.error).toBeUndefined();
      expect(emitted).toHaveLength(2);
      expect(emitted[1]).toMatchObject({
        sessionId: sid,
        projection: 'progress',
        progress: 1,
        durationMs: 500,
      });

      // 3. Valid reaction
      const ok3 = await invokeTool(driver, sid, 'set_presence', { reaction: 'celebrate' });
      expect(ok3.error).toBeUndefined();
      expect(emitted).toHaveLength(3);
      expect(emitted[2]).toMatchObject({
        sessionId: sid,
        reaction: 'celebrate',
        durationMs: 3500,
      });

      // 3b. New Wave 7 emotes (`proud`, `surprised`) + `eureka` lightbulb projection accepted cleanly
      for (const emote of ['proud', 'surprised'] as const) {
        const res = await invokeTool(driver, sid, 'set_presence', { projection: 'eyes', emote });
        expect(res.error).toBeUndefined();
      }
      const resEureka = await invokeTool(driver, sid, 'set_presence', { projection: 'eureka' });
      expect(resEureka.error).toBeUndefined();
      const resShowcase = await invokeTool(driver, sid, 'set_presence', { reaction: 'showcase' });
      expect(resShowcase.error).toBeUndefined();
      expect(emitted).toHaveLength(7);
      expect(emitted.slice(3, 5).map((e) => e.emote)).toEqual(['proud', 'surprised']);
      expect(emitted[5]?.projection).toBe('eureka');
      expect(emitted[6]).toMatchObject({ reaction: 'showcase', durationMs: 15_000 });

      // 4. Strictly rejects needs_you spoofing, unknown values, empty payload, and extra keys
      const spoof = await invokeTool(driver, sid, 'set_presence', { projection: 'needs_you' });
      expect(spoof.error).toBe(true);
      expect(spoof.text).toMatch(/host-owned/i);

      const badProj = await invokeTool(driver, sid, 'set_presence', { projection: 'fireworks' });
      expect(badProj.error).toBe(true);

      const badEmote = await invokeTool(driver, sid, 'set_presence', { emote: 'angry' });
      expect(badEmote.error).toBe(true);

      const badReaction = await invokeTool(driver, sid, 'set_presence', { reaction: 'alarm' });
      expect(badReaction.error).toBe(true);

      const empty = await invokeTool(driver, sid, 'set_presence', {});
      expect(empty.error).toBe(true);

      const extraKey = await invokeTool(driver, sid, 'set_presence', { projection: 'calm', force: true });
      expect(extraKey.error).toBe(true);

      // No invalid call should have emitted an SSE event
      expect(emitted).toHaveLength(7);
    } finally {
      messaging.close();
      db.close();
    }
  });

  it('validates web/mobile SSE presence store, rejects needs_you spoofing, and honors host waiting priority', () => {
    clearPresence();
    const now = 1_000_000;

    // Rejects needs_you spoofing and invalid values
    expect(applyPresenceEvent({ sessionId: 's1', projection: 'needs_you' }, now)).toBe(false);
    expect(applyPresenceEvent({ sessionId: 's1', projection: 'unknown' }, now)).toBe(false);
    expect(applyPresenceEvent({ sessionId: 's1' }, now)).toBe(false);
    expect(presenceStore.get().bySession.s1).toBeUndefined();

    // Accepts valid progress + clamps TTL and accounts for delayed `at` timestamps
    expect(applyPresenceEvent({ sessionId: 's1', progress: 0.72, durationMs: 99_999, at: now - 2000 }, now)).toBe(true);
    const active = presenceStore.get().bySession.s1;
    expect(active?.projection).toBe('progress');
    expect(active?.progress).toBeCloseTo(0.72, 3);
    expect(active?.expiresAt).toBe(now + 13_000);

    // Discards already-expired delayed mobile SSE events
    expect(applyPresenceEvent({ sessionId: 's2', projection: 'eclipse', durationMs: 2000, at: now - 5000 }, now)).toBe(false);
    expect(presenceStore.get().bySession.s2).toBeUndefined();

    // Preserves determinate progress: 0 vs indeterminate undefined, and honors reaction semantics even alongside projection
    expect(applyPresenceEvent({ sessionId: 's3', progress: 0, durationMs: 2000 }, now)).toBe(true);
    expect(resolveWebCompanionState({ isWaiting: false, isWorking: false, presence: presenceStore.get().bySession.s3, now }).progress).toBe(0);
    expect(applyPresenceEvent({ sessionId: 's4', projection: 'progress', durationMs: 2000 }, now)).toBe(true);
    expect(resolveWebCompanionState({ isWaiting: false, isWorking: false, presence: presenceStore.get().bySession.s4, now }).progress).toBeUndefined();
    expect(applyPresenceEvent({ sessionId: 's5', projection: 'calm', reaction: 'celebrate', durationMs: 2000 }, now)).toBe(true);
    expect(resolveWebCompanionState({ isWaiting: false, isWorking: false, presence: presenceStore.get().bySession.s5, now })).toEqual({
      projection: 'eyes',
      emote: 'amazed',
    });

    // Accepts Wave 7 emotes & `eureka` lightbulb projection in web/mobile SSE presence store
    for (const emote of ['proud', 'surprised'] as const) {
      const sid = `s-${emote}`;
      expect(applyPresenceEvent({ sessionId: sid, projection: 'eyes', emote, durationMs: 2000 }, now)).toBe(true);
      expect(resolveWebCompanionState({ isWaiting: false, isWorking: false, presence: presenceStore.get().bySession[sid], now })).toEqual({
        projection: 'eyes',
        emote,
      });
    }
    expect(applyPresenceEvent({ sessionId: 's-eureka', projection: 'eureka', durationMs: 2000 }, now)).toBe(true);
    expect(resolveWebCompanionState({ isWaiting: false, isWorking: false, presence: presenceStore.get().bySession['s-eureka'], now })).toEqual({
      projection: 'eureka',
      emote: 'curious',
    });

    // Normalizes legacy SSE `emote: "focused"` payloads cleanly to `thinking` on web/mobile
    expect(applyPresenceEvent({ sessionId: 's-legacy-focused', projection: 'eyes', emote: 'focused', durationMs: 2000 }, now)).toBe(true);
    expect(resolveWebCompanionState({ isWaiting: false, isWorking: false, presence: presenceStore.get().bySession['s-legacy-focused'], now })).toEqual({
      projection: 'eyes',
      emote: 'thinking',
    });

    // Host waiting strictly preempts agent presence
    expect(resolveWebCompanionState({ isWaiting: true, isWorking: true, presence: active, now: now + 100 }).projection).toBe('needs_you');
    expect(resolveWebCompanionState({ isWaiting: false, isWorking: true, presence: active, now: now + 100 }).projection).toBe('progress');
    // Expired presence falls back cleanly to working Companion Eyes (`thinking` face) / empty-stage eyes / calm
    expect(resolveWebCompanionState({ isWaiting: false, isWorking: true, presence: active, now: now + 20_000 })).toEqual({
      projection: 'eyes',
      emote: 'thinking',
    });
    expect(resolveWebCompanionState({ isWaiting: false, isWorking: false, isEmptyThread: true, presence: active, now: now + 20_000 }).projection).toBe('eyes');
    expect(resolveWebCompanionState({ isWaiting: false, isWorking: false, isEmptyThread: false, presence: active, now: now + 20_000 }).projection).toBe('calm');

    clearPresence();
  });
});
