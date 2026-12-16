// Zero-content Web Push sender (RFC 8291 aes128gcm + RFC 8292 VAPID ES256) using Node built-in crypto.
//
// Security & privacy invariants (AGENTS.md):
// - Zero session content EVER leaves Oskar's machine: payloads contain ONLY `{ n: count }`, `{ goal: 'attention' | 'finished' }`, or `{ test: true }`.
// - VAPID private key and subscriptions are stored strictly inside `stateDir` with `0600` permissions.
// - Subscription endpoints are validated strictly against official browser Push Service HTTPS origins
//   to prevent SSRF.

import {
  createCipheriv,
  createECDH,
  createPrivateKey,
  createPublicKey,
  generateKeyPairSync,
  hkdfSync,
  randomBytes,
  sign as cryptoSign,
  type KeyObject,
} from 'node:crypto';
import { chmodSync, lstatSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import type { GoalRecord, GoalStatus } from '../shared/types.ts';
import type { Db } from './db.ts';

export interface StoredPushSubscription {
  endpoint: string;
  keys: {
    p256dh: string;
    auth: string;
  };
  device?: string;
  createdAt: number;
}

export interface VapidKeys {
  publicKey: string; // 65-byte uncompressed P-256 point, base64url
  privateKeyPem: string;
}

export type GoalPushKind = 'attention' | 'finished';

/** Static zero-content push copy rendered locally by the Service Worker (never sent dynamically). */
export const GOAL_PUSH_COPY: Record<GoalPushKind, string> = {
  attention: 'A goal needs your attention',
  finished: 'A goal finished',
};

export interface ZeroContentPushPayload {
  /** Number of agents currently needing Oskar (>= 1), omitted for test and goal pings. */
  n?: number;
  /** True only for explicit "Send test" verification pings from Settings. */
  test?: true;
  /** Strictly closed zero-content Goal transition category (NEVER session/goal prose). */
  goal?: GoalPushKind;
}

/** Maps a Goal transition status to a strictly zero-content push payload (or undefined if silent). */
export function goalPushPayloadForStatus(status: GoalStatus): ZeroContentPushPayload | undefined {
  if (status === 'needs_human' || status === 'exhausted') return { goal: 'attention' };
  if (status === 'met') return { goal: 'finished' };
  return undefined;
}

const MAX_SUBSCRIPTIONS = 20;
const PUSH_TIMEOUT_MS = 10_000;
const COALESCE_COOLDOWN_MS = 10_000;

/** Strict allowlist of official browser Web Push service hosts (eliminates SSRF). */
const ALLOWED_PUSH_HOST_PATTERNS: readonly RegExp[] = [
  /^[a-z0-9-]+\.push\.apple\.com$/i,
  /^fcm\.googleapis\.com$/i,
  /^updates\.push\.services\.mozilla\.com$/i,
  /^[a-z0-9-]+\.push\.services\.mozilla\.com$/i,
  /^[a-z0-9-]+\.notify\.windows\.com$/i,
];

export function b64urlEncode(buf: Buffer | Uint8Array): string {
  return Buffer.from(buf).toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '');
}

export function b64urlDecode(str: string): Buffer {
  const padded = str.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (str.length % 4)) % 4);
  return Buffer.from(padded, 'base64');
}

export function isAllowedPushEndpoint(endpoint: string): boolean {
  if (!endpoint || endpoint.length > 1024) return false;
  let parsed: URL;
  try {
    parsed = new URL(endpoint);
  } catch {
    return false;
  }
  if (parsed.protocol !== 'https:') return false;
  if (parsed.username || parsed.password) return false;
  if (parsed.port && parsed.port !== '443') return false;
  return ALLOWED_PUSH_HOST_PATTERNS.some((re) => re.test(parsed.hostname));
}

export function validatePushSubscription(raw: unknown): { endpoint: string; keys: { p256dh: string; auth: string } } {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    throw new Error('Invalid push subscription object');
  }
  const rec = raw as Record<string, unknown>;
  const endpoint = typeof rec.endpoint === 'string' ? rec.endpoint.trim() : '';
  if (!isAllowedPushEndpoint(endpoint)) {
    throw new Error('Push endpoint must be an HTTPS official browser push service URL');
  }
  const keys = rec.keys as Record<string, unknown> | undefined;
  const p256dh = typeof keys?.p256dh === 'string' ? keys.p256dh.trim() : '';
  const auth = typeof keys?.auth === 'string' ? keys.auth.trim() : '';
  if (!p256dh || !auth) throw new Error('Missing push encryption keys');
  const pubBuf = b64urlDecode(p256dh);
  const authBuf = b64urlDecode(auth);
  if (pubBuf.length !== 65 || pubBuf[0] !== 0x04) {
    throw new Error('Invalid p256dh public key');
  }
  if (authBuf.length !== 16) {
    throw new Error('Invalid push auth secret');
  }
  return { endpoint, keys: { p256dh, auth } };
}

/** Extracts raw 65-byte uncompressed P-256 public key from a Node KeyObject (SPKI DER ends with 65-byte point). */
function exportUncompressedP256PublicKey(pubKey: KeyObject): Buffer {
  const der = pubKey.export({ type: 'spki', format: 'der' }) as Buffer;
  const raw = der.subarray(der.length - 65);
  if (raw.length !== 65 || raw[0] !== 0x04) {
    throw new Error('Unexpected P-256 public key encoding');
  }
  return Buffer.from(raw);
}

/** Generates a fresh P-256 VAPID key pair. */
export function generateVapidKeys(): VapidKeys {
  const { publicKey, privateKey } = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const rawPub = exportUncompressedP256PublicKey(publicKey);
  const privateKeyPem = privateKey.export({ type: 'pkcs8', format: 'pem' }).toString();
  return {
    publicKey: b64urlEncode(rawPub),
    privateKeyPem,
  };
}

/** Builds an RFC 8292 VAPID Authorization header (`vapid t=<es256-jwt>, k=<pub>`). */
export function buildVapidAuthHeader(endpoint: string, keys: VapidKeys, nowSec = Math.floor(Date.now() / 1000)): string {
  const aud = new URL(endpoint).origin;
  const header = b64urlEncode(Buffer.from(JSON.stringify({ typ: 'JWT', alg: 'ES256' })));
  const payload = b64urlEncode(
    Buffer.from(
      JSON.stringify({
        aud,
        exp: nowSec + 12 * 3600,
        sub: 'mailto:superspace@localhost',
      }),
    ),
  );
  const signingInput = `${header}.${payload}`;
  const privKey = createPrivateKey(keys.privateKeyPem);
  const sig = cryptoSign('sha256', Buffer.from(signingInput), {
    key: privKey,
    dsaEncoding: 'ieee-p1363',
  });
  return `vapid t=${signingInput}.${b64urlEncode(sig)}, k=${keys.publicKey}`;
}

/**
 * Encrypts a strictly zero-content payload per RFC 8291 (`aes128gcm`) + RFC 8188 record framing.
 * Exported for round-trip cryptographic verification in unit tests.
 */
export function encryptWebPushPayload(
  plaintext: Buffer,
  uaPublicKeyB64: string,
  authSecretB64: string,
  opts?: { salt?: Buffer; serverEcdh?: ReturnType<typeof createECDH> },
): Buffer {
  const uaPub = b64urlDecode(uaPublicKeyB64);
  const authSecret = b64urlDecode(authSecretB64);
  if (uaPub.length !== 65 || uaPub[0] !== 0x04) throw new Error('Invalid subscriber p256dh key');
  if (authSecret.length !== 16) throw new Error('Invalid subscriber auth secret');

  const ecdh = opts?.serverEcdh ?? createECDH('prime256v1');
  if (!opts?.serverEcdh) ecdh.generateKeys();
  const asPub = ecdh.getPublicKey(); // 65-byte uncompressed point
  const ecdhSecret = ecdh.computeSecret(uaPub);
  const salt = opts?.salt ?? randomBytes(16);

  // RFC 8291 §3.3: IKM = HKDF(salt=auth_secret, ikm=ecdh_secret, info="WebPush: info\0" || ua_pub || as_pub, L=32)
  const keyInfo = Buffer.concat([Buffer.from('WebPush: info\x00', 'utf8'), uaPub, asPub]);
  const ikm = Buffer.from(hkdfSync('sha256', ecdhSecret, authSecret, keyInfo, 32));

  // RFC 8291 §3.4: CEK (16 bytes) and NONCE (12 bytes)
  const cek = Buffer.from(hkdfSync('sha256', ikm, salt, Buffer.from('Content-Encoding: aes128gcm\x00', 'utf8'), 16));
  const nonce = Buffer.from(hkdfSync('sha256', ikm, salt, Buffer.from('Content-Encoding: nonce\x00', 'utf8'), 12));

  // RFC 8188 final record delimiter (0x02) + AES-128-GCM
  const padded = Buffer.concat([plaintext, Buffer.from([0x02])]);
  const cipher = createCipheriv('aes-128-gcm', cek, nonce);
  const encrypted = Buffer.concat([cipher.update(padded), cipher.final()]);
  const tag = cipher.getAuthTag();

  // RFC 8188 header: salt(16) || rs(4) || idlen(1 = 65) || as_pub(65)
  const header = Buffer.allocUnsafe(16 + 4 + 1 + asPub.length);
  salt.copy(header, 0);
  header.writeUInt32BE(4096, 16);
  header.writeUInt8(asPub.length, 20);
  asPub.copy(header, 21);

  return Buffer.concat([header, encrypted, tag]);
}

function writeAtomicPrivate(path: string, data: unknown): void {
  const tmp = `${path}.${process.pid}.${Date.now()}.tmp`;
  writeFileSync(tmp, JSON.stringify(data, null, 2) + '\n', { mode: 0o600 });
  renameSync(tmp, path);
}

function readPrivateJsonFile(filePath: string): unknown | undefined {
  let st;
  try {
    st = lstatSync(filePath);
  } catch (err) {
    if ((err as NodeJS.ErrnoException)?.code === 'ENOENT') return undefined;
    throw err;
  }
  if (st.isSymbolicLink() || !st.isFile()) {
    throw new Error(`Refusing non-regular or symlinked secret file: ${filePath}`);
  }
  if ((st.mode & 0o777) !== 0o600) {
    chmodSync(filePath, 0o600);
  }
  try {
    return JSON.parse(readFileSync(filePath, 'utf8'));
  } catch {
    return undefined;
  }
}

/** Host-owned zero-content Web Push manager (persisted in stateDir with 0600 permissions). */
export class PushManager {
  private readonly vapidPath: string;
  private readonly subsPath: string;
  private vapid: VapidKeys;
  private subs: StoredPushSubscription[];
  private lastPingAt = 0;
  private pendingCount: number | undefined;
  private pendingGoal: GoalPushKind | undefined;
  private pendingGoalCallbacks: Array<(delivered: number) => void> = [];
  private trailingTimer: NodeJS.Timeout | undefined;
  private readonly cooldownMs: number;
  private readonly fetchImpl: typeof fetch;

  constructor(stateDir: string, opts: { cooldownMs?: number; fetchImpl?: typeof fetch } = {}) {
    mkdirSync(stateDir, { recursive: true, mode: 0o700 });
    this.cooldownMs = opts.cooldownMs ?? COALESCE_COOLDOWN_MS;
    this.fetchImpl = opts.fetchImpl ?? fetch;
    this.vapidPath = join(stateDir, 'vapid.json');
    this.subsPath = join(stateDir, 'push-subs.json');
    this.vapid = this.loadOrCreateVapid();
    this.subs = this.loadSubs();
  }

  private loadOrCreateVapid(): VapidKeys {
    const parsed = readPrivateJsonFile(this.vapidPath) as Partial<VapidKeys> | undefined;
    if (parsed && typeof parsed.publicKey === 'string' && typeof parsed.privateKeyPem === 'string') {
      try {
        createPrivateKey(parsed.privateKeyPem);
        createPublicKey(createPrivateKey(parsed.privateKeyPem));
        return { publicKey: parsed.publicKey, privateKeyPem: parsed.privateKeyPem };
      } catch {
        // Regenerate if corrupt.
      }
    }
    const fresh = generateVapidKeys();
    writeAtomicPrivate(this.vapidPath, fresh);
    return fresh;
  }

  private loadSubs(): StoredPushSubscription[] {
    const parsed = readPrivateJsonFile(this.subsPath);
    if (!Array.isArray(parsed)) return [];
    return parsed.filter(
      (s): s is StoredPushSubscription =>
        Boolean(s && typeof s.endpoint === 'string' && isAllowedPushEndpoint(s.endpoint) && s.keys?.p256dh && s.keys?.auth),
    );
  }

  private saveSubs(): void {
    writeAtomicPrivate(this.subsPath, this.subs);
  }

  publicKey(): string {
    return this.vapid.publicKey;
  }

  subscriptionCount(): number {
    return this.subs.length;
  }

  hasEndpoint(endpoint: string): boolean {
    return this.subs.some((s) => s.endpoint === endpoint);
  }

  subscribe(raw: unknown, device?: string): { count: number } {
    const valid = validatePushSubscription(raw);
    const now = Date.now();
    const existingIdx = this.subs.findIndex((s) => s.endpoint === valid.endpoint);
    const entry: StoredPushSubscription = {
      ...valid,
      ...(device ? { device: device.slice(0, 64) } : {}),
      createdAt: now,
    };
    if (existingIdx >= 0) {
      this.subs[existingIdx] = entry;
    } else {
      this.subs.push(entry);
      if (this.subs.length > MAX_SUBSCRIPTIONS) {
        this.subs = this.subs.slice(this.subs.length - MAX_SUBSCRIPTIONS);
      }
    }
    this.saveSubs();
    return { count: this.subs.length };
  }

  unsubscribe(endpoint: string): { count: number } {
    const next = this.subs.filter((s) => s.endpoint !== endpoint);
    if (next.length !== this.subs.length) {
      this.subs = next;
      this.saveSubs();
    }
    return { count: this.subs.length };
  }

  /** Cancels any pending trailing coalesced notification timer (for clean shutdown/tests). */
  dispose(): void {
    if (this.trailingTimer) {
      clearTimeout(this.trailingTimer);
      this.trailingTimer = undefined;
    }
    this.pendingCount = undefined;
    this.pendingGoal = undefined;
    for (const cb of this.pendingGoalCallbacks.splice(0)) {
      try {
        cb(0);
      } catch {
        // Ignore callback error on dispose.
      }
    }
  }

  private scheduleTrailingFlush(delayMs: number): void {
    if (this.trailingTimer) return;
    this.trailingTimer = setTimeout(() => {
      this.trailingTimer = undefined;
      if (this.subs.length === 0) {
        this.pendingCount = undefined;
        this.pendingGoal = undefined;
        for (const cb of this.pendingGoalCallbacks.splice(0)) cb(0);
        return;
      }
      // Runtime blockers ALWAYS take precedence over Goal pings; if both arrived during cooldown,
      // deliver the runtime blocker first and keep the Goal ping queued for the next cooldown window!
      if (this.pendingCount !== undefined) {
        const count = this.pendingCount;
        this.pendingCount = undefined;
        void this.sendPing({ n: count }, { force: false })
          .catch(() => {})
          .finally(() => {
            if (this.pendingGoal !== undefined && this.subs.length > 0) {
              this.scheduleTrailingFlush(Math.max(1, this.cooldownMs));
            }
          });
        return;
      }
      if (this.pendingGoal !== undefined) {
        const goalKind = this.pendingGoal;
        const callbacks = this.pendingGoalCallbacks.splice(0);
        this.pendingGoal = undefined;
        void this.sendPing({ goal: goalKind }, { force: false })
          .then((res) => {
            for (const cb of callbacks) cb(res.sent);
          })
          .catch(() => {
            for (const cb of callbacks) cb(0);
          });
      }
    }, Math.max(1, delayMs));
    this.trailingTimer.unref();
  }

  /** Sends a strictly zero-content ping (`{ n }`, `{ goal }`, or `{ test: true }`) to subscribed devices (pruning 404/410s). */
  async sendPing(
    payload: ZeroContentPushPayload,
    opts: { force?: boolean; targetEndpoint?: string; onDelivered?: (sent: number) => void } = {},
  ): Promise<{ sent: number; failed: number; pruned: number; queued?: boolean }> {
    const targets = opts.targetEndpoint
      ? this.subs.filter((s) => s.endpoint === opts.targetEndpoint)
      : this.subs;
    if (!targets.length) return { sent: 0, failed: 0, pruned: 0 };

    const now = Date.now();
    const waitMs = this.cooldownMs - (now - this.lastPingAt);
    if (!opts.force && waitMs > 0) {
      // Trailing-edge coalescing: runtime blockers ALWAYS keep priority; Goal pings never overwrite `pendingCount`.
      if (payload.goal === 'attention' || payload.goal === 'finished') {
        if (this.pendingGoal !== 'attention') this.pendingGoal = payload.goal;
        if (opts.onDelivered) this.pendingGoalCallbacks.push(opts.onDelivered);
      } else {
        const count = Math.max(1, Math.floor(payload.n ?? 1));
        this.pendingCount = count;
      }
      this.scheduleTrailingFlush(waitMs);
      return { sent: 0, failed: 0, pruned: 0, queued: true };
    }
    if (!opts.force) {
      this.lastPingAt = now;
      if (payload.goal) {
        this.pendingGoal = undefined;
      } else if (!payload.test) {
        this.pendingCount = undefined;
      }
    }

    // Enforce zero-content invariant at wire serialization: ONLY `{ test: true }`, `{ goal }`, or `{ n }`.
    const wireObj: ZeroContentPushPayload = payload.test
      ? { test: true }
      : payload.goal === 'attention' || payload.goal === 'finished'
        ? { goal: payload.goal }
        : { n: Math.max(1, Math.floor(payload.n ?? 1)) };
    const plainBuf = Buffer.from(JSON.stringify(wireObj), 'utf8');

    let sent = 0;
    let failed = 0;
    const expired = new Set<string>();

    await Promise.all(
      targets.map(async (sub) => {
        try {
          const body = encryptWebPushPayload(plainBuf, sub.keys.p256dh, sub.keys.auth);
          const auth = buildVapidAuthHeader(sub.endpoint, this.vapid);
          const ac = new AbortController();
          const timer = setTimeout(() => ac.abort(), PUSH_TIMEOUT_MS);
          try {
            // Reject HTTP redirects (`redirect: 'error'`) so push endpoints cannot escape our allowlist.
            const res = await this.fetchImpl(sub.endpoint, {
              method: 'POST',
              redirect: 'error',
              headers: {
                Authorization: auth,
                'Content-Encoding': 'aes128gcm',
                'Content-Type': 'application/octet-stream',
                'Content-Length': String(body.length),
                TTL: '300',
                Urgency: 'high',
                Topic: payload.test ? 'superspace-test' : payload.goal ? 'superspace-goal' : 'superspace-needs-you',
              },
              body: new Uint8Array(body),
              signal: ac.signal,
            });
            if (res.status === 404 || res.status === 410) {
              expired.add(sub.endpoint);
              failed++;
            } else if (res.ok) {
              sent++;
            } else {
              failed++;
            }
          } finally {
            clearTimeout(timer);
          }
        } catch {
          failed++;
        }
      }),
    );

    if (expired.size > 0) {
      this.subs = this.subs.filter((s) => !expired.has(s.endpoint));
      this.saveSubs();
    }
    return { sent, failed, pruned: expired.size };
  }
}

/**
 * Durable `(goal.id, goal.revision)` deduplicated zero-content Goal transition notifier.
 * Only commits the dedupe row AFTER transport confirms `sent > 0`, so transient failures can retry
 * while delivered notifications never spam across host restarts.
 */
export class GoalPushNotifier {
  private readonly push: PushManager;
  private readonly db: Db;
  private readonly now: () => number;
  private readonly inFlight = new Set<string>();

  constructor(push: PushManager, db: Db, now: () => number = () => Date.now()) {
    this.push = push;
    this.db = db;
    this.now = now;
    this.db.sql.exec(`
      CREATE TABLE IF NOT EXISTS goal_push_sent (
        goal_id TEXT NOT NULL,
        revision INTEGER NOT NULL,
        sent_at INTEGER NOT NULL,
        PRIMARY KEY (goal_id, revision)
      );
    `);
  }

  private recordSent(goalId: string, revision: number): void {
    try {
      this.db.sql
        .prepare('INSERT OR IGNORE INTO goal_push_sent (goal_id, revision, sent_at) VALUES (?, ?, ?)')
        .run(goalId, revision, this.now());
    } catch {
      // Ignore if DB was closed during shutdown.
    }
  }

  async notify(
    goal: Pick<GoalRecord, 'id' | 'revision' | 'status'>,
  ): Promise<{ sent: boolean; deduped?: boolean; queued?: boolean; payload?: ZeroContentPushPayload }> {
    const payload = goalPushPayloadForStatus(goal.status);
    if (!payload) return { sent: false };
    const existing = this.db.sql
      .prepare('SELECT 1 FROM goal_push_sent WHERE goal_id = ? AND revision = ?')
      .get(goal.id, goal.revision);
    if (existing) {
      return { sent: false, deduped: true, payload };
    }
    const key = `${goal.id}:${goal.revision}`;
    if (this.inFlight.has(key)) {
      return { sent: false, deduped: true, payload };
    }
    if (this.push.subscriptionCount() === 0) {
      return { sent: false, payload };
    }

    this.inFlight.add(key);
    try {
      const res = await this.push.sendPing(payload, {
        onDelivered: (delivered) => {
          this.inFlight.delete(key);
          if (delivered > 0) this.recordSent(goal.id, goal.revision);
        },
      });
      if (res.queued) {
        return { sent: false, queued: true, payload };
      }
      this.inFlight.delete(key);
      if (res.sent > 0) {
        this.recordSent(goal.id, goal.revision);
        return { sent: true, payload };
      }
      return { sent: false, payload };
    } catch {
      this.inFlight.delete(key);
      return { sent: false, payload };
    }
  }
}
