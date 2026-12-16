import { spawn, type ChildProcess } from 'node:child_process';
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createServer as createHttpServer, type Server as HttpServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { afterEach, describe, expect, it } from 'vitest';
import { INSTRUCTIONS } from '../server/agentTools.ts';

const ROOT = fileURLToPath(new URL('..', import.meta.url));
const FAKE_CLAUDE = fileURLToPath(new URL('./fake-claude.mjs', import.meta.url));

const tmpDirs: string[] = [];
function mkTmp(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tmpDirs.push(dir);
  return dir;
}

afterEach(() => {
  while (tmpDirs.length > 0) {
    rmSync(tmpDirs.pop()!, { recursive: true, force: true });
  }
});

describe('3-Stage FastCU host relay & Codex cua_repl suppression', () => {
  it('explicitly suppresses Codex built-in cua_repl in favor of Superspace desktop_* tools', () => {
    expect(INSTRUCTIONS).toContain('NEVER call built-in cua_repl');
    expect(INSTRUCTIONS).toContain('desktop_targets');
    expect(INSTRUCTIONS).toContain('desktop_act');
  });

  it('enforces pairing auth, 0600 loopback-only discovery, and relays /api/desktop/fast-cu/screen & /step', async () => {
    const stateDir = mkTmp('ss-fastcu-state-');
    const claudeDir = mkTmp('ss-fastcu-claude-');
    const mockToken = 'fastcu-test-token-12345';

    let seenAuth = '';
    let seenScreenId = '';
    const mockFastCU: HttpServer = createHttpServer((req, res) => {
      let raw = '';
      req.on('data', (c) => { raw += String(c); });
      req.on('end', () => {
        if (req.url === '/health') {
          res.writeHead(200, { 'content-type': 'application/json' });
          res.end(JSON.stringify({ status: 'ok', valen: true, biencoder: true }));
          return;
        }
        seenAuth = String(req.headers.authorization || '');
        if (seenAuth !== `Bearer ${mockToken}`) {
          res.writeHead(401, { 'content-type': 'application/json' });
          res.end(JSON.stringify({ error: 'unauthorized' }));
          return;
        }
        const body = JSON.parse(raw || '{}');
        if (req.url === '/v1/screen') {
          seenScreenId = String(body.screenId || '');
          res.writeHead(200, { 'content-type': 'application/json' });
          res.end(JSON.stringify({ ok: true, screenId: seenScreenId, count: (body.candidates || []).length, encodeMs: 12.4 }));
          return;
        }
        if (req.url === '/v1/step') {
          res.writeHead(200, { 'content-type': 'application/json' });
          res.end(JSON.stringify({
            action: 'sys:cursor_center',
            stage: 'valen_2b',
            confidence: 0.96,
            biencMs: 4.5,
            valenMs: 31.2,
            totalMs: 36.1,
          }));
          return;
        }
        if (req.url === '/v1/audio') {
          res.writeHead(200, { 'content-type': 'application/json' });
          res.end(JSON.stringify({
            ok: true,
            text: 'volume up',
            pendingText: 'volume up',
            action: 'sys:volume_up',
            stage: 'valen_2b',
            firedMid: true,
            earlybirdMs: 8.9,
            biencMs: 3.2,
            valenMs: 41.0,
            totalMs: 53.5,
          }));
          return;
        }
        if (req.url === '/v1/vision') {
          res.writeHead(200, { 'content-type': 'application/json' });
          res.end(JSON.stringify({
            ok: true,
            found: true,
            x: 0.42,
            y: 0.61,
            bbox: [0.35, 0.55, 0.49, 0.67],
            confidence: 0.93,
            presentProb: 0.95,
            valenMs: 214.5,
          }));
          return;
        }
        res.writeHead(404);
        res.end();
      });
    });

    await new Promise<void>((resolve) => mockFastCU.listen(0, '127.0.0.1', resolve));
    const mockPort = (mockFastCU.address() as { port: number }).port;

    const hostPort = 18000 + Math.floor(Math.random() * 10000);
    const origin = `http://127.0.0.1:${hostPort}`;
    const child: ChildProcess = spawn(process.execPath, [join(ROOT, 'server/main.ts')], {
      env: {
        ...process.env,
        PORT: String(hostPort),
        SUPERSPACE_CLAUDE_DIR: claudeDir,
        SUPERSPACE_STATE_DIR: stateDir,
        SUPERSPACE_CLAUDE_BIN: FAKE_CLAUDE,
        SUPERSPACE_SERVE_SOCKET: 'off',
        SUPERSPACE_DISABLE_TTS: '1',
      },
      stdio: 'ignore',
    });

    try {
      let ready = false;
      for (let i = 0; i < 120 && !ready; i++) {
        await new Promise((r) => setTimeout(r, 75));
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

      // 1. Unauthenticated request rejected (401)
      const unauthHealth = await fetch(`${origin}/api/desktop/fast-cu/health`);
      expect(unauthHealth.status).toBe(401);

      const unauth = await fetch(`${origin}/api/desktop/fast-cu/step`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ screenId: 's1', words: 'cursor to center', endHere: true }),
      });
      expect(unauth.status).toBe(401);

      // 2. Missing discovery file -> 503 fastcu_service_not_running
      const missingHealth = await fetch(`${origin}/api/desktop/fast-cu/health`, { headers });
      expect(missingHealth.status).toBe(503);

      const missing = await fetch(`${origin}/api/desktop/fast-cu/step`, {
        method: 'POST',
        headers,
        body: JSON.stringify({ screenId: 's1', words: 'cursor to center', endHere: true }),
      });
      expect(missing.status).toBe(503);

      // 3. World-readable discovery file (0644) MUST be rejected (503)
      const discPath = join(stateDir, 'fastcu-service.json');
      writeFileSync(discPath, JSON.stringify({ url: `http://127.0.0.1:${mockPort}`, token: mockToken }));
      chmodSync(discPath, 0o644);
      const badPerm = await fetch(`${origin}/api/desktop/fast-cu/step`, {
        method: 'POST',
        headers,
        body: JSON.stringify({ screenId: 's1', words: 'cursor to center', endHere: true }),
      });
      expect(badPerm.status).toBe(503);

      // 4. Non-loopback URL with 0600 MUST be rejected (503)
      writeFileSync(discPath, JSON.stringify({ url: 'https://evil.example.com', token: mockToken }));
      chmodSync(discPath, 0o600);
      const badHost = await fetch(`${origin}/api/desktop/fast-cu/step`, {
        method: 'POST',
        headers,
        body: JSON.stringify({ screenId: 's1', words: 'cursor to center', endHere: true }),
      });
      expect(badHost.status).toBe(503);

      // 5. Valid 0600 loopback discovery -> /health, /screen and /step succeed with Bearer auth!
      writeFileSync(discPath, JSON.stringify({ url: `http://127.0.0.1:${mockPort}`, token: mockToken }));
      chmodSync(discPath, 0o600);

      const healthRes = await fetch(`${origin}/api/desktop/fast-cu/health`, { headers });
      expect(healthRes.status).toBe(200);
      const healthJson = (await healthRes.json()) as { ok: boolean; fastcuReady: boolean };
      expect(healthJson.ok).toBe(true);
      expect(healthJson.fastcuReady).toBe(true);

      const scrRes = await fetch(`${origin}/api/desktop/fast-cu/screen`, {
        method: 'POST',
        headers,
        body: JSON.stringify({
          screenId: 'safari-42',
          appName: 'Safari',
          candidates: [{ id: 'sys:cursor_center', rendered: 'System: Move cursor to center' }],
        }),
      });
      expect(scrRes.status).toBe(200);
      const scrJson = (await scrRes.json()) as { ok: boolean; screenId: string; count: number };
      expect(scrJson.ok).toBe(true);
      expect(scrJson.screenId).toBe('safari-42');
      expect(seenAuth).toBe(`Bearer ${mockToken}`);

      const stepRes = await fetch(`${origin}/api/desktop/fast-cu/step`, {
        method: 'POST',
        headers,
        body: JSON.stringify({ screenId: 'safari-42', appName: 'Safari', words: 'cursor to center', endHere: true }),
      });
      expect(stepRes.status).toBe(200);
      const stepJson = (await stepRes.json()) as { ok: boolean; action: string; stage: string; valenMs: number };
      expect(stepJson.ok).toBe(true);
      expect(stepJson.action).toBe('sys:cursor_center');
      expect(stepJson.stage).toBe('valen_2b');
      expect(stepJson.valenMs).toBeCloseTo(31.2, 1);

      const audioRes = await fetch(`${origin}/api/desktop/fast-cu/audio`, {
        method: 'POST',
        headers,
        body: JSON.stringify({
          sessionId: 'pilot-test',
          screenId: 'safari-42',
          appName: 'Safari',
          pcm16Base64: Buffer.alloc(2560).toString('base64'),
          endOfUtterance: false,
        }),
      });
      expect(audioRes.status).toBe(200);
      const audioJson = (await audioRes.json()) as { ok: boolean; action: string; firedMid: boolean; earlybirdMs: number };
      expect(audioJson.ok).toBe(true);
      expect(audioJson.action).toBe('sys:volume_up');
      expect(audioJson.firedMid).toBe(true);
      expect(audioJson.earlybirdMs).toBeCloseTo(8.9, 1);

      const visionRes = await fetch(`${origin}/api/desktop/fast-cu/vision`, {
        method: 'POST',
        headers,
        body: JSON.stringify({
          imageBase64: Buffer.from('fake-jpeg').toString('base64'),
          instruction: 'watercolor',
          appName: 'Backdrop',
        }),
      });
      expect(visionRes.status).toBe(200);
      const visionJson = (await visionRes.json()) as { ok: boolean; found: boolean; x: number; y: number; confidence: number };
      expect(visionJson.ok).toBe(true);
      expect(visionJson.found).toBe(true);
      expect(visionJson.x).toBeCloseTo(0.42, 2);
      expect(visionJson.confidence).toBeCloseTo(0.93, 2);
    } finally {
      child.kill('SIGTERM');
      mockFastCU.close();
    }
  });
});
