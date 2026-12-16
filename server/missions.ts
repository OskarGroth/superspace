// Host-owned Mission Reliability Engine (SQLite-backed).
//
// Provides four deterministic, zero-token reliability primitives owned by the Superspace host:
// 1. Durable workboard backed by the canonical Work Ledger (`work_items` / `work_links` / `work_operations`)
//    with dependency graph & cycle prevention (mapping legacy `MissionTask` calls smoothly).
// 2. Parallel child cohort settlement (`mission_cohorts`) so fan-out workers wake parents ONCE,
//    while immediately releasing any child that hits a blocker (`needs-you` / approval / error).
// 3. Deterministic host stall watchdog (`evaluateStalls`) with anti-spam cap & auto-dormancy.
// 4. Deterministic per-session tool-loop guard (`recordToolCall`) with repeatable-tool exemptions.

import { createHash, randomUUID } from 'node:crypto';
import {
  MISSION_TASK_STATUSES,
  type AttentionKind,
  type MissionAlert,
  type MissionAlertKind,
  type MissionCohort,
  type MissionCohortMember,
  type MissionSnapshot,
  type MissionTask,
  type MissionTaskStatus,
  type SessionStatus,
  type WorkStatus,
} from '../shared/types.ts';
import type { Db } from './db.ts';
import { DriveError } from './driver.ts';
import { DEFAULT_SPACE_ID } from './spaces.ts';
import { reclaimOrphanedArtifacts, WorkLedger } from './work.ts';

export const MAX_TASK_TITLE_CHARS = 160;
export const MAX_TASK_DESCRIPTION_CHARS = 2000;
export const MAX_OUTCOME_NOTE_CHARS = 500;
export const MAX_COHORT_SUMMARY_CHARS = 400;
export const MAX_BATCHED_SUMMARY_CHARS = 2400;

export const DEFAULT_STALL_THRESHOLD_MS = 5 * 60_000;
export const DEFAULT_WAITING_THRESHOLD_MS = 3 * 60_000;
export const DEFAULT_MAIL_THRESHOLD_MS = 2 * 60_000;
export const DEFAULT_MAX_ALERTS_PER_INCIDENT = 3;
export const DEFAULT_LOOP_WARN_AT = 3;
export const DEFAULT_LOOP_STOP_AT = 20;

/** Tools that agents legitimately call repeatedly in sequence without indicating a stuck loop. */
export const REPEATABLE_TOOLS = new Set([
  'Read',
  'Glob',
  'Grep',
  'LS',
  'list_sessions',
  'list_backends',
  'get_system_status',
  'read_session',
  'mission_tasks',
  'goal',
]);

const ATTENTION_WAITING_KINDS = new Set<AttentionKind>(['approval', 'question', 'plan', 'error']);
const STALL_ALERT_KINDS = new Set<MissionAlertKind>(['task_stalled', 'child_waiting', 'mail_blocked']);

export interface MissionEngineOptions {
  /** Injectable clock for deterministic watchdog & timestamp behavior (defaults to Date.now). */
  now?: () => number;
  /** In-progress task with idle/missing owner stall threshold (default 5 min). */
  stallThresholdMs?: number;
  /** Spawned child waiting on Oskar threshold (default 3 min). */
  waitingThresholdMs?: number;
  /** Blocked/held mail threshold (default 2 min). */
  mailThresholdMs?: number;
  /** Maximum times an ongoing stall incident surfaces before going quiet (default 3). */
  maxAlertsPerIncident?: number;
  /** Consecutive identical tool calls before returning a warning (default 3). */
  loopWarnAt?: number;
  /** Consecutive identical tool calls before interrupting & alerting (default 20). */
  loopStopAt?: number;
}

export interface CreateMissionTaskInput {
  spaceId?: string;
  title: string;
  description?: string;
  ownerSession?: string;
  creatorSession?: string;
  cohortId?: string;
  dependsOn?: string[];
  outcomeArtifactId?: string;
}

export interface UpdateMissionTaskPatch {
  title?: string;
  description?: string | null;
  status?: MissionTaskStatus;
  ownerSession?: string | null;
  cohortId?: string | null;
  dependsOn?: string[];
  outcomeArtifactId?: string | null;
  outcomeNote?: string | null;
  /** Bypass dependency readiness guard when explicitly forcing a status transition. */
  force?: boolean;
}

export interface CohortSettlementResult {
  settledAll: boolean;
  cohort?: MissionCohort;
  batchedSummary?: string;
}

export interface StallSessionSignal {
  id: string;
  title: string;
  status: SessionStatus;
  lastActivity: number;
  waitingFor?: string;
  attention?: AttentionKind;
  parent?: string;
  error?: string;
}

export interface BlockedMailSignal {
  sessionId: string;
  title: string;
  reason: string;
  since: number;
}

export interface StallCheckInput {
  sessions: StallSessionSignal[];
  blockedMail?: BlockedMailSignal[];
}

export type ToolLoopDecision =
  | { action: 'ok' }
  | { action: 'warn'; count: number; toolName: string; message: string }
  | { action: 'interrupt'; count: number; toolName: string; alert: MissionAlert };

interface WorkTaskRow {
  id: string;
  space_id: string;
  title: string;
  description: string | null;
  status: string;
  delegate_thread: string | null;
  creator_session: string | null;
  cohort_id: string | null;
  depends_on_json: string;
  outcome_note: string | null;
  blocked_note: string | null;
  created_at: number;
  updated_at: number;
}

interface CohortRow {
  cohort_id: string;
  parent_session: string;
  child_session: string;
  settled: number;
  settled_at: number | null;
  summary: string | null;
  created_at: number;
}

interface ToolLoopState {
  signature: string;
  toolName: string;
  count: number;
  since: number;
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
  if (!Array.isArray(raw)) throw new DriveError(400, 'dependsOn must be an array of task IDs.');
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

const LEGACY_FAILED_MARKER = '[failed]';

function isLegacyFailedBlockedNote(note: string | null | undefined): boolean {
  if (!note) return false;
  return note === LEGACY_FAILED_MARKER || note.startsWith(`${LEGACY_FAILED_MARKER} `);
}

function stripLegacyFailedMarker(note: string | null | undefined): string | undefined {
  if (!note) return undefined;
  if (note === LEGACY_FAILED_MARKER) return undefined;
  if (note.startsWith(`${LEGACY_FAILED_MARKER} `)) {
    const rest = note.slice(LEGACY_FAILED_MARKER.length + 1).trim();
    return rest || undefined;
  }
  return note;
}

function workStatusToLegacyTaskStatus(status: string, blockedNote?: string | null): MissionTaskStatus {
  if (status === 'active' || status === 'review') return 'in_progress';
  if (status === 'blocked' && isLegacyFailedBlockedNote(blockedNote)) return 'failed';
  return MISSION_TASK_STATUSES.includes(status as MissionTaskStatus) ? (status as MissionTaskStatus) : 'pending';
}

function legacyTaskStatusToWorkStatus(status: MissionTaskStatus): WorkStatus {
  if (status === 'in_progress') return 'active';
  if (status === 'failed') return 'blocked';
  return status;
}

function rowToTask(row: WorkTaskRow, outcomeArtifactId?: string): MissionTask {
  const status = workStatusToLegacyTaskStatus(row.status, row.blocked_note);
  const note =
    row.outcome_note ??
    (row.status === 'blocked' ? stripLegacyFailedMarker(row.blocked_note) ?? null : null);
  return {
    id: row.id,
    spaceId: row.space_id,
    title: row.title,
    ...(row.description ? { description: row.description } : {}),
    status,
    ...(row.delegate_thread ? { ownerSession: row.delegate_thread } : {}),
    ...(row.creator_session ? { creatorSession: row.creator_session } : {}),
    ...(row.cohort_id ? { cohortId: row.cohort_id } : {}),
    dependsOn: parseDependsOn(row.depends_on_json),
    ...(outcomeArtifactId ? { outcomeArtifactId } : {}),
    ...(note ? { outcomeNote: note } : {}),
    createdAt: row.created_at,
    updatedAt: row.updated_at,
  };
}

function rowsToCohorts(rows: CohortRow[]): MissionCohort[] {
  const grouped = new Map<string, CohortRow[]>();
  for (const row of rows) {
    const list = grouped.get(row.cohort_id);
    if (list) list.push(row);
    else grouped.set(row.cohort_id, [row]);
  }
  const cohorts: MissionCohort[] = [];
  for (const [cohortId, group] of grouped) {
    const sorted = [...group].sort((a, b) => a.created_at - b.created_at || a.child_session.localeCompare(b.child_session));
    const members: MissionCohortMember[] = sorted.map((r) => ({
      childSession: r.child_session,
      settled: r.settled === 1,
      ...(r.settled_at !== null ? { settledAt: r.settled_at } : {}),
      ...(r.summary !== null ? { summary: r.summary } : {}),
    }));
    const createdAt = sorted.reduce((min, r) => Math.min(min, r.created_at), sorted[0]!.created_at);
    const allSettled = members.length > 0 && members.every((m) => m.settled);
    const settledAt = allSettled ? members.reduce((max, m) => Math.max(max, m.settledAt ?? 0), 0) : undefined;
    cohorts.push({
      cohortId,
      parentSession: sorted[0]!.parent_session,
      createdAt,
      ...(settledAt !== undefined ? { settledAt } : {}),
      members,
    });
  }
  cohorts.sort((a, b) => a.createdAt - b.createdAt || a.cohortId.localeCompare(b.cohortId));
  return cohorts;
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
  if (obj instanceof RegExp) {
    return JSON.stringify(obj.toString());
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

/**
 * Computes a deterministic, key-order-independent, circular-safe signature for a tool call.
 */
export function canonicalToolSignature(toolName: string, input: unknown): string {
  const canonical = stableStringify(input);
  const digest = createHash('sha256').update(`${toolName}\0${canonical}`).digest('hex').slice(0, 24);
  return `${toolName}:${digest}`;
}

function isExemptToolCall(toolName: string, input: unknown): boolean {
  if (toolName === 'work') {
    const action =
      input && typeof input === 'object' && !Array.isArray(input)
        ? (input as Record<string, unknown>).action
        : undefined;
    // Never carry blanket REPEATABLE_TOOLS exemption onto mutating work ops:
    // ONLY read-only `list` / `get` are exempt so a looping agent can never spam `create_child`.
    return action === 'list' || action === 'get';
  }
  if (!REPEATABLE_TOOLS.has(toolName)) return false;
  if (toolName === 'mission_tasks') {
    const action =
      input && typeof input === 'object' && !Array.isArray(input)
        ? (input as Record<string, unknown>).action
        : undefined;
    // Only read-only list/get actions are exempt; mutating or unknown actions remain guarded.
    return action === 'list' || action === 'get';
  }
  if (toolName === 'goal') {
    const action =
      input && typeof input === 'object' && !Array.isArray(input)
        ? (input as Record<string, unknown>).action
        : undefined;
    // Only read-only `goal { action: "status" }` polling is exempt from consecutive tool-loop guards.
    return action === 'status';
  }
  return true;
}

function formatDurationMinutes(ms: number): string {
  const mins = Math.max(1, Math.round(ms / 60_000));
  return `${mins}m`;
}

function formatBatchedCohortSummary(cohort: MissionCohort): string {
  const header = `Cohort ${cohort.cohortId} settled (${cohort.members.length}/${cohort.members.length} sessions):`;
  const lines = cohort.members.map((m) => `- ${m.childSession}: ${m.summary || 'Completed'}`);
  const full = `${header}\n${lines.join('\n')}`;
  if (full.length <= MAX_BATCHED_SUMMARY_CHARS) return full;

  // Keep every cohort member represented within the bounded summary budget.
  const budgetPerLine = Math.max(
    48,
    Math.floor((MAX_BATCHED_SUMMARY_CHARS - header.length - 1) / Math.max(1, cohort.members.length)) - 1,
  );
  const boundedLines = cohort.members.map((m) => {
    const prefix = `- ${m.childSession}: `;
    const textBudget = Math.max(16, budgetPerLine - prefix.length);
    return `${prefix}${capText(m.summary || 'Completed', textBudget)}`;
  });
  const bounded = `${header}\n${boundedLines.join('\n')}`;
  return bounded.length <= MAX_BATCHED_SUMMARY_CHARS
    ? bounded
    : `${bounded.slice(0, MAX_BATCHED_SUMMARY_CHARS - 1)}…`;
}

export class MissionEngine {
  private db: Db;
  readonly work: WorkLedger;
  private now: () => number;
  private stallThresholdMs: number;
  private waitingThresholdMs: number;
  private mailThresholdMs: number;
  private maxAlertsPerIncident: number;
  private loopWarnAt: number;
  private loopStopAt: number;

  private alerts = new Map<string, MissionAlert>();
  private toolLoops = new Map<string, ToolLoopState>();

  constructor(db: Db, opts: MissionEngineOptions = {}) {
    this.db = db;
    this.now = opts.now ?? (() => Date.now());
    this.work = new WorkLedger(db, { now: this.now });
    this.stallThresholdMs = opts.stallThresholdMs ?? DEFAULT_STALL_THRESHOLD_MS;
    this.waitingThresholdMs = opts.waitingThresholdMs ?? DEFAULT_WAITING_THRESHOLD_MS;
    this.mailThresholdMs = opts.mailThresholdMs ?? DEFAULT_MAIL_THRESHOLD_MS;
    this.maxAlertsPerIncident = Math.max(1, opts.maxAlertsPerIncident ?? DEFAULT_MAX_ALERTS_PER_INCIDENT);
    this.loopWarnAt = Math.max(2, opts.loopWarnAt ?? DEFAULT_LOOP_WARN_AT);
    this.loopStopAt = Math.max(this.loopWarnAt + 1, opts.loopStopAt ?? DEFAULT_LOOP_STOP_AT);
  }

  private tx<T>(fn: () => T): T {
    if (this.db.sql.isTransaction) {
      const sp = `sp_mission_${randomUUID().replace(/-/g, '').slice(0, 12)}`;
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
          // Keep the original error.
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
        // Keep the original error.
      }
      throw err;
    }
  }

  // ---- SQLite work_items CRUD & dependency graph (legacy MissionTask adapter) -----------

  private outcomeArtifactsFor(workIds: string[]): Map<string, string> {
    const out = new Map<string, string>();
    if (workIds.length === 0) return out;
    const rows = this.db.sql
      .prepare(
        `SELECT work_id, target FROM work_links
         WHERE kind = 'artifact' AND role = 'outcome' AND work_id IN (${workIds.map(() => '?').join(', ')})
         ORDER BY created_at DESC`,
      )
      .all(...workIds) as Array<{ work_id: string; target: string }>;
    for (const r of rows) {
      if (!out.has(r.work_id)) out.set(r.work_id, r.target);
    }
    return out;
  }

  listTasks(spaceId?: string): MissionTask[] {
    const cleanSpace = optionalTrimmed(spaceId);
    const rows = (
      cleanSpace
        ? this.db.sql
            .prepare(
              'SELECT * FROM work_items WHERE archived_at IS NULL AND space_id = ? ORDER BY created_at ASC, id ASC',
            )
            .all(cleanSpace)
        : this.db.sql
            .prepare('SELECT * FROM work_items WHERE archived_at IS NULL ORDER BY created_at ASC, id ASC')
            .all()
    ) as unknown as WorkTaskRow[];
    const artifacts = this.outcomeArtifactsFor(rows.map((r) => r.id));
    return rows.map((r) => rowToTask(r, artifacts.get(r.id)));
  }

  getTask(id: string): MissionTask | undefined {
    const row = this.db.sql.prepare('SELECT * FROM work_items WHERE id = ?').get(id) as unknown as WorkTaskRow | undefined;
    if (!row) return undefined;
    const link = this.db.sql
      .prepare("SELECT target FROM work_links WHERE work_id = ? AND kind = 'artifact' AND role = 'outcome' ORDER BY created_at DESC LIMIT 1")
      .get(id) as { target: string } | undefined;
    return rowToTask(row, link?.target);
  }

  createTask(input: CreateMissionTaskInput): MissionTask {
    if (typeof input.title !== 'string') {
      throw new DriveError(400, 'Task title is required.');
    }
    const title = input.title.trim();
    if (!title) {
      throw new DriveError(400, 'Task title must not be empty.');
    }
    if (title.length > MAX_TASK_TITLE_CHARS) {
      throw new DriveError(400, `Task title must be ${MAX_TASK_TITLE_CHARS} characters or fewer.`);
    }

    let description: string | undefined;
    if (input.description !== undefined) {
      if (typeof input.description !== 'string') {
        throw new DriveError(400, 'Task description must be a string.');
      }
      const trimmedDesc = input.description.trim();
      if (trimmedDesc.length > MAX_TASK_DESCRIPTION_CHARS) {
        throw new DriveError(400, `Task description must be ${MAX_TASK_DESCRIPTION_CHARS} characters or fewer.`);
      }
      if (trimmedDesc) description = trimmedDesc;
    }

    const spaceId = optionalTrimmed(input.spaceId) ?? DEFAULT_SPACE_ID;
    const rawOwner = optionalTrimmed(input.ownerSession);
    const delegateThread = rawOwner ? this.work.resolveThreadId(rawOwner) : undefined;
    const creatorSession = optionalTrimmed(input.creatorSession);
    const cohortId = optionalTrimmed(input.cohortId);
    const outcomeArtifactId = optionalTrimmed(input.outcomeArtifactId);
    const dependsOn = normalizeIdList(input.dependsOn);

    const id = `task:${randomUUID().slice(0, 10)}`;
    const ts = this.now();
    const actor = creatorSession ?? 'owner';

    return this.tx(() => {
      if (dependsOn.length > 0) {
        this.assertDependenciesValid(id, dependsOn);
      }
      this.db.sql
        .prepare(
          `INSERT INTO work_items (
             id, space_id, project_key, parent_id, title, description, status,
             creator_session, delegate_thread, cohort_id, depends_on_json,
             outcome_note, blocked_note, revision, shipped_at, shipped_by, archived_at,
             created_at, updated_at
           ) VALUES (?, ?, NULL, NULL, ?, ?, 'pending', ?, ?, ?, ?, NULL, NULL, 1, NULL, NULL, NULL, ?, ?)`,
        )
        .run(
          id,
          spaceId,
          title,
          description ?? null,
          creatorSession ?? null,
          delegateThread ?? null,
          cohortId ?? null,
          JSON.stringify(dependsOn),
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
      if (outcomeArtifactId) {
        this.db.sql
          .prepare(
            `INSERT OR IGNORE INTO work_links (work_id, kind, target, role, version, created_by, created_at)
             VALUES (?, 'artifact', ?, 'outcome', NULL, ?, ?)`,
          )
          .run(id, outcomeArtifactId, actor, ts);
      }
      return this.getTask(id)!;
    });
  }

  updateTask(id: string, patch: UpdateMissionTaskPatch, opts?: { force?: boolean }): MissionTask {
    const force = patch.force === true || opts?.force === true;

    return this.tx(() => {
      const existingRow = this.db.sql.prepare('SELECT * FROM work_items WHERE id = ?').get(id) as unknown as WorkTaskRow | undefined;
      if (!existingRow) {
        throw new DriveError(404, `Mission task not found: ${id}`);
      }
      const existing = this.getTask(id)!;

      let nextTitle = existing.title;
      if (patch.title !== undefined) {
        if (typeof patch.title !== 'string') {
          throw new DriveError(400, 'Task title must be a string.');
        }
        const trimmed = patch.title.trim();
        if (!trimmed) {
          throw new DriveError(400, 'Task title must not be empty.');
        }
        if (trimmed.length > MAX_TASK_TITLE_CHARS) {
          throw new DriveError(400, `Task title must be ${MAX_TASK_TITLE_CHARS} characters or fewer.`);
        }
        nextTitle = trimmed;
      }

      let nextDescription = existing.description;
      if (patch.description !== undefined) {
        if (patch.description === null) {
          nextDescription = undefined;
        } else {
          if (typeof patch.description !== 'string') {
            throw new DriveError(400, 'Task description must be a string.');
          }
          const trimmed = patch.description.trim();
          if (trimmed.length > MAX_TASK_DESCRIPTION_CHARS) {
            throw new DriveError(400, `Task description must be ${MAX_TASK_DESCRIPTION_CHARS} characters or fewer.`);
          }
          nextDescription = trimmed || undefined;
        }
      }

      let nextWorkStatus: WorkStatus = existingRow.status as WorkStatus;
      let requestedLegacyStatus: MissionTaskStatus | undefined;
      if (patch.status !== undefined) {
        if (!MISSION_TASK_STATUSES.includes(patch.status)) {
          throw new DriveError(400, `Invalid mission task status: ${String(patch.status)}`);
        }
        requestedLegacyStatus = patch.status;
        nextWorkStatus = legacyTaskStatusToWorkStatus(patch.status);
      }

      let nextOwner = existing.ownerSession;
      if (patch.ownerSession !== undefined) {
        const clean = patch.ownerSession === null ? undefined : optionalTrimmed(patch.ownerSession);
        nextOwner = clean ? this.work.resolveThreadId(clean) : undefined;
      }

      let nextCohort = existing.cohortId;
      if (patch.cohortId !== undefined) {
        nextCohort = patch.cohortId === null ? undefined : optionalTrimmed(patch.cohortId);
      }

      let nextOutcomeNote = existingRow.outcome_note ?? undefined;
      if (patch.outcomeNote !== undefined) {
        if (patch.outcomeNote === null) {
          nextOutcomeNote = undefined;
        } else {
          if (typeof patch.outcomeNote !== 'string') {
            throw new DriveError(400, 'Outcome note must be a string.');
          }
          const capped = capText(patch.outcomeNote, MAX_OUTCOME_NOTE_CHARS);
          nextOutcomeNote = capped || undefined;
        }
      }

      const wasLegacyFailed = existingRow.status === 'blocked' && isLegacyFailedBlockedNote(existingRow.blocked_note);
      const isNowFailed = requestedLegacyStatus === 'failed' || (patch.status === undefined && wasLegacyFailed);

      let nextBlockedNote = existingRow.blocked_note ?? undefined;
      if (isNowFailed) {
        if (patch.outcomeNote === null) {
          nextBlockedNote = LEGACY_FAILED_MARKER;
        } else if (nextOutcomeNote) {
          nextBlockedNote = capText(`${LEGACY_FAILED_MARKER} ${nextOutcomeNote}`, MAX_OUTCOME_NOTE_CHARS);
        } else {
          nextBlockedNote = LEGACY_FAILED_MARKER;
        }
      } else if (nextWorkStatus === 'blocked') {
        if (patch.outcomeNote === null) {
          nextBlockedNote = undefined;
        } else if (patch.outcomeNote !== undefined) {
          nextBlockedNote = nextOutcomeNote;
        } else if (requestedLegacyStatus === 'blocked') {
          nextBlockedNote = nextOutcomeNote;
        }
      } else if (patch.status !== undefined) {
        nextBlockedNote = undefined;
      }

      let nextDependsOn = existing.dependsOn;
      if (patch.dependsOn !== undefined) {
        nextDependsOn = normalizeIdList(patch.dependsOn);
        this.assertDependenciesValid(id, nextDependsOn);
      }

      if (
        (patch.status !== undefined || patch.dependsOn !== undefined) &&
        (nextWorkStatus === 'active' || nextWorkStatus === 'review' || nextWorkStatus === 'done') &&
        !force
      ) {
        const unmet: string[] = [];
        for (const depId of nextDependsOn) {
          const dep = this.getTask(depId);
          if (!dep || dep.status !== 'done') {
            unmet.push(depId);
          }
        }
        if (unmet.length > 0) {
          throw new DriveError(
            409,
            `Cannot mark task "${nextTitle}" as ${patch.status ?? existing.status}: unmet dependencies (${unmet.join(', ')}).`,
          );
        }
      }

      const ts = this.now();
      const shippedAt = nextWorkStatus === 'done' ? ts : null;
      this.db.sql
        .prepare(
          `UPDATE work_items
           SET title = ?, description = ?, status = ?, delegate_thread = ?, cohort_id = ?,
               depends_on_json = ?, outcome_note = ?, blocked_note = ?,
               shipped_at = CASE WHEN ? = 'done' THEN COALESCE(shipped_at, ?) ELSE NULL END,
               shipped_by = CASE WHEN ? = 'done' THEN shipped_by ELSE NULL END,
               revision = revision + 1, updated_at = ?
           WHERE id = ?`,
        )
        .run(
          nextTitle,
          nextDescription ?? null,
          nextWorkStatus,
          nextOwner ?? null,
          nextCohort ?? null,
          JSON.stringify(nextDependsOn),
          nextOutcomeNote ?? null,
          nextBlockedNote ?? null,
          nextWorkStatus,
          shippedAt,
          nextWorkStatus,
          ts,
          id,
        );

      if (patch.ownerSession !== undefined && nextOwner) {
        this.db.sql
          .prepare(
            `INSERT OR IGNORE INTO work_links (work_id, kind, target, role, version, created_by, created_at)
             VALUES (?, 'thread', ?, 'builder', NULL, 'owner', ?)`,
          )
          .run(id, nextOwner, ts);
      }

      if (patch.outcomeArtifactId !== undefined) {
        const nextArtifact = patch.outcomeArtifactId === null ? undefined : optionalTrimmed(patch.outcomeArtifactId);
        const prevOutcomeTargets = (
          this.db.sql
            .prepare("SELECT target FROM work_links WHERE work_id = ? AND kind = 'artifact' AND role = 'outcome'")
            .all(id) as Array<{ target: string }>
        ).map((r) => r.target);
        if (nextArtifact) {
          // Delete only stale outcome links so an unchanged outcomeArtifactId preserves its pinned `version`.
          this.db.sql
            .prepare("DELETE FROM work_links WHERE work_id = ? AND kind = 'artifact' AND role = 'outcome' AND target != ?")
            .run(id, nextArtifact);
          this.db.sql
            .prepare(
              `INSERT OR IGNORE INTO work_links (work_id, kind, target, role, version, created_by, created_at)
               VALUES (?, 'artifact', ?, 'outcome', NULL, 'owner', ?)`,
            )
            .run(id, nextArtifact, ts);
        } else {
          this.db.sql
            .prepare("DELETE FROM work_links WHERE work_id = ? AND kind = 'artifact' AND role = 'outcome'")
            .run(id);
        }
        const removed = prevOutcomeTargets.filter((target) => target !== nextArtifact);
        if (removed.length > 0) {
          reclaimOrphanedArtifacts(this.db.sql, removed);
        }
      }

      return this.getTask(id)!;
    });
  }

  /**
   * Atomically binds `ownerSession` to a mission task and transitions it from `pending` to
   * `active` (`in_progress` in legacy API) if and only if all declared dependencies are already `done`.
   * Real SQLite errors propagate and roll back both updates together.
   */
  bindOwnerAndStartIfReady(
    taskId: string,
    ownerSession: string,
  ): { task: MissionTask; started: boolean } | undefined {
    const cleanTask = optionalTrimmed(taskId);
    const cleanOwner = optionalTrimmed(ownerSession);
    if (!cleanTask || !cleanOwner) return undefined;
    const delegateThread = this.work.resolveThreadId(cleanOwner);

    return this.tx(() => {
      const existingRow = this.db.sql.prepare('SELECT * FROM work_items WHERE id = ?').get(cleanTask) as unknown as WorkTaskRow | undefined;
      if (!existingRow) return undefined;
      const existing = this.getTask(cleanTask)!;

      let nextWorkStatus = existingRow.status;
      let started = false;
      if (existingRow.status === 'pending') {
        const ready = existing.dependsOn.every((depId) => {
          const dep = this.getTask(depId);
          return dep?.status === 'done';
        });
        if (ready) {
          nextWorkStatus = 'active';
          started = true;
        }
      }

      const ts = this.now();
      this.db.sql
        .prepare(
          'UPDATE work_items SET delegate_thread = ?, status = ?, revision = revision + 1, updated_at = ? WHERE id = ?',
        )
        .run(delegateThread, nextWorkStatus, ts, cleanTask);
      this.db.sql
        .prepare(
          `INSERT OR IGNORE INTO work_links (work_id, kind, target, role, version, created_by, created_at)
           VALUES (?, 'thread', ?, 'builder', NULL, 'owner', ?)`,
        )
        .run(cleanTask, delegateThread, ts);

      return { task: this.getTask(cleanTask)!, started };
    });
  }

  deleteTask(id: string): boolean {
    const { data } = this.work.deleteWorkItem(id);
    if (data.deleted) {
      this.alerts.delete(`task_stalled:${id}`);
    }
    return data.deleted;
  }

  isTaskReady(id: string): boolean {
    return this.work.isWorkReady(id);
  }

  private assertDependenciesValid(taskId: string, dependsOn: string[]): void {
    const allRows = this.db.sql.prepare('SELECT id, depends_on_json FROM work_items').all() as {
      id: string;
      depends_on_json: string;
    }[];
    const graph = new Map<string, string[]>();
    for (const row of allRows) {
      graph.set(row.id, parseDependsOn(row.depends_on_json));
    }

    for (const depId of dependsOn) {
      if (depId === taskId) {
        throw new DriveError(400, `Task cannot depend on itself (${taskId}).`);
      }
      if (!graph.has(depId)) {
        throw new DriveError(400, `Dependency task not found: ${depId}`);
      }
    }

    // Check reachability from each requested dependency back to taskId (would form a cycle).
    const visited = new Set<string>();
    const stack = [...dependsOn];
    while (stack.length > 0) {
      const current = stack.pop()!;
      if (current === taskId) {
        throw new DriveError(400, 'Circular task dependency detected.');
      }
      if (visited.has(current)) continue;
      visited.add(current);
      const nextDeps = graph.get(current) ?? [];
      for (const dep of nextDeps) {
        if (!visited.has(dep)) stack.push(dep);
      }
    }
  }

  // ---- Cohort Settlement (mission_cohorts) ----------------------------------------------

  registerCohortMember(
    cohortId: string,
    parentSession: string,
    childSession: string,
    attemptKey?: string,
  ): MissionCohort {
    const cleanCohort = optionalTrimmed(cohortId);
    const cleanParent = optionalTrimmed(parentSession);
    const cleanChild = optionalTrimmed(childSession);
    if (!cleanCohort) throw new DriveError(400, 'cohortId is required.');
    if (!cleanParent) throw new DriveError(400, 'parentSession is required.');
    if (!cleanChild) throw new DriveError(400, 'childSession is required.');

    return this.tx(() => {
      const cleanAttempt = optionalTrimmed(attemptKey);
      const existingMemberRow = this.db.sql
        .prepare('SELECT parent_session, attempt_key FROM mission_cohorts WHERE cohort_id = ? AND child_session = ?')
        .get(cleanCohort, cleanChild) as { parent_session: string; attempt_key: string | null } | undefined;
      if (existingMemberRow) {
        if (existingMemberRow.parent_session !== cleanParent) {
          throw new DriveError(409, `Cohort ${cleanCohort} already belongs to another parent session.`);
        }
        if (cleanAttempt) {
          const existingByAttempt = this.db.sql
            .prepare('SELECT child_session FROM mission_cohorts WHERE cohort_id = ? AND attempt_key = ? LIMIT 1')
            .get(cleanCohort, cleanAttempt) as { child_session: string } | undefined;
          if (existingByAttempt && existingByAttempt.child_session !== cleanChild) {
            throw new DriveError(409, `Attempt ${cleanAttempt} is already registered in cohort ${cleanCohort} for another child session.`);
          }
          const unwound = this.db.sql
            .prepare('DELETE FROM mission_cohort_failures WHERE cohort_id = ? AND attempt_key = ?')
            .run(cleanCohort, cleanAttempt);
          if (Number(unwound.changes) > 0) {
            this.db.sql
              .prepare('UPDATE mission_cohort_meta SET failed_count = MAX(0, failed_count - 1) WHERE cohort_id = ? AND parent_session = ?')
              .run(cleanCohort, cleanParent);
          }
          if (!existingMemberRow.attempt_key) {
            this.db.sql
              .prepare('UPDATE mission_cohorts SET attempt_key = COALESCE(attempt_key, ?) WHERE cohort_id = ? AND child_session = ?')
              .run(cleanAttempt, cleanCohort, cleanChild);
          }
        }
        const rows = this.db.sql
          .prepare('SELECT * FROM mission_cohorts WHERE cohort_id = ?')
          .all(cleanCohort) as unknown as CohortRow[];
        return rowsToCohorts(rows)[0]!;
      }

      const existingMeta = this.db.sql
        .prepare('SELECT parent_session, settled_notified FROM mission_cohort_meta WHERE cohort_id = ?')
        .get(cleanCohort) as { parent_session?: string; settled_notified?: number } | undefined;
      if (existingMeta?.parent_session && existingMeta.parent_session !== cleanParent) {
        throw new DriveError(409, `Cohort ${cleanCohort} already belongs to another parent session.`);
      }
      if (Number(existingMeta?.settled_notified ?? 0) === 1) {
        throw new DriveError(409, `Cohort ${cleanCohort} has already settled; use a new cohortId.`);
      }

      const existingParent = this.db.sql
        .prepare('SELECT parent_session FROM mission_cohorts WHERE cohort_id = ? LIMIT 1')
        .get(cleanCohort) as { parent_session: string } | undefined;
      if (existingParent && existingParent.parent_session !== cleanParent) {
        throw new DriveError(409, `Cohort ${cleanCohort} already belongs to another parent session.`);
      }

      // Mutually exclusive failure vs registration: if this exact attemptKey was previously counted as a failed
      // launch (e.g., answer persistence failed before retry succeeded), unwind its failed_count atomically.
      if (cleanAttempt) {
        const existingByAttempt = this.db.sql
          .prepare('SELECT parent_session, child_session FROM mission_cohorts WHERE cohort_id = ? AND attempt_key = ? LIMIT 1')
          .get(cleanCohort, cleanAttempt) as { parent_session: string; child_session: string } | undefined;
        if (existingByAttempt && existingByAttempt.child_session !== cleanChild) {
          throw new DriveError(409, `Attempt ${cleanAttempt} is already registered in cohort ${cleanCohort} for another child session.`);
        }
        const unwound = this.db.sql
          .prepare('DELETE FROM mission_cohort_failures WHERE cohort_id = ? AND attempt_key = ?')
          .run(cleanCohort, cleanAttempt);
        if (Number(unwound.changes) > 0) {
          this.db.sql
            .prepare('UPDATE mission_cohort_meta SET failed_count = MAX(0, failed_count - 1) WHERE cohort_id = ? AND parent_session = ?')
            .run(cleanCohort, cleanParent);
        }
      }

      const ts = this.now();
      this.db.sql
        .prepare(
          `INSERT OR IGNORE INTO mission_cohorts (
             cohort_id, parent_session, child_session, settled, settled_at, summary, created_at, attempt_key
           ) VALUES (?, ?, ?, 0, NULL, NULL, ?, ?)`,
        )
        .run(cleanCohort, cleanParent, cleanChild, ts, cleanAttempt ?? null);
      if (cleanAttempt) {
        this.db.sql
          .prepare('UPDATE mission_cohorts SET attempt_key = COALESCE(attempt_key, ?) WHERE cohort_id = ? AND child_session = ?')
          .run(cleanAttempt, cleanCohort, cleanChild);
      }

      const rows = this.db.sql
        .prepare('SELECT * FROM mission_cohorts WHERE cohort_id = ?')
        .all(cleanCohort) as unknown as CohortRow[];
      return rowsToCohorts(rows)[0]!;
    });
  }

  /** Looks up an existing durable cohort member registered for `(cohortId, attemptKey)`. */
  findCohortChildByAttempt(
    cohortId: string,
    attemptKey: string,
  ): { parentSession: string; childSession: string; settled: boolean } | undefined {
    const cleanCohort = optionalTrimmed(cohortId);
    const cleanAttempt = optionalTrimmed(attemptKey);
    if (!cleanCohort || !cleanAttempt) return undefined;
    const row = this.db.sql
      .prepare('SELECT parent_session, child_session, settled FROM mission_cohorts WHERE cohort_id = ? AND attempt_key = ? LIMIT 1')
      .get(cleanCohort, cleanAttempt) as { parent_session: string; child_session: string; settled: number } | undefined;
    if (!row) return undefined;
    return { parentSession: row.parent_session, childSession: row.child_session, settled: Number(row.settled) === 1 };
  }

  /** Lists legacy cohort members for `(cohortId, parentSession)` whose `attempt_key` is still null. */
  listNullAttemptCohortMembers(cohortId: string, parentSession: string): string[] {
    const cleanCohort = optionalTrimmed(cohortId);
    const cleanParent = optionalTrimmed(parentSession);
    if (!cleanCohort || !cleanParent) return [];
    const rows = this.db.sql
      .prepare('SELECT child_session FROM mission_cohorts WHERE cohort_id = ? AND parent_session = ? AND attempt_key IS NULL')
      .all(cleanCohort, cleanParent) as Array<{ child_session: string }>;
    return rows.map((r) => r.child_session);
  }

  /** Backfills null `attempt_key` on a loaded legacy cohort member without colliding with another member's attempt key. */
  backfillCohortAttemptKey(childSession: string, attemptKey: string): void {
    const cleanChild = optionalTrimmed(childSession);
    const cleanAttempt = optionalTrimmed(attemptKey);
    if (!cleanChild || !cleanAttempt) return;
    try {
      this.db.sql
        .prepare(
          `UPDATE mission_cohorts
           SET attempt_key = ?
           WHERE child_session = ? AND attempt_key IS NULL
             AND NOT EXISTS (
               SELECT 1 FROM mission_cohorts other
               WHERE other.cohort_id = mission_cohorts.cohort_id AND other.attempt_key = ?
             )`,
        )
        .run(cleanAttempt, cleanChild, cleanAttempt);
    } catch {
      // Non-fatal startup backfill.
    }
  }

  listCohorts(parentSession?: string): MissionCohort[] {
    const cleanParent = optionalTrimmed(parentSession);
    const rows = (
      cleanParent
        ? this.db.sql.prepare('SELECT * FROM mission_cohorts WHERE parent_session = ?').all(cleanParent)
        : this.db.sql.prepare('SELECT * FROM mission_cohorts').all()
    ) as unknown as CohortRow[];
    return rowsToCohorts(rows);
  }

  isInActiveCohort(childSession: string): { cohortId: string; parentSession: string } | undefined {
    const cleanChild = optionalTrimmed(childSession);
    if (!cleanChild) return undefined;
    const row = this.db.sql
      .prepare(
        `SELECT cohort_id, parent_session
         FROM mission_cohorts
         WHERE child_session = ? AND settled = 0
         ORDER BY created_at DESC
         LIMIT 1`,
      )
      .get(cleanChild) as { cohort_id: string; parent_session: string } | undefined;
    return row ? { cohortId: row.cohort_id, parentSession: row.parent_session } : undefined;
  }

  /**
   * Seals the expected member count for a cohort before spawning children so fast children never
   * settle prematurely. Enforces cohort parent ownership so another session cannot mutate it.
   */
  sealCohort(cohortId: string, parentSession: string, expectedCount: number): void {
    const cleanCohort = optionalTrimmed(cohortId);
    const cleanParent = optionalTrimmed(parentSession);
    if (!cleanCohort || !cleanParent) return;
    const count = Math.max(1, Math.min(8, Math.floor(expectedCount)));
    const ts = this.now();
    this.tx(() => {
      const existingMeta = this.db.sql
        .prepare('SELECT parent_session, settled_notified FROM mission_cohort_meta WHERE cohort_id = ?')
        .get(cleanCohort) as { parent_session?: string; settled_notified?: number } | undefined;
      if (existingMeta?.parent_session && existingMeta.parent_session !== cleanParent) {
        throw new DriveError(409, `Cohort ${cleanCohort} belongs to another parent session.`);
      }
      if (Number(existingMeta?.settled_notified ?? 0) === 1) {
        throw new DriveError(409, `Cohort ${cleanCohort} has already settled; use a new cohortId.`);
      }
      const existingMember = this.db.sql
        .prepare('SELECT parent_session FROM mission_cohorts WHERE cohort_id = ? LIMIT 1')
        .get(cleanCohort) as { parent_session?: string } | undefined;
      if (existingMember?.parent_session && existingMember.parent_session !== cleanParent) {
        throw new DriveError(409, `Cohort ${cleanCohort} belongs to another parent session.`);
      }
      this.db.sql
        .prepare(
          `INSERT INTO mission_cohort_meta (cohort_id, parent_session, expected_count, created_at)
           VALUES (?, ?, ?, ?)
           ON CONFLICT(cohort_id) DO UPDATE SET expected_count = MAX(expected_count, excluded.expected_count)`,
        )
        .run(cleanCohort, cleanParent, count, ts);
    });
  }

  /**
   * True when `cohortId` is already sealed/owned by `parentSession` and has not yet emitted
   * its final settlement notice.
   */
  ownsUnsettledCohort(cohortId: string, parentSession: string): boolean {
    const cleanCohort = optionalTrimmed(cohortId);
    const cleanParent = optionalTrimmed(parentSession);
    if (!cleanCohort || !cleanParent) return false;
    const row = this.db.sql
      .prepare('SELECT parent_session, settled_notified FROM mission_cohort_meta WHERE cohort_id = ?')
      .get(cleanCohort) as { parent_session?: string; settled_notified?: number } | undefined;
    return row?.parent_session === cleanParent && Number(row?.settled_notified ?? 0) === 0;
  }

  private syncSettledCohortWork(cohortId: string, parentSession: string, cohort: MissionCohort): void {
    const touched = this.work.touchActivityForCohort(cohortId, parentSession);
    for (const wid of touched) {
      this.alerts.delete(`task_stalled:${wid}`);
    }
    for (const member of cohort.members) {
      for (const wid of this.work.findWorkIdsForSession(member.childSession)) {
        this.alerts.delete(`task_stalled:${wid}`);
      }
    }
  }

  /**
   * Atomically transitions `settled_notified` from `0` to `1` when all expected surviving members
   * are registered and settled. Returns `true` ONLY on the exact settlement transition (never double-flushes).
   */
  private tryTransitionCohortSettled(cohortId: string, parentSession: string, cohort: MissionCohort): boolean {
    const meta = this.db.sql
      .prepare('SELECT expected_count, failed_count, settled_notified FROM mission_cohort_meta WHERE cohort_id = ?')
      .get(cohortId) as { expected_count?: number; failed_count?: number; settled_notified?: number } | undefined;
    if (Number(meta?.settled_notified ?? 0) === 1) return false;
    const expected = Math.max(1, Number(meta?.expected_count ?? 1) - Number(meta?.failed_count ?? 0));
    const settledAll =
      cohort.members.length >= expected && cohort.members.length > 0 && cohort.members.every((m) => m.settled);
    if (!settledAll) return false;
    if (meta) {
      const res = this.db.sql
        .prepare('UPDATE mission_cohort_meta SET settled_notified = 1 WHERE cohort_id = ? AND settled_notified = 0')
        .run(cohortId);
      if (Number(res.changes) > 0) {
        this.syncSettledCohortWork(cohortId, parentSession, cohort);
        return true;
      }
      return false;
    }
    this.db.sql
      .prepare(
        `INSERT OR IGNORE INTO mission_cohort_meta (cohort_id, parent_session, expected_count, failed_count, settled_notified, created_at)
         VALUES (?, ?, ?, 0, 1, ?)`,
      )
      .run(cohortId, parentSession, cohort.members.length, this.now());
    this.syncSettledCohortWork(cohortId, parentSession, cohort);
    return true;
  }

  /**
   * Records a failed or refused worker launch on a sealed cohort by incrementing `failed_count`
   * (deduplicated per `attemptKey` when provided) so the parent session is never stranded behind
   * unfillable slots and never double-flushed on retries.
   */
  recordCohortLaunchFailed(cohortId: string, parentSession: string, attemptKey?: string): CohortSettlementResult {
    const cleanCohort = optionalTrimmed(cohortId);
    const cleanParent = optionalTrimmed(parentSession);
    if (!cleanCohort || !cleanParent) return { settledAll: false };

    return this.tx(() => {
      const meta = this.db.sql
        .prepare('SELECT parent_session, expected_count, failed_count, settled_notified FROM mission_cohort_meta WHERE cohort_id = ?')
        .get(cleanCohort) as { parent_session?: string; expected_count?: number; failed_count?: number; settled_notified?: number } | undefined;
      if (!meta || meta.parent_session !== cleanParent) return { settledAll: false };
      if (Number(meta.settled_notified ?? 0) === 1) return { settledAll: false };

      if (attemptKey) {
        const cleanKey = optionalTrimmed(attemptKey);
        if (cleanKey) {
          // Reject stale launch-failure accounting if this exact attemptKey already succeeded & registered!
          const alreadyRegistered = this.db.sql
            .prepare('SELECT 1 AS ok FROM mission_cohorts WHERE cohort_id = ? AND attempt_key = ?')
            .get(cleanCohort, cleanKey) as { ok?: number } | undefined;
          if (alreadyRegistered?.ok === 1) return { settledAll: false };
          const inserted = this.db.sql
            .prepare('INSERT OR IGNORE INTO mission_cohort_failures (cohort_id, attempt_key, created_at) VALUES (?, ?, ?)')
            .run(cleanCohort, cleanKey, this.now());
          if (Number(inserted.changes) === 0) return { settledAll: false };
        }
      }

      const nextFailed = Number(meta.failed_count ?? 0) + 1;
      this.db.sql
        .prepare('UPDATE mission_cohort_meta SET failed_count = ? WHERE cohort_id = ? AND parent_session = ?')
        .run(nextFailed, cleanCohort, cleanParent);

      const rows = this.db.sql
        .prepare('SELECT * FROM mission_cohorts WHERE cohort_id = ?')
        .all(cleanCohort) as unknown as CohortRow[];
      if (rows.length === 0) return { settledAll: false };

      const cohort = rowsToCohorts(rows)[0]!;
      if (this.tryTransitionCohortSettled(cleanCohort, cleanParent, cohort)) {
        return {
          settledAll: true,
          cohort,
          batchedSummary: formatBatchedCohortSummary(cohort),
        };
      }
      return { settledAll: false, cohort };
    });
  }

  /**
   * True while `parentSession` still has any unsettled cohort child OR any sealed cohort
   * whose surviving expected members (`expected_count - failed_count`) have not yet registered.
   */
  hasUnsettledCohortForParent(parentSession: string): boolean {
    const cleanParent = optionalTrimmed(parentSession);
    if (!cleanParent) return false;
    const unsettled = this.db.sql
      .prepare('SELECT 1 AS ok FROM mission_cohorts WHERE parent_session = ? AND settled = 0 LIMIT 1')
      .get(cleanParent) as { ok?: number } | undefined;
    if (unsettled?.ok === 1) return true;
    const missingExpected = this.db.sql
      .prepare(
        `SELECT 1 AS ok
         FROM mission_cohort_meta m
         WHERE m.parent_session = ?
           AND m.settled_notified = 0
           AND (SELECT COUNT(*) FROM mission_cohorts c WHERE c.cohort_id = m.cohort_id) < MAX(0, m.expected_count - m.failed_count)
           AND ((SELECT COUNT(*) FROM mission_cohorts c WHERE c.cohort_id = m.cohort_id) > 0 OR m.failed_count = 0)
         LIMIT 1`,
      )
      .get(cleanParent) as { ok?: number } | undefined;
    return missingExpected?.ok === 1;
  }

  /**
   * Reconciles abandoned cohort reservations where `parentSession` is idle/exited, has zero
   * remaining unsettled launched children, and never launched the remaining expected slots.
   * Marks those missing slots failed, transitions `settled_notified = 1`, and returns any
   * newly-settled batched summaries so neither cohorts nor Goals deadlock indefinitely.
   */
  reconcileAbandonedCohorts(
    parentSession: string,
  ): Array<{ cohortId: string; settledAll: boolean; batchedSummary?: string; lastChildSession?: string }> {
    const cleanParent = optionalTrimmed(parentSession);
    if (!cleanParent) return [];
    return this.tx(() => {
      const candidates = this.db.sql
        .prepare(
          `SELECT m.cohort_id, m.expected_count, m.failed_count
           FROM mission_cohort_meta m
           WHERE m.parent_session = ?
             AND m.settled_notified = 0
             AND NOT EXISTS (SELECT 1 FROM mission_cohorts c WHERE c.cohort_id = m.cohort_id AND c.settled = 0)
             AND (SELECT COUNT(*) FROM mission_cohorts c WHERE c.cohort_id = m.cohort_id) < MAX(0, m.expected_count - m.failed_count)`,
        )
        .all(cleanParent) as unknown as Array<{ cohort_id: string; expected_count: number; failed_count: number }>;

      const out: Array<{ cohortId: string; settledAll: boolean; batchedSummary?: string; lastChildSession?: string }> = [];
      for (const c of candidates) {
        const rows = this.db.sql
          .prepare('SELECT * FROM mission_cohorts WHERE cohort_id = ?')
          .all(c.cohort_id) as unknown as CohortRow[];
        const memberCount = rows.length;
        const nextFailed = Math.max(Number(c.failed_count ?? 0), Math.max(0, Number(c.expected_count ?? 0) - memberCount));
        const res = this.db.sql
          .prepare('UPDATE mission_cohort_meta SET failed_count = ?, settled_notified = 1 WHERE cohort_id = ? AND settled_notified = 0')
          .run(nextFailed, c.cohort_id);
        if (Number(res.changes) === 0) continue;
        if (memberCount > 0) {
          const cohort = rowsToCohorts(rows)[0]!;
          out.push({
            cohortId: c.cohort_id,
            settledAll: true,
            batchedSummary: formatBatchedCohortSummary(cohort),
            lastChildSession: cohort.members[cohort.members.length - 1]?.childSession,
          });
        } else {
          out.push({ cohortId: c.cohort_id, settledAll: false });
        }
      }
      return out;
    });
  }

  recordCohortChildSettled(childSession: string, summary: string): CohortSettlementResult {
    const cleanChild = optionalTrimmed(childSession);
    if (!cleanChild) return { settledAll: false };

    return this.tx(() => {
      const active = this.db.sql
        .prepare(
          `SELECT cohort_id, parent_session
           FROM mission_cohorts
           WHERE child_session = ? AND settled = 0
           ORDER BY created_at DESC
           LIMIT 1`,
        )
        .get(cleanChild) as { cohort_id: string; parent_session: string } | undefined;

      if (!active) return { settledAll: false };

      const boundedSummary = capText(typeof summary === 'string' ? summary : '', MAX_COHORT_SUMMARY_CHARS);
      const ts = this.now();
      this.db.sql
        .prepare(
          `UPDATE mission_cohorts
           SET settled = 1, settled_at = ?, summary = ?
           WHERE cohort_id = ? AND child_session = ?`,
        )
        .run(ts, boundedSummary, active.cohort_id, cleanChild);

      const rows = this.db.sql
        .prepare('SELECT * FROM mission_cohorts WHERE cohort_id = ?')
        .all(active.cohort_id) as unknown as CohortRow[];
      const cohort = rowsToCohorts(rows)[0]!;
      if (!this.tryTransitionCohortSettled(active.cohort_id, active.parent_session, cohort)) {
        return { settledAll: false, cohort };
      }
      return {
        settledAll: true,
        cohort,
        batchedSummary: formatBatchedCohortSummary(cohort),
      };
    });
  }

  /**
   * Immediately releases a child session from active cohort batching when it hits a blocker
   * (`needs-you` / approval / error) or is stopped by its parent, and returns cohort settlement
   * status + `batchedSummary` if releasing this child completes the cohort.
   */
  releaseCohortOnBlocker(
    childSession: string,
    summary = 'Blocked — needs user',
  ): ({ cohortId: string; parentSession: string } & Partial<CohortSettlementResult>) | undefined {
    const cleanChild = optionalTrimmed(childSession);
    if (!cleanChild) return undefined;
    const boundedSummary = capText(typeof summary === 'string' && summary.trim() ? summary.trim() : 'Blocked — needs user', MAX_COHORT_SUMMARY_CHARS);

    return this.tx(() => {
      const active = this.db.sql
        .prepare(
          `SELECT cohort_id, parent_session
           FROM mission_cohorts
           WHERE child_session = ? AND settled = 0
           ORDER BY created_at DESC
           LIMIT 1`,
        )
        .get(cleanChild) as { cohort_id: string; parent_session: string } | undefined;
      if (!active) return undefined;

      const ts = this.now();
      this.db.sql
        .prepare(
          `UPDATE mission_cohorts
           SET settled = 1, settled_at = ?, summary = COALESCE(summary, ?)
           WHERE cohort_id = ? AND child_session = ?`,
        )
        .run(ts, boundedSummary, active.cohort_id, cleanChild);

      const rows = this.db.sql
        .prepare('SELECT * FROM mission_cohorts WHERE cohort_id = ?')
        .all(active.cohort_id) as unknown as CohortRow[];
      const cohort = rowsToCohorts(rows)[0]!;
      const settledAll = this.tryTransitionCohortSettled(active.cohort_id, active.parent_session, cohort);
      return {
        cohortId: active.cohort_id,
        parentSession: active.parent_session,
        ...(settledAll ? { settledAll: true, cohort, batchedSummary: formatBatchedCohortSummary(cohort) } : {}),
      };
    });
  }

  // ---- Deterministic Zero-Token Host Stall Watchdog -------------------------------------

  /** Resolves all physical session IDs (active segment first, then all segments & root) for a logical thread ID. */
  private resolveThreadSessionIds(threadId: string): string[] {
    const ordered: string[] = [];
    const seen = new Set<string>();
    const add = (sid: string | null | undefined) => {
      const clean = sid?.trim();
      if (!clean || seen.has(clean)) return;
      seen.add(clean);
      ordered.push(clean);
    };
    const active = this.db.sql
      .prepare('SELECT active_session_id FROM thread_active WHERE thread_id = ?')
      .get(threadId) as { active_session_id: string } | undefined;
    add(active?.active_session_id);
    const segments = this.db.sql
      .prepare('SELECT session_id FROM thread_segments WHERE thread_id = ? ORDER BY seq DESC')
      .all(threadId) as Array<{ session_id: string }>;
    for (const seg of segments) add(seg.session_id);
    add(threadId);
    return ordered;
  }

  evaluateStalls(signals: StallCheckInput): MissionAlert[] {
    const now = this.now();
    const sessionsById = new Map<string, StallSessionSignal>();
    for (const s of signals.sessions) {
      sessionsById.set(s.id, s);
    }

    const detected = new Map<string, Omit<MissionAlert, 'alertCount' | 'dismissed'>>();

    // 1. task_stalled: active work items (strictly status = 'active', never 'review'!)
    // whose delegate thread has no active physical session segment.
    const activeWorkItems = this.work.listWorkItems({ status: 'active' });
    for (const item of activeWorkItems) {
      const candidateIds = item.delegateThread ? this.resolveThreadSessionIds(item.delegateThread) : [];
      const matchingOwners = candidateIds
        .map((sid) => sessionsById.get(sid))
        .filter((s): s is StallSessionSignal => s !== undefined);
      const anyActive = matchingOwners.some((s) => s.status !== 'idle' && s.status !== 'not-running');
      if (anyActive) continue;

      const owner = matchingOwners[0];
      const latestOwnerActivity = matchingOwners.reduce((max, s) => Math.max(max, s.lastActivity), 0);
      const since = Math.max(item.updatedAt, latestOwnerActivity);
      const elapsed = now - since;
      if (elapsed < this.stallThresholdMs) continue;

      const id = `task_stalled:${item.id}`;
      const detail = owner
        ? `Owner “${owner.title}” is ${owner.status} while task remains in progress (${formatDurationMinutes(elapsed)}).`
        : `Marked in progress without an active owner session (${formatDurationMinutes(elapsed)}).`;
      detected.set(id, {
        id,
        kind: 'task_stalled',
        ...(owner ? { sessionId: owner.id } : item.delegateThread ? { sessionId: item.delegateThread } : {}),
        taskId: item.id,
        title: `Task stalled: ${item.title}`,
        detail,
        since,
      });
    }

    // 2. child_waiting: spawned child session waiting on Oskar / attention kind past threshold.
    for (const session of signals.sessions) {
      if (!session.parent) continue;
      const needsAttention =
        session.status === 'waiting' ||
        (session.attention !== undefined && ATTENTION_WAITING_KINDS.has(session.attention));
      if (!needsAttention) continue;

      const elapsed = now - session.lastActivity;
      if (elapsed < this.waitingThresholdMs) continue;

      const id = `child_waiting:${session.id}`;
      const reason =
        session.waitingFor?.trim() ||
        session.error?.trim() ||
        (session.attention && session.attention !== 'none' ? `Waiting on ${session.attention}` : 'Waiting for input');
      detected.set(id, {
        id,
        kind: 'child_waiting',
        sessionId: session.id,
        title: `Child waiting: ${session.title}`,
        detail: `${capText(reason, 200)} (${formatDurationMinutes(elapsed)})`,
        since: session.lastActivity,
      });
    }

    // 3. mail_blocked: sessions with held/blocked agent mail past threshold.
    for (const mail of signals.blockedMail ?? []) {
      const elapsed = now - mail.since;
      if (elapsed < this.mailThresholdMs) continue;

      const id = `mail_blocked:${mail.sessionId}`;
      detected.set(id, {
        id,
        kind: 'mail_blocked',
        sessionId: mail.sessionId,
        title: `Mail blocked: ${mail.title}`,
        detail: `${capText(mail.reason, 200)} (${formatDurationMinutes(elapsed)})`,
        since: mail.since,
      });
    }

    // Auto-clear stall alerts whose underlying condition has resolved.
    for (const [id, alert] of this.alerts) {
      if (STALL_ALERT_KINDS.has(alert.kind) && !detected.has(id)) {
        this.alerts.delete(id);
      }
    }

    // Surface new/continuing incidents respecting dismissal & anti-spam cap.
    const surfaced: MissionAlert[] = [];
    for (const [id, next] of detected) {
      const existing = this.alerts.get(id);
      if (!existing) {
        const created: MissionAlert = { ...next, alertCount: 1 };
        this.alerts.set(id, created);
        surfaced.push({ ...created });
        continue;
      }

      // Refresh metadata while keeping dismissal & alertCount intact.
      existing.title = next.title;
      existing.detail = next.detail;
      existing.since = next.since;
      existing.sessionId = next.sessionId;
      existing.taskId = next.taskId;

      if (existing.dismissed) continue;
      if (existing.alertCount < this.maxAlertsPerIncident) {
        existing.alertCount += 1;
        surfaced.push({ ...existing });
      }
    }

    return surfaced;
  }

  dismissAlert(id: string): boolean {
    const alert = this.alerts.get(id);
    if (!alert) return false;
    alert.dismissed = true;
    return true;
  }

  activeAlerts(): MissionAlert[] {
    const out: MissionAlert[] = [];
    for (const alert of this.alerts.values()) {
      if (!alert.dismissed) out.push({ ...alert });
    }
    out.sort((a, b) => a.since - b.since || a.id.localeCompare(b.id));
    return out;
  }

  // ---- Deterministic Tool-Loop Guard ----------------------------------------------------

  recordToolCall(sessionId: string, toolName: string, input: unknown): ToolLoopDecision {
    if (isExemptToolCall(toolName, input)) {
      this.toolLoops.delete(sessionId);
      return { action: 'ok' };
    }

    const signature = canonicalToolSignature(toolName, input);
    const now = this.now();
    const prev = this.toolLoops.get(sessionId);

    let state: ToolLoopState;
    if (prev && prev.signature === signature) {
      state = { ...prev, count: prev.count + 1 };
    } else {
      state = { signature, toolName, count: 1, since: now };
    }
    this.toolLoops.set(sessionId, state);

    if (state.count === this.loopWarnAt) {
      return {
        action: 'warn',
        count: state.count,
        toolName,
        message: `Repeated identical ${toolName} call ${state.count} times in a row. Check whether inputs or strategy need to change.`,
      };
    }

    if (state.count >= this.loopStopAt) {
      const alertId = `tool_loop:${sessionId}`;
      const existing = this.alerts.get(alertId);
      const alertCount = existing ? Math.min(this.maxAlertsPerIncident, existing.alertCount + 1) : 1;
      const alert: MissionAlert = {
        id: alertId,
        kind: 'tool_loop',
        sessionId,
        title: `Tool loop detected (${toolName})`,
        detail: `Session repeated the exact same ${toolName} call ${state.count} consecutive times.`,
        since: state.since,
        alertCount,
      };
      this.alerts.set(alertId, alert);
      return {
        action: 'interrupt',
        count: state.count,
        toolName,
        alert: { ...alert },
      };
    }

    return { action: 'ok' };
  }

  resetToolLoop(sessionId: string): void {
    this.toolLoops.delete(sessionId);
    this.alerts.delete(`tool_loop:${sessionId}`);
  }

  // ---- Snapshot -------------------------------------------------------------------------

  snapshot(spaceId?: string): MissionSnapshot {
    return {
      tasks: this.listTasks(spaceId),
      cohorts: this.listCohorts(),
      alerts: this.activeAlerts(),
    };
  }
}
