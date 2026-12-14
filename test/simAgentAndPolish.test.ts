import { execFileSync } from 'node:child_process';
import { EventEmitter } from 'node:events';
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { createServer, request as httpRequest, type Server } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { TOOL_SPECS, superspaceTools, type ToolAnswer } from '../server/agentTools.ts';
import { captureBaselineIfEmpty, captureCheckpoint, CheckpointError, commitChanges, restoreCheckpoint } from '../server/checkpoints.ts';
import { Db } from '../server/db.ts';
import type { Driver } from '../server/driver.ts';
import { detectGitBusyOperation } from '../server/isolatedGit.ts';
import { Messaging } from '../server/messaging.ts';
import { PreviewProxy, type InternalPort } from '../server/preview.ts';
import {
  DEFAULT_SIM_GRANT_TTL_MS,
  MAX_BOOTED_SIMULATORS,
  MAX_SIM_GRANT_TTL_MS,
  MIN_SIM_GRANT_TTL_MS,
  redactSimSnapshotElements,
  SimAgentController,
  SimGrantStore,
  SimHostError,
  SimSnapshotCache,
  SimulatorLifecycleTracker,
  validateSimActions,
  type ValidatedSimAction,
} from '../server/simHost.ts';
import { Spaces } from '../server/spaces.ts';
import { allocateWorktreePortBlock, worktreePortEnvForSession } from '../server/worktrees.ts';
import { SUPERSPACE_TOOLS, type SimSnapshotResult, type SimulatorDeviceItem } from '../shared/types.ts';
import {
  buildVisualDocument,
  extractVisualMetaHints,
  INTERACTIVE_SANDBOX_CSP,
  lintVisualHtml,
  SANDBOX_CSP,
  SANDBOX_PERMISSIONS_POLICY,
} from '../shared/visualSandbox.ts';

const dirs: string[] = [];
const servers: Server[] = [];

afterEach(async () => {
  while (servers.length) {
    const s = servers.pop()!;
    await new Promise<void>((r) => s.close(() => r()));
  }
  while (dirs.length) rmSync(dirs.pop()!, { recursive: true, force: true });
});

function mkTmp(prefix: string): string {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  dirs.push(dir);
  return dir;
}

function git(cwd: string, ...args: string[]): string {
  return execFileSync('git', args, {
    cwd,
    encoding: 'utf8',
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: 'Test',
      GIT_AUTHOR_EMAIL: 'test@example.com',
      GIT_COMMITTER_NAME: 'Test',
      GIT_COMMITTER_EMAIL: 'test@example.com',
    },
  });
}

function initGitRepo(dir: string): void {
  git(dir, 'init', '-q', '-b', 'main');
  writeFileSync(join(dir, 'README.md'), 'hello\n');
  git(dir, 'add', '.');
  git(dir, 'commit', '-q', '-m', 'init');
}

const UDID_A = '11111111-1111-4111-8111-111111111111';
const UDID_B = '22222222-2222-4222-8222-222222222222';
const UDID_C = '33333333-3333-4333-8333-333333333333';
const UDID_EXT = '44444444-4444-4444-8444-444444444444';

describe('Embodied iOS Simulator tools, host human grants, AX redaction, and idle policy', () => {
  it('registers all 4 ios_simulator_* tools across SUPERSPACE_TOOLS, TOOL_SPECS, and Claude MCP adapter', () => {
    const names = [
      'ios_simulator_list',
      'ios_simulator_snapshot',
      'ios_simulator_screenshot',
      'ios_simulator_act',
    ] as const;
    for (const name of names) {
      expect(SUPERSPACE_TOOLS).toContain(name);
      expect(TOOL_SPECS.find((t) => t.name === name)).toBeDefined();
    }
    expect(TOOL_SPECS.find((t) => t.name === 'ios_simulator_list')?.readOnly).toBe(true);
    expect(TOOL_SPECS.find((t) => t.name === 'ios_simulator_snapshot')?.readOnly).toBe(true);
    expect(TOOL_SPECS.find((t) => t.name === 'ios_simulator_screenshot')?.readOnly).toBe(true);
    expect(TOOL_SPECS.find((t) => t.name === 'ios_simulator_act')?.readOnly).toBeUndefined();

    const mcp = superspaceTools(async (): Promise<ToolAnswer> => ({ text: 'ok' }));
    expect(mcp).toBeDefined();
  });

  it('enforces SimGrantStore human grant lifecycle: creation, TTL clamping, expiry, revocation, and fail-closed cross-session/udid rejection', () => {
    const store = new SimGrantStore();
    const t0 = 1_700_000_000_000;

    // Fail-closed when ungranted.
    expect(() => store.assertGranted('sess-1', UDID_A, t0)).toThrow(SimHostError);

    // Default TTL = 15m, grantedBy strictly 'human'.
    const g1 = store.grant({ sessionId: 'sess-1', udid: UDID_A, deviceName: 'iPhone 16 Pro', now: t0 });
    expect(g1.grantedBy).toBe('human');
    expect(g1.expiresAt - g1.createdAt).toBe(DEFAULT_SIM_GRANT_TTL_MS);
    expect(store.hasActiveGrant('sess-1', UDID_A, t0)).toBe(true);

    // Wrong session or wrong UDID MUST fail closed!
    expect(() => store.assertGranted('sess-2', UDID_A, t0)).toThrow(/denied/i);
    expect(() => store.assertGranted('sess-1', UDID_B, t0)).toThrow(/denied/i);

    // TTL clamping: below min (60s) -> 60s; above max (1h) -> 1h.
    const gShort = store.grant({ sessionId: 'sess-short', udid: UDID_A, ttlMs: 1_000, now: t0 });
    expect(gShort.expiresAt - gShort.createdAt).toBe(MIN_SIM_GRANT_TTL_MS);
    const gLong = store.grant({ sessionId: 'sess-long', udid: UDID_B, ttlMs: 99_999_999, now: t0 });
    expect(gLong.expiresAt - gLong.createdAt).toBe(MAX_SIM_GRANT_TTL_MS);

    // TTL expiry fails closed at expiresAt.
    expect(store.hasActiveGrant('sess-short', UDID_A, t0 + MIN_SIM_GRANT_TTL_MS - 1)).toBe(true);
    expect(store.hasActiveGrant('sess-short', UDID_A, t0 + MIN_SIM_GRANT_TTL_MS)).toBe(false);
    expect(() => store.assertGranted('sess-short', UDID_A, t0 + MIN_SIM_GRANT_TTL_MS)).toThrow(SimHostError);

    // Immediate revocation by grant id.
    expect(store.revoke(g1.id, t0 + 5_000)).toBe(true);
    expect(store.revoke(g1.id, t0 + 5_000)).toBe(false);
    expect(() => store.assertGranted('sess-1', UDID_A, t0 + 5_000)).toThrow(SimHostError);

    // Auto-revoke all grants for a session on session end/stop/archive.
    store.grant({ sessionId: 'sess-end', udid: UDID_A, now: t0 });
    store.grant({ sessionId: 'sess-end', udid: UDID_B, now: t0 });
    expect(store.listActive({ sessionId: 'sess-end', now: t0 })).toHaveLength(2);
    expect(store.revokeForSession('sess-end', t0 + 1000)).toBe(2);
    expect(store.listActive({ sessionId: 'sess-end', now: t0 + 1000 })).toHaveLength(0);
  });

  it('redacts AXSecureTextField / password values and validates snapshot-bound refs strictly', async () => {
    const redacted = redactSimSnapshotElements([
      { ref: 'e1', role: 'AXButton', label: 'Sign In', enabled: true, frame: { x: 20, y: 100, w: 120, h: 44 } },
      { ref: 'e2', role: 'AXSecureTextField', label: 'PIN', value: 'super-secret-1234', enabled: true, frame: { x: 20, y: 40, w: 300, h: 40 } },
      { ref: 'e3', role: 'AXTextField', label: 'Account Password', value: 'hunter2', enabled: true, frame: { x: 20, y: 160, w: 300, h: 40 } },
    ]);
    expect(redacted[0]!.value).toBeUndefined();
    expect(redacted[0]!.secure).toBeUndefined();
    expect(redacted[1]!.secure).toBe(true);
    expect(redacted[1]!.value).toBe('[redacted]');
    expect(redacted[2]!.secure).toBe(true);
    expect(redacted[2]!.value).toBe('[redacted]');

    const now = 1_700_000_000_000;
    const cache = new SimSnapshotCache({ ttlMs: 60_000, maxSnapshots: 2 });
    const snap1 = cache.put(
      {
        snapshotId: 'snap-1',
        udid: UDID_A,
        capturedAt: now,
        widthPt: 400,
        heightPt: 800,
        elements: [
          { ref: 'e1', role: 'AXButton', label: 'Continue', enabled: true, frame: { x: 100, y: 200, w: 200, h: 100 } },
          { ref: 'e2', role: 'AXSecureTextField', label: 'Password', value: 'leaked', enabled: true, frame: { x: 10, y: 10, w: 200, h: 40 } },
        ],
      },
      now,
    );
    expect(snap1.elements[1]!.value).toBe('[redacted]');

    // Valid ref resolves center coordinates normalized to screen dims.
    const valid = validateSimActions(
      {
        udid: UDID_A,
        snapshotId: 'snap-1',
        actions: [{ type: 'tap', ref: 'e1', summary: 'Tap Continue button' }],
      },
      cache,
      now + 1000,
    );
    expect(valid[0]).toMatchObject({ type: 'tap', ref: 'e1', x: 200, y: 250, nx: 0.5, ny: 0.3125 });

    // Unknown ref rejected.
    expect(() =>
      validateSimActions(
        { udid: UDID_A, snapshotId: 'snap-1', actions: [{ type: 'tap', ref: 'e99', summary: 'Tap unknown' }] },
        cache,
        now + 1000,
      ),
    ).toThrow(/does not exist/i);

    // Wrong UDID rejected.
    expect(() =>
      validateSimActions(
        { udid: UDID_B, snapshotId: 'snap-1', actions: [{ type: 'tap', ref: 'e1', summary: 'Cross-device ref' }] },
        cache,
        now + 1000,
      ),
    ).toThrow(/missing, expired, or belongs to a different simulator/i);

    // Expired snapshot rejected after 60s.
    expect(() =>
      validateSimActions(
        { udid: UDID_A, snapshotId: 'snap-1', actions: [{ type: 'tap', ref: 'e1', summary: 'Stale ref' }] },
        cache,
        now + 60_000,
      ),
    ).toThrow(/expired/i);

    // Eviction beyond maxSnapshots (2).
    cache.put({ snapshotId: 'snap-2', udid: UDID_A, capturedAt: now, widthPt: 400, heightPt: 800, elements: [] }, now);
    cache.put({ snapshotId: 'snap-3', udid: UDID_A, capturedAt: now, widthPt: 400, heightPt: 800, elements: [] }, now);
    cache.put({ snapshotId: 'snap-4', udid: UDID_A, capturedAt: now, widthPt: 400, heightPt: 800, elements: [] }, now);
    expect(cache.size(now)).toBe(2);
    expect(cache.get('snap-2', UDID_A, now)).toBeUndefined();
  });

  it('enforces max-10 actions, mandatory 1-line summary, <=200 char type bound, and forbids pasteboard actions', async () => {
    let clock = 1_700_000_000_000;
    const grants = new SimGrantStore();
    const executed: ValidatedSimAction[][] = [];
    const devices: SimulatorDeviceItem[] = [
      { udid: UDID_A, name: 'iPhone 16 Pro', state: 'Booted', runtime: 'iOS-18-0', osVersion: 'iOS 18.0', deviceFamily: 'iphone', isAvailable: true },
    ];
    const controller = new SimAgentController({
      grants,
      listDevices: async () => devices,
      captureSnapshot: async (udid): Promise<SimSnapshotResult> => ({
        snapshotId: 'snap-live',
        udid,
        capturedAt: clock,
        widthPt: 393,
        heightPt: 852,
        elements: [{ ref: 'e1', role: 'AXButton', label: 'OK', enabled: true, frame: { x: 10, y: 20, w: 80, h: 40 } }],
      }),
      captureScreenshot: async () => ({ screenshotBase64: Buffer.from('fake-png').toString('base64') }),
      executeActions: async (_udid, acts) => {
        executed.push(acts);
      },
      nowFn: () => clock,
    });

    // List works read-only and reports granted: false.
    const listedBefore = await controller.list('sess-1');
    expect(listedBefore.simulators[0]!.granted).toBe(false);

    // Ungranted snapshot/screenshot/act all fail closed!
    await expect(controller.snapshot('sess-1', UDID_A)).rejects.toThrow(/denied/i);
    await expect(controller.screenshot('sess-1', UDID_A)).rejects.toThrow(/denied/i);
    await expect(
      controller.act('sess-1', { udid: UDID_A, actions: [{ type: 'button', button: 'home', summary: 'Go home' }] }),
    ).rejects.toThrow(/denied/i);

    // Human grants access to (sess-1, UDID_A).
    grants.grant({ sessionId: 'sess-1', udid: UDID_A, now: clock });
    const listedAfter = await controller.list('sess-1');
    expect(listedAfter.simulators[0]!.granted).toBe(true);
    expect((await controller.list('sess-other')).simulators[0]!.granted).toBe(false);

    // 10 actions allowed; 11 actions rejected.
    const tenActions = Array.from({ length: 10 }, (_, i) => ({
      type: 'button',
      button: 'volumeUp',
      summary: `Press volume up #${i + 1}`,
    }));
    const okRes = await controller.act('sess-1', { udid: UDID_A, actions: tenActions });
    expect(okRes.executedCount).toBe(10);
    expect(executed).toHaveLength(1);

    await expect(
      controller.act('sess-1', {
        udid: UDID_A,
        actions: [...tenActions, { type: 'button', button: 'home', summary: '11th action' }],
      }),
    ).rejects.toThrow(/maximum 10/i);

    // Missing / empty / multiline / >120 char summary rejected.
    await expect(
      controller.act('sess-1', { udid: UDID_A, actions: [{ type: 'button', button: 'home' }] }),
    ).rejects.toThrow(/summary/i);
    await expect(
      controller.act('sess-1', { udid: UDID_A, actions: [{ type: 'button', button: 'home', summary: 'Line 1\nLine 2' }] }),
    ).rejects.toThrow(/single line/i);
    await expect(
      controller.act('sess-1', { udid: UDID_A, actions: [{ type: 'button', button: 'home', summary: 'x'.repeat(121) }] }),
    ).rejects.toThrow(/120/);

    // >200 char type rejected; pasteboard action rejected.
    await expect(
      controller.act('sess-1', { udid: UDID_A, actions: [{ type: 'type', text: 'a'.repeat(201), summary: 'Long text' }] }),
    ).rejects.toThrow(/200/);
    await expect(
      controller.act('sess-1', { udid: UDID_A, actions: [{ type: 'paste', text: 'hi', summary: 'Paste' }] }),
    ).rejects.toThrow(/pasteboard/i);

    // Advance past grant TTL -> fails closed again.
    clock += DEFAULT_SIM_GRANT_TTL_MS + 1;
    await expect(controller.snapshot('sess-1', UDID_A)).rejects.toThrow(/denied/i);
  });

  it('enforces MAX_BOOTED_SIMULATORS=2 cap and idle-reaps ONLY Superspace-booted simulators (never externally booted ones)', async () => {
    let clock = 1_700_000_000_000;
    const shutDown: string[] = [];
    const protectedUdids = new Set<string>();
    const lifecycle = new SimulatorLifecycleTracker({
      maxBooted: MAX_BOOTED_SIMULATORS,
      idleTimeoutMs: 15 * 60 * 1000,
      shutdownFn: async (u) => {
        shutDown.push(u);
      },
      isProtected: (u) => protectedUdids.has(u),
      nowFn: () => clock,
      autoReap: false,
    });

    // Externally booted simulator is NEVER claimed or shut down.
    await lifecycle.prepareBoot(UDID_EXT, { alreadyBooted: true, now: clock });
    expect(lifecycle.isSuperspaceBooted(UDID_EXT)).toBe(false);

    // Superspace boots 2 devices cleanly (A at t=0, B at t=1000).
    await lifecycle.prepareBoot(UDID_A, { alreadyBooted: false, now: clock });
    lifecycle.markBootedBySuperspace(UDID_A, clock);
    clock += 1000;
    await lifecycle.prepareBoot(UDID_B, { alreadyBooted: false, now: clock });
    lifecycle.markBootedBySuperspace(UDID_B, clock);
    expect(lifecycle.listSuperspaceBooted()).toEqual([UDID_A, UDID_B]);

    // Booting a 3rd Superspace device evicts the oldest-idle Superspace-booted one (UDID_A), never UDID_EXT.
    clock += 1000;
    const prepC = await lifecycle.prepareBoot(UDID_C, { alreadyBooted: false, now: clock });
    expect(prepC.evictedUdids).toEqual([UDID_A]);
    lifecycle.markBootedBySuperspace(UDID_C, clock);
    expect(shutDown).toEqual([UDID_A]);

    // Protect UDID_B (e.g. active stream/grant) and advance past 15 min idle timeout:
    // ONLY unprotected idle UDID_C is shut down; UDID_B stays alive; UDID_EXT is never touched.
    protectedUdids.add(UDID_B);
    clock += 15 * 60 * 1000 + 5;
    const reaped = await lifecycle.reapIdleSimulators(clock);
    expect(reaped).toEqual([UDID_C]);
    expect(shutDown).not.toContain(UDID_EXT);
    expect(shutDown).not.toContain(UDID_B);
    lifecycle.stop();
  });
});

describe('Visual sandbox meta hints, publish-time lint warnings, Spaces persistence, and Permissions-Policy', () => {
  it('extracts superspace-theme and superspace-embed-aspect meta hints before sanitization strips <meta>', () => {
    const html = `
      <meta name="superspace-theme" content="none">
      <meta name="superspace-embed-aspect" content="16:9">
      <div class="card">Hello</div>
    `;
    const hints = extractVisualMetaHints(html);
    expect(hints).toEqual({ appearance: 'custom', aspectRatio: '16:9' });

    // Invalid aspect ratios are ignored safely.
    expect(extractVisualMetaHints('<meta name="superspace-embed-aspect" content="21:9">')).toEqual({});

    // buildVisualDocument honors meta theme="none" -> custom while keeping strict zero-network CSP & stripping <meta>.
    const built = buildVisualDocument({ rawHtml: html, interactive: false, scheme: 'dark' });
    expect(built.appearance).toBe('custom');
    expect(built.csp).toBe(SANDBOX_CSP);
    expect(built.csp).toContain("connect-src 'none'");
    expect(built.html).not.toContain('superspace-theme');
  });

  it('lintVisualHtml reports advisory warnings without relaxing zero-network CSP or Trusted Types', () => {
    const dirtyHtml = `<!doctype html>
      <html>
        <head>
          <link rel="stylesheet" href="https://cdn.example.com/styles.css">
          <script src="https://cdn.example.com/app.js"></script>
          <base href="https://evil.example.com/">
        </head>
        <body>
          <img src="https://cdn.example.com/pic.png">
          <iframe src="https://evil.example.com/embed"></iframe>
          <form action="https://evil.example.com/submit"></form>
          <script>fetch("https://api.example.com/data"); new WebSocket("wss://evil.example.com");</script>
        </body>
      </html>`;
    const warnings = lintVisualHtml(dirtyHtml);
    const codes = warnings.map((w) => w.code);
    expect(codes).toContain('external_script');
    expect(codes).toContain('external_stylesheet');
    expect(codes).toContain('external_url');
    expect(codes).toContain('stripped_tag');
    expect(codes).toContain('network_api');

    // Oversized (>200 KiB) warning.
    const bigHtml = `<div>${'x'.repeat(205 * 1024)}</div>`;
    expect(lintVisualHtml(bigHtml).map((w) => w.code)).toContain('size_large');

    // Clean self-contained HTML emits zero warnings.
    expect(lintVisualHtml('<div class="ss-panel">Clean</div>')).toEqual([]);

    // Strict interactive CSP & Trusted Types remain untouched.
    const built = buildVisualDocument({ rawHtml: dirtyHtml, interactive: true, scheme: 'dark' });
    expect(built.csp).toBe(INTERACTIVE_SANDBOX_CSP);
    expect(built.csp).toContain("connect-src 'none'");
    expect(built.csp).toContain("require-trusted-types-for 'script'");
  });

  it('Spaces.presentFromAgent & patchFromAgent persist meta hints/lintWarnings and let explicit caller args take precedence', () => {
    const dir = mkTmp('ss-spaces-lint-');
    const db = new Db(join(dir, 'superspace.db'));
    const spaces = new Spaces(db);

    const htmlWithMetaAndWarnings = `
      <meta name="superspace-theme" content="none">
      <meta name="superspace-embed-aspect" content="4:3">
      <script src="https://cdn.example.com/chart.js"></script>
      <div>Chart</div>
    `;
    const res1 = spaces.presentFromAgent('sess-1', 'call-1', {
      kind: 'visual',
      title: 'Meta Visual',
      content: htmlWithMetaAndWarnings,
    });
    expect(res1.aspectRatio).toBe('4:3');
    expect(res1.lintWarnings?.map((w) => w.code)).toContain('external_script');

    const stored1 = spaces.readArtifactById(res1.id);
    expect(stored1.appearance).toBe('custom');
    expect(stored1.aspectRatio).toBe('4:3');
    expect(stored1.lintWarnings?.map((w) => w.code)).toContain('external_script');

    // Explicit caller appearance & aspectRatio take precedence over <meta> hints!
    const res2 = spaces.presentFromAgent('sess-1', 'call-2', {
      kind: 'visual',
      title: 'Explicit Override',
      content: htmlWithMetaAndWarnings,
      appearance: 'system',
      aspectRatio: '2:1',
    });
    expect(res2.aspectRatio).toBe('2:1');
    const stored2 = spaces.readArtifactById(res2.id);
    expect(stored2.appearance).toBe('system');
    expect(stored2.aspectRatio).toBe('2:1');

    // Patching removes external script -> lint warnings clear cleanly.
    const patched = spaces.patchFromAgent('sess-1', 'call-3', {
      id: res1.id,
      edits: [{ old: '<script src="https://cdn.example.com/chart.js"></script>', new: '' }],
    });
    expect(patched.lintWarnings).toBeUndefined();
    expect(spaces.readArtifactById(res1.id).lintWarnings).toBeUndefined();
  });

  it('PreviewProxy emits explicit Permissions-Policy header on proxied HTML responses (overriding upstream)', async () => {
    const upstream = createServer((_req, res) => {
      res.writeHead(200, {
        'content-type': 'text/html; charset=utf-8',
        'permissions-policy': 'camera=(*), microphone=(*)',
      });
      res.end('<!doctype html><html><body>ok</body></html>');
    });
    servers.push(upstream);
    await new Promise<void>((r) => upstream.listen(0, '127.0.0.1', r));
    const addr = upstream.address();
    const upstreamPort = typeof addr === 'object' && addr ? addr.port : 0;

    const ports: InternalPort[] = [
      { port: upstreamPort, pid: process.pid, command: 'node', dialHost: '127.0.0.1', cwd: '/tmp' },
    ];
    const proxy = new PreviewProxy({
      superspacePort: 4317,
      servePort: 4318,
      localPort: 0,
      serveProxyPort: 0,
      listenerCacheMs: 20,
      discoverPorts: async () => ports,
    });
    try {
      await proxy.start();
      const localPort = proxy.localPort!;
      const active = await proxy.activate(upstreamPort, { via: 'local' });
      const res = await new Promise<{ status: number; headers: Record<string, string | string[] | undefined> }>((resolve, reject) => {
        const req = httpRequest(
          {
            host: '127.0.0.1',
            port: localPort,
            path: '/',
            method: 'GET',
            headers: { host: `p${active.hostToken}.localhost:${localPort}` },
            agent: false,
          },
          (r) => {
            r.resume();
            r.on('end', () => resolve({ status: r.statusCode ?? 0, headers: r.headers }));
          },
        );
        req.on('error', reject);
        req.end();
      });
      expect(res.status).toBe(200);
      expect(res.headers['permissions-policy']).toBe(SANDBOX_PERMISSIONS_POLICY);
    } finally {
      await proxy.close();
    }
  });

  it('Messaging dispatches present_artifact lintWarnings and fail-closed ios_simulator_* tools', async () => {
    const dir = mkTmp('ss-msg-sim-');
    const db = new Db(join(dir, 'superspace.db'));
    const spaces = new Spaces(db);
    const grants = new SimGrantStore();
    const simAgent = new SimAgentController({
      grants,
      listDevices: async () => [
        { udid: UDID_A, name: 'iPhone 16 Pro', state: 'Booted', runtime: 'iOS-18-0', osVersion: 'iOS 18.0', deviceFamily: 'iphone', isAvailable: true },
      ],
      captureSnapshot: async (udid) => ({
        snapshotId: 'snap-msg-1',
        udid,
        capturedAt: Date.now(),
        widthPt: 393,
        heightPt: 852,
        elements: [{ ref: 'e1', role: 'AXSecureTextField', label: 'Password', value: 'raw-secret', enabled: true, frame: { x: 10, y: 10, w: 200, h: 40 } }],
      }),
      captureScreenshot: async () => ({ screenshotBase64: Buffer.from('png-bytes').toString('base64') }),
      executeActions: async () => {},
    });

    class MiniDriver extends EventEmitter {
      private sessions = new Map<string, { meta: { id: string; cwd: string; backend: string; settings: { permissionMode: string } }; live: { phase: string; pending: unknown[] } }>();
      waitingCalls = new Map<string, Set<string>>();
      add(id: string) {
        this.sessions.set(id, {
          meta: { id, cwd: dir, backend: 'claude', settings: { permissionMode: 'default' } },
          live: { phase: 'working', pending: [] },
        });
      }
      ids() { return [...this.sessions.keys()]; }
      has(id: string) { return this.sessions.has(id); }
      meta(id: string) { return this.sessions.get(id)?.meta; }
      live(id: string) { return this.sessions.get(id)?.live; }
      worktrees() { return []; }
      lastTurn() { return {}; }
      delivery(): 'read' { return 'read'; }
      startedBy() { return undefined; }
      toolCallWaiting(caller: string, callId: string) {
        return this.waitingCalls.get(caller)?.has(callId) ?? true;
      }
      toolCalls() { return []; }
      async toolResult(caller: string, callId: string, answer: ToolAnswer) {
        this.waitingCalls.get(caller)?.delete(callId);
        this.emit(`ans:${callId}`, answer);
      }
    }

    const driver = new MiniDriver();
    driver.add('s-agent');
    const messaging = new Messaging(driver as unknown as Driver, {
      db,
      simAgent,
      presentArtifact: (caller, callKey, opts) => spaces.presentFromAgent(caller, callKey, opts),
      patchArtifact: (caller, callKey, opts) => spaces.patchFromAgent(caller, callKey, opts),
    });
    await messaging.load();
    messaging.start();

    let seq = 0;
    const callTool = (tool: string, args: Record<string, unknown>) =>
      new Promise<ToolAnswer>((resolve) => {
        const callId = `c-${++seq}`;
        if (!driver.waitingCalls.has('s-agent')) driver.waitingCalls.set('s-agent', new Set());
        driver.waitingCalls.get('s-agent')!.add(callId);
        driver.once(`ans:${callId}`, resolve);
        driver.emit('tool-call', 's-agent', { id: callId, tool, args, t: Date.now() });
      });

    // present_artifact surfaces advisory lint warnings while keeping artifact persisted.
    const pres = await callTool('present_artifact', {
      kind: 'visual',
      title: 'External CDN Test',
      content: '<meta name="superspace-theme" content="none"><script src="https://cdn.example.com/x.js"></script><div>Hi</div>',
    });
    expect(pres.error).toBeUndefined();
    expect(pres.text).toContain('Sandbox lint warnings');
    expect(pres.text).toContain('external_script');

    // ios_simulator_list succeeds read-only with granted: false.
    const list1 = await callTool('ios_simulator_list', {});
    expect(list1.error).toBeUndefined();
    expect(JSON.parse(list1.text).simulators[0].granted).toBe(false);

    // ios_simulator_snapshot & ios_simulator_act fail closed without human grant.
    const ungrantedSnap = await callTool('ios_simulator_snapshot', { udid: UDID_A });
    expect(ungrantedSnap.error).toBe(true);
    expect(ungrantedSnap.text).toMatch(/denied/i);

    const ungrantedAct = await callTool('ios_simulator_act', {
      udid: UDID_A,
      actions: [{ type: 'button', button: 'home', summary: 'Press home' }],
    });
    expect(ungrantedAct.error).toBe(true);
    expect(ungrantedAct.text).toMatch(/denied/i);

    // Human grants access -> snapshot succeeds with redacted password field & act succeeds.
    grants.grant({ sessionId: 's-agent', udid: UDID_A });
    const grantedSnap = await callTool('ios_simulator_snapshot', { udid: UDID_A });
    expect(grantedSnap.error).toBeUndefined();
    const snapJson = JSON.parse(grantedSnap.text) as SimSnapshotResult;
    expect(snapJson.elements[0]!.value).toBe('[redacted]');
    expect(snapJson.elements[0]!.secure).toBe(true);

    const grantedAct = await callTool('ios_simulator_act', {
      udid: UDID_A,
      snapshotId: snapJson.snapshotId,
      actions: [{ type: 'tap', ref: 'e1', summary: 'Focus password field' }],
    });
    expect(grantedAct.error).toBeUndefined();
    expect(JSON.parse(grantedAct.text).executedCount).toBe(1);

    messaging.close();
  });
});

describe('Surgical Git & Worktree safety polish', () => {
  it('detectGitBusyOperation detects merge, rebase, cherry-pick, revert, and conflicted SQUASH_MSG', async () => {
    const repo = mkTmp('ss-git-busy-');
    initGitRepo(repo);
    const gitDir = join(repo, '.git');

    expect(await detectGitBusyOperation(gitDir)).toBeUndefined();

    writeFileSync(join(gitDir, 'MERGE_HEAD'), '0'.repeat(40) + '\n');
    expect(await detectGitBusyOperation(gitDir)).toBe('merge');
    rmSync(join(gitDir, 'MERGE_HEAD'));

    mkdirSync(join(gitDir, 'rebase-merge'));
    expect(await detectGitBusyOperation(gitDir)).toBe('rebase');
    rmSync(join(gitDir, 'rebase-merge'), { recursive: true, force: true });

    writeFileSync(join(gitDir, 'CHERRY_PICK_HEAD'), '0'.repeat(40) + '\n');
    expect(await detectGitBusyOperation(gitDir)).toBe('cherry-pick');
    rmSync(join(gitDir, 'CHERRY_PICK_HEAD'));

    // Clean SQUASH_MSG without conflicts is NOT treated as busy; conflicted SQUASH_MSG IS busy.
    writeFileSync(join(gitDir, 'SQUASH_MSG'), 'Squashed commit of the following:\ncommit abc\n');
    expect(await detectGitBusyOperation(gitDir)).toBeUndefined();
    writeFileSync(join(gitDir, 'SQUASH_MSG'), 'Squashed commit\n\n# Conflicts:\n#\tREADME.md\n');
    expect(await detectGitBusyOperation(gitDir)).toBe('squash merge');
    rmSync(join(gitDir, 'SQUASH_MSG'));
  });

  it('checkpoints.ts refuses restoreCheckpoint and commitChanges while MERGE_HEAD or rebase-merge is active', async () => {
    const repo = mkTmp('ss-cp-busy-');
    initGitRepo(repo);

    const cp = await captureCheckpoint(repo, 'sess-busy', 'manual');
    expect(cp).toBeDefined();
    writeFileSync(join(repo, 'README.md'), 'changed\n');

    // MERGE_HEAD blocks both restoreCheckpoint and commitChanges with 409.
    writeFileSync(join(repo, '.git', 'MERGE_HEAD'), '0'.repeat(40) + '\n');
    await expect(restoreCheckpoint(repo, 'sess-busy', cp!.turn)).rejects.toMatchObject({ status: 409 });
    await expect(commitChanges(repo, { message: 'test commit' })).rejects.toMatchObject({ status: 409 });
    rmSync(join(repo, '.git', 'MERGE_HEAD'));

    // rebase-merge blocks both restoreCheckpoint and commitChanges with 409.
    mkdirSync(join(repo, '.git', 'rebase-merge'));
    await expect(restoreCheckpoint(repo, 'sess-busy', cp!.turn)).rejects.toMatchObject({ status: 409 });
    await expect(commitChanges(repo, { message: 'test commit' })).rejects.toMatchObject({ status: 409 });
    rmSync(join(repo, '.git', 'rebase-merge'), { recursive: true, force: true });
  });

  it('checkpoints.ts refuses ancestor git repos when cwd is merely a subdirectory (realCwd !== realTopLevel)', async () => {
    const ancestorRepo = mkTmp('ss-ancestor-repo-');
    initGitRepo(ancestorRepo);
    const subFolder = join(ancestorRepo, 'projects', 'unrelated-app');
    mkdirSync(subFolder, { recursive: true });
    writeFileSync(join(subFolder, 'notes.txt'), 'hello\n');

    // Snapshot calls cleanly refuse (return undefined rather than snapshotting the ancestor repo).
    expect(await captureCheckpoint(subFolder, 'sess-sub', 'manual')).toBeUndefined();
    expect(await captureBaselineIfEmpty(subFolder, 'sess-sub')).toBeUndefined();

    // Restore and commit explicitly refuse with CheckpointError(400).
    await expect(restoreCheckpoint(subFolder, 'sess-sub', 1)).rejects.toBeInstanceOf(CheckpointError);
    await expect(restoreCheckpoint(subFolder, 'sess-sub', 1)).rejects.toMatchObject({ status: 400 });
    await expect(commitChanges(subFolder, { message: 'nope' })).rejects.toMatchObject({ status: 400 });
  });

  it('allocateWorktreePortBlock is deterministic, uses 10-port blocks in 14000..29999, and never collides with 4317/4318', () => {
    const a1 = allocateWorktreePortBlock('/repo/.superspace/worktrees/abc123');
    const a2 = allocateWorktreePortBlock('/repo/.superspace/worktrees/abc123');
    expect(a1).toEqual(a2);
    expect(a1.end - a1.start).toBe(9);
    expect(a1.start % 10).toBe(0);
    expect(a1.start).toBeGreaterThanOrEqual(14000);
    expect(a1.start).toBeLessThanOrEqual(29990);

    for (let i = 0; i < 1000; i++) {
      const b = allocateWorktreePortBlock(`wt-key-${i}`);
      expect(b.start).toBeGreaterThanOrEqual(14000);
      expect(b.end).toBeLessThanOrEqual(29999);
      expect(b.end - b.start).toBe(9);
      expect(b.start % 10).toBe(0);
      expect(b.start).not.toBe(4317);
      expect(b.start).not.toBe(4318);
      expect(4317 >= b.start && 4317 <= b.end).toBe(false);
      expect(4318 >= b.start && 4318 <= b.end).toBe(false);
    }

    // Non-worktree sessions receive undefined (zero env mutation); isolated Superspace worktree sessions receive port block.
    expect(worktreePortEnvForSession({ cwd: '/Users/oskar/repo' })).toBeUndefined();
    expect(worktreePortEnvForSession({ worktree: true, cwd: '/Users/oskar/repo', origin: '/Users/oskar/repo' })).toBeUndefined();
    const wtEnv = worktreePortEnvForSession({
      worktree: true,
      cwd: '/Users/oskar/repo/.superspace/worktrees/wt01/packages/app',
      origin: '/Users/oskar/repo',
    });
    const wtEnvRoot = worktreePortEnvForSession({
      worktree: true,
      cwd: '/Users/oskar/repo/.superspace/worktrees/wt01',
      origin: '/Users/oskar/repo',
    });
    expect(wtEnv).toBeDefined();
    expect(wtEnv).toEqual(wtEnvRoot);
    expect(Number(wtEnv!.SUPERSPACE_PORT_END) - Number(wtEnv!.SUPERSPACE_PORT)).toBe(9);
  });
});
