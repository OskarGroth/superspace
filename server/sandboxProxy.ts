// Host-owned single-port loopback HTTP + SOCKS5 mux egress proxy (`127.0.0.1:0`).
//
// Security & reliability invariants:
// - Loopback only (`127.0.0.1`), zero MITM (opaque TCP tunneling after hostname policy check).
// - Per-session ephemeral authentication (`sessionId:token` or `sessionId/cmdId:token`) via
//   HTTP Proxy-Authorization Basic and RFC 1929 SOCKS5 username/password; strips proxy auth
//   headers before forwarding plain HTTP requests upstream.
// - Two-stage SSRF-hardened host & IP filtering:
//   1. Strict hostname canonicalization rejecting control chars, NULs, whitespace, and non-standard
//      inet_aton shorthands (integer/hex/octal/short-dotted IPs); `deniedDomains` always wins.
//   2. Post-DNS resolved-IP guard (`dns.lookup(..., { all: true })`) dialing the validated IP
//      directly to defeat DNS rebinding; blocks loopback, RFC1918, link-local / cloud metadata,
//      CGNAT, multicast, broadcast, unspecified, ULA, and IPv4-mapped/embedded IPv6 by default.
// - Live held-domain approval queue (`holdMode: 'hold' | 'deny'`) with per-session concurrency
//   cap, request coalescing per `(sessionId, host, port)`, timeout, and immediate abort on
//   `unregisterSession` / `close`.

import { createHash, randomUUID, timingSafeEqual } from 'node:crypto';
import { lookup as dnsLookup } from 'node:dns/promises';
import http, { type IncomingMessage, type ServerResponse } from 'node:http';
import net, { isIP, type Socket } from 'node:net';

export type HoldMode = 'hold' | 'deny';
export type ProxyProtocol = 'http-connect' | 'http' | 'socks5';
export type HeldDecisionScope = 'allow_once' | 'allow_session' | 'allow_project' | 'allow_global' | 'deny' | 'deny_always';

export type HeldDecision =
  | HeldDecisionScope
  | {
      decision: HeldDecisionScope;
      reason?: string;
    };

export interface SessionProxyPolicy {
  sessionId: string;
  token: string;
  projectKey?: string;
  allowedDomains: string[];
  deniedDomains?: string[];
  holdMode?: HoldMode;
  allowPrivateAddresses?: boolean;
  maxHeldRequests?: number;
  holdTimeoutMs?: number;
}

export interface SessionPolicyUpdate {
  allowedDomains?: string[];
  deniedDomains?: string[];
  holdMode?: HoldMode;
  allowPrivateAddresses?: boolean;
  maxHeldRequests?: number;
  holdTimeoutMs?: number;
  projectKey?: string;
}

export interface HeldDomainRequest {
  id: string;
  sessionId: string;
  cmdId?: string;
  projectKey?: string;
  host: string;
  port: number;
  protocol: ProxyProtocol;
  createdAt: number;
}

export interface HeldResolutionEvent {
  id: string;
  sessionId: string;
  host: string;
  port: number;
  decision: HeldDecisionScope | 'timeout' | 'aborted';
  reason?: string;
}

export interface PolicyScopeUpdate {
  scope: 'session' | 'project' | 'global';
  action: 'allow' | 'deny';
  host: string;
  port?: number;
  sessionId: string;
  projectKey?: string;
}

export interface BlockedConnectionEvent {
  sessionId?: string;
  cmdId?: string;
  host: string;
  port: number;
  protocol: ProxyProtocol;
  code: string;
  reason: string;
}

export interface DnsAddress {
  address: string;
  family: 4 | 6;
}

export type DnsLookupFn = (hostname: string) => Promise<DnsAddress[]>;

export interface SandboxProxyOptions {
  host?: string;
  port?: number;
  globalAllowedDomains?: string[];
  globalDeniedDomains?: string[];
  projectPolicies?: Record<string, { allowedDomains?: string[]; deniedDomains?: string[] }>;
  defaultMaxHeldPerSession?: number;
  defaultHoldTimeoutMs?: number;
  connectTimeoutMs?: number;
  lookup?: DnsLookupFn;
  onHeldRequest?: (req: HeldDomainRequest) => void;
  onHeldResolved?: (event: HeldResolutionEvent) => void;
  onPolicyUpdate?: (update: PolicyScopeUpdate) => void;
  onBlocked?: (event: BlockedConnectionEvent) => void;
}

export interface ProxyAddress {
  host: string;
  port: number;
}

export interface ProxySessionAuth {
  sessionId: string;
  token: string;
  cmdId?: string;
  includeSshHelper?: boolean;
  noProxyExtra?: string[];
}

export const DEFAULT_MAX_HELD_PER_SESSION = 8;
export const DEFAULT_HOLD_TIMEOUT_MS = 120_000;
export const DEFAULT_CONNECT_TIMEOUT_MS = 15_000;
const MUX_HANDSHAKE_TIMEOUT_MS = 10_000;

/** Common read-only package registries suitable as an opt-in starter allowlist. */
export const DEFAULT_STARTER_ALLOWED_DOMAINS: readonly string[] = [
  'registry.npmjs.org',
  'registry.yarnpkg.com',
  'nodejs.org',
  'deno.land',
  'jsr.io',
  'pypi.org',
  'files.pythonhosted.org',
  'crates.io',
  'static.crates.io',
  'index.crates.io',
  'static.rust-lang.org',
  'rubygems.org',
  'index.rubygems.org',
  'proxy.golang.org',
  'sum.golang.org',
  'hex.pm',
  'repo.hex.pm',
  'builds.hex.pm',
  'repo.maven.apache.org',
  'repo1.maven.org',
  'plugins.gradle.org',
  'services.gradle.org',
  'packagist.org',
  'repo.packagist.org',
  'api.nuget.org',
  'pub.dev',
  'formulae.brew.sh',
];

export type CanonicalHostResult =
  | { ok: true; host: string; isIp: boolean; ipFamily?: 4 | 6 }
  | { ok: false; reason: string };

function canonicalizeIpv6(ip: string): string | undefined {
  if (isIP(ip) !== 6) return undefined;
  try {
    const host = new URL(`http://[${ip}]/`).hostname;
    if (host.startsWith('[') && host.endsWith(']')) return host.slice(1, -1).toLowerCase();
  } catch {
    // Fall back to lowercase raw IPv6.
  }
  return ip.toLowerCase();
}
const NUMERIC_INET_ATON_LABEL = /^(?:0x[0-9a-f]+|\d+)$/i;
const STRICT_DECIMAL_OCTET = /^(?:0|[1-9]\d{0,2})$/;
const HOSTNAME_LABEL = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/;

/**
 * Canonicalizes a target hostname or IP literal and rejects malformed or ambiguous
 * representations (control chars, whitespace, NULs, zone IDs, non-standard inet_aton
 * integer/hex/octal/short-dotted IP shorthands).
 */
export function canonicalizeHost(raw: string): CanonicalHostResult {
  if (typeof raw !== 'string') return { ok: false, reason: 'host must be a string' };
  if (raw.length === 0 || raw.length > 255) return { ok: false, reason: 'invalid host length' };
  // Reject control characters, whitespace, credentials, path/query/fragment delimiters, and IPv6 zone IDs.
  // eslint-disable-next-line no-control-regex
  if (/[\x00-\x20\x7f@/?#\\:%]/u.test(raw)) {
    // Allow colons ONLY for IPv6 literals (bracketed or raw), still forbidding control/whitespace/zone %.
    // eslint-disable-next-line no-control-regex
    if (/[\x00-\x20\x7f@/?#\\%]/u.test(raw)) {
      return { ok: false, reason: 'host contains illegal characters' };
    }
  }

  let candidate = raw;
  if (candidate.startsWith('[') || candidate.endsWith(']')) {
    if (!candidate.startsWith('[') || !candidate.endsWith(']')) {
      return { ok: false, reason: 'malformed bracketed host' };
    }
    const inner = canonicalizeIpv6(candidate.slice(1, -1));
    if (!inner) return { ok: false, reason: 'bracketed host is not valid IPv6' };
    return { ok: true, host: inner, isIp: true, ipFamily: 6 };
  }

  if (candidate.includes(':')) {
    const canonV6 = canonicalizeIpv6(candidate);
    if (canonV6) return { ok: true, host: canonV6, isIp: true, ipFamily: 6 };
    return { ok: false, reason: 'invalid IPv6 literal' };
  }

  candidate = candidate.toLowerCase();
  if (candidate.endsWith('.')) {
    candidate = candidate.slice(0, -1);
    if (!candidate || candidate.endsWith('.')) return { ok: false, reason: 'malformed trailing dot' };
  }

  const labels = candidate.split('.');
  if (labels.some((l) => l.length === 0)) return { ok: false, reason: 'empty hostname label' };

  // Detect any numeric-only inet_aton form (e.g. 2130706433, 0x7f000001, 0177.0.0.1, 127.1, 127.0.1).
  if (labels.every((l) => NUMERIC_INET_ATON_LABEL.test(l))) {
    if (labels.length === 4 && labels.every((l) => STRICT_DECIMAL_OCTET.test(l) && Number(l) <= 255)) {
      return { ok: true, host: candidate, isIp: true, ipFamily: 4 };
    }
    return { ok: false, reason: 'non-standard numeric IP shorthand is not allowed' };
  }

  // Standard DNS hostname validation (also rejects numeric-only TLD edge cases).
  const tld = labels[labels.length - 1]!;
  if (NUMERIC_INET_ATON_LABEL.test(tld)) {
    return { ok: false, reason: 'numeric top-level domain is not allowed' };
  }
  for (const label of labels) {
    if (!HOSTNAME_LABEL.test(label)) {
      return { ok: false, reason: 'invalid hostname label' };
    }
  }

  return { ok: true, host: candidate, isIp: false };
}

interface ParsedDomainRule {
  wildcardBase?: string;
  exactHost?: string;
  port?: number;
}

/** Parses a domain allow/deny pattern (`example.com`, `*.example.com`, optional `:port`). */
export function parseDomainPattern(rawPattern: string): ParsedDomainRule | undefined {
  if (typeof rawPattern !== 'string') return undefined;
  const trimmed = rawPattern.trim().toLowerCase();
  if (!trimmed) return undefined;

  let hostPart = trimmed;
  let port: number | undefined;

  if (trimmed.startsWith('[')) {
    const endBracket = trimmed.indexOf(']');
    if (endBracket < 0) return undefined;
    const inner = trimmed.slice(1, endBracket);
    const rest = trimmed.slice(endBracket + 1);
    if (rest.startsWith(':')) {
      const p = Number(rest.slice(1));
      if (!Number.isInteger(p) || p < 1 || p > 65535) return undefined;
      port = p;
    } else if (rest.length > 0) {
      return undefined;
    }
    const canon = canonicalizeHost(`[${inner}]`);
    if (!canon.ok) return undefined;
    return { exactHost: canon.host, ...(port !== undefined ? { port } : {}) };
  }

  const colonIdx = trimmed.lastIndexOf(':');
  // Only treat `:port` as a port if there is a single colon (not an unbracketed IPv6 literal).
  if (colonIdx > 0 && trimmed.indexOf(':') === colonIdx) {
    const portStr = trimmed.slice(colonIdx + 1);
    const p = Number(portStr);
    if (!/^\d+$/.test(portStr) || !Number.isInteger(p) || p < 1 || p > 65535) return undefined;
    port = p;
    hostPart = trimmed.slice(0, colonIdx);
  }

  if (hostPart.startsWith('*.')) {
    const base = hostPart.slice(2);
    const canon = canonicalizeHost(base);
    if (!canon.ok || canon.isIp) return undefined;
    return { wildcardBase: canon.host, ...(port !== undefined ? { port } : {}) };
  }

  const canon = canonicalizeHost(hostPart);
  if (!canon.ok) return undefined;
  return { exactHost: canon.host, ...(port !== undefined ? { port } : {}) };
}

/**
 * Checks whether canonical `host:port` matches any pattern in `patterns`.
 * Wildcard `*.example.com` matches `a.example.com` and `a.b.example.com`,
 * NEVER `badexample.com`, `notexample.com`, or bare `example.com`.
 */
export function matchesDomainList(host: string, port: number, patterns: readonly string[]): boolean {
  const canon = canonicalizeHost(host);
  if (!canon.ok) return false;
  const h = canon.host;
  for (const raw of patterns) {
    const rule = parseDomainPattern(raw);
    if (!rule) continue;
    if (rule.port !== undefined && rule.port !== port) continue;
    if (rule.exactHost !== undefined && h === rule.exactHost) return true;
    if (rule.wildcardBase !== undefined && h.length > rule.wildcardBase.length + 1 && h.endsWith('.' + rule.wildcardBase)) {
      return true;
    }
  }
  return false;
}

function parseIpv4Bytes(ip: string): [number, number, number, number] | undefined {
  const parts = ip.split('.');
  if (parts.length !== 4) return undefined;
  const nums: number[] = [];
  for (const p of parts) {
    if (!STRICT_DECIMAL_OCTET.test(p)) return undefined;
    const n = Number(p);
    if (n < 0 || n > 255) return undefined;
    nums.push(n);
  }
  return [nums[0]!, nums[1]!, nums[2]!, nums[3]!];
}

function parseIpv6Bytes(ip: string): Uint8Array | undefined {
  if (isIP(ip) !== 6) return undefined;
  let normalized = ip.toLowerCase();
  // Handle embedded dotted-quad IPv4 tail (e.g. ::ffff:127.0.0.1).
  const lastColon = normalized.lastIndexOf(':');
  if (lastColon >= 0 && normalized.slice(lastColon + 1).includes('.')) {
    const v4 = parseIpv4Bytes(normalized.slice(lastColon + 1));
    if (!v4) return undefined;
    const hi = ((v4[0] << 8) | v4[1]).toString(16);
    const lo = ((v4[2] << 8) | v4[3]).toString(16);
    normalized = `${normalized.slice(0, lastColon)}:${hi}:${lo}`;
  }
  const halves = normalized.split('::');
  if (halves.length > 2) return undefined;
  const left = halves[0] ? halves[0].split(':') : [];
  const right = halves.length === 2 && halves[1] ? halves[1].split(':') : [];
  const missing = 8 - (left.length + right.length);
  if (halves.length === 1 && missing !== 0) return undefined;
  if (halves.length === 2 && missing < 1) return undefined;
  const groups = [...left, ...Array<string>(Math.max(0, missing)).fill('0'), ...right];
  if (groups.length !== 8) return undefined;
  const out = new Uint8Array(16);
  for (let i = 0; i < 8; i++) {
    const val = Number.parseInt(groups[i]!, 16);
    if (!Number.isInteger(val) || val < 0 || val > 0xffff) return undefined;
    out[i * 2] = (val >> 8) & 0xff;
    out[i * 2 + 1] = val & 0xff;
  }
  return out;
}

function classifyBlockedIpv4Bytes(a: number, b: number, c: number, d: number): string | undefined {
  if (a === 0) return 'unspecified IPv4 address (0.0.0.0/8)';
  if (a === 10) return 'private RFC1918 address (10.0.0.0/8)';
  if (a === 100 && b >= 64 && b <= 127) return 'shared CGNAT address (100.64.0.0/10)';
  if (a === 127) return 'loopback address (127.0.0.0/8)';
  if (a === 169 && b === 254) {
    if (c === 169 && d === 254) return 'cloud metadata address (169.254.169.254)';
    return 'link-local address (169.254.0.0/16)';
  }
  if (a === 172 && b >= 16 && b <= 31) return 'private RFC1918 address (172.16.0.0/12)';
  if (a === 192 && b === 168) return 'private RFC1918 address (192.168.0.0/16)';
  if (a === 192 && b === 0 && c === 0) return 'reserved IETF protocol address (192.0.0.0/24)';
  if (a >= 224 && a <= 239) return 'multicast address (224.0.0.0/4)';
  if (a === 255 && b === 255 && c === 255 && d === 255) return 'broadcast address (255.255.255.255)';
  if (a >= 240) return 'reserved address (240.0.0.0/4)';
  return undefined;
}

/**
 * Returns a human-readable block reason if `address` is a non-public / SSRF-sensitive IP
 * (loopback, RFC1918, link-local, cloud metadata, CGNAT, multicast, broadcast, unspecified,
 * IPv6 ULA, or IPv4-mapped/embedded IPv6 pointing to a blocked IPv4 address).
 * Returns `undefined` if the IP is globally routable.
 */
export function classifyBlockedIp(address: string): string | undefined {
  const family = isIP(address);
  if (family === 4) {
    const v4 = parseIpv4Bytes(address);
    if (!v4) return 'unparseable IPv4 address';
    return classifyBlockedIpv4Bytes(v4[0], v4[1], v4[2], v4[3]);
  }
  if (family === 6) {
    const bytes = parseIpv6Bytes(address);
    if (!bytes) return 'unparseable IPv6 address';

    let allZero = true;
    for (let i = 0; i < 16; i++) if (bytes[i] !== 0) allZero = false;
    if (allZero) return 'unspecified IPv6 address (::)';

    let first15Zero = true;
    for (let i = 0; i < 15; i++) if (bytes[i] !== 0) first15Zero = false;
    if (first15Zero && bytes[15] === 1) return 'loopback IPv6 address (::1)';

    // IPv4-mapped IPv6 (::ffff:0:0/96)
    let first10Zero = true;
    for (let i = 0; i < 10; i++) if (bytes[i] !== 0) first10Zero = false;
    if (first10Zero && bytes[10] === 0xff && bytes[11] === 0xff) {
      const inner = classifyBlockedIpv4Bytes(bytes[12]!, bytes[13]!, bytes[14]!, bytes[15]!);
      if (inner) return `IPv4-mapped IPv6 ${inner}`;
    }

    // IPv4-compatible IPv6 (::/96, deprecated)
    if (first10Zero && bytes[10] === 0 && bytes[11] === 0) {
      const inner = classifyBlockedIpv4Bytes(bytes[12]!, bytes[13]!, bytes[14]!, bytes[15]!);
      if (inner) return `IPv4-compatible IPv6 ${inner}`;
    }

    // NAT64 well-known prefix (64:ff9b::/96)
    if (
      bytes[0] === 0x00 &&
      bytes[1] === 0x64 &&
      bytes[2] === 0xff &&
      bytes[3] === 0x9b &&
      bytes[4] === 0 &&
      bytes[5] === 0 &&
      bytes[6] === 0 &&
      bytes[7] === 0 &&
      bytes[8] === 0 &&
      bytes[9] === 0 &&
      bytes[10] === 0 &&
      bytes[11] === 0
    ) {
      const inner = classifyBlockedIpv4Bytes(bytes[12]!, bytes[13]!, bytes[14]!, bytes[15]!);
      if (inner) return `NAT64-embedded ${inner}`;
    }

    // 6to4 (2002::/16 embeds IPv4 in bytes 2..5)
    if (bytes[0] === 0x20 && bytes[1] === 0x02) {
      const inner = classifyBlockedIpv4Bytes(bytes[2]!, bytes[3]!, bytes[4]!, bytes[5]!);
      if (inner) return `6to4-embedded ${inner}`;
    }

    // Link-local (fe80::/10)
    if (bytes[0] === 0xfe && (bytes[1]! & 0xc0) === 0x80) {
      return 'link-local IPv6 address (fe80::/10)';
    }
    // Site-local deprecated (fec0::/10)
    if (bytes[0] === 0xfe && (bytes[1]! & 0xc0) === 0xc0) {
      return 'site-local IPv6 address (fec0::/10)';
    }
    // Unique local (fc00::/7)
    if ((bytes[0]! & 0xfe) === 0xfc) {
      return 'unique-local IPv6 address (fc00::/7)';
    }
    // Multicast (ff00::/8)
    if (bytes[0] === 0xff) {
      return 'multicast IPv6 address (ff00::/8)';
    }
    return undefined;
  }
  return 'invalid IP address';
}

function safeTokenEquals(a: string, b: string): boolean {
  const ha = createHash('sha256').update(a).digest();
  const hb = createHash('sha256').update(b).digest();
  return timingSafeEqual(ha, hb);
}

function parseAuthority(authority: string, defaultPort: number): { host: string; port: number } | undefined {
  const trimmed = authority.trim();
  if (!trimmed) return undefined;
  if (trimmed.startsWith('[')) {
    const closeIdx = trimmed.indexOf(']');
    if (closeIdx < 0) return undefined;
    const host = trimmed.slice(0, closeIdx + 1);
    const rest = trimmed.slice(closeIdx + 1);
    if (!rest) return { host, port: defaultPort };
    if (!rest.startsWith(':')) return undefined;
    const portStr = rest.slice(1);
    const port = Number(portStr);
    if (!/^\d+$/.test(portStr) || !Number.isInteger(port) || port < 1 || port > 65535) return undefined;
    return { host, port };
  }
  const colonIdx = trimmed.lastIndexOf(':');
  if (colonIdx > 0 && trimmed.indexOf(':') === colonIdx) {
    const host = trimmed.slice(0, colonIdx);
    const portStr = trimmed.slice(colonIdx + 1);
    const port = Number(portStr);
    if (!/^\d+$/.test(portStr) || !Number.isInteger(port) || port < 1 || port > 65535) return undefined;
    return { host, port };
  }
  return { host: trimmed, port: defaultPort };
}

function parseBasicProxyAuth(header: string | string[] | undefined): { username: string; password: string } | undefined {
  const value = Array.isArray(header) ? header[0] : header;
  if (!value || typeof value !== 'string') return undefined;
  const match = value.match(/^Basic\s+([A-Za-z0-9+/=]+)$/i);
  if (!match) return undefined;
  let decoded: string;
  try {
    decoded = Buffer.from(match[1]!, 'base64').toString('utf8');
  } catch {
    return undefined;
  }
  const sep = decoded.indexOf(':');
  if (sep < 0) return undefined;
  return { username: decoded.slice(0, sep), password: decoded.slice(sep + 1) };
}

function parseUsername(rawUsername: string): { sessionId: string; cmdId?: string } | undefined {
  if (!rawUsername) return undefined;
  let normalized = rawUsername;
  if (!normalized.includes('/')) {
    try {
      normalized = decodeURIComponent(normalized);
    } catch {
      // Keep raw string if malformed percent-encoding.
    }
  }
  const slashIdx = normalized.indexOf('/');
  if (slashIdx < 0) {
    return normalized ? { sessionId: normalized } : undefined;
  }
  const rawSession = normalized.slice(0, slashIdx);
  const rawCmd = normalized.slice(slashIdx + 1);
  if (!rawSession) return undefined;
  try {
    const sessionId = decodeURIComponent(rawSession);
    const cmdId = rawCmd ? decodeURIComponent(rawCmd) : undefined;
    return sessionId ? { sessionId, ...(cmdId ? { cmdId } : {}) } : undefined;
  } catch {
    return { sessionId: rawSession, ...(rawCmd ? { cmdId: rawCmd } : {}) };
  }
}

interface InternalSession {
  sessionId: string;
  token: string;
  projectKey?: string;
  allowedDomains: string[];
  deniedDomains: string[];
  holdMode: HoldMode;
  allowPrivateAddresses: boolean;
  maxHeldRequests: number;
  holdTimeoutMs: number;
  activeSockets: Set<Socket>;
  requestSocketRefs: Map<Socket, { count: number; onClose: () => void }>;
}

interface HeldWaiter {
  resolve: (outcome: { allowed: boolean; reason?: string }) => void;
  onCancel?: () => void;
}

interface HeldEntry {
  req: HeldDomainRequest;
  key: string;
  waiters: Set<HeldWaiter>;
  timer: NodeJS.Timeout;
}

interface PolicyEvalResult {
  action: 'allow' | 'deny' | 'hold';
  code?: string;
  reason?: string;
}

const defaultLookup: DnsLookupFn = async (hostname: string): Promise<DnsAddress[]> => {
  const results = await dnsLookup(hostname, { all: true, verbatim: true });
  return results.map((r) => ({ address: r.address, family: r.family === 6 ? 6 : 4 }));
};

function formatIpv4FromBytes(buf: Buffer, offset: number): string {
  return `${buf[offset]!}.${buf[offset + 1]!}.${buf[offset + 2]!}.${buf[offset + 3]!}`;
}

function formatIpv6FromBytes(buf: Buffer, offset: number): string {
  const groups: string[] = [];
  for (let i = 0; i < 16; i += 2) {
    groups.push(((buf[offset + i]! << 8) | buf[offset + i + 1]!).toString(16));
  }
  return groups.join(':');
}

function socks5ReplyBuffer(rep: number): Buffer {
  // VER=5, REP=rep, RSV=0, ATYP=1 (IPv4), BND.ADDR=0.0.0.0, BND.PORT=0
  return Buffer.from([0x05, rep & 0xff, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]);
}

function writeHttpErrorAndClose(socket: Socket, status: number, statusText: string, proxyError: string, extraHeaders = ''): void {
  if (socket.destroyed || !socket.writable) return;
  const resp =
    `HTTP/1.1 ${status} ${statusText}\r\n` +
    `X-Proxy-Error: ${proxyError}\r\n` +
    extraHeaders +
    `Connection: close\r\n` +
    `Content-Length: 0\r\n\r\n`;
  socket.end(resp);
}

/**
 * Host-owned single-port loopback HTTP + SOCKS5 mux proxy with per-session auth,
 * SSRF IP pinning, and live held-domain approval queue.
 */
export class SandboxProxy {
  private readonly host: string;
  private readonly requestedPort: number;
  private readonly defaultMaxHeldPerSession: number;
  private readonly defaultHoldTimeoutMs: number;
  private readonly connectTimeoutMs: number;
  private readonly lookup: DnsLookupFn;
  private readonly onHeldRequest?: (req: HeldDomainRequest) => void;
  private readonly onHeldResolved?: (event: HeldResolutionEvent) => void;
  private readonly onPolicyUpdate?: (update: PolicyScopeUpdate) => void;
  private readonly onBlocked?: (event: BlockedConnectionEvent) => void;

  private readonly globalAllowedDomains: string[];
  private readonly globalDeniedDomains: string[];
  private readonly projectPolicies = new Map<string, { allowedDomains: string[]; deniedDomains: string[] }>();
  private readonly sessions = new Map<string, InternalSession>();
  private readonly heldById = new Map<string, HeldEntry>();
  private readonly heldByKey = new Map<string, HeldEntry>();
  private readonly allSockets = new Set<Socket>();

  private muxServer: net.Server | undefined;
  private httpServer: http.Server | undefined;
  private boundAddress: ProxyAddress | undefined;
  private closed = false;

  constructor(options: SandboxProxyOptions = {}) {
    this.host = options.host ?? '127.0.0.1';
    this.requestedPort = options.port ?? 0;
    this.defaultMaxHeldPerSession = options.defaultMaxHeldPerSession ?? DEFAULT_MAX_HELD_PER_SESSION;
    this.defaultHoldTimeoutMs = options.defaultHoldTimeoutMs ?? DEFAULT_HOLD_TIMEOUT_MS;
    this.connectTimeoutMs = options.connectTimeoutMs ?? DEFAULT_CONNECT_TIMEOUT_MS;
    this.lookup = options.lookup ?? defaultLookup;
    this.onHeldRequest = options.onHeldRequest;
    this.onHeldResolved = options.onHeldResolved;
    this.onPolicyUpdate = options.onPolicyUpdate;
    this.onBlocked = options.onBlocked;
    this.globalAllowedDomains = [...(options.globalAllowedDomains ?? [])];
    this.globalDeniedDomains = [...(options.globalDeniedDomains ?? [])];
    if (options.projectPolicies) {
      for (const [key, pol] of Object.entries(options.projectPolicies)) {
        this.projectPolicies.set(key, {
          allowedDomains: [...(pol.allowedDomains ?? [])],
          deniedDomains: [...(pol.deniedDomains ?? [])],
        });
      }
    }
  }

  async start(): Promise<ProxyAddress> {
    if (this.boundAddress) return this.boundAddress;
    this.closed = false;

    const httpServer = http.createServer((req, res) => {
      void this.handlePlainHttp(req, res);
    });
    httpServer.on('connect', (req, clientSocket, head) => {
      void this.handleHttpConnect(req, clientSocket as Socket, head);
    });
    httpServer.on('clientError', (_err, socket) => {
      if (!socket.destroyed && socket.writable) {
        socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n');
      }
    });
    this.httpServer = httpServer;

    const muxServer = net.createServer((socket) => {
      this.handleAcceptedSocket(socket);
    });
    this.muxServer = muxServer;

    await new Promise<void>((resolve, reject) => {
      const onError = (err: Error) => {
        muxServer.off('listening', onListening);
        reject(err);
      };
      const onListening = () => {
        muxServer.off('error', onError);
        const addr = muxServer.address();
        if (!addr || typeof addr === 'string') {
          reject(new Error('SandboxProxy failed to bind TCP port'));
          return;
        }
        this.boundAddress = { host: addr.address, port: addr.port };
        resolve();
      };
      muxServer.once('error', onError);
      muxServer.once('listening', onListening);
      muxServer.listen(this.requestedPort, this.host);
    });

    return this.boundAddress!;
  }

  address(): ProxyAddress | undefined {
    return this.boundAddress;
  }

  async close(): Promise<void> {
    if (this.closed) return;
    this.closed = true;

    for (const sessionId of Array.from(this.sessions.keys())) {
      this.unregisterSession(sessionId, { closeActiveConnections: true });
    }
    for (const id of Array.from(this.heldById.keys())) {
      this.abortHeldEntry(id, 'proxy closing');
    }
    for (const sock of Array.from(this.allSockets)) {
      sock.destroy();
    }
    this.allSockets.clear();

    const mux = this.muxServer;
    this.muxServer = undefined;
    this.httpServer = undefined;
    this.boundAddress = undefined;

    if (mux) {
      await new Promise<void>((resolve) => mux.close(() => resolve()));
    }
  }

  registerSession(policy: SessionProxyPolicy): void {
    if (!policy.sessionId || !policy.token) {
      throw new Error('SessionProxyPolicy requires non-empty sessionId and token');
    }
    const existing = this.sessions.get(policy.sessionId);
    const activeSockets = existing?.activeSockets ?? new Set<Socket>();
    const requestSocketRefs = existing?.requestSocketRefs ?? new Map<Socket, { count: number; onClose: () => void }>();
    this.sessions.set(policy.sessionId, {
      sessionId: policy.sessionId,
      token: policy.token,
      projectKey: policy.projectKey,
      allowedDomains: [...policy.allowedDomains],
      deniedDomains: [...(policy.deniedDomains ?? [])],
      holdMode: policy.holdMode ?? 'deny',
      allowPrivateAddresses: policy.allowPrivateAddresses ?? false,
      maxHeldRequests: policy.maxHeldRequests ?? this.defaultMaxHeldPerSession,
      holdTimeoutMs: policy.holdTimeoutMs ?? this.defaultHoldTimeoutMs,
      activeSockets,
      requestSocketRefs,
    });
  }

  updateSessionPolicy(sessionId: string, update: SessionPolicyUpdate): boolean {
    const sess = this.sessions.get(sessionId);
    if (!sess) return false;
    if (update.allowedDomains !== undefined) sess.allowedDomains = [...update.allowedDomains];
    if (update.deniedDomains !== undefined) sess.deniedDomains = [...update.deniedDomains];
    if (update.holdMode !== undefined) sess.holdMode = update.holdMode;
    if (update.allowPrivateAddresses !== undefined) sess.allowPrivateAddresses = update.allowPrivateAddresses;
    if (update.maxHeldRequests !== undefined) sess.maxHeldRequests = update.maxHeldRequests;
    if (update.holdTimeoutMs !== undefined) sess.holdTimeoutMs = update.holdTimeoutMs;
    if (update.projectKey !== undefined) sess.projectKey = update.projectKey;
    return true;
  }

  unregisterSession(sessionId: string, opts?: { closeActiveConnections?: boolean }): boolean {
    const sess = this.sessions.get(sessionId);
    if (!sess) return false;
    this.sessions.delete(sessionId);

    for (const [id, entry] of Array.from(this.heldById.entries())) {
      if (entry.req.sessionId === sessionId) {
        this.abortHeldEntry(id, 'session unregistered');
      }
    }
    if (opts?.closeActiveConnections !== false) {
      for (const [sock, ref] of Array.from(sess.requestSocketRefs.entries())) {
        sock.off('close', ref.onClose);
      }
      sess.requestSocketRefs.clear();
      for (const sock of Array.from(sess.activeSockets)) {
        sock.destroy();
      }
      sess.activeSockets.clear();
    }
    return true;
  }

  listHeldRequests(sessionId?: string): HeldDomainRequest[] {
    const out: HeldDomainRequest[] = [];
    for (const entry of this.heldById.values()) {
      if (!sessionId || entry.req.sessionId === sessionId) {
        out.push({ ...entry.req });
      }
    }
    return out;
  }

  getHeldRequest(id: string): HeldDomainRequest | undefined {
    const entry = this.heldById.get(id);
    return entry ? { ...entry.req } : undefined;
  }

  addGlobalAllowedDomain(pattern: string): void {
    if (pattern && !this.globalAllowedDomains.includes(pattern)) {
      this.globalAllowedDomains.push(pattern);
    }
  }

  addGlobalDeniedDomain(pattern: string): void {
    if (pattern && !this.globalDeniedDomains.includes(pattern)) {
      this.globalDeniedDomains.push(pattern);
    }
    if (pattern) {
      this.denyMatchingHeldRequests(pattern, `${pattern} is explicitly denied`);
    }
  }

  /**
   * Immediately rejects all currently held connections across ALL sessions whose target
   * matches `pattern` (e.g. when one session resolves `deny_always` for a domain).
   */
  denyMatchingHeldRequests(pattern: string, reason = 'denied by policy'): number {
    let denied = 0;
    for (const [id, entry] of Array.from(this.heldById.entries())) {
      if (!matchesDomainList(entry.req.host, entry.req.port, [pattern])) continue;
      clearTimeout(entry.timer);
      this.heldById.delete(id);
      this.heldByKey.delete(entry.key);
      this.onHeldResolved?.({
        id,
        sessionId: entry.req.sessionId,
        host: entry.req.host,
        port: entry.req.port,
        decision: 'deny',
        reason,
      });
      for (const waiter of entry.waiters) {
        waiter.resolve({ allowed: false, reason });
      }
      entry.waiters.clear();
      denied += 1;
    }
    return denied;
  }

  addProjectPolicyDomain(projectKey: string, action: 'allow' | 'deny', pattern: string): void {
    if (!projectKey || !pattern) return;
    const proj = this.projectPolicies.get(projectKey) ?? { allowedDomains: [], deniedDomains: [] };
    const list = action === 'allow' ? proj.allowedDomains : proj.deniedDomains;
    if (!list.includes(pattern)) list.push(pattern);
    this.projectPolicies.set(projectKey, proj);
  }

  /** Synchronous best-effort teardown for process exit hooks (destroys sockets and closes listener). */
  closeSync(): void {
    if (this.closed) return;
    this.closed = true;
    for (const sessionId of Array.from(this.sessions.keys())) {
      this.unregisterSession(sessionId, { closeActiveConnections: true });
    }
    for (const id of Array.from(this.heldById.keys())) {
      this.abortHeldEntry(id, 'proxy closing');
    }
    for (const sock of Array.from(this.allSockets)) {
      sock.destroy();
    }
    this.allSockets.clear();
    const mux = this.muxServer;
    this.muxServer = undefined;
    this.httpServer = undefined;
    this.boundAddress = undefined;
    try {
      mux?.close();
    } catch {
      // Ignore close failure during process exit.
    }
  }

  /**
   * Resolves a pending held-domain request. Returns true if the request existed and was resolved.
   */
  resolveHeldRequest(id: string, input: HeldDecision): boolean {
    const entry = this.heldById.get(id);
    if (!entry) return false;

    const decision: HeldDecisionScope = typeof input === 'string' ? input : input.decision;
    const customReason = typeof input === 'string' ? undefined : input.reason;

    clearTimeout(entry.timer);
    this.heldById.delete(id);
    this.heldByKey.delete(entry.key);

    const { sessionId, projectKey, host, port } = entry.req;
    const sess = this.sessions.get(sessionId);

    let allowed = false;
    if (decision === 'allow_once') {
      allowed = true;
    } else if (decision === 'allow_session') {
      allowed = true;
      if (sess && !sess.allowedDomains.includes(host)) sess.allowedDomains.push(host);
      this.onPolicyUpdate?.({ scope: 'session', action: 'allow', host, port, sessionId, projectKey });
    } else if (decision === 'allow_project') {
      allowed = true;
      if (projectKey) {
        const proj = this.projectPolicies.get(projectKey) ?? { allowedDomains: [], deniedDomains: [] };
        if (!proj.allowedDomains.includes(host)) proj.allowedDomains.push(host);
        this.projectPolicies.set(projectKey, proj);
        this.onPolicyUpdate?.({ scope: 'project', action: 'allow', host, port, sessionId, projectKey });
      } else {
        if (sess && !sess.allowedDomains.includes(host)) sess.allowedDomains.push(host);
        this.onPolicyUpdate?.({ scope: 'session', action: 'allow', host, port, sessionId });
      }
    } else if (decision === 'allow_global') {
      allowed = true;
      if (!this.globalAllowedDomains.includes(host)) this.globalAllowedDomains.push(host);
      this.onPolicyUpdate?.({ scope: 'global', action: 'allow', host, port, sessionId, projectKey });
    } else if (decision === 'deny_always') {
      allowed = false;
      if (sess && !sess.deniedDomains.includes(host)) sess.deniedDomains.push(host);
      this.onPolicyUpdate?.({ scope: 'session', action: 'deny', host, port, sessionId, projectKey });
    } else {
      allowed = false;
    }

    const reason = allowed ? undefined : (customReason ?? 'denied by user');
    this.onHeldResolved?.({ id, sessionId, host, port, decision, ...(reason ? { reason } : {}) });

    for (const waiter of entry.waiters) {
      waiter.resolve({ allowed, ...(reason ? { reason } : {}) });
    }
    entry.waiters.clear();
    return true;
  }

  private abortHeldEntry(id: string, reason: string): void {
    const entry = this.heldById.get(id);
    if (!entry) return;
    clearTimeout(entry.timer);
    this.heldById.delete(id);
    this.heldByKey.delete(entry.key);
    this.onHeldResolved?.({
      id,
      sessionId: entry.req.sessionId,
      host: entry.req.host,
      port: entry.req.port,
      decision: 'aborted',
      reason,
    });
    for (const waiter of entry.waiters) {
      waiter.resolve({ allowed: false, reason });
    }
    entry.waiters.clear();
  }

  private authenticate(rawUsername: string, rawPassword: string): { session: InternalSession; cmdId?: string } | undefined {
    const parsed = parseUsername(rawUsername);
    if (!parsed) return undefined;
    const session = this.sessions.get(parsed.sessionId);
    if (!session) return undefined;
    if (!safeTokenEquals(rawPassword, session.token)) return undefined;
    return { session, ...(parsed.cmdId ? { cmdId: parsed.cmdId } : {}) };
  }

  private evaluatePolicy(session: InternalSession, host: string, port: number): PolicyEvalResult {
    const project = session.projectKey ? this.projectPolicies.get(session.projectKey) : undefined;
    const denied = [
      ...this.globalDeniedDomains,
      ...(project?.deniedDomains ?? []),
      ...session.deniedDomains,
    ];
    if (matchesDomainList(host, port, denied)) {
      return { action: 'deny', code: 'blocked-by-allowlist', reason: `${host}:${port} is explicitly denied` };
    }

    const allowed = [
      ...session.allowedDomains,
      ...(project?.allowedDomains ?? []),
      ...this.globalAllowedDomains,
    ];
    if (matchesDomainList(host, port, allowed)) {
      return { action: 'allow' };
    }

    if (session.holdMode === 'hold') {
      return { action: 'hold' };
    }
    return { action: 'deny', code: 'blocked-by-allowlist', reason: `${host}:${port} is not on the allowlist` };
  }

  private countHeldForSession(sessionId: string): number {
    let n = 0;
    for (const entry of this.heldById.values()) {
      if (entry.req.sessionId === sessionId) n++;
    }
    return n;
  }

  private waitForHeldDecision(
    session: InternalSession,
    cmdId: string | undefined,
    host: string,
    port: number,
    protocol: ProxyProtocol,
    clientSocket: Socket,
  ): Promise<{ allowed: boolean; code?: string; reason?: string }> {
    const key = `${session.sessionId}\0${host}\0${port}`;
    let entry = this.heldByKey.get(key);
    let createdNew = false;

    if (!entry) {
      if (this.countHeldForSession(session.sessionId) >= session.maxHeldRequests) {
        return Promise.resolve({
          allowed: false,
          code: 'blocked-by-allowlist',
          reason: 'too many hosts waiting for a decision',
        });
      }
      const id = randomUUID();
      const req: HeldDomainRequest = {
        id,
        sessionId: session.sessionId,
        ...(cmdId ? { cmdId } : {}),
        ...(session.projectKey ? { projectKey: session.projectKey } : {}),
        host,
        port,
        protocol,
        createdAt: Date.now(),
      };
      const timer = setTimeout(() => {
        const cur = this.heldById.get(id);
        if (!cur) return;
        this.heldById.delete(id);
        this.heldByKey.delete(cur.key);
        this.onHeldResolved?.({
          id,
          sessionId: cur.req.sessionId,
          host: cur.req.host,
          port: cur.req.port,
          decision: 'timeout',
          reason: 'held domain request timed out',
        });
        for (const w of cur.waiters) {
          w.resolve({ allowed: false, reason: 'held domain request timed out' });
        }
        cur.waiters.clear();
      }, session.holdTimeoutMs);
      timer.unref();

      entry = { req, key, waiters: new Set<HeldWaiter>(), timer };
      this.heldById.set(id, entry);
      this.heldByKey.set(key, entry);
      createdNew = true;
    }

    const activeEntry = entry;
    return new Promise((resolve) => {
      let settled = false;
      const onSocketClose = () => {
        if (settled) return;
        settled = true;
        activeEntry.waiters.delete(waiter);
        if (activeEntry.waiters.size === 0 && this.heldById.has(activeEntry.req.id)) {
          this.abortHeldEntry(activeEntry.req.id, 'client closed connection');
        }
        resolve({ allowed: false, code: 'blocked-by-allowlist', reason: 'client closed connection' });
      };
      const waiter: HeldWaiter = {
        resolve: (outcome) => {
          if (settled) return;
          settled = true;
          clientSocket.off('close', onSocketClose);
          clientSocket.off('error', onSocketClose);
          resolve({
            allowed: outcome.allowed,
            ...(!outcome.allowed ? { code: 'blocked-by-allowlist' } : {}),
            ...(outcome.reason ? { reason: outcome.reason } : {}),
          });
        },
      };
      // Register waiter BEFORE invoking `onHeldRequest` so a synchronous `resolveHeldRequest`
      // call inside `onHeldRequest` immediately resolves this waiter instead of stalling.
      activeEntry.waiters.add(waiter);
      clientSocket.once('close', onSocketClose);
      clientSocket.once('error', onSocketClose);

      if (createdNew) {
        this.onHeldRequest?.({ ...activeEntry.req });
      }
    });
  }

  private async resolveAndValidateTarget(
    session: InternalSession,
    canon: { host: string; isIp: boolean; ipFamily?: 4 | 6 },
  ): Promise<{ ok: true; address: string; family: 4 | 6 } | { ok: false; code: string; reason: string }> {
    if (canon.isIp && canon.ipFamily) {
      if (!session.allowPrivateAddresses) {
        const blocked = classifyBlockedIp(canon.host);
        if (blocked) {
          return { ok: false, code: 'address-not-allowed', reason: `blocked target IP (${blocked})` };
        }
      }
      return { ok: true, address: canon.host, family: canon.ipFamily };
    }

    let resolved: DnsAddress[];
    try {
      resolved = await this.lookup(canon.host);
    } catch (err) {
      return {
        ok: false,
        code: 'dns-lookup-failed',
        reason: `DNS lookup failed for ${canon.host}: ${err instanceof Error ? err.message : String(err)}`,
      };
    }

    if (!resolved.length) {
      return { ok: false, code: 'dns-lookup-failed', reason: `no DNS addresses returned for ${canon.host}` };
    }

    if (!session.allowPrivateAddresses) {
      for (const addr of resolved) {
        const blocked = classifyBlockedIp(addr.address);
        if (blocked) {
          return {
            ok: false,
            code: 'address-not-allowed',
            reason: `DNS resolved ${canon.host} to ${blocked}`,
          };
        }
      }
    }

    const first = resolved[0]!;
    return { ok: true, address: first.address, family: first.family };
  }

  private async authorizeAndResolve(
    session: InternalSession,
    cmdId: string | undefined,
    rawHost: string,
    port: number,
    protocol: ProxyProtocol,
    clientSocket: Socket,
  ): Promise<{ ok: true; host: string; address: string; family: 4 | 6 } | { ok: false; status: number; code: string; reason: string }> {
    const canon = canonicalizeHost(rawHost);
    if (!canon.ok) {
      this.onBlocked?.({ sessionId: session.sessionId, cmdId, host: rawHost, port, protocol, code: 'invalid-host', reason: canon.reason });
      return { ok: false, status: 403, code: 'address-not-allowed', reason: canon.reason };
    }

    const decision = this.evaluatePolicy(session, canon.host, port);
    if (decision.action === 'deny') {
      const code = decision.code ?? 'blocked-by-allowlist';
      const reason = decision.reason ?? 'blocked by policy';
      this.onBlocked?.({ sessionId: session.sessionId, cmdId, host: canon.host, port, protocol, code, reason });
      return { ok: false, status: 403, code, reason };
    }

    if (decision.action === 'hold') {
      const outcome = await this.waitForHeldDecision(session, cmdId, canon.host, port, protocol, clientSocket);
      if (!outcome.allowed) {
        const code = outcome.code ?? 'blocked-by-allowlist';
        const reason = outcome.reason ?? 'blocked by allowlist';
        this.onBlocked?.({ sessionId: session.sessionId, cmdId, host: canon.host, port, protocol, code, reason });
        return { ok: false, status: 403, code, reason };
      }
      // Verify session is still registered after waking from hold AND re-check deny lists
      // so a concurrent global/project/session deny_always can NEVER be bypassed.
      const currentSession = this.sessions.get(session.sessionId);
      if (!currentSession) {
        return { ok: false, status: 403, code: 'blocked-by-allowlist', reason: 'session ended' };
      }
      const projAfter = currentSession.projectKey ? this.projectPolicies.get(currentSession.projectKey) : undefined;
      const deniedAfter = [
        ...this.globalDeniedDomains,
        ...(projAfter?.deniedDomains ?? []),
        ...currentSession.deniedDomains,
      ];
      if (matchesDomainList(canon.host, port, deniedAfter)) {
        const reason = `${canon.host}:${port} is explicitly denied`;
        this.onBlocked?.({ sessionId: currentSession.sessionId, cmdId, host: canon.host, port, protocol, code: 'blocked-by-allowlist', reason });
        return { ok: false, status: 403, code: 'blocked-by-allowlist', reason };
      }
    }

    const target = await this.resolveAndValidateTarget(session, canon);
    if (!target.ok) {
      const status = target.code === 'dns-lookup-failed' ? 502 : 403;
      this.onBlocked?.({
        sessionId: session.sessionId,
        cmdId,
        host: canon.host,
        port,
        protocol,
        code: target.code,
        reason: target.reason,
      });
      return { ok: false, status, code: target.code, reason: target.reason };
    }

    return { ok: true, host: canon.host, address: target.address, family: target.family };
  }

  private trackSocket(socket: Socket, session?: InternalSession): void {
    if (!this.allSockets.has(socket)) {
      this.allSockets.add(socket);
      socket.once('close', () => {
        this.allSockets.delete(socket);
      });
    }
    if (session && !session.activeSockets.has(socket)) {
      session.activeSockets.add(socket);
      socket.once('close', () => {
        session.activeSockets.delete(socket);
      });
    }
  }

  /**
   * Refcounted per-request tracking for keep-alive / pipelined HTTP sockets: keeps the socket
   * associated with `session.activeSockets` until ALL concurrent pipelined requests complete,
   * while attaching at most one `close` listener per `(session, socket)` and removing it once
   * the refcount drops to 0.
   */
  private trackRequestSocket(socket: Socket, session: InternalSession): () => void {
    let ref = session.requestSocketRefs.get(socket);
    if (!ref) {
      const onClose = () => {
        session.requestSocketRefs.delete(socket);
        session.activeSockets.delete(socket);
      };
      ref = { count: 0, onClose };
      session.requestSocketRefs.set(socket, ref);
      session.activeSockets.add(socket);
      socket.once('close', onClose);
    }
    ref.count += 1;

    let cleaned = false;
    return () => {
      if (cleaned) return;
      cleaned = true;
      const cur = session.requestSocketRefs.get(socket);
      if (!cur) return;
      cur.count -= 1;
      if (cur.count <= 0) {
        session.requestSocketRefs.delete(socket);
        socket.off('close', cur.onClose);
        session.activeSockets.delete(socket);
      }
    };
  }

  /**
   * First-byte protocol mux:
   * - `0x05` → RFC 1928/1929 SOCKS5 handler
   * - `0x04` → reject SOCKS4 (lacks per-session password authentication)
   * - otherwise → hand socket to `node:http` server (`CONNECT` + plain HTTP)
   */
  private handleAcceptedSocket(socket: Socket): void {
    this.trackSocket(socket);
    socket.on('error', () => {
      // Prevent unhandled socket error crashes.
    });

    let dispatched = false;
    const handshakeTimer = setTimeout(() => {
      if (!dispatched) socket.destroy();
    }, MUX_HANDSHAKE_TIMEOUT_MS);
    handshakeTimer.unref();

    const cleanup = () => {
      clearTimeout(handshakeTimer);
    };

    const onReadable = () => {
      if (dispatched) return;
      const peek = socket.read(1) as Buffer | null;
      if (!peek || peek.length === 0) return;
      dispatched = true;
      cleanup();
      socket.off('close', cleanup);
      socket.off('error', cleanup);

      const firstByte = peek[0]!;
      socket.unshift(peek);

      if (firstByte === 0x05) {
        void this.handleSocks5(socket);
      } else if (firstByte === 0x04) {
        // SOCKS4 cannot carry username/password credentials; fail closed.
        socket.end(Buffer.from([0x00, 0x5b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]));
      } else if (this.httpServer) {
        this.httpServer.emit('connection', socket);
      } else {
        socket.destroy();
      }
    };

    socket.once('close', cleanup);
    socket.once('error', cleanup);
    socket.once('readable', onReadable);
  }

  private async handleHttpConnect(req: IncomingMessage, clientSocket: Socket, head: Buffer): Promise<void> {
    clientSocket.on('error', () => {
      // Ignore abrupt client disconnects.
    });

    const auth = parseBasicProxyAuth(req.headers['proxy-authorization']);
    const authed = auth ? this.authenticate(auth.username, auth.password) : undefined;
    if (!authed) {
      writeHttpErrorAndClose(
        clientSocket,
        407,
        'Proxy Authentication Required',
        'auth-required',
        'Proxy-Authenticate: Basic realm="Superspace sandbox"\r\n',
      );
      return;
    }

    this.trackSocket(clientSocket, authed.session);

    const parsed = parseAuthority(req.url ?? '', 443);
    if (!parsed) {
      writeHttpErrorAndClose(clientSocket, 400, 'Bad Request', 'invalid-authority');
      return;
    }

    const resolved = await this.authorizeAndResolve(
      authed.session,
      authed.cmdId,
      parsed.host,
      parsed.port,
      'http-connect',
      clientSocket,
    );
    if (!resolved.ok) {
      writeHttpErrorAndClose(
        clientSocket,
        resolved.status,
        resolved.status === 502 ? 'Bad Gateway' : 'Forbidden',
        resolved.code,
      );
      return;
    }

    if (clientSocket.destroyed) return;

    const upstream = net.createConnection({
      host: resolved.address,
      port: parsed.port,
      family: resolved.family,
      timeout: this.connectTimeoutMs,
    });
    this.trackSocket(upstream, authed.session);

    let connected = false;
    upstream.once('connect', () => {
      connected = true;
      upstream.setTimeout(0);
      if (clientSocket.destroyed) {
        upstream.destroy();
        return;
      }
      clientSocket.write('HTTP/1.1 200 Connection Established\r\n\r\n');
      if (head && head.length > 0) upstream.write(head);
      upstream.pipe(clientSocket);
      clientSocket.pipe(upstream);
    });

    upstream.once('timeout', () => {
      if (!connected) {
        upstream.destroy();
        writeHttpErrorAndClose(clientSocket, 504, 'Gateway Timeout', 'upstream-timeout');
      }
    });

    upstream.on('error', () => {
      if (!connected) {
        writeHttpErrorAndClose(clientSocket, 502, 'Bad Gateway', 'upstream-connect-failed');
      } else {
        clientSocket.destroy();
      }
    });

    clientSocket.on('close', () => {
      if (!upstream.destroyed) upstream.destroy();
    });
  }

  private async handlePlainHttp(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const clientSocket = req.socket;
    req.pause();

    const auth = parseBasicProxyAuth(req.headers['proxy-authorization']);
    const authed = auth ? this.authenticate(auth.username, auth.password) : undefined;
    if (!authed) {
      res.writeHead(407, {
        'Proxy-Authenticate': 'Basic realm="Superspace sandbox"',
        'X-Proxy-Error': 'auth-required',
        Connection: 'close',
      });
      res.end();
      return;
    }

    const untrackRequestSocket = this.trackRequestSocket(clientSocket, authed.session);
    res.once('finish', untrackRequestSocket);
    res.once('close', untrackRequestSocket);

    let targetUrl: URL;
    try {
      const rawUrl = req.url ?? '';
      if (/^https?:\/\//i.test(rawUrl)) {
        targetUrl = new URL(rawUrl);
      } else if (req.headers.host) {
        targetUrl = new URL(rawUrl.startsWith('/') ? rawUrl : `/${rawUrl}`, `http://${req.headers.host}`);
      } else {
        throw new Error('missing target URL');
      }
    } catch {
      untrackRequestSocket();
      res.writeHead(400, { 'X-Proxy-Error': 'invalid-url', Connection: 'close' });
      res.end();
      return;
    }

    if (targetUrl.protocol !== 'http:') {
      untrackRequestSocket();
      res.writeHead(403, { 'X-Proxy-Error': 'unsupported-scheme', Connection: 'close' });
      res.end();
      return;
    }

    const port = targetUrl.port ? Number(targetUrl.port) : 80;
    if (!Number.isInteger(port) || port < 1 || port > 65535) {
      untrackRequestSocket();
      res.writeHead(400, { 'X-Proxy-Error': 'invalid-port', Connection: 'close' });
      res.end();
      return;
    }

    const resolved = await this.authorizeAndResolve(
      authed.session,
      authed.cmdId,
      targetUrl.hostname,
      port,
      'http',
      clientSocket,
    );
    if (!resolved.ok) {
      untrackRequestSocket();
      if (!res.writableEnded) {
        res.writeHead(resolved.status, {
          'X-Proxy-Error': resolved.code,
          Connection: 'close',
        });
        res.end();
      }
      return;
    }

    if (clientSocket.destroyed || res.writableEnded) {
      untrackRequestSocket();
      return;
    }

    // Strip hop-by-hop proxy headers so ephemeral session credentials NEVER leak upstream.
    const forwardHeaders: http.OutgoingHttpHeaders = {};
    for (const [k, v] of Object.entries(req.headers)) {
      const lower = k.toLowerCase();
      if (lower === 'proxy-authorization' || lower === 'proxy-connection') continue;
      forwardHeaders[k] = v;
    }
    forwardHeaders.host = targetUrl.host;

    const upstreamReq = http.request(
      {
        host: resolved.address,
        port,
        family: resolved.family,
        method: req.method,
        path: `${targetUrl.pathname}${targetUrl.search}`,
        headers: forwardHeaders,
        timeout: this.connectTimeoutMs,
      },
      (upstreamRes) => {
        const abortDownstream = () => {
          untrackRequestSocket();
          if (!res.headersSent) {
            if (!res.writableEnded && !res.destroyed) {
              res.writeHead(502, { 'X-Proxy-Error': 'upstream-aborted', Connection: 'close' });
              res.end();
            }
          } else if (!res.writableEnded && !res.destroyed) {
            res.destroy();
          }
          if (!upstreamReq.destroyed) upstreamReq.destroy();
        };

        upstreamRes.once('aborted', abortDownstream);
        upstreamRes.once('error', abortDownstream);
        upstreamRes.once('close', () => {
          if (!upstreamRes.complete) abortDownstream();
        });

        if (!res.headersSent) {
          res.writeHead(upstreamRes.statusCode ?? 502, upstreamRes.headers);
        }
        upstreamRes.pipe(res);
      },
    );

    upstreamReq.on('timeout', () => {
      upstreamReq.destroy(new Error('upstream timeout'));
    });

    upstreamReq.on('error', () => {
      untrackRequestSocket();
      if (!res.headersSent) {
        res.writeHead(502, { 'X-Proxy-Error': 'upstream-connect-failed', Connection: 'close' });
        if (!res.writableEnded) res.end();
      } else if (!res.writableEnded && !res.destroyed) {
        res.destroy();
      }
    });

    const onResClose = () => {
      if (!upstreamReq.destroyed) upstreamReq.destroy();
    };
    res.once('close', onResClose);
    res.once('finish', () => {
      res.off('close', onResClose);
    });

    req.resume();
    req.pipe(upstreamReq);
  }

  private async handleSocks5(socket: Socket): Promise<void> {
    const reader = new SocketByteReader(socket);
    try {
      // 1. Greeting: VER(1) NMETHODS(1) METHODS(NMETHODS)
      const header = await reader.readExact(2);
      if (header[0] !== 0x05) {
        socket.destroy();
        return;
      }
      const nMethods = header[1]!;
      const methods = nMethods > 0 ? await reader.readExact(nMethods) : Buffer.alloc(0);
      if (!methods.includes(0x02)) {
        // Require RFC 1929 Username/Password auth (0x02).
        socket.end(Buffer.from([0x05, 0xff]));
        return;
      }
      socket.write(Buffer.from([0x05, 0x02]));

      // 2. RFC 1929 Username/Password subnegotiation: VER(1=0x01) ULEN(1) UNAME PLEN(1) PASSWD
      const authVerAndULen = await reader.readExact(2);
      if (authVerAndULen[0] !== 0x01) {
        socket.end(Buffer.from([0x01, 0x01]));
        return;
      }
      const uLen = authVerAndULen[1]!;
      const usernameBuf = uLen > 0 ? await reader.readExact(uLen) : Buffer.alloc(0);
      const pLenBuf = await reader.readExact(1);
      const pLen = pLenBuf[0]!;
      const passwordBuf = pLen > 0 ? await reader.readExact(pLen) : Buffer.alloc(0);

      const authed = this.authenticate(usernameBuf.toString('utf8'), passwordBuf.toString('utf8'));
      if (!authed) {
        socket.end(Buffer.from([0x01, 0x01]));
        return;
      }
      this.trackSocket(socket, authed.session);
      socket.write(Buffer.from([0x01, 0x00]));

      // 3. Request: VER(1) CMD(1) RSV(1) ATYP(1) DST.ADDR DST.PORT(2)
      const reqHead = await reader.readExact(4);
      if (reqHead[0] !== 0x05) {
        socket.destroy();
        return;
      }
      const cmd = reqHead[1]!;
      const atyp = reqHead[3]!;
      if (cmd !== 0x01) {
        socket.end(socks5ReplyBuffer(0x07)); // Command not supported
        return;
      }

      let rawHost: string;
      if (atyp === 0x01) {
        const addrBuf = await reader.readExact(4);
        rawHost = formatIpv4FromBytes(addrBuf, 0);
      } else if (atyp === 0x03) {
        const lenBuf = await reader.readExact(1);
        const domainBuf = lenBuf[0]! > 0 ? await reader.readExact(lenBuf[0]!) : Buffer.alloc(0);
        rawHost = domainBuf.toString('utf8');
      } else if (atyp === 0x04) {
        const addrBuf = await reader.readExact(16);
        rawHost = formatIpv6FromBytes(addrBuf, 0);
      } else {
        socket.end(socks5ReplyBuffer(0x08)); // Address type not supported
        return;
      }

      const portBuf = await reader.readExact(2);
      const port = portBuf.readUInt16BE(0);
      if (port < 1 || port > 65535) {
        socket.end(socks5ReplyBuffer(0x02));
        return;
      }

      const resolved = await this.authorizeAndResolve(
        authed.session,
        authed.cmdId,
        rawHost,
        port,
        'socks5',
        socket,
      );
      if (!resolved.ok) {
        const rep = resolved.code === 'dns-lookup-failed' ? 0x04 : 0x02;
        socket.end(socks5ReplyBuffer(rep));
        return;
      }

      const trailing = reader.detach();
      if (socket.destroyed) return;

      const upstream = net.createConnection({
        host: resolved.address,
        port,
        family: resolved.family,
        timeout: this.connectTimeoutMs,
      });
      this.trackSocket(upstream, authed.session);

      let connected = false;
      upstream.once('connect', () => {
        connected = true;
        upstream.setTimeout(0);
        if (socket.destroyed) {
          upstream.destroy();
          return;
        }
        socket.write(socks5ReplyBuffer(0x00));
        if (trailing.length > 0) upstream.write(trailing);
        upstream.pipe(socket);
        socket.pipe(upstream);
      });

      upstream.once('timeout', () => {
        if (!connected) {
          upstream.destroy();
          if (!socket.destroyed && socket.writable) socket.end(socks5ReplyBuffer(0x04));
        }
      });

      upstream.on('error', (err: NodeJS.ErrnoException) => {
        if (!connected) {
          const rep = err.code === 'ECONNREFUSED' ? 0x05 : 0x04;
          if (!socket.destroyed && socket.writable) socket.end(socks5ReplyBuffer(rep));
        } else {
          socket.destroy();
        }
      });

      socket.on('close', () => {
        if (!upstream.destroyed) upstream.destroy();
      });
    } catch {
      reader.detach();
      if (!socket.destroyed) socket.destroy();
    }
  }
}

/** Deterministic incremental byte reader for SOCKS5 handshake framing (handles fragmented TCP reads). */
class SocketByteReader {
  private readonly socket: Socket;
  private buf: Buffer = Buffer.alloc(0);
  private ended = false;
  private waiter: { need: number; resolve: (b: Buffer) => void; reject: (e: Error) => void } | undefined;

  constructor(socket: Socket) {
    this.socket = socket;
    this.socket.on('data', this.onData);
    this.socket.on('end', this.onEnd);
    this.socket.on('close', this.onEnd);
    this.socket.on('error', this.onError);
  }

  private readonly onData = (chunk: Buffer) => {
    this.buf = this.buf.length === 0 ? chunk : Buffer.concat([this.buf, chunk]);
    this.flush();
  };

  private readonly onEnd = () => {
    this.ended = true;
    if (this.waiter) {
      const w = this.waiter;
      this.waiter = undefined;
      w.reject(new Error('unexpected EOF during SOCKS5 handshake'));
    }
  };

  private readonly onError = (err: Error) => {
    this.ended = true;
    if (this.waiter) {
      const w = this.waiter;
      this.waiter = undefined;
      w.reject(err);
    }
  };

  private flush(): void {
    if (!this.waiter) return;
    if (this.buf.length >= this.waiter.need) {
      const w = this.waiter;
      this.waiter = undefined;
      const slice = this.buf.subarray(0, w.need);
      this.buf = this.buf.subarray(w.need);
      w.resolve(slice);
    }
  }

  readExact(n: number): Promise<Buffer> {
    if (n === 0) return Promise.resolve(Buffer.alloc(0));
    if (this.buf.length >= n) {
      const slice = this.buf.subarray(0, n);
      this.buf = this.buf.subarray(n);
      return Promise.resolve(slice);
    }
    if (this.ended) return Promise.reject(new Error('unexpected EOF during SOCKS5 handshake'));
    return new Promise((resolve, reject) => {
      this.waiter = { need: n, resolve, reject };
    });
  }

  detach(): Buffer {
    this.socket.off('data', this.onData);
    this.socket.off('end', this.onEnd);
    this.socket.off('close', this.onEnd);
    this.socket.off('error', this.onError);
    const remaining = this.buf;
    this.buf = Buffer.alloc(0);
    return remaining;
  }
}

function shellSingleQuote(s: string): string {
  return `'${s.replace(/'/g, `'\\''`)}'`;
}

/**
 * Builds a POSIX `/bin/sh` `GIT_SSH_COMMAND` that tunnels SSH (`%h:%p`) over authenticated
 * HTTP `CONNECT` to the loopback `SandboxProxy` and fails closed on non-200 responses.
 */
export function buildSshProxyCommand(proxyHost: string, proxyPort: number): string {
  // Uses `node` (always available alongside the Superspace host) via POSIX `/bin/sh -c`
  // reading credentials from `$HTTPS_PROXY` so secrets are never embedded in command argv.
  const nodeTunnel = [
    'const net=require("node:net");',
    'const [host,port]=process.argv.slice(1);',
    'const target=(host.includes(":")&&!host.startsWith("[")?"["+host+"]":host)+":"+port;',
    'const u=new URL(process.env.HTTPS_PROXY||process.env.HTTP_PROXY||"");',
    'const auth=Buffer.from(decodeURIComponent(u.username)+":"+decodeURIComponent(u.password)).toString("base64");',
    `const s=net.createConnection({host:${JSON.stringify(proxyHost)},port:${proxyPort}});`,
    's.on("error",()=>process.exit(1));',
    'let buf=Buffer.alloc(0),ok=false;',
    's.on("connect",()=>{s.write("CONNECT "+target+" HTTP/1.1\\r\\nHost: "+target+"\\r\\nProxy-Authorization: Basic "+auth+"\\r\\n\\r\\n");});',
    's.on("data",(c)=>{if(ok){process.stdout.write(c);return;}buf=Buffer.concat([buf,c]);const i=buf.indexOf("\\r\\n\\r\\n");if(i<0)return;const head=buf.subarray(0,i).toString("utf8");if(!/^HTTP\\/1\\.[01] 200\\b/.test(head)){process.exit(1);}ok=true;const rest=buf.subarray(i+4);if(rest.length)process.stdout.write(rest);process.stdin.pipe(s);});',
    's.on("end",()=>process.exit(ok?0:1));',
  ].join('');
  const shCmd = `/bin/sh -c ${shellSingleQuote(`exec node -e ${shellSingleQuote(nodeTunnel)} "$1" "$2"`)} _ %h %p`;
  return `ssh -o ControlMaster=no -o ControlPath=none -o ProxyCommand=${shellSingleQuote(shCmd)}`;
}

/**
 * Builds standard proxy environment variables for a sandboxed child process bound to a
 * loopback `SandboxProxy` instance with per-session ephemeral authentication.
 */
export function buildProxyEnv(proxyAddr: ProxyAddress, sessionAuth: ProxySessionAuth): Record<string, string> {
  const host = proxyAddr.host || '127.0.0.1';
  const urlHost = host.includes(':') && !host.startsWith('[') ? `[${host}]` : host;
  const port = proxyAddr.port;
  // Percent-encode the entire userinfo username (including `/` between sessionId and cmdId)
  // so RFC 3986 URL parsers (Node `NODE_USE_ENV_PROXY=1` / undici, curl, git) never split the
  // authority at `/`.
  const rawUser = sessionAuth.cmdId
    ? encodeURIComponent(`${sessionAuth.sessionId}/${sessionAuth.cmdId}`)
    : encodeURIComponent(sessionAuth.sessionId);
  const rawPass = encodeURIComponent(sessionAuth.token);
  const httpUrl = `http://${rawUser}:${rawPass}@${urlHost}:${port}`;
  const socksUrl = `socks5h://${rawUser}:${rawPass}@${urlHost}:${port}`;
  const noProxyEntries = ['localhost', '127.0.0.1', '::1', ...(sessionAuth.noProxyExtra ?? [])];
  const noProxy = [...new Set(noProxyEntries)].join(',');

  const env: Record<string, string> = {
    HTTP_PROXY: httpUrl,
    HTTPS_PROXY: httpUrl,
    ALL_PROXY: socksUrl,
    http_proxy: httpUrl,
    https_proxy: httpUrl,
    all_proxy: socksUrl,
    NO_PROXY: noProxy,
    no_proxy: noProxy,
    NODE_USE_ENV_PROXY: '1',
    GIT_CONFIG_PARAMETERS: `'http.proxyAuthMethod=basic'`,
    JAVA_TOOL_OPTIONS: '-Djava.net.preferIPv4Stack=true',
  };

  if (sessionAuth.includeSshHelper !== false) {
    env.GIT_SSH_COMMAND = buildSshProxyCommand(host, port);
  }

  return env;
}
