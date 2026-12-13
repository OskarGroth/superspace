// Plain TypeScript store for ephemeral Living Glass Companion presence updates pushed over /api/events (`event: presence`).
// Strictly validates allowlists, rejects `needs_you` spoofing, accounts for host `at` event age, clamps TTL/progress, and auto-expires cleanly.

import {
  PRESENCE_EMOTES,
  PRESENCE_PROJECTIONS,
  PRESENCE_REACTIONS,
  type PresenceEmote,
  type PresenceProjection,
  type PresenceReaction,
} from '../../../shared/types.ts';
import { Store } from './store.ts';

export type WebOrbProjection = PresenceProjection | 'needs_you';

export interface ActivePresence {
  sessionId: string;
  projection: PresenceProjection;
  emote?: PresenceEmote;
  reaction?: PresenceReaction;
  /** Defined (`0..1`) for determinate progress; `undefined` for indeterminate / non-progress states. */
  progress?: number;
  expiresAt: number;
  seq: number;
}

export interface PresenceStoreState {
  bySession: Record<string, ActivePresence | undefined>;
}

export interface ResolvedWebOrbState {
  projection: WebOrbProjection;
  emote: PresenceEmote;
  /** Defined (`0..1`) when determinate progress should render statically; `undefined` otherwise. */
  progress?: number;
}

const VALID_PROJECTIONS = new Set<string>(PRESENCE_PROJECTIONS);
const VALID_EMOTES = new Set<string>(PRESENCE_EMOTES);
const VALID_REACTIONS = new Set<string>(PRESENCE_REACTIONS);

export const presenceStore = new Store<PresenceStoreState>({ bySession: {} });

const expiryTimers = new Map<string, ReturnType<typeof setTimeout>>();
let presenceSeq = 0;

function reactionDefaults(reaction: PresenceReaction): { projection: PresenceProjection; emote: PresenceEmote } {
  switch (reaction) {
    case 'celebrate':
      return { projection: 'eyes', emote: 'amazed' };
    case 'wink':
      return { projection: 'eyes', emote: 'wink' };
    case 'skeptical':
      return { projection: 'eyes', emote: 'skeptical' };
    case 'love':
      return { projection: 'eyes', emote: 'love' };
    case 'dizzy':
      return { projection: 'eyes', emote: 'dizzy' };
    case 'showcase':
      return { projection: 'helix', emote: 'amazed' };
    default:
      return { projection: 'eyes', emote: 'curious' };
  }
}

/** Validates and applies an incoming SSE `presence` payload; returns true if accepted. */
export function applyPresenceEvent(raw: unknown, now = Date.now()): boolean {
  if (!raw || typeof raw !== 'object') return false;
  const obj = raw as Record<string, unknown>;
  const sid = typeof obj.sessionId === 'string' ? obj.sessionId.trim() : '';
  if (!sid) return false;

  let projection: PresenceProjection | undefined;
  if (obj.projection !== undefined) {
    if (typeof obj.projection !== 'string') return false;
    const p = obj.projection.trim().toLowerCase();
    // Security invariant: agents/SSE presence can never spoof host-owned `needs_you` amber alerts.
    if (p === 'needs_you' || p === 'needsyou' || !VALID_PROJECTIONS.has(p)) return false;
    projection = p as PresenceProjection;
  }

  let emote: PresenceEmote | undefined;
  if (obj.emote !== undefined) {
    if (typeof obj.emote !== 'string') return false;
    const rawEmote = obj.emote.trim().toLowerCase();
    // Preserve backward compatibility with legacy `"focused"` SSE payloads while keeping MCP allowlist strict.
    const e = rawEmote === 'focused' ? 'thinking' : rawEmote;
    if (!VALID_EMOTES.has(e)) return false;
    emote = e as PresenceEmote;
  }

  let reaction: PresenceReaction | undefined;
  if (obj.reaction !== undefined) {
    if (typeof obj.reaction !== 'string') return false;
    const r = obj.reaction.trim().toLowerCase();
    if (!VALID_REACTIONS.has(r)) return false;
    reaction = r as PresenceReaction;
  }

  let progress: number | undefined;
  if (obj.progress !== undefined) {
    if (typeof obj.progress !== 'number' || !Number.isFinite(obj.progress)) return false;
    progress = Math.max(0, Math.min(1, obj.progress));
    if (!projection && !reaction) projection = 'progress';
  }

  if (!projection && !emote && !reaction && progress === undefined) return false;

  // Match macOS semantics: when `reaction` is supplied, its choreographed beat owns projection & emote.
  if (reaction) {
    const def = reactionDefaults(reaction);
    projection = def.projection;
    emote = def.emote;
    progress = undefined;
  }

  const resolvedProjection: PresenceProjection = projection ?? (emote ? 'eyes' : 'progress');
  const rawDuration = typeof obj.durationMs === 'number' && Number.isFinite(obj.durationMs) ? obj.durationMs : 3500;
  const durationMs = Math.round(Math.max(500, Math.min(15_000, rawDuration)));

  // Account for delayed delivery using host `at` timestamp (clamping negative client clock skew to 0).
  let remainingMs = durationMs;
  if (typeof obj.at === 'number' && Number.isFinite(obj.at)) {
    const ageMs = Math.max(0, now - obj.at);
    remainingMs = durationMs - ageMs;
    if (remainingMs <= 0) return false;
  }

  const expiresAt = now + remainingMs;
  const seq = ++presenceSeq;

  const entry: ActivePresence = {
    sessionId: sid,
    projection: resolvedProjection,
    ...(emote ? { emote } : {}),
    ...(reaction ? { reaction } : {}),
    ...(progress !== undefined ? { progress } : {}),
    expiresAt,
    seq,
  };

  presenceStore.update((cur) => ({
    bySession: { ...cur.bySession, [sid]: entry },
  }));

  const prevTimer = expiryTimers.get(sid);
  if (prevTimer !== undefined) clearTimeout(prevTimer);
  const timer = setTimeout(() => {
    expiryTimers.delete(sid);
    presenceStore.update((cur) => {
      if (cur.bySession[sid]?.seq !== seq) return cur;
      const next = { ...cur.bySession };
      delete next[sid];
      return { bySession: next };
    });
  }, remainingMs);
  expiryTimers.set(sid, timer);
  return true;
}

/** Clears any active presence entry for `sessionId` (or all sessions when omitted). */
export function clearPresence(sessionId?: string): void {
  if (sessionId) {
    const t = expiryTimers.get(sessionId);
    if (t !== undefined) {
      clearTimeout(t);
      expiryTimers.delete(sessionId);
    }
    presenceStore.update((cur) => {
      if (!cur.bySession[sessionId]) return cur;
      const next = { ...cur.bySession };
      delete next[sessionId];
      return { bySession: next };
    });
    return;
  }
  for (const t of expiryTimers.values()) clearTimeout(t);
  expiryTimers.clear();
  presenceStore.set({ bySession: {} });
}

/** Resolves the effective Living Glass Companion state for a web/mobile surface with strict host-priority rules. */
export function resolveWebCompanionState(opts: {
  isWaiting: boolean;
  isWorking: boolean;
  isEmptyThread?: boolean;
  presence?: ActivePresence | null;
  now?: number;
}): ResolvedWebOrbState {
  if (opts.isWaiting) {
    return { projection: 'needs_you', emote: 'curious' };
  }
  const now = opts.now ?? Date.now();
  const p = opts.presence;
  if (p && p.expiresAt > now) {
    return {
      projection: p.projection,
      emote: p.emote ?? 'curious',
      ...(p.projection === 'progress' && p.progress !== undefined ? { progress: p.progress } : {}),
    };
  }
  if (opts.isWorking) {
    return { projection: 'eyes', emote: 'thinking' };
  }
  if (opts.isEmptyThread) {
    return { projection: 'eyes', emote: 'curious' };
  }
  return { projection: 'calm', emote: 'curious' };
}
