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
import {
  WORK_LINK_KINDS,
  WORK_LINK_ROLES,
  WORK_STATUSES,
  type WorkItem,
  type WorkLink,
  type WorkLinkKind,
  type WorkLinkRole,
  type WorkOperation,
  type WorkStatus,
} from '../shared/types.ts';
import type { Db } from './db.ts';
import { DriveError } from './driver.ts';
import { DEFAULT_SPACE_ID } from './spaces.ts';

export const MAX_WORK_TITLE_CHARS = 160;
export const MAX_WORK_DESCRIPTION_CHARS = 2000;
export const MAX_WORK_NOTE_CHARS = 500;
export const MAX_OPERATION_ID_CHARS = 128;
const MAX_PROJECT_KEY_CACHE = 512;
const MAX_GIT_META_BYTES = 64 * 1024;

// ---- Canonical Git-Root `project_key` Resolver -------------------------------------------

const projectKeyCache = new Map<string, string>();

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

/**
 * Resolves `cwd` to its canonical git repository root so both a main checkout and any linked
 * git worktree (whether under `.superspace/worktrees`, `.claude/worktrees`, or external) map to
 * the exact same `project_key`. Falls back to the resolved realpath directory for non-git paths.
 *
 * Reads `.git` / `commondir` metadata directly with `O_NOFOLLOW` + owner checks rather than
 * spawning `git`, honoring Superspace's isolated-git security invariant.
 */
export function resolveProjectKey(cwd: string): string {
  const raw = cwd.trim();
  if (!raw) return '';
  const normalizedInput = trimTrailingSlash(resolve(raw));
  const cached = projectKeyCache.get(normalizedInput);
  if (cached !== undefined) return cached;

  let dir = safeRealpathSync(normalizedInput);
  let resolvedKey: string | undefined;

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
          if (isGitFile) {
            const commonPath = resolve(gitDir, 'commondir');
            const commonRel = existsSyncNoFollow(commonPath) ? readRegularFileSync(commonPath) : undefined;
            if (commonRel) {
              const commonDir = safeRealpathSync(resolve(gitDir, commonRel));
              // Standard non-bare repo common dir is `<repoRoot>/.git`; bare repos have no `.git` leaf.
              resolvedKey = basename(commonDir) === '.git' ? trimTrailingSlash(dirname(commonDir)) : commonDir;
            } else {
              // Submodule or `--separate-git-dir`: keep this checkout's top-level root.
              resolvedKey = safeRealpathSync(dir);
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

  const finalKey = resolvedKey ?? safeRealpathSync(normalizedInput);

  // Only cache when the path actually exists on disk so pre-creation probes aren't pinned stale.
  if (existsSyncNoFollow(normalizedInput)) {
    if (projectKeyCache.size >= MAX_PROJECT_KEY_CACHE) {
      const oldest = projectKeyCache.keys().next().value;
      if (oldest !== undefined) projectKeyCache.delete(oldest);
    }
    projectKeyCache.set(normalizedInput, finalKey);
  }
  return finalKey;
}

/**
 * Asynchronously backfills null `project_key` values on `work_items` rows in small batches
 * without blocking DB migrations or the host event loop.
 */
export async function backfillWorkProjectKeys(
  db: Db,
  resolveCwdForSession: (sessionId: string) => string | undefined,
  opts?: { batchSize?: number },
): Promise<number> {
  const batchSize = Math.max(1, Math.min(200, Math.floor(opts?.batchSize ?? 25)));
  const rows = db.sql
    .prepare('SELECT id, delegate_thread, creator_session FROM work_items WHERE project_key IS NULL')
    .all() as Array<{ id: string; delegate_thread: string | null; creator_session: string | null }>;
  if (rows.length === 0) return 0;

  const linksStmt = db.sql.prepare(
    "SELECT kind, target FROM work_links WHERE work_id = ? AND kind IN ('worktree', 'thread')",
  );
  const updateStmt = db.sql.prepare('UPDATE work_items SET project_key = ? WHERE id = ? AND project_key IS NULL');

  let updated = 0;
  for (let i = 0; i < rows.length; i++) {
    if (i > 0 && i % batchSize === 0) {
      await new Promise<void>((r) => setImmediate(r));
    }
    const row = rows[i]!;
    const links = linksStmt.all(row.id) as Array<{ kind: string; target: string }>;
    let candidateCwd: string | undefined;

    for (const link of links) {
      if (link.kind === 'worktree' && link.target.trim()) {
        candidateCwd = link.target.trim();
        break;
      }
    }
    if (!candidateCwd && row.delegate_thread) {
      candidateCwd = resolveCwdForSession(row.delegate_thread);
    }
    if (!candidateCwd) {
      for (const link of links) {
        if (link.kind === 'thread' && link.target.trim()) {
          candidateCwd = resolveCwdForSession(link.target.trim());
          if (candidateCwd) break;
        }
      }
    }
    if (!candidateCwd && row.creator_session) {
      candidateCwd = resolveCwdForSession(row.creator_session);
    }
    if (!candidateCwd) continue;

    const projectKey = resolveProjectKey(candidateCwd);
    if (!projectKey) continue;
    const res = updateStmt.run(projectKey, row.id);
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
  projectKey?: string;
  status?: WorkStatus | WorkStatus[];
  parentId?: string | null;
  delegateThread?: string;
  includeArchived?: boolean;
  includeLinks?: boolean;
}

export interface CreateWorkItemInput {
  spaceId?: string;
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
  actor?: string;
  operationId?: string;
}

export interface UpdateWorkItemPatch {
  title?: string;
  description?: string | null;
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

function rowToWorkItem(row: WorkItemRow, links?: WorkLink[]): WorkItem {
  const status = WORK_STATUSES.includes(row.status as WorkStatus) ? (row.status as WorkStatus) : 'pending';
  return {
    id: row.id,
    spaceId: row.space_id,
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
    createdAt: Number(row.created_at),
    updatedAt: Number(row.updated_at),
    ...(links !== undefined ? { links } : {}),
  };
}

export class WorkLedger {
  private readonly db: Db;
  private readonly now: () => number;
  private readonly resolveThreadIdFn: (sessionId: string) => string;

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
        .prepare('SELECT request_hash, result_json FROM work_operations WHERE actor = ? AND operation_id = ?')
        .get(actor, cleanOpId) as { request_hash: string; result_json: string } | undefined;
      if (existing) {
        if (existing.request_hash !== requestHash) {
          throw new DriveError(
            409,
            `Idempotency conflict: operationId "${cleanOpId}" was already used with a different request payload.`,
          );
        }
        return { data: JSON.parse(existing.result_json) as T, replayed: true };
      }

      const { workId, data } = opts.run();
      this.db.sql
        .prepare(
          `INSERT INTO work_operations (actor, operation_id, request_hash, work_id, result_json, created_at)
           VALUES (?, ?, ?, ?, ?, ?)`,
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
    return {
      actor: row.actor,
      operationId: row.operation_id,
      requestHash: row.request_hash,
      workId: row.work_id,
      resultJson: row.result_json,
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
      .prepare('SELECT work_id FROM work_links WHERE kind = ? AND target = ? ORDER BY created_at ASC, work_id ASC')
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
    for (const depId of item.dependsOn) {
      const dep = this.getWorkItem(depId);
      if (!dep || dep.status !== 'done') return false;
    }
    return true;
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

    const spaceId = optionalTrimmed(input.spaceId) ?? DEFAULT_SPACE_ID;
    const projectKey =
      optionalTrimmed(input.projectKey) ??
      (optionalTrimmed(input.cwd) ? resolveProjectKey(input.cwd!.trim()) : undefined);
    const parentId = optionalTrimmed(input.parentId);
    const creatorSession = optionalTrimmed(input.creatorSession);
    const rawDelegate = optionalTrimmed(input.delegateThread);
    const delegateThread = rawDelegate ? this.resolveThreadId(rawDelegate) : undefined;
    const cohortId = optionalTrimmed(input.cohortId);
    const dependsOn = normalizeIdList(input.dependsOn);
    const outcomeNote = input.outcomeNote !== undefined ? capText(input.outcomeNote, MAX_WORK_NOTE_CHARS) || undefined : undefined;
    const blockedNote = input.blockedNote !== undefined ? capText(input.blockedNote, MAX_WORK_NOTE_CHARS) || undefined : undefined;
    const actor = optionalTrimmed(input.actor) ?? creatorSession ?? 'owner';

    return this.withIdempotency({
      actor,
      operationId: input.operationId,
      payload: {
        op: 'createWorkItem',
        spaceId,
        projectKey: projectKey ?? null,
        parentId: parentId ?? null,
        title,
        description: description ?? null,
        status,
        creatorSession: creatorSession ?? null,
        delegateThread: delegateThread ?? null,
        cohortId: cohortId ?? null,
        dependsOn,
        outcomeNote: outcomeNote ?? null,
        blockedNote: blockedNote ?? null,
      },
      run: () => {
        const id = `work:${randomUUID().slice(0, 10)}`;
        const ts = this.now();
        if (parentId) {
          this.assertValidParent(id, parentId);
        }
        if (dependsOn.length > 0) {
          this.assertDependenciesValid(id, dependsOn);
        }
        const shippedAt = status === 'done' ? ts : null;
        const shippedBy = status === 'done' ? actor : null;
        this.db.sql
          .prepare(
            `INSERT INTO work_items (
               id, space_id, project_key, parent_id, title, description, status,
               creator_session, delegate_thread, cohort_id, depends_on_json,
               outcome_note, blocked_note, revision, shipped_at, shipped_by, archived_at,
               created_at, updated_at
             ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, NULL, ?, ?)`,
          )
          .run(
            id,
            spaceId,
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
    const resolvedProjectKey =
      patch.projectKey !== undefined
        ? patch.projectKey === null
          ? null
          : optionalTrimmed(patch.projectKey) ?? null
        : optionalTrimmed(patch.cwd)
          ? resolveProjectKey(patch.cwd!.trim())
          : undefined;
    const resolvedDelegate =
      patch.delegateThread !== undefined
        ? patch.delegateThread === null
          ? null
          : (() => {
              const clean = optionalTrimmed(patch.delegateThread);
              return clean ? this.resolveThreadId(clean) : null;
            })()
        : undefined;

    return this.withIdempotency({
      actor,
      operationId: patch.operationId,
      payload: {
        op: 'updateWorkItem',
        id,
        title: patch.title,
        description: patch.description,
        projectKey: resolvedProjectKey,
        parentId: patch.parentId,
        status: patch.status,
        delegateThread: resolvedDelegate,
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

        const nextProjectKey = resolvedProjectKey !== undefined ? resolvedProjectKey ?? undefined : existing.projectKey;

        let nextParentId = existing.parentId;
        if (patch.parentId !== undefined) {
          if (patch.parentId === null) {
            nextParentId = undefined;
          } else {
            const cleanParent = optionalTrimmed(patch.parentId);
            if (cleanParent) {
              this.assertValidParent(id, cleanParent);
              nextParentId = cleanParent;
            } else {
              nextParentId = undefined;
            }
          }
        }

        let nextStatus = existing.status;
        if (patch.status !== undefined) {
          if (!WORK_STATUSES.includes(patch.status)) {
            throw new DriveError(400, `Invalid work status: ${String(patch.status)}`);
          }
          nextStatus = patch.status;
        }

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
          this.assertDependenciesValid(id, nextDependsOn);
        }

        if (
          patch.status !== undefined &&
          (nextStatus === 'active' || nextStatus === 'review' || nextStatus === 'done') &&
          patch.force !== true
        ) {
          const unmet: string[] = [];
          for (const depId of nextDependsOn) {
            const dep = this.getWorkItem(depId);
            if (!dep || dep.status !== 'done') unmet.push(depId);
          }
          if (unmet.length > 0) {
            throw new DriveError(
              409,
              `Cannot mark work item "${nextTitle}" as ${nextStatus}: unmet dependencies (${unmet.join(', ')}).`,
            );
          }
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
             SET title = ?, description = ?, project_key = ?, parent_id = ?, status = ?,
                 delegate_thread = ?, cohort_id = ?, depends_on_json = ?, outcome_note = ?,
                 blocked_note = ?, shipped_at = ?, shipped_by = ?,
                 revision = revision + 1, updated_at = ?
             WHERE id = ? AND revision = ?`,
          )
          .run(
            nextTitle,
            nextDescription ?? null,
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
              `INSERT INTO work_links (work_id, kind, target, role, version, created_by, created_at)
               VALUES (?, 'thread', ?, 'builder', NULL, ?, ?)
               ON CONFLICT(work_id, kind, target) DO UPDATE SET role = 'builder'`,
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

        // Detach direct sub-items and remove work_item (work_links cascades via ON DELETE CASCADE).
        this.db.sql.prepare('UPDATE work_items SET parent_id = NULL WHERE parent_id = ?').run(id);
        this.db.sql.prepare('DELETE FROM work_links WHERE work_id = ?').run(id);
        this.db.sql.prepare('DELETE FROM work_items WHERE id = ?').run(id);

        const others = this.db.sql
          .prepare("SELECT id, depends_on_json FROM work_items WHERE depends_on_json != '[]'")
          .all() as Array<{ id: string; depends_on_json: string }>;
        const ts = this.now();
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
    const target = input.kind === 'thread' ? this.resolveThreadId(rawTarget) : rawTarget;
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
      payload: {
        op: 'addLink',
        workId,
        kind: input.kind,
        target,
        role,
        version,
      },
      run: () => {
        const exists = this.db.sql.prepare('SELECT id FROM work_items WHERE id = ?').get(workId) as
          | { id: string }
          | undefined;
        if (!exists) throw new DriveError(404, `Work item not found: ${workId}`);
        const ts = this.now();
        this.db.sql
          .prepare(
            `INSERT INTO work_links (work_id, kind, target, role, version, created_by, created_at)
             VALUES (?, ?, ?, ?, ?, ?, ?)
             ON CONFLICT(work_id, kind, target) DO UPDATE SET
               role = excluded.role,
               version = excluded.version`,
          )
          .run(workId, input.kind, target, role, version, createdBy, ts);
        const row = this.db.sql
          .prepare('SELECT * FROM work_links WHERE work_id = ? AND kind = ? AND target = ?')
          .get(workId, input.kind, target) as unknown as WorkLinkRow;
        return { workId, data: rowToLink(row) };
      },
    });
  }

  removeLink(
    workId: string,
    kind: WorkLinkKind,
    target: string,
    opts?: { actor?: string; operationId?: string },
  ): WorkMutationResult<{ removed: boolean }> {
    const cleanWorkId = optionalTrimmed(workId);
    const rawTarget = optionalTrimmed(target);
    if (!cleanWorkId || !rawTarget) {
      return { data: { removed: false }, replayed: false };
    }
    const resolvedTarget = kind === 'thread' ? this.resolveThreadId(rawTarget) : rawTarget;
    const actor = optionalTrimmed(opts?.actor) ?? 'owner';

    return this.withIdempotency({
      actor,
      operationId: opts?.operationId,
      payload: { op: 'removeLink', workId: cleanWorkId, kind, target: resolvedTarget },
      run: () => {
        const res = this.db.sql
          .prepare('DELETE FROM work_links WHERE work_id = ? AND kind = ? AND target = ?')
          .run(cleanWorkId, kind, resolvedTarget);
        return { workId: cleanWorkId, data: { removed: Number(res.changes) > 0 } };
      },
    });
  }

  // ---- Internal validation --------------------------------------------------------------

  private assertValidParent(itemId: string, parentId: string): void {
    if (parentId === itemId) {
      throw new DriveError(400, `Work item cannot be its own parent (${itemId}).`);
    }
    const parent = this.db.sql
      .prepare('SELECT id, parent_id FROM work_items WHERE id = ?')
      .get(parentId) as { id: string; parent_id: string | null } | undefined;
    if (!parent) {
      throw new DriveError(400, `Parent work item not found: ${parentId}`);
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
  }

  private assertDependenciesValid(itemId: string, dependsOn: string[]): void {
    const allRows = this.db.sql.prepare('SELECT id, depends_on_json FROM work_items').all() as Array<{
      id: string;
      depends_on_json: string;
    }>;
    const graph = new Map<string, string[]>();
    for (const row of allRows) {
      graph.set(row.id, parseDependsOn(row.depends_on_json));
    }

    for (const depId of dependsOn) {
      if (depId === itemId) {
        throw new DriveError(400, `Work item cannot depend on itself (${itemId}).`);
      }
      if (!graph.has(depId)) {
        throw new DriveError(400, `Dependency work item not found: ${depId}`);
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
