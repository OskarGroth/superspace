import { describe, expect, it } from 'vitest';
import {
  LOCKOUT_MS,
  MAX_ACTIVE_TICKETS,
  MAX_FAILED_ATTEMPTS,
  MAX_GLOBAL_FAILED_ATTEMPTS,
  PAIRING_TTL_MS,
  PairingManager,
  normalizePairingCode,
  normalizePairingToken,
} from '../server/pairing.ts';
import { encodeQrMatrix, qrSvgPath, type QrMatrix } from '../web/src/construct/qrSvg.ts';

// Independent ISO/IEC 18004 QR EC-M decoder for test verification (Versions 1..10):
// verifies format bits, unmasks data modules, de-interleaves blocks, checks every RS syndrome === 0,
// and decodes the Byte-mode UTF-8 payload byte-for-byte.
const TEST_SPECS = [
  { version: 1, size: 21, ec: 10, g1b: 1, g1d: 16, g2b: 0, g2d: 0, align: [] as number[] },
  { version: 2, size: 25, ec: 16, g1b: 1, g1d: 28, g2b: 0, g2d: 0, align: [6, 18] },
  { version: 3, size: 29, ec: 26, g1b: 1, g1d: 44, g2b: 0, g2d: 0, align: [6, 22] },
  { version: 4, size: 33, ec: 18, g1b: 2, g1d: 32, g2b: 0, g2d: 0, align: [6, 26] },
  { version: 5, size: 37, ec: 24, g1b: 2, g1d: 43, g2b: 0, g2d: 0, align: [6, 30] },
  { version: 6, size: 41, ec: 16, g1b: 4, g1d: 27, g2b: 0, g2d: 0, align: [6, 34] },
  { version: 7, size: 45, ec: 18, g1b: 4, g1d: 31, g2b: 0, g2d: 0, align: [6, 22, 38] },
  { version: 8, size: 49, ec: 22, g1b: 2, g1d: 38, g2b: 2, g2d: 39, align: [6, 24, 42] },
  { version: 9, size: 53, ec: 22, g1b: 3, g1d: 36, g2b: 2, g2d: 37, align: [6, 26, 46] },
  { version: 10, size: 57, ec: 26, g1b: 4, g1d: 43, g2b: 1, g2d: 44, align: [6, 28, 50] },
];

function gf256Mul(a: number, b: number): number {
  let res = 0;
  for (let i = 0; i < 8; i++) {
    if (b & 1) res ^= a;
    const hi = a & 0x80;
    a = (a << 1) & 0xff;
    if (hi) a ^= 0x1d;
    b >>>= 1;
  }
  return res;
}

function gf256Pow(base: number, exp: number): number {
  let r = 1;
  let b = base;
  let e = exp;
  while (e > 0) {
    if (e & 1) r = gf256Mul(r, b);
    b = gf256Mul(b, b);
    e >>>= 1;
  }
  return r;
}

function decodeQrByteMode(matrix: QrMatrix): string {
  const { version, size, modules } = matrix;
  const spec = TEST_SPECS.find((s) => s.version === version)!;
  expect(spec).toBeDefined();
  expect(size).toBe(spec.size);

  const at = (r: number, c: number) => modules[r * size + c]!;

  // Read top-left 15-bit format info and verify EC level M (00) + mask (0..7)
  let fmt = 0;
  for (let i = 0; i <= 5; i++) fmt = (fmt << 1) | at(8, i);
  fmt = (fmt << 1) | at(8, 7);
  fmt = (fmt << 1) | at(8, 8);
  fmt = (fmt << 1) | at(7, 8);
  for (let i = 5; i >= 0; i--) fmt = (fmt << 1) | at(i, 8);
  const unmaskedFmt = fmt ^ 0x5412;
  const ecBits = (unmaskedFmt >>> 13) & 0x3;
  const mask = (unmaskedFmt >>> 10) & 0x7;
  expect(ecBits).toBe(0); // EC Level M = 00

  // Verify duplicate format info copy matches exactly
  let fmt2 = 0;
  for (let i = 0; i < 7; i++) fmt2 = (fmt2 << 1) | at(size - 1 - i, 8);
  for (let i = 7; i >= 0; i--) fmt2 = (fmt2 << 1) | at(8, size - 1 - i);
  expect(fmt2).toBe(fmt);

  // Mark function modules independently
  const isFunc = new Uint8Array(size * size);
  const mark = (r: number, c: number) => {
    if (r >= 0 && r < size && c >= 0 && c < size) isFunc[r * size + c] = 1;
  };
  const markRect = (r0: number, c0: number, h: number, w: number) => {
    for (let r = r0; r < r0 + h; r++) for (let c = c0; c < c0 + w; c++) mark(r, c);
  };
  markRect(0, 0, 9, 9);
  markRect(0, size - 8, 9, 8);
  markRect(size - 8, 0, 8, 9);
  for (let i = 0; i < size; i++) {
    mark(6, i);
    mark(i, 6);
  }
  for (const r of spec.align) {
    for (const c of spec.align) {
      if ((r === 6 && c === 6) || (r === 6 && c === size - 7) || (r === size - 7 && c === 6)) continue;
      markRect(r - 2, c - 2, 5, 5);
    }
  }
  if (version >= 7) {
    markRect(0, size - 11, 6, 3);
    markRect(size - 11, 0, 3, 6);
  }

  const maskFn = (r: number, c: number) => {
    switch (mask) {
      case 0: return (r + c) % 2 === 0;
      case 1: return r % 2 === 0;
      case 2: return c % 3 === 0;
      case 3: return (r + c) % 3 === 0;
      case 4: return (Math.floor(r / 2) + Math.floor(c / 3)) % 2 === 0;
      case 5: return ((r * c) % 2) + ((r * c) % 3) === 0;
      case 6: return (((r * c) % 2) + ((r * c) % 3)) % 2 === 0;
      default: return (((r + c) % 2) + ((r * c) % 3)) % 2 === 0;
    }
  };

  const bits: number[] = [];
  let upward = true;
  for (let right = size - 1; right >= 1; right -= 2) {
    if (right === 6) right = 5;
    for (let step = 0; step < size; step++) {
      const r = upward ? size - 1 - step : step;
      for (let j = 0; j < 2; j++) {
        const c = right - j;
        if (isFunc[r * size + c]) continue;
        bits.push(at(r, c) ^ (maskFn(r, c) ? 1 : 0));
      }
    }
    upward = !upward;
  }

  const totalBlocks = spec.g1b + spec.g2b;
  const totalData = spec.g1b * spec.g1d + spec.g2b * spec.g2d;
  const totalCodewords = totalData + totalBlocks * spec.ec;
  const codewords: number[] = [];
  for (let i = 0; i < totalCodewords; i++) {
    let b = 0;
    for (let k = 0; k < 8; k++) b = (b << 1) | (bits[i * 8 + k] ?? 0);
    codewords.push(b);
  }

  // De-interleave data & EC blocks
  const blockData: number[][] = [];
  const blockEc: number[][] = [];
  for (let i = 0; i < spec.g1b; i++) {
    blockData.push([]);
    blockEc.push([]);
  }
  for (let i = 0; i < spec.g2b; i++) {
    blockData.push([]);
    blockEc.push([]);
  }
  let idx = 0;
  const maxD = Math.max(spec.g1d, spec.g2d);
  for (let i = 0; i < maxD; i++) {
    for (let b = 0; b < totalBlocks; b++) {
      const cap = b < spec.g1b ? spec.g1d : spec.g2d;
      if (i < cap) blockData[b]!.push(codewords[idx++]!);
    }
  }
  for (let i = 0; i < spec.ec; i++) {
    for (let b = 0; b < totalBlocks; b++) {
      blockEc[b]!.push(codewords[idx++]!);
    }
  }

  // Verify Reed-Solomon syndromes === 0 for every block (proves EC bytes match data bytes identically)
  for (let b = 0; b < totalBlocks; b++) {
    const poly = [...blockData[b]!, ...blockEc[b]!];
    for (let root = 0; root < spec.ec; root++) {
      const alpha = gf256Pow(2, root);
      let evalVal = 0;
      for (const coeff of poly) {
        evalVal = gf256Mul(evalVal, alpha) ^ coeff;
      }
      expect(evalVal).toBe(0);
    }
  }

  // Reassemble data bitstream and parse Byte-mode payload
  const dataBytes = blockData.flat();
  let bitPos = 0;
  const readBits = (n: number) => {
    let v = 0;
    for (let i = 0; i < n; i++) {
      const byte = dataBytes[bitPos >>> 3]!;
      v = (v << 1) | ((byte >>> (7 - (bitPos & 7))) & 1);
      bitPos++;
    }
    return v;
  };
  const mode = readBits(4);
  expect(mode).toBe(0b0100); // Byte mode
  const countBits = version >= 10 ? 16 : 8;
  const len = readBits(countBits);
  const out = new Uint8Array(len);
  for (let i = 0; i < len; i++) out[i] = readBits(8);
  return new TextDecoder().decode(out);
}

describe('PairingManager', () => {
  it('creates 6-digit grouped codes and 32-hex single-use QR tokens', () => {
    let now = 1_000_000;
    const pm = new PairingManager({ now: () => now });
    const t = pm.create();

    expect(t.code).toMatch(/^\d{6}$/);
    expect(t.displayCode).toBe(`${t.code.slice(0, 3)} ${t.code.slice(3)}`);
    expect(t.token).toMatch(/^[0-9a-f]{32}$/);
    expect(t.expiresAt).toBe(now + PAIRING_TTL_MS);
    expect(t.ttlMs).toBe(PAIRING_TTL_MS);
    expect(pm.activeCount()).toBe(1);
  });

  it('redeems a 6-digit code with spaces or dashes and burns the ticket immediately', () => {
    let now = 1_000_000;
    const pm = new PairingManager({ now: () => now });
    const t = pm.create();

    const first = pm.redeem({ code: `${t.code.slice(0, 3)} - ${t.code.slice(3)}`, clientKey: 'iphone' });
    expect(first).toEqual({ ok: true, ticketId: t.id });
    expect(pm.activeCount()).toBe(0);

    // Second redemption with either code or token must fail
    const secondCode = pm.redeem({ code: t.code, clientKey: 'iphone' });
    expect(secondCode.ok).toBe(false);
    if (!secondCode.ok) expect(secondCode.status).toBe(401);

    const secondToken = pm.redeem({ token: t.token, clientKey: 'iphone' });
    expect(secondToken.ok).toBe(false);
    if (!secondToken.ok) expect(secondToken.status).toBe(401);
  });

  it('atomically cancels the replaced ticket when create({ replaceId }) is called', () => {
    const pm = new PairingManager();
    const first = pm.create();
    const second = pm.create({ replaceId: first.id });
    expect(pm.activeCount()).toBe(1);
    expect(pm.redeem({ token: first.token }).ok).toBe(false);
    expect(pm.redeem({ token: second.token })).toEqual({ ok: true, ticketId: second.id });
  });

  it('redeems a 32-hex QR token case-insensitively and burns the ticket', () => {
    let now = 2_000_000;
    const pm = new PairingManager({ now: () => now });
    const t = pm.create();

    const ok = pm.redeem({ token: t.token.toUpperCase() });
    expect(ok).toEqual({ ok: true, ticketId: t.id });
    expect(pm.activeCount()).toBe(0);
  });

  it('expires tickets after TTL', () => {
    let now = 3_000_000;
    const pm = new PairingManager({ now: () => now });
    const t = pm.create();

    now += PAIRING_TTL_MS - 1;
    expect(pm.activeCount()).toBe(1);

    now += 1;
    expect(pm.activeCount()).toBe(0);
    const expired = pm.redeem({ code: t.code });
    expect(expired.ok).toBe(false);
    if (!expired.ok) expect(expired.status).toBe(401);
  });

  it('caps active tickets to MAX_ACTIVE_TICKETS and prunes oldest', () => {
    let now = 4_000_000;
    const pm = new PairingManager({ now: () => now });
    const created = [];
    for (let i = 0; i < MAX_ACTIVE_TICKETS + 2; i++) {
      created.push(pm.create());
    }
    expect(pm.activeCount()).toBe(MAX_ACTIVE_TICKETS);

    const evicted = pm.redeem({ token: created[0]!.token });
    expect(evicted.ok).toBe(false);

    const newest = pm.redeem({ token: created[created.length - 1]!.token });
    expect(newest.ok).toBe(true);
  });

  it('supports cancelling a single ticket or all tickets', () => {
    const pm = new PairingManager();
    const a = pm.create();
    const b = pm.create();
    expect(pm.activeCount()).toBe(2);

    pm.cancel(a.id);
    expect(pm.activeCount()).toBe(1);
    expect(pm.redeem({ token: a.token }).ok).toBe(false);
    expect(pm.redeem({ token: b.token }).ok).toBe(true);

    pm.create();
    pm.create();
    pm.cancel();
    expect(pm.activeCount()).toBe(0);
  });

  it('scopes 5-failure lockout per client without DoS-ing another device, and enforces global budget', () => {
    let now = 5_000_000;
    const pm = new PairingManager({ now: () => now });
    const valid = pm.create();
    const wrongCode = valid.code === '000000' ? '111111' : '000000';

    for (let i = 0; i < MAX_FAILED_ATTEMPTS - 1; i++) {
      const r = pm.redeem({ code: wrongCode, clientKey: 'device-a' });
      expect(r.ok).toBe(false);
      if (!r.ok) expect(r.status).toBe(401);
    }

    // 5th invalid attempt locks out device-a only, with lockoutJustTriggered=true
    const fifth = pm.redeem({ code: wrongCode, clientKey: 'device-a' });
    expect(fifth.ok).toBe(false);
    if (!fifth.ok) {
      expect(fifth.status).toBe(429);
      expect(fifth.lockedOut).toBe(true);
      expect(fifth.lockoutJustTriggered).toBe(true);
      expect(fifth.lockoutScope).toBe('client');
    }

    // Subsequent attempt from locked device-a returns lockoutJustTriggered=false (no log spam)
    const sixth = pm.redeem({ code: valid.code, clientKey: 'device-a' });
    expect(sixth.ok).toBe(false);
    if (!sixth.ok) {
      expect(sixth.status).toBe(429);
      expect(sixth.lockoutJustTriggered).toBe(false);
    }

    // Device B can STILL legitimately redeem the active ticket!
    expect(pm.activeCount()).toBe(1);
    expect(pm.redeem({ code: valid.code, clientKey: 'device-b' })).toEqual({ ok: true, ticketId: valid.id });

    // Distributed brute force across 3 different devices hits global budget (15) and burns tickets
    const fresh = pm.create();
    const wrong2 = fresh.code === '000000' ? '222222' : '000000';
    let lastRes = pm.redeem({ code: wrong2, clientKey: 'peer-0' });
    for (let i = 1; i < MAX_GLOBAL_FAILED_ATTEMPTS; i++) {
      lastRes = pm.redeem({ code: wrong2, clientKey: `peer-${Math.floor(i / 4)}` });
    }
    expect(lastRes.ok).toBe(false);
    if (!lastRes.ok) {
      expect(lastRes.status).toBe(429);
      expect(lastRes.lockoutScope).toBe('global');
      expect(lastRes.lockoutJustTriggered).toBe(true);
    }
    expect(pm.activeCount()).toBe(0);

    // After LOCKOUT_MS elapses, global lockout clears
    now += LOCKOUT_MS;
    const afterLockout = pm.redeem({ code: fresh.code, clientKey: 'device-c' });
    expect(afterLockout.ok).toBe(false);
    if (!afterLockout.ok) expect(afterLockout.status).toBe(401);

    // Authorized create() clears all lockouts immediately
    const fresh2 = pm.create();
    expect(pm.redeem({ code: fresh2.code, clientKey: 'device-a' })).toEqual({ ok: true, ticketId: fresh2.id });
  });

  it('rejects malformed payloads with 400 without counting against lockout', () => {
    const pm = new PairingManager();
    const t = pm.create();
    for (let i = 0; i < 10; i++) {
      const bad = pm.redeem({ code: 'abc' });
      expect(bad.ok).toBe(false);
      if (!bad.ok) expect(bad.status).toBe(400);
    }
    expect(pm.redeem({ code: t.code })).toEqual({ ok: true, ticketId: t.id });
  });

  it('normalizes codes and tokens strictly', () => {
    expect(normalizePairingCode('123 456')).toBe('123456');
    expect(normalizePairingCode('12-34-56')).toBe('123456');
    expect(normalizePairingCode('12345')).toBeUndefined();
    expect(normalizePairingCode('1234567')).toBeUndefined();
    expect(normalizePairingCode(123456)).toBeUndefined();

    const hex32 = 'A'.repeat(32);
    expect(normalizePairingToken(`  ${hex32} `)).toBe('a'.repeat(32));
    expect(normalizePairingToken('a'.repeat(31))).toBeUndefined();
    expect(normalizePairingToken('g'.repeat(32))).toBeUndefined();
  });
});

describe('qrSvg pure-TS QR encoder', () => {
  it('round-trips every QR version 1..10 including exact EC-M capacity boundaries with zero RS syndromes', () => {
    // Exact byte capacities for EC-M Versions 1..10 (14, 26, 42, 62, 84, 106, 122, 152, 180, 213)
    const boundaries = [
      { v: 1, payload: 'A'.repeat(14) },
      { v: 2, payload: 'http://localhost:4317' },
      { v: 2, payload: 'B'.repeat(26) },
      { v: 3, payload: 'C'.repeat(42) },
      { v: 4, payload: 'D'.repeat(62) },
      { v: 5, payload: 'E'.repeat(84) },
      { v: 6, payload: 'https://example-mac-studio.tail000000.ts.net/#pair-code=0123456789abcdef0123456789abcdef' },
      { v: 6, payload: 'F'.repeat(106) },
      { v: 7, payload: 'G'.repeat(122) },
      { v: 8, payload: 'H'.repeat(152) },
      { v: 9, payload: 'I'.repeat(180) },
      { v: 10, payload: 'J'.repeat(213) },
    ];

    for (const { v, payload } of boundaries) {
      const m = encodeQrMatrix(payload);
      expect(m.version).toBe(v);
      expect(m.size).toBe(17 + v * 4);
      expect(decodeQrByteMode(m)).toBe(payload);
    }
  });

  it('builds SVG path with requested quiet zone', () => {
    const m = encodeQrMatrix('https://superspace.sh/#pair-code=abcdef0123456789abcdef0123456789');
    const svg = qrSvgPath(m, 4);
    expect(svg.viewBoxSize).toBe(m.size + 8);
    expect(svg.path).toContain('M4,4h7v1h-7z');
  });

  it('throws cleanly when payload exceeds version 10 EC-M capacity', () => {
    expect(() => encodeQrMatrix('x'.repeat(214))).toThrow(/exceeds max capacity/i);
  });
});
