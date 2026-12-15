import { afterEach, describe, expect, it, vi } from 'vitest';
import { mkdtempSync, mkdirSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  SUPERSPACE_TOOLS,
  type DesktopConnectedClientInfo,
  type DesktopTargetInfo,
  type LiveState,
  type PendingRequest,
  type PermissionMode,
} from '../shared/types.ts';
import {
  DESKTOP_TOOL_NAMES,
  INSTRUCTIONS,
  TOOL_SPECS,
  getToolSpecsForSession,
  superspaceTools,
  type ToolAnswer,
} from '../server/agentTools.ts';
import { Db } from '../server/db.ts';
import {
  DesktopAgentController,
  type DesktopBridgeDriver,
} from '../server/desktopBridge.ts';
import { DesktopGrantStore } from '../server/desktopGrants.ts';
import {
  DesktopRealtimeRouter,
  createDesktopRealtimeAdapter,
} from '../server/desktopRealtime.ts';
import {
  DriveError,
  Driver,
  HOST_APPROVAL_PREFIX,
  type DrivenMeta,
} from '../server/driver.ts';
import { RUNNER_PROTOCOL } from '../server/runner.ts';
import { Messaging } from '../server/messaging.ts';
import type { ToolCall } from '../server/streamState.ts';

const FAKE_CLAUDE = fileURLToPath(new URL('../tools/fake-claude.ts', import.meta.url));

const tempDirs: string[] = [];
const cleanups: Array<() => Promise<void> | void> = [];

function makeTempDir(prefix = 'ss-desktop-grant-req-'): string {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  tempDirs.push(dir);
  return dir;
}

afterEach(async () => {
  while (cleanups.length > 0) {
    const fn = cleanups.pop()!;
    await fn();
  }
  while (tempDirs.length > 0) {
    const dir = tempDirs.pop()!;
    rmSync(dir, { recursive: true, force: true, maxRetries: 10, retryDelay: 50 });
  }
});

/** Attaches a lightweight synthetic session directory onto a real `Driver` without spawning a subprocess. */
async function createAttachedDriver(
  sessions: Array<{
    id: string;
    cwd?: string;
    permissionMode?: PermissionMode;
    parent?: string;
    reviewOf?: string;
  }>,
): Promise<{ driver: Driver; stateDir: string }> {
  const root = makeTempDir();
  const stateDir = join(root, 'state');
  const workDir = join(root, 'work');
  mkdirSync(workDir, { recursive: true });
  for (const s of sessions) {
    const sdir = join(stateDir, 'sessions', s.id);
    mkdirSync(sdir, { recursive: true });
    const meta: DrivenMeta = {
      id: s.id,
      cwd: s.cwd ?? workDir,
      createdAt: Date.now(),
      settings: s.permissionMode ? { permissionMode: s.permissionMode } : undefined,
      ...(s.parent ? { parent: s.parent } : {}),
      ...(s.reviewOf ? { reviewOf: s.reviewOf } : {}),
    };
    writeFileSync(join(sdir, 'meta.json'), JSON.stringify(meta, null, 2));
    // Seed an idle active stream log + live runner metadata so checkRunner keeps the session active.
    writeFileSync(
      join(sdir, 'stream.jsonl'),
      JSON.stringify({ t: Date.now(), dir: 'meta', msg: { phase: 'idle' } }) + '\n',
    );
    writeFileSync(
      join(sdir, 'runner.json'),
      JSON.stringify({
        pid: process.pid,
        socket: join(sdir, 'runner.sock'),
        protocol: RUNNER_PROTOCOL,
        key: 'test-key',
      }),
    );
  }
  const driver = new Driver({ stateDir, claudeBin: FAKE_CLAUDE });
  await driver.init();
  cleanups.push(() => driver.close());
  return { driver, stateDir };
}

function makeMockBridge(opts?: {
  clients?: DesktopConnectedClientInfo[];
  targets?: DesktopTargetInfo[];
}): DesktopBridgeDriver {
  const clients: DesktopConnectedClientInfo[] = opts?.clients ?? [
    {
      deviceId: 'mac-studio',
      connectedAt: Date.now(),
      capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
      transport: 'unix',
    },
  ];
  const targets: DesktopTargetInfo[] = opts?.targets ?? [
    {
      deviceId: 'mac-studio',
      appName: 'Safari',
      bundleId: 'com.apple.Safari',
      pid: 4201,
      windowId: 8801,
      windowTitle: 'Localhost Preview — Dashboard',
    },
    {
      deviceId: 'mac-studio',
      appName: 'Notes',
      bundleId: 'com.apple.Notes',
      pid: 4302,
      windowId: 8902,
      windowTitle: 'Sprint Checklist',
    },
    {
      deviceId: 'mac-studio',
      appName: '1Password',
      bundleId: 'com.1password.1password',
      pid: 6666,
      windowId: 9999,
      windowTitle: 'Vault',
    },
    {
      deviceId: 'mac-studio',
      appName: 'Claude',
      bundleId: 'com.anthropic.claudefordesktop',
      pid: 6667,
      windowId: 9998,
      windowTitle: 'Claude',
    },
  ];

  return {
    connectedClients: () => clients.map((c) => ({ ...c, capabilities: { ...c.capabilities } })),
    isConnected: (deviceId) => clients.some((c) => c.deviceId === deviceId),
    listTargets: async (deviceId) =>
      deviceId ? targets.filter((t) => t.deviceId === deviceId) : [...targets],
    observe: async (params) => ({
      fence: {
        frameId: 'frame-ok-1',
        displayTimeMs: Date.now(),
        deviceId: params.deviceId,
        pid: params.pid ?? 4201,
        ...(params.windowId !== undefined ? { windowId: params.windowId } : {}),
        axRevision: 1,
        scaleFactor: 2,
      },
      elements: [
        { n: 1, role: 'AXButton', name: 'Reload', x: 20, y: 20, w: 80, h: 28, enabled: true },
      ],
    }),
    act: async () => ({
      ok: true,
      executedCount: 1,
      summaries: ['ok'],
    }),
  };
}

async function waitFor<T>(fn: () => T | undefined | false, timeoutMs = 4000): Promise<T> {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const val = fn();
    if (val) return val;
    if (Date.now() > deadline) throw new Error('Timed out waiting for condition');
    await new Promise((r) => setTimeout(r, 15));
  }
}

describe('Embodied Desktop Activation: tool registration & realtime boundary', () => {
  it('registers desktop_request_grant across SUPERSPACE_TOOLS, DESKTOP_TOOL_NAMES, TOOL_SPECS, MCP, and guidance', () => {
    expect(SUPERSPACE_TOOLS).toContain('desktop_request_grant');
    expect(DESKTOP_TOOL_NAMES).toContain('desktop_request_grant');

    const spec = TOOL_SPECS.find((t) => t.name === 'desktop_request_grant');
    expect(spec).toBeDefined();
    expect(spec?.readOnly).toBeUndefined();
    expect(spec?.inputSchema).toMatchObject({
      type: 'object',
      required: ['posture', 'reason'],
      additionalProperties: false,
    });

    expect(getToolSpecsForSession({ includeDesktopTools: false }).some((t) => t.name === 'desktop_request_grant')).toBe(false);
    expect(getToolSpecsForSession({ includeDesktopTools: true }).some((t) => t.name === 'desktop_request_grant')).toBe(true);

    const mcp = superspaceTools(async () => ({ text: 'ok' }), { includeDesktopTools: true });
    const registered = (mcp.instance as unknown as { _registeredTools: Record<string, unknown> })._registeredTools;
    expect(registered['desktop_request_grant']).toBeDefined();

    expect(INSTRUCTIONS).toContain('desktop_targets');
    expect(INSTRUCTIONS).toContain('desktop_request_grant');
  });

  it('strictly excludes desktop_request_grant from DesktopRealtimeRouter so realtime cannot bypass approval', async () => {
    const grants = new DesktopGrantStore({ allowDesktopMode: true });
    const bridge = makeMockBridge();
    const controller = new DesktopAgentController({ grants, bridge });
    const router = new DesktopRealtimeRouter({ controller });
    const adapter = createDesktopRealtimeAdapter({
      enabled: true,
      provider: 'gemini-live',
      sessionId: 'sess-rt',
      permissionMode: 'super',
      router,
    });
    await adapter.connect();

    expect(adapter.getToolDeclarations().some((t) => t.name === 'desktop_request_grant')).toBe(false);
    const res = await adapter.handleToolCall({
      callId: 'rt-grant-1',
      name: 'desktop_request_grant',
      arguments: { posture: 'desktop', reason: 'Take over desktop' },
    });
    expect(res.ok).toBe(false);
    expect(res.status).toBe(403);
    expect(res.code).toBe('tool_not_allowed');
    expect(grants.list()).toHaveLength(0);
  });
});

describe('Driver host-owned pending approval queue', () => {
  it('enqueues into live.pending with deterministic revision, broadcasts change immediately, and resolves on allow/deny', async () => {
    const { driver } = await createAttachedDriver([{ id: 's-host-1', permissionMode: 'default' }]);
    const changes: LiveState[] = [];
    driver.on('change', (sid: string) => {
      if (sid === 's-host-1') {
        const l = driver.live(sid);
        if (l) changes.push(l);
      }
    });

    const allowPromise = driver.requestHostApproval('s-host-1', {
      kind: 'permission',
      toolName: 'desktop_request_grant',
      title: 'Allow Safari Control',
      description: 'Allow Ari to control Safari (App · 15m) — Inspect layout',
      decisionReason: 'Device: mac-studio · Posture: App · Target: Safari',
      requiresBiometric: true,
      suppressAlwaysAllowRule: true,
      input: { posture: 'app', appName: 'Safari' },
      since: 1_700_000_000_000,
    });

    // Immediately visible in live.pending and broadcast via 'change'.
    const liveWithReq = driver.live('s-host-1')!;
    expect(liveWithReq.pending).toHaveLength(1);
    const req = liveWithReq.pending[0]!;
    expect(req.requestId.startsWith(HOST_APPROVAL_PREFIX)).toBe(true);
    expect(req.revision).toMatch(/^[0-9a-f]{16}$/);
    expect(req.requiresBiometric).toBe(true);
    expect(req.suppressAlwaysAllowRule).toBe(true);
    expect(driver.isBusySync('s-host-1')).toBe(true);
    expect(changes.some((c) => c.pending.some((p) => p.requestId === req.requestId))).toBe(true);

    // Mismatched expectedRevision returns 409 without resolving or dropping the request.
    await expect(
      driver.answer('s-host-1', req.requestId, { behavior: 'allow' }, 'mac-oskar', {
        expectedRevision: '0000000000000000',
      }),
    ).rejects.toMatchObject({ status: 409 });
    expect(driver.live('s-host-1')?.pending).toHaveLength(1);

    // Correct revision succeeds and removes from live.pending.
    const outcome = await driver.answer('s-host-1', req.requestId, { behavior: 'allow' }, 'mac-oskar', {
      expectedRevision: req.revision,
    });
    expect(outcome).toEqual({ confirmed: true });
    expect(await allowPromise).toEqual({ behavior: 'allow', by: 'mac-oskar' });
    expect(driver.live('s-host-1')?.pending).toHaveLength(0);
    expect(driver.isBusySync('s-host-1')).toBe(false);

    // Answering a second time after resolution rejects with 409.
    await expect(
      driver.answer('s-host-1', req.requestId, { behavior: 'allow' }, 'iphone-oskar'),
    ).rejects.toMatchObject({ status: 409 });

    // Deny path carries human device + optional message.
    const denyPromise = driver.requestHostApproval('s-host-1', {
      kind: 'permission',
      toolName: 'desktop_request_grant',
      description: 'Allow Ari to guide on Notes',
      input: { posture: 'guide', appName: 'Notes' },
    });
    const denyReq = driver.live('s-host-1')!.pending[0]!;
    await expect(
      driver.answer('s-host-1', denyReq.requestId, { behavior: 'deny', message: 'Not right now' }, 'iphone-oskar'),
    ).resolves.toEqual({ confirmed: true });
    expect(await denyPromise).toEqual({ behavior: 'deny', by: 'iphone-oskar', reason: 'Not right now' });
    expect(driver.live('s-host-1')?.pending).toHaveLength(0);
  });

  it('enforces single-fire race guard when phone and Mac answer concurrently', async () => {
    const { driver } = await createAttachedDriver([{ id: 's-race', permissionMode: 'default' }]);
    const approvalPromise = driver.requestHostApproval('s-race', {
      kind: 'permission',
      toolName: 'desktop_request_grant',
      description: 'Allow Ari to control Safari',
      input: { posture: 'app', appName: 'Safari' },
    });
    const req = driver.live('s-race')!.pending[0]!;

    const [first, second] = await Promise.allSettled([
      driver.answer('s-race', req.requestId, { behavior: 'allow' }, 'mac-oskar', { expectedRevision: req.revision }),
      driver.answer('s-race', req.requestId, { behavior: 'deny' }, 'iphone-oskar', { expectedRevision: req.revision }),
    ]);

    const fulfilled = [first, second].filter((r) => r.status === 'fulfilled');
    const rejected = [first, second].filter((r) => r.status === 'rejected') as PromiseRejectedResult[];
    expect(fulfilled).toHaveLength(1);
    expect(rejected).toHaveLength(1);
    expect(rejected[0]!.reason).toBeInstanceOf(DriveError);
    expect((rejected[0]!.reason as DriveError).status).toBe(409);
    expect(await approvalPromise).toEqual({ behavior: 'allow', by: 'mac-oskar' });
  });

  it('times out cleanly with timed_out and cancels cleanly on cancelHostApprovals or session removal', async () => {
    const { driver, stateDir } = await createAttachedDriver([
      { id: 's-timeout', permissionMode: 'default' },
      { id: 's-cancel', permissionMode: 'default' },
      { id: 's-remove', permissionMode: 'default' },
    ]);

    const timedOut = await driver.requestHostApproval(
      's-timeout',
      {
        kind: 'permission',
        toolName: 'desktop_request_grant',
        description: 'Quick timeout test',
        input: {},
      },
      { timeoutMs: 35 },
    );
    expect(timedOut).toEqual({ behavior: 'deny', reason: 'timed_out' });
    expect(driver.live('s-timeout')?.pending).toHaveLength(0);

    const cancelP = driver.requestHostApproval('s-cancel', {
      kind: 'permission',
      toolName: 'desktop_request_grant',
      description: 'Emergency stop cancel test',
      input: {},
    });
    expect(driver.live('s-cancel')?.pending).toHaveLength(1);
    expect(driver.cancelHostApprovals(undefined, 'emergency_stop')).toBe(1);
    expect(await cancelP).toEqual({ behavior: 'deny', reason: 'emergency_stop' });
    expect(driver.live('s-cancel')?.pending).toHaveLength(0);

    const removeP = driver.requestHostApproval('s-remove', {
      kind: 'permission',
      toolName: 'desktop_request_grant',
      description: 'Session delete cancel test',
      input: {},
    });
    expect(driver.live('s-remove')?.pending).toHaveLength(1);
    rmSync(join(stateDir, 'sessions', 's-remove', 'runner.json'), { force: true });
    await driver.remove('s-remove', 'mac-oskar');
    expect(await removeP).toEqual({ behavior: 'deny', reason: 'session_deleted' });
  });
});

describe('desktop_request_grant end-to-end (Messaging + Driver + DesktopAgentController)', () => {
  async function setupHost(opts?: {
    allowDesktopMode?: boolean;
    sessions?: Array<{
      id: string;
      permissionMode?: PermissionMode;
      parent?: string;
      reviewOf?: string;
    }>;
    clients?: DesktopConnectedClientInfo[];
    targets?: DesktopTargetInfo[];
  }) {
    const sessions = opts?.sessions ?? [
      { id: 's-main', permissionMode: 'default' },
      { id: 's-plan', permissionMode: 'plan' },
      { id: 's-super', permissionMode: 'super' },
      { id: 's-child', permissionMode: 'default', parent: 's-main' },
      { id: 's-review', permissionMode: 'plan', reviewOf: 's-main' },
    ];
    const { driver, stateDir } = await createAttachedDriver(sessions);
    const db = new Db(join(stateDir, 'superspace.db'));
    cleanups.push(() => db.close());

    const grants = new DesktopGrantStore({
      allowDesktopMode: opts?.allowDesktopMode ?? false,
      resolveSessionLineage: (sid) => {
        if (!driver.has(sid)) return null;
        const meta = driver.meta(sid);
        if (!meta || meta.reviewOf) return null;
        return {
          ...(meta.parent ? { parentSessionId: meta.parent } : {}),
          permissionMode: meta.settings?.permissionMode ?? 'default',
        };
      },
    });
    const bridge = makeMockBridge({ clients: opts?.clients, targets: opts?.targets });
    const desktopAgent = new DesktopAgentController({ grants, bridge });

    const waitingCalls = new Map<string, Set<string>>();
    const toolAnswers = new Map<string, ToolAnswer>();
    vi.spyOn(driver, 'toolCallWaiting').mockImplementation((sid, cid) => Boolean(waitingCalls.get(sid)?.has(cid)));
    vi.spyOn(driver, 'toolResult').mockImplementation(async (sid, cid, answer) => {
      waitingCalls.get(sid)?.delete(cid);
      toolAnswers.set(`${sid}:${cid}`, answer);
    });

    const messaging = new Messaging(driver, { db, desktopAgent });
    await messaging.load();
    messaging.start();
    cleanups.push(() => messaging.close());

    let seq = 0;
    const invokeTool = (
      sessionId: string,
      tool: string,
      args: Record<string, unknown>,
    ): { callId: string; promise: Promise<ToolAnswer> } => {
      const callId = `tc-${++seq}`;
      let set = waitingCalls.get(sessionId);
      if (!set) {
        set = new Set();
        waitingCalls.set(sessionId, set);
      }
      set.add(callId);
      const call: ToolCall = { id: callId, tool, args, t: Date.now() };
      driver.emit('tool-call', sessionId, call);
      const promise = waitFor(() => toolAnswers.get(`${sessionId}:${callId}`), 4000);
      return { callId, promise };
    };

    return { driver, stateDir, grants, bridge, desktopAgent, messaging, invokeTool };
  }

  it('enqueues approval card with resolved target metadata, mints grant on human allow, and enables immediate desktop_observe', async () => {
    const { driver, grants, invokeTool } = await setupHost();

    const { promise } = invokeTool('s-main', 'desktop_request_grant', {
      posture: 'app',
      appName: 'Safari',
      reason: 'Inspect broken CSS in the preview tab',
      ttlMinutes: 10,
    });

    const req = await waitFor<PendingRequest>(() => driver.live('s-main')?.pending[0]);
    expect(req.kind).toBe('permission');
    expect(req.toolName).toBe('desktop_request_grant');
    expect(req.requiresBiometric).toBe(true);
    expect(req.defaultToNo).toBe(false);
    expect(req.suppressAlwaysAllowRule).toBe(true);
    expect(req.description).toContain('Safari');
    expect(req.description).toContain('Localhost Preview — Dashboard');
    expect(req.description).toContain('App · 10m');
    expect(req.description).toContain('Inspect broken CSS in the preview tab');
    expect(req.decisionReason).toContain('Device: mac-studio');
    expect(req.decisionReason).toContain('window #8801');
    expect(req.decisionReason).toContain('pid 4201');
    expect(req.input).toMatchObject({
      posture: 'app',
      deviceId: 'mac-studio',
      appName: 'Safari',
      bundleId: 'com.apple.Safari',
      pid: 4201,
      windowId: 8801,
      ttlMinutes: 10,
      delegatable: false,
    });

    // Human approves with Touch ID (revision-checked).
    await driver.answer('s-main', req.requestId, { behavior: 'allow' }, 'mac-oskar', {
      expectedRevision: req.revision,
    });

    const answer = await promise;
    expect(answer.error).toBeUndefined();
    const parsed = JSON.parse(answer.text) as {
      granted: boolean;
      grant: { id: string; posture: string; appName: string; pid: number; windowId: number; grantedBy: string };
    };
    expect(parsed.granted).toBe(true);
    expect(parsed.grant).toMatchObject({
      posture: 'app',
      appName: 'Safari',
      pid: 4201,
      windowId: 8801,
      grantedBy: 'human',
    });
    expect(grants.list('s-main')).toHaveLength(1);

    // Agent can immediately call desktop_observe with the freshly minted grantId!
    const obsRes = await invokeTool('s-main', 'desktop_observe', { grantId: parsed.grant.id }).promise;
    expect(obsRes.error).toBeUndefined();
    expect(JSON.parse(obsRes.text)).toMatchObject({
      grantId: parsed.grant.id,
      appName: 'Safari',
      posture: 'app',
    });
  });

  it('returns { granted: false } without minting when the human denies', async () => {
    const { driver, grants, invokeTool } = await setupHost();

    const { promise } = invokeTool('s-main', 'desktop_request_grant', {
      posture: 'app',
      appName: 'Notes',
      reason: 'Read checklist notes',
    });
    const req = await waitFor<PendingRequest>(() => driver.live('s-main')?.pending[0]);
    await driver.answer('s-main', req.requestId, { behavior: 'deny', message: 'Skip Notes' }, 'iphone-oskar');

    const answer = await promise;
    expect(answer.error).toBeUndefined();
    expect(JSON.parse(answer.text)).toEqual({ granted: false, reason: 'Skip Notes' });
    expect(grants.list('s-main')).toHaveLength(0);
  });

  it('NEVER auto-approves desktop_request_grant even in Super mode', async () => {
    const { driver, grants, invokeTool } = await setupHost();

    const { promise } = invokeTool('s-super', 'desktop_request_grant', {
      posture: 'app',
      appName: 'Safari',
      reason: 'Check layout in Super mode',
    });
    const req = await waitFor<PendingRequest>(() => driver.live('s-super')?.pending[0]);
    expect(req.requiresBiometric).toBe(true);
    expect(grants.list('s-super')).toHaveLength(0);

    await driver.answer('s-super', req.requestId, { behavior: 'allow' }, 'mac-oskar');
    const answer = await promise;
    expect(JSON.parse(answer.text).granted).toBe(true);
    expect(grants.list('s-super')).toHaveLength(1);
  });

  it('refuses app and desktop postures in Plan mode before prompting, while allowing guide posture', async () => {
    const { driver, grants, invokeTool } = await setupHost({ allowDesktopMode: true });
    const reqSpy = vi.spyOn(driver, 'requestHostApproval');

    const appRefused = await invokeTool('s-plan', 'desktop_request_grant', {
      posture: 'app',
      appName: 'Safari',
      reason: 'Try app in plan mode',
    }).promise;
    expect(appRefused.error).toBe(true);
    expect(appRefused.text).toMatch(/Plan mode/i);

    const deskRefused = await invokeTool('s-plan', 'desktop_request_grant', {
      posture: 'desktop',
      reason: 'Try desktop in plan mode',
    }).promise;
    expect(deskRefused.error).toBe(true);
    expect(deskRefused.text).toMatch(/Plan mode/i);
    expect(reqSpy).not.toHaveBeenCalled();

    // Guide posture IS permitted in Plan mode (no biometric required, defaultToNo: false).
    const { promise: guidePromise } = invokeTool('s-plan', 'desktop_request_grant', {
      posture: 'guide',
      appName: 'Safari',
      reason: 'Point out the refresh button',
    });
    const req = await waitFor<PendingRequest>(() => driver.live('s-plan')?.pending[0]);
    expect(req.requiresBiometric).toBe(false);
    expect(req.defaultToNo).toBe(false);
    expect(req.suppressAlwaysAllowRule).toBe(true);
    await driver.answer('s-plan', req.requestId, { behavior: 'allow' }, 'mac-oskar');
    const guideRes = await guidePromise;
    expect(JSON.parse(guideRes.text)).toMatchObject({ granted: true, grant: { posture: 'guide', appName: 'Safari' } });
    expect(grants.list('s-plan')).toHaveLength(1);
  });

  it('refuses desktop posture when allowDesktopMode is false, and enforces defaultToNo + requiresBiometric + TOCTOU when enabled', async () => {
    const { driver, grants, invokeTool } = await setupHost({ allowDesktopMode: false });
    const reqSpy = vi.spyOn(driver, 'requestHostApproval');

    // Disabled by default -> refused before prompting with Settings guidance.
    const disabledRes = await invokeTool('s-main', 'desktop_request_grant', {
      posture: 'desktop',
      reason: 'Drag files between Finder and Safari',
    }).promise;
    expect(disabledRes.error).toBe(true);
    expect(disabledRes.text).toContain('Settings → Safety & Host');
    expect(reqSpy).not.toHaveBeenCalled();

    // Enable Allow Desktop Mode.
    grants.setAllowDesktopMode(true);

    // Delegatable desktop grant is strictly forbidden before prompting.
    const delegatableRes = await invokeTool('s-main', 'desktop_request_grant', {
      posture: 'desktop',
      reason: 'Try delegatable desktop',
      delegatable: true,
    }).promise;
    expect(delegatableRes.error).toBe(true);
    expect(delegatableRes.text).toMatch(/cannot be delegated/i);
    expect(reqSpy).not.toHaveBeenCalled();

    // Valid desktop grant request leads with defaultToNo + requiresBiometric + suppressAlwaysAllowRule.
    const { promise: okPromise } = invokeTool('s-main', 'desktop_request_grant', {
      posture: 'desktop',
      reason: 'Arrange two windows side by side',
      ttlMinutes: 99, // clamped to 30
    });
    const req = await waitFor<PendingRequest>(() => driver.live('s-main')?.pending[0]);
    expect(req.defaultToNo).toBe(true);
    expect(req.requiresBiometric).toBe(true);
    expect(req.suppressAlwaysAllowRule).toBe(true);
    expect(req.description).toContain('drive your Desktop (30m)');
    await driver.answer('s-main', req.requestId, { behavior: 'allow' }, 'mac-oskar');
    const okAnswer = await okPromise;
    expect(JSON.parse(okAnswer.text)).toMatchObject({ granted: true, grant: { posture: 'desktop', appName: 'Desktop' } });

    // TOCTOU: if Allow Desktop Mode is turned OFF while a desktop approval card is open, Allow does not mint!
    grants.revokeAll();
    const { promise: toctouPromise } = invokeTool('s-main', 'desktop_request_grant', {
      posture: 'desktop',
      reason: 'Desktop check during toggle',
    });
    const req2 = await waitFor<PendingRequest>(() => driver.live('s-main')?.pending[0]);
    grants.setAllowDesktopMode(false);
    await driver.answer('s-main', req2.requestId, { behavior: 'allow' }, 'mac-oskar');
    const toctouAnswer = await toctouPromise;
    expect(JSON.parse(toctouAnswer.text)).toEqual({ granted: false, reason: 'desktop_mode_disabled' });
    expect(grants.list('s-main')).toHaveLength(0);
  });

  it('refuses denylisted apps (by name, bundleId, or spoofed pid) and child/review sessions before prompting', async () => {
    const { driver, invokeTool } = await setupHost();
    const reqSpy = vi.spyOn(driver, 'requestHostApproval');

    const deniedPayloads: Array<Record<string, unknown>> = [
      { posture: 'app', appName: 'Claude Desktop', reason: 'Inspect Claude' },
      { posture: 'app', appName: '1Password', reason: 'Grab secret' },
      { posture: 'app', appName: 'Superspace', reason: 'Self-control' },
      { posture: 'app', appName: 'System Settings', reason: 'Change security settings' },
      { posture: 'app', appName: 'Keychain Access', reason: 'Read keychain' },
      // Spoofed pid pointing to real 1Password process in bridge targets!
      { posture: 'app', appName: 'Safari', pid: 6666, reason: 'Spoofed pid attack' },
      // Spoofed windowId pointing to Claude Desktop!
      { posture: 'app', windowId: 9998, reason: 'Spoofed windowId attack' },
    ];

    for (const payload of deniedPayloads) {
      const res = await invokeTool('s-main', 'desktop_request_grant', payload).promise;
      expect(res.error).toBe(true);
      expect(res.text).toMatch(/permanently excluded/i);
    }

    // Depth-1 child worker cannot request new grants.
    const childRes = await invokeTool('s-child', 'desktop_request_grant', {
      posture: 'app',
      appName: 'Safari',
      reason: 'Child trying to escalate',
    }).promise;
    expect(childRes.error).toBe(true);
    expect(childRes.text).toMatch(/Child worker sessions cannot request/i);

    // Read-only review session cannot request new grants (blocked at Messaging and Controller layers).
    const reviewRes = await invokeTool('s-review', 'desktop_request_grant', {
      posture: 'guide',
      appName: 'Safari',
      reason: 'Auditor trying to request desktop grant',
    }).promise;
    expect(reviewRes.error).toBe(true);
    expect(reviewRes.text).toMatch(/read-only/i);

    expect(reqSpy).not.toHaveBeenCalled();
  });

  it('returns alreadyActive grant without re-prompting, and returns actionable error when multiple devices are connected', async () => {
    const { driver, grants, invokeTool } = await setupHost();
    const existing = grants.grant({
      sessionId: 's-main',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Safari',
      bundleId: 'com.apple.Safari',
      pid: 4201,
      windowId: 8801,
    });
    const reqSpy = vi.spyOn(driver, 'requestHostApproval');

    // Exact app match -> returns existing grant without prompting.
    const repeatRes = await invokeTool('s-main', 'desktop_request_grant', {
      posture: 'app',
      appName: 'Safari',
      reason: 'Need Safari again',
    }).promise;
    expect(repeatRes.error).toBeUndefined();
    expect(JSON.parse(repeatRes.text)).toEqual({
      granted: true,
      alreadyActive: true,
      grant: existing,
    });

    // Lower posture (guide) also covered by active app grant -> no prompt.
    const guideCoverRes = await invokeTool('s-main', 'desktop_request_grant', {
      posture: 'guide',
      appName: 'Safari',
      reason: 'Highlight button in Safari',
    }).promise;
    expect(JSON.parse(guideCoverRes.text)).toMatchObject({
      granted: true,
      alreadyActive: true,
      grant: { id: existing.id },
    });
    expect(reqSpy).not.toHaveBeenCalled();

    // Ambiguous multiple devices without deviceId -> actionable error listing connected deviceIds.
    const multi = await setupHost({
      clients: [
        {
          deviceId: 'mac-studio',
          connectedAt: Date.now(),
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
          transport: 'unix',
        },
        {
          deviceId: 'macbook-pro',
          connectedAt: Date.now(),
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
          transport: 'remote',
        },
      ],
    });
    const ambigRes = await multi.invokeTool('s-main', 'desktop_request_grant', {
      posture: 'app',
      appName: 'Safari',
      reason: 'Inspect Safari',
    }).promise;
    expect(ambigRes.error).toBe(true);
    expect(ambigRes.text).toContain('mac-studio');
    expect(ambigRes.text).toContain('macbook-pro');
  });

  it('cancels pending grant requests cleanly on emergency stop and session exit without minting', async () => {
    const { driver, stateDir, grants, invokeTool } = await setupHost();

    // 1. Emergency stop cancels pending request without minting.
    const { promise: stopPromise } = invokeTool('s-main', 'desktop_request_grant', {
      posture: 'app',
      appName: 'Safari',
      reason: 'Wait for emergency stop',
    });
    await waitFor<PendingRequest>(() => driver.live('s-main')?.pending[0]);
    expect(driver.cancelHostApprovals(undefined, 'emergency_stop')).toBe(1);
    const stopRes = await stopPromise;
    expect(JSON.parse(stopRes.text)).toEqual({ granted: false, reason: 'emergency_stop' });
    expect(grants.list('s-main')).toHaveLength(0);

    // 2. Session stop cancels pending request cleanly without minting.
    const { promise: exitPromise } = invokeTool('s-main', 'desktop_request_grant', {
      posture: 'app',
      appName: 'Notes',
      reason: 'Wait for session exit',
    });
    await waitFor<PendingRequest>(() => driver.live('s-main')?.pending[0]);
    rmSync(join(stateDir, 'sessions', 's-main', 'runner.json'), { force: true });
    await driver.stop('s-main', 'mac-oskar');
    const exitRes = await exitPromise;
    expect(JSON.parse(exitRes.text)).toEqual({ granted: false, reason: 'session_exited' });
    expect(grants.list('s-main')).toHaveLength(0);
  });

  it('serializes concurrent identical grant requests so only one card prompts and both receive the same active grant', async () => {
    const { driver, grants, invokeTool } = await setupHost();
    const reqSpy = vi.spyOn(driver, 'requestHostApproval');

    const first = invokeTool('s-main', 'desktop_request_grant', {
      posture: 'app',
      appName: 'Safari',
      reason: 'First parallel Safari request',
    });
    const second = invokeTool('s-main', 'desktop_request_grant', {
      posture: 'app',
      appName: 'Safari',
      reason: 'Second parallel Safari request',
    });

    const req = await waitFor<PendingRequest>(() => driver.live('s-main')?.pending[0]);
    // Only ONE approval card is active at a time.
    expect(driver.live('s-main')?.pending).toHaveLength(1);
    await driver.answer('s-main', req.requestId, { behavior: 'allow' }, 'mac-oskar');

    const [a1, a2] = await Promise.all([first.promise, second.promise]);
    const p1 = JSON.parse(a1.text) as { granted: boolean; alreadyActive?: boolean; grant: { id: string } };
    const p2 = JSON.parse(a2.text) as { granted: boolean; alreadyActive?: boolean; grant: { id: string } };
    expect(p1.granted).toBe(true);
    expect(p2.granted).toBe(true);
    expect(p2.alreadyActive).toBe(true);
    expect(p2.grant.id).toBe(p1.grant.id);
    expect(grants.hasGrantAccess(p1.grant.id, 's-main')).toBe(true);
    expect(reqSpy).toHaveBeenCalledTimes(1);
  });

  it('does not replay a dead in-memory grantId after host restart', async () => {
    const { driver, stateDir, bridge, invokeTool } = await setupHost();
    const first = invokeTool('s-main', 'desktop_request_grant', {
      posture: 'guide',
      appName: 'Notes',
      reason: 'Highlight sprint item',
    });
    const req = await waitFor<PendingRequest>(() => driver.live('s-main')?.pending[0]);
    await driver.answer('s-main', req.requestId, { behavior: 'allow' }, 'mac-oskar');
    const firstAns = JSON.parse((await first.promise).text) as { granted: boolean; grant: { id: string } };
    expect(firstAns.granted).toBe(true);

    // Simulate a host restart: fresh in-memory DesktopGrantStore + fresh Messaging over the SAME SQLite DB!
    const db2 = new Db(join(stateDir, 'superspace.db'));
    cleanups.push(() => db2.close());
    const freshGrants = new DesktopGrantStore();
    const freshAgent = new DesktopAgentController({ grants: freshGrants, bridge });
    const replayedAnswers: ToolAnswer[] = [];
    const { driver: driver2 } = await createAttachedDriver([{ id: 's-main', permissionMode: 'default' }]);
    vi.spyOn(driver2, 'toolCallWaiting').mockReturnValue(true);
    vi.spyOn(driver2, 'toolResult').mockImplementation(async (_sid, _cid, ans) => {
      replayedAnswers.push(ans);
    });
    const messaging2 = new Messaging(driver2, { db: db2, desktopAgent: freshAgent });
    await messaging2.load();
    messaging2.start();
    cleanups.push(() => messaging2.close());

    // Replay the exact same callId (`first.callId`) that was persisted in SQLite before restart.
    driver2.emit('tool-call', 's-main', {
      id: first.callId,
      tool: 'desktop_request_grant',
      args: { posture: 'guide', appName: 'Notes', reason: 'Highlight sprint item' },
      t: Date.now(),
    });
    const replayed = await waitFor(() => replayedAnswers[0]);
    expect(JSON.parse(replayed.text)).toEqual({ granted: false, reason: 'host_restarted_grant_expired' });
  });

  it('does not enqueue an orphaned approval card if the session is archived while listTargets is in flight', async () => {
    const { driver, stateDir } = await createAttachedDriver([{ id: 's-arch', permissionMode: 'default' }]);
    const grants = new DesktopGrantStore();
    let releaseTargets!: () => void;
    const targetsGate = new Promise<void>((resolve) => {
      releaseTargets = resolve;
    });
    const slowBridge: DesktopBridgeDriver = {
      ...makeMockBridge(),
      listTargets: async (deviceId) => {
        await targetsGate;
        return makeMockBridge().listTargets(deviceId);
      },
    };
    const desktopAgent = new DesktopAgentController({ grants, bridge: slowBridge });
    const db = new Db(join(stateDir, 'superspace.db'));
    cleanups.push(() => db.close());

    let archived = false;
    const answers: ToolAnswer[] = [];
    vi.spyOn(driver, 'toolCallWaiting').mockReturnValue(true);
    vi.spyOn(driver, 'toolResult').mockImplementation(async (_sid, _cid, ans) => {
      answers.push(ans);
    });
    const messaging = new Messaging(driver, {
      db,
      desktopAgent,
      hidden: (id) => id === 's-arch' && archived,
    });
    await messaging.load();
    messaging.start();
    cleanups.push(() => messaging.close());

    const reqSpy = vi.spyOn(driver, 'requestHostApproval');
    driver.emit('tool-call', 's-arch', {
      id: 'tc-arch-1',
      tool: 'desktop_request_grant',
      args: { posture: 'app', appName: 'Safari', reason: 'Archive mid-lookup test' },
      t: Date.now(),
    });
    // Wait a tick so `listTargets` is in flight, then archive the session & cancel approvals.
    await new Promise((r) => setTimeout(r, 25));
    archived = true;
    driver.cancelHostApprovals('s-arch', 'session_archived');
    releaseTargets();

    const ans = await waitFor(() => answers[0]);
    expect(JSON.parse(ans.text)).toEqual({ granted: false, reason: 'session_inactive' });
    expect(driver.live('s-arch')?.pending).toHaveLength(0);
    expect(reqSpy).not.toHaveBeenCalled();
  });
});
