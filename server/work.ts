// Canonical host-owned Work Ledger (`work_items`, `work_links`, `work_operations`) and
// git-root `project_key` resolution.
//
// Invariants:
// - `work_items` is the single durable work store (migrated in place from `mission_tasks`).
// - Optimistic concurrency (`expectedRevision`) rejects stale writes with HTTP 409.
// - Atomic idempotency (`work_operations`) commits the mutation + receipt in one transaction:
//   identical replay returns the stored result; reusing an `operationId` with a different
//   request payload rejects with HTTP 409.
// - `resolveProjectKey(cwd)` resolves both a main git checkout and any linked worktree to the
//   exact same canonical repository root without executing `git` or reading untrusted repo config.

import { createHash, randomUUID } from 'node:crypto';
import { closeSync, constants, fstatSync, lstatSync, openSync, readSync, realpathSync } from 'node:fs';
import { basename, dirname, resolve } from 'node:path';
import type { DatabaseSync } from 'node:sqlite';
import {
  WORK_KINDS,
  WORK_LINK_KINDS,
  WORK_LINK_ROLES,
  WORK_STATUSES,
  type GoalStatus,
  type WorkItem,
  type WorkKind,
  type WorkLink,
  type WorkLinkKind,
  type WorkLinkRole,
  type WorkOperation,
  type WorkOperationStatus,
  type WorkStatus,
} from '../shared/types.ts';
import type { Db } from './db.ts';
import { DriveError } from './driver.ts';
import { DEFAULT_SPACE_ID } from './spaces.ts';

export const MAX_WORK_TITLE_CHARS = 160;
export const MAX_WORK_DESCRIPTION_CHARS = 2000;
export const MAX_WORK_NOTE_CHARS = 500;
export const MAX_OPERATION_ID_CHARS = 128;
export const MAX_WORK_CHILDREN_PER_PARENT = 24;
export const DEFAULT_WORK_AUTO_ARCHIVE_MS = 48 * 60 * 60 * 1000;
const MAX_PROJECT_KEY_CACHE = 512;
const MAX_GIT_META_BYTES = 64 * 1024;
const AGENT_ALLOWED_LINK_KINDS = new Set<WorkLinkKind>(['artifact', 'worktree', 'pr', 'thread']);

// ---- Canonical Git-Root `project_key` Resolver -------------------------------------------

interface ProjectKeyCacheEntry {
  key: string;
  realCwdMtimeMs: number;
  gitPath?: string;
  gitMtimeMs?: number;
}

const projectKeyCache = new Map<string, ProjectKeyCacheEntry>();

export function clearProjectKeyCache(): void {
  projectKeyCache.clear();
}

function trimTrailingSlash(p: string): string {
  return p.length > 1 ? p.replace(/\/+$/, '') : p;
}

function safeRealpathSync(p: string): string {
  try {
    return trimTrailingSlash(realpathSync(p));
  } catch {
    return trimTrailingSlash(resolve(p));
  }
}

function readRegularFileSync(path: string, maxBytes = MAX_GIT_META_BYTES): string | undefined {
  let fd: number | undefined;
  try {
    fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const st = fstatSync(fd);
    if (!st.isFile() || st.size > maxBytes) return undefined;
    const buf = Buffer.alloc(st.size);
    const bytesRead = readSync(fd, buf, 0, st.size, 0);
    return buf.subarray(0, bytesRead).toString('utf8').trim();
  } catch {
    return undefined;
  } finally {
    if (fd !== undefined) {
      try {
        closeSync(fd);
      } catch {
        // Ignore close failure.
      }
    }
  }
}

interface GitRepoMetaSync {
  rootDir: string;
  gitDir: string;
  commonDir: string;
  isLinkedWorktree: boolean;
}

/**
 * Pure filesystem Git metadata inspection (O_NOFOLLOW + owner checks, zero `git` subprocesses).
 * Accurately detects BOTH managed (`.superspace/worktrees`, `.claude/worktrees`) AND arbitrary
 * external `git worktree add` linked worktrees.
 */
function inspectGitRepoMetaSync(cwd: string): GitRepoMetaSync | undefined {
  const raw = cwd.trim();
  if (!raw) return undefined;
  let dir = safeRealpathSync(trimTrailingSlash(resolve(raw)));
  for (;;) {
    const dotGit = resolve(dir, '.git');
    let dotGitStat: ReturnType<typeof lstatSync> | undefined;
    try {
      dotGitStat = lstatSync(dotGit);
    } catch {
      dotGitStat = undefined;
    }
    if (dotGitStat) {
      let gitDir: string | undefined;
      let isGitFile = false;
      if (dotGitStat.isDirectory()) {
        gitDir = dotGit;
      } else if (dotGitStat.isFile()) {
        isGitFile = true;
        const content = readRegularFileSync(dotGit);
        const match = content ? /^gitdir:\s*(.+)$/m.exec(content) : null;
        if (match?.[1]) {
          gitDir = resolve(dir, match[1].trim());
        }
      }
      if (gitDir) {
        const ownGitDir = statOwnedSync(gitDir);
        if (ownGitDir?.isDirectory() && existsSyncNoFollow(resolve(gitDir, 'HEAD'))) {
          const realGitDir = safeRealpathSync(gitDir);
          if (isGitFile) {
            const commonPath = resolve(realGitDir, 'commondir');
            const commonRel = existsSyncNoFollow(commonPath) ? readRegularFileSync(commonPath) : undefined;
            const commonDir = commonRel ? safeRealpathSync(resolve(realGitDir, commonRel)) : realGitDir;
            const isLinkedWorktree = Boolean(commonRel && commonDir !== realGitDir);
            return { rootDir: safeRealpathSync(dir), gitDir: realGitDir, commonDir, isLinkedWorktree };
          }
          return { rootDir: safeRealpathSync(dir), gitDir: realGitDir, commonDir: realGitDir, isLinkedWorktree: false };
        }
        return undefined;
      }
    }
    const parent = dirname(dir);
    if (parent === dir) return undefined;
    dir = parent;
  }
}

/** True when `cwd` resides inside a linked Git worktree (including external `git worktree add` checkouts). */
export function isLinkedGitWorktreeSync(cwd: string): boolean {
  return inspectGitRepoMetaSync(cwd)?.isLinkedWorktree === true;
}

/**
 * Resolves `cwd` (including any subdirectory inside a managed or external linked worktree) to
 * the canonical checkout root directory containing `.git`. Falls back to `safeRealpathSync(cwd)`.
 */
export function resolveWorktreeRootSync(cwd: string): string {
  const raw = cwd.trim();
  if (!raw) return '';
  const meta = inspectGitRepoMetaSync(raw);
  if (meta?.rootDir) return meta.rootDir;
  return safeRealpathSync(raw);
}

/** Authoritative `created_by` prefix stamped exclusively by host `recordLandingReceipt()`. */
export const HOST_LANDING_RECEIPT_PREFIX = 'host:land';

/** True iff `link` is a host-authoritative worktree landing outcome receipt with a commit OID version. */
export function isHostLandingReceiptLink(
  link: Pick<WorkLink, 'kind' | 'role' | 'version' | 'createdBy'>,
): boolean {
  if (link.kind !== 'worktree' || link.role !== 'outcome') return false;
  if (!optionalTrimmed(link.version)) return false;
  const creator = optionalTrimmed(link.createdBy);
  return Boolean(
    creator && (creator === HOST_LANDING_RECEIPT_PREFIX || creator.startsWith(`${HOST_LANDING_RECEIPT_PREFIX}:`)),
  );
}

const HEX_OID_RE = /^[0-9a-f]{40,64}$/i;

/**
 * Reads the current HEAD commit OID for `cwd` directly from Git metadata (`HEAD`, loose ref, or `packed-refs`)
 * using `O_NOFOLLOW` + owner checks without spawning `git`.
 */
export function readGitHeadOidSync(cwd: string): string | undefined {
  const meta = inspectGitRepoMetaSync(cwd);
  if (!meta) return undefined;
  const head = readRegularFileSync(resolve(meta.gitDir, 'HEAD'));
  if (!head) return undefined;
  if (HEX_OID_RE.test(head)) return head.toLowerCase();
  const refMatch = /^ref:\s*([^\s]+)$/.exec(head);
  if (!refMatch?.[1]) return undefined;
  const refName = refMatch[1].trim();
  if (!refName || refName.startsWith('/') || refName.includes('..') || refName.includes('\\')) return undefined;

  for (const base of [meta.gitDir, meta.commonDir]) {
    const loose = readRegularFileSync(resolve(base, refName));
    if (loose && HEX_OID_RE.test(loose)) return loose.toLowerCase();
  }
  const packed = readRegularFileSync(resolve(meta.commonDir, 'packed-refs'), 2 * 1024 * 1024);
  if (packed) {
    for (const lineRaw of packed.split(/\r?\n/)) {
      const line = lineRaw.trim();
      if (!line || line.startsWith('#') || line.startsWith('^')) continue;
      const spaceIdx = line.indexOf(' ');
      if (spaceIdx <= 0) continue;
      const oid = line.slice(0, spaceIdx);
      const name = line.slice(spaceIdx + 1).trim();
      if (name === refName && HEX_OID_RE.test(oid)) return oid.toLowerCase();
    }
  }
  return undefined;
}

function statOwnedSync(path: string): ReturnType<typeof lstatSync> | undefined {
  try {
    const st = lstatSync(path);
    const uid = process.getuid?.();
    if (uid !== undefined && st.uid !== uid) return undefined;
    return st;
  } catch {
    return undefined;
  }
}

function existsSyncNoFollow(path: string): boolean {
  try {
    lstatSync(path);
    return true;
  } catch {
    return false;
  }
}

function mtimeMsSync(path: string): number | undefined {
  try {
    return lstatSync(path).mtimeMs;
  } catch {
    return undefined;
  }
}

/**
 * Safely reads `[core] worktree = ...` from a repository's `config` file without executing `git`.
 * Used so `--separate-git-dir` main checkouts and their linked worktrees resolve to the exact
 * same canonical `project_key`.
 */
function readCoreWorktreeFromConfig(commonDir: string): string | undefined {
  const cfgPath = resolve(commonDir, 'config');
  const raw = readRegularFileSync(cfgPath, 256 * 1024);
  if (!raw) return undefined;
  let inCore = false;
  for (const lineRaw of raw.split(/\r?\n/)) {
    const line = lineRaw.trim();
    if (!line || line.startsWith('#') || line.startsWith(';')) continue;
    const sec = /^\[([A-Za-z0-9.-]+)(?:\s+"[^"]*")?\]$/.exec(line);
    if (sec) {
      inCore = sec[1]!.toLowerCase() === 'core';
      continue;
    }
    if (!inCore) continue;
    const kv = /^worktree\s*=\s*(.+)$/i.exec(line);
    if (!kv?.[1]) continue;
    let val = kv[1].trim();
    // Strip inline comment outside quotes and optional surrounding double quotes.
    if (val.startsWith('"') && val.endsWith('"') && val.length >= 2) {
      val = val.slice(1, -1).replace(/\\(.)/g, '$1');
    } else {
      val = val.replace(/\s+[#;].*$/, '').trim();
    }
    if (val) return val;
  }
  return undefined;
}

/**
 * Resolves `cwd` to its canonical git repository root so both a main checkout and any linked
 * git worktree (whether under `.superspace/worktrees`, `.claude/worktrees`, `--separate-git-dir`,
 * or external) map to the exact same `project_key`. Falls back to the resolved realpath directory
 * for non-git paths.
 *
 * Reads `.git` / `commondir` / `core.worktree` metadata directly with `O_NOFOLLOW` + owner checks
 * rather than spawning `git`, honoring Superspace's isolated-git security invariant.
 */
export function resolveProjectKey(cwd: string): string {
  const raw = cwd.trim();
  if (!raw) return '';
  const normalizedInput = trimTrailingSlash(resolve(raw));
  // Resolve symlinks BEFORE cache lookup so retargeted symlinks never serve stale cache entries.
  const realCwd = safeRealpathSync(normalizedInput);
  const currentCwdMtime = mtimeMsSync(realCwd);

  const cached = projectKeyCache.get(realCwd);
  if (cached !== undefined && currentCwdMtime !== undefined && cached.realCwdMtimeMs === currentCwdMtime) {
    if (!cached.gitPath) return cached.key;
    const currentGitMtime = mtimeMsSync(cached.gitPath);
    if (currentGitMtime !== undefined && currentGitMtime === cached.gitMtimeMs) {
      return cached.key;
    }
  }

  let dir = realCwd;
  let resolvedKey: string | undefined;
  let watchedGitPath: string | undefined;
  let watchedGitMtime: number | undefined;

  for (;;) {
    const dotGit = resolve(dir, '.git');
    let dotGitStat: ReturnType<typeof lstatSync> | undefined;
    try {
      dotGitStat = lstatSync(dotGit);
    } catch {
      dotGitStat = undefined;
    }

    if (dotGitStat) {
      let gitDir: string | undefined;
      let isGitFile = false;
      if (dotGitStat.isDirectory()) {
        gitDir = dotGit;
      } else if (dotGitStat.isFile()) {
        isGitFile = true;
        const content = readRegularFileSync(dotGit);
        const match = content ? /^gitdir:\s*(.+)$/m.exec(content) : null;
        if (match?.[1]) {
          gitDir = resolve(dir, match[1].trim());
        }
      }

      if (gitDir) {
        const ownGitDir = statOwnedSync(gitDir);
        if (ownGitDir?.isDirectory() && existsSyncNoFollow(resolve(gitDir, 'HEAD'))) {
          watchedGitPath = dotGit;
          watchedGitMtime = dotGitStat.mtimeMs;
          if (isGitFile) {
            const commonPath = resolve(gitDir, 'commondir');
            const commonRel = existsSyncNoFollow(commonPath) ? readRegularFileSync(commonPath) : undefined;
            const commonDir = commonRel
              ? safeRealpathSync(resolve(gitDir, commonRel))
              : safeRealpathSync(gitDir);

            if (basename(commonDir) === '.git') {
              // Standard repo linked worktree: `<repoRoot>/.git` -> `<repoRoot>`.
              resolvedKey = trimTrailingSlash(dirname(commonDir));
            } else {
              // `--separate-git-dir`, submodule, or bare repo with worktrees:
              // resolve `core.worktree` if present & existing so main checkout and linked worktrees
              // always share one identical canonical identity; otherwise fall back to `commonDir`.
              const coreWorktree = readCoreWorktreeFromConfig(commonDir);
              if (coreWorktree) {
                const resolvedWt = resolve(commonDir, coreWorktree);
                resolvedKey = existsSyncNoFollow(resolvedWt) ? safeRealpathSync(resolvedWt) : commonDir;
              } else {
                resolvedKey = commonDir;
              }
            }
          } else {
            resolvedKey = safeRealpathSync(dir);
          }
          break;
        }
        // Found a `.git` entry that isn't a valid owned repo: stop climbing like `isolatedGit.findRepo`.
        break;
      }
    }

    const parent = dirname(dir);
    if (parent === dir) break;
    dir = parent;
  }

  const finalKey = resolvedKey ?? realCwd;

  // Only cache when the path actually exists on disk so pre-creation probes aren't pinned stale.
  if (currentCwdMtime !== undefined) {
    if (projectKeyCache.size >= MAX_PROJECT_KEY_CACHE) {
      const oldest = projectKeyCache.keys().next().value;
      if (oldest !== undefined) projectKeyCache.delete(oldest);
    }
    projectKeyCache.set(realCwd, {
      key: finalKey,
      realCwdMtimeMs: currentCwdMtime,
      ...(watchedGitPath !== undefined ? { gitPath: watchedGitPath, gitMtimeMs: watchedGitMtime } : {}),
    });
  }
  return finalKey;
}

/**
 * Reclaims orphaned non-thread artifacts (notes, visuals, diffs) that have 0 remaining canvas
 * placements AND 0 remaining `work_links` references so workspace artifact quota never leaks.
 */
export function reclaimOrphanedArtifacts(sql: DatabaseSync, artifactIds: Iterable<string>): number {
  let reclaimed = 0;
  for (const rawId of new Set(artifactIds)) {
    const artifactId = rawId.trim();
    if (!artifactId) continue;
    const art = sql.prepare('SELECT kind FROM artifacts WHERE id = ?').get(artifactId) as { kind: string } | undefined;
    if (!art || art.kind === 'thread') continue;
    const placed = sql
      .prepare('SELECT 1 AS ok FROM placements WHERE artifact_id = ? LIMIT 1')
      .get(artifactId) as { ok?: number } | undefined;
    if (placed?.ok === 1) continue;
    const linked = sql
      .prepare("SELECT 1 AS ok FROM work_links WHERE kind = 'artifact' AND target = ? LIMIT 1")
      .get(artifactId) as { ok?: number } | undefined;
    if (linked?.ok === 1) continue;
    sql.prepare('DELETE FROM artifacts WHERE id = ?').run(artifactId);
    sql.prepare('DELETE FROM artifact_revisions WHERE artifact_id = ?').run(artifactId);
    sql.prepare('DELETE FROM space_edges WHERE from_id = ? OR to_id = ?').run(artifactId, artifactId);
    sql.prepare('DELETE FROM space_dismissed WHERE artifact_id = ?').run(artifactId);
    reclaimed += 1;
  }
  return reclaimed;
}

/**
 * Asynchronously backfills null `project_key` values on `work_items` rows in small batches
 * without blocking DB migrations or the host event loop. Guards every write against concurrent
 * delegate/link changes and increments `revision` + `updated_at`.
 */
export async function backfillWorkProjectKeys(
  db: Db,
  resolveCwdForSession: (sessionId: string) => string | undefined,
  opts?: { batchSize?: number; now?: () => number },
): Promise<number> {
  const batchSize = Math.max(1, Math.min(200, Math.floor(opts?.batchSize ?? 25)));
  const nowFn = opts?.now ?? (() => Date.now());
  const initialIds = (
    db.sql
      .prepare("SELECT id FROM work_items WHERE project_key IS NULL AND COALESCE(kind, 'task') != 'milestone'")
      .all() as Array<{ id: string }>
  ).map((r) => r.id);
  if (initialIds.length === 0) return 0;

  const readRowStmt = db.sql.prepare(
    'SELECT id, delegate_thread, creator_session FROM work_items WHERE id = ? AND project_key IS NULL',
  );
  const linksStmt = db.sql.prepare(
    "SELECT kind, target FROM work_links WHERE work_id = ? AND kind IN ('worktree', 'thread')",
  );
  const updateFromWorktreeStmt = db.sql.prepare(
    `UPDATE work_items
     SET project_key = ?, revision = revision + 1, updated_at = ?
     WHERE id = ? AND project_key IS NULL
       AND EXISTS (SELECT 1 FROM work_links WHERE work_id = ? AND kind = 'worktree' AND target = ?)`,
  );
  const updateFromDelegateStmt = db.sql.prepare(
    `UPDATE work_items
     SET project_key = ?, revision = revision + 1, updated_at = ?
     WHERE id = ? AND project_key IS NULL AND delegate_thread IS ?`,
  );
  const updateFromThreadLinkStmt = db.sql.prepare(
    `UPDATE work_items
     SET project_key = ?, revision = revision + 1, updated_at = ?
     WHERE id = ? AND project_key IS NULL AND delegate_thread IS ?
       AND EXISTS (SELECT 1 FROM work_links WHERE work_id = ? AND kind = 'thread' AND target = ?)`,
  );
  const updateFromCreatorStmt = db.sql.prepare(
    `UPDATE work_items
     SET project_key = ?, revision = revision + 1, updated_at = ?
     WHERE id = ? AND project_key IS NULL AND delegate_thread IS ? AND creator_session IS ?`,
  );

  let updated = 0;
  for (let i = 0; i < initialIds.length; i++) {
    if (i > 0 && i % batchSize === 0) {
      await new Promise<void>((r) => setImmediate(r));
    }
    const id = initialIds[i]!;
    const row = readRowStmt.get(id) as
      | { id: string; delegate_thread: string | null; creator_session: string | null }
      | undefined;
    if (!row) continue;

    const links = linksStmt.all(row.id) as Array<{ kind: string; target: string }>;
    let source:
      | { kind: 'worktree'; target: string; cwd: string }
      | { kind: 'delegate'; cwd: string }
      | { kind: 'thread_link'; target: string; cwd: string }
      | { kind: 'creator'; cwd: string }
      | undefined;

    for (const link of links) {
      if (link.kind === 'worktree' && link.target.trim()) {
        source = { kind: 'worktree', target: link.target, cwd: link.target.trim() };
        break;
      }
    }
    if (!source && row.delegate_thread) {
      const cwd = resolveCwdForSession(row.delegate_thread);
      if (cwd) source = { kind: 'delegate', cwd };
    }
    if (!source) {
      for (const link of links) {
        if (link.kind === 'thread' && link.target.trim()) {
          const cwd = resolveCwdForSession(link.target.trim());
          if (cwd) {
            source = { kind: 'thread_link', target: link.target, cwd };
            break;
          }
        }
      }
    }
    if (!source && row.creator_session) {
      const cwd = resolveCwdForSession(row.creator_session);
      if (cwd) source = { kind: 'creator', cwd };
    }
    if (!source) continue;

    const projectKey = resolveProjectKey(source.cwd);
    if (!projectKey) continue;
    const ts = nowFn();

    let res: { changes: number | bigint };
    if (source.kind === 'worktree') {
      res = updateFromWorktreeStmt.run(projectKey, ts, row.id, row.id, source.target);
    } else if (source.kind === 'delegate') {
      res = updateFromDelegateStmt.run(projectKey, ts, row.id, row.delegate_thread);
    } else if (source.kind === 'thread_link') {
      res = updateFromThreadLinkStmt.run(projectKey, ts, row.id, row.delegate_thread, row.id, source.target);
    } else {
      res = updateFromCreatorStmt.run(projectKey, ts, row.id, row.delegate_thread, row.creator_session);
    }
    if (Number(res.changes) > 0) updated += 1;
  }

  return updated;
}

// ---- Canonical Work Ledger Repository ----------------------------------------------------

export interface WorkLedgerOptions {
  now?: () => number;
  resolveThreadId?: (sessionId: string) => string;
}

export interface WorkItemFilter {
  spaceId?: string;
  kind?: WorkKind;
  projectKey?: string;
  status?: WorkStatus | WorkStatus[];
  parentId?: string | null;
  delegateThread?: string;
  includeArchived?: boolean;
  includeLinks?: boolean;
}

export interface CreateWorkItemInput {
  spaceId?: string;
  kind?: WorkKind;
  projectKey?: string;
  /** Optional working directory used to derive canonical `projectKey` if `projectKey` is omitted. */
  cwd?: string;
  parentId?: string;
  title: string;
  description?: string;
  status?: WorkStatus;
  creatorSession?: string;
  delegateThread?: string;
  cohortId?: string;
  dependsOn?: string[];
  outcomeNote?: string;
  blockedNote?: string;
  /** Bypass dependency readiness guard when explicitly forcing an initial active/review/done status. */
  force?: boolean;
  actor?: string;
  operationId?: string;
}

export interface UpdateWorkItemPatch {
  title?: string;
  description?: string | null;
  kind?: WorkKind;
  projectKey?: string | null;
  /** Optional working directory used to derive canonical `projectKey` if `projectKey` is omitted. */
  cwd?: string;
  parentId?: string | null;
  status?: WorkStatus;
  delegateThread?: string | null;
  cohortId?: string | null;
  dependsOn?: string[];
  outcomeNote?: string | null;
  blockedNote?: string | null;
  shippedBy?: string | null;
  /** Optimistic concurrency guard: throws 409 if current revision !== expectedRevision. */
  expectedRevision?: number;
  /** Bypass dependency readiness guard when explicitly forcing a status transition. */
  force?: boolean;
  actor?: string;
  operationId?: string;
}

export interface AddWorkLinkInput {
  workId: string;
  kind: WorkLinkKind;
  target: string;
  role?: WorkLinkRole;
  version?: string | null;
  createdBy?: string;
  actor?: string;
  operationId?: string;
}

export interface WorkMutationResult<T> {
  data: T;
  replayed: boolean;
}

interface WorkItemRow {
  id: string;
  space_id: string;
  kind?: string | null;
  project_key: string | null;
  parent_id: string | null;
  title: string;
  description: string | null;
  status: string;
  creator_session: string | null;
  delegate_thread: string | null;
  cohort_id: string | null;
  depends_on_json: string;
  outcome_note: string | null;
  blocked_note: string | null;
  revision: number;
  shipped_at: number | null;
  shipped_by: string | null;
  archived_at: number | null;
  launch_attempt_id?: string | null;
  reserved_at?: number | null;
  created_at: number;
  updated_at: number;
}

interface WorkLinkRow {
  work_id: string;
  kind: string;
  target: string;
  role: string;
  version: string | null;
  created_by: string;
  created_at: number;
}

interface WorkOperationRow {
  actor: string;
  operation_id: string;
  request_hash: string;
  work_id: string;
  result_json: string;
  status?: string;
  created_at: number;
}

function capText(raw: string, max: number): string {
  const trimmed = raw.replace(/\s+/g, ' ').trim();
  if (trimmed.length <= max) return trimmed;
  return `${trimmed.slice(0, max - 1)}…`;
}

function optionalTrimmed(value: string | null | undefined): string | undefined {
  if (typeof value !== 'string') return undefined;
  const trimmed = value.trim();
  return trimmed || undefined;
}

function normalizeIdList(raw: unknown): string[] {
  if (raw === undefined) return [];
  if (!Array.isArray(raw)) throw new DriveError(400, 'dependsOn must be an array of work item IDs.');
  const seen = new Set<string>();
  const out: string[] = [];
  for (const item of raw) {
    if (typeof item !== 'string') throw new DriveError(400, 'Each dependency ID must be a string.');
    const id = item.trim();
    if (!id || seen.has(id)) continue;
    seen.add(id);
    out.push(id);
  }
  return out;
}

function parseDependsOn(json: string): string[] {
  try {
    const parsed = JSON.parse(json) as unknown;
    if (!Array.isArray(parsed)) return [];
    return parsed.filter((v): v is string => typeof v === 'string' && v.length > 0);
  } catch {
    return [];
  }
}

function stableStringify(value: unknown, seen = new WeakSet<object>()): string {
  if (value === null) return 'null';
  const kind = typeof value;
  if (kind === 'undefined') return 'undefined';
  if (kind === 'boolean') return value ? 'true' : 'false';
  if (kind === 'number') return String(value);
  if (kind === 'bigint') return `${String(value)}n`;
  if (kind === 'string') return JSON.stringify(value);
  if (kind === 'symbol' || kind === 'function') return JSON.stringify(String(value));

  const obj = value as object;
  if (obj instanceof Date) {
    return Number.isNaN(obj.getTime()) ? '"Invalid Date"' : JSON.stringify(obj.toISOString());
  }
  if (seen.has(obj)) return '"[Circular]"';
  seen.add(obj);
  try {
    if (Array.isArray(obj)) {
      return `[${obj.map((item) => stableStringify(item, seen)).join(',')}]`;
    }
    const record = obj as Record<string, unknown>;
    const keys = Object.keys(record).sort();
    const parts: string[] = [];
    for (const k of keys) {
      if (record[k] === undefined) continue;
      parts.push(`${JSON.stringify(k)}:${stableStringify(record[k], seen)}`);
    }
    return `{${parts.join(',')}}`;
  } finally {
    seen.delete(obj);
  }
}

function hashRequestPayload(payload: unknown): string {
  return createHash('sha256').update(stableStringify(payload)).digest('hex');
}

function rowToLink(row: WorkLinkRow): WorkLink {
  const kind = WORK_LINK_KINDS.includes(row.kind as WorkLinkKind) ? (row.kind as WorkLinkKind) : 'artifact';
  const role = WORK_LINK_ROLES.includes(row.role as WorkLinkRole) ? (row.role as WorkLinkRole) : 'linked';
  return {
    workId: row.work_id,
    kind,
    target: row.target,
    role,
    ...(row.version ? { version: row.version } : {}),
    createdBy: row.created_by,
    createdAt: Number(row.created_at),
  };
}

function normalizeWorkKind(raw: unknown): WorkKind {
  if (raw === undefined) return 'task';
  if (typeof raw === 'string' && WORK_KINDS.includes(raw as WorkKind)) {
    return raw as WorkKind;
  }
  throw new DriveError(400, `Invalid work kind: ${String(raw)} (expected "task" or "milestone").`);
}

function rowToWorkItem(row: WorkItemRow, links?: WorkLink[]): WorkItem {
  const status = WORK_STATUSES.includes(row.status as WorkStatus) ? (row.status as WorkStatus) : 'pending';
  const kind: WorkKind = row.kind === 'milestone' ? 'milestone' : 'task';
  return {
    id: row.id,
    spaceId: row.space_id,
    kind,
    ...(row.project_key ? { projectKey: row.project_key } : {}),
    ...(row.parent_id ? { parentId: row.parent_id } : {}),
    title: row.title,
    ...(row.description ? { description: row.description } : {}),
    status,
    ...(row.creator_session ? { creatorSession: row.creator_session } : {}),
    ...(row.delegate_thread ? { delegateThread: row.delegate_thread } : {}),
    ...(row.cohort_id ? { cohortId: row.cohort_id } : {}),
    dependsOn: parseDependsOn(row.depends_on_json),
    ...(row.outcome_note ? { outcomeNote: row.outcome_note } : {}),
    ...(row.blocked_note ? { blockedNote: row.blocked_note } : {}),
    revision: Number(row.revision),
    ...(row.shipped_at != null ? { shippedAt: Number(row.shipped_at) } : {}),
    ...(row.shipped_by ? { shippedBy: row.shipped_by } : {}),
    ...(row.archived_at != null ? { archivedAt: Number(row.archived_at) } : {}),
    ...(row.launch_attempt_id ? { launchAttemptId: row.launch_attempt_id } : {}),
    ...(row.reserved_at != null ? { reservedAt: Number(row.reserved_at) } : {}),
    createdAt: Number(row.created_at),
    updatedAt: Number(row.updated_at),
    ...(links !== undefined ? { links } : {}),
  };
}

export class WorkLedger {
  private readonly db: Db;
  private readonly now: () => number;
  private readonly resolveThreadIdFn: (sessionId: string) => string;
  private readonly inFlightAsyncOps = new Map<
    string,
    { requestHash: string; promise: Promise<{ workId: string; data: unknown }> }
  >();

  constructor(db: Db, opts: WorkLedgerOptions = {}) {
    this.db = db;
    this.now = opts.now ?? (() => Date.now());
    this.resolveThreadIdFn =
      opts.resolveThreadId ??
      ((sessionId: string) => {
        const row = this.db.sql
          .prepare('SELECT thread_id FROM thread_segments WHERE session_id = ? LIMIT 1')
          .get(sessionId) as { thread_id: string } | undefined;
        return row?.thread_id ?? sessionId;
      });
  }

  resolveThreadId(sessionId: string): string {
    const clean = sessionId.trim();
    if (!clean) return clean;
    return this.resolveThreadIdFn(clean);
  }

  /** Runs `fn` atomically inside a SQLite `BEGIN IMMEDIATE` transaction (or nested SAVEPOINT). */
  runInTransaction<T>(fn: () => T): T {
    return this.tx(fn);
  }

  private tx<T>(fn: () => T): T {
    if (this.db.sql.isTransaction) {
      const sp = `sp_work_${randomUUID().replace(/-/g, '').slice(0, 12)}`;
      this.db.sql.exec(`SAVEPOINT ${sp}`);
      try {
        const result = fn();
        this.db.sql.exec(`RELEASE SAVEPOINT ${sp}`);
        return result;
      } catch (err) {
        try {
          this.db.sql.exec(`ROLLBACK TO SAVEPOINT ${sp}`);
          this.db.sql.exec(`RELEASE SAVEPOINT ${sp}`);
        } catch {
          // Keep original error.
        }
        throw err;
      }
    }
    this.db.sql.exec('BEGIN IMMEDIATE');
    try {
      const result = fn();
      this.db.sql.exec('COMMIT');
      return result;
    } catch (err) {
      try {
        this.db.sql.exec('ROLLBACK');
      } catch {
        // Keep original error.
      }
      throw err;
    }
  }

  private withIdempotency<T>(opts: {
    actor?: string;
    operationId?: string;
    payload: unknown;
    run: () => { workId: string; data: T };
  }): WorkMutationResult<T> {
    const cleanOpId = optionalTrimmed(opts.operationId);
    if (!cleanOpId) {
      return this.tx(() => ({ data: opts.run().data, replayed: false }));
    }
    if (cleanOpId.length > MAX_OPERATION_ID_CHARS) {
      throw new DriveError(400, `operationId must be ${MAX_OPERATION_ID_CHARS} characters or fewer.`);
    }
    const actor = optionalTrimmed(opts.actor) ?? 'owner';
    const requestHash = hashRequestPayload(opts.payload);

    return this.tx(() => {
      const existing = this.db.sql
        .prepare('SELECT request_hash, result_json, status FROM work_operations WHERE actor = ? AND operation_id = ?')
        .get(actor, cleanOpId) as { request_hash: string; result_json: string; status?: string } | undefined;
      if (existing) {
        if (existing.request_hash !== requestHash) {
          throw new DriveError(
            409,
            `Idempotency conflict: operationId "${cleanOpId}" was already used with a different request payload.`,
          );
        }
        if (existing.status === 'pending') {
          throw new DriveError(409, `Operation "${cleanOpId}" is already in progress.`);
        }
        return { data: JSON.parse(existing.result_json) as T, replayed: true };
      }

      const { workId, data } = opts.run();
      this.db.sql
        .prepare(
          `INSERT INTO work_operations (actor, operation_id, request_hash, work_id, result_json, status, created_at)
           VALUES (?, ?, ?, ?, ?, 'completed', ?)`,
        )
        .run(actor, cleanOpId, requestHash, workId, JSON.stringify(data), this.now());
      return { data, replayed: false };
    });
  }

  getOperation(actor: string, operationId: string): WorkOperation | undefined {
    const row = this.db.sql
      .prepare('SELECT * FROM work_operations WHERE actor = ? AND operation_id = ?')
      .get(actor, operationId) as unknown as WorkOperationRow | undefined;
    if (!row) return undefined;
    const status: WorkOperationStatus =
      row.status === 'pending' || row.status === 'failed' || row.status === 'completed' ? row.status : 'completed';
    return {
      actor: row.actor,
      operationId: row.operation_id,
      requestHash: row.request_hash,
      workId: row.work_id,
      resultJson: row.result_json,
      status,
      createdAt: Number(row.created_at),
    };
  }

  // ---- Queries --------------------------------------------------------------------------

  listLinks(workId: string): WorkLink[] {
    const rows = this.db.sql
      .prepare('SELECT * FROM work_links WHERE work_id = ? ORDER BY created_at ASC, kind ASC, target ASC')
      .all(workId) as unknown as WorkLinkRow[];
    return rows.map(rowToLink);
  }

  findWorkIdsByLink(kind: WorkLinkKind, target: string): string[] {
    const cleanTarget = optionalTrimmed(target);
    if (!cleanTarget) return [];
    const rows = this.db.sql
      .prepare('SELECT DISTINCT work_id FROM work_links WHERE kind = ? AND target = ? ORDER BY work_id ASC')
      .all(kind, cleanTarget) as Array<{ work_id: string }>;
    return rows.map((r) => r.work_id);
  }

  hasArtifactLink(artifactId: string): boolean {
    const cleanId = optionalTrimmed(artifactId);
    if (!cleanId) return false;
    const row = this.db.sql
      .prepare("SELECT 1 AS ok FROM work_links WHERE kind = 'artifact' AND target = ? LIMIT 1")
      .get(cleanId) as { ok?: number } | undefined;
    return row?.ok === 1;
  }

  getWorkItem(id: string, opts?: { includeLinks?: boolean }): WorkItem | undefined {
    const row = this.db.sql.prepare('SELECT * FROM work_items WHERE id = ?').get(id) as unknown as WorkItemRow | undefined;
    if (!row) return undefined;
    return rowToWorkItem(row, opts?.includeLinks ? this.listLinks(row.id) : undefined);
  }

  getChildren(parentId: string, opts?: { includeArchived?: boolean; includeLinks?: boolean }): WorkItem[] {
    return this.listWorkItems({
      parentId,
      includeArchived: opts?.includeArchived,
      includeLinks: opts?.includeLinks,
    });
  }

  /** Finds non-archived work item IDs linked to a session (via thread resolution, work_links, or goals.work_id). */
  findWorkIdsForSession(sessionId: string, opts?: { includeTerminal?: boolean }): string[] {
    const clean = optionalTrimmed(sessionId);
    if (!clean) return [];
    const threadId = this.resolveThreadId(clean);
    const ids = new Set<string>();
    const addRows = (rows: Array<{ id?: string; work_id?: string }>) => {
      for (const r of rows) {
        const wid = r.id ?? r.work_id;
        if (wid) ids.add(wid);
      }
    };
    const statusClause = opts?.includeTerminal ? '' : " AND status NOT IN ('done', 'canceled')";
    const wStatusClause = opts?.includeTerminal ? '' : " AND w.status NOT IN ('done', 'canceled')";
    addRows(
      this.db.sql
        .prepare(`SELECT id FROM work_items WHERE archived_at IS NULL AND delegate_thread IN (?, ?)${statusClause} ORDER BY updated_at DESC`)
        .all(threadId, clean) as Array<{ id: string }>,
    );
    addRows(
      this.db.sql
        .prepare(
          `SELECT w.id FROM work_items w
           INNER JOIN work_links l ON l.work_id = w.id
           WHERE w.archived_at IS NULL AND l.kind = 'thread' AND l.target IN (?, ?)${wStatusClause}
           ORDER BY w.updated_at DESC`,
        )
        .all(threadId, clean) as Array<{ id: string }>,
    );
    addRows(
      this.db.sql
        .prepare(
          `SELECT w.id FROM work_items w
           INNER JOIN goals g ON g.work_id = w.id
           WHERE w.archived_at IS NULL AND g.session_id IN (?, ?)${wStatusClause}
           ORDER BY w.updated_at DESC`,
        )
        .all(clean, threadId) as Array<{ id: string }>,
    );
    return [...ids];
  }

  /** Finds non-archived work item IDs linked to a specific worktree path (canonicalizing subdirectories to checkout root). */
  findWorkIdsForWorktree(worktreePath: string, opts?: { includeTerminal?: boolean }): string[] {
    const clean = optionalTrimmed(worktreePath);
    if (!clean) return [];
    const wtRoot = resolveWorktreeRootSync(clean);
    const real = safeRealpathSync(clean);
    const trimmed = trimTrailingSlash(clean);
    const statusClause = opts?.includeTerminal ? '' : " AND w.status NOT IN ('done', 'canceled')";
    const rows = this.db.sql
      .prepare(
        `SELECT DISTINCT w.id, l.target FROM work_items w
         INNER JOIN work_links l ON l.work_id = w.id
         WHERE w.archived_at IS NULL AND l.kind = 'worktree'${statusClause}
         ORDER BY w.updated_at DESC`,
      )
      .all() as Array<{ id: string; target: string }>;
    const ids = new Set<string>();
    for (const r of rows) {
      if (
        r.target === wtRoot ||
        r.target === real ||
        r.target === trimmed ||
        resolveWorktreeRootSync(r.target) === wtRoot
      ) {
        ids.add(r.id);
      }
    }
    return [...ids];
  }

  /**
   * True when `workId` has ANY builder/linked worktree that has NOT yet been landed at its current
   * commit HEAD OID via a host-authoritative landing receipt (`isHostLandingReceiptLink`).
   * Fails closed (returns `true`) if HEAD cannot be read or if the receipt OID is missing/stale!
   */
  hasUnlandedWorktree(workId: string): boolean {
    const links = this.listLinks(workId).filter((l) => l.kind === 'worktree');
    if (links.length === 0) return false;
    const landedOidByTarget = new Map<string, string>();
    for (const l of links) {
      if (isHostLandingReceiptLink(l)) {
        landedOidByTarget.set(resolveWorktreeRootSync(l.target), optionalTrimmed(l.version)!.toLowerCase());
      }
    }
    const builderLinks = links.filter((l) => l.role !== 'outcome');
    if (builderLinks.length === 0) return false;
    for (const l of builderLinks) {
      const canonTarget = resolveWorktreeRootSync(l.target);
      const landedOid = landedOidByTarget.get(canonTarget);
      if (!landedOid) return true;
      const currentHead = readGitHeadOidSync(canonTarget);
      if (!currentHead || currentHead.toLowerCase() !== landedOid) return true;
    }
    return false;
  }

  /**
   * Checks whether a specific worktree path for `workId` has a host-authoritative landing receipt
   * matching its current HEAD OID. Fails closed (returns `false`) if HEAD cannot be read!
   */
  isWorktreeLandedAtCurrentHead(workId: string, worktreePath: string): boolean {
    const canonTarget = resolveWorktreeRootSync(worktreePath);
    const match = this.listLinks(workId).find(
      (l) => isHostLandingReceiptLink(l) && resolveWorktreeRootSync(l.target) === canonTarget,
    );
    if (!match?.version) return false;
    const currentHead = readGitHeadOidSync(canonTarget);
    if (!currentHead) return false;
    return currentHead.toLowerCase() === match.version.trim().toLowerCase();
  }

  /** Runs an arbitrary idempotent operation backed by `work_operations` (used by human HTTP PATCH snooze/promote). */
  runWorkOperation<T>(opts: {
    actor?: string;
    operationId?: string;
    payload: unknown;
    run: () => { workId: string; data: T };
  }): WorkMutationResult<T> {
    return this.withIdempotency(opts);
  }

  /**
   * Atomic, exactly-once async multi-step operation backed by `work_operations` + in-flight coalescing.
   *
   * Guarantees:
   * - Reserves `(actor, operationId)` AND runs `createShell()` in one `BEGIN IMMEDIATE` transaction
   *   before any `await`, so two concurrent identical requests NEVER create two work items or launch
   *   two Goals: the second request awaits the first in-flight promise and returns `{ replayed: true }`.
   * - Reusing `operationId` with a different payload rejects immediately with HTTP 409.
   * - If `execute` throws after partial durable persistence (e.g. a persisted paused Goal), `onFailure`
   *   returns `{ keepReceipt: true, data }` so the row is saved as `status = 'failed'` with `work_id`,
   *   and subsequent retries reconcile against that exact `workId` without creating duplicates.
   * - If `execute` fails before any durable side effects and the work shell is rolled back, `onFailure`
   *   returns `{ keepReceipt: false }` and the pending reservation is deleted so retries start fresh.
   */
  async runAsyncWorkOperation<T>(opts: {
    actor?: string;
    operationId?: string;
    payload: unknown;
    createShell: () => { workId: string };
    execute: (
      workId: string,
      ctx: { isRetryReconcile: boolean; previousResult?: T },
    ) => Promise<{ workId: string; data: T }>;
    onFailure?: (
      workId: string,
      err: unknown,
    ) => { keepReceipt: boolean; data?: T } | Promise<{ keepReceipt: boolean; data?: T }>;
    hydrateReplay?: (stored: T, workId: string) => T;
  }): Promise<WorkMutationResult<T>> {
    const cleanOpId = optionalTrimmed(opts.operationId);
    if (!cleanOpId) {
      const { workId } = this.tx(() => opts.createShell());
      try {
        const executed = await opts.execute(workId, { isRetryReconcile: false });
        return { data: executed.data, replayed: false };
      } catch (err) {
        if (opts.onFailure) {
          await opts.onFailure(workId, err);
        }
        throw err;
      }
    }
    if (cleanOpId.length > MAX_OPERATION_ID_CHARS) {
      throw new DriveError(400, `operationId must be ${MAX_OPERATION_ID_CHARS} characters or fewer.`);
    }
    const actor = optionalTrimmed(opts.actor) ?? 'owner';
    const requestHash = hashRequestPayload(opts.payload);
    const opKey = `${actor}\0${cleanOpId}`;

    // Coalesce concurrent identical in-flight requests BEFORE opening any write transaction or shell.
    const inFlight = this.inFlightAsyncOps.get(opKey);
    if (inFlight) {
      if (inFlight.requestHash !== requestHash) {
        throw new DriveError(
          409,
          `Idempotency conflict: operationId "${cleanOpId}" was already used with a different request payload.`,
        );
      }
      const resolved = await inFlight.promise;
      const data = opts.hydrateReplay
        ? opts.hydrateReplay(resolved.data as T, resolved.workId)
        : (resolved.data as T);
      return { data, replayed: true };
    }

    const reservation = this.tx(() => {
      const existing = this.db.sql
        .prepare('SELECT request_hash, work_id, result_json, status FROM work_operations WHERE actor = ? AND operation_id = ?')
        .get(actor, cleanOpId) as
        | { request_hash: string; work_id: string; result_json: string; status?: string }
        | undefined;
      if (existing) {
        if (existing.request_hash !== requestHash) {
          throw new DriveError(
            409,
            `Idempotency conflict: operationId "${cleanOpId}" was already used with a different request payload.`,
          );
        }
        const status = existing.status ?? 'completed';
        if (status === 'completed') {
          return {
            kind: 'completed' as const,
            workId: existing.work_id,
            data: JSON.parse(existing.result_json) as T,
          };
        }
        const existingWork = existing.work_id ? this.getWorkItem(existing.work_id) : undefined;
        if (existingWork) {
          let previousResult: T | undefined;
          if (existing.result_json) {
            try {
              previousResult = JSON.parse(existing.result_json) as T;
            } catch {
              previousResult = undefined;
            }
          }
          this.db.sql
            .prepare("UPDATE work_operations SET status = 'pending' WHERE actor = ? AND operation_id = ?")
            .run(actor, cleanOpId);
          return {
            kind: 'reconcile' as const,
            workId: existingWork.id,
            previousResult,
          };
        }
        // Prior pending/failed shell was already rolled back — remove stale row and reserve fresh.
        this.db.sql
          .prepare('DELETE FROM work_operations WHERE actor = ? AND operation_id = ?')
          .run(actor, cleanOpId);
      }

      const { workId } = opts.createShell();
      this.db.sql
        .prepare(
          `INSERT INTO work_operations (actor, operation_id, request_hash, work_id, result_json, status, created_at)
           VALUES (?, ?, ?, ?, '', 'pending', ?)`,
        )
        .run(actor, cleanOpId, requestHash, workId, this.now());
      return { kind: 'reserved' as const, workId };
    });

    if (reservation.kind === 'completed') {
      const data = opts.hydrateReplay
        ? opts.hydrateReplay(reservation.data, reservation.workId)
        : reservation.data;
      return { data, replayed: true };
    }

    let execPromise!: Promise<{ workId: string; data: unknown }>;
    execPromise = (async (): Promise<{ workId: string; data: unknown }> => {
      try {
        const executed = await opts.execute(reservation.workId, {
          isRetryReconcile: reservation.kind === 'reconcile',
          ...(reservation.kind === 'reconcile' ? { previousResult: reservation.previousResult } : {}),
        });
        this.db.sql
          .prepare(
            `UPDATE work_operations
             SET work_id = ?, result_json = ?, status = 'completed'
             WHERE actor = ? AND operation_id = ?`,
          )
          .run(executed.workId, JSON.stringify(executed.data), actor, cleanOpId);
        return executed;
      } catch (err) {
        let keepReceipt = false;
        let failedData: T | undefined;
        if (opts.onFailure) {
          try {
            const outcome = await opts.onFailure(reservation.workId, err);
            keepReceipt = outcome.keepReceipt;
            failedData = outcome.data;
          } catch {
            // Preserve the original execution error while marking the receipt failed if the shell still exists.
            keepReceipt = Boolean(this.getWorkItem(reservation.workId));
          }
        }
        if (keepReceipt) {
          this.db.sql
            .prepare(
              `UPDATE work_operations
               SET work_id = ?, result_json = ?, status = 'failed'
               WHERE actor = ? AND operation_id = ?`,
            )
            .run(
              reservation.workId,
              failedData !== undefined ? JSON.stringify(failedData) : '',
              actor,
              cleanOpId,
            );
        } else {
          this.db.sql
            .prepare('DELETE FROM work_operations WHERE actor = ? AND operation_id = ?')
            .run(actor, cleanOpId);
        }
        throw err;
      } finally {
        if (this.inFlightAsyncOps.get(opKey)?.promise === execPromise) {
          this.inFlightAsyncOps.delete(opKey);
        }
      }
    })();

    this.inFlightAsyncOps.set(opKey, { requestHash, promise: execPromise });
    const executed = await execPromise;
    return { data: executed.data as T, replayed: false };
  }

  /**
   * Pre-check for async multi-step idempotent operations (e.g. 1-step `POST /api/work` + `startGoal`).
   * Throws 409 if `operationId` was already used with a different payload; returns `{ replayed: true, data }`
   * if a completed receipt exists; otherwise returns `{ replayed: false, requestHash }` without writing yet.
   */
  checkIdempotentOperation<T>(
    actor: string | undefined,
    operationId: string | undefined,
    payload: unknown,
  ): { replayed: true; data: T } | { replayed: false; requestHash?: string } {
    const cleanOpId = optionalTrimmed(operationId);
    if (!cleanOpId) return { replayed: false };
    if (cleanOpId.length > MAX_OPERATION_ID_CHARS) {
      throw new DriveError(400, `operationId must be ${MAX_OPERATION_ID_CHARS} characters or fewer.`);
    }
    const cleanActor = optionalTrimmed(actor) ?? 'owner';
    const requestHash = hashRequestPayload(payload);
    const existing = this.db.sql
      .prepare('SELECT request_hash, result_json, status FROM work_operations WHERE actor = ? AND operation_id = ?')
      .get(cleanActor, cleanOpId) as { request_hash: string; result_json: string; status?: string } | undefined;
    if (existing) {
      if (existing.request_hash !== requestHash) {
        throw new DriveError(
          409,
          `Idempotency conflict: operationId "${cleanOpId}" was already used with a different request payload.`,
        );
      }
      if ((existing.status ?? 'completed') === 'completed') {
        return { replayed: true, data: JSON.parse(existing.result_json) as T };
      }
    }
    return { replayed: false, requestHash };
  }

  /** Records the receipt for a completed async multi-step idempotent operation. */
  recordIdempotentOperation(
    actor: string | undefined,
    operationId: string | undefined,
    requestHash: string | undefined,
    workId: string,
    data: unknown,
  ): void {
    const cleanOpId = optionalTrimmed(operationId);
    if (!cleanOpId || !requestHash) return;
    const cleanActor = optionalTrimmed(actor) ?? 'owner';
    this.db.sql
      .prepare(
        `INSERT INTO work_operations (actor, operation_id, request_hash, work_id, result_json, status, created_at)
         VALUES (?, ?, ?, ?, ?, 'completed', ?)
         ON CONFLICT(actor, operation_id) DO UPDATE SET
           work_id = excluded.work_id,
           result_json = excluded.result_json,
           status = 'completed'`,
      )
      .run(cleanActor, cleanOpId, requestHash, workId, JSON.stringify(data), this.now());
  }

  /**
   * Host-only rollback for a brand-new work shell created inside a 1-step `POST /api/work` + `startGoal`
   * request that failed BEFORE any Goal, delegate thread, or builder worktree was persisted. Never exposed to agents.
   */
  rollbackUncommittedWorkShell(workId: string): boolean {
    const cleanId = optionalTrimmed(workId);
    if (!cleanId) return false;
    return this.tx(() => {
      const hasGoal = this.db.sql.prepare('SELECT 1 AS ok FROM goals WHERE work_id = ? LIMIT 1').get(cleanId) as
        | { ok?: number }
        | undefined;
      if (hasGoal?.ok === 1) return false;
      const item = this.getWorkItem(cleanId);
      if (!item) return false;
      if (item.delegateThread) return false;
      const hasBuilderLink = this.db.sql
        .prepare("SELECT 1 AS ok FROM work_links WHERE work_id = ? AND kind IN ('thread', 'worktree', 'goal') LIMIT 1")
        .get(cleanId) as { ok?: number } | undefined;
      if (hasBuilderLink?.ok === 1) return false;
      const res = this.db.sql.prepare('DELETE FROM work_items WHERE id = ?').run(cleanId);
      return Number(res.changes) > 0;
    });
  }

  listWorkItems(filter: WorkItemFilter = {}): WorkItem[] {
    const clauses: string[] = [];
    const params: Array<string | number> = [];

    if (!filter.includeArchived) {
      clauses.push('archived_at IS NULL');
    }
    const cleanSpace = optionalTrimmed(filter.spaceId);
    if (cleanSpace) {
      clauses.push('space_id = ?');
      params.push(cleanSpace);
    }
    if (filter.kind !== undefined) {
      const cleanKind = normalizeWorkKind(filter.kind);
      clauses.push("COALESCE(kind, 'task') = ?");
      params.push(cleanKind);
    }
    const cleanProject = optionalTrimmed(filter.projectKey);
    if (cleanProject) {
      clauses.push('project_key = ?');
      params.push(cleanProject);
    }
    if (filter.parentId === null) {
      clauses.push('parent_id IS NULL');
    } else if (typeof filter.parentId === 'string' && filter.parentId.trim()) {
      clauses.push('parent_id = ?');
      params.push(filter.parentId.trim());
    }
    const cleanDelegate = optionalTrimmed(filter.delegateThread);
    if (cleanDelegate) {
      clauses.push('delegate_thread = ?');
      params.push(this.resolveThreadId(cleanDelegate));
    }
    if (filter.status !== undefined) {
      const statuses = Array.isArray(filter.status) ? filter.status : [filter.status];
      if (statuses.length > 0) {
        clauses.push(`status IN (${statuses.map(() => '?').join(', ')})`);
        params.push(...statuses);
      }
    }

    const where = clauses.length > 0 ? `WHERE ${clauses.join(' AND ')}` : '';
    const rows = this.db.sql
      .prepare(`SELECT * FROM work_items ${where} ORDER BY created_at ASC, id ASC`)
      .all(...params) as unknown as WorkItemRow[];

    if (!filter.includeLinks || rows.length === 0) {
      return rows.map((r) => rowToWorkItem(r));
    }

    const ids = rows.map((r) => r.id);
    const linkRows = this.db.sql
      .prepare(`SELECT * FROM work_links WHERE work_id IN (${ids.map(() => '?').join(', ')}) ORDER BY created_at ASC`)
      .all(...ids) as unknown as WorkLinkRow[];
    const linksByWork = new Map<string, WorkLink[]>();
    for (const lr of linkRows) {
      const list = linksByWork.get(lr.work_id);
      const link = rowToLink(lr);
      if (list) list.push(link);
      else linksByWork.set(lr.work_id, [link]);
    }
    return rows.map((r) => rowToWorkItem(r, linksByWork.get(r.id) ?? []));
  }

  isWorkReady(id: string): boolean {
    const item = this.getWorkItem(id);
    if (!item) return false;
    return this.getUnmetDependencies(item).length === 0;
  }

  /**
   * Unbounded SQLite lookup of every session ID owned by a Goal or WorkItem in ANY space other than
   * `spaceId`. Used by space-filtered `GET /api/work?space=<id>` so cross-space sessions can never
   * leak `ephemeralStep` / presence into `spaceId` even when >50 Goals exist in the database.
   */
  listForeignSpaceSessionIds(spaceId: string): Set<string> {
    const out = new Set<string>();
    const goalRows = this.db.sql
      .prepare('SELECT DISTINCT session_id FROM goals WHERE space_id != ? AND session_id IS NOT NULL')
      .all(spaceId) as Array<{ session_id: string }>;
    for (const r of goalRows) {
      if (r.session_id) out.add(r.session_id);
    }
    const workRows = this.db.sql
      .prepare('SELECT DISTINCT delegate_thread FROM work_items WHERE space_id != ? AND delegate_thread IS NOT NULL')
      .all(spaceId) as Array<{ delegate_thread: string }>;
    for (const r of workRows) {
      if (r.delegate_thread) out.add(r.delegate_thread);
    }
    const linkRows = this.db.sql
      .prepare(
        `SELECT DISTINCT wl.target
         FROM work_links wl
         JOIN work_items w ON w.id = wl.work_id
         WHERE w.space_id != ? AND wl.kind = 'thread'`,
      )
      .all(spaceId) as Array<{ target: string }>;
    for (const r of linkRows) {
      if (r.target) out.add(r.target);
    }
    return out;
  }

  // ---- Mutations ------------------------------------------------------------------------

  createWorkItem(input: CreateWorkItemInput): WorkMutationResult<WorkItem> {
    if (typeof input.title !== 'string') {
      throw new DriveError(400, 'Work item title is required.');
    }
    const title = input.title.trim();
    if (!title) {
      throw new DriveError(400, 'Work item title must not be empty.');
    }
    if (title.length > MAX_WORK_TITLE_CHARS) {
      throw new DriveError(400, `Work item title must be ${MAX_WORK_TITLE_CHARS} characters or fewer.`);
    }

    let description: string | undefined;
    if (input.description !== undefined) {
      if (typeof input.description !== 'string') {
        throw new DriveError(400, 'Work item description must be a string.');
      }
      const trimmed = input.description.trim();
      if (trimmed.length > MAX_WORK_DESCRIPTION_CHARS) {
        throw new DriveError(400, `Work item description must be ${MAX_WORK_DESCRIPTION_CHARS} characters or fewer.`);
      }
      if (trimmed) description = trimmed;
    }

    const status: WorkStatus = input.status ?? 'pending';
    if (!WORK_STATUSES.includes(status)) {
      throw new DriveError(400, `Invalid work status: ${String(input.status)}`);
    }
    const kind = normalizeWorkKind(input.kind);

    const spaceId = optionalTrimmed(input.spaceId) ?? DEFAULT_SPACE_ID;
    const rawProjectKey = optionalTrimmed(input.projectKey);
    const rawCwd = optionalTrimmed(input.cwd);
    const parentId = optionalTrimmed(input.parentId);
    const creatorSession = optionalTrimmed(input.creatorSession);
    const rawDelegate = optionalTrimmed(input.delegateThread);
    const cohortId = optionalTrimmed(input.cohortId);
    const dependsOn = normalizeIdList(input.dependsOn);
    const outcomeNote = input.outcomeNote !== undefined ? capText(input.outcomeNote, MAX_WORK_NOTE_CHARS) || undefined : undefined;
    const blockedNote = input.blockedNote !== undefined ? capText(input.blockedNote, MAX_WORK_NOTE_CHARS) || undefined : undefined;
    const actor = optionalTrimmed(input.actor) ?? creatorSession ?? 'owner';

    return this.withIdempotency({
      actor,
      operationId: input.operationId,
      // Hash normalized raw caller input (never dynamically resolved thread/project) so retries replay cleanly.
      // Omit default `kind: 'task'` so pre-v27 idempotency receipts replay with 100% hash compatibility.
      payload: {
        op: 'createWorkItem',
        spaceId,
        ...(kind !== 'task' ? { kind } : {}),
        projectKey: rawProjectKey ?? null,
        cwd: rawCwd ?? null,
        parentId: parentId ?? null,
        title,
        description: description ?? null,
        status,
        creatorSession: creatorSession ?? null,
        delegateThread: rawDelegate ?? null,
        cohortId: cohortId ?? null,
        dependsOn,
        outcomeNote: outcomeNote ?? null,
        blockedNote: blockedNote ?? null,
        force: input.force === true,
      },
      run: () => {
        const projectKey = rawProjectKey ?? (rawCwd ? resolveProjectKey(rawCwd) : undefined);
        const delegateThread = rawDelegate ? this.resolveThreadId(rawDelegate) : undefined;
        const id = `work:${randomUUID().slice(0, 10)}`;
        const ts = this.now();
        if (parentId) {
          this.assertValidParent(id, parentId, kind, spaceId);
        }
        if (dependsOn.length > 0) {
          this.assertDependenciesValid(id, dependsOn, spaceId);
          if (input.force !== true) {
            this.assertDependenciesReady(title, status, dependsOn, spaceId);
          }
        }
        const shippedAt = status === 'done' ? ts : null;
        const shippedBy = status === 'done' ? actor : null;
        this.db.sql
          .prepare(
            `INSERT INTO work_items (
               id, space_id, kind, project_key, parent_id, title, description, status,
               creator_session, delegate_thread, cohort_id, depends_on_json,
               outcome_note, blocked_note, revision, shipped_at, shipped_by, archived_at,
               created_at, updated_at
             ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, NULL, ?, ?)`,
          )
          .run(
            id,
            spaceId,
            kind,
            projectKey ?? null,
            parentId ?? null,
            title,
            description ?? null,
            status,
            creatorSession ?? null,
            delegateThread ?? null,
            cohortId ?? null,
            JSON.stringify(dependsOn),
            outcomeNote ?? null,
            blockedNote ?? null,
            shippedAt,
            shippedBy,
            ts,
            ts,
          );

        if (delegateThread) {
          this.db.sql
            .prepare(
              `INSERT OR IGNORE INTO work_links (work_id, kind, target, role, version, created_by, created_at)
               VALUES (?, 'thread', ?, 'builder', NULL, ?, ?)`,
            )
            .run(id, delegateThread, actor, ts);
        }

        const created = this.getWorkItem(id, { includeLinks: true })!;
        return { workId: id, data: created };
      },
    });
  }

  updateWorkItem(id: string, patch: UpdateWorkItemPatch): WorkMutationResult<WorkItem> {
    if (patch.expectedRevision !== undefined) {
      if (!Number.isInteger(patch.expectedRevision) || patch.expectedRevision < 1) {
        throw new DriveError(400, 'expectedRevision must be a positive integer.');
      }
    }
    const actor = optionalTrimmed(patch.actor) ?? 'owner';
    const rawProjectKey =
      patch.projectKey === null
        ? null
        : patch.projectKey !== undefined
          ? optionalTrimmed(patch.projectKey) ?? null
          : undefined;
    const rawCwd = optionalTrimmed(patch.cwd);
    const rawDelegate =
      patch.delegateThread === null
        ? null
        : patch.delegateThread !== undefined
          ? optionalTrimmed(patch.delegateThread) ?? null
          : undefined;

    return this.withIdempotency({
      actor,
      operationId: patch.operationId,
      // Hash normalized raw caller input (never dynamically resolved thread/project) so retries replay cleanly.
      payload: {
        op: 'updateWorkItem',
        id,
        title: patch.title,
        description: patch.description,
        ...(patch.kind !== undefined ? { kind: patch.kind } : {}),
        projectKey: rawProjectKey,
        cwd: rawCwd,
        parentId: patch.parentId,
        status: patch.status,
        delegateThread: rawDelegate,
        cohortId: patch.cohortId,
        dependsOn: patch.dependsOn,
        outcomeNote: patch.outcomeNote,
        blockedNote: patch.blockedNote,
        shippedBy: patch.shippedBy,
        expectedRevision: patch.expectedRevision,
        force: patch.force === true,
      },
      run: () => {
        const existing = this.getWorkItem(id);
        if (!existing) {
          throw new DriveError(404, `Work item not found: ${id}`);
        }
        if (patch.expectedRevision !== undefined && existing.revision !== patch.expectedRevision) {
          throw new DriveError(
            409,
            `Work item revision conflict for ${id}: expected ${patch.expectedRevision}, current is ${existing.revision}.`,
          );
        }

        let nextTitle = existing.title;
        if (patch.title !== undefined) {
          if (typeof patch.title !== 'string') throw new DriveError(400, 'Work item title must be a string.');
          const trimmed = patch.title.trim();
          if (!trimmed) throw new DriveError(400, 'Work item title must not be empty.');
          if (trimmed.length > MAX_WORK_TITLE_CHARS) {
            throw new DriveError(400, `Work item title must be ${MAX_WORK_TITLE_CHARS} characters or fewer.`);
          }
          nextTitle = trimmed;
        }

        let nextDescription = existing.description;
        if (patch.description !== undefined) {
          if (patch.description === null) {
            nextDescription = undefined;
          } else {
            if (typeof patch.description !== 'string') throw new DriveError(400, 'Work item description must be a string.');
            const trimmed = patch.description.trim();
            if (trimmed.length > MAX_WORK_DESCRIPTION_CHARS) {
              throw new DriveError(400, `Work item description must be ${MAX_WORK_DESCRIPTION_CHARS} characters or fewer.`);
            }
            nextDescription = trimmed || undefined;
          }
        }

        const resolvedProjectKey =
          rawProjectKey !== undefined
            ? rawProjectKey
            : rawCwd
              ? resolveProjectKey(rawCwd)
              : undefined;
        const nextProjectKey = resolvedProjectKey !== undefined ? resolvedProjectKey ?? undefined : existing.projectKey;

        const nextKind: WorkKind =
          patch.kind !== undefined ? normalizeWorkKind(patch.kind) : (existing.kind ?? 'task');

        // Reject converting a Goal-linked task into a milestone (milestones are grouping containers and cannot own Goals).
        if (patch.kind !== undefined && nextKind === 'milestone' && (existing.kind ?? 'task') !== 'milestone') {
          const linkedGoal = this.db.sql
            .prepare('SELECT id FROM goals WHERE work_id = ? LIMIT 1')
            .get(id) as { id?: string } | undefined;
          const legacyGoalLink = linkedGoal?.id
            ? undefined
            : (this.db.sql
                .prepare("SELECT 1 AS ok FROM work_links WHERE work_id = ? AND kind = 'goal' LIMIT 1")
                .get(id) as { ok?: number } | undefined);
          if (linkedGoal?.id || legacyGoalLink?.ok === 1) {
            throw new DriveError(
              400,
              'Cannot convert a Goal-linked task into a milestone — milestones are grouping containers and cannot own Goals.',
            );
          }
        }

        let nextParentId = existing.parentId;
        if (patch.parentId !== undefined) {
          if (patch.parentId === null) {
            nextParentId = undefined;
          } else {
            const cleanParent = optionalTrimmed(patch.parentId);
            nextParentId = cleanParent || undefined;
          }
        }
        if ((patch.parentId !== undefined || patch.kind !== undefined) && nextParentId) {
          this.assertValidParent(id, nextParentId, nextKind, existing.spaceId);
        }

        let nextStatus = existing.status;
        if (patch.status !== undefined) {
          if (!WORK_STATUSES.includes(patch.status)) {
            throw new DriveError(400, `Invalid work status: ${String(patch.status)}`);
          }
          nextStatus = patch.status;
        }

        const resolvedDelegate =
          rawDelegate !== undefined
            ? rawDelegate === null
              ? null
              : this.resolveThreadId(rawDelegate)
            : undefined;
        const nextDelegate = resolvedDelegate !== undefined ? resolvedDelegate ?? undefined : existing.delegateThread;

        let nextCohort = existing.cohortId;
        if (patch.cohortId !== undefined) {
          nextCohort = patch.cohortId === null ? undefined : optionalTrimmed(patch.cohortId);
        }

        let nextOutcomeNote = existing.outcomeNote;
        if (patch.outcomeNote !== undefined) {
          if (patch.outcomeNote === null) {
            nextOutcomeNote = undefined;
          } else {
            if (typeof patch.outcomeNote !== 'string') throw new DriveError(400, 'Outcome note must be a string.');
            nextOutcomeNote = capText(patch.outcomeNote, MAX_WORK_NOTE_CHARS) || undefined;
          }
        }

        let nextBlockedNote = existing.blockedNote;
        if (patch.blockedNote !== undefined) {
          if (patch.blockedNote === null) {
            nextBlockedNote = undefined;
          } else {
            if (typeof patch.blockedNote !== 'string') throw new DriveError(400, 'Blocked note must be a string.');
            nextBlockedNote = capText(patch.blockedNote, MAX_WORK_NOTE_CHARS) || undefined;
          }
        }

        let nextDependsOn = existing.dependsOn;
        if (patch.dependsOn !== undefined) {
          nextDependsOn = normalizeIdList(patch.dependsOn);
          this.assertDependenciesValid(id, nextDependsOn, existing.spaceId);
        }

        if ((patch.status !== undefined || patch.dependsOn !== undefined) && patch.force !== true) {
          this.assertDependenciesReady(nextTitle, nextStatus, nextDependsOn, existing.spaceId);
        }

        const ts = this.now();
        let nextShippedAt = existing.shippedAt;
        let nextShippedBy = existing.shippedBy;
        if (nextStatus === 'done') {
          if (existing.status !== 'done') {
            nextShippedAt = ts;
            nextShippedBy =
              patch.shippedBy === null
                ? undefined
                : optionalTrimmed(patch.shippedBy) ?? actor;
          } else if (patch.shippedBy !== undefined) {
            nextShippedBy = patch.shippedBy === null ? undefined : optionalTrimmed(patch.shippedBy);
          }
        } else if (patch.status !== undefined) {
          nextShippedAt = undefined;
          nextShippedBy = undefined;
        }

        const res = this.db.sql
          .prepare(
            `UPDATE work_items
             SET title = ?, description = ?, kind = ?, project_key = ?, parent_id = ?, status = ?,
                 delegate_thread = ?, cohort_id = ?, depends_on_json = ?, outcome_note = ?,
                 blocked_note = ?, shipped_at = ?, shipped_by = ?,
                 revision = revision + 1, updated_at = ?
             WHERE id = ? AND revision = ?`,
          )
          .run(
            nextTitle,
            nextDescription ?? null,
            nextKind,
            nextProjectKey ?? null,
            nextParentId ?? null,
            nextStatus,
            nextDelegate ?? null,
            nextCohort ?? null,
            JSON.stringify(nextDependsOn),
            nextOutcomeNote ?? null,
            nextBlockedNote ?? null,
            nextShippedAt ?? null,
            nextShippedBy ?? null,
            ts,
            id,
            existing.revision,
          );
        if (Number(res.changes) === 0) {
          throw new DriveError(409, `Work item revision conflict for ${id}.`);
        }

        if (nextDelegate && nextDelegate !== existing.delegateThread) {
          this.db.sql
            .prepare(
              `INSERT OR IGNORE INTO work_links (work_id, kind, target, role, version, created_by, created_at)
               VALUES (?, 'thread', ?, 'builder', NULL, ?, ?)`,
            )
            .run(id, nextDelegate, actor, ts);
        }

        const updated = this.getWorkItem(id, { includeLinks: true })!;
        return { workId: id, data: updated };
      },
    });
  }

  archiveWorkItem(
    id: string,
    opts?: { expectedRevision?: number; actor?: string; operationId?: string },
  ): WorkMutationResult<WorkItem> {
    if (opts?.expectedRevision !== undefined && (!Number.isInteger(opts.expectedRevision) || opts.expectedRevision < 1)) {
      throw new DriveError(400, 'expectedRevision must be a positive integer.');
    }
    const actor = optionalTrimmed(opts?.actor) ?? 'owner';
    return this.withIdempotency({
      actor,
      operationId: opts?.operationId,
      payload: { op: 'archiveWorkItem', id, expectedRevision: opts?.expectedRevision },
      run: () => {
        const existing = this.getWorkItem(id);
        if (!existing) throw new DriveError(404, `Work item not found: ${id}`);
        if (opts?.expectedRevision !== undefined && existing.revision !== opts.expectedRevision) {
          throw new DriveError(
            409,
            `Work item revision conflict for ${id}: expected ${opts.expectedRevision}, current is ${existing.revision}.`,
          );
        }
        const ts = this.now();
        const res = this.db.sql
          .prepare('UPDATE work_items SET archived_at = ?, revision = revision + 1, updated_at = ? WHERE id = ? AND revision = ?')
          .run(ts, ts, id, existing.revision);
        if (Number(res.changes) === 0) {
          throw new DriveError(409, `Work item revision conflict for ${id}.`);
        }
        return { workId: id, data: this.getWorkItem(id, { includeLinks: true })! };
      },
    });
  }

  unarchiveWorkItem(
    id: string,
    opts?: { expectedRevision?: number; actor?: string; operationId?: string },
  ): WorkMutationResult<WorkItem> {
    if (opts?.expectedRevision !== undefined && (!Number.isInteger(opts.expectedRevision) || opts.expectedRevision < 1)) {
      throw new DriveError(400, 'expectedRevision must be a positive integer.');
    }
    const actor = optionalTrimmed(opts?.actor) ?? 'owner';
    return this.withIdempotency({
      actor,
      operationId: opts?.operationId,
      payload: { op: 'unarchiveWorkItem', id, expectedRevision: opts?.expectedRevision },
      run: () => {
        const existing = this.getWorkItem(id);
        if (!existing) throw new DriveError(404, `Work item not found: ${id}`);
        if (opts?.expectedRevision !== undefined && existing.revision !== opts.expectedRevision) {
          throw new DriveError(
            409,
            `Work item revision conflict for ${id}: expected ${opts.expectedRevision}, current is ${existing.revision}.`,
          );
        }
        const ts = this.now();
        const res = this.db.sql
          .prepare('UPDATE work_items SET archived_at = NULL, revision = revision + 1, updated_at = ? WHERE id = ? AND revision = ?')
          .run(ts, id, existing.revision);
        if (Number(res.changes) === 0) {
          throw new DriveError(409, `Work item revision conflict for ${id}.`);
        }
        return { workId: id, data: this.getWorkItem(id, { includeLinks: true })! };
      },
    });
  }

  /**
   * Quiet auto-archive sweep: sets `archived_at` on terminal (`done` / `canceled`) items older than `maxAgeMs`
   * without deleting history or links.
   */
  archiveStaleTerminalItems(maxAgeMs = DEFAULT_WORK_AUTO_ARCHIVE_MS): string[] {
    const ts = this.now();
    const cutoff = ts - Math.max(0, maxAgeMs);
    return this.tx(() => {
      const stale = this.db.sql
        .prepare(
          `SELECT id FROM work_items
           WHERE archived_at IS NULL
             AND status IN ('done', 'canceled')
             AND COALESCE(shipped_at, updated_at) <= ?`,
        )
        .all(cutoff) as Array<{ id: string }>;
      if (stale.length === 0) return [];
      const stmt = this.db.sql.prepare(
        'UPDATE work_items SET archived_at = ?, revision = revision + 1 WHERE id = ? AND archived_at IS NULL',
      );
      const archived: string[] = [];
      for (const row of stale) {
        const res = stmt.run(ts, row.id);
        if (Number(res.changes) > 0) archived.push(row.id);
      }
      return archived;
    });
  }

  // ---- Pre-Launch Atomic Reservation & Unified Goal Lifecycle Policy --------------------

  /** Resolves all unfinished (`status !== 'done'`) persisted dependencies for a work item or dependency ID list (including legacy cross-space rows). */
  getUnmetDependencies(
    workOrDependsOn: string | Pick<WorkItem, 'dependsOn' | 'spaceId'> | readonly string[],
    _spaceId?: string,
  ): Array<{ id: string; title: string; status: WorkStatus; archived: boolean }> {
    let depIds: readonly string[];
    if (typeof workOrDependsOn === 'string') {
      const item = this.getWorkItem(workOrDependsOn);
      depIds = item?.dependsOn ?? [];
    } else if ('dependsOn' in workOrDependsOn) {
      depIds = workOrDependsOn.dependsOn;
    } else {
      depIds = workOrDependsOn;
    }
    const unmet: Array<{ id: string; title: string; status: WorkStatus; archived: boolean }> = [];
    for (const depId of depIds) {
      const dep = this.getWorkItem(depId);
      if (!dep || dep.status !== 'done') {
        unmet.push({
          id: depId,
          title: dep?.title ?? depId,
          status: dep?.status ?? 'pending',
          archived: dep?.archivedAt != null,
        });
      }
    }
    return unmet;
  }

  /**
   * Central ledger dependency gate enforced before spawning, attaching, resuming, or completing Goals.
   * Rejects with HTTP 409 whenever any `dependsOn` work item is not `'done'`.
   */
  assertDependenciesMetForGoal(
    workOrId: string | Pick<WorkItem, 'id' | 'title' | 'dependsOn' | 'spaceId' | 'kind'>,
    action: 'start' | 'resume' | 'complete' = 'start',
  ): void {
    const item = typeof workOrId === 'string' ? this.getWorkItem(workOrId) : workOrId;
    if (!item) return;
    if (item.kind === 'milestone') {
      throw new DriveError(
        400,
        'Milestones are grouping containers and cannot launch or run a Goal — start a Goal on a child task instead.',
      );
    }
    if (item.dependsOn.length === 0) return;
    const unmet = this.getUnmetDependencies(item);
    if (unmet.length === 0) return;
    const labels = unmet.map((u) => (u.title && u.title !== u.id ? `${u.title} (${u.id})` : u.id));
    const verb = action === 'resume' ? 'resume' : action === 'complete' ? 'complete' : 'start';
    throw new DriveError(
      409,
      `Cannot ${verb} Goal while waiting on unfinished dependencies: ${labels.join(', ')}.`,
    );
  }

  /**
   * Ledger-owned attachment and promotion of a work item when a Goal is created on a session.
   * Enforces archived/canceled/delegate-ownership/unmet-dependency invariants inside the caller's transaction.
   */
  attachGoalToWorkItem(opts: {
    workId: string;
    threadId: string;
    projectKey?: string;
    ts?: number;
  }): WorkItem {
    const cleanWorkId = optionalTrimmed(opts.workId);
    if (!cleanWorkId) throw new DriveError(400, 'workId is required.');
    const ts = opts.ts ?? this.now();
    return this.tx(() => {
      const existingWork = this.getWorkItem(cleanWorkId);
      if (!existingWork) throw new DriveError(404, `Work item not found: ${cleanWorkId}`);
      if (existingWork.kind === 'milestone') {
        throw new DriveError(
          400,
          'Milestones are grouping containers and cannot launch a Goal — start a Goal on a child task instead.',
        );
      }
      if (existingWork.archivedAt != null) throw new DriveError(409, `Work item ${cleanWorkId} is archived.`);
      if (existingWork.status === 'canceled') throw new DriveError(409, `Work item ${cleanWorkId} is canceled.`);
      if (
        existingWork.status === 'blocked' &&
        existingWork.delegateThread &&
        existingWork.delegateThread !== opts.threadId
      ) {
        throw new DriveError(
          409,
          `Work item ${cleanWorkId} is blocked on thread ${existingWork.delegateThread}; release or reclaim it before launching a Goal on a different session.`,
        );
      }
      this.assertDependenciesMetForGoal(existingWork, 'start');

      this.db.sql
        .prepare(
          `UPDATE work_items
           SET status = CASE WHEN status IN ('pending', 'blocked', 'review') THEN 'active' ELSE status END,
               blocked_note = NULL,
               delegate_thread = COALESCE(delegate_thread, ?),
               project_key = COALESCE(project_key, ?),
               revision = revision + 1,
               updated_at = ?
           WHERE id = ?`,
        )
        .run(opts.threadId, opts.projectKey ?? null, ts, existingWork.id);
      return this.getWorkItem(existingWork.id, { includeLinks: true })!;
    });
  }

  /**
   * Ledger-owned synchronization when a linked Goal transitions state.
   * Enforces unmet-dependency invariants centrally so Goal completion or activation can NEVER
   * advance a dependency-blocked work item to `active`, `review`, or `done`.
   */
  syncWorkForGoalTransition(opts: {
    workId: string;
    goalStatus: GoalStatus;
    verified: boolean;
    hasUnlandedWorktree: boolean;
    summary?: string;
    pauseReason?: string;
    ts?: number;
  }): void {
    const workItem = this.getWorkItem(opts.workId, { includeLinks: true });
    if (!workItem || workItem.archivedAt != null || workItem.status === 'canceled') return;
    const ts = opts.ts ?? this.now();
    const unmet = this.getUnmetDependencies(workItem);

    if (opts.goalStatus === 'met') {
      const note = opts.summary
        ? opts.summary.replace(/\s+/g, ' ').trim().slice(0, MAX_WORK_NOTE_CHARS)
        : workItem.outcomeNote;
      if (unmet.length > 0) {
        const reason = `Waiting on unfinished dependencies: ${unmet.map((u) => u.title).join(', ')}`.slice(
          0,
          MAX_WORK_NOTE_CHARS,
        );
        this.db.sql
          .prepare(
            `UPDATE work_items
             SET status = 'blocked', outcome_note = ?, blocked_note = ?,
                 launch_attempt_id = NULL, reserved_at = NULL,
                 revision = revision + 1, updated_at = ?
             WHERE id = ? AND status NOT IN ('done', 'canceled')`,
          )
          .run(note ?? null, reason, ts, opts.workId);
        return;
      }

      if (opts.verified && !opts.hasUnlandedWorktree) {
        // Verified Goal with NO unlanded worktree -> done (shipped_by = 'verified_goal').
        this.db.sql
          .prepare(
            `UPDATE work_items
             SET status = 'done', outcome_note = ?, blocked_note = NULL,
                 shipped_at = COALESCE(shipped_at, ?), shipped_by = 'verified_goal',
                 launch_attempt_id = NULL, reserved_at = NULL,
                 revision = revision + 1, updated_at = ?
             WHERE id = ? AND status NOT IN ('done', 'canceled')`,
          )
          .run(note ?? null, ts, ts, opts.workId);
      } else if (workItem.status !== 'done') {
        // Verified Goal WITH unlanded worktree OR unverified Goal -> 'review' (NEVER auto-mark 'done'!).
        this.db.sql
          .prepare(
            `UPDATE work_items
             SET status = 'review', outcome_note = ?, blocked_note = NULL,
                 launch_attempt_id = NULL, reserved_at = NULL,
                 revision = revision + 1, updated_at = ?
             WHERE id = ? AND status NOT IN ('done', 'canceled')`,
          )
          .run(note ?? null, ts, opts.workId);
      }
      return;
    }

    if (opts.goalStatus === 'needs_human' || opts.goalStatus === 'exhausted' || opts.goalStatus === 'paused') {
      if (workItem.status === 'active' || workItem.status === 'pending') {
        const reason = (opts.pauseReason || opts.summary || `Goal ${opts.goalStatus.replace(/_/g, ' ')}`)
          .replace(/\s+/g, ' ')
          .trim()
          .slice(0, MAX_WORK_NOTE_CHARS);
        this.db.sql
          .prepare(
            `UPDATE work_items
             SET status = 'blocked', blocked_note = ?,
                 revision = revision + 1, updated_at = ?
             WHERE id = ? AND status IN ('active', 'pending')`,
          )
          .run(reason || null, ts, opts.workId);
      }
      return;
    }

    if (opts.goalStatus === 'active' || opts.goalStatus === 'verifying') {
      if (unmet.length > 0) return;
      if (workItem.status === 'blocked' || workItem.status === 'pending') {
        this.db.sql
          .prepare(
            `UPDATE work_items
             SET status = 'active', blocked_note = NULL,
                 revision = revision + 1, updated_at = ?
             WHERE id = ? AND status IN ('blocked', 'pending')`,
          )
          .run(ts, opts.workId);
      }
    }
  }

  /**
   * Atomically reserves a work item BEFORE `start_session` creates a worktree or runner,
   * preventing two concurrent workers from ever claiming the same work item.
   */
  reserveForLaunch(
    workId: string,
    attemptId: string,
    opts?: { callerThread?: string },
  ): WorkItem {
    const cleanWorkId = optionalTrimmed(workId);
    const cleanAttempt = optionalTrimmed(attemptId);
    if (!cleanWorkId) throw new DriveError(400, 'workId is required.');
    if (!cleanAttempt) throw new DriveError(400, 'attemptId is required.');
    const callerThread = opts?.callerThread ? this.resolveThreadId(opts.callerThread) : undefined;

    return this.tx(() => {
      const existing = this.getWorkItem(cleanWorkId);
      if (!existing) {
        throw new DriveError(404, `Work item not found: ${cleanWorkId}`);
      }
      if (existing.kind === 'milestone') {
        throw new DriveError(
          400,
          'Milestones are grouping containers and cannot launch a Goal — start a Goal on a child task instead.',
        );
      }
      if (existing.archivedAt != null) {
        throw new DriveError(409, `Work item ${cleanWorkId} is archived and cannot be launched.`);
      }
      if (existing.status === 'done' || existing.status === 'canceled') {
        throw new DriveError(409, `Work item ${cleanWorkId} is already ${existing.status}.`);
      }
      if (existing.launchAttemptId) {
        if (existing.launchAttemptId === cleanAttempt) {
          return this.getWorkItem(cleanWorkId, { includeLinks: true })!;
        }
        throw new DriveError(
          409,
          `Work item ${cleanWorkId} is already reserved by an in-flight launch.`,
        );
      }
      if (
        existing.delegateThread &&
        (!callerThread || existing.delegateThread !== callerThread) &&
        (existing.status === 'active' || existing.status === 'review' || existing.status === 'blocked')
      ) {
        throw new DriveError(
          409,
          `Work item ${cleanWorkId} is already claimed by thread ${existing.delegateThread}.`,
        );
      }
      if (existing.dependsOn.length > 0) {
        this.assertDependenciesMetForGoal(existing, 'start');
      }

      const ts = this.now();
      const res = this.db.sql
        .prepare(
          `UPDATE work_items
           SET launch_attempt_id = ?, reserved_at = ?, updated_at = ?
           WHERE id = ? AND launch_attempt_id IS NULL`,
        )
        .run(cleanAttempt, ts, ts, cleanWorkId);
      if (Number(res.changes) === 0) {
        throw new DriveError(409, `Work item ${cleanWorkId} is already reserved by another launch.`);
      }
      return this.getWorkItem(cleanWorkId, { includeLinks: true })!;
    });
  }

  /**
   * Commits a pre-launch reservation once the worker session has materialized, binding `delegate_thread`,
   * optional `worktree` & `cohortId`, transitioning `pending -> active` when dependencies are met,
   * and clearing `launch_attempt_id`.
   */
  commitLaunchReservation(
    workId: string,
    attemptId: string,
    childSession: string,
    opts?: { worktreePath?: string; cohortId?: string; actor?: string },
  ): WorkItem | undefined {
    const cleanWorkId = optionalTrimmed(workId);
    const cleanAttempt = optionalTrimmed(attemptId);
    const cleanChild = optionalTrimmed(childSession);
    if (!cleanWorkId || !cleanChild) return undefined;
    const delegateThread = this.resolveThreadId(cleanChild);
    const actor = optionalTrimmed(opts?.actor) ?? delegateThread;

    return this.tx(() => {
      const existing = this.getWorkItem(cleanWorkId);
      if (!existing) return undefined;
      if (existing.launchAttemptId && cleanAttempt && existing.launchAttemptId !== cleanAttempt) {
        throw new DriveError(409, `Work item ${cleanWorkId} is reserved by a different launch attempt.`);
      }

      let nextStatus = existing.status;
      if (existing.status === 'pending' || existing.status === 'blocked') {
        const ready = existing.dependsOn.every((depId) => {
          const dep = this.getWorkItem(depId);
          return dep?.status === 'done';
        });
        if (ready) nextStatus = 'active';
      }

      const ts = this.now();
      const cleanWt = optionalTrimmed(opts?.worktreePath);
      const nextProjectKey = existing.projectKey ?? (cleanWt ? resolveProjectKey(cleanWt) : undefined);
      const nextCohort = existing.cohortId ?? optionalTrimmed(opts?.cohortId);

      this.db.sql
        .prepare(
          `UPDATE work_items
           SET delegate_thread = ?, status = ?, blocked_note = CASE WHEN ? = 'active' THEN NULL ELSE blocked_note END,
               project_key = ?, cohort_id = ?,
               launch_attempt_id = NULL, reserved_at = NULL,
               revision = revision + 1, updated_at = ?
           WHERE id = ?`,
        )
        .run(delegateThread, nextStatus, nextStatus, nextProjectKey ?? null, nextCohort ?? null, ts, cleanWorkId);

      this.db.sql
        .prepare(
          `INSERT OR IGNORE INTO work_links (work_id, kind, target, role, version, created_by, created_at)
           VALUES (?, 'thread', ?, 'builder', NULL, ?, ?)`,
        )
        .run(cleanWorkId, delegateThread, actor, ts);

      if (cleanWt) {
        this.db.sql
          .prepare(
            `INSERT OR IGNORE INTO work_links (work_id, kind, target, role, version, created_by, created_at)
             VALUES (?, 'worktree', ?, 'builder', NULL, ?, ?)`,
          )
          .run(cleanWorkId, resolveWorktreeRootSync(cleanWt), actor, ts);
      }

      return this.getWorkItem(cleanWorkId, { includeLinks: true })!;
    });
  }

  /** Unwinds a pre-launch reservation on launch failure or cancellation. */
  releaseLaunchReservation(workId: string, attemptId: string): boolean {
    const cleanWorkId = optionalTrimmed(workId);
    const cleanAttempt = optionalTrimmed(attemptId);
    if (!cleanWorkId || !cleanAttempt) return false;
    const res = this.db.sql
      .prepare('UPDATE work_items SET launch_attempt_id = NULL, reserved_at = NULL WHERE id = ? AND launch_attempt_id = ?')
      .run(cleanWorkId, cleanAttempt);
    return Number(res.changes) > 0;
  }

  /**
   * Reaps orphaned pre-launch reservations on host startup when `start_session` never materialized a
   * running session. Returns the IDs of all reaped work items.
   */
  reapOrphanedReservations(isAttemptLive?: (attemptId: string, item: WorkItem) => boolean): string[] {
    return this.tx(() => {
      const rows = this.db.sql
        .prepare('SELECT * FROM work_items WHERE launch_attempt_id IS NOT NULL')
        .all() as unknown as WorkItemRow[];
      if (rows.length === 0) return [];
      const reaped: string[] = [];
      const clearStmt = this.db.sql.prepare(
        'UPDATE work_items SET launch_attempt_id = NULL, reserved_at = NULL WHERE id = ? AND launch_attempt_id = ?',
      );
      for (const row of rows) {
        const item = rowToWorkItem(row);
        const attemptId = row.launch_attempt_id!;
        if (isAttemptLive && isAttemptLive(attemptId, item)) continue;
        const res = clearStmt.run(row.id, attemptId);
        if (Number(res.changes) > 0) reaped.push(row.id);
      }
      return reaped;
    });
  }

  /**
   * Refreshes activity timestamp on work items linked to a freshly settled cohort so settled cohorts
   * never trigger false `task_stalled` alerts.
   */
  touchActivityForCohort(cohortId: string, parentSession?: string): string[] {
    const cleanCohort = optionalTrimmed(cohortId);
    if (!cleanCohort) return [];
    const parentThread = parentSession ? this.resolveThreadId(parentSession) : undefined;
    const ts = this.now();
    return this.tx(() => {
      const rows = (
        parentThread
          ? this.db.sql
              .prepare(
                `SELECT id FROM work_items
                 WHERE archived_at IS NULL
                   AND status IN ('active', 'blocked')
                   AND (cohort_id = ? OR delegate_thread = ?)`,
              )
              .all(cleanCohort, parentThread)
          : this.db.sql
              .prepare(
                `SELECT id FROM work_items
                 WHERE archived_at IS NULL
                   AND status IN ('active', 'blocked')
                   AND cohort_id = ?`,
              )
              .all(cleanCohort)
      ) as Array<{ id: string }>;
      const stmt = this.db.sql.prepare('UPDATE work_items SET updated_at = ? WHERE id = ?');
      const ids: string[] = [];
      for (const r of rows) {
        stmt.run(ts, r.id);
        ids.push(r.id);
      }
      return ids;
    });
  }

  /**
   * Zero-ceremony auto-creation: ensures an open `work_item` exists for a committed thread
   * (Goal, isolated worktree, or parallel cohort fan-out >= 2 workers). Never called for casual chats.
   */
  ensureAutoWorkForThread(input: {
    rootSessionId: string;
    title: string;
    cwd?: string;
    spaceId?: string;
    cohortId?: string;
    worktreePath?: string;
    childSessionId?: string;
    actor?: string;
  }): WorkItem {
    const rootThread = this.resolveThreadId(input.rootSessionId);
    const actor = optionalTrimmed(input.actor) ?? rootThread;
    return this.tx(() => {
      const existingIds = this.findWorkIdsForSession(rootThread);
      let workItem = existingIds.length > 0 ? this.getWorkItem(existingIds[0]!) : undefined;
      const ts = this.now();
      const projectKey = input.cwd ? resolveProjectKey(input.cwd) : input.worktreePath ? resolveProjectKey(input.worktreePath) : undefined;

      if (!workItem) {
        const cleanTitle = capText(input.title || 'Untitled work', MAX_WORK_TITLE_CHARS) || 'Untitled work';
        const created = this.createWorkItem({
          spaceId: input.spaceId ?? DEFAULT_SPACE_ID,
          projectKey,
          title: cleanTitle,
          status: 'active',
          creatorSession: input.rootSessionId,
          delegateThread: rootThread,
          cohortId: input.cohortId,
          actor,
        });
        workItem = created.data;
      } else if (
        (input.cohortId && !workItem.cohortId) ||
        (projectKey && !workItem.projectKey)
      ) {
        this.db.sql
          .prepare(
            `UPDATE work_items
             SET cohort_id = COALESCE(cohort_id, ?),
                 project_key = COALESCE(project_key, ?),
                 updated_at = ?
             WHERE id = ?`,
          )
          .run(input.cohortId ?? null, projectKey ?? null, ts, workItem.id);
      }

      if (input.childSessionId) {
        const childThread = this.resolveThreadId(input.childSessionId);
        this.db.sql
          .prepare(
            `INSERT OR IGNORE INTO work_links (work_id, kind, target, role, version, created_by, created_at)
             VALUES (?, 'thread', ?, 'builder', NULL, ?, ?)`,
          )
          .run(workItem.id, childThread, actor, ts);
      }
      if (input.worktreePath) {
        this.db.sql
          .prepare(
            `INSERT OR IGNORE INTO work_links (work_id, kind, target, role, version, created_by, created_at)
             VALUES (?, 'worktree', ?, 'builder', NULL, ?, ?)`,
          )
          .run(workItem.id, resolveWorktreeRootSync(input.worktreePath), actor, ts);
      }

      return this.getWorkItem(workItem.id, { includeLinks: true })!;
    });
  }

  /**
   * Host landing receipt (`finishFastForward`): records durable landing proof link (`role = 'outcome'`,
   * `version = landedOid`) + outcome note on all linked non-canceled work items.
   * ONLY transitions a work item to `'done'` (`shipped_by = 'human_land'`) once EVERY linked builder
   * worktree on that item has been landed at its current HEAD OID (`!hasUnlandedWorktree(wid)`).
   */
  recordLandingReceipt(input: {
    sessionId?: string;
    worktreePath: string;
    sourceBranch: string;
    baseBranch: string;
    landedOid: string;
    commitsLanded: number;
    actor?: string;
  }): WorkItem[] {
    const rawActor = optionalTrimmed(input.actor);
    const receiptCreator = rawActor ? `${HOST_LANDING_RECEIPT_PREFIX}:${rawActor}` : HOST_LANDING_RECEIPT_PREFIX;
    const wtRoot = resolveWorktreeRootSync(input.worktreePath);
    const shortOid = input.landedOid.slice(0, 12);
    const note = capText(
      `Landed ${input.commitsLanded} commit${input.commitsLanded === 1 ? '' : 's'} from ${input.sourceBranch} onto ${input.baseBranch} (${shortOid}).`,
      MAX_WORK_NOTE_CHARS,
    );

    return this.tx(() => {
      // Include terminal items too so subsequent worktree landings still update their durable receipt.
      const candidateIds = new Set<string>([
        ...(input.sessionId ? this.findWorkIdsForSession(input.sessionId, { includeTerminal: true }) : []),
        ...this.findWorkIdsForWorktree(input.worktreePath, { includeTerminal: true }),
      ]);
      if (candidateIds.size === 0) return [];

      const ts = this.now();
      const updated: WorkItem[] = [];
      for (const wid of candidateIds) {
        const item = this.getWorkItem(wid);
        if (!item || item.archivedAt != null || item.status === 'canceled') continue;

        this.db.sql
          .prepare(
            `INSERT INTO work_links (work_id, kind, target, role, version, created_by, created_at)
             VALUES (?, 'worktree', ?, 'outcome', ?, ?, ?)
             ON CONFLICT(work_id, kind, target, role) DO UPDATE SET
               version = excluded.version,
               created_by = excluded.created_by,
               created_at = excluded.created_at`,
          )
          .run(wid, wtRoot, input.landedOid, receiptCreator, ts);

        const mergedNote = item.outcomeNote && !item.outcomeNote.includes(shortOid)
          ? capText(`${item.outcomeNote} · ${note}`, MAX_WORK_NOTE_CHARS)
          : note;

        const stillUnlanded = this.hasUnlandedWorktree(wid);
        const unmet = this.getUnmetDependencies(item);
        if (unmet.length > 0) {
          // Commits landed in git and the outcome receipt is recorded, but unfinished dependencies
          // forbid advancing the work item to `done` or `review` — keep it `blocked`!
          const blockedReason = capText(
            `Landed commits, but waiting on unfinished dependencies: ${unmet.map((u) => u.title).join(', ')}`,
            MAX_WORK_NOTE_CHARS,
          );
          this.db.sql
            .prepare(
              `UPDATE work_items
               SET status = 'blocked', outcome_note = ?, blocked_note = ?,
                   shipped_at = NULL, shipped_by = NULL,
                   launch_attempt_id = NULL, reserved_at = NULL,
                   revision = revision + 1, updated_at = ?
               WHERE id = ?`,
            )
            .run(mergedNote, blockedReason, ts, wid);
        } else if (!stillUnlanded) {
          this.db.sql
            .prepare(
              `UPDATE work_items
               SET status = 'done', outcome_note = ?, blocked_note = NULL,
                   shipped_at = COALESCE(shipped_at, ?), shipped_by = 'human_land',
                   launch_attempt_id = NULL, reserved_at = NULL,
                   revision = revision + 1, updated_at = ?
               WHERE id = ?`,
            )
            .run(mergedNote, ts, ts, wid);
        } else {
          // Sibling worktrees remain unlanded: record landing receipt + note and keep at 'review' (never 'done'!).
          const nextStatus: WorkStatus = item.status === 'done' || item.status === 'active' ? 'review' : item.status;
          this.db.sql
            .prepare(
              `UPDATE work_items
               SET status = ?, outcome_note = ?, blocked_note = NULL,
                   shipped_at = NULL, shipped_by = NULL,
                   revision = revision + 1, updated_at = ?
               WHERE id = ?`,
            )
            .run(nextStatus, mergedNote, ts, wid);
        }

        updated.push(this.getWorkItem(wid, { includeLinks: true })!);
      }
      return updated;
    });
  }

  // ---- Scoped Agent Operations (Mandatory expectedRevision + operationId) ----------------

  private requirePositiveIntRevision(expectedRevision: unknown): number {
    if (typeof expectedRevision !== 'number' || !Number.isInteger(expectedRevision) || expectedRevision < 1) {
      throw new DriveError(400, 'expectedRevision is required and must be a positive integer.');
    }
    return expectedRevision;
  }

  private requireOperationId(operationId: unknown): string {
    const clean = optionalTrimmed(typeof operationId === 'string' ? operationId : undefined);
    if (!clean) {
      throw new DriveError(400, 'operationId is required for mutating work operations.');
    }
    if (clean.length > MAX_OPERATION_ID_CHARS) {
      throw new DriveError(400, `operationId must be ${MAX_OPERATION_ID_CHARS} characters or fewer.`);
    }
    return clean;
  }

  agentCreateChild(input: {
    parentId: string;
    title: string;
    description?: string;
    kind?: WorkKind;
    dependsOn?: string[];
    cwd?: string;
    expectedRevision: number;
    operationId: string;
    actor: string;
    creatorSession: string;
    assertAuthorized?: (parent: WorkItem) => void;
  }): WorkMutationResult<WorkItem> {
    const parentId = optionalTrimmed(input.parentId);
    if (!parentId) throw new DriveError(400, 'parentId is required for create_child.');
    const expectedRevision = this.requirePositiveIntRevision(input.expectedRevision);
    const operationId = this.requireOperationId(input.operationId);
    if (typeof input.title !== 'string' || !input.title.trim()) {
      throw new DriveError(400, 'Work item title is required.');
    }
    const title = input.title.trim();
    if (title.length > MAX_WORK_TITLE_CHARS) {
      throw new DriveError(400, `Work item title must be ${MAX_WORK_TITLE_CHARS} characters or fewer.`);
    }
    const kind = normalizeWorkKind(input.kind);
    let description: string | undefined;
    if (input.description !== undefined) {
      if (typeof input.description !== 'string') throw new DriveError(400, 'Work item description must be a string.');
      const trimmed = input.description.trim();
      if (trimmed.length > MAX_WORK_DESCRIPTION_CHARS) {
        throw new DriveError(400, `Work item description must be ${MAX_WORK_DESCRIPTION_CHARS} characters or fewer.`);
      }
      if (trimmed) description = trimmed;
    }
    const dependsOn = normalizeIdList(input.dependsOn);
    const actor = optionalTrimmed(input.actor) ?? 'agent';

    return this.withIdempotency({
      actor,
      operationId,
      // Omit default `kind: 'task'` so pre-v27 `agentCreateChild` receipts replay with 100% hash compatibility.
      payload: {
        op: 'agentCreateChild',
        parentId,
        ...(kind !== 'task' ? { kind } : {}),
        title,
        description: description ?? null,
        dependsOn,
        expectedRevision,
      },
      run: () => {
        const parent = this.getWorkItem(parentId, { includeLinks: true });
        if (!parent) throw new DriveError(404, `Parent work item not found: ${parentId}`);
        input.assertAuthorized?.(parent);
        if (parent.archivedAt != null) throw new DriveError(409, `Parent work item ${parentId} is archived.`);
        if (parent.status === 'done' || parent.status === 'canceled') {
          throw new DriveError(409, `Cannot add sub-items to ${parent.status} work item ${parentId}.`);
        }
        if (parent.revision !== expectedRevision) {
          throw new DriveError(
            409,
            `Work item revision conflict for ${parentId}: expected ${expectedRevision}, current is ${parent.revision}.`,
          );
        }
        const id = `work:${randomUUID().slice(0, 10)}`;
        this.assertValidParent(id, parentId, kind, parent.spaceId);
        if (dependsOn.length > 0) {
          this.assertDependenciesValid(id, dependsOn, parent.spaceId);
        }
        const projectKey = parent.projectKey ?? (input.cwd ? resolveProjectKey(input.cwd) : undefined);
        const ts = this.now();

        const bumped = this.db.sql
          .prepare('UPDATE work_items SET revision = revision + 1, updated_at = ? WHERE id = ? AND revision = ?')
          .run(ts, parentId, expectedRevision);
        if (Number(bumped.changes) === 0) {
          throw new DriveError(409, `Work item revision conflict for ${parentId}.`);
        }

        this.db.sql
          .prepare(
            `INSERT INTO work_items (
               id, space_id, kind, project_key, parent_id, title, description, status,
               creator_session, delegate_thread, cohort_id, depends_on_json,
               outcome_note, blocked_note, revision, shipped_at, shipped_by, archived_at,
               created_at, updated_at
             ) VALUES (?, ?, ?, ?, ?, ?, ?, 'pending', ?, NULL, ?, ?, NULL, NULL, 1, NULL, NULL, NULL, ?, ?)`,
          )
          .run(
            id,
            parent.spaceId,
            kind,
            projectKey ?? null,
            parentId,
            title,
            description ?? null,
            input.creatorSession,
            parent.cohortId ?? null,
            JSON.stringify(dependsOn),
            ts,
            ts,
          );

        return { workId: id, data: this.getWorkItem(id, { includeLinks: true })! };
      },
    });
  }

  agentClaim(input: {
    id: string;
    expectedRevision: number;
    operationId: string;
    actor: string;
    callerThread: string;
    allowedExistingDelegates?: Set<string>;
    assertAuthorized?: (existing: WorkItem) => void;
  }): WorkMutationResult<WorkItem> {
    const id = optionalTrimmed(input.id);
    if (!id) throw new DriveError(400, 'Work item id is required.');
    const expectedRevision = this.requirePositiveIntRevision(input.expectedRevision);
    const operationId = this.requireOperationId(input.operationId);
    const callerThread = this.resolveThreadId(input.callerThread);
    const actor = optionalTrimmed(input.actor) ?? callerThread;

    return this.withIdempotency({
      actor,
      operationId,
      payload: { op: 'agentClaim', id, expectedRevision, callerThread },
      run: () => {
        const existing = this.getWorkItem(id, { includeLinks: true });
        if (!existing) throw new DriveError(404, `Work item not found: ${id}`);
        input.assertAuthorized?.(existing);
        if (existing.archivedAt != null) throw new DriveError(409, `Work item ${id} is archived.`);
        if (existing.status === 'done' || existing.status === 'canceled' || existing.status === 'review') {
          throw new DriveError(409, `Work item ${id} cannot be claimed in status ${existing.status}.`);
        }
        if (existing.revision !== expectedRevision) {
          throw new DriveError(
            409,
            `Work item revision conflict for ${id}: expected ${expectedRevision}, current is ${existing.revision}.`,
          );
        }
        if (existing.launchAttemptId) {
          throw new DriveError(409, `Work item ${id} is currently reserved by an in-flight launch.`);
        }
        if (
          existing.delegateThread &&
          existing.delegateThread !== callerThread &&
          !input.allowedExistingDelegates?.has(existing.delegateThread)
        ) {
          throw new DriveError(403, `Work item ${id} is already owned by another thread (${existing.delegateThread}).`);
        }
        if (existing.dependsOn.length > 0) {
          this.assertDependenciesReady(existing.title, 'active', existing.dependsOn, existing.spaceId);
        }

        const ts = this.now();
        const res = this.db.sql
          .prepare(
            `UPDATE work_items
             SET status = 'active', delegate_thread = ?, blocked_note = NULL,
                 revision = revision + 1, updated_at = ?
             WHERE id = ? AND revision = ?`,
          )
          .run(callerThread, ts, id, expectedRevision);
        if (Number(res.changes) === 0) {
          throw new DriveError(409, `Work item revision conflict for ${id}.`);
        }
        this.db.sql
          .prepare(
            `INSERT OR IGNORE INTO work_links (work_id, kind, target, role, version, created_by, created_at)
             VALUES (?, 'thread', ?, 'builder', NULL, ?, ?)`,
          )
          .run(id, callerThread, actor, ts);
        return { workId: id, data: this.getWorkItem(id, { includeLinks: true })! };
      },
    });
  }

  agentReport(input: {
    id: string;
    status?: 'active' | 'blocked';
    note?: string;
    expectedRevision: number;
    operationId: string;
    actor: string;
    assertAuthorized?: (existing: WorkItem) => void;
  }): WorkMutationResult<WorkItem> {
    const id = optionalTrimmed(input.id);
    if (!id) throw new DriveError(400, 'Work item id is required.');
    const expectedRevision = this.requirePositiveIntRevision(input.expectedRevision);
    const operationId = this.requireOperationId(input.operationId);
    if (input.status !== undefined && input.status !== 'active' && input.status !== 'blocked') {
      throw new DriveError(400, 'work.report status must be "active" or "blocked" (use work.submit to request review).');
    }
    const note = input.note !== undefined ? capText(input.note, MAX_WORK_NOTE_CHARS) || undefined : undefined;
    if (input.status === undefined && note === undefined) {
      throw new DriveError(400, 'work.report requires status ("active" | "blocked") and/or note.');
    }
    const actor = optionalTrimmed(input.actor) ?? 'agent';

    return this.withIdempotency({
      actor,
      operationId,
      payload: { op: 'agentReport', id, status: input.status ?? null, note: note ?? null, expectedRevision },
      run: () => {
        const existing = this.getWorkItem(id, { includeLinks: true });
        if (!existing) throw new DriveError(404, `Work item not found: ${id}`);
        input.assertAuthorized?.(existing);
        if (existing.archivedAt != null) throw new DriveError(409, `Work item ${id} is archived.`);
        if (existing.status === 'done' || existing.status === 'canceled') {
          throw new DriveError(409, `Work item ${id} is already ${existing.status}.`);
        }
        if (existing.revision !== expectedRevision) {
          throw new DriveError(
            409,
            `Work item revision conflict for ${id}: expected ${expectedRevision}, current is ${existing.revision}.`,
          );
        }
        const nextStatus = input.status ?? existing.status;
        if (nextStatus === 'active' && existing.dependsOn.length > 0) {
          this.assertDependenciesReady(existing.title, 'active', existing.dependsOn, existing.spaceId);
        }
        const nextBlockedNote =
          nextStatus === 'blocked'
            ? (note ?? existing.blockedNote ?? 'Blocked')
            : input.status === 'active'
              ? undefined
              : existing.blockedNote;
        const nextOutcomeNote = nextStatus !== 'blocked' && note !== undefined ? note : existing.outcomeNote;

        const ts = this.now();
        const res = this.db.sql
          .prepare(
            `UPDATE work_items
             SET status = ?, outcome_note = ?, blocked_note = ?,
                 revision = revision + 1, updated_at = ?
             WHERE id = ? AND revision = ?`,
          )
          .run(nextStatus, nextOutcomeNote ?? null, nextBlockedNote ?? null, ts, id, expectedRevision);
        if (Number(res.changes) === 0) {
          throw new DriveError(409, `Work item revision conflict for ${id}.`);
        }
        return { workId: id, data: this.getWorkItem(id, { includeLinks: true })! };
      },
    });
  }

  agentAttach(input: {
    id: string;
    kind: WorkLinkKind;
    target: string;
    role?: WorkLinkRole;
    version?: string | null;
    expectedRevision: number;
    operationId: string;
    actor: string;
    assertAuthorized?: (existing: WorkItem) => void;
  }): WorkMutationResult<{ workItem: WorkItem; link: WorkLink }> {
    const id = optionalTrimmed(input.id);
    if (!id) throw new DriveError(400, 'Work item id is required.');
    const expectedRevision = this.requirePositiveIntRevision(input.expectedRevision);
    const operationId = this.requireOperationId(input.operationId);
    if (!AGENT_ALLOWED_LINK_KINDS.has(input.kind)) {
      throw new DriveError(403, `Agents cannot attach links of kind "${String(input.kind)}".`);
    }
    const rawTarget = optionalTrimmed(input.target);
    if (!rawTarget) throw new DriveError(400, 'Link target is required.');
    const role: WorkLinkRole = input.role ?? (input.kind === 'artifact' || input.kind === 'pr' ? 'proof' : 'linked');
    if (!WORK_LINK_ROLES.includes(role)) {
      throw new DriveError(400, `Invalid work link role: ${String(input.role)}`);
    }
    if (input.kind === 'worktree' && role === 'outcome') {
      throw new DriveError(403, 'Only host landing receipts may record worktree outcome links.');
    }
    const version = input.version === null ? null : optionalTrimmed(input.version) ?? null;
    const actor = optionalTrimmed(input.actor) ?? 'agent';

    return this.withIdempotency({
      actor,
      operationId,
      payload: { op: 'agentAttach', id, kind: input.kind, target: rawTarget, role, version, expectedRevision },
      run: () => {
        const existing = this.getWorkItem(id, { includeLinks: true });
        if (!existing) throw new DriveError(404, `Work item not found: ${id}`);
        input.assertAuthorized?.(existing);
        if (existing.archivedAt != null) throw new DriveError(409, `Work item ${id} is archived.`);
        if (existing.status === 'done' || existing.status === 'canceled') {
          throw new DriveError(409, `Work item ${id} is already ${existing.status}.`);
        }
        if (existing.revision !== expectedRevision) {
          throw new DriveError(
            409,
            `Work item revision conflict for ${id}: expected ${expectedRevision}, current is ${existing.revision}.`,
          );
        }
        const target =
          input.kind === 'thread'
            ? this.resolveThreadId(rawTarget)
            : input.kind === 'worktree'
              ? resolveWorktreeRootSync(rawTarget)
              : rawTarget;
        const ts = this.now();
        const res = this.db.sql
          .prepare('UPDATE work_items SET revision = revision + 1, updated_at = ? WHERE id = ? AND revision = ?')
          .run(ts, id, expectedRevision);
        if (Number(res.changes) === 0) {
          throw new DriveError(409, `Work item revision conflict for ${id}.`);
        }
        this.db.sql
          .prepare(
            `INSERT INTO work_links (work_id, kind, target, role, version, created_by, created_at)
             VALUES (?, ?, ?, ?, ?, ?, ?)
             ON CONFLICT(work_id, kind, target, role) DO UPDATE SET
               version = excluded.version,
               created_by = excluded.created_by`,
          )
          .run(id, input.kind, target, role, version, actor, ts);
        const linkRow = this.db.sql
          .prepare('SELECT * FROM work_links WHERE work_id = ? AND kind = ? AND target = ? AND role = ?')
          .get(id, input.kind, target, role) as unknown as WorkLinkRow;
        return {
          workId: id,
          data: {
            workItem: this.getWorkItem(id, { includeLinks: true })!,
            link: rowToLink(linkRow),
          },
        };
      },
    });
  }

  /**
   * Strict `work.submit`: ALWAYS caps at `'review'` (NEVER transitions to `'done'`),
   * requiring at least one concrete outcome note or attached proof link.
   */
  agentSubmit(input: {
    id: string;
    note?: string;
    link?: { kind: WorkLinkKind; target: string; role?: WorkLinkRole; version?: string | null };
    expectedRevision: number;
    operationId: string;
    actor: string;
    assertAuthorized?: (existing: WorkItem) => void;
  }): WorkMutationResult<WorkItem> {
    const id = optionalTrimmed(input.id);
    if (!id) throw new DriveError(400, 'Work item id is required.');
    const expectedRevision = this.requirePositiveIntRevision(input.expectedRevision);
    const operationId = this.requireOperationId(input.operationId);
    const note = input.note !== undefined ? capText(input.note, MAX_WORK_NOTE_CHARS) || undefined : undefined;
    if (input.link) {
      if (!AGENT_ALLOWED_LINK_KINDS.has(input.link.kind)) {
        throw new DriveError(403, `Agents cannot attach links of kind "${String(input.link.kind)}".`);
      }
      if (!optionalTrimmed(input.link.target)) {
        throw new DriveError(400, 'Inline proof link target is required.');
      }
      if (input.link.role !== undefined && !WORK_LINK_ROLES.includes(input.link.role)) {
        throw new DriveError(400, `Invalid work link role: ${String(input.link.role)}`);
      }
      if (input.link.kind === 'worktree' && input.link.role === 'outcome') {
        throw new DriveError(403, 'Only host landing receipts may record worktree outcome links.');
      }
    }
    const actor = optionalTrimmed(input.actor) ?? 'agent';

    return this.withIdempotency({
      actor,
      operationId,
      payload: {
        op: 'agentSubmit',
        id,
        note: note ?? null,
        link: input.link
          ? {
              kind: input.link.kind,
              target: optionalTrimmed(input.link.target) ?? '',
              role: input.link.role ?? 'proof',
              version: input.link.version ?? null,
            }
          : null,
        expectedRevision,
      },
      run: () => {
        const existing = this.getWorkItem(id, { includeLinks: true });
        if (!existing) throw new DriveError(404, `Work item not found: ${id}`);
        input.assertAuthorized?.(existing);
        if (existing.archivedAt != null) throw new DriveError(409, `Work item ${id} is archived.`);
        if (existing.status === 'done' || existing.status === 'canceled') {
          throw new DriveError(409, `Work item ${id} is already ${existing.status}.`);
        }
        if (existing.revision !== expectedRevision) {
          throw new DriveError(
            409,
            `Work item revision conflict for ${id}: expected ${expectedRevision}, current is ${existing.revision}.`,
          );
        }
        if (existing.dependsOn.length > 0) {
          this.assertDependenciesReady(existing.title, 'review', existing.dependsOn, existing.spaceId);
        }

        const nextOutcomeNote = note ?? existing.outcomeNote;
        const existingHasProofLink = (existing.links ?? []).some(
          (l) => l.role === 'proof' || l.role === 'outcome' || l.kind === 'artifact' || l.kind === 'pr' || l.kind === 'worktree',
        );
        if (!nextOutcomeNote && !input.link && !existingHasProofLink) {
          throw new DriveError(400, 'work.submit requires a concrete outcome note or at least one proof link.');
        }

        const ts = this.now();
        if (input.link) {
          const rawTarget = optionalTrimmed(input.link.target)!;
          const target =
            input.link.kind === 'thread'
              ? this.resolveThreadId(rawTarget)
              : input.link.kind === 'worktree'
                ? resolveWorktreeRootSync(rawTarget)
                : rawTarget;
          const role: WorkLinkRole = input.link.role ?? 'proof';
          const version = input.link.version === null ? null : optionalTrimmed(input.link.version) ?? null;
          this.db.sql
            .prepare(
              `INSERT INTO work_links (work_id, kind, target, role, version, created_by, created_at)
               VALUES (?, ?, ?, ?, ?, ?, ?)
               ON CONFLICT(work_id, kind, target, role) DO UPDATE SET
                 version = excluded.version,
                 created_by = excluded.created_by`,
            )
            .run(id, input.link.kind, target, role, version, actor, ts);
        }

        // Strict cap: agent submission ALWAYS lands in 'review', NEVER 'done'.
        const res = this.db.sql
          .prepare(
            `UPDATE work_items
             SET status = 'review', outcome_note = ?, blocked_note = NULL,
                 launch_attempt_id = NULL, reserved_at = NULL,
                 revision = revision + 1, updated_at = ?
             WHERE id = ? AND revision = ?`,
          )
          .run(nextOutcomeNote ?? null, ts, id, expectedRevision);
        if (Number(res.changes) === 0) {
          throw new DriveError(409, `Work item revision conflict for ${id}.`);
        }
        return { workId: id, data: this.getWorkItem(id, { includeLinks: true })! };
      },
    });
  }

  agentRelease(input: {
    id: string;
    note?: string;
    expectedRevision: number;
    operationId: string;
    actor: string;
    assertAuthorized?: (existing: WorkItem) => void;
  }): WorkMutationResult<WorkItem> {
    const id = optionalTrimmed(input.id);
    if (!id) throw new DriveError(400, 'Work item id is required.');
    const expectedRevision = this.requirePositiveIntRevision(input.expectedRevision);
    const operationId = this.requireOperationId(input.operationId);
    const note = input.note !== undefined ? capText(input.note, MAX_WORK_NOTE_CHARS) || undefined : undefined;
    const actor = optionalTrimmed(input.actor) ?? 'agent';

    return this.withIdempotency({
      actor,
      operationId,
      payload: { op: 'agentRelease', id, note: note ?? null, expectedRevision },
      run: () => {
        const existing = this.getWorkItem(id, { includeLinks: true });
        if (!existing) throw new DriveError(404, `Work item not found: ${id}`);
        input.assertAuthorized?.(existing);
        if (existing.archivedAt != null) throw new DriveError(409, `Work item ${id} is archived.`);
        if (existing.status === 'done' || existing.status === 'canceled') {
          throw new DriveError(409, `Work item ${id} is already ${existing.status}.`);
        }
        if (existing.revision !== expectedRevision) {
          throw new DriveError(
            409,
            `Work item revision conflict for ${id}: expected ${expectedRevision}, current is ${existing.revision}.`,
          );
        }
        const nextStatus: WorkStatus = existing.status === 'active' || existing.status === 'review' ? 'pending' : existing.status;
        const nextOutcomeNote = note ?? existing.outcomeNote;
        const ts = this.now();
        const res = this.db.sql
          .prepare(
            `UPDATE work_items
             SET status = ?, delegate_thread = NULL, outcome_note = ?,
                 launch_attempt_id = NULL, reserved_at = NULL,
                 revision = revision + 1, updated_at = ?
             WHERE id = ? AND revision = ?`,
          )
          .run(nextStatus, nextOutcomeNote ?? null, ts, id, expectedRevision);
        if (Number(res.changes) === 0) {
          throw new DriveError(409, `Work item revision conflict for ${id}.`);
        }
        return { workId: id, data: this.getWorkItem(id, { includeLinks: true })! };
      },
    });
  }

  deleteWorkItem(
    id: string,
    opts?: { expectedRevision?: number; actor?: string; operationId?: string },
  ): WorkMutationResult<{ deleted: boolean; id: string }> {
    if (opts?.expectedRevision !== undefined && (!Number.isInteger(opts.expectedRevision) || opts.expectedRevision < 1)) {
      throw new DriveError(400, 'expectedRevision must be a positive integer.');
    }
    const actor = optionalTrimmed(opts?.actor) ?? 'owner';
    return this.withIdempotency<{ deleted: boolean; id: string }>({
      actor,
      operationId: opts?.operationId,
      payload: { op: 'deleteWorkItem', id, expectedRevision: opts?.expectedRevision },
      run: () => {
        const existing = this.getWorkItem(id);
        if (!existing) return { workId: id, data: { deleted: false, id } };
        if (opts?.expectedRevision !== undefined && existing.revision !== opts.expectedRevision) {
          throw new DriveError(
            409,
            `Work item revision conflict for ${id}: expected ${opts.expectedRevision}, current is ${existing.revision}.`,
          );
        }

        const ts = this.now();
        // Capture linked artifact IDs before removing links so unplaced artifacts with zero remaining links are reclaimed.
        const linkedArtifacts = (
          this.db.sql
            .prepare("SELECT DISTINCT target FROM work_links WHERE work_id = ? AND kind = 'artifact'")
            .all(id) as Array<{ target: string }>
        ).map((r) => r.target);

        // Detach direct sub-items (bumping revision + updated_at), clear dangling goals.work_id, and delete work item.
        this.db.sql
          .prepare('UPDATE work_items SET parent_id = NULL, revision = revision + 1, updated_at = ? WHERE parent_id = ?')
          .run(ts, id);
        this.db.sql.prepare('UPDATE goals SET work_id = NULL WHERE work_id = ?').run(id);
        this.db.sql.prepare('DELETE FROM work_links WHERE work_id = ?').run(id);
        this.db.sql.prepare('DELETE FROM work_items WHERE id = ?').run(id);
        if (linkedArtifacts.length > 0) {
          reclaimOrphanedArtifacts(this.db.sql, linkedArtifacts);
        }

        const others = this.db.sql
          .prepare("SELECT id, depends_on_json FROM work_items WHERE depends_on_json != '[]'")
          .all() as Array<{ id: string; depends_on_json: string }>;
        const updateStmt = this.db.sql.prepare(
          'UPDATE work_items SET depends_on_json = ?, revision = revision + 1, updated_at = ? WHERE id = ?',
        );
        for (const row of others) {
          const deps = parseDependsOn(row.depends_on_json);
          if (!deps.includes(id)) continue;
          const cleaned = deps.filter((depId) => depId !== id);
          updateStmt.run(JSON.stringify(cleaned), ts, row.id);
        }
        return { workId: id, data: { deleted: true, id } };
      },
    });
  }

  addLink(input: AddWorkLinkInput): WorkMutationResult<WorkLink> {
    const workId = optionalTrimmed(input.workId);
    if (!workId) throw new DriveError(400, 'workId is required.');
    if (!WORK_LINK_KINDS.includes(input.kind)) {
      throw new DriveError(400, `Invalid work link kind: ${String(input.kind)}`);
    }
    const rawTarget = optionalTrimmed(input.target);
    if (!rawTarget) throw new DriveError(400, 'Link target is required.');
    const role: WorkLinkRole = input.role ?? 'linked';
    if (!WORK_LINK_ROLES.includes(role)) {
      throw new DriveError(400, `Invalid work link role: ${String(input.role)}`);
    }
    const version = input.version === null ? null : optionalTrimmed(input.version) ?? null;
    const createdBy = optionalTrimmed(input.createdBy) ?? optionalTrimmed(input.actor) ?? 'owner';
    const actor = optionalTrimmed(input.actor) ?? createdBy;

    return this.withIdempotency({
      actor,
      operationId: input.operationId,
      // Hash normalized raw caller payload (including createdBy, before dynamic thread resolution).
      payload: {
        op: 'addLink',
        workId,
        kind: input.kind,
        target: rawTarget,
        role,
        version,
        createdBy,
      },
      run: () => {
        const target =
          input.kind === 'thread'
            ? this.resolveThreadId(rawTarget)
            : input.kind === 'worktree'
              ? resolveWorktreeRootSync(rawTarget)
              : rawTarget;
        const exists = this.db.sql.prepare('SELECT id FROM work_items WHERE id = ?').get(workId) as
          | { id: string }
          | undefined;
        if (!exists) throw new DriveError(404, `Work item not found: ${workId}`);
        const ts = this.now();
        this.db.sql
          .prepare(
            `INSERT INTO work_links (work_id, kind, target, role, version, created_by, created_at)
             VALUES (?, ?, ?, ?, ?, ?, ?)
             ON CONFLICT(work_id, kind, target, role) DO UPDATE SET
               version = excluded.version,
               created_by = excluded.created_by`,
          )
          .run(workId, input.kind, target, role, version, createdBy, ts);
        const row = this.db.sql
          .prepare('SELECT * FROM work_links WHERE work_id = ? AND kind = ? AND target = ? AND role = ?')
          .get(workId, input.kind, target, role) as unknown as WorkLinkRow;
        return { workId, data: rowToLink(row) };
      },
    });
  }

  removeLink(
    workId: string,
    kind: WorkLinkKind,
    target: string,
    opts?: { role?: WorkLinkRole; actor?: string; operationId?: string },
  ): WorkMutationResult<{ removed: boolean }> {
    const cleanWorkId = optionalTrimmed(workId);
    const rawTarget = optionalTrimmed(target);
    if (!cleanWorkId || !rawTarget) {
      return { data: { removed: false }, replayed: false };
    }
    if (opts?.role !== undefined && !WORK_LINK_ROLES.includes(opts.role)) {
      throw new DriveError(400, `Invalid work link role: ${String(opts.role)}`);
    }
    const actor = optionalTrimmed(opts?.actor) ?? 'owner';

    return this.withIdempotency({
      actor,
      operationId: opts?.operationId,
      payload: { op: 'removeLink', workId: cleanWorkId, kind, target: rawTarget, role: opts?.role ?? null },
      run: () => {
        const resolvedTarget = kind === 'thread' ? this.resolveThreadId(rawTarget) : rawTarget;
        const res = opts?.role
          ? this.db.sql
              .prepare('DELETE FROM work_links WHERE work_id = ? AND kind = ? AND target = ? AND role = ?')
              .run(cleanWorkId, kind, resolvedTarget, opts.role)
          : this.db.sql
              .prepare('DELETE FROM work_links WHERE work_id = ? AND kind = ? AND target = ?')
              .run(cleanWorkId, kind, resolvedTarget);
        const removed = Number(res.changes) > 0;
        if (removed && kind === 'artifact') {
          reclaimOrphanedArtifacts(this.db.sql, [resolvedTarget]);
        }
        return { workId: cleanWorkId, data: { removed } };
      },
    });
  }

  // ---- Internal validation --------------------------------------------------------------

  private assertDependenciesReady(title: string, status: WorkStatus, dependsOn: string[], spaceId?: string): void {
    if (status !== 'active' && status !== 'review' && status !== 'done') return;
    const unmet = this.getUnmetDependencies(dependsOn, spaceId).map((u) => u.id);
    if (unmet.length > 0) {
      throw new DriveError(
        409,
        `Cannot mark work item "${title}" as ${status}: unmet dependencies (${unmet.join(', ')}).`,
      );
    }
  }

  private assertValidParent(itemId: string, parentId: string, itemKind: WorkKind = 'task', itemSpaceId?: string): void {
    if (parentId === itemId) {
      throw new DriveError(400, `Work item cannot be its own parent (${itemId}).`);
    }
    const parent = this.db.sql
      .prepare("SELECT id, space_id, parent_id, COALESCE(kind, 'task') AS kind FROM work_items WHERE id = ?")
      .get(parentId) as { id: string; space_id: string; parent_id: string | null; kind: string } | undefined;
    if (!parent) {
      throw new DriveError(400, `Parent work item not found: ${parentId}`);
    }
    if (itemSpaceId && parent.space_id !== itemSpaceId) {
      throw new DriveError(400, 'Parent work item must belong to the same space.');
    }
    if (itemKind === 'milestone') {
      if (parent.kind === 'milestone') {
        throw new DriveError(409, 'Milestones cannot be nested inside another milestone.');
      }
      throw new DriveError(400, 'Milestones must be top-level and cannot be nested under another work item.');
    }
    if (parent.parent_id !== null) {
      throw new DriveError(400, 'Work items support at most 1 level of sub-items.');
    }
    const hasChild = this.db.sql
      .prepare('SELECT 1 AS ok FROM work_items WHERE parent_id = ? LIMIT 1')
      .get(itemId) as { ok?: number } | undefined;
    if (hasChild?.ok === 1) {
      throw new DriveError(400, 'Cannot attach a work item that already has sub-items under another parent.');
    }
    const childCount = this.db.sql
      .prepare('SELECT COUNT(*) AS n FROM work_items WHERE parent_id = ? AND archived_at IS NULL AND id != ?')
      .get(parentId, itemId) as { n: number };
    if (Number(childCount.n) >= MAX_WORK_CHILDREN_PER_PARENT) {
      throw new DriveError(
        409,
        `Parent work item ${parentId} already has the maximum of ${MAX_WORK_CHILDREN_PER_PARENT} sub-items.`,
      );
    }
  }

  private assertDependenciesValid(itemId: string, dependsOn: string[], spaceId?: string): void {
    const allRows = this.db.sql.prepare('SELECT id, space_id, depends_on_json FROM work_items').all() as Array<{
      id: string;
      space_id: string;
      depends_on_json: string;
    }>;
    const graph = new Map<string, string[]>();
    const spaceById = new Map<string, string>();
    for (const row of allRows) {
      graph.set(row.id, parseDependsOn(row.depends_on_json));
      spaceById.set(row.id, row.space_id);
    }

    for (const depId of dependsOn) {
      if (depId === itemId) {
        throw new DriveError(400, `Work item cannot depend on itself (${itemId}).`);
      }
      if (!graph.has(depId)) {
        throw new DriveError(400, `Dependency work item not found: ${depId}`);
      }
      if (spaceId && spaceById.get(depId) !== spaceId) {
        throw new DriveError(400, `Dependency work item ${depId} belongs to a different space.`);
      }
    }

    const visited = new Set<string>();
    const stack = [...dependsOn];
    while (stack.length > 0) {
      const current = stack.pop()!;
      if (current === itemId) {
        throw new DriveError(400, 'Circular work item dependency detected.');
      }
      if (visited.has(current)) continue;
      visited.add(current);
      const nextDeps = graph.get(current) ?? [];
      for (const dep of nextDeps) {
        if (!visited.has(dep)) stack.push(dep);
      }
    }
  }
}
