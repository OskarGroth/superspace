// Where a host keeps Superspace's own state (driven sessions, the key, the archive), and
// the lock that lets only one host use a state folder at a time.
//
// Only the background service uses the real folder by default. Any other host (npm start,
// npm run dev, an agent trying something on another port) gets its own folder per port, so
// it can't see, drive or disturb Oskar's real sessions unless told to with
// SUPERSPACE_STATE_DIR.

import { execFileSync } from 'node:child_process';
import { closeSync, fstatSync, linkSync, mkdirSync, openSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

export const REAL_STATE_DIR = join(homedir(), 'Library', 'Application Support', 'Superspace');

export function stateDirFor(env: NodeJS.ProcessEnv, port: number): string {
  if (env.SUPERSPACE_STATE_DIR) return env.SUPERSPACE_STATE_DIR;
  if (env.SUPERSPACE_SERVICE === '1') return REAL_STATE_DIR;
  return join(homedir(), 'Library', 'Application Support', 'Superspace Dev', `port-${port}`);
}

function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return (err as NodeJS.ErrnoException).code === 'EPERM';
  }
}

/** When this Mac last booted (ms), or 0 if unknown. */
function bootTime(): number {
  try {
    const m = /sec = (\d+)/.exec(execFileSync('/usr/sbin/sysctl', ['-n', 'kern.boottime'], { encoding: 'utf8' }));
    return m ? Number(m[1]) * 1000 : 0;
  } catch {
    return 0;
  }
}

/** Whether pid is a Superspace host: after a reboot a stale lock's pid may belong to anything. */
function isHost(pid: number): boolean {
  try {
    return /server\/main\.ts/.test(execFileSync('/bin/ps', ['-o', 'command=', '-p', String(pid)], { encoding: 'utf8' }));
  } catch {
    return false;
  }
}

/** The lock's owner if it is a running host; otherwise the stale lock's inode (or 0 if gone). */
function inspect(lock: string, pid: number): { owner: number } | { stale: number } {
  // One open file for both its text and its inode, so they belong to the same lock.
  let text: string;
  let st;
  let fd: number | undefined;
  try {
    fd = openSync(lock, 'r');
    text = readFileSync(fd, 'utf8').trim();
    st = fstatSync(fd);
  } catch {
    return { stale: 0 }; // Gone meanwhile.
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
  const owner = Number(text) || 0;
  const live = owner && owner !== pid && st.mtimeMs >= bootTime() && alive(owner) && isHost(owner);
  return live ? { owner } : { stale: st.ino };
}

/**
 * Takes `<stateDir>/host.lock` for this process, replacing only a stale one (its host gone,
 * or from before a reboot). Throws if another running host holds it; returns the release.
 * The lock is written whole and linked into place, so no host ever sees it half-written,
 * and a stale lock is renamed away before retrying, so two hosts can't both take it over.
 */
export function lockStateDir(stateDir: string, pid = process.pid): () => void {
  mkdirSync(stateDir, { recursive: true });
  const lock = join(stateDir, 'host.lock');
  const mine = `${lock}.${pid}`;
  writeFileSync(mine, String(pid));
  try {
    for (let attempt = 0; attempt < 5; attempt++) {
      try {
        linkSync(mine, lock);
        return () => {
          try {
            if (Number(readFileSync(lock, 'utf8')) === pid) rmSync(lock, { force: true });
          } catch {
            // Already gone.
          }
        };
      } catch (err) {
        if ((err as NodeJS.ErrnoException).code !== 'EEXIST') throw err;
        const found = inspect(lock, pid);
        if ('owner' in found) throw new Error(`Another Superspace host (pid ${found.owner}) already uses ${stateDir}`);
        // Stale: move it aside, then try again. If what got moved is a fresh lock another host
        // took meanwhile (not the stale one looked at), put it back.
        const aside = `${lock}.stale.${pid}`;
        try {
          renameSync(lock, aside);
          if (statSync(aside).ino !== found.stale) linkSync(aside, lock);
        } catch {
          // Someone else moved it first, or took the lock again: the next attempt sees.
        }
        rmSync(aside, { force: true });
      }
    }
  } finally {
    rmSync(mine, { force: true });
  }
  throw new Error(`Could not lock ${stateDir}`);
}
