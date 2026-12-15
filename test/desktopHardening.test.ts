import { spawn, type ChildProcess } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { createServer as createHttpServer, request as httpRequest, type Server as HttpServer } from 'node:http';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  INSTRUCTIONS,
  TOOL_SPECS,
  superspaceTools,
  type ToolAnswer,
} from '../server/agentTools.ts';
import { Db } from '../server/db.ts';
import {
  DesktopAgentController,
  DesktopApprovalCropCache,
  DesktopBridgeServer,
  type DesktopBridgeActParams,
  type DesktopBridgeDriver,
  type DesktopBridgeObserveParams,
} from '../server/desktopBridge.ts';
import {
  DesktopGrantStore,
  DesktopSafetyGate,
  validateDesktopCropRect,
  validateDesktopDisplayId,
} from '../server/desktopGrants.ts';
import {
  convertImageCoordsToPointSpace,
  queryLocalMlxPointer,
  verifyGroundingWithinTolerance,
} from '../server/desktopPointer.ts';
import { Driver, HOST_APPROVAL_PREFIX, type DrivenMeta } from '../server/driver.ts';
import { Messaging } from '../server/messaging.ts';
import { RUNNER_PROTOCOL } from '../server/runner.ts';
import type { ToolCall } from '../server/streamState.ts';
import type { LiveState, PermissionMode } from '../shared/types.ts';

const ROOT = dirname(dirname(fileURLToPath(import.meta.url)));
const FAKE_CLAUDE = fileURLToPath(new URL('../tools/fake-claude.ts', import.meta.url));

const TINY_JPEG_BYTES = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0xff, 0xd9]);
const TINY_JPEG_B64 = TINY_JPEG_BYTES.toString('base64');
const TINY_PNG_B64 = Buffer.from(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
  'base64',
).toString('base64');

const tempDirs: string[] = [];
const cleanups: Array<() => Promise<void> | void> = [];

function mkTmp(prefix: string): string {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  tempDirs.push(dir);
  return dir;
}

afterEach(async () => {
  while (cleanups.length > 0) {
    const fn = cleanups.pop();
    try {
      await fn?.();
    } catch {
      // Best-effort test cleanup.
    }
  }
  while (tempDirs.length > 0) {
    const dir = tempDirs.pop();
    if (dir) rmSync(dir, { recursive: true, force: true });
  }
});

async function createAttachedDriver(
  sessions: Array<{ id: string; permissionMode?: PermissionMode; parent?: string }>,
): Promise<{ driver: Driver; stateDir: string; db: Db }> {
  const root = mkTmp('ss-hardening-driver-');
  const stateDir = join(root, 'state');
  const workDir = join(root, 'work');
  mkdirSync(workDir, { recursive: true });
  const now = Date.now();
  for (const s of sessions) {
    const sdir = join(stateDir, 'sessions', s.id);
    mkdirSync(sdir, { recursive: true });
    const meta: DrivenMeta = {
      id: s.id,
      cwd: workDir,
      createdAt: now,
      settings: s.permissionMode ? { permissionMode: s.permissionMode } : undefined,
      ...(s.parent ? { parent: s.parent } : {}),
    };
    writeFileSync(join(sdir, 'meta.json'), JSON.stringify(meta, null, 2));
    writeFileSync(
      join(sdir, 'stream.jsonl'),
      JSON.stringify({ t: now, dir: 'meta', msg: { phase: 'idle' } }) + '\n',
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
  const db = new Db(join(stateDir, 'superspace.db'));
  const driver = new Driver({ stateDir, claudeBin: FAKE_CLAUDE });
  await driver.init();
  cleanups.push(() => {
    driver.close();
    db.close();
  });
  return { driver, stateDir, db };
}

async function waitFor<T>(fn: () => T | undefined, timeoutMs = 4_000): Promise<T> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const value = fn();
    if (value !== undefined) return value;
    await new Promise((r) => setTimeout(r, 10));
  }
  throw new Error('Timed out waiting for condition');
}

function postJsonStatus(
  url: string,
  headers: Record<string, string>,
  body: string,
): Promise<{ status: number; body: string }> {
  return new Promise((resolve, reject) => {
    const parsed = new URL(url);
    const buf = Buffer.from(body, 'utf8');
    let settled = false;
    const req = httpRequest(
      {
        hostname: parsed.hostname,
        port: parsed.port,
        path: parsed.pathname + parsed.search,
        method: 'POST',
        headers: {
          ...headers,
          'content-length': String(buf.byteLength),
          connection: 'close',
        },
      },
      (res) => {
        const chunks: Buffer[] = [];
        res.on('data', (c: Buffer) => chunks.push(c));
        res.on('end', () => {
          if (settled) return;
          settled = true;
          resolve({ status: res.statusCode ?? 0, body: Buffer.concat(chunks).toString('utf8') });
        });
      },
    );
    req.on('error', (err) => {
      if (settled) return;
      settled = true;
      reject(err);
    });
    req.end(buf);
  });
}

describe('PR C: Multi-display negative coordinates, cropRect 1:1 Retina zoom, windowFrame & displayId', () => {
  it('accepts negative secondary-display Quartz coordinates across desktop_act actions and rejects out-of-range or non-positive sizes', () => {
    const gate = new DesktopSafetyGate();

    // Negative coordinates across callout, scroll, request_focus_escalation, move, click, double, drag, hold
    const res = gate.validateAndGateActions({
      permissionMode: 'auto',
      grantPosture: 'desktop',
      allowDesktopMode: true,
      actions: [
        { type: 'callout', kind: 'ring', x: -1440, y: -320, w: 120, h: 40, summary: 'Highlight secondary display control' },
        { type: 'scroll', dx: 0, dy: -240, x: -900, y: -120, summary: 'Scroll inspector panel on left monitor' },
        { type: 'request_focus_escalation', action: 'click', x: -1280, y: 400, summary: 'Focus search input on left monitor' },
        { type: 'move', x: -1920, y: -1080, summary: 'Move cursor to top-left secondary display' },
        { type: 'click', x: -640, y: -480, summary: 'Click tab on upper monitor' },
        { type: 'double', x: -512, y: 220, summary: 'Double-click document title on left display' },
        { type: 'drag', fromX: -1200, fromY: -200, toX: -300, toY: 150, summary: 'Drag card across displays' },
        { type: 'hold', button: 'left', x: -800, y: -100, summary: 'Hold slider handle on left monitor' },
      ],
    });
    expect(res.effectivePosture).toBe('desktop');
    expect(res.actions).toHaveLength(8);
    expect(res.actions[4]).toMatchObject({ type: 'click', x: -640, y: -480 });
    expect(res.actions[6]).toMatchObject({ type: 'drag', fromX: -1200, fromY: -200, toX: -300, toY: 150 });

    // Out-of-bounds coordinates (< -32768 or > 32768) still rejected
    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'auto',
        grantPosture: 'desktop',
        allowDesktopMode: true,
        actions: [{ type: 'click', x: -40000, y: 100, summary: 'Out of bounds left' }],
      }),
    ).toThrow(/>= -32768/);
    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'auto',
        grantPosture: 'desktop',
        allowDesktopMode: true,
        actions: [{ type: 'move', x: 50000, y: 100, summary: 'Out of bounds right' }],
      }),
    ).toThrow(/<= 32768/);

    // Widths/heights must remain strictly positive (>= 1)
    expect(() =>
      gate.validateAndGateActions({
        permissionMode: 'auto',
        grantPosture: 'guide',
        actions: [{ type: 'callout', kind: 'ring', x: -400, y: -200, w: 0, h: 20, summary: 'Zero width callout' }],
      }),
    ).toThrow(/>= 1/);

    // TOOL_SPECS and Zod schema both permit negative coordinates and cropRect/displayId
    const obsSpec = TOOL_SPECS.find((t) => t.name === 'desktop_observe')!;
    const obsProps = obsSpec.inputSchema.properties as Record<string, { minimum?: number; properties?: Record<string, { minimum?: number; maximum?: number }> }>;
    expect(obsProps.cropRect?.properties?.x?.minimum).toBe(-32768);
    expect(obsProps.cropRect?.properties?.y?.minimum).toBe(-32768);
    expect(obsProps.cropRect?.properties?.width?.minimum).toBe(16);
    expect(obsProps.cropRect?.properties?.height?.maximum).toBe(4096);
    expect(obsProps.displayId?.minimum).toBe(1);

    const actSpec = TOOL_SPECS.find((t) => t.name === 'desktop_act')!;
    const actItemProps = (actSpec.inputSchema.properties as { actions: { items: { properties: Record<string, { minimum?: number }> } } }).actions.items.properties;
    for (const field of ['x', 'y', 'fromX', 'fromY', 'toX', 'toY']) {
      expect(actItemProps[field]?.minimum).toBe(-32768);
    }
    expect(actItemProps.w?.minimum).toBe(1);
    expect(actItemProps.h?.minimum).toBe(1);
  });

  it('validates and forwards cropRect (with negative origin) and displayId on desktop_observe and preserves windowFrame + capturedWidth/Height', async () => {
    expect(validateDesktopCropRect({ x: -1200, y: -400, width: 320, height: 200 })).toEqual({
      x: -1200,
      y: -400,
      width: 320,
      height: 200,
    });
    expect(() => validateDesktopCropRect({ x: 0, y: 0, width: 8, height: 200 })).toThrow(/16/);
    expect(() => validateDesktopCropRect({ x: 0, y: 0, width: 320, height: 5000 })).toThrow(/4096/);
    expect(() => validateDesktopCropRect({ x: -50000, y: 0, width: 320, height: 200 })).toThrow(/-32768/);
    expect(validateDesktopDisplayId(2)).toBe(2);
    expect(() => validateDesktopDisplayId(0)).toThrow(/positive integer/);

    const grants = new DesktopGrantStore({ allowDesktopMode: true });
    const grant = grants.grant({
      sessionId: 'sess-obs',
      deviceId: 'mac-studio',
      posture: 'desktop',
    });

    const receivedParams: DesktopBridgeObserveParams[] = [];
    const bridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: Date.now(),
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (d) => d === 'mac-studio',
      listTargets: async () => [],
      observe: async (params) => {
        receivedParams.push(params);
        return {
          fence: {
            frameId: 'frame-sec-1',
            displayTimeMs: 1_700_000_010_000,
            deviceId: 'mac-studio',
            pid: 0,
            axRevision: 3,
            scaleFactor: 2,
          },
          windowFrame: { x: -1920, y: 0, width: 1920, height: 1080 },
          capturedWidth: 1280,
          capturedHeight: 720,
          displayId: params.displayId ?? 2,
          elements: [
            { n: 1, role: 'AXButton', name: 'Zoom Target', x: -1100, y: 300, w: 80, h: 32 },
          ],
          image: {
            mimeType: 'image/png',
            data: TINY_PNG_B64,
            width: 1280,
            height: 720,
            frameId: 'frame-sec-1',
          },
        };
      },
      act: async () => ({ executedCount: 0, summaries: [] }),
    };

    const controller = new DesktopAgentController({ grants, bridge });
    const ans = await controller.observe('sess-obs', {
      grantId: grant.id,
      cropRect: { x: -1200, y: 200, width: 320, height: 200 },
      displayId: 2,
    });

    expect(receivedParams).toHaveLength(1);
    expect(receivedParams[0]!.cropRect).toEqual({ x: -1200, y: 200, width: 320, height: 200 });
    expect(receivedParams[0]!.displayId).toBe(2);

    const parsed = JSON.parse(ans.text) as Record<string, unknown>;
    expect(parsed.windowFrame).toEqual({ x: -1920, y: 0, width: 1920, height: 1080 });
    expect(parsed.capturedWidth).toBe(1280);
    expect(parsed.capturedHeight).toBe(720);
    expect(parsed.displayId).toBe(2);

    // Verify Zod tool registration accepts cropRect + displayId and negative coordinates
    const mcp = superspaceTools(async () => ({ text: 'ok' }), { includeDesktopTools: true });
    const reg = (mcp.instance as unknown as {
      _registeredTools: Record<string, { inputSchema?: { safeParse?: (v: unknown) => { success: boolean } } }>;
    })._registeredTools;
    expect(reg.desktop_observe).toBeDefined();
    expect(reg.desktop_act).toBeDefined();
    expect(
      reg.desktop_observe?.inputSchema?.safeParse?.({
        grantId: grant.id,
        cropRect: { x: -1200, y: -300, width: 320, height: 200 },
        displayId: 2,
      }).success,
    ).toBe(true);
    expect(
      reg.desktop_act?.inputSchema?.safeParse?.({
        grantId: grant.id,
        actions: [{ type: 'drag', fromX: -1200, fromY: -200, toX: -300, toY: 100, summary: 'Drag on secondary display' }],
      }).success,
    ).toBe(true);
  });
});

describe('PR C: Node MLX pointer grounding math & unified wire schema', () => {
  it('maps downscaled 1280px captured pixels using actual capturedWidth/Height + windowFrame (both positive and negative secondary-display origins) and sends both image & imageBase64', async () => {
    // Direct unit math checks:
    // 1. Positive non-zero windowFrame on primary Retina display (2560x1600 logical window downscaled to 1280x800 image; scaleFactor=2.0!)
    //    Predicted px=(640, 400) -> center of windowFrame (100 + 0.5*2560 = 1380, 50 + 0.5*1600 = 850)
    //    (Old broken scaleFactor=2 math gave 640/2=320, 400/2=200!)
    expect(
      convertImageCoordsToPointSpace(
        { x: 640, y: 400 },
        {
          scaleFactor: 2,
          capturedWidth: 1280,
          capturedHeight: 800,
          windowFrame: { x: 100, y: 50, width: 2560, height: 1600 },
        },
      ),
    ).toEqual({ x: 1380, y: 850 });

    // 2. Negative secondary-display windowFrame origin (-1920, -200), logical 1920x1080 downscaled to 1280x720
    //    Predicted px=(320, 360) -> globalX = -1920 + (320/1280)*1920 = -1440, globalY = -200 + (360/720)*1080 = 340
    expect(
      convertImageCoordsToPointSpace(
        { x: 320, y: 360 },
        {
          scaleFactor: 2,
          capturedWidth: 1280,
          capturedHeight: 720,
          windowFrame: { x: -1920, y: -200, width: 1920, height: 1080 },
        },
      ),
    ).toEqual({ x: -1440, y: 340 });

    // End-to-end DesktopAgentController.point with loopback MLX server
    const receivedBodies: Array<Record<string, unknown>> = [];
    let currentOrigin = { x: 200, y: 80 };
    const mlxSrv: HttpServer = createHttpServer((req, res) => {
      const chunks: Buffer[] = [];
      req.on('data', (c: Buffer) => chunks.push(c));
      req.on('end', () => {
        receivedBodies.push(JSON.parse(Buffer.concat(chunks).toString('utf8')) as Record<string, unknown>);
        res.writeHead(200, { 'content-type': 'application/json' });
        // Predicted pixel (320, 360) on a 1280x720 downscaled capture
        res.end(JSON.stringify({ x: 320, y: 360, confidence: 0.96, label: 'Deploy' }));
      });
    });
    await new Promise<void>((resolve) => mlxSrv.listen(0, '127.0.0.1', () => resolve()));
    cleanups.push(() => new Promise<void>((resolve) => mlxSrv.close(() => resolve())));
    const addr = mlxSrv.address();
    const mlxPort = typeof addr === 'object' && addr ? addr.port : 0;

    const grants = new DesktopGrantStore({
      allowDesktopMode: false,
      mlxPointerEnabled: true,
      mlxPointerURL: `http://127.0.0.1:${mlxPort}/v1/point`,
    });
    const grant = grants.grant({
      sessionId: 'sess-mlx',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Linear',
      bundleId: 'com.linear',
      pid: 4242,
      windowId: 77,
    });

    const bridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: Date.now(),
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (d) => d === 'mac-studio',
      listTargets: async () => [],
      observe: async () => ({
        fence: {
          frameId: `frame-mlx-${currentOrigin.x}`,
          displayTimeMs: Date.now(),
          deviceId: 'mac-studio',
          pid: 4242,
          windowId: 77,
          axRevision: 1,
          scaleFactor: 2,
        },
        windowFrame: { x: currentOrigin.x, y: currentOrigin.y, width: 1920, height: 1080 },
        capturedWidth: 1280,
        capturedHeight: 720,
        elements: [
          // Target button at global Quartz point (origin.x + 480, origin.y + 540)
          {
            n: 5,
            role: 'AXButton',
            name: 'Deploy',
            x: currentOrigin.x + 440,
            y: currentOrigin.y + 524,
            w: 80,
            h: 32,
          },
        ],
        image: {
          mimeType: 'image/png',
          data: TINY_PNG_B64,
          width: 1280,
          height: 720,
          frameId: `frame-mlx-${currentOrigin.x}`,
        },
      }),
      act: async () => ({ executedCount: 0, summaries: [] }),
    };

    const controller = new DesktopAgentController({ grants, bridge });

    // Primary display with positive non-zero origin (200, 80) -> global (680, 620)
    const primaryRes = JSON.parse(
      (await controller.point('sess-mlx', { grantId: grant.id, instruction: 'Click Deploy' })).text,
    ) as Record<string, unknown>;
    expect(primaryRes).toMatchObject({
      ok: true,
      x: 680,
      y: 620,
      source: 'mlx_pointer',
      verifiedWithinPt: true,
      matchedRef: 5,
      distancePt: 0,
    });

    // Verify unified wire schema sends BOTH `image` and `imageBase64`
    expect(receivedBodies).toHaveLength(1);
    expect(receivedBodies[0]!.image).toBe(TINY_PNG_B64);
    expect(receivedBodies[0]!.imageBase64).toBe(TINY_PNG_B64);
    expect(receivedBodies[0]!.width).toBe(1280);
    expect(receivedBodies[0]!.height).toBe(720);

    // Secondary display with negative origin (-1920, -200) -> global (-1440, 340)
    currentOrigin = { x: -1920, y: -200 };
    const secondaryRes = JSON.parse(
      (await controller.point('sess-mlx', { grantId: grant.id, instruction: 'Click Deploy' })).text,
    ) as Record<string, unknown>;
    expect(secondaryRes).toMatchObject({
      ok: true,
      x: -1440,
      y: 340,
      source: 'mlx_pointer',
      verifiedWithinPt: true,
      matchedRef: 5,
      distancePt: 0,
    });

    // Verify verifyGroundingWithinTolerance directly on negative Quartz rects
    expect(
      verifyGroundingWithinTolerance(
        { x: -1440, y: 340 },
        [{ n: 5, role: 'AXButton', name: 'Deploy', x: -1480, y: 324, w: 80, h: 32 }],
      ),
    ).toMatchObject({ verifiedWithinPt: true, matchedElementRef: 5, distancePt: 0 });
  });

  it('allows negative secondary-display coordinates in queryLocalMlxPointer and DesktopBridgeServer.point', async () => {
    // queryLocalMlxPointer accepts negative coordinates inside [-32768, 32768]
    const mlxRes = await queryLocalMlxPointer({
      endpointUrl: 'http://127.0.0.1:9999/v1/point',
      imageBase64: TINY_PNG_B64,
      mimeType: 'image/png',
      instruction: 'Find button',
      fetchImpl: async () =>
        new Response(JSON.stringify({ x: -1200, y: -350, confidence: 0.9 }), {
          status: 200,
          headers: { 'content-type': 'application/json' },
        }),
    });
    expect(mlxRes).toEqual({ x: -1200, y: -350, confidence: 0.9 });

    // DesktopBridgeServer.point over remote RPC accepts negative Quartz coordinates
    const stateDir = mkTmp('ss-bridge-neg-pt-');
    const server = new DesktopBridgeServer({ stateDir });
    cleanups.push(() => server.close());
    const reg = server.registerRemoteClient({ deviceId: 'mac-multi' });
    const pollPromise = server.pollRemoteClient({
      deviceId: 'mac-multi',
      remoteToken: reg.remoteToken,
      timeoutMs: 2_000,
    });
    const ptPromise = server.point({
      grantId: 'g-1',
      deviceId: 'mac-multi',
      instruction: 'Find Save',
      posture: 'desktop',
    });
    const polled = await pollPromise;
    expect(polled.messages).toHaveLength(1);
    const reqId = polled.messages[0]!.reqId!;
    server.respondRemoteClient({
      deviceId: 'mac-multi',
      remoteToken: reg.remoteToken,
      reqId,
      ok: true,
      result: { ok: true, frameId: 'f-neg', x: -1440, y: -220, confidence: 0.91, source: 'vision_ocr' },
    });
    const pt = await ptPromise;
    expect(pt).toMatchObject({ ok: true, frameId: 'f-neg', x: -1440, y: -220, source: 'vision_ocr' });
  });
});

describe('PR C: Remote Tailscale /api/desktop/remote/respond 4 MiB body cap', () => {
  it('accepts > 2 MiB (2.4 MiB) payload on /respond without 413, rejects > 4 MiB with 413, and keeps /register & /poll at 256 KiB', async () => {
    const stateDir = mkTmp('ss-remote-cap-state-');
    const claudeDir = mkTmp('ss-remote-cap-claude-');
    const root = mkTmp('ss-remote-cap-cwd-');
    writeFileSync(
      join(claudeDir, '.claude.json'),
      JSON.stringify({ projects: { [root]: { hasTrustDialogAccepted: true } } }),
    );
    const port = 6100 + Math.floor(Math.random() * 400);
    const origin = `http://127.0.0.1:${port}`;

    const host: ChildProcess = spawn(process.execPath, [join(ROOT, 'server', 'main.ts')], {
      env: {
        ...process.env,
        PORT: String(port),
        SUPERSPACE_CLAUDE_DIR: claudeDir,
        SUPERSPACE_STATE_DIR: stateDir,
        SUPERSPACE_CLAUDE_BIN: FAKE_CLAUDE,
        SUPERSPACE_SERVE_SOCKET: 'off',
        SUPERSPACE_DISABLE_TTS: '1',
      },
      stdio: 'ignore',
    });

    cleanups.push(async () => {
      host.kill('SIGTERM');
      await new Promise((r) => setTimeout(r, 150));
    });

    let ready = false;
    for (let i = 0; i < 150 && !ready; i++) {
      await new Promise((r) => setTimeout(r, 80));
      const h = await fetch(`${origin}/api/health`).then((r) => r.json(), () => undefined);
      if (h?.ready) ready = true;
    }
    expect(ready).toBe(true);

    const secret = readFileSync(join(stateDir, 'secret'), 'utf8').trim();
    const remoteHeaders = {
      'content-type': 'application/json',
      'x-superspace-key': secret,
    };

    // Register remote client
    const regRes = await fetch(`${origin}/api/desktop/remote/register`, {
      method: 'POST',
      headers: remoteHeaders,
      body: JSON.stringify({ deviceId: 'mac-remote-cap' }),
    });
    expect(regRes.status).toBe(200);
    const reg = (await regRes.json()) as { ok: true; deviceId: string; remoteToken: string };

    // 1. /respond with a ~2.4 MiB JSON body (larger than old 2 MiB MAX_ARTIFACT_BODY) MUST NOT return 413!
    const payload24MiB = JSON.stringify({
      deviceId: 'mac-remote-cap',
      remoteToken: reg.remoteToken,
      reqId: 'dreq-unknown-24mb',
      ok: true,
      result: { imageBase64: 'A'.repeat(2_450_000) },
    });
    expect(Buffer.byteLength(payload24MiB)).toBeGreaterThan(2 * 1024 * 1024);
    expect(Buffer.byteLength(payload24MiB)).toBeLessThan(4 * 1024 * 1024);

    const res24 = await fetch(`${origin}/api/desktop/remote/respond`, {
      method: 'POST',
      headers: remoteHeaders,
      body: payload24MiB,
    });
    // Body parsing succeeded (200 ok — NOT 413!)
    expect(res24.status).toBe(200);
    expect(await res24.json()).toMatchObject({ ok: true });

    // 2. /respond with a > 4 MiB (~4.2 MiB) payload MUST still be rejected with 413
    const payload42MiB = JSON.stringify({
      deviceId: 'mac-remote-cap',
      remoteToken: reg.remoteToken,
      reqId: 'dreq-unknown-42mb',
      ok: true,
      result: { imageBase64: 'A'.repeat(4_300_000) },
    });
    expect(Buffer.byteLength(payload42MiB)).toBeGreaterThan(4 * 1024 * 1024);

    const res42 = await postJsonStatus(`${origin}/api/desktop/remote/respond`, remoteHeaders, payload42MiB);
    expect(res42.status).toBe(413);

    // 3. /register and /poll stay strictly bounded at 256 KiB
    const oversizedSmall = JSON.stringify({
      deviceId: 'mac-remote-cap',
      remoteToken: reg.remoteToken,
      pad: 'B'.repeat(300_000),
    });
    const regTooLarge = await postJsonStatus(`${origin}/api/desktop/remote/register`, remoteHeaders, oversizedSmall);
    expect(regTooLarge.status).toBe(413);

    const pollTooLarge = await postJsonStatus(`${origin}/api/desktop/remote/poll`, remoteHeaders, oversizedSmall);
    expect(pollTooLarge.status).toBe(413);
  }, 20_000);
});

describe('PR C: Real Host ApprovalCard + Touch ID + DesktopApprovalCropCache for Always-Confirm & confirm actions', () => {
  it('pauses confirm and Always-Confirm actions via requestApproval (even in Super mode), populates & cleans up DesktopApprovalCropCache, dispatches approved:true on Allow, and aborts cleanly on Deny/Emergency Stop while hard-refusing denylisted targets', async () => {
    let now = 1_700_005_000_000;
    const grants = new DesktopGrantStore({ allowDesktopMode: true });
    const approvalCrops = new DesktopApprovalCropCache({ nowFn: () => now });
    const grant = grants.grant({
      sessionId: 'sess-confirm',
      deviceId: 'mac-studio',
      posture: 'desktop',
      now,
    });

    const observeCalls: DesktopBridgeObserveParams[] = [];
    const actCalls: DesktopBridgeActParams[] = [];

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
        observeCalls.push(params);
        return {
          fence: {
            frameId: `frame-${observeCalls.length}`,
            displayTimeMs: now,
            deviceId: 'mac-studio',
            pid: 0,
            axRevision: 1,
            scaleFactor: 2,
          },
          elements: [
            { n: 1, role: 'AXButton', name: 'Delete Repository', x: -800, y: 200, w: 120, h: 36 },
            { n: 2, role: 'AXSecureTextField', name: 'Master Password', x: 100, y: 100, w: 200, h: 28 },
          ],
          image: {
            mimeType: 'image/jpeg',
            data: TINY_JPEG_B64,
            width: 320,
            height: 200,
            frameId: `frame-${observeCalls.length}`,
          },
        };
      },
      act: async (params) => {
        actCalls.push(params);
        return {
          ok: true,
          executedCount: 1,
          summaries: [params.actions[0]!.summary],
        };
      },
    };

    const controller = new DesktopAgentController({
      grants,
      bridge,
      approvalCrops,
      nowFn: () => now,
    });

    // Observe first so element refs exist
    await controller.observe('sess-confirm', { grantId: grant.id });

    // 1. Hard-denied targets (AXSecureTextField, Lock Screen shortcut, sudo password) MUST throw 403 WITHOUT prompting!
    let promptCount = 0;
    const countPrompt = async () => {
      promptCount += 1;
      return { behavior: 'allow' as const, by: 'mac-oskar' };
    };
    await expect(
      controller.act('sess-confirm', 'super', {
        grantId: grant.id,
        frameId: 'frame-1',
        actions: [{ type: 'el_type', ref: 2, text: 'secret', summary: 'Enter value into field' }],
        requestApproval: countPrompt,
      }),
    ).rejects.toMatchObject({ status: 403, code: 'hard_deny' });
    await expect(
      controller.act('sess-confirm', 'super', {
        grantId: grant.id,
        actions: [{ type: 'press', key: 'q', modifiers: ['cmd', 'ctrl'], summary: 'Lock screen' }],
        requestApproval: countPrompt,
      }),
    ).rejects.toMatchObject({ status: 403, code: 'hard_deny' });
    expect(promptCount).toBe(0);
    expect(actCalls).toHaveLength(0);

    // 2. Always-Confirm click on secondary display (-740, 218) under SUPER mode:
    //    - captures centered 320x200 cropRect at (-900, 118)
    //    - populates DesktopApprovalCropCache BEFORE requestApproval runs
    //    - passes requiresBiometric: true, defaultToNo: true, suppressAlwaysAllowRule: true
    //    - dispatches approved: true on Allow
    //    - cleans up DesktopApprovalCropCache immediately after Allow
    let cropSeenDuringApproval = false;
    let capturedApprovalReq: Record<string, unknown> | undefined;
    const allowRes = await controller.act('sess-confirm', 'super', {
      grantId: grant.id,
      actions: [
        // Attempted spoofed `approved: true` on input must still prompt!
        { type: 'click', x: -740, y: 218, approved: true, summary: 'Click Delete Project button' },
      ],
      requestApproval: async (req, opts) => {
        capturedApprovalReq = req as unknown as Record<string, unknown>;
        const rid = opts?.requestId;
        expect(rid).toBeDefined();
        const cached = rid ? approvalCrops.get(rid) : undefined;
        cropSeenDuringApproval = Boolean(cached && cached.mimeType === 'image/jpeg' && cached.data.equals(TINY_JPEG_BYTES));
        return { behavior: 'allow', by: 'mac-oskar' };
      },
    });

    expect(cropSeenDuringApproval).toBe(true);
    expect(approvalCrops.size()).toBe(0); // Guaranteed cleanup in finally!
    expect(capturedApprovalReq).toMatchObject({
      kind: 'permission',
      toolName: 'desktop_act',
      requiresBiometric: true,
      defaultToNo: true,
      suppressAlwaysAllowRule: true,
    });
    // Last observe call was the best-effort target crop centered on (-740, 218)
    const cropObs = observeCalls[observeCalls.length - 1]!;
    expect(cropObs.includeElements).toBe(false);
    expect(cropObs.cropRect).toEqual({ x: -900, y: 118, width: 320, height: 200 });

    expect(JSON.parse(allowRes.text)).toMatchObject({ ok: true, executedCount: 1 });
    expect(actCalls).toHaveLength(1);
    expect(actCalls[0]!.actions[0]).toMatchObject({
      type: 'click',
      x: -740,
      y: 218,
      approved: true,
    });

    // 3. Explicit `confirm` action dispatches `approved: true` on Allow so Swift's `performDesktopConfirm` executes
    const confirmAllow = await controller.act('sess-confirm', 'super', {
      grantId: grant.id,
      actions: [{ type: 'confirm', prompt: 'Publish release v2.0?', summary: 'Confirm release publish' }],
      requestApproval: async (req) => {
        expect(req.requiresBiometric).toBe(true);
        expect(req.defaultToNo).toBe(true);
        expect(req.suppressAlwaysAllowRule).toBe(true);
        expect(req.description).toBe('Publish release v2.0?');
        return { behavior: 'allow', by: 'mac-oskar' };
      },
    });
    expect(JSON.parse(confirmAllow.text)).toMatchObject({ ok: true, executedCount: 1 });
    expect(actCalls).toHaveLength(2);
    expect(actCalls[1]!.actions[0]).toMatchObject({
      type: 'confirm',
      prompt: 'Publish release v2.0?',
      approved: true,
    });

    // 4. Deny aborts remaining steps in batch cleanly, clears crop, and returns structured refusal
    const actCountBeforeDeny = actCalls.length;
    const denyRes = await controller.act('sess-confirm', 'super', {
      grantId: grant.id,
      frameId: 'frame-1',
      actions: [
        { type: 'move', x: 10, y: 10, summary: 'Move to toolbar' },
        { type: 'el_press', ref: 1, summary: 'Press Delete Repository' },
        { type: 'wait', ms: 50, summary: 'Wait after delete' },
      ],
      requestApproval: async (_req, opts) => {
        // Crop for element ref #1 center (-800 + 60 = -740, 200 + 18 = 218) is present during prompt
        expect(approvalCrops.get(opts!.requestId!)).toBeDefined();
        return { behavior: 'deny', reason: 'denied_by_user' };
      },
    });
    expect(approvalCrops.size()).toBe(0);
    expect(denyRes.error).toBe(true);
    expect(JSON.parse(denyRes.text)).toMatchObject({
      ok: false,
      denied: true,
      executedCount: 1,
      deniedStep: 1,
      reason: 'denied_by_user',
    });
    // Only step 0 (`move`) executed; steps 1 and 2 were aborted!
    expect(actCalls).toHaveLength(actCountBeforeDeny + 1);
    expect(actCalls[actCalls.length - 1]!.actions[0]!.type).toBe('move');

    // 5. Emergency Stop during approval clears crops, revokes grant, and aborts cleanly
    const emStopRes = await controller.act('sess-confirm', 'super', {
      grantId: grant.id,
      actions: [{ type: 'click', x: 200, y: 200, summary: 'Click Pay Now' }],
      requestApproval: async (_req, opts) => {
        expect(approvalCrops.get(opts!.requestId!)).toBeDefined();
        grants.revokeAll();
        approvalCrops.clearAll();
        return { behavior: 'deny', reason: 'emergency_stop' };
      },
    });
    expect(approvalCrops.size()).toBe(0);
    expect(emStopRes.error).toBe(true);
    expect(JSON.parse(emStopRes.text)).toMatchObject({
      ok: false,
      denied: true,
      reason: 'emergency_stop',
    });
  });

  it('wires Messaging + Driver.requestHostApproval + DesktopApprovalCropCache end-to-end with zero 404 race on live.pending', async () => {
    const { driver, db } = await createAttachedDriver([{ id: 's-act-e2e', permissionMode: 'super' }]);
    const grants = new DesktopGrantStore({ allowDesktopMode: true });
    const approvalCrops = new DesktopApprovalCropCache();
    const grant = grants.grant({
      sessionId: 's-act-e2e',
      deviceId: 'mac-studio',
      posture: 'desktop',
    });

    const dispatched: DesktopBridgeActParams[] = [];
    const bridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: Date.now(),
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (d) => d === 'mac-studio',
      listTargets: async () => [],
      observe: async () => ({
        fence: {
          frameId: 'e2e-crop-frame',
          displayTimeMs: Date.now(),
          deviceId: 'mac-studio',
          pid: 0,
          axRevision: 1,
          scaleFactor: 2,
        },
        elements: [],
        image: {
          mimeType: 'image/jpeg',
          data: TINY_JPEG_B64,
          width: 320,
          height: 200,
          frameId: 'e2e-crop-frame',
        },
      }),
      act: async (params) => {
        dispatched.push(params);
        return { ok: true, executedCount: 1, summaries: [params.actions[0]!.summary] };
      },
    };

    const waitingCalls = new Map<string, Set<string>>();
    const toolAnswers = new Map<string, ToolAnswer>();
    vi.spyOn(driver, 'toolCallWaiting').mockImplementation((sid, cid) => Boolean(waitingCalls.get(sid)?.has(cid)));
    vi.spyOn(driver, 'toolResult').mockImplementation(async (sid, cid, answer) => {
      waitingCalls.get(sid)?.delete(cid);
      toolAnswers.set(`${sid}:${cid}`, answer);
    });

    const controller = new DesktopAgentController({ grants, bridge, approvalCrops });
    const messaging = new Messaging(driver, { db, desktopAgent: controller });
    await messaging.load();
    messaging.start();
    cleanups.push(() => messaging.close());

    // Spy on the exact moment `live` broadcasts the pending approval card — crop MUST ALREADY be cached!
    let cropReadyOnFirstBroadcast = false;
    driver.on('change', (sid: string) => {
      if (sid !== 's-act-e2e') return;
      const pending = (driver.live(sid) as LiveState | undefined)?.pending.find((p) => p.toolName === 'desktop_act');
      if (pending && approvalCrops.get(pending.requestId)) {
        cropReadyOnFirstBroadcast = true;
      }
    });

    const callId = 'tc-confirm-1';
    waitingCalls.set('s-act-e2e', new Set([callId]));
    const toolCall: ToolCall = {
      id: callId,
      tool: 'desktop_act',
      args: {
        grantId: grant.id,
        actions: [{ type: 'click', x: 420, y: 310, summary: 'Click Send Wire Transfer' }],
      },
      t: Date.now(),
    };
    driver.emit('tool-call', 's-act-e2e', toolCall);
    const actPromise = waitFor(() => toolAnswers.get(`s-act-e2e:${callId}`), 4_000);

    const pending = await waitFor(() =>
      driver.live('s-act-e2e')?.pending.find((p) => p.toolName === 'desktop_act'),
    );
    expect(pending.requestId.startsWith(HOST_APPROVAL_PREFIX)).toBe(true);
    expect(pending.requiresBiometric).toBe(true);
    expect(pending.defaultToNo).toBe(true);
    expect(pending.suppressAlwaysAllowRule).toBe(true);
    expect(cropReadyOnFirstBroadcast).toBe(true);
    expect(approvalCrops.get(pending.requestId)?.data.equals(TINY_JPEG_BYTES)).toBe(true);

    // Human approves via Driver.answer -> executes with approved: true and cleans up crop
    await driver.answer('s-act-e2e', pending.requestId, { behavior: 'allow' }, 'mac-oskar');
    const answer = await actPromise;
    expect(answer.error).toBeUndefined();
    expect(JSON.parse(answer.text)).toMatchObject({ ok: true, executedCount: 1 });
    expect(dispatched).toHaveLength(1);
    expect(dispatched[0]!.actions[0]).toMatchObject({ type: 'click', x: 420, y: 310, approved: true });
    expect(approvalCrops.size()).toBe(0);
  });
});

describe('PR C: Real 6-clock telemetry forwarding, two-speed worker docs & desktopRealtime removal', () => {
  it('forwards real observeStartMs, frameCapturedMs, axSnapshotMs, and rpcSentMs on act RPC calls', async () => {
    let clock = 1_700_010_000_000;
    const grants = new DesktopGrantStore({ allowDesktopMode: false });
    const grant = grants.grant({
      sessionId: 'sess-clocks',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Notes',
      bundleId: 'com.apple.Notes',
      pid: 3100,
      windowId: 55,
      now: clock,
    });

    const actParamsLog: DesktopBridgeActParams[] = [];
    const bridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: clock,
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (d) => d === 'mac-studio',
      listTargets: async () => [],
      observe: async () => {
        const frameCaptured = clock + 18;
        clock += 42; // AX snapshot finishes 42ms after observe start
        return {
          fence: {
            frameId: 'frame-clock-1',
            displayTimeMs: frameCaptured,
            deviceId: 'mac-studio',
            pid: 3100,
            windowId: 55,
            axRevision: 1,
            scaleFactor: 2,
          },
          elements: [{ n: 1, role: 'AXButton', name: 'New Note', x: 50, y: 60, w: 90, h: 30 }],
        };
      },
      act: async (params) => {
        actParamsLog.push(params);
        return {
          ok: true,
          executedCount: 1,
          summaries: [params.actions[0]!.summary],
        };
      },
    };

    const controller = new DesktopAgentController({ grants, bridge, nowFn: () => clock });
    const t0 = clock;
    await controller.observe('sess-clocks', { grantId: grant.id });

    // Advance clock to simulate LLM reasoning latency before `desktop_act`
    clock += 350;
    const expectedRpcSentMs = clock;
    await controller.act('sess-clocks', 'auto', {
      grantId: grant.id,
      frameId: 'frame-clock-1',
      actions: [{ type: 'el_press', ref: 1, summary: 'Press New Note' }],
    });

    expect(actParamsLog).toHaveLength(1);
    expect(actParamsLog[0]!.observeStartMs).toBe(t0);
    expect(actParamsLog[0]!.frameCapturedMs).toBe(t0 + 18);
    expect(actParamsLog[0]!.axSnapshotMs).toBe(t0 + 42);
    expect(actParamsLog[0]!.rpcSentMs).toBe(expectedRpcSentMs);
    expect(actParamsLog[0]!.observeStartMs!).toBeLessThan(actParamsLog[0]!.frameCapturedMs!);
    expect(actParamsLog[0]!.frameCapturedMs!).toBeLessThan(actParamsLog[0]!.axSnapshotMs!);
    expect(actParamsLog[0]!.axSnapshotMs!).toBeLessThan(actParamsLog[0]!.rpcSentMs!);
  });

  it('documents two-speed BYOS UI worker delegation in INSTRUCTIONS, keeps desktop_act description aligned, and confirms dead server/desktopRealtime.ts is deleted', () => {
    expect(INSTRUCTIONS).toContain('delegatable: true');
    expect(INSTRUCTIONS).toContain('start_session');
    expect(INSTRUCTIONS).toMatch(/depth-1 helper session/i);
    const actDesc = TOOL_SPECS.find((t) => t.name === 'desktop_act')!.description;
    expect(actDesc).toMatch(/Approval Card/i);
    expect(actDesc).not.toMatch(/always refused so you ask the user directly/i);
    expect(existsSync(join(ROOT, 'server', 'desktopRealtime.ts'))).toBe(false);
  });

  it('clamps edge approval crops inside windowFrame, expires stale observation clocks after 60s, omits unconfirmed displayId, supports implicit [0..1] MLX normalization, and preserves confirmation receipts', async () => {
    // 1. Implicit [0..1] MLX normalization matches Swift DesktopVisionPointer
    const implicitNorm = await queryLocalMlxPointer({
      endpointUrl: 'http://127.0.0.1:9999/v1/point',
      imageBase64: TINY_PNG_B64,
      mimeType: 'image/png',
      width: 1280,
      height: 720,
      instruction: 'Center button',
      fetchImpl: async () =>
        new Response(JSON.stringify({ x: 0.5, y: 0.25, confidence: 0.94 }), {
          status: 200,
          headers: { 'content-type': 'application/json' },
        }),
    });
    expect(implicitNorm).toEqual({ x: 640, y: 180, confidence: 0.94 });

    // 2. Host observe does NOT echo requested displayId if bridge omits it; approval crop clamps inside windowFrame;
    //    confirmation receipt is preserved; expired observation clocks (> 60s) are dropped!
    let now = 1_700_020_000_000;
    const grants = new DesktopGrantStore({ allowDesktopMode: true });
    const approvalCrops = new DesktopApprovalCropCache({ nowFn: () => now });
    const grant = grants.grant({
      sessionId: 'sess-codex-fixes',
      deviceId: 'mac-studio',
      posture: 'desktop',
      now,
    });

    const observeCalls: DesktopBridgeObserveParams[] = [];
    const actCalls: DesktopBridgeActParams[] = [];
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
        observeCalls.push(params);
        return {
          fence: {
            frameId: `f-edge-${observeCalls.length}`,
            displayTimeMs: now + 10,
            deviceId: 'mac-studio',
            pid: 0,
            axRevision: 1,
            scaleFactor: 2,
          },
          // Deliberately omit displayId in response to confirm host does NOT fabricate it
          windowFrame: { x: -1920, y: 0, width: 1000, height: 600 },
          elements: [],
          image: {
            mimeType: 'image/jpeg',
            data: TINY_JPEG_B64,
            width: 320,
            height: 200,
            frameId: `f-edge-${observeCalls.length}`,
          },
        };
      },
      act: async (params) => {
        actCalls.push(params);
        return {
          ok: true,
          executedCount: 1,
          summaries: [params.actions[0]!.summary],
          ...(params.actions[0]!.type === 'confirm'
            ? {
                confirmation: {
                  confirmed: true,
                  prompt: params.actions[0]!.prompt,
                  confirmedAtMs: now + 5,
                },
              }
            : {}),
        };
      },
    };

    const controller = new DesktopAgentController({
      grants,
      bridge,
      approvalCrops,
      nowFn: () => now,
    });

    const obs = JSON.parse(
      (await controller.observe('sess-codex-fixes', { grantId: grant.id, displayId: 3 })).text,
    ) as Record<string, unknown>;
    expect(obs.displayId).toBeUndefined();

    // Click near top-left corner of windowFrame (-1920, 0) at (-1910, 10) -> crop must clamp inside [-1920, 0]
    await controller.act('sess-codex-fixes', 'super', {
      grantId: grant.id,
      actions: [{ type: 'click', x: -1910, y: 10, summary: 'Click Delete corner button' }],
      requestApproval: async () => ({ behavior: 'allow', by: 'mac-oskar' }),
    });
    const edgeCropObs = observeCalls[observeCalls.length - 1]!;
    expect(edgeCropObs.cropRect).toEqual({ x: -1920, y: 0, width: 320, height: 200 });

    // Confirm action preserves confirmation receipt
    const confirmAns = JSON.parse(
      (
        await controller.act('sess-codex-fixes', 'super', {
          grantId: grant.id,
          actions: [{ type: 'confirm', prompt: 'Ship build?', summary: 'Confirm ship' }],
          requestApproval: async () => ({ behavior: 'allow', by: 'mac-oskar' }),
        })
      ).text,
    ) as Record<string, unknown>;
    expect(confirmAns.confirmation).toMatchObject({ confirmed: true, prompt: 'Ship build?' });

    // Advance clock past 60s ELEMENT_CACHE_TTL_MS -> stale observe clocks must NOT be forwarded!
    now += 65_000;
    await controller.act('sess-codex-fixes', 'auto', {
      grantId: grant.id,
      actions: [{ type: 'move', x: -1500, y: 200, summary: 'Move after observation expiry' }],
    });
    const postExpiryAct = actCalls[actCalls.length - 1]!;
    expect(postExpiryAct.observeStartMs).toBeUndefined();
    expect(postExpiryAct.frameCapturedMs).toBeUndefined();
    expect(postExpiryAct.axSnapshotMs).toBeUndefined();
    expect(postExpiryAct.rpcSentMs).toBe(now);
  });
});
