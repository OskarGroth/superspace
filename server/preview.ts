// Separate-origin live website / dev-server preview proxy and loopback port discovery.
//
// Security invariants (see AGENTS.md):
// - Previewed dev servers NEVER run on Superspace's origin: local previews bind a separate
//   loopback port and use the opposite loopback hostname (`127.0.0.1` vs `localhost`) so both
//   DOM origins and cookies are isolated; remote previews use a dedicated Tailscale Serve
//   HTTPS port (default :8443) backed by a separate loopback listener with the exact same
//   Tailscale owner + peer whois gate as `server/main.ts`.
// - Only active loopback listeners owned by the current OS user (`lsof -a -iTCP -sTCP:LISTEN -u <uid>`)
//   outside the Superspace reserved port denylist can be activated or proxied, and the active
//   target is re-verified against a short-lived listener cache to block port-rebind / SSRF attacks.
// - Never follows 3xx redirects server-side, strips Superspace/Tailscale auth headers upstream,
//   pins Host & WebSocket Origin headers against DNS rebinding and CSWSH, and enforces
//   `frame-ancestors <superspaceOrigin>` so only Superspace can frame the preview.

import { execFile } from 'node:child_process';
import { randomBytes, timingSafeEqual } from 'node:crypto';
import { Agent, createServer, request as httpRequest, type IncomingHttpHeaders, type IncomingMessage, type OutgoingHttpHeaders, type Server, type ServerResponse } from 'node:http';
import { connect as netConnect, type AddressInfo, type Socket } from 'node:net';
import type { Duplex } from 'node:stream';
import type { DetectedPort, PreviewStatus, PreviewTarget } from '../shared/types.ts';
import { SANDBOX_PERMISSIONS_POLICY } from '../shared/visualSandbox.ts';
import { DriveError } from './driver.ts';
import { errorCode, oplog, oplogThrottled } from './oplog.ts';
import { forwardedClient, tailscaleBin, type Tailnet } from './tailnet.ts';

export const MIN_PREVIEW_PORT = 1024;
export const MAX_PREVIEW_PORT = 65535;
export const MAX_PREVIEW_PATH_LENGTH = 1024;
export const DEFAULT_TAILNET_PREVIEW_PORT = 8443;

const LSOF_BIN = '/usr/sbin/lsof';
const LSOF_SCAN_TIMEOUT_MS = 3_000;
const LSOF_CWD_TIMEOUT_MS = 2_000;
const LSOF_MAX_BUFFER = 2 * 1024 * 1024;
const TAILSCALE_SERVE_TIMEOUT_MS = 4_000;
const TAILSCALE_SERVE_CACHE_MS = 15_000;
const LISTENER_VERIFY_CACHE_MS = 500;
const UPSTREAM_CONNECT_TIMEOUT_MS = 5_000;
const SAFE_HTTP_METHODS = new Set(['GET', 'HEAD', 'OPTIONS']);
const BLOCKED_WORKER_DESTS = new Set(['serviceworker', 'sharedworker']);
const TAILNET_RESET_PATH = '/__superspace_preview_activate';
const TAILNET_BIND_PATH = '/__superspace_preview_bind';
const TAILNET_COOKIE_NAME = '__Host-superspace-preview';

function safeTokenEqual(a: string | undefined, b: string | undefined): boolean {
  if (!a || !b || a.length !== b.length) return false;
  const ab = Buffer.from(a, 'utf8');
  const bb = Buffer.from(b, 'utf8');
  return ab.length === bb.length && timingSafeEqual(ab, bb);
}

/** Extracts a single unambiguous cookie value; rejects duplicate names to prevent cookie-tossing. */
function readUniqueCookie(cookieHeader: string | string[] | undefined, name: string): string | undefined {
  if (!cookieHeader) return undefined;
  const raw = Array.isArray(cookieHeader) ? cookieHeader.join('; ') : cookieHeader;
  const matches: string[] = [];
  for (const segment of raw.split(';')) {
    const trimmed = segment.trim();
    if (!trimmed) continue;
    const eq = trimmed.indexOf('=');
    if (eq <= 0) continue;
    if (trimmed.slice(0, eq).trim() === name) {
      matches.push(trimmed.slice(eq + 1).trim());
    }
  }
  return matches.length === 1 ? matches[0] : undefined;
}

export interface InternalPort extends DetectedPort {
  /** Loopback address to dial (`127.0.0.1` unless the listener is bound exclusively to `[::1]`). */
  dialHost: '127.0.0.1' | '::1';
}

export interface SessionHint {
  id: string;
  title: string;
  cwd: string;
}

export type LsofRunner = (args: string[], timeoutMs: number) => Promise<string>;
export type TailscaleJsonRunner = (args: string[], timeoutMs: number) => Promise<unknown>;

export interface DiscoverPortsOptions {
  /** Ports excluded from discovery (Superspace ports, etc.). */
  deniedPorts?: Iterable<number>;
  /** Superspace sessions to match discovered processes against by cwd. */
  sessions?: SessionHint[];
  /** Injectable runner for unit tests. */
  lsofRunner?: LsofRunner;
  /** Override OS user id for unit tests (defaults to `process.getuid?.()`). */
  uid?: number;
  /** Set false to skip cwd enrichment (default true). */
  enrichCwd?: boolean;
}

export interface PreviewProxyOptions {
  superspacePort: number;
  servePort?: number;
  /** Separate-origin local preview port (default superspacePort + 2, 0 for ephemeral in tests). */
  localPort?: number;
  /** Loopback port that Tailscale Serve HTTPS :<publicPort> forwards to (default superspacePort + 3, 0/undefined to disable). */
  serveProxyPort?: number;
  /** Tailscale Serve HTTPS port for previews (default 8443). */
  tailnetPublicPort?: number;
  /** Optional public port for Superspace's own Tailscale Serve (for frame-ancestors). */
  superspacePublicPort?: number;
  tailnet?: Tailnet;
  /** Injectable for unit tests. */
  discoverPorts?: () => Promise<InternalPort[]>;
  checkTailnetConfigured?: () => Promise<{ configured: boolean; setupHint: string }>;
  /** Optional extra denylisted ports. */
  deniedPorts?: number[];
  /** Override 2s listener verification cache TTL (primarily for unit tests). */
  listenerCacheMs?: number;
}

// ---- Validation & payload helpers ----------------------------------------------------

function isValidPort(port: unknown): port is number {
  return typeof port === 'number' && Number.isInteger(port) && port >= MIN_PREVIEW_PORT && port <= MAX_PREVIEW_PORT;
}

/** Validates a live preview artifact target, throwing DriveError(400) on invalid input. */
export function validatePreviewTarget(raw: unknown): PreviewTarget {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    throw new DriveError(400, 'Preview target must be a JSON object with a port.');
  }
  const obj = raw as Record<string, unknown>;
  if (!isValidPort(obj.port)) {
    throw new DriveError(400, `Preview port must be an integer between ${MIN_PREVIEW_PORT} and ${MAX_PREVIEW_PORT}.`);
  }
  if (obj.path === undefined || obj.path === '') {
    return { port: obj.port };
  }
  if (typeof obj.path !== 'string') {
    throw new DriveError(400, 'Preview path must be a string.');
  }
  if (obj.path.length > MAX_PREVIEW_PATH_LENGTH) {
    throw new DriveError(400, `Preview path must be at most ${MAX_PREVIEW_PATH_LENGTH} characters.`);
  }
  if (!obj.path.startsWith('/')) {
    throw new DriveError(400, 'Preview path must start with "/".');
  }
  if (obj.path.startsWith('//') || obj.path.startsWith('/\\')) {
    throw new DriveError(400, 'Preview path must not use a scheme-relative prefix.');
  }
  if (/[\x00-\x1f\x7f]/.test(obj.path)) {
    throw new DriveError(400, 'Preview path must not contain control characters.');
  }
  return { port: obj.port, path: obj.path };
}

/** Non-throwing parser for a `preview` artifact's JSON content. */
export function parsePreviewTarget(content?: string): PreviewTarget | undefined {
  if (!content || typeof content !== 'string') return undefined;
  try {
    return validatePreviewTarget(JSON.parse(content));
  } catch {
    return undefined;
  }
}

// ---- Loopback port discovery (read-only lsof) ----------------------------------------

function defaultLsofRunner(args: string[], timeoutMs: number): Promise<string> {
  return new Promise((resolve) => {
    execFile(LSOF_BIN, args, { timeout: timeoutMs, maxBuffer: LSOF_MAX_BUFFER }, (err, stdout) => {
      // lsof exits 1 when no sockets match or a pid exits mid-scan; use any stdout collected.
      if (err) {
        const code: unknown = (err as { code?: unknown }).code;
        if (typeof stdout === 'string' && stdout.length > 0 && code === 1) {
          resolve(stdout);
          return;
        }
        resolve('');
        return;
      }
      resolve(stdout ?? '');
    });
  });
}

function parseLoopbackEndpoint(name: string): { port: number; dialHost: '127.0.0.1' | '::1' } | undefined {
  let match = /^127\.0\.0\.1:(\d+)$/.exec(name);
  if (match) {
    const port = Number(match[1]);
    return isValidPort(port) ? { port, dialHost: '127.0.0.1' } : undefined;
  }
  match = /^\[::1\]:(\d+)$/.exec(name);
  if (match) {
    const port = Number(match[1]);
    return isValidPort(port) ? { port, dialHost: '::1' } : undefined;
  }
  match = /^\*:(\d+)$/.exec(name);
  if (match) {
    const port = Number(match[1]);
    return isValidPort(port) ? { port, dialHost: '127.0.0.1' } : undefined;
  }
  return undefined;
}

/** Pure parser for `lsof -nP -a -iTCP -sTCP:LISTEN -F pcn` output. */
export function parseLsofListeners(output: string, deniedPorts?: ReadonlySet<number>): InternalPort[] {
  const byPort = new Map<number, InternalPort>();
  let pid = 0;
  let command = '';

  for (const rawLine of output.split(/\r?\n/)) {
    if (!rawLine) continue;
    const tag = rawLine[0];
    const value = rawLine.slice(1);
    if (tag === 'p') {
      const parsed = Number(value);
      pid = Number.isInteger(parsed) && parsed > 0 ? parsed : 0;
      command = '';
    } else if (tag === 'c') {
      command = value;
    } else if (tag === 'n' && pid > 0) {
      const endpoint = parseLoopbackEndpoint(value.trim());
      if (!endpoint) continue;
      if (deniedPorts?.has(endpoint.port)) continue;
      const existing = byPort.get(endpoint.port);
      if (!existing) {
        byPort.set(endpoint.port, {
          port: endpoint.port,
          pid,
          command: command || 'unknown',
          dialHost: endpoint.dialHost,
        });
      } else if (existing.pid === pid) {
        // Same dual-stack process listening on both [::1] and 127.0.0.1/*: prefer IPv4 loopback.
        if (existing.dialHost === '::1' && endpoint.dialHost === '127.0.0.1') {
          existing.dialHost = '127.0.0.1';
        }
        if (existing.command === 'unknown' && command) {
          existing.command = command;
        }
      } else if (existing.dialHost === '::1' && endpoint.dialHost === '127.0.0.1') {
        // Distinct PID on IPv4 vs IPv6: replace the entire record atomically so PID and dialHost
        // ALWAYS belong to the same OS process (never mix PID A with address B).
        byPort.set(endpoint.port, {
          port: endpoint.port,
          pid,
          command: command || 'unknown',
          dialHost: endpoint.dialHost,
        });
      }
    }
  }

  return [...byPort.values()].sort((a, b) => a.port - b.port);
}

function parseLsofCwds(output: string): Map<number, string> {
  const cwds = new Map<number, string>();
  let pid = 0;
  let inCwd = false;

  for (const rawLine of output.split(/\r?\n/)) {
    if (!rawLine) continue;
    const tag = rawLine[0];
    const value = rawLine.slice(1);
    if (tag === 'p') {
      const parsed = Number(value);
      pid = Number.isInteger(parsed) && parsed > 0 ? parsed : 0;
      inCwd = false;
    } else if (tag === 'f') {
      inCwd = value === 'cwd';
    } else if (tag === 'n' && pid > 0 && value.startsWith('/')) {
      if (inCwd || !cwds.has(pid)) {
        cwds.set(pid, value);
      }
    }
  }

  return cwds;
}

function normalizeDirPath(p: string): string {
  const trimmed = p.trim();
  if (trimmed === '/') return '/';
  return trimmed.replace(/\/+$/, '');
}

function matchSessionByCwd(cwd: string | undefined, sessions: SessionHint[] | undefined): SessionHint | undefined {
  if (!cwd || !sessions?.length) return undefined;
  const target = normalizeDirPath(cwd);
  if (!target) return undefined;

  let best: SessionHint | undefined;
  let bestLen = -1;
  for (const session of sessions) {
    if (!session.cwd) continue;
    const sCwd = normalizeDirPath(session.cwd);
    if (!sCwd) continue;
    if (target === sCwd) return session;
    if (sCwd !== '/' && target.startsWith(`${sCwd}/`) && sCwd.length > bestLen) {
      best = session;
      bestLen = sCwd.length;
    }
  }
  return best;
}

function enrichWithSessions(ports: InternalPort[], sessions?: SessionHint[]): InternalPort[] {
  if (!sessions?.length) return ports;
  return ports.map((p) => {
    if (p.sessionId) return p;
    const matched = matchSessionByCwd(p.cwd, sessions);
    return matched ? { ...p, sessionId: matched.id, sessionTitle: matched.title } : p;
  });
}

/**
 * Discovers active loopback TCP listeners owned by the current user via read-only `lsof`.
 * Filters out non-loopback-only listeners, privileged ports, and denylisted Superspace ports.
 */
export async function discoverLoopbackPorts(opts: DiscoverPortsOptions = {}): Promise<InternalPort[]> {
  const runner = opts.lsofRunner ?? defaultLsofRunner;
  const denied = new Set<number>(opts.deniedPorts ?? []);
  const uid = opts.uid ?? process.getuid?.();

  // `-a` ANDs `-iTCP` with `-u <uid>` so macOS returns only this user's listening TCP sockets.
  const scanArgs =
    uid !== undefined
      ? ['-nP', '-a', '-iTCP', '-sTCP:LISTEN', '-u', String(uid), '-F', 'pcn']
      : ['-nP', '-iTCP', '-sTCP:LISTEN', '-F', 'pcn'];

  let scanOutput = '';
  try {
    scanOutput = await runner(scanArgs, LSOF_SCAN_TIMEOUT_MS);
  } catch {
    return [];
  }

  const ports = parseLsofListeners(scanOutput, denied);
  if (ports.length === 0) return [];

  if (opts.enrichCwd !== false) {
    const pids = [...new Set(ports.map((p) => p.pid))];
    if (pids.length > 0) {
      try {
        const cwdOutput = await runner(['-nP', '-a', '-p', pids.join(','), '-d', 'cwd', '-Fn'], LSOF_CWD_TIMEOUT_MS);
        const cwds = parseLsofCwds(cwdOutput);
        for (const entry of ports) {
          const cwd = cwds.get(entry.pid);
          if (cwd) entry.cwd = cwd;
        }
      } catch {
        // CWD enrichment is best-effort and failure-safe.
      }
    }
  }

  return enrichWithSessions(ports, opts.sessions);
}

// ---- Tailscale Serve preview detection -----------------------------------------------

function defaultTailscaleJsonRunner(bin: string): TailscaleJsonRunner {
  return (args, timeoutMs) =>
    new Promise((resolve, reject) => {
      // macOS Tailscale.app checks TERM to distinguish CLI invocations from GUI launches.
      const env = process.env.TERM ? process.env : { ...process.env, TERM: 'dumb' };
      execFile(bin, args, { env, timeout: timeoutMs, maxBuffer: 2 * 1024 * 1024 }, (err, stdout) => {
        if (err) return reject(err);
        try {
          resolve(JSON.parse(stdout));
        } catch (parseErr) {
          reject(parseErr);
        }
      });
    });
}

const tailnetServeCache = new Map<string, { value: { configured: boolean; setupHint: string }; at: number }>();

/** Parses `tailscale serve status --json` output to verify HTTPS preview proxy routing (and no Funnel). */
export function isTailnetServeConfigured(status: unknown, previewPublicPort: number, previewServePort: number): boolean {
  if (!status || typeof status !== 'object') return false;
  const cfg = status as {
    TCP?: Record<string, { HTTPS?: boolean }>;
    Web?: Record<string, { Handlers?: Record<string, { Proxy?: string }> }>;
    AllowFunnel?: Record<string, boolean>;
  };

  if (cfg.TCP?.[String(previewPublicPort)]?.HTTPS !== true) return false;
  if (!cfg.Web || typeof cfg.Web !== 'object') return false;

  const expectedTargets = new Set([
    `http://127.0.0.1:${previewServePort}`,
    `http://127.0.0.1:${previewServePort}/`,
    `http://localhost:${previewServePort}`,
    `http://localhost:${previewServePort}/`,
  ]);

  const portSuffix = `:${previewPublicPort}`;
  for (const [hostPort, webEntry] of Object.entries(cfg.Web)) {
    if (!hostPort.endsWith(portSuffix)) continue;
    // Never accept Tailscale Funnel (public internet exposure violates AGENTS.md).
    if (cfg.AllowFunnel?.[hostPort] === true) continue;
    const proxy = webEntry?.Handlers?.['/']?.Proxy;
    if (typeof proxy === 'string' && expectedTargets.has(proxy.trim())) {
      return true;
    }
  }

  return false;
}

/**
 * Checks whether Tailscale Serve is configured to expose HTTPS on `previewPublicPort`
 * forwarding to `http://127.0.0.1:<previewServePort>`.
 */
export async function checkTailnetPreviewConfigured(
  previewPublicPort = DEFAULT_TAILNET_PREVIEW_PORT,
  previewServePort = 4320,
  tailscaleRun?: TailscaleJsonRunner,
  opts?: { force?: boolean },
): Promise<{ configured: boolean; setupHint: string }> {
  const bin = tailscaleBin();
  const displayBin = bin ?? 'tailscale';
  const setupHint = `${displayBin} serve --bg --https=${previewPublicPort} http://127.0.0.1:${previewServePort}`;
  const cacheKey = `${previewPublicPort}:${previewServePort}`;

  if (!tailscaleRun && !opts?.force) {
    const cached = tailnetServeCache.get(cacheKey);
    if (cached && Date.now() - cached.at < TAILSCALE_SERVE_CACHE_MS) {
      return cached.value;
    }
  }

  const run = tailscaleRun ?? (bin ? defaultTailscaleJsonRunner(bin) : undefined);
  if (!run) {
    return { configured: false, setupHint };
  }

  let configured = false;
  try {
    const json = await run(['serve', 'status', '--json'], TAILSCALE_SERVE_TIMEOUT_MS);
    configured = isTailnetServeConfigured(json, previewPublicPort, previewServePort);
  } catch {
    configured = false;
  }

  const value = { configured, setupHint };
  if (!tailscaleRun) {
    tailnetServeCache.set(cacheKey, { value, at: Date.now() });
  }
  return value;
}

// ---- HTTP & CSP header hardening helpers ---------------------------------------------

const STRIPPED_REQUEST_HEADERS = new Set([
  'x-superspace-key',
  'tailscale-user-login',
  'tailscale-user-name',
  'tailscale-user-profile-pic',
  'tailscale-caps',
  'x-forwarded-for',
  'x-forwarded-host',
  'x-forwarded-proto',
  'forwarded',
  'proxy-authorization',
  'proxy-connection',
  'keep-alive',
  'host',
]);

/** Strips any upstream `frame-ancestors` directive across all CSP policies and appends Superspace's own. */
export function rewriteCspFrameAncestors(existing: string | string[] | undefined, frameAncestors: string): string {
  const rewritePolicy = (policy: string): string => {
    const kept = policy
      .split(';')
      .map((part) => part.trim())
      .filter((part) => {
        if (!part) return false;
        const name = part.split(/\s+/, 1)[0]?.toLowerCase();
        return name !== 'frame-ancestors';
      });
    kept.push(`frame-ancestors ${frameAncestors}`);
    return kept.join('; ');
  };

  const rawHeaders = Array.isArray(existing) ? existing : typeof existing === 'string' ? [existing] : [];
  // CSP3 allows multiple comma-separated policies within a single header; rewrite every one.
  const policies = rawHeaders
    .flatMap((hdr) => hdr.split(','))
    .map((p) => p.trim())
    .filter((p) => p.length > 0);

  if (policies.length === 0) {
    return `frame-ancestors ${frameAncestors}`;
  }
  return policies.map(rewritePolicy).join(', ');
}

/** Rewrites loopback absolute redirects targeting the active dev server to proxy-relative paths. */
export function rewriteLocationHeader(location: string, targetPort: number): string {
  try {
    const parsed = new URL(location);
    if (parsed.protocol !== 'http:') return location;
    if (parsed.port !== String(targetPort)) return location;
    const host = parsed.hostname.toLowerCase();
    if (host !== 'localhost' && host !== '127.0.0.1' && host !== '[::1]') return location;
    const path = parsed.pathname || '/';
    // Never turn an upstream redirect into a scheme-relative `//...` redirect.
    const safePath = path.startsWith('//') ? `/${path.replace(/^\/+/, '')}` : path;
    return `${safePath}${parsed.search}${parsed.hash}`;
  } catch {
    return location;
  }
}

/** Strips any `Domain=...` attribute from a Set-Cookie header so local cookies stay host-only to one activation origin. */
export function stripSetCookieDomain(cookieHeader: string | string[]): string | string[] {
  const cleanOne = (raw: string): string =>
    raw
      .split(';')
      .filter((part, idx) => idx === 0 || !/^domain\s*=/i.test(part.trim()))
      .join(';');
  return Array.isArray(cookieHeader) ? cookieHeader.map(cleanOne) : cleanOne(cookieHeader);
}

function refererOriginOf(referer: string | undefined): string | undefined {
  if (!referer) return undefined;
  try {
    const parsed = new URL(referer);
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') return undefined;
    return parsed.origin.toLowerCase();
  } catch {
    return undefined;
  }
}

/**
 * Centralized Fetch Metadata + Origin CSRF, Service Worker, and iframe-embedding gate for all proxied HTTP requests.
 * - Always blocks Service Worker / Shared Worker registrations (`sec-fetch-dest`).
 * - On Tailnet, blocks standalone top-level tabs (`sec-fetch-dest: document`) so every remote
 *   preview runs strictly inside Superspace's managed PreviewPane iframe lifecycle.
 * - On cross-site `iframe` navigations, requires `Referer` origin to match Superspace's own origin
 *   so opaque `srcdoc` interactive artifacts (which have `null` origin and `no-referrer`) can
 *   never self-navigate to the preview proxy.
 * - Blocks cross-site unsafe mutations (`POST`/`PUT`/`PATCH`/`DELETE`) unless `Origin` matches
 *   `expectedOrigin` and `Sec-Fetch-Site` (when sent) is `'same-origin'`.
 */
export function checkHttpProxyGate(
  req: IncomingMessage,
  expectedOrigin: string,
  opts?: { mode?: 'local' | 'tailnet'; allowedIframeReferers?: ReadonlySet<string> },
): { ok: true } | { ok: false; status: number; message: string; why: string } {
  const method = (req.method ?? 'GET').toUpperCase();
  const mode = opts?.mode ?? 'local';
  const fetchDest = typeof req.headers['sec-fetch-dest'] === 'string' ? req.headers['sec-fetch-dest'].trim().toLowerCase() : '';
  const fetchSite = typeof req.headers['sec-fetch-site'] === 'string' ? req.headers['sec-fetch-site'].trim().toLowerCase() : '';
  const fetchMode = typeof req.headers['sec-fetch-mode'] === 'string' ? req.headers['sec-fetch-mode'].trim().toLowerCase() : '';
  const origin = typeof req.headers.origin === 'string' ? req.headers.origin.trim().toLowerCase() : '';
  const refererOrigin = refererOriginOf(typeof req.headers.referer === 'string' ? req.headers.referer : undefined);
  const expectedLower = expectedOrigin.toLowerCase();

  if (BLOCKED_WORKER_DESTS.has(fetchDest)) {
    return { ok: false, status: 403, message: 'Service workers are disabled in live previews.', why: 'blocked worker dest' };
  }

  // On Tailnet (:8443), disallow standalone browser tabs so no untracked document survives target switches.
  if (mode === 'tailnet' && fetchDest === 'document') {
    return { ok: false, status: 403, message: 'Remote previews must be viewed inside Superspace.', why: 'tailnet standalone document blocked' };
  }

  if (SAFE_HTTP_METHODS.has(method)) {
    if (origin && origin !== expectedLower) {
      return { ok: false, status: 403, message: 'Cross-origin preview requests are forbidden.', why: 'cross-origin safe request' };
    }
    if (fetchSite === 'cross-site') {
      const isIframeNav = fetchMode === 'navigate' && fetchDest === 'iframe';
      const isLocalDocNav = mode === 'local' && fetchMode === 'navigate' && fetchDest === 'document';
      if (isIframeNav) {
        // Require Superspace's own Referer origin so opaque srcdoc frames (no-referrer) cannot navigate here.
        if (opts?.allowedIframeReferers && (!refererOrigin || !opts.allowedIframeReferers.has(refererOrigin))) {
          return { ok: false, status: 403, message: 'Untrusted iframe navigation rejected.', why: 'missing or untrusted iframe referer' };
        }
        return { ok: true };
      }
      if (!isLocalDocNav) {
        return { ok: false, status: 403, message: 'Cross-site subresource requests are forbidden.', why: 'cross-site subresource' };
      }
    }
    return { ok: true };
  }

  // State-changing / unsafe HTTP methods: require explicit same-origin intent.
  if (!origin && !fetchSite) {
    return { ok: false, status: 403, message: 'Cross-site mutation rejected (missing origin).', why: 'missing origin on unsafe method' };
  }
  if (origin && origin !== expectedLower) {
    return { ok: false, status: 403, message: 'Cross-site mutation rejected.', why: 'mismatched origin on unsafe method' };
  }
  if (fetchSite && fetchSite !== 'same-origin') {
    return { ok: false, status: 403, message: 'Cross-site mutation rejected.', why: 'cross-site fetch-site on unsafe method' };
  }
  return { ok: true };
}

function buildUpstreamHttpHeaders(
  incoming: IncomingHttpHeaders,
  targetPort: number,
  mode: 'local' | 'tailnet',
  superspaceReferers?: ReadonlySet<string>,
): OutgoingHttpHeaders {
  const out: OutgoingHttpHeaders = {};
  const connectionTokens = new Set<string>();
  const conn = incoming.connection;
  if (typeof conn === 'string') {
    for (const token of conn.split(',')) {
      const t = token.trim().toLowerCase();
      if (t) connectionTokens.add(t);
    }
  }

  for (const [rawKey, value] of Object.entries(incoming)) {
    if (value === undefined) continue;
    const key = rawKey.toLowerCase();
    if (STRIPPED_REQUEST_HEADERS.has(key)) continue;
    if (mode === 'tailnet' && key === 'cookie') continue;
    if (key === 'referer' && typeof value === 'string' && superspaceReferers) {
      const refOrigin = refererOriginOf(value);
      if (refOrigin && superspaceReferers.has(refOrigin)) continue;
    }
    if (key === 'upgrade' || key === 'connection') continue;
    if (connectionTokens.has(key) && key !== 'content-length' && key !== 'transfer-encoding') continue;
    out[rawKey] = value;
  }

  out.host = `localhost:${targetPort}`;
  return out;
}

function buildClientResponseHeaders(
  upstreamHeaders: IncomingHttpHeaders,
  targetPort: number,
  frameAncestors: string,
  mode: 'local' | 'tailnet',
): OutgoingHttpHeaders {
  const out: OutgoingHttpHeaders = {};
  let existingCsp: string | string[] | undefined;

  for (const [rawKey, value] of Object.entries(upstreamHeaders)) {
    if (value === undefined) continue;
    const key = rawKey.toLowerCase();
    if (key === 'x-frame-options' || key === 'service-worker-allowed') continue;
    if (key === 'set-cookie') {
      // Tailnet shares hostname across :443 and :8443 -> strip Set-Cookie completely (RFC 6265 §8.5).
      // Local uses per-activation p<gen>-<port>.localhost -> strip Domain= so cookies stay host-only.
      if (mode === 'tailnet') continue;
      out['set-cookie'] = stripSetCookieDomain(value);
      continue;
    }
    if (key === 'content-security-policy') {
      existingCsp = value;
      continue;
    }
    if (key === 'referrer-policy' || key === 'x-superspace-preview-port' || key === 'permissions-policy') continue;
    if (key === 'connection' || key === 'keep-alive' || key === 'proxy-connection') continue;
    if (key === 'location' && typeof value === 'string') {
      out.location = rewriteLocationHeader(value, targetPort);
      continue;
    }
    out[rawKey] = value;
  }

  out['content-security-policy'] = rewriteCspFrameAncestors(existingCsp, frameAncestors);
  out['referrer-policy'] = 'no-referrer';
  out['permissions-policy'] = SANDBOX_PERMISSIONS_POLICY;
  out['x-superspace-preview-port'] = String(targetPort);
  return out;
}

function isSafeRequestUrl(url: string | undefined): url is string {
  return typeof url === 'string' && url.startsWith('/') && !/[\r\n\0]/.test(url);
}

function refuseHttp(res: ServerResponse, status: number, message: string): void {
  if (res.headersSent) {
    res.destroy();
    return;
  }
  res.writeHead(status, {
    'content-type': 'text/plain; charset=utf-8',
    'referrer-policy': 'no-referrer',
    'permissions-policy': SANDBOX_PERMISSIONS_POLICY,
    'cache-control': 'no-store',
  });
  res.end(message);
}

function rejectUpgrade(socket: Duplex, status: number, reason: string): void {
  if (socket.destroyed) return;
  try {
    socket.end(`HTTP/1.1 ${status} ${reason}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n`, () => {
      if (!socket.destroyed) socket.destroy();
    });
  } catch {
    socket.destroy();
  }
}

function toPublicPort(p: InternalPort): DetectedPort {
  return {
    port: p.port,
    pid: p.pid,
    command: p.command,
    ...(p.cwd ? { cwd: p.cwd } : {}),
    ...(p.sessionId ? { sessionId: p.sessionId } : {}),
    ...(p.sessionTitle ? { sessionTitle: p.sessionTitle } : {}),
  };
}

// ---- PreviewProxy --------------------------------------------------------------------

export class PreviewProxy {
  private readonly superspacePort: number;
  private readonly servePort?: number;
  private readonly requestedLocalPort: number;
  private readonly requestedServeProxyPort?: number;
  private readonly tailnetPublicPort: number;
  private readonly superspacePublicPort?: number;
  private readonly tailnet?: Tailnet;
  private readonly discoverPortsCustom?: () => Promise<InternalPort[]>;
  private readonly checkTailnetCustom?: () => Promise<{ configured: boolean; setupHint: string }>;
  private readonly extraDeniedPorts: number[];
  private readonly listenerCacheMs: number;

  private localServer?: Server;
  private localServerIpv6?: Server;
  private serveProxyServer?: Server;
  private boundLocalPort?: number;
  private boundServeProxyPort?: number;

  private activationGen = 0;
  private opSeq = 0;
  private activeTarget?: {
    port: number;
    dialHost: '127.0.0.1' | '::1';
    pid: number;
    command: string;
    gen: number;
    /** Local: 64-bit CSPRNG subdomain label `p<token>.localhost`. Tailnet: 128-bit single-use reset token. */
    token: string;
    /** Strictly separates local vs Tailnet activations so neither transport can access the other's target. */
    ownerVia: 'local' | 'tailnet';
    /** Tailscale device stable ID that activated this target (required when `ownerVia === 'tailnet'`). */
    ownerDeviceId?: string;
    /** Tailnet two-step Clear-Site-Data + HttpOnly capability cookie binding state machine. */
    tailnetPhase?: 'awaiting_reset' | 'awaiting_bind' | 'bound';
    /** Single-use Step 2 redirect token emitted only after Clear-Site-Data completes. */
    tailnetBindToken?: string;
    /** Secret per-activation HttpOnly cookie value verified on every Tailnet HTTP request & WS upgrade. */
    tailnetCookieToken?: string;
  };
  private listenerCache?: { at: number; ports: Map<number, InternalPort> };
  private inflightDiscover?: Promise<Map<number, InternalPort>>;
  private readonly activeSockets = new Set<Socket>();
  private readonly activeTunnels = new Set<Duplex>();
  private readonly upstreamAgent = new Agent({ keepAlive: true, maxSockets: 64 });

  constructor(opts: PreviewProxyOptions) {
    this.superspacePort = opts.superspacePort;
    this.servePort = opts.servePort;
    this.requestedLocalPort = opts.localPort ?? opts.superspacePort + 2;
    this.tailnetPublicPort = opts.tailnetPublicPort ?? DEFAULT_TAILNET_PREVIEW_PORT;
    this.superspacePublicPort = opts.superspacePublicPort;
    this.tailnet = opts.tailnet;
    this.discoverPortsCustom = opts.discoverPorts;
    this.checkTailnetCustom = opts.checkTailnetConfigured;
    this.extraDeniedPorts = opts.deniedPorts ?? [];
    this.listenerCacheMs = opts.listenerCacheMs ?? LISTENER_VERIFY_CACHE_MS;

    if ('serveProxyPort' in opts) {
      this.requestedServeProxyPort = opts.serveProxyPort && opts.serveProxyPort > 0 ? opts.serveProxyPort : undefined;
    } else if (opts.tailnet) {
      this.requestedServeProxyPort = opts.superspacePort + 3;
    }
  }

  get localPort(): number | undefined {
    return this.boundLocalPort;
  }

  get serveProxyPort(): number | undefined {
    return this.boundServeProxyPort;
  }

  get activePort(): number | undefined {
    return this.activeTarget?.port;
  }

  get activeGen(): number | undefined {
    return this.activeTarget?.gen;
  }

  /** Cryptographically unique per-activation loopback host (`p<hex>.localhost:<localPort>`). */
  localActivationHost(): string | undefined {
    if (!this.boundLocalPort || !this.activeTarget || this.activeTarget.ownerVia !== 'local') return undefined;
    return `p${this.activeTarget.token}.localhost:${this.boundLocalPort}`;
  }

  /** Immediately tears down all active WebSocket tunnels and keep-alive upstream connections. */
  private destroyActiveTunnels(): void {
    this.upstreamAgent.destroy();
    for (const sock of this.activeTunnels) {
      if (!sock.destroyed) sock.destroy();
    }
    this.activeTunnels.clear();
  }

  private deniedPorts(): Set<number> {
    const denied = new Set<number>([this.superspacePort, ...this.extraDeniedPorts]);
    if (this.servePort) denied.add(this.servePort);
    if (this.requestedLocalPort > 0) denied.add(this.requestedLocalPort);
    if (this.boundLocalPort) denied.add(this.boundLocalPort);
    if (this.requestedServeProxyPort && this.requestedServeProxyPort > 0) denied.add(this.requestedServeProxyPort);
    if (this.boundServeProxyPort) denied.add(this.boundServeProxyPort);
    return denied;
  }

  private async runDiscovery(sessions?: SessionHint[]): Promise<InternalPort[]> {
    const denied = this.deniedPorts();
    let ports: InternalPort[];
    if (this.discoverPortsCustom) {
      const raw = await this.discoverPortsCustom();
      ports = enrichWithSessions(
        raw.filter((p) => isValidPort(p.port) && !denied.has(p.port)),
        sessions,
      ).sort((a, b) => a.port - b.port);
    } else {
      ports = await discoverLoopbackPorts({ deniedPorts: denied, sessions });
    }
    const map = new Map<number, InternalPort>();
    for (const p of ports) map.set(p.port, p);
    this.listenerCache = { at: Date.now(), ports: map };
    return ports;
  }

  private async getVerifiedListener(port: number, forceFresh = false): Promise<InternalPort | undefined> {
    if (!isValidPort(port) || this.deniedPorts().has(port)) return undefined;
    if (!forceFresh && this.listenerCache && Date.now() - this.listenerCache.at < this.listenerCacheMs) {
      return this.listenerCache.ports.get(port);
    }
    if (!this.inflightDiscover) {
      this.inflightDiscover = this.runDiscovery()
        .then((ports) => {
          const map = new Map<number, InternalPort>();
          for (const p of ports) map.set(p.port, p);
          return map;
        })
        .finally(() => {
          this.inflightDiscover = undefined;
        });
    }
    const map = await this.inflightDiscover;
    return map.get(port);
  }

  private trackServerConnections(srv: Server): void {
    srv.on('connection', (sock: Socket) => {
      this.activeSockets.add(sock);
      sock.once('close', () => this.activeSockets.delete(sock));
    });
  }

  /** Starts the separate-origin local proxy server and (when configured) the Tailnet Serve proxy server. */
  async start(): Promise<void> {
    if (this.localServer) return;

    const localServer = createServer((req, res) => {
      void this.handleLocalRequest(req, res).catch((err) => {
        oplog('preview-local-error', { error: errorCode(err) });
        refuseHttp(res, 500, 'Internal error');
      });
    });
    this.trackServerConnections(localServer);
    localServer.on('upgrade', (req, socket, head) => {
      socket.on('error', () => {});
      void this.handleLocalUpgrade(req, socket, head).catch((err) => {
        oplog('preview-local-ws-error', { error: errorCode(err) });
        rejectUpgrade(socket, 500, 'Internal Server Error');
      });
    });

    await new Promise<void>((resolve, reject) => {
      localServer.once('error', reject);
      localServer.listen(this.requestedLocalPort, '127.0.0.1', () => {
        localServer.off('error', reject);
        resolve();
      });
    });
    this.localServer = localServer;
    this.boundLocalPort = (localServer.address() as AddressInfo).port;

    // Also bind ::1 on the exact same port so RFC 6761 `p<gen>-<port>.localhost` answers
    // instantaneously on both IPv6 and IPv4 loopback on macOS.
    const localIpv6 = createServer((req, res) => {
      void this.handleLocalRequest(req, res).catch((err) => {
        oplog('preview-local-error', { error: errorCode(err) });
        refuseHttp(res, 500, 'Internal error');
      });
    });
    this.trackServerConnections(localIpv6);
    localIpv6.on('upgrade', (req, socket, head) => {
      socket.on('error', () => {});
      void this.handleLocalUpgrade(req, socket, head).catch((err) => {
        oplog('preview-local-ws-error', { error: errorCode(err) });
        rejectUpgrade(socket, 500, 'Internal Server Error');
      });
    });
    await new Promise<void>((resolve) => {
      const onErr = () => {
        localIpv6.close();
        resolve();
      };
      localIpv6.once('error', onErr);
      localIpv6.listen(this.boundLocalPort, '::1', () => {
        localIpv6.off('error', onErr);
        this.localServerIpv6 = localIpv6;
        resolve();
      });
    });

    if (this.requestedServeProxyPort !== undefined) {
      const serveServer = createServer((req, res) => {
        void this.handleTailnetRequest(req, res).catch((err) => {
          oplog('preview-remote-error', { error: errorCode(err) });
          refuseHttp(res, 500, 'Internal error');
        });
      });
      this.trackServerConnections(serveServer);
      serveServer.on('upgrade', (req, socket, head) => {
        socket.on('error', () => {});
        void this.handleTailnetUpgrade(req, socket, head).catch((err) => {
          oplog('preview-remote-ws-error', { error: errorCode(err) });
          rejectUpgrade(socket, 500, 'Internal Server Error');
        });
      });

      try {
        await new Promise<void>((resolve, reject) => {
          serveServer.once('error', reject);
          serveServer.listen(this.requestedServeProxyPort, '127.0.0.1', () => {
            serveServer.off('error', reject);
            resolve();
          });
        });
      } catch (err) {
        await this.close();
        throw err;
      }
      this.serveProxyServer = serveServer;
      this.boundServeProxyPort = (serveServer.address() as AddressInfo).port;
    }
  }

  /** Closes all proxy listeners, upstream keep-alive sockets, and active WebSocket tunnels cleanly. */
  async close(): Promise<void> {
    this.upstreamAgent.destroy();
    for (const sock of this.activeSockets) {
      sock.destroy();
    }
    this.activeSockets.clear();

    const closeServer = (srv: Server | undefined): Promise<void> =>
      new Promise((resolve) => {
        if (!srv) return resolve();
        srv.close(() => resolve());
        srv.closeAllConnections?.();
      });

    const local = this.localServer;
    const localIpv6 = this.localServerIpv6;
    const serve = this.serveProxyServer;
    this.localServer = undefined;
    this.localServerIpv6 = undefined;
    this.serveProxyServer = undefined;
    this.boundLocalPort = undefined;
    this.boundServeProxyPort = undefined;

    await Promise.all([closeServer(local), closeServer(localIpv6), closeServer(serve)]);
  }

  /** Validates and activates a currently-listening loopback port owned by the current user. */
  async activate(
    port: number,
    opts?: { via?: 'local' | 'tailnet'; ownerDeviceId?: string },
  ): Promise<InternalPort & { gen: number; hostToken: string }> {
    if (!isValidPort(port)) {
      throw new DriveError(400, `Preview port must be an integer between ${MIN_PREVIEW_PORT} and ${MAX_PREVIEW_PORT}.`);
    }
    if (this.deniedPorts().has(port)) {
      throw new DriveError(403, `Port ${port} is reserved by Superspace and cannot be previewed.`);
    }
    const ownerVia: 'local' | 'tailnet' = opts?.via ?? (opts?.ownerDeviceId ? 'tailnet' : 'local');
    const ownerDeviceId = ownerVia === 'tailnet' ? opts?.ownerDeviceId : undefined;
    if (ownerVia === 'tailnet' && !ownerDeviceId) {
      throw new DriveError(403, 'Remote preview activation requires a verified Tailscale device identity.');
    }
    const op = ++this.opSeq;
    const ports = await this.runDiscovery();
    // Guard against concurrent deactivate() or newer activate() finishing while discovery awaited.
    if (this.opSeq !== op) {
      throw new DriveError(409, 'Preview activation was superseded or canceled.');
    }
    const match = ports.find((p) => p.port === port);
    if (!match) {
      throw new DriveError(404, `Port ${port} is not listening on localhost.`);
    }
    // Every explicit human activation terminates prior WebSocket tunnels and mints fresh cryptographic
    // tokens so any previously-bound browser, profile, or local/Tailnet origin is immediately revoked.
    this.destroyActiveTunnels();
    const gen = ++this.activationGen;
    if (ownerVia === 'tailnet') {
      const resetToken = randomBytes(16).toString('hex');
      const bindToken = randomBytes(16).toString('hex');
      const cookieToken = randomBytes(16).toString('hex');
      this.activeTarget = {
        port: match.port,
        dialHost: match.dialHost,
        pid: match.pid,
        command: match.command,
        gen,
        token: resetToken,
        ownerVia: 'tailnet',
        ownerDeviceId,
        tailnetPhase: 'awaiting_reset',
        tailnetBindToken: bindToken,
        tailnetCookieToken: cookieToken,
      };
      return { ...match, gen, hostToken: resetToken };
    }
    const token = randomBytes(8).toString('hex');
    this.activeTarget = {
      port: match.port,
      dialHost: match.dialHost,
      pid: match.pid,
      command: match.command,
      gen,
      token,
      ownerVia: 'local',
    };
    return { ...match, gen, hostToken: token };
  }

  /** Clears the active preview target, cancels pending activations, and terminates active WebSocket tunnels. */
  deactivate(): void {
    this.opSeq += 1;
    this.activationGen += 1;
    this.activeTarget = undefined;
    this.destroyActiveTunnels();
  }

  /** Returns the current live preview status and origin for either local or tailnet access. */
  async status(
    via: 'local' | 'tailnet',
    _requestHost: string,
    sessions?: SessionHint[],
    opts?: { callerDeviceId?: string; includeResetToken?: boolean },
  ): Promise<PreviewStatus> {
    const startGen = this.activationGen;
    const discovered = await this.runDiscovery(sessions);
    if (this.activationGen === startGen && this.activeTarget) {
      const stillAlive = discovered.find((p) => p.port === this.activeTarget?.port && p.pid === this.activeTarget?.pid);
      if (!stillAlive) {
        this.activationGen += 1;
        this.activeTarget = undefined;
        this.destroyActiveTunnels();
      }
    }
    const ports = discovered.map(toPublicPort);

    if (via === 'local') {
      if (!this.boundLocalPort) {
        return { enabled: false, ports };
      }
      const localOwned = this.activeTarget?.ownerVia === 'local' ? this.activeTarget : undefined;
      const activeHost = this.localActivationHost();
      return {
        enabled: true,
        ...(localOwned ? { activePort: localOwned.port, activeGen: localOwned.gen } : {}),
        ...(activeHost ? { origin: `http://${activeHost}` } : {}),
        ports,
      };
    }

    // Tailnet access: require a dedicated Tailscale Serve HTTPS port distinct from Superspace's own origin.
    const self = this.tailnet ? await this.tailnet.self() : undefined;
    const servePortForCheck = this.boundServeProxyPort ?? this.requestedServeProxyPort ?? this.superspacePort + 3;
    const check = this.checkTailnetCustom
      ? await this.checkTailnetCustom()
      : await checkTailnetPreviewConfigured(this.tailnetPublicPort, servePortForCheck);

    const superspacePort = this.superspacePublicPort ?? 443;
    const distinctOrigin = this.tailnetPublicPort !== superspacePort;
    const tailnetConfigured = Boolean(self && this.boundServeProxyPort && check.configured && distinctOrigin);

    const tailnetOwned =
      this.activeTarget?.ownerVia === 'tailnet' &&
      Boolean(opts?.callerDeviceId) &&
      this.activeTarget.ownerDeviceId === opts?.callerDeviceId
        ? this.activeTarget
        : undefined;

    if (tailnetConfigured && self) {
      return {
        enabled: true,
        ...(tailnetOwned
          ? {
              activePort: tailnetOwned.port,
              activeGen: tailnetOwned.gen,
              ...(opts?.includeResetToken ? { resetToken: tailnetOwned.token } : {}),
            }
          : {}),
        origin: `https://${self.dnsName}:${this.tailnetPublicPort}`,
        tailnetConfigured: true,
        ports,
      };
    }

    // Never fall back to Superspace's own origin when Tailnet preview port is not configured.
    return {
      enabled: Boolean(this.boundServeProxyPort),
      ...(tailnetOwned ? { activePort: tailnetOwned.port, activeGen: tailnetOwned.gen } : {}),
      tailnetConfigured: false,
      setupHint: check.setupHint,
      ports,
    };
  }

  // ---- Local server gates ------------------------------------------------------------

  private localFrameAncestors(): string {
    return `http://localhost:${this.superspacePort} http://127.0.0.1:${this.superspacePort}`;
  }

  private localSuperspaceReferers(): Set<string> {
    return new Set([`http://localhost:${this.superspacePort}`, `http://127.0.0.1:${this.superspacePort}`]);
  }

  private async handleLocalRequest(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const active = this.activeTarget;
    if (!active || !this.boundLocalPort) {
      return refuseHttp(res, 404, 'No active preview target.');
    }
    if (active.ownerVia !== 'local') {
      return refuseHttp(res, 403, 'Preview is currently bound to a remote Tailscale device. Re-connect locally.');
    }
    const expectedHost = `p${active.token}.localhost:${this.boundLocalPort}`;
    const host = (req.headers.host ?? '').toLowerCase();
    if (host !== expectedHost) {
      return refuseHttp(res, 403, 'Forbidden');
    }
    const expectedOrigin = `http://${expectedHost}`;
    const superspaceRefs = this.localSuperspaceReferers();
    const gate = checkHttpProxyGate(req, expectedOrigin, { mode: 'local', allowedIframeReferers: superspaceRefs });
    if (!gate.ok) {
      return refuseHttp(res, gate.status, gate.message);
    }
    if (!isSafeRequestUrl(req.url)) {
      return refuseHttp(res, 400, 'Bad Request');
    }
    await this.proxyHttpRequest(req, res, this.localFrameAncestors(), 'local', active.gen, superspaceRefs);
  }

  private async handleLocalUpgrade(req: IncomingMessage, socket: Duplex, head: Buffer): Promise<void> {
    const active = this.activeTarget;
    if (!active || !this.boundLocalPort) {
      return rejectUpgrade(socket, 404, 'Not Found');
    }
    if (active.ownerVia !== 'local') {
      return rejectUpgrade(socket, 403, 'Forbidden');
    }
    const expectedHost = `p${active.token}.localhost:${this.boundLocalPort}`;
    const expectedOrigin = `http://${expectedHost}`;
    const host = (req.headers.host ?? '').toLowerCase();
    if (host !== expectedHost) {
      return rejectUpgrade(socket, 403, 'Forbidden');
    }
    const origin = (req.headers.origin ?? '').toLowerCase();
    if (origin !== expectedOrigin) {
      return rejectUpgrade(socket, 403, 'Forbidden');
    }
    if (req.method !== 'GET' || !isSafeRequestUrl(req.url) || req.headers.upgrade?.toLowerCase() !== 'websocket') {
      return rejectUpgrade(socket, 400, 'Bad Request');
    }
    await this.proxyWebSocketUpgrade(req, socket, head, 'local', active.gen);
  }

  // ---- Tailnet Serve server gates ----------------------------------------------------

  private hasValidTailnetCapabilityCookie(req: IncomingMessage, expectedCookieToken: string | undefined): boolean {
    if (!expectedCookieToken) return false;
    const actual = readUniqueCookie(req.headers.cookie, TAILNET_COOKIE_NAME);
    return safeTokenEqual(actual, expectedCookieToken);
  }

  private sanitizeTailnetNextPath(port: number, rawNext: string | null): string {
    try {
      const candidate = validatePreviewTarget({ port, path: rawNext ?? '/' }).path ?? '/';
      if (
        candidate === TAILNET_RESET_PATH ||
        candidate.startsWith(`${TAILNET_RESET_PATH}?`) ||
        candidate === TAILNET_BIND_PATH ||
        candidate.startsWith(`${TAILNET_BIND_PATH}?`)
      ) {
        return '/';
      }
      return candidate;
    } catch {
      return '/';
    }
  }

  private async verifyTailnetGate(
    req: IncomingMessage,
    requireOrigin: boolean,
  ): Promise<
    | { ok: true; frameAncestors: string; expectedOrigin: string; deviceId: string }
    | { ok: false; status: number; message: string; why: string; peer?: string }
  > {
    if (!this.tailnet) {
      return { ok: false, status: 503, message: 'Tailscale is not configured on the host.', why: 'tailnet not configured' };
    }
    const self = await this.tailnet.self();
    if (!self) {
      return { ok: false, status: 503, message: 'Tailscale is not running on the host.', why: 'tailscale not running' };
    }
    const expectedHost = `${self.dnsName}:${this.tailnetPublicPort}`;
    if (req.headers.host !== expectedHost) {
      return { ok: false, status: 403, message: 'Forbidden', why: 'unexpected host name' };
    }
    if (req.headers['tailscale-user-login'] !== self.owner) {
      return { ok: false, status: 403, message: 'Only the host owner’s devices can connect.', why: 'not the owner’s login' };
    }
    const ip = forwardedClient(req.headers['x-forwarded-for']);
    if (!ip) {
      return { ok: false, status: 403, message: 'Forbidden', why: 'no client address' };
    }
    const expectedOrigin = `https://${expectedHost}`;
    if (requireOrigin && req.headers.origin !== expectedOrigin) {
      return { ok: false, status: 403, message: 'Forbidden', why: 'unexpected websocket origin', peer: ip };
    }
    const answer = await this.tailnet.lookup(ip);
    if ('unavailable' in answer) {
      return { ok: false, status: 503, message: 'Could not check this device with Tailscale. Try again.', why: 'tailscale lookup unavailable', peer: ip };
    }
    if ('refused' in answer) {
      return { ok: false, status: 403, message: answer.refused, why: answer.refused, peer: ip };
    }
    const superspaceOrigin = this.superspacePublicPort
      ? `https://${self.dnsName}:${this.superspacePublicPort}`
      : `https://${self.dnsName}`;
    return { ok: true, frameAncestors: superspaceOrigin, expectedOrigin, deviceId: answer.device.id };
  }

  private async handleTailnetRequest(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const gate = await this.verifyTailnetGate(req, false);
    if (!gate.ok) {
      oplogThrottled('preview-remote-refused', `${gate.why}|${gate.peer}`, { status: gate.status, reason: gate.why, peer: gate.peer });
      return refuseHttp(res, gate.status, gate.message);
    }
    const superspaceRefs = new Set([gate.frameAncestors.toLowerCase()]);
    const csrfGate = checkHttpProxyGate(req, gate.expectedOrigin, { mode: 'tailnet', allowedIframeReferers: superspaceRefs });
    if (!csrfGate.ok) {
      oplogThrottled('preview-remote-refused', `${csrfGate.why}`, { status: csrfGate.status, reason: csrfGate.why });
      return refuseHttp(res, csrfGate.status, csrfGate.message);
    }
    if (!isSafeRequestUrl(req.url)) {
      return refuseHttp(res, 400, 'Bad Request');
    }

    const active = this.activeTarget;
    if (!active) {
      return refuseHttp(res, 404, 'No active preview target.');
    }
    // Reject local-only activations AND any remote device other than the activating Tailnet device.
    if (active.ownerVia !== 'tailnet' || !active.ownerDeviceId || gate.deviceId !== active.ownerDeviceId) {
      return refuseHttp(res, 403, 'Preview is currently bound to another device or local session. Re-connect from this browser.');
    }

    const fetchDest = typeof req.headers['sec-fetch-dest'] === 'string' ? req.headers['sec-fetch-dest'].trim().toLowerCase() : '';

    // Step 1 of Tailnet activation handshake: verifies single-use resetToken, emits Clear-Site-Data
    // to wipe previous target's cache/cookies/storage/executionContexts, and redirects to Step 2.
    if (req.method === 'GET' && (req.url === TAILNET_RESET_PATH || req.url.startsWith(`${TAILNET_RESET_PATH}?`))) {
      if (fetchDest && fetchDest !== 'iframe') {
        return refuseHttp(res, 403, 'Preview activation must occur inside Superspace.');
      }
      const parsed = new URL(req.url, 'http://preview');
      const token = parsed.searchParams.get('token') ?? undefined;
      const safeNext = this.sanitizeTailnetNextPath(active.port, parsed.searchParams.get('next'));

      if (active.tailnetPhase === 'awaiting_reset' && safeTokenEqual(token, active.token) && active.tailnetBindToken) {
        active.tailnetPhase = 'awaiting_bind';
        const bindLocation = `${TAILNET_BIND_PATH}?token=${encodeURIComponent(active.tailnetBindToken)}&next=${encodeURIComponent(safeNext)}`;
        res.writeHead(302, {
          location: bindLocation,
          'clear-site-data': '"cache", "cookies", "storage", "executionContexts"',
          'cache-control': 'no-store',
          'content-security-policy': `frame-ancestors ${gate.frameAncestors}`,
          'referrer-policy': 'origin',
        });
        res.end();
        return;
      }

      // Already bound in this exact browser (e.g. path change or Reload in PreviewPane): redirect
      // cleanly without resetting, strictly requiring the verified per-browser HttpOnly cookie.
      if (
        active.tailnetPhase === 'bound' &&
        safeTokenEqual(token, active.token) &&
        this.hasValidTailnetCapabilityCookie(req, active.tailnetCookieToken)
      ) {
        res.writeHead(302, {
          location: safeNext,
          'cache-control': 'no-store',
          'content-security-policy': `frame-ancestors ${gate.frameAncestors}`,
          'referrer-policy': 'no-referrer',
        });
        res.end();
        return;
      }

      return refuseHttp(res, 409, 'Preview activation changed. Reload to connect.');
    }

    // Step 2 of Tailnet activation handshake: verifies single-use bindToken after Clear-Site-Data,
    // binds this specific browser profile with an HttpOnly Secure SameSite=Strict capability cookie,
    // and redirects to the requested target path.
    if (req.method === 'GET' && (req.url === TAILNET_BIND_PATH || req.url.startsWith(`${TAILNET_BIND_PATH}?`))) {
      if (fetchDest && fetchDest !== 'iframe') {
        return refuseHttp(res, 403, 'Preview binding must occur inside Superspace.');
      }
      const parsed = new URL(req.url, 'http://preview');
      const token = parsed.searchParams.get('token') ?? undefined;
      if (
        active.tailnetPhase !== 'awaiting_bind' ||
        !active.tailnetBindToken ||
        !active.tailnetCookieToken ||
        !safeTokenEqual(token, active.tailnetBindToken)
      ) {
        return refuseHttp(res, 409, 'Preview activation changed. Reload to connect.');
      }
      const safeNext = this.sanitizeTailnetNextPath(active.port, parsed.searchParams.get('next'));
      active.tailnetPhase = 'bound';
      active.tailnetBindToken = undefined;
      res.writeHead(302, {
        location: safeNext,
        'set-cookie': `${TAILNET_COOKIE_NAME}=${active.tailnetCookieToken}; HttpOnly; Secure; SameSite=Strict; Path=/`,
        'cache-control': 'no-store',
        'content-security-policy': `frame-ancestors ${gate.frameAncestors}`,
        'referrer-policy': 'no-referrer',
      });
      res.end();
      return;
    }

    // Require completed two-step binding AND per-browser capability cookie on every Tailnet request
    // so another browser/profile on the same device can never access the replacement target.
    if (active.tailnetPhase !== 'bound') {
      return refuseHttp(res, 409, 'Preview activation reset pending. Reload preview to connect.');
    }
    if (!this.hasValidTailnetCapabilityCookie(req, active.tailnetCookieToken)) {
      return refuseHttp(res, 403, 'Preview session is bound to another browser. Re-connect from this browser.');
    }

    await this.proxyHttpRequest(req, res, gate.frameAncestors, 'tailnet', active.gen, superspaceRefs);
  }

  private async handleTailnetUpgrade(req: IncomingMessage, socket: Duplex, head: Buffer): Promise<void> {
    const gate = await this.verifyTailnetGate(req, true);
    if (!gate.ok) {
      oplogThrottled('preview-remote-refused', `${gate.why}|${gate.peer}`, { status: gate.status, reason: gate.why, peer: gate.peer });
      return rejectUpgrade(socket, gate.status, gate.status === 503 ? 'Service Unavailable' : 'Forbidden');
    }
    if (req.method !== 'GET' || !isSafeRequestUrl(req.url) || req.headers.upgrade?.toLowerCase() !== 'websocket') {
      return rejectUpgrade(socket, 400, 'Bad Request');
    }
    const active = this.activeTarget;
    if (!active) {
      return rejectUpgrade(socket, 404, 'Not Found');
    }
    if (active.ownerVia !== 'tailnet' || !active.ownerDeviceId || gate.deviceId !== active.ownerDeviceId) {
      return rejectUpgrade(socket, 403, 'Forbidden');
    }
    if (active.tailnetPhase !== 'bound') {
      return rejectUpgrade(socket, 409, 'Conflict');
    }
    if (!this.hasValidTailnetCapabilityCookie(req, active.tailnetCookieToken)) {
      return rejectUpgrade(socket, 403, 'Forbidden');
    }
    await this.proxyWebSocketUpgrade(req, socket, head, 'tailnet', active.gen);
  }

  // ---- Verified HTTP & WebSocket upstream proxying -----------------------------------

  /**
   * Re-verifies that the expected activation generation and listener PID are still active,
   * loopback-bound, and owned by the current OS user. Note: OS TCP sockets retain a small
   * kernel check-then-connect window between `lsof` inspection and `connect()`, minimized by
   * PID pinning, short cache TTL, and forcing fresh discovery on unsafe HTTP mutations & WS upgrades.
   */
  private async resolveActiveTarget(
    expectedGen: number,
    forceFresh: boolean,
  ): Promise<{ port: number; dialHost: '127.0.0.1' | '::1'; pid: number; gen: number } | { status: number; message: string }> {
    const current = this.activeTarget;
    if (!current || current.gen !== expectedGen || this.activationGen !== expectedGen) {
      return { status: 404, message: 'No active preview target.' };
    }
    if (this.deniedPorts().has(current.port)) {
      if (this.activationGen === expectedGen) {
        this.activationGen += 1;
        this.activeTarget = undefined;
      }
      return { status: 403, message: 'Preview target port is reserved.' };
    }
    const verified = await this.getVerifiedListener(current.port, forceFresh);
    // Guard against concurrent deactivate() or activate(otherPort) while discovery was awaiting.
    if (this.activationGen !== expectedGen || !this.activeTarget || this.activeTarget.gen !== expectedGen) {
      return { status: 503, message: 'Preview target changed.' };
    }
    if (!verified || verified.pid !== current.pid) {
      this.activationGen += 1;
      this.activeTarget = undefined;
      this.destroyActiveTunnels();
      return {
        status: 503,
        message: verified
          ? `Process on port ${current.port} changed (PID ${current.pid} -> ${verified.pid}). Re-activate to connect.`
          : `Preview target port ${current.port} is no longer listening.`,
      };
    }
    this.activeTarget = { ...current, dialHost: verified.dialHost };
    return this.activeTarget;
  }

  private async proxyHttpRequest(
    req: IncomingMessage,
    res: ServerResponse,
    frameAncestors: string,
    mode: 'local' | 'tailnet',
    expectedGen: number,
    superspaceReferers?: ReadonlySet<string>,
  ): Promise<void> {
    const method = (req.method ?? 'GET').toUpperCase();
    const target = await this.resolveActiveTarget(expectedGen, !SAFE_HTTP_METHODS.has(method));
    if ('status' in target) {
      return refuseHttp(res, target.status, target.message);
    }

    const upstreamHeaders = buildUpstreamHttpHeaders(req.headers, target.port, mode, superspaceReferers);
    const upstreamReq = httpRequest(
      {
        host: target.dialHost,
        port: target.port,
        method: req.method,
        path: req.url,
        headers: upstreamHeaders,
        agent: this.upstreamAgent,
      },
      (upstreamRes) => {
        const headers = buildClientResponseHeaders(upstreamRes.headers, target.port, frameAncestors, mode);
        res.writeHead(upstreamRes.statusCode ?? 502, upstreamRes.statusMessage, headers);
        upstreamRes.pipe(res);
        upstreamRes.on('error', () => {
          if (!res.writableEnded) res.destroy();
        });
      },
    );

    upstreamReq.on('error', (err: NodeJS.ErrnoException) => {
      if (err.code === 'ECONNREFUSED') {
        this.listenerCache = undefined;
        refuseHttp(res, 503, `Preview target port ${target.port} refused the connection.`);
      } else {
        refuseHttp(res, 502, 'Preview upstream error.');
      }
    });

    const onClientAbort = () => {
      if (!upstreamReq.destroyed) upstreamReq.destroy();
    };
    req.once('aborted', onClientAbort);
    res.once('close', () => {
      if (!res.writableEnded && !upstreamReq.destroyed) upstreamReq.destroy();
    });

    req.pipe(upstreamReq);
  }

  private async proxyWebSocketUpgrade(
    req: IncomingMessage,
    clientSocket: Duplex,
    head: Buffer,
    mode: 'local' | 'tailnet',
    expectedGen: number,
  ): Promise<void> {
    const target = await this.resolveActiveTarget(expectedGen, true);
    if ('status' in target) {
      return rejectUpgrade(clientSocket, target.status, target.status === 404 ? 'Not Found' : 'Service Unavailable');
    }

    const headerLines: string[] = [`GET ${req.url} HTTP/1.1`];
    for (let i = 0; i < req.rawHeaders.length; i += 2) {
      const name = req.rawHeaders[i];
      const value = req.rawHeaders[i + 1] ?? '';
      const lower = name.toLowerCase();
      if (STRIPPED_REQUEST_HEADERS.has(lower) || lower === 'origin') continue;
      if (mode === 'tailnet' && lower === 'cookie') continue;
      if (/[\r\n]/.test(name) || /[\r\n]/.test(value)) {
        return rejectUpgrade(clientSocket, 400, 'Bad Request');
      }
      headerLines.push(`${name}: ${value}`);
    }
    headerLines.push(`Host: localhost:${target.port}`);
    headerLines.push(`Origin: http://localhost:${target.port}`);
    headerLines.push('', '');
    const rawUpgrade = Buffer.from(headerLines.join('\r\n'), 'latin1');

    const upstream = netConnect({ host: target.dialHost, port: target.port });
    this.activeSockets.add(upstream);
    this.activeTunnels.add(upstream);
    this.activeTunnels.add(clientSocket);
    if ('destroy' in clientSocket) {
      this.activeSockets.add(clientSocket as Socket);
    }

    let connected = false;
    const connectTimer = setTimeout(() => {
      if (!connected) {
        upstream.destroy();
        rejectUpgrade(clientSocket, 504, 'Gateway Timeout');
      }
    }, UPSTREAM_CONNECT_TIMEOUT_MS);

    const cleanup = () => {
      clearTimeout(connectTimer);
      this.activeSockets.delete(upstream);
      this.activeSockets.delete(clientSocket as Socket);
      this.activeTunnels.delete(upstream);
      this.activeTunnels.delete(clientSocket);
      if (!upstream.destroyed) upstream.destroy();
      if (!clientSocket.destroyed) clientSocket.destroy();
    };

    const MAX_WS_RESP_HEADER_BYTES = 16 * 1024;
    const HEADER_END = Buffer.from('\r\n\r\n', 'latin1');

    upstream.once('connect', () => {
      connected = true;
      clearTimeout(connectTimer);
      if (clientSocket.destroyed || this.activationGen !== expectedGen) {
        cleanup();
        return;
      }
      upstream.write(rawUpgrade);
      if (head.length > 0) {
        upstream.write(head);
      }

      // Buffer and sanitize the upstream HTTP 101 response header block before piping raw WS frames
      // so upstream `Set-Cookie` (Tailnet) / `Domain=` (local) / `Service-Worker-Allowed` cannot bypass filtering.
      const HTTP_TOKEN_RE = /^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/;
      let respBuf: Buffer = Buffer.alloc(0);
      const onHandshakeChunk = (chunk: Buffer) => {
        respBuf = respBuf.length ? Buffer.concat([respBuf, chunk]) : chunk;
        const endIdx = respBuf.indexOf(HEADER_END);
        if (endIdx === -1) {
          if (respBuf.length > MAX_WS_RESP_HEADER_BYTES) {
            upstream.off('data', onHandshakeChunk);
            rejectUpgrade(clientSocket, 502, 'Bad Gateway');
            cleanup();
          }
          return;
        }
        upstream.off('data', onHandshakeChunk);
        if (endIdx > MAX_WS_RESP_HEADER_BYTES) {
          rejectUpgrade(clientSocket, 502, 'Bad Gateway');
          cleanup();
          return;
        }
        const headerBlock = respBuf.subarray(0, endIdx).toString('latin1');
        const remainder = respBuf.subarray(endIdx + 4);
        const lines = headerBlock.split('\r\n');
        const statusLine = lines[0] ?? '';
        if (!/^HTTP\/1\.[01] \d{3}(?: [^\r\n\0]*)?$/.test(statusLine)) {
          rejectUpgrade(clientSocket, 502, 'Bad Gateway');
          cleanup();
          return;
        }
        const sanitizedLines: string[] = [statusLine];
        for (let i = 1; i < lines.length; i++) {
          const line = lines[i]!;
          // Reject bare LF, bare CR, or NUL bytes inside any header line (blocks Chromium LF header splitting).
          if (/[\r\n\0]/.test(line)) {
            rejectUpgrade(clientSocket, 502, 'Bad Gateway');
            cleanup();
            return;
          }
          const colon = line.indexOf(':');
          if (colon <= 0) {
            rejectUpgrade(clientSocket, 502, 'Bad Gateway');
            cleanup();
            return;
          }
          const rawName = line.slice(0, colon);
          if (!HTTP_TOKEN_RE.test(rawName)) {
            rejectUpgrade(clientSocket, 502, 'Bad Gateway');
            cleanup();
            return;
          }
          const hName = rawName.toLowerCase();
          const hVal = line.slice(colon + 1).trim();
          if (hName === 'service-worker-allowed') continue;
          if (hName === 'set-cookie') {
            if (mode === 'tailnet') continue;
            const cleaned = stripSetCookieDomain(hVal) as string;
            sanitizedLines.push(`Set-Cookie: ${cleaned}`);
            continue;
          }
          sanitizedLines.push(`${rawName}: ${hVal}`);
        }
        sanitizedLines.push('', '');
        if (clientSocket.destroyed || this.activationGen !== expectedGen) {
          cleanup();
          return;
        }
        clientSocket.write(Buffer.from(sanitizedLines.join('\r\n'), 'latin1'));
        if (remainder.length > 0) {
          clientSocket.write(remainder);
        }
        upstream.pipe(clientSocket);
        clientSocket.pipe(upstream);
      };

      upstream.on('data', onHandshakeChunk);
    });

    upstream.on('error', () => {
      clearTimeout(connectTimer);
      if (!connected) {
        this.listenerCache = undefined;
        rejectUpgrade(clientSocket, 502, 'Bad Gateway');
      }
      cleanup();
    });
    upstream.on('close', cleanup);
    clientSocket.on('error', cleanup);
    clientSocket.on('close', cleanup);
  }
}
