// What /api/health reports and the host log notes: the `claude` version in use, and the free
// space where Superspace keeps its state.

import { execFile } from 'node:child_process';
import { statfs } from 'node:fs/promises';
import type { ProfileOption } from '../shared/types.ts';
import { childEnv } from './claude.ts';
import { MAIN } from './profiles.ts';

/** `claude --version`, e.g. "2.1.301 (Claude Code)"; undefined if it can't be run. */
export function claudeVersion(bin: string): Promise<string | undefined> {
  return new Promise((resolve) => {
    execFile(bin, ['--version'], { env: childEnv(), timeout: 15_000 }, (err, stdout) => resolve(err ? undefined : stdout.trim().split('\n')[0]?.slice(0, 80) || undefined));
  });
}

export async function diskSpace(path: string): Promise<{ freeBytes: number; totalBytes: number } | undefined> {
  try {
    const s = await statfs(path);
    return { freeBytes: s.bavail * s.bsize, totalBytes: s.blocks * s.bsize };
  } catch {
    return undefined;
  }
}

/** Below this, the host says it's low on space. */
export const LOW_DISK_BYTES = 2 * 1024 ** 3;

/** A profile that can't start sessions, said plainly, with what fixes it. */
export function loginProblem(p: ProfileOption): string {
  const who = p.name === MAIN ? 'Claude Code (the main profile)' : `The Claude profile “${p.name}”`;
  const why = !p.reason || /not logged in/i.test(p.reason) ? 'isn’t logged in, so it can’t start or resume sessions' : `can’t start sessions: ${p.reason}`;
  return `${who} ${why}.${p.login ? ` On the Mac, run: ${p.login}` : ''}`;
}
