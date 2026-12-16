import { spawn, type ChildProcess } from 'node:child_process';
import { EventEmitter } from 'node:events';
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { connect, type Socket } from 'node:net';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { afterEach, describe, expect, it } from 'vitest';
import {
  DESKTOP_SCRIPTING_OPS,
  SUPERSPACE_TOOLS,
  type DesktopActionSpec,
  type DesktopElementRef,
  type DesktopFrameFence,
  type DesktopTargetInfo,
  type PermissionMode,
} from '../shared/types.ts';
import {
  getToolSpecsForSession,
  hasDesktopToolAccess,
  stripToolAnswerImagesForStorage,
  superspaceTools,
  TOOL_SPECS,
  type ToolAnswer,
} from '../server/agentTools.ts';
import { Db } from '../server/db.ts';
import {
  buildDesktopNowSummary,
  computeAxDiffSummary,
  isDesktopAxObservationAvailable,
  consumeEphemeralImageFile,
  DesktopAgentController,
  DesktopBridgeServer,
  desktopExecSocketPath,
  DesktopStoryboardStore,
  formatCompactElementLines,
  MAX_SCRIPTING_OUTPUT_BYTES,
  MAX_STORYBOARD_ENTRIES_PER_SESSION,
  sanitizeDeicticContext,
  sanitizeScriptingOutput,
  type DesktopBridgeActParams,
  type DesktopBridgeActResult,
  type DesktopBridgeDriver,
  type DesktopBridgeObserveParams,
  type DesktopBridgeObserveResult,
} from '../server/desktopBridge.ts';
import {
  classifyAlwaysConfirmAction,
  DEFAULT_DESKTOP_GRANT_TTL_MS,
  DESKTOP_SCRIPTING_BUNDLE_MAP,
  DesktopControlError,
  DesktopGrantStore,
  DesktopSafetyGate,
  isDeniedDesktopTarget,
  MAX_ACTIONS_PER_BATCH,
  MAX_DESKTOP_GRANT_TTL_MS,
  MIN_DESKTOP_GRANT_TTL_MS,
  PERMANENT_DESKTOP_DENYLIST_BUNDLES,
  validateAndClassifyDesktopActions,
} from '../server/desktopGrants.ts';
import type { Driver } from '../server/driver.ts';
import { Messaging } from '../server/messaging.ts';
import {
  initialState as initialStreamState,
  pendingRequestRevision,
  pendingRequiresBiometric,
  publicState as publicStreamState,
  reduce as reduceStreamLine,
} from '../server/streamState.ts';

const dirs: string[] = [];
const bridges: DesktopBridgeServer[] = [];
const sockets: Socket[] = [];

afterEach(async () => {
  while (sockets.length) {
    try {
      sockets.pop()!.destroy();
    } catch {
      // Ignore.
    }
  }
  while (bridges.length) {
    await bridges.pop()!.close();
  }
  while (dirs.length) {
    rmSync(dirs.pop()!, { recursive: true, force: true });
  }
});

function mkTmp(prefix: string): string {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  dirs.push(dir);
  return dir;
}

function makeFakePngBuffer(width = 640, height = 480, extraBytes = 32): Buffer {
  const buf = Buffer.alloc(24 + extraBytes, 0xcd);
  Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).copy(buf, 0);
  buf.writeUInt32BE(13, 8);
  buf.write('IHDR', 12, 'ascii');
  buf.writeUInt32BE(width, 16);
  buf.writeUInt32BE(height, 20);
  return buf;
}

const PNG_BUF = makeFakePngBuffer(800, 600, 48);
const PNG_B64 = PNG_BUF.toString('base64');

describe('Embodied Desktop tool registration & MCP multimodal surface', () => {
  it('registers desktop_targets, desktop_observe, and desktop_act in SUPERSPACE_TOOLS, TOOL_SPECS, and Claude MCP adapter', async () => {
    for (const name of ['desktop_targets', 'desktop_observe', 'desktop_act'] as const) {
      expect(SUPERSPACE_TOOLS).toContain(name);
      expect(TOOL_SPECS.find((t) => t.name === name)).toBeDefined();
    }
    expect(TOOL_SPECS.find((t) => t.name === 'desktop_targets')?.readOnly).toBe(true);
    expect(TOOL_SPECS.find((t) => t.name === 'desktop_observe')?.readOnly).toBe(true);
    expect(TOOL_SPECS.find((t) => t.name === 'desktop_act')?.readOnly).toBeUndefined();

    const server = superspaceTools(async (tool) => ({
      text: JSON.stringify({ tool, ok: true }),
      images: [{ mimeType: 'image/png', data: PNG_B64, width: 800, height: 600 }],
    }));
    const registered = (
      server.instance as unknown as {
        _registeredTools: Record<string, { handler: (args: Record<string, unknown>, extra: unknown) => Promise<unknown> }>;
      }
    )._registeredTools;

    expect(typeof registered['desktop_targets']?.handler).toBe('function');
    expect(typeof registered['desktop_observe']?.handler).toBe('function');
    expect(typeof registered['desktop_act']?.handler).toBe('function');

    const res = (await registered['desktop_observe']!.handler({ grantId: 'dgrant-1' }, {})) as {
      content: Array<Record<string, unknown>>;
    };
    expect(res.content).toEqual([
      { type: 'text', text: '{"tool":"desktop_observe","ok":true}' },
      { type: 'image', data: PNG_B64, mimeType: 'image/png' },
    ]);
  });
});

describe('Permanent Non-Interference Denylist & DesktopGrantStore', () => {
  it('blocks every permanently denied bundle ID (case-insensitively) and excluded app name', () => {
    for (const bundleId of PERMANENT_DESKTOP_DENYLIST_BUNDLES) {
      expect(isDeniedDesktopTarget(bundleId, 'Normal App')).not.toBeNull();
      expect(isDeniedDesktopTarget(bundleId.toUpperCase(), 'Normal App')).not.toBeNull();
    }

    for (const appName of [
      'Superspace',
      'Claude',
      'Claude.app',
      '1Password',
      '1Password 8',
      'Passwords',
      'Keychain Access',
      'Bitwarden',
      'System Settings',
      'System Preferences',
      'Powerbox',
    ]) {
      expect(isDeniedDesktopTarget(undefined, appName)).not.toBeNull();
    }

    expect(isDeniedDesktopTarget('com.apple.Safari', 'Safari')).toBeNull();
    expect(isDeniedDesktopTarget('com.linear', 'Linear')).toBeNull();
    expect(isDeniedDesktopTarget('com.apple.Notes', 'Notes')).toBeNull();
  });

  it('enforces TTL bounds, rejects desktop posture in Phase 1, requires pid/windowId, and supports instant revoke & revokeAll', () => {
    const store = new DesktopGrantStore();
    const t0 = 1_700_000_000_000;

    // Permanently denied target rejected on grant issuance
    expect(() =>
      store.grant({
        sessionId: 'sess-1',
        deviceId: 'mac-studio',
        posture: 'app',
        appName: 'Claude',
        bundleId: 'com.anthropic.claudefordesktop',
        pid: 4242,
        now: t0,
      }),
    ).toThrow(DesktopControlError);

    // Explicit allowDesktopMode: false opt-out rejects 'desktop' posture with 403 / desktop_mode_disabled
    const optOutStore = new DesktopGrantStore({ allowDesktopMode: false });
    expect(() =>
      optOutStore.grant({
        sessionId: 'sess-1',
        deviceId: 'mac-studio',
        posture: 'desktop',
        appName: 'Safari',
        bundleId: 'com.apple.Safari',
        pid: 1234,
        now: t0,
      }),
    ).toThrow(expect.objectContaining({ status: 403, code: 'desktop_mode_disabled' }));

    // Requires pid or windowId binding
    expect(() =>
      store.grant({
        sessionId: 'sess-1',
        deviceId: 'mac-studio',
        posture: 'app',
        appName: 'Safari',
        bundleId: 'com.apple.Safari',
        now: t0,
      }),
    ).toThrow(/pid or windowId/);

    // Default TTL = 15 min
    const gDefault = store.grant({
      sessionId: 'sess-1',
      deviceId: 'mac-studio',
      posture: 'guide',
      appName: 'Safari',
      bundleId: 'com.apple.Safari',
      pid: 100,
      windowId: 501,
      now: t0,
    });
    expect(gDefault.expiresAt - gDefault.createdAt).toBe(DEFAULT_DESKTOP_GRANT_TTL_MS);

    // Lower clamp = 60s
    const gMin = store.grant({
      sessionId: 'sess-1',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Notes',
      bundleId: 'com.apple.Notes',
      pid: 200,
      ttlMs: 1_000,
      now: t0,
    });
    expect(gMin.expiresAt - gMin.createdAt).toBe(MIN_DESKTOP_GRANT_TTL_MS);

    // Upper clamp = 60m
    const gMax = store.grant({
      sessionId: 'sess-2',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Linear',
      bundleId: 'com.linear',
      windowId: 900,
      ttlMs: 999_999_999,
      now: t0,
    });
    expect(gMax.expiresAt - gMax.createdAt).toBe(MAX_DESKTOP_GRANT_TTL_MS);

    // Cross-session grant use fails closed
    expect(() => store.assertGrantById(gMin.id, 'sess-2', t0 + 1000)).toThrow(DesktopControlError);
    // Expiry fails closed
    expect(() => store.assertGrantById(gMin.id, 'sess-1', gMin.expiresAt)).toThrow(DesktopControlError);
    // Valid before expiry
    expect(store.assertGrantById(gMin.id, 'sess-1', gMin.expiresAt - 1).id).toBe(gMin.id);

    // Instant revoke by id
    expect(store.revoke(gMin.id, t0 + 5_000)).toBe(true);
    expect(store.revoke(gMin.id, t0 + 5_000)).toBe(false);
    expect(() => store.assertGrantById(gMin.id, 'sess-1', t0 + 5_001)).toThrow(DesktopControlError);

    // Emergency revokeAll
    expect(store.list(undefined, t0 + 5_001)).toHaveLength(2);
    expect(store.revokeAll(t0 + 6_000)).toBe(2);
    expect(store.list(undefined, t0 + 6_001)).toHaveLength(0);
  });
});

describe('Permission Mode × Posture Safety Gate + Always-Confirm / Hard-Deny', () => {
  const gate = new DesktopSafetyGate();

  it('Plan mode ALWAYS caps app posture at guide (allows callout/wait, rejects mutating actions)', () => {
    const allowed = gate.validateAndGateActions({
      permissionMode: 'plan',
      grantPosture: 'app',
      actions: [
        { type: 'callout', kind: 'ring', x: 100, y: 120, label: 'Click here', summary: 'Highlight toolbar button' },
        { type: 'wait', ms: 500, summary: 'Wait half a second' },
      ],
    });
    expect(allowed.effectivePosture).toBe('guide');
    expect(allowed.actions).toHaveLength(2);

    const blockedInPlan: DesktopActionSpec[] = [
      { type: 'el_press', ref: 1, summary: 'Click Filter button' },
      { type: 'el_type', ref: 2, text: 'hello', summary: 'Type filter query' },
      { type: 'el_focus', ref: 2, summary: 'Focus search field' },
      { type: 'scroll', dx: 0, dy: -120, summary: 'Scroll document down' },
      { type: 'wait_for_change', timeoutMs: 1000, summary: 'Wait for panel change' },
      { type: 'assert_text', ref: 1, contains: 'Ready', summary: 'Check ready status' },
    ];
    for (const act of blockedInPlan) {
      expect(() =>
        gate.validateAndGateActions({
          permissionMode: 'plan',
          grantPosture: 'app',
          actions: [act],
        }),
      ).toThrow(/Plan permission mode caps desktop posture at "guide"/);
    }
  });

  it('guide posture rejects input actions across every permission mode including super', () => {
    for (const mode of ['plan', 'default', 'acceptEdits', 'auto', 'super'] as PermissionMode[]) {
      expect(() =>
        gate.validateAndGateActions({
          permissionMode: mode,
          grantPosture: 'guide',
          actions: [{ type: 'el_press', ref: 1, summary: 'Click Filter' }],
        }),
      ).toThrow(/guide/);
    }
  });

  it('enforces max 10 actions, text <= 500 chars, mandatory 1-line summary <= 120 chars, and forbids clipboard', () => {
    const tenActions = Array.from({ length: MAX_ACTIONS_PER_BATCH }, (_, i) => ({
      type: 'el_press',
      ref: i + 1,
      summary: `Click benign item ${i + 1}`,
    }));
    expect(
      gate.validateAndGateActions({ permissionMode: 'default', grantPosture: 'app', actions: tenActions }).actions,
    ).toHaveLength(10);

    const elevenActions = Array.from({ length: MAX_ACTIONS_PER_BATCH + 1 }, (_, i) => ({
      type: 'el_press',
      ref: i + 1,
      summary: `Click benign item ${i + 1}`,
    }));
    expect(() =>
      gate.validateAndGateActions({ permissionMode: 'default', grantPosture: 'app', actions: elevenActions }),
    ).toThrow(/maximum 10/);

    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'default',
        grantPosture: 'app',
        actions: [{ type: 'el_type', ref: 1, text: 'x'.repeat(501), summary: 'Type long string' }],
      }),
    ).toThrow(/500/);

    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'default',
        grantPosture: 'app',
        actions: [{ type: 'el_press', ref: 1, summary: 'line1\nline2' }],
      }),
    ).toThrow(/single line/);

    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'default',
        grantPosture: 'app',
        actions: [{ type: 'el_press', ref: 1, summary: 'a'.repeat(121) }],
      }),
    ).toThrow(/120/);

    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'default',
        grantPosture: 'app',
        actions: [{ type: 'paste_clipboard', summary: 'Paste text' }],
      }),
    ).toThrow(/Pasteboard/);
  });

  it('Super mode NEVER bypasses Always-Confirm or Hard-Deny (including AX element context grounding)', () => {
    const alwaysConfirmCases: Array<{ action: DesktopActionSpec; ctx?: { role?: string; name?: string } }> = [
      { action: { type: 'el_press', ref: 1, summary: 'Click Submit Payment button' } },
      { action: { type: 'el_press', ref: 2, summary: 'Delete selected project' } },
      { action: { type: 'el_press', ref: 3, summary: 'Send email reply' } },
      { action: { type: 'el_press', ref: 4, summary: 'Quit application' } },
      { action: { type: 'el_press', ref: 5, summary: 'Confirm purchase' } },
      // Benign summary, dangerous AX target element name!
      {
        action: { type: 'el_press', ref: 6, summary: 'Click primary button' },
        ctx: { role: 'AXButton', name: 'Pay $199 Now' },
      },
    ];

    for (const c of alwaysConfirmCases) {
      expect(classifyAlwaysConfirmAction(c.action, c.ctx).decision).toBe('confirm');
      expect(() =>
        gate.validateAndGateActions({
          permissionMode: 'super',
          grantPosture: 'app',
          actions: [c.action],
          resolveElement: () => c.ctx,
        }),
      ).toThrow(/Always-Confirm/);
    }

    const hardDenyCases: Array<{ action: DesktopActionSpec; ctx?: { role?: string; name?: string } }> = [
      {
        action: { type: 'el_type', ref: 1, text: 'secret', summary: 'Type into field' },
        ctx: { role: 'AXSecureTextField', name: '[redacted]' },
      },
      {
        action: { type: 'el_press', ref: 2, summary: 'Open Keychain password prompt' },
      },
      {
        action: { type: 'el_press', ref: 3, summary: 'Allow Accessibility in System Settings' },
      },
    ];

    for (const c of hardDenyCases) {
      expect(classifyAlwaysConfirmAction(c.action, c.ctx).decision).toBe('deny');
      expect(() =>
        gate.validateAndGateActions({
          permissionMode: 'super',
          grantPosture: 'app',
          actions: [c.action],
          resolveElement: () => c.ctx,
        }),
      ).toThrow(/Hard-denied/);
    }

    // Benign app interaction passes in app posture
    const ok = gate.validateAndGateActions({
      permissionMode: 'super',
      grantPosture: 'app',
      actions: [
        { type: 'el_focus', ref: 1, summary: 'Focus search input' },
        { type: 'el_type', ref: 1, text: 'quarterly notes', summary: 'Type search query' },
        { type: 'el_press', ref: 2, summary: 'Toggle sidebar filter' },
      ],
      resolveElement: () => ({ role: 'AXButton', name: 'Filter' }),
    });
    expect(ok.effectivePosture).toBe('app');
    expect(ok.actions).toHaveLength(3);
  });
});

describe('DesktopAgentController per-step revocation & zero cross-device fallback', () => {
  it('enforces per-step grant revocation mid-call and mid-observe, filters denied targets, and refuses cross-device fallback', async () => {
    const grants = new DesktopGrantStore();
    let now = 1_700_000_100_000;
    const executedSteps: string[] = [];
    let connectedDevice = 'mac-studio';
    let revokeOnStep1 = false;
    let revokeDuringObserve = false;
    let overrideFenceDevice: string | undefined;

    const fakeBridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: connectedDevice,
          connectedAt: now,
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (deviceId) => deviceId === connectedDevice,
      listTargets: async (deviceId) => {
        if (deviceId && deviceId !== connectedDevice) {
          throw new DesktopControlError(503, `Device ${deviceId} offline`);
        }
        const targets: DesktopTargetInfo[] = [
          { deviceId: connectedDevice, appName: 'Notes', bundleId: 'com.apple.Notes', pid: 500, windowId: 77, windowTitle: 'Sprint Plan' },
          { deviceId: connectedDevice, appName: '1Password', bundleId: 'com.1password.1password', pid: 501, windowId: 78, windowTitle: 'Vault' },
          { deviceId: connectedDevice, appName: 'Claude', bundleId: 'com.anthropic.claudefordesktop', pid: 502, windowId: 79, windowTitle: 'Private Chat' },
        ];
        return targets;
      },
      observe: async (params: DesktopBridgeObserveParams): Promise<DesktopBridgeObserveResult> => {
        if (revokeDuringObserve) {
          grants.revoke(params.grantId, now);
        }
        return {
          fence: {
            frameId: 'fr-obs-1',
            displayTimeMs: now,
            deviceId: overrideFenceDevice ?? params.deviceId,
            pid: params.pid ?? 500,
            windowId: params.windowId,
            axRevision: 12,
            scaleFactor: 2,
          },
          elements: [
            { n: 1, role: 'AXButton', name: 'New Note', x: 10, y: 20, w: 80, h: 28, enabled: true },
            { n: 2, role: 'AXSecureTextField', name: 'super-secret-value', x: 10, y: 60, w: 180, h: 28, enabled: true },
          ],
          image: { mimeType: 'image/png', data: PNG_B64, frameId: 'fr-obs-1', width: 800, height: 600 },
        };
      },
      act: async (params: DesktopBridgeActParams): Promise<DesktopBridgeActResult> => {
        for (const a of params.actions) {
          executedSteps.push(a.summary);
        }
        if (revokeOnStep1) {
          grants.revoke(params.grantId, now);
        }
        return {
          executedCount: params.actions.length,
          summaries: params.actions.map((a) => a.summary),
          fence: {
            frameId: 'fr-act-1',
            displayTimeMs: now,
            deviceId: params.deviceId,
            pid: params.pid ?? 500,
            windowId: params.windowId,
            axRevision: 13,
            scaleFactor: 2,
          },
          image: { mimeType: 'image/png', data: PNG_B64, frameId: 'fr-act-1', width: 800, height: 600 },
        };
      },
    };

    const controller = new DesktopAgentController({ grants, bridge: fakeBridge, nowFn: () => now });

    // 1. desktop_targets strips permanently denied apps (1Password, Claude)
    const listed = await controller.targets('sess-a');
    expect(listed.targets.map((t) => t.appName)).toEqual(['Notes']);
    expect(listed.targets[0]?.granted).toBe(false);

    // 2. Grant Notes on mac-studio
    const g = grants.grant({
      sessionId: 'sess-a',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Notes',
      bundleId: 'com.apple.Notes',
      pid: 500,
      windowId: 77,
      now,
    });

    // 3. Observe redacts AXSecureTextField name and caches elements
    const obs = await controller.observe('sess-a', { grantId: g.id });
    expect(obs.images).toHaveLength(1);
    const parsedObs = JSON.parse(obs.text) as { elements: DesktopElementRef[] };
    expect(parsedObs.elements[1]).toMatchObject({ n: 2, role: 'AXSecureTextField', name: '[redacted]' });

    // Grounded safety check: targeting cached ref 2 (AXSecureTextField) is Hard-Denied even in super mode!
    await expect(
      controller.act('sess-a', 'super', {
        grantId: g.id,
        frameId: 'fr-obs-1',
        actions: [{ type: 'el_type', ref: 2, text: 'abc', summary: 'Type into field' }],
      }),
    ).rejects.toThrow(/Hard-denied/);

    // 4. Mid-call revocation during step 1 blocks step 2 from ever executing!
    revokeOnStep1 = true;
    await expect(
      controller.act('sess-a', 'default', {
        grantId: g.id,
        actions: [
          { type: 'el_press', ref: 1, summary: 'Step 1: open note' },
          { type: 'el_press', ref: 1, summary: 'Step 2: should never run' },
        ],
      }),
    ).rejects.toThrow(/revoked/);
    expect(executedSteps).toEqual(['Step 1: open note']);
    revokeOnStep1 = false;

    // 5. Mid-capture revocation during observe blocks returning screenshot bytes!
    const g2 = grants.grant({
      sessionId: 'sess-a',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Notes',
      bundleId: 'com.apple.Notes',
      pid: 500,
      windowId: 77,
      now,
    });
    revokeDuringObserve = true;
    await expect(controller.observe('sess-a', { grantId: g2.id })).rejects.toThrow(/revoked/);
    revokeDuringObserve = false;

    // 6. Zero cross-device fallback (grant bound to mac-laptop while only mac-studio is connected)
    const gOtherDevice = grants.grant({
      sessionId: 'sess-a',
      deviceId: 'mac-laptop',
      posture: 'app',
      appName: 'Notes',
      bundleId: 'com.apple.Notes',
      pid: 500,
      windowId: 77,
      now,
    });
    await expect(controller.observe('sess-a', { grantId: gOtherDevice.id })).rejects.toThrow(/not connected/);

    // 7. Fence device mismatch is refused (zero cross-device disclosure)
    const g3 = grants.grant({
      sessionId: 'sess-a',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Notes',
      bundleId: 'com.apple.Notes',
      pid: 500,
      windowId: 77,
      now,
    });
    overrideFenceDevice = 'mac-evil';
    await expect(controller.observe('sess-a', { grantId: g3.id })).rejects.toThrow(/deviceId mismatch/);
    overrideFenceDevice = undefined;
  });

  it('enforces fail-closed frameId grounding for element-ref actions and forwards effectiveFrameId to the bridge', async () => {
    const grants = new DesktopGrantStore();
    let now = 1_700_000_120_000;
    const seenFrameIds: Array<string | undefined> = [];

    const bridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: now,
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (deviceId) => deviceId === 'mac-studio',
      listTargets: async () => [],
      observe: async (params) => ({
        fence: {
          frameId: 'fr-obs-99',
          displayTimeMs: now,
          deviceId: params.deviceId,
          pid: params.pid ?? 555,
          windowId: params.windowId,
          axRevision: 4,
          scaleFactor: 2,
        },
        elements: [{ n: 1, role: 'AXButton', name: 'Filter', x: 10, y: 10, w: 60, h: 24, enabled: true }],
      }),
      act: async (params) => {
        seenFrameIds.push(params.frameId);
        return {
          executedCount: 1,
          summaries: params.actions.map((a) => a.summary),
          assertionPassed: true,
        };
      },
    };

    const controller = new DesktopAgentController({ grants, bridge, nowFn: () => now });
    const g = grants.grant({
      sessionId: 'sess-frame',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Notes',
      bundleId: 'com.apple.Notes',
      pid: 555,
      windowId: 70,
      now,
    });

    // 1. Before any desktop_observe: element-ref actions fail closed with 409 / stale_target
    for (const action of [
      { type: 'el_press', ref: 1, summary: 'Click Filter' },
      { type: 'el_type', ref: 1, text: 'hi', summary: 'Type query' },
      { type: 'el_focus', ref: 1, summary: 'Focus Filter' },
      { type: 'assert_text', ref: 1, contains: 'Filter', summary: 'Assert Filter text' },
    ]) {
      await expect(
        controller.act('sess-frame', 'default', { grantId: g.id, actions: [action] }),
      ).rejects.toMatchObject({
        status: 409,
        code: 'stale_target',
        message: 'Observe the window with desktop_observe first before acting on element references.',
      });
    }
    expect(seenFrameIds).toHaveLength(0);

    // 2. Non-element-ref action (scroll) still works without prior observe when frameId is omitted
    const scrollRes = await controller.act('sess-frame', 'default', {
      grantId: g.id,
      actions: [{ type: 'scroll', dx: 0, dy: -80, summary: 'Scroll list down' }],
    });
    expect(scrollRes.error).toBeUndefined();
    expect(seenFrameIds).toEqual([undefined]);

    // 3. After desktop_observe: omitting frameId forwards cached effectiveFrameId ('fr-obs-99') to bridge.act!
    await controller.observe('sess-frame', { grantId: g.id });
    const actOmitted = await controller.act('sess-frame', 'default', {
      grantId: g.id,
      actions: [{ type: 'el_press', ref: 1, summary: 'Click Filter' }],
    });
    expect(actOmitted.error).toBeUndefined();
    expect(seenFrameIds).toEqual([undefined, 'fr-obs-99']);

    // 4. Explicit mismatched frameId fails closed with 409 / stale_target and NEVER calls bridge.act!
    await expect(
      controller.act('sess-frame', 'default', {
        grantId: g.id,
        frameId: 'fr-stale-wrong',
        actions: [{ type: 'el_press', ref: 1, summary: 'Click Filter' }],
      }),
    ).rejects.toMatchObject({ status: 409, code: 'stale_target' });
    expect(seenFrameIds).toEqual([undefined, 'fr-obs-99']);

    // 5. Multi-step el_focus -> el_type batch sends includePostObserve: false on step 1
    //    (preserving effectiveFrameId) and includePostObserve: true on step 2 (caching the new post-action frameId)!
    const batchCalls: Array<{ type: string; frameId?: string; includePostObserve?: boolean }> = [];
    const batchBridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: now,
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (deviceId) => deviceId === 'mac-studio',
      listTargets: async () => [],
      observe: async (params) => ({
        fence: {
          frameId: 'fr-batch-init',
          displayTimeMs: now,
          deviceId: params.deviceId,
          pid: params.pid ?? 555,
          windowId: params.windowId,
          axRevision: 10,
          scaleFactor: 2,
        },
        elements: [{ n: 4, role: 'AXTextField', name: 'Search', x: 10, y: 10, w: 180, h: 24, enabled: true }],
      }),
      act: async (params) => {
        batchCalls.push({
          type: params.actions[0]!.type,
          frameId: params.frameId,
          includePostObserve: params.includePostObserve,
        });
        if (params.includePostObserve) {
          return {
            executedCount: 1,
            summaries: params.actions.map((a) => a.summary),
            fence: {
              frameId: 'fr-batch-post',
              displayTimeMs: now,
              deviceId: params.deviceId,
              pid: params.pid ?? 555,
              windowId: params.windowId,
              axRevision: 11,
              scaleFactor: 2,
            },
            elements: [{ n: 4, role: 'AXTextField', name: 'Search', x: 10, y: 10, w: 180, h: 24, enabled: true, focused: true }],
          };
        }
        return {
          executedCount: 1,
          summaries: params.actions.map((a) => a.summary),
        };
      },
    };
    const batchController = new DesktopAgentController({ grants, bridge: batchBridge, nowFn: () => now });
    await batchController.observe('sess-frame', { grantId: g.id });
    const twoStep = await batchController.act('sess-frame', 'default', {
      grantId: g.id,
      actions: [
        { type: 'el_focus', ref: 4, summary: 'Focus search field' },
        { type: 'el_type', ref: 4, text: 'hello', summary: 'Type hello into search' },
      ],
    });
    expect(twoStep.error).toBeUndefined();
    expect(batchCalls).toEqual([
      { type: 'el_focus', frameId: 'fr-batch-init', includePostObserve: false },
      { type: 'el_type', frameId: 'fr-batch-init', includePostObserve: true },
    ]);
    // Follow-up act with omitted frameId now resolves & forwards the newly cached post-action frameId!
    const followUp = await batchController.act('sess-frame', 'default', {
      grantId: g.id,
      actions: [{ type: 'el_focus', ref: 4, summary: 'Refocus search field' }],
    });
    expect(followUp.error).toBeUndefined();
    expect(batchCalls[2]).toEqual({ type: 'el_focus', frameId: 'fr-batch-post', includePostObserve: true });

    // 6. Expired observation cache (> 60s) fails closed on omitted frameId too!
    now += 61_000;
    await expect(
      controller.act('sess-frame', 'default', {
        grantId: g.id,
        actions: [{ type: 'el_press', ref: 1, summary: 'Click Filter after expiry' }],
      }),
    ).rejects.toMatchObject({ status: 409, code: 'stale_target' });
    expect(seenFrameIds).toEqual([undefined, 'fr-obs-99']);
  });

  it('stops batch immediately on failed assert_text and fails closed when bridge reports executedCount: 0 or ok: false', async () => {
    const grants = new DesktopGrantStore();
    const now = 1_700_000_150_000;
    const dispatched: string[] = [];
    const seenFrameIds: Array<string | undefined> = [];
    let mode: 'assert_fail' | 'executed_zero' | 'ok_false' = 'assert_fail';

    const bridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: now,
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (deviceId) => deviceId === 'mac-studio',
      listTargets: async () => [],
      observe: async (params) => ({
        fence: {
          frameId: 'fr-ack-1',
          displayTimeMs: now,
          deviceId: params.deviceId,
          pid: params.pid ?? 600,
          windowId: params.windowId,
          axRevision: 1,
          scaleFactor: 2,
        },
        elements: [
          { n: 1, role: 'AXTextField', name: 'Editor', x: 10, y: 10, w: 200, h: 40, enabled: true },
          { n: 2, role: 'AXButton', name: 'Archive', x: 10, y: 60, w: 80, h: 24, enabled: true },
        ],
      }),
      act: async (params) => {
        const step = params.actions[0]!;
        dispatched.push(step.summary);
        seenFrameIds.push(params.frameId);
        if (mode === 'assert_fail' && step.type === 'assert_text') {
          return {
            executedCount: 1,
            summaries: [step.summary],
            assertionPassed: false,
          };
        }
        if (mode === 'executed_zero') {
          return {
            executedCount: 0,
            summaries: [],
          };
        }
        if (mode === 'ok_false') {
          return {
            ok: false,
            executedCount: 1,
            summaries: [],
            error: 'Target window closed before click',
          };
        }
        return {
          executedCount: 1,
          summaries: [step.summary],
        };
      },
    };

    const controller = new DesktopAgentController({ grants, bridge, nowFn: () => now });
    const g = grants.grant({
      sessionId: 'sess-ack',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Notes',
      bundleId: 'com.apple.Notes',
      pid: 600,
      windowId: 80,
      now,
    });
    await controller.observe('sess-ack', { grantId: g.id });

    // (a) Failed assert_text at step 1 stops step 2 immediately and returns ok: false
    mode = 'assert_fail';
    const failAt1 = await controller.act('sess-ack', 'default', {
      grantId: g.id,
      actions: [
        { type: 'assert_text', ref: 1, contains: 'Saved', summary: 'Verify Saved badge' },
        { type: 'el_press', ref: 2, summary: 'Click Archive (must not run)' },
      ],
    });
    expect(failAt1.error).toBe(true);
    expect(dispatched).toEqual(['Verify Saved badge']);
    expect(seenFrameIds).toEqual(['fr-ack-1']);
    expect(JSON.parse(failAt1.text)).toMatchObject({
      ok: false,
      executedCount: 0,
      completedSummaries: [],
      failedStep: 0,
      assertionPassed: false,
    });

    // Step 1 succeeds, step 2 assert_text fails -> step 3 never runs, exact prefix preserved
    dispatched.length = 0;
    const failAt2 = await controller.act('sess-ack', 'default', {
      grantId: g.id,
      actions: [
        { type: 'el_focus', ref: 1, summary: 'Focus editor' },
        { type: 'assert_text', ref: 1, contains: 'Draft Ready', summary: 'Verify Draft Ready' },
        { type: 'el_press', ref: 2, summary: 'Step 3 must not run' },
      ],
    });
    expect(failAt2.error).toBe(true);
    expect(dispatched).toEqual(['Focus editor', 'Verify Draft Ready']);
    expect(JSON.parse(failAt2.text)).toMatchObject({
      ok: false,
      executedCount: 1,
      completedSummaries: ['Focus editor'],
      failedStep: 1,
      assertionPassed: false,
    });

    // (b) Bridge returning executedCount: 0 fails closed and halts remaining steps
    dispatched.length = 0;
    mode = 'executed_zero';
    const zeroRes = await controller.act('sess-ack', 'default', {
      grantId: g.id,
      actions: [
        { type: 'el_press', ref: 1, summary: 'Click button' },
        { type: 'el_press', ref: 2, summary: 'Second step must not run' },
      ],
    });
    expect(zeroRes.error).toBe(true);
    expect(dispatched).toEqual(['Click button']);
    expect(JSON.parse(zeroRes.text)).toMatchObject({
      ok: false,
      executedCount: 0,
      completedSummaries: [],
      failedStep: 0,
    });

    // (c) Bridge returning ok: false stops batch immediately and surfaces failure reason
    dispatched.length = 0;
    mode = 'ok_false';
    const falseRes = await controller.act('sess-ack', 'default', {
      grantId: g.id,
      actions: [
        { type: 'el_press', ref: 1, summary: 'Click button' },
        { type: 'el_press', ref: 2, summary: 'Never run' },
      ],
    });
    expect(falseRes.error).toBe(true);
    expect(dispatched).toEqual(['Click button']);
    expect(JSON.parse(falseRes.text)).toMatchObject({
      ok: false,
      executedCount: 0,
      completedSummaries: [],
      failedStep: 0,
      reason: 'Target window closed before click',
    });
  });
});

describe('Real 0600 Unix domain socket DesktopBridgeServer', () => {
  it('enforces 0700 dir / 0600 socket & token, rejects bad tokens, executes RPCs, and atomically unlinks 0600 image handoff files', async () => {
    const stateDir = mkTmp('ss-desk-bridge-');
    const bridge = new DesktopBridgeServer({ stateDir, handshakeTimeoutMs: 500, rpcTimeoutMs: 3000 });
    bridges.push(bridge);
    await bridge.start();

    // Check 0700 directory, 0600 socket, 0600 token
    expect(statSync(dirname(bridge.socketPath)).mode & 0o777).toBe(0o700);
    expect(statSync(bridge.socketPath).mode & 0o777).toBe(0o600);
    expect(statSync(bridge.tokenPath).mode & 0o777).toBe(0o600);
    const token = readFileSync(bridge.tokenPath, 'utf8').trim();
    expect(token).toMatch(/^[0-9a-f]{64}$/);

    // Long stateDir > 96 bytes falls back to <= 96-byte short path
    const longPath = `/tmp/${'a'.repeat(110)}/state`;
    const fallback = desktopExecSocketPath(longPath);
    expect(fallback.isFallbackDir).toBe(true);
    expect(Buffer.byteLength(fallback.path)).toBeLessThanOrEqual(96);

    // 1. Unauthenticated socket with wrong token is immediately destroyed
    const badSock = connect(bridge.socketPath);
    sockets.push(badSock);
    const badClosed = new Promise<void>((resolve) => badSock.once('close', () => resolve()));
    badSock.write(JSON.stringify({ op: 'hello', token: '0'.repeat(64), deviceId: 'mac-bad' }) + '\n');
    await badClosed;
    expect(bridge.connectedClients()).toHaveLength(0);

    // 2. Unauthenticated socket with missing token is immediately destroyed
    const noTokSock = connect(bridge.socketPath);
    sockets.push(noTokSock);
    const noTokClosed = new Promise<void>((resolve) => noTokSock.once('close', () => resolve()));
    noTokSock.write(JSON.stringify({ op: 'hello', deviceId: 'mac-notok' }) + '\n');
    await noTokClosed;
    expect(bridge.connectedClients()).toHaveLength(0);

    // 3. Authenticated local macOS client connects with exact deviceId and handles RPCs
    const tempImgDir = mkTmp('ss-desk-img-');
    const tempImgPath = join(tempImgDir, 'frame-1.png');
    writeFileSync(tempImgPath, PNG_BUF, { mode: 0o600 });
    chmodSync(tempImgPath, 0o600);
    const orphanImgPath = join(tempImgDir, 'orphan-bad-ack.png');
    writeFileSync(orphanImgPath, PNG_BUF, { mode: 0o600 });
    chmodSync(orphanImgPath, 0o600);
    const controllerObsImgPath = join(tempImgDir, 'frame-controller.png');
    writeFileSync(controllerObsImgPath, PNG_BUF, { mode: 0o600 });
    chmodSync(controllerObsImgPath, 0o600);
    let observeCallNum = 0;
    const socketActFrameIds: Array<string | undefined> = [];

    const clientSock = connect(bridge.socketPath);
    sockets.push(clientSock);
    clientSock.setEncoding('utf8');

    let clientBuf = '';
    const helloAck = new Promise<Record<string, unknown>>((resolve) => {
      const onData = (chunk: string) => {
        clientBuf += chunk;
        let nl = clientBuf.indexOf('\n');
        while (nl !== -1) {
          const line = clientBuf.slice(0, nl).trim();
          clientBuf = clientBuf.slice(nl + 1);
          nl = clientBuf.indexOf('\n');
          if (!line) continue;
          const msg = JSON.parse(line) as Record<string, unknown>;
          if (msg.op === 'hello_ack') {
            resolve(msg);
          } else if (msg.op === 'req') {
            const reqId = String(msg.reqId);
            if (msg.method === 'list_targets') {
              clientSock.write(
                JSON.stringify({
                  op: 'res',
                  reqId,
                  ok: true,
                  result: {
                    targets: [
                      { appName: 'Safari', bundleId: 'com.apple.Safari', pid: 9001, windowId: 42, windowTitle: 'Docs' },
                    ],
                  },
                }) + '\n',
              );
            } else if (msg.method === 'observe') {
              observeCallNum += 1;
              const fence: DesktopFrameFence = {
                frameId: `fr-sock-${observeCallNum}`,
                displayTimeMs: 1_700_000_200_000,
                deviceId: 'mac-studio-local',
                pid: 9001,
                windowId: 42,
                axRevision: 7,
                scaleFactor: 2,
              };
              clientSock.write(
                JSON.stringify({
                  op: 'res',
                  reqId,
                  ok: true,
                  result: {
                    fence,
                    elements: [{ n: 1, role: 'AXButton', name: 'Reload', x: 40, y: 12, w: 24, h: 24, enabled: true }],
                    imagePath: observeCallNum === 1 ? tempImgPath : controllerObsImgPath,
                    imageMimeType: 'image/png',
                    imageWidth: 800,
                    imageHeight: 600,
                  },
                }) + '\n',
              );
            } else if (msg.method === 'act') {
              const params = msg.params as DesktopBridgeActParams;
              socketActFrameIds.push(params.frameId);
              if (params.actions[0]?.summary === 'OMIT_EXECUTED') {
                // Intentionally sends legacy alias `executed: 1` (without `executedCount`) + an ephemeral imagePath!
                clientSock.write(
                  JSON.stringify({
                    op: 'res',
                    reqId,
                    ok: true,
                    result: { executed: 1, changed: true, imagePath: orphanImgPath, imageMimeType: 'image/png' },
                  }) + '\n',
                );
              } else {
                clientSock.write(
                  JSON.stringify({
                    op: 'res',
                    reqId,
                    ok: true,
                    result: {
                      executedCount: params.actions.length,
                      summaries: params.actions.map((a) => a.summary),
                      changed: true,
                    },
                  }) + '\n',
                );
              }
            }
          }
        }
      };
      clientSock.on('data', onData);
    });

    clientSock.write(
      JSON.stringify({
        op: 'hello',
        token,
        deviceId: 'mac-studio-local',
        capabilities: { screenRecording: true, accessibility: true, inputMonitoring: false },
      }) + '\n',
    );
    const ack = await helloAck;
    expect(ack).toEqual({ op: 'hello_ack', ok: true, deviceId: 'mac-studio-local' });
    expect(bridge.connectedClients()).toHaveLength(1);
    expect(bridge.connectedClients()[0]?.capabilities).toEqual({
      screenRecording: true,
      accessibility: true,
      inputMonitoring: false,
    });

    // RPC: list_targets
    const targets = await bridge.listTargets('mac-studio-local');
    expect(targets).toEqual([
      {
        deviceId: 'mac-studio-local',
        appName: 'Safari',
        bundleId: 'com.apple.Safari',
        pid: 9001,
        windowId: 42,
        windowTitle: 'Docs',
      },
    ]);

    // Zero cross-device fallback on listTargets
    await expect(bridge.listTargets('other-mac')).rejects.toThrow(/not connected/);

    // RPC: observe with atomic 0600 temp image file handoff (file is read AND immediately deleted!)
    expect(existsSync(tempImgPath)).toBe(true);
    const observed = await bridge.observe({
      grantId: 'dgrant-sock',
      deviceId: 'mac-studio-local',
      posture: 'app',
      appName: 'Safari',
      bundleId: 'com.apple.Safari',
      pid: 9001,
      windowId: 42,
    });
    expect(existsSync(tempImgPath)).toBe(false);
    expect(observed.image).toEqual({
      mimeType: 'image/png',
      data: PNG_B64,
      frameId: 'fr-sock-1',
      width: 800,
      height: 600,
    });
    expect(observed.elements).toHaveLength(1);

    // RPC: act
    const acted = await bridge.act({
      grantId: 'dgrant-sock',
      deviceId: 'mac-studio-local',
      posture: 'app',
      appName: 'Safari',
      pid: 9001,
      windowId: 42,
      actions: [{ type: 'el_press', ref: 1, summary: 'Click Reload' }],
    });
    expect(acted.executedCount).toBe(1);
    expect(acted.changed).toBe(true);

    // RPC: act response omitting executedCount (even if `executed` alias is present) MUST fail closed
    // AND unlink any attached ephemeral `imagePath` temp file, AND controller preserves completed prefix!
    expect(existsSync(orphanImgPath)).toBe(true);
    const grants = new DesktopGrantStore();
    const gSock = grants.grant({
      sessionId: 'sess-sock',
      deviceId: 'mac-studio-local',
      posture: 'app',
      appName: 'Safari',
      bundleId: 'com.apple.Safari',
      pid: 9001,
      windowId: 42,
    });
    const controller = new DesktopAgentController({ grants, bridge });
    await controller.observe('sess-sock', { grantId: gSock.id });
    socketActFrameIds.length = 0;
    const midBatchErr = await controller.act('sess-sock', 'default', {
      grantId: gSock.id,
      actions: [
        { type: 'el_press', ref: 1, summary: 'Step 1: Click Reload' },
        { type: 'el_press', ref: 1, summary: 'OMIT_EXECUTED' },
        { type: 'el_press', ref: 1, summary: 'Step 3: Must not run' },
      ],
    });
    expect(socketActFrameIds).toEqual(['fr-sock-2', 'fr-sock-2']);
    expect(existsSync(orphanImgPath)).toBe(false);
    expect(midBatchErr.error).toBe(true);
    expect(midBatchErr.images).toBeUndefined();
    expect(JSON.parse(midBatchErr.text)).toMatchObject({
      ok: false,
      executedCount: 1,
      completedSummaries: ['Step 1: Click Reload'],
      summaries: ['Step 1: Click Reload'],
      failedStep: 1,
    });
    expect(JSON.parse(midBatchErr.text).reason).toMatch(/omitted a valid non-negative integer executedCount/);
  });

  it('unlinks ephemeral imagePath on ok:false RPC responses and late post-timeout RPC responses', async () => {
    const stateDir = mkTmp('ss-desk-late-');
    const imgDir = mkTmp('ss-desk-late-img-');
    const errImgPath = join(imgDir, 'error-res.png');
    const lateImgPath = join(imgDir, 'late-res.png');
    writeFileSync(errImgPath, PNG_BUF, { mode: 0o600 });
    chmodSync(errImgPath, 0o600);
    writeFileSync(lateImgPath, PNG_BUF, { mode: 0o600 });
    chmodSync(lateImgPath, 0o600);

    const bridge = new DesktopBridgeServer({ stateDir, handshakeTimeoutMs: 500, rpcTimeoutMs: 80, actTimeoutMs: 80 });
    bridges.push(bridge);
    await bridge.start();
    const token = readFileSync(bridge.tokenPath, 'utf8').trim();

    const sock = connect(bridge.socketPath);
    sockets.push(sock);
    sock.setEncoding('utf8');

    let lateReqId = '';
    let buf = '';
    const acked = new Promise<void>((resolve) => {
      sock.on('data', (chunk: string) => {
        buf += chunk;
        let nl = buf.indexOf('\n');
        while (nl !== -1) {
          const line = buf.slice(0, nl).trim();
          buf = buf.slice(nl + 1);
          nl = buf.indexOf('\n');
          if (!line) continue;
          const msg = JSON.parse(line) as Record<string, unknown>;
          if (msg.op === 'hello_ack') {
            resolve();
          } else if (msg.op === 'req') {
            const reqId = String(msg.reqId);
            const params = msg.params as { appName?: string };
            if (params.appName === 'FailApp') {
              sock.write(
                JSON.stringify({
                  op: 'res',
                  reqId,
                  ok: false,
                  error: 'capture failed',
                  result: { imagePath: errImgPath },
                }) + '\n',
              );
            } else if (params.appName === 'SlowApp') {
              lateReqId = reqId;
            }
          }
        }
      });
    });

    sock.write(
      JSON.stringify({
        op: 'hello',
        token,
        deviceId: 'mac-late',
        capabilities: { screenRecording: true, accessibility: true, inputMonitoring: false },
      }) + '\n',
    );
    await acked;

    // 1. ok: false RPC response with imagePath -> rejects AND unlinks errImgPath
    expect(existsSync(errImgPath)).toBe(true);
    await expect(
      bridge.observe({
        grantId: 'g-1',
        deviceId: 'mac-late',
        posture: 'app',
        appName: 'FailApp',
        pid: 101,
      }),
    ).rejects.toThrow(/capture failed/);
    expect(existsSync(errImgPath)).toBe(false);

    // 2. Timed-out RPC whose late response arrives afterwards -> lateImgPath is unlinked!
    expect(existsSync(lateImgPath)).toBe(true);
    await expect(
      bridge.observe({
        grantId: 'g-2',
        deviceId: 'mac-late',
        posture: 'app',
        appName: 'SlowApp',
        pid: 102,
      }),
    ).rejects.toThrow(/timed out/);
    expect(lateReqId).toBeTruthy();

    sock.write(
      JSON.stringify({
        op: 'res',
        reqId: lateReqId,
        ok: true,
        result: { imagePath: lateImgPath },
      }) + '\n',
    );
    // Poll briefly for socket data handler to process late response
    for (let i = 0; i < 40 && existsSync(lateImgPath); i++) {
      await new Promise((r) => setTimeout(r, 15));
    }
    expect(existsSync(lateImgPath)).toBe(false);
  });

  it('rejects symlinks and non-0600 files on ephemeral image handoff without unlinking symlink targets', () => {
    const dir = mkTmp('ss-desk-img-sec-');
    const targetFile = join(dir, 'important.png');
    writeFileSync(targetFile, PNG_BUF, { mode: 0o600 });
    const linkPath = join(dir, 'symlink.png');
    symlinkSync(targetFile, linkPath);

    expect(() => consumeEphemeralImageFile(linkPath, 'image/png')).toThrow(/regular file/);
    expect(existsSync(targetFile)).toBe(true);

    const worldReadable = join(dir, 'insecure.png');
    writeFileSync(worldReadable, PNG_BUF, { mode: 0o644 });
    chmodSync(worldReadable, 0o644);
    expect(() => consumeEphemeralImageFile(worldReadable, 'image/png')).toThrow(/0600/);
    // Temp file still unlinked in finally to avoid leaking screenshots!
    expect(existsSync(worldReadable)).toBe(false);
  });
});

describe('Messaging integration: ephemeral SQLite frame hygiene & crash-safe non-replayable desktop_act', () => {
  class MiniDriver extends EventEmitter {
    private sessions = new Map<
      string,
      {
        meta: { id: string; cwd: string; backend: string; settings: { permissionMode: PermissionMode } };
        live: { phase: string; pending: unknown[]; permissionMode?: PermissionMode };
      }
    >();
    waitingCalls = new Map<string, Set<string>>();
    private interruptEpochs = new Map<string, number>();

    add(id: string, cwd: string, permissionMode: PermissionMode = 'default') {
      this.sessions.set(id, {
        meta: { id, cwd, backend: 'claude', settings: { permissionMode } },
        live: { phase: 'working', pending: [], permissionMode },
      });
    }
    interruptEpoch(id: string) {
      return this.interruptEpochs.get(id) ?? 0;
    }
    async interrupt(id: string) {
      this.interruptEpochs.set(id, (this.interruptEpochs.get(id) ?? 0) + 1);
      this.emit('turn-interrupted', id);
    }
    ids() {
      return [...this.sessions.keys()];
    }
    has(id: string) {
      return this.sessions.has(id);
    }
    meta(id: string) {
      return this.sessions.get(id)?.meta;
    }
    live(id: string) {
      return this.sessions.get(id)?.live;
    }
    worktrees() {
      return [];
    }
    lastTurn() {
      return {};
    }
    delivery(): 'read' {
      return 'read';
    }
    startedBy() {
      return undefined;
    }
    toolCallWaiting(caller: string, callId: string) {
      return this.waitingCalls.get(caller)?.has(callId) ?? true;
    }
    toolCalls() {
      return [];
    }
    async toolResult(caller: string, callId: string, answer: ToolAnswer, beforeWrite?: () => void) {
      if (this.beforeWriteHook) {
        await this.beforeWriteHook(caller, callId, answer);
      }
      if (beforeWrite) {
        try {
          beforeWrite();
        } catch {
          return;
        }
      }
      this.waitingCalls.get(caller)?.delete(callId);
      this.emit(`ans:${callId}`, answer);
    }
    beforeWriteHook?: (caller: string, callId: string, answer: ToolAnswer) => Promise<void> | void;
  }

  it('delivers native images to runner, stores ZERO binary bytes in SQLite, and NEVER replays desktop_act after host restart', async () => {
    const dir = mkTmp('ss-msg-desk-');
    const db = new Db(join(dir, 'superspace.db'));
    const grants = new DesktopGrantStore();
    let actDispatchCount = 0;
    let observeDispatchCount = 0;

    const mockBridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: Date.now(),
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (deviceId) => deviceId === 'mac-studio',
      listTargets: async () => [
        { deviceId: 'mac-studio', appName: 'Linear', bundleId: 'com.linear', pid: 333, windowId: 88, windowTitle: 'Inbox' },
      ],
      observe: async (params) => {
        observeDispatchCount += 1;
        return {
          fence: {
            frameId: `fr-obs-${observeDispatchCount}`,
            displayTimeMs: Date.now(),
            deviceId: params.deviceId,
            pid: params.pid ?? 333,
            windowId: params.windowId,
            axRevision: observeDispatchCount,
            scaleFactor: 2,
          },
          elements: [{ n: 1, role: 'AXButton', name: 'Filter', x: 20, y: 30, w: 70, h: 24, enabled: true }],
          image: { mimeType: 'image/png', data: PNG_B64, frameId: `fr-obs-${observeDispatchCount}`, width: 800, height: 600 },
        };
      },
      act: async (params) => {
        actDispatchCount += 1;
        return {
          executedCount: params.actions.length,
          summaries: params.actions.map((a) => a.summary),
          fence: {
            frameId: `fr-act-${actDispatchCount}`,
            displayTimeMs: Date.now(),
            deviceId: params.deviceId,
            pid: params.pid ?? 333,
            windowId: params.windowId,
            axRevision: 100 + actDispatchCount,
            scaleFactor: 2,
          },
          image: { mimeType: 'image/png', data: PNG_B64, frameId: `fr-act-${actDispatchCount}`, width: 800, height: 600 },
          changed: true,
        };
      },
    };

    const desktopAgent = new DesktopAgentController({ grants, bridge: mockBridge });
    const driver = new MiniDriver();
    driver.add('s-desk', dir, 'default');
    driver.add('s-plan', dir, 'plan');

    const messaging = new Messaging(driver as unknown as Driver, { db, desktopAgent });
    await messaging.load();
    messaging.start();

    const grant = grants.grant({
      sessionId: 's-desk',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Linear',
      bundleId: 'com.linear',
      pid: 333,
      windowId: 88,
    });

    const planGrant = grants.grant({
      sessionId: 's-plan',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Linear',
      bundleId: 'com.linear',
      pid: 333,
      windowId: 88,
    });

    let seq = 0;
    const callTool = (sessionId: string, tool: string, args: Record<string, unknown>, fixedCallId?: string) =>
      new Promise<{ callId: string; answer: ToolAnswer }>((resolve) => {
        const callId = fixedCallId ?? `desk-${++seq}`;
        if (!driver.waitingCalls.has(sessionId)) driver.waitingCalls.set(sessionId, new Set());
        driver.waitingCalls.get(sessionId)!.add(callId);
        driver.once(`ans:${callId}`, (answer: ToolAnswer) => resolve({ callId, answer }));
        driver.emit('tool-call', sessionId, { id: callId, tool, args, t: Date.now() });
      });

    // 1. desktop_targets
    const targetsRes = await callTool('s-desk', 'desktop_targets', {});
    expect(targetsRes.answer.error).toBeUndefined();
    const parsedTargets = JSON.parse(targetsRes.answer.text) as { targets: Array<{ granted: boolean; grantId?: string }> };
    expect(parsedTargets.targets[0]?.granted).toBe(true);
    expect(parsedTargets.targets[0]?.grantId).toBe(grant.id);

    // 2. desktop_observe -> returns native image, stores ZERO base64 bytes in SQLite
    const obsRes = await callTool('s-desk', 'desktop_observe', { grantId: grant.id });
    expect(obsRes.answer.error).toBeUndefined();
    expect(obsRes.answer.text).not.toContain(PNG_B64);
    expect(obsRes.answer.images).toEqual([
      { mimeType: 'image/png', data: PNG_B64, frameId: 'fr-obs-1', width: 800, height: 600 },
    ]);
    const obsRow = db.sql
      .prepare('SELECT answer_json FROM agent_answers WHERE call_key = ?')
      .get(`s-desk:${obsRes.callId}`) as { answer_json: string } | undefined;
    expect(obsRow).toBeDefined();
    expect(obsRow!.answer_json).not.toContain(PNG_B64);

    // 3. Plan-mode session calling desktop_act with an 'app' grant is capped at 'guide'
    const planAct = await callTool('s-plan', 'desktop_act', {
      grantId: planGrant.id,
      actions: [{ type: 'el_press', ref: 1, summary: 'Click Filter' }],
    });
    expect(planAct.answer.error).toBe(true);
    expect(planAct.answer.text).toMatch(/Plan permission mode/);
    expect(actDispatchCount).toBe(0);

    // 4. desktop_act executes once, returns native image, stores stripped nonReplayableMutation receipt in SQLite
    const actRes = await callTool('s-desk', 'desktop_act', {
      grantId: grant.id,
      frameId: 'fr-obs-1',
      actions: [{ type: 'el_press', ref: 1, summary: 'Click Filter button' }],
    });
    expect(actRes.answer.error).toBeUndefined();
    expect(actDispatchCount).toBe(1);
    expect(actRes.answer.text).not.toContain(PNG_B64);
    expect(actRes.answer.images).toEqual([
      { mimeType: 'image/png', data: PNG_B64, frameId: 'fr-act-1', width: 800, height: 600 },
    ]);

    const actRow = db.sql
      .prepare('SELECT answer_json FROM agent_answers WHERE call_key = ?')
      .get(`s-desk:${actRes.callId}`) as { answer_json: string } | undefined;
    expect(actRow).toBeDefined();
    expect(actRow!.answer_json).not.toContain(PNG_B64);
    const storedAct = JSON.parse(actRow!.answer_json) as ToolAnswer;
    expect(storedAct.images).toBeUndefined();
    expect(storedAct.nonReplayableMutation).toBe(true);
    expect(storedAct.omittedImages).toHaveLength(1);
    expect(stripToolAnswerImagesForStorage(storedAct).nonReplayableMutation).toBe(true);

    // 5. Simulate host restart and replay the EXACT SAME desktop_act callId:
    //    MUST NOT re-execute the external mutation AND MUST NOT falsely return success!
    messaging.close();
    const restarted = new Messaging(driver as unknown as Driver, { db, desktopAgent });
    await restarted.load();
    restarted.start();

    const replayedAct = await callTool(
      's-desk',
      'desktop_act',
      {
        grantId: grant.id,
        frameId: 'fr-obs-1',
        actions: [{ type: 'el_press', ref: 1, summary: 'Click Filter button' }],
      },
      actRes.callId,
    );
    expect(actDispatchCount).toBe(1); // ZERO re-execution!
    expect(replayedAct.answer).toEqual({
      text: 'Desktop action call was interrupted by a host restart and was not re-executed; call desktop_observe to inspect current window state before continuing.',
      error: true,
    });

    restarted.close();
    db.close();
  });

  it('prevents re-execution even when the host crashes MID-FLIGHT during desktop_act', async () => {
    const dir = mkTmp('ss-msg-desk-crash-');
    const db = new Db(join(dir, 'superspace.db'));
    const grants = new DesktopGrantStore();
    let actDispatchCount = 0;
    let releaseFirstAct!: () => void;
    let firstActStarted!: () => void;
    const firstActStartedPromise = new Promise<void>((r) => {
      firstActStarted = r;
    });

    const slowBridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: Date.now(),
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (deviceId) => deviceId === 'mac-studio',
      listTargets: async () => [],
      observe: async (params) => ({
        fence: {
          frameId: 'fr-crash-obs',
          displayTimeMs: Date.now(),
          deviceId: params.deviceId,
          pid: params.pid ?? 444,
          axRevision: 1,
          scaleFactor: 2,
        },
        elements: [{ n: 1, role: 'AXButton', name: 'Filter', x: 10, y: 10, w: 60, h: 24, enabled: true }],
      }),
      act: async (params) => {
        actDispatchCount += 1;
        if (actDispatchCount === 1) {
          firstActStarted();
          await new Promise<void>((r) => {
            releaseFirstAct = r;
          });
        }
        return {
          executedCount: params.actions.length,
          summaries: params.actions.map((a) => a.summary),
        };
      },
    };

    const desktopAgent = new DesktopAgentController({ grants, bridge: slowBridge });
    const driver = new MiniDriver();
    driver.add('s-crash', dir, 'default');
    const grant = grants.grant({
      sessionId: 's-crash',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Linear',
      pid: 444,
    });

    const firstHost = new Messaging(driver as unknown as Driver, { db, desktopAgent });
    await firstHost.load();
    firstHost.start();
    await desktopAgent.observe('s-crash', { grantId: grant.id });

    const callId = 'inflight-act-1';
    driver.waitingCalls.set('s-crash', new Set([callId]));
    driver.emit('tool-call', 's-crash', {
      id: callId,
      tool: 'desktop_act',
      args: { grantId: grant.id, actions: [{ type: 'el_press', ref: 1, summary: 'Click Filter' }] },
      t: Date.now(),
    });

    // Wait until the external act is in-flight, then crash/close the first host BEFORE act resolves!
    await firstActStartedPromise;
    expect(actDispatchCount).toBe(1);
    firstHost.close();
    releaseFirstAct();

    // Fresh host restarts on the same SQLite DB and replays the waiting tool call:
    const recoveredHost = new Messaging(driver as unknown as Driver, { db, desktopAgent });
    await recoveredHost.load();
    recoveredHost.start();

    const replayed = await new Promise<ToolAnswer>((resolve) => {
      driver.once(`ans:${callId}`, resolve);
      driver.emit('tool-call', 's-crash', {
        id: callId,
        tool: 'desktop_act',
        args: { grantId: grant.id, actions: [{ type: 'el_press', ref: 1, summary: 'Click Filter' }] },
        t: Date.now(),
      });
    });

    expect(actDispatchCount).toBe(1); // NEVER executed a second time!
    expect(replayed).toEqual({
      text: 'Desktop action call was interrupted by a host restart and was not re-executed; call desktop_observe to inspect current window state before continuing.',
      error: true,
    });

    recoveredHost.close();
    db.close();
  });

  it('aborts remaining desktop_act batch steps immediately when the pending turn/tool call is cancelled mid-flight', async () => {
    const dir = mkTmp('ss-msg-desk-cancel-');
    const db = new Db(join(dir, 'superspace.db'));
    const grants = new DesktopGrantStore();
    const dispatchedSteps: string[] = [];
    let releaseStep1!: () => void;
    let step1Started!: () => void;
    const step1StartedPromise = new Promise<void>((r) => {
      step1Started = r;
    });

    const slowBridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: Date.now(),
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (deviceId) => deviceId === 'mac-studio',
      listTargets: async () => [],
      observe: async (params) => ({
        fence: {
          frameId: 'fr-cancel-obs',
          displayTimeMs: Date.now(),
          deviceId: params.deviceId,
          pid: params.pid ?? 777,
          axRevision: 1,
          scaleFactor: 2,
        },
        elements: [{ n: 1, role: 'AXTextField', name: 'Search', x: 10, y: 10, w: 180, h: 24, enabled: true }],
      }),
      act: async (params) => {
        const step = params.actions[0]!;
        dispatchedSteps.push(step.summary);
        if (dispatchedSteps.length === 1) {
          step1Started();
          await new Promise<void>((r) => {
            releaseStep1 = r;
          });
        }
        return {
          executedCount: 1,
          summaries: [step.summary],
        };
      },
    };

    const desktopAgent = new DesktopAgentController({ grants, bridge: slowBridge });
    const driver = new MiniDriver();
    driver.add('s-cancel', dir, 'default');
    const grant = grants.grant({
      sessionId: 's-cancel',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Linear',
      pid: 777,
    });

    const messaging = new Messaging(driver as unknown as Driver, { db, desktopAgent });
    await messaging.load();
    messaging.start();
    await desktopAgent.observe('s-cancel', { grantId: grant.id });

    const callId = 'cancel-act-1';
    driver.waitingCalls.set('s-cancel', new Set([callId]));
    const answerPromise = new Promise<ToolAnswer>((resolve) => {
      driver.once(`ans:${callId}`, resolve);
    });
    driver.emit('tool-call', 's-cancel', {
      id: callId,
      tool: 'desktop_act',
      args: {
        grantId: grant.id,
        actions: [
          { type: 'el_focus', ref: 1, summary: 'Step 1: focus search' },
          { type: 'el_type', ref: 1, text: 'bugs', summary: 'Step 2: must NOT dispatch after cancel' },
        ],
      },
      t: Date.now(),
    });

    // Wait until step 1 is in flight, then call driver.interrupt() while toolCallWaiting is STILL true!
    // Proves 0ms synchronous interruptEpoch cancellation stops step 2 before runner logs TOOL_DONE.
    await step1StartedPromise;
    expect(driver.toolCallWaiting('s-cancel', callId)).toBe(true);
    await driver.interrupt('s-cancel');
    expect(driver.toolCallWaiting('s-cancel', callId)).toBe(true);
    releaseStep1();

    const answer = await answerPromise;
    expect(dispatchedSteps).toEqual(['Step 1: focus search']);
    expect(answer.error).toBe(true);
    expect(answer.images).toBeUndefined();
    expect(JSON.parse(answer.text)).toMatchObject({
      ok: false,
      cancelled: true,
      executedCount: 1,
      completedSummaries: ['Step 1: focus search'],
    });

    // Also verify 0ms driver.interrupt() during desktop_observe while toolCallWaiting is still true returns ZERO image!
    let releaseObserve!: () => void;
    let observeStarted!: () => void;
    const observeStartedPromise = new Promise<void>((r) => {
      observeStarted = r;
    });
    const slowObsBridge: DesktopBridgeDriver = {
      ...slowBridge,
      observe: async (params) => {
        observeStarted();
        await new Promise<void>((r) => {
          releaseObserve = r;
        });
        return {
          fence: {
            frameId: 'fr-interrupted',
            displayTimeMs: Date.now(),
            deviceId: params.deviceId,
            pid: params.pid ?? 777,
            axRevision: 1,
            scaleFactor: 2,
          },
          elements: [],
          image: { mimeType: 'image/png', data: PNG_B64, frameId: 'fr-interrupted', width: 800, height: 600 },
        };
      },
    };
    const obsMessaging = new Messaging(driver as unknown as Driver, {
      db,
      desktopAgent: new DesktopAgentController({ grants, bridge: slowObsBridge }),
    });
    messaging.close();
    await obsMessaging.load();
    obsMessaging.start();

    const obsCallId = 'cancel-obs-1';
    driver.waitingCalls.set('s-cancel', new Set([obsCallId]));
    const obsAnswerPromise = new Promise<ToolAnswer>((resolve) => {
      driver.once(`ans:${obsCallId}`, resolve);
    });
    driver.emit('tool-call', 's-cancel', {
      id: obsCallId,
      tool: 'desktop_observe',
      args: { grantId: grant.id },
      t: Date.now(),
    });
    await observeStartedPromise;
    expect(driver.toolCallWaiting('s-cancel', obsCallId)).toBe(true);
    await driver.interrupt('s-cancel');
    expect(driver.toolCallWaiting('s-cancel', obsCallId)).toBe(true);
    releaseObserve();

    const obsAnswer = await obsAnswerPromise;
    expect(obsAnswer.error).toBe(true);
    expect(obsAnswer.images).toBeUndefined();
    expect(JSON.parse(obsAnswer.text)).toMatchObject({ ok: false, cancelled: true });

    // 3. Interrupt arriving right before driver.toolResult writes the image to the runner socket
    //    MUST abort inside beforeWrite and prevent writing any image!
    let writtenImageCount = 0;
    const fastObsBridge: DesktopBridgeDriver = {
      ...slowBridge,
      observe: async (params) => ({
        fence: {
          frameId: 'fr-before-write',
          displayTimeMs: Date.now(),
          deviceId: params.deviceId,
          pid: params.pid ?? 777,
          axRevision: 2,
          scaleFactor: 2,
        },
        elements: [],
        image: { mimeType: 'image/png', data: PNG_B64, frameId: 'fr-before-write', width: 800, height: 600 },
      }),
    };
    const bwMessaging = new Messaging(driver as unknown as Driver, {
      db,
      desktopAgent: new DesktopAgentController({ grants, bridge: fastObsBridge }),
    });
    obsMessaging.close();
    await bwMessaging.load();
    bwMessaging.start();

    const bwCallId = 'cancel-before-write-1';
    driver.waitingCalls.set('s-cancel', new Set([bwCallId]));
    driver.once(`ans:${bwCallId}`, (ans: ToolAnswer) => {
      if (ans.images?.length) writtenImageCount += ans.images.length;
    });
    let hookRan = false;
    driver.beforeWriteHook = async (c) => {
      hookRan = true;
      await driver.interrupt(c);
    };
    driver.emit('tool-call', 's-cancel', {
      id: bwCallId,
      tool: 'desktop_observe',
      args: { grantId: grant.id },
      t: Date.now(),
    });
    for (let i = 0; i < 40 && !hookRan; i++) {
      await new Promise((r) => setTimeout(r, 15));
    }
    await new Promise((r) => setTimeout(r, 25));
    driver.beforeWriteHook = undefined;
    expect(hookRan).toBe(true);
    expect(writtenImageCount).toBe(0);

    bwMessaging.close();
    db.close();
  });

  it('retains nonReplayableMutation receipts across >300 ordinary answers and restart pruning', async () => {
    const dir = mkTmp('ss-msg-desk-prune-');
    const db = new Db(join(dir, 'superspace.db'));
    const grants = new DesktopGrantStore();
    let actDispatchCount = 0;

    const mockBridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: Date.now(),
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (deviceId) => deviceId === 'mac-studio',
      listTargets: async () => [],
      observe: async (params) => ({
        fence: {
          frameId: 'fr-prune-obs',
          displayTimeMs: Date.now(),
          deviceId: params.deviceId,
          pid: params.pid ?? 888,
          axRevision: 1,
          scaleFactor: 2,
        },
        elements: [{ n: 1, role: 'AXButton', name: 'Filter', x: 10, y: 10, w: 60, h: 24, enabled: true }],
      }),
      act: async (params) => {
        actDispatchCount += 1;
        return {
          executedCount: params.actions.length,
          summaries: params.actions.map((a) => a.summary),
        };
      },
    };

    const desktopAgent = new DesktopAgentController({ grants, bridge: mockBridge });
    const driver = new MiniDriver();
    driver.add('s-prune', dir, 'default');
    const grant = grants.grant({
      sessionId: 's-prune',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Linear',
      pid: 888,
    });

    const firstHost = new Messaging(driver as unknown as Driver, { db, desktopAgent });
    await firstHost.load();
    firstHost.start();
    await desktopAgent.observe('s-prune', { grantId: grant.id });

    const actCallId = 'prune-protected-act-1';
    driver.waitingCalls.set('s-prune', new Set([actCallId]));
    const firstRes = await new Promise<ToolAnswer>((resolve) => {
      driver.once(`ans:${actCallId}`, resolve);
      driver.emit('tool-call', 's-prune', {
        id: actCallId,
        tool: 'desktop_act',
        args: { grantId: grant.id, actions: [{ type: 'el_press', ref: 1, summary: 'Click Filter' }] },
        t: Date.now(),
      });
    });
    expect(firstRes.error).toBeUndefined();
    expect(actDispatchCount).toBe(1);

    // Insert 350 newer ordinary answers (> 300 cap) after the desktop_act receipt
    const baseAt = Date.now() + 1_000;
    const insert = db.sql.prepare('INSERT OR REPLACE INTO agent_answers (call_key, answer_json, at) VALUES (?, ?, ?)');
    for (let i = 0; i < 350; i++) {
      insert.run(`s-prune:ordinary-${i}`, JSON.stringify({ text: `ordinary ${i}` }), baseAt + i);
    }

    // Restart Messaging (load() invokes prune())
    firstHost.close();
    const restarted = new Messaging(driver as unknown as Driver, { db, desktopAgent });
    await restarted.load();
    restarted.start();

    // Ordinary rows are capped at 300, while the nonReplayableMutation receipt is preserved!
    const ordinaryCount = (
      db.sql
        .prepare(`SELECT COUNT(*) AS cnt FROM agent_answers WHERE answer_json NOT LIKE '%"nonReplayableMutation":true%'`)
        .get() as { cnt: number }
    ).cnt;
    expect(ordinaryCount).toBe(300);

    const savedReceipt = db.sql
      .prepare('SELECT answer_json FROM agent_answers WHERE call_key = ?')
      .get(`s-prune:${actCallId}`) as { answer_json: string } | undefined;
    expect(savedReceipt).toBeDefined();
    expect(JSON.parse(savedReceipt!.answer_json)).toMatchObject({ nonReplayableMutation: true });

    // Replaying the original desktop_act callId MUST refuse replay and NEVER re-execute!
    driver.waitingCalls.get('s-prune')!.add(actCallId);
    const replayed = await new Promise<ToolAnswer>((resolve) => {
      driver.once(`ans:${actCallId}`, resolve);
      driver.emit('tool-call', 's-prune', {
        id: actCallId,
        tool: 'desktop_act',
        args: { grantId: grant.id, actions: [{ type: 'el_press', ref: 1, summary: 'Click Filter' }] },
        t: Date.now(),
      });
    });
    expect(actDispatchCount).toBe(1);
    expect(replayed).toEqual({
      text: 'Desktop action call was interrupted by a host restart and was not re-executed; call desktop_observe to inspect current window state before continuing.',
      error: true,
    });

    restarted.close();
    db.close();
  });
});

describe('Human-only /api/desktop/* HTTP endpoints & SUPERSPACE_STATE_DIR isolation', () => {
  it('enforces pairing-key auth, grant issuance/denylist, DELETE revoke, POST /api/desktop/stop, and isolated desktop-exec.sock', async () => {
    const ROOT = fileURLToPath(new URL('..', import.meta.url));
    const FAKE = join(ROOT, 'tools', 'fake-claude.ts');
    const root = mkTmp('ss-desk-http-');
    const stateDir = join(root, 'state');
    const claudeDir = join(root, 'claude');
    mkdirSync(join(claudeDir, 'projects'), { recursive: true });
    writeFileSync(
      join(claudeDir, '.claude.json'),
      JSON.stringify({ projects: { [root]: { hasTrustDialogAccepted: true } } }),
    );
    const port = 5200 + Math.floor(Math.random() * 400);
    const origin = `http://127.0.0.1:${port}`;

    const host: ChildProcess = spawn(process.execPath, [join(ROOT, 'server', 'main.ts')], {
      env: {
        ...process.env,
        PORT: String(port),
        SUPERSPACE_CLAUDE_DIR: claudeDir,
        SUPERSPACE_STATE_DIR: stateDir,
        SUPERSPACE_CLAUDE_BIN: FAKE,
        SUPERSPACE_SERVE_SOCKET: 'off',
        SUPERSPACE_DISABLE_TTS: '1',
      },
      stdio: 'ignore',
    });

    try {
      // Wait for host readiness
      let ready = false;
      for (let i = 0; i < 150 && !ready; i++) {
        await new Promise((r) => setTimeout(r, 80));
        const h = await fetch(`${origin}/api/health`).then((r) => r.json(), () => undefined);
        if (h?.ready) ready = true;
      }
      expect(ready).toBe(true);

      const secret = readFileSync(join(stateDir, 'secret'), 'utf8').trim();
      const execToken = readFileSync(join(stateDir, 'desktop-exec.token'), 'utf8').trim();
      const sock = desktopExecSocketPath(stateDir).path;
      expect(existsSync(sock)).toBe(true);

      // 1. Unauthenticated GET /api/desktop/status fails closed (401)
      const unauth = await fetch(`${origin}/api/desktop/status`);
      expect(unauth.status).toBe(401);

      // 2. Authenticated GET /api/desktop/status succeeds and NEVER leaks execToken
      const status1Res = await fetch(`${origin}/api/desktop/status`, {
        headers: { 'x-superspace-key': secret },
      });
      expect(status1Res.status).toBe(200);
      const status1Text = await status1Res.text();
      expect(status1Text).not.toContain(execToken);
      const status1 = JSON.parse(status1Text) as { connected: boolean; clients: unknown[]; grants: unknown[] };
      expect(status1).toEqual({ connected: false, clients: [], grants: [] });

      // 3. Connect an authenticated local macOS execution client on isolated desktop-exec.sock
      const clientSock = connect(sock);
      sockets.push(clientSock);
      clientSock.setEncoding('utf8');
      const acked = new Promise<void>((resolve) => {
        clientSock.on('data', (chunk: string) => {
          if (chunk.includes('"hello_ack"')) resolve();
        });
      });
      clientSock.write(
        JSON.stringify({
          op: 'hello',
          token: execToken,
          deviceId: 'mac-test-host',
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: false },
        }) + '\n',
      );
      await acked;

      const status2 = (await fetch(`${origin}/api/desktop/status`, {
        headers: { 'x-superspace-key': secret },
      }).then((r) => r.json())) as {
        connected: boolean;
        clients: Array<{ deviceId: string; capabilities: { screenRecording: boolean; accessibility: boolean; inputMonitoring: boolean } }>;
        grants: unknown[];
      };
      expect(status2.connected).toBe(true);
      expect(status2.clients).toHaveLength(1);
      expect(status2.clients[0]).toMatchObject({
        deviceId: 'mac-test-host',
        capabilities: { screenRecording: true, accessibility: true, inputMonitoring: false },
      });

      // 4. Start a throwaway fake session so we can issue human-only grants against it
      const headers = {
        'content-type': 'application/json',
        origin,
        'x-superspace-key': secret,
      };
      const created = (await fetch(`${origin}/api/sessions`, {
        method: 'POST',
        headers,
        body: JSON.stringify({ cwd: root, prompt: 'hello' }),
      }).then((r) => r.json())) as { id: string };
      expect(typeof created.id).toBe('string');

      // 5. Permanently denied target rejected (403)
      const deniedGrant = await fetch(`${origin}/api/desktop/grants`, {
        method: 'POST',
        headers,
        body: JSON.stringify({
          sessionId: created.id,
          deviceId: 'mac-test-host',
          posture: 'app',
          appName: '1Password',
          bundleId: 'com.1password.1password',
          pid: 1234,
        }),
      });
      expect(deniedGrant.status).toBe(403);

      // 6. Default allowDesktopMode === true; explicit opt-out (allowDesktopMode === false) rejects desktop posture with 403 / desktop_mode_disabled
      const unauthSettings = await fetch(`${origin}/api/desktop/settings`);
      expect(unauthSettings.status).toBe(401);
      const settingsDefault = await fetch(`${origin}/api/desktop/settings`, {
        headers: { 'x-superspace-key': secret },
      });
      expect(settingsDefault.status).toBe(200);
      expect(await settingsDefault.json()).toEqual({ allowDesktopMode: true, mlxPointerEnabled: false });

      const disableFirst = await fetch(`${origin}/api/desktop/settings`, {
        method: 'PATCH',
        headers,
        body: JSON.stringify({ allowDesktopMode: false }),
      });
      expect(disableFirst.status).toBe(200);
      expect(await disableFirst.json()).toEqual({ allowDesktopMode: false, mlxPointerEnabled: false });

      const desktopPosture = await fetch(`${origin}/api/desktop/grants`, {
        method: 'POST',
        headers,
        body: JSON.stringify({
          sessionId: created.id,
          deviceId: 'mac-test-host',
          posture: 'desktop',
          appName: 'Safari',
          bundleId: 'com.apple.Safari',
          pid: 1234,
        }),
      });
      expect(desktopPosture.status).toBe(403);
      expect(((await desktopPosture.json()) as { code?: string }).code).toBe('desktop_mode_disabled');

      // 6b. Enabling allowDesktopMode via PATCH /api/desktop/settings allows desktop posture grants,
      //     rejects desktop + delegatable (400 / desktop_not_delegatable), and disabling revokes active desktop grants!
      const badSettingsPatch = await fetch(`${origin}/api/desktop/settings`, {
        method: 'PATCH',
        headers,
        body: JSON.stringify({ allowDesktopMode: 'yes' }),
      });
      expect(badSettingsPatch.status).toBe(400);

      const enableDesktopRes = await fetch(`${origin}/api/desktop/settings`, {
        method: 'PATCH',
        headers,
        body: JSON.stringify({ allowDesktopMode: true }),
      });
      expect(enableDesktopRes.status).toBe(200);
      expect(await enableDesktopRes.json()).toEqual({ allowDesktopMode: true, mlxPointerEnabled: false });

      const desktopDelegatable = await fetch(`${origin}/api/desktop/grants`, {
        method: 'POST',
        headers,
        body: JSON.stringify({
          sessionId: created.id,
          deviceId: 'mac-test-host',
          posture: 'desktop',
          delegatable: true,
        }),
      });
      expect(desktopDelegatable.status).toBe(400);
      expect(((await desktopDelegatable.json()) as { code?: string }).code).toBe('desktop_not_delegatable');

      const desktopGrantRes = await fetch(`${origin}/api/desktop/grants`, {
        method: 'POST',
        headers,
        body: JSON.stringify({
          sessionId: created.id,
          deviceId: 'mac-test-host',
          posture: 'desktop',
        }),
      });
      expect(desktopGrantRes.status).toBe(200);
      const { grant: desktopGrant } = (await desktopGrantRes.json()) as {
        grant: { id: string; posture: string; appName: string };
      };
      expect(desktopGrant.posture).toBe('desktop');
      expect(desktopGrant.appName).toBe('Desktop');

      // Pointer lease endpoints require pairing auth and support emergency release
      const unauthLease = await fetch(`${origin}/api/desktop/pointer-lease`);
      expect(unauthLease.status).toBe(401);
      const leaseList = await fetch(`${origin}/api/desktop/pointer-lease`, {
        headers: { 'x-superspace-key': secret },
      });
      expect(leaseList.status).toBe(200);
      expect(await leaseList.json()).toEqual({ leases: [] });
      const leaseSingle = await fetch(`${origin}/api/desktop/pointer-lease?deviceId=mac-test-host`, {
        headers: { 'x-superspace-key': secret },
      });
      expect(leaseSingle.status).toBe(200);
      expect(await leaseSingle.json()).toEqual({ deviceId: 'mac-test-host', lease: null });
      const releaseLeaseRes = await fetch(`${origin}/api/desktop/pointer-lease/release`, {
        method: 'POST',
        headers,
        body: JSON.stringify({ deviceId: 'mac-test-host' }),
      });
      expect(releaseLeaseRes.status).toBe(200);
      expect(await releaseLeaseRes.json()).toEqual({ ok: true, released: 0 });

      // Disabling allowDesktopMode immediately revokes active desktop grant
      const disableDesktopRes = await fetch(`${origin}/api/desktop/settings`, {
        method: 'PATCH',
        headers,
        body: JSON.stringify({ allowDesktopMode: false }),
      });
      expect(disableDesktopRes.status).toBe(200);
      expect(await disableDesktopRes.json()).toEqual({ allowDesktopMode: false, mlxPointerEnabled: false });
      const statusAfterDisable = (await fetch(`${origin}/api/desktop/status?sessionId=${encodeURIComponent(created.id)}`, {
        headers: { 'x-superspace-key': secret },
      }).then((r) => r.json())) as { grants: Array<{ id: string }> };
      expect(statusAfterDisable.grants).toHaveLength(0);

      // 7. Valid grant creation succeeds (200) with optional delegatable and appears in /api/desktop/status
      const issuedRes = await fetch(`${origin}/api/desktop/grants`, {
        method: 'POST',
        headers,
        body: JSON.stringify({
          sessionId: created.id,
          deviceId: 'mac-test-host',
          posture: 'app',
          appName: 'Safari',
          bundleId: 'com.apple.Safari',
          pid: 1234,
          windowId: 55,
          delegatable: true,
        }),
      });
      expect(issuedRes.status).toBe(200);
      const { grant } = (await issuedRes.json()) as {
        grant: { id: string; posture: string; allowFocusEscalation?: boolean; delegatable?: boolean };
      };
      expect(grant.id).toMatch(/^dgrant-/);
      expect(grant.posture).toBe('app');
      expect(grant.allowFocusEscalation).toBeUndefined();
      expect(grant.delegatable).toBe(true);

      // 7b. PATCH /api/desktop/grants/:id requires pairing-key auth, validates booleans, and toggles allowFocusEscalation & delegatable
      const unauthPatch = await fetch(`${origin}/api/desktop/grants/${encodeURIComponent(grant.id)}`, {
        method: 'PATCH',
        headers: { 'content-type': 'application/json', origin },
        body: JSON.stringify({ allowFocusEscalation: true }),
      });
      expect(unauthPatch.status).toBe(401);

      const badPatch = await fetch(`${origin}/api/desktop/grants/${encodeURIComponent(grant.id)}`, {
        method: 'PATCH',
        headers,
        body: JSON.stringify({ allowFocusEscalation: 'yes' }),
      });
      expect(badPatch.status).toBe(400);

      const patchOn = await fetch(`${origin}/api/desktop/grants/${encodeURIComponent(grant.id)}`, {
        method: 'PATCH',
        headers,
        body: JSON.stringify({ allowFocusEscalation: true, delegatable: false }),
      });
      expect(patchOn.status).toBe(200);
      const patchedOn = (await patchOn.json()) as {
        grant: { id: string; allowFocusEscalation: boolean; delegatable: boolean };
      };
      expect(patchedOn.grant.allowFocusEscalation).toBe(true);
      expect(patchedOn.grant.delegatable).toBe(false);

      const statusAfterPatch = (await fetch(`${origin}/api/desktop/status?sessionId=${encodeURIComponent(created.id)}`, {
        headers: { 'x-superspace-key': secret },
      }).then((r) => r.json())) as { grants: Array<{ id: string; allowFocusEscalation?: boolean }> };
      expect(statusAfterPatch.grants[0]?.allowFocusEscalation).toBe(true);

      const patchOff = await fetch(`${origin}/api/desktop/grants/${encodeURIComponent(grant.id)}`, {
        method: 'PATCH',
        headers,
        body: JSON.stringify({ allowFocusEscalation: false }),
      });
      expect(patchOff.status).toBe(200);
      expect(((await patchOff.json()) as { grant: { allowFocusEscalation: boolean } }).grant.allowFocusEscalation).toBe(false);

      // 7c. GET /api/desktop/storyboard requires pairing-key auth & valid sessionId
      const unauthStory = await fetch(`${origin}/api/desktop/storyboard?sessionId=${encodeURIComponent(created.id)}`);
      expect(unauthStory.status).toBe(401);

      const badStory = await fetch(`${origin}/api/desktop/storyboard`, {
        headers: { 'x-superspace-key': secret },
      });
      expect(badStory.status).toBe(400);

      const storyRes = await fetch(`${origin}/api/desktop/storyboard?sessionId=${encodeURIComponent(created.id)}`, {
        headers: { 'x-superspace-key': secret },
      });
      expect(storyRes.status).toBe(200);
      expect(await storyRes.json()).toEqual({ sessionId: created.id, entries: [] });

      // 8. Instant revoke via DELETE /api/desktop/grants/:id
      const delRes = await fetch(`${origin}/api/desktop/grants/${encodeURIComponent(grant.id)}`, {
        method: 'DELETE',
        headers: { origin, 'x-superspace-key': secret },
      });
      expect(delRes.status).toBe(200);
      const patchRevoked = await fetch(`${origin}/api/desktop/grants/${encodeURIComponent(grant.id)}`, {
        method: 'PATCH',
        headers,
        body: JSON.stringify({ allowFocusEscalation: true }),
      });
      expect(patchRevoked.status).toBe(404);
      const delAgain = await fetch(`${origin}/api/desktop/grants/${encodeURIComponent(grant.id)}`, {
        method: 'DELETE',
        headers: { origin, 'x-superspace-key': secret },
      });
      expect(delAgain.status).toBe(404);

      // 9. Emergency stop via POST /api/desktop/stop revokes all active grants immediately
      await fetch(`${origin}/api/desktop/grants`, {
        method: 'POST',
        headers,
        body: JSON.stringify({
          sessionId: created.id,
          deviceId: 'mac-test-host',
          posture: 'guide',
          appName: 'Notes',
          bundleId: 'com.apple.Notes',
          pid: 2222,
        }),
      });
      const stopRes = await fetch(`${origin}/api/desktop/stop`, {
        method: 'POST',
        headers,
        body: JSON.stringify({}),
      });
      expect(stopRes.status).toBe(200);
      expect(await stopRes.json()).toEqual({
        ok: true,
        revoked: 1,
        cancelledApprovals: 0,
        notifiedClients: 1,
        clearedCrops: 0,
      });

      const statusAfterStop = (await fetch(`${origin}/api/desktop/status`, {
        headers: { 'x-superspace-key': secret },
      }).then((r) => r.json())) as { grants: unknown[] };
      expect(statusAfterStop.grants).toHaveLength(0);

      // Stop throwaway session cleanly
      await fetch(`${origin}/api/sessions/${created.id}/stop`, {
        method: 'POST',
        headers,
        body: JSON.stringify({}),
      });
    } finally {
      host.kill('SIGTERM');
      await new Promise<void>((resolve) => {
        const t = setTimeout(() => {
          try {
            host.kill('SIGKILL');
          } catch {
            // Ignore.
          }
          resolve();
        }, 1500);
        host.once('exit', () => {
          clearTimeout(t);
          resolve();
        });
      });
    }
  }, 30_000);
});

describe('Embodied Desktop Phase 2: Focus escalation, Tier-0 scripting & Honest Storyboard', () => {
  it('enforces Tier-0 scripting allowlist and exact bundleId matching (fails closed on mismatch or arbitrary script)', async () => {
    const gate = new DesktopSafetyGate();
    expect(DESKTOP_SCRIPTING_OPS).toEqual(['finder_selection', 'safari_current_tab', 'notes_list', 'calendar_today']);
    expect(DESKTOP_SCRIPTING_BUNDLE_MAP).toEqual({
      finder_selection: 'com.apple.finder',
      safari_current_tab: 'com.apple.Safari',
      notes_list: 'com.apple.Notes',
      calendar_today: 'com.apple.iCal',
    });

    // Safari scripting succeeds on com.apple.Safari (case-insensitive)
    const okSafari = gate.validateAndGateActions({
      permissionMode: 'default',
      grantPosture: 'app',
      grantBundleId: 'COM.APPLE.SAFARI',
      actions: [{ type: 'scripting', op: 'safari_current_tab', summary: 'Read current Safari tab URL and title' }],
    });
    expect(okSafari.actions).toEqual([
      { type: 'scripting', op: 'safari_current_tab', summary: 'Read current Safari tab URL and title' },
    ]);

    // Fails closed on mismatched bundleId (Notes grant trying safari_current_tab)
    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'super',
        grantPosture: 'app',
        grantBundleId: 'com.apple.Notes',
        actions: [{ type: 'scripting', op: 'safari_current_tab', summary: 'Read Safari tab via Notes grant' }],
      }),
    ).toThrow(DesktopControlError);
    try {
      gate.validateAndGateActions({
        permissionMode: 'super',
        grantPosture: 'app',
        grantBundleId: 'com.apple.Notes',
        actions: [{ type: 'scripting', op: 'safari_current_tab', summary: 'Read Safari tab via Notes grant' }],
      });
    } catch (err) {
      expect(err).toMatchObject({ status: 403, code: 'scripting_bundle_mismatch' });
    }

    // Fails closed when bundleId is missing
    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'auto',
        grantPosture: 'app',
        actions: [{ type: 'scripting', op: 'finder_selection', summary: 'Read Finder selection' }],
      }),
    ).toThrow(/com\.apple\.finder/);

    // Rejects unknown op or arbitrary script fields
    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'super',
        grantPosture: 'app',
        grantBundleId: 'com.apple.Safari',
        actions: [{ type: 'scripting', op: 'run_applescript', summary: 'Run arbitrary script' }],
      }),
    ).toThrow(/scripting op must be one of/);

    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'super',
        grantPosture: 'app',
        grantBundleId: 'com.apple.Safari',
        actions: [
          {
            type: 'scripting',
            op: 'safari_current_tab',
            script: 'tell application "Terminal" to do script "rm -rf /"',
            summary: 'Sneak arbitrary AppleScript',
          },
        ],
      }),
    ).toThrow(/arbitrary scripting code is forbidden/);

    // Rejected in plan mode and guide posture
    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'plan',
        grantPosture: 'app',
        grantBundleId: 'com.apple.Safari',
        actions: [{ type: 'scripting', op: 'safari_current_tab', summary: 'Read Safari tab in plan mode' }],
      }),
    ).toThrow(/Plan permission mode/);

    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'super',
        grantPosture: 'guide',
        grantBundleId: 'com.apple.Safari',
        actions: [{ type: 'scripting', op: 'safari_current_tab', summary: 'Read Safari tab in guide posture' }],
      }),
    ).toThrow(/guide/);

    // End-to-end via DesktopAgentController: returns redacted structured output and records observation storyboard entry
    const grants = new DesktopGrantStore();
    const now = 1_700_000_500_000;
    const safariGrant = grants.grant({
      sessionId: 'sess-script',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Safari',
      bundleId: 'com.apple.Safari',
      pid: 3100,
      windowId: 88,
      now,
    });
    const bridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: now,
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: false },
        },
      ],
      isConnected: (d) => d === 'mac-studio',
      listTargets: async () => [],
      observe: async () => {
        throw new Error('observe not expected for Tier-0 scripting');
      },
      act: async (params) => ({
        executedCount: 1,
        summaries: params.actions.map((a) => a.summary),
        scriptingOutput: {
          title: 'Superspace PR #15',
          url: 'https://github.com/OskarGroth/superspace/pull/15',
          api_key: 'sk-secret-must-redact-1234567890',
        },
      }),
    };
    const controller = new DesktopAgentController({ grants, bridge, nowFn: () => now });
    const res = await controller.act('sess-script', 'default', {
      grantId: safariGrant.id,
      actions: [{ type: 'scripting', op: 'safari_current_tab', summary: 'Read active Safari tab' }],
    });
    expect(res.error).toBeUndefined();
    const parsed = JSON.parse(res.text) as {
      ok: boolean;
      scriptingOutput: { title: string; url: string; api_key: string };
      scriptingOutputs: Array<{ op: string; output: unknown }>;
    };
    expect(parsed.ok).toBe(true);
    expect(parsed.scriptingOutput).toEqual({
      title: 'Superspace PR #15',
      url: 'https://github.com/OskarGroth/superspace/pull/15',
      api_key: '[redacted]',
    });
    expect(parsed.scriptingOutputs).toHaveLength(1);
    expect(parsed.scriptingOutputs[0]?.op).toBe('safari_current_tab');

    const story = controller.storyboard.list('sess-script');
    expect(story).toHaveLength(1);
    expect(story[0]).toMatchObject({
      kind: 'observation',
      reversibility: 'none',
      appName: 'Safari',
      ok: true,
    });
    expect(story[0]?.summary).toContain('safari_current_tab');
  });

  it('enforces focus escalation Ask vs Auto/Super contract, Always-Confirm/Hard-Deny even in Super, and frameId forwarding', async () => {
    const gate = new DesktopSafetyGate();

    // Blocked in plan mode and guide posture even with allowFocusEscalation: true
    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'plan',
        grantPosture: 'app',
        allowFocusEscalation: true,
        actions: [{ type: 'request_focus_escalation', action: 'click', x: 40, y: 50, summary: 'Click Filter button' }],
      }),
    ).toThrow(/Plan permission mode/);

    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'super',
        grantPosture: 'guide',
        allowFocusEscalation: true,
        actions: [{ type: 'request_focus_escalation', action: 'click', x: 40, y: 50, summary: 'Click Filter button' }],
      }),
    ).toThrow(/guide/);

    // Blocked in Ask ('default') and acceptEdits when allowFocusEscalation is false/undefined
    for (const mode of ['default', 'acceptEdits'] as PermissionMode[]) {
      let caught: unknown;
      try {
        gate.validateAndGateActions({
          permissionMode: mode,
          grantPosture: 'app',
          allowFocusEscalation: false,
          actions: [{ type: 'request_focus_escalation', action: 'click', x: 40, y: 50, summary: 'Click Filter button' }],
        });
      } catch (err) {
        caught = err;
      }
      expect(caught).toBeInstanceOf(DesktopControlError);
      expect(caught).toMatchObject({
        status: 403,
        code: 'needs_focus_escalation_approval',
      });
    }

    // Allowed in Ask ('default') once allowFocusEscalation === true
    const askAllowed = gate.validateAndGateActions({
      permissionMode: 'default',
      grantPosture: 'app',
      allowFocusEscalation: true,
      actions: [{ type: 'request_focus_escalation', action: 'type', x: 40, y: 50, text: 'hello', summary: 'Type filter text' }],
    });
    expect(askAllowed.actions).toHaveLength(1);

    // Allowed in Auto and Super for benign actions without allowFocusEscalation
    for (const mode of ['auto', 'super'] as PermissionMode[]) {
      const allowed = gate.validateAndGateActions({
        permissionMode: mode,
        grantPosture: 'app',
        allowFocusEscalation: false,
        actions: [{ type: 'request_focus_escalation', action: 'click', x: 100, y: 200, summary: 'Click sidebar tab' }],
      });
      expect(allowed.actions).toHaveLength(1);
    }

    // STILL blocked for Always-Confirm & Hard-Deny EVEN in Super mode with allowFocusEscalation: true!
    for (const dangerous of [
      { action: { type: 'request_focus_escalation' as const, action: 'click' as const, x: 10, y: 20, summary: 'Click Submit Payment' } },
      { action: { type: 'request_focus_escalation' as const, action: 'click' as const, x: 10, y: 20, summary: 'Delete workspace' } },
      { action: { type: 'request_focus_escalation' as const, action: 'click' as const, x: 10, y: 20, summary: 'Send email now' } },
      { action: { type: 'request_focus_escalation' as const, action: 'click' as const, x: 10, y: 20, summary: 'Quit application' } },
      {
        action: { type: 'request_focus_escalation' as const, action: 'click' as const, ref: 1, summary: 'Click primary button' },
        ctx: { role: 'AXButton', name: 'Pay $49 Now' },
      },
    ]) {
      expect(() =>
        gate.validateAndGateActions({
          permissionMode: 'super',
          grantPosture: 'app',
          allowFocusEscalation: true,
          actions: [dangerous.action],
          resolveElement: () => dangerous.ctx,
        }),
      ).toThrow(/Always-Confirm/);
    }

    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'super',
        grantPosture: 'app',
        allowFocusEscalation: true,
        actions: [{ type: 'request_focus_escalation', action: 'type', ref: 2, text: 'secret', summary: 'Type into field' }],
        resolveElement: () => ({ role: 'AXSecureTextField', name: '[redacted]' }),
      }),
    ).toThrow(/Hard-denied/);

    // Bounds checks: text > 500, missing target, missing text for type
    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'auto',
        grantPosture: 'app',
        actions: [{ type: 'request_focus_escalation', action: 'type', x: 1, y: 1, text: 'x'.repeat(501), summary: 'Type too much' }],
      }),
    ).toThrow(/500/);

    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'auto',
        grantPosture: 'app',
        actions: [{ type: 'request_focus_escalation', action: 'click', summary: 'Missing coordinates and ref' }],
      }),
    ).toThrow(/valid ref or finite x and y/);

    // End-to-end controller: ref requires prior observe, forwards effectiveFrameId, and records external_action
    const grants = new DesktopGrantStore();
    const now = 1_700_000_600_000;
    const grant = grants.grant({
      sessionId: 'sess-esc',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Linear',
      bundleId: 'com.linear',
      pid: 4200,
      windowId: 91,
      now,
    });
    const seenActs: Array<{ frameId?: string; action: DesktopActionSpec }> = [];
    const bridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: now,
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (d) => d === 'mac-studio',
      listTargets: async () => [],
      observe: async (params) => ({
        fence: {
          frameId: 'fr-esc-1',
          displayTimeMs: now,
          deviceId: params.deviceId,
          pid: params.pid ?? 4200,
          windowId: params.windowId,
          axRevision: 7,
          scaleFactor: 2,
        },
        elements: [{ n: 3, role: 'AXButton', name: 'New Issue', x: 50, y: 60, w: 90, h: 28, enabled: true }],
      }),
      act: async (params) => {
        seenActs.push({ frameId: params.frameId, action: params.actions[0]! });
        return {
          executedCount: 1,
          summaries: params.actions.map((a) => a.summary),
          fence: {
            frameId: 'fr-esc-2',
            displayTimeMs: now + 50,
            deviceId: params.deviceId,
            pid: params.pid ?? 4200,
            windowId: params.windowId,
            axRevision: 8,
            scaleFactor: 2,
          },
          elements: [
            { n: 3, role: 'AXButton', name: 'New Issue', x: 50, y: 60, w: 90, h: 28, enabled: true },
            { n: 4, role: 'AXTextField', name: 'Issue Title', x: 50, y: 120, w: 220, h: 30, enabled: true },
          ],
        };
      },
    };
    const controller = new DesktopAgentController({ grants, bridge, nowFn: () => now });

    // Blocked in Ask mode before setFocusEscalation
    await expect(
      controller.act('sess-esc', 'default', {
        grantId: grant.id,
        actions: [{ type: 'request_focus_escalation', action: 'click', ref: 3, summary: 'Click New Issue' }],
      }),
    ).rejects.toMatchObject({ status: 403, code: 'needs_focus_escalation_approval' });

    // Upgrade grant via human-only setFocusEscalation
    const updated = grants.setFocusEscalation(grant.id, true, now);
    expect(updated?.allowFocusEscalation).toBe(true);

    // Still fails closed with 409 / stale_target until desktop_observe populates frameId for ref
    await expect(
      controller.act('sess-esc', 'default', {
        grantId: grant.id,
        actions: [{ type: 'request_focus_escalation', action: 'click', ref: 3, summary: 'Click New Issue' }],
      }),
    ).rejects.toMatchObject({ status: 409, code: 'stale_target' });

    await controller.observe('sess-esc', { grantId: grant.id });
    const actRes = await controller.act('sess-esc', 'default', {
      grantId: grant.id,
      actions: [{ type: 'request_focus_escalation', action: 'click', ref: 3, summary: 'Click New Issue' }],
    });
    expect(actRes.error).toBeUndefined();
    expect(seenActs).toHaveLength(1);
    expect(seenActs[0]?.frameId).toBe('fr-esc-1');

    const story = controller.storyboard.list('sess-esc');
    expect(story).toHaveLength(2);
    expect(story[0]).toMatchObject({ kind: 'observation', reversibility: 'none', frameId: 'fr-esc-1', ok: true });
    expect(story[1]).toMatchObject({
      kind: 'external_action',
      reversibility: 'irreversible_external',
      frameId: 'fr-esc-2',
      ok: true,
    });
    expect(story[1]?.axDiffSummary).toContain('+1 added, -0 removed');
    expect(story[1]?.axDiffSummary).toContain('+Issue Title');
  });

  it('maintains bounded honest storyboard ring, scrubbed AX diff summaries, and zero binary image bytes', async () => {
    // 1. Ring buffer caps at 50 entries per session and clears cleanly
    const store = new DesktopStoryboardStore();
    for (let i = 0; i < MAX_STORYBOARD_ENTRIES_PER_SESSION + 10; i++) {
      store.record({
        sessionId: 'sess-ring',
        grantId: 'dgrant-1',
        at: 1_700_000_000_000 + i,
        kind: i % 2 === 0 ? 'observation' : 'external_action',
        reversibility: i % 2 === 0 ? 'none' : 'irreversible_external',
        appName: 'Notes',
        summary: `Step ${i}`,
        ok: true,
      });
    }
    const entries = store.list('sess-ring');
    expect(entries).toHaveLength(MAX_STORYBOARD_ENTRIES_PER_SESSION);
    expect(entries[0]?.summary).toBe('Step 10');
    expect(entries[entries.length - 1]?.summary).toBe(`Step ${MAX_STORYBOARD_ENTRIES_PER_SESSION + 9}`);
    store.clear('sess-ring');
    expect(store.list('sess-ring')).toHaveLength(0);

    // 2. computeAxDiffSummary redacts secrets, caps at 5 labels and <= 240 chars
    const prevEls: DesktopElementRef[] = [
      { n: 1, role: 'AXButton', name: 'Draft', x: 0, y: 0, w: 50, h: 20 },
      { n: 2, role: 'AXStaticText', name: 'Old Item', x: 0, y: 20, w: 80, h: 20 },
    ];
    const nextEls: DesktopElementRef[] = [
      { n: 1, role: 'AXButton', name: 'Draft', x: 0, y: 0, w: 50, h: 20 },
      { n: 2, role: 'AXStaticText', name: 'API_KEY=sk-1234567890abcdef1234567890', x: 0, y: 20, w: 80, h: 20 },
      { n: 3, role: 'AXSecureTextField', name: 'my-super-password', x: 0, y: 40, w: 80, h: 20 },
      { n: 4, role: 'AXButton', name: 'Label Three', x: 0, y: 60, w: 80, h: 20 },
      { n: 5, role: 'AXButton', name: 'Label Four', x: 0, y: 80, w: 80, h: 20 },
      { n: 6, role: 'AXButton', name: 'Label Five', x: 0, y: 100, w: 80, h: 20 },
      { n: 7, role: 'AXButton', name: 'Label Six Should Be Capped', x: 0, y: 120, w: 80, h: 20 },
    ];
    const diff = computeAxDiffSummary(prevEls, nextEls);
    expect(diff).toBeDefined();
    expect(diff!.length).toBeLessThanOrEqual(240);
    expect(diff).toContain('+6 added, -1 removed');
    expect(diff).not.toContain('sk-1234567890abcdef1234567890');
    expect(diff).not.toContain('my-super-password');
    expect(diff).not.toContain('Label Six Should Be Capped');

    // 3. Consecutive observe + act distinguish observation vs external_action and store zero binary bytes
    const grants = new DesktopGrantStore();
    let now = 1_700_000_700_000;
    const g = grants.grant({
      sessionId: 'sess-story',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Notes',
      bundleId: 'com.apple.Notes',
      pid: 5100,
      windowId: 12,
      now,
    });
    let obsCount = 0;
    const bridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: now,
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (d) => d === 'mac-studio',
      listTargets: async () => [],
      observe: async (params) => {
        obsCount += 1;
        return {
          fence: {
            frameId: `fr-story-${obsCount}`,
            displayTimeMs: now,
            deviceId: params.deviceId,
            pid: params.pid ?? 5100,
            windowId: params.windowId,
            axRevision: obsCount,
            scaleFactor: 2,
          },
          elements:
            obsCount === 1
              ? [{ n: 1, role: 'AXButton', name: 'New Note', x: 10, y: 10, w: 80, h: 24 }]
              : [
                  { n: 1, role: 'AXButton', name: 'New Note', x: 10, y: 10, w: 80, h: 24 },
                  { n: 2, role: 'AXStaticText', name: 'Saved Banner', x: 10, y: 40, w: 120, h: 24 },
                ],
          image: { mimeType: 'image/png', data: PNG_B64, frameId: `fr-story-${obsCount}`, width: 800, height: 600 },
        };
      },
      act: async (params) => ({
        executedCount: 1,
        summaries: params.actions.map((a) => a.summary),
        assertionPassed: true,
        image: { mimeType: 'image/png', data: PNG_B64, width: 800, height: 600 },
      }),
    };
    const controller = new DesktopAgentController({ grants, bridge, nowFn: () => now });
    await controller.observe('sess-story', { grantId: g.id });
    now += 100;
    await controller.act('sess-story', 'default', {
      grantId: g.id,
      actions: [
        { type: 'callout', kind: 'ring', x: 20, y: 20, summary: 'Highlight New Note' },
        { type: 'el_press', ref: 1, summary: 'Click New Note' },
        { type: 'assert_text', contains: 'New Note', summary: 'Verify note text' },
      ],
    });
    now += 100;
    await controller.observe('sess-story', { grantId: g.id });

    const story = controller.storyboard.list('sess-story');
    expect(story.map((e) => [e.kind, e.reversibility, e.ok])).toEqual([
      ['observation', 'none', true],
      ['observation', 'none', true], // callout
      ['external_action', 'irreversible_external', true], // el_press
      ['observation', 'none', true], // assert_text
      ['observation', 'none', true], // second observe
    ]);
    expect(story[4]?.axDiffSummary).toContain('+1 added, -0 removed (+Saved Banner)');
    // Zero binary image bytes stored anywhere in storyboard or review evidence!
    expect(JSON.stringify(story)).not.toContain(PNG_B64);
    const evidence = controller.getReviewEvidence('sess-story');
    expect(evidence.entries).toHaveLength(5);
    expect(JSON.stringify(evidence)).not.toContain(PNG_B64);

    // 4. clearSession cleans up storyboard records and cached elements for that session only
    controller.clearSession('sess-story');
    expect(controller.storyboard.list('sess-story')).toHaveLength(0);
    expect(controller.getReviewEvidence('sess-story').entries).toHaveLength(0);
  });

  it('enforces tight scriptingOutput contract, deep recursive secret redaction, and rejects unbounded/invalid payloads', () => {
    // Plain string with Bearer token & URL credentials
    expect(
      sanitizeScriptingOutput('Tab https://alice:hunter2@example.com/app Bearer supersecretbearer12345'),
    ).toBe('Tab https://[redacted]@example.com/app [redacted]');

    // Array of strings (e.g. finder_selection) with embedded sk- key
    expect(
      sanitizeScriptingOutput(['/Users/oskar/notes.md', 'sk-1234567890abcdef1234567890']),
    ).toEqual(['/Users/oskar/notes.md', '[redacted]']);

    // Shallow object with array of shallow records (e.g. notes_list / calendar_today)
    const sanitizedNotes = sanitizeScriptingOutput({
      source: 'Notes',
      items: [
        {
          title: 'Sprint Plan ghp_1234567890abcdef1234567890',
          api_key: 'plain-key-should-redact',
          pinned: true,
          count: 3,
        },
      ],
    });
    expect(sanitizedNotes).toEqual({
      source: 'Notes',
      items: [
        {
          title: 'Sprint Plan [redacted]',
          api_key: '[redacted]',
          pinned: true,
          count: 3,
        },
      ],
    });

    // Rejects deeply nested objects, non-finite numbers, oversized arrays, and oversized byte payloads
    expect(() => sanitizeScriptingOutput({ a: { nested: { deep: 'bad' } } })).toThrow(DesktopControlError);
    expect(() => sanitizeScriptingOutput({ bad: Number.NaN })).toThrow(DesktopControlError);
    expect(() => sanitizeScriptingOutput(Array.from({ length: 101 }, (_, i) => `item-${i}`))).toThrow(
      DesktopControlError,
    );
    expect(() =>
      sanitizeScriptingOutput(
        Array.from({ length: 20 }, () => 'x'.repeat(Math.ceil(MAX_SCRIPTING_OUTPUT_BYTES / 10))),
      ),
    ).toThrow(DesktopControlError);
  });

  it('sets PendingRequest.requiresBiometric for irreversible/Always-Confirm desktop approvals and binds it into revision', () => {
    const s = initialStreamState();
    const now = 1_700_000_800_000;

    // 1. Irreversible external desktop_act permission sets requiresBiometric: true
    reduceStreamLine(s, {
      t: now,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-bio-1',
        request: {
          subtype: 'can_use_tool',
          tool_name: 'mcp__superspace__desktop_act',
          input: {
            grantId: 'dgrant-1',
            actions: [{ type: 'request_focus_escalation', action: 'click', x: 10, y: 20, summary: 'Click Filter' }],
          },
        },
      },
    });
    const req1 = publicStreamState(s).pending.find((p) => p.requestId === 'req-bio-1');
    expect(req1).toBeDefined();
    expect(req1?.requiresBiometric).toBe(true);
    expect(JSON.parse(JSON.stringify(req1))).toMatchObject({ requiresBiometric: true });

    // Revision hash changes when requiresBiometric flips
    const revTrue = pendingRequestRevision(s.runnerIncarnation, { ...req1!, requiresBiometric: true });
    const revFalse = pendingRequestRevision(s.runnerIncarnation, { ...req1!, requiresBiometric: false });
    expect(revTrue).not.toBe(revFalse);
    expect(req1?.revision).toBe(revTrue);

    // 2. Non-destructive read-only scripting action does NOT require biometric
    reduceStreamLine(s, {
      t: now + 10,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-bio-2',
        request: {
          subtype: 'can_use_tool',
          tool_name: 'mcp__superspace__desktop_act',
          input: {
            grantId: 'dgrant-1',
            actions: [{ type: 'scripting', op: 'safari_current_tab', summary: 'Read current tab' }],
          },
        },
      },
    });
    const req2 = publicStreamState(s).pending.find((p) => p.requestId === 'req-bio-2');
    expect(req2).toBeDefined();
    expect(req2?.requiresBiometric).toBeUndefined();
    expect(pendingRequiresBiometric(req2!)).toBe(false);

    // 3. Explicit requires_biometric flag or desktop grant escalation sets requiresBiometric: true
    reduceStreamLine(s, {
      t: now + 20,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-bio-3',
        request: {
          subtype: 'can_use_tool',
          tool_name: 'desktop_grant_escalation',
          requires_biometric: true,
          input: { grantId: 'dgrant-1', allowFocusEscalation: true },
        },
      },
    });
    const req3 = publicStreamState(s).pending.find((p) => p.requestId === 'req-bio-3');
    expect(req3?.requiresBiometric).toBe(true);
  });
});

describe('Embodied Desktop Phase 3: Desktop Posture, PhysicalPointerLease, Depth-1 Delegation & Deictic/Yield', () => {
  it('enforces allowDesktopMode default true, explicit opt-out, Desktop posture grants, and auto-revocation on disable', () => {
    const defaultStore = new DesktopGrantStore();
    expect(defaultStore.isDesktopModeAllowed()).toBe(true);
    expect(defaultStore.getSettings()).toEqual({ allowDesktopMode: true, mlxPointerEnabled: false });

    const store = new DesktopGrantStore({ allowDesktopMode: false });
    const t0 = 1_700_001_000_000;

    expect(store.isDesktopModeAllowed()).toBe(false);
    expect(store.getSettings()).toEqual({ allowDesktopMode: false, mlxPointerEnabled: false });

    // Rejected while disabled (403 / desktop_mode_disabled)
    expect(() =>
      store.grant({
        sessionId: 'sess-d1',
        deviceId: 'mac-studio',
        posture: 'desktop',
        now: t0,
      }),
    ).toThrow(expect.objectContaining({ status: 403, code: 'desktop_mode_disabled' }));

    // Enable host-level opt-in
    expect(store.setAllowDesktopMode(true, t0)).toEqual({ allowDesktopMode: true, mlxPointerEnabled: false });

    // Denylist STILL applies even for Desktop posture!
    expect(() =>
      store.grant({
        sessionId: 'sess-d1',
        deviceId: 'mac-studio',
        posture: 'desktop',
        appName: '1Password',
        bundleId: 'com.1password.1password',
        now: t0,
      }),
    ).toThrow(expect.objectContaining({ status: 403, code: 'denied_target' }));

    // desktop + delegatable: true ALWAYS rejected with 400 / desktop_not_delegatable
    expect(() =>
      store.grant({
        sessionId: 'sess-d1',
        deviceId: 'mac-studio',
        posture: 'desktop',
        delegatable: true,
        now: t0,
      }),
    ).toThrow(expect.objectContaining({ status: 400, code: 'desktop_not_delegatable' }));

    // Valid time-bounded Desktop grant succeeds
    const g = store.grant({
      sessionId: 'sess-d1',
      deviceId: 'mac-studio',
      posture: 'desktop',
      now: t0,
    });
    expect(g.posture).toBe('desktop');
    expect(g.appName).toBe('Desktop');
    expect(store.assertGrantById(g.id, 'sess-d1', t0 + 1000).id).toBe(g.id);

    // Toggling delegatable: true on existing desktop grant also rejected with 400 / desktop_not_delegatable
    expect(() => store.setDelegatable(g.id, true, t0 + 1000)).toThrow(
      expect.objectContaining({ status: 400, code: 'desktop_not_delegatable' }),
    );

    // Acquiring pointer lease succeeds, then disabling allowDesktopMode immediately revokes desktop grant & releases lease
    const lease = store.acquirePointerLease('mac-studio', 'sess-d1', g.id, 30_000, t0 + 1000);
    expect(lease.sessionId).toBe('sess-d1');
    expect(store.setAllowDesktopMode(false, t0 + 2000)).toEqual({ allowDesktopMode: false, mlxPointerEnabled: false });
    expect(store.getPointerLease('mac-studio', t0 + 2001)).toBeUndefined();
    expect(() => store.assertGrantById(g.id, 'sess-d1', t0 + 2001)).toThrow(DesktopControlError);
  });

  it('enforces exclusive per-device PhysicalPointerLease mutex and auto-releases on revoke, expiry, session revoke, and emergency stop', async () => {
    const store = new DesktopGrantStore({ allowDesktopMode: true });
    let now = 1_700_001_100_000;

    const g1 = store.grant({ sessionId: 'sess-1', deviceId: 'mac-studio', posture: 'desktop', ttlMs: 60_000, now });
    const g2 = store.grant({ sessionId: 'sess-2', deviceId: 'mac-studio', posture: 'desktop', ttlMs: 60_000, now });
    const gOtherDevice = store.grant({
      sessionId: 'sess-2',
      deviceId: 'mac-laptop',
      posture: 'desktop',
      ttlMs: 60_000,
      now,
    });

    // Session 1 acquires lease on mac-studio
    const lease1 = store.acquirePointerLease('mac-studio', 'sess-1', g1.id, 20_000, now);
    expect(lease1).toMatchObject({ deviceId: 'mac-studio', sessionId: 'sess-1', grantId: g1.id });
    expect(store.assertPointerLease('mac-studio', 'sess-1', g1.id, now + 500).grantId).toBe(g1.id);

    // Session 2 trying to acquire lease on mac-studio fails closed with 409 / pointer_lease_busy
    expect(() => store.acquirePointerLease('mac-studio', 'sess-2', g2.id, 20_000, now + 500)).toThrow(
      expect.objectContaining({ status: 409, code: 'pointer_lease_busy' }),
    );
    expect(() => store.assertPointerLease('mac-studio', 'sess-2', g2.id, now + 500)).toThrow(
      expect.objectContaining({ status: 409, code: 'pointer_lease_busy' }),
    );

    // Separate device (mac-laptop) acquires independently with zero contention
    const laptopLease = store.acquirePointerLease('mac-laptop', 'sess-2', gOtherDevice.id, 20_000, now + 500);
    expect(laptopLease.deviceId).toBe('mac-laptop');

    // Controller-level mutual exclusion: session 2 Desktop act fails closed with 409 / pointer_lease_busy
    const executed: string[] = [];
    let releaseLeaseAfterStep1 = false;
    const bridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: now,
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (d) => d === 'mac-studio' || d === 'mac-laptop',
      listTargets: async () => [],
      observe: async (params) => ({
        fence: {
          frameId: 'fr-d-1',
          displayTimeMs: now,
          deviceId: params.deviceId,
          pid: 1,
          axRevision: 1,
          scaleFactor: 2,
        },
        elements: [],
      }),
      act: async (params) => {
        executed.push(params.actions[0]!.summary);
        if (releaseLeaseAfterStep1) {
          store.releasePointerLease(params.deviceId);
        }
        return {
          executedCount: 1,
          summaries: params.actions.map((a) => a.summary),
        };
      },
    };
    const controller = new DesktopAgentController({ grants: store, bridge, nowFn: () => now });

    await expect(
      controller.act('sess-2', 'auto', {
        grantId: g2.id,
        actions: [{ type: 'move', x: 100, y: 200, paced: true, summary: 'Move pointer to toolbar' }],
      }),
    ).rejects.toMatchObject({ status: 409, code: 'pointer_lease_busy' });
    expect(executed).toHaveLength(0);

    // Revoking g1 automatically releases mac-studio lease -> session 2 can now acquire & act
    expect(store.revoke(g1.id, now + 1000)).toBe(true);
    expect(store.getPointerLease('mac-studio', now + 1001)).toBeUndefined();

    const ok2 = await controller.act('sess-2', 'auto', {
      grantId: g2.id,
      actions: [{ type: 'move', x: 120, y: 240, paced: true, summary: 'Move pointer to sidebar' }],
    });
    expect(ok2.error).toBeUndefined();
    expect(store.getPointerLease('mac-studio', now + 1001)?.sessionId).toBe('sess-2');

    // Mid-batch human emergency lease release aborts step 2!
    executed.length = 0;
    releaseLeaseAfterStep1 = true;
    await expect(
      controller.act('sess-2', 'auto', {
        grantId: g2.id,
        actions: [
          { type: 'move', x: 10, y: 10, summary: 'Step 1 move' },
          { type: 'click', x: 10, y: 10, summary: 'Step 2 should abort after lease release' },
        ],
      }),
    ).rejects.toMatchObject({ status: 409, code: 'pointer_lease_missing' });
    expect(executed).toEqual(['Step 1 move']);
    releaseLeaseAfterStep1 = false;

    // Lease auto-releases on revokeSession and revokeAll and expiry
    const g3 = store.grant({ sessionId: 'sess-3', deviceId: 'mac-studio', posture: 'desktop', ttlMs: 60_000, now });
    store.acquirePointerLease('mac-studio', 'sess-3', g3.id, 10_000, now);
    expect(store.getPointerLease('mac-studio', now + 10_000)).toBeUndefined(); // expired!
    store.acquirePointerLease('mac-studio', 'sess-3', g3.id, 30_000, now);
    store.revokeSession('sess-3', now + 100);
    expect(store.getPointerLease('mac-studio', now + 101)).toBeUndefined();

    const g4 = store.grant({ sessionId: 'sess-4', deviceId: 'mac-studio', posture: 'desktop', ttlMs: 60_000, now });
    store.acquirePointerLease('mac-studio', 'sess-4', g4.id, 30_000, now);
    store.revokeAll(now + 200);
    expect(store.listPointerLeases(now + 201)).toHaveLength(0);
  });

  it('validates and classifies all 9 Phase 3 Desktop actions, rejects raw HID in app/guide, and never bypasses Always-Confirm under super', () => {
    // 1. Valid 8 non-confirm Phase 3 Desktop actions pass in a single batch (up to 10 steps)
    const benignDesktopBatch = [
      { type: 'move', x: 100, y: 120, paced: true, summary: 'Glide pointer to canvas' },
      { type: 'click', x: 100, y: 120, button: 'left', modifiers: ['shift'], paced: true, summary: 'Select layer' },
      { type: 'double', x: 140, y: 160, modifiers: ['opt'], paced: true, summary: 'Open layer inspector' },
      { type: 'drag', fromX: 140, fromY: 160, toX: 280, toY: 160, durationMs: 350, summary: 'Resize panel width' },
      { type: 'type', text: 'Sprint Notes', paced: true, summary: 'Type heading label' },
      { type: 'press', key: 'tab', modifiers: ['shift'], summary: 'Move focus to previous field' },
      { type: 'hold', key: 'shift', summary: 'Hold shift key for multi-select' },
      { type: 'release', key: 'shift', summary: 'Release shift key' },
      { type: 'release', releaseAll: true, summary: 'Release all held inputs' },
      { type: 'press', key: 'return', summary: 'Insert newline in draft notes' },
    ];
    const validated = validateAndClassifyDesktopActions({
      permissionMode: 'super',
      grantPosture: 'desktop',
      allowDesktopMode: true,
      actions: benignDesktopBatch,
    });
    expect(validated.effectivePosture).toBe('desktop');
    expect(validated.actions).toHaveLength(10);

    // 2. Desktop posture fails closed if allowDesktopMode !== true
    expect(() =>
      validateAndClassifyDesktopActions({
        permissionMode: 'super',
        grantPosture: 'desktop',
        allowDesktopMode: false,
        actions: [{ type: 'move', x: 10, y: 10, summary: 'Move pointer' }],
      }),
    ).toThrow(expect.objectContaining({ status: 403, code: 'desktop_mode_disabled' }));

    // 3. ALL 9 raw HID Desktop actions are rejected with 403 / desktop_posture_required in 'app', 'guide', and 'plan'-capped 'desktop'
    const allNineRawActions: unknown[] = [
      { type: 'move', x: 10, y: 10, summary: 'Move pointer' },
      { type: 'click', x: 10, y: 10, summary: 'Click point' },
      { type: 'double', x: 10, y: 10, summary: 'Double click point' },
      { type: 'drag', fromX: 10, fromY: 10, toX: 40, toY: 40, summary: 'Drag card' },
      { type: 'type', text: 'hello', summary: 'Type hello' },
      { type: 'press', key: 'a', summary: 'Press a' },
      { type: 'hold', button: 'left', x: 10, y: 10, summary: 'Hold mouse button' },
      { type: 'release', releaseAll: true, summary: 'Release all inputs' },
      { type: 'confirm', prompt: 'Proceed with export?', summary: 'Ask user to confirm export' },
    ];
    for (const action of allNineRawActions) {
      expect(() =>
        validateAndClassifyDesktopActions({
          permissionMode: 'super',
          grantPosture: 'app',
          allowDesktopMode: true,
          actions: [action],
        }),
      ).toThrow(expect.objectContaining({ status: 403, code: 'desktop_posture_required' }));

      expect(() =>
        validateAndClassifyDesktopActions({
          permissionMode: 'super',
          grantPosture: 'guide',
          allowDesktopMode: true,
          actions: [action],
        }),
      ).toThrow(expect.objectContaining({ status: 403, code: 'desktop_posture_required' }));

      // Plan mode caps even a 'desktop' grant to 'guide'
      expect(() =>
        validateAndClassifyDesktopActions({
          permissionMode: 'plan',
          grantPosture: 'desktop',
          allowDesktopMode: true,
          actions: [action],
        }),
      ).toThrow(expect.objectContaining({ status: 403, code: 'desktop_posture_required' }));
    }

    // 4. Key allowlist & argument validation
    expect(() =>
      validateAndClassifyDesktopActions({
        permissionMode: 'super',
        grantPosture: 'desktop',
        allowDesktopMode: true,
        actions: [{ type: 'press', key: 'power', summary: 'Press unsafe power key' }],
      }),
    ).toThrow(expect.objectContaining({ status: 400, code: 'unsupported_key' }));

    expect(() =>
      validateAndClassifyDesktopActions({
        permissionMode: 'super',
        grantPosture: 'desktop',
        allowDesktopMode: true,
        actions: [{ type: 'press', key: 'a', modifiers: ['hyper'], summary: 'Invalid modifier' }],
      }),
    ).toThrow(expect.objectContaining({ status: 400 }));

    expect(() =>
      validateAndClassifyDesktopActions({
        permissionMode: 'super',
        grantPosture: 'desktop',
        allowDesktopMode: true,
        actions: [{ type: 'hold', summary: 'Hold nothing' }],
      }),
    ).toThrow(expect.objectContaining({ status: 400 }));

    expect(() =>
      validateAndClassifyDesktopActions({
        permissionMode: 'super',
        grantPosture: 'desktop',
        allowDesktopMode: true,
        actions: [{ type: 'release', summary: 'Release nothing' }],
      }),
    ).toThrow(expect.objectContaining({ status: 400 }));

    expect(() =>
      validateAndClassifyDesktopActions({
        permissionMode: 'super',
        grantPosture: 'desktop',
        allowDesktopMode: true,
        actions: [{ type: 'type', text: 'z'.repeat(501), summary: 'Oversized raw type' }],
      }),
    ).toThrow(/500/);

    // 5. Always-Confirm & Hard-Deny NEVER bypassed under 'super'!
    const alwaysConfirmDesktopActions: unknown[] = [
      { type: 'confirm', prompt: 'Publish release v2.0?', summary: 'Confirm release publish' },
      { type: 'press', key: 'q', modifiers: ['cmd'], summary: 'Close app' },
      { type: 'press', key: 'backspace', modifiers: ['cmd'], summary: 'Remove selected file' },
      { type: 'press', key: 'delete', modifiers: ['cmd'], summary: 'Remove selected row' },
      { type: 'press', key: 'enter', modifiers: ['cmd'], summary: 'Submit draft reply' },
      { type: 'press', key: 'return', modifiers: ['cmd'], summary: 'Submit message' },
      { type: 'press', key: 'escape', modifiers: ['cmd', 'opt'], summary: 'Open force quit' },
      { type: 'press', key: 'return', summary: 'Confirm dialog to overwrite production file' },
      { type: 'click', x: 50, y: 50, summary: 'Click Pay Now button' },
      { type: 'drag', fromX: 10, fromY: 10, toX: 80, toY: 80, summary: 'Drag item to Delete bin' },
    ];
    for (const action of alwaysConfirmDesktopActions) {
      expect(() =>
        validateAndClassifyDesktopActions({
          permissionMode: 'super',
          grantPosture: 'desktop',
          allowDesktopMode: true,
          actions: [action],
        }),
      ).toThrow(expect.objectContaining({ status: 403, code: 'always_confirm' }));
    }

    const hardDenyDesktopActions: unknown[] = [
      { type: 'press', key: 'q', modifiers: ['cmd', 'ctrl'], summary: 'Shortcut combo' },
      { type: 'press', key: 'q', modifiers: ['cmd', 'shift'], summary: 'Shortcut combo' },
      { type: 'type', text: 'hunter2', summary: 'Type sudo password into prompt' },
      { type: 'click', x: 100, y: 100, summary: 'Click Allow Accessibility in System Settings' },
    ];
    for (const action of hardDenyDesktopActions) {
      expect(() =>
        validateAndClassifyDesktopActions({
          permissionMode: 'super',
          grantPosture: 'desktop',
          allowDesktopMode: true,
          actions: [action],
        }),
      ).toThrow(expect.objectContaining({ status: 403, code: 'hard_deny' }));
    }
  });

  it('enforces depth-1 App-capped delegatable sub-grants, grandchild rejection, permission-rank cap, cascade revoke, and dynamic tool exposure', async () => {
    let now = 1_700_001_200_000;
    const lineageMap = new Map<string, { parentSessionId?: string; permissionMode: PermissionMode }>([
      ['parent', { permissionMode: 'default' }],
      ['child', { parentSessionId: 'parent', permissionMode: 'super' }],
      ['grandchild', { parentSessionId: 'child', permissionMode: 'super' }],
      ['unrelated', { permissionMode: 'super' }],
    ]);
    const store = new DesktopGrantStore({
      allowDesktopMode: true,
      resolveSessionLineage: (sid) => lineageMap.get(sid) ?? null,
    });

    // Non-delegatable grant is NOT visible to child
    const nonDelegatable = store.grant({
      sessionId: 'parent',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Safari',
      bundleId: 'com.apple.Safari',
      pid: 300,
      windowId: 10,
      now,
    });
    expect(store.list('child', now)).toHaveLength(0);
    expect(hasDesktopToolAccess('child', store, now)).toBe(false);
    expect(() => store.assertGrantById(nonDelegatable.id, 'child', now)).toThrow(
      expect.objectContaining({ status: 403, code: 'grant_invalid' }),
    );

    // Delegatable App grant IS visible to direct child (marked delegatedFromSessionId), NEVER to grandchild or unrelated
    const delegatable = store.grant({
      sessionId: 'parent',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Notes',
      bundleId: 'com.apple.Notes',
      pid: 400,
      windowId: 20,
      delegatable: true,
      now,
    });

    const childGrants = store.list('child', now);
    expect(childGrants).toHaveLength(1);
    expect(childGrants[0]).toMatchObject({
      id: delegatable.id,
      sessionId: 'parent',
      delegatedFromSessionId: 'parent',
      delegatable: true,
    });

    // Dynamic tool exposure helper reflects depth-1 child access and hides desktop tools for grandchild / unrelated
    expect(hasDesktopToolAccess('parent', store, now)).toBe(true);
    expect(hasDesktopToolAccess('child', store, now)).toBe(true);
    expect(hasDesktopToolAccess('grandchild', store, now)).toBe(false);
    expect(hasDesktopToolAccess('unrelated', store, now)).toBe(false);

    const hiddenSpecs = getToolSpecsForSession({ includeDesktopTools: false });
    expect(hiddenSpecs.some((t) => t.name.startsWith('desktop_'))).toBe(false);
    const exposedSpecs = getToolSpecsForSession({ includeDesktopTools: true });
    expect(exposedSpecs.filter((t) => t.name.startsWith('desktop_'))).toHaveLength(5);

    const hiddenMcp = superspaceTools(async () => ({ text: 'ok' }), { includeDesktopTools: false });
    const hiddenRegistered = (hiddenMcp.instance as unknown as { _registeredTools: Record<string, unknown> })._registeredTools;
    expect(hiddenRegistered['desktop_targets']).toBeUndefined();
    expect(hiddenRegistered['desktop_observe']).toBeUndefined();
    expect(hiddenRegistered['desktop_act']).toBeUndefined();
    expect(hiddenRegistered['desktop_point']).toBeUndefined();
    expect(hiddenRegistered['desktop_request_grant']).toBeUndefined();

    // Grandchild (depth = 2) is NEVER authorized!
    expect(store.list('grandchild', now)).toHaveLength(0);
    expect(() => store.assertGrantById(delegatable.id, 'grandchild', now)).toThrow(
      expect.objectContaining({ status: 403, code: 'grant_invalid' }),
    );

    // Controller integration: desktop_targets marks delegatedFromSessionId, child observes & acts under parent permission cap!
    const bridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: now,
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (d) => d === 'mac-studio',
      listTargets: async () => [
        { deviceId: 'mac-studio', appName: 'Notes', bundleId: 'com.apple.Notes', pid: 400, windowId: 20, windowTitle: 'Draft' },
      ],
      observe: async (params) => ({
        fence: {
          frameId: 'fr-del-1',
          displayTimeMs: now,
          deviceId: params.deviceId,
          pid: params.pid ?? 400,
          windowId: params.windowId,
          axRevision: 1,
          scaleFactor: 2,
        },
        elements: [{ n: 1, role: 'AXButton', name: 'Filter', x: 10, y: 10, w: 60, h: 24, enabled: true }],
      }),
      act: async (params) => ({
        executedCount: 1,
        summaries: params.actions.map((a) => a.summary),
        fence: {
          frameId: 'fr-del-2',
          displayTimeMs: now + 10,
          deviceId: params.deviceId,
          pid: params.pid ?? 400,
          windowId: params.windowId,
          axRevision: 2,
          scaleFactor: 2,
        },
        elements: [{ n: 1, role: 'AXButton', name: 'Filter', x: 10, y: 10, w: 60, h: 24, enabled: true }],
      }),
    };
    const controller = new DesktopAgentController({ grants: store, bridge, nowFn: () => now });

    const childTargets = await controller.targets('child');
    expect(childTargets.targets[0]).toMatchObject({
      granted: true,
      grantId: delegatable.id,
      delegatedFromSessionId: 'parent',
    });

    await controller.observe('child', { grantId: delegatable.id });

    // Permission-rank cap #1: parent is 'default' (Ask), child claims 'super' -> capped at 'default'!
    // Therefore request_focus_escalation without allowFocusEscalation MUST fail closed!
    await expect(
      controller.act('child', 'super', {
        grantId: delegatable.id,
        actions: [{ type: 'request_focus_escalation', action: 'click', ref: 1, summary: 'Click Filter via focus escalation' }],
      }),
    ).rejects.toMatchObject({ status: 403, code: 'needs_focus_escalation_approval' });

    // Benign AX el_press works for child under 'default' cap
    const childActOk = await controller.act('child', 'super', {
      grantId: delegatable.id,
      actions: [{ type: 'el_press', ref: 1, summary: 'Click Filter button' }],
    });
    expect(childActOk.error).toBeUndefined();
    expect(JSON.parse(childActOk.text)).toMatchObject({
      ok: true,
      delegatedFromSessionId: 'parent',
    });

    // Permission-rank cap #2: downgrade parent to 'plan' -> child (still claiming 'super') is capped at 'guide'!
    lineageMap.set('parent', { permissionMode: 'plan' });
    await expect(
      controller.act('child', 'super', {
        grantId: delegatable.id,
        actions: [{ type: 'el_press', ref: 1, summary: 'Click Filter while parent is in Plan' }],
      }),
    ).rejects.toMatchObject({ status: 403, code: 'plan_caps_guide' });

    // Cascade revocation: revoking parent grant immediately invalidates child access!
    lineageMap.set('parent', { permissionMode: 'auto' });
    store.revoke(delegatable.id, now + 500);
    expect(store.list('child', now + 501)).toHaveLength(0);
    await expect(
      controller.observe('child', { grantId: delegatable.id }),
    ).rejects.toMatchObject({ status: 403, code: 'grant_invalid' });
  });

  it('forwards sanitized/redacted deicticContext & physicalYielded over the bridge, strips secrets/data URIs, and releases pointer lease on yield', async () => {
    // Unit check on sanitizeDeicticContext
    const cleanDeictic = sanitizeDeicticContext({
      inkRevision: 7,
      pointerX: 412.5,
      pointerY: 288,
      elementSummary:
        'Button Bearer supersecrettoken12345 data:image/png;base64,iVBORw0KGgo= API_KEY=sk-1234567890abcdef1234567890',
      imageBase64: PNG_B64, // unknown field MUST be stripped
    });
    expect(cleanDeictic).toEqual({
      inkRevision: 7,
      pointerX: 412.5,
      pointerY: 288,
      elementSummary: 'Button [redacted] [image_omitted] API_KEY=[redacted]',
    });
    expect(JSON.stringify(cleanDeictic)).not.toContain('supersecrettoken12345');
    expect(JSON.stringify(cleanDeictic)).not.toContain('sk-1234567890abcdef1234567890');
    expect(JSON.stringify(cleanDeictic)).not.toContain(PNG_B64);

    // Controller integration: physicalYielded on step 1 releases pointer lease and stops step 2!
    const now = 1_700_001_300_000;
    const store = new DesktopGrantStore({ allowDesktopMode: true });
    const g = store.grant({ sessionId: 'sess-yield', deviceId: 'mac-studio', posture: 'desktop', now });
    const dispatched: string[] = [];

    const bridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: now,
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (d) => d === 'mac-studio',
      listTargets: async () => [],
      observe: async (params) => ({
        fence: {
          frameId: 'fr-y-1',
          displayTimeMs: now,
          deviceId: params.deviceId,
          pid: 1,
          axRevision: 1,
          inkRevision: 3,
          scaleFactor: 2,
        },
        elements: [],
        deicticContext: {
          inkRevision: 3,
          pointerX: 120,
          pointerY: 240,
          elementSummary: 'Circled slider https://user:secretpass@internal.local/api',
        },
        physicalYielded: false,
      }),
      act: async (params) => {
        dispatched.push(params.actions[0]!.summary);
        return {
          ok: true,
          executedCount: 1,
          summaries: params.actions.map((a) => a.summary),
          physicalYielded: true,
          yieldCooldownMs: 2500,
          deicticContext: {
            inkRevision: 4,
            pointerX: 500,
            pointerY: 300,
            elementSummary: 'User moved mouse near ghp_1234567890abcdef1234567890',
          },
        };
      },
    };

    const controller = new DesktopAgentController({ grants: store, bridge, nowFn: () => now });
    const obs = await controller.observe('sess-yield', { grantId: g.id });
    const parsedObs = JSON.parse(obs.text) as { deicticContext?: { elementSummary?: string; inkRevision?: number }; fence: { inkRevision?: number } };
    expect(parsedObs.fence.inkRevision).toBe(3);
    expect(parsedObs.deicticContext?.inkRevision).toBe(3);
    expect(parsedObs.deicticContext?.elementSummary).toBe('Circled slider https://[redacted]@internal.local/api');

    const actRes = await controller.act('sess-yield', 'auto', {
      grantId: g.id,
      actions: [
        { type: 'move', x: 100, y: 100, paced: true, summary: 'Step 1 move' },
        { type: 'click', x: 100, y: 100, summary: 'Step 2 must not execute after yield' },
      ],
    });
    expect(dispatched).toEqual(['Step 1 move']);
    expect(actRes.error).toBe(true);
    const parsedAct = JSON.parse(actRes.text) as {
      ok: boolean;
      executedCount: number;
      physicalYielded?: boolean;
      yieldCooldownMs?: number;
      deicticContext?: { elementSummary?: string };
    };
    expect(parsedAct.ok).toBe(false);
    expect(parsedAct.executedCount).toBe(1);
    expect(parsedAct.physicalYielded).toBe(true);
    expect(parsedAct.yieldCooldownMs).toBe(2500);
    expect(parsedAct.deicticContext?.elementSummary).toBe('User moved mouse near [redacted]');
    // Pointer lease was immediately released on physical yield!
    expect(store.getPointerLease('mac-studio', now + 10)).toBeUndefined();
  });

  it('stamps requiresBiometric for Phase 3 Desktop posture actions (confirm, click, drag, press, posture: desktop)', () => {
    const s = initialStreamState();
    const now = 1_700_001_400_000;

    const cases: Array<{ id: string; input: Record<string, unknown> }> = [
      {
        id: 'req-p3-confirm',
        input: {
          grantId: 'dgrant-d1',
          actions: [{ type: 'confirm', prompt: 'Send wire transfer?', summary: 'Confirm wire transfer' }],
        },
      },
      {
        id: 'req-p3-drag',
        input: {
          grantId: 'dgrant-d1',
          actions: [{ type: 'drag', fromX: 10, fromY: 20, toX: 200, toY: 300, summary: 'Drag file to folder' }],
        },
      },
      {
        id: 'req-p3-press',
        input: {
          grantId: 'dgrant-d1',
          actions: [{ type: 'press', key: 'q', modifiers: ['cmd'], summary: 'Quit app' }],
        },
      },
      {
        id: 'req-p3-posture-escalation',
        input: {
          grantId: 'dgrant-d1',
          posture: 'desktop',
          actions: [{ type: 'move', x: 10, y: 10, summary: 'Move pointer' }],
        },
      },
    ];

    for (let i = 0; i < cases.length; i++) {
      const c = cases[i]!;
      reduceStreamLine(s, {
        t: now + i * 10,
        dir: 'out',
        msg: {
          type: 'control_request',
          request_id: c.id,
          request: {
            subtype: 'can_use_tool',
            tool_name: 'mcp__superspace__desktop_act',
            input: c.input,
          },
        },
      });
      const pending = publicStreamState(s).pending.find((p) => p.requestId === c.id);
      expect(pending?.requiresBiometric).toBe(true);
    }
  });

  it('pushes fire-and-forget release_all events over desktop-exec.sock on lease revoke, expiry, session revoke, and allowDesktopMode disable', async () => {
    const stateDir = mkTmp('ss-desk-relall-');
    const bridge = new DesktopBridgeServer({ stateDir });
    bridges.push(bridge);
    await bridge.start();
    const token = readFileSync(bridge.tokenPath, 'utf8').trim();

    const grants = new DesktopGrantStore({
      allowDesktopMode: true,
      onPointerLeaseReleased: (lease, reason) => {
        bridge.notifyReleaseAll(lease.deviceId, reason);
      },
    });

    const received: Array<Record<string, unknown>> = [];
    const sock = connect(bridge.socketPath);
    sockets.push(sock);
    sock.setEncoding('utf8');
    let buf = '';
    const waitForMsg = (predicate: (msg: Record<string, unknown>) => boolean) =>
      new Promise<Record<string, unknown>>((resolve, reject) => {
        const existing = received.find(predicate);
        if (existing) return resolve(existing);
        const timer = setTimeout(() => reject(new Error('Timed out waiting for bridge event')), 2000);
        const onLine = () => {
          const match = received.find(predicate);
          if (match) {
            clearTimeout(timer);
            sock.off('data', onData);
            resolve(match);
          }
        };
        const onData = () => onLine();
        sock.on('data', onData);
      });

    sock.on('data', (chunk: string) => {
      buf += chunk;
      let nl = buf.indexOf('\n');
      while (nl !== -1) {
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        nl = buf.indexOf('\n');
        if (!line) continue;
        received.push(JSON.parse(line) as Record<string, unknown>);
      }
    });

    sock.write(
      JSON.stringify({
        op: 'hello',
        token,
        deviceId: 'mac-release-test',
        capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
      }) + '\n',
    );
    await waitForMsg((m) => m.op === 'hello_ack');

    const t0 = 1_700_002_000_000;
    // 1. Grant revoke triggers release_all(grant_revoked)
    const g1 = grants.grant({ sessionId: 's-1', deviceId: 'mac-release-test', posture: 'desktop', now: t0 });
    grants.acquirePointerLease('mac-release-test', 's-1', g1.id, 30_000, t0);
    grants.revoke(g1.id, t0 + 100);
    const evRevoke = await waitForMsg((m) => m.op === 'event' && m.event === 'release_all' && m.reason === 'grant_revoked');
    expect(evRevoke).toEqual({ op: 'event', event: 'release_all', reason: 'grant_revoked' });

    // 2. Lease expiry sweep triggers release_all(lease_expired)
    const g2 = grants.grant({ sessionId: 's-2', deviceId: 'mac-release-test', posture: 'desktop', now: t0 });
    grants.acquirePointerLease('mac-release-test', 's-2', g2.id, 5_000, t0);
    expect(grants.getPointerLease('mac-release-test', t0 + 5_000)).toBeUndefined();
    const evExpire = await waitForMsg((m) => m.op === 'event' && m.event === 'release_all' && m.reason === 'lease_expired');
    expect(evExpire).toEqual({ op: 'event', event: 'release_all', reason: 'lease_expired' });

    // 3. Disabling allowDesktopMode triggers release_all(desktop_mode_disabled)
    grants.acquirePointerLease('mac-release-test', 's-2', g2.id, 30_000, t0);
    grants.setAllowDesktopMode(false, t0 + 200);
    const evDisable = await waitForMsg(
      (m) => m.op === 'event' && m.event === 'release_all' && m.reason === 'desktop_mode_disabled',
    );
    expect(evDisable).toEqual({ op: 'event', event: 'release_all', reason: 'desktop_mode_disabled' });

    // 4. Session revoke & emergency revokeAll trigger release_all too
    grants.setAllowDesktopMode(true, t0 + 300);
    const g3 = grants.grant({ sessionId: 's-3', deviceId: 'mac-release-test', posture: 'desktop', now: t0 + 300 });
    grants.acquirePointerLease('mac-release-test', 's-3', g3.id, 30_000, t0 + 300);
    grants.revokeSession('s-3', t0 + 400);
    const evSession = await waitForMsg(
      (m) => m.op === 'event' && m.event === 'release_all' && m.reason === 'session_revoked',
    );
    expect(evSession).toEqual({ op: 'event', event: 'release_all', reason: 'session_revoked' });

    const g4 = grants.grant({ sessionId: 's-4', deviceId: 'mac-release-test', posture: 'desktop', now: t0 + 500 });
    grants.acquirePointerLease('mac-release-test', 's-4', g4.id, 30_000, t0 + 500);
    grants.revokeAll(t0 + 600);
    const evStop = await waitForMsg(
      (m) => m.op === 'event' && m.event === 'release_all' && m.reason === 'emergency_stop',
    );
    expect(evStop).toEqual({ op: 'event', event: 'release_all', reason: 'emergency_stop' });
  });

  it('releases active pointer lease cleanly once on same-device reconnection without double-fire clobbering the new lease', async () => {
    const stateDir = mkTmp('ss-desk-reconn-');
    const disconnectCalls: string[] = [];
    const grants = new DesktopGrantStore({ allowDesktopMode: true });
    const bridge = new DesktopBridgeServer({
      stateDir,
      onDeviceDisconnect: (deviceId) => {
        disconnectCalls.push(deviceId);
        grants.releasePointerLease(deviceId, undefined, undefined, 'device_disconnected');
      },
    });
    bridges.push(bridge);
    await bridge.start();
    const token = readFileSync(bridge.tokenPath, 'utf8').trim();

    const connectClient = async (deviceId: string): Promise<Socket> => {
      const sock = connect(bridge.socketPath);
      sockets.push(sock);
      sock.setEncoding('utf8');
      const acked = new Promise<void>((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error('hello_ack timeout')), 2000);
        sock.on('data', (chunk: string) => {
          if (chunk.includes('"hello_ack"')) {
            clearTimeout(timer);
            resolve();
          }
        });
      });
      sock.write(
        JSON.stringify({
          op: 'hello',
          token,
          deviceId,
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        }) + '\n',
      );
      await acked;
      return sock;
    };

    const sock1 = await connectClient('mac-reconn');
    const t0 = 1_700_002_100_000;
    const g1 = grants.grant({ sessionId: 's-old', deviceId: 'mac-reconn', posture: 'desktop', now: t0 });
    grants.acquirePointerLease('mac-reconn', 's-old', g1.id, 30_000, t0);
    expect(grants.getPointerLease('mac-reconn', t0 + 100)?.sessionId).toBe('s-old');

    const sock1Closed = new Promise<void>((resolve) => sock1.once('close', () => resolve()));

    // Reconnect same deviceId -> disconnects sock1, immediately releases s-old's lease!
    const sock2 = await connectClient('mac-reconn');
    expect(disconnectCalls).toEqual(['mac-reconn']);
    expect(grants.getPointerLease('mac-reconn', t0 + 200)).toBeUndefined();

    // Acquire a new lease immediately on sock2 BEFORE sock1's async close event finishes draining
    const g2 = grants.grant({ sessionId: 's-new', deviceId: 'mac-reconn', posture: 'desktop', now: t0 + 200 });
    grants.acquirePointerLease('mac-reconn', 's-new', g2.id, 30_000, t0 + 200);

    await sock1Closed;
    await new Promise((r) => setTimeout(r, 30));

    // Must NOT have double-fired onDeviceDisconnect or clobbered s-new's lease!
    expect(disconnectCalls).toEqual(['mac-reconn']);
    expect(grants.getPointerLease('mac-reconn', t0 + 300)?.sessionId).toBe('s-new');
    expect(bridge.isConnected('mac-reconn')).toBe(true);
    sock2.destroy();
  });

  it('releases pointer lease immediately and halts batch when bridge returns emergency_stopped, emergency_stop, or physical_yield errors', async () => {
    const now = 1_700_002_200_000;
    const releasedReasons: string[] = [];
    const grants = new DesktopGrantStore({
      allowDesktopMode: true,
      onPointerLeaseReleased: (_lease, reason) => {
        releasedReasons.push(reason);
      },
    });
    const g = grants.grant({ sessionId: 's-estop', deviceId: 'mac-studio', posture: 'desktop', now });

    for (const code of ['emergency_stopped', 'emergency_stop', 'physical_yield'] as const) {
      const executed: string[] = [];
      const bridge: DesktopBridgeDriver = {
        connectedClients: () => [
          {
            deviceId: 'mac-studio',
            connectedAt: now,
            capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
          },
        ],
        isConnected: (d) => d === 'mac-studio',
        listTargets: async () => [],
        observe: async () => {
          throw new Error('unused');
        },
        act: async (params) => {
          executed.push(params.actions[0]!.summary);
          throw new DesktopControlError(409, `Executor halted (${code})`, code);
        },
      };
      const controller = new DesktopAgentController({ grants, bridge, nowFn: () => now });
      const res = await controller.act('s-estop', 'auto', {
        grantId: g.id,
        actions: [
          { type: 'move', x: 100, y: 100, summary: 'Step 1 triggers halt' },
          { type: 'click', x: 100, y: 100, summary: 'Step 2 must never execute' },
        ],
      });
      expect(res.error).toBe(true);
      expect(executed).toEqual(['Step 1 triggers halt']);
      expect(grants.getPointerLease('mac-studio', now + 10)).toBeUndefined();
    }
    expect(releasedReasons).toEqual(['emergency_stopped', 'emergency_stop', 'physical_yield']);
  });

  it('automatically fires onPointerLeaseReleased on passive idle lease expiry without polling and never lets stale timers release replacement leases', async () => {
    const released: Array<{ deviceId: string; sessionId: string; grantId: string; reason: string }> = [];
    const grants = new DesktopGrantStore({
      allowDesktopMode: true,
      onPointerLeaseReleased: (lease, reason) => {
        released.push({ deviceId: lease.deviceId, sessionId: lease.sessionId, grantId: lease.grantId, reason });
      },
    });

    const g1 = grants.grant({ sessionId: 's-idle-1', deviceId: 'mac-idle', posture: 'desktop' });
    grants.acquirePointerLease('mac-idle', 's-idle-1', g1.id, 40);

    // Refresh with longer TTL before the initial 40ms timer expires -> old timer MUST NOT fire!
    await new Promise((r) => setTimeout(r, 15));
    grants.acquirePointerLease('mac-idle', 's-idle-1', g1.id, 90);
    await new Promise((r) => setTimeout(r, 40));
    expect(released).toHaveLength(0);
    expect(grants.getPointerLease('mac-idle')?.grantId).toBe(g1.id);

    // Now wait passively (without calling getPointerLease) past the refreshed 90ms TTL -> auto-expires!
    await new Promise((r) => setTimeout(r, 100));
    expect(released).toEqual([
      { deviceId: 'mac-idle', sessionId: 's-idle-1', grantId: g1.id, reason: 'lease_expired' },
    ]);
    expect(grants.getPointerLease('mac-idle')).toBeUndefined();
  });

  it('builds concise now summaries and sanitized compact 1-line AX records for low-token observations', () => {
    const elements: DesktopElementRef[] = [
      { n: 1, role: 'AXButton', name: 'Back', x: 20, y: 40, w: 32, h: 24, enabled: true, focused: false },
      { n: 2, role: 'AXSearchField', name: 'Search\n"Notes"', x: 800, y: 40, w: 200, h: 28, enabled: true, focused: true },
    ];
    const now = buildDesktopNowSummary('Notes', elements, '+1 added, -0 removed (+Saved Banner)');
    expect(now).toContain('Notes (2 controls, focused: #2 Search');
    expect(now).toContain('+1 added, -0 removed (+Saved Banner)');
    expect(buildDesktopNowSummary('Notes', undefined, undefined, { axUnavailable: true })).toBe('Notes (AX unavailable)');
    expect(isDesktopAxObservationAvailable({ includeElements: true, fence: { frameId: 'f1', displayTimeMs: 1, deviceId: 'mac', pid: 1, axRevision: 0, scaleFactor: 2 }, elements: [] })).toBe(false);
    expect(isDesktopAxObservationAvailable({ includeElements: true, fence: { frameId: 'f1', displayTimeMs: 1, deviceId: 'mac', pid: 1, axRevision: 2, scaleFactor: 2 }, elements: [] })).toBe(true);

    const compact = formatCompactElementLines(elements);
    expect(compact).toEqual([
      '1 Button "Back" at 36,52',
      '2 SearchField "Search \'Notes\'" at 900,54 [focused]',
    ]);
  });

  it('observe and act return compact JSON with now/axDiffSummary and never corrupt diff cache when AX is unavailable', async () => {
    const now = 2_000_000;
    const grants = new DesktopGrantStore({ allowDesktopMode: false });
    let observeCall = 0;
    let actCall = 0;

    const fakeBridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-cua',
          connectedAt: now,
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: () => true,
      listTargets: async () => [
        { deviceId: 'mac-cua', appName: 'Notes', bundleId: 'com.apple.Notes', pid: 500, windowId: 77, windowTitle: 'Q4' },
      ],
      observe: async (params: DesktopBridgeObserveParams): Promise<DesktopBridgeObserveResult> => {
        observeCall += 1;
        if (observeCall === 1) {
          return {
            fence: { frameId: 'fr-1', displayTimeMs: now, deviceId: params.deviceId, pid: 500, windowId: 77, axRevision: 1, scaleFactor: 2 },
            elements: [
              { n: 1, role: 'AXButton', name: 'New Note', x: 20, y: 40, w: 80, h: 28, enabled: true },
              { n: 2, role: 'AXSearchField', name: 'Search', x: 200, y: 40, w: 180, h: 28, enabled: true, focused: true },
            ],
          };
        }
        if (observeCall === 2) {
          // Simulate unavailable AX (axRevision: 0, empty elements, omittedReason: 'ax_unavailable')
          return {
            fence: { frameId: 'fr-2', displayTimeMs: now + 100, deviceId: params.deviceId, pid: 500, windowId: 77, axRevision: 0, scaleFactor: 2 },
            elements: [],
            omittedReason: 'ax_unavailable',
          };
        }
        // Call 3: AX succeeds again with 1 added banner -> diff must compare against Call 1, NOT Call 2!
        return {
          fence: { frameId: 'fr-3', displayTimeMs: now + 200, deviceId: params.deviceId, pid: 500, windowId: 77, axRevision: 2, scaleFactor: 2 },
          elements: [
            { n: 1, role: 'AXButton', name: 'New Note', x: 20, y: 40, w: 80, h: 28, enabled: true },
            { n: 2, role: 'AXSearchField', name: 'Search', x: 200, y: 40, w: 180, h: 28, enabled: true, focused: true },
            { n: 3, role: 'AXStaticText', name: 'Saved Banner', x: 200, y: 90, w: 120, h: 20, enabled: true },
          ],
        };
      },
      act: async (params: DesktopBridgeActParams): Promise<DesktopBridgeActResult> => {
        actCall += 1;
        if (actCall === 1) {
          // Exact native screenshot-only fallback shape from DesktopActionExecutor:
          // fence.axRevision === 0 and NO `elements` property on the wire!
          return {
            executedCount: params.actions.length,
            summaries: params.actions.map((a) => a.summary),
            fence: {
              frameId: 'fr-act-1',
              displayTimeMs: now + 300,
              deviceId: params.deviceId,
              pid: 500,
              windowId: 77,
              axRevision: 0,
              scaleFactor: 2,
            },
          };
        }
        // Call 2: genuine empty AX observation (`axRevision >= 1, elements: []`)
        return {
          executedCount: params.actions.length,
          summaries: params.actions.map((a) => a.summary),
          fence: {
            frameId: 'fr-act-2',
            displayTimeMs: now + 400,
            deviceId: params.deviceId,
            pid: 500,
            windowId: 77,
            axRevision: 4,
            scaleFactor: 2,
          },
          elements: [],
        };
      },
    };

    const controller = new DesktopAgentController({ grants, bridge: fakeBridge, nowFn: () => now });
    const g = grants.grant({
      sessionId: 'sess-cua',
      deviceId: 'mac-cua',
      posture: 'app',
      appName: 'Notes',
      bundleId: 'com.apple.Notes',
      pid: 500,
      windowId: 77,
      now,
    });

    const obs1 = await controller.observe('sess-cua', { grantId: g.id });
    expect(obs1.text).not.toContain('\n'); // compact JSON
    const p1 = JSON.parse(obs1.text);
    expect(p1.now).toBe('Notes (2 controls, focused: #2 Search)');
    expect(p1.elements).toHaveLength(2);

    const obs2 = await controller.observe('sess-cua', { grantId: g.id });
    expect(obs2.text).not.toContain('\n');
    const p2 = JSON.parse(obs2.text);
    expect(p2.now).toBe('Notes (AX unavailable)');
    expect(p2.axDiffSummary).toBeUndefined();
    const obs2Story = controller.storyboard.list('sess-cua').at(-1);
    expect(obs2Story?.summary).toBe('Observed Notes (AX unavailable)');
    expect(obs2Story?.elementCount).toBeUndefined();

    const obs3 = await controller.observe('sess-cua', { grantId: g.id });
    const p3 = JSON.parse(obs3.text);
    expect(p3.now).toContain('Notes (3 controls, focused: #2 Search)');
    expect(p3.axDiffSummary).toContain('+1 added, -0 removed');
    expect(p3.axDiffSummary).toContain('Saved Banner');

    // act() with native screenshot-only fallback (`axRevision: 0`, omitted `elements`) must report AX unavailable
    // AND advance the current frame cache to `fr-act-1` (while preserving obs3's AX diff baseline!).
    const act1 = await controller.act('sess-cua', 'default', {
      grantId: g.id,
      frameId: 'fr-3',
      actions: [{ type: 'el_focus', ref: 2, summary: 'Focus search' }],
    });
    expect(act1.text).not.toContain('\n');
    const pa1 = JSON.parse(act1.text);
    expect(pa1.now).toBe('Notes (AX unavailable)');
    expect(pa1.axDiffSummary).toBeUndefined();
    const act1Story = controller.storyboard.list('sess-cua').at(-1);
    expect(act1Story?.elementCount).toBeUndefined();

    // Old frame `fr-3` is now retired; fresh fallback frame `fr-act-1` is accepted cleanly,
    // and genuine empty AX (`axRevision: 4, elements: []`) reports 0 controls + diff against obs3!
    const act2 = await controller.act('sess-cua', 'default', {
      grantId: g.id,
      frameId: 'fr-act-1',
      actions: [{ type: 'wait', ms: 10, summary: 'Brief pause' }],
    });
    const pa2 = JSON.parse(act2.text);
    expect(pa2.now).toContain('Notes (0 controls)');
    expect(pa2.axDiffSummary).toContain('-3 removed');
  });
});
