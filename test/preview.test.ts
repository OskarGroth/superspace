// Tests for live website / dev-server preview proxy, port discovery, Tailscale Serve detection,
// header/CSP/redirect hardening, WebSocket upgrade tunneling, and payload parsing.

import { afterEach, describe, expect, it } from 'vitest';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { createServer, request as httpRequest, type IncomingHttpHeaders, type Server } from 'node:http';
import { connect as netConnect, type AddressInfo } from 'node:net';
import { fileURLToPath } from 'node:url';
import { DriveError } from '../server/driver.ts';
import {
  checkTailnetPreviewConfigured,
  discoverLoopbackPorts,
  isTailnetServeConfigured,
  parseLsofListeners,
  parsePreviewTarget,
  PreviewProxy,
  rewriteCspFrameAncestors,
  rewriteLocationHeader,
  validatePreviewTarget,
  type InternalPort,
} from '../server/preview.ts';
import { Tailnet } from '../server/tailnet.ts';

function sendHttp(opts: {
  port: number;
  path?: string;
  method?: string;
  headers?: Record<string, string>;
  body?: string;
}): Promise<{ status: number; headers: IncomingHttpHeaders; body: string }> {
  return new Promise((resolve, reject) => {
    const req = httpRequest(
      {
        host: '127.0.0.1',
        port: opts.port,
        path: opts.path ?? '/',
        method: opts.method ?? 'GET',
        headers: opts.headers,
        agent: false,
      },
      (res) => {
        const chunks: Buffer[] = [];
        res.on('data', (c: Buffer) => chunks.push(c));
        res.on('end', () =>
          resolve({
            status: res.statusCode ?? 0,
            headers: res.headers,
            body: Buffer.concat(chunks).toString('utf8'),
          }),
        );
      },
    );
    req.on('error', reject);
    if (opts.body !== undefined) req.write(opts.body);
    req.end();
  });
}

function sendRawUpgrade(opts: {
  port: number;
  path?: string;
  headers: Record<string, string>;
  payloadAfterUpgrade?: string;
}): Promise<{ statusLine: string; headersRaw: string; extra: string }> {
  return new Promise((resolve, reject) => {
    const sock = netConnect({ host: '127.0.0.1', port: opts.port });
    let buf = '';
    let sentExtra = false;
    let settled = false;

    const finish = () => {
      if (settled) return;
      settled = true;
      sock.destroy();
      const idx = buf.indexOf('\r\n\r\n');
      if (idx === -1) {
        resolve({ statusLine: buf.split('\r\n')[0] ?? '', headersRaw: buf, extra: '' });
      } else {
        const head = buf.slice(0, idx);
        const [statusLine = '', ...rest] = head.split('\r\n');
        resolve({ statusLine, headersRaw: rest.join('\r\n'), extra: buf.slice(idx + 4) });
      }
    };

    sock.once('connect', () => {
      const lines = [`GET ${opts.path ?? '/hmr'} HTTP/1.1`];
      for (const [k, v] of Object.entries(opts.headers)) lines.push(`${k}: ${v}`);
      lines.push('', '');
      sock.write(lines.join('\r\n'));
    });

    sock.on('data', (chunk: Buffer) => {
      buf += chunk.toString('utf8');
      const headerEnd = buf.indexOf('\r\n\r\n');
      if (headerEnd !== -1) {
        const statusLine = buf.slice(0, buf.indexOf('\r\n'));
        if (statusLine.includes('101') && opts.payloadAfterUpgrade && !sentExtra) {
          sentExtra = true;
          sock.write(opts.payloadAfterUpgrade);
        } else if (!statusLine.includes('101')) {
          finish();
        } else if (buf.slice(headerEnd + 4).includes('ECHO:')) {
          finish();
        }
      }
    });

    sock.once('end', finish);
    sock.once('close', finish);
    sock.once('error', (err) => {
      if (!settled) {
        settled = true;
        reject(err);
      }
    });
  });
}

async function getFreePort(): Promise<number> {
  const srv = createServer();
  await new Promise<void>((resolve) => srv.listen(0, '127.0.0.1', resolve));
  const port = (srv.address() as AddressInfo).port;
  await new Promise<void>((resolve) => srv.close(() => resolve()));
  return port;
}

function makeFakeTailnet(): Tailnet {
  const OWNER = 1;
  const users: Record<number, { LoginName: string }> = {
    1: { LoginName: 'owner@example.com' },
    2: { LoginName: 'guest@example.com' },
  };
  const nodes: Record<string, { id: string; name: string; user: number; tags?: string[] }> = {
    '100.64.0.1': { id: 'nStudio', name: 'test-studio', user: OWNER },
    '100.64.0.2': { id: 'nLaptop', name: 'test-laptop', user: OWNER },
    '100.64.0.3': { id: 'nServer', name: 'test-server', user: OWNER, tags: ['tag:server'] },
    '100.64.0.4': { id: 'nGuest', name: 'guest-phone', user: 2 },
    '100.64.0.5': { id: 'nPhone', name: 'test-phone', user: OWNER },
  };
  return new Tailnet({
    run: async (args) => {
      if (args[0] === 'status') {
        return {
          BackendState: 'Running',
          Self: { ID: 'nStudio', DNSName: 'test-studio.tailnet.ts.net.', UserID: OWNER },
          User: users,
        };
      }
      if (args[0] === 'whois') {
        const ip = args[2] ?? '';
        if (ip === '100.64.0.9') {
          throw Object.assign(new Error('daemon busy'), { stderr: 'failed to connect to local Tailscale daemon' });
        }
        const node = nodes[ip];
        if (!node) {
          throw Object.assign(new Error('not found'), { stderr: 'peer not found' });
        }
        return {
          Node: {
            StableID: node.id,
            ComputedName: node.name,
            Name: `${node.name}.tailnet.ts.net.`,
            Tags: node.tags ?? null,
          },
          UserProfile: users[node.user],
        };
      }
      throw new Error(`unexpected tailscale args: ${args.join(' ')}`);
    },
  });
}

describe('preview payload validation & parsing', () => {
  it('accepts valid ports and safe relative paths', () => {
    expect(validatePreviewTarget({ port: 5173 })).toEqual({ port: 5173 });
    expect(validatePreviewTarget({ port: 1024, path: '' })).toEqual({ port: 1024 });
    expect(validatePreviewTarget({ port: 65535, path: '/dashboard?tab=1#top' })).toEqual({
      port: 65535,
      path: '/dashboard?tab=1#top',
    });
    expect(parsePreviewTarget(JSON.stringify({ port: 3000, path: '/app' }))).toEqual({
      port: 3000,
      path: '/app',
    });
  });

  it('rejects invalid ports and unsafe paths with DriveError(400)', () => {
    const badTargets: unknown[] = [
      null,
      '3000',
      [],
      {},
      { port: 80 },
      { port: 1023 },
      { port: 65536 },
      { port: 3000.5 },
      { port: '3000' },
      { port: 3000, path: 'relative/path' },
      { port: 3000, path: 'https://evil.example' },
      { port: 3000, path: '//evil.example' },
      { port: 3000, path: '/\\evil.example' },
      { port: 3000, path: '/bad\r\nheader' },
      { port: 3000, path: '/bad\nline' },
      { port: 3000, path: '/bad\0nul' },
      { port: 3000, path: `/${'a'.repeat(1024)}` },
    ];

    for (const raw of badTargets) {
      expect(() => validatePreviewTarget(raw)).toThrow(DriveError);
      try {
        validatePreviewTarget(raw);
      } catch (err) {
        expect((err as DriveError).status).toBe(400);
      }
      expect(parsePreviewTarget(JSON.stringify(raw))).toBeUndefined();
    }

    expect(parsePreviewTarget('{not json')).toBeUndefined();
    expect(parsePreviewTarget(undefined)).toBeUndefined();
  });

  it('enforces sandboxed iframe attributes without allow-top-navigation in PreviewPane', () => {
    const paneSource = readFileSync(
      fileURLToPath(new URL('../web/src/construct/PreviewPane.tsx', import.meta.url)),
      'utf8',
    );
    expect(paneSource).toContain(
      "'allow-scripts allow-same-origin allow-forms allow-modals allow-downloads'",
    );
    expect(paneSource).toContain(
      "'allow-scripts allow-same-origin allow-forms allow-popups allow-modals allow-downloads'",
    );
    expect(paneSource).toContain('referrerpolicy="origin"');
    expect(paneSource).not.toMatch(/sandbox[^>\n]*allow-top-navigation/);
  });
});

describe('loopback port discovery (lsof parsing & enrichment)', () => {
  it('never mixes PID and dialHost across distinct processes bound to IPv6 vs IPv4 on the same port', () => {
    const lsofOut = [
      'p100',
      'cipv6-proc',
      'n[::1]:3000',
      'p200',
      'cipv4-proc',
      'n127.0.0.1:3000',
    ].join('\n');
    const parsed = parseLsofListeners(lsofOut);
    expect(parsed).toEqual([
      { port: 3000, pid: 200, command: 'ipv4-proc', dialHost: '127.0.0.1' },
    ]);
  });
  it('accepts loopback/wildcard listeners, prefers 127.0.0.1 over ::1, and excludes non-loopback & denied ports', () => {
    const lsofOut = [
      'p1001',
      'cnode',
      'f20',
      'n127.0.0.1:5173',
      'f21',
      'n[::1]:5173',
      'p1002',
      'cnext-server',
      'f15',
      'n[::1]:3000',
      'p1003',
      'cpython3',
      'f8',
      'n*:8000',
      'p1004',
      'cpublic-only',
      'f9',
      'n192.168.1.50:9000',
      'f10',
      'n100.64.0.1:9001',
      'f11',
      'n[fe80::1]:9002',
      'p1005',
      'cprivileged',
      'f7',
      'n127.0.0.1:80',
      'p1006',
      'csuperspace',
      'f12',
      'n127.0.0.1:4317',
      'f13',
      'n127.0.0.1:4319',
      'f14',
      'n127.0.0.1:5173->127.0.0.1:61000',
    ].join('\n');

    const denied = new Set([4317, 4318, 4319, 4320]);
    const ports = parseLsofListeners(lsofOut, denied);

    expect(ports).toEqual([
      { port: 3000, pid: 1002, command: 'next-server', dialHost: '::1' },
      { port: 5173, pid: 1001, command: 'node', dialHost: '127.0.0.1' },
      { port: 8000, pid: 1003, command: 'python3', dialHost: '127.0.0.1' },
    ]);
  });

  it('passes -a and -u <uid> to lsof, enriches cwd, and matches sessions by exact or subdirectory cwd', async () => {
    const calls: string[][] = [];
    const lsofRunner = async (args: string[]) => {
      calls.push(args);
      if (args.includes('-sTCP:LISTEN')) {
        return ['p201', 'cvite', 'f10', 'n127.0.0.1:5173', 'p202', 'cnode', 'f11', 'n*:3001'].join('\n');
      }
      if (args.includes('cwd')) {
        return ['p201', 'fcwd', 'n/Users/demo/app/web', 'p202', 'fcwd', 'n/Users/demo/other'].join('\n');
      }
      return '';
    };

    const ports = await discoverLoopbackPorts({
      uid: 501,
      deniedPorts: [4317],
      lsofRunner,
      sessions: [
        { id: 's-root', title: 'App monorepo', cwd: '/Users/demo/app' },
        { id: 's-other', title: 'Other repo', cwd: '/Users/demo/other' },
      ],
    });

    expect(calls[0]).toContain('-a');
    expect(calls[0]).toContain('-u');
    expect(calls[0]).toContain('501');
    expect(calls[1]).toEqual(['-nP', '-a', '-p', '202,201', '-d', 'cwd', '-Fn']);

    expect(ports).toEqual([
      {
        port: 3001,
        pid: 202,
        command: 'node',
        dialHost: '127.0.0.1',
        cwd: '/Users/demo/other',
        sessionId: 's-other',
        sessionTitle: 'Other repo',
      },
      {
        port: 5173,
        pid: 201,
        command: 'vite',
        dialHost: '127.0.0.1',
        cwd: '/Users/demo/app/web',
        sessionId: 's-root',
        sessionTitle: 'App monorepo',
      },
    ]);
  });

  it('remains failure-safe when cwd enrichment fails', async () => {
    const lsofRunner = async (args: string[]) => {
      if (args.includes('cwd')) throw new Error('timeout');
      return ['p301', 'cnode', 'f9', 'n127.0.0.1:4000'].join('\n');
    };
    const ports = await discoverLoopbackPorts({ uid: 501, lsofRunner });
    expect(ports).toEqual([{ port: 4000, pid: 301, command: 'node', dialHost: '127.0.0.1' }]);
  });

  it('discovers a real local listener via /usr/sbin/lsof and respects deniedPorts', async () => {
    const srv = createServer();
    await new Promise<void>((resolve) => srv.listen(0, '127.0.0.1', resolve));
    const port = (srv.address() as AddressInfo).port;
    try {
      const found = await discoverLoopbackPorts();
      const entry = found.find((p) => p.port === port);
      expect(entry).toBeDefined();
      expect(entry?.pid).toBe(process.pid);
      expect(entry?.dialHost).toBe('127.0.0.1');

      const excluded = await discoverLoopbackPorts({ deniedPorts: [port] });
      expect(excluded.some((p) => p.port === port)).toBe(false);
    } finally {
      await new Promise<void>((resolve) => srv.close(() => resolve()));
    }
  });
});

describe('Tailscale Serve preview detection', () => {
  it('recognizes HTTPS :8443 -> 127.0.0.1:4320 and rejects Funnel or mismatched targets', () => {
    const valid = {
      TCP: { '8443': { HTTPS: true } },
      Web: {
        'mac.tailnet.ts.net:8443': {
          Handlers: { '/': { Proxy: 'http://127.0.0.1:4320' } },
        },
      },
    };
    expect(isTailnetServeConfigured(valid, 8443, 4320)).toBe(true);
    expect(isTailnetServeConfigured(valid, 8443, 4318)).toBe(false);
    expect(isTailnetServeConfigured({ ...valid, AllowFunnel: { 'mac.tailnet.ts.net:8443': true } }, 8443, 4320)).toBe(false);
    expect(isTailnetServeConfigured({ TCP: { '8443': { HTTPS: false } }, Web: valid.Web }, 8443, 4320)).toBe(false);
  });

  it('checkTailnetPreviewConfigured returns configured status and setupHint', async () => {
    const ok = await checkTailnetPreviewConfigured(8443, 4320, async () => ({
      TCP: { '8443': { HTTPS: true } },
      Web: { 'mac.tailnet.ts.net:8443': { Handlers: { '/': { Proxy: 'http://127.0.0.1:4320' } } } },
    }));
    expect(ok.configured).toBe(true);
    expect(ok.setupHint).toContain('serve --bg --https=8443 http://127.0.0.1:4320');

    const fail = await checkTailnetPreviewConfigured(8443, 4320, async () => {
      throw new Error('tailscaled down');
    });
    expect(fail.configured).toBe(false);
    expect(fail.setupHint).toContain('serve --bg --https=8443 http://127.0.0.1:4320');
  });
});

describe('CSP & Location header hardening helpers', () => {
  it('strips upstream frame-ancestors across single, array, and comma-separated policies', () => {
    const ancestors = 'http://localhost:4317 http://127.0.0.1:4317';
    expect(rewriteCspFrameAncestors(undefined, ancestors)).toBe(`frame-ancestors ${ancestors}`);
    expect(rewriteCspFrameAncestors("default-src 'self'; frame-ancestors 'none'; img-src data:", ancestors)).toBe(
      `default-src 'self'; img-src data:; frame-ancestors ${ancestors}`,
    );
    expect(rewriteCspFrameAncestors("default-src 'self', frame-ancestors *", ancestors)).toBe(
      `default-src 'self'; frame-ancestors ${ancestors}, frame-ancestors ${ancestors}`,
    );
    expect(rewriteCspFrameAncestors(["default-src 'self'; frame-ancestors *", "script-src 'self'"], ancestors)).toBe(
      `default-src 'self'; frame-ancestors ${ancestors}, script-src 'self'; frame-ancestors ${ancestors}`,
    );
  });

  it('rewrites loopback absolute redirects for active port to relative paths without open redirects', () => {
    expect(rewriteLocationHeader('http://localhost:5173/login?next=/app#1', 5173)).toBe('/login?next=/app#1');
    expect(rewriteLocationHeader('http://127.0.0.1:5173/home', 5173)).toBe('/home');
    expect(rewriteLocationHeader('http://[::1]:5173', 5173)).toBe('/');
    expect(rewriteLocationHeader('http://localhost:5173//evil.example', 5173)).toBe('/evil.example');
    expect(rewriteLocationHeader('http://localhost:9999/other', 5173)).toBe('http://localhost:9999/other');
    expect(rewriteLocationHeader('https://example.com/oauth', 5173)).toBe('https://example.com/oauth');
    expect(rewriteLocationHeader('/already-relative', 5173)).toBe('/already-relative');
  });
});

describe('PreviewProxy end-to-end (local + tailnet HTTP & WebSocket)', () => {
  const closers: Array<() => Promise<void>> = [];

  afterEach(async () => {
    while (closers.length > 0) {
      await closers.pop()!();
    }
  });

  async function startMockDevServer(): Promise<{
    port: number;
    lastHttpHeaders: () => IncomingHttpHeaders | undefined;
    lastWsHeaders: () => IncomingHttpHeaders | undefined;
    close: () => Promise<void>;
  }> {
    let seenHttpHeaders: IncomingHttpHeaders | undefined;
    let seenWsHeaders: IncomingHttpHeaders | undefined;

    const srv: Server = createServer((req, res) => {
      seenHttpHeaders = { ...req.headers };
      if (req.url === '/redirect') {
        res.writeHead(302, {
          location: `http://localhost:${port}/after?ok=1`,
          'x-frame-options': 'DENY',
        });
        res.end();
        return;
      }
      if (req.url === '/echo' && req.method === 'POST') {
        const chunks: Buffer[] = [];
        req.on('data', (c: Buffer) => chunks.push(c));
        req.on('end', () => {
          res.writeHead(200, { 'content-type': 'application/json' });
          res.end(JSON.stringify({ method: req.method, body: Buffer.concat(chunks).toString('utf8') }));
        });
        return;
      }
      res.writeHead(200, {
        'content-type': 'text/html; charset=utf-8',
        'x-frame-options': 'SAMEORIGIN',
        'content-security-policy': "default-src 'self'; frame-ancestors 'none'",
      });
      res.end('<h1>hello dev</h1>');
    });

    srv.on('upgrade', (req, socket) => {
      seenWsHeaders = { ...req.headers };
      const key = req.headers['sec-websocket-key'] ?? '';
      const accept = createHash('sha1').update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest('base64');
      socket.write(
        [
          'HTTP/1.1 101 Switching Protocols',
          'Upgrade: websocket',
          'Connection: Upgrade',
          `Sec-WebSocket-Accept: ${accept}`,
          'Set-Cookie: sid=ws-cookie; Domain=localhost; Path=/',
          'Service-Worker-Allowed: /',
          '',
          '',
        ].join('\r\n'),
      );
      socket.on('data', (chunk) => {
        socket.write(`ECHO:${chunk.toString('utf8')}`);
      });
    });

    const sockets = new Set<import('node:net').Socket>();
    srv.on('connection', (sock) => {
      sockets.add(sock);
      sock.once('close', () => sockets.delete(sock));
    });

    await new Promise<void>((resolve) => srv.listen(0, '127.0.0.1', resolve));
    const port = (srv.address() as AddressInfo).port;
    const close = () =>
      new Promise<void>((resolve) => {
        for (const s of sockets) s.destroy();
        sockets.clear();
        srv.close(() => resolve());
        srv.closeAllConnections?.();
      });
    closers.push(close);

    return {
      port,
      lastHttpHeaders: () => seenHttpHeaders,
      lastWsHeaders: () => seenWsHeaders,
      close,
    };
  }

  it('enforces local separate-origin isolation, strips auth headers, hardens CSP/redirects, and tunnels WebSockets', async () => {
    const dev = await startMockDevServer();
    let activeList: InternalPort[] = [
      { port: dev.port, pid: process.pid, command: 'vite', dialHost: '127.0.0.1', cwd: '/repo/web' },
    ];

    const proxy = new PreviewProxy({
      superspacePort: 4317,
      servePort: 4318,
      localPort: 0,
      serveProxyPort: 0,
      listenerCacheMs: 20,
      discoverPorts: async () => activeList,
    });
    await proxy.start();
    closers.push(() => proxy.close());

    const localPort = proxy.localPort!;
    expect(localPort).toBeGreaterThan(1024);

    // Before activation, status reports enabled with no active origin until user explicitly activates
    const stBefore = await proxy.status('local', 'localhost:4317', [{ id: 's1', title: 'Web UI', cwd: '/repo' }]);
    expect(stBefore.enabled).toBe(true);
    expect(stBefore.origin).toBeUndefined();
    expect(stBefore.activePort).toBeUndefined();
    expect(stBefore.ports[0]?.sessionId).toBe('s1');
    expect(stBefore.ports[0]?.sessionTitle).toBe('Web UI');

    // Denylist & non-listening rejection
    await expect(proxy.activate(4317)).rejects.toMatchObject({ status: 403 });
    await expect(proxy.activate(4318)).rejects.toMatchObject({ status: 403 });
    await expect(proxy.activate(localPort)).rejects.toMatchObject({ status: 403 });
    await expect(proxy.activate(59999)).rejects.toMatchObject({ status: 404 });
    await expect(proxy.activate(80)).rejects.toMatchObject({ status: 400 });

    // Before activation, requests return 404
    const noTarget = await sendHttp({ port: localPort, headers: { host: `127.0.0.1:${localPort}` } });
    expect(noTarget.status).toBe(404);

    // Activate mock dev server — assigns cryptographically unique origin p<hex>.localhost:<localPort>
    const activated = await proxy.activate(dev.port);
    expect(activated.hostToken).toMatch(/^[0-9a-f]{16}$/);
    const activeHost = `p${activated.hostToken}.localhost:${localPort}`;
    const activeOrigin = `http://${activeHost}`;

    const stAfter = await proxy.status('local', 'localhost:4317');
    expect(stAfter.origin).toBe(activeOrigin);
    expect(stAfter.activePort).toBe(dev.port);
    expect(stAfter.activeGen).toBe(activated.gen);

    // DNS rebinding & raw 127.0.0.1/localhost/wrong-token Host rejection
    expect((await sendHttp({ port: localPort, headers: { host: `evil.example:${localPort}` } })).status).toBe(403);
    expect((await sendHttp({ port: localPort, headers: { host: `127.0.0.1:${localPort}` } })).status).toBe(403);
    expect((await sendHttp({ port: localPort, headers: { host: `p0000000000000000.localhost:${localPort}` } })).status).toBe(403);

    // Cross-site iframe navigation without Superspace Referer (e.g. opaque srcdoc self-navigation) is rejected 403
    expect(
      (
        await sendHttp({
          port: localPort,
          path: '/?leak=secret',
          headers: {
            host: activeHost,
            'sec-fetch-site': 'cross-site',
            'sec-fetch-mode': 'navigate',
            'sec-fetch-dest': 'iframe',
          },
        })
      ).status,
    ).toBe(403);

    // Proxied GET with Superspace Referer strips sensitive headers & Superspace Referer, rewrites Host, strips X-Frame-Options, and overrides CSP
    const ok = await sendHttp({
      port: localPort,
      path: '/',
      headers: {
        host: activeHost,
        referer: 'http://localhost:4317/',
        'sec-fetch-site': 'cross-site',
        'sec-fetch-mode': 'navigate',
        'sec-fetch-dest': 'iframe',
        'x-superspace-key': 'secret-key-never-forward',
        'tailscale-user-login': 'owner@example.com',
        'tailscale-user-name': 'Oskar',
        'tailscale-user-profile-pic': 'https://pic',
        'x-forwarded-for': '100.64.0.2',
        'x-forwarded-host': 'mac.ts.net',
        'x-forwarded-proto': 'https',
      },
    });
    expect(ok.status).toBe(200);
    expect(ok.body).toBe('<h1>hello dev</h1>');
    expect(ok.headers['x-frame-options']).toBeUndefined();
    expect(ok.headers['content-security-policy']).toBe(
      "default-src 'self'; frame-ancestors http://localhost:4317 http://127.0.0.1:4317",
    );
    expect(ok.headers['referrer-policy']).toBe('no-referrer');
    expect(ok.headers['x-superspace-preview-port']).toBe(String(dev.port));

    const upstreamHdrs = dev.lastHttpHeaders()!;
    expect(upstreamHdrs.host).toBe(`localhost:${dev.port}`);
    expect(upstreamHdrs.referer).toBeUndefined();
    expect(upstreamHdrs['x-superspace-key']).toBeUndefined();
    expect(upstreamHdrs['tailscale-user-login']).toBeUndefined();
    expect(upstreamHdrs['tailscale-user-name']).toBeUndefined();
    expect(upstreamHdrs['tailscale-user-profile-pic']).toBeUndefined();
    expect(upstreamHdrs['x-forwarded-for']).toBeUndefined();
    expect(upstreamHdrs['x-forwarded-host']).toBeUndefined();
    expect(upstreamHdrs['x-forwarded-proto']).toBeUndefined();

    // Service Worker & cross-site subresource/CSRF protection
    expect(
      (
        await sendHttp({
          port: localPort,
          path: '/sw.js',
          headers: { host: activeHost, 'sec-fetch-dest': 'serviceworker', 'sec-fetch-site': 'same-origin' },
        })
      ).status,
    ).toBe(403);
    expect(
      (
        await sendHttp({
          port: localPort,
          path: '/api/data',
          headers: { host: activeHost, 'sec-fetch-site': 'cross-site', 'sec-fetch-mode': 'cors', 'sec-fetch-dest': 'empty' },
        })
      ).status,
    ).toBe(403);
    // Cross-site POST and origin-less POST are rejected with 403
    expect(
      (
        await sendHttp({
          port: localPort,
          path: '/echo',
          method: 'POST',
          headers: { host: activeHost, origin: 'https://evil.example', 'sec-fetch-site': 'cross-site' },
          body: 'csrf',
        })
      ).status,
    ).toBe(403);
    expect(
      (
        await sendHttp({
          port: localPort,
          path: '/echo',
          method: 'POST',
          headers: { host: activeHost, 'content-type': 'text/plain' },
          body: 'no-origin',
        })
      ).status,
    ).toBe(403);

    // 3xx redirects are never followed server-side and Location is rewritten relative
    const redir = await sendHttp({
      port: localPort,
      path: '/redirect',
      headers: { host: activeHost },
    });
    expect(redir.status).toBe(302);
    expect(redir.headers.location).toBe('/after?ok=1');
    expect(redir.headers['x-frame-options']).toBeUndefined();

    // Same-origin POST body forwarding works
    const postRes = await sendHttp({
      port: localPort,
      path: '/echo',
      method: 'POST',
      headers: {
        host: activeHost,
        origin: activeOrigin,
        'sec-fetch-site': 'same-origin',
        'content-type': 'text/plain',
      },
      body: 'hello-body',
    });
    expect(postRes.status).toBe(200);
    expect(JSON.parse(postRes.body)).toEqual({ method: 'POST', body: 'hello-body' });

    // WebSocket upgrade rejects cross-origin & bad Host & non-websocket upgrades
    const badWsOrigin = await sendRawUpgrade({
      port: localPort,
      headers: {
        Host: activeHost,
        Origin: 'http://evil.example',
        Upgrade: 'websocket',
        Connection: 'Upgrade',
        'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
        'Sec-WebSocket-Version': '13',
      },
    });
    expect(badWsOrigin.statusLine).toContain('403');

    const superspaceWsOrigin = await sendRawUpgrade({
      port: localPort,
      headers: {
        Host: activeHost,
        Origin: 'http://localhost:4317',
        Upgrade: 'websocket',
        Connection: 'Upgrade',
        'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
        'Sec-WebSocket-Version': '13',
      },
    });
    expect(superspaceWsOrigin.statusLine).toContain('403');

    const h2cSmuggle = await sendRawUpgrade({
      port: localPort,
      headers: {
        Host: activeHost,
        Origin: activeOrigin,
        Upgrade: 'h2c',
        Connection: 'Upgrade',
      },
    });
    expect(h2cSmuggle.statusLine).toContain('400');

    // Valid WebSocket upgrade tunnels bidirectionally and rewrites Host + Origin upstream
    const goodWs = await sendRawUpgrade({
      port: localPort,
      headers: {
        Host: activeHost,
        Origin: activeOrigin,
        Upgrade: 'websocket',
        Connection: 'Upgrade',
        'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
        'Sec-WebSocket-Version': '13',
        'X-Superspace-Key': 'never-leak-over-ws',
      },
      payloadAfterUpgrade: 'ping-hmr',
    });
    expect(goodWs.statusLine).toContain('101');
    expect(goodWs.extra).toBe('ECHO:ping-hmr');
    // Local 101 handshake strips Domain= from Set-Cookie and strips Service-Worker-Allowed
    expect(goodWs.headersRaw).toContain('Set-Cookie: sid=ws-cookie; Path=/');
    expect(goodWs.headersRaw).not.toMatch(/Domain=localhost/i);
    expect(goodWs.headersRaw).not.toMatch(/Service-Worker-Allowed/i);
    expect(dev.lastWsHeaders()?.host).toBe(`localhost:${dev.port}`);
    expect(dev.lastWsHeaders()?.origin).toBe(`http://localhost:${dev.port}`);
    expect(dev.lastWsHeaders()?.['x-superspace-key']).toBeUndefined();

    // Process replacement (different PID on same port) invalidates active authorization
    activeList = [{ port: dev.port, pid: process.pid + 9999, command: 'other-proc', cwd: '/other', dialHost: '127.0.0.1' }];
    await new Promise((r) => setTimeout(r, 35));
    const rebound = await sendHttp({ port: localPort, headers: { host: activeHost } });
    expect(rebound.status).toBe(503);
    expect(proxy.activePort).toBeUndefined();

    // Re-activate new PID gets a brand new cryptographic host token; old activation Host stays 403
    const activated2 = await proxy.activate(dev.port);
    expect(activated2.gen).toBeGreaterThan(activated.gen);
    expect(activated2.hostToken).not.toBe(activated.hostToken);
    const staleOriginReq = await sendHttp({ port: localPort, headers: { host: activeHost } });
    expect(staleOriginReq.status).toBe(403);

    // Stopped port is rejected once listener cache expires and activePort clears
    activeList = [];
    await new Promise((r) => setTimeout(r, 35));
    const gone = await sendHttp({
      port: localPort,
      headers: { host: `p${activated2.hostToken}.localhost:${localPort}` },
    });
    expect(gone.status).toBe(503);
    expect(proxy.activePort).toBeUndefined();
  });

  it('prevents in-flight requests and pending activations from reviving a deactivated target', async () => {
    const dev = await startMockDevServer();
    let releaseDiscover: () => void = () => {};
    let callCount = 0;
    const proxy = new PreviewProxy({
      superspacePort: 4317,
      localPort: 0,
      serveProxyPort: 0,
      listenerCacheMs: 0,
      discoverPorts: async () => {
        callCount += 1;
        if (callCount === 1) {
          return [{ port: dev.port, pid: process.pid, command: 'vite', dialHost: '127.0.0.1' }];
        }
        await new Promise<void>((r) => {
          releaseDiscover = r;
        });
        return [{ port: dev.port, pid: process.pid, command: 'vite', dialHost: '127.0.0.1' }];
      },
    });
    await proxy.start();
    closers.push(() => proxy.close());

    const act = await proxy.activate(dev.port);
    const activeHost = `p${act.hostToken}.localhost:${proxy.localPort!}`;

    // 1. In-flight HTTP request awaiting slow discovery cannot revive deactivated target
    const reqPromise = sendHttp({ port: proxy.localPort!, headers: { host: activeHost } });
    await new Promise((r) => setTimeout(r, 15));
    proxy.deactivate();
    expect(proxy.activePort).toBeUndefined();
    releaseDiscover?.();
    const res = await reqPromise;
    expect(res.status).toBe(503);
    expect(proxy.activePort).toBeUndefined();

    // 2. Pending activate() awaiting slow discovery is canceled by deactivate() (409)
    releaseDiscover = () => {};
    const actPromise = proxy.activate(dev.port);
    await new Promise((r) => setTimeout(r, 15));
    proxy.deactivate();
    releaseDiscover();
    await expect(actPromise).rejects.toMatchObject({ status: 409 });
    expect(proxy.activePort).toBeUndefined();
  });

  it('enforces Tailnet Serve owner + peer whois gate on HTTP and WebSocket upgrades and never falls back to Superspace origin', async () => {
    const dev = await startMockDevServer();
    const serveProxyPort = await getFreePort();
    let tailnetConfigured = false;
    const tailnet = makeFakeTailnet();

    const proxy = new PreviewProxy({
      superspacePort: 4317,
      localPort: 0,
      serveProxyPort,
      tailnetPublicPort: 8443,
      tailnet,
      discoverPorts: async () => [{ port: dev.port, pid: process.pid, command: 'vite', dialHost: '127.0.0.1' }],
      checkTailnetConfigured: async () => ({
        configured: tailnetConfigured,
        setupHint: `tailscale serve --bg --https=8443 http://127.0.0.1:${serveProxyPort}`,
      }),
    });
    await proxy.start();
    closers.push(() => proxy.close());

    // When Tailscale Serve :8443 is NOT configured, omit origin and provide setupHint
    const unconfigured = await proxy.status('tailnet', 'test-studio.tailnet.ts.net');
    expect(unconfigured.tailnetConfigured).toBe(false);
    expect(unconfigured.origin).toBeUndefined();
    expect(unconfigured.setupHint).toContain(`--https=8443 http://127.0.0.1:${serveProxyPort}`);

    // When configured, return dedicated :8443 origin
    tailnetConfigured = true;
    const configured = await proxy.status('tailnet', 'test-studio.tailnet.ts.net', undefined, { callerDeviceId: 'nLaptop' });
    expect(configured.tailnetConfigured).toBe(true);
    expect(configured.origin).toBe('https://test-studio.tailnet.ts.net:8443');

    // Local activation must NEVER be accessible over Tailnet (HTTP or WebSocket)
    await proxy.activate(dev.port, { via: 'local' });
    const baseTailnetHeaders = {
      host: 'test-studio.tailnet.ts.net:8443',
      'tailscale-user-login': 'owner@example.com',
      'x-forwarded-for': '100.64.0.2',
      cookie: 'session=must-never-reach-upstream',
    };
    expect((await sendHttp({ port: serveProxyPort, headers: baseTailnetHeaders })).status).toBe(403);
    const wsLocalBlockedOnTailnet = await sendRawUpgrade({
      port: serveProxyPort,
      headers: {
        Host: 'test-studio.tailnet.ts.net:8443',
        Origin: 'https://test-studio.tailnet.ts.net:8443',
        'Tailscale-User-Login': 'owner@example.com',
        'X-Forwarded-For': '100.64.0.2',
        Upgrade: 'websocket',
        Connection: 'Upgrade',
        'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
        'Sec-WebSocket-Version': '13',
      },
    });
    expect(wsLocalBlockedOnTailnet.statusLine).toContain('403');
    // Tailnet GET /api/previews hides local-only activation
    const tailnetSeesLocal = await proxy.status('tailnet', 'test-studio.tailnet.ts.net', undefined, { callerDeviceId: 'nLaptop' });
    expect(tailnetSeesLocal.activePort).toBeUndefined();
    expect(tailnetSeesLocal.resetToken).toBeUndefined();

    // Activate over Tailnet bound to nLaptop
    const act = await proxy.activate(dev.port, { via: 'tailnet', ownerDeviceId: 'nLaptop' });

    // Local proxy refuses Tailnet-owned activation (symmetric transport isolation)
    expect(proxy.localActivationHost()).toBeUndefined();
    expect(
      (await sendHttp({ port: proxy.localPort!, headers: { host: `p${act.hostToken}.localhost:${proxy.localPort!}` } })).status,
    ).toBe(403);

    // GET status omits resetToken unless explicitly requested on POST /activate, and hides other devices' targets
    const getStatusOwner = await proxy.status('tailnet', 'test-studio.tailnet.ts.net', undefined, {
      callerDeviceId: 'nLaptop',
      includeResetToken: false,
    });
    expect(getStatusOwner.activePort).toBe(dev.port);
    expect(getStatusOwner.resetToken).toBeUndefined();
    const getStatusOtherDevice = await proxy.status('tailnet', 'test-studio.tailnet.ts.net', undefined, {
      callerDeviceId: 'nPhone',
      includeResetToken: true,
    });
    expect(getStatusOtherDevice.activePort).toBeUndefined();
    expect(getStatusOtherDevice.resetToken).toBeUndefined();

    // Another device of the same owner (nPhone) is immediately locked out (403) because nLaptop owns the activation
    expect(
      (await sendHttp({ port: serveProxyPort, headers: { ...baseTailnetHeaders, 'x-forwarded-for': '100.64.0.5' } })).status,
    ).toBe(403);

    // Before completing the two-step Clear-Site-Data + cookie binding handshake, normal Tailnet requests are blocked (409)
    expect((await sendHttp({ port: serveProxyPort, headers: baseTailnetHeaders })).status).toBe(409);

    // Wrong reset token is rejected (409)
    const iframeNavHeaders = {
      ...baseTailnetHeaders,
      referer: 'https://test-studio.tailnet.ts.net/',
      'sec-fetch-site': 'cross-site',
      'sec-fetch-mode': 'navigate',
      'sec-fetch-dest': 'iframe',
    };
    expect(
      (
        await sendHttp({
          port: serveProxyPort,
          path: '/__superspace_preview_activate?token=00000000000000000000000000000000&next=%2F',
          headers: iframeNavHeaders,
        })
      ).status,
    ).toBe(409);

    // Step 1: valid single-use resetToken emits Clear-Site-Data and redirects to Step 2 bind endpoint
    const resetRes = await sendHttp({
      port: serveProxyPort,
      path: `/__superspace_preview_activate?token=${act.hostToken}&next=%2Fdashboard`,
      headers: iframeNavHeaders,
    });
    expect(resetRes.status).toBe(302);
    expect(resetRes.headers['clear-site-data']).toBe('"cache", "cookies", "storage", "executionContexts"');
    const bindLoc = String(resetRes.headers.location ?? '');
    expect(bindLoc).toMatch(/^\/__superspace_preview_bind\?token=[a-f0-9]{32}&next=%2Fdashboard$/);

    // Replaying Step 1 after consumption fails (409), and normal requests remain blocked until Step 2 finishes
    expect(
      (await sendHttp({ port: serveProxyPort, path: `/__superspace_preview_activate?token=${act.hostToken}&next=%2F`, headers: iframeNavHeaders })).status,
    ).toBe(409);
    expect((await sendHttp({ port: serveProxyPort, headers: baseTailnetHeaders })).status).toBe(409);

    // Step 2: valid single-use bindToken issues per-browser HttpOnly Secure SameSite=Strict capability cookie
    const bindRes = await sendHttp({
      port: serveProxyPort,
      path: bindLoc,
      headers: iframeNavHeaders,
    });
    expect(bindRes.status).toBe(302);
    expect(bindRes.headers.location).toBe('/dashboard');
    const setCookieHeader = Array.isArray(bindRes.headers['set-cookie'])
      ? bindRes.headers['set-cookie'][0]
      : bindRes.headers['set-cookie'];
    expect(setCookieHeader).toMatch(/^__Host-superspace-preview=[a-f0-9]{32}; HttpOnly; Secure; SameSite=Strict; Path=\/$/);
    const boundCookiePair = setCookieHeader!.split(';', 1)[0]!;

    // Replaying Step 2 fails (409)
    expect((await sendHttp({ port: serveProxyPort, path: bindLoc, headers: iframeNavHeaders })).status).toBe(409);

    // Another browser/profile on the SAME owning device (nLaptop) WITHOUT the bound capability cookie is rejected (403)
    expect((await sendHttp({ port: serveProxyPort, headers: baseTailnetHeaders })).status).toBe(403);
    expect(
      (await sendHttp({ port: serveProxyPort, headers: { ...baseTailnetHeaders, cookie: '__Host-superspace-preview=stale000000000000000000000000000' } })).status,
    ).toBe(403);
    // Duplicate cookie-tossing is rejected (403)
    expect(
      (await sendHttp({ port: serveProxyPort, headers: { ...baseTailnetHeaders, cookie: `${boundCookiePair}; __Host-superspace-preview=evil` } })).status,
    ).toBe(403);
    const wsUnboundSameDevice = await sendRawUpgrade({
      port: serveProxyPort,
      headers: {
        Host: 'test-studio.tailnet.ts.net:8443',
        Origin: 'https://test-studio.tailnet.ts.net:8443',
        'Tailscale-User-Login': 'owner@example.com',
        'X-Forwarded-For': '100.64.0.2',
        Upgrade: 'websocket',
        Connection: 'Upgrade',
        'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
        'Sec-WebSocket-Version': '13',
      },
    });
    expect(wsUnboundSameDevice.statusLine).toContain('403');

    const validHeaders = {
      ...baseTailnetHeaders,
      cookie: `${boundCookiePair}; extra=must-never-reach-upstream`,
    };

    // Reload/path-change via Step 1 URL works cleanly for the bound browser, and fails for unbound browsers
    const boundReload = await sendHttp({
      port: serveProxyPort,
      path: `/__superspace_preview_activate?token=${act.hostToken}&next=%2Fsettings`,
      headers: { ...iframeNavHeaders, cookie: boundCookiePair },
    });
    expect(boundReload.status).toBe(302);
    expect(boundReload.headers.location).toBe('/settings');
    expect(boundReload.headers['clear-site-data']).toBeUndefined();

    // Tailnet rejects standalone top-level document tabs and untrusted iframe navigations without Superspace Referer
    expect(
      (
        await sendHttp({
          port: serveProxyPort,
          headers: { ...validHeaders, 'sec-fetch-dest': 'document', 'sec-fetch-mode': 'navigate' },
        })
      ).status,
    ).toBe(403);
    expect(
      (
        await sendHttp({
          port: serveProxyPort,
          headers: { ...validHeaders, 'sec-fetch-site': 'cross-site', 'sec-fetch-mode': 'navigate', 'sec-fetch-dest': 'iframe' },
        })
      ).status,
    ).toBe(403);

    // Bound browser on owner's untagged remote device succeeds, gets tailnet frame-ancestors, and strips ALL cookies upstream
    const ok = await sendHttp({ port: serveProxyPort, headers: validHeaders });
    expect(ok.status).toBe(200);
    expect(ok.headers['content-security-policy']).toBe(
      "default-src 'self'; frame-ancestors https://test-studio.tailnet.ts.net",
    );
    expect(dev.lastHttpHeaders()?.cookie).toBeUndefined();

    // Tailnet cross-site POST CSRF is rejected
    expect(
      (
        await sendHttp({
          port: serveProxyPort,
          path: '/echo',
          method: 'POST',
          headers: { ...validHeaders, origin: 'https://evil.example', 'sec-fetch-site': 'cross-site' },
          body: 'csrf',
        })
      ).status,
    ).toBe(403);

    // Refuses wrong host, wrong login, missing IP, guest, tagged machine, host-self, spoofed XFF
    expect((await sendHttp({ port: serveProxyPort, headers: { ...validHeaders, host: 'test-studio.tailnet.ts.net' } })).status).toBe(403);
    expect((await sendHttp({ port: serveProxyPort, headers: { ...validHeaders, 'tailscale-user-login': 'guest@example.com' } })).status).toBe(403);
    expect((await sendHttp({ port: serveProxyPort, headers: { ...validHeaders, 'x-forwarded-for': '100.64.0.4' } })).status).toBe(403);
    expect((await sendHttp({ port: serveProxyPort, headers: { ...validHeaders, 'x-forwarded-for': '100.64.0.3' } })).status).toBe(403);
    expect((await sendHttp({ port: serveProxyPort, headers: { ...validHeaders, 'x-forwarded-for': '100.64.0.1' } })).status).toBe(403);
    expect((await sendHttp({ port: serveProxyPort, headers: { ...validHeaders, 'x-forwarded-for': '100.64.0.2, 100.64.0.4' } })).status).toBe(403);
    // Tailscale daemon busy returns 503 (not a lasting refusal)
    expect((await sendHttp({ port: serveProxyPort, headers: { ...validHeaders, 'x-forwarded-for': '100.64.0.9' } })).status).toBe(503);

    // Tailnet WS upgrade requires matching Origin + full Tailnet identity gate + bound capability cookie
    const wsBadOrigin = await sendRawUpgrade({
      port: serveProxyPort,
      headers: {
        Host: 'test-studio.tailnet.ts.net:8443',
        Origin: 'https://test-studio.tailnet.ts.net',
        'Tailscale-User-Login': 'owner@example.com',
        'X-Forwarded-For': '100.64.0.2',
        Cookie: boundCookiePair,
        Upgrade: 'websocket',
        Connection: 'Upgrade',
        'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
        'Sec-WebSocket-Version': '13',
      },
    });
    expect(wsBadOrigin.statusLine).toContain('403');

    const wsGuest = await sendRawUpgrade({
      port: serveProxyPort,
      headers: {
        Host: 'test-studio.tailnet.ts.net:8443',
        Origin: 'https://test-studio.tailnet.ts.net:8443',
        'Tailscale-User-Login': 'owner@example.com',
        'X-Forwarded-For': '100.64.0.4',
        Cookie: boundCookiePair,
        Upgrade: 'websocket',
        Connection: 'Upgrade',
        'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
        'Sec-WebSocket-Version': '13',
      },
    });
    expect(wsGuest.statusLine).toContain('403');

    const wsGood = await sendRawUpgrade({
      port: serveProxyPort,
      headers: {
        Host: 'test-studio.tailnet.ts.net:8443',
        Origin: 'https://test-studio.tailnet.ts.net:8443',
        'Tailscale-User-Login': 'owner@example.com',
        'X-Forwarded-For': '100.64.0.2',
        Cookie: boundCookiePair,
        Upgrade: 'websocket',
        Connection: 'Upgrade',
        'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
        'Sec-WebSocket-Version': '13',
      },
      payloadAfterUpgrade: 'tailnet-hmr',
    });
    expect(wsGood.statusLine).toContain('101');
    expect(wsGood.extra).toBe('ECHO:tailnet-hmr');
    // Tailnet 101 handshake strips Set-Cookie completely and never leaks cookie upstream
    expect(wsGood.headersRaw).not.toMatch(/Set-Cookie:/i);
    expect(wsGood.headersRaw).not.toMatch(/Service-Worker-Allowed/i);
    expect(dev.lastWsHeaders()?.cookie).toBeUndefined();
  });

  it('rejects bare-LF header smuggling and oversized single-chunk headers in WebSocket 101 responses', async () => {
    const startRawWsUpstream = async (rawResponse: string) => {
      const srv = createServer();
      const socks = new Set<import('node:net').Socket>();
      srv.on('connection', (s) => {
        socks.add(s);
        s.once('close', () => socks.delete(s));
      });
      srv.on('upgrade', (_req, socket) => {
        socket.end(rawResponse);
      });
      await new Promise<void>((r) => srv.listen(0, '127.0.0.1', r));
      const port = (srv.address() as AddressInfo).port;
      closers.push(
        () =>
          new Promise<void>((r) => {
            for (const s of socks) s.destroy();
            srv.close(() => r());
            srv.closeAllConnections?.();
          }),
      );
      return port;
    };

    const lfSmugglePort = await startRawWsUpstream(
      'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nX-Benign: ok\nSet-Cookie: smuggled=1; Domain=localhost\r\n\r\n',
    );
    const hugePort = await startRawWsUpstream(
      `HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nX-Huge: ${'A'.repeat(20_000)}\r\n\r\n`,
    );

    const proxy = new PreviewProxy({
      superspacePort: 4317,
      localPort: 0,
      serveProxyPort: 0,
      discoverPorts: async () => [
        { port: lfSmugglePort, pid: process.pid, command: 'node', dialHost: '127.0.0.1' },
        { port: hugePort, pid: process.pid + 1, command: 'node', dialHost: '127.0.0.1' },
      ],
    });
    await proxy.start();
    closers.push(() => proxy.close());
    const localPort = proxy.localPort!;

    const act1 = await proxy.activate(lfSmugglePort);
    const host1 = `p${act1.hostToken}.localhost:${localPort}`;
    const res1 = await sendRawUpgrade({
      port: localPort,
      headers: {
        Host: host1,
        Origin: `http://${host1}`,
        Upgrade: 'websocket',
        Connection: 'Upgrade',
        'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
        'Sec-WebSocket-Version': '13',
      },
    });
    expect(res1.statusLine).toContain('502');

    const act2 = await proxy.activate(hugePort);
    const host2 = `p${act2.hostToken}.localhost:${localPort}`;
    const res2 = await sendRawUpgrade({
      port: localPort,
      headers: {
        Host: host2,
        Origin: `http://${host2}`,
        Upgrade: 'websocket',
        Connection: 'Upgrade',
        'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
        'Sec-WebSocket-Version': '13',
      },
    });
    expect(res2.statusLine).toContain('502');
  });
});
