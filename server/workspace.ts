// Host-owned Declarative Workspace Spec Engine (SQLite-backed).
//
// Treats each Space's workspace composition as a versioned, host-validated, live-mutable
// artifact with atomic history snapshots, Undo, and Undo-safe Reset. Both Oskar (via HTTP)
// and agents (via MCP tools) mutate the workspace through the exact same strict validation
// boundary, never bypassing host invariants or UI layout constraints.

import { randomUUID } from 'node:crypto';
import {
  WORKSPACE_ENVIRONMENTS,
  WORKSPACE_MODES,
  WORKSPACE_SLOT_KINDS,
  type WorkspaceEnvironment,
  type WorkspaceMode,
  type WorkspaceMutationPatch,
  type WorkspaceSlot,
  type WorkspaceSlotKind,
  type WorkspaceSpec,
  type WorkspaceStateResponse,
} from '../shared/types.ts';
import type { Db } from './db.ts';
import { DriveError } from './driver.ts';
import { DEFAULT_SPACE_ID } from './spaces.ts';

export const MAX_WORKSPACE_SLOTS = 4;
export const MAX_WORKSPACE_HISTORY = 25;
export const MAX_TITLE_CHARS = 80;
export const MAX_NOTE_CHARS = 240;
export const MAX_SLOT_REF_CHARS = 128;

const SLOT_ID_RE = /^[a-zA-Z0-9][a-zA-Z0-9_-]{0,47}$/;
// ASCII C0 control characters (0x00-0x1F) and DEL (0x7F).
const CONTROL_CHAR_RE = /[\u0000-\u001f\u007f]/;

const MODE_SET = new Set<string>(WORKSPACE_MODES);
const ENVIRONMENT_SET = new Set<string>(WORKSPACE_ENVIRONMENTS);
const SLOT_KIND_SET = new Set<string>(WORKSPACE_SLOT_KINDS);

export interface WorkspacePreset {
  id: string;
  name: string;
  description: string;
  patch: WorkspaceMutationPatch;
}

export const WORKSPACE_PRESETS: readonly WorkspacePreset[] = [
  {
    id: 'focus',
    name: 'Focus',
    description: 'Single-thread stage with the workspace rail visible.',
    patch: {
      title: 'Focus',
      mode: 'focus',
      environment: 'obsidian',
      showRail: true,
      slots: [{ id: 'main', kind: 'thread', title: 'Active Thread', weight: 1 }],
    },
  },
  {
    id: 'review-cockpit',
    name: 'Review Cockpit',
    description: 'Split stage pairing the active thread alongside uncommitted changes.',
    patch: {
      title: 'Review Cockpit',
      mode: 'split',
      environment: 'twilight',
      showRail: true,
      slots: [
        { id: 'thread', kind: 'thread', title: 'Thread', weight: 1.4 },
        { id: 'changes', kind: 'changes', title: 'Changes', weight: 1 },
      ],
    },
  },
  {
    id: 'command-deck',
    name: 'Command Deck',
    description: 'Four-slot command grid combining thread, mission board, changes, and terminal.',
    patch: {
      title: 'Command Deck',
      mode: 'grid',
      environment: 'midnight',
      showRail: true,
      slots: [
        { id: 'thread', kind: 'thread', title: 'Lead Thread', weight: 1.5 },
        { id: 'mission', kind: 'mission', title: 'Mission Board', weight: 1 },
        { id: 'changes', kind: 'changes', title: 'Changes', weight: 1 },
        { id: 'terminal', kind: 'terminal', title: 'Terminal', weight: 1 },
      ],
    },
  },
  {
    id: 'zen-takeover',
    name: 'Zen Takeover',
    description: 'Full-stage takeover with the rail tucked away for deep work.',
    patch: {
      title: 'Zen Takeover',
      mode: 'takeover',
      environment: 'dawn',
      showRail: false,
      slots: [{ id: 'stage', kind: 'thread', title: 'Focus Stage', weight: 1 }],
    },
  },
];

export interface WorkspaceStoreOptions {
  /** Injectable clock for deterministic timestamps in tests (defaults to `Date.now`). */
  now?: () => number;
}

export interface WorkspaceMutationActor {
  by: 'human' | 'agent';
  sessionId?: string;
}

interface WorkspaceSpecRow {
  space_id: string;
  revision: number;
  spec_json: string;
  updated_at: number;
}

interface WorkspaceHistoryRow {
  id: number;
  spec_json: string;
}

function isWorkspaceMode(value: unknown): value is WorkspaceMode {
  return typeof value === 'string' && MODE_SET.has(value);
}

function isWorkspaceEnvironment(value: unknown): value is WorkspaceEnvironment {
  return typeof value === 'string' && ENVIRONMENT_SET.has(value);
}

function isWorkspaceSlotKind(value: unknown): value is WorkspaceSlotKind {
  return typeof value === 'string' && SLOT_KIND_SET.has(value);
}

function normalizeSpaceId(spaceId?: string): string {
  if (spaceId === undefined) return DEFAULT_SPACE_ID;
  if (typeof spaceId !== 'string') {
    throw new DriveError(400, 'Space ID must be a string.');
  }
  if (CONTROL_CHAR_RE.test(spaceId)) {
    throw new DriveError(400, 'Space ID must not contain control characters.');
  }
  const trimmed = spaceId.trim();
  if (!trimmed) return DEFAULT_SPACE_ID;
  if (trimmed.length > MAX_SLOT_REF_CHARS) {
    throw new DriveError(400, `Space ID must be ${MAX_SLOT_REF_CHARS} characters or fewer.`);
  }
  return trimmed;
}

function validateOptionalRef(raw: unknown, fieldName: string, slotIndex: number): string | undefined {
  if (raw === undefined || raw === null) return undefined;
  if (typeof raw !== 'string') {
    throw new DriveError(400, `Workspace slot ${slotIndex + 1} ${fieldName} must be a string.`);
  }
  if (CONTROL_CHAR_RE.test(raw)) {
    throw new DriveError(400, `Workspace slot ${slotIndex + 1} ${fieldName} must not contain control characters.`);
  }
  const trimmed = raw.trim();
  if (trimmed.length > MAX_SLOT_REF_CHARS) {
    throw new DriveError(
      400,
      `Workspace slot ${slotIndex + 1} ${fieldName} must be ${MAX_SLOT_REF_CHARS} characters or fewer.`,
    );
  }
  return trimmed || undefined;
}

function clampWeight(weight: number): number {
  const clamped = Math.min(4, Math.max(1, weight));
  return Math.round(clamped * 100) / 100;
}

function cloneSlots(slots: readonly WorkspaceSlot[]): WorkspaceSlot[] {
  return slots.map((slot) => ({ ...slot }));
}

function normalizeOptionalSession(raw: string | undefined): string | undefined {
  if (typeof raw !== 'string') return undefined;
  if (CONTROL_CHAR_RE.test(raw)) return undefined;
  const trimmed = raw.trim();
  if (!trimmed || trimmed.length > MAX_SLOT_REF_CHARS) return undefined;
  return trimmed;
}

/** Builds the canonical revision-0 default WorkspaceSpec for a Space. */
export function createDefaultWorkspaceSpec(spaceId: string, now?: number): WorkspaceSpec {
  const sid = normalizeSpaceId(spaceId);
  return {
    spaceId: sid,
    revision: 0,
    mode: 'focus',
    environment: 'obsidian',
    showRail: true,
    slots: [],
    updatedBy: 'default',
    updatedAt: now ?? 0,
  };
}

/**
 * Strictly validates an untrusted workspace mutation patch from HTTP or MCP agent tools.
 * Throws `DriveError(400, ...)` on any invalid type, enum value, slot slug, duplicate ID,
 * control character, or length violation.
 */
export function validateWorkspacePatch(raw: unknown): WorkspaceMutationPatch {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    throw new DriveError(400, 'Workspace patch must be an object.');
  }

  const obj = raw as Record<string, unknown>;
  const patch: WorkspaceMutationPatch = {};

  if (obj.title !== undefined) {
    if (obj.title === null) {
      patch.title = null;
    } else if (typeof obj.title !== 'string') {
      throw new DriveError(400, 'Workspace title must be a string or null.');
    } else {
      const trimmed = obj.title.trim();
      if (trimmed.length > MAX_TITLE_CHARS) {
        throw new DriveError(400, `Workspace title must be ${MAX_TITLE_CHARS} characters or fewer.`);
      }
      patch.title = trimmed === '' ? null : trimmed;
    }
  }

  if (obj.mode !== undefined) {
    if (!isWorkspaceMode(obj.mode)) {
      throw new DriveError(
        400,
        `Invalid workspace mode "${String(obj.mode)}". Allowed modes: ${WORKSPACE_MODES.join(', ')}.`,
      );
    }
    patch.mode = obj.mode;
  }

  if (obj.environment !== undefined) {
    if (!isWorkspaceEnvironment(obj.environment)) {
      throw new DriveError(
        400,
        `Invalid workspace environment "${String(obj.environment)}". Allowed environments: ${WORKSPACE_ENVIRONMENTS.join(', ')}.`,
      );
    }
    patch.environment = obj.environment;
  }

  if (obj.showRail !== undefined) {
    if (typeof obj.showRail !== 'boolean') {
      throw new DriveError(400, 'Workspace showRail must be a boolean.');
    }
    patch.showRail = obj.showRail;
  }

  if (obj.note !== undefined) {
    if (obj.note === null) {
      patch.note = null;
    } else if (typeof obj.note !== 'string') {
      throw new DriveError(400, 'Workspace note must be a string or null.');
    } else {
      const trimmed = obj.note.trim();
      if (trimmed.length > MAX_NOTE_CHARS) {
        throw new DriveError(400, `Workspace note must be ${MAX_NOTE_CHARS} characters or fewer.`);
      }
      patch.note = trimmed === '' ? null : trimmed;
    }
  }

  if (obj.slots !== undefined) {
    if (!Array.isArray(obj.slots)) {
      throw new DriveError(400, 'Workspace slots must be an array.');
    }
    if (obj.slots.length > MAX_WORKSPACE_SLOTS) {
      throw new DriveError(400, `Workspace may contain at most ${MAX_WORKSPACE_SLOTS} slots.`);
    }

    const validatedSlots: WorkspaceSlot[] = [];
    const seenIds = new Set<string>();

    for (let i = 0; i < obj.slots.length; i++) {
      const item = obj.slots[i];
      if (!item || typeof item !== 'object' || Array.isArray(item)) {
        throw new DriveError(400, `Workspace slot ${i + 1} must be an object.`);
      }
      const slot = item as Record<string, unknown>;

      if (typeof slot.id !== 'string' || !SLOT_ID_RE.test(slot.id)) {
        throw new DriveError(
          400,
          `Workspace slot ${i + 1} id must be a non-empty slug matching /^[a-zA-Z0-9][a-zA-Z0-9_-]{0,47}$/.`,
        );
      }
      if (seenIds.has(slot.id)) {
        throw new DriveError(400, `Duplicate workspace slot id: "${slot.id}".`);
      }
      seenIds.add(slot.id);

      if (!isWorkspaceSlotKind(slot.kind)) {
        throw new DriveError(
          400,
          `Invalid workspace slot ${i + 1} kind "${String(slot.kind)}". Allowed kinds: ${WORKSPACE_SLOT_KINDS.join(', ')}.`,
        );
      }

      let title: string | undefined;
      if (slot.title !== undefined && slot.title !== null) {
        if (typeof slot.title !== 'string') {
          throw new DriveError(400, `Workspace slot ${i + 1} title must be a string.`);
        }
        const trimmedTitle = slot.title.trim();
        if (trimmedTitle.length > MAX_TITLE_CHARS) {
          throw new DriveError(
            400,
            `Workspace slot ${i + 1} title must be ${MAX_TITLE_CHARS} characters or fewer.`,
          );
        }
        if (trimmedTitle) title = trimmedTitle;
      }

      const sessionId = validateOptionalRef(slot.sessionId, 'sessionId', i);
      const artifactId = validateOptionalRef(slot.artifactId, 'artifactId', i);
      const widgetId = validateOptionalRef(slot.widgetId, 'widgetId', i);

      let weight: number | undefined;
      if (slot.weight !== undefined && slot.weight !== null) {
        if (typeof slot.weight !== 'number' || !Number.isFinite(slot.weight)) {
          throw new DriveError(400, `Workspace slot ${i + 1} weight must be a finite number.`);
        }
        weight = clampWeight(slot.weight);
      }

      let pinned: boolean | undefined;
      if (slot.pinned !== undefined && slot.pinned !== null) {
        if (typeof slot.pinned !== 'boolean') {
          throw new DriveError(400, `Workspace slot ${i + 1} pinned must be a boolean.`);
        }
        if (slot.pinned) pinned = true;
      }

      validatedSlots.push({
        id: slot.id,
        kind: slot.kind,
        ...(title !== undefined ? { title } : {}),
        ...(sessionId !== undefined ? { sessionId } : {}),
        ...(artifactId !== undefined ? { artifactId } : {}),
        ...(widgetId !== undefined ? { widgetId } : {}),
        ...(weight !== undefined ? { weight } : {}),
        ...(pinned ? { pinned: true } : {}),
      });
    }

    patch.slots = validatedSlots;
  }

  return patch;
}

function parseStoredSpec(specJson: string, fallbackSpaceId: string): WorkspaceSpec {
  try {
    const parsed: unknown = JSON.parse(specJson);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      return createDefaultWorkspaceSpec(fallbackSpaceId);
    }
    const obj = parsed as Record<string, unknown>;
    const revision = typeof obj.revision === 'number' && Number.isInteger(obj.revision) && obj.revision >= 0 ? obj.revision : 0;
    const mode: WorkspaceMode = isWorkspaceMode(obj.mode) ? obj.mode : 'focus';
    const environment: WorkspaceEnvironment = isWorkspaceEnvironment(obj.environment) ? obj.environment : 'obsidian';
    const showRail = typeof obj.showRail === 'boolean' ? obj.showRail : true;
    const updatedBy: WorkspaceSpec['updatedBy'] =
      obj.updatedBy === 'human' || obj.updatedBy === 'agent' || obj.updatedBy === 'default' ? obj.updatedBy : 'default';
    const updatedAt = typeof obj.updatedAt === 'number' && Number.isFinite(obj.updatedAt) ? obj.updatedAt : 0;

    let slots: WorkspaceSlot[] = [];
    if (Array.isArray(obj.slots)) {
      try {
        const validated = validateWorkspacePatch({ slots: obj.slots });
        slots = validated.slots ?? [];
      } catch {
        slots = [];
      }
    }

    const title = typeof obj.title === 'string' && obj.title.trim() ? obj.title.trim().slice(0, MAX_TITLE_CHARS) : undefined;
    const note = typeof obj.note === 'string' && obj.note.trim() ? obj.note.trim().slice(0, MAX_NOTE_CHARS) : undefined;
    const updatedBySession =
      updatedBy === 'agent' && typeof obj.updatedBySession === 'string'
        ? normalizeOptionalSession(obj.updatedBySession)
        : undefined;

    return {
      spaceId: fallbackSpaceId,
      revision,
      ...(title !== undefined ? { title } : {}),
      mode,
      environment,
      showRail,
      slots,
      updatedBy,
      ...(updatedBySession !== undefined ? { updatedBySession } : {}),
      ...(note !== undefined ? { note } : {}),
      updatedAt,
    };
  } catch {
    return createDefaultWorkspaceSpec(fallbackSpaceId);
  }
}

export class WorkspaceStore {
  private readonly db: Db;
  private readonly now: () => number;

  constructor(db: Db, options?: WorkspaceStoreOptions) {
    this.db = db;
    this.now = options?.now ?? (() => Date.now());
  }

  private tx<T>(fn: () => T): T {
    if (this.db.sql.isTransaction) {
      const sp = `sp_workspace_${randomUUID().replace(/-/g, '').slice(0, 12)}`;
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

  private readSpec(sid: string): WorkspaceSpec {
    const row = this.db.sql
      .prepare('SELECT space_id, revision, spec_json, updated_at FROM workspace_specs WHERE space_id = ?')
      .get(sid) as unknown as WorkspaceSpecRow | undefined;
    if (!row) return createDefaultWorkspaceSpec(sid);
    return parseStoredSpec(row.spec_json, sid);
  }

  private readHistoryCount(sid: string): number {
    const row = this.db.sql
      .prepare('SELECT COUNT(*) AS n FROM workspace_spec_history WHERE space_id = ?')
      .get(sid) as unknown as { n: number } | undefined;
    return Number(row?.n ?? 0);
  }

  private readState(sid: string): WorkspaceStateResponse {
    const spec = this.readSpec(sid);
    const historyCount = this.readHistoryCount(sid);
    return {
      spec,
      canUndo: historyCount > 0,
      historyCount,
    };
  }

  private pushHistory(sid: string, spec: WorkspaceSpec, ts: number): void {
    this.db.sql
      .prepare('INSERT INTO workspace_spec_history (space_id, revision, spec_json, created_at) VALUES (?, ?, ?, ?)')
      .run(sid, spec.revision, JSON.stringify(spec), ts);

    this.db.sql
      .prepare(
        `DELETE FROM workspace_spec_history
         WHERE space_id = ?
           AND id NOT IN (
             SELECT id FROM workspace_spec_history
             WHERE space_id = ?
             ORDER BY id DESC
             LIMIT ?
           )`,
      )
      .run(sid, sid, MAX_WORKSPACE_HISTORY);
  }

  private upsertSpec(sid: string, spec: WorkspaceSpec): void {
    this.db.sql
      .prepare(
        `INSERT INTO workspace_specs (space_id, revision, spec_json, updated_at)
         VALUES (?, ?, ?, ?)
         ON CONFLICT(space_id) DO UPDATE SET
           revision = excluded.revision,
           spec_json = excluded.spec_json,
           updated_at = excluded.updated_at`,
      )
      .run(sid, spec.revision, JSON.stringify(spec), spec.updatedAt);
  }

  /** Reads the active declarative WorkspaceSpec for a Space (defaults to revision 0 if unset). */
  getSpec(spaceId?: string): WorkspaceSpec {
    const sid = normalizeSpaceId(spaceId);
    return this.readSpec(sid);
  }

  /** Reads the full WorkspaceStateResponse including Undo availability and history depth. */
  getState(spaceId?: string): WorkspaceStateResponse {
    const sid = normalizeSpaceId(spaceId);
    return this.readState(sid);
  }

  /**
   * Validates and atomically applies a workspace mutation patch for a Space, recording the
   * prior spec on `workspace_spec_history` for Undo and enforcing `MAX_WORKSPACE_HISTORY`.
   */
  mutate(spaceId: string | undefined, rawPatch: unknown, actor: WorkspaceMutationActor): WorkspaceStateResponse {
    const sid = normalizeSpaceId(spaceId);
    const patch = validateWorkspacePatch(rawPatch);
    const by: 'human' | 'agent' = actor.by === 'agent' ? 'agent' : 'human';
    const updatedBySession = by === 'agent' ? normalizeOptionalSession(actor.sessionId) : undefined;

    return this.tx(() => {
      const ts = this.now();
      const current = this.readSpec(sid);

      this.pushHistory(sid, current, ts);

      const nextTitle =
        patch.title === undefined ? current.title : patch.title === null || patch.title === '' ? undefined : patch.title;
      const nextNote =
        patch.note === undefined ? current.note : patch.note === null || patch.note === '' ? undefined : patch.note;

      const next: WorkspaceSpec = {
        spaceId: sid,
        revision: current.revision + 1,
        ...(nextTitle !== undefined ? { title: nextTitle } : {}),
        mode: patch.mode ?? current.mode,
        environment: patch.environment ?? current.environment,
        showRail: patch.showRail ?? current.showRail,
        slots: patch.slots !== undefined ? cloneSlots(patch.slots) : cloneSlots(current.slots),
        updatedBy: by,
        ...(updatedBySession !== undefined ? { updatedBySession } : {}),
        ...(nextNote !== undefined ? { note: nextNote } : {}),
        updatedAt: ts,
      };

      this.upsertSpec(sid, next);
      return this.readState(sid);
    });
  }

  /**
   * Pops the most recent snapshot from `workspace_spec_history` for the Space and restores it.
   * Idempotent when no history exists (returns current state without throwing).
   */
  undo(spaceId?: string): WorkspaceStateResponse {
    const sid = normalizeSpaceId(spaceId);
    return this.tx(() => {
      const latest = this.db.sql
        .prepare('SELECT id, spec_json FROM workspace_spec_history WHERE space_id = ? ORDER BY id DESC LIMIT 1')
        .get(sid) as unknown as WorkspaceHistoryRow | undefined;

      if (!latest) {
        return this.readState(sid);
      }

      this.db.sql.prepare('DELETE FROM workspace_spec_history WHERE id = ?').run(latest.id);

      const restored = parseStoredSpec(latest.spec_json, sid);
      if (restored.revision === 0) {
        this.db.sql.prepare('DELETE FROM workspace_specs WHERE space_id = ?').run(sid);
      } else {
        this.upsertSpec(sid, restored);
      }

      return this.readState(sid);
    });
  }

  /**
   * Resets a Space back to its built-in default WorkspaceSpec. When the current revision is > 0,
   * pushes the current spec onto `workspace_spec_history` first so even an accidental Reset can be undone.
   */
  reset(spaceId?: string): WorkspaceStateResponse {
    const sid = normalizeSpaceId(spaceId);
    return this.tx(() => {
      const current = this.readSpec(sid);
      if (current.revision > 0) {
        const ts = this.now();
        this.pushHistory(sid, current, ts);
        const restoredDefault = createDefaultWorkspaceSpec(sid, ts);
        this.upsertSpec(sid, restoredDefault);
      }
      return this.readState(sid);
    });
  }
}
