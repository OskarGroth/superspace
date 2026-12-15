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
    expect(req.title).toBe('Allow Ari in Safari?');
    expect(req.description).toBe('Inspect broken CSS in the preview tab');
    expect(req.decisionReason).toBe('mac-studio · Safari · 10 min');
    expect(req.decisionReason).not.toMatch(/Device:|window #|pid |delegatable/i);
    expect(req.input).toEqual({
      target: 'Safari — Localhost Preview — Dashboard',
      device: 'mac-studio',
      duration: '10 min',
      reason: 'Inspect broken CSS in the preview tab',
    });
    expect(req.input).not.toHaveProperty('pid');
    expect(req.input).not.toHaveProperty('windowId');
    expect(req.input).not.toHaveProperty('bundleId');
    expect(req.input).not.toHaveProperty('delegatable');
    expect(req.input).not.toHaveProperty('deviceId');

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
    expect(JSON.parse(answer.text)).toMatchObject({
      granted: false,
      reason: 'Skip Notes',
      userMessage: 'Skip Notes',
    });
    expect(grants.list('s-main')).toHaveLength(0);
  });

  it('auto-mints session grant cleanly in root Super mode without redundant popup while still enforcing Hard-Deny and allowDesktopMode', async () => {
    const { driver, grants, invokeTool } = await setupHost({ allowDesktopMode: false });
    const reqSpy = vi.spyOn(driver, 'requestHostApproval');

    // Non-excluded app target in root Super mode mints immediately without blocking on a popup.
    const answer = await invokeTool('s-super', 'desktop_request_grant', {
      posture: 'app',
      appName: 'Safari',
      reason: 'Check layout in Super mode',
    }).promise;
    expect(answer.error).toBeUndefined();
    const parsed = JSON.parse(answer.text) as {
      granted: boolean;
      autoGranted?: boolean;
      grant: { id: string; grantedBy: string; posture: string; appName: string; expiresAt: number; createdAt: number };
    };
    expect(parsed.granted).toBe(true);
    expect(parsed.autoGranted).toBe(true);
    expect(parsed.grant).toMatchObject({
      grantedBy: 'super_session',
      posture: 'app',
      appName: 'Safari',
    });
    expect(parsed.grant.expiresAt - parsed.grant.createdAt).toBe(60 * 60_000);
    expect(grants.list('s-super')).toHaveLength(1);
    expect(reqSpy).not.toHaveBeenCalled();

    // Super mode STILL respects explicit allowDesktopMode: false.
    const deskBlocked = await invokeTool('s-super', 'desktop_request_grant', {
      posture: 'desktop',
      reason: 'Try desktop while disabled',
    }).promise;
    expect(deskBlocked.error).toBe(true);
    expect(deskBlocked.text).toMatch(/disabled/i);

    // Super mode STILL hard-refuses permanently excluded apps (1Password, Keychain, etc.).
    const deniedRes = await invokeTool('s-super', 'desktop_request_grant', {
      posture: 'app',
      appName: '1Password',
      reason: 'Try excluded app in Super mode',
    }).promise;
    expect(deniedRes.error).toBe(true);
    expect(deniedRes.text).toMatch(/permanently excluded/i);
    expect(reqSpy).not.toHaveBeenCalled();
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

    // Valid desktop grant request leads with defaultToNo + requiresBiometric + suppressAlwaysAllowRule + clean copy.
    const { promise: okPromise } = invokeTool('s-main', 'desktop_request_grant', {
      posture: 'desktop',
      reason: 'Arrange two windows side by side',
      ttlMinutes: 99, // clamped to 60 (1 hr)
    });
    const req = await waitFor<PendingRequest>(() => driver.live('s-main')?.pending[0]);
    expect(req.defaultToNo).toBe(true);
    expect(req.requiresBiometric).toBe(true);
    expect(req.suppressAlwaysAllowRule).toBe(true);
    expect(req.title).toBe('Allow Ari to control mac-studio?');
    expect(req.description).toBe('Arrange two windows side by side');
    expect(req.decisionReason).toBe('mac-studio · Control apps · 1 hr');
    expect(req.input).toEqual({
      target: 'All apps',
      device: 'mac-studio',
      duration: '1 hr',
      reason: 'Arrange two windows side by side',
    });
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

describe('Skydive-style Embodied Desktop permissions & Apple-quiet approval copy', () => {
  async function setupSkydiveHost(opts?: {
    allowDesktopMode?: boolean;
    screenRecording?: boolean;
    observeFencePid?: number;
    sessions?: Array<{
      id: string;
      permissionMode?: PermissionMode;
      parent?: string;
    }>;
  }) {
    const deviceId = 'mac-620d7549-6cc5-42';
    const sessions = opts?.sessions ?? [
      { id: 's-default', permissionMode: 'default' },
      { id: 's-plan', permissionMode: 'plan' },
      { id: 's-super', permissionMode: 'super' },
      { id: 's-child-super', permissionMode: 'super', parent: 's-default' },
    ];
    const { driver, stateDir } = await createAttachedDriver(sessions);
    const db = new Db(join(stateDir, 'superspace.db'));
    cleanups.push(() => db.close());

    const grants = new DesktopGrantStore({
      ...(opts?.allowDesktopMode !== undefined ? { allowDesktopMode: opts.allowDesktopMode } : {}),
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

    const clients: DesktopConnectedClientInfo[] = [
      {
        deviceId,
        label: 'oskars-mbp-2',
        deviceName: 'oskars-mbp-2',
        connectedAt: Date.now(),
        capabilities: {
          screenRecording: opts?.screenRecording !== false,
          accessibility: true,
          inputMonitoring: true,
        },
        transport: 'remote',
      },
    ];
    const targets: DesktopTargetInfo[] = [
      {
        deviceId,
        appName: 'Safari',
        bundleId: 'com.apple.Safari',
        pid: 9151,
        windowId: 1437,
        windowTitle: 'Google Antigravity',
      },
      {
        deviceId,
        appName: '1Password',
        bundleId: 'com.1password.1password',
        pid: 6666,
        windowId: 9999,
        windowTitle: 'Vault',
      },
      {
        deviceId,
        appName: 'Keychain Access',
        bundleId: 'com.apple.keychainaccess',
        pid: 6668,
        windowId: 9997,
        windowTitle: 'login',
      },
      {
        deviceId,
        appName: 'System Settings',
        bundleId: 'com.apple.systempreferences',
        pid: 6669,
        windowId: 9996,
        windowTitle: 'Privacy & Security',
      },
      {
        deviceId,
        appName: 'Superspace',
        bundleId: 'sh.superspace.app',
        pid: 6670,
        windowId: 9995,
        windowTitle: 'Superspace',
      },
      {
        deviceId,
        appName: 'KeePassXC',
        bundleId: 'org.keepassxc.keepassxc',
        pid: 6671,
        windowId: 9994,
        windowTitle: 'Database.kdbx',
      },
    ];

    const actCalls: Array<Record<string, unknown>> = [];
    const bridge: DesktopBridgeDriver = {
      connectedClients: () => clients.map((c) => ({ ...c, capabilities: { ...c.capabilities } })),
      isConnected: (id) => clients.some((c) => c.deviceId === id),
      listTargets: async (id) => (id ? targets.filter((t) => t.deviceId === id) : [...targets]),
      observe: async (params) => ({
        fence: {
          frameId: 'frame-sky-1',
          displayTimeMs: Date.now(),
          deviceId: params.deviceId,
          pid: opts?.observeFencePid ?? params.pid ?? 0,
          ...(params.windowId !== undefined ? { windowId: params.windowId } : {}),
          axRevision: 1,
          scaleFactor: 2,
        },
        elements: [{ n: 1, role: 'AXButton', name: 'Open', x: 100, y: 120, w: 80, h: 30, enabled: true }],
      }),
      act: async (params) => {
        actCalls.push(params as unknown as Record<string, unknown>);
        return {
          ok: true,
          executedCount: params.actions.length,
          summaries: params.actions.map((a) => a.summary),
        };
      },
      point: async (params) => ({
        ok: true,
        frameId: params.frameId ?? 'frame-sky-1',
        x: 140,
        y: 135,
        confidence: 0.96,
        matchedText: 'Open',
        source: 'vision_ocr',
      }),
    };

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
    const invokeTool = (sessionId: string, tool: string, args: Record<string, unknown>) => {
      const callId = `sky-${++seq}`;
      let set = waitingCalls.get(sessionId);
      if (!set) {
        set = new Set();
        waitingCalls.set(sessionId, set);
      }
      set.add(callId);
      const call: ToolCall = { id: callId, tool, args, t: Date.now() };
      driver.emit('tool-call', sessionId, call);
      return { callId, promise: waitFor(() => toolAnswers.get(`${sessionId}:${callId}`), 4000) };
    };

    return { deviceId, driver, grants, bridge, desktopAgent, messaging, invokeTool, actCalls };
  }

  it('allows read-only desktop_observe and desktop_point without grantId on non-excluded targets while hard-denying excluded apps', async () => {
    const { deviceId, grants, invokeTool } = await setupSkydiveHost();

    // 1. Direct read-only screen observation with NO grantId succeeds and never mints a mutating grant.
    const obsRes = await invokeTool('s-default', 'desktop_observe', {}).promise;
    expect(obsRes.error).toBeUndefined();
    const obsJson = JSON.parse(obsRes.text) as Record<string, unknown>;
    expect(obsJson).toMatchObject({
      readOnly: true,
      deviceId,
      posture: 'guide',
      appName: 'Screen',
    });
    expect(obsJson.grantId).toBeUndefined();
    expect(grants.list('s-default')).toHaveLength(0);

    // 2. Direct read-only observe targeting a specific non-excluded app works with grantId: "auto".
    const safariObs = await invokeTool('s-default', 'desktop_observe', {
      grantId: 'auto',
      appName: 'Safari',
    }).promise;
    expect(safariObs.error).toBeUndefined();
    expect(JSON.parse(safariObs.text)).toMatchObject({
      readOnly: true,
      deviceId,
      appName: 'Safari',
    });

    // 3. Direct read-only desktop_point without grantId succeeds.
    const pointRes = await invokeTool('s-default', 'desktop_point', {
      instruction: 'Open button',
    }).promise;
    expect(pointRes.error).toBeUndefined();
    const pointJson = JSON.parse(pointRes.text) as Record<string, unknown>;
    expect(pointJson).toMatchObject({
      ok: true,
      readOnly: true,
      deviceId,
      x: 140,
      y: 135,
      source: 'vision_ocr',
    });
    expect(pointJson.grantId).toBeUndefined();

    // 4. Hard-Deny apps ALWAYS refused (403) on grantless observe & point — by appName, pid, or windowId!
    const deniedInputs: Array<Record<string, unknown>> = [
      { appName: '1Password' },
      { appName: 'Keychain Access' },
      { appName: 'System Settings' },
      { appName: 'Superspace' },
      { appName: 'KeePassXC' },
      { pid: 6666 }, // 1Password pid
      { windowId: 9997 }, // Keychain windowId
    ];
    for (const input of deniedInputs) {
      const deniedObs = await invokeTool('s-default', 'desktop_observe', input).promise;
      expect(deniedObs.error).toBe(true);
      expect(deniedObs.text).toMatch(/permanently excluded/i);

      const deniedPt = await invokeTool('s-default', 'desktop_point', {
        ...input,
        instruction: 'Click reveal',
      }).promise;
      expect(deniedPt.error).toBe(true);
      expect(deniedPt.text).toMatch(/permanently excluded/i);
    }

    // 5. Returned fence PID pointing to an excluded app is ALSO refused before disclosing frame bytes!
    const excludedFenceHost = await setupSkydiveHost({ observeFencePid: 6666 });
    const fencedOut = await excludedFenceHost.invokeTool('s-default', 'desktop_observe', {}).promise;
    expect(fencedOut.error).toBe(true);
    expect(fencedOut.text).toMatch(/permanently excluded/i);

    // 6. Missing macOS Screen Recording permission refuses grantless observe cleanly.
    const noScreenRec = await setupSkydiveHost({ screenRecording: false });
    const noCapRes = await noScreenRec.invokeTool('s-default', 'desktop_observe', {}).promise;
    expect(noCapRes.error).toBe(true);
    expect(noCapRes.text).toContain('Screen Recording permission is required on oskars-mbp-2');
  });

  it('enables grantless super-mode desktop_act while enforcing Hard-Deny, Always-Confirm Touch ID card, Plan cap, and lineage ceiling', async () => {
    const { deviceId, driver, grants, invokeTool, actCalls } = await setupSkydiveHost();
    expect(grants.isDesktopModeAllowed()).toBe(true);

    // 1. Root Super mode desktop_act works without pre-granting and reuses a 60m super_session desktop grant.
    const act1 = await invokeTool('s-super', 'desktop_act', {
      actions: [{ type: 'click', x: 200, y: 220, summary: 'Click Refresh button' }],
    }).promise;
    expect(act1.error).toBeUndefined();
    const parsed1 = JSON.parse(act1.text) as { ok: boolean; grantId: string; posture: string };
    expect(parsed1.ok).toBe(true);
    expect(parsed1.posture).toBe('desktop');
    const superGrants = grants.list('s-super');
    expect(superGrants).toHaveLength(1);
    expect(superGrants[0]).toMatchObject({
      id: parsed1.grantId,
      deviceId,
      posture: 'desktop',
      grantedBy: 'super_session',
    });
    expect(superGrants[0]!.expiresAt - superGrants[0]!.createdAt).toBe(60 * 60_000);

    // Second super-mode desktop_act with grantId: "auto" reuses the exact same session grant.
    const act2 = await invokeTool('s-super', 'desktop_act', {
      grantId: 'auto',
      actions: [{ type: 'move', x: 240, y: 260, summary: 'Hover sidebar item' }],
    }).promise;
    expect(act2.error).toBeUndefined();
    expect((JSON.parse(act2.text) as { grantId: string }).grantId).toBe(parsed1.grantId);
    expect(grants.list('s-super')).toHaveLength(1);

    // 2. Super mode STILL enforces Hard-Deny (excluded apps & password/credential actions).
    const hardDeniedApp = await invokeTool('s-super', 'desktop_act', {
      appName: '1Password',
      actions: [{ type: 'click', x: 100, y: 100, summary: 'Click item' }],
    }).promise;
    expect(hardDeniedApp.error).toBe(true);
    expect(hardDeniedApp.text).toMatch(/permanently excluded/i);

    const hardDeniedCred = await invokeTool('s-super', 'desktop_act', {
      actions: [{ type: 'type', text: 'hunter2', summary: 'Type sudo password into prompt' }],
    }).promise;
    expect(hardDeniedCred.error).toBe(true);
    expect(hardDeniedCred.text).toMatch(/Hard-denied/i);

    // 3. Super mode STILL pauses on Always-Confirm destructive actions with clean Apple-quiet Touch ID card!
    const { promise: destructivePromise } = invokeTool('s-super', 'desktop_act', {
      actions: [{ type: 'click', x: 300, y: 310, summary: 'Click Delete Project button' }],
    });
    const confirmReq = await waitFor<PendingRequest>(() => driver.live('s-super')?.pending[0]);
    expect(confirmReq.requiresBiometric).toBe(true);
    expect(confirmReq.defaultToNo).toBe(true);
    expect(confirmReq.suppressAlwaysAllowRule).toBe(true);
    expect(confirmReq.title).toBe('Confirm action on oskars-mbp-2?');
    expect(confirmReq.description).toBe('Click Delete Project button');
    expect(confirmReq.decisionReason).toBe('oskars-mbp-2 · Requires confirmation');
    expect(confirmReq.decisionReason).not.toContain(deviceId);
    expect(confirmReq.input).toEqual({
      action: 'Click Delete Project button',
      target: 'oskars-mbp-2',
      device: 'oskars-mbp-2',
    });
    await driver.answer('s-super', confirmReq.requestId, { behavior: 'allow' }, 'mac-oskar', {
      expectedRevision: confirmReq.revision,
    });
    const destructiveAns = await destructivePromise;
    expect(destructiveAns.error).toBeUndefined();
    expect(actCalls).toHaveLength(3);

    // 4. Plan mode NEVER mutates via desktop_act (even without grantId).
    const planAct = await invokeTool('s-plan', 'desktop_act', {
      actions: [{ type: 'click', x: 100, y: 100, summary: 'Try click in plan mode' }],
    }).promise;
    expect(planAct.error).toBe(true);
    expect(planAct.text).toMatch(/Plan mode/i);
    expect(grants.list('s-plan')).toHaveLength(0);

    // 5. Child session with super mode under a default parent CANNOT auto-grant (lineage ceiling enforced!).
    const childAct = await invokeTool('s-child-super', 'desktop_act', {
      actions: [{ type: 'click', x: 100, y: 100, summary: 'Child trying to escalate' }],
    }).promise;
    expect(childAct.error).toBe(true);
    expect(childAct.text).toMatch(/desktop_request_grant/i);
    expect(grants.list('s-child-super')).toHaveLength(0);
  });

  it('requires explicit approval in default mode with calm Apple-quiet copy (60m default, friendly device name, zero raw debug noise) and surfaces user follow-up messages on denial', async () => {
    const { deviceId, driver, grants, invokeTool } = await setupSkydiveHost();

    // 1. Default mode desktop_act without grantId is refused — never auto-grants!
    const deniedAct = await invokeTool('s-default', 'desktop_act', {
      actions: [{ type: 'click', x: 120, y: 120, summary: 'Click button without grant' }],
    }).promise;
    expect(deniedAct.error).toBe(true);
    expect(deniedAct.text).toMatch(/desktop_request_grant/i);
    expect(grants.list('s-default')).toHaveLength(0);

    // 2. desktop_request_grant defaults to 60m (1 hr) and uses friendly device name "oskars-mbp-2" with zero UUID/PID/window#/delegatable noise.
    const { promise: reqPromise } = invokeTool('s-default', 'desktop_request_grant', {
      posture: 'desktop',
      reason: 'Help organize your Safari tabs',
    });
    const req = await waitFor<PendingRequest>(() => driver.live('s-default')?.pending[0]);
    expect(req.title).toBe('Allow Ari to control oskars-mbp-2?');
    expect(req.description).toBe('Help organize your Safari tabs');
    expect(req.decisionReason).toBe('oskars-mbp-2 · Control apps · 1 hr');
    expect(req.title).not.toContain(deviceId);
    expect(req.description).not.toContain(deviceId);
    expect(req.decisionReason).not.toContain(deviceId);
    expect(req.decisionReason).not.toMatch(/Device:|window #|pid |delegatable/i);
    expect(req.input).toEqual({
      target: 'All apps',
      device: 'oskars-mbp-2',
      duration: '1 hr',
      reason: 'Help organize your Safari tabs',
    });

    // 3. When user replies with a question instead of approving, tool result surfaces clean userMessage + instruction.
    await driver.answer(
      's-default',
      req.requestId,
      {
        behavior: 'deny',
        message: "User replied instead of approving: why can't you change yourself to super mode",
      },
      'oskars-mbp-2',
    );
    const deniedRes = await reqPromise;
    expect(deniedRes.error).toBeUndefined();
    expect(JSON.parse(deniedRes.text)).toEqual({
      granted: false,
      reason: "User replied instead of approving: why can't you change yourself to super mode",
      userMessage: "why can't you change yourself to super mode",
      instruction:
        'The user responded with a message instead of approving. Answer their message directly rather than retrying the grant request.',
    });
    expect(grants.list('s-default')).toHaveLength(0);
  });

  it('respects explicit allowDesktopMode: false opt-out even in Super mode while allowing app-scoped actions', async () => {
    const { grants, invokeTool } = await setupSkydiveHost({ allowDesktopMode: false });
    expect(grants.isDesktopModeAllowed()).toBe(false);

    // Raw HID desktop click is blocked when allowDesktopMode is explicitly false — even in Super mode!
    const rawBlocked = await invokeTool('s-super', 'desktop_act', {
      actions: [{ type: 'click', x: 150, y: 150, summary: 'Click button' }],
    }).promise;
    expect(rawBlocked.error).toBe(true);
    expect(rawBlocked.text).toMatch(/disabled/i);

    // Non-raw app action targeting Safari auto-mints an app-scoped super_session grant cleanly.
    const appAct = await invokeTool('s-super', 'desktop_act', {
      appName: 'Safari',
      actions: [{ type: 'scroll', dx: 0, dy: -200, summary: 'Scroll Safari down' }],
    }).promise;
    expect(appAct.error).toBeUndefined();
    const parsed = JSON.parse(appAct.text) as { ok: boolean; posture: string; appName: string };
    expect(parsed).toMatchObject({ ok: true, posture: 'app', appName: 'Safari' });
    expect(grants.list('s-super')[0]).toMatchObject({
      posture: 'app',
      appName: 'Safari',
      grantedBy: 'super_session',
    });
  });

  it('shares the exact same grantId across super-mode desktop_observe -> desktop_point -> desktop_act (whole desktop & app-targeted) and rejects cross-grant frameIds', async () => {
    const { deviceId, grants, invokeTool, actCalls } = await setupSkydiveHost();

    // 1. Whole-desktop super loop: observe -> point -> act (el_press by ref) all share one super_session grantId.
    const obsRes = await invokeTool('s-super', 'desktop_observe', {}).promise;
    expect(obsRes.error).toBeUndefined();
    const obsJson = JSON.parse(obsRes.text) as { grantId?: string; readOnly?: boolean; fence: { frameId: string } };
    expect(obsJson.grantId).toMatch(/^dgrant-/);
    expect(obsJson.readOnly).toBeUndefined();

    const ptRes = await invokeTool('s-super', 'desktop_point', {
      instruction: 'Open button',
      frameId: obsJson.fence.frameId,
    }).promise;
    expect(ptRes.error).toBeUndefined();
    const ptJson = JSON.parse(ptRes.text) as { grantId?: string; readOnly?: boolean };
    expect(ptJson.grantId).toBe(obsJson.grantId);
    expect(ptJson.readOnly).toBeUndefined();

    const actRes = await invokeTool('s-super', 'desktop_act', {
      frameId: obsJson.fence.frameId,
      actions: [{ type: 'el_press', ref: 1, summary: 'Press Open button' }],
    }).promise;
    expect(actRes.error).toBeUndefined();
    const actJson = JSON.parse(actRes.text) as { ok: boolean; grantId: string };
    expect(actJson.ok).toBe(true);
    expect(actJson.grantId).toBe(obsJson.grantId);
    expect(actCalls[0]?.grantId).toBe(obsJson.grantId);
    expect(actCalls[0]?.frameId).toBe(obsJson.fence.frameId);

    // 2. App-targeted super loop (Safari): observe -> act share exact same Safari app grantId even when act omits appName & grantId.
    const safariObs = await invokeTool('s-super', 'desktop_observe', { appName: 'Safari' }).promise;
    expect(safariObs.error).toBeUndefined();
    const safariObsJson = JSON.parse(safariObs.text) as { grantId?: string; appName: string; fence: { frameId: string } };
    expect(safariObsJson.grantId).toMatch(/^dgrant-/);
    expect(safariObsJson.grantId).not.toBe(obsJson.grantId);
    expect(safariObsJson.appName).toBe('Safari');

    const safariAct = await invokeTool('s-super', 'desktop_act', {
      appName: 'Safari',
      frameId: safariObsJson.fence.frameId,
      actions: [{ type: 'el_press', ref: 1, summary: 'Press Open in Safari' }],
    }).promise;
    expect(safariAct.error).toBeUndefined();
    const safariActJson = JSON.parse(safariAct.text) as { ok: boolean; grantId: string };
    expect(safariActJson.grantId).toBe(safariObsJson.grantId);
    expect(actCalls[1]?.grantId).toBe(safariObsJson.grantId);

    // 3. Cross-grant frameId isolation: a frameId observed under read-only scope in default mode is NEVER accepted under a different grantId!
    const roObs = await invokeTool('s-default', 'desktop_observe', {}).promise;
    expect(roObs.error).toBeUndefined();
    const roJson = JSON.parse(roObs.text) as { readOnly?: boolean; fence: { frameId: string } };
    expect(roJson.readOnly).toBe(true);

    const humanGrant = grants.grant({
      sessionId: 's-default',
      deviceId,
      posture: 'app',
      appName: 'Safari',
      bundleId: 'com.apple.Safari',
      pid: 9151,
      windowId: 1437,
    });
    const staleCrossGrant = await invokeTool('s-default', 'desktop_act', {
      grantId: humanGrant.id,
      frameId: roJson.fence.frameId,
      actions: [{ type: 'el_press', ref: 1, summary: 'Reuse read-only frameId under new grant' }],
    }).promise;
    expect(staleCrossGrant.error).toBe(true);
    expect(staleCrossGrant.text).toMatch(/Stale or unknown frameId/i);

    // 4. Child session in super mode under default parent still stays strictly read-only on observe (never auto-mints!).
    const childObs = await invokeTool('s-child-super', 'desktop_observe', {}).promise;
    expect(childObs.error).toBeUndefined();
    expect(JSON.parse(childObs.text)).toMatchObject({ readOnly: true, appName: 'Screen' });
    expect(grants.list('s-child-super')).toHaveLength(0);
  });

  it('uses consistent resolvePreferredDeviceId and ambiguous_device policy across observe, point, act, and requestGrant', async () => {
    const macStudioId = 'mac-studio-local';
    const mbpId = 'mac-620d7549-6cc5-42';
    const { driver, stateDir } = await createAttachedDriver([
      { id: 's-ambig', permissionMode: 'super' },
      { id: 's-pref', permissionMode: 'super' },
      { id: 's-pref-default', permissionMode: 'default' },
    ]);
    const db = new Db(join(stateDir, 'superspace.db'));
    cleanups.push(() => db.close());

    const grants = new DesktopGrantStore({
      resolveSessionLineage: (sid) => {
        const meta = driver.meta(sid);
        return meta ? { permissionMode: meta.settings?.permissionMode ?? 'default' } : null;
      },
    });
    const clients: DesktopConnectedClientInfo[] = [
      {
        deviceId: macStudioId,
        label: 'Mac Studio',
        connectedAt: Date.now(),
        capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        transport: 'unix',
      },
      {
        deviceId: mbpId,
        label: 'oskars-mbp-2',
        connectedAt: Date.now(),
        capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        transport: 'remote',
      },
    ];
    const bridge: DesktopBridgeDriver = {
      connectedClients: () => clients.map((c) => ({ ...c, capabilities: { ...c.capabilities } })),
      isConnected: (id) => clients.some((c) => c.deviceId === id),
      listTargets: async (id) => [
        {
          deviceId: id ?? mbpId,
          appName: 'Safari',
          bundleId: 'com.apple.Safari',
          pid: 9151,
          windowId: 1437,
          windowTitle: 'Dashboard',
        },
      ],
      observe: async (params) => ({
        fence: {
          frameId: `frame-${params.deviceId}`,
          displayTimeMs: Date.now(),
          deviceId: params.deviceId,
          pid: params.pid ?? 0,
          axRevision: 1,
          scaleFactor: 2,
        },
        elements: [],
      }),
      act: async (params) => ({
        ok: true,
        executedCount: params.actions.length,
        summaries: params.actions.map((a) => a.summary),
      }),
      point: async (params) => ({
        ok: true,
        frameId: `frame-${params.deviceId}`,
        x: 50,
        y: 60,
        confidence: 0.9,
        source: 'vision_ocr',
      }),
    };

    const desktopAgent = new DesktopAgentController({
      grants,
      bridge,
      resolvePreferredDeviceId: (sid) => (sid === 's-pref' || sid === 's-pref-default' ? mbpId : undefined),
    });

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
    const invoke = (sid: string, tool: string, args: Record<string, unknown>) => {
      const callId = `dev-${++seq}`;
      let set = waitingCalls.get(sid);
      if (!set) {
        set = new Set();
        waitingCalls.set(sid, set);
      }
      set.add(callId);
      driver.emit('tool-call', sid, { id: callId, tool, args, t: Date.now() });
      return waitFor(() => toolAnswers.get(`${sid}:${callId}`), 4000);
    };

    // 1. Without a preferred device, ALL 4 tools throw the same crisp ambiguous_device error listing friendly names + deviceIds.
    const ambigObs = await invoke('s-ambig', 'desktop_observe', {});
    const ambigPt = await invoke('s-ambig', 'desktop_point', { instruction: 'Search' });
    const ambigAct = await invoke('s-ambig', 'desktop_act', {
      actions: [{ type: 'move', x: 10, y: 20, summary: 'Move cursor' }],
    });
    const ambigReq = await invoke('s-ambig', 'desktop_request_grant', {
      posture: 'desktop',
      reason: 'Control desktop',
    });
    for (const res of [ambigObs, ambigPt, ambigAct, ambigReq]) {
      expect(res.error).toBe(true);
      expect(res.text).toContain('Mac Studio (mac-studio-local)');
      expect(res.text).toContain('oskars-mbp-2 (mac-620d7549-6cc5-42)');
    }

    // 2. With resolvePreferredDeviceId returning oskars-mbp-2, ALL 4 tools consistently pick oskars-mbp-2!
    const prefObs = await invoke('s-pref', 'desktop_observe', {});
    expect(prefObs.error).toBeUndefined();
    expect(JSON.parse(prefObs.text)).toMatchObject({ deviceId: mbpId });

    const prefPt = await invoke('s-pref', 'desktop_point', { instruction: 'Search' });
    expect(prefPt.error).toBeUndefined();
    expect(JSON.parse(prefPt.text)).toMatchObject({ ok: true, frameId: `frame-${mbpId}` });

    const prefAct = await invoke('s-pref', 'desktop_act', {
      actions: [{ type: 'move', x: 10, y: 20, summary: 'Move cursor' }],
    });
    expect(prefAct.error).toBeUndefined();
    expect(JSON.parse(prefAct.text)).toMatchObject({ ok: true, deviceId: mbpId });

    const prefReqPromise = invoke('s-pref-default', 'desktop_request_grant', {
      posture: 'desktop',
      reason: 'Help in Safari',
    });
    const prefCard = await waitFor<PendingRequest>(() => driver.live('s-pref-default')?.pending[0]);
    expect(prefCard.title).toBe('Allow Ari to control oskars-mbp-2?');
    expect(prefCard.decisionReason).toBe('oskars-mbp-2 · Control apps · 1 hr');
    await driver.answer('s-pref-default', prefCard.requestId, { behavior: 'deny' }, 'oskars-mbp-2');
    await prefReqPromise;
  });

  it('surfaces "Shared with sub-agents" on Approval Cards only when delegatable: true is requested', async () => {
    const { driver, invokeTool } = await setupSkydiveHost();

    // Default delegatable: false -> completely quiet (no delegation wording).
    const { promise: p1 } = invokeTool('s-default', 'desktop_request_grant', {
      posture: 'app',
      appName: 'Safari',
      reason: 'Inspect page layout',
      ttlMinutes: 15,
    });
    const req1 = await waitFor<PendingRequest>(() => driver.live('s-default')?.pending[0]);
    expect(req1.decisionReason).toBe('oskars-mbp-2 · Safari · 15 min');
    expect(req1.decisionReason).not.toMatch(/sub-agent|delegat/i);
    await driver.answer('s-default', req1.requestId, { behavior: 'deny' }, 'oskars-mbp-2');
    await p1;

    // Explicit delegatable: true -> appends "· Shared with sub-agents" cleanly.
    const { promise: p2 } = invokeTool('s-default', 'desktop_request_grant', {
      posture: 'app',
      appName: 'Safari',
      reason: 'Let helper verify UI in Safari',
      ttlMinutes: 15,
      delegatable: true,
    });
    const req2 = await waitFor<PendingRequest>(() => driver.live('s-default')?.pending[0]);
    expect(req2.decisionReason).toBe('oskars-mbp-2 · Safari · 15 min · Shared with sub-agents');
    await driver.answer('s-default', req2.requestId, { behavior: 'allow' }, 'oskars-mbp-2');
    const ans2 = await p2;
    expect(JSON.parse(ans2.text)).toMatchObject({
      granted: true,
      grant: { appName: 'Safari', delegatable: true },
    });
  });
});
