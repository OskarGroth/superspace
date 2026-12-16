import { createDecipheriv, createECDH, createPublicKey, hkdfSync, randomBytes, verify as cryptoVerify } from 'node:crypto';
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import {
  b64urlDecode,
  b64urlEncode,
  buildVapidAuthHeader,
  encryptWebPushPayload,
  generateVapidKeys,
  GOAL_PUSH_COPY,
  GoalPushNotifier,
  goalPushPayloadForStatus,
  isAllowedPushEndpoint,
  PushManager,
  validatePushSubscription,
} from '../server/push.ts';
import { Db } from '../server/db.ts';
import {
  audioExtensionForMime,
  cleanTranscript,
  getTranscribeStatus,
  sanitizePromptHint,
  transcribeAudio,
  TranscribeError,
} from '../server/transcribe.ts';

/** Standard RFC 8291 aes128gcm decryptor used to verify our encryptor produces browser-compatible ciphertexts. */
function decryptWebPushPayload(ciphertext: Buffer, uaEcdh: ReturnType<typeof createECDH>, authSecret: Buffer): Buffer {
  const salt = ciphertext.subarray(0, 16);
  const rs = ciphertext.readUInt32BE(16);
  const idlen = ciphertext.readUInt8(20);
  expect(rs).toBe(4096);
  expect(idlen).toBe(65);
  const asPub = ciphertext.subarray(21, 21 + idlen);
  const encAndTag = ciphertext.subarray(21 + idlen);
  const enc = encAndTag.subarray(0, encAndTag.length - 16);
  const tag = encAndTag.subarray(encAndTag.length - 16);

  const uaPub = uaEcdh.getPublicKey();
  const ecdhSecret = uaEcdh.computeSecret(asPub);
  const keyInfo = Buffer.concat([Buffer.from('WebPush: info\x00', 'utf8'), uaPub, asPub]);
  const ikm = Buffer.from(hkdfSync('sha256', ecdhSecret, authSecret, keyInfo, 32));
  const cek = Buffer.from(hkdfSync('sha256', ikm, salt, Buffer.from('Content-Encoding: aes128gcm\x00', 'utf8'), 16));
  const nonce = Buffer.from(hkdfSync('sha256', ikm, salt, Buffer.from('Content-Encoding: nonce\x00', 'utf8'), 12));

  const decipher = createDecipheriv('aes-128-gcm', cek, nonce);
  decipher.setAuthTag(tag);
  const padded = Buffer.concat([decipher.update(enc), decipher.final()]);
  // Strip trailing 0x00 padding and final 0x02 delimiter (RFC 8188).
  let end = padded.length - 1;
  while (end >= 0 && padded[end] === 0x00) end--;
  expect(padded[end]).toBe(0x02);
  return padded.subarray(0, end);
}

describe('local Metal Whisper transcription helpers', () => {
  it('validates allowed audio MIME types, sanitizes hints, and strips silence markers', () => {
    expect(audioExtensionForMime('audio/webm;codecs=opus')).toBe('.webm');
    expect(audioExtensionForMime('audio/mp4')).toBe('.m4a');
    expect(audioExtensionForMime('audio/wav')).toBe('.wav');
    expect(audioExtensionForMime('text/plain')).toBeUndefined();
    expect(audioExtensionForMime('application/octet-stream')).toBeUndefined();

    expect(sanitizePromptHint('superspace\n\x00repo')).toContain('superspace repo');
    expect(cleanTranscript('  Hello world! [BLANK_AUDIO]  ')).toBe('Hello world!');
    expect(cleanTranscript('[BLANK_AUDIO]')).toBe('');
    expect(cleanTranscript('(music) ...')).toBe('');
  });

  it('rejects empty and unsupported audio uploads cleanly', async () => {
    await expect(transcribeAudio(Buffer.alloc(0), 'audio/wav')).rejects.toThrow(TranscribeError);
    await expect(transcribeAudio(Buffer.from('hello'), 'text/html')).rejects.toMatchObject({ status: 415 });
  });

  it('transcribes a real WAV clip locally with Metal whisper-cli when installed', async () => {
    const status = getTranscribeStatus();
    const sampleWav = '/opt/homebrew/share/whisper.cpp/jfk.wav';
    if (!status.available || !existsSync(sampleWav)) return;
    const wav = readFileSync(sampleWav);
    const res = await transcribeAudio(wav, 'audio/wav', { hint: 'Superspace' });
    expect(res.text.toLowerCase()).toContain('fellow americans');
    expect(res.durationMs).toBeGreaterThan(0);
    expect(res.model).toBeTruthy();
  });
});

describe('zero-content Web Push (RFC 8291 aes128gcm + RFC 8292 VAPID + SSRF guard)', () => {
  it('enforces official HTTPS browser push endpoint allowlist (blocks SSRF)', () => {
    expect(isAllowedPushEndpoint('https://web.push.apple.com/QABCD123')).toBe(true);
    expect(isAllowedPushEndpoint('https://fcm.googleapis.com/fcm/send/abc')).toBe(true);
    expect(isAllowedPushEndpoint('https://updates.push.services.mozilla.com/wpush/v2/abc')).toBe(true);
    // Blocked SSRF / insecure origins
    expect(isAllowedPushEndpoint('http://web.push.apple.com/QABCD')).toBe(false);
    expect(isAllowedPushEndpoint('https://127.0.0.1:4317/api/health')).toBe(false);
    expect(isAllowedPushEndpoint('https://169.254.169.254/latest/meta-data')).toBe(false);
    expect(isAllowedPushEndpoint('https://evil.example.com/push')).toBe(false);
    expect(isAllowedPushEndpoint('https://user:pass@web.push.apple.com/a')).toBe(false);
  });

  it('round-trips RFC 8291 aes128gcm encryption and verifies RFC 8292 VAPID ES256 JWT', () => {
    const keys = generateVapidKeys();
    const rawPub = b64urlDecode(keys.publicKey);
    expect(rawPub.length).toBe(65);
    expect(rawPub[0]).toBe(0x04);

    // Verify VAPID JWT signature
    const authHeader = buildVapidAuthHeader('https://web.push.apple.com/QTEST', keys, 1_800_000_000);
    const match = /^vapid t=([^,]+), k=(.+)$/.exec(authHeader);
    expect(match).toBeTruthy();
    const [hdr, pay, sig] = match![1]!.split('.');
    const claims = JSON.parse(b64urlDecode(pay!).toString('utf8'));
    expect(claims.aud).toBe('https://web.push.apple.com');
    expect(claims.exp).toBe(1_800_000_000 + 12 * 3600);
    const pubKeyObj = createPublicKey({
      key: Buffer.concat([
        Buffer.from('3059301306072a8648ce3d020106082a8648ce3d030107034200', 'hex'),
        rawPub,
      ]),
      format: 'der',
      type: 'spki',
    });
    expect(
      cryptoVerify('sha256', Buffer.from(`${hdr}.${pay}`), { key: pubKeyObj, dsaEncoding: 'ieee-p1363' }, b64urlDecode(sig!)),
    ).toBe(true);

    // Verify RFC 8291 aes128gcm round-trip decrypt
    const ua = createECDH('prime256v1');
    ua.generateKeys();
    const authSecret = randomBytes(16);
    const plain = Buffer.from(JSON.stringify({ n: 2 }), 'utf8');
    const encrypted = encryptWebPushPayload(plain, b64urlEncode(ua.getPublicKey()), b64urlEncode(authSecret));
    const decrypted = decryptWebPushPayload(encrypted, ua, authSecret);
    expect(JSON.parse(decrypted.toString('utf8'))).toEqual({ n: 2 });
  });

  it('persists VAPID keys and subscriptions with 0600 permissions and validates keys strictly', () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-push-test-'));
    try {
      const mgr = new PushManager(dir);
      expect(b64urlDecode(mgr.publicKey()).length).toBe(65);
      expect(statSync(join(dir, 'vapid.json')).mode & 0o777).toBe(0o600);

      const ua = createECDH('prime256v1');
      ua.generateKeys();
      const sub = {
        endpoint: 'https://web.push.apple.com/QTEST_DEVICE',
        keys: {
          p256dh: b64urlEncode(ua.getPublicKey()),
          auth: b64urlEncode(randomBytes(16)),
        },
      };
      expect(validatePushSubscription(sub).endpoint).toBe(sub.endpoint);
      expect(mgr.subscribe(sub, 'iphone')).toEqual({ count: 1 });
      expect(mgr.hasEndpoint(sub.endpoint)).toBe(true);
      expect(statSync(join(dir, 'push-subs.json')).mode & 0o777).toBe(0o600);

      // Reload from disk fixes overly-permissive mode back to 0600 and preserves key & subscription
      chmodSync(join(dir, 'vapid.json'), 0o644);
      chmodSync(join(dir, 'push-subs.json'), 0o644);
      const mgr2 = new PushManager(dir);
      expect(mgr2.publicKey()).toBe(mgr.publicKey());
      expect(mgr2.subscriptionCount()).toBe(1);
      expect(statSync(join(dir, 'vapid.json')).mode & 0o777).toBe(0o600);
      expect(statSync(join(dir, 'push-subs.json')).mode & 0o777).toBe(0o600);
      expect(mgr2.unsubscribe(sub.endpoint)).toEqual({ count: 0 });
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('refuses symlinked secret files, rejects redirects, and coalesces trailing pings during cooldown', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-push-sec-'));
    try {
      const outside = join(dir, 'outside.json');
      writeFileSync(outside, '{}');
      const symDir = join(dir, 'sym');
      const mgrInit = new PushManager(symDir);
      expect(mgrInit.publicKey()).toBeTruthy();
      rmSync(join(symDir, 'vapid.json'));
      symlinkSync(outside, join(symDir, 'vapid.json'));
      expect(() => new PushManager(symDir)).toThrow(/symlinked/i);

      // Dangling symlink must also be rejected (not treated as absent by existsSync)
      rmSync(join(symDir, 'vapid.json'));
      symlinkSync(join(dir, 'nonexistent-target.json'), join(symDir, 'vapid.json'));
      expect(() => new PushManager(symDir)).toThrow(/symlinked/i);

      // Coalesced trailing push + redirect: 'error' verification
      const calls: { url: string; init: RequestInit | undefined }[] = [];
      const fakeFetch: typeof fetch = async (input, init) => {
        calls.push({ url: String(input), init });
        return new Response(null, { status: 201 });
      };
      const mgr = new PushManager(join(dir, 'live'), { cooldownMs: 80, fetchImpl: fakeFetch });
      const ua = createECDH('prime256v1');
      ua.generateKeys();
      mgr.subscribe({
        endpoint: 'https://web.push.apple.com/QCOALESCE',
        keys: { p256dh: b64urlEncode(ua.getPublicKey()), auth: b64urlEncode(randomBytes(16)) },
      });

      const first = await mgr.sendPing({ n: 1 });
      expect(first.sent).toBe(1);
      expect(calls[0]?.init?.redirect).toBe('error');

      // Second ping within cooldown is queued (not dropped!) and fires after cooldown expires
      const second = await mgr.sendPing({ n: 2 });
      expect(second.queued).toBe(true);
      expect(calls).toHaveLength(1);

      await new Promise((r) => setTimeout(r, 130));
      expect(calls).toHaveLength(2);
      mgr.dispose();
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('sends strictly zero-content Goal push payloads (zero objective/summary/checkCommand leakage) and dedupes (goal.id, revision) across restarts', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-goal-push-'));
    try {
      const db = Db.in(dir);
      const sentBodies: Buffer[] = [];
      const sentHeaders: Array<Record<string, string>> = [];
      const fakeFetch: typeof fetch = async (_input, init) => {
        sentBodies.push(Buffer.from(init?.body as Uint8Array));
        sentHeaders.push((init?.headers as Record<string, string>) ?? {});
        return new Response(null, { status: 201 });
      };

      const mgr = new PushManager(join(dir, 'push'), { cooldownMs: 0, fetchImpl: fakeFetch });
      const ua = createECDH('prime256v1');
      ua.generateKeys();
      const authSecret = randomBytes(16);
      mgr.subscribe({
        endpoint: 'https://web.push.apple.com/QGOALTEST',
        keys: {
          p256dh: b64urlEncode(ua.getPublicKey()),
          auth: b64urlEncode(authSecret),
        },
      });

      const notifier1 = new GoalPushNotifier(mgr, db);

      // Non-alert statuses never emit push notifications.
      expect((await notifier1.notify({ id: 'g-1', revision: 1, status: 'active' })).sent).toBe(false);
      expect((await notifier1.notify({ id: 'g-1', revision: 2, status: 'verifying' })).sent).toBe(false);
      expect(sentBodies).toHaveLength(0);

      // needs_human emits strictly `{ goal: 'attention' }` with zero secret leakage even if extra fields exist on the object!
      const secretGoal = {
        id: 'g-1',
        revision: 3,
        status: 'needs_human' as const,
        objective: 'SECRET_OBJECTIVE_DO_NOT_LEAK',
        summary: 'SECRET_SUMMARY_DO_NOT_LEAK',
        sessionTitle: 'SECRET_SESSION_TITLE',
        checkCommand: 'SECRET_CHECK_CMD',
      };
      const r1 = await notifier1.notify(secretGoal);
      expect(r1.sent).toBe(true);
      expect(sentBodies).toHaveLength(1);
      expect(sentHeaders[0]?.Topic).toBe('superspace-goal');
      const plain1 = decryptWebPushPayload(sentBodies[0]!, ua, authSecret).toString('utf8');
      expect(JSON.parse(plain1)).toEqual({ goal: 'attention' });
      expect(plain1).not.toContain('SECRET_');

      // Restart simulation: brand-new GoalPushNotifier on the same SQLite DB MUST dedupe (g-1, rev 3)!
      const notifier2 = new GoalPushNotifier(mgr, db);
      const dup = await notifier2.notify(secretGoal);
      expect(dup.sent).toBe(false);
      expect(dup.deduped).toBe(true);
      expect(sentBodies).toHaveLength(1);

      // New revision transitioning to 'met' emits strictly `{ goal: 'finished' }`.
      const r2 = await notifier2.notify({ ...secretGoal, revision: 4, status: 'met' });
      expect(r2.sent).toBe(true);
      expect(sentBodies).toHaveLength(2);
      const plain2 = decryptWebPushPayload(sentBodies[1]!, ua, authSecret).toString('utf8');
      expect(JSON.parse(plain2)).toEqual({ goal: 'finished' });
      expect(plain2).not.toContain('SECRET_');

      // Exhausted emits `{ goal: 'attention' }`.
      expect(goalPushPayloadForStatus('exhausted')).toEqual({ goal: 'attention' });
      expect(GOAL_PUSH_COPY.attention).toBe('A goal needs your attention');
      expect(GOAL_PUSH_COPY.finished).toBe('A goal finished');

      // Service Worker maps closed goal kinds to exact zero-content copy.
      const swSrc = readFileSync(join(process.cwd(), 'web/public/sw.js'), 'utf8');
      expect(swSrc).toContain('A goal needs your attention');
      expect(swSrc).toContain('A goal finished');

      // Finding #20: Transient delivery failure (HTTP 500 -> sent: 0) does NOT mark goal_push_sent so retry succeeds!
      let shouldFail = true;
      const retryBodies: Buffer[] = [];
      const retryMgr = new PushManager(join(dir, 'push-retry'), {
        cooldownMs: 60,
        fetchImpl: async (_input, init) => {
          if (shouldFail) return new Response(null, { status: 500 });
          retryBodies.push(Buffer.from(init?.body as Uint8Array));
          return new Response(null, { status: 201 });
        },
      });
      retryMgr.subscribe({
        endpoint: 'https://web.push.apple.com/QRETRY',
        keys: { p256dh: b64urlEncode(ua.getPublicKey()), auth: b64urlEncode(authSecret) },
      });
      const retryNotifier = new GoalPushNotifier(retryMgr, db);
      const failAttempt = await retryNotifier.notify({ id: 'g-retry', revision: 1, status: 'met' });
      expect(failAttempt.sent).toBe(false);
      shouldFail = false;
      await new Promise((r) => setTimeout(r, 80));
      const okAttempt = await retryNotifier.notify({ id: 'g-retry', revision: 1, status: 'met' });
      expect(okAttempt.sent).toBe(true);
      expect(retryBodies).toHaveLength(1);

      // Finding #19: Runtime blocker takes precedence over Goal push during cooldown (never overwritten!).
      const q1 = await retryMgr.sendPing({ n: 2 }); // queued during cooldown
      const q2 = await retryMgr.sendPing({ goal: 'finished' }); // also queued during cooldown
      expect(q1.queued).toBe(true);
      expect(q2.queued).toBe(true);
      await new Promise((r) => setTimeout(r, 90));
      // First flushed push MUST be the runtime blocker `{ n: 2 }`, NOT `{ goal: 'finished' }`!
      const flushedFirst = JSON.parse(decryptWebPushPayload(retryBodies[1]!, ua, authSecret).toString('utf8'));
      expect(flushedFirst).toEqual({ n: 2 });
      // Goal ping follows on the next cooldown window without being lost!
      await new Promise((r) => setTimeout(r, 90));
      const flushedSecond = JSON.parse(decryptWebPushPayload(retryBodies[2]!, ua, authSecret).toString('utf8'));
      expect(flushedSecond).toEqual({ goal: 'finished' });
      retryMgr.dispose();

      mgr.dispose();
      db.close();
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
