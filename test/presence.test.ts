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
    expect(PRESENCE_EMOTES).toContain('amazed');
    expect(PRESENCE_EMOTES).toContain('love');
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
      expect(emitted).toHaveLength(3);
    } finally {
      messaging.close();
      db.close();
    }
  });
});
