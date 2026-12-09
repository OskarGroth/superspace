// The host's two doors: localhost for this Mac, and the Tailscale Serve socket that
// only lets in the owner's own devices. Runs the real server against fakes.

import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { spawn, type ChildProcess } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, statSync } from 'node:fs';
import { request } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { forwardedClient, Tailnet } from '../server/tailnet.ts';

const ROOT = fileURLToPath(new URL('..', import.meta.url));
let dir: string;
let host: ChildProcess;
const PORT = 4300 + Math.floor(Math.random() * 300);
let socket: string;

function call(opts: { socketPath?: string; port?: number; path: string; method?: string; headers?: Record<string, string>; body?: string }): Promise<{ status: number; body: string }> {
  return new Promise((resolve, reject) => {
    const req = request({ socketPath: opts.socketPath, host: '127.0.0.1', port: opts.port, path: opts.path, method: opts.method ?? 'GET', headers: opts.headers }, (res) => {
      let body = '';
      res.on('data', (c) => (body += c));
      res.on('end', () => resolve({ status: res.statusCode ?? 0, body }));
    });
    req.on('error', reject);
    req.end(opts.body);
  });
}

const viaServe = (ip: string | undefined, extra: Record<string, string> = {}) => ({
  socketPath: socket,
  headers: { host: 'test-studio.tailnet.ts.net', 'tailscale-user-login': 'owner@example.com', ...(ip ? { 'x-forwarded-for': ip } : {}), ...extra },
});

function startHost(env: Record<string, string>): ChildProcess {
  return spawn(process.execPath, [join(ROOT, 'server', 'main.ts')], {
    env: {
      ...process.env,
      SUPERSPACE_CLAUDE_DIR: join(dir, 'claude'),
      SUPERSPACE_STATE_DIR: join(dir, 'state'),
      SUPERSPACE_TAILSCALE_BIN: join(ROOT, 'tools', 'fake-tailscale.ts'),
      ...env,
    },
    stdio: 'ignore',
  });
}

beforeAll(async () => {
  dir = mkdtempSync(join('/tmp', 'ss-remote-'));
  mkdirSync(join(dir, 'claude', 'projects'), { recursive: true });
  mkdirSync(join(dir, 'claude', 'sessions'), { recursive: true });
  socket = join(dir, 'serve', 'serve.sock');
  host = startHost({ PORT: String(PORT), SUPERSPACE_SERVE_SOCKET: socket });
  for (let i = 0; i < 100; i++) {
    try {
      statSync(socket);
      await call({ port: PORT, path: '/api/whoami', headers: { host: `localhost:${PORT}` } });
      return;
    } catch {
      await new Promise((r) => setTimeout(r, 100));
    }
  }
  throw new Error('host did not start');
});

afterAll(() => {
  host?.kill();
  rmSync(dir, { recursive: true, force: true });
});

const secret = () => readFileSync(join(dir, 'state', 'secret'), 'utf8').trim();

describe('remote access', () => {
  it('opens the Serve socket for its owner only', () => {
    expect(statSync(socket).mode & 0o777).toBe(0o600);
    expect(statSync(join(dir, 'serve')).mode & 0o777).toBe(0o700);
  });

  it('lets in the owner’s devices and names them', async () => {
    const res = await call({ ...viaServe('100.64.0.2'), path: '/api/whoami' });
    expect(res.status).toBe(200);
    expect(JSON.parse(res.body)).toEqual({ via: 'tailnet', device: 'test-laptop' });
  });

  it('refuses other users’ devices, tagged machines, unknown addresses and the host itself', async () => {
    for (const ip of ['100.64.0.4', '100.64.0.3', '100.64.9.9', '100.64.0.1']) {
      expect((await call({ ...viaServe(ip), path: '/api/whoami' })).status).toBe(403);
    }
  });

  it('needs Serve’s user header to name the owner', async () => {
    expect((await call({ ...viaServe('100.64.0.2', { 'tailscale-user-login': 'guest@example.com' }), path: '/api/whoami' })).status).toBe(403);
    const { headers } = viaServe('100.64.0.2');
    delete (headers as Record<string, string>)['tailscale-user-login'];
    expect((await call({ socketPath: socket, headers, path: '/api/whoami' })).status).toBe(403);
  });

  it('answers 503 (try again), not a lasting refusal, when Tailscale can’t be asked', async () => {
    expect((await call({ ...viaServe('100.64.0.9'), path: '/api/whoami' })).status).toBe(503);
    expect((await call({ ...viaServe('100.64.0.9'), path: '/api/whoami' })).status).toBe(503);
  });

  it('forbids framing', async () => {
    const res = await new Promise<Record<string, unknown>>((resolve, reject) => {
      const req = request({ socketPath: socket, path: '/', headers: viaServe('100.64.0.2').headers }, (r) => {
        r.resume();
        resolve(r.headers);
      });
      req.on('error', reject);
      req.end();
    });
    expect(res['x-frame-options']).toBe('DENY');
    expect(String(res['content-security-policy'])).toContain("frame-ancestors 'none'");
  });

  it('never takes over a socket another host is serving on', async () => {
    const second = startHost({ PORT: String(PORT + 1), SUPERSPACE_SERVE_SOCKET: socket, SUPERSPACE_SERVICE: '1' });
    const code = await new Promise((resolve) => second.on('exit', resolve));
    expect(code).toBe(1);
    expect((await call({ ...viaServe('100.64.0.2'), path: '/api/whoami' })).status).toBe(200);
  });

  it('refuses requests without a forwarded address or for another host name', async () => {
    expect((await call({ ...viaServe(undefined), path: '/api/sessions' })).status).toBe(403);
    expect((await call({ socketPath: socket, path: '/api/sessions', headers: { host: 'evil.example', 'x-forwarded-for': '100.64.0.2' } })).status).toBe(403);
  });

  it('trusts only the address Serve appended, not one the client sent', async () => {
    const spoofed = await call({ ...viaServe('100.64.0.2, 100.64.0.4'), path: '/api/whoami' });
    expect(spoofed.status).toBe(403);
  });

  it('never treats a localhost connection as a remote device', async () => {
    const res = await call({ port: PORT, path: '/api/whoami', headers: { host: `localhost:${PORT}`, 'x-forwarded-for': '100.64.0.2' } });
    expect(JSON.parse(res.body)).toEqual({ via: 'local' });
  });

  it('accepts actions only from the tailnet page’s own origin', async () => {
    const post = (origin: string) =>
      call({ ...viaServe('100.64.0.2', { origin, 'content-type': 'application/json', 'x-superspace-key': secret() }), path: '/api/sessions/none/messages', method: 'POST', body: '{"text":"hi"}' });
    expect((await post(`http://localhost:${PORT}`)).status).toBe(403);
    expect((await post('https://test-studio.tailnet.ts.net')).status).toBe(404); // got past the origin check
  });

  it('refuses changes without the install’s key, however good the headers look', async () => {
    const post = (headers: Record<string, string>) =>
      call({ ...viaServe('100.64.0.2', { origin: 'https://test-studio.tailnet.ts.net', 'content-type': 'application/json', ...headers }), path: '/api/sessions/none/messages', method: 'POST', body: '{"text":"hi"}' });
    expect((await post({})).status).toBe(401);
    expect((await post({ 'x-superspace-key': '0'.repeat(64) })).status).toBe(401);
    expect((await post({ 'x-superspace-key': secret() })).status).toBe(404);
    // The same from this Mac.
    const local = await call({ port: PORT, path: '/api/sessions/none/messages', method: 'POST', body: '{"text":"hi"}', headers: { host: `localhost:${PORT}`, origin: `http://localhost:${PORT}`, 'content-type': 'application/json' } });
    expect(local.status).toBe(401);
    expect(statSync(join(dir, 'state', 'secret')).mode & 0o777).toBe(0o600);
  });
});

describe('restart window', () => {
  it('answers changes with "starting, try again" until its sessions are back, never "not found"', async () => {
    const port = PORT + 7;
    const state = join(dir, 'restart-state');
    const starting = startHost({ PORT: String(port), SUPERSPACE_STATE_DIR: state, SUPERSPACE_SERVE_SOCKET: 'off', SUPERSPACE_TEST_INIT_DELAY_MS: '1500' });
    try {
      let res;
      for (let i = 0; i < 100; i++) {
        try {
          res = await call({ port, path: '/api/sessions/00000000-0000-0000-0000-000000000000/messages', method: 'POST', headers: { host: `localhost:${port}`, origin: `http://localhost:${port}`, 'content-type': 'application/json' }, body: '{"text":"hi"}' });
          break;
        } catch {
          await new Promise((r) => setTimeout(r, 50));
        }
      }
      expect(res?.status).toBe(503);
    } finally {
      starting.kill();
    }
  });
});

describe('Tailnet', () => {
  it('reads the client address Serve appended', () => {
    expect(forwardedClient('100.64.0.2')).toBe('100.64.0.2');
    expect(forwardedClient('1.2.3.4, 100.64.0.2')).toBe('100.64.0.2');
    expect(forwardedClient('not-an-ip')).toBeUndefined();
    expect(forwardedClient(undefined)).toBeUndefined();
  });

  it('refuses everyone when Tailscale is not running', async () => {
    const t = new Tailnet({ run: async () => ({ BackendState: 'Stopped' }) });
    expect(await t.self()).toBeUndefined();
    expect(await t.lookup('100.64.0.2')).toEqual({ unavailable: true });
  });

  it('shares one lookup per address and doesn’t cache failures', async () => {
    let whois = 0;
    let fail = true;
    const t = new Tailnet({
      run: async (args) => {
        if (args[0] === 'status') return { BackendState: 'Running', Self: { ID: 'nS', DNSName: 's.ts.net.', UserID: 1 }, User: { 1: { LoginName: 'o@x' } } };
        whois++;
        await new Promise((r) => setTimeout(r, 20));
        if (fail) throw Object.assign(new Error('boom'), { stderr: 'daemon restarting' });
        return { Node: { StableID: 'nL', ComputedName: 'laptop' }, UserProfile: { LoginName: 'o@x' } };
      },
    });
    const [a, b] = await Promise.all([t.lookup('100.64.0.2'), t.lookup('100.64.0.2')]);
    expect(whois).toBe(1);
    expect(a).toEqual({ unavailable: true });
    expect(b).toEqual(a);
    fail = false;
    expect(await t.lookup('100.64.0.2')).toMatchObject({ device: { name: 'laptop' } });
  });

  it('supports SUPERSPACE_SERVE_SOCKET=tcp:<port> loopback listener for macOS Tailscale.app', async () => {
    const tcpPort = 4700 + Math.floor(Math.random() * 200);
    const localPort = tcpPort + 1;
    const tcpHost = startHost({
      PORT: String(localPort),
      SUPERSPACE_STATE_DIR: join(dir, 'state-tcp'),
      SUPERSPACE_SERVE_SOCKET: `tcp:${tcpPort}`,
    });
    try {
      let body: string | undefined;
      for (let i = 0; i < 80; i++) {
        try {
          const r = await call({
            port: tcpPort,
            path: '/api/whoami',
            headers: { host: 'test-studio.tailnet.ts.net', 'tailscale-user-login': 'owner@example.com', 'x-forwarded-for': '100.64.0.2' },
          });
          if (r.status === 200) {
            body = r.body;
            break;
          }
        } catch {
          // Not listening yet.
        }
        await new Promise((r) => setTimeout(r, 50));
      }
      expect(body).toBeDefined();
      expect(JSON.parse(body!)).toEqual({ via: 'tailnet', device: 'test-laptop' });
      // Direct browser Host mismatch on the loopback Serve port is still refused with 403.
      const badHost = await call({ port: tcpPort, path: '/api/whoami', headers: { host: `localhost:${tcpPort}` } });
      expect(badHost.status).toBe(403);
    } finally {
      tcpHost.kill();
    }
  });
});
