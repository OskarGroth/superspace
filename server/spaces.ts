// Host-owned Spatial Artifact Graph & Construct Spaces (SQLite-backed).
//
// Artifacts (threads, decisions, diffs, documents, sandboxed visuals) are first-class host
// records with provenance and causal edges; Spaces store each artifact's spatial placement
// (x, y, w, h, z, pinned) so the same graph projects into the Construct canvas on Mac, Focus
// Mode, or a prioritized stack on iPhone.

import { randomUUID } from 'node:crypto';
import {
  ARTIFACT_KINDS,
  ARTIFACT_REVIEW_STATES,
  EDGE_RELATIONS,
  SURFACE_STEP_STATUSES,
  SURFACE_TONES,
  VISUAL_APPEARANCES,
  VISUAL_ASPECT_RATIOS,
  detectVisualAppearance,
  type Artifact,
  type ArtifactKind,
  type ArtifactReviewState,
  type DecisionOption,
  type DecisionPayload,
  type EdgeRelation,
  type Placement,
  type SessionSummary,
  type Space,
  type SpaceEdge,
  type SpaceSnapshot,
  type SurfaceBarItem,
  type SurfaceBlock,
  type SurfaceCompareRow,
  type SurfaceKvItem,
  type SurfaceMetricItem,
  type SurfacePayload,
  type SurfaceStepItem,
  type SurfaceStepStatus,
  type SurfaceTone,
  type VisualAppearance,
  type VisualAspectRatio,
  type VisualLintWarning,
} from '../shared/types.ts';
import { extractVisualMetaHints, lintVisualHtml } from '../shared/visualSandbox.ts';
import type { Db } from './db.ts';
import { DriveError } from './driver.ts';
import { validateFilePreviewTarget } from './filePreview.ts';
import { validatePreviewTarget } from './preview.ts';

export const DEFAULT_SPACE_ID = 'main';
export const MAX_ARTIFACT_BYTES = 256 * 1024;
export const MAX_AGENT_ARTIFACTS_PER_SESSION = 20;
export const MAX_AGENT_BYTES_PER_SESSION = 2 * 1024 * 1024;
export const MAX_TOTAL_ARTIFACTS = 250;
export const MAX_SNAPSHOT_PLACEMENTS = 200;

const DECISION_ID_RE = /^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$/;

/**
 * Strictly validates an untrusted decision payload before storing it on a `decision` artifact.
 * Strips any resolution fields so an agent can never pre-resolve a human decision.
 */
export function validateDecisionPayload(raw: unknown): DecisionPayload {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    throw new DriveError(400, 'Decision payload must be an object.');
  }
  const obj = raw as Record<string, unknown>;
  if (typeof obj.question !== 'string') {
    throw new DriveError(400, 'Decision requires a non-empty question.');
  }
  const question = obj.question.trim();
  if (!question) {
    throw new DriveError(400, 'Decision requires a non-empty question.');
  }
  if (question.length > 400) {
    throw new DriveError(400, 'Decision question must be 400 characters or fewer.');
  }

  let reason: string | undefined;
  if (obj.reason !== undefined && obj.reason !== null) {
    if (typeof obj.reason !== 'string') {
      throw new DriveError(400, 'Decision reason must be a string.');
    }
    const trimmedReason = obj.reason.trim();
    if (trimmedReason.length > 600) {
      throw new DriveError(400, 'Decision reason must be 600 characters or fewer.');
    }
    if (trimmedReason) reason = trimmedReason;
  }

  if (!Array.isArray(obj.options) || obj.options.length < 2 || obj.options.length > 3) {
    throw new DriveError(400, 'Decision must provide between 2 and 3 options.');
  }

  const options: DecisionOption[] = [];
  const seenIds = new Set<string>();
  const seenLabels = new Set<string>();
  let recommendedCount = 0;

  for (let i = 0; i < obj.options.length; i++) {
    const item = obj.options[i];
    if (!item || typeof item !== 'object' || Array.isArray(item)) {
      throw new DriveError(400, `Decision option ${i + 1} must be an object.`);
    }
    const opt = item as Record<string, unknown>;
    if (typeof opt.label !== 'string') {
      throw new DriveError(400, `Decision option ${i + 1} requires a non-empty label.`);
    }
    const label = opt.label.trim();
    if (!label) {
      throw new DriveError(400, `Decision option ${i + 1} requires a non-empty label.`);
    }
    if (label.length > 120) {
      throw new DriveError(400, `Decision option ${i + 1} label must be 120 characters or fewer.`);
    }

    let id: string;
    if (opt.id !== undefined && opt.id !== null) {
      if (typeof opt.id !== 'string') {
        throw new DriveError(400, `Decision option ${i + 1} id must be a string.`);
      }
      const trimmedId = opt.id.trim();
      if (trimmedId) {
        if (!DECISION_ID_RE.test(trimmedId)) {
          throw new DriveError(400, `Decision option ${i + 1} id must be a slug (letters, digits, "-", "_").`);
        }
        id = trimmedId;
      } else {
        id = `opt-${i + 1}`;
      }
    } else {
      id = `opt-${i + 1}`;
    }

    const idKey = id.toLowerCase();
    if (seenIds.has(idKey)) {
      throw new DriveError(400, `Duplicate decision option id: ${id}`);
    }
    seenIds.add(idKey);

    const labelKey = label.toLowerCase();
    if (seenLabels.has(labelKey)) {
      throw new DriveError(400, `Duplicate decision option label: ${label}`);
    }
    seenLabels.add(labelKey);

    let description: string | undefined;
    if (opt.description !== undefined && opt.description !== null) {
      if (typeof opt.description !== 'string') {
        throw new DriveError(400, `Decision option ${i + 1} description must be a string.`);
      }
      const trimmedDesc = opt.description.trim();
      if (trimmedDesc.length > 300) {
        throw new DriveError(400, `Decision option ${i + 1} description must be 300 characters or fewer.`);
      }
      if (trimmedDesc) description = trimmedDesc;
    }

    let recommended: boolean | undefined;
    if (opt.recommended !== undefined) {
      if (typeof opt.recommended !== 'boolean') {
        throw new DriveError(400, `Decision option ${i + 1} recommended flag must be a boolean.`);
      }
      if (opt.recommended) {
        recommendedCount += 1;
        recommended = true;
      }
    }

    options.push({
      id,
      label,
      ...(description ? { description } : {}),
      ...(recommended ? { recommended: true } : {}),
    });
  }

  if (recommendedCount > 1) {
    throw new DriveError(400, 'At most one decision option may be marked recommended.');
  }

  let artifactId: string | undefined;
  if (obj.artifactId !== undefined && obj.artifactId !== null) {
    if (typeof obj.artifactId !== 'string') {
      throw new DriveError(400, 'Decision artifactId must be a string.');
    }
    const trimmedArtId = obj.artifactId.trim();
    if (trimmedArtId.length > 120) {
      throw new DriveError(400, 'Decision artifactId must be 120 characters or fewer.');
    }
    if (trimmedArtId) artifactId = trimmedArtId;
  }

  let sessionIds: string[] | undefined;
  if (obj.sessionIds !== undefined && obj.sessionIds !== null) {
    if (!Array.isArray(obj.sessionIds)) {
      throw new DriveError(400, 'Decision sessionIds must be an array of strings.');
    }
    if (obj.sessionIds.length > 12) {
      throw new DriveError(400, 'Decision sessionIds may contain at most 12 entries.');
    }
    const seenSessions = new Set<string>();
    const cleaned: string[] = [];
    for (let i = 0; i < obj.sessionIds.length; i++) {
      const rawSid = obj.sessionIds[i];
      if (typeof rawSid !== 'string') {
        throw new DriveError(400, `Decision sessionIds[${i}] must be a string.`);
      }
      const trimmedSid = rawSid.trim();
      if (!trimmedSid) continue;
      if (trimmedSid.length > 120) {
        throw new DriveError(400, `Decision sessionIds[${i}] must be 120 characters or fewer.`);
      }
      if (!seenSessions.has(trimmedSid)) {
        seenSessions.add(trimmedSid);
        cleaned.push(trimmedSid);
      }
    }
    if (cleaned.length > 0) sessionIds = cleaned;
  }

  return {
    question,
    ...(reason ? { reason } : {}),
    options,
    ...(artifactId ? { artifactId } : {}),
    ...(sessionIds ? { sessionIds } : {}),
  };
}

function normalizeDecisionQuestion(question: string): string {
  return question.replace(/\s+/g, ' ').trim().toLowerCase();
}

const SURFACE_TONE_SET = new Set<string>(SURFACE_TONES);
const SURFACE_STEP_STATUS_SET = new Set<string>(SURFACE_STEP_STATUSES);

function requireSurfaceString(raw: unknown, maxLen: number, label: string): string {
  if (typeof raw !== 'string') {
    throw new DriveError(400, `${label} must be a non-empty string.`);
  }
  const trimmed = raw.trim();
  if (!trimmed) {
    throw new DriveError(400, `${label} must be a non-empty string.`);
  }
  if (trimmed.length > maxLen) {
    throw new DriveError(400, `${label} must be ${maxLen} characters or fewer.`);
  }
  return trimmed;
}

function optionalSurfaceString(raw: unknown, maxLen: number, label: string): string | undefined {
  if (raw === undefined || raw === null) return undefined;
  if (typeof raw !== 'string') {
    throw new DriveError(400, `${label} must be a string.`);
  }
  const trimmed = raw.trim();
  if (trimmed.length > maxLen) {
    throw new DriveError(400, `${label} must be ${maxLen} characters or fewer.`);
  }
  return trimmed || undefined;
}

function optionalSurfaceTone(raw: unknown, label: string): SurfaceTone | undefined {
  if (raw === undefined || raw === null) return undefined;
  if (typeof raw !== 'string' || !SURFACE_TONE_SET.has(raw)) {
    throw new DriveError(400, `${label} must be one of: ${SURFACE_TONES.join(', ')}.`);
  }
  return raw as SurfaceTone;
}

/**
 * Strictly validates an untrusted Tier-1 `SurfacePayload` before persisting it on a `surface` artifact.
 * Throws `DriveError(400, ...)` on any type, enum, count, or length violation.
 */
export function validateSurfacePayload(raw: unknown): SurfacePayload {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    throw new DriveError(400, 'Surface payload must be an object.');
  }
  const obj = raw as Record<string, unknown>;
  const subtitle = optionalSurfaceString(obj.subtitle, 200, 'Surface subtitle');

  if (!Array.isArray(obj.blocks) || obj.blocks.length < 1 || obj.blocks.length > 12) {
    throw new DriveError(400, 'Surface payload must contain between 1 and 12 blocks.');
  }

  const blocks: SurfaceBlock[] = [];
  for (let i = 0; i < obj.blocks.length; i++) {
    const rawBlock = obj.blocks[i];
    const prefix = `Surface block ${i + 1}`;
    if (!rawBlock || typeof rawBlock !== 'object' || Array.isArray(rawBlock)) {
      throw new DriveError(400, `${prefix} must be an object.`);
    }
    const blk = rawBlock as Record<string, unknown>;
    const kind = blk.kind;

    if (kind === 'metrics') {
      const title = optionalSurfaceString(blk.title, 80, `${prefix} title`);
      if (!Array.isArray(blk.items) || blk.items.length < 1 || blk.items.length > 8) {
        throw new DriveError(400, `${prefix} (metrics) must contain between 1 and 8 items.`);
      }
      const items: SurfaceMetricItem[] = [];
      for (let j = 0; j < blk.items.length; j++) {
        const rawItem = blk.items[j];
        const ip = `${prefix} metric ${j + 1}`;
        if (!rawItem || typeof rawItem !== 'object' || Array.isArray(rawItem)) {
          throw new DriveError(400, `${ip} must be an object.`);
        }
        const it = rawItem as Record<string, unknown>;
        const label = requireSurfaceString(it.label, 60, `${ip} label`);
        const value = requireSurfaceString(it.value, 60, `${ip} value`);
        const delta = optionalSurfaceString(it.delta, 40, `${ip} delta`);
        const tone = optionalSurfaceTone(it.tone, `${ip} tone`);
        items.push({
          label,
          value,
          ...(delta !== undefined ? { delta } : {}),
          ...(tone !== undefined ? { tone } : {}),
        });
      }
      blocks.push({ kind: 'metrics', ...(title !== undefined ? { title } : {}), items });
    } else if (kind === 'compare') {
      const title = optionalSurfaceString(blk.title, 80, `${prefix} title`);
      if (!Array.isArray(blk.columns) || blk.columns.length < 2 || blk.columns.length > 5) {
        throw new DriveError(400, `${prefix} (compare) must contain between 2 and 5 columns.`);
      }
      const columns: string[] = [];
      for (let c = 0; c < blk.columns.length; c++) {
        columns.push(requireSurfaceString(blk.columns[c], 48, `${prefix} column ${c + 1}`));
      }
      if (!Array.isArray(blk.rows) || blk.rows.length < 1 || blk.rows.length > 20) {
        throw new DriveError(400, `${prefix} (compare) must contain between 1 and 20 rows.`);
      }
      const rows: SurfaceCompareRow[] = [];
      for (let r = 0; r < blk.rows.length; r++) {
        const rawRow = blk.rows[r];
        const rp = `${prefix} row ${r + 1}`;
        if (!rawRow || typeof rawRow !== 'object' || Array.isArray(rawRow)) {
          throw new DriveError(400, `${rp} must be an object.`);
        }
        const row = rawRow as Record<string, unknown>;
        const label = requireSurfaceString(row.label, 80, `${rp} label`);
        if (!Array.isArray(row.cells) || row.cells.length !== columns.length) {
          throw new DriveError(400, `${rp} cells must be an array of ${columns.length} strings.`);
        }
        const cells: string[] = [];
        for (let c = 0; c < row.cells.length; c++) {
          const rawCell = row.cells[c];
          if (typeof rawCell !== 'string') {
            throw new DriveError(400, `${rp} cell ${c + 1} must be a string.`);
          }
          const trimmedCell = rawCell.trim();
          if (trimmedCell.length > 200) {
            throw new DriveError(400, `${rp} cell ${c + 1} must be 200 characters or fewer.`);
          }
          cells.push(trimmedCell);
        }
        let highlight: number | undefined;
        if (row.highlight !== undefined && row.highlight !== null) {
          if (
            typeof row.highlight !== 'number' ||
            !Number.isInteger(row.highlight) ||
            row.highlight < 0 ||
            row.highlight >= columns.length
          ) {
            throw new DriveError(400, `${rp} highlight must be an integer between 0 and ${columns.length - 1}.`);
          }
          highlight = row.highlight;
        }
        rows.push({
          label,
          cells,
          ...(highlight !== undefined ? { highlight } : {}),
        });
      }
      blocks.push({ kind: 'compare', ...(title !== undefined ? { title } : {}), columns, rows });
    } else if (kind === 'bars') {
      const title = optionalSurfaceString(blk.title, 80, `${prefix} title`);
      if (!Array.isArray(blk.items) || blk.items.length < 1 || blk.items.length > 12) {
        throw new DriveError(400, `${prefix} (bars) must contain between 1 and 12 items.`);
      }
      const items: SurfaceBarItem[] = [];
      for (let j = 0; j < blk.items.length; j++) {
        const rawItem = blk.items[j];
        const ip = `${prefix} bar ${j + 1}`;
        if (!rawItem || typeof rawItem !== 'object' || Array.isArray(rawItem)) {
          throw new DriveError(400, `${ip} must be an object.`);
        }
        const it = rawItem as Record<string, unknown>;
        const label = requireSurfaceString(it.label, 80, `${ip} label`);
        if (typeof it.value !== 'number' || !Number.isFinite(it.value) || it.value < 0) {
          throw new DriveError(400, `${ip} value must be a finite number >= 0.`);
        }
        let max: number | undefined;
        if (it.max !== undefined && it.max !== null) {
          if (typeof it.max !== 'number' || !Number.isFinite(it.max) || it.max <= 0) {
            throw new DriveError(400, `${ip} max must be a finite number > 0.`);
          }
          max = it.max;
        }
        const display = optionalSurfaceString(it.display, 40, `${ip} display`);
        const tone = optionalSurfaceTone(it.tone, `${ip} tone`);
        items.push({
          label,
          value: it.value,
          ...(max !== undefined ? { max } : {}),
          ...(display !== undefined ? { display } : {}),
          ...(tone !== undefined ? { tone } : {}),
        });
      }
      blocks.push({ kind: 'bars', ...(title !== undefined ? { title } : {}), items });
    } else if (kind === 'steps') {
      const title = optionalSurfaceString(blk.title, 80, `${prefix} title`);
      if (!Array.isArray(blk.items) || blk.items.length < 1 || blk.items.length > 16) {
        throw new DriveError(400, `${prefix} (steps) must contain between 1 and 16 items.`);
      }
      const items: SurfaceStepItem[] = [];
      for (let j = 0; j < blk.items.length; j++) {
        const rawItem = blk.items[j];
        const ip = `${prefix} step ${j + 1}`;
        if (!rawItem || typeof rawItem !== 'object' || Array.isArray(rawItem)) {
          throw new DriveError(400, `${ip} must be an object.`);
        }
        const it = rawItem as Record<string, unknown>;
        const itemTitle = requireSurfaceString(it.title, 120, `${ip} title`);
        const detail = optionalSurfaceString(it.detail, 240, `${ip} detail`);
        if (typeof it.status !== 'string' || !SURFACE_STEP_STATUS_SET.has(it.status)) {
          throw new DriveError(400, `${ip} status must be one of: ${SURFACE_STEP_STATUSES.join(', ')}.`);
        }
        items.push({
          title: itemTitle,
          ...(detail !== undefined ? { detail } : {}),
          status: it.status as SurfaceStepStatus,
        });
      }
      blocks.push({ kind: 'steps', ...(title !== undefined ? { title } : {}), items });
    } else if (kind === 'kv') {
      const title = optionalSurfaceString(blk.title, 80, `${prefix} title`);
      if (!Array.isArray(blk.items) || blk.items.length < 1 || blk.items.length > 16) {
        throw new DriveError(400, `${prefix} (kv) must contain between 1 and 16 items.`);
      }
      const items: SurfaceKvItem[] = [];
      for (let j = 0; j < blk.items.length; j++) {
        const rawItem = blk.items[j];
        const ip = `${prefix} kv item ${j + 1}`;
        if (!rawItem || typeof rawItem !== 'object' || Array.isArray(rawItem)) {
          throw new DriveError(400, `${ip} must be an object.`);
        }
        const it = rawItem as Record<string, unknown>;
        const key = requireSurfaceString(it.key, 60, `${ip} key`);
        const value = requireSurfaceString(it.value, 240, `${ip} value`);
        let mono: boolean | undefined;
        if (it.mono !== undefined && it.mono !== null) {
          if (typeof it.mono !== 'boolean') {
            throw new DriveError(400, `${ip} mono must be a boolean.`);
          }
          if (it.mono) mono = true;
        }
        items.push({
          key,
          value,
          ...(mono ? { mono: true } : {}),
        });
      }
      blocks.push({ kind: 'kv', ...(title !== undefined ? { title } : {}), items });
    } else if (kind === 'callout') {
      const title = optionalSurfaceString(blk.title, 100, `${prefix} title`);
      const body = requireSurfaceString(blk.body, 800, `${prefix} body`);
      const tone = optionalSurfaceTone(blk.tone, `${prefix} tone`);
      blocks.push({
        kind: 'callout',
        ...(title !== undefined ? { title } : {}),
        body,
        ...(tone !== undefined ? { tone } : {}),
      });
    } else {
      throw new DriveError(
        400,
        `${prefix} has unknown kind "${String(kind)}". Allowed kinds: metrics, compare, bars, steps, kv, callout.`,
      );
    }
  }

  return {
    ...(subtitle !== undefined ? { subtitle } : {}),
    blocks,
  };
}

function assertArtifactBytes(content: string | undefined): number {
  if (typeof content !== 'string') return 0;
  const bytes = Buffer.byteLength(content, 'utf8');
  if (bytes > MAX_ARTIFACT_BYTES) {
    throw new DriveError(400, `Artifact content exceeds the ${Math.round(MAX_ARTIFACT_BYTES / 1024)} KiB limit`);
  }
  return bytes;
}

const DEFAULT_SIZE: Record<ArtifactKind, { w: number; h: number }> = {
  thread: { w: 460, h: 420 },
  decision: { w: 440, h: 320 },
  diff: { w: 540, h: 440 },
  document: { w: 460, h: 380 },
  visual: { w: 520, h: 400 },
  swiftui: { w: 540, h: 600 },
  surface: { w: 540, h: 460 },
  preview: { w: 680, h: 520 },
  file: { w: 560, h: 440 },
  terminal: { w: 640, h: 420 },
  widget: { w: 520, h: 400 },
  mission: { w: 460, h: 520 },
};

const GAP_X = 56;
const GAP_Y = 48;

interface Rect {
  x: number;
  y: number;
  w: number;
  h: number;
}

function overlaps(a: Rect, b: Rect, pad = 24): boolean {
  return !(a.x + a.w + pad <= b.x || b.x + b.w + pad <= a.x || a.y + a.h + pad <= b.y || b.y + b.h + pad <= a.y);
}

/** Finds a clean non-overlapping coordinate near `(prefX, prefY)` by stepping right/down in a tidy grid. */
function findFreeSpot(existing: Rect[], prefX: number, prefY: number, w: number, h: number): { x: number; y: number } {
  const candidate: Rect = { x: Math.round(prefX), y: Math.round(prefY), w, h };
  if (!existing.some((r) => overlaps(candidate, r))) return { x: candidate.x, y: candidate.y };

  // Try stepping down in the preferred column first (ideal for stacked children / diffs),
  // then spiral outward across columns.
  for (let row = 1; row <= 12; row++) {
    const down: Rect = { x: candidate.x, y: candidate.y + row * (h + GAP_Y), w, h };
    if (!existing.some((r) => overlaps(down, r))) return { x: down.x, y: down.y };
  }
  const colStep = w + GAP_X;
  const rowStep = h + GAP_Y;
  for (let ring = 1; ring <= 16; ring++) {
    for (let dx = -ring; dx <= ring; dx++) {
      for (let dy = -ring; dy <= ring; dy++) {
        if (Math.abs(dx) !== ring && Math.abs(dy) !== ring) continue;
        const probe: Rect = { x: candidate.x + dx * colStep, y: candidate.y + dy * rowStep, w, h };
        if (!existing.some((r) => overlaps(probe, r))) return { x: probe.x, y: probe.y };
      }
    }
  }
  return { x: candidate.x + colStep, y: candidate.y };
}

function clamp(n: unknown, min: number, max: number, fallback: number): number {
  if (typeof n !== 'number' || !Number.isFinite(n)) return fallback;
  return Math.min(max, Math.max(min, n));
}

export class Spaces {
  private db: Db;

  constructor(db: Db) {
    this.db = db;
    this.ensureVisualColumns();
    this.ensureDefault();
  }

  private ensureVisualColumns(): void {
    const cols = this.db.sql.prepare('PRAGMA table_info(artifacts)').all() as Array<{ name: string }>;
    const names = new Set(cols.map((c) => c.name));
    if (!names.has('aspect_ratio')) {
      this.db.sql.exec('ALTER TABLE artifacts ADD COLUMN aspect_ratio TEXT');
    }
    if (!names.has('lint_warnings')) {
      this.db.sql.exec('ALTER TABLE artifacts ADD COLUMN lint_warnings TEXT');
    }
  }

  private ensureDefault(): void {
    const now = Date.now();
    this.db.sql
      .prepare('INSERT OR IGNORE INTO spaces (id, name, created_at, updated_at) VALUES (?, ?, ?, ?)')
      .run(DEFAULT_SPACE_ID, 'Construct', now, now);
  }

  listSpaces(): Space[] {
    this.ensureDefault();
    const rows = this.db.sql
      .prepare('SELECT id, name, created_at, updated_at FROM spaces ORDER BY CASE WHEN id = ? THEN 0 ELSE 1 END, created_at ASC')
      .all(DEFAULT_SPACE_ID) as { id: string; name: string; created_at: number; updated_at: number }[];
    return rows.map((r) => ({ id: r.id, name: r.name, createdAt: r.created_at, updatedAt: r.updated_at }));
  }

  createSpace(name: string): Space {
    const clean = name.replace(/\s+/g, ' ').trim().slice(0, 60);
    if (!clean) throw new DriveError(400, 'Write a space name');
    const id = randomUUID().slice(0, 8);
    const now = Date.now();
    this.db.sql.prepare('INSERT INTO spaces (id, name, created_at, updated_at) VALUES (?, ?, ?, ?)').run(id, clean, now, now);
    return { id, name: clean, createdAt: now, updatedAt: now };
  }

  renameSpace(id: string, name: string): Space {
    const clean = name.replace(/\s+/g, ' ').trim().slice(0, 60);
    if (!clean) throw new DriveError(400, 'Write a space name');
    const row = this.db.sql.prepare('SELECT id, created_at FROM spaces WHERE id = ?').get(id) as { id: string; created_at: number } | undefined;
    if (!row) throw new DriveError(404, 'Space not found');
    const now = Date.now();
    this.db.sql.prepare('UPDATE spaces SET name = ?, updated_at = ? WHERE id = ?').run(clean, now, id);
    return { id, name: clean, createdAt: row.created_at, updatedAt: now };
  }

  private needSpace(spaceId: string): Space {
    this.ensureDefault();
    const r = this.db.sql.prepare('SELECT id, name, created_at, updated_at FROM spaces WHERE id = ?').get(spaceId) as
      | { id: string; name: string; created_at: number; updated_at: number }
      | undefined;
    if (!r) throw new DriveError(404, 'Space not found');
    return { id: r.id, name: r.name, createdAt: r.created_at, updatedAt: r.updated_at };
  }

  /**
   * Synchronizes active Superspace sessions into the Artifact Graph and returns the full Space snapshot.
   * Non-archived sessions automatically project into the default Construct space unless explicitly dismissed.
   */
  snapshot(spaceId: string, sessions: SessionSummary[], opts?: { offset?: number; limit?: number }): SpaceSnapshot {
    const space = this.needSpace(spaceId);
    const now = Date.now();

    const byId = new Map(sessions.map((s) => [s.id, s]));
    const dismissed = new Set(
      (this.db.sql.prepare('SELECT artifact_id FROM space_dismissed WHERE space_id = ?').all(space.id) as { artifact_id: string }[]).map(
        (r) => r.artifact_id,
      ),
    );

    const existingPlacements = this.readPlacements(space.id);
    const placementByArtifact = new Map(existingPlacements.map((p) => [p.artifactId, p]));
    const rects: Rect[] = existingPlacements.map((p) => ({ x: p.x, y: p.y, w: p.w, h: p.h }));
    let maxZ = existingPlacements.reduce((m, p) => Math.max(m, p.z), 0);

    const liveSessionIds = new Set(sessions.filter((s) => !s.archived).map((s) => s.id));
    // Process roots before children so relational placement anchors children right next to parents.
    const ordered = [...sessions]
      .filter((s) => !s.archived)
      .sort((a, b) => {
        const aChild = a.parent || a.handoffFrom ? 1 : 0;
        const bChild = b.parent || b.handoffFrom ? 1 : 0;
        if (aChild !== bChild) return aChild - bChild;
        return a.lastActivity - b.lastActivity;
      });

    this.db.sql.exec('BEGIN IMMEDIATE');
    try {
      // Reconcile stale session-bound live placements (archived or deleted thread/diff sessions) while preserving notes, visuals, and decisions.
      const staleRows = this.db.sql
        .prepare(
          `SELECT p.id, p.artifact_id, a.kind, a.session_id
           FROM placements p
           JOIN artifacts a ON a.id = p.artifact_id
           WHERE p.space_id = ? AND a.session_id IS NOT NULL AND a.kind IN ('thread', 'diff')`,
        )
        .all(space.id) as { id: string; artifact_id: string; kind: ArtifactKind; session_id: string }[];
      const stalePlacementIds = new Set<string>();
      for (const row of staleRows) {
        if (!liveSessionIds.has(row.session_id)) {
          stalePlacementIds.add(row.id);
          this.db.sql.prepare('DELETE FROM placements WHERE space_id = ? AND id = ?').run(space.id, row.id);
          this.db.sql
            .prepare('DELETE FROM space_edges WHERE space_id = ? AND (from_id = ? OR to_id = ?)')
            .run(space.id, row.artifact_id, row.artifact_id);
          if (row.kind !== 'thread') {
            const rem = this.db.sql
              .prepare('SELECT COUNT(*) AS n FROM placements WHERE artifact_id = ?')
              .get(row.artifact_id) as { n: number };
            if (rem.n === 0 && !this.isWorkLinkedArtifact(row.artifact_id)) {
              this.db.sql.prepare('DELETE FROM artifacts WHERE id = ?').run(row.artifact_id);
            }
          }
          placementByArtifact.delete(row.artifact_id);
        }
      }
      if (stalePlacementIds.size > 0) {
        rects.length = 0;
        for (const p of placementByArtifact.values()) rects.push({ x: p.x, y: p.y, w: p.w, h: p.h });
      }

      const upsertArtifact = this.db.sql.prepare(`
        INSERT INTO artifacts (id, kind, title, session_id, content, revision, created_at, updated_at)
        VALUES (?, 'thread', ?, ?, NULL, 1, ?, ?)
        ON CONFLICT(id) DO UPDATE SET title = excluded.title, updated_at = excluded.updated_at
      `);
      const insertPlacement = this.db.sql.prepare(`
        INSERT OR IGNORE INTO placements (id, space_id, artifact_id, x, y, w, h, z, pinned, collapsed, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, 0, ?)
      `);
      const insertEdge = this.db.sql.prepare(`
        INSERT OR IGNORE INTO space_edges (id, space_id, from_id, to_id, relation, created_at)
        VALUES (?, ?, ?, ?, ?, ?)
      `);

      for (const s of ordered) {
        const artId = `thread:${s.id}`;
        upsertArtifact.run(artId, s.title.slice(0, 160), s.id, s.lastActivity || now, now);

        if (space.id === DEFAULT_SPACE_ID && !placementByArtifact.has(artId) && !dismissed.has(artId)) {
          const size = DEFAULT_SIZE.thread;
          const anchorSessionId = s.parent ?? s.handoffFrom;
          const anchorPlacement = anchorSessionId ? placementByArtifact.get(`thread:${anchorSessionId}`) : undefined;
          const prefX = anchorPlacement ? anchorPlacement.x + anchorPlacement.w + GAP_X : 0;
          const prefY = anchorPlacement ? anchorPlacement.y : 0;
          const spot = findFreeSpot(rects, prefX, prefY, size.w, size.h);
          const pid = randomUUID().slice(0, 12);
          maxZ += 1;
          insertPlacement.run(pid, space.id, artId, spot.x, spot.y, size.w, size.h, maxZ, now);
          const created: Placement = {
            id: pid,
            spaceId: space.id,
            artifactId: artId,
            x: spot.x,
            y: spot.y,
            w: size.w,
            h: size.h,
            z: maxZ,
            updatedAt: now,
          };
          placementByArtifact.set(artId, created);
          rects.push({ x: spot.x, y: spot.y, w: size.w, h: size.h });
        }

        // Maintain causal edges (space-scoped IDs so edges never collide across Spaces).
        if (s.parent && liveSessionIds.has(s.parent)) {
          const fromId = `thread:${s.parent}`;
          if (placementByArtifact.has(fromId) && placementByArtifact.has(artId)) {
            insertEdge.run(`e:${space.id}:${fromId}:${artId}:spawned`, space.id, fromId, artId, 'spawned', now);
          }
        }
        if (s.handoffFrom && liveSessionIds.has(s.handoffFrom)) {
          const fromId = `thread:${s.handoffFrom}`;
          if (placementByArtifact.has(fromId) && placementByArtifact.has(artId)) {
            insertEdge.run(`e:${space.id}:${fromId}:${artId}:handoff`, space.id, fromId, artId, 'handoff', now);
          }
        }
      }
      this.db.sql.exec('COMMIT');
    } catch (err) {
      try {
        this.db.sql.exec('ROLLBACK');
      } catch {}
      throw err;
    }

    const allPlacements = this.readPlacements(space.id);
    const totalPlacements = allPlacements.length;
    const limit = clamp(opts?.limit, 1, MAX_SNAPSHOT_PLACEMENTS, MAX_SNAPSHOT_PLACEMENTS);
    const offset = clamp(opts?.offset, 0, Math.max(0, totalPlacements), 0);

    let placements = allPlacements;
    if (totalPlacements > limit || offset > 0) {
      // Bound payload size with deterministic priority and pagination:
      // 0) pinned items (explicitly pinned by Oskar),
      // 1) waiting sessions oldest-first (matching App needs-you order so oldest blocked work is never starved),
      // 2) non-thread artifacts (notes/visuals/diffs),
      // 3) working sessions newest-first,
      // 4) idle sessions newest-first.
      const rankOf = (p: Placement): { tier: number; sortKey: number; z: number } => {
        const isThread = p.artifactId.startsWith('thread:');
        const sess = isThread ? byId.get(p.artifactId.slice('thread:'.length)) : undefined;
        if (p.pinned) return { tier: 0, sortKey: p.updatedAt, z: p.z };
        if (sess?.status === 'waiting') return { tier: 1, sortKey: -(sess.lastActivity || 0), z: p.z };
        if (!isThread) return { tier: 2, sortKey: p.updatedAt, z: p.z };
        if (sess?.status === 'working') return { tier: 3, sortKey: sess.lastActivity, z: p.z };
        return { tier: 4, sortKey: sess?.lastActivity ?? p.updatedAt, z: p.z };
      };
      const prioritized = [...allPlacements]
        .sort((a, b) => {
          const ra = rankOf(a);
          const rb = rankOf(b);
          if (ra.tier !== rb.tier) return ra.tier - rb.tier;
          if (ra.sortKey !== rb.sortKey) return rb.sortKey - ra.sortKey;
          return rb.z - ra.z;
        })
        .slice(offset, offset + limit);
      placements = prioritized.sort((a, b) => a.z - b.z || a.updatedAt - b.updatedAt);
    }
    const truncated = offset + placements.length < totalPlacements;
    const artifactIds = new Set(placements.map((p) => p.artifactId));
    const artifacts = this.readArtifacts([...artifactIds]);
    const edges = this.readEdges(space.id).filter((e) => artifactIds.has(e.fromId) && artifactIds.has(e.toId));

    return { spaces: this.listSpaces(), space, artifacts, placements, edges, totalPlacements, truncated };
  }

  /** Materializes a new artifact (diff, document, decision, visual, surface, preview, file, or thread pin) into a Space with relational placement. */
  createArtifact(
    spaceId: string,
    opts: {
      kind: ArtifactKind;
      title: string;
      sessionId?: string;
      content?: string;
      interactive?: boolean;
      appearance?: VisualAppearance;
      aspectRatio?: VisualAspectRatio;
      decision?: unknown;
      surface?: unknown;
      preview?: unknown;
      file?: unknown;
      requestFeedback?: boolean;
      reviewState?: ArtifactReviewState;
      reviewNote?: string;
      nearArtifactId?: string;
      relation?: EdgeRelation;
      x?: number;
      y?: number;
      w?: number;
      h?: number;
    },
  ): { artifact: Artifact; placement: Placement; edge?: SpaceEdge } {
    const space = this.needSpace(spaceId);
    if (!ARTIFACT_KINDS.includes(opts.kind)) throw new DriveError(400, `Unknown artifact kind: ${String(opts.kind)}`);
    const title = (opts.title || 'Untitled').replace(/\s+/g, ' ').trim().slice(0, 160);
    let content = typeof opts.content === 'string' ? opts.content : undefined;
    const interactive = opts.kind === 'visual' && opts.interactive === true;
    let appearance: VisualAppearance | null = null;
    let aspectRatio: VisualAspectRatio | null = null;
    let lintWarningsJson: string | null = null;
    if (opts.kind === 'visual') {
      const metaHints = content ? extractVisualMetaHints(content) : {};
      if (opts.appearance !== undefined) {
        if (!(VISUAL_APPEARANCES as readonly string[]).includes(opts.appearance)) {
          throw new DriveError(400, 'appearance must be "system" or "custom".');
        }
        appearance = opts.appearance;
      } else {
        appearance = metaHints.appearance ?? detectVisualAppearance(content);
      }
      if (opts.aspectRatio !== undefined) {
        if (!(VISUAL_ASPECT_RATIOS as readonly string[]).includes(opts.aspectRatio)) {
          throw new DriveError(400, `aspectRatio must be one of: ${VISUAL_ASPECT_RATIOS.join(', ')}.`);
        }
        aspectRatio = opts.aspectRatio;
      } else if (metaHints.aspectRatio) {
        aspectRatio = metaHints.aspectRatio;
      }
      const warnings = content ? lintVisualHtml(content) : [];
      if (warnings.length > 0) lintWarningsJson = JSON.stringify(warnings);
    }
    let requestFeedback = opts.requestFeedback === true;
    let reviewState: ArtifactReviewState | undefined =
      opts.reviewState && ARTIFACT_REVIEW_STATES.includes(opts.reviewState) ? opts.reviewState : undefined;
    const reviewNote = typeof opts.reviewNote === 'string' && opts.reviewNote.trim() ? opts.reviewNote.trim() : undefined;
    if (opts.kind === 'decision' && opts.decision !== undefined) {
      content = JSON.stringify(validateDecisionPayload(opts.decision));
      requestFeedback = true;
      reviewState ??= 'review';
    } else if (opts.kind === 'surface') {
      let rawSurface: unknown = opts.surface;
      if (rawSurface === undefined && typeof content === 'string' && content.trim()) {
        try {
          rawSurface = JSON.parse(content);
        } catch {
          throw new DriveError(400, 'Surface content must be valid JSON.');
        }
      }
      content = JSON.stringify(validateSurfacePayload(rawSurface));
    } else if (opts.kind === 'preview') {
      let rawPreview: unknown = opts.preview;
      if (rawPreview === undefined && typeof content === 'string' && content.trim()) {
        try {
          rawPreview = JSON.parse(content);
        } catch {
          throw new DriveError(400, 'Preview content must be valid JSON.');
        }
      }
      content = JSON.stringify(validatePreviewTarget(rawPreview));
    } else if (opts.kind === 'file') {
      if (!opts.sessionId) {
        throw new DriveError(400, 'File preview artifacts require a bound sessionId.');
      }
      let rawFile: unknown = opts.file;
      if (rawFile === undefined && typeof content === 'string' && content.trim()) {
        try {
          rawFile = JSON.parse(content);
        } catch {
          throw new DriveError(400, 'File preview content must be valid JSON.');
        }
      }
      content = JSON.stringify(validateFilePreviewTarget(rawFile));
    } else if (opts.kind === 'document' && requestFeedback && !reviewState) {
      reviewState = 'review';
    }
    assertArtifactBytes(content);
    const now = Date.now();

    // Reuse stable ID for session-bound thread or diff artifacts so we never duplicate the same card in a Space.
    const artId =
      opts.kind === 'thread' && opts.sessionId
        ? `thread:${opts.sessionId}`
        : opts.kind === 'diff' && opts.sessionId
          ? `diff:${opts.sessionId}`
          : `${opts.kind}:${randomUUID().slice(0, 10)}`;

    const existingPlacements = this.readPlacements(space.id);
    const existing = existingPlacements.find((p) => p.artifactId === artId);
    if (existing) {
      const art = this.readArtifacts([artId])[0];
      if (art) return { artifact: art, placement: existing };
    }

    if (opts.kind !== 'thread') {
      const totalRow = this.db.sql.prepare("SELECT COUNT(*) AS n FROM artifacts WHERE kind != 'thread'").get() as { n: number };
      if (totalRow.n >= MAX_TOTAL_ARTIFACTS) {
        throw new DriveError(429, `Workspace artifact limit reached (${MAX_TOTAL_ARTIFACTS}). Remove old notes or visuals first.`);
      }
    }

    const def = DEFAULT_SIZE[opts.kind];
    const w = clamp(opts.w, 240, 1600, def.w);
    const h = clamp(opts.h, 160, 1400, def.h);
    const rects = existingPlacements.map((p) => ({ x: p.x, y: p.y, w: p.w, h: p.h }));
    const anchor = opts.nearArtifactId ? existingPlacements.find((p) => p.artifactId === opts.nearArtifactId) : undefined;

    let x: number;
    let y: number;
    if (typeof opts.x === 'number' && Number.isFinite(opts.x) && typeof opts.y === 'number' && Number.isFinite(opts.y)) {
      x = clamp(opts.x, -50_000, 50_000, 0);
      y = clamp(opts.y, -50_000, 50_000, 0);
    } else {
      const prefX = anchor ? anchor.x + anchor.w + GAP_X : 0;
      const prefY = anchor ? anchor.y : 0;
      const spot = findFreeSpot(rects, prefX, prefY, w, h);
      x = spot.x;
      y = spot.y;
    }

    const z = existingPlacements.reduce((m, p) => Math.max(m, p.z), 0) + 1;
    const pid = randomUUID().slice(0, 12);
    const relation: EdgeRelation | undefined = opts.relation && EDGE_RELATIONS.includes(opts.relation) ? opts.relation : undefined;

    let edge: SpaceEdge | undefined;
    this.db.sql.exec('BEGIN IMMEDIATE');
    try {
      this.db.sql
        .prepare(
          `INSERT INTO artifacts (id, kind, title, session_id, content, interactive, appearance, aspect_ratio, lint_warnings, review_state, request_feedback, review_note, revision, created_at, updated_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?)
           ON CONFLICT(id) DO UPDATE SET title = excluded.title, content = COALESCE(excluded.content, artifacts.content), interactive = CASE WHEN excluded.interactive != 0 THEN excluded.interactive ELSE artifacts.interactive END, appearance = COALESCE(excluded.appearance, artifacts.appearance), aspect_ratio = COALESCE(excluded.aspect_ratio, artifacts.aspect_ratio), lint_warnings = excluded.lint_warnings, review_state = COALESCE(excluded.review_state, artifacts.review_state), request_feedback = CASE WHEN excluded.request_feedback != 0 THEN excluded.request_feedback ELSE artifacts.request_feedback END, review_note = COALESCE(excluded.review_note, artifacts.review_note), revision = artifacts.revision + 1, updated_at = excluded.updated_at`,
        )
        .run(
          artId,
          opts.kind,
          title,
          opts.sessionId ?? null,
          content ?? null,
          interactive ? 1 : 0,
          appearance,
          aspectRatio,
          lintWarningsJson,
          reviewState ?? null,
          requestFeedback ? 1 : 0,
          reviewNote ?? null,
          now,
          now,
        );
      this.db.sql.prepare('DELETE FROM space_dismissed WHERE space_id = ? AND artifact_id = ?').run(space.id, artId);
      this.db.sql
        .prepare(
          'INSERT INTO placements (id, space_id, artifact_id, x, y, w, h, z, pinned, collapsed, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, 0, ?)',
        )
        .run(pid, space.id, artId, x, y, w, h, z, now);
      if (anchor && relation) {
        const eid = `e:${space.id}:${anchor.artifactId}:${artId}:${relation}`;
        this.db.sql
          .prepare('INSERT OR IGNORE INTO space_edges (id, space_id, from_id, to_id, relation, created_at) VALUES (?, ?, ?, ?, ?, ?)')
          .run(eid, space.id, anchor.artifactId, artId, relation, now);
        edge = { id: eid, spaceId: space.id, fromId: anchor.artifactId, toId: artId, relation };
      }
      this.db.sql.exec('COMMIT');
    } catch (err) {
      try {
        this.db.sql.exec('ROLLBACK');
      } catch {}
      throw err;
    }

    const artifact = this.readArtifacts([artId])[0]!;
    const placement: Placement = { id: pid, spaceId: space.id, artifactId: artId, x, y, w, h, z, updatedAt: now };
    return { artifact, placement, ...(edge ? { edge } : {}) };
  }

  /**
   * Replay-safe, quota-enforced artifact presentation invoked by host MCP tool `present_artifact`.
   * Commits artifact, placement, causal edge, and call_key deduplication atomically in one transaction.
   * Supports Tier-1 `surface` artifacts and in-place live-patching via `id` for `visual | document | surface`.
   * Pure presentation data: never triggers approvals, permission changes, or host attention.
   */
  presentFromAgent(
    caller: string,
    callKey: string,
    opts: {
      id?: string;
      kind: 'surface' | 'visual' | 'swiftui' | 'document' | 'decision' | 'preview' | 'file';
      title: string;
      content?: string;
      interactive?: boolean;
      appearance?: VisualAppearance;
      aspectRatio?: VisualAspectRatio;
      space?: string;
      requestFeedback?: boolean;
      decision?: unknown;
      preview?: unknown;
      file?: unknown;
      surface?: unknown;
    },
  ): {
    id: string;
    title: string;
    space: string;
    revision: number;
    updated: boolean;
    replayed: boolean;
    aspectRatio?: VisualAspectRatio;
    lintWarnings?: VisualLintWarning[];
  } {
    const space = this.needSpace(opts.space ?? DEFAULT_SPACE_ID);
    if (
      opts.kind !== 'surface' &&
      opts.kind !== 'visual' &&
      opts.kind !== 'swiftui' &&
      opts.kind !== 'document' &&
      opts.kind !== 'decision' &&
      opts.kind !== 'preview' &&
      opts.kind !== 'file'
    ) {
      throw new DriveError(400, 'kind must be "surface", "visual", "swiftui", "document", "decision", "preview", or "file".');
    }
    const title = (opts.title || '').replace(/\s+/g, ' ').trim().slice(0, 120);
    if (!title) throw new DriveError(400, 'Provide a short title for the artifact.');

    let patchId: string | undefined;
    if (opts.id !== undefined) {
      if (typeof opts.id !== 'string') {
        throw new DriveError(400, 'Artifact id must be a string.');
      }
      const trimmedId = opts.id.trim();
      if (trimmedId) patchId = trimmedId;
    }

    let serializedContent: string;
    let interactive = false;
    let appearance: VisualAppearance | null = null;
    let aspectRatio: VisualAspectRatio | null = null;
    let lintWarnings: VisualLintWarning[] = [];
    let lintWarningsJson: string | null = null;
    let requestFeedback = false;
    let reviewState: ArtifactReviewState | null = null;
    let boundSessionId: string | null = null;
    let decisionPayload: DecisionPayload | undefined;

    if (opts.kind === 'surface') {
      const payload = validateSurfacePayload(opts.surface);
      serializedContent = JSON.stringify(payload);
      boundSessionId = caller;
    } else if (opts.kind === 'decision') {
      decisionPayload = validateDecisionPayload(opts.decision);
      serializedContent = JSON.stringify(decisionPayload);
      requestFeedback = true;
      reviewState = 'review';
      boundSessionId = caller;
    } else if (opts.kind === 'preview') {
      const payload = validatePreviewTarget(opts.preview);
      serializedContent = JSON.stringify(payload);
      boundSessionId = caller;
    } else if (opts.kind === 'file') {
      const payload = validateFilePreviewTarget(opts.file);
      serializedContent = JSON.stringify(payload);
      boundSessionId = caller;
    } else if (opts.kind === 'swiftui') {
      serializedContent = typeof opts.content === 'string' ? opts.content : '';
      boundSessionId = caller;
    } else if (opts.kind === 'document') {
      serializedContent = typeof opts.content === 'string' ? opts.content : '';
      if (opts.requestFeedback === true) {
        requestFeedback = true;
        reviewState = 'review';
      }
      boundSessionId = caller;
    } else {
      serializedContent = typeof opts.content === 'string' ? opts.content : '';
      interactive = opts.interactive === true;
      const metaHints = extractVisualMetaHints(serializedContent);
      if (opts.appearance !== undefined) {
        if (!(VISUAL_APPEARANCES as readonly string[]).includes(opts.appearance)) {
          throw new DriveError(400, 'appearance must be "system" or "custom".');
        }
        appearance = opts.appearance;
      } else {
        appearance = metaHints.appearance ?? detectVisualAppearance(serializedContent);
      }
      if (opts.aspectRatio !== undefined) {
        if (!(VISUAL_ASPECT_RATIOS as readonly string[]).includes(opts.aspectRatio)) {
          throw new DriveError(400, `aspectRatio must be one of: ${VISUAL_ASPECT_RATIOS.join(', ')}.`);
        }
        aspectRatio = opts.aspectRatio;
      } else if (metaHints.aspectRatio) {
        aspectRatio = metaHints.aspectRatio;
      }
      lintWarnings = lintVisualHtml(serializedContent);
      lintWarningsJson = lintWarnings.length > 0 ? JSON.stringify(lintWarnings) : null;
    }

    const bytes = assertArtifactBytes(serializedContent);
    const now = Date.now();

    this.db.sql.exec('BEGIN IMMEDIATE');
    try {
      const prior = this.db.sql
        .prepare('SELECT artifact_id, space_id FROM artifact_calls WHERE call_key = ?')
        .get(callKey) as { artifact_id: string; space_id: string } | undefined;
      if (prior) {
        const existingArt = this.readArtifacts([prior.artifact_id])[0];
        this.db.sql.exec('COMMIT');
        return {
          id: prior.artifact_id,
          title: existingArt?.title ?? title,
          space: prior.space_id,
          revision: existingArt?.revision ?? 1,
          updated: false,
          replayed: true,
          ...(existingArt?.aspectRatio ? { aspectRatio: existingArt.aspectRatio } : {}),
          ...(existingArt?.lintWarnings && existingArt.lintWarnings.length > 0 ? { lintWarnings: existingArt.lintWarnings } : {}),
        };
      }

      const callerStats = this.db.sql
        .prepare('SELECT COUNT(DISTINCT artifact_id) AS n, COALESCE(SUM(bytes), 0) AS totalBytes FROM artifact_calls WHERE caller = ?')
        .get(caller) as { n: number; totalBytes: number };
      if (callerStats.totalBytes + bytes > MAX_AGENT_BYTES_PER_SESSION) {
        throw new DriveError(429, `This session reached its ${Math.round(MAX_AGENT_BYTES_PER_SESSION / (1024 * 1024))} MiB artifact quota.`);
      }

      if (patchId) {
        const existing = this.readArtifacts([patchId])[0];
        if (!existing) {
          throw new DriveError(404, `Artifact "${patchId}" not found.`);
        }
        if (
          existing.kind !== opts.kind ||
          (existing.kind !== 'visual' && existing.kind !== 'swiftui' && existing.kind !== 'document' && existing.kind !== 'surface')
        ) {
          throw new DriveError(400, 'Can only live-patch an existing visual, swiftui, document, or surface artifact of the same kind.');
        }

        // Enforce immutable creator provenance: a session may only live-patch artifacts it created
        // (prevents cross-session overwrites, human artifact mutation, and distinct-artifact quota bypass).
        const provenance = this.db.sql
          .prepare('SELECT caller FROM artifact_calls WHERE artifact_id = ? ORDER BY rowid ASC LIMIT 1')
          .get(existing.id) as { caller: string } | undefined;
        if (!provenance || provenance.caller !== caller) {
          throw new DriveError(403, 'You can only live-patch artifacts created by your own session.');
        }

        const nextInteractive =
          opts.kind === 'visual'
            ? opts.interactive !== undefined
              ? opts.interactive === true
              : Boolean(existing.interactive)
            : false;
        const metaHints = opts.kind === 'visual' ? extractVisualMetaHints(serializedContent) : {};
        const nextAppearance: VisualAppearance | null =
          opts.kind === 'visual'
            ? opts.appearance !== undefined
              ? opts.appearance
              : metaHints.appearance ?? existing.appearance ?? detectVisualAppearance(serializedContent)
            : null;
        const nextAspectRatio: VisualAspectRatio | null =
          opts.kind === 'visual'
            ? opts.aspectRatio !== undefined
              ? opts.aspectRatio
              : metaHints.aspectRatio ?? existing.aspectRatio ?? null
            : null;
        const nextRevision = existing.revision + 1;
        this.snapshotRevision(existing, caller, now);
        const contentChanged = serializedContent !== existing.content;
        const wantsReview = existing.kind === 'document' && opts.requestFeedback === true;
        const invalidateReview =
          existing.kind === 'document' &&
          contentChanged &&
          (existing.reviewState === 'approved' || existing.reviewState === 'changes_requested');

        if (invalidateReview || (wantsReview && (!existing.requestFeedback || existing.reviewState !== 'review'))) {
          const nextReqFeedback = wantsReview || Boolean(existing.requestFeedback);
          const resetState: ArtifactReviewState = nextReqFeedback ? 'review' : 'draft';
          this.db.sql
            .prepare(
              'UPDATE artifacts SET title = ?, content = ?, interactive = ?, appearance = ?, aspect_ratio = ?, lint_warnings = ?, review_state = ?, request_feedback = ?, review_note = NULL, review_client_id = NULL, review_delivered = 0, review_message = NULL, revision = revision + 1, updated_at = ? WHERE id = ?',
            )
            .run(title, serializedContent, nextInteractive ? 1 : 0, nextAppearance, nextAspectRatio, lintWarningsJson, resetState, nextReqFeedback ? 1 : 0, now, existing.id);
        } else {
          this.db.sql
            .prepare('UPDATE artifacts SET title = ?, content = ?, interactive = ?, appearance = ?, aspect_ratio = ?, lint_warnings = ?, revision = revision + 1, updated_at = ? WHERE id = ?')
            .run(title, serializedContent, nextInteractive ? 1 : 0, nextAppearance, nextAspectRatio, lintWarningsJson, now, existing.id);
        }

        const existingPlacements = this.readPlacements(space.id);
        const hasPlacement = existingPlacements.some((p) => p.artifactId === existing.id);
        if (!hasPlacement) {
          const def = DEFAULT_SIZE[opts.kind];
          const rects = existingPlacements.map((p) => ({ x: p.x, y: p.y, w: p.w, h: p.h }));
          const anchor = existingPlacements.find((p) => p.artifactId === `thread:${caller}`);
          const prefX = anchor ? anchor.x + anchor.w + GAP_X : 0;
          const prefY = anchor ? anchor.y : 0;
          const spot = findFreeSpot(rects, prefX, prefY, def.w, def.h);
          const z = existingPlacements.reduce((m, p) => Math.max(m, p.z), 0) + 1;
          const pid = randomUUID().slice(0, 12);
          this.db.sql.prepare('DELETE FROM space_dismissed WHERE space_id = ? AND artifact_id = ?').run(space.id, existing.id);
          this.db.sql
            .prepare(
              'INSERT INTO placements (id, space_id, artifact_id, x, y, w, h, z, pinned, collapsed, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, 0, ?)',
            )
            .run(pid, space.id, existing.id, spot.x, spot.y, def.w, def.h, z, now);
          if (anchor) {
            const eid = `e:${space.id}:${anchor.artifactId}:${existing.id}:evidence`;
            this.db.sql
              .prepare('INSERT OR IGNORE INTO space_edges (id, space_id, from_id, to_id, relation, created_at) VALUES (?, ?, ?, ?, ?, ?)')
              .run(eid, space.id, anchor.artifactId, existing.id, 'evidence', now);
          }
        }

        this.db.sql
          .prepare('INSERT INTO artifact_calls (call_key, caller, space_id, artifact_id, bytes, created_at) VALUES (?, ?, ?, ?, ?, ?)')
          .run(callKey, caller, space.id, existing.id, bytes, now);

        this.db.sql.exec('COMMIT');
        return {
          id: existing.id,
          title,
          space: space.id,
          revision: nextRevision,
          updated: true,
          replayed: false,
          ...(nextAspectRatio ? { aspectRatio: nextAspectRatio } : {}),
          ...(lintWarnings.length > 0 ? { lintWarnings } : {}),
        };
      }

      if (opts.kind === 'decision' && decisionPayload) {
        // Same-space comparison artifact linkage check: reject cross-space or missing artifactIds.
        if (decisionPayload.artifactId) {
          const sameSpaceArt = this.db.sql
            .prepare(
              `SELECT 1
               FROM placements p
               JOIN artifacts a ON a.id = p.artifact_id
               WHERE p.space_id = ? AND p.artifact_id = ?
               LIMIT 1`,
            )
            .get(space.id, decisionPayload.artifactId);
          if (!sameSpaceArt) {
            throw new DriveError(400, `Comparison artifact "${decisionPayload.artifactId}" does not exist in Space "${space.id}".`);
          }
        }

        // Duplicate open-decision guard: if an open decision from this caller with the same normalized
        // question already exists in this space, update/return it idempotently instead of creating a duplicate card.
        const targetQuestion = normalizeDecisionQuestion(decisionPayload.question);
        const openRows = this.db.sql
          .prepare(
            `SELECT a.id, a.title, a.content, a.revision, a.review_state
             FROM artifacts a
             JOIN placements p ON p.artifact_id = a.id
             WHERE p.space_id = ?
               AND a.kind = 'decision'
               AND a.session_id = ?
               AND a.review_state IN ('review', 'draft')
             ORDER BY a.updated_at DESC`,
          )
          .all(space.id, caller) as Array<{
          id: string;
          title: string;
          content: string | null;
          revision: number;
          review_state: string | null;
        }>;
        for (const row of openRows) {
          let existingQ: string | undefined;
          try {
            const parsed = row.content ? (JSON.parse(row.content) as DecisionPayload) : undefined;
            if (parsed?.resolvedAt !== undefined || parsed?.withdrawnAt !== undefined) continue;
            if (typeof parsed?.question === 'string') existingQ = normalizeDecisionQuestion(parsed.question);
          } catch {
            continue;
          }
          if (existingQ !== targetQuestion) continue;
          const prov = this.db.sql
            .prepare('SELECT caller FROM artifact_calls WHERE artifact_id = ? ORDER BY rowid ASC LIMIT 1')
            .get(row.id) as { caller: string } | undefined;
          // Require an immutable agent creator record — never let an agent overwrite human-created decisions.
          if (!prov || prov.caller !== caller) continue;

          const changed = row.content !== serializedContent || row.title !== title;
          const nextRev = changed ? row.revision + 1 : row.revision;
          if (changed) {
            this.db.sql
              .prepare('UPDATE artifacts SET title = ?, content = ?, revision = revision + 1, updated_at = ? WHERE id = ?')
              .run(title, serializedContent, now, row.id);
          }
          this.db.sql
            .prepare('INSERT INTO artifact_calls (call_key, caller, space_id, artifact_id, bytes, created_at) VALUES (?, ?, ?, ?, ?, ?)')
            .run(callKey, caller, space.id, row.id, changed ? bytes : 0, now);
          this.db.sql.exec('COMMIT');
          return {
            id: row.id,
            title: changed ? title : row.title,
            space: space.id,
            revision: nextRev,
            updated: changed,
            replayed: false,
          };
        }
      }

      if (callerStats.n >= MAX_AGENT_ARTIFACTS_PER_SESSION) {
        throw new DriveError(429, `This session reached its limit of ${MAX_AGENT_ARTIFACTS_PER_SESSION} presented artifacts.`);
      }
      const totalRow = this.db.sql.prepare("SELECT COUNT(*) AS n FROM artifacts WHERE kind != 'thread'").get() as { n: number };
      if (totalRow.n >= MAX_TOTAL_ARTIFACTS) {
        throw new DriveError(429, `Workspace artifact limit reached (${MAX_TOTAL_ARTIFACTS}).`);
      }

      const artId = `${opts.kind}:${randomUUID().slice(0, 10)}`;
      const existingPlacements = this.readPlacements(space.id);
      const def = DEFAULT_SIZE[opts.kind];
      const rects = existingPlacements.map((p) => ({ x: p.x, y: p.y, w: p.w, h: p.h }));
      const anchor = existingPlacements.find((p) => p.artifactId === `thread:${caller}`);
      const prefX = anchor ? anchor.x + anchor.w + GAP_X : 0;
      const prefY = anchor ? anchor.y : 0;
      const spot = findFreeSpot(rects, prefX, prefY, def.w, def.h);
      const z = existingPlacements.reduce((m, p) => Math.max(m, p.z), 0) + 1;
      const pid = randomUUID().slice(0, 12);

      this.db.sql
        .prepare(
          'INSERT INTO artifacts (id, kind, title, session_id, content, interactive, appearance, aspect_ratio, lint_warnings, review_state, request_feedback, review_note, revision, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, 1, ?, ?)',
        )
        .run(
          artId,
          opts.kind,
          title,
          boundSessionId,
          serializedContent,
          interactive ? 1 : 0,
          appearance,
          aspectRatio,
          lintWarningsJson,
          reviewState,
          requestFeedback ? 1 : 0,
          now,
          now,
        );
      this.db.sql
        .prepare(
          'INSERT INTO placements (id, space_id, artifact_id, x, y, w, h, z, pinned, collapsed, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, 0, ?)',
        )
        .run(pid, space.id, artId, spot.x, spot.y, def.w, def.h, z, now);
      if (anchor) {
        const eid = `e:${space.id}:${anchor.artifactId}:${artId}:evidence`;
        this.db.sql
          .prepare('INSERT OR IGNORE INTO space_edges (id, space_id, from_id, to_id, relation, created_at) VALUES (?, ?, ?, ?, ?, ?)')
          .run(eid, space.id, anchor.artifactId, artId, 'evidence', now);
      }
      this.db.sql
        .prepare('INSERT INTO artifact_calls (call_key, caller, space_id, artifact_id, bytes, created_at) VALUES (?, ?, ?, ?, ?, ?)')
        .run(callKey, caller, space.id, artId, bytes, now);

      this.db.sql.exec('COMMIT');
      return {
        id: artId,
        title,
        space: space.id,
        revision: 1,
        updated: false,
        replayed: false,
        ...(aspectRatio ? { aspectRatio } : {}),
        ...(lintWarnings.length > 0 ? { lintWarnings } : {}),
      };
    } catch (err) {
      try {
        this.db.sql.exec('ROLLBACK');
      } catch {}
      throw err;
    }
  }

  /**
   * Agent-initiated withdrawal of an open structured `decision` artifact.
   * Atomically enforces immutable creator provenance, open-only state (`review` | `draft`),
   * optional optimistic `expectedRevision`, and idempotency by `callId`.
   * Terminal: withdrawn decisions cannot be reviewed or resolved later, and emit ZERO synthetic user messages.
   */
  withdrawDecision(input: {
    id: string;
    reason: string;
    expectedRevision?: number;
    callerSession: string;
    callId?: string;
  }): { artifact: Artifact; spaceIds: string[]; replayed: boolean } {
    const id = typeof input.id === 'string' ? input.id.trim() : '';
    if (!id) throw new DriveError(400, 'Provide the decision artifact id to withdraw.');
    const callerSession = typeof input.callerSession === 'string' ? input.callerSession.trim() : '';
    if (!callerSession) throw new DriveError(400, 'Missing caller session.');
    if (typeof input.reason !== 'string') {
      throw new DriveError(400, 'Provide a brief reason for withdrawing the decision.');
    }
    const trimmedReason = input.reason.replace(/\s+/g, ' ').trim();
    if (!trimmedReason) {
      throw new DriveError(400, 'Provide a brief reason for withdrawing the decision.');
    }
    const boundedReason = trimmedReason.slice(0, 400);
    const callId = typeof input.callId === 'string' && input.callId.trim() ? input.callId.trim() : undefined;
    const withdrawCallKey = callId ? `withdraw:${callerSession}:${callId}` : undefined;
    const now = Date.now();

    this.db.sql.exec('BEGIN IMMEDIATE');
    try {
      if (withdrawCallKey) {
        const prior = this.db.sql
          .prepare('SELECT artifact_id FROM artifact_calls WHERE call_key = ?')
          .get(withdrawCallKey) as { artifact_id: string } | undefined;
        if (prior && prior.artifact_id === id) {
          const existing = this.readArtifacts([id])[0];
          const spaceIds = (
            this.db.sql.prepare('SELECT DISTINCT space_id FROM placements WHERE artifact_id = ?').all(id) as { space_id: string }[]
          ).map((r) => r.space_id);
          this.db.sql.exec('COMMIT');
          if (!existing) throw new DriveError(404, 'Decision artifact not found.');
          return { artifact: existing, spaceIds, replayed: true };
        }
      }

      const existing = this.readArtifacts([id])[0];
      if (!existing) throw new DriveError(404, 'Decision artifact not found.');
      if (existing.kind !== 'decision') {
        throw new DriveError(400, 'Only decision artifacts can be withdrawn.');
      }

      // Immutable creator provenance check: require an explicit artifact_calls creator record matching callerSession
      // (never fall back to session_id, so agents cannot withdraw human-created decisions bound to a session).
      const provenance = this.db.sql
        .prepare('SELECT caller FROM artifact_calls WHERE artifact_id = ? ORDER BY rowid ASC LIMIT 1')
        .get(existing.id) as { caller: string } | undefined;
      if (!provenance || provenance.caller !== callerSession) {
        throw new DriveError(403, 'Only the session that created this decision can withdraw it.');
      }

      // Open state only: NEVER withdraw an already resolved or withdrawn decision.
      if (existing.reviewState === 'withdrawn') {
        throw new DriveError(409, 'Decision was already withdrawn.');
      }
      if (existing.reviewState !== 'review' && existing.reviewState !== 'draft') {
        throw new DriveError(409, 'Cannot withdraw a decision that has already been resolved.');
      }

      if (input.expectedRevision !== undefined) {
        if (!Number.isInteger(input.expectedRevision) || input.expectedRevision !== existing.revision) {
          throw new DriveError(409, `Decision revision mismatch (expected ${input.expectedRevision}, current ${existing.revision}).`);
        }
      }

      let parsed: unknown;
      try {
        parsed = existing.content ? JSON.parse(existing.content) : undefined;
      } catch {
        throw new DriveError(400, 'Decision artifact content is invalid JSON.');
      }
      const base = validateDecisionPayload(parsed);
      const nextPayload: DecisionPayload = {
        ...base,
        withdrawnAt: now,
        withdrawnReason: boundedReason,
        withdrawnBy: callerSession,
      };
      const nextContent = JSON.stringify(nextPayload);
      assertArtifactBytes(nextContent);

      this.db.sql
        .prepare(
          `UPDATE artifacts
           SET content = ?, review_state = 'withdrawn', request_feedback = 0, revision = revision + 1, updated_at = ?
           WHERE id = ?`,
        )
        .run(nextContent, now, id);

      const spaceIds = (
        this.db.sql.prepare('SELECT DISTINCT space_id FROM placements WHERE artifact_id = ?').all(id) as { space_id: string }[]
      ).map((r) => r.space_id);

      if (withdrawCallKey) {
        this.db.sql
          .prepare('INSERT OR IGNORE INTO artifact_calls (call_key, caller, space_id, artifact_id, bytes, created_at) VALUES (?, ?, ?, ?, 0, ?)')
          .run(withdrawCallKey, callerSession, spaceIds[0] ?? DEFAULT_SPACE_ID, id, now);
      }

      const updated = this.readArtifacts([id])[0]!;
      this.db.sql.exec('COMMIT');
      return { artifact: updated, spaceIds, replayed: false };
    } catch (err) {
      try {
        this.db.sql.exec('ROLLBACK');
      } catch {}
      throw err;
    }
  }

  /**
   * Human-authenticated review action on a reviewable `document` or `decision` artifact.
   * Enforces optimistic concurrency (`expectedRevision`) when supplied, supports idempotent
   * delivery retries via `clientId`, and returns a concise human message for `artifact.sessionId`.
   */
  reviewArtifact(
    id: string,
    input: {
      action: 'approve' | 'changes_requested' | 'decide';
      note?: string;
      optionId?: string;
      by?: string;
      expectedRevision?: number;
      clientId?: string;
    },
  ): { artifact: Artifact; spaceIds: string[]; messageText: string; alreadyDelivered?: boolean; clientId?: string } {
    const existing = this.readArtifacts([id])[0];
    if (!existing) throw new DriveError(404, 'Artifact not found');
    if (existing.kind !== 'document' && existing.kind !== 'decision') {
      throw new DriveError(400, 'Only document and decision artifacts can be reviewed.');
    }
    if (existing.reviewState === 'withdrawn') {
      throw new DriveError(409, 'Decision was withdrawn');
    }

    const spaceIds = (
      this.db.sql.prepare('SELECT DISTINCT space_id FROM placements WHERE artifact_id = ?').all(id) as { space_id: string }[]
    ).map((r) => r.space_id);

    const clientId =
      typeof input.clientId === 'string' && /^[\w:-]{1,120}$/.test(input.clientId.trim())
        ? input.clientId.trim()
        : undefined;

    // Idempotent retry: if the exact same clientId already committed this review, never duplicate
    // state mutations or re-send an already delivered message.
    if (clientId) {
      const prev = this.db.sql
        .prepare('SELECT review_client_id, review_delivered, review_message FROM artifacts WHERE id = ?')
        .get(id) as { review_client_id: string | null; review_delivered: number; review_message: string | null } | undefined;
      if (prev?.review_client_id === clientId && prev.review_message) {
        return {
          artifact: existing,
          spaceIds,
          messageText: prev.review_message,
          alreadyDelivered: prev.review_delivered === 1,
          clientId,
        };
      }
    }

    if (input.expectedRevision !== undefined) {
      if (!Number.isInteger(input.expectedRevision) || input.expectedRevision !== existing.revision) {
        throw new DriveError(409, 'This artifact changed while you were reviewing it. Refresh to review the latest version.');
      }
    }

    const now = Date.now();
    let nextContent: string | undefined = existing.content;
    let nextReviewState: ArtifactReviewState;
    let nextReviewNote: string | null = null;
    let messageText: string;

    if (input.action === 'approve') {
      if (existing.kind === 'decision') {
        throw new DriveError(400, 'Choose an option with action "decide" for decision artifacts.');
      }
      let trimmedNote: string | undefined;
      if (input.note !== undefined && input.note !== null) {
        if (typeof input.note !== 'string') throw new DriveError(400, 'Review note must be a string.');
        const t = input.note.trim();
        if (t.length > 2000) throw new DriveError(400, 'Review note must be 2000 characters or fewer.');
        if (t) trimmedNote = t;
      }
      nextReviewState = 'approved';
      nextReviewNote = trimmedNote ?? null;
      messageText = trimmedNote
        ? `Approved "${existing.title}" — proceed. ${trimmedNote}`
        : `Approved "${existing.title}" — proceed.`;
    } else if (input.action === 'changes_requested') {
      if (typeof input.note !== 'string') {
        throw new DriveError(400, 'Provide a feedback note explaining the requested changes.');
      }
      const trimmedNote = input.note.trim();
      if (!trimmedNote) {
        throw new DriveError(400, 'Provide a feedback note explaining the requested changes.');
      }
      if (trimmedNote.length > 2000) {
        throw new DriveError(400, 'Feedback note must be 2000 characters or fewer.');
      }
      nextReviewState = 'changes_requested';
      nextReviewNote = trimmedNote;
      messageText = `Requested changes on "${existing.title}": ${trimmedNote}`;
    } else if (input.action === 'decide') {
      if (existing.kind !== 'decision') {
        throw new DriveError(400, 'Action "decide" is only valid for decision artifacts.');
      }
      if (typeof input.optionId !== 'string' || !input.optionId.trim()) {
        throw new DriveError(400, 'Provide an optionId to confirm a decision.');
      }
      let parsed: unknown;
      try {
        parsed = existing.content ? JSON.parse(existing.content) : undefined;
      } catch {
        throw new DriveError(400, 'Decision artifact content is invalid JSON.');
      }
      const base = validateDecisionPayload(parsed);
      const chosen = base.options.find((o) => o.id === input.optionId);
      if (!chosen) {
        throw new DriveError(400, `Option "${input.optionId}" does not exist on this decision.`);
      }
      let customNote: string | undefined;
      if (input.note !== undefined && input.note !== null) {
        if (typeof input.note !== 'string') throw new DriveError(400, 'Decision note must be a string.');
        const t = input.note.trim();
        if (t.length > 1000) throw new DriveError(400, 'Decision note must be 1000 characters or fewer.');
        if (t) customNote = t;
      }
      const resolvedBy = typeof input.by === 'string' && input.by.trim() ? input.by.trim().slice(0, 80) : undefined;
      const nextPayload: DecisionPayload = {
        ...base,
        selectedOptionId: chosen.id,
        ...(customNote ? { customNote } : {}),
        resolvedAt: now,
        ...(resolvedBy ? { resolvedBy } : {}),
      };
      nextContent = JSON.stringify(nextPayload);
      assertArtifactBytes(nextContent);
      nextReviewState = 'approved';
      nextReviewNote = customNote ?? null;
      messageText = customNote
        ? `Decision on "${existing.title}": ${chosen.label} — ${customNote}`
        : `Decision on "${existing.title}": ${chosen.label}`;
    } else {
      throw new DriveError(400, `Unknown review action: ${String(input.action)}`);
    }

    this.db.sql
      .prepare(
        'UPDATE artifacts SET content = ?, review_state = ?, review_note = ?, review_client_id = ?, review_delivered = 0, review_message = ?, revision = revision + 1, updated_at = ? WHERE id = ?',
      )
      .run(nextContent ?? null, nextReviewState, nextReviewNote, clientId ?? null, messageText, now, id);

    const artifact = this.readArtifacts([id])[0]!;
    return { artifact, spaceIds, messageText, alreadyDelivered: false, clientId };
  }

  /** Marks a persisted review's session message delivery as completed and returns the refreshed artifact. */
  markReviewDelivered(id: string, clientId?: string): Artifact | undefined {
    if (clientId) {
      this.db.sql
        .prepare('UPDATE artifacts SET review_delivered = 1 WHERE id = ? AND review_client_id = ?')
        .run(id, clientId);
    } else {
      this.db.sql.prepare('UPDATE artifacts SET review_delivered = 1 WHERE id = ?').run(id);
    }
    return this.readArtifacts([id])[0];
  }

  private snapshotRevision(existing: Artifact, editedBy: string | undefined, at: number): void {
    if (existing.kind !== 'visual' && existing.kind !== 'swiftui' && existing.kind !== 'document' && existing.kind !== 'surface') return;
    this.db.sql
      .prepare(
        'INSERT OR IGNORE INTO artifact_revisions (artifact_id, revision, title, content, interactive, appearance, edited_by, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      )
      .run(
        existing.id,
        existing.revision,
        existing.title,
        existing.content ?? null,
        existing.interactive ? 1 : 0,
        existing.appearance ?? null,
        editedBy ?? null,
        existing.updatedAt || at,
      );
    this.db.sql
      .prepare(
        `DELETE FROM artifact_revisions
         WHERE artifact_id = ?
           AND revision NOT IN (
             SELECT revision FROM artifact_revisions WHERE artifact_id = ? ORDER BY revision DESC LIMIT 20
           )
           AND NOT EXISTS (
             SELECT 1 FROM work_links
             WHERE kind = 'artifact'
               AND target = artifact_revisions.artifact_id
               AND version = CAST(artifact_revisions.revision AS TEXT)
           )`,
      )
      .run(existing.id, existing.id);
  }

  /** Lists all non-thread artifacts across all Spaces (for host-derived flow projections). */
  listAllArtifacts(): Artifact[] {
    const rows = this.db.sql
      .prepare("SELECT id FROM artifacts WHERE kind != 'thread' ORDER BY updated_at DESC")
      .all() as Array<{ id: string }>;
    return this.readArtifacts(rows.map((r) => r.id));
  }

  /** Lists non-thread artifacts placed in a Space (default `main`) for agent inspection. */
  listSpaceArtifacts(spaceId?: string): Array<{
    id: string;
    kind: ArtifactKind;
    title: string;
    revision: number;
    interactive?: boolean;
    appearance?: VisualAppearance;
    aspectRatio?: VisualAspectRatio;
    lintWarnings?: VisualLintWarning[];
    sessionId?: string;
    bytes: number;
    updatedAt: number;
  }> {
    const space = this.needSpace(spaceId ?? DEFAULT_SPACE_ID);
    const placements = this.readPlacements(space.id);
    const ids = placements.map((p) => p.artifactId).filter((id) => !id.startsWith('thread:'));
    const artifacts = this.readArtifacts(ids);
    return artifacts
      .filter((a) => a.kind !== 'thread')
      .map((a) => ({
        id: a.id,
        kind: a.kind,
        title: a.title,
        revision: a.revision,
        ...(a.interactive ? { interactive: true } : {}),
        ...(a.appearance ? { appearance: a.appearance } : {}),
        ...(a.sessionId ? { sessionId: a.sessionId } : {}),
        bytes: Buffer.byteLength(a.content ?? '', 'utf8'),
        updatedAt: a.updatedAt,
      }));
  }

  /** Reads an artifact's metadata and content by id (read-only, capped cleanly for agent context). */
  readArtifactById(
    artifactId: string,
    opts?: { maxChars?: number },
  ): {
    id: string;
    kind: ArtifactKind;
    title: string;
    revision: number;
    interactive?: boolean;
    appearance?: VisualAppearance;
    aspectRatio?: VisualAspectRatio;
    lintWarnings?: VisualLintWarning[];
    sessionId?: string;
    content: string;
    truncated: boolean;
    totalChars: number;
    previousRevisions: number[];
    updatedAt: number;
  } {
    const cleanId = (artifactId || '').trim();
    if (!cleanId) throw new DriveError(400, 'Provide an artifact id.');
    const existing = this.readArtifacts([cleanId])[0];
    if (!existing) throw new DriveError(404, `Artifact "${cleanId}" not found.`);
    const full = existing.content ?? '';
    const cap = Math.max(1024, Math.min(256 * 1024, Math.floor(opts?.maxChars ?? 65536)));
    const truncated = full.length > cap;
    const revRows = this.db.sql
      .prepare('SELECT revision FROM artifact_revisions WHERE artifact_id = ? ORDER BY revision DESC LIMIT 20')
      .all(existing.id) as { revision: number }[];
    return {
      id: existing.id,
      kind: existing.kind,
      title: existing.title,
      revision: existing.revision,
      ...(existing.interactive ? { interactive: true } : {}),
      ...(existing.appearance ? { appearance: existing.appearance } : {}),
      ...(existing.aspectRatio ? { aspectRatio: existing.aspectRatio } : {}),
      ...(existing.lintWarnings && existing.lintWarnings.length > 0 ? { lintWarnings: existing.lintWarnings } : {}),
      ...(existing.sessionId ? { sessionId: existing.sessionId } : {}),
      content: truncated ? full.slice(0, cap) : full,
      truncated,
      totalChars: full.length,
      previousRevisions: revRows.map((r) => r.revision),
      updatedAt: existing.updatedAt,
    };
  }

  /**
   * Surgically patches an existing visual, document, or surface artifact via ordered search/replace edits.
   * Replay-safe by callKey, quota-checked, and always snapshots the previous revision so the user can step back in 1 click.
   */
  patchFromAgent(
    caller: string,
    callKey: string,
    opts: {
      id: string;
      edits: Array<{ old: string; new: string; replaceAll?: boolean }>;
      title?: string;
      interactive?: boolean;
      appearance?: VisualAppearance;
      aspectRatio?: VisualAspectRatio;
      space?: string;
    },
  ): {
    id: string;
    title: string;
    kind: ArtifactKind;
    spaceIds: string[];
    revision: number;
    applied: number;
    replayed: boolean;
    aspectRatio?: VisualAspectRatio;
    lintWarnings?: VisualLintWarning[];
  } {
    const cleanId = (opts.id || '').trim();
    if (!cleanId) throw new DriveError(400, 'Provide an artifact id to patch.');
    if (!Array.isArray(opts.edits) || opts.edits.length === 0) {
      throw new DriveError(400, 'Provide at least one { old, new } edit.');
    }
    if (opts.edits.length > 12) {
      throw new DriveError(400, 'At most 12 edits per patch_artifact call.');
    }
    const now = Date.now();
    this.db.sql.exec('BEGIN IMMEDIATE');
    try {
      const prior = this.db.sql
        .prepare('SELECT artifact_id, space_id FROM artifact_calls WHERE call_key = ?')
        .get(callKey) as { artifact_id: string; space_id: string } | undefined;
      if (prior) {
        const art = this.readArtifacts([prior.artifact_id])[0];
        this.db.sql.exec('COMMIT');
        return {
          id: prior.artifact_id,
          title: art?.title ?? cleanId,
          kind: art?.kind ?? 'visual',
          spaceIds: [prior.space_id],
          revision: art?.revision ?? 1,
          applied: 0,
          replayed: true,
          ...(art?.aspectRatio ? { aspectRatio: art.aspectRatio } : {}),
          ...(art?.lintWarnings && art.lintWarnings.length > 0 ? { lintWarnings: art.lintWarnings } : {}),
        };
      }

      const existing = this.readArtifacts([cleanId])[0];
      if (!existing) throw new DriveError(404, `Artifact "${cleanId}" not found.`);
      if (existing.kind !== 'visual' && existing.kind !== 'swiftui' && existing.kind !== 'document' && existing.kind !== 'surface') {
        throw new DriveError(400, `Cannot patch ${existing.kind} artifacts; only visual, swiftui, document, and surface artifacts support patching.`);
      }
      if (existing.kind === 'swiftui') {
        const provenance = this.db.sql
          .prepare('SELECT caller FROM artifact_calls WHERE artifact_id = ? ORDER BY rowid ASC LIMIT 1')
          .get(existing.id) as { caller: string } | undefined;
        if (!provenance || provenance.caller !== caller) {
          throw new DriveError(403, 'You can only patch SwiftUI artifacts created by your own session.');
        }
      }

      let nextContent = existing.content ?? '';
      for (let i = 0; i < opts.edits.length; i++) {
        const edit = opts.edits[i]!;
        if (typeof edit.old !== 'string' || !edit.old.length) {
          throw new DriveError(400, `Edit #${i + 1}: "old" must be a non-empty string.`);
        }
        if (typeof edit.new !== 'string') {
          throw new DriveError(400, `Edit #${i + 1}: "new" must be a string.`);
        }
        const firstIdx = nextContent.indexOf(edit.old);
        if (firstIdx === -1) {
          throw new DriveError(400, `Edit #${i + 1}: target text not found in artifact "${existing.id}". Call read_artifact first to inspect exact content.`);
        }
        if (edit.replaceAll) {
          nextContent = nextContent.split(edit.old).join(edit.new);
        } else {
          const secondIdx = nextContent.indexOf(edit.old, firstIdx + edit.old.length);
          if (secondIdx !== -1) {
            throw new DriveError(
              400,
              `Edit #${i + 1}: target text matched multiple places in "${existing.id}". Include more surrounding context or pass replaceAll: true.`,
            );
          }
          nextContent = nextContent.slice(0, firstIdx) + edit.new + nextContent.slice(firstIdx + edit.old.length);
        }
      }

      if (existing.kind === 'surface') {
        let parsed: unknown;
        try {
          parsed = JSON.parse(nextContent);
        } catch {
          throw new DriveError(400, 'Patched surface content is not valid JSON.');
        }
        nextContent = JSON.stringify(validateSurfacePayload(parsed));
      }

      const bytes = assertArtifactBytes(nextContent);
      const callerStats = this.db.sql
        .prepare('SELECT COALESCE(SUM(bytes), 0) AS totalBytes FROM artifact_calls WHERE caller = ?')
        .get(caller) as { totalBytes: number };
      if (callerStats.totalBytes + bytes > MAX_AGENT_BYTES_PER_SESSION) {
        throw new DriveError(429, `This session reached its ${Math.round(MAX_AGENT_BYTES_PER_SESSION / (1024 * 1024))} MiB artifact quota.`);
      }

      const nextTitle =
        typeof opts.title === 'string' && opts.title.trim()
          ? opts.title.replace(/\s+/g, ' ').trim().slice(0, 120)
          : existing.title;
      const nextInteractive =
        existing.kind === 'visual'
          ? opts.interactive !== undefined
            ? opts.interactive === true
            : Boolean(existing.interactive)
          : false;
      let nextAppearance: VisualAppearance | null = null;
      let nextAspectRatio: VisualAspectRatio | null = null;
      let nextLintWarnings: VisualLintWarning[] = [];
      let nextLintWarningsJson: string | null = null;
      if (existing.kind === 'visual') {
        const metaHints = extractVisualMetaHints(nextContent);
        if (opts.appearance !== undefined) {
          if (!(VISUAL_APPEARANCES as readonly string[]).includes(opts.appearance)) {
            throw new DriveError(400, 'appearance must be "system" or "custom".');
          }
          nextAppearance = opts.appearance;
        } else {
          nextAppearance = metaHints.appearance ?? existing.appearance ?? detectVisualAppearance(nextContent);
        }
        if (opts.aspectRatio !== undefined) {
          if (!(VISUAL_ASPECT_RATIOS as readonly string[]).includes(opts.aspectRatio)) {
            throw new DriveError(400, `aspectRatio must be one of: ${VISUAL_ASPECT_RATIOS.join(', ')}.`);
          }
          nextAspectRatio = opts.aspectRatio;
        } else {
          nextAspectRatio = metaHints.aspectRatio ?? existing.aspectRatio ?? null;
        }
        nextLintWarnings = lintVisualHtml(nextContent);
        nextLintWarningsJson = nextLintWarnings.length > 0 ? JSON.stringify(nextLintWarnings) : null;
      }

      this.snapshotRevision(existing, caller, now);

      const contentChanged = nextContent !== (existing.content ?? '');
      const invalidateReview =
        existing.kind === 'document' &&
        contentChanged &&
        (existing.reviewState === 'approved' || existing.reviewState === 'changes_requested');
      if (invalidateReview) {
        const resetState: ArtifactReviewState = existing.requestFeedback ? 'review' : 'draft';
        this.db.sql
          .prepare(
            'UPDATE artifacts SET title = ?, content = ?, interactive = ?, appearance = ?, aspect_ratio = ?, lint_warnings = ?, review_state = ?, review_note = NULL, review_client_id = NULL, review_delivered = 0, review_message = NULL, revision = revision + 1, updated_at = ? WHERE id = ?',
          )
          .run(nextTitle, nextContent, nextInteractive ? 1 : 0, nextAppearance, nextAspectRatio, nextLintWarningsJson, resetState, now, existing.id);
      } else {
        this.db.sql
          .prepare('UPDATE artifacts SET title = ?, content = ?, interactive = ?, appearance = ?, aspect_ratio = ?, lint_warnings = ?, revision = revision + 1, updated_at = ? WHERE id = ?')
          .run(nextTitle, nextContent, nextInteractive ? 1 : 0, nextAppearance, nextAspectRatio, nextLintWarningsJson, now, existing.id);
      }

      const spaceRows = this.db.sql
        .prepare('SELECT DISTINCT space_id FROM placements WHERE artifact_id = ?')
        .all(existing.id) as { space_id: string }[];
      const spaceIds = spaceRows.length > 0 ? spaceRows.map((r) => r.space_id) : [opts.space ?? DEFAULT_SPACE_ID];

      this.db.sql
        .prepare('INSERT INTO artifact_calls (call_key, caller, space_id, artifact_id, bytes, created_at) VALUES (?, ?, ?, ?, ?, ?)')
        .run(callKey, caller, spaceIds[0]!, existing.id, bytes, now);

      this.db.sql.exec('COMMIT');
      return {
        id: existing.id,
        title: nextTitle,
        kind: existing.kind,
        spaceIds,
        revision: existing.revision + 1,
        applied: opts.edits.length,
        replayed: false,
        ...(nextAspectRatio ? { aspectRatio: nextAspectRatio } : {}),
        ...(nextLintWarnings.length > 0 ? { lintWarnings: nextLintWarnings } : {}),
      };
    } catch (err) {
      this.db.sql.exec('ROLLBACK');
      throw err;
    }
  }

  /** Lists stored prior revisions for an artifact (newest first). */
  listArtifactRevisions(
    spaceId: string,
    artifactId: string,
  ): Array<{ revision: number; title: string; editedBy?: string; createdAt: number }> {
    const space = this.needSpace(spaceId);
    const member = this.db.sql
      .prepare('SELECT 1 FROM placements WHERE space_id = ? AND artifact_id = ?')
      .get(space.id, artifactId);
    if (!member) throw new DriveError(404, 'Artifact not found in this space');
    const rows = this.db.sql
      .prepare('SELECT revision, title, edited_by, created_at FROM artifact_revisions WHERE artifact_id = ? ORDER BY revision DESC LIMIT 20')
      .all(artifactId) as Array<{ revision: number; title: string; edited_by: string | null; created_at: number }>;
    return rows.map((r) => ({
      revision: r.revision,
      title: r.title,
      ...(r.edited_by ? { editedBy: r.edited_by } : {}),
      createdAt: r.created_at,
    }));
  }

  /** Restores an artifact to a previous revision snapshot (snapshotting current state first so undo is non-destructive). */
  restoreArtifactRevision(
    spaceId: string,
    artifactId: string,
    targetRevision: number,
    expectedRevision?: number,
  ): { artifact: Artifact; spaceIds: string[] } {
    const space = this.needSpace(spaceId);
    const member = this.db.sql
      .prepare('SELECT 1 FROM placements WHERE space_id = ? AND artifact_id = ?')
      .get(space.id, artifactId);
    if (!member) throw new DriveError(404, 'Artifact not found in this space');
    const now = Date.now();
    this.db.sql.exec('BEGIN IMMEDIATE');
    try {
      const existing = this.readArtifacts([artifactId])[0];
      if (!existing) throw new DriveError(404, 'Artifact not found');
      if (expectedRevision !== undefined && existing.revision !== expectedRevision) {
        throw new DriveError(409, `Artifact "${artifactId}" moved to revision ${existing.revision}; reload before restoring.`);
      }
      const snap = this.db.sql
        .prepare('SELECT title, content, interactive, appearance FROM artifact_revisions WHERE artifact_id = ? AND revision = ?')
        .get(artifactId, targetRevision) as { title: string; content: string | null; interactive: number; appearance: string | null } | undefined;
      if (!snap) throw new DriveError(404, `Revision ${targetRevision} not found for artifact "${artifactId}".`);
      const restoredAppearance =
        existing.kind === 'visual'
          ? snap.appearance === 'system' || snap.appearance === 'custom'
            ? snap.appearance
            : detectVisualAppearance(snap.content ?? undefined)
          : null;
      this.snapshotRevision(existing, 'restore', now);
      this.db.sql
        .prepare('UPDATE artifacts SET title = ?, content = ?, interactive = ?, appearance = ?, revision = revision + 1, updated_at = ? WHERE id = ?')
        .run(snap.title, snap.content, snap.interactive, restoredAppearance, now, artifactId);
      this.db.sql.exec('COMMIT');
    } catch (err) {
      this.db.sql.exec('ROLLBACK');
      throw err;
    }
    const updated = this.readArtifacts([artifactId])[0]!;
    const rows = this.db.sql
      .prepare('SELECT DISTINCT space_id FROM placements WHERE artifact_id = ?')
      .all(artifactId) as { space_id: string }[];
    return { artifact: updated, spaceIds: rows.map((r) => r.space_id) };
  }

  /** Updates an artifact's title or content after verifying membership in `spaceId`, returning all affected Space IDs. */
  updateArtifact(spaceId: string, artifactId: string, patch: { title?: string; content?: string }): { artifact: Artifact; spaceIds: string[] } {
    const space = this.needSpace(spaceId);
    const member = this.db.sql
      .prepare('SELECT 1 FROM placements WHERE space_id = ? AND artifact_id = ?')
      .get(space.id, artifactId);
    if (!member) throw new DriveError(404, 'Artifact not found in this space');
    const existing = this.readArtifacts([artifactId])[0];
    if (!existing) throw new DriveError(404, 'Artifact not found');
    const title = typeof patch.title === 'string' && patch.title.trim() ? patch.title.replace(/\s+/g, ' ').trim().slice(0, 160) : existing.title;
    if (typeof patch.content === 'string') assertArtifactBytes(patch.content);
    let content = typeof patch.content === 'string' ? patch.content : existing.content;
    if (typeof patch.content === 'string' && existing.kind === 'surface') {
      let parsed: unknown;
      try {
        parsed = JSON.parse(patch.content);
      } catch {
        throw new DriveError(400, 'Surface content must be valid JSON.');
      }
      content = JSON.stringify(validateSurfacePayload(parsed));
    } else if (typeof patch.content === 'string' && existing.kind === 'preview') {
      let parsed: unknown;
      try {
        parsed = JSON.parse(patch.content);
      } catch {
        throw new DriveError(400, 'Preview content must be valid JSON.');
      }
      content = JSON.stringify(validatePreviewTarget(parsed));
    } else if (typeof patch.content === 'string' && existing.kind === 'file') {
      let parsed: unknown;
      try {
        parsed = JSON.parse(patch.content);
      } catch {
        throw new DriveError(400, 'File preview content must be valid JSON.');
      }
      content = JSON.stringify(validateFilePreviewTarget(parsed));
    }
    const contentChanged = typeof patch.content === 'string' && patch.content !== existing.content;
    const now = Date.now();
    this.snapshotRevision(existing, 'user', now);
    // Editing reviewed content invalidates any prior Approved / Changes requested sign-off.
    if (contentChanged && (existing.reviewState === 'approved' || existing.reviewState === 'changes_requested')) {
      const resetState: ArtifactReviewState = existing.requestFeedback ? 'review' : 'draft';
      this.db.sql
        .prepare(
          'UPDATE artifacts SET title = ?, content = ?, review_state = ?, review_note = NULL, review_client_id = NULL, review_delivered = 0, review_message = NULL, revision = revision + 1, updated_at = ? WHERE id = ?',
        )
        .run(title, content ?? null, resetState, now, artifactId);
    } else {
      this.db.sql
        .prepare('UPDATE artifacts SET title = ?, content = ?, revision = revision + 1, updated_at = ? WHERE id = ?')
        .run(title, content ?? null, now, artifactId);
    }
    const spaceIds = (
      this.db.sql.prepare('SELECT DISTINCT space_id FROM placements WHERE artifact_id = ?').all(artifactId) as { space_id: string }[]
    ).map((r) => r.space_id);
    const artifact = this.readArtifacts([artifactId])[0]!;
    return { artifact, spaceIds: spaceIds.length ? spaceIds : [space.id] };
  }

  updatePlacement(
    spaceId: string,
    placementId: string,
    patch: { x?: number; y?: number; w?: number; h?: number; z?: number; pinned?: boolean; collapsed?: boolean },
  ): Placement {
    const space = this.needSpace(spaceId);
    const cur = this.readPlacements(space.id).find((p) => p.id === placementId);
    if (!cur) throw new DriveError(404, 'Placement not found');
    const next: Placement = {
      ...cur,
      x: patch.x !== undefined ? Math.round(clamp(patch.x, -50_000, 50_000, cur.x)) : cur.x,
      y: patch.y !== undefined ? Math.round(clamp(patch.y, -50_000, 50_000, cur.y)) : cur.y,
      w: patch.w !== undefined ? Math.round(clamp(patch.w, 220, 1800, cur.w)) : cur.w,
      h: patch.h !== undefined ? Math.round(clamp(patch.h, 140, 1600, cur.h)) : cur.h,
      z: patch.z !== undefined ? Math.round(clamp(patch.z, 0, 1_000_000, cur.z)) : cur.z,
      pinned: typeof patch.pinned === 'boolean' ? patch.pinned : cur.pinned,
      collapsed: typeof patch.collapsed === 'boolean' ? patch.collapsed : cur.collapsed,
      updatedAt: Date.now(),
    };
    this.db.sql
      .prepare('UPDATE placements SET x = ?, y = ?, w = ?, h = ?, z = ?, pinned = ?, collapsed = ?, updated_at = ? WHERE id = ? AND space_id = ?')
      .run(next.x, next.y, next.w, next.h, next.z, next.pinned ? 1 : 0, next.collapsed ? 1 : 0, next.updatedAt, placementId, space.id);
    return next;
  }

  private isWorkLinkedArtifact(artifactId: string): boolean {
    const linked = this.db.sql
      .prepare("SELECT 1 AS ok FROM work_links WHERE kind = 'artifact' AND target = ? LIMIT 1")
      .get(artifactId) as { ok?: number } | undefined;
    return linked?.ok === 1;
  }

  removePlacement(spaceId: string, placementId: string): void {
    const space = this.needSpace(spaceId);
    const cur = this.readPlacements(space.id).find((p) => p.id === placementId);
    if (!cur) return;
    const art = this.readArtifacts([cur.artifactId])[0];
    const now = Date.now();
    this.db.sql.exec('BEGIN IMMEDIATE');
    try {
      this.db.sql.prepare('DELETE FROM placements WHERE id = ? AND space_id = ?').run(placementId, space.id);
      this.db.sql.prepare('DELETE FROM space_edges WHERE space_id = ? AND (from_id = ? OR to_id = ?)').run(space.id, cur.artifactId, cur.artifactId);
      if (art?.kind === 'thread') {
        this.db.sql
          .prepare('INSERT OR REPLACE INTO space_dismissed (space_id, artifact_id, at) VALUES (?, ?, ?)')
          .run(space.id, cur.artifactId, now);
      } else {
        // Reclaim orphaned non-thread artifacts (notes, visuals, diffs) once removed from all Spaces so global quota stays recoverable,
        // unless the artifact is referenced as durable proof/outcome by any work_items row in `work_links`.
        const rem = this.db.sql
          .prepare('SELECT COUNT(*) AS n FROM placements WHERE artifact_id = ?')
          .get(cur.artifactId) as { n: number };
        if (rem.n === 0 && !this.isWorkLinkedArtifact(cur.artifactId)) {
          this.db.sql.prepare('DELETE FROM artifacts WHERE id = ?').run(cur.artifactId);
          this.db.sql.prepare('DELETE FROM space_edges WHERE from_id = ? OR to_id = ?').run(cur.artifactId, cur.artifactId);
          this.db.sql.prepare('DELETE FROM space_dismissed WHERE artifact_id = ?').run(cur.artifactId);
        }
      }
      this.db.sql.exec('COMMIT');
    } catch (err) {
      try {
        this.db.sql.exec('ROLLBACK');
      } catch {}
      throw err;
    }
  }

  /**
   * Relational auto-layout ("Tidy Space"): arranges connected clusters (parent -> children / diffs)
   * into crisp non-overlapping rows while keeping pinned cards untouched (unless includePinned=true).
   */
  tidySpace(spaceId: string, includePinned = false): Placement[] {
    const space = this.needSpace(spaceId);
    const all = this.readPlacements(space.id);
    const edges = this.readEdges(space.id);
    const byArt = new Map(all.map((p) => [p.artifactId, p]));

    const movable = all.filter((p) => includePinned || !p.pinned);
    const fixedRects: Rect[] = all.filter((p) => !includePinned && p.pinned).map((p) => ({ x: p.x, y: p.y, w: p.w, h: p.h }));

    // Build outgoing adjacency among movable cards.
    const childrenOf = new Map<string, string[]>();
    const hasParent = new Set<string>();
    const movableIds = new Set(movable.map((p) => p.artifactId));
    for (const e of edges) {
      if (movableIds.has(e.fromId) && movableIds.has(e.toId) && e.fromId !== e.toId) {
        const list = childrenOf.get(e.fromId) ?? [];
        if (!list.includes(e.toId)) list.push(e.toId);
        childrenOf.set(e.fromId, list);
        hasParent.add(e.toId);
      }
    }

    const roots = movable.filter((p) => !hasParent.has(p.artifactId));
    // Include any cycle members that weren't in roots.
    const visited = new Set<string>();
    const updated = new Map<string, { x: number; y: number }>();
    const placedRects = [...fixedRects];

    let cursorY = 0;
    const placeTree = (artId: string, colX: number, startY: number): number => {
      if (visited.has(artId)) return startY;
      visited.add(artId);
      const p = byArt.get(artId);
      if (!p) return startY;
      const spot = findFreeSpot(placedRects, colX, startY, p.w, p.h);
      updated.set(p.id, spot);
      placedRects.push({ x: spot.x, y: spot.y, w: p.w, h: p.h });
      const kids = childrenOf.get(artId) ?? [];
      let childY = spot.y;
      let maxBottom = spot.y + p.h;
      for (const kid of kids) {
        childY = placeTree(kid, spot.x + p.w + GAP_X, childY);
        maxBottom = Math.max(maxBottom, childY);
      }
      return maxBottom + GAP_Y;
    };

    for (const root of [...roots, ...movable]) {
      if (visited.has(root.artifactId)) continue;
      cursorY = placeTree(root.artifactId, 0, cursorY);
    }

    const now = Date.now();
    this.db.sql.exec('BEGIN IMMEDIATE');
    try {
      const stmt = this.db.sql.prepare('UPDATE placements SET x = ?, y = ?, updated_at = ? WHERE id = ? AND space_id = ?');
      for (const [pid, pos] of updated) {
        stmt.run(pos.x, pos.y, now, pid, space.id);
      }
      this.db.sql.exec('COMMIT');
    } catch (err) {
      try {
        this.db.sql.exec('ROLLBACK');
      } catch {}
      throw err;
    }
    return this.readPlacements(space.id);
  }

  private readPlacements(spaceId: string): Placement[] {
    const rows = this.db.sql
      .prepare('SELECT id, space_id, artifact_id, x, y, w, h, z, pinned, collapsed, updated_at FROM placements WHERE space_id = ? ORDER BY z ASC, updated_at ASC')
      .all(spaceId) as {
      id: string;
      space_id: string;
      artifact_id: string;
      x: number;
      y: number;
      w: number;
      h: number;
      z: number;
      pinned: number;
      collapsed: number;
      updated_at: number;
    }[];
    return rows.map((r) => ({
      id: r.id,
      spaceId: r.space_id,
      artifactId: r.artifact_id,
      x: r.x,
      y: r.y,
      w: r.w,
      h: r.h,
      z: r.z,
      ...(r.pinned ? { pinned: true } : {}),
      ...(r.collapsed ? { collapsed: true } : {}),
      updatedAt: r.updated_at,
    }));
  }

  private readArtifacts(ids: string[]): Artifact[] {
    if (!ids.length) return [];
    const placeholders = ids.map(() => '?').join(',');
    const rows = this.db.sql
      .prepare(
        `SELECT id, kind, title, session_id, content, interactive, appearance, aspect_ratio, lint_warnings, review_state, request_feedback, review_note, review_client_id, review_delivered, revision, created_at, updated_at FROM artifacts WHERE id IN (${placeholders})`,
      )
      .all(...ids) as {
      id: string;
      kind: ArtifactKind;
      title: string;
      session_id: string | null;
      content: string | null;
      interactive: number | null;
      appearance: string | null;
      aspect_ratio: string | null;
      lint_warnings: string | null;
      review_state: string | null;
      request_feedback: number | null;
      review_note: string | null;
      review_client_id: string | null;
      review_delivered: number | null;
      revision: number;
      created_at: number;
      updated_at: number;
    }[];
    const prevRevById = new Map<string, number>();
    const revRows = this.db.sql
      .prepare(`SELECT artifact_id, MAX(revision) AS prev_rev FROM artifact_revisions WHERE artifact_id IN (${placeholders}) GROUP BY artifact_id`)
      .all(...ids) as Array<{ artifact_id: string; prev_rev: number | null }>;
    for (const rr of revRows) {
      if (typeof rr.prev_rev === 'number' && rr.prev_rev >= 1) {
        prevRevById.set(rr.artifact_id, rr.prev_rev);
      }
    }
    return rows.map((r) => {
      const reviewState =
        r.review_state && ARTIFACT_REVIEW_STATES.includes(r.review_state as ArtifactReviewState)
          ? (r.review_state as ArtifactReviewState)
          : undefined;
      const pendingDelivery = Boolean(
        r.session_id &&
          r.review_client_id &&
          r.review_delivered === 0 &&
          (reviewState === 'approved' || reviewState === 'changes_requested'),
      );
      const appearance: VisualAppearance | undefined =
        r.kind === 'visual'
          ? r.appearance === 'system' || r.appearance === 'custom'
            ? r.appearance
            : detectVisualAppearance(r.content ?? undefined)
          : undefined;
      const aspectRatio: VisualAspectRatio | undefined =
        r.aspect_ratio && (VISUAL_ASPECT_RATIOS as readonly string[]).includes(r.aspect_ratio)
          ? (r.aspect_ratio as VisualAspectRatio)
          : undefined;
      let lintWarnings: VisualLintWarning[] | undefined;
      if (r.lint_warnings) {
        try {
          const parsed = JSON.parse(r.lint_warnings);
          if (Array.isArray(parsed) && parsed.length > 0) lintWarnings = parsed as VisualLintWarning[];
        } catch {
          // ignore malformed stored warnings
        }
      }
      const previousRevision = prevRevById.get(r.id);
      return {
        id: r.id,
        kind: r.kind,
        title: r.title,
        ...(r.session_id ? { sessionId: r.session_id } : {}),
        ...(r.content !== null ? { content: r.content } : {}),
        ...(r.interactive ? { interactive: true } : {}),
        ...(appearance ? { appearance } : {}),
        ...(aspectRatio ? { aspectRatio } : {}),
        ...(lintWarnings ? { lintWarnings } : {}),
        ...(reviewState ? { reviewState } : {}),
        ...(r.request_feedback ? { requestFeedback: true } : {}),
        ...(r.review_note !== null ? { reviewNote: r.review_note } : {}),
        ...(pendingDelivery && r.review_client_id ? { reviewClientId: r.review_client_id, reviewPendingDelivery: true } : {}),
        revision: r.revision,
        ...(previousRevision !== undefined ? { previousRevision } : {}),
        createdAt: r.created_at,
        updatedAt: r.updated_at,
      };
    });
  }

  private readEdges(spaceId: string): SpaceEdge[] {
    const rows = this.db.sql
      .prepare('SELECT id, space_id, from_id, to_id, relation FROM space_edges WHERE space_id = ?')
      .all(spaceId) as { id: string; space_id: string; from_id: string; to_id: string; relation: EdgeRelation }[];
    return rows.map((r) => ({
      id: r.id,
      spaceId: r.space_id,
      fromId: r.from_id,
      toId: r.to_id,
      relation: r.relation,
    }));
  }
}
