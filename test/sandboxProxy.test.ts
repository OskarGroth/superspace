import assert from 'node:assert/strict';
import { execFile, spawn, type ChildProcess } from 'node:child_process';
import { EventEmitter } from 'node:events';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync, existsSync } from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { PassThrough } from 'node:stream';
import { afterEach, describe, it } from 'vitest';
import { Db } from '../server/db.ts';
import { deriveFlow } from '../server/flow.ts';
import { runHostGoalCheckCommand } from '../server/goals.ts';
import { DriveError } from '../server/driver.ts';
import { mapAnswerToHeldDecision, parseApprovalPayload, SandboxHost } from '../server/sandboxHost.ts';
import {
  buildProxyEnv,
  canonicalizeHost,
  classifyBlockedIp,
  matchesDomainList,
  SandboxProxy,
  type BlockedConnectionEvent,
  type DnsAddress,
  type HeldDomainRequest,
  type PolicyScopeUpdate,
} from '../server/sandboxProxy.ts';
import {
  buildStrictSeatbeltProfile,
  formatSeatbeltTag,
  getHarnessSandboxCapabilityMatrix,
  probeMacOsSeatbelt,
} from '../server/sandboxPolicy.ts';
import {
  buildSeatbeltLogStreamCommand,
  ORPHAN_PROOF_LOG_WRAPPER_SH,
  parseSeatbeltViolationLine,
  SEATBELT_LOG_PREDICATE,
  SeatbeltMonitor,
  SeatbeltViolationDeduplicator,
  type SeatbeltViolation,
} from '../server/seatbeltMonitor.ts';

async function startLocalEchoServer(): Promise<{ server: net.Server; port: number }> {
  const server = net.createServer((sock) => {
    sock.on('error', () => {});
    sock.on('data', (chunk) => {
      const buf = typeof chunk === 'string' ? Buffer.from(chunk) : chunk;
      sock.write(Buffer.concat([Buffer.from('ECHO:'), buf]));
    });
  });
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  const addr = server.address() as net.AddressInfo;
  return { server, port: addr.port };
}

async function startLocalHttpServer(): Promise<{
  server: http.Server;
  port: number;
  receivedHeaders: http.IncomingHttpHeaders[];
}> {
  const receivedHeaders: http.IncomingHttpHeaders[] = [];
  const server = http.createServer((req, res) => {
    receivedHeaders.push({ ...req.headers });
    let body = '';
    req.setEncoding('utf8');
    req.on('data', (c) => {
      body += c;
    });
    req.on('end', () => {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(
        JSON.stringify({
          ok: true,
          method: req.method,
          url: req.url,
          host: req.headers.host,
          hasProxyAuth: 'proxy-authorization' in req.headers,
          body,
        }),
      );
    });
  });
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  const addr = server.address() as net.AddressInfo;
  return { server, port: addr.port, receivedHeaders };
}

function basicAuthHeader(user: string, pass: string): string {
  return `Basic ${Buffer.from(`${user}:${pass}`).toString('base64')}`;
}

interface HttpConnectResult {
  statusLine: string;
  headers: Record<string, string>;
  socket: net.Socket;
  rest: Buffer;
}

function sendHttpConnect(
  proxyPort: number,
  targetAuthority: string,
  authHeader?: string,
  trailingPayload?: Buffer,
): Promise<HttpConnectResult> {
  return new Promise((resolve, reject) => {
    const socket = net.createConnection({ host: '127.0.0.1', port: proxyPort });
    socket.on('error', reject);
    socket.on('connect', () => {
      const lines = [`CONNECT ${targetAuthority} HTTP/1.1`, `Host: ${targetAuthority}`];
      if (authHeader) lines.push(`Proxy-Authorization: ${authHeader}`);
      lines.push('', '');
      const reqBuf = Buffer.from(lines.join('\r\n'));
      socket.write(trailingPayload ? Buffer.concat([reqBuf, trailingPayload]) : reqBuf);
    });

    let buf = Buffer.alloc(0);
    const onData = (chunk: Buffer) => {
      buf = Buffer.concat([buf, chunk]);
      const idx = buf.indexOf('\r\n\r\n');
      if (idx < 0) return;
      socket.off('data', onData);
      socket.off('error', reject);
      const rawHead = buf.subarray(0, idx).toString('utf8');
      const rest = buf.subarray(idx + 4);
      const [statusLine = '', ...headerLines] = rawHead.split('\r\n');
      const headers: Record<string, string> = {};
      for (const h of headerLines) {
        const colon = h.indexOf(':');
        if (colon > 0) {
          headers[h.slice(0, colon).trim().toLowerCase()] = h.slice(colon + 1).trim();
        }
      }
      resolve({ statusLine, headers, socket, rest });
    };
    socket.on('data', onData);
  });
}

function sendPlainHttpViaProxy(
  proxyPort: number,
  targetUrl: string,
  opts: { method?: string; authHeader?: string; body?: string } = {},
): Promise<{ statusCode: number; headers: http.IncomingHttpHeaders; body: string }> {
  return new Promise((resolve, reject) => {
    const req = http.request(
      {
        host: '127.0.0.1',
        port: proxyPort,
        method: opts.method ?? 'GET',
        path: targetUrl,
        headers: {
          ...(opts.authHeader ? { 'Proxy-Authorization': opts.authHeader } : {}),
          ...(opts.body ? { 'Content-Length': Buffer.byteLength(opts.body) } : {}),
        },
      },
      (res) => {
        let body = '';
        res.setEncoding('utf8');
        res.on('data', (c) => {
          body += c;
        });
        res.on('end', () => {
          resolve({ statusCode: res.statusCode ?? 0, headers: res.headers, body });
        });
      },
    );
    req.on('error', reject);
    if (opts.body) req.write(opts.body);
    req.end();
  });
}

async function readExactFromSocket(socket: net.Socket, n: number, initial: Buffer = Buffer.alloc(0)): Promise<{ data: Buffer; rest: Buffer }> {
  let buf = initial;
  if (buf.length >= n) return { data: buf.subarray(0, n), rest: buf.subarray(n) };
  return new Promise((resolve, reject) => {
    const onData = (chunk: Buffer) => {
      buf = Buffer.concat([buf, chunk]);
      if (buf.length >= n) {
        cleanup();
        resolve({ data: buf.subarray(0, n), rest: buf.subarray(n) });
      }
    };
    const onErr = (err: Error) => {
      cleanup();
      reject(err);
    };
    const onEnd = () => {
      cleanup();
      reject(new Error(`EOF before reading ${n} bytes (got ${buf.length})`));
    };
    const cleanup = () => {
      socket.off('data', onData);
      socket.off('error', onErr);
      socket.off('end', onEnd);
      socket.off('close', onEnd);
    };
    socket.on('data', onData);
    socket.on('error', onErr);
    socket.on('end', onEnd);
    socket.on('close', onEnd);
  });
}

async function socks5Connect(
  proxyPort: number,
  opts: {
    username?: string;
    password?: string;
    atyp: 0x01 | 0x03 | 0x04;
    host: string;
    port: number;
    methods?: number[];
  },
): Promise<{ authStatus: number; rep?: number; socket: net.Socket; rest: Buffer }> {
  const socket = net.createConnection({ host: '127.0.0.1', port: proxyPort });
  await new Promise<void>((resolve, reject) => {
    socket.once('connect', resolve);
    socket.once('error', reject);
  });

  const methods = opts.methods ?? [0x02];
  socket.write(Buffer.from([0x05, methods.length, ...methods]));
  const methodResp = await readExactFromSocket(socket, 2);
  if (methodResp.data[1] !== 0x02) {
    return { authStatus: methodResp.data[1]!, socket, rest: methodResp.rest };
  }

  const uBuf = Buffer.from(opts.username ?? '', 'utf8');
  const pBuf = Buffer.from(opts.password ?? '', 'utf8');
  socket.write(Buffer.concat([Buffer.from([0x01, uBuf.length]), uBuf, Buffer.from([pBuf.length]), pBuf]));
  const authResp = await readExactFromSocket(socket, 2, methodResp.rest);
  if (authResp.data[1] !== 0x00) {
    return { authStatus: authResp.data[1]!, socket, rest: authResp.rest };
  }

  let addrBuf: Buffer;
  if (opts.atyp === 0x01) {
    addrBuf = Buffer.from(opts.host.split('.').map((n) => Number(n)));
  } else if (opts.atyp === 0x03) {
    const domain = Buffer.from(opts.host, 'utf8');
    addrBuf = Buffer.concat([Buffer.from([domain.length]), domain]);
  } else {
    // 16-byte IPv6 for ::1 or ::ffff:127.0.0.1
    addrBuf = Buffer.alloc(16);
    if (opts.host === '::1') {
      addrBuf[15] = 1;
    } else if (opts.host === '::ffff:127.0.0.1') {
      addrBuf[10] = 0xff;
      addrBuf[11] = 0xff;
      addrBuf[12] = 127;
      addrBuf[15] = 1;
    }
  }
  const portBuf = Buffer.alloc(2);
  portBuf.writeUInt16BE(opts.port, 0);
  socket.write(Buffer.concat([Buffer.from([0x05, 0x01, 0x00, opts.atyp]), addrBuf, portBuf]));

  const reply = await readExactFromSocket(socket, 10, authResp.rest);
  return { authStatus: 0x00, rep: reply.data[1]!, socket, rest: reply.rest };
}

async function waitFor<T>(fn: () => T | undefined, timeoutMs = 4000): Promise<T> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const v = fn();
    if (v !== undefined) return v;
    await new Promise((r) => setTimeout(r, 20));
  }
  throw new Error('timed out waiting for condition');
}

describe('sandboxProxy pure host canonicalization, policy matching, and SSRF IP classification', () => {
  it('canonicalizes valid hosts and rejects malformed/inet_aton shorthands', () => {
    assert.deepEqual(canonicalizeHost('Example.COM.'), { ok: true, host: 'example.com', isIp: false });
    assert.deepEqual(canonicalizeHost('127.0.0.1'), { ok: true, host: '127.0.0.1', isIp: true, ipFamily: 4 });
    assert.deepEqual(canonicalizeHost('[::1]'), { ok: true, host: '::1', isIp: true, ipFamily: 6 });

    // Non-standard inet_aton IPv4 shorthands MUST be rejected
    for (const bad of [
      '2130706433',
      '0x7f000001',
      '0177.0.0.1',
      '127.1',
      '127.0.1',
      '0x7f.0.0.1',
      'example.com\r\n',
      'example.com\0evil',
      'bad host.com',
      'fe80::1%en0',
      '',
      '..example.com',
    ]) {
      const res = canonicalizeHost(bad);
      assert.equal(res.ok, false, `expected ${JSON.stringify(bad)} to be rejected`);
    }
  });

  it('enforces strict wildcard matching without suffix spoofing', () => {
    assert.equal(matchesDomainList('a.example.com', 443, ['*.example.com']), true);
    assert.equal(matchesDomainList('a.b.example.com', 443, ['*.example.com']), true);
    assert.equal(matchesDomainList('badexample.com', 443, ['*.example.com']), false);
    assert.equal(matchesDomainList('notexample.com', 443, ['*.example.com']), false);
    assert.equal(matchesDomainList('example.com', 443, ['*.example.com']), false);
    assert.equal(matchesDomainList('example.com', 443, ['example.com:443']), true);
    assert.equal(matchesDomainList('example.com', 8443, ['example.com:443']), false);
  });

  it('blocks loopback, RFC1918, link-local, metadata, CGNAT, multicast, broadcast, unspecified, ULA, and IPv4-mapped IPv6', () => {
    for (const blocked of [
      '127.0.0.1',
      '127.255.255.254',
      '10.0.0.1',
      '172.16.0.1',
      '172.31.255.255',
      '192.168.1.1',
      '169.254.169.254',
      '169.254.0.1',
      '100.64.0.1',
      '100.127.255.254',
      '0.0.0.0',
      '224.0.0.1',
      '255.255.255.255',
      '::1',
      '::',
      'fe80::1',
      'fc00::1',
      'fd12:3456::1',
      'ff02::1',
      '::ffff:127.0.0.1',
      '::ffff:169.254.169.254',
      '::ffff:10.0.0.1',
      '::ffff:7f00:1',
    ]) {
      assert.ok(classifyBlockedIp(blocked), `expected ${blocked} to be classified as blocked`);
    }

    for (const allowed of ['93.184.216.34', '1.1.1.1', '8.8.8.8', '172.32.0.1', '100.128.0.1', '2606:2800:220:1:248:1893:25c8:1946']) {
      assert.equal(classifyBlockedIp(allowed), undefined, `expected ${allowed} to be globally routable`);
    }
  });

  it('builds complete proxy env including SSH CONNECT helper', () => {
    const env = buildProxyEnv(
      { host: '127.0.0.1', port: 49999 },
      { sessionId: 'sess-1', cmdId: 'cmd-9', token: 'tok+secret' },
    );
    assert.equal(env.HTTP_PROXY, 'http://sess-1%2Fcmd-9:tok%2Bsecret@127.0.0.1:49999');
    assert.equal(env.HTTPS_PROXY, env.HTTP_PROXY);
    assert.equal(env.http_proxy, env.HTTP_PROXY);
    assert.equal(env.https_proxy, env.HTTP_PROXY);
    assert.equal(env.ALL_PROXY, 'socks5h://sess-1%2Fcmd-9:tok%2Bsecret@127.0.0.1:49999');
    assert.equal(env.all_proxy, env.ALL_PROXY);
    assert.equal(env.NO_PROXY, 'localhost,127.0.0.1,::1');
    assert.equal(env.NODE_USE_ENV_PROXY, '1');
    assert.equal(env.GIT_CONFIG_PARAMETERS, `'http.proxyAuthMethod=basic'`);
    assert.equal(env.JAVA_TOOL_OPTIONS, '-Djava.net.preferIPv4Stack=true');
    assert.ok(env.GIT_SSH_COMMAND?.includes('/bin/sh -c'));
    assert.ok(env.GIT_SSH_COMMAND?.includes('ControlMaster=no'));

    const noSsh = buildProxyEnv({ host: '127.0.0.1', port: 49999 }, { sessionId: 's', token: 't', includeSshHelper: false });
    assert.equal(noSsh.GIT_SSH_COMMAND, undefined);
  });
});

describe('SandboxProxy single-port HTTP CONNECT, plain HTTP, SOCKS5, SSRF, and held-domain lifecycle', () => {
  const cleanups: Array<() => Promise<void>> = [];

  afterEach(async () => {
    while (cleanups.length) {
      const fn = cleanups.pop()!;
      await fn();
    }
  });

  it('tunnels HTTP CONNECT, forwards plain HTTP without leaking Proxy-Authorization, and speaks SOCKS5 AUTH_USERPASS', async () => {
    const echo = await startLocalEchoServer();
    cleanups.push(() => new Promise((r) => echo.server.close(() => r())));

    const httpTarget = await startLocalHttpServer();
    cleanups.push(() => new Promise((r) => httpTarget.server.close(() => r())));

    const lookup = async (host: string): Promise<DnsAddress[]> => {
      if (host === 'allowed.test' || host === 'sub.allowed.test' || host === 'denied.allowed.test') {
        return [{ address: '127.0.0.1', family: 4 }];
      }
      throw new Error(`ENOTFOUND ${host}`);
    };

    const proxy = new SandboxProxy({ lookup });
    const addr = await proxy.start();
    cleanups.push(() => proxy.close());

    proxy.registerSession({
      sessionId: 'sess-1',
      token: 'secret-token',
      allowedDomains: ['allowed.test', '*.allowed.test', '127.0.0.1'],
      deniedDomains: ['denied.allowed.test'],
      allowPrivateAddresses: true,
      holdMode: 'deny',
    });

    // 1. Missing or invalid auth -> 407 Proxy Authentication Required
    const noAuth = await sendHttpConnect(addr.port, `allowed.test:${echo.port}`);
    assert.ok(noAuth.statusLine.startsWith('HTTP/1.1 407'));
    assert.ok(noAuth.headers['proxy-authenticate']?.includes('Basic'));
    noAuth.socket.destroy();

    const badAuth = await sendHttpConnect(addr.port, `allowed.test:${echo.port}`, basicAuthHeader('sess-1', 'wrong'));
    assert.ok(badAuth.statusLine.startsWith('HTTP/1.1 407'));
    badAuth.socket.destroy();

    // 2. Deny ALWAYS wins over allow (even when *.allowed.test matches)
    const denied = await sendHttpConnect(
      addr.port,
      `denied.allowed.test:${echo.port}`,
      basicAuthHeader('sess-1', 'secret-token'),
    );
    assert.ok(denied.statusLine.startsWith('HTTP/1.1 403'));
    assert.equal(denied.headers['x-proxy-error'], 'blocked-by-allowlist');
    denied.socket.destroy();

    // 3. HTTP CONNECT tunnel with valid auth + trailing head payload
    const conn = await sendHttpConnect(
      addr.port,
      `sub.allowed.test:${echo.port}`,
      basicAuthHeader('sess-1/cmd-42', 'secret-token'),
      Buffer.from('hello-tunnel'),
    );
    assert.ok(conn.statusLine.startsWith('HTTP/1.1 200'));
    const echoed = await readExactFromSocket(conn.socket, 'ECHO:hello-tunnel'.length, conn.rest);
    assert.equal(echoed.data.toString('utf8'), 'ECHO:hello-tunnel');
    conn.socket.destroy();

    // 4. Plain HTTP proxy strips Proxy-Authorization before forwarding upstream
    const plainRes = await sendPlainHttpViaProxy(addr.port, `http://allowed.test:${httpTarget.port}/hello?x=1`, {
      method: 'POST',
      authHeader: basicAuthHeader('sess-1', 'secret-token'),
      body: 'payload-123',
    });
    assert.equal(plainRes.statusCode, 200);
    const parsed = JSON.parse(plainRes.body);
    assert.equal(parsed.ok, true);
    assert.equal(parsed.method, 'POST');
    assert.equal(parsed.url, '/hello?x=1');
    assert.equal(parsed.body, 'payload-123');
    assert.equal(parsed.hasProxyAuth, false);

    // 5. SOCKS5: rejects missing username/password method & bad password
    const socksNoAuth = await socks5Connect(addr.port, {
      methods: [0x00],
      atyp: 0x03,
      host: 'allowed.test',
      port: echo.port,
    });
    assert.equal(socksNoAuth.authStatus, 0xff);
    socksNoAuth.socket.destroy();

    const socksBadPass = await socks5Connect(addr.port, {
      username: 'sess-1',
      password: 'bad',
      atyp: 0x03,
      host: 'allowed.test',
      port: echo.port,
    });
    assert.equal(socksBadPass.authStatus, 0x01);
    socksBadPass.socket.destroy();

    // 6. SOCKS5: ATYP_DOMAIN succeeds and tunnels bidirectionally
    const socksOk = await socks5Connect(addr.port, {
      username: 'sess-1/cmd-socks',
      password: 'secret-token',
      atyp: 0x03,
      host: 'allowed.test',
      port: echo.port,
    });
    assert.equal(socksOk.authStatus, 0x00);
    assert.equal(socksOk.rep, 0x00);
    socksOk.socket.write('ping-socks');
    const socksEcho = await readExactFromSocket(socksOk.socket, 'ECHO:ping-socks'.length, socksOk.rest);
    assert.equal(socksEcho.data.toString('utf8'), 'ECHO:ping-socks');
    socksOk.socket.destroy();

    // 7. SOCKS5: ATYP_IPV4 succeeds when allowed
    const socksV4 = await socks5Connect(addr.port, {
      username: 'sess-1',
      password: 'secret-token',
      atyp: 0x01,
      host: '127.0.0.1',
      port: echo.port,
    });
    assert.equal(socksV4.rep, 0x00);
    socksV4.socket.destroy();
  });

  it('blocks SSRF targets (loopback, metadata, private, IPv4-mapped IPv6, integer IP, DNS rebinding) by default', async () => {
    const dnsMap: Record<string, DnsAddress[]> = {
      'rebind-loopback.test': [{ address: '127.0.0.1', family: 4 }],
      'rebind-mixed.test': [
        { address: '93.184.216.34', family: 4 },
        { address: '169.254.169.254', family: 4 },
      ],
      'rebind-v6mapped.test': [{ address: '::ffff:127.0.0.1', family: 6 }],
    };

    const proxy = new SandboxProxy({
      lookup: async (host) => dnsMap[host] ?? [],
    });
    const addr = await proxy.start();
    cleanups.push(() => proxy.close());

    // Even if these hosts are explicitly in allowedDomains, SSRF guard MUST reject them when allowPrivateAddresses=false!
    proxy.registerSession({
      sessionId: 'ssrf-sess',
      token: 'tok',
      allowedDomains: [
        '127.0.0.1',
        '169.254.169.254',
        '10.0.0.1',
        '::1',
        '::ffff:127.0.0.1',
        'rebind-loopback.test',
        'rebind-mixed.test',
        'rebind-v6mapped.test',
      ],
      holdMode: 'deny',
    });

    const auth = basicAuthHeader('ssrf-sess', 'tok');
    for (const target of [
      '127.0.0.1:80',
      '169.254.169.254:80',
      '10.0.0.1:443',
      '[::1]:80',
      '[::ffff:127.0.0.1]:80',
      '2130706433:80',
      'rebind-loopback.test:443',
      'rebind-mixed.test:443',
      'rebind-v6mapped.test:443',
    ]) {
      const res = await sendHttpConnect(addr.port, target, auth);
      assert.ok(res.statusLine.startsWith('HTTP/1.1 403'), `expected 403 for ${target}, got ${res.statusLine}`);
      assert.equal(res.headers['x-proxy-error'], 'address-not-allowed', `expected address-not-allowed for ${target}`);
      res.socket.destroy();
    }

    // SOCKS5 SSRF check with IPv6 ::ffff:127.0.0.1 and ::1
    for (const v6 of ['::1', '::ffff:127.0.0.1']) {
      const res = await socks5Connect(addr.port, {
        username: 'ssrf-sess',
        password: 'tok',
        atyp: 0x04,
        host: v6,
        port: 80,
      });
      assert.equal(res.rep, 0x02, `expected SOCKS5 ruleset refusal (0x02) for ${v6}`);
      res.socket.destroy();
    }
  });

  it('holds unlisted domains, coalesces concurrent dials, supports all decision scopes, cap, timeout, and unregister abort', async () => {
    const echo = await startLocalEchoServer();
    cleanups.push(() => new Promise((r) => echo.server.close(() => r())));

    const heldRequests: HeldDomainRequest[] = [];
    const policyUpdates: PolicyScopeUpdate[] = [];
    const proxy = new SandboxProxy({
      lookup: async () => [{ address: '127.0.0.1', family: 4 }],
      onHeldRequest: (req) => heldRequests.push(req),
      onPolicyUpdate: (upd) => policyUpdates.push(upd),
    });
    const addr = await proxy.start();
    cleanups.push(() => proxy.close());

    proxy.registerSession({
      sessionId: 'hold-sess',
      token: 'tok',
      projectKey: 'proj-alpha',
      allowedDomains: [],
      holdMode: 'hold',
      allowPrivateAddresses: true,
      maxHeldRequests: 2,
      holdTimeoutMs: 5_000,
    });

    const auth = basicAuthHeader('hold-sess/cmd-1', 'tok');

    // 1. Coalesce two concurrent dials to the exact same host:port onto ONE HeldDomainRequest + allow_once
    const dialA = sendHttpConnect(addr.port, `once.test:${echo.port}`, auth);
    const dialB = sendHttpConnect(addr.port, `once.test:${echo.port}`, auth);
    const heldOnce = await waitFor(() => heldRequests.find((r) => r.host === 'once.test'));
    // Give dialB a brief tick to attach to the existing held entry
    await new Promise((r) => setTimeout(r, 40));
    assert.equal(heldRequests.filter((r) => r.host === 'once.test').length, 1);
    assert.equal(heldOnce.cmdId, 'cmd-1');

    assert.equal(proxy.resolveHeldRequest(heldOnce.id, 'allow_once'), true);
    const [resA, resB] = await Promise.all([dialA, dialB]);
    assert.ok(resA.statusLine.startsWith('HTTP/1.1 200'));
    assert.ok(resB.statusLine.startsWith('HTTP/1.1 200'));
    resA.socket.destroy();
    resB.socket.destroy();

    // Subsequent dial to once.test MUST hold again (allow_once did not persist)
    const dialAgain = sendHttpConnect(addr.port, `once.test:${echo.port}`, auth);
    const heldAgain = await waitFor(() => heldRequests.filter((r) => r.host === 'once.test')[1]);
    proxy.resolveHeldRequest(heldAgain.id, 'deny');
    const deniedAgain = await dialAgain;
    assert.ok(deniedAgain.statusLine.startsWith('HTTP/1.1 403'));
    assert.equal(deniedAgain.headers['x-proxy-error'], 'blocked-by-allowlist');
    deniedAgain.socket.destroy();

    // 2. allow_session persists for the session
    const dialSess = sendHttpConnect(addr.port, `sess.test:${echo.port}`, auth);
    const heldSess = await waitFor(() => heldRequests.find((r) => r.host === 'sess.test'));
    proxy.resolveHeldRequest(heldSess.id, 'allow_session');
    const okSess1 = await dialSess;
    assert.ok(okSess1.statusLine.startsWith('HTTP/1.1 200'));
    okSess1.socket.destroy();

    const okSess2 = await sendHttpConnect(addr.port, `sess.test:${echo.port}`, auth);
    assert.ok(okSess2.statusLine.startsWith('HTTP/1.1 200'));
    okSess2.socket.destroy();
    assert.equal(heldRequests.filter((r) => r.host === 'sess.test').length, 1);

    // 3. allow_project persists for another session in the same project
    const dialProj = sendHttpConnect(addr.port, `proj.test:${echo.port}`, auth);
    const heldProj = await waitFor(() => heldRequests.find((r) => r.host === 'proj.test'));
    proxy.resolveHeldRequest(heldProj.id, 'allow_project');
    (await dialProj).socket.destroy();

    proxy.registerSession({
      sessionId: 'hold-sess-2',
      token: 'tok2',
      projectKey: 'proj-alpha',
      allowedDomains: [],
      holdMode: 'deny',
      allowPrivateAddresses: true,
    });
    const okProj = await sendHttpConnect(addr.port, `proj.test:${echo.port}`, basicAuthHeader('hold-sess-2', 'tok2'));
    assert.ok(okProj.statusLine.startsWith('HTTP/1.1 200'));
    okProj.socket.destroy();

    // 3b. allow_global persists across unrelated sessions & projects
    const dialGlobal = sendHttpConnect(addr.port, `global.test:${echo.port}`, auth);
    const heldGlobal = await waitFor(() => heldRequests.find((r) => r.host === 'global.test'));
    proxy.resolveHeldRequest(heldGlobal.id, 'allow_global');
    (await dialGlobal).socket.destroy();

    proxy.registerSession({
      sessionId: 'hold-sess-other-proj',
      token: 'tok3',
      projectKey: 'proj-beta',
      allowedDomains: [],
      holdMode: 'deny',
      allowPrivateAddresses: true,
    });
    const okGlobal = await sendHttpConnect(addr.port, `global.test:${echo.port}`, basicAuthHeader('hold-sess-other-proj', 'tok3'));
    assert.ok(okGlobal.statusLine.startsWith('HTTP/1.1 200'));
    okGlobal.socket.destroy();

    // 3c. SOCKS5 held-domain approval: allow_once succeeds, deny returns 0x02 ruleset refusal
    const socksHeldPromise = socks5Connect(addr.port, {
      username: 'hold-sess/cmd-s5',
      password: 'tok',
      atyp: 0x03,
      host: 'socks-held.test',
      port: echo.port,
    });
    const heldSocks = await waitFor(() => heldRequests.find((r) => r.host === 'socks-held.test'));
    assert.equal(heldSocks.protocol, 'socks5');
    assert.equal(heldSocks.cmdId, 'cmd-s5');
    proxy.resolveHeldRequest(heldSocks.id, 'allow_once');
    const socksHeldRes = await socksHeldPromise;
    assert.equal(socksHeldRes.rep, 0x00);
    socksHeldRes.socket.destroy();

    const socksDenyPromise = socks5Connect(addr.port, {
      username: 'hold-sess/cmd-s5',
      password: 'tok',
      atyp: 0x03,
      host: 'socks-deny.test',
      port: echo.port,
    });
    const heldSocksDeny = await waitFor(() => heldRequests.find((r) => r.host === 'socks-deny.test'));
    proxy.resolveHeldRequest(heldSocksDeny.id, 'deny');
    const socksDenyRes = await socksDenyPromise;
    assert.equal(socksDenyRes.rep, 0x02);
    socksDenyRes.socket.destroy();

    // 4. deny_always blocks immediately on next dial without holding
    const dialDenyAlways = sendHttpConnect(addr.port, `never.test:${echo.port}`, auth);
    const heldNever = await waitFor(() => heldRequests.find((r) => r.host === 'never.test'));
    proxy.resolveHeldRequest(heldNever.id, 'deny_always');
    (await dialDenyAlways).socket.destroy();

    const immediateDeny = await sendHttpConnect(addr.port, `never.test:${echo.port}`, auth);
    assert.ok(immediateDeny.statusLine.startsWith('HTTP/1.1 403'));
    assert.equal(heldRequests.filter((r) => r.host === 'never.test').length, 1);
    immediateDeny.socket.destroy();

    // 5. Concurrency cap (maxHeldRequests = 2): 3rd distinct host immediately rejected with 403
    const cap1 = sendHttpConnect(addr.port, `cap1.test:${echo.port}`, auth);
    const cap2 = sendHttpConnect(addr.port, `cap2.test:${echo.port}`, auth);
    await waitFor(() => (proxy.listHeldRequests('hold-sess').length === 2 ? true : undefined));

    const cap3 = await sendHttpConnect(addr.port, `cap3.test:${echo.port}`, auth);
    assert.ok(cap3.statusLine.startsWith('HTTP/1.1 403'));
    assert.equal(cap3.headers['x-proxy-error'], 'blocked-by-allowlist');
    cap3.socket.destroy();

    // 6. unregisterSession immediately aborts all pending held connections!
    proxy.unregisterSession('hold-sess', { closeActiveConnections: false });
    const [aborted1, aborted2] = await Promise.all([cap1, cap2]);
    assert.ok(aborted1.statusLine.startsWith('HTTP/1.1 403'));
    assert.ok(aborted2.statusLine.startsWith('HTTP/1.1 403'));
    aborted1.socket.destroy();
    aborted2.socket.destroy();
    assert.equal(proxy.listHeldRequests('hold-sess').length, 0);

    // 7. Hold timeout cleanly fails with 403
    proxy.registerSession({
      sessionId: 'timeout-sess',
      token: 'tok-t',
      allowedDomains: [],
      holdMode: 'hold',
      allowPrivateAddresses: true,
      holdTimeoutMs: 120,
    });
    const timedOut = await sendHttpConnect(addr.port, `slow.test:${echo.port}`, basicAuthHeader('timeout-sess', 'tok-t'));
    assert.ok(timedOut.statusLine.startsWith('HTTP/1.1 403'));
    assert.equal(timedOut.headers['x-proxy-error'], 'blocked-by-allowlist');
    timedOut.socket.destroy();

    assert.ok(policyUpdates.some((u) => u.scope === 'session' && u.action === 'allow' && u.host === 'sess.test'));
    assert.ok(policyUpdates.some((u) => u.scope === 'project' && u.action === 'allow' && u.host === 'proj.test'));
    assert.ok(policyUpdates.some((u) => u.scope === 'global' && u.action === 'allow' && u.host === 'global.test'));
    assert.ok(policyUpdates.some((u) => u.scope === 'session' && u.action === 'deny' && u.host === 'never.test'));
  });

  it('tunnels SSH ProxyCommand helper when allowed and fails closed when denied', async () => {
    const echo = await startLocalEchoServer();
    cleanups.push(() => new Promise((r) => echo.server.close(() => r())));

    const proxy = new SandboxProxy({
      lookup: async () => [{ address: '127.0.0.1', family: 4 }],
    });
    const addr = await proxy.start();
    cleanups.push(() => proxy.close());

    proxy.registerSession({
      sessionId: 'ssh-sess',
      token: 'ssh-tok',
      allowedDomains: ['git.allowed.test'],
      holdMode: 'deny',
      allowPrivateAddresses: true,
    });

    const proxyEnv = buildProxyEnv(addr, { sessionId: 'ssh-sess', token: 'ssh-tok' });
    const match = proxyEnv.GIT_SSH_COMMAND?.match(/ProxyCommand='(.*)'$/);
    assert.ok(match, 'expected ProxyCommand in GIT_SSH_COMMAND');
    const unescaped = match[1]!.replace(/'\\''/g, `'`);

    // Denied host fails closed with non-zero exit code
    const deniedCmd = unescaped.replace('%h', 'git.denied.test').replace('%p', String(echo.port));
    const deniedCode = await new Promise<number>((resolve) => {
      const child = spawn('/bin/sh', ['-c', deniedCmd], {
        env: { ...process.env, ...proxyEnv },
        stdio: ['pipe', 'pipe', 'pipe'],
      });
      child.once('exit', (code) => resolve(code ?? 1));
    });
    assert.notEqual(deniedCode, 0);

    // Allowed host tunnels stdio through HTTP CONNECT cleanly
    const allowedCmd = unescaped.replace('%h', 'git.allowed.test').replace('%p', String(echo.port));
    const tunneled = await new Promise<string>((resolve, reject) => {
      const child = spawn('/bin/sh', ['-c', allowedCmd], {
        env: { ...process.env, ...proxyEnv },
        stdio: ['pipe', 'pipe', 'pipe'],
      });
      let out = '';
      child.stdout.setEncoding('utf8');
      child.stdout.on('data', (chunk) => {
        out += chunk;
        if (out.includes('ECHO:SSH-2.0-test')) {
          child.kill('SIGTERM');
          resolve(out);
        }
      });
      child.on('error', reject);
      child.stdin.write('SSH-2.0-test');
    });
    assert.equal(tunneled, 'ECHO:SSH-2.0-test');

    // IPv6 host literal (2001:db8::1, port 22) is bracketed as CONNECT [2001:db8::1]:22
    const blockedEvents: BlockedConnectionEvent[] = [];
    const ipv6Proxy = new SandboxProxy({
      onBlocked: (ev) => blockedEvents.push(ev),
    });
    const ipv6Addr = await ipv6Proxy.start();
    cleanups.push(() => ipv6Proxy.close());
    ipv6Proxy.registerSession({
      sessionId: 'ssh-v6',
      token: 'tok-v6',
      allowedDomains: [],
      holdMode: 'deny',
    });
    const v6Env = buildProxyEnv(ipv6Addr, { sessionId: 'ssh-v6', token: 'tok-v6' });
    const v6Match = v6Env.GIT_SSH_COMMAND?.match(/ProxyCommand='(.*)'$/);
    assert.ok(v6Match);
    const v6Cmd = v6Match[1]!.replace(/'\\''/g, `'`).replace('%h', '2001:db8::1').replace('%p', '22');
    const v6Code = await new Promise<number>((resolve) => {
      const child = spawn('/bin/sh', ['-c', v6Cmd], {
        env: { ...process.env, ...v6Env },
        stdio: ['pipe', 'pipe', 'pipe'],
      });
      child.once('exit', (code) => resolve(code ?? 1));
    });
    assert.notEqual(v6Code, 0);
    const v6Blocked = blockedEvents.find((e) => e.sessionId === 'ssh-v6');
    assert.ok(v6Blocked, 'expected proxy to parse bracketed IPv6 CONNECT authority cleanly');
    assert.equal(v6Blocked.host, '2001:db8::1');
    assert.equal(v6Blocked.port, 22);
    assert.equal(v6Blocked.code, 'blocked-by-allowlist');
  });

  it('resolves immediately when onHeldRequest calls resolveHeldRequest synchronously (allow_once and deny)', async () => {
    const echo = await startLocalEchoServer();
    cleanups.push(() => new Promise((r) => echo.server.close(() => r())));

    let nextDecision: 'allow_once' | 'deny' = 'deny';
    let proxy!: SandboxProxy;
    proxy = new SandboxProxy({
      lookup: async () => [{ address: '127.0.0.1', family: 4 }],
      onHeldRequest: (req) => {
        // Synchronous decision right inside the callback MUST NOT stall!
        proxy.resolveHeldRequest(req.id, nextDecision);
      },
    });
    const addr = await proxy.start();
    cleanups.push(() => proxy.close());

    proxy.registerSession({
      sessionId: 'sync-hold',
      token: 'tok',
      allowedDomains: [],
      holdMode: 'hold',
      allowPrivateAddresses: true,
      holdTimeoutMs: 10_000,
    });

    const auth = basicAuthHeader('sync-hold', 'tok');

    nextDecision = 'deny';
    const denyStart = Date.now();
    const denied = await sendHttpConnect(addr.port, `sync-deny.test:${echo.port}`, auth);
    assert.ok(Date.now() - denyStart < 1_000, 'synchronous deny should resolve immediately without stalling');
    assert.ok(denied.statusLine.startsWith('HTTP/1.1 403'));
    assert.equal(denied.headers['x-proxy-error'], 'blocked-by-allowlist');
    denied.socket.destroy();

    nextDecision = 'allow_once';
    const allowStart = Date.now();
    const allowed = await sendHttpConnect(addr.port, `sync-allow.test:${echo.port}`, auth, Buffer.from('fast'));
    assert.ok(Date.now() - allowStart < 1_000, 'synchronous allow_once should resolve immediately without stalling');
    assert.ok(allowed.statusLine.startsWith('HTTP/1.1 200'));
    const echoed = await readExactFromSocket(allowed.socket, 'ECHO:fast'.length, allowed.rest);
    assert.equal(echoed.data.toString('utf8'), 'ECHO:fast');
    allowed.socket.destroy();
  });

  it('destroys downstream client promptly when upstream HTTP response is truncated mid-body', async () => {
    const truncServer = net.createServer((sock) => {
      sock.once('data', () => {
        sock.write('HTTP/1.1 200 OK\r\nContent-Length: 12\r\nConnection: close\r\n\r\nhello');
        setTimeout(() => sock.destroy(), 20);
      });
    });
    await new Promise<void>((resolve) => truncServer.listen(0, '127.0.0.1', resolve));
    const truncPort = (truncServer.address() as net.AddressInfo).port;
    cleanups.push(() => new Promise((r) => truncServer.close(() => r())));

    const proxy = new SandboxProxy({
      lookup: async () => [{ address: '127.0.0.1', family: 4 }],
    });
    const addr = await proxy.start();
    cleanups.push(() => proxy.close());

    proxy.registerSession({
      sessionId: 'trunc-sess',
      token: 'tok',
      allowedDomains: ['trunc.test'],
      allowPrivateAddresses: true,
      holdMode: 'deny',
    });

    const outcome = await new Promise<{ abortedOrErrored: boolean; received: string; elapsedMs: number }>((resolve) => {
      const started = Date.now();
      let received = '';
      let settled = false;
      const done = (abortedOrErrored: boolean) => {
        if (settled) return;
        settled = true;
        resolve({ abortedOrErrored, received, elapsedMs: Date.now() - started });
      };

      const req = http.request(
        {
          host: '127.0.0.1',
          port: addr.port,
          method: 'GET',
          path: `http://trunc.test:${truncPort}/partial`,
          headers: { 'Proxy-Authorization': basicAuthHeader('trunc-sess', 'tok') },
        },
        (res) => {
          res.setEncoding('utf8');
          res.on('data', (c) => {
            received += c;
          });
          res.on('aborted', () => done(true));
          res.on('error', () => done(true));
          res.on('close', () => done(!res.complete));
          res.on('end', () => done(false));
        },
      );
      req.on('error', () => done(true));
      req.end();
    });

    assert.equal(outcome.abortedOrErrored, true, 'truncated upstream response must abort/error downstream rather than hanging or completing cleanly');
    assert.equal(outcome.received, 'hello');
    assert.ok(outcome.elapsedMs < 2_000);
  });

  it('keeps close listener count bounded across 15 sequential HTTP keep-alive requests on one socket', async () => {
    const httpTarget = await startLocalHttpServer();
    cleanups.push(() => new Promise((r) => httpTarget.server.close(() => r())));

    const proxy = new SandboxProxy({
      lookup: async () => [{ address: '127.0.0.1', family: 4 }],
    });
    const addr = await proxy.start();
    cleanups.push(() => proxy.close());

    proxy.registerSession({
      sessionId: 'ka-sess',
      token: 'tok',
      allowedDomains: ['keepalive.test'],
      allowPrivateAddresses: true,
      holdMode: 'deny',
    });

    const agent = new http.Agent({ keepAlive: true, maxSockets: 1 });
    cleanups.push(async () => agent.destroy());

    const auth = basicAuthHeader('ka-sess', 'tok');
    const serverSockets = (proxy as unknown as { allSockets: Set<net.Socket> }).allSockets;
    let baselineListeners = -1;
    let maxListenersSeen = 0;

    for (let i = 0; i < 15; i++) {
      const body = await new Promise<string>((resolve, reject) => {
        const req = http.request(
          {
            agent,
            host: '127.0.0.1',
            port: addr.port,
            method: 'GET',
            path: `http://keepalive.test:${httpTarget.port}/req-${i}`,
            headers: {
              'Proxy-Authorization': auth,
              Connection: 'keep-alive',
            },
          },
          (res) => {
            let data = '';
            res.setEncoding('utf8');
            res.on('data', (c) => {
              data += c;
            });
            res.on('end', () => resolve(data));
          },
        );
        req.on('error', reject);
        req.end();
      });
      assert.equal(JSON.parse(body).url, `/req-${i}`);

      const tracked = [...serverSockets];
      assert.equal(tracked.length, 1, 'all 15 requests should reuse the single keep-alive client socket');
      const count = tracked[0]!.listenerCount('close');
      if (baselineListeners < 0) baselineListeners = count;
      if (count > maxListenersSeen) maxListenersSeen = count;
    }

    assert.ok(baselineListeners >= 0);
    assert.equal(maxListenersSeen, baselineListeners, 'close listener count must not grow across sequential keep-alive requests');
    assert.ok(maxListenersSeen <= 4, `expected bounded close listeners (got ${maxListenersSeen})`);
  });

  it('retains session socket tracking across pipelined requests so unregisterSession aborts an in-flight second request', async () => {
    let secondRes: http.ServerResponse | undefined;
    let resolveSecondArrived!: () => void;
    const secondArrived = new Promise<void>((resolve) => {
      resolveSecondArrived = resolve;
    });

    const targetServer = http.createServer((req, res) => {
      if (req.url === '/first') {
        res.writeHead(200, { 'Content-Length': '5', Connection: 'keep-alive' });
        res.end('FIRST');
      } else {
        secondRes = res;
        res.writeHead(200, { 'Content-Length': '12', Connection: 'keep-alive' });
        res.write('PART1');
        resolveSecondArrived();
      }
    });
    await new Promise<void>((resolve) => targetServer.listen(0, '127.0.0.1', resolve));
    const targetPort = (targetServer.address() as net.AddressInfo).port;
    cleanups.push(async () => {
      secondRes?.destroy();
      await new Promise<void>((r) => targetServer.close(() => r()));
    });

    const proxy = new SandboxProxy({
      lookup: async () => [{ address: '127.0.0.1', family: 4 }],
    });
    const addr = await proxy.start();
    cleanups.push(() => proxy.close());

    proxy.registerSession({
      sessionId: 'pipe-sess',
      token: 'pipe-tok',
      allowedDomains: ['pipe.test'],
      allowPrivateAddresses: true,
      holdMode: 'deny',
    });

    const auth = basicAuthHeader('pipe-sess', 'pipe-tok');
    const rawClient = net.createConnection({ host: '127.0.0.1', port: addr.port });
    cleanups.push(async () => {
      rawClient.destroy();
    });
    await new Promise<void>((resolve, reject) => {
      rawClient.once('connect', resolve);
      rawClient.once('error', reject);
    });

    let received = '';
    rawClient.setEncoding('utf8');
    rawClient.on('data', (chunk) => {
      received += chunk;
    });

    const closedPromise = new Promise<boolean>((resolve) => {
      rawClient.once('close', () => resolve(true));
    });

    // Send 2 pipelined HTTP/1.1 requests on the SAME TCP socket before reading the first response.
    rawClient.write(
      `GET http://pipe.test:${targetPort}/first HTTP/1.1\r\n` +
        `Host: pipe.test:${targetPort}\r\n` +
        `Proxy-Authorization: ${auth}\r\n` +
        `Connection: keep-alive\r\n\r\n` +
        `GET http://pipe.test:${targetPort}/second HTTP/1.1\r\n` +
        `Host: pipe.test:${targetPort}\r\n` +
        `Proxy-Authorization: ${auth}\r\n` +
        `Connection: keep-alive\r\n\r\n`,
    );

    // Wait for first response to complete AND second request to be mid-stream.
    await secondArrived;
    await waitFor(() => (received.includes('FIRST') && received.includes('PART1') ? true : undefined));

    // Unregistering the session MUST immediately tear down the pipelined socket while the 2nd request is in flight!
    assert.equal(proxy.unregisterSession('pipe-sess'), true);
    const closed = await Promise.race([
      closedPromise,
      new Promise<boolean>((resolve) => setTimeout(() => resolve(false), 1_500)),
    ]);
    assert.equal(closed, true, 'pipelined socket must be destroyed when unregisterSession runs mid-second-request');
    assert.equal(received.includes('SECOND_TAIL'), false);
  });
});

describe('sandboxPolicy pure profile generation & truthful cross-harness capability matrix', () => {
  it('generates strict deny-default SBPL with lossless UUID/hyphen tags, trustd, move-blocking, and loopback proxy lock', () => {
    const tag = formatSeatbeltTag('sess-1/2', 'cmd:9!');
    assert.equal(tag, 'SUPERSPACE_SBX_sess-12_cmd9_SUPERSPACE_SBX');

    // Lossless UUID round-trip and zero collision between `sess-1` and `sess1`
    const uuid = 'a1b2c3d4-e5f6-4789-abcd-0123456789ef';
    const uuidTag = formatSeatbeltTag(uuid, 'cmd-01');
    assert.equal(uuidTag, `SUPERSPACE_SBX_${uuid}_cmd-01_SUPERSPACE_SBX`);
    const parsedUuid = parseSeatbeltViolationLine(
      JSON.stringify({ eventMessage: `Sandbox: sh(7) deny(1) file-write-create /tmp/x ${uuidTag}` }),
    );
    assert.ok(parsedUuid);
    assert.equal(parsedUuid.sessionId, uuid);
    assert.equal(parsedUuid.cmdId, 'cmd-01');

    const tagHyphen = formatSeatbeltTag('sess-1', 'c-1');
    const tagPlain = formatSeatbeltTag('sess1', 'c1');
    assert.notEqual(tagHyphen, tagPlain);
    assert.equal(
      parseSeatbeltViolationLine(JSON.stringify({ eventMessage: `Sandbox: sh(1) deny(1) file-write-data /x ${tagHyphen}` }))?.sessionId,
      'sess-1',
    );
    assert.equal(
      parseSeatbeltViolationLine(JSON.stringify({ eventMessage: `Sandbox: sh(1) deny(1) file-write-data /x ${tagPlain}` }))?.sessionId,
      'sess1',
    );

    const profile = buildStrictSeatbeltProfile({
      sessionId: 'sess-1',
      cmdId: 'cmd-1',
      allowedWriteRoots: ['/tmp/ws'],
      deniedReadWriteRoots: ['/tmp/superspace-state'],
      proxyPort: 41234,
      homeDir: '/Users/demo',
    });

    assert.ok(profile.includes('(version 1)'));
    assert.ok(profile.includes(`(deny default (with message "${formatSeatbeltTag('sess-1', 'cmd-1')}"))`));
    assert.ok(profile.includes('(global-name "com.apple.trustd.agent")'));
    assert.ok(profile.includes('(allow network-outbound (remote ip "localhost:41234"))'));
    assert.ok(profile.includes('(deny file-write-unlink (subpath "/tmp/ws/.git/hooks")'));
    assert.ok(profile.includes('(deny file-write-create (subpath "/tmp/ws/.git/config")'));
    assert.ok(profile.includes('(deny file-write-data (subpath "/Users/demo/.ssh")'));
    assert.ok(profile.includes('(deny file-read* file-write* (subpath "/tmp/superspace-state")'));
    assert.ok(profile.includes('(deny file-write-unlink (literal "/tmp/ws/.git")'));
  });

  it('publishes truthful cross-harness capability matrix covering claude, codex, acp, and goal_check', () => {
    const matrix = getHarnessSandboxCapabilityMatrix();
    const ids = matrix.map((m) => m.harness).sort();
    assert.deepEqual(ids, ['acp', 'claude', 'codex', 'goal_check']);

    const goalCheck = matrix.find((m) => m.harness === 'goal_check')!;
    // Before probing, never overclaim strict Seatbelt enforcement (including on Linux CI!).
    assert.equal(goalCheck.currentlyEnforcedStrictSeatbelt, false);
    assert.equal(goalCheck.currentlyWiredToEgressProxy, true);
    assert.equal(goalCheck.filesystemConfinement, 'strict_seatbelt_ready');
    assert.equal(goalCheck.networkEgressConfinement, 'proxy_enforced_ready');
    assert.equal(goalCheck.nestedSeatbeltRisk, 'none');
    assert.deepEqual(goalCheck.providerApiExclusions, []);
    assert.ok(goalCheck.approvalSummary.includes('sandbox:<id>'));

    const probedOk = getHarnessSandboxCapabilityMatrix({
      macOsSeatbeltProbe: { supported: true, nestedConflict: false, exitCode: 0 },
    }).find((m) => m.harness === 'goal_check')!;
    assert.equal(probedOk.currentlyEnforcedStrictSeatbelt, true);

    const probed71 = getHarnessSandboxCapabilityMatrix({
      macOsSeatbeltProbe: { supported: false, nestedConflict: true, exitCode: 71, error: 'nested sandbox' },
    }).find((m) => m.harness === 'goal_check')!;
    assert.equal(probed71.currentlyEnforcedStrictSeatbelt, false);
    assert.ok(probed71.filesystemSummary.includes('71'));

    for (const harness of ['acp', 'claude', 'codex'] as const) {
      const entry = matrix.find((m) => m.harness === harness)!;
      assert.equal(entry.currentlyEnforcedStrictSeatbelt, false);
      assert.equal(entry.currentlyWiredToEgressProxy, false);
    }

    const codex = matrix.find((m) => m.harness === 'codex')!;
    assert.equal(codex.filesystemConfinement, 'cli_native_seatbelt');
    assert.equal(codex.nestedSeatbeltRisk, 'high_exit_71');
    assert.ok(codex.nestedSeatbeltNote.includes('71'));

    const claude = matrix.find((m) => m.harness === 'claude')!;
    assert.equal(claude.nestedSeatbeltRisk, 'high_exit_71');
    assert.ok(claude.providerApiExclusions.includes('api.anthropic.com'));
    assert.ok(claude.approvalSummary.includes('auto-resolve'));

    const acp = matrix.find((m) => m.harness === 'acp')!;
    assert.ok(acp.approvalSummary.includes('auto-resolve'));
    assert.ok(acp.approvalSummary.includes('guarded-path requests are automatically denied'));
  });
});

describe.runIf(process.platform === 'darwin')('Real macOS sandbox-exec kernel enforcement + SandboxProxy integration', () => {
  const cleanups: Array<() => Promise<void>> = [];

  afterEach(async () => {
    while (cleanups.length) {
      const fn = cleanups.pop()!;
      await fn();
    }
  });

  it('kernel-blocks direct unproxied egress, holds & unblocks proxied unlisted domain, and blocks .git/hooks writes', async (ctx) => {
    const probe = await probeMacOsSeatbelt();
    if (!probe.supported) {
      if (probe.nestedConflict) {
        ctx.skip();
      }
      assert.fail(
        `macOS sandbox-exec probe failed unexpectedly (exitCode=${String(probe.exitCode)}): ${probe.error ?? 'unknown error'}`,
      );
    }

    const wsDir = mkdtempSync(join(tmpdir(), 'superspace-sbx-test-'));
    cleanups.push(async () => rmSync(wsDir, { recursive: true, force: true }));
    mkdirSync(join(wsDir, '.git', 'hooks'), { recursive: true });
    writeFileSync(join(wsDir, '.git', 'config'), '[core]\n\trepositoryformatversion = 0\n');

    const httpTarget = await startLocalHttpServer();
    cleanups.push(() => new Promise((r) => httpTarget.server.close(() => r())));

    const heldReqs: HeldDomainRequest[] = [];
    const proxy = new SandboxProxy({
      lookup: async (host) => (host === 'held-live.test' ? [{ address: '127.0.0.1', family: 4 }] : []),
      onHeldRequest: (r) => heldReqs.push(r),
    });
    const proxyAddr = await proxy.start();
    cleanups.push(() => proxy.close());

    proxy.registerSession({
      sessionId: 'mac-sbx',
      token: 'mac-tok',
      allowedDomains: [],
      holdMode: 'hold',
      allowPrivateAddresses: true,
      holdTimeoutMs: 10_000,
    });

    const profile = buildStrictSeatbeltProfile({
      sessionId: 'mac-sbx',
      cmdId: 'test1',
      allowedWriteRoots: [wsDir],
      proxyPort: proxyAddr.port,
    });

    const env = {
      ...process.env,
      ...buildProxyEnv(proxyAddr, { sessionId: 'mac-sbx', cmdId: 'test1', token: 'mac-tok' }),
    };

    const runInSandbox = (script: string): Promise<{ code: number; stdout: string; stderr: string }> =>
      new Promise((resolve) => {
        execFile(
          '/usr/bin/sandbox-exec',
          ['-p', profile, process.execPath, '-e', script],
          { cwd: wsDir, env, timeout: 10_000 },
          (err, stdout, stderr) => {
            const code = err ? (typeof (err as { code?: unknown }).code === 'number' ? (err as { code: number }).code : 1) : 0;
            resolve({ code, stdout: String(stdout), stderr: String(stderr) });
          },
        );
      });

    // 1. Direct unproxied TCP to a non-proxy local port AND external IP is kernel-blocked (EPERM)
    const directRes = await runInSandbox(`
      const net = require('node:net');
      const s = net.createConnection({ host: '127.0.0.1', port: ${httpTarget.port} });
      s.on('connect', () => { console.log('CONNECTED'); process.exit(0); });
      s.on('error', (e) => { console.log('ERR:' + e.code); process.exit(42); });
    `);
    assert.equal(directRes.code, 42);
    assert.ok(directRes.stdout.includes('ERR:EPERM'), `expected kernel EPERM, got: ${directRes.stdout} ${directRes.stderr}`);

    // 2. Workspace normal file write succeeds, while .git/hooks/pre-commit write and .git rename are kernel-denied!
    const fsRes = await runInSandbox(`
      const fs = require('node:fs');
      const path = require('node:path');
      const ws = ${JSON.stringify(wsDir)};
      fs.writeFileSync(path.join(ws, 'allowed.txt'), 'ok-write');
      fs.writeFileSync(path.join(ws, 'temp-del.txt'), 'bye');
      fs.unlinkSync(path.join(ws, 'temp-del.txt'));
      const results = { allowedWrite: fs.readFileSync(path.join(ws, 'allowed.txt'), 'utf8'), deletedTemp: !fs.existsSync(path.join(ws, 'temp-del.txt')) };
      try {
        fs.writeFileSync(path.join(ws, '.git', 'hooks', 'pre-commit'), '#!/bin/sh\\nexit 1\\n');
        results.hookWrite = 'ALLOWED';
      } catch (e) {
        results.hookWrite = e.code;
      }
      try {
        fs.writeFileSync(path.join(ws, '.git', 'config'), 'pwned');
        results.configWrite = 'ALLOWED';
      } catch (e) {
        results.configWrite = e.code;
      }
      try {
        fs.renameSync(path.join(ws, '.git'), path.join(ws, '.git-moved'));
        results.gitRename = 'ALLOWED';
      } catch (e) {
        results.gitRename = e.code;
      }
      console.log(JSON.stringify(results));
    `);
    assert.equal(fsRes.code, 0, `fs test failed: ${fsRes.stderr}`);
    const fsOut = JSON.parse(fsRes.stdout.trim());
    assert.equal(fsOut.allowedWrite, 'ok-write');
    assert.equal(fsOut.deletedTemp, true);
    assert.equal(fsOut.hookWrite, 'EPERM');
    assert.equal(fsOut.configWrite, 'EPERM');
    assert.equal(fsOut.gitRename, 'EPERM');
    assert.equal(readFileSync(join(wsDir, 'allowed.txt'), 'utf8'), 'ok-write');

    // 3. Proxied request to an unlisted domain inside sandbox-exec is HELD, then succeeds seamlessly on allow_once!
    const proxiedPromise = runInSandbox(`
      const http = require('node:http');
      const u = new URL(process.env.HTTP_PROXY);
      const auth = 'Basic ' + Buffer.from(decodeURIComponent(u.username) + ':' + decodeURIComponent(u.password)).toString('base64');
      const req = http.request({
        host: u.hostname,
        port: Number(u.port),
        method: 'GET',
        path: 'http://held-live.test:${httpTarget.port}/sandbox-check',
        headers: { 'Proxy-Authorization': auth },
      }, (res) => {
        let data = '';
        res.on('data', (c) => data += c);
        res.on('end', () => {
          console.log(JSON.stringify({ status: res.statusCode, body: JSON.parse(data) }));
        });
      });
      req.on('error', (e) => { console.error(e.message); process.exit(1); });
      req.end();
    `);

    const held = await waitFor(() => heldReqs.find((r) => r.host === 'held-live.test'));
    assert.equal(held.sessionId, 'mac-sbx');
    assert.equal(held.cmdId, 'test1');
    assert.equal(held.port, httpTarget.port);

    assert.equal(proxy.resolveHeldRequest(held.id, 'allow_once'), true);
    const proxiedOut = await proxiedPromise;
    assert.equal(proxiedOut.code, 0, `proxied request failed: ${proxiedOut.stderr}`);
    const proxiedJson = JSON.parse(proxiedOut.stdout.trim());
    assert.equal(proxiedJson.status, 200);
    assert.equal(proxiedJson.body.ok, true);
    assert.equal(proxiedJson.body.url, '/sandbox-check');
    assert.equal(proxiedJson.body.hasProxyAuth, false);
  });
});

describe('seatbeltMonitor NDJSON parser, noise filter, deduplication, and orphan-proof wrapper', () => {
  it('parses macOS Sandbox NDJSON violation lines with accurate session/cmd attribution', () => {
    const lineA = JSON.stringify({
      timestamp: '2026-12-17 20:45:12.123456+0100',
      processID: 0,
      eventMessage: 'Sandbox: curl(4821) deny(1) network-outbound 93.184.216.34:443 SUPERSPACE_SBX_sess42_cmd7_SUPERSPACE_SBX',
    });
    const vA = parseSeatbeltViolationLine(lineA);
    assert.ok(vA);
    assert.equal(vA.tag, 'SUPERSPACE_SBX_sess42_cmd7_SUPERSPACE_SBX');
    assert.equal(vA.sessionId, 'sess42');
    assert.equal(vA.cmdId, 'cmd7');
    assert.equal(vA.operation, 'network-outbound');
    assert.equal(vA.targetPathOrEndpoint, '93.184.216.34:443');
    assert.equal(vA.processName, 'curl');
    assert.equal(vA.pid, 4821);
    assert.equal(Number.isFinite(vA.timestamp), true);

    // Without cmdId and without "Sandbox:" prefix
    const lineB = JSON.stringify({
      timestamp: '2026-12-17 20:45:15.000000+0000',
      eventMessage: 'sh(901) deny(1) file-write-create /repo/.git/hooks/pre-commit SUPERSPACE_SBX_sess99_SUPERSPACE_SBX',
    });
    const vB = parseSeatbeltViolationLine(lineB);
    assert.ok(vB);
    assert.equal(vB.sessionId, 'sess99');
    assert.equal(vB.cmdId, undefined);
    assert.equal(vB.operation, 'file-write-create');
    assert.equal(vB.targetPathOrEndpoint, '/repo/.git/hooks/pre-commit');
    assert.equal(vB.processName, 'sh');
    assert.equal(vB.pid, 901);

    // Non-matching / malformed lines return undefined
    assert.equal(parseSeatbeltViolationLine('not json'), undefined);
    assert.equal(parseSeatbeltViolationLine('{}'), undefined);
    assert.equal(
      parseSeatbeltViolationLine(JSON.stringify({ eventMessage: 'Sandbox: curl(1) deny(1) network-outbound 1.1.1.1:443 OTHER_TAG' })),
      undefined,
    );
  });

  it('filters noisy Apple system daemons', () => {
    for (const daemon of ['mDNSResponder', 'diagnosticd', 'analyticsd', 'cfprefsd', 'trustd']) {
      const line = JSON.stringify({
        eventMessage: `Sandbox: ${daemon}(123) deny(1) mach-lookup com.apple.foo SUPERSPACE_SBX_sess1_cmd1_SUPERSPACE_SBX`,
      });
      assert.equal(parseSeatbeltViolationLine(line), undefined, `expected ${daemon} to be filtered`);
    }
  });

  it('deduplicates rapid repeats per (sessionId, operation, target) and allows after window', () => {
    const deduper = new SeatbeltViolationDeduplicator(5_000);
    const v = {
      sessionId: 's1',
      operation: 'file-write-create',
      targetPathOrEndpoint: '/repo/.git/hooks/pre-commit',
      timestamp: 10_000,
    };
    assert.equal(deduper.shouldEmit(v, 10_000), true);
    assert.equal(deduper.shouldEmit(v, 12_000), false);
    assert.equal(deduper.shouldEmit({ ...v, targetPathOrEndpoint: '/repo/.git/config' }, 12_000), true);
    assert.equal(deduper.shouldEmit(v, 15_000), true);
  });

  it('builds orphan-proof fd-3 EOF wrapper around /usr/bin/log stream --style ndjson', () => {
    const cmd = buildSeatbeltLogStreamCommand();
    assert.equal(cmd.command, '/bin/sh');
    assert.equal(cmd.args[0], '-c');
    assert.equal(cmd.args[1], ORPHAN_PROOF_LOG_WRAPPER_SH);
    assert.ok(ORPHAN_PROOF_LOG_WRAPPER_SH.includes('exec 3<&0 0</dev/null'));
    assert.ok(ORPHAN_PROOF_LOG_WRAPPER_SH.includes('read -r _ <&3'));
    assert.ok(cmd.args.includes('/usr/bin/log'));
    assert.ok(cmd.args.includes('stream'));
    assert.ok(cmd.args.includes(SEATBELT_LOG_PREDICATE));
    assert.ok(cmd.args.includes('ndjson'));
  });

  it('self-terminates child command immediately when stdin (fd 3) closes (orphan-proof)', async () => {
    const child = spawn('/bin/sh', ['-c', ORPHAN_PROOF_LOG_WRAPPER_SH, '_', '/bin/sleep', '30'], {
      stdio: ['pipe', 'ignore', 'ignore'],
    });
    await new Promise((r) => setTimeout(r, 80));
    const started = Date.now();
    const exitPromise = new Promise<number | null>((resolve) => child.once('exit', (code) => resolve(code)));
    // Close parent stdin pipe -> fd 3 hits EOF -> watcher kills `sleep 30` immediately.
    child.stdin.end();
    await exitPromise;
    assert.ok(Date.now() - started < 2_000, 'wrapper should terminate child promptly on stdin EOF');
  });

  it('preserves ownership of replacement child when stop() is immediately followed by start()', async () => {
    interface FakeChild extends EventEmitter {
      stdin: PassThrough;
      stdout: PassThrough;
      kill: (signal?: NodeJS.Signals | number) => boolean;
      killedWith: Array<NodeJS.Signals | number | undefined>;
    }
    const created: FakeChild[] = [];
    const makeFakeChild = (): FakeChild => {
      const ee = new EventEmitter() as FakeChild;
      ee.stdin = new PassThrough();
      ee.stdout = new PassThrough();
      ee.killedWith = [];
      ee.kill = (sig) => {
        ee.killedWith.push(sig);
        return true;
      };
      created.push(ee);
      return ee;
    };

    const violations: SeatbeltViolation[] = [];
    const monitor = new SeatbeltMonitor({
      onViolation: (v) => violations.push(v),
      spawnFn: () => makeFakeChild() as unknown as ChildProcess,
      startupHealthCheckMs: 10,
    });

    const firstStart = await monitor.start();
    assert.equal(firstStart.started, true);
    assert.equal(created.length, 1);
    const child1 = created[0]!;

    // Initiate stop() WITHOUT awaiting child1's delayed exit, then immediately start() a replacement child!
    const stopPromise = monitor.stop();
    const secondStart = await monitor.start();
    assert.equal(secondStart.started, true);
    assert.equal(created.length, 2);
    const child2 = created[1]!;

    // Now the old child1 emits stale output, an error, and finally exits.
    child1.stdout.write(
      JSON.stringify({ eventMessage: 'Sandbox: sh(1) deny(1) file-write-data /stale SUPERSPACE_SBX_old-sess_SUPERSPACE_SBX' }) + '\n',
    );
    child1.emit('error', new Error('stale child1 error'));
    child1.emit('exit', 0, 'SIGTERM');
    await stopPromise;

    // Replacement child2 MUST still be owned and running, and emit violations cleanly!
    assert.equal(monitor.isRunning(), true);
    assert.equal(violations.length, 0);

    child2.stdout.write(
      JSON.stringify({ eventMessage: 'Sandbox: curl(9) deny(1) network-outbound 1.1.1.1:443 SUPERSPACE_SBX_new-sess_cmd-2_SUPERSPACE_SBX' }) + '\n',
    );
    assert.equal(violations.length, 1);
    assert.equal(violations[0]!.sessionId, 'new-sess');
    assert.equal(violations[0]!.cmdId, 'cmd-2');

    // Clean shutdown of child2
    const finalStop = monitor.stop();
    child2.emit('exit', 0, 'SIGTERM');
    await finalStop;
    assert.equal(monitor.isRunning(), false);
  });
});

describe('SandboxHost + Goal verification check live proxy/approval wiring and exit-71 fallback', () => {
  const cleanups: Array<() => Promise<void>> = [];

  afterEach(async () => {
    while (cleanups.length) {
      const fn = cleanups.pop()!;
      await fn();
    }
  });

  it('holds unlisted domain during Goal verification check, surfaces sandbox:<id> in Flow decisions, resolves via approval route, persists rules, and unregisters in finally', async () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'ss-sbx-host-'));
    cleanups.push(async () => rmSync(tmpDir, { recursive: true, force: true }));
    const db = Db.in(tmpDir);
    cleanups.push(async () => db.close());

    const wsDir = join(tmpDir, 'repo');
    mkdirSync(wsDir, { recursive: true });

    const httpTarget = await startLocalHttpServer();
    cleanups.push(() => new Promise((r) => httpTarget.server.close(() => r())));

    const heldNotified: string[] = [];
    const host = new SandboxHost({
      db,
      lookup: async (h) =>
        h === 'held-goal-check.test' || h === 'deny-forever.test'
          ? [{ address: '127.0.0.1', family: 4 }]
          : [],
      enableSeatbeltMonitor: false,
      onHeldChanged: (sid) => heldNotified.push(sid),
    });
    await host.startProxy();
    cleanups.push(() => host.stop());

    const initialStatus = host.status();
    assert.equal(initialStatus.proxyRunning, true);
    assert.equal(typeof initialStatus.proxyPort, 'number');
    assert.equal(initialStatus.heldRequests.length, 0);
    assert.equal(initialStatus.capabilities.find((c) => c.harness === 'goal_check')?.currentlyWiredToEgressProxy, true);

    const sessionId = 'sess-goal-sbx-1';
    const checkFile = join(wsDir, 'check-proxy.cjs');
    writeFileSync(
      checkFile,
      [
        "const http = require('node:http');",
        'const targetHost = process.argv[2];',
        `const targetPort = ${httpTarget.port};`,
        'const u = new URL(process.env.HTTP_PROXY);',
        "const auth = 'Basic ' + Buffer.from(decodeURIComponent(u.username) + ':' + decodeURIComponent(u.password)).toString('base64');",
        'const req = http.request({',
        '  host: u.hostname,',
        '  port: Number(u.port),',
        "  method: 'GET',",
        '  path: `http://${targetHost}:${targetPort}/ok`,',
        "  headers: { 'Proxy-Authorization': auth },",
        '}, (res) => {',
        "  let body = '';",
        "  res.on('data', (c) => body += c);",
        "  res.on('end', () => {",
        '    if (res.statusCode !== 200) process.exit(2);',
        "    console.log('CHECK_OK:' + JSON.parse(body).url);",
        '  });',
        '});',
        "req.on('error', (e) => { console.error(e.message); process.exit(3); });",
        'req.end();',
      ].join('\n'),
    );
    const checkScript = `${JSON.stringify(process.execPath)} ${JSON.stringify(checkFile)} held-goal-check.test`;

    const checkPromise = runHostGoalCheckCommand({
      command: checkScript,
      cwd: wsDir,
      sandbox: host.goalCheckSandboxOptions(sessionId, wsDir, { allowPrivateAddresses: true, holdTimeoutMs: 10_000 }),
    });

    // Wait for the held request to appear on SandboxHost and project into deriveFlow().decisions!
    const pending = await waitFor(() => {
      const list = host.pendingRequestsForSession(sessionId);
      return list.length > 0 ? list[0] : undefined;
    });
    assert.ok(pending.requestId.startsWith('sandbox:'));
    assert.equal(pending.title, `Allow network: held-goal-check.test:${httpTarget.port}`);
    assert.ok(heldNotified.includes(sessionId));

    const flow = deriveFlow({
      sessions: [
        {
          id: sessionId,
          project: { key: 'repo', name: 'repo', path: wsDir },
          cwd: wsDir,
          title: 'Goal thread',
          lastActivity: Date.now(),
          size: 0,
          status: 'waiting',
        },
      ],
      pendingBySession: new Map([[sessionId, host.pendingRequestsForSession(sessionId)]]),
      artifacts: [],
      cohorts: [],
      goals: [],
      latestBriefBySession: new Map(),
      snoozes: [],
      now: Date.now(),
    });
    assert.equal(flow.decisions.length, 1);
    assert.equal(flow.decisions[0]!.kind, 'approval');
    assert.equal(flow.decisions[0]!.requestId, pending.requestId);
    assert.equal(flow.decisions[0]!.title, `Allow network: held-goal-check.test:${httpTarget.port}`);
    assert.equal(flow.decisions[0]!.sandboxScope?.host, 'held-goal-check.test');
    assert.equal(flow.decisions[0]!.sandboxScope?.port, httpTarget.port);

    // Resolve through standard session approval path (with remember: 'always' -> persists allow_project to SQLite!)
    const resolved = host.resolveFromSessionAnswer(
      sessionId,
      pending.requestId,
      { behavior: 'allow', remember: 'always' },
      'oskar',
      { expectedRevision: pending.revision },
    );
    assert.equal(resolved.ok, true);
    assert.equal(resolved.decision, 'allow_project');

    const result = await checkPromise;
    assert.equal(result.passed, true, `expected goal check to pass, got: ${result.outputTail}`);
    assert.ok(result.outputTail.includes('CHECK_OK:/ok'));
    // Unregistered cleanly in finally!
    assert.equal(host.proxy.listHeldRequests(sessionId).length, 0);
    assert.equal(host.proxy.unregisterSession(sessionId), false);

    // A fresh SandboxHost against the SAME SQLite Db loads the persisted allow_project rule automatically!
    const host2 = new SandboxHost({
      db,
      lookup: async () => [{ address: '127.0.0.1', family: 4 }],
      enableSeatbeltMonitor: false,
    });
    await host2.startProxy();
    cleanups.push(() => host2.stop());

    const secondRun = await runHostGoalCheckCommand({
      command: checkScript,
      cwd: wsDir,
      sandbox: host2.goalCheckSandboxOptions('sess-goal-sbx-2', wsDir, { allowPrivateAddresses: true, holdTimeoutMs: 5_000 }),
    });
    assert.equal(secondRun.passed, true, 'persisted allow_project rule should allow subsequent check without holding');
    assert.equal(host2.proxy.listHeldRequests().length, 0);

    // Verify deny_always persists globally across restarts as well.
    const denyCmd = checkScript.replace('held-goal-check.test', 'deny-forever.test');
    const denyPromise = runHostGoalCheckCommand({
      command: denyCmd,
      cwd: wsDir,
      sandbox: host2.goalCheckSandboxOptions('sess-goal-deny', wsDir, { allowPrivateAddresses: true, holdTimeoutMs: 5_000 }),
    });
    const heldDeny = await waitFor(() => host2.proxy.listHeldRequests('sess-goal-deny')[0]);
    assert.equal(host2.resolveHeld(heldDeny.id, 'deny_always', 'oskar'), true);
    const denyRes = await denyPromise;
    assert.equal(denyRes.passed, false);

    const host3 = new SandboxHost({
      db,
      lookup: async () => [{ address: '127.0.0.1', family: 4 }],
      enableSeatbeltMonitor: false,
    });
    await host3.startProxy();
    cleanups.push(() => host3.stop());
    // Should deny immediately without ever holding!
    const immediateDeny = await runHostGoalCheckCommand({
      command: denyCmd,
      cwd: wsDir,
      sandbox: host3.goalCheckSandboxOptions('sess-goal-deny-2', wsDir, { allowPrivateAddresses: true, holdTimeoutMs: 5_000 }),
    });
    assert.equal(immediateDeny.passed, false);
    assert.equal(host3.proxy.listHeldRequests().length, 0);
  });

  it('falls back cleanly when probeMacOsSeatbelt reports nested-Seatbelt exit 71 without breaking checks', async () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'ss-sbx-e71-'));
    cleanups.push(async () => rmSync(tmpDir, { recursive: true, force: true }));
    const db = Db.in(tmpDir);
    cleanups.push(async () => db.close());

    const host = new SandboxHost({
      db,
      enableSeatbeltMonitor: false,
      probeSeatbelt: async () => ({ supported: false, nestedConflict: true, exitCode: 71, error: 'nested sandbox' }),
    });
    await host.startProxy();
    cleanups.push(() => host.stop());

    let strictStarted = false;
    const baseOpts = host.goalCheckSandboxOptions('sess-exit71', tmpDir);
    const res = await runHostGoalCheckCommand({
      command: 'echo FALLBACK_OK && test -n "$HTTP_PROXY"',
      cwd: tmpDir,
      sandbox: {
        ...baseOpts,
        onStrictSandboxStart: () => {
          strictStarted = true;
        },
      },
    });
    assert.equal(res.passed, true, `expected exit-71 fallback check to pass, got: ${res.outputTail}`);
    assert.equal(res.strictSandboxEnforced, false);
    assert.ok(res.outputTail.includes('FALLBACK_OK'));
    assert.equal(strictStarted, false, 'strict Seatbelt should be skipped on nested exit-71 fallback');
    assert.equal(host.proxy.unregisterSession('sess-exit71'), false, 'proxy session must still unregister in finally');

    // Capability matrix reflects live nested-Seatbelt exit-71 probe truthfully on macOS (and never overclaims on Linux)!
    const status = host.status();
    const goalCap = status.capabilities.find((c) => c.harness === 'goal_check')!;
    assert.equal(goalCap.currentlyEnforcedStrictSeatbelt, false);
    if (process.platform === 'darwin') {
      assert.ok(goalCap.filesystemSummary.includes('71'));
    }
  });

  it('fails closed on incomplete, unknown, or contradictory approval payloads (P1-1)', () => {
    const sampleReq: HeldDomainRequest = {
      id: 'h-1',
      sessionId: 's-1',
      host: 'example.com',
      port: 443,
      protocol: 'http-connect',
      createdAt: Date.now(),
    };

    for (const badPayload of [
      {},
      { requestId: 'sandbox:h-1' },
      { behavior: 'maybe' },
      { decision: 'allow_forever' },
      { behavior: 'deny', decision: 'allow_once' },
      { answer: { behavior: 'deny' }, decision: 'allow_global' },
      { behavior: 'allow', decision: 'deny_always' },
      { answer: { behavior: 'allow' }, decision: 'deny' },
      { behavior: 'deny', answer: { behavior: 'allow' } },
      { behavior: 'allow', answer: { behavior: 'deny' } },
      { decision: 'allow_once', sandboxDecision: 'deny' },
      { decision: 'allow_once', sandboxDecision: 'allow_session' },
    ]) {
      assert.throws(
        () => parseApprovalPayload(badPayload),
        (err: unknown) => err instanceof DriveError && err.status === 400,
        `expected 400 DriveError for ${JSON.stringify(badPayload)}`,
      );
    }

    assert.throws(
      () => mapAnswerToHeldDecision({ behavior: 'deny' }, sampleReq, 'allow_once'),
      (err: unknown) => err instanceof DriveError && err.status === 400,
    );
    assert.throws(
      () => mapAnswerToHeldDecision({ behavior: 'allow' }, sampleReq, 'deny_always'),
      (err: unknown) => err instanceof DriveError && err.status === 400,
    );

    const parsedAllow = parseApprovalPayload({ decision: 'allow_project' });
    assert.equal(parsedAllow.answer.behavior, 'allow');
    assert.equal(parsedAllow.explicitDecision, 'allow_project');
    assert.equal(mapAnswerToHeldDecision(parsedAllow.answer, sampleReq, parsedAllow.explicitDecision), 'allow_project');
  });

  it('fails closed on unexpected non-nested macOS Seatbelt failure without spawning bare /bin/sh (P1-2)', async () => {
    if (process.platform !== 'darwin') return;
    const tmpDir = mkdtempSync(join(tmpdir(), 'ss-sbx-failclosed-'));
    cleanups.push(async () => rmSync(tmpDir, { recursive: true, force: true }));
    const db = Db.in(tmpDir);
    cleanups.push(async () => db.close());

    const host = new SandboxHost({
      db,
      enableSeatbeltMonitor: false,
      probeSeatbelt: async () => ({ supported: false, nestedConflict: false, exitCode: 1, error: 'seatbelt broken' }),
    });
    await host.startProxy();
    cleanups.push(() => host.stop());

    const marker = join(tmpDir, 'must-not-exist.txt');
    const res = await runHostGoalCheckCommand({
      command: `echo pwned > ${JSON.stringify(marker)}`,
      cwd: tmpDir,
      sandbox: host.goalCheckSandboxOptions('sess-failclosed', tmpDir),
    });
    assert.equal(res.passed, false);
    assert.equal(res.strictSandboxEnforced, false);
    assert.ok(res.outputTail.includes('Refusing unguarded verification check'));
    assert.equal(existsSync(marker), false, 'command must NEVER execute unguarded when macOS Seatbelt fails unexpectedly');
    assert.equal(host.proxy.unregisterSession('sess-failclosed'), false);
  });

  it('fails closed when sandbox is requested but SandboxProxy is unavailable or registerSession throws (Pass-2 P1-2)', async () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'ss-sbx-noproxy-'));
    cleanups.push(async () => rmSync(tmpDir, { recursive: true, force: true }));
    const db = Db.in(tmpDir);
    cleanups.push(async () => db.close());

    // 1. Proxy not started (`proxy.address() === undefined`) -> fail closed without spawning!
    const unstartedHost = new SandboxHost({ db, enableSeatbeltMonitor: false });
    const marker1 = join(tmpDir, 'must-not-run-1.txt');
    const unavailRes = await runHostGoalCheckCommand({
      command: `echo pwned > ${JSON.stringify(marker1)}`,
      cwd: tmpDir,
      sandbox: unstartedHost.goalCheckSandboxOptions('sess-noproxy', tmpDir),
    });
    assert.equal(unavailRes.passed, false);
    assert.equal(unavailRes.strictSandboxEnforced, false);
    assert.ok(unavailRes.outputTail.includes('SandboxProxy is unavailable'));
    assert.equal(existsSync(marker1), false, 'must never spawn when SandboxProxy is unavailable');

    // 2. Proxy running, but `registerSession` throws -> fail closed without spawning!
    const runningHost = new SandboxHost({
      db,
      enableSeatbeltMonitor: false,
      probeSeatbelt: async () => ({ supported: true, nestedConflict: false, exitCode: 0 }),
    });
    await runningHost.startProxy();
    cleanups.push(() => runningHost.stop());
    const baseOpts = runningHost.goalCheckSandboxOptions('sess-regfail', tmpDir);
    const throwingProxy = Object.assign(Object.create(Object.getPrototypeOf(runningHost.proxy)), runningHost.proxy, {
      address: () => runningHost.proxy.address(),
      registerSession: () => {
        throw new Error('session table full');
      },
    });
    const marker2 = join(tmpDir, 'must-not-run-2.txt');
    const regFailRes = await runHostGoalCheckCommand({
      command: `echo pwned > ${JSON.stringify(marker2)}`,
      cwd: tmpDir,
      sandbox: { ...baseOpts, proxy: throwingProxy },
    });
    assert.equal(regFailRes.passed, false);
    assert.equal(regFailRes.strictSandboxEnforced, false);
    assert.ok(regFailRes.outputTail.includes('session registration failed'));
    assert.equal(existsSync(marker2), false, 'must never spawn when SandboxProxy registerSession fails');
  });

  it('re-checks abort after async setup and prevents proxy registration leaks when setup throws (P1-3 & P2-7)', async () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'ss-sbx-abort-'));
    cleanups.push(async () => rmSync(tmpDir, { recursive: true, force: true }));
    const db = Db.in(tmpDir);
    cleanups.push(async () => db.close());

    const host = new SandboxHost({
      db,
      enableSeatbeltMonitor: false,
      probeSeatbelt: async () => ({ supported: true, nestedConflict: false, exitCode: 0 }),
    });
    await host.startProxy();
    cleanups.push(() => host.stop());

    // 0. Cross-platform: abort firing during async pre-spawn setup (computeDiffDigest) prevents spawn cleanly on ALL OSes!
    const acDigest = new AbortController();
    const markerDigest = join(tmpDir, 'aborted-digest-marker.txt');
    const digestAbortRes = await runHostGoalCheckCommand({
      command: `echo ran > ${JSON.stringify(markerDigest)}`,
      cwd: tmpDir,
      signal: acDigest.signal,
      computeDiffDigest: async () => {
        acDigest.abort();
        return 'dig-1';
      },
      sandbox: host.goalCheckSandboxOptions('sess-abort-digest', tmpDir),
    });
    assert.equal(digestAbortRes.passed, false);
    assert.ok(digestAbortRes.outputTail.includes('cancelled'));
    assert.equal(existsSync(markerDigest), false, 'aborted command must not spawn after async digest');
    assert.equal(host.proxy.unregisterSession('sess-abort-digest'), false);

    if (process.platform === 'darwin') {
      // 1. macOS: Abort firing during async onStrictSandboxStart MUST prevent spawn and unregister proxy!
      const ac = new AbortController();
      const marker = join(tmpDir, 'aborted-marker.txt');
      const baseOpts = host.goalCheckSandboxOptions('sess-abort-setup', tmpDir);
      const abortRes = await runHostGoalCheckCommand({
        command: `echo ran > ${JSON.stringify(marker)}`,
        cwd: tmpDir,
        signal: ac.signal,
        sandbox: {
          ...baseOpts,
          onStrictSandboxStart: async () => {
            ac.abort();
          },
        },
      });
      assert.equal(abortRes.passed, false);
      assert.ok(abortRes.outputTail.includes('cancelled'));
      assert.equal(existsSync(marker), false, 'aborted command must not spawn after async setup');
      assert.equal(host.proxy.unregisterSession('sess-abort-setup'), false, 'proxy session must be unregistered in finally');

      // 2. macOS: Setup exception in onStrictSandboxStart MUST NOT leak proxy session registration!
      const leakOpts = host.goalCheckSandboxOptions('sess-setup-throw', tmpDir);
      await assert.rejects(
        () =>
          runHostGoalCheckCommand({
            command: 'echo hi',
            cwd: tmpDir,
            sandbox: {
              ...leakOpts,
              onStrictSandboxStart: async () => {
                throw new Error('monitor boom');
              },
            },
          }),
        /monitor boom/,
      );
      assert.equal(host.proxy.unregisterSession('sess-setup-throw'), false, 'proxy session must be unregistered even when setup throws');
    }
  });

  it('immediately rejects all other sessions outstanding holds on deny_always and propagates SQLite write failures (P1-4 & P2-5)', async () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'ss-sbx-cross-deny-'));
    cleanups.push(async () => rmSync(tmpDir, { recursive: true, force: true }));
    const db = Db.in(tmpDir);
    cleanups.push(async () => db.close());

    const echo = await startLocalEchoServer();
    cleanups.push(() => new Promise((r) => echo.server.close(() => r())));

    const host = new SandboxHost({
      db,
      lookup: async () => [{ address: '127.0.0.1', family: 4 }],
      enableSeatbeltMonitor: false,
    });
    const addr = await host.startProxy();
    cleanups.push(() => host.stop());

    host.proxy.registerSession({
      sessionId: 'sess-a',
      token: 'tok-a',
      allowedDomains: [],
      holdMode: 'hold',
      allowPrivateAddresses: true,
      holdTimeoutMs: 10_000,
    });
    host.proxy.registerSession({
      sessionId: 'sess-b',
      token: 'tok-b',
      allowedDomains: [],
      holdMode: 'hold',
      allowPrivateAddresses: true,
      holdTimeoutMs: 10_000,
    });

    const dialA = sendHttpConnect(addr.port, `shared-bad.test:${echo.port}`, basicAuthHeader('sess-a', 'tok-a'));
    const dialB = sendHttpConnect(addr.port, `shared-bad.test:${echo.port}`, basicAuthHeader('sess-b', 'tok-b'));

    const heldA = await waitFor(() => host.proxy.listHeldRequests('sess-a')[0]);
    const heldB = await waitFor(() => host.proxy.listHeldRequests('sess-b')[0]);
    assert.ok(heldA && heldB);

    // P1-4: Resolving sess-a as deny_always MUST immediately reject sess-b's outstanding hold too!
    assert.equal(host.resolveHeld(heldA.id, 'deny_always', 'oskar'), true);
    const [resA, resB] = await Promise.all([dialA, dialB]);
    assert.ok(resA.statusLine.startsWith('HTTP/1.1 403'));
    assert.ok(resB.statusLine.startsWith('HTTP/1.1 403'));
    resA.socket.destroy();
    resB.socket.destroy();
    assert.equal(host.proxy.listHeldRequests().length, 0);

    // P2-5: SQLite write failure MUST throw HTTP 500 DriveError and leave hold unresolved (not silently succeed)!
    db.sql.exec(
      "CREATE TRIGGER fail_sandbox_rules_insert BEFORE INSERT ON sandbox_domain_rules BEGIN SELECT RAISE(ABORT, 'readonly db'); END;",
    );
    const dialC = sendHttpConnect(addr.port, `persist-fail.test:${echo.port}`, basicAuthHeader('sess-a', 'tok-a'));
    const heldC = await waitFor(() => host.proxy.listHeldRequests('sess-a').find((r) => r.host === 'persist-fail.test'));
    assert.throws(
      () => host.resolveHeld(heldC.id, 'allow_global', 'oskar'),
      (err: unknown) => err instanceof DriveError && err.status === 500,
    );
    // Hold is still pending after failed persistence; clean it up with non-persisted deny.
    assert.equal(host.proxy.getHeldRequest(heldC.id)?.id, heldC.id);
    assert.equal(host.resolveHeld(heldC.id, 'deny', 'oskar'), true);
    (await dialC).socket.destroy();
  });

  it('persists allow_session domains across multiple verification checks in the same session until cleared (P2-6)', async () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'ss-sbx-sess-allow-'));
    cleanups.push(async () => rmSync(tmpDir, { recursive: true, force: true }));
    const db = Db.in(tmpDir);
    cleanups.push(async () => db.close());

    const httpTarget = await startLocalHttpServer();
    cleanups.push(() => new Promise((r) => httpTarget.server.close(() => r())));

    const host = new SandboxHost({
      db,
      lookup: async () => [{ address: '127.0.0.1', family: 4 }],
      enableSeatbeltMonitor: false,
      probeSeatbelt: async () => ({ supported: false, nestedConflict: true, exitCode: 71 }),
    });
    await host.startProxy();
    cleanups.push(() => host.stop());

    const checkFile = join(tmpDir, 'sess-check.cjs');
    writeFileSync(
      checkFile,
      [
        "const http = require('node:http');",
        'const u = new URL(process.env.HTTP_PROXY);',
        "const auth = 'Basic ' + Buffer.from(decodeURIComponent(u.username) + ':' + decodeURIComponent(u.password)).toString('base64');",
        `const req = http.request({ host: u.hostname, port: Number(u.port), method: 'GET', path: 'http://session-scoped.test:${httpTarget.port}/ok', headers: { 'Proxy-Authorization': auth } }, (res) => { res.resume(); res.on('end', () => process.exit(res.statusCode === 200 ? 0 : 2)); });`,
        "req.on('error', () => process.exit(3));",
        'req.end();',
      ].join('\n'),
    );
    const cmd = `${JSON.stringify(process.execPath)} ${JSON.stringify(checkFile)}`;

    // Run 1: holds and user approves with allow_session
    const run1 = runHostGoalCheckCommand({
      command: cmd,
      cwd: tmpDir,
      sandbox: host.goalCheckSandboxOptions('sess-multi', tmpDir, { allowPrivateAddresses: true, holdTimeoutMs: 5_000 }),
    });
    const held1 = await waitFor(() => host.proxy.listHeldRequests('sess-multi')[0]);
    assert.equal(host.resolveHeld(held1.id, 'allow_session', 'oskar'), true);
    assert.equal((await run1).passed, true);

    // Run 2 under the SAME sessionId: MUST pass immediately WITHOUT holding again!
    const run2 = await runHostGoalCheckCommand({
      command: cmd,
      cwd: tmpDir,
      sandbox: host.goalCheckSandboxOptions('sess-multi', tmpDir, { allowPrivateAddresses: true, holdTimeoutMs: 5_000 }),
    });
    assert.equal(run2.passed, true);
    assert.equal(host.proxy.listHeldRequests().length, 0);

    // After session ends (`clearSession`), Run 3 holds again cleanly!
    host.clearSession('sess-multi');
    const run3 = runHostGoalCheckCommand({
      command: cmd,
      cwd: tmpDir,
      sandbox: host.goalCheckSandboxOptions('sess-multi', tmpDir, { allowPrivateAddresses: true, holdTimeoutMs: 5_000 }),
    });
    const held3 = await waitFor(() => host.proxy.listHeldRequests('sess-multi')[0]);
    assert.equal(host.resolveHeld(held3.id, 'deny', 'oskar'), true);
    assert.equal((await run3).passed, false);
  });
});
