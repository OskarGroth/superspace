// Isolated git worktrees for non-Claude backends (Codex, Antigravity) so any agent can work in
// its own branch/checkout without touching Oskar's main working tree.
//
// Security invariants (docs/SECURITY.md & server/isolatedGit.ts):
// - Verifies repo and commonDir ownership, rejects reftables and commitless repos.
// - Resolves the main repository root when called from inside an existing linked worktree
//   (never nests worktree-inside-worktree).
// - Fails closed if `<commonDir>/config` cannot be safely read (symlink/FIFO/oversized/missing),
//   rejects `config.worktree` / `extensions.worktreeConfig` / `extensions.partialClone`, and
//   audits Git config using a single-pass scanner that handles comments, quotes, escapes, and
//   line continuations together (matching Git's config.c semantics).
// - On macOS, executes `git` inside `/usr/bin/sandbox-exec` with `(deny network*)` and
//   `(deny process-exec)` except for the resolved `git` binary itself, eliminating both config
//   parser edge cases and TOCTOU config-swap races at the kernel level.
// - Runs git by absolute path with scrubbed GIT_* env and explicit CLI overrides disabling hooks,
//   fsmonitor, submodules, ssh/proxy/pager/editor/askpass, credentials, network, and LFS filters.
// - On macOS, writes `.superspace/worktrees/` to `<commonDir>/info/exclude` using O_NOFOLLOW_ANY
//   on a verified open file handle (no symlink TOCTOU). Skips writing exclude on non-Darwin.

import { execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import { constants, existsSync, realpathSync } from 'node:fs';
import { lstat, mkdir, open, opendir, readdir, realpath } from 'node:fs/promises';
import { basename, dirname, isAbsolute, join, relative } from 'node:path';
import type { Db } from './db.ts';
import type { SessionSummary, WorktreeInfo, WorktreeKeptReason, WorktreeManagedBy } from '../shared/types.ts';
import { confinedCowCloneDir, confinedRemove, copyFileHandleBound } from './checkoutLock.ts';
import { findRepo, insideTree, isolated, readHead, readSafe, usesReftable } from './isolatedGit.ts';

// Prefer direct git binaries (never the /usr/bin/git xcrun shim) so Seatbelt can allowlist one binary.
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
const CP_BIN = '/bin/cp';
const O_NOFOLLOW_ANY = 0x20000000; // macOS kernel flag: refuse any symlink anywhere in path.
export const SUPERSPACE_WORKTREES_REL = '.superspace/worktrees';
const SUPERSPACE_MANAGED_MARKER = 'superspace-managed';
const WORKTREE_INSPECT_CONCURRENCY = 4;

/**
 * Resolves the exact rollback worktree target after a failed Goal launch ONLY when a brand-new
 * Superspace-managed worktree was provably created during this launch and is strictly distinct
 * from `originCwd` (never targeting a pre-existing checkout, e.g. a Claude origin worktree).
 */
export function resolveRollbackWorktreeTarget(input: {
  isFreshSession: boolean;
  createWt: boolean;
  originCwd: string;
  originWorktreeRoot?: string;
  startedMeta?: { createdWorktreeRoot?: string; createdWorktreeBranch?: string };
}): { path: string; expectedBranch?: string } | undefined {
  if (!input.isFreshSession || !input.createWt) return undefined;
  const createdRoot = input.startedMeta?.createdWorktreeRoot?.trim();
  if (!createdRoot || !isAbsolute(createdRoot)) return undefined;
  const normCreated = createdRoot.length > 1 ? createdRoot.replace(/\/+$/, '') : createdRoot;
  if (!normCreated.includes(`/${SUPERSPACE_WORKTREES_REL}/`)) return undefined;

  const normalize = (p: string | undefined): string | undefined => {
    if (!p) return undefined;
    const trimmed = p.length > 1 ? p.replace(/\/+$/, '') : p;
    try {
      return realpathSync(trimmed);
    } catch {
      return trimmed;
    }
  };
  const realCreated = normalize(normCreated) ?? normCreated;
  const realOrigin = normalize(input.originCwd);
  const realOriginWt = normalize(input.originWorktreeRoot);
  if (
    (realOrigin && (realCreated === realOrigin || realOrigin.startsWith(realCreated + '/'))) ||
    (realOriginWt && (realCreated === realOriginWt || realOriginWt.startsWith(realCreated + '/')))
  ) {
    return undefined;
  }
  return {
    path: realCreated,
    ...(input.startedMeta?.createdWorktreeBranch ? { expectedBranch: input.startedMeta.createdWorktreeBranch } : {}),
  };
}

export const WORKTREE_PORT_RANGE_START = 14000;
export const WORKTREE_PORT_RANGE_MAX_START = 29990;
export const WORKTREE_PORT_STRIDE = 10;
const WORKTREE_PORT_SLOTS = (WORKTREE_PORT_RANGE_MAX_START - WORKTREE_PORT_RANGE_START) / WORKTREE_PORT_STRIDE + 1;

/**
 * Deterministic 10-port block allocator for isolated Superspace worktrees.
 * Hashes `worktreeKey` into `14000..29990` (stride 10, so `end = start + 9` up to `29999`),
 * never colliding with Superspace's host ports (`4317`/`4318`).
 */
export function allocateWorktreePortBlock(worktreeKey: string): { start: number; end: number } {
  const key = (worktreeKey || '').trim() || 'default';
  const digest = createHash('sha256').update(key).digest();
  const slot = digest.readUInt32BE(0) % WORKTREE_PORT_SLOTS;
  const start = WORKTREE_PORT_RANGE_START + slot * WORKTREE_PORT_STRIDE;
  return { start, end: start + WORKTREE_PORT_STRIDE - 1 };
}

/**
 * Extracts the canonical isolated Superspace worktree key when a session runs inside an isolated
 * worktree, or returns `undefined` for non-worktree sessions (zero env mutation outside worktrees).
 */
export function worktreePortEnvForSession(meta: {
  worktree?: boolean;
  cwd?: string;
  origin?: string;
} | undefined): { SUPERSPACE_PORT: string; SUPERSPACE_PORT_END: string } | undefined {
  if (!meta?.cwd) return undefined;
  const normalized = meta.cwd.replace(/\/+$/, '');
  const marker = `/${SUPERSPACE_WORKTREES_REL}/`;
  const idx = normalized.indexOf(marker);
  let key: string | undefined;
  if (idx > 0) {
    const after = normalized.slice(idx + marker.length);
    const shortId = after.split('/')[0];
    if (shortId && SAFE_WORKTREE_NAME.test(shortId)) {
      key = `${normalized.slice(0, idx)}${marker}${shortId}`;
    }
  } else if (meta.worktree && meta.origin) {
    const normOrigin = meta.origin.replace(/\/+$/, '');
    if (normalized !== normOrigin) {
      const claudeMarker = '/.claude/worktrees/';
      const cIdx = normalized.indexOf(claudeMarker);
      if (cIdx > 0) {
        const shortId = normalized.slice(cIdx + claudeMarker.length).split('/')[0];
        if (shortId) key = `${normalized.slice(0, cIdx)}${claudeMarker}${shortId}`;
      } else {
        key = normalized;
      }
    }
  }
  if (!key) return undefined;
  const block = allocateWorktreePortBlock(key);
  return {
    SUPERSPACE_PORT: String(block.start),
    SUPERSPACE_PORT_END: String(block.end),
  };
}

const MAX_WORKTREEINCLUDE_CONFIG_BYTES = 64 * 1024;
const MAX_INCLUDE_FILES = 200;
const MAX_INCLUDE_BYTES = 50 * 1024 * 1024;
const CLONE_NODE_MODULES_TIMEOUT_MS = 15_000;
const SAFE_WORKTREE_NAME = /^[a-zA-Z0-9._-]{1,64}$/;
const SAFE_SUPERSPACE_BRANCH = /^superspace\/[a-zA-Z0-9._-]+$/;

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
];

export interface CreatedWorktree {
  /** Repository's main checkout root (used for grouping and rollback). */
  mainRoot: string;
  /** The newly created worktree's top directory (`<mainRoot>/.superspace/worktrees/<name>`). */
  worktreeRoot: string;
  /** Effective session cwd (preserves subdirectory inside the repo when applicable). */
  cwd: string;
  /** Git branch created for this worktree. */
  branch: string;
  /** Local base branch the worktree branched from, when origin was not detached. */
  baseBranch?: string;
  /** Exact commit OID the worktree branched from. */
  baseOid: string;
  /** Number of files copied from `.worktreeinclude` via APFS CoW / regular copy. */
  includedFiles?: number;
  /** True when `node_modules` was APFS CoW cloned into the worktree. */
  clonedNodeModules?: boolean;
}

export class WorktreeError extends Error {
  status: number;
  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

function cleanGitEnv(gitBin: string): NodeJS.ProcessEnv {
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
  };
}

/**
 * Seatbelt profile for `git worktree` subprocesses on macOS:
 * blocks ALL network access and ALL `execve()` except the resolved `git` binary itself,
 * so even a TOCTOU config swap cannot execute hooks, smudge/process filters, fsmonitor, or shells.
 */
export function gitWorktreeSeatbeltProfile(
  gitBin: string | undefined = GIT,
  realGit: string | undefined = REAL_GIT,
  writablePaths?: string[],
): string {
  if (!gitBin || !realGit) {
    throw new WorktreeError(400, 'No direct git binary found for Seatbelt-confined worktrees');
  }
  const allowed = [...new Set([gitBin, realGit])].map((p) => `(literal ${JSON.stringify(p)})`).join(' ');
  const lines = [
    '(version 1)',
    '(allow default)',
    '(deny network*)',
    '(deny process-exec)',
    `(allow process-exec ${allowed})`,
  ];
  if (writablePaths && writablePaths.length > 0) {
    const allowedWrites = [
      '(literal "/dev/null")',
      '(literal "/dev/tty")',
      ...[...new Set(writablePaths)].map((p) => `(subpath ${JSON.stringify(p)})`),
    ].join(' ');
    lines.push('(deny file-write*)', `(allow file-write* ${allowedWrites})`);
  }
  return lines.join('\n');
}

function runGit(cwd: string, args: string[], writablePaths?: string[]): Promise<string> {
  // Fail closed: never run `git worktree` against a repository without kernel Seatbelt confinement.
  if (process.platform !== 'darwin' || !existsSync(SANDBOX_EXEC) || !GIT || !REAL_GIT) {
    return Promise.reject(
      new WorktreeError(400, 'Isolated git worktrees require macOS Seatbelt confinement and a direct git binary'),
    );
  }
  const fullArgs = ['-p', gitWorktreeSeatbeltProfile(GIT, REAL_GIT, writablePaths), GIT, ...args];
  return new Promise((resolve, reject) => {
    execFile(SANDBOX_EXEC, fullArgs, { cwd, env: cleanGitEnv(GIT), maxBuffer: 16 * 1024 * 1024, timeout: 30_000 }, (err, stdout, stderr) => {
      if (err) reject(new Error(stderr?.trim() || err.message));
      else resolve(stdout);
    });
  });
}

/** Runs git inside the macOS Seatbelt sandbox with all `SAFE_GIT_ARGS` and scrubbed env. */
export function runSafeGit(cwd: string, args: string[], writablePaths?: string[]): Promise<string> {
  return runGit(cwd, [...SAFE_GIT_ARGS, ...args], writablePaths);
}

/**
 * Tokenizes raw Git config text into logical lines following Git's config.c rules:
 * - Comments (`#` or `;` outside double quotes) run straight to `\n`; a trailing `\` inside a
 *   comment does NOT continue the comment onto the next line.
 * - Backslash line continuations (`\` immediately before `\n` or `\r\n`) join lines ONLY when
 *   outside a comment (both inside and outside double quotes).
 * - Preserves double-quoted strings and escape sequences so headers and keys can be parsed safely.
 */
function logicalConfigLines(raw: string): string[] {
  const lines: string[] = [];
  let cur = '';
  let inQuotes = false;
  let inComment = false;

  for (let i = 0; i < raw.length; i++) {
    const ch = raw[i];
    if (inComment) {
      if (ch === '\n') {
        inComment = false;
        lines.push(cur);
        cur = '';
      }
      continue;
    }

    if (ch === '\r') {
      if (raw[i + 1] === '\n') continue; // Handled at `\n`.
      cur += ch;
      continue;
    }

    if (ch === '\n') {
      if (inQuotes) {
        throw new WorktreeError(400, 'Repository git config contains an unclosed quote; refusing to auto-create a worktree for safety.');
      }
      lines.push(cur);
      cur = '';
      continue;
    }

    if (ch === '\\') {
      const next = raw[i + 1];
      if (next === '\n') {
        // Line continuation outside comments: skip `\` and `\n`.
        i += 1;
        continue;
      }
      if (next === '\r' && raw[i + 2] === '\n') {
        i += 2;
        continue;
      }
      // Escape sequence (keep both characters for header/key parsing).
      cur += ch;
      if (i + 1 < raw.length) {
        cur += raw[++i];
      }
      continue;
    }

    if (ch === '"') {
      inQuotes = !inQuotes;
      cur += ch;
      continue;
    }

    if (!inQuotes && (ch === '#' || ch === ';')) {
      inComment = true;
      continue;
    }

    cur += ch;
  }

  if (inQuotes) {
    throw new WorktreeError(400, 'Repository git config contains an unclosed quote; refusing to auto-create a worktree for safety.');
  }
  if (cur.length > 0) lines.push(cur);
  return lines;
}

/**
 * Parses a Git config section header (`[section]`, `[section "sub"]`, or deprecated `[section.sub]`)
 * from a comment-stripped logical line. Returns undefined if the header is malformed.
 */
function parseSectionHeader(header: string): { section: string; subsection?: string; endIndex: number } | undefined {
  if (!header.startsWith('[')) return undefined;
  let inQuotes = false;
  let escaped = false;
  let closeIdx = -1;
  for (let i = 1; i < header.length; i++) {
    const ch = header[i];
    if (escaped) {
      escaped = false;
      continue;
    }
    if (ch === '\\' && inQuotes) {
      escaped = true;
      continue;
    }
    if (ch === '"') {
      inQuotes = !inQuotes;
      continue;
    }
    if (!inQuotes && ch === ']') {
      closeIdx = i;
      break;
    }
  }
  if (closeIdx < 0 || inQuotes) return undefined;
  const body = header.slice(1, closeIdx).trim();
  if (!body) return undefined;

  const quoted = /^([A-Za-z][A-Za-z0-9-]*)\s+"((?:\\.|[^"\\])*)"$/.exec(body);
  if (quoted) {
    const sub = quoted[2].replace(/\\(.)/g, '$1');
    return { section: quoted[1].toLowerCase(), subsection: sub, endIndex: closeIdx };
  }
  const plain = /^([A-Za-z][A-Za-z0-9-]*)$/.exec(body);
  if (plain) return { section: plain[1].toLowerCase(), endIndex: closeIdx };
  const dotted = /^([A-Za-z][A-Za-z0-9-]*)\.([A-Za-z0-9.-]+)$/.exec(body);
  if (dotted) return { section: dotted[1].toLowerCase(), subsection: dotted[2].toLowerCase(), endIndex: closeIdx };
  return undefined;
}

/**
 * Strictly audits repository git config text (failing closed on any directive that could execute
 * external commands during `git worktree add` or smuggle additional config files).
 */
export function auditRepoConfig(raw: string): void {
  const lines = logicalConfigLines(raw);
  let currentSection = '';
  let currentSubsection: string | undefined;

  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line) continue;

    if (line.startsWith('[')) {
      const parsed = parseSectionHeader(line);
      if (!parsed) {
        throw new WorktreeError(400, 'Repository git config contains an unsupported section header; refusing to auto-create a worktree for safety.');
      }
      currentSection = parsed.section;
      currentSubsection = parsed.subsection;

      if (currentSection === 'include' || currentSection === 'includeif') {
        throw new WorktreeError(400, 'This repository uses git config [include] directives; Superspace refuses to auto-create a worktree for safety.');
      }
      if (currentSection === 'filter' && currentSubsection !== 'lfs') {
        throw new WorktreeError(400, 'This repository defines custom git filters; Superspace refuses to auto-create a worktree for safety.');
      }
      const rest = line.slice(parsed.endIndex + 1).trim();
      if (!rest) continue;
      auditConfigKey(currentSection, currentSubsection, rest);
      continue;
    }

    auditConfigKey(currentSection, currentSubsection, line);
  }
}

function auditConfigKey(section: string, subsection: string | undefined, line: string): void {
  const m = /^([A-Za-z][A-Za-z0-9-]*)(?:\s*=\s*(.*))?$/.exec(line);
  if (!m) return;
  const key = m[1].toLowerCase();
  const value = (m[2] ?? '').trim().toLowerCase();
  if (section === 'extensions' && (key === 'worktreeconfig' || key === 'partialclone') && value !== 'false' && value !== '0') {
    throw new WorktreeError(400, `This repository enables git extension "${key}"; Superspace refuses to auto-create a worktree for safety.`);
  }
  if (section === 'remote' && key === 'promisor' && value !== 'false' && value !== '0') {
    throw new WorktreeError(400, 'This repository uses a partial-clone promisor remote; Superspace refuses to auto-create a worktree for safety.');
  }
  if ((key === 'smudge' || key === 'process' || key === 'clean') && !(section === 'filter' && subsection === 'lfs')) {
    throw new WorktreeError(400, 'This repository defines a custom git filter command; Superspace refuses to auto-create a worktree for safety.');
  }
  if (section === 'merge' && key === 'driver') {
    throw new WorktreeError(400, 'This repository defines a custom git merge driver; Superspace refuses mutating git operations for safety.');
  }
  if (section === 'diff' && (key === 'external' || key === 'textconv')) {
    throw new WorktreeError(400, 'This repository defines an external git diff helper; Superspace refuses mutating git operations for safety.');
  }
}

/** Reads and audits `<commonDir>/config` (and fails closed on unreadable config or `config.worktree`). */
export async function verifySafeRepoConfig(commonDir: string, gitDir: string): Promise<void> {
  for (const wtCfg of [join(commonDir, 'config.worktree'), join(gitDir, 'config.worktree')]) {
    const st = await lstat(wtCfg).catch(() => undefined);
    if (st) {
      throw new WorktreeError(400, 'This repository uses config.worktree; Superspace refuses to auto-create a worktree for safety.');
    }
  }
  const configBuf = await readSafe(join(commonDir, 'config'), 1024 * 1024);
  if (configBuf === undefined) {
    throw new WorktreeError(400, 'Could not safely read this repository’s git config (missing, symlinked, or too large).');
  }
  auditRepoConfig(configBuf.toString('utf8'));
}

/** Ensures `dir` exists as a real (non-symlink) directory strictly inside `parentReal`. */
async function ensureContainedDir(parentReal: string, dir: string): Promise<string> {
  const st = await lstat(dir).catch(() => undefined);
  if (st) {
    if (st.isSymbolicLink() || !st.isDirectory()) {
      throw new WorktreeError(400, `Refusing to use non-directory or symlink path for worktrees: ${dir}`);
    }
  } else {
    await mkdir(dir, { recursive: true });
  }
  const real = await realpath(dir);
  if (real !== parentReal && !real.startsWith(parentReal + '/')) {
    throw new WorktreeError(400, 'Worktree directory escaped repository root');
  }
  return real;
}

/**
 * Idempotently appends `.superspace/worktrees/` to `<commonDir>/info/exclude` on macOS using
 * kernel-enforced O_NOFOLLOW_ANY on an open file handle verified against realpath + dev/ino.
 * Skipped on non-Darwin platforms where Node cannot enforce link-free parent traversal on open().
 */
async function ensureExcluded(commonReal: string): Promise<void> {
  if (process.platform !== 'darwin') return;
  const infoDir = join(commonReal, 'info');
  const infoSt = await lstat(infoDir).catch(() => undefined);
  if (infoSt) {
    if (infoSt.isSymbolicLink() || !infoSt.isDirectory()) return;
  } else {
    await mkdir(infoDir, { recursive: true });
  }
  const infoReal = await realpath(infoDir).catch(() => undefined);
  if (!infoReal || infoReal !== join(commonReal, 'info')) return;

  const excludePath = join(infoReal, 'exclude');
  let fh;
  try {
    fh = await open(excludePath, constants.O_RDWR | constants.O_CREAT | constants.O_APPEND | constants.O_NONBLOCK | O_NOFOLLOW_ANY, 0o644);
    const opened = await fh.stat();
    const resolved = await realpath(excludePath).catch(() => '');
    const here = resolved.startsWith(infoReal + '/') ? await lstat(resolved).catch(() => undefined) : undefined;
    if (!opened.isFile() || opened.size > 1024 * 1024 || !here || here.dev !== opened.dev || here.ino !== opened.ino) {
      return;
    }
    const buf = Buffer.alloc(opened.size);
    const { bytesRead } = opened.size > 0 ? await fh.read(buf, 0, opened.size, 0) : { bytesRead: 0 };
    const existing = buf.subarray(0, bytesRead).toString('utf8');
    const entry = `${SUPERSPACE_WORKTREES_REL}/`;
    if (existing.split('\n').some((l) => l.trim() === entry)) return;
    const prefix = existing.length > 0 && !existing.endsWith('\n') ? '\n' : '';
    await fh.write(Buffer.from(`${prefix}${entry}\n`, 'utf8'));
  } catch {
    // Symlinked/unwritable exclude file: skip rather than following a link.
  } finally {
    await fh?.close();
  }
}

/**
 * Creates a fresh git worktree under `<mainRoot>/.superspace/worktrees/<shortId>` checked out
 * on branch `superspace/<shortId>` at the current HEAD commit.
 */
export async function createWorktree(cwd: string, sessionId: string): Promise<CreatedWorktree> {
  const realCwd = await realpath(cwd).catch(() => cwd);
  const repo = await findRepo(realCwd);
  if (!repo) throw new WorktreeError(400, 'That folder is not in a git repository, so it can’t have a worktree');
  if (await usesReftable(repo)) throw new WorktreeError(400, 'This repository uses git reftables, which Superspace worktrees don’t support yet');

  // Verify commonDir ownership (matching findRepo's gitDir ownership check).
  const commonReal = await realpath(repo.commonDir).catch(() => undefined);
  const commonSt = commonReal ? await lstat(commonReal).catch(() => undefined) : undefined;
  if (!commonReal || !commonSt?.isDirectory() || (process.getuid && commonSt.uid !== process.getuid())) {
    throw new WorktreeError(400, 'This repository’s git directory is not owned by your user');
  }

  // Resolve the main repository checkout root so creating a worktree from inside an existing
  // linked worktree never nests worktree-inside-worktree.
  let mainRoot: string;
  if (repo.gitDir !== repo.commonDir) {
    if (basename(commonReal) !== '.git') {
      throw new WorktreeError(400, 'Cannot determine the main repository root from this bare or custom worktree');
    }
    mainRoot = await realpath(dirname(commonReal));
  } else {
    mainRoot = await realpath(repo.root);
  }

  const head = await readHead(repo);
  if (!head.commit) {
    throw new WorktreeError(400, 'This git repository has no commits yet, so a worktree can’t be created');
  }

  await verifySafeRepoConfig(commonReal, repo.gitDir);
  const spDir = await ensureContainedDir(mainRoot, join(mainRoot, '.superspace'));
  const wtBase = await ensureContainedDir(spDir, join(spDir, 'worktrees'));
  await ensureExcluded(commonReal);

  const shortId = sessionId.replace(/[^a-zA-Z0-9]/g, '').slice(0, 12) || String(Date.now());
  const worktreeRoot = join(wtBase, shortId);
  const branch = `superspace/${shortId}`;

  if (existsSync(worktreeRoot)) {
    throw new WorktreeError(409, `Worktree path already exists: ${worktreeRoot}`);
  }

  try {
    await runGit(mainRoot, [...SAFE_GIT_ARGS, 'worktree', 'add', '-b', branch, worktreeRoot, head.commit], [mainRoot, commonReal]);
  } catch (err) {
    if (err instanceof WorktreeError) throw err;
    throw new WorktreeError(500, `Could not create git worktree: ${err instanceof Error ? err.message : String(err)}`);
  }

  const resolvedWt = await realpath(worktreeRoot);
  await writeSuperspaceManagedMarker(resolvedWt, commonReal, branch);
  // Preserve subdirectory inside the repo when starting from a nested folder.
  const relSub = relative(repo.root, realCwd);
  let effectiveCwd = resolvedWt;
  if (relSub && !relSub.startsWith('..') && !relSub.startsWith('/')) {
    const candidate = join(resolvedWt, relSub);
    const candReal = await realpath(candidate).catch(() => undefined);
    if (candReal && (candReal === resolvedWt || candReal.startsWith(resolvedWt + '/'))) {
      const st = await lstat(candReal).catch(() => undefined);
      if (st?.isDirectory()) effectiveCwd = candReal;
    }
  }

  const clonedNodeModules = await cloneNodeModules(mainRoot, resolvedWt).catch(() => false);
  const includedFiles = await copyWorktreeInclude(mainRoot, resolvedWt).catch(() => 0);

  return {
    mainRoot,
    worktreeRoot: resolvedWt,
    cwd: effectiveCwd,
    branch,
    ...(head.branch ? { baseBranch: head.branch } : {}),
    baseOid: head.commit,
    includedFiles,
    clonedNodeModules,
  };
}

/**
 * Verifies every intermediate directory along `relPath` under `rootReal` is a real directory
 * (no symlinks) and returns the canonical source file path + size only if the final entry is
 * a regular non-symlink file strictly inside `rootReal`.
 */
/**
 * Copies untracked/ignored files matching `.worktreeinclude` from `mainRoot` into `worktreeRoot`
 * using `O_NOFOLLOW_ANY` handle-bound file descriptors (zero source/destination symlink TOCTOU).
 *
 * Security invariants:
 * - `.worktreeinclude` must be a regular non-symlink file <= 64 KiB.
 * - Lists candidates via Seatbelt-confined `git ls-files --others --ignored --exclude-from=.worktreeinclude -z`.
 * - Rejects any path failing `insideTree`, under `.superspace/` or `.git/`, any symlink component,
 *   or any file escaping `mainRoot` / `worktreeRoot`.
 * - Caps at 200 files and 50 MiB cumulative bytes.
 */
export async function copyWorktreeInclude(mainRoot: string, worktreeRoot: string): Promise<number> {
  const mainReal = await realpath(mainRoot).catch(() => undefined);
  const wtReal = await realpath(worktreeRoot).catch(() => undefined);
  if (!mainReal || !wtReal) return 0;

  const includeBuf = await readSafe(join(mainReal, '.worktreeinclude'), MAX_WORKTREEINCLUDE_CONFIG_BYTES);
  if (!includeBuf || includeBuf.toString('utf8').trim().length === 0) return 0;

  let rawList: string;
  try {
    rawList = await runSafeGit(mainReal, ['ls-files', '--others', '--ignored', '--exclude-from=.worktreeinclude', '-z']);
  } catch {
    return 0;
  }

  const seen = new Set<string>();
  let copied = 0;
  let totalBytes = 0;

  for (const relPath of rawList.split('\0')) {
    if (!relPath || seen.has(relPath)) continue;
    seen.add(relPath);
    if (!insideTree(relPath)) continue;
    const top = relPath.split('/')[0];
    if (top === '.superspace' || top.toLowerCase() === '.git') continue;
    if (copied >= MAX_INCLUDE_FILES || totalBytes >= MAX_INCLUDE_BYTES) break;

    const remainingBytes = MAX_INCLUDE_BYTES - totalBytes;
    const res = await copyFileHandleBound(mainReal, relPath, wtReal, relPath, remainingBytes);
    if (res.copied) {
      copied++;
      totalBytes += res.bytes;
    }
  }

  return copied;
}

/**
 * Best-effort macOS APFS CoW clone of `<mainRoot>/node_modules` into `<worktreeRoot>/node_modules`
 * via Seatbelt-confined `/bin/cp -cR` (kernel file-write restricted strictly to `worktreeRoot`,
 * never `-L`, never following a symlinked `node_modules`).
 */
export async function cloneNodeModules(mainRoot: string, worktreeRoot: string): Promise<boolean> {
  if (process.platform !== 'darwin' || !existsSync(CP_BIN)) return false;

  const mainReal = await realpath(mainRoot).catch(() => undefined);
  const wtReal = await realpath(worktreeRoot).catch(() => undefined);
  if (!mainReal || !wtReal) return false;

  const src = join(mainReal, 'node_modules');
  const srcSt = await lstat(src).catch(() => undefined);
  if (!srcSt || srcSt.isSymbolicLink() || !srcSt.isDirectory()) return false;

  const srcReal = await realpath(src).catch(() => undefined);
  if (!srcReal || srcReal !== src || !srcReal.startsWith(mainReal + '/')) return false;

  const dst = join(wtReal, 'node_modules');
  if (await lstat(dst).then(() => true, () => false)) return false;

  return confinedCowCloneDir(mainReal, 'node_modules', wtReal, 'node_modules', CLONE_NODE_MODULES_TIMEOUT_MS);
}

interface OwnedMainRepo {
  mainRoot: string;
  commonReal: string;
  gitDir: string;
}

/** Resolves any checkout or linked worktree path back to its owned main repo root. */
async function resolveOwnedMainRepo(inputPath: string): Promise<OwnedMainRepo | undefined> {
  const realInput = await realpath(inputPath).catch(() => undefined);
  if (!realInput) return undefined;
  const repo = await findRepo(realInput);
  if (!repo || (await usesReftable(repo))) return undefined;

  const commonReal = await realpath(repo.commonDir).catch(() => undefined);
  const commonSt = commonReal ? await lstat(commonReal).catch(() => undefined) : undefined;
  if (!commonReal || !commonSt?.isDirectory() || (process.getuid && commonSt.uid !== process.getuid())) {
    return undefined;
  }

  let mainRoot: string | undefined;
  if (repo.gitDir !== repo.commonDir) {
    if (basename(commonReal) !== '.git') return undefined;
    mainRoot = await realpath(dirname(commonReal)).catch(() => undefined);
  } else {
    mainRoot = await realpath(repo.root).catch(() => undefined);
  }
  if (!mainRoot) return undefined;
  return { mainRoot, commonReal, gitDir: join(mainRoot, '.git') };
}

interface PorcelainWorktree {
  rawPath: string;
  branch?: string;
  prunable?: boolean;
}

function parseWorktreeListPorcelain(raw: string): PorcelainWorktree[] {
  const entries: PorcelainWorktree[] = [];
  let cur: PorcelainWorktree | undefined;
  for (const tok of raw.split('\0')) {
    if (tok === '') {
      if (cur) {
        entries.push(cur);
        cur = undefined;
      }
      continue;
    }
    if (tok.startsWith('worktree ')) {
      if (cur) entries.push(cur);
      cur = { rawPath: tok.slice('worktree '.length) };
    } else if (cur && tok.startsWith('branch refs/heads/')) {
      cur.branch = tok.slice('branch refs/heads/'.length);
    } else if (cur && (tok === 'prunable' || tok.startsWith('prunable '))) {
      cur.prunable = true;
    }
  }
  if (cur) entries.push(cur);
  return entries;
}

/**
 * Accepts strictly `<mainRoot>/.superspace/worktrees/<safeName>` (never main checkout,
 * `.claude/worktrees`, or external worktrees). Resolves symlinked parent prefixes (e.g. `/var`
 * -> `/private/var`) so even stale deleted worktrees match their canonical repo root.
 */
async function matchSuperspaceWorktreePath(
  rawPath: string,
  mainRoot: string,
): Promise<{ canonicalPath: string; name: string } | undefined> {
  const cleaned = rawPath.length > 1 && rawPath.endsWith('/') ? rawPath.slice(0, -1) : rawPath;
  const name = basename(cleaned);
  if (!SAFE_WORKTREE_NAME.test(name) || name === '.' || name === '..') return undefined;
  const wtDir = dirname(cleaned);
  if (basename(wtDir) !== 'worktrees') return undefined;
  const spDir = dirname(wtDir);
  if (basename(spDir) !== '.superspace') return undefined;
  const parentRepo = dirname(spDir);
  const parentReal = await realpath(parentRepo).catch(() => undefined);
  if (parentReal !== mainRoot) return undefined;
  return { canonicalPath: join(mainRoot, SUPERSPACE_WORKTREES_REL, name), name };
}

async function normalizeWorktreeCwd(cwd: string): Promise<string> {
  const trimmed = cwd.length > 1 && cwd.endsWith('/') ? cwd.slice(0, -1) : cwd;
  const direct = await realpath(trimmed).catch(() => undefined);
  if (direct) return direct;
  const marker = `/${SUPERSPACE_WORKTREES_REL}/`;
  const idx = trimmed.indexOf(marker);
  if (idx > 0) {
    const repoPrefix = trimmed.slice(0, idx);
    const rest = trimmed.slice(idx);
    const repoReal = await realpath(repoPrefix).catch(() => undefined);
    if (repoReal) return repoReal + rest;
  }
  return trimmed;
}

/**
 * Verifies an existing directory is genuinely a linked git worktree belonging to `expectedCommonReal`
 * (`.git` MUST be a regular non-symlink file, NEVER a standalone `.git/` directory, and `findRepo`
 * MUST resolve its root to `wtReal` itself and its `commonDir` to `expectedCommonReal`).
 */
async function verifyLinkedWorktreeIdentity(
  wtReal: string,
  expectedCommonReal: string,
): Promise<{ gitDirReal: string } | undefined> {
  const dotGit = join(wtReal, '.git');
  const st = await lstat(dotGit).catch(() => undefined);
  if (!st || st.isSymbolicLink() || !st.isFile()) return undefined;
  const wtRepo = await findRepo(wtReal);
  if (!wtRepo || (await usesReftable(wtRepo))) return undefined;
  const repoRootReal = await realpath(wtRepo.root).catch(() => undefined);
  const repoCommonReal = await realpath(wtRepo.commonDir).catch(() => undefined);
  const gitDirReal = await realpath(wtRepo.gitDir).catch(() => undefined);
  const adminBase = join(expectedCommonReal, 'worktrees');
  if (
    repoRootReal !== wtReal ||
    repoCommonReal !== expectedCommonReal ||
    !gitDirReal ||
    gitDirReal === expectedCommonReal ||
    !gitDirReal.startsWith(adminBase + '/')
  ) {
    return undefined;
  }
  // Verify reciprocal linkage: `<gitDirReal>/gitdir` MUST point right back to `<wtReal>/.git`
  // so pointing worktree A's `.git` at worktree B's admin dir can never target B for deletion.
  const backBuf = await readSafe(join(gitDirReal, 'gitdir'), 4096);
  if (!backBuf) return undefined;
  const backPath = backBuf.toString('utf8').trim();
  if (basename(backPath) !== '.git') return undefined;
  const backRootReal = await realpath(dirname(backPath)).catch(() => undefined);
  if (!backRootReal || backRootReal !== wtReal) return undefined;
  return { gitDirReal };
}

/**
 * Writes a tiny provenance marker inside `<gitDirReal>/superspace-managed` (git admin dir, never
 * inside the working tree so `git status` stays completely clean) to distinguish genuine
 * Superspace-created worktrees from manually added external checkouts placed under `.superspace/worktrees/`.
 */
async function writeSuperspaceManagedMarker(wtReal: string, commonReal: string, branch: string): Promise<void> {
  const verified = await verifyLinkedWorktreeIdentity(wtReal, commonReal).catch(() => undefined);
  if (!verified?.gitDirReal) return;
  const markerPath = join(verified.gitDirReal, SUPERSPACE_MANAGED_MARKER);
  const flags =
    constants.O_WRONLY |
    constants.O_CREAT |
    constants.O_TRUNC |
    constants.O_NONBLOCK |
    (process.platform === 'darwin' ? O_NOFOLLOW_ANY : constants.O_NOFOLLOW);
  let fh;
  try {
    fh = await open(markerPath, flags, 0o644);
    await fh.writeFile(JSON.stringify({ managedBy: 'superspace', branch, createdAt: Date.now() }) + '\n', 'utf8');
  } catch {
    // Non-fatal: `superspace/*` branch still identifies newly created worktrees.
  } finally {
    await fh?.close().catch(() => {});
  }
}

/**
 * Returns true ONLY when a worktree under `.superspace/worktrees/` carries Superspace provenance:
 * either the admin-dir `superspace-managed` marker file written by `createWorktree`, or (for
 * backward compatibility with pre-marker worktrees) an explicit existing Superspace session/DB
 * record in `knownManagedPaths`. NEVER trusts a branch name alone (a manual checkout on a
 * `superspace/*` branch stays `external` and non-removable!).
 */
async function hasSuperspaceProvenance(
  adminDir: string | undefined,
  canonicalPath: string,
  knownManagedPaths?: Set<string>,
): Promise<boolean> {
  if (adminDir) {
    const markerPath = join(adminDir, SUPERSPACE_MANAGED_MARKER);
    const st = await lstat(markerPath).catch(() => undefined);
    if (st && !st.isSymbolicLink() && st.isFile()) return true;
  }
  return Boolean(knownManagedPaths?.has(canonicalPath));
}

const MAX_NESTED_GIT_SCAN_ENTRIES = 10_000;
const MAX_NESTED_GIT_SCAN_MS = 500;

/**
 * Bounded streaming walk checking whether any nested git repository or foreign-repo linked
 * worktree (`.git` file or directory) exists inside `wtRoot`, skipping the worktree's own root
 * `.git`, symlinks, and known tracked submodule gitlink paths (handled separately).
 * - Fails closed on any non-ENOENT directory/stat error (e.g. `EACCES`).
 * - Inspects `node_modules` package slots (`node_modules/<pkg>/.git` and `node_modules/@scope/<pkg>/.git`)
 *   without descending into full package trees so nested repos in `node_modules` are caught fast.
 */
async function detectNestedGitCheckout(
  wtRoot: string,
  allowedSubmoduleRelPaths: Set<string>,
): Promise<{ foundPath?: string; unreadablePath?: string; scanTruncated: boolean }> {
  const deadline = Date.now() + MAX_NESTED_GIT_SCAN_MS;
  const queue: Array<{ abs: string; rel: string; nmDepth?: 0 | 1 }> = [{ abs: wtRoot, rel: '' }];
  let seenEntries = 0;

  const checkDirectDotGit = async (
    dirAbs: string,
    dirRel: string,
  ): Promise<{ found?: boolean; unreadable?: boolean }> => {
    try {
      await lstat(join(dirAbs, '.git'));
      return { found: true };
    } catch (err) {
      const code = (err as NodeJS.ErrnoException)?.code;
      if (code === 'ENOENT' || code === 'ENOTDIR') return {};
      return { unreadable: true };
    }
  };

  while (queue.length > 0) {
    if (seenEntries >= MAX_NESTED_GIT_SCAN_ENTRIES || Date.now() >= deadline) {
      return { scanTruncated: true };
    }
    const { abs, rel, nmDepth } = queue.shift()!;
    let dh;
    try {
      dh = await opendir(abs);
    } catch (err) {
      const code = (err as NodeJS.ErrnoException)?.code;
      if (code === 'ENOENT') continue;
      return { unreadablePath: rel || '.', scanTruncated: true };
    }
    try {
      for await (const d of dh) {
        if (seenEntries >= MAX_NESTED_GIT_SCAN_ENTRIES || Date.now() >= deadline) {
          return { scanTruncated: true };
        }
        seenEntries++;
        if (d.name === '.git') {
          if (rel !== '' && !allowedSubmoduleRelPaths.has(rel)) {
            return { foundPath: rel, scanTruncated: false };
          }
          continue;
        }
        if (d.isSymbolicLink()) continue;
        if (!d.isDirectory()) continue;

        const childRel = rel ? `${rel}/${d.name}` : d.name;
        const childAbs = join(abs, d.name);

        if (nmDepth === 0) {
          if (d.name.startsWith('@')) {
            queue.push({ abs: childAbs, rel: childRel, nmDepth: 1 });
          } else {
            const probe = await checkDirectDotGit(childAbs, childRel);
            if (probe.found) return { foundPath: childRel, scanTruncated: false };
            if (probe.unreadable) return { unreadablePath: childRel, scanTruncated: true };
          }
          continue;
        }
        if (nmDepth === 1) {
          const probe = await checkDirectDotGit(childAbs, childRel);
          if (probe.found) return { foundPath: childRel, scanTruncated: false };
          if (probe.unreadable) return { unreadablePath: childRel, scanTruncated: true };
          continue;
        }

        if (d.name === 'node_modules') {
          queue.push({ abs: childAbs, rel: childRel, nmDepth: 0 });
          continue;
        }
        if (allowedSubmoduleRelPaths.has(childRel)) continue;
        queue.push({ abs: childAbs, rel: childRel });
      }
    } catch (err) {
      const code = (err as NodeJS.ErrnoException)?.code;
      if (code !== 'ENOENT') {
        return { unreadablePath: rel || '.', scanTruncated: true };
      }
    } finally {
      await dh.close().catch(() => {});
    }
  }

  return { scanTruncated: false };
}

function isSuperspaceWorktreesDirEntry(relPath: string): boolean {
  const trimmed = relPath.replace(/\/+$/, '');
  return trimmed === SUPERSPACE_WORKTREES_REL || trimmed.startsWith(`${SUPERSPACE_WORKTREES_REL}/`);
}

/**
 * Finds the single worktree admin directory under `<commonReal>/worktrees/<name>` whose `gitdir`
 * file points to `<canonicalTarget>/.git` (used when removing a missing/prunable worktree without
 * pruning unrelated worktrees).
 */
async function findSingleWorktreeAdminDir(commonReal: string, canonicalTarget: string): Promise<string | undefined> {
  const adminBase = join(commonReal, 'worktrees');
  const baseSt = await lstat(adminBase).catch(() => undefined);
  if (!baseSt || baseSt.isSymbolicLink() || !baseSt.isDirectory()) return undefined;
  const entries = await readdir(adminBase).catch(() => []);
  for (const name of entries) {
    if (!name || name.includes('/') || name === '.' || name === '..') continue;
    const entryDir = join(adminBase, name);
    const st = await lstat(entryDir).catch(() => undefined);
    if (!st || st.isSymbolicLink() || !st.isDirectory()) continue;
    const gitdirBuf = await readSafe(join(entryDir, 'gitdir'), 4096);
    if (!gitdirBuf) continue;
    const targetDotGit = gitdirBuf.toString('utf8').trim();
    const targetDir = dirname(targetDotGit);
    const normDir = await normalizeWorktreeCwd(targetDir);
    if (targetDir === canonicalTarget || normDir === canonicalTarget) {
      const entryReal = await realpath(entryDir).catch(() => undefined);
      if (entryReal && entryReal.startsWith(adminBase + '/')) return entryReal;
    }
  }
  return undefined;
}

interface InspectedWorktreeGit {
  dirty: boolean;
  dirtyCount: number;
  dirtyTrackedCount: number;
  untrackedCount: number;
  hasIgnoredFiles: boolean;
  ignoredCount: number;
  unmergedCommits: number;
  branch?: string;
  failed?: boolean;
  hasPopulatedSubmodule?: boolean;
  submoduleRelPaths?: Set<string>;
}

const MAX_SIZE_SCAN_ENTRIES = 4_000;
const MAX_SIZE_SCAN_MS = 200;
const SIZE_CACHE_TTL_MS = 15_000;
const sizeEstimateCache = new Map<string, { sizeBytes: number; mtimeMs: number; at: number }>();

/**
 * Fast, bounded, symlink-safe streaming directory size estimate for worktree inventory display.
 * Uses `opendir` streaming iteration and enforces BOTH entry count and wall-clock deadline on
 * every entry so huge directories (e.g. `node_modules`) never stall `/api/worktrees`.
 * Clearly approximate on APFS where CoW clones share physical blocks.
 */
async function estimateWorktreeSizeBytes(wtPath: string, mtimeMs: number): Promise<number | undefined> {
  const now = Date.now();
  const cached = sizeEstimateCache.get(wtPath);
  if (cached && cached.mtimeMs === mtimeMs && now - cached.at < SIZE_CACHE_TTL_MS) {
    return cached.sizeBytes;
  }

  const deadline = now + MAX_SIZE_SCAN_MS;
  const queue: string[] = [wtPath];
  let totalBytes = 0;
  let seenEntries = 0;

  while (queue.length > 0 && seenEntries < MAX_SIZE_SCAN_ENTRIES && Date.now() < deadline) {
    const dir = queue.shift()!;
    const dh = await opendir(dir).catch(() => undefined);
    if (!dh) continue;
    try {
      for await (const d of dh) {
        if (seenEntries >= MAX_SIZE_SCAN_ENTRIES || Date.now() >= deadline) break;
        if (d.name === '.git') continue;
        seenEntries++;
        if (d.isSymbolicLink()) continue;
        const full = join(dir, d.name);
        if (d.isDirectory()) {
          queue.push(full);
        } else if (d.isFile()) {
          const st = await lstat(full).catch(() => undefined);
          if (st && !st.isSymbolicLink() && st.isFile()) {
            totalBytes += st.size;
          }
        }
      }
    } catch {
      // Skip unreadable directory entries without failing inventory.
    } finally {
      await dh.close().catch(() => {});
    }
  }

  if (sizeEstimateCache.size >= 256) {
    const oldest = sizeEstimateCache.keys().next().value;
    if (oldest) sizeEstimateCache.delete(oldest);
  }
  sizeEstimateCache.set(wtPath, { sizeBytes: totalBytes, mtimeMs, at: Date.now() });
  return totalBytes;
}

/**
 * Lightweight, read-only check for gitignored files (e.g. `.env`, local caches) inside a worktree.
 * Uses `--untracked-files=normal --ignored=matching` (never `--untracked-files=no`, which Git
 * rejects when combined with `--ignored=matching`) and counts only `!! ` entries.
 * Fails closed by setting `ignoredInspectionFailed: true` on error instead of silently reporting 0.
 */
export async function inspectWorktreeIgnoredFiles(
  wtPath: string,
): Promise<{ hasIgnoredFiles: boolean; ignoredCount: number; ignoredInspectionFailed: boolean }> {
  const wtRepo = await findRepo(wtPath).catch(() => undefined);
  if (!wtRepo || (await usesReftable(wtRepo))) {
    return { hasIgnoredFiles: false, ignoredCount: 0, ignoredInspectionFailed: true };
  }
  try {
    return await isolated(wtRepo, async (git) => {
      const out = await git([
        'status',
        '--porcelain=v1',
        '-z',
        '--untracked-files=normal',
        '--ignored=matching',
        '--ignore-submodules=all',
      ]);
      const tokens = out.split('\0');
      let ignoredCount = 0;
      for (let i = 0; i < tokens.length; i++) {
        const tok = tokens[i];
        if (!tok) continue;
        const xy = tok.slice(0, 2);
        const p = tok.slice(3);
        if (xy === '!!') {
          if (!isSuperspaceWorktreesDirEntry(p)) ignoredCount++;
          continue;
        }
        if (xy.includes('R') || xy.includes('C')) i++;
      }
      return { hasIgnoredFiles: ignoredCount > 0, ignoredCount, ignoredInspectionFailed: false };
    });
  } catch {
    return { hasIgnoredFiles: false, ignoredCount: 0, ignoredInspectionFailed: true };
  }
}

async function inspectWorktreeGit(
  wtPath: string,
  expectedCommonReal: string,
  mainHeadOid?: string,
): Promise<InspectedWorktreeGit> {
  if (!(await verifyLinkedWorktreeIdentity(wtPath, expectedCommonReal))) {
    return {
      dirty: false,
      dirtyCount: 0,
      dirtyTrackedCount: 0,
      untrackedCount: 0,
      hasIgnoredFiles: false,
      ignoredCount: 0,
      unmergedCommits: 0,
      failed: true,
    };
  }
  const wtRepo = await findRepo(wtPath);
  if (!wtRepo || (await usesReftable(wtRepo))) {
    return {
      dirty: false,
      dirtyCount: 0,
      dirtyTrackedCount: 0,
      untrackedCount: 0,
      hasIgnoredFiles: false,
      ignoredCount: 0,
      unmergedCommits: 0,
      failed: true,
    };
  }
  try {
    return await isolated(wtRepo, async (git, head) => {
      const [out, stageRaw, stagedVsHeadRaw, unmergedRaw] = await Promise.all([
        git(['status', '--porcelain=v1', '-z', '--untracked-files=normal', '--ignored=matching', '--ignore-submodules=all']),
        git(['ls-files', '--stage', '-z']),
        // Compare staged index against HEAD without `--ignore-submodules=all` (pure index-vs-HEAD,
        // never reads submodule configs) so staged gitlink updates mark the worktree dirty.
        head.commit ? git(['diff', '--cached', '--name-only', '-z', 'HEAD']) : Promise.resolve(''),
        mainHeadOid && head.commit && head.commit !== mainHeadOid
          ? git(['rev-list', '--count', `${mainHeadOid}..${head.commit}`]).catch(() => null)
          : Promise.resolve('0'),
      ]);
      const tokens = out.split('\0');
      const countedPaths = new Set<string>();
      let dirtyCount = 0;
      let dirtyTrackedCount = 0;
      let untrackedCount = 0;
      let ignoredCount = 0;
      for (let i = 0; i < tokens.length; i++) {
        const tok = tokens[i];
        if (!tok) continue;
        const xy = tok.slice(0, 2);
        const p = tok.slice(3);
        if (xy === '!!') {
          if (!isSuperspaceWorktreesDirEntry(p)) {
            ignoredCount++;
          }
          continue;
        }
        dirtyCount++;
        if (xy === '??') {
          untrackedCount++;
        } else {
          dirtyTrackedCount++;
        }
        if (p) countedPaths.add(p);
        if (xy.includes('R') || xy.includes('C')) i++;
      }
      for (const p of stagedVsHeadRaw.split('\0')) {
        if (!p || countedPaths.has(p)) continue;
        countedPaths.add(p);
        dirtyCount++;
        dirtyTrackedCount++;
      }
      // Inspect gitlink (160000) submodule directories without ever executing untrusted submodule
      // git config: if a submodule directory is populated on disk, treat the worktree as dirty so
      // non-force removal never silently discards uncommitted submodule files.
      let hasPopulatedSubmodule = false;
      const submoduleRelPaths = new Set<string>();
      for (const entry of stageRaw.split('\0')) {
        if (!entry.startsWith('160000 ')) continue;
        const tab = entry.indexOf('\t');
        if (tab < 0) continue;
        const relSub = entry.slice(tab + 1);
        if (!insideTree(relSub)) continue;
        submoduleRelPaths.add(relSub);
        const subFull = join(wtPath, relSub);
        const subSt = await lstat(subFull).catch(() => undefined);
        if (subSt && !subSt.isSymbolicLink() && subSt.isDirectory()) {
          const children = await readdir(subFull).catch(() => []);
          if (children.length > 0) {
            hasPopulatedSubmodule = true;
            dirtyCount++;
            dirtyTrackedCount++;
          }
        }
      }
      const revListFailed = unmergedRaw === null;
      const parsedUnmerged = revListFailed ? NaN : Number.parseInt(unmergedRaw.trim(), 10);
      const unmergedCommits = Number.isFinite(parsedUnmerged) && parsedUnmerged > 0 ? parsedUnmerged : 0;
      return {
        dirty: dirtyCount > 0,
        dirtyCount,
        dirtyTrackedCount,
        untrackedCount,
        hasIgnoredFiles: ignoredCount > 0,
        ignoredCount,
        unmergedCommits,
        branch: head.branch,
        ...(revListFailed ? { failed: true } : {}),
        hasPopulatedSubmodule,
        submoduleRelPaths,
      };
    });
  } catch {
    return {
      dirty: false,
      dirtyCount: 0,
      dirtyTrackedCount: 0,
      untrackedCount: 0,
      hasIgnoredFiles: false,
      ignoredCount: 0,
      unmergedCommits: 0,
      failed: true,
    };
  }
}

function buildWorktreeKeptReasons(input: {
  managedBy: WorktreeManagedBy;
  active: boolean;
  openWorkItem: boolean;
  dirtyCount: number;
  dirtyTrackedCount: number;
  untrackedCount: number;
  hasIgnoredFiles: boolean;
  ignoredCount: number;
  unmergedCommits: number;
  inspectionFailed: boolean;
  exists: boolean;
}): { keptBecause: WorktreeKeptReason[]; keptBecauseSummary: string } {
  const keptBecause: WorktreeKeptReason[] = [];
  const summaryParts: string[] = [];

  if (input.managedBy === 'external') {
    keptBecause.push('external_managed');
    summaryParts.push('Externally managed (read-only)');
  }
  if (input.inspectionFailed) {
    keptBecause.push('inspection_failed');
    summaryParts.push('Git inspection failed');
  }
  if (input.active) {
    keptBecause.push('active_session');
    summaryParts.push('Active session');
  }
  if (input.openWorkItem) {
    keptBecause.push('open_work_item');
    summaryParts.push('Open task');
  }
  if (input.dirtyTrackedCount > 0) keptBecause.push('dirty_tracked');
  if (input.untrackedCount > 0) keptBecause.push('untracked_files');
  if (input.dirtyCount > 0) {
    summaryParts.push(`${input.dirtyCount} uncommitted ${input.dirtyCount === 1 ? 'change' : 'changes'}`);
  }
  if (input.unmergedCommits > 0) {
    keptBecause.push('unmerged_commits');
    summaryParts.push(`${input.unmergedCommits} unmerged ${input.unmergedCommits === 1 ? 'commit' : 'commits'}`);
  }
  if (input.hasIgnoredFiles) {
    keptBecause.push('ignored_files');
    summaryParts.push(
      input.ignoredCount > 0
        ? `${input.ignoredCount} ignored ${input.ignoredCount === 1 ? 'file' : 'files'} present`
        : 'Ignored files present',
    );
  }

  const keptBecauseSummary =
    summaryParts.length > 0
      ? summaryParts.join(' · ')
      : !input.exists
        ? 'Stale metadata · safe to clean up'
        : 'Safe to clean up';

  return { keptBecause, keptBecauseSummary };
}

/** Verifies `<mainRoot>/.superspace/worktrees` is a real non-symlink directory if present. */
async function verifiedWorktreeBase(mainRoot: string): Promise<{ spReal?: string; wtBaseReal?: string; invalid: boolean }> {
  const spPath = join(mainRoot, '.superspace');
  const spSt = await lstat(spPath).catch(() => undefined);
  if (!spSt) return { invalid: false };
  if (spSt.isSymbolicLink() || !spSt.isDirectory()) return { invalid: true };
  const spReal = await realpath(spPath).catch(() => undefined);
  if (!spReal || spReal !== spPath) return { invalid: true };

  const wtBase = join(spReal, 'worktrees');
  const wtBaseSt = await lstat(wtBase).catch(() => undefined);
  if (!wtBaseSt) return { spReal, invalid: false };
  if (wtBaseSt.isSymbolicLink() || !wtBaseSt.isDirectory()) return { spReal, invalid: true };
  const wtBaseReal = await realpath(wtBase).catch(() => undefined);
  if (!wtBaseReal || wtBaseReal !== wtBase) return { spReal, invalid: true };
  return { spReal, wtBaseReal, invalid: false };
}

/**
 * Collects all worktree paths referenced by open (non-archived, non-done, non-canceled) Work Ledger
 * items, combining BOTH explicit `work_links(kind='worktree')` rows AND worktree cwds resolved from
 * open items' `delegate_thread` / `work_links(kind='thread')` sessions (including multi-segment threads).
 */
export function collectOpenWorktreePaths(input: {
  db: Db;
  sessions: SessionSummary[];
  sessionCwdById?: (sessionId: string) => string | undefined;
  resolveWorktreeRoot?: (cwd: string) => string | undefined;
}): Set<string> {
  const out = new Set<string>();

  // 1. Explicit `worktree` links on open Work items.
  const directRows = input.db.sql
    .prepare(
      `SELECT DISTINCT l.target
       FROM work_links l
       INNER JOIN work_items w ON w.id = l.work_id
       WHERE l.kind = 'worktree'
         AND w.archived_at IS NULL
         AND w.status NOT IN ('done', 'canceled')`,
    )
    .all() as Array<{ target: string }>;
  for (const r of directRows) {
    if (r.target) out.add(r.target);
  }

  // 2. Open Work items' `delegate_thread` and `work_links(kind='thread')` references.
  const threadIds = new Set<string>();
  const delegateRows = input.db.sql
    .prepare(
      `SELECT DISTINCT delegate_thread
       FROM work_items
       WHERE delegate_thread IS NOT NULL AND trim(delegate_thread) != ''
         AND archived_at IS NULL
         AND status NOT IN ('done', 'canceled')`,
    )
    .all() as Array<{ delegate_thread: string }>;
  for (const r of delegateRows) {
    if (r.delegate_thread) threadIds.add(r.delegate_thread.trim());
  }

  const threadLinkRows = input.db.sql
    .prepare(
      `SELECT DISTINCT l.target
       FROM work_links l
       INNER JOIN work_items w ON w.id = l.work_id
       WHERE l.kind = 'thread'
         AND w.archived_at IS NULL
         AND w.status NOT IN ('done', 'canceled')`,
    )
    .all() as Array<{ target: string }>;
  for (const r of threadLinkRows) {
    if (r.target) threadIds.add(r.target.trim());
  }

  if (threadIds.size === 0) return out;

  // Expand thread IDs via `thread_segments` so switched/multi-segment threads resolve all session IDs.
  const sessionIds = new Set<string>(threadIds);
  const threadList = [...threadIds];
  const segRows = input.db.sql
    .prepare(
      `SELECT DISTINCT session_id
       FROM thread_segments
       WHERE thread_id IN (${threadList.map(() => '?').join(', ')})`,
    )
    .all(...threadList) as Array<{ session_id: string }>;
  for (const r of segRows) {
    if (r.session_id) sessionIds.add(r.session_id);
  }

  const sessionMap = new Map(input.sessions.map((s) => [s.id, s]));
  for (const sid of sessionIds) {
    const cwd = sessionMap.get(sid)?.cwd ?? input.sessionCwdById?.(sid);
    if (!cwd) continue;
    const resolved = input.resolveWorktreeRoot ? input.resolveWorktreeRoot(cwd) : cwd;
    if (resolved) out.add(resolved);
    else if (cwd.includes(`/${SUPERSPACE_WORKTREES_REL}/`) || cwd.includes('/.claude/worktrees/')) out.add(cwd);
  }

  return out;
}

export interface ListWorktreesOptions {
  /** Canonical or raw worktree paths currently referenced by open Work Ledger items. */
  openWorktreePaths?: Set<string>;
  /** Legacy Superspace-owned worktree paths from existing Superspace session/DB records (backward compat for pre-marker worktrees). */
  knownManagedPaths?: Set<string>;
}

/**
 * Lists linked git worktrees across deduplicated owned repositories:
 * - Superspace-managed worktrees (`<mainRoot>/.superspace/worktrees/<shortId>`) with full
 *   `keptBecause` reasons, ignored-file counts, approximate disk usage, and linked session status.
 * - Externally managed linked worktrees (e.g. `.claude/worktrees/*`) as strictly read-only
 *   inventory entries (`managedBy: 'external'`, `keptBecause: ['external_managed', ...]`), never
 *   removable through Superspace.
 * Never exposes the main checkout itself.
 */
export async function listWorktrees(
  repoRoots: string[],
  sessions: SessionSummary[],
  opts?: ListWorktreesOptions,
): Promise<WorktreeInfo[]> {
  // Collapse duplicate paths and nested `.claude/worktrees/<name>` folders down to their base
  // repo root before resolving so hundreds of Claude Desktop worktrees don't trigger redundant FS walks.
  const dedupedRoots = new Set<string>();
  for (const raw of repoRoots) {
    if (!raw) continue;
    const claudeWtIdx = raw.indexOf('/.claude/worktrees/');
    dedupedRoots.add(claudeWtIdx > 0 ? raw.slice(0, claudeWtIdx) : raw);
  }
  const uniqueRepos = new Map<string, OwnedMainRepo>();
  const resolvedOwned = await Promise.all(
    [...dedupedRoots].map((root) => resolveOwnedMainRepo(root).catch(() => undefined)),
  );
  for (const owned of resolvedOwned) {
    if (owned && !uniqueRepos.has(owned.mainRoot)) {
      uniqueRepos.set(owned.mainRoot, owned);
    }
  }

  const normalizedSessions = await Promise.all(
    sessions.map(async (session) => ({
      session,
      rawCwd: session.cwd.length > 1 && session.cwd.endsWith('/') ? session.cwd.slice(0, -1) : session.cwd,
      realCwd: await normalizeWorktreeCwd(session.cwd),
    })),
  );

  const normalizedOpenWorkPaths = new Set<string>();
  if (opts?.openWorktreePaths) {
    for (const raw of opts.openWorktreePaths) {
      if (!raw) continue;
      const trimmed = raw.length > 1 && raw.endsWith('/') ? raw.slice(0, -1) : raw;
      normalizedOpenWorkPaths.add(trimmed);
      normalizedOpenWorkPaths.add(await normalizeWorktreeCwd(trimmed));
    }
  }

  const normalizedKnownManagedPaths = new Set<string>();
  if (opts?.knownManagedPaths) {
    for (const raw of opts.knownManagedPaths) {
      if (!raw) continue;
      const trimmed = raw.length > 1 && raw.endsWith('/') ? raw.slice(0, -1) : raw;
      normalizedKnownManagedPaths.add(trimmed);
      normalizedKnownManagedPaths.add(await normalizeWorktreeCwd(trimmed));
    }
  }

  const results: WorktreeInfo[] = [];

  for (const repo of uniqueRepos.values()) {
    const baseCheck = await verifiedWorktreeBase(repo.mainRoot);
    if (baseCheck.invalid) continue;

    // Fast path: if neither `<mainRoot>/.superspace/worktrees` nor `<commonReal>/worktrees` exists,
    // this repository cannot have any live or prunable linked worktrees (avoid open/spawn).
    const adminBaseSt = await lstat(join(repo.commonReal, 'worktrees')).catch(() => undefined);
    const hasAdminWorktrees = Boolean(adminBaseSt && !adminBaseSt.isSymbolicLink() && adminBaseSt.isDirectory());
    if (!baseCheck.wtBaseReal && !hasAdminWorktrees) continue;

    try {
      await verifySafeRepoConfig(repo.commonReal, repo.gitDir);
    } catch {
      continue;
    }

    const mainHead = await readHead({
      root: repo.mainRoot,
      gitDir: repo.gitDir,
      commonDir: repo.commonReal,
    }).catch(() => ({ commit: undefined as string | undefined }));

    const candidates = new Map<string, { name: string; branch?: string; managedBy: WorktreeManagedBy }>();

    // 1. Seatbelt-confined `git worktree list --porcelain -z`:
    //    classify `.superspace/worktrees/*` as `superspace`, and any other linked worktree (e.g.
    //    `.claude/worktrees/*`) as read-only `external`. Always skip the main checkout itself.
    const porcelainRaw = await runSafeGit(repo.mainRoot, ['worktree', 'list', '--porcelain', '-z']).catch(() => '');
    for (const entry of parseWorktreeListPorcelain(porcelainRaw)) {
      const cleanedEntry = entry.rawPath.length > 1 && entry.rawPath.endsWith('/') ? entry.rawPath.slice(0, -1) : entry.rawPath;
      const entryReal = await realpath(cleanedEntry).catch(() => undefined);
      if (cleanedEntry === repo.mainRoot || entryReal === repo.mainRoot) continue;

      if (cleanedEntry.includes(`/${SUPERSPACE_WORKTREES_REL}/`)) {
        const matched = await matchSuperspaceWorktreePath(cleanedEntry, repo.mainRoot);
        if (matched) {
          candidates.set(matched.canonicalPath, {
            name: matched.name,
            branch: entry.branch,
            managedBy: 'superspace',
          });
          continue;
        }
      }

      // External linked worktree (read-only inventory visibility).
      const canonicalExternal = entryReal ?? (await normalizeWorktreeCwd(cleanedEntry));
      if (!canonicalExternal || canonicalExternal === repo.mainRoot) continue;
      candidates.set(canonicalExternal, {
        name: basename(canonicalExternal),
        branch: entry.branch,
        managedBy: 'external',
      });
    }

    // 2. Direct disk scan of `<mainRoot>/.superspace/worktrees/` ONLY for verified linked worktrees
    //    belonging to this repository's `commonReal` (never standalone repos or unrelated folders).
    if (baseCheck.wtBaseReal) {
      const dirents = await readdir(baseCheck.wtBaseReal, { withFileTypes: true }).catch(() => []);
      for (const d of dirents) {
        if (!SAFE_WORKTREE_NAME.test(d.name) || d.name === '.' || d.name === '..') continue;
        if (d.isSymbolicLink() || !d.isDirectory()) continue;
        const wtPath = join(baseCheck.wtBaseReal, d.name);
        if (!candidates.has(wtPath) && (await verifyLinkedWorktreeIdentity(wtPath, repo.commonReal))) {
          candidates.set(wtPath, { name: d.name, managedBy: 'superspace' });
        }
      }
    }

    const repoName = basename(repo.mainRoot);
    const candidateList = [...candidates.entries()];

    const inspectOneCandidate = async (
      wtPath: string,
      info: { name: string; branch?: string; managedBy: WorktreeManagedBy },
    ): Promise<WorktreeInfo | undefined> => {
      const st = await lstat(wtPath).catch(() => undefined);
      if (st?.isSymbolicLink()) return undefined;
      const exists = Boolean(st?.isDirectory());

      let adminDir: string | undefined;
      if (exists) {
        const wtReal = await realpath(wtPath).catch(() => undefined);
        if (!wtReal || wtReal !== wtPath) return undefined;
        const verifiedLink = await verifyLinkedWorktreeIdentity(wtReal, repo.commonReal);
        if (!verifiedLink) return undefined;
        adminDir = verifiedLink.gitDirReal;
      } else {
        adminDir = await findSingleWorktreeAdminDir(repo.commonReal, wtPath);
      }

      let dirty = false;
      let dirtyCount = 0;
      let dirtyTrackedCount = 0;
      let untrackedCount = 0;
      let hasIgnoredFiles = false;
      let ignoredCount = 0;
      let unmergedCommits = 0;
      let inspectionFailed = false;
      let sizeBytes: number | undefined;
      let branch = info.branch;

      if (exists) {
        const [gitStatus, estimatedSize] = await Promise.all([
          inspectWorktreeGit(wtPath, repo.commonReal, mainHead.commit),
          estimateWorktreeSizeBytes(wtPath, Math.round(st!.mtimeMs)),
        ]);
        dirty = gitStatus.dirty;
        dirtyCount = gitStatus.dirtyCount;
        dirtyTrackedCount = gitStatus.dirtyTrackedCount;
        untrackedCount = gitStatus.untrackedCount;
        hasIgnoredFiles = gitStatus.hasIgnoredFiles;
        ignoredCount = gitStatus.ignoredCount;
        unmergedCommits = gitStatus.unmergedCommits;
        inspectionFailed = Boolean(gitStatus.failed);
        sizeBytes = estimatedSize;
        if (!branch && gitStatus.branch) branch = gitStatus.branch;
      } else if (branch && mainHead.commit) {
        const rawAhead = await runSafeGit(repo.mainRoot, [
          'rev-list',
          '--count',
          `${mainHead.commit}..refs/heads/${branch}`,
        ]).catch(() => null);
        if (rawAhead === null) {
          inspectionFailed = true;
        } else {
          const parsed = Number.parseInt(rawAhead.trim(), 10);
          if (Number.isFinite(parsed) && parsed > 0) unmergedCommits = parsed;
        }
      }

      // Require Superspace provenance (admin-dir `superspace-managed` marker OR explicit pre-marker
      // Superspace session/DB record) — never trust a manual checkout merely because of its branch name!
      const managedBy: WorktreeManagedBy =
        info.managedBy === 'superspace' &&
        (await hasSuperspaceProvenance(adminDir, wtPath, normalizedKnownManagedPaths))
          ? 'superspace'
          : 'external';

      // Match linked session by canonical cwd prefix (prefer active sessions, then latest activity).
      let matchedSession: SessionSummary | undefined;
      for (const s of normalizedSessions) {
        const matches =
          s.realCwd === wtPath ||
          s.realCwd.startsWith(wtPath + '/') ||
          s.rawCwd === wtPath ||
          s.rawCwd.startsWith(wtPath + '/');
        if (!matches) continue;
        if (!matchedSession) {
          matchedSession = s.session;
          continue;
        }
        const sActive = s.session.status !== 'not-running';
        const curActive = matchedSession.status !== 'not-running';
        if (sActive !== curActive) {
          if (sActive) matchedSession = s.session;
        } else if (s.session.lastActivity > matchedSession.lastActivity) {
          matchedSession = s.session;
        }
      }

      // Any running runner (`working`, `waiting`, or `idle`) keeps the worktree live.
      const active = Boolean(matchedSession && matchedSession.status !== 'not-running');
      const openWorkItem = normalizedOpenWorkPaths.has(wtPath);

      let lastActivity = matchedSession?.lastActivity ?? 0;
      if (st) {
        lastActivity = Math.max(lastActivity, Math.round(st.mtimeMs));
      } else if (lastActivity === 0) {
        const metaSt = await lstat(adminDir ?? join(repo.commonReal, 'worktrees', info.name)).catch(() => undefined);
        if (metaSt) lastActivity = Math.round(metaSt.mtimeMs);
      }

      const { keptBecause, keptBecauseSummary } = buildWorktreeKeptReasons({
        managedBy,
        active,
        openWorkItem,
        dirtyCount,
        dirtyTrackedCount,
        untrackedCount,
        hasIgnoredFiles,
        ignoredCount,
        unmergedCommits,
        inspectionFailed,
        exists,
      });

      return {
        path: wtPath,
        mainRoot: repo.mainRoot,
        repoName,
        managedBy,
        ...(branch ? { branch } : {}),
        dirty,
        ...(dirty && dirtyCount > 0 ? { dirtyCount } : {}),
        hasIgnoredFiles,
        ignoredCount,
        ...(unmergedCommits > 0 ? { unmergedCommits } : {}),
        ...(sizeBytes !== undefined ? { sizeBytes } : {}),
        keptBecause,
        keptBecauseSummary,
        ...(matchedSession ? { sessionId: matchedSession.id, sessionTitle: matchedSession.title } : {}),
        active,
        lastActivity,
        exists,
      };
    };

    // Inspect candidates with bounded concurrency so many worktrees stay fast without spawning a storm.
    let nextIdx = 0;
    const workers = Array.from({ length: Math.min(WORKTREE_INSPECT_CONCURRENCY, candidateList.length) }, async () => {
      while (nextIdx < candidateList.length) {
        const i = nextIdx++;
        const [wtPath, info] = candidateList[i]!;
        const item = await inspectOneCandidate(wtPath, info);
        if (item) results.push(item);
      }
    });
    await Promise.all(workers);
  }

  results.sort((a, b) => {
    if (a.active !== b.active) return a.active ? -1 : 1;
    if (a.managedBy !== b.managedBy) return a.managedBy === 'superspace' ? -1 : 1;
    if (b.lastActivity !== a.lastActivity) return b.lastActivity - a.lastActivity;
    return a.path.localeCompare(b.path);
  });

  return results;
}

export interface RemoveWorktreeOutcome {
  removed: string;
  removedPath: string;
  branchName?: string;
  branchDeleted: boolean;
  branchKept: boolean;
}

/**
 * Safely removes a Superspace-managed worktree (`<mainRoot>/.superspace/worktrees/<shortId>`)
 * using the unlink-before-prune pattern:
 * - Strictly validates path containment, repo ownership, config safety, and zero symlinks (`400`).
 * - Refuses externally managed worktrees (e.g. `.claude/worktrees/*`) (`400`).
 * - Refuses active worktrees (`409`) and dirty worktrees unless `force: true` (`409`).
 * - Unlinks directory without following symlinks and removes ONLY this worktree's admin metadata.
 * - Retains the local branch by default (`deleteBranch: false`). Only deletes strictly
 *   `superspace/<shortId>` branches when `deleteBranch: true` is explicitly passed (`-d`, or `-D`
 *   when `force: true`). Never deletes main/master or user branches.
 */
export async function removeWorktree(
  worktreePath: string,
  opts: {
    activeWorktreePaths: Set<string>;
    force?: boolean;
    deleteBranch?: boolean;
    expectedBranch?: string;
    knownManagedPaths?: Set<string>;
  },
): Promise<RemoveWorktreeOutcome> {
  if (typeof worktreePath !== 'string' || !worktreePath || !isAbsolute(worktreePath) || worktreePath.includes('\0')) {
    throw new WorktreeError(400, 'Invalid worktree path.');
  }

  const cleaned = worktreePath.length > 1 ? worktreePath.replace(/\/+$/, '') : worktreePath;
  const segments = cleaned.split('/').slice(1);
  if (segments.length === 0 || segments.some((seg) => seg === '..' || seg === '.' || seg === '')) {
    throw new WorktreeError(400, 'Invalid worktree path.');
  }

  const name = basename(cleaned);
  const wtDir = dirname(cleaned);
  const spDir = dirname(wtDir);
  const rawMainRoot = dirname(spDir);

  if (
    !SAFE_WORKTREE_NAME.test(name) ||
    name === '.' ||
    name === '..' ||
    basename(wtDir) !== 'worktrees' ||
    basename(spDir) !== '.superspace' ||
    !rawMainRoot ||
    rawMainRoot === cleaned
  ) {
    throw new WorktreeError(400, 'Path is not a Superspace-managed worktree.');
  }

  const mainRoot = await realpath(rawMainRoot).catch(() => undefined);
  if (!mainRoot) {
    throw new WorktreeError(400, 'Repository root does not exist.');
  }

  const repo = await findRepo(mainRoot);
  if (!repo || repo.root !== mainRoot || repo.gitDir !== repo.commonDir) {
    throw new WorktreeError(400, 'Path does not belong to an owned main git repository.');
  }
  if (await usesReftable(repo)) {
    throw new WorktreeError(400, 'This repository uses git reftables, which Superspace worktrees don’t support yet.');
  }

  const commonReal = await realpath(repo.commonDir).catch(() => undefined);
  const commonSt = commonReal ? await lstat(commonReal).catch(() => undefined) : undefined;
  if (!commonReal || !commonSt?.isDirectory() || (process.getuid && commonSt.uid !== process.getuid())) {
    throw new WorktreeError(400, 'This repository’s git directory is not owned by your user.');
  }

  await verifySafeRepoConfig(commonReal, repo.gitDir);

  // Refuse symlinked `.superspace` or `.superspace/worktrees`.
  const baseCheck = await verifiedWorktreeBase(mainRoot);
  if (baseCheck.invalid) {
    throw new WorktreeError(400, 'Refusing to remove worktree through a symlinked directory.');
  }

  const expectedPrefix = join(mainRoot, SUPERSPACE_WORKTREES_REL) + '/';
  const canonicalTarget = join(mainRoot, SUPERSPACE_WORKTREES_REL, name);
  if (!canonicalTarget.startsWith(expectedPrefix)) {
    throw new WorktreeError(400, 'Worktree path escaped repository root.');
  }

  const targetSt = await lstat(canonicalTarget).catch(() => undefined);
  if (targetSt) {
    if (targetSt.isSymbolicLink() || !targetSt.isDirectory()) {
      throw new WorktreeError(400, 'Refusing to remove a symlink or non-directory worktree path.');
    }
    const targetReal = await realpath(canonicalTarget).catch(() => undefined);
    if (!targetReal || targetReal !== canonicalTarget) {
      throw new WorktreeError(400, 'Worktree path resolved outside the managed worktrees directory.');
    }
  }

  // Refuse removal if any active session uses this worktree (or a subdirectory inside it).
  for (const activePath of opts.activeWorktreePaths) {
    if (!activePath) continue;
    const activeTrimmed = activePath.length > 1 && activePath.endsWith('/') ? activePath.slice(0, -1) : activePath;
    const activeNorm = await normalizeWorktreeCwd(activeTrimmed);
    if (
      activeTrimmed === cleaned ||
      activeTrimmed.startsWith(cleaned + '/') ||
      activeTrimmed === canonicalTarget ||
      activeTrimmed.startsWith(canonicalTarget + '/') ||
      activeNorm === canonicalTarget ||
      activeNorm.startsWith(canonicalTarget + '/')
    ) {
      throw new WorktreeError(409, 'This worktree is currently in use by a running session. End the session first.');
    }
  }

  // Check git worktree list for metadata, branch name, and nested external worktrees before deleting anything.
  const porcelainRaw = await runSafeGit(mainRoot, ['worktree', 'list', '--porcelain', '-z']).catch(() => '');
  const porcelainEntries = parseWorktreeListPorcelain(porcelainRaw);
  let matchedPorcelain: PorcelainWorktree | undefined;
  for (const entry of porcelainEntries) {
    const cleanedEntry = entry.rawPath.length > 1 && entry.rawPath.endsWith('/') ? entry.rawPath.slice(0, -1) : entry.rawPath;
    const matched = await matchSuperspaceWorktreePath(cleanedEntry, mainRoot);
    if (matched?.canonicalPath === canonicalTarget) {
      matchedPorcelain = entry;
      continue;
    }
    const entryReal = await realpath(cleanedEntry).catch(() => undefined);
    const entryNorm = entryReal ?? (await normalizeWorktreeCwd(cleanedEntry));
    if (entryNorm && entryNorm.startsWith(canonicalTarget + '/')) {
      throw new WorktreeError(
        400,
        'Refusing to remove worktree because another linked git worktree is nested inside it.',
      );
    }
  }

  if (!targetSt && !matchedPorcelain) {
    throw new WorktreeError(404, 'Worktree not found.');
  }

  const normalizedKnownManagedPaths = new Set<string>();
  if (opts.knownManagedPaths) {
    for (const raw of opts.knownManagedPaths) {
      if (!raw) continue;
      const trimmed = raw.length > 1 && raw.endsWith('/') ? raw.slice(0, -1) : raw;
      normalizedKnownManagedPaths.add(trimmed);
      normalizedKnownManagedPaths.add(await normalizeWorktreeCwd(trimmed));
    }
  }

  let branch = matchedPorcelain?.branch;
  let targetAdminDir: string | undefined;
  let allowedSubmoduleRelPaths = new Set<string>();
  if (targetSt) {
    // Require verified linked-worktree linkage to this repository's `commonReal` before
    // ever inspecting or removing a directory on disk (prevents deleting standalone repos).
    const verifiedLink = await verifyLinkedWorktreeIdentity(canonicalTarget, commonReal);
    if (!verifiedLink || !matchedPorcelain) {
      throw new WorktreeError(400, 'Refusing to remove directory that is not a linked worktree of this repository.');
    }
    targetAdminDir = verifiedLink.gitDirReal;
    const gitStatus = await inspectWorktreeGit(canonicalTarget, commonReal);
    if (!branch && gitStatus.branch) branch = gitStatus.branch;
    if (gitStatus.submoduleRelPaths) allowedSubmoduleRelPaths = gitStatus.submoduleRelPaths;
    if (!(await hasSuperspaceProvenance(targetAdminDir, canonicalTarget, normalizedKnownManagedPaths))) {
      throw new WorktreeError(400, 'Refusing to remove externally managed worktree.');
    }
    // Check for any nested external git repo or foreign-repo linked worktree inside `canonicalTarget`!
    const nestedCheck = await detectNestedGitCheckout(canonicalTarget, allowedSubmoduleRelPaths);
    if (nestedCheck.foundPath) {
      throw new WorktreeError(
        400,
        `Refusing to remove worktree because a nested git repository or worktree exists at "${nestedCheck.foundPath}".`,
      );
    }
    if (nestedCheck.unreadablePath) {
      throw new WorktreeError(
        400,
        `Could not inspect directory "${nestedCheck.unreadablePath}" for nested git repositories; refusing removal for safety.`,
      );
    }
    if (nestedCheck.scanTruncated) {
      throw new WorktreeError(
        400,
        'Could not finish checking for nested git repositories inside this worktree; refusing removal for safety.',
      );
    }
    if ((gitStatus.dirty || gitStatus.failed) && !opts.force) {
      const msg = gitStatus.hasPopulatedSubmodule
        ? 'Worktree has populated submodules or uncommitted changes. Confirm force removal to discard them.'
        : 'Worktree has uncommitted changes. Confirm force removal to discard them.';
      throw new WorktreeError(409, msg);
    }
  } else {
    targetAdminDir = await findSingleWorktreeAdminDir(commonReal, canonicalTarget);
    if (!(await hasSuperspaceProvenance(targetAdminDir, canonicalTarget, normalizedKnownManagedPaths))) {
      throw new WorktreeError(400, 'Refusing to remove externally managed worktree.');
    }
  }

  // Whenever caller requests `deleteBranch: true`, strictly require a non-empty `expectedBranch`
  // (HTTP 400 if omitted) AND require it to match the live branch (HTTP 409 on drift) BEFORE unlinking!
  const wantsBranchDelete = opts.deleteBranch === true;
  if (wantsBranchDelete) {
    const expected = typeof opts.expectedBranch === 'string' ? opts.expectedBranch.trim() : '';
    if (!expected) {
      throw new WorktreeError(400, 'Deleting a branch requires expectedBranch to match the confirmed branch name.');
    }
    if (branch !== expected) {
      throw new WorktreeError(
        409,
        `Worktree branch changed (expected "${expected}", found "${branch ?? 'detached HEAD'}") — refresh and confirm again.`,
      );
    }
  }

  // Unlink-before-cleanup inside kernel Seatbelt confinement (`wtBaseReal`) so an ancestor swap
  // cannot redirect recursive removal outside `.superspace/worktrees`.
  if (targetSt) {
    if (!baseCheck.wtBaseReal) {
      throw new WorktreeError(400, 'Managed worktrees directory is missing or invalid.');
    }
    const preRmSt = await lstat(canonicalTarget).catch(() => undefined);
    if (preRmSt?.isSymbolicLink()) {
      throw new WorktreeError(400, 'Refusing to remove a symlinked worktree path.');
    }
    if (preRmSt) {
      await confinedRemove(baseCheck.wtBaseReal, canonicalTarget, true);
    }
  }

  // Remove ONLY this selected worktree's admin metadata under `<commonReal>/worktrees/<name>`
  // (never repo-wide `git worktree prune`, which would wipe unrelated missing user worktrees).
  if (targetAdminDir) {
    const adminBase = join(commonReal, 'worktrees');
    await confinedRemove(adminBase, targetAdminDir, true).catch(() => {});
  }

  // Best-effort delete strictly `superspace/<shortId>` branch ONLY when caller explicitly passes
  // `deleteBranch: true` (default `false` preserves the local branch safely). Never deletes
  // main/master or user-created branches.
  let branchDeleted = false;
  if (wantsBranchDelete && branch && SAFE_SUPERSPACE_BRANCH.test(branch)) {
    const flag = opts.force ? '-D' : '-d';
    branchDeleted = await runSafeGit(mainRoot, ['branch', flag, branch], [mainRoot, commonReal])
      .then(() => true)
      .catch(() => false);
  }
  const branchKept = Boolean(branch && !branchDeleted);

  return {
    removed: canonicalTarget,
    removedPath: canonicalTarget,
    ...(branch ? { branchName: branch } : {}),
    branchDeleted,
    branchKept,
  };
}

/**
 * Best-effort rollback ONLY for a worktree created in the current `startNew` attempt whose
 * session runner process group failed to launch and is confirmed dead. Never touches live worktrees.
 */
export async function rollbackWorktree(created: CreatedWorktree): Promise<void> {
  const expectedBase = join(created.mainRoot, SUPERSPACE_WORKTREES_REL);
  if (!created.worktreeRoot.startsWith(expectedBase + '/')) return;
  const repo = await findRepo(created.mainRoot).catch(() => undefined);
  const commonReal = repo ? await realpath(repo.commonDir).catch(() => repo.commonDir) : join(created.mainRoot, '.git');
  const verified = await verifyLinkedWorktreeIdentity(created.worktreeRoot, commonReal).catch(() => undefined);
  await confinedRemove(expectedBase, created.worktreeRoot, true).catch(() => {});
  if (verified?.gitDirReal) {
    await confinedRemove(join(commonReal, 'worktrees'), verified.gitDirReal, true).catch(() => {});
  }
  await runGit(created.mainRoot, [...SAFE_GIT_ARGS, 'branch', '-D', created.branch], [created.mainRoot, commonReal]).catch(() => {});
}
