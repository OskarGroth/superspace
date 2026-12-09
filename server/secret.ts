// The per-install key every state-changing request must carry. Browsers get it once, by
// pairing (tools/service.ts pair); it lives owner-only in the state folder. It raises the
// bar for other programs on this Mac (see docs/SECURITY.md): forging the remote-access
// headers is not enough to act; they would have to read this file.

import { randomBytes, timingSafeEqual } from 'node:crypto';
import { chmodSync, linkSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const FORMAT = /^[0-9a-f]{64}$/;

export function secretFile(stateDir: string): string {
  return join(stateDir, 'secret');
}

/** The install's key, made on first start. */
export function installSecret(stateDir: string): string {
  mkdirSync(stateDir, { recursive: true });
  const file = secretFile(stateDir);
  try {
    const existing = readFileSync(file, 'utf8').trim();
    if (FORMAT.test(existing)) {
      chmodSync(file, 0o600);
      return existing;
    }
  } catch {
    // None yet.
  }
  const secret = randomBytes(32).toString('hex');
  // Written whole under another name, then linked into place: the key file is never seen
  // half-written, and if another host linked theirs first, theirs is used.
  const tmp = `${file}.${process.pid}.${randomBytes(4).toString('hex')}`;
  writeFileSync(tmp, secret + '\n', { mode: 0o600 });
  try {
    linkSync(tmp, file);
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code !== 'EEXIST') throw err;
    const theirs = readFileSync(file, 'utf8').trim();
    if (FORMAT.test(theirs)) return theirs;
    // Damaged: replace it whole.
    renameSync(tmp, file);
    return secret;
  } finally {
    rmSync(tmp, { force: true });
  }
  return secret;
}

export function matches(secret: string, given: unknown): boolean {
  if (typeof given !== 'string' || !FORMAT.test(given)) return false;
  return timingSafeEqual(Buffer.from(secret), Buffer.from(given));
}
