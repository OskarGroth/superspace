// Shared checkout reservation locks & kernel-confined filesystem operations (macOS Seatbelt +
// O_NOFOLLOW_ANY handle-bound copies) used by checkpoints, worktree cleanup, and Driver.

import { execFile } from 'node:child_process';
import { constants, existsSync, realpathSync } from 'node:fs';
import { lstat, mkdir, open, realpath, rm, rmdir, unlink } from 'node:fs/promises';
import { dirname, join } from 'node:path';

const SANDBOX_EXEC = '/usr/bin/sandbox-exec';
const RM_BIN = '/bin/rm';
const RMDIR_BIN = '/bin/rmdir';
const MKDIR_BIN = '/bin/mkdir';
const CP_BIN = '/bin/cp';
const O_NOFOLLOW_ANY = 0x20000000; // macOS kernel flag: refuse any symlink anywhere in path.
const NO_LINKS = process.platform === 'darwin' ? O_NOFOLLOW_ANY : constants.O_NOFOLLOW;

export class CheckoutBusyError extends Error {
  status = 409;
  constructor(message: string) {
    super(message);
  }
}

// ---- Atomic reader/writer checkout gate (exclusive git ops vs in-flight turn dispatch) ----

const activeExclusiveCheckouts = new Map<string, number>();
const activeCheckoutActivities = new Map<string, number>();

function canonicalizePath(p: string): string {
  const trimmed = p.length > 1 && p.endsWith('/') ? p.slice(0, -1) : p;
  try {
    return realpathSync(trimmed);
  } catch {
    return trimmed;
  }
}

function pathsOverlap(a: string, b: string): boolean {
  return a === b || a.startsWith(b + '/') || b.startsWith(a + '/');
}

function hasOverlap(map: Map<string, number>, cwd: string): boolean {
  if (map.size === 0) return false;
  const norm = canonicalizePath(cwd);
  for (const [root, count] of map) {
    if (count > 0 && pathsOverlap(norm, root)) return true;
  }
  return false;
}

/**
 * Returns true if `cwd` (or an ancestor/descendant checkout root) currently holds an exclusive
 * destructive git reservation (revert, commit, or worktree removal).
 */
export function isCheckoutReserved(cwd: string): boolean {
  return hasOverlap(activeExclusiveCheckouts, cwd);
}

/**
 * Returns true if `cwd` (or an ancestor/descendant checkout root) has an in-flight Driver
 * session start or turn delivery.
 */
export function hasCheckoutActivity(cwd: string): boolean {
  return hasOverlap(activeCheckoutActivities, cwd);
}

/**
 * Synchronously registers an in-flight Driver activity (session start or message delivery) on
 * `cwd`. Returns a release callback on success, or `undefined` if an exclusive destructive git
 * operation currently reserves an overlapping checkout.
 */
export function beginCheckoutActivity(cwd: string): (() => void) | undefined {
  const key = canonicalizePath(cwd);
  if (hasOverlap(activeExclusiveCheckouts, key)) return undefined;
  activeCheckoutActivities.set(key, (activeCheckoutActivities.get(key) ?? 0) + 1);
  let released = false;
  return () => {
    if (released) return;
    released = true;
    const next = (activeCheckoutActivities.get(key) ?? 1) - 1;
    if (next <= 0) activeCheckoutActivities.delete(key);
    else activeCheckoutActivities.set(key, next);
  };
}

/**
 * Atomically acquires an exclusive reservation on `checkoutRoot` while running `fn` so Driver
 * cannot start, resume, or deliver a new turn into that checkout while a revert, commit, or
 * worktree removal is in flight — and rejects immediately with `CheckoutBusyError` (409) if an
 * in-flight start/delivery already holds activity on an overlapping checkout.
 */
export async function withCheckoutReservation<T>(checkoutRoot: string, fn: () => Promise<T>): Promise<T> {
  return withCheckoutReservations([checkoutRoot], fn);
}

/**
 * Atomically acquires exclusive reservations across multiple checkout roots (deduplicating
 * overlapping ancestor/descendant roots so nested worktrees never conflict with their main root,
 * while external linked worktrees outside the main root are reserved simultaneously).
 */
export async function withCheckoutReservations<T>(checkoutRoots: string[], fn: () => Promise<T>): Promise<T> {
  const unique = [...new Set(checkoutRoots.map((r) => canonicalizePath(r)))].sort();
  // Drop any root already covered by an ancestor root in the same reservation set.
  const minimal = unique.filter((r, i) => !unique.some((other, j) => j !== i && r.startsWith(other + '/')));
  for (const key of minimal) {
    if (hasOverlap(activeCheckoutActivities, key) || hasOverlap(activeExclusiveCheckouts, key)) {
      throw new CheckoutBusyError('A session turn or git operation is already in progress for this checkout. Try again in a moment.');
    }
  }
  for (const key of minimal) {
    activeExclusiveCheckouts.set(key, (activeExclusiveCheckouts.get(key) ?? 0) + 1);
  }
  try {
    return await fn();
  } finally {
    for (const key of minimal) {
      const next = (activeExclusiveCheckouts.get(key) ?? 1) - 1;
      if (next <= 0) activeExclusiveCheckouts.delete(key);
      else activeExclusiveCheckouts.set(key, next);
    }
  }
}

// ---- Kernel Seatbelt confined filesystem primitives (eliminates ancestor-swap races) -------

function escapeSb(s: string): string {
  return JSON.stringify(s);
}

function normalizeNoTrailingSlash(p: string): string {
  return p.length > 1 && p.endsWith('/') ? p.slice(0, -1) : p;
}

/**
 * Removes `targetPath` (file or directory tree) while macOS Seatbelt confines ALL kernel
 * `file-write*` syscalls strictly under `allowedRootReal`, so even an ancestor directory swapped
 * into a symlink mid-flight cannot redirect deletion outside `allowedRootReal`.
 */
export async function confinedRemove(
  allowedRootReal: string,
  targetPath: string,
  recursive = false,
): Promise<void> {
  const root = normalizeNoTrailingSlash(allowedRootReal);
  const normTarget = normalizeNoTrailingSlash(targetPath);
  if (normTarget === root || !normTarget.startsWith(root + '/')) {
    throw new Error('Refusing confined removal outside allowed root');
  }
  if (process.platform === 'darwin' && existsSync(SANDBOX_EXEC) && existsSync(RM_BIN)) {
    const profile = [
      '(version 1)',
      '(allow default)',
      '(deny network*)',
      '(deny file-write*)',
      `(allow file-write* (subpath ${escapeSb(root)}))`,
      '(deny process-exec)',
      `(allow process-exec (literal ${escapeSb(RM_BIN)}))`,
    ].join('\n');
    await new Promise<void>((resolve, reject) => {
      execFile(
        SANDBOX_EXEC,
        ['-p', profile, RM_BIN, recursive ? '-rf' : '-f', '--', normTarget],
        { cwd: root, env: { PATH: '/bin:/usr/bin' }, timeout: 15_000, maxBuffer: 2 * 1024 * 1024 },
        (err, _stdout, stderr) => {
          if (err) reject(new Error(stderr?.trim() || err.message));
          else resolve();
        },
      );
    });
    return;
  }
  const st = await lstat(normTarget).catch(() => undefined);
  if (!st || st.isSymbolicLink()) return;
  if (recursive) await rm(normTarget, { recursive: true, force: true });
  else await unlink(normTarget);
}

/**
 * Removes an empty directory strictly inside `allowedRootReal` with macOS Seatbelt confining all
 * kernel `file-write*` syscalls to `allowedRootReal`.
 */
export async function confinedRmdir(allowedRootReal: string, targetDir: string): Promise<void> {
  const root = normalizeNoTrailingSlash(allowedRootReal);
  const normTarget = normalizeNoTrailingSlash(targetDir);
  if (normTarget === root || !normTarget.startsWith(root + '/')) {
    throw new Error('Refusing confined rmdir outside allowed root');
  }
  if (process.platform === 'darwin' && existsSync(SANDBOX_EXEC) && existsSync(RMDIR_BIN)) {
    const profile = [
      '(version 1)',
      '(allow default)',
      '(deny network*)',
      '(deny file-write*)',
      `(allow file-write* (subpath ${escapeSb(root)}))`,
      '(deny process-exec)',
      `(allow process-exec (literal ${escapeSb(RMDIR_BIN)}))`,
    ].join('\n');
    await new Promise<void>((resolve, reject) => {
      execFile(
        SANDBOX_EXEC,
        ['-p', profile, RMDIR_BIN, '--', normTarget],
        { cwd: root, env: { PATH: '/bin:/usr/bin' }, timeout: 5_000, maxBuffer: 256 * 1024 },
        (err, _stdout, stderr) => {
          if (err) reject(new Error(stderr?.trim() || err.message));
          else resolve();
        },
      );
    });
    return;
  }
  const st = await lstat(normTarget).catch(() => undefined);
  if (!st || st.isSymbolicLink() || !st.isDirectory()) throw new Error('Not a directory');
  await rmdir(normTarget);
}

/**
 * Creates a directory (and missing parents) strictly inside `allowedRootReal` while macOS Seatbelt
 * confines all kernel `file-write*` syscalls to `allowedRootReal`.
 */
export async function confinedMkdir(allowedRootReal: string, targetDir: string): Promise<void> {
  const root = normalizeNoTrailingSlash(allowedRootReal);
  const normTarget = normalizeNoTrailingSlash(targetDir);
  if (normTarget === root) return;
  if (!normTarget.startsWith(root + '/')) {
    throw new Error('Refusing confined mkdir outside allowed root');
  }
  if (process.platform === 'darwin' && existsSync(SANDBOX_EXEC) && existsSync(MKDIR_BIN)) {
    const profile = [
      '(version 1)',
      '(allow default)',
      '(deny network*)',
      '(deny file-write*)',
      `(allow file-write* (subpath ${escapeSb(root)}))`,
      '(deny process-exec)',
      `(allow process-exec (literal ${escapeSb(MKDIR_BIN)}))`,
    ].join('\n');
    await new Promise<void>((resolve, reject) => {
      execFile(
        SANDBOX_EXEC,
        ['-p', profile, MKDIR_BIN, '-p', '--', normTarget],
        { cwd: root, env: { PATH: '/bin:/usr/bin' }, timeout: 5_000, maxBuffer: 256 * 1024 },
        (err, _stdout, stderr) => {
          if (err) reject(new Error(stderr?.trim() || err.message));
          else resolve();
        },
      );
    });
    return;
  }
  await mkdir(normTarget, { recursive: true });
}

/**
 * Writes a brand-new file inside `allowedDirReal` using `confinedRemove` + `O_CREAT | O_EXCL |
 * O_NOFOLLOW_ANY`, eliminating both symlink-following and preplanted hard-link overwrites.
 */
export async function writeFreshFileConfined(
  allowedDirReal: string,
  fileName: string,
  data: Buffer,
  mode = 0o600,
  times?: { atime: Date; mtime: Date },
): Promise<void> {
  if (!fileName || fileName.includes('/') || fileName === '.' || fileName === '..') {
    throw new Error('Invalid target filename');
  }
  const dir = normalizeNoTrailingSlash(allowedDirReal);
  const target = join(dir, fileName);
  await confinedRemove(dir, target, false).catch(() => {});
  const fh = await open(target, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL | constants.O_NONBLOCK | NO_LINKS, mode);
  try {
    const st = await fh.stat();
    if (!st.isFile() || st.nlink > 1) throw new Error('Refusing non-regular or hard-linked target');
    await fh.writeFile(data);
    if (times) await fh.utimes(times.atime, times.mtime);
  } finally {
    await fh.close().catch(() => {});
  }
}

/**
 * Runs macOS APFS CoW `/bin/cp -cPR` inside Seatbelt confining BOTH:
 * - kernel `file-read-data` to system runtime directories + `srcRootReal/srcRelName` + `dstRootReal`
 * - kernel `file-write*` strictly under `dstRootReal`
 * Never re-resolves `src` through `realpath`, never follows symlinks (`-P`), and deletes any
 * symlink or partial output if `src` was raced mid-flight.
 */
export async function confinedCowCloneDir(
  srcRootReal: string,
  srcRelName: string,
  dstRootReal: string,
  dstRelName: string,
  timeoutMs = 15_000,
): Promise<boolean> {
  if (process.platform !== 'darwin' || !existsSync(SANDBOX_EXEC) || !existsSync(CP_BIN)) return false;
  if (
    !srcRelName || srcRelName.includes('/') || srcRelName === '.' || srcRelName === '..' ||
    !dstRelName || dstRelName.includes('/') || dstRelName === '.' || dstRelName === '..'
  ) {
    return false;
  }
  const srcRoot = normalizeNoTrailingSlash(srcRootReal);
  const dstRoot = normalizeNoTrailingSlash(dstRootReal);
  const srcExpected = join(srcRoot, srcRelName);
  const dstExpected = join(dstRoot, dstRelName);
  if (!srcExpected.startsWith(srcRoot + '/') || !dstExpected.startsWith(dstRoot + '/')) return false;

  const profile = [
    '(version 1)',
    '(allow default)',
    '(deny network*)',
    '(deny file-read-data)',
    '(allow file-read-data' +
      ' (literal "/")' +
      ' (subpath "/bin")' +
      ' (subpath "/usr")' +
      ' (subpath "/System")' +
      ' (subpath "/Library")' +
      ' (subpath "/private/var/db")' +
      ' (subpath "/dev")' +
      ` (subpath ${escapeSb(srcExpected)})` +
      ` (subpath ${escapeSb(dstRoot)}))`,
    '(deny file-write*)',
    `(allow file-write* (subpath ${escapeSb(dstRoot)}))`,
    '(deny process-exec)',
    `(allow process-exec (literal ${escapeSb(CP_BIN)}))`,
  ].join('\n');

  try {
    await new Promise<void>((resolve, reject) => {
      execFile(
        SANDBOX_EXEC,
        ['-p', profile, CP_BIN, '-cPR', '--', srcExpected, dstExpected],
        { cwd: dstRoot, env: { PATH: '/bin:/usr/bin' }, timeout: timeoutMs, maxBuffer: 4 * 1024 * 1024 },
        (err, _stdout, stderr) => (err ? reject(new Error(stderr?.trim() || err.message)) : resolve()),
      );
    });
    const dstSt = await lstat(dstExpected).catch(() => undefined);
    if (!dstSt || dstSt.isSymbolicLink() || !dstSt.isDirectory()) {
      await confinedRemove(dstRoot, dstExpected, true).catch(() => {});
      return false;
    }
    return true;
  } catch {
    await confinedRemove(dstRoot, dstExpected, true).catch(() => {});
    return false;
  }
}

/**
 * Copies a regular file strictly through `O_NOFOLLOW_ANY`-verified open file handles and
 * Seatbelt-confined parent directory creation so neither source nor destination ancestor symlinks
 * can be swapped between check and copy.
 */
export async function copyFileHandleBound(
  srcRootReal: string,
  srcRelPath: string,
  dstRootReal: string,
  dstRelPath: string,
  maxFileBytes: number,
): Promise<{ copied: boolean; bytes: number }> {
  const srcRoot = normalizeNoTrailingSlash(srcRootReal);
  const dstRoot = normalizeNoTrailingSlash(dstRootReal);
  const srcPath = join(srcRoot, srcRelPath);
  const dstPath = join(dstRoot, dstRelPath);
  if (!srcPath.startsWith(srcRoot + '/') || !dstPath.startsWith(dstRoot + '/')) {
    return { copied: false, bytes: 0 };
  }

  let srcFh;
  let dstFh;
  try {
    srcFh = await open(srcPath, constants.O_RDONLY | constants.O_NONBLOCK | NO_LINKS);
    const srcStat = await srcFh.stat();
    if (!srcStat.isFile() || srcStat.size > maxFileBytes) return { copied: false, bytes: 0 };
    const srcRealNow = await realpath(srcPath).catch(() => '');
    const srcHere = srcRealNow.startsWith(srcRoot + '/') ? await lstat(srcRealNow).catch(() => undefined) : undefined;
    if (!srcHere || srcHere.dev !== srcStat.dev || srcHere.ino !== srcStat.ino) {
      return { copied: false, bytes: 0 };
    }

    // Create destination parent directories inside Seatbelt confinement, then verify no symlinks.
    const parentDir = dirname(dstPath);
    if (parentDir !== dstRoot) {
      await confinedMkdir(dstRoot, parentDir);
    }
    const parts = dstRelPath.split('/');
    let cur = dstRoot;
    for (let i = 0; i < parts.length - 1; i++) {
      cur = join(cur, parts[i]);
      const st = await lstat(cur).catch(() => undefined);
      if (!st || st.isSymbolicLink() || !st.isDirectory()) return { copied: false, bytes: 0 };
    }
    const parentReal = await realpath(parentDir).catch(() => '');
    if (parentReal !== dstRoot && !parentReal.startsWith(dstRoot + '/')) {
      return { copied: false, bytes: 0 };
    }

    // Kernel-enforced O_NOFOLLOW_ANY + O_EXCL refuses any symlink anywhere in the destination path.
    const dstMode = srcStat.mode & 0o111 ? 0o700 : 0o600;
    dstFh = await open(dstPath, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL | constants.O_NONBLOCK | NO_LINKS, dstMode);
    const dstStat = await dstFh.stat();
    if (!dstStat.isFile() || dstStat.nlink > 1) return { copied: false, bytes: 0 };
    // Explicitly apply handle-bound fchmod so process umask cannot strip owner execute bits.
    if (dstMode !== 0o600) await dstFh.chmod(dstMode);

    const chunkSize = 256 * 1024;
    const buf = Buffer.allocUnsafe(Math.min(Math.max(srcStat.size, 1), chunkSize));
    let written = 0;
    while (written < srcStat.size) {
      const toRead = Math.min(buf.length, srcStat.size - written);
      const { bytesRead } = await srcFh.read(buf, 0, toRead, written);
      if (bytesRead <= 0) break;
      await dstFh.write(buf, 0, bytesRead, written);
      written += bytesRead;
    }
    return { copied: true, bytes: written };
  } catch {
    return { copied: false, bytes: 0 };
  } finally {
    await srcFh?.close().catch(() => {});
    await dstFh?.close().catch(() => {});
  }
}
