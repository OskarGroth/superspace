// Whether a conversation may still be running somewhere (the Claude app, a terminal, a
// background session), from Claude Code's running-session registry (<claude>/sessions/<pid>.json).
// Superspace reads it only to refuse importing a conversation that may still be live. The
// registry is internal to Claude Code, so every field is read defensively, and anything it
// can't read counts as possibly running.

import { readdir, readFile } from 'node:fs/promises';
import { join } from 'node:path';

export interface LiveSession {
  sessionId: string;
  pid: number;
  updatedAt: number;
}

export function isAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return (err as NodeJS.ErrnoException).code === 'EPERM';
  }
}

export function parseRegistryEntry(raw: unknown): LiveSession | undefined {
  if (!raw || typeof raw !== 'object') return undefined;
  const r = raw as Record<string, unknown>;
  if (typeof r.sessionId !== 'string' || typeof r.pid !== 'number') return undefined;
  return { sessionId: r.sessionId, pid: r.pid, updatedAt: typeof r.updatedAt === 'number' ? r.updatedAt : 0 };
}

export interface RegistryState {
  /** Running sessions by id; entries whose process has exited are left out. */
  sessions: Map<string, LiveSession>;
  /** The registry folder could be listed. */
  readable: boolean;
  /** Entries that couldn't be read or understood; any of them might be the session in question. */
  unreadable: number;
}

export async function readRegistryState(dir: string, alive: (pid: number) => boolean = isAlive): Promise<RegistryState> {
  const out = new Map<string, LiveSession>();
  let unreadable = 0;
  let files: string[];
  try {
    files = (await readdir(dir)).filter((f) => f.endsWith('.json'));
  } catch {
    return { sessions: out, readable: false, unreadable: 0 };
  }
  await Promise.all(
    files.map(async (f) => {
      try {
        const entry = parseRegistryEntry(JSON.parse(await readFile(join(dir, f), 'utf8')));
        if (!entry) {
          unreadable++;
          return;
        }
        if (!alive(entry.pid)) return;
        const prev = out.get(entry.sessionId);
        if (!prev || entry.updatedAt > prev.updatedAt) out.set(entry.sessionId, entry);
      } catch {
        // Partially written or unreadable: skip until the next read.
        unreadable++;
      }
    }),
  );
  return { sessions: out, readable: true, unreadable };
}

/** Transcripts written this recently without a registry entry may belong to a running session. */
export const RECENT_WRITE_MS = 120_000;

export type Liveness = 'live' | 'unknown' | 'stopped';

/** What one read of the registry says about a session whose transcript was last written at `transcriptMtime`. */
export function livenessIn(state: RegistryState, sessionId: string, transcriptMtime: number | undefined, now = Date.now()): Liveness {
  if (state.sessions.has(sessionId)) return 'live';
  if (!state.readable || state.unreadable > 0) return 'unknown';
  if (transcriptMtime === undefined || now - transcriptMtime < RECENT_WRITE_MS) return 'unknown';
  return 'stopped';
}

/**
 * Whether a session may be running somewhere. Superspace only imports (or makes a copy of)
 * a conversation that is known to be stopped.
 */
export async function liveness(dir: string, sessionId: string, transcriptMtime: number | undefined, now = Date.now(), alive: (pid: number) => boolean = isAlive): Promise<Liveness> {
  let state = await readRegistryState(dir, alive);
  if (state.unreadable > 0) {
    // Often a file being rewritten: look once more before giving up.
    await new Promise((r) => setTimeout(r, 300));
    state = await readRegistryState(dir, alive);
  }
  return livenessIn(state, sessionId, transcriptMtime, now);
}
