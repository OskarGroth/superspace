import { spawn, type ChildProcess } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createServer as createHttpServer, type Server as HttpServer } from 'node:http';
import { connect as connectUnix } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { afterEach, describe, expect, it } from 'vitest';
import { SUPERSPACE_TOOLS, type DesktopElementRef, type DesktopRemoteRpcEnvelope } from '../shared/types.ts';
import {
  DESKTOP_TOOL_NAMES,
  TOOL_SPECS,
  getToolSpecsForSession,
  superspaceTools,
} from '../server/agentTools.ts';
import {
  DesktopAgentController,
  DesktopApprovalCropCache,
  DesktopBridgeServer,
  type DesktopBridgeDriver,
} from '../server/desktopBridge.ts';
import { DesktopGrantStore } from '../server/desktopGrants.ts';
import {
  convertImageCoordsToPointSpace,
  queryLocalMlxPointer,
  validateLoopbackPointerURL,
  verifyGroundingWithinTolerance,
} from '../server/desktopPointer.ts';
import {
  DesktopRealtimeRouter,
  createDesktopRealtimeAdapter,
  normalizeGeminiLiveToolCall,
  normalizeOpenAIRealtimeToolCall,
} from '../server/desktopRealtime.ts';

const tmpDirs: string[] = [];
function mkTmp(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tmpDirs.push(dir);
  return dir;
}

const TINY_JPEG_BYTES = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0xff, 0xd9]);
const TINY_JPEG_B64 = TINY_JPEG_BYTES.toString('base64');
const TINY_PNG_B64 = Buffer.from(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
  'base64',
).toString('base64');

afterEach(() => {
  while (tmpDirs.length > 0) {
    const dir = tmpDirs.pop()!;
    rmSync(dir, { recursive: true, force: true });
  }
});

describe('Phase 4: Loopback-only MLX pointer validation & 16pt AX verification', () => {
  it('enforces strict loopback-only http:// URLs and rejects remote hosts, HTTPS, credentials, and IP tricks', () => {
    expect(validateLoopbackPointerURL('http://127.0.0.1:8080/v1/point')).toBe('http://127.0.0.1:8080/v1/point');
    expect(validateLoopbackPointerURL('http://localhost:9001/v1/chat/completions')).toBe(
      'http://localhost:9001/v1/chat/completions',
    );
    expect(validateLoopbackPointerURL('http://[::1]:8080/point')).toBe('http://[::1]:8080/point');

    const badUrls = [
      'https://evil.com/v1/point',
      'http://10.0.0.1:8080/v1/point',
      'http://192.168.1.50:8080/v1/point',
      'http://user:pass@127.0.0.1:8080/v1/point',
      'http://admin@localhost:8080/v1/point',
      'https://127.0.0.1:8080/v1/point',
      'http://127.0.0.1.evil.com/v1/point',
      'http://0x7f000001:8080/v1/point',
      'http://2130706433:8080/v1/point',
      'file:///etc/passwd',
      'http://127.0.0.1:0/v1/point',
      '',
    ];
    for (const url of badUrls) {
      expect(() => validateLoopbackPointerURL(url), `should reject ${url}`).toThrow(
        expect.objectContaining({ status: 400, code: 'loopback_required' }),
      );
    }
  });

  it('rejects HTTP redirects in queryLocalMlxPointer and parses both Dexter-1 JSON and OpenAI chat completions', async () => {
    const srv: HttpServer = createHttpServer((req, res) => {
      if (req.url === '/redirect') {
        res.writeHead(302, { location: 'https://evil.com/steal' });
        res.end();
        return;
      }
      if (req.url === '/v1/point') {
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ x: 142, y: 88, confidence: 0.94, label: 'Submit' }));
        return;
      }
      if (req.url === '/v1/chat/completions') {
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(
          JSON.stringify({
            choices: [
              {
                message: {
                  content: '{"x": 310, "y": 44, "confidence": 0.87, "label": "Search"}',
                },
              },
            ],
          }),
        );
        return;
      }
      res.writeHead(404).end();
    });

    await new Promise<void>((resolve) => srv.listen(0, '127.0.0.1', () => resolve()));
    const addr = srv.address();
    const port = typeof addr === 'object' && addr ? addr.port : 0;

    try {
      await expect(
        queryLocalMlxPointer({
          endpointUrl: `http://127.0.0.1:${port}/redirect`,
          imageBase64: TINY_PNG_B64,
          mimeType: 'image/png',
          instruction: 'Click Submit',
        }),
      ).rejects.toMatchObject({ status: 502 });

      const direct = await queryLocalMlxPointer({
        endpointUrl: `http://127.0.0.1:${port}/v1/point`,
        imageBase64: TINY_PNG_B64,
        mimeType: 'image/png',
        width: 1280,
        height: 720,
        instruction: 'Submit button',
      });
      expect(direct).toEqual({ x: 142, y: 88, confidence: 0.94, label: 'Submit' });

      const openai = await queryLocalMlxPointer({
        endpointUrl: `http://127.0.0.1:${port}/v1/chat/completions`,
        imageBase64: TINY_PNG_B64,
        mimeType: 'image/png',
        instruction: 'Search bar',
      });
      expect(openai).toEqual({ x: 310, y: 44, confidence: 0.87, label: 'Search' });
    } finally {
      await new Promise<void>((resolve) => srv.close(() => resolve()));
    }
  });

  it('verifies grounding coordinates within 16pt AX element tolerance honestly', () => {
    const elements: DesktopElementRef[] = [
      { n: 1, role: 'AXButton', name: 'Save', x: 100, y: 200, w: 80, h: 32 },
      { n: 2, role: 'AXTextField', name: 'Title', x: 100, y: 50, w: 300, h: 30 },
    ];

    // Inside element #1 -> distance 0
    expect(verifyGroundingWithinTolerance({ x: 140, y: 216 }, elements, 16)).toEqual({
      verifiedWithinPt: true,
      matchedElementRef: 1,
      matchedElementName: 'Save',
      distancePt: 0,
    });

    // 10pt outside right edge of element #1 -> still within 16pt
    expect(verifyGroundingWithinTolerance({ x: 190, y: 216 }, elements, 16)).toEqual({
      verifiedWithinPt: true,
      matchedElementRef: 1,
      matchedElementName: 'Save',
      distancePt: 10,
    });

    // 25pt outside -> verifiedWithinPt: false with honest distance
    expect(verifyGroundingWithinTolerance({ x: 205, y: 216 }, elements, 16)).toEqual({
      verifiedWithinPt: false,
      nearestElementRef: 1,
      distancePt: 25,
    });

    // Empty element list -> verifiedWithinPt: false
    expect(verifyGroundingWithinTolerance({ x: 10, y: 10 }, [], 16)).toEqual({
      verifiedWithinPt: false,
    });
  });
});

describe('Phase 4: desktop_point tool registration, MLX lane + 16pt verification & Vision OCR fallback', () => {
  it('registers desktop_point as the 4th dynamic read-only desktop tool', () => {
    expect(SUPERSPACE_TOOLS).toContain('desktop_point');
    expect(DESKTOP_TOOL_NAMES).toEqual([
      'desktop_targets',
      'desktop_observe',
      'desktop_act',
      'desktop_point',
      'desktop_request_grant',
    ]);
    const spec = TOOL_SPECS.find((t) => t.name === 'desktop_point');
    expect(spec).toBeDefined();
    expect(spec?.readOnly).toBe(true);

    expect(getToolSpecsForSession({ includeDesktopTools: false }).some((t) => t.name === 'desktop_point')).toBe(false);
    expect(getToolSpecsForSession({ includeDesktopTools: true }).some((t) => t.name === 'desktop_point')).toBe(true);

    const exposedMcp = superspaceTools(async () => ({ text: 'ok' }), { includeDesktopTools: true });
    const reg = (exposedMcp.instance as unknown as { _registeredTools: Record<string, unknown> })._registeredTools;
    expect(reg['desktop_point']).toBeDefined();
  });

  it('grounds via local MLX pointer + 16pt AX verification with zero persisted images, and seamlessly falls back to native Vision OCR', async () => {
    let mlxShouldFail = false;
    const mlxSrv: HttpServer = createHttpServer((_req, res) => {
      if (mlxShouldFail) {
        res.writeHead(503).end();
        return;
      }
      res.writeHead(200, { 'content-type': 'application/json' });
      // Returns 2x Retina pixel coordinates (290, 430) -> maps to (145, 215) in AX points at scaleFactor=2
      res.end(JSON.stringify({ x: 290, y: 430, confidence: 0.96, label: 'Save' }));
    });
    await new Promise<void>((resolve) => mlxSrv.listen(0, '127.0.0.1', () => resolve()));
    const addr = mlxSrv.address();
    const mlxPort = typeof addr === 'object' && addr ? addr.port : 0;

    try {
      const grants = new DesktopGrantStore({
        allowDesktopMode: false,
        mlxPointerEnabled: true,
        mlxPointerURL: `http://127.0.0.1:${mlxPort}/v1/point`,
      });
      const grant = grants.grant({
        sessionId: 'sess-p4',
        deviceId: 'mac-studio',
        posture: 'guide',
        appName: 'Notes',
        bundleId: 'com.apple.Notes',
        pid: 4100,
        windowId: 77,
      });

      let nativePointCalls = 0;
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
            frameId: 'frame-mlx-1',
            displayTimeMs: Date.now(),
            deviceId: 'mac-studio',
            pid: 4100,
            windowId: 77,
            axRevision: 1,
            scaleFactor: 2,
          },
          elements: [{ n: 3, role: 'AXButton', name: 'Save', x: 100, y: 200, w: 80, h: 30 }],
          image: { mimeType: 'image/png', data: TINY_PNG_B64, width: 1000, height: 600, frameId: 'frame-mlx-1' },
        }),
        act: async () => ({ executedCount: 0, summaries: [] }),
        point: async (params) => {
          nativePointCalls += 1;
          return {
            ok: true,
            frameId: params.frameId ?? 'frame-ocr-2',
            x: 152,
            y: 212,
            confidence: 0.88,
            matchedText: 'Save',
            source: 'vision_ocr',
          };
        },
      };

      const controller = new DesktopAgentController({ grants, bridge });

      // 1. MLX enabled & reachable -> converts 2x pixel coords (290,430) to (145,215)pt + 16pt AX verification, returns ZERO binary images!
      const mlxAns = await controller.point('sess-p4', {
        grantId: grant.id,
        instruction: 'Find the Save button',
      });
      expect(mlxAns.error).toBeUndefined();
      expect(mlxAns.images).toBeUndefined();
      expect(nativePointCalls).toBe(0);
      const parsedMlx = JSON.parse(mlxAns.text) as Record<string, unknown>;
      expect(parsedMlx).toMatchObject({
        ok: true,
        grantId: grant.id,
        frameId: 'frame-mlx-1',
        x: 145,
        y: 215,
        confidence: 0.96,
        source: 'mlx_pointer',
        verifiedWithinPt: true,
        matchedRef: 3,
        distancePt: 0,
      });

      // Storyboard records zero screenshot bytes
      const story = controller.storyboard.list('sess-p4');
      expect(story).toHaveLength(1);
      expect(story[0]!.hasScreenshot).toBe(false);
      expect(story[0]!.imageBytes).toBe(0);
      expect(JSON.stringify(story)).not.toContain(TINY_PNG_B64);

      // 2. MLX server errors -> seamless fallback to native macOS bridge.point (Vision OCR)
      mlxShouldFail = true;
      const fallbackAns = await controller.point('sess-p4', {
        grantId: grant.id,
        instruction: 'Find the Save button',
      });
      expect(fallbackAns.error).toBeUndefined();
      expect(fallbackAns.images).toBeUndefined();
      expect(nativePointCalls).toBe(1);
      const parsedFallback = JSON.parse(fallbackAns.text) as Record<string, unknown>;
      expect(parsedFallback).toMatchObject({
        ok: true,
        grantId: grant.id,
        x: 152,
        y: 212,
        source: 'vision_ocr',
        matchedText: 'Save',
        verifiedWithinPt: true,
        matchedRef: 3,
      });

      // 3. MLX disabled -> directly uses native Vision OCR fallback without hitting MLX server
      grants.updateSettings({ mlxPointerEnabled: false });
      const directNative = await controller.point('sess-p4', {
        grantId: grant.id,
        instruction: 'Find the Save button',
      });
      expect(nativePointCalls).toBe(2);
      expect(JSON.parse(directNative.text)).toMatchObject({ ok: true, source: 'vision_ocr' });

      // 4. Unauthorized session fails closed
      await expect(
        controller.point('other-session', { grantId: grant.id, instruction: 'Find Save' }),
      ).rejects.toMatchObject({ status: 403, code: 'grant_invalid' });
    } finally {
      await new Promise<void>((resolve) => mlxSrv.close(() => resolve()));
    }
  });

  it('converts 2x Retina MLX pixel coordinates (900, 500) to AX point space (450, 250) and matches the exact AX element', async () => {
    expect(convertImageCoordsToPointSpace({ x: 900, y: 500 }, 2)).toEqual({ x: 450, y: 250 });

    let mode: 'pixels' | 'normalized' = 'pixels';
    const mlxSrv: HttpServer = createHttpServer((_req, res) => {
      res.writeHead(200, { 'content-type': 'application/json' });
      if (mode === 'pixels') {
        res.end(JSON.stringify({ x: 900, y: 500, confidence: 0.95, label: 'Export' }));
      } else {
        // Normalized [0..1] over 1800x1000 Retina image -> (900px, 500px) -> (450pt, 250pt) at scaleFactor=2
        res.end(JSON.stringify({ x: 0.5, y: 0.5, normalized: true, confidence: 0.93, label: 'Export' }));
      }
    });
    await new Promise<void>((resolve) => mlxSrv.listen(0, '127.0.0.1', () => resolve()));
    const addr = mlxSrv.address();
    const mlxPort = typeof addr === 'object' && addr ? addr.port : 0;

    try {
      const grants = new DesktopGrantStore({
        allowDesktopMode: false,
        mlxPointerEnabled: true,
        mlxPointerURL: `http://127.0.0.1:${mlxPort}/v1/point`,
      });
      const grant = grants.grant({
        sessionId: 'sess-retina',
        deviceId: 'mac-retina',
        posture: 'app',
        appName: 'Preview',
        bundleId: 'com.apple.Preview',
        pid: 5100,
        windowId: 91,
      });

      const bridge: DesktopBridgeDriver = {
        connectedClients: () => [
          {
            deviceId: 'mac-retina',
            connectedAt: Date.now(),
            capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
          },
        ],
        isConnected: (d) => d === 'mac-retina',
        listTargets: async () => [],
        observe: async () => ({
          fence: {
            frameId: 'frame-retina-1',
            displayTimeMs: Date.now(),
            deviceId: 'mac-retina',
            pid: 5100,
            windowId: 91,
            axRevision: 2,
            scaleFactor: 2,
          },
          elements: [
            { n: 1, role: 'AXButton', name: 'Cancel', x: 50, y: 50, w: 80, h: 30 },
            { n: 7, role: 'AXButton', name: 'Export', x: 420, y: 235, w: 90, h: 32 },
          ],
          image: { mimeType: 'image/png', data: TINY_PNG_B64, width: 1800, height: 1000, frameId: 'frame-retina-1' },
        }),
        act: async () => ({ executedCount: 0, summaries: [] }),
      };

      const controller = new DesktopAgentController({ grants, bridge });

      // Raw 2x Retina pixels (900, 500) -> (450, 250)pt -> matches AX element #7 ("Export")
      const pixelAns = await controller.point('sess-retina', {
        grantId: grant.id,
        instruction: 'Click Export',
      });
      expect(JSON.parse(pixelAns.text)).toMatchObject({
        ok: true,
        x: 450,
        y: 250,
        source: 'mlx_pointer',
        verifiedWithinPt: true,
        matchedRef: 7,
        distancePt: 0,
      });

      // Normalized [0..1] on 1800x1000 Retina image -> (900px, 500px) -> (450pt, 250pt) -> matches AX element #7
      mode = 'normalized';
      const normAns = await controller.point('sess-retina', {
        grantId: grant.id,
        instruction: 'Click Export',
      });
      expect(JSON.parse(normAns.text)).toMatchObject({
        ok: true,
        x: 450,
        y: 250,
        source: 'mlx_pointer',
        verifiedWithinPt: true,
        matchedRef: 7,
        distancePt: 0,
      });
    } finally {
      await new Promise<void>((resolve) => mlxSrv.close(() => resolve()));
    }
  });

  it('strictly matches frameId when verifying native point results against cached AX elements (frame B never matches frame A cache)', async () => {
    const grants = new DesktopGrantStore({ allowDesktopMode: false, mlxPointerEnabled: false });
    const grant = grants.grant({
      sessionId: 'sess-frame-match',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Notes',
      bundleId: 'com.apple.Notes',
      pid: 6100,
      windowId: 101,
    });

    let returnedFrameId = 'frame-B';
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
          frameId: 'frame-A',
          displayTimeMs: Date.now(),
          deviceId: 'mac-studio',
          pid: 6100,
          windowId: 101,
          axRevision: 1,
          scaleFactor: 2,
        },
        elements: [{ n: 4, role: 'AXButton', name: 'Save', x: 100, y: 200, w: 80, h: 30 }],
      }),
      act: async () => ({ executedCount: 0, summaries: [] }),
      point: async () => ({
        ok: true,
        frameId: returnedFrameId,
        x: 140,
        y: 215,
        confidence: 0.9,
        matchedText: 'Save',
        source: 'vision_ocr',
      }),
    };

    const controller = new DesktopAgentController({ grants, bridge });

    // Populate cached AX table for frame-A
    await controller.observe('sess-frame-match', { grantId: grant.id, includeScreenshot: false });

    // Native point returns frame-B -> MUST NOT match frame-A's cached AX element #4!
    returnedFrameId = 'frame-B';
    const mismatchRes = JSON.parse(
      (await controller.point('sess-frame-match', { grantId: grant.id, instruction: 'Save' })).text,
    ) as Record<string, unknown>;
    expect(mismatchRes.frameId).toBe('frame-B');
    expect(mismatchRes.matchedRef).toBeUndefined();
    expect(mismatchRes.verifiedWithinPt).toBeUndefined();

    // Native point returns matching frame-A -> verifies cleanly against frame-A's AX element #4!
    returnedFrameId = 'frame-A';
    const matchRes = JSON.parse(
      (await controller.point('sess-frame-match', { grantId: grant.id, instruction: 'Save', frameId: 'frame-A' })).text,
    ) as Record<string, unknown>;
    expect(matchRes).toMatchObject({
      frameId: 'frame-A',
      verifiedWithinPt: true,
      matchedRef: 4,
      distancePt: 0,
    });
  });
});

describe('Phase 4: Remote Tailscale device bridge, release_all delivery, lease cleanup, and ephemeral peek unlink', () => {
  it('supports remote register/poll/respond RPC round-trips using imageBase64, rejects remote imagePath without touching host files, delivers release_all, and cleans up leases on disconnect', async () => {
    const stateDir = mkTmp('ss-remote-bridge-');
    const grants = new DesktopGrantStore({ allowDesktopMode: true });
    const disconnected: string[] = [];
    const bridge = new DesktopBridgeServer({
      stateDir,
      remoteIdleTimeoutMs: 5_000,
      onDeviceDisconnect: (deviceId) => {
        disconnected.push(deviceId);
        grants.releasePointerLease(deviceId, undefined, undefined, 'device_disconnected');
      },
    });
    grants.setOnPointerLeaseReleased((lease, reason) => {
      bridge.notifyReleaseAll(lease.deviceId, reason);
    });

    try {
      const reg = bridge.registerRemoteClient({
        deviceId: 'mbp-tailnet',
        capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
      });
      expect(reg.ok).toBe(true);
      expect(bridge.isConnected('mbp-tailnet')).toBe(true);
      expect(bridge.connectedClients()).toEqual([
        expect.objectContaining({ deviceId: 'mbp-tailnet', transport: 'remote' }),
      ]);

      // Wrong remote token fails closed (401)
      await expect(
        bridge.pollRemoteClient({ deviceId: 'mbp-tailnet', remoteToken: '0'.repeat(64), timeoutMs: 50 }),
      ).rejects.toMatchObject({ status: 401, code: 'remote_auth_invalid' });

      // 1. Round-trip `point` RPC over remote register/poll/respond
      const poll1 = bridge.pollRemoteClient({
        deviceId: 'mbp-tailnet',
        remoteToken: reg.remoteToken,
        timeoutMs: 2_000,
      });
      const pointPromise = bridge.point({
        grantId: 'dgrant-1',
        deviceId: 'mbp-tailnet',
        instruction: 'Click Compose',
        posture: 'app',
        pid: 999,
      });
      const polled1 = await poll1;
      expect(polled1.messages).toHaveLength(1);
      const reqMsg = polled1.messages[0]!;
      expect(reqMsg.op).toBe('req');
      expect(reqMsg.method).toBe('point');
      bridge.respondRemoteClient({
        deviceId: 'mbp-tailnet',
        remoteToken: reg.remoteToken,
        reqId: reqMsg.reqId!,
        ok: true,
        result: {
          ok: true,
          frameId: 'remote-frame-1',
          x: 240,
          y: 120,
          confidence: 0.91,
          matchedText: 'Compose',
          source: 'vision_ocr',
        },
      });
      const pointRes = await pointPromise;
      expect(pointRes).toMatchObject({
        ok: true,
        frameId: 'remote-frame-1',
        x: 240,
        y: 120,
        source: 'vision_ocr',
      });

      // 2a. Round-trip `peek` RPC over remote Tailscale MUST use bounded `imageBase64`
      const poll2 = bridge.pollRemoteClient({
        deviceId: 'mbp-tailnet',
        remoteToken: reg.remoteToken,
        timeoutMs: 2_000,
      });
      const peekPromise = bridge.peek({
        grantId: 'dgrant-1',
        deviceId: 'mbp-tailnet',
        posture: 'app',
      });
      const polled2 = await poll2;
      expect(polled2.messages[0]?.method).toBe('peek');
      bridge.respondRemoteClient({
        deviceId: 'mbp-tailnet',
        remoteToken: reg.remoteToken,
        reqId: polled2.messages[0]!.reqId!,
        ok: true,
        result: {
          ok: true,
          frameId: 'peek-remote-f1',
          mimeType: 'image/jpeg',
          imageBase64: TINY_JPEG_B64,
          bytes: TINY_JPEG_BYTES.byteLength,
          width: 640,
          height: 360,
        },
      });
      const peekRes = await peekPromise;
      expect(peekRes.ok).toBe(true);
      expect(peekRes.frameId).toBe('peek-remote-f1');
      expect(peekRes.mimeType).toBe('image/jpeg');
      expect(peekRes.data.equals(TINY_JPEG_BYTES)).toBe(true);

      // 2b. Remote client attempting to pass host-local `imagePath` MUST be ignored/rejected without reading or unlinking host file!
      const hostSensitiveFile = join(stateDir, 'host-local-secret.jpg');
      writeFileSync(hostSensitiveFile, TINY_JPEG_BYTES, { mode: 0o600 });
      chmodSync(hostSensitiveFile, 0o600);

      const poll2b = bridge.pollRemoteClient({
        deviceId: 'mbp-tailnet',
        remoteToken: reg.remoteToken,
        timeoutMs: 2_000,
      });
      const badPeekPromise = bridge.peek({
        grantId: 'dgrant-1',
        deviceId: 'mbp-tailnet',
        posture: 'app',
      });
      const polled2b = await poll2b;
      bridge.respondRemoteClient({
        deviceId: 'mbp-tailnet',
        remoteToken: reg.remoteToken,
        reqId: polled2b.messages[0]!.reqId!,
        ok: true,
        result: {
          ok: true,
          frameId: 'peek-bad-path',
          mimeType: 'image/jpeg',
          imagePath: hostSensitiveFile,
          bytes: TINY_JPEG_BYTES.byteLength,
        },
      });
      await expect(badPeekPromise).rejects.toMatchObject({ status: 502, code: 'invalid_peek_response' });
      // Host file was NEVER read or unlinked!
      expect(existsSync(hostSensitiveFile)).toBe(true);

      // Remote observe with imagePath also ignores imagePath and leaves host file untouched!
      const pollObs = bridge.pollRemoteClient({
        deviceId: 'mbp-tailnet',
        remoteToken: reg.remoteToken,
        timeoutMs: 2_000,
      });
      const obsPromise = bridge.observe({
        grantId: 'dgrant-1',
        deviceId: 'mbp-tailnet',
        posture: 'app',
        appName: 'Safari',
        pid: 999,
      });
      const polledObs = await pollObs;
      bridge.respondRemoteClient({
        deviceId: 'mbp-tailnet',
        remoteToken: reg.remoteToken,
        reqId: polledObs.messages[0]!.reqId!,
        ok: true,
        result: {
          fence: { frameId: 'obs-remote-1', displayTimeMs: Date.now(), deviceId: 'mbp-tailnet', pid: 999, axRevision: 1, scaleFactor: 2 },
          elements: [],
          imagePath: hostSensitiveFile,
        },
      });
      const obsRes = await obsPromise;
      expect(obsRes.image).toBeUndefined();
      expect(existsSync(hostSensitiveFile)).toBe(true);

      // 3. Pointer lease + release_all event delivery + automatic lease cleanup on disconnect
      const dGrant = grants.grant({
        sessionId: 'sess-remote',
        deviceId: 'mbp-tailnet',
        posture: 'desktop',
      });
      grants.acquirePointerLease('mbp-tailnet', 'sess-remote', dGrant.id);
      expect(grants.getPointerLease('mbp-tailnet')).toBeDefined();

      const pollRelease = bridge.pollRemoteClient({
        deviceId: 'mbp-tailnet',
        remoteToken: reg.remoteToken,
        timeoutMs: 2_000,
      });
      bridge.notifyReleaseAll('mbp-tailnet', 'emergency_stop');
      const releaseMsgs = await pollRelease;
      expect(releaseMsgs.messages).toEqual([
        { op: 'event', event: 'release_all', reason: 'emergency_stop' },
      ]);

      // Disconnect cleans up the active pointer lease automatically
      bridge.disconnectRemoteClient('mbp-tailnet', reg.remoteToken);
      expect(bridge.isConnected('mbp-tailnet')).toBe(false);
      expect(disconnected).toContain('mbp-tailnet');
      expect(grants.getPointerLease('mbp-tailnet')).toBeUndefined();
    } finally {
      await bridge.close();
    }
  });

  it('keeps local Unix-socket 0600 ephemeral imagePath handoff on peek and unlinks immediately after read', async () => {
    const stateDir = mkTmp('ss-unix-peek-');
    const bridge = new DesktopBridgeServer({ stateDir });
    await bridge.start();
    const token = readFileSync(bridge.tokenPath, 'utf8').trim();
    const ephemeralFile = join(stateDir, 'ephemeral-local-peek.jpg');
    writeFileSync(ephemeralFile, TINY_JPEG_BYTES, { mode: 0o600 });
    chmodSync(ephemeralFile, 0o600);

    const sock = connectUnix(bridge.socketPath);
    sock.setEncoding('utf8');

    try {
      await new Promise<void>((resolve, reject) => {
        let buf = '';
        sock.on('error', reject);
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
            } else if (msg.op === 'req' && msg.method === 'peek') {
              sock.write(
                JSON.stringify({
                  op: 'res',
                  reqId: msg.reqId,
                  ok: true,
                  result: {
                    ok: true,
                    frameId: 'unix-peek-1',
                    mimeType: 'image/jpeg',
                    imagePath: ephemeralFile,
                    bytes: TINY_JPEG_BYTES.byteLength,
                    width: 640,
                    height: 360,
                  },
                }) + '\n',
              );
            }
          }
        });
        sock.on('connect', () => {
          sock.write(
            JSON.stringify({
              op: 'hello',
              token,
              deviceId: 'local-mac',
              capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
            }) + '\n',
          );
        });
      });

      expect(existsSync(ephemeralFile)).toBe(true);
      const peekRes = await bridge.peek({
        grantId: 'dgrant-local',
        deviceId: 'local-mac',
        posture: 'app',
      });
      expect(peekRes.ok).toBe(true);
      expect(peekRes.frameId).toBe('unix-peek-1');
      expect(peekRes.data.equals(TINY_JPEG_BYTES)).toBe(true);
      // Same-Mac 0600 file MUST be unlinked immediately after reading!
      expect(existsSync(ephemeralFile)).toBe(false);
    } finally {
      sock.destroy();
      await bridge.close();
    }
  });

  it('enforces DesktopApprovalCropCache max-16 cap, 5-minute TTL, and clearing hooks', () => {
    let now = 1_000_000;
    const cache = new DesktopApprovalCropCache({ nowFn: () => now });

    for (let i = 1; i <= 18; i++) {
      cache.set({
        requestId: `req-${i}`,
        sessionId: i % 2 === 0 ? 'sess-a' : 'sess-b',
        grantId: 'dgrant-x',
        mimeType: 'image/jpeg',
        data: TINY_JPEG_BYTES,
      });
    }
    // Max 16 entries: req-1 and req-2 evicted
    expect(cache.size()).toBe(16);
    expect(cache.get('req-1')).toBeUndefined();
    expect(cache.get('req-2')).toBeUndefined();
    expect(cache.get('req-3')).toBeDefined();
    expect(cache.get('req-18')).toBeDefined();

    // Clear by requestId (on approval resolve)
    cache.delete('req-18');
    expect(cache.get('req-18')).toBeUndefined();

    // Clear by sessionId
    cache.clearSession('sess-a');
    expect(cache.get('req-4')).toBeUndefined();
    expect(cache.get('req-3')).toBeDefined();

    // TTL expiry after 5 minutes
    now += 5 * 60_000 + 1;
    expect(cache.get('req-3')).toBeUndefined();
    expect(cache.size()).toBe(0);
  });
});

describe('Phase 4: Live HTTP /api/desktop/* endpoints (settings loopback, remote bridge, approval crops, peek, emergency-stop)', () => {
  it('enforces loopback-only mlxPointerURL, remote bridge auth/RPC, no-store crops & peek, and 1-tap emergency-stop', async () => {
    const ROOT = fileURLToPath(new URL('..', import.meta.url));
    const FAKE = join(ROOT, 'tools', 'fake-claude.ts');
    const root = mkTmp('ss-p4-http-');
    const stateDir = join(root, 'state');
    const claudeDir = join(root, 'claude');
    mkdirSync(join(claudeDir, 'projects'), { recursive: true });
    writeFileSync(
      join(claudeDir, '.claude.json'),
      JSON.stringify({ projects: { [root]: { hasTrustDialogAccepted: true } } }),
    );
    const port = 5600 + Math.floor(Math.random() * 400);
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
      let ready = false;
      for (let i = 0; i < 150 && !ready; i++) {
        await new Promise((r) => setTimeout(r, 80));
        const h = await fetch(`${origin}/api/health`).then((r) => r.json(), () => undefined);
        if (h?.ready) ready = true;
      }
      expect(ready).toBe(true);

      const secret = readFileSync(join(stateDir, 'secret'), 'utf8').trim();
      const headers = {
        'content-type': 'application/json',
        origin,
        'x-superspace-key': secret,
      };

      // 1. PATCH /api/desktop/settings rejects non-loopback mlxPointerURL with 400 / loopback_required
      for (const badUrl of ['https://evil.com/v1/point', 'http://10.0.0.1:8080/v1/point', 'http://u:p@127.0.0.1:8080/point']) {
        const badRes = await fetch(`${origin}/api/desktop/settings`, {
          method: 'PATCH',
          headers,
          body: JSON.stringify({ mlxPointerEnabled: true, mlxPointerURL: badUrl }),
        });
        expect(badRes.status).toBe(400);
        expect(((await badRes.json()) as { code?: string }).code).toBe('loopback_required');
      }

      // Accepts valid loopback http://127.0.0.1:8080/v1/point
      const okSettings = await fetch(`${origin}/api/desktop/settings`, {
        method: 'PATCH',
        headers,
        body: JSON.stringify({ mlxPointerEnabled: true, mlxPointerURL: 'http://127.0.0.1:8080/v1/point' }),
      });
      expect(okSettings.status).toBe(200);
      expect(await okSettings.json()).toEqual({
        allowDesktopMode: false,
        mlxPointerEnabled: true,
        mlxPointerURL: 'http://127.0.0.1:8080/v1/point',
      });

      // 2. Create a session & register a remote Mac over /api/desktop/remote/register
      const createdRes = await fetch(`${origin}/api/sessions`, {
        method: 'POST',
        headers,
        body: JSON.stringify({ cwd: root, prompt: 'hello phase 4', clientId: 'p4-test-1' }),
      });
      expect(createdRes.status).toBe(200);
      const created = (await createdRes.json()) as { id: string };

      // Cross-origin remote registration rejected (403)
      const evilOriginReg = await fetch(`${origin}/api/desktop/remote/register`, {
        method: 'POST',
        headers: {
          'content-type': 'application/json',
          origin: 'https://evil.com',
          'x-superspace-key': secret,
        },
        body: JSON.stringify({ deviceId: 'macbook-pro-remote' }),
      });
      expect(evilOriginReg.status).toBe(403);

      // Valid paired remote registration succeeds
      const regRes = await fetch(`${origin}/api/desktop/remote/register`, {
        method: 'POST',
        headers: {
          'content-type': 'application/json',
          'x-superspace-key': secret,
        },
        body: JSON.stringify({
          deviceId: 'macbook-pro-remote',
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        }),
      });
      expect(regRes.status).toBe(200);
      const reg = (await regRes.json()) as { ok: true; deviceId: string; remoteToken: string };
      expect(reg.deviceId).toBe('macbook-pro-remote');

      // Issue an active App grant for that remote Mac
      const grantRes = await fetch(`${origin}/api/desktop/grants`, {
        method: 'POST',
        headers,
        body: JSON.stringify({
          sessionId: created.id,
          deviceId: 'macbook-pro-remote',
          posture: 'app',
          appName: 'Safari',
          bundleId: 'com.apple.Safari',
          pid: 4321,
          windowId: 88,
        }),
      });
      expect(grantRes.status).toBe(200);
      const { grant } = (await grantRes.json()) as { grant: { id: string } };

      // 3. Ephemeral approval crop upload + no-store GET (401 unauth, 404 missing, 200 present)
      const missingCrop = await fetch(`${origin}/api/desktop/approvals/req-missing/crop`, {
        headers: { 'x-superspace-key': secret },
      });
      expect(missingCrop.status).toBe(404);
      expect(missingCrop.headers.get('cache-control')).toBe('no-store');

      const uploadCrop = await fetch(`${origin}/api/desktop/approvals/req-p4-crop/crop`, {
        method: 'POST',
        headers: { 'content-type': 'application/json', 'x-superspace-key': secret },
        body: JSON.stringify({
          sessionId: created.id,
          grantId: grant.id,
          mimeType: 'image/jpeg',
          imageBase64: TINY_JPEG_B64,
          width: 320,
          height: 180,
        }),
      });
      expect(uploadCrop.status).toBe(200);

      const unauthCrop = await fetch(`${origin}/api/desktop/approvals/req-p4-crop/crop`);
      expect(unauthCrop.status).toBe(401);

      const gotCrop = await fetch(`${origin}/api/desktop/approvals/req-p4-crop/crop`, {
        headers: { 'x-superspace-key': secret },
      });
      expect(gotCrop.status).toBe(200);
      expect(gotCrop.headers.get('cache-control')).toBe('no-store');
      expect(gotCrop.headers.get('x-content-type-options')).toBe('nosniff');
      expect(gotCrop.headers.get('content-type')).toBe('image/jpeg');
      expect(Buffer.from(await gotCrop.arrayBuffer()).equals(TINY_JPEG_BYTES)).toBe(true);

      // 4. Human-only single-frame "Peek Live" via GET /api/desktop/peek/:grantId
      const unauthPeek = await fetch(`${origin}/api/desktop/peek/${encodeURIComponent(grant.id)}`);
      expect(unauthPeek.status).toBe(401);

      const remotePollForPeek = fetch(`${origin}/api/desktop/remote/poll`, {
        method: 'POST',
        headers: { 'content-type': 'application/json', 'x-superspace-key': secret },
        body: JSON.stringify({
          deviceId: 'macbook-pro-remote',
          remoteToken: reg.remoteToken,
          timeoutMs: 3_000,
        }),
      });
      const peekReq = fetch(`${origin}/api/desktop/peek/${encodeURIComponent(grant.id)}`, {
        headers: { 'x-superspace-key': secret },
      });

      const pollPeekRes = (await (await remotePollForPeek).json()) as {
        ok: true;
        messages: DesktopRemoteRpcEnvelope[];
      };
      expect(pollPeekRes.messages).toHaveLength(1);
      expect(pollPeekRes.messages[0]?.method).toBe('peek');

      const respondPeek = await fetch(`${origin}/api/desktop/remote/respond`, {
        method: 'POST',
        headers: { 'content-type': 'application/json', 'x-superspace-key': secret },
        body: JSON.stringify({
          deviceId: 'macbook-pro-remote',
          remoteToken: reg.remoteToken,
          reqId: pollPeekRes.messages[0]!.reqId,
          ok: true,
          result: {
            ok: true,
            frameId: 'peek-live-1',
            mimeType: 'image/jpeg',
            imageBase64: TINY_JPEG_B64,
            bytes: TINY_JPEG_BYTES.byteLength,
            width: 640,
            height: 360,
          },
        }),
      });
      expect(respondPeek.status).toBe(200);

      const peekHttpRes = await peekReq;
      expect(peekHttpRes.status).toBe(200);
      expect(peekHttpRes.headers.get('cache-control')).toBe('no-store');
      expect(peekHttpRes.headers.get('x-content-type-options')).toBe('nosniff');
      expect(peekHttpRes.headers.get('x-desktop-frame-id')).toBe('peek-live-1');
      expect(Buffer.from(await peekHttpRes.arrayBuffer()).equals(TINY_JPEG_BYTES)).toBe(true);

      // Peek snapshot is NEVER persisted to storyboard!
      const sb = (await (
        await fetch(`${origin}/api/desktop/storyboard?sessionId=${encodeURIComponent(created.id)}`, {
          headers: { 'x-superspace-key': secret },
        })
      ).json()) as { entries: unknown[] };
      expect(sb.entries).toHaveLength(0);

      // 5. 1-tap POST /api/desktop/emergency-stop revokes all grants, emits release_all to remote Mac, and clears crops!
      const pollForStop = fetch(`${origin}/api/desktop/remote/poll`, {
        method: 'POST',
        headers: { 'content-type': 'application/json', 'x-superspace-key': secret },
        body: JSON.stringify({
          deviceId: 'macbook-pro-remote',
          remoteToken: reg.remoteToken,
          timeoutMs: 3_000,
        }),
      });
      const stopRes = await fetch(`${origin}/api/desktop/emergency-stop`, {
        method: 'POST',
        headers,
        body: JSON.stringify({}),
      });
      expect(stopRes.status).toBe(200);
      const stopJson = (await stopRes.json()) as {
        ok: boolean;
        revoked: number;
        notifiedClients: number;
        clearedCrops: number;
      };
      expect(stopJson).toMatchObject({ ok: true, revoked: 1, notifiedClients: 1, clearedCrops: 1 });

      const stopEvents = (await (await pollForStop).json()) as { messages: DesktopRemoteRpcEnvelope[] };
      expect(stopEvents.messages).toEqual([{ op: 'event', event: 'release_all', reason: 'emergency_stop' }]);

      // Ephemeral crop cleared immediately -> 404
      const cropAfterStop = await fetch(`${origin}/api/desktop/approvals/req-p4-crop/crop`, {
        headers: { 'x-superspace-key': secret },
      });
      expect(cropAfterStop.status).toBe(404);

      // Peek fails closed after grant revocation -> 404
      const peekAfterStop = await fetch(`${origin}/api/desktop/peek/${encodeURIComponent(grant.id)}`, {
        headers: { 'x-superspace-key': secret },
      });
      expect(peekAfterStop.status).toBe(404);
    } finally {
      host.kill('SIGTERM');
      await new Promise<void>((resolve) => {
        const t = setTimeout(resolve, 2_000);
        host.once('exit', () => {
          clearTimeout(t);
          resolve();
        });
      });
    }
  }, 20_000);
});

describe('Phase 4: Optional Live Realtime Lane Adapter & Router safety invariants', () => {
  it('defaults to OFF, normalizes Gemini/OpenAI envelopes, and strictly enforces Always-Confirm, Hard-Deny, Plan cap, and allowDesktopMode fail-closed', async () => {
    const grants = new DesktopGrantStore({ allowDesktopMode: false });
    const appGrant = grants.grant({
      sessionId: 'sess-rt',
      deviceId: 'mac-studio',
      posture: 'app',
      appName: 'Linear',
      bundleId: 'com.linear',
      pid: 777,
      windowId: 12,
    });

    const actLog: unknown[] = [];
    const bridge: DesktopBridgeDriver = {
      connectedClients: () => [
        {
          deviceId: 'mac-studio',
          connectedAt: Date.now(),
          capabilities: { screenRecording: true, accessibility: true, inputMonitoring: true },
        },
      ],
      isConnected: (d) => d === 'mac-studio',
      listTargets: async () => [
        { deviceId: 'mac-studio', appName: 'Linear', bundleId: 'com.linear', pid: 777, windowId: 12 },
      ],
      observe: async () => ({
        fence: {
          frameId: 'rt-frame-1',
          displayTimeMs: Date.now(),
          deviceId: 'mac-studio',
          pid: 777,
          windowId: 12,
          axRevision: 1,
          scaleFactor: 2,
        },
        elements: [
          { n: 1, role: 'AXButton', name: 'Open Filters', x: 20, y: 20, w: 100, h: 28 },
          { n: 2, role: 'AXButton', name: 'Delete Issue', x: 20, y: 60, w: 100, h: 28 },
          { n: 3, role: 'AXSecureTextField', name: 'API Token', x: 20, y: 100, w: 200, h: 28 },
        ],
      }),
      act: async (params) => {
        actLog.push(params.actions);
        return { executedCount: 1, summaries: [params.actions[0]!.summary] };
      },
      point: async () => ({
        ok: true,
        frameId: 'rt-frame-1',
        x: 50,
        y: 34,
        confidence: 0.92,
        matchedText: 'Open Filters',
        source: 'vision_ocr',
      }),
    };

    const controller = new DesktopAgentController({ grants, bridge });
    const router = new DesktopRealtimeRouter({ controller });

    // 1. Default OFF (strictly opt-in, zero auto-connect, zero API keys)
    const adapter = createDesktopRealtimeAdapter({
      provider: 'gemini-live',
      sessionId: 'sess-rt',
      permissionMode: 'super',
      router,
    });
    expect(adapter.isEnabled()).toBe(false);
    expect(adapter.isConnected()).toBe(false);
    expect(adapter.getToolDeclarations().map((t) => t.name)).toEqual([
      'desktop_targets',
      'desktop_observe',
      'desktop_act',
      'desktop_point',
    ]);
    await expect(adapter.connect()).rejects.toMatchObject({ status: 403, code: 'realtime_disabled' });

    const disabledCall = await adapter.handleToolCall({
      callId: 'c-0',
      name: 'desktop_targets',
      arguments: {},
    });
    expect(disabledCall.ok).toBe(false);
    expect(disabledCall.code).toBe('realtime_disabled');

    // Enable explicitly and connect
    adapter.setEnabled(true);
    await adapter.connect();
    expect(adapter.isConnected()).toBe(true);

    // 2. Envelope normalizers (Gemini Live + OpenAI Realtime)
    const geminiEnv = normalizeGeminiLiveToolCall({
      id: 'gem-1',
      name: 'desktop_observe',
      args: { grantId: appGrant.id },
    });
    const obsRes = await adapter.handleToolCall(geminiEnv);
    expect(obsRes.ok).toBe(true);
    expect(obsRes.callId).toBe('gem-1');

    const openaiPointEnv = normalizeOpenAIRealtimeToolCall({
      call_id: 'oai-1',
      name: 'desktop_point',
      arguments: JSON.stringify({ grantId: appGrant.id, instruction: 'Open Filters' }),
    });
    const ptRes = await adapter.handleToolCall(openaiPointEnv);
    expect(ptRes.ok).toBe(true);
    expect(JSON.parse(ptRes.result.text)).toMatchObject({
      ok: true,
      source: 'vision_ocr',
      verifiedWithinPt: true,
      matchedRef: 1,
    });

    // 3. Privileged / non-allowlisted tool rejected (cannot issue grants or mutate settings)
    const badTool = await adapter.handleToolCall({
      callId: 'c-bad',
      name: 'desktop_grant_create',
      arguments: {},
    });
    expect(badTool.ok).toBe(false);
    expect(badTool.code).toBe('tool_not_allowed');

    // 4. Always-Confirm NEVER bypassed even under permissionMode: 'super'!
    const confirmBlocked = await adapter.handleToolCall({
      callId: 'c-del',
      name: 'desktop_act',
      arguments: {
        grantId: appGrant.id,
        frameId: 'rt-frame-1',
        actions: [{ type: 'el_press', ref: 2, summary: 'Click Delete Issue' }],
      },
    });
    expect(confirmBlocked.ok).toBe(false);
    expect(confirmBlocked.status).toBe(403);
    expect(confirmBlocked.code).toBe('always_confirm');

    // 5. Hard-Deny blocks AXSecureTextField / password targets!
    const hardDeny = await adapter.handleToolCall({
      callId: 'c-pw',
      name: 'desktop_act',
      arguments: {
        grantId: appGrant.id,
        frameId: 'rt-frame-1',
        actions: [{ type: 'el_type', ref: 3, text: 'secret', summary: 'Type into field' }],
      },
    });
    expect(hardDeny.ok).toBe(false);
    expect(hardDeny.status).toBe(403);
    expect(hardDeny.code).toBe('hard_deny');

    // 6. Plan mode caps posture strictly at 'guide' (rejects el_press)!
    adapter.setPermissionMode('plan');
    const planBlocked = await adapter.handleToolCall({
      callId: 'c-plan',
      name: 'desktop_act',
      arguments: {
        grantId: appGrant.id,
        frameId: 'rt-frame-1',
        actions: [{ type: 'el_press', ref: 1, summary: 'Open Filters' }],
      },
    });
    expect(planBlocked.ok).toBe(false);
    expect(planBlocked.status).toBe(403);
    expect(planBlocked.code).toBe('plan_caps_guide');

    // 7. allowDesktopMode === false fails closed for raw desktop posture actions AND revoked desktop grants!
    adapter.setPermissionMode('super');
    const rawClickRejected = await adapter.handleToolCall({
      callId: 'c-raw',
      name: 'desktop_act',
      arguments: {
        grantId: appGrant.id,
        frameId: 'rt-frame-1',
        actions: [{ type: 'click', x: 50, y: 34, summary: 'Click Open Filters' }],
      },
    });
    expect(rawClickRejected.ok).toBe(false);
    expect(rawClickRejected.status).toBe(403);
    expect(rawClickRejected.code).toBe('desktop_posture_required');

    // Enabling allowDesktopMode lets a desktop grant issue, and disabling fails closed immediately on realtime calls!
    grants.setAllowDesktopMode(true);
    const desktopGrant = grants.grant({
      sessionId: 'sess-rt',
      deviceId: 'mac-studio',
      posture: 'desktop',
    });
    grants.setAllowDesktopMode(false);
    const disabledDesktopCall = await adapter.handleToolCall({
      callId: 'c-desk-disabled',
      name: 'desktop_act',
      arguments: {
        grantId: desktopGrant.id,
        actions: [{ type: 'click', x: 50, y: 34, summary: 'Click Open Filters' }],
      },
    });
    expect(disabledDesktopCall.ok).toBe(false);
    expect(disabledDesktopCall.status).toBe(403);
    expect(['desktop_mode_disabled', 'grant_invalid']).toContain(disabledDesktopCall.code);

    // Safe in-scope App action succeeds
    expect(actLog).toHaveLength(0);
    const safeAct = await adapter.handleToolCall({
      callId: 'c-safe',
      name: 'desktop_act',
      arguments: {
        grantId: appGrant.id,
        frameId: 'rt-frame-1',
        actions: [{ type: 'el_press', ref: 1, summary: 'Open Filters' }],
      },
    });
    expect(safeAct.ok).toBe(true);
    expect(actLog).toHaveLength(1);

    await adapter.disconnect();
    expect(adapter.isConnected()).toBe(false);
  });
});
