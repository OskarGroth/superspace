// Short-lived single-use pairing tickets (QR token + 6-digit code) for zero-friction device onboarding.
//
// Security invariants:
// - Tickets live strictly in memory for 60 seconds and are single-use (burned immediately on redeem).
// - Never exposes the permanent 64-hex install key in QR URLs or browser history.
// - Constant-time verification (`timingSafeEqual`) + per-client lockout (5 invalid tries) AND a
//   global guessing budget (15 invalid tries) that burns active tickets and blocks for 60 seconds.

import { randomBytes, randomInt, timingSafeEqual } from 'node:crypto';

export const PAIRING_TTL_MS = 60_000;
export const MAX_ACTIVE_TICKETS = 3;
export const MAX_FAILED_ATTEMPTS = 5;
export const MAX_GLOBAL_FAILED_ATTEMPTS = 15;
export const LOCKOUT_MS = 60_000;

interface PairingTicket {
  id: string;
  /** 6-digit numeric code (no spaces), e.g. "482917". */
  code: string;
  /** 128-bit hex token encoded in QR URL `#pair-code=<token>`. */
  token: string;
  createdAt: number;
  expiresAt: number;
}

interface ClientFailureState {
  attempts: number;
  lockedUntil: number;
}

export interface CreatedPairingTicket {
  id: string;
  /** 6-digit numeric code, e.g. "482917". */
  code: string;
  /** Human-readable grouped code, e.g. "482 917". */
  displayCode: string;
  /** 32-hex single-use QR token. */
  token: string;
  expiresAt: number;
  ttlMs: number;
}

export type RedeemResult =
  | { ok: true; ticketId: string }
  | {
      ok: false;
      status: 400 | 401 | 429;
      error: string;
      lockedOut?: boolean;
      lockoutJustTriggered?: boolean;
      lockoutScope?: 'client' | 'global';
    };

function safeEqualUtf8(a: string, b: string): boolean {
  const ba = Buffer.from(a, 'utf8');
  const bb = Buffer.from(b, 'utf8');
  if (ba.length !== bb.length) return false;
  return timingSafeEqual(ba, bb);
}

/** Normalizes a user-typed 6-digit pairing code (strips spaces/dashes). Returns undefined if invalid format. */
export function normalizePairingCode(raw: unknown): string | undefined {
  if (typeof raw !== 'string') return undefined;
  const digits = raw.replace(/[\s-]+/g, '');
  return /^\d{6}$/.test(digits) ? digits : undefined;
}

/** Normalizes a 32-hex QR pairing token. Returns undefined if invalid format. */
export function normalizePairingToken(raw: unknown): string | undefined {
  if (typeof raw !== 'string') return undefined;
  const trimmed = raw.trim().toLowerCase();
  return /^[0-9a-f]{32}$/.test(trimmed) ? trimmed : undefined;
}

/** In-memory single-use pairing ticket manager with per-client + global brute-force lockout. */
export class PairingManager {
  private tickets: PairingTicket[] = [];
  private clientFailures = new Map<string, ClientFailureState>();
  private globalFailedAttempts = 0;
  private globalLockedUntil = 0;
  private readonly ttlMs: number;
  private readonly lockoutMs: number;
  private readonly now: () => number;

  constructor(opts: { ttlMs?: number; lockoutMs?: number; now?: () => number } = {}) {
    this.ttlMs = opts.ttlMs ?? PAIRING_TTL_MS;
    this.lockoutMs = opts.lockoutMs ?? LOCKOUT_MS;
    this.now = opts.now ?? (() => Date.now());
  }

  private prune(t: number): void {
    this.tickets = this.tickets.filter((tk) => tk.expiresAt > t);
    if (this.globalLockedUntil > 0 && t >= this.globalLockedUntil) {
      this.globalLockedUntil = 0;
      this.globalFailedAttempts = 0;
    }
    for (const [k, st] of this.clientFailures) {
      if (st.lockedUntil > 0 && t >= st.lockedUntil) {
        this.clientFailures.delete(k);
      }
    }
  }

  /** Creates a new single-use 60-second pairing ticket, optionally replacing an earlier ticket id. */
  create(opts: { replaceId?: string } = {}): CreatedPairingTicket {
    const t = this.now();
    this.prune(t);
    if (opts.replaceId) {
      this.cancel(opts.replaceId);
    }
    // Explicit authorized creation by Oskar clears prior failed-attempt lockouts cleanly.
    this.globalLockedUntil = 0;
    this.globalFailedAttempts = 0;
    this.clientFailures.clear();

    const code = String(randomInt(0, 1_000_000)).padStart(6, '0');
    const token = randomBytes(16).toString('hex');
    const id = randomBytes(8).toString('hex');
    const expiresAt = t + this.ttlMs;
    const ticket: PairingTicket = { id, code, token, createdAt: t, expiresAt };
    this.tickets.push(ticket);
    if (this.tickets.length > MAX_ACTIVE_TICKETS) {
      this.tickets = this.tickets.slice(this.tickets.length - MAX_ACTIVE_TICKETS);
    }
    return {
      id,
      code,
      displayCode: `${code.slice(0, 3)} ${code.slice(3)}`,
      token,
      expiresAt,
      ttlMs: this.ttlMs,
    };
  }

  /** Cancels a specific ticket (by id) or all active pairing tickets. */
  cancel(id?: string): void {
    if (!id) {
      this.tickets = [];
      return;
    }
    this.tickets = this.tickets.filter((tk) => tk.id !== id);
  }

  activeCount(): number {
    this.prune(this.now());
    return this.tickets.length;
  }

  /** Redeems a single-use 6-digit code OR 32-hex QR token. Burns the ticket immediately on success. */
  redeem(input: { code?: unknown; token?: unknown; clientKey?: string }): RedeemResult {
    const t = this.now();
    this.prune(t);
    const clientKey = input.clientKey?.trim() || 'default';

    if (this.globalLockedUntil > t) {
      return {
        ok: false,
        status: 429,
        error: 'Too many invalid pairing attempts — generate a fresh code on your Mac.',
        lockedOut: true,
        lockoutJustTriggered: false,
        lockoutScope: 'global',
      };
    }

    const clientState = this.clientFailures.get(clientKey);
    if (clientState && clientState.lockedUntil > t) {
      return {
        ok: false,
        status: 429,
        error: 'Too many invalid pairing attempts from this device — generate a fresh code on your Mac.',
        lockedOut: true,
        lockoutJustTriggered: false,
        lockoutScope: 'client',
      };
    }

    const code = normalizePairingCode(input.code);
    const token = normalizePairingToken(input.token);
    if (!code && !token) {
      return { ok: false, status: 400, error: 'Enter a valid 6-digit pairing code.' };
    }

    // Check all active tickets in constant time without early exit on mismatch.
    let matchedIdx = -1;
    for (let i = 0; i < this.tickets.length; i++) {
      const tk = this.tickets[i]!;
      const hitCode = code ? safeEqualUtf8(tk.code, code) : false;
      const hitToken = token ? safeEqualUtf8(tk.token, token) : false;
      if (hitCode || hitToken) matchedIdx = i;
    }

    if (matchedIdx >= 0) {
      const [burned] = this.tickets.splice(matchedIdx, 1);
      this.clientFailures.delete(clientKey);
      this.globalFailedAttempts = 0;
      return { ok: true, ticketId: burned!.id };
    }

    const nextClient: ClientFailureState = {
      attempts: (clientState?.attempts ?? 0) + 1,
      lockedUntil: 0,
    };
    this.clientFailures.set(clientKey, nextClient);
    this.globalFailedAttempts++;

    if (this.globalFailedAttempts >= MAX_GLOBAL_FAILED_ATTEMPTS) {
      this.tickets = [];
      this.globalLockedUntil = t + this.lockoutMs;
      nextClient.lockedUntil = t + this.lockoutMs;
      return {
        ok: false,
        status: 429,
        error: 'Too many invalid pairing attempts — generate a fresh code on your Mac.',
        lockedOut: true,
        lockoutJustTriggered: true,
        lockoutScope: 'global',
      };
    }

    if (nextClient.attempts >= MAX_FAILED_ATTEMPTS) {
      nextClient.lockedUntil = t + this.lockoutMs;
      return {
        ok: false,
        status: 429,
        error: 'Too many invalid pairing attempts from this device — generate a fresh code on your Mac.',
        lockedOut: true,
        lockoutJustTriggered: true,
        lockoutScope: 'client',
      };
    }

    return {
      ok: false,
      status: 401,
      error: 'Pairing code is invalid or expired — generate a new one in Settings on your Mac.',
    };
  }
}
