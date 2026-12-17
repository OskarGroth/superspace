// Zero-pollution per-turn git checkpoints, safe revert (with automatic pre-revert safety
// checkpoint), and explicit local commits.
//
// Security invariants (AGENTS.md & server/worktrees.ts):
// - Every mutating git operation runs inside macOS Seatbelt with `(deny network*)` and
//   `(deny process-exec)` except for the resolved `git` binary itself (reusing
//   `gitWorktreeSeatbeltProfile` & `auditRepoConfig` from `./worktrees.ts`).
// - Scrubbed `GIT_*` environment and explicit CLI overrides disabling hooks, fsmonitor,
//   submodules, ssh/proxy/pager/editor/askpass, credentials, network, and LFS filters.
// - Never touches the user's real `.git/index`, `HEAD`, branches, or stash during checkpoint
//   capture (uses a stat-cached scratch index under `<commonReal>/superspace-checkpoint-indexes/`).
// - Never runs `git push` or any network git command.
// - Serializes mutating operations per repository (`commonReal`) via an in-process FIFO lease.

import { execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, realpathSync } from 'node:fs';
import { lstat, mkdir, readdir, realpath } from 'node:fs/promises';
import { homedir } from 'node:os';
import { basename, dirname, join } from 'node:path';
import type { Changes, CheckpointList, CommitResult, RevertResult, TurnCheckpoint } from '../shared/types.ts';
import { computeWorkingTreeStateToken, diffTracked, MAX_FILES } from './changes.ts';
import { confinedRemove, confinedRmdir, writeFreshFileConfined } from './checkoutLock.ts';
import { detectGitBusyOperation, findRepo, insideTree, isolated, readHead, readSafe, usesReftable, type Repo } from './isolatedGit.ts';
import { auditRepoConfig, gitWorktreeSeatbeltProfile, WorktreeError } from './worktrees.ts';

const FULL_OID = /^[0-9a-f]{40}([0-9a-f]{24})?$/;

// Direct git binaries only (never the /usr/bin/git xcrun shim) so Seatbelt can allowlist one binary.
const GIT = [
  '/opt/homebrew/bin/git',
  '/usr/local/bin/git',
  '/Library/Developer/CommandLineTools/usr/bin/git',
  '/Applications/Xcode.app/Contents/Developer/usr/bin/git',
].find((p) => existsSync(p));
const REAL_GIT = (() => {
  if (!GIT) return undefined;
  try {
    return realpathSync(GIT);
  } catch {
    return GIT;
  }
})();
const SANDBOX_EXEC = '/usr/bin/sandbox-exec';

const SAFE_GIT_ARGS: readonly string[] = [
  '-c', 'core.hooksPath=/dev/null',
  '-c', 'core.fsmonitor=false',
  '-c', 'submodule.recurse=false',
  '-c', 'core.sshCommand=false',
  '-c', 'core.askPass=',
  '-c', 'core.pager=cat',
  '-c', 'core.editor=false',
  '-c', 'core.gitProxy=',
  '-c', 'core.alternateRefsCommand=',
  '-c', 'credential.helper=',
  '-c', 'protocol.allow=never',
  '-c', 'filter.lfs.smudge=',
  '-c', 'filter.lfs.process=',
  '-c', 'filter.lfs.clean=',
  '-c', 'filter.lfs.required=false',
  '-c', 'core.quotepath=false',
];

const SAFE_SESSION_ID_RE = /^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$/;
const CHECKPOINT_REF_ROOT = 'refs/superspace/checkpoints';
const SCRATCH_INDEX_DIR = 'superspace-checkpoint-indexes';
const CHECKPOINT_TRAILER = 'Superspace-Checkpoint: ';
const MAX_COMMIT_MESSAGE_CHARS = 4000;
export const MAX_SCRATCH_INDEX_FILES = 32;
export const SCRATCH_INDEX_MAX_AGE_MS = 14 * 24 * 60 * 60 * 1000;

export class CheckpointError extends Error {
  status: number;
  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

// ---- Workspace lease (in-process FIFO async mutex keyed by commonReal) ----------------

const leases = new Map<string, Promise<void>>();

/**
 * Serializes mutating git operations on the same repository (`commonReal`) in strict FIFO order
 * so concurrent checkpoint captures, reverts, and commits never race `.git/index.lock`.
 */
export async function withWorkspaceLease<T>(key: string, fn: () => Promise<T>): Promise<T> {
  const prev = leases.get(key) ?? Promise.resolve();
  let release!: () => void;
  const next = new Promise<void>((resolve) => {
    release = resolve;
  });
  const tail = prev.then(() => next);
  leases.set(key, tail);
  await prev;
  try {
    return await fn();
  } finally {
    release();
    if (leases.get(key) === tail) leases.delete(key);
  }
}

// ---- Validation & Seatbelt git execution ----------------------------------------------

export function validateSessionId(sessionId: string): string {
  if (typeof sessionId !== 'string' || !SAFE_SESSION_ID_RE.test(sessionId)) {
    throw new CheckpointError(400, 'Invalid session id for checkpoint ref');
  }
  return sessionId;
}

function validateTurn(turn: number): number {
  if (!Number.isInteger(turn) || turn < 1) {
    throw new CheckpointError(400, 'Checkpoint turn must be a positive integer');
  }
  return turn;
}

function cleanGitEnv(gitBin: string, extra?: Record<string, string>): NodeJS.ProcessEnv {
  const env: NodeJS.ProcessEnv = Object.fromEntries(
    Object.entries(process.env).filter(([k]) => !k.startsWith('GIT_') && k !== 'DEVELOPER_DIR'),
  );
  return {
    ...env,
    PATH: [dirname(gitBin), '/usr/bin', '/bin', '/usr/sbin', '/sbin'].join(':'),
    GIT_CONFIG_NOSYSTEM: '1',
    GIT_CONFIG_SYSTEM: '/dev/null',
    GIT_CONFIG_GLOBAL: '/dev/null',
    GIT_ATTR_NOSYSTEM: '1',
    GIT_NO_LAZY_FETCH: '1',
    GIT_NO_REPLACE_OBJECTS: '1',
    GIT_TERMINAL_PROMPT: '0',
    GIT_PAGER: 'cat',
    GIT_LFS_SKIP_SMUDGE: '1',
    ...extra,
  };
}

export function repoWritableRoots(verified: VerifiedRepo): string[] {
  // Always reuse the canonical boundaries frozen during `resolveVerifiedRepo` — never re-resolve
  // paths later where a symlink swap could expand Seatbelt write authorization to another repo.
  return [verified.repo.root, verified.repo.gitDir, verified.commonReal];
}

export function runSeatbeltGit(
  cwd: string,
  args: string[],
  extraEnv: Record<string, string>,
  writablePaths: string[],
): Promise<string> {
  if (process.platform !== 'darwin' || !existsSync(SANDBOX_EXEC) || !GIT || !REAL_GIT) {
    return Promise.reject(
      new CheckpointError(400, 'Isolated git operations require macOS Seatbelt confinement and a direct git binary'),
    );
  }
  let profile: string;
  try {
    profile = gitWorktreeSeatbeltProfile(GIT, REAL_GIT, writablePaths);
  } catch (err) {
    return Promise.reject(
      new CheckpointError(err instanceof WorktreeError ? err.status : 400, err instanceof Error ? err.message : String(err)),
    );
  }
  const fullArgs = ['-p', profile, GIT, ...SAFE_GIT_ARGS, ...args];
  return new Promise((resolve, reject) => {
    execFile(
      SANDBOX_EXEC,
      fullArgs,
      { cwd, env: cleanGitEnv(GIT, extraEnv), maxBuffer: 64 * 1024 * 1024, timeout: 30_000 },
      (err, stdout, stderr) => {
        if (err) reject(new Error(stderr?.trim() || err.message));
        else resolve(stdout);
      },
    );
  });
}

export interface VerifiedRepo {
  repo: Repo;
  commonReal: string;
  head: { commit: string; branch?: string };
  configText: string;
}

/** Verifies ownership, repo-root boundary (ancestor-repo refusal), non-reftable, non-commitless, and safe git config before any mutating git command. */
export async function resolveVerifiedRepo(cwd: string, opts?: { requireRepoRoot?: boolean }): Promise<VerifiedRepo> {
  const realCwd = await realpath(cwd).catch(() => cwd);
  const repo = await findRepo(realCwd);
  if (!repo) throw new CheckpointError(400, 'That folder is not in a git repository');
  if (await usesReftable(repo)) {
    throw new CheckpointError(400, 'This repository uses git reftables, which Superspace checkpoints don’t support yet');
  }

  const commonReal = await realpath(repo.commonDir).catch(() => undefined);
  const commonSt = commonReal ? await lstat(commonReal).catch(() => undefined) : undefined;
  if (!commonReal || !commonSt?.isDirectory() || (process.getuid && commonSt.uid !== process.getuid())) {
    throw new CheckpointError(400, 'This repository’s git directory is not owned by your user');
  }

  const rootReal = await realpath(repo.root).catch(() => undefined);
  const rootSt = rootReal ? await lstat(rootReal).catch(() => undefined) : undefined;
  if (!rootReal || !rootSt?.isDirectory()) {
    throw new CheckpointError(400, 'Could not resolve repository working tree root');
  }
  // Ancestor-repo safety guard: refuse if the resolved repo root is `$HOME` or `/` (a giant ancestor repo),
  // while preserving checkpoints/Undo for legitimate nested project subdirectories inside a repo or Superspace worktree.
  const homeReal = await realpath(homedir()).catch(() => homedir());
  if (rootReal === '/' || rootReal === homeReal) {
    throw new CheckpointError(
      400,
      'Refusing git operation: working folder resolves to an ancestor home/root repository.',
    );
  }
  if (opts?.requireRepoRoot === true && realCwd !== rootReal) {
    throw new CheckpointError(
      400,
      'Refusing git operation: working folder is a subdirectory of an ancestor git repository rather than the repository top level.',
    );
  }

  const gitDirReal = await realpath(repo.gitDir).catch(() => undefined);
  const gitDirSt = gitDirReal ? await lstat(gitDirReal).catch(() => undefined) : undefined;
  if (!gitDirReal || !gitDirSt?.isDirectory() || (process.getuid && gitDirSt.uid !== process.getuid())) {
    throw new CheckpointError(400, 'This repository’s git metadata directory is not owned by your user');
  }

  for (const wtCfg of [join(commonReal, 'config.worktree'), join(gitDirReal, 'config.worktree')]) {
    const st = await lstat(wtCfg).catch(() => undefined);
    if (st) {
      throw new CheckpointError(400, 'This repository uses config.worktree; Superspace refuses to mutate it for safety');
    }
  }

  const configBuf = await readSafe(join(commonReal, 'config'), 1024 * 1024);
  if (configBuf === undefined) {
    throw new CheckpointError(400, 'Could not safely read this repository’s git config (missing, symlinked, or too large)');
  }
  const configText = configBuf.toString('utf8');
  try {
    auditRepoConfig(configText);
  } catch (err) {
    if (err instanceof WorktreeError) throw new CheckpointError(err.status, err.message);
    throw err;
  }

  const head = await readHead(repo);
  if (!head.commit) {
    throw new CheckpointError(400, 'This git repository has no commits yet');
  }

  return {
    repo: { root: rootReal, gitDir: gitDirReal, commonDir: commonReal },
    commonReal,
    head: { commit: head.commit, branch: head.branch },
    configText,
  };
}

// ---- Stat-cached scratch index management ---------------------------------------------

/** Ensures `<commonReal>/superspace-checkpoint-indexes` is a real non-symlink dir strictly inside `commonReal`. */
async function ensureScratchIndexDir(commonReal: string): Promise<string> {
  const dir = join(commonReal, SCRATCH_INDEX_DIR);
  const st = await lstat(dir).catch(() => undefined);
  if (st) {
    if (st.isSymbolicLink() || !st.isDirectory()) {
      throw new CheckpointError(400, 'Refusing to use symlink or non-directory for checkpoint scratch indexes');
    }
  } else {
    try {
      await mkdir(dir, { mode: 0o700 });
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code !== 'EEXIST') throw err;
      const recheck = await lstat(dir).catch(() => undefined);
      if (!recheck || recheck.isSymbolicLink() || !recheck.isDirectory()) {
        throw new CheckpointError(400, 'Refusing to use symlink or non-directory for checkpoint scratch indexes');
      }
    }
  }
  const real = await realpath(dir);
  if (real !== join(commonReal, SCRATCH_INDEX_DIR)) {
    throw new CheckpointError(400, 'Checkpoint scratch index directory escaped repository git directory');
  }
  return real;
}

/**
 * Prunes scratch index files under `dir`:
 * - removes any file older than `maxAgeMs` (default 14 days), and
 * - trims the oldest files when more than `maxFiles` (default 32) exist.
 * Never follows symlinks and preserves `keepFile` when specified.
 */
export async function pruneScratchIndexes(
  dir: string,
  opts?: { maxFiles?: number; maxAgeMs?: number; now?: number; keepFile?: string; trustedRootReal?: string },
): Promise<number> {
  const maxFiles = opts?.maxFiles ?? MAX_SCRATCH_INDEX_FILES;
  const maxAgeMs = opts?.maxAgeMs ?? SCRATCH_INDEX_MAX_AGE_MS;
  const now = opts?.now ?? Date.now();
  const keepFile = opts?.keepFile;

  const dirSt = await lstat(dir).catch(() => undefined);
  if (!dirSt || dirSt.isSymbolicLink() || !dirSt.isDirectory()) return 0;

  // Preserve and enforce the caller's original trusted canonical boundary so a symlink swap
  // between lstat() and realpath() can never authorize Seatbelt deletion outside `.git`.
  const dirReal = await realpath(dir).catch(() => undefined);
  if (!dirReal) return 0;
  let boundary: string;
  if (opts?.trustedRootReal) {
    const trusted = opts.trustedRootReal.length > 1 && opts.trustedRootReal.endsWith('/')
      ? opts.trustedRootReal.slice(0, -1)
      : opts.trustedRootReal;
    if (dirReal !== trusted && !dirReal.startsWith(trusted + '/')) return 0;
    boundary = trusted;
  } else {
    const parentReal = await realpath(dirname(dir)).catch(() => undefined);
    if (!parentReal || dirReal !== join(parentReal, basename(dir))) return 0;
    boundary = dirReal;
  }

  const entries = await readdir(dirReal).catch(() => []);
  const files: { name: string; full: string; mtimeMs: number }[] = [];
  let removed = 0;

  for (const name of entries) {
    if (!name || name.includes('/') || name === '.' || name === '..') continue;
    const full = join(dirReal, name);
    const st = await lstat(full).catch(() => undefined);
    if (!st || st.isSymbolicLink() || !st.isFile()) continue;
    if (name !== keepFile && now - st.mtimeMs > maxAgeMs) {
      await confinedRemove(boundary, full, false).catch(() => {});
      removed++;
      continue;
    }
    files.push({ name, full, mtimeMs: st.mtimeMs });
  }

  if (files.length > maxFiles) {
    files.sort((a, b) => a.mtimeMs - b.mtimeMs);
    let remaining = files.length;
    for (const f of files) {
      if (remaining <= maxFiles) break;
      if (f.name === keepFile) continue;
      await confinedRemove(boundary, f.full, false).catch(() => {});
      removed++;
      remaining--;
    }
  }

  return removed;
}

async function resolveScratchIndexFile(idxDir: string, rootReal: string, safeId: string): Promise<string> {
  const scopeHash = createHash('sha256').update(`${rootReal}\0${safeId}`).digest('hex').slice(0, 24);
  const full = join(idxDir, scopeHash);
  const st = await lstat(full).catch(() => undefined);
  if (st && (st.isSymbolicLink() || !st.isFile())) {
    throw new CheckpointError(400, 'Refusing to use symlink or non-file as checkpoint scratch index');
  }
  return full;
}

// ---- Checkpoint metadata & read-only ref discovery ------------------------------------

interface CheckpointMetadata {
  version: 1;
  turn: number;
  sessionId: string;
  headOid: string;
  branch?: string;
  reason: 'turn' | 'pre-revert' | 'manual';
  createdAt: number;
  filesChanged: number;
  added: number;
  removed: number;
}

function formatCheckpointMessage(meta: CheckpointMetadata): string {
  return `superspace checkpoint turn ${meta.turn} (${meta.reason})\n\n${CHECKPOINT_TRAILER}${JSON.stringify(meta)}\n`;
}

function parseCheckpointTrailer(body: string): CheckpointMetadata | undefined {
  for (const line of body.split('\n')) {
    if (!line.startsWith(CHECKPOINT_TRAILER)) continue;
    try {
      const parsed = JSON.parse(line.slice(CHECKPOINT_TRAILER.length));
      if (
        parsed &&
        parsed.version === 1 &&
        typeof parsed.turn === 'number' &&
        typeof parsed.sessionId === 'string' &&
        typeof parsed.headOid === 'string' &&
        FULL_OID.test(parsed.headOid) &&
        (parsed.reason === 'turn' || parsed.reason === 'pre-revert' || parsed.reason === 'manual') &&
        typeof parsed.createdAt === 'number' &&
        typeof parsed.filesChanged === 'number' &&
        typeof parsed.added === 'number' &&
        typeof parsed.removed === 'number'
      ) {
        return {
          version: 1,
          turn: parsed.turn,
          sessionId: parsed.sessionId,
          headOid: parsed.headOid,
          ...(typeof parsed.branch === 'string' && parsed.branch ? { branch: parsed.branch } : {}),
          reason: parsed.reason,
          createdAt: parsed.createdAt,
          filesChanged: parsed.filesChanged,
          added: parsed.added,
          removed: parsed.removed,
        };
      }
    } catch {
      return undefined;
    }
  }
  return undefined;
}

interface RawRef {
  turn: number;
  ref: string;
  oid: string;
}

/**
 * Safely walks a chain of subdirectories under `baseReal` without following symlinks.
 * Returns undefined if any segment does not exist; throws if any segment is a symlink or non-dir.
 */
async function safeSubdir(baseReal: string, segments: string[]): Promise<string | undefined> {
  let cur = baseReal;
  for (const seg of segments) {
    cur = join(cur, seg);
    const st = await lstat(cur).catch(() => undefined);
    if (!st) return undefined;
    if (st.isSymbolicLink() || !st.isDirectory()) return undefined;
  }
  const real = await realpath(cur).catch(() => undefined);
  if (!real || !real.startsWith(baseReal + '/')) return undefined;
  return real;
}

/** Reads `refs/superspace/checkpoints/<safeId>/*` from loose refs and packed-refs (read-only, no symlinks). */
async function readCheckpointRefs(commonReal: string, safeId: string): Promise<RawRef[]> {
  const byTurn = new Map<number, RawRef>();
  const prefix = `${CHECKPOINT_REF_ROOT}/${safeId}/`;

  // 1. Packed refs (overridden by loose refs below, matching git semantics).
  const packed = (await readSafe(join(commonReal, 'packed-refs'), 64 * 1024 * 1024))?.toString('utf8') ?? '';
  if (packed) {
    for (const line of packed.split('\n')) {
      if (!line || line.startsWith('#') || line.startsWith('^')) continue;
      const sp = line.indexOf(' ');
      if (sp < 40) continue;
      const oid = line.slice(0, sp);
      const ref = line.slice(sp + 1).trim();
      if (!ref.startsWith(prefix) || !/^[0-9a-f]{40,64}$/.test(oid)) continue;
      const turnStr = ref.slice(prefix.length);
      if (!/^[1-9]\d*$/.test(turnStr)) continue;
      const turn = Number(turnStr);
      byTurn.set(turn, { turn, ref, oid });
    }
  }

  // 2. Loose refs under `<commonReal>/refs/superspace/checkpoints/<safeId>/`.
  const looseDir = await safeSubdir(commonReal, ['refs', 'superspace', 'checkpoints', safeId]);
  if (looseDir) {
    const names = await readdir(looseDir).catch(() => []);
    for (const name of names) {
      if (!/^[1-9]\d*$/.test(name)) continue;
      const content = (await readSafe(join(looseDir, name), 256))?.toString('utf8').trim();
      if (!content || !/^[0-9a-f]{40,64}$/.test(content)) continue;
      const turn = Number(name);
      byTurn.set(turn, { turn, ref: `${prefix}${turn}`, oid: content });
    }
  }

  return [...byTurn.values()].sort((a, b) => a.turn - b.turn);
}

/** Loads and parses all checkpoints for `safeId` in ascending `turn` order (read-only via `isolated`). */
async function loadCheckpointsFromRepo(repo: Repo, safeId: string): Promise<TurnCheckpoint[]> {
  const commonReal = await realpath(repo.commonDir).catch(() => repo.commonDir);
  const refs = await readCheckpointRefs(commonReal, safeId);
  if (refs.length === 0) return [];

  const oids = [...new Set(refs.map((r) => r.oid))];
  const raw = await isolated(repo, (git) => git(['log', '--no-walk', '--format=%H%x00%ct%x00%P%x00%B%x1e', ...oids]));
  const byOid = new Map<string, { meta?: CheckpointMetadata; ct: number; parent?: string }>();

  for (const record of raw.split('\x1e')) {
    const trimmed = record.replace(/^\n+/, '');
    if (!trimmed) continue;
    const i1 = trimmed.indexOf('\0');
    const i2 = i1 >= 0 ? trimmed.indexOf('\0', i1 + 1) : -1;
    const i3 = i2 >= 0 ? trimmed.indexOf('\0', i2 + 1) : -1;
    if (i1 < 0 || i2 < 0 || i3 < 0) continue;
    const oid = trimmed.slice(0, i1).trim();
    const ct = Number(trimmed.slice(i1 + 1, i2)) || 0;
    const rawParent = trimmed.slice(i2 + 1, i3).trim().split(/\s+/)[0] || '';
    const parent = FULL_OID.test(rawParent) ? rawParent : undefined;
    const body = trimmed.slice(i3 + 1);
    byOid.set(oid, { meta: parseCheckpointTrailer(body), ct, parent });
  }

  const out: TurnCheckpoint[] = [];
  for (const r of refs) {
    const info = byOid.get(r.oid);
    if (!info) continue;
    if (info.meta) {
      out.push({
        turn: r.turn,
        ref: r.ref,
        oid: r.oid,
        headOid: info.meta.headOid,
        ...(info.meta.branch ? { branch: info.meta.branch } : {}),
        reason: info.meta.reason,
        createdAt: info.meta.createdAt,
        filesChanged: info.meta.filesChanged,
        added: info.meta.added,
        removed: info.meta.removed,
      });
    } else {
      out.push({
        turn: r.turn,
        ref: r.ref,
        oid: r.oid,
        headOid: info.parent ?? r.oid,
        reason: 'turn',
        createdAt: info.ct * 1000,
        filesChanged: 0,
        added: 0,
        removed: 0,
      });
    }
  }
  return out.sort((a, b) => a.turn - b.turn);
}

/** Sums `filesChanged`, `added`, and `removed` from `git diff --numstat -z` output. */
function parseNumstatTotals(raw: string): { filesChanged: number; added: number; removed: number } {
  let filesChanged = 0;
  let added = 0;
  let removed = 0;
  const parts = raw.split('\0');
  for (let i = 0; i < parts.length; ) {
    const entry = parts[i++];
    if (!entry) break;
    const t1 = entry.indexOf('\t');
    const t2 = t1 >= 0 ? entry.indexOf('\t', t1 + 1) : -1;
    if (t1 < 0 || t2 < 0) continue;
    const addStr = entry.slice(0, t1);
    const remStr = entry.slice(t1 + 1, t2);
    const pathPart = entry.slice(t2 + 1);
    if (pathPart === '') {
      i += 2; // Rename/copy consumes oldPath and newPath.
    }
    filesChanged++;
    if (addStr !== '-' && remStr !== '-') {
      added += Number(addStr) || 0;
      removed += Number(remStr) || 0;
    }
  }
  return { filesChanged, added, removed };
}

// ---- Core capture implementation (caller MUST hold workspace lease) -------------------

async function captureCheckpointLocked(
  verified: VerifiedRepo,
  safeId: string,
  reason: 'turn' | 'pre-revert' | 'manual',
  opts?: { extraForceStagePaths?: string[]; excludePaths?: string[] },
): Promise<TurnCheckpoint | undefined> {
  const extraForceStagePaths = opts?.extraForceStagePaths;
  const excludePaths = opts?.excludePaths;
  const { repo, commonReal } = verified;
  const head = await readHead(repo);
  if (!head.commit) return undefined;

  const baseEnv: Record<string, string> = {
    GIT_DIR: repo.gitDir,
    GIT_WORK_TREE: repo.root,
    GIT_OPTIONAL_LOCKS: '0',
  };
  const authorEnv: Record<string, string> = {
    ...baseEnv,
    GIT_AUTHOR_NAME: 'Superspace',
    GIT_AUTHOR_EMAIL: 'superspace@local',
    GIT_COMMITTER_NAME: 'Superspace',
    GIT_COMMITTER_EMAIL: 'superspace@local',
  };

  const existing = await loadCheckpointsFromRepo(repo, safeId);
  const latest = existing.at(-1);

  // Clean-HEAD fast path: check via read-only isolated git whether working tree + index match HEAD
  // with no untracked files (excluding `.superspace`), no staged gitlink updates, and no tracked
  // `.superspace` entries in HEAD (which must be stripped so the checkpoint is always restorable).
  // Skip fast path whenever explicit extraForceStagePaths (e.g. pre-revert ignored collisions) exist.
  const headCommit = head.commit;
  const [statusOut, stagedVsHead, headHasSuperspace] = await isolated(repo, (git) =>
    Promise.all([
      git(['status', '--porcelain', '--untracked-files=normal', '--ignore-submodules=all', '--', '.', ':(exclude,literal).superspace']),
      git(['diff', '--cached', '--name-only', '-z', 'HEAD', '--', '.', ':(exclude,literal).superspace']),
      git(['ls-tree', '--name-only', '-z', headCommit, '--', ':(literal).superspace']),
    ]),
  );

  const writable = repoWritableRoots(verified);
  let treeOid: string;
  if (
    statusOut.trim() === '' &&
    stagedVsHead === '' &&
    headHasSuperspace === '' &&
    !(extraForceStagePaths && extraForceStagePaths.length > 0)
  ) {
    treeOid = (await runSeatbeltGit(repo.root, ['rev-parse', `${head.commit}^{tree}`], baseEnv, writable)).trim();
  } else {
    const idxDir = await ensureScratchIndexDir(commonReal);
    const scratchIdx = await resolveScratchIndexFile(idxDir, repo.root, safeId);
    const idxEnv: Record<string, string> = { ...authorEnv, GIT_INDEX_FILE: scratchIdx };

    // Seed scratch index from a safe copy of the real `.git/index` via confined fresh-inode write
    // (`O_CREAT | O_EXCL | O_NOFOLLOW_ANY`), preserving `.git/index`'s mtime via handle-bound
    // `futimes` so Git's racy-git detector still catches same-second, same-size edits.
    const realIndexPath = join(repo.gitDir, 'index');
    const realIndexBuf = await readSafe(realIndexPath, 64 * 1024 * 1024);
    if (realIndexBuf) {
      const idxSt = await lstat(realIndexPath).catch(() => undefined);
      const times = idxSt && !idxSt.isSymbolicLink() && idxSt.isFile() ? { atime: idxSt.atime, mtime: idxSt.mtime } : undefined;
      await writeFreshFileConfined(idxDir, basename(scratchIdx), realIndexBuf, 0o600, times);
    } else if (!existsSync(scratchIdx) || (latest && latest.headOid !== head.commit)) {
      await runSeatbeltGit(repo.root, ['read-tree', head.commit], idxEnv, writable);
    }

    // Discover untracked nested git repositories (reported with trailing `/` by `ls-files --others`)
    // so `git add -A` never fails on commitless nested repos (e.g. fresh `git init` subdirs),
    // and consistently exclude `.superspace` so captured checkpoints never contain paths restore rejects.
    const nestedDirs = new Set<string>(['.superspace', ...(excludePaths ?? [])]);
    const untrackedRaw = await runSeatbeltGit(
      repo.root,
      ['ls-files', '-z', '--others', '--exclude-standard', '--', '.', ':(exclude,literal).superspace'],
      baseEnv,
      writable,
    ).catch(() => '');
    for (const p of untrackedRaw.split('\0')) {
      if (!p.endsWith('/')) continue;
      const dirRel = p.slice(0, -1);
      if (insideTree(dirRel) && (await lstat(join(repo.root, dirRel, '.git')).catch(() => undefined))) {
        nestedDirs.add(dirRel);
      }
    }

    const stageIntoScratch = async () => {
      const excludeSpecs = [...nestedDirs].map((p) => `:(exclude,literal)${p}`);
      await runSeatbeltGit(repo.root, ['add', '-A', '--', '.', ...excludeSpecs], idxEnv, writable);
      // Explicitly snapshot any now-ignored files about to be overwritten during a revert so
      // undo via the `pre-revert` safety checkpoint never loses ignored-file edits.
      if (extraForceStagePaths && extraForceStagePaths.length > 0) {
        const BATCH = 100;
        for (let i = 0; i < extraForceStagePaths.length; i += BATCH) {
          const batch = extraForceStagePaths.slice(i, i + BATCH).map((p) => `:(literal)${p}`);
          await runSeatbeltGit(repo.root, ['add', '-f', '--', ...batch], idxEnv, writable);
        }
      }
      await runSeatbeltGit(repo.root, ['rm', '-r', '--cached', '--ignore-unmatch', '--', ':(literal).superspace'], idxEnv, writable);
    };

    try {
      await stageIntoScratch();
    } catch {
      // Corrupt or unreadable scratch index: discard via confined removal, re-seed from HEAD, and retry once.
      await confinedRemove(idxDir, scratchIdx, false).catch(() => {});
      await runSeatbeltGit(repo.root, ['read-tree', head.commit], idxEnv, writable);
      await stageIntoScratch();
    }

    treeOid = (await runSeatbeltGit(repo.root, ['write-tree'], idxEnv, writable)).trim();
    await pruneScratchIndexes(idxDir, { keepFile: basename(scratchIdx), trustedRootReal: join(commonReal, SCRATCH_INDEX_DIR) });
  }

  // Deduplicate unchanged turn checkpoints (pre-revert and manual capture unconditionally).
  if (reason === 'turn' && latest && latest.headOid === head.commit) {
    const latestTreeOid = (await runSeatbeltGit(repo.root, ['rev-parse', `${latest.oid}^{tree}`], baseEnv, writable)).trim();
    if (treeOid === latestTreeOid) return undefined;
  }

  const prevOid = latest ? latest.oid : head.commit;
  if (!FULL_OID.test(prevOid) || !FULL_OID.test(treeOid)) {
    throw new CheckpointError(400, 'Invalid git object id encountered during checkpoint capture');
  }
  // Tree-to-tree numstat (never reads submodule working trees; counts staged gitlink updates).
  const numstatRaw = await runSeatbeltGit(repo.root, ['diff', '--numstat', '-z', prevOid, treeOid, '--'], baseEnv, writable);
  const { filesChanged, added, removed } = parseNumstatTotals(numstatRaw);

  let turn = (latest?.turn ?? 0) + 1;
  // Never collide with an existing loose ref (including a symbolic ref planted under checkpoints/).
  const sessionRefDir = join(commonReal, CHECKPOINT_REF_ROOT, safeId);
  while (existsSync(join(sessionRefDir, String(turn)))) turn++;
  const ref = `${CHECKPOINT_REF_ROOT}/${safeId}/${turn}`;
  const createdAt = Date.now();
  const meta: CheckpointMetadata = {
    version: 1,
    turn,
    sessionId: safeId,
    headOid: head.commit,
    ...(head.branch ? { branch: head.branch } : {}),
    reason,
    createdAt,
    filesChanged,
    added,
    removed,
  };

  const oid = (
    await runSeatbeltGit(repo.root, ['commit-tree', treeOid, '-p', head.commit, '-m', formatCheckpointMessage(meta)], authorEnv, writable)
  ).trim();
  if (!FULL_OID.test(oid)) {
    throw new CheckpointError(500, 'git commit-tree returned an invalid object id');
  }
  const zeroOid = '0'.repeat(oid.length);
  // Create-only + --no-deref + core.logAllRefUpdates=false + Seatbelt write confinement guarantees
  // neither a pre-planted symbolic ref nor a reflog symlink can escape into branches or outside files.
  await runSeatbeltGit(
    repo.root,
    ['-c', 'core.logAllRefUpdates=false', 'update-ref', '--no-deref', ref, oid, zeroOid],
    baseEnv,
    writable,
  );

  return {
    turn,
    ref,
    oid,
    headOid: head.commit,
    ...(head.branch ? { branch: head.branch } : {}),
    reason,
    createdAt,
    filesChanged,
    added,
    removed,
  };
}

/**
 * Captures a zero-pollution hidden-ref checkpoint (`refs/superspace/checkpoints/<sessionId>/<turn>`).
 * Returns `undefined` cleanly when `cwd` is not a git repo, commitless, reftable, or fails safety
 * audit (never crashes a session turn), or when `reason === 'turn'` matches the latest checkpoint.
 */
export async function captureCheckpoint(
  cwd: string,
  sessionId: string,
  reason: 'turn' | 'pre-revert' | 'manual',
): Promise<TurnCheckpoint | undefined> {
  const safeId = validateSessionId(sessionId);
  let verified: VerifiedRepo;
  try {
    verified = await resolveVerifiedRepo(cwd);
  } catch (err) {
    if (err instanceof CheckpointError && err.status === 400) return undefined;
    throw err;
  }
  return withWorkspaceLease(verified.commonReal, () => captureCheckpointLocked(verified, safeId, reason));
}

/**
 * Captures an initial pre-turn baseline checkpoint ONLY when `sessionId` has zero checkpoints
 * so Turn 1 edits (and any pre-existing uncommitted work) can always be cleanly reverted.
 */
export async function captureBaselineIfEmpty(cwd: string, sessionId: string): Promise<TurnCheckpoint | undefined> {
  const safeId = validateSessionId(sessionId);
  let verified: VerifiedRepo;
  try {
    verified = await resolveVerifiedRepo(cwd);
  } catch (err) {
    if (err instanceof CheckpointError && err.status === 400) return undefined;
    throw err;
  }
  return withWorkspaceLease(verified.commonReal, async () => {
    const existing = await loadCheckpointsFromRepo(verified.repo, safeId);
    if (existing.length > 0) return undefined;
    return captureCheckpointLocked(verified, safeId, 'turn');
  });
}

/**
 * Lists all checkpoints for `sessionId` sorted ascending by `turn` (1, 2, 3, ...).
 * Strictly read-only (never mutates the repository or executes repo config/hooks).
 */
export async function listCheckpoints(cwd: string, sessionId: string): Promise<CheckpointList> {
  const safeId = validateSessionId(sessionId);
  const realCwd = await realpath(cwd).catch(() => cwd);
  const repo = await findRepo(realCwd);
  if (!repo) return { git: false, checkpoints: [] };
  if (await usesReftable(repo)) {
    return {
      git: true,
      root: repo.root,
      checkpoints: [],
      note: 'This repository keeps its refs in a reftable, which Superspace can’t read yet.',
    };
  }
  const head = await readHead(repo);
  const checkpoints = await loadCheckpointsFromRepo(repo, safeId);
  return {
    git: true,
    root: repo.root,
    branch: head.branch,
    checkpoints,
  };
}

/**
 * Computes the bb-tiered diff of checkpoint `turn` against its predecessor checkpoint
 * (or its base `headOid` for turn 1). Supports single-file on-demand loading via `opts.file`.
 */
export async function checkpointDiff(
  cwd: string,
  sessionId: string,
  turn: number,
  opts?: { file?: string },
): Promise<Changes> {
  const safeId = validateSessionId(sessionId);
  const validTurn = validateTurn(turn);
  if (opts?.file !== undefined && !insideTree(opts.file)) {
    throw new CheckpointError(400, 'Invalid file path');
  }

  const realCwd = await realpath(cwd).catch(() => cwd);
  const repo = await findRepo(realCwd);
  if (!repo) return { git: false, files: [] };
  if (await usesReftable(repo)) {
    return {
      git: true,
      root: repo.root,
      files: [],
      note: 'This repository keeps its refs in a reftable, which Superspace can’t read yet.',
    };
  }

  const checkpoints = await loadCheckpointsFromRepo(repo, safeId);
  const idx = checkpoints.findIndex((c) => c.turn === validTurn);
  if (idx < 0) {
    throw new CheckpointError(404, `Checkpoint turn ${validTurn} not found`);
  }
  const target = checkpoints[idx];
  const prev = idx > 0 ? checkpoints[idx - 1] : undefined;
  const baseOid = prev ? prev.oid : target.headOid;
  if (!FULL_OID.test(baseOid) || !FULL_OID.test(target.oid)) {
    throw new CheckpointError(400, 'Checkpoint metadata contains an invalid git object id');
  }

  return isolated(repo, async (git, head) => {
    const { files, totalTracked } = await diffTracked(git, baseOid, target.oid, opts);
    return {
      git: true,
      root: repo.root,
      branch: target.branch ?? head.branch,
      headOid: target.oid,
      files: files.slice(0, MAX_FILES),
      more: !opts?.file && totalTracked > MAX_FILES,
    };
  });
}

// ---- Safe checkpoint restore (revert) -------------------------------------------------

/**
 * Verifies every intermediate parent along `relPath` inside `rootReal` is never a symlink or
 * special non-file/non-directory node, and stays strictly inside `rootReal`. An ordinary regular
 * file blocking a parent directory (directory-to-file-to-directory revert) is allowed and stops
 * traversal cleanly.
 */
async function assertNoParentSymlinks(rootReal: string, relPath: string): Promise<void> {
  const parts = relPath.split('/');
  let cur = rootReal;
  for (let i = 0; i < parts.length - 1; i++) {
    cur = join(cur, parts[i]);
    const st = await lstat(cur).catch(() => undefined);
    if (!st) break; // Non-existent parent directory cannot be a symlink.
    if (st.isSymbolicLink()) {
      throw new CheckpointError(400, `Refusing to traverse symlinked path: ${parts.slice(0, i + 1).join('/')}`);
    }
    if (st.isFile()) break; // Regular file colliding with a checkpoint directory; valid file<->dir transition.
    if (!st.isDirectory()) {
      throw new CheckpointError(400, `Refusing to traverse non-directory path: ${parts.slice(0, i + 1).join('/')}`);
    }
    const resolved = await realpath(cur).catch(() => '');
    if (!resolved.startsWith(rootReal + '/')) {
      throw new CheckpointError(400, `Path escaped repository root: ${parts.slice(0, i + 1).join('/')}`);
    }
  }
}

/** Bounded check for whether a directory on disk is or contains a nested `.git` repository. */
async function dirContainsNestedGit(dirPath: string, depth = 0): Promise<boolean> {
  if (depth > 8) return true; // Fail closed on deeply nested colliding directory.
  if (await lstat(join(dirPath, '.git')).catch(() => undefined)) return true;
  const entries = await readdir(dirPath).catch(() => []);
  for (const name of entries) {
    if (!name || name === '.' || name === '..') continue;
    const child = join(dirPath, name);
    const st = await lstat(child).catch(() => undefined);
    if (st && !st.isSymbolicLink() && st.isDirectory()) {
      if (await dirContainsNestedGit(child, depth + 1)) return true;
    }
  }
  return false;
}

const MAX_COLLISION_DIR_DEPTH = 32;
const MAX_COLLISION_DIR_FILES = 20_000;

/**
 * Collects all files under a colliding non-nested-repo directory so `pre-revert` preserves
 * ignored files. Fails closed with `CheckpointError(400)` if depth or file count exceeds safe
 * bounds rather than silently omitting files that `git restore` would delete.
 */
async function collectFilesUnderDir(
  rootReal: string,
  relDir: string,
  out: Set<string>,
  state: { count: number },
  depth = 0,
): Promise<void> {
  if (depth > MAX_COLLISION_DIR_DEPTH) {
    throw new CheckpointError(400, `Colliding directory "${relDir}" is too deep to snapshot safely before reverting.`);
  }
  const dirFull = join(rootReal, relDir);
  const entries = await readdir(dirFull).catch(() => {
    throw new CheckpointError(400, `Could not inspect colliding directory "${relDir}" safely before reverting.`);
  });
  for (const name of entries) {
    if (!name || name === '.' || name === '..' || name === '.git') continue;
    const childRel = `${relDir}/${name}`;
    const st = await lstat(join(rootReal, childRel)).catch(() => undefined);
    if (!st) continue;
    if (st.isSymbolicLink() || st.isFile()) {
      if (++state.count > MAX_COLLISION_DIR_FILES) {
        throw new CheckpointError(400, `Colliding directory "${relDir}" has too many files to snapshot safely before reverting.`);
      }
      out.add(childRel);
    } else if (st.isDirectory()) {
      await collectFilesUnderDir(rootReal, childRel, out, state, depth + 1);
    }
  }
}

/**
 * Returns the relative prefix of the nearest nested git repository containing `relPath`,
 * OR `relPath` itself if `relPath` is a file-vs-directory collision whose on-disk directory
 * contains a nested `.git` repository (preventing `git restore` from wiping the nested repo).
 */
async function nestedGitRepoPrefix(rootReal: string, relPath: string): Promise<string | undefined> {
  const parts = relPath.split('/');
  let cur = rootReal;
  for (let i = 0; i < parts.length - 1; i++) {
    cur = join(cur, parts[i]);
    const gitMarker = await lstat(join(cur, '.git')).catch(() => undefined);
    if (gitMarker) return parts.slice(0, i + 1).join('/');
  }
  const leaf = join(rootReal, relPath);
  const leafSt = await lstat(leaf).catch(() => undefined);
  if (leafSt && !leafSt.isSymbolicLink() && leafSt.isDirectory()) {
    if (await dirContainsNestedGit(leaf)) return relPath;
  }
  return undefined;
}

/** Returns true if any ancestor directory of `relPath` inside `rootReal` contains its own `.git` entry. */
async function isInsideNestedGitRepo(rootReal: string, relPath: string): Promise<boolean> {
  return (await nestedGitRepoPrefix(rootReal, relPath)) !== undefined;
}

/** Best-effort removal of empty parent directories inside `rootReal` after unlinking untracked files. */
async function pruneEmptyParents(rootReal: string, relPath: string): Promise<void> {
  let cur = dirname(relPath);
  while (cur && cur !== '.' && cur !== '/') {
    if (cur === '.superspace' || cur.startsWith('.superspace/') || cur === '.git' || cur.startsWith('.git/')) break;
    const full = join(rootReal, cur);
    const st = await lstat(full).catch(() => undefined);
    if (!st || st.isSymbolicLink() || !st.isDirectory()) break;
    if (await lstat(join(full, '.git')).catch(() => undefined)) break;
    try {
      await confinedRmdir(rootReal, full);
    } catch {
      break; // Non-empty or permission error: stop walking up.
    }
    cur = dirname(cur);
  }
}

/**
 * Restores the working tree and index to checkpoint `turn`:
 * 1. Verifies the target checkpoint belongs to `sessionId` and checks for symlink escapes.
 * 2. Captures an automatic `pre-revert` safety checkpoint first so the revert itself can be undone.
 * 3. Restores tracked files + index via Seatbelt-confined `git restore`.
 * 4. Safely removes extra untracked files added after the target checkpoint (preserving `.superspace/`,
 *    `.git/`, and any nested git repositories).
 */
export async function restoreCheckpoint(cwd: string, sessionId: string, turn: number): Promise<RevertResult> {
  const safeId = validateSessionId(sessionId);
  const validTurn = validateTurn(turn);
  const verified = await resolveVerifiedRepo(cwd);

  return withWorkspaceLease(verified.commonReal, async () => {
    const { repo } = verified;
    const busyOp = await detectGitBusyOperation(repo.gitDir);
    if (busyOp) {
      throw new CheckpointError(409, `Repository has an in-progress git ${busyOp} operation. Finish or abort it first.`);
    }
    const baseEnv: Record<string, string> = {
      GIT_DIR: repo.gitDir,
      GIT_WORK_TREE: repo.root,
    };

    const checkpoints = await loadCheckpointsFromRepo(repo, safeId);
    const target = checkpoints.find((c) => c.turn === validTurn);
    if (!target) {
      throw new CheckpointError(404, `Checkpoint turn ${validTurn} not found`);
    }

    const writable = repoWritableRoots(verified);
    const targetPaths = (await runSeatbeltGit(repo.root, ['ls-tree', '-r', '-z', '--name-only', target.oid], baseEnv, writable))
      .split('\0')
      .filter(Boolean);
    const targetSet = new Set<string>();
    const nestedExcludes = new Set<string>();
    for (const p of targetPaths) {
      if (!insideTree(p) || p === '.superspace' || p.startsWith('.superspace/')) {
        throw new CheckpointError(400, `Checkpoint contains unsafe path: ${p}`);
      }
      await assertNoParentSymlinks(repo.root, p);
      const nestedPrefix = await nestedGitRepoPrefix(repo.root, p);
      if (nestedPrefix) nestedExcludes.add(nestedPrefix);
      targetSet.add(p);
    }

    // Also inspect currently tracked paths so nested git repos initialized after capture are excluded.
    const trackedPaths = (await runSeatbeltGit(repo.root, ['ls-files', '-z', '--cached'], baseEnv, writable))
      .split('\0')
      .filter(Boolean);
    for (const p of trackedPaths) {
      if (!insideTree(p)) continue;
      const nestedPrefix = await nestedGitRepoPrefix(repo.root, p);
      if (nestedPrefix) nestedExcludes.add(nestedPrefix);
    }

    // List current untracked files before mutating so we can verify there are no symlink escapes
    // and collect safe deletion candidates.
    const rawUntracked = (
      await runSeatbeltGit(
        repo.root,
        ['ls-files', '-z', '--others', '--exclude-standard', '--', '.', ':(exclude,literal).superspace/worktrees'],
        baseEnv,
        writable,
      )
    )
      .split('\0')
      .filter(Boolean);

    const untrackedToRemove: string[] = [];
    for (const p of rawUntracked) {
      if (p.endsWith('/')) continue; // Nested git repo or directory marker from git ls-files.
      if (targetSet.has(p)) continue;
      if (!insideTree(p)) continue;
      if (p === '.superspace' || p.startsWith('.superspace/') || p === '.git' || p.startsWith('.git/')) continue;
      await assertNoParentSymlinks(repo.root, p);
      if (await isInsideNestedGitRepo(repo.root, p)) continue;
      const full = join(repo.root, p);
      const st = await lstat(full).catch(() => undefined);
      if (!st || st.isDirectory()) continue;
      untrackedToRemove.push(p);
    }

    // Collect any existing files (including files inside a colliding directory, or a colliding
    // regular-file ancestor) at target checkpoint paths outside nested repos that could be
    // `.gitignore`d now and overwritten/deleted by `git restore`, so the `pre-revert` safety
    // checkpoint explicitly force-stages and preserves them for lossless undo.
    const collisionSet = new Set<string>();
    const scannedCollisionDirs = new Set<string>();
    const dirScanState = { count: 0 };
    for (const p of targetSet) {
      if (p === '.git' || p.startsWith('.git/') || p === '.superspace' || p.startsWith('.superspace/')) continue;
      let blocked = false;
      for (const ex of nestedExcludes) {
        if (p === ex || p.startsWith(ex + '/')) {
          blocked = true;
          break;
        }
      }
      if (blocked) continue;
      // Check regular-file ancestor collisions (e.g. target has `dir/file.txt`, disk has file `dir`).
      const parts = p.split('/');
      let cur = repo.root;
      let ancestorIsFile = false;
      for (let i = 0; i < parts.length - 1; i++) {
        cur = join(cur, parts[i]);
        const ancSt = await lstat(cur).catch(() => undefined);
        if (!ancSt) break;
        if (ancSt.isFile()) {
          collisionSet.add(parts.slice(0, i + 1).join('/'));
          ancestorIsFile = true;
          break;
        }
      }
      if (ancestorIsFile) continue;
      const st = await lstat(join(repo.root, p)).catch(() => undefined);
      if (!st) continue;
      if (st.isDirectory()) {
        if (!scannedCollisionDirs.has(p)) {
          scannedCollisionDirs.add(p);
          await collectFilesUnderDir(repo.root, p, collisionSet, dirScanState);
        }
      } else {
        collisionSet.add(p);
      }
    }
    const collisionPaths = [...collisionSet];

    // Capture automatic `pre-revert` safety checkpoint BEFORE changing any files!
    const safetyCheckpoint = await captureCheckpointLocked(verified, safeId, 'pre-revert', {
      extraForceStagePaths: collisionPaths,
      excludePaths: [...nestedExcludes],
    });

    // Restore tracked files + index from the target checkpoint without touching `.superspace/`
    // or any nested git repositories inside the workspace (use `literal` magic so glob characters
    // like `[1]` in directory names are excluded literally).
    const restoreExcludes = [':(exclude,literal).superspace', ...[...nestedExcludes].map((n) => `:(exclude,literal)${n}`)];
    await runSeatbeltGit(
      repo.root,
      ['restore', '--source', target.oid, '--worktree', '--staged', '--', '.', ...restoreExcludes],
      baseEnv,
      repoWritableRoots(verified),
    );

    // Safely remove extra untracked files inside kernel Seatbelt confinement (`repo.root`).
    let removedUntracked = 0;
    for (const p of untrackedToRemove) {
      await assertNoParentSymlinks(repo.root, p);
      if (await isInsideNestedGitRepo(repo.root, p)) continue;
      const full = join(repo.root, p);
      const st = await lstat(full).catch(() => undefined);
      if (!st || st.isDirectory()) continue;
      await confinedRemove(repo.root, full, false);
      removedUntracked++;
      await pruneEmptyParents(repo.root, p);
    }

    return {
      ok: true,
      revertedToTurn: validTurn,
      revertedToOid: target.oid,
      safetyCheckpoint,
      removedUntracked,
    };
  });
}

// ---- Explicit local commit (never pushes!) --------------------------------------------

/** Plain-text extraction of `[user]` name/email from a git config string (never executes git). */
function readUserIdentityFromConfig(raw: string): { name?: string; email?: string } {
  let inUser = false;
  let name: string | undefined;
  let email: string | undefined;
  for (const rawLine of raw.split('\n')) {
    const line = rawLine.trim();
    if (!line || line.startsWith('#') || line.startsWith(';')) continue;
    if (line.startsWith('[')) {
      inUser = /^\[user\]$/i.test(line.replace(/[#;].*$/, '').trim());
      continue;
    }
    if (!inUser) continue;
    const m = /^([A-Za-z]+)\s*=\s*(.+)$/.exec(line);
    if (!m) continue;
    const key = m[1].toLowerCase();
    const val = m[2].replace(/\s+[#;].*$/, '').trim().replace(/^"(.*)"$/, '$1');
    if (key === 'name' && val) name = val;
    else if (key === 'email' && val) email = val;
  }
  return { name, email };
}

async function resolveCommitIdentity(repoConfigText: string): Promise<{ name: string; email: string }> {
  const local = readUserIdentityFromConfig(repoConfigText);
  if (local.name && local.email) return { name: local.name, email: local.email };
  const globalBuf = await readSafe(join(homedir(), '.gitconfig'), 256 * 1024);
  const global = globalBuf ? readUserIdentityFromConfig(globalBuf.toString('utf8')) : {};
  return {
    name: local.name ?? global.name ?? 'Superspace',
    email: local.email ?? global.email ?? 'superspace@local',
  };
}

/**
 * Stages all uncommitted working-tree changes (excluding `.superspace/worktrees`) and creates a
 * local commit inside macOS Seatbelt with hooks disabled (`core.hooksPath=/dev/null` + `--no-verify`).
 * Refuses with `409` if `expectedBranch` does not match current `HEAD`, and `400` if clean or
 * invalid message. NEVER runs `git push`.
 */
export async function commitChanges(
  cwd: string,
  input: { message: string; expectedBranch?: string; expectedState?: string },
): Promise<CommitResult> {
  const message = typeof input?.message === 'string' ? input.message.trim() : '';
  if (!message) {
    throw new CheckpointError(400, 'Commit message is required');
  }
  if (message.length > MAX_COMMIT_MESSAGE_CHARS) {
    throw new CheckpointError(400, `Commit message is too long (maximum ${MAX_COMMIT_MESSAGE_CHARS} characters)`);
  }

  const verified = await resolveVerifiedRepo(cwd);

  return withWorkspaceLease(verified.commonReal, async () => {
    const { repo, configText } = verified;
    const busyOp = await detectGitBusyOperation(repo.gitDir);
    if (busyOp) {
      throw new CheckpointError(409, `Repository has an in-progress git ${busyOp} operation. Finish or abort it first.`);
    }
    const head = await readHead(repo);
    if (!head.commit) {
      throw new CheckpointError(400, 'This git repository has no commits yet');
    }
    if (input.expectedBranch !== undefined && head.branch !== input.expectedBranch) {
      throw new CheckpointError(
        409,
        `Branch drifted from "${input.expectedBranch}" to "${head.branch ?? '(detached HEAD)'}". Refresh before committing.`,
      );
    }

    const baseEnv: Record<string, string> = {
      GIT_DIR: repo.gitDir,
      GIT_WORK_TREE: repo.root,
    };

    const writable = repoWritableRoots(verified);
    if (input.expectedState) {
      let currentState: string;
      try {
        currentState = await computeWorkingTreeStateToken(
          (args) => runSeatbeltGit(repo.root, args, baseEnv, writable),
          repo.root,
          head.commit,
        );
      } catch {
        throw new CheckpointError(
          409,
          'Could not verify working tree snapshot before committing. Refresh and try again.',
        );
      }
      if (currentState !== input.expectedState) {
        throw new CheckpointError(
          409,
          'Working tree changed since you reviewed it. Refresh before committing.',
        );
      }
    }
    // Exclude untracked nested git repositories so `git add -A` never fails on commitless nested repos.
    const nestedDirs = new Set<string>();
    const untrackedRaw = await runSeatbeltGit(
      repo.root,
      ['ls-files', '-z', '--others', '--exclude-standard', '--', '.', ':(exclude,literal).superspace/worktrees'],
      baseEnv,
      writable,
    ).catch(() => '');
    for (const p of untrackedRaw.split('\0')) {
      if (!p.endsWith('/')) continue;
      const dirRel = p.slice(0, -1);
      if (insideTree(dirRel) && (await lstat(join(repo.root, dirRel, '.git')).catch(() => undefined))) {
        nestedDirs.add(dirRel);
      }
    }
    const excludeSpecs = [...nestedDirs].map((p) => `:(exclude,literal)${p}`);
    // Stage all working tree changes, then unstage `.superspace/worktrees` if not already ignored.
    await runSeatbeltGit(repo.root, ['add', '-A', '--', '.', ...excludeSpecs], baseEnv, writable);
    await runSeatbeltGit(repo.root, ['rm', '-r', '--cached', '--ignore-unmatch', '--', '.superspace/worktrees'], baseEnv, writable);

    // Compare staged index against HEAD without `--ignore-submodules=all` (index-vs-HEAD never
    // traverses submodule working trees, and preserves staged gitlink pointer updates).
    const staged = (await runSeatbeltGit(repo.root, ['diff', '--cached', '--name-only', '-z', 'HEAD'], baseEnv, writable))
      .split('\0')
      .filter(Boolean);
    if (staged.length === 0) {
      throw new CheckpointError(400, 'No changes to commit');
    }

    const identity = await resolveCommitIdentity(configText);
    const commitEnv: Record<string, string> = {
      ...baseEnv,
      GIT_AUTHOR_NAME: identity.name,
      GIT_AUTHOR_EMAIL: identity.email,
      GIT_COMMITTER_NAME: identity.name,
      GIT_COMMITTER_EMAIL: identity.email,
    };

    await runSeatbeltGit(repo.root, ['commit', '--no-verify', '-m', message], commitEnv, writable);
    const oid = (await runSeatbeltGit(repo.root, ['rev-parse', 'HEAD'], baseEnv, writable)).trim();

    return {
      ok: true,
      oid,
      ...(head.branch ? { branch: head.branch } : {}),
      summary: message.split('\n')[0],
      filesCommitted: staged.length,
    };
  });
}
